defmodule Preme.Playtest.Policy.LocalQwen do
  @moduledoc """
  Pure-Elixir `Preme.Playtest.Policy` for local LLMs served over an
  Anthropic-compatible Messages API (`POST <base_url>/v1/messages`, default
  model `"Qwen4-35B-A3B"`).

  Uses the same `Preme.Playtest.StateFormatter` board views and legal-action
  descriptions as `Preme.Playtest.Policy.GeminiDecision` for head-to-head
  comparisons, requests compact JSON answers, tracks latency/token/retry/fallback
  statistics, and falls back to `Preme.Playtest.Policy.Heuristic` on unsupported
  prompt shapes, invalid JSON/values, or HTTP errors.
  """

  @behaviour Preme.Playtest.Policy

  alias Preme.Playtest.Policy
  alias Preme.Playtest.Policy.Heuristic
  alias Preme.Playtest.StateFormatter
  alias Preme.Templates.CreatureTypes

  @default_model "Qwen4-35B-A3B"

  @doc """
  Starts `:inets` and `:ssl` and builds a policy context map for local Messages
  API calls.

  Raises if neither `:base_url` nor `PEA_OMLX_BASE_URL` is set, or if no API
  key is found in `:api_key`, `OMLX_KEY`, `OMLX_API_KEY`, or
  `PEA_OMLX_API_KEY`.

  ## Options

    * `:base_url` — endpoint base URL without `/v1/messages` (falls back to
      `PEA_OMLX_BASE_URL`).
    * `:api_key` — API key sent in `x-api-key` header.
    * `:model` — model identifier (falls back to `OMLX_MODEL`, then
      `"Qwen4-35B-A3B"`).
    * `:thinking_budget` — positive integer enables Anthropic extended thinking
      with that token budget; `0` (default) omits thinking.
    * `:max_tokens` — maximum output tokens per completion (default `512`).
    * `:card_store` — optional `Preme.CardStore` forwarded to heuristic
      fallback.
    * `:deck_card_names` — optional card-name list stored on context
      (default `[]`).
  """
  @spec new_ctx(keyword()) :: map()
  def new_ctx(opts \\ []) do
    Application.ensure_all_started(:inets)
    Application.ensure_all_started(:ssl)

    base_url =
      Keyword.get(opts, :base_url) ||
        System.get_env("PEA_OMLX_BASE_URL") ||
        raise("Set :base_url or PEA_OMLX_BASE_URL for local playtesting")

    api_key =
      Keyword.get(opts, :api_key) ||
        System.get_env("OMLX_KEY") ||
        System.get_env("OMLX_API_KEY") ||
        System.get_env("PEA_OMLX_API_KEY")

    unless is_binary(api_key) and api_key != "" do
      raise "OMLX_KEY / OMLX_API_KEY is not set in environment"
    end

    %{
      base_url: String.trim_trailing(base_url, "/"),
      api_key: api_key,
      model: Keyword.get(opts, :model) || System.get_env("OMLX_MODEL") || @default_model,
      thinking_budget: Keyword.get(opts, :thinking_budget, 0),
      max_tokens: Keyword.get(opts, :max_tokens, 512),
      card_store: Keyword.get(opts, :card_store),
      deck_card_names: Keyword.get(opts, :deck_card_names, []),
      stats: %{
        api_calls: 0,
        input_tokens: 0,
        output_tokens: 0,
        total_latency_ms: 0,
        latencies_ms: [],
        api_errors: 0,
        http_retries: 0,
        last_error: nil,
        fallbacks: 0
      }
    }
  end

  @doc """
  Aggregates call counts, input/output tokens, average/p50/p95 latencies, HTTP
  error and retry counts, fallback count, and `est_cost_usd: 0.0` from
  `ctx.stats`.
  """
  @spec summarize_stats(map()) :: map()
  def summarize_stats(%{stats: s}) do
    sorted = Enum.sort(s.latencies_ms)
    n = length(sorted)
    p50 = if n > 0, do: Enum.at(sorted, div(n, 2)), else: 0
    p95 = if n > 0, do: Enum.at(sorted, min(n - 1, trunc(n * 0.95))), else: 0
    avg = if n > 0, do: Float.round(s.total_latency_ms / n, 1), else: 0.0

    %{
      api_calls: s.api_calls,
      input_tokens: s.input_tokens,
      output_tokens: s.output_tokens,
      avg_latency_ms: avg,
      p50_latency_ms: p50,
      p95_latency_ms: p95,
      api_errors: s.api_errors,
      http_retries: s.http_retries,
      last_error: s.last_error,
      fallbacks: s.fallbacks,
      est_cost_usd: 0.0
    }
  end

  @doc """
  Chooses a legal priority action by sending non-concede, non-mana-ability
  options as a numbered JSON choice prompt to the Messages API.

  Short-circuits without an API call when zero or one actionable option exists,
  and falls back to `Preme.Playtest.Policy.Heuristic.choose_action/4` on HTTP
  or JSON parse errors.
  """
  @impl true
  def choose_action(proj, legal_actions, recent_events, ctx) do
    actionable =
      Enum.reject(legal_actions, fn
        :concede -> true
        {:activate_mana_ability, _, _} -> true
        _ -> false
      end)

    case actionable do
      [] ->
        {:pass_priority, ctx}

      [only] ->
        {only, ctx}

      many ->
        board = StateFormatter.format_view(proj, recent_events)

        items =
          Enum.map(many, fn act ->
            {act, StateFormatter.describe_legal_action(act, proj)}
          end)

        instruction =
          "You are player #{proj.viewer_id} playing Magic: The Gathering to win. " <>
            "Pick the best legal action right now. Prefer playing lands and casting permanents on your main phase; " <>
            "pass priority instead of wasting combat tricks outside combat or casting removal without a good opponent target."

        ask_choice(board, instruction, items, ctx, fn c ->
          Heuristic.choose_action(proj, legal_actions, recent_events, bump_fallback(c))
        end)
    end
  end

  @doc """
  Answers binary, single-select, single-target, single-discard, single-search,
  single-mode, and attacker/blocker prompts via compact JSON requests to the
  Messages API.

  Multi-selection, ordering, partition, rare prompt kinds, and invalid or
  failed API responses fall back to
  `Preme.Playtest.Policy.Heuristic.answer_prompt/4`.
  """
  @impl true
  def answer_prompt(proj, %{kind: kind, options: opts} = prompt, recent_events, ctx) do
    board =
      StateFormatter.format_view(proj, recent_events) <>
        "\n\nPENDING PROMPT (#{kind}): #{prompt.message}"

    fallback = fn c ->
      Heuristic.answer_prompt(proj, prompt, recent_events, bump_fallback(c))
    end

    case kind do
      :confirm_may ->
        desc = Map.get(opts, :description) || prompt.message
        ask_yes_no(board, "Should you choose YES for: #{desc}?", ctx, fallback)

      :choose_kicker ->
        ask_yes_no(
          board,
          "Should you pay kicker (#{Map.get(opts, :kicker_cost_text, "kicker")})?",
          ctx,
          fallback
        )

      :choose_buyback ->
        ask_yes_no(
          board,
          "Should you pay buyback (#{Map.get(opts, :buyback_cost_text, "buyback")})?",
          ctx,
          fallback
        )

      :pay_optional_cost ->
        cost = Map.get(opts, :cost_text, "cost")

        optional_x_spec =
          case Map.get(prompt, :choice_spec) do
            {:optional_amount, spec} -> spec
            _ when is_map(opts) -> if Map.get(opts, :has_x?, false), do: opts
            _ -> nil
          end

        if optional_x_spec do
          min_x = Map.get(optional_x_spec, :min, 0)
          max_x = min(Map.get(optional_x_spec, :max) || min_x + 8, min_x + 12)

          items =
            [{Map.get(optional_x_spec, :default_decline, false), "Decline payment"}] ++
              Enum.map(min_x..max_x, &{{:auto_pay_x, &1, :auto}, "Pay X = #{&1}"})

          ask_choice(
            board,
            "Decline or choose X to pay optional cost (#{cost})?",
            items,
            ctx,
            fallback
          )
        else
          ask_yes_no(
            board,
            "Should you pay optional cost (#{cost})?",
            ctx,
            fallback
          )
        end

      :mulligan_decision ->
        if :mulligan not in Map.get(opts, :choices, [:keep, :mulligan]) do
          {:keep, ctx}
        else
          {keep?, ctx} =
            ask_yes_no(board, "KEEP this opening hand (yes=keep, no=mulligan)?", ctx, fn c ->
              {ans, c2} = fallback.(c)
              {ans == :keep, c2}
            end)

          {if(keep?, do: :keep, else: :mulligan), ctx}
        end

      :choose_starting_player ->
        items = opts |> Map.get(:players, []) |> Enum.map(&{&1, "Player #{&1} goes first"})
        ask_choice(board, "Who should play first?", items, ctx, fallback)

      :choose_color ->
        items = Enum.map([:white, :blue, :black, :red, :green], &{&1, Atom.to_string(&1)})
        ask_choice(board, "Which color should you choose?", items, ctx, fallback)

      :choose_mana ->
        items = opts |> Map.get(:allowed, [:W]) |> Enum.map(&{&1, "Add {#{&1}}"})

        {picked, ctx} =
          ask_choice(board, "Which mana color should you produce?", items, ctx, fallback)

        if Map.get(opts, :any_combination?, false),
          do: {List.duplicate(picked, Map.get(opts, :amount, 1)), ctx},
          else: {picked, ctx}

      :choose_player ->
        items = opts |> Map.get(:players, []) |> Enum.map(&{&1, "Player #{&1}"})
        ask_choice(board, "Which player should you choose?", items, ctx, fallback)

      :choose_option ->
        items = opts |> Map.get(:options, []) |> Enum.map(&{&1, inspect(&1)})
        ask_choice(board, "Which option should you choose?", items, ctx, fallback)

      :choose_x ->
        min_x = Map.get(opts, :min, 0)
        max_x = min(Map.get(opts, :max) || min_x + 8, min_x + 12)
        items = Enum.map(min_x..max_x, &{&1, "X = #{&1}"})

        ask_choice(
          board,
          "Choose a value for X (must be affordable with your mana).",
          items,
          ctx,
          fallback
        )

      :choose_creature_type ->
        present =
          proj.battlefield
          |> Enum.flat_map(&Map.get(&1, :subtypes, []))
          |> Enum.filter(&CreatureTypes.member?/1)

        hand_types =
          case Map.fetch!(proj.players, proj.viewer_id).hand do
            list when is_list(list) ->
              list
              |> Enum.flat_map(&Map.get(&1, :subtypes, []))
              |> Enum.filter(&CreatureTypes.member?/1)

            _ ->
              []
          end

        pool =
          Enum.uniq(
            present ++
              hand_types ++
              [
                "Human",
                "Elf",
                "Goblin",
                "Angel",
                "Dragon",
                "Soldier",
                "Wizard",
                "Zombie",
                "Beast"
              ]
          )

        items = Enum.map(Enum.take(pool, 30), &{&1, &1})
        ask_choice(board, "Which creature type should you choose?", items, ctx, fallback)

      :choose_targets ->
        legal = Map.get(opts, :legal_targets, [])
        min_t = Map.get(opts, :min_targets) || get_in(opts, [:spec, :min]) || 1
        max_t = Map.get(opts, :max_targets) || get_in(opts, [:spec, :max]) || min_t

        if min_t == 1 and max_t == 1 and legal != [] do
          items = Enum.map(legal, &{&1, describe_target(&1, proj)})

          {picked, ctx} =
            ask_choice(
              board,
              "Choose the best target (#{get_in(opts, [:spec, :description]) || "target"}).",
              items,
              ctx,
              fn c ->
                {[h | _], c2} = fallback.(c)
                {h, c2}
              end
            )

          {[picked], ctx}
        else
          fallback.(ctx)
        end

      :declare_attackers ->
        answer_attackers(board, proj, opts, ctx, fallback)

      :declare_blockers ->
        answer_blockers(board, proj, opts, ctx, fallback)

      kind when kind in [:discard, :cleanup_discard, :mulligan_bottom] ->
        cards = Map.get(opts, :hand, [])
        k = Map.get(opts, :count, 1)

        if k == 1 and not Map.get(opts, :optional?, false) and cards != [] do
          items = Enum.map(cards, &{card_id(&1), StateFormatter.format_object(&1, false)})

          {picked, ctx} =
            ask_choice(board, "Choose 1 card to discard / put on bottom.", items, ctx, fn c ->
              {[h | _], c2} = fallback.(c)
              {h, c2}
            end)

          {[picked], ctx}
        else
          fallback.(ctx)
        end

      :search_library ->
        cands = Map.get(opts, :candidates, [])

        lib_by_id =
          opts |> Map.get(:library, []) |> Enum.filter(&is_map/1) |> Map.new(&{&1.object_id, &1})

        max_n = Map.get(opts, :max, 1)

        if max_n == 1 and cands != [] do
          items =
            cands
            |> Enum.take(25)
            |> Enum.map(fn entry ->
              oid = card_id(entry)
              card = if is_map(entry), do: entry, else: Map.get(lib_by_id, oid)
              label = if card, do: StateFormatter.format_object(card, false), else: "Card ##{oid}"
              {oid, label}
            end)

          {picked, ctx} =
            ask_choice(board, "Choose 1 card from your library.", items, ctx, fn c ->
              {[h | _], c2} = fallback.(c)
              {h, c2}
            end)

          {[picked], ctx}
        else
          fallback.(ctx)
        end

      :choose_modes ->
        legal = Map.get(opts, :legal_modes, [])
        modes = Map.get(opts, :modes, [])

        if Map.get(opts, :min, 1) == 1 and Map.get(opts, :max, 1) == 1 and legal != [] do
          mode_map = Map.new(modes, &{&1.id, Map.get(&1, :text) || inspect(&1)})
          items = Enum.map(legal, &{&1, Map.get(mode_map, &1, "Mode #{&1}")})

          {picked, ctx} =
            ask_choice(board, "Choose a mode.", items, ctx, fn c ->
              {[h | _], c2} = fallback.(c)
              {h, c2}
            end)

          {[picked], ctx}
        else
          fallback.(ctx)
        end

      _ ->
        fallback.(ctx)
    end
  end

  defp answer_attackers(board, proj, opts, ctx, fallback) do
    cands = Map.get(opts, :candidates, [])
    targets = Map.get(opts, :valid_targets, [])

    if cands == [] or targets == [] do
      {%{}, ctx}
    else
      by_id = StateFormatter.index_objects(proj)

      cand_lines =
        Enum.map_join(cands, "\n", fn aid ->
          "  - #{aid}: #{StateFormatter.short_obj_label(Map.get(by_id, aid), aid)}"
        end)

      prompt =
        board <>
          "\n\nELIGIBLE ATTACKERS:\n" <>
          cand_lines <>
          "\n\nReturn ONLY a JSON object like {\"attackers\": [id1, id2]} (or {\"attackers\": []} to not attack). Attack profitably; hold back if opponent can profitably block and kill."

      case ask_json(prompt, ctx) do
        {:ok, %{"attackers" => list}, ctx} when is_list(list) ->
          cand_set = MapSet.new(cands)

          chosen =
            list |> Enum.filter(&(is_integer(&1) and MapSet.member?(cand_set, &1))) |> Enum.uniq()

          {Policy.default_attacks(chosen, opts), ctx}

        {:ok, _, ctx} ->
          fallback.(ctx)

        {:error, ctx} ->
          fallback.(ctx)
      end
    end
  end

  defp answer_blockers(board, proj, opts, ctx, fallback) do
    cands = Map.get(opts, :candidates, [])
    attackers = Map.get(opts, :attackers, [])

    if cands == [] or attackers == [] do
      {%{}, ctx}
    else
      by_id = StateFormatter.index_objects(proj)

      cand_lines =
        Enum.map_join(cands, "\n", fn bid ->
          "  - #{bid}: #{StateFormatter.short_obj_label(Map.get(by_id, bid), bid)}"
        end)

      atk_lines =
        Enum.map_join(attackers, "\n", fn aid ->
          "  - #{aid}: #{StateFormatter.short_obj_label(Map.get(by_id, aid), aid)}"
        end)

      prompt =
        board <>
          "\n\nINCOMING ATTACKERS:\n" <>
          atk_lines <>
          "\n\nYOUR POTENTIAL BLOCKERS:\n" <>
          cand_lines <>
          "\n\nReturn ONLY a JSON object like {\"blocks\": {\"<blocker_id>\": <attacker_id>}} (or {\"blocks\": {}} for no blocks). Respect flying/reach and prefer profitable blocks or saving lethal."

      case ask_json(prompt, ctx) do
        {:ok, %{"blocks" => map}, ctx} when is_map(map) ->
          cand_set = MapSet.new(cands)
          atk_set = MapSet.new(attackers)

          parsed =
            Enum.reduce(map, %{}, fn {b_str, a_val}, acc ->
              with {bid, ""} <- Integer.parse(to_string(b_str)),
                   true <- MapSet.member?(cand_set, bid),
                   aid when is_integer(aid) <- parse_int(a_val),
                   true <- MapSet.member?(atk_set, aid) do
                Map.put(acc, bid, [aid])
              else
                _ -> acc
              end
            end)

          {parsed, ctx}

        {:ok, _, ctx} ->
          fallback.(ctx)

        {:error, ctx} ->
          fallback.(ctx)
      end
    end
  end

  defp ask_yes_no(board, question, ctx, fallback) do
    prompt =
      board <>
        "\n\nQUESTION: #{question}\nReturn ONLY a JSON object: {\"answer\": true} or {\"answer\": false}."

    case ask_json(prompt, ctx) do
      {:ok, %{"answer" => val}, ctx} when is_boolean(val) -> {val, ctx}
      {:ok, _, ctx} -> fallback.(ctx)
      {:error, ctx} -> fallback.(ctx)
    end
  end

  defp ask_choice(_board, _question, [{only, _}], ctx, _fallback), do: {only, ctx}
  defp ask_choice(_board, _question, [], ctx, fallback), do: fallback.(ctx)

  defp ask_choice(board, question, items, ctx, fallback) do
    indexed = Enum.with_index(items, 1)
    by_idx = Map.new(indexed, fn {{val, _desc}, idx} -> {idx, val} end)
    opts_text = Enum.map_join(indexed, "\n", fn {{_val, desc}, idx} -> "  #{idx}. #{desc}" end)

    prompt =
      board <>
        "\n\nQUESTION: #{question}\nOPTIONS:\n#{opts_text}\n\n" <>
        "Return ONLY a JSON object with the chosen option number, e.g. {\"choice\": 1}."

    case ask_json(prompt, ctx) do
      {:ok, %{"choice" => c}, ctx} ->
        case Map.fetch(by_idx, parse_int(c)) do
          {:ok, val} -> {val, ctx}
          :error -> fallback.(ctx)
        end

      {:ok, _, ctx} ->
        fallback.(ctx)

      {:error, ctx} ->
        fallback.(ctx)
    end
  end

  defp ask_json(prompt_text, ctx) do
    case call_messages_api(prompt_text, ctx) do
      {:ok, text, ctx} ->
        case extract_json(text) do
          {:ok, map} -> {:ok, map, ctx}
          :error -> {:error, ctx}
        end

      {:error, ctx} ->
        {:error, ctx}
    end
  end

  defp call_messages_api(prompt_text, ctx, attempt \\ 1) do
    url = String.to_charlist(ctx.base_url <> "/v1/messages")

    payload = %{
      "model" => ctx.model,
      "max_tokens" => ctx.max_tokens,
      "temperature" => 0.2,
      "system" =>
        "You are an expert Magic: The Gathering player. Respond ONLY with a single compact JSON object matching the requested schema. No prose, no markdown fences.",
      "messages" => [%{"role" => "user", "content" => prompt_text}]
    }

    payload =
      if ctx.thinking_budget > 0 do
        Map.put(payload, "thinking", %{
          "type" => "enabled",
          "budget_tokens" => ctx.thinking_budget
        })
      else
        payload
      end

    body = JSON.encode!(payload)

    headers = [
      {~c"x-api-key", String.to_charlist(ctx.api_key)},
      {~c"anthropic-version", ~c"2023-06-01"},
      {~c"content-type", ~c"application/json"},
      {~c"connection", ~c"close"}
    ]

    http_opts = [timeout: 60_000, connect_timeout: 6_000]
    t0 = System.monotonic_time(:millisecond)

    case :httpc.request(:post, {url, headers, ~c"application/json", body}, http_opts,
           body_format: :binary
         ) do
      {:ok, {{_ver, 200, _reason}, _resp_headers, resp_body}} ->
        dt = System.monotonic_time(:millisecond) - t0
        decoded = JSON.decode!(resp_body)
        in_tok = get_in(decoded, ["usage", "input_tokens"]) || 0
        out_tok = get_in(decoded, ["usage", "output_tokens"]) || 0

        text =
          decoded
          |> Map.get("content", [])
          |> Enum.filter(&(Map.get(&1, "type") == "text"))
          |> Enum.map_join("\n", &Map.get(&1, "text", ""))

        {:ok, text, record_call(ctx, in_tok, out_tok, dt)}

      {:ok, {{_ver, status, _reason}, _resp_headers, resp_body}}
      when status in [429, 500, 502, 503, 504] and attempt < 3 ->
        Process.sleep(attempt * 1_000)

        call_messages_api(
          prompt_text,
          bump_retry(ctx, {:http, status, String.slice(to_string(resp_body), 0, 120)}),
          attempt + 1
        )

      {:ok, {{_ver, status, _reason}, _resp_headers, resp_body}} ->
        {:error, bump_api_error(ctx, {:http, status, String.slice(to_string(resp_body), 0, 160)})}

      {:error, reason} when attempt < 2 ->
        Process.sleep(500)
        call_messages_api(prompt_text, bump_retry(ctx, {:transport, reason}), attempt + 1)

      {:error, reason} ->
        {:error, bump_api_error(ctx, {:transport, reason})}
    end
  end

  defp extract_json(text) when is_binary(text) do
    trimmed = String.trim(text)

    case decode_map(trimmed) do
      {:ok, map} ->
        {:ok, map}

      :error ->
        case Regex.run(~r/\{[^{}]*(?:\{[^{}]*\}[^{}]*)*\}/s, trimmed) do
          [snippet] -> decode_map(snippet)
          _ -> :error
        end
    end
  end

  defp decode_map(str) do
    case JSON.decode(str) do
      {:ok, map} when is_map(map) -> {:ok, map}
      _ -> :error
    end
  end

  defp parse_int(v) when is_integer(v), do: v

  defp parse_int(v) when is_binary(v) do
    case Integer.parse(String.trim(v)) do
      {n, _} -> n
      :error -> nil
    end
  end

  defp parse_int(_), do: nil

  defp card_id(%{object_id: oid}), do: oid
  defp card_id(oid) when is_integer(oid), do: oid

  defp describe_target({:player, pid}, proj) do
    tag = if pid == proj.viewer_id, do: "YOU", else: "OPPONENT"
    "Player #{pid} (#{tag}, life=#{get_in(proj.players, [pid, :life])})"
  end

  defp describe_target({:object, oid}, proj) do
    case StateFormatter.find_object(proj, oid) do
      nil ->
        "Object ##{oid}"

      obj ->
        owner_tag = if obj.controller_id == proj.viewer_id, do: "YOUR", else: "OPP's"
        "#{owner_tag} #{StateFormatter.format_object(obj, obj.zone == :battlefield)}"
    end
  end

  defp describe_target(other, _proj), do: inspect(other)

  defp record_call(%{stats: s} = ctx, in_tok, out_tok, dt) do
    %{
      ctx
      | stats: %{
          s
          | api_calls: s.api_calls + 1,
            input_tokens: s.input_tokens + in_tok,
            output_tokens: s.output_tokens + out_tok,
            total_latency_ms: s.total_latency_ms + dt,
            latencies_ms: [dt | s.latencies_ms]
        }
    }
  end

  defp bump_retry(%{stats: s} = ctx, err),
    do: %{ctx | stats: %{s | http_retries: s.http_retries + 1, last_error: err}}

  defp bump_api_error(%{stats: s} = ctx, err),
    do: %{ctx | stats: %{s | api_errors: s.api_errors + 1, last_error: err}}

  defp bump_fallback(%{stats: s} = ctx),
    do: %{ctx | stats: %{s | fallbacks: s.fallbacks + 1}}
end
