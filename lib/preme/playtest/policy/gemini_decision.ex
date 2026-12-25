defmodule Preme.Playtest.Policy.GeminiDecision do
  @moduledoc """
  Pure-Elixir `Preme.Playtest.Policy` backed by Google's decisions API
  (`:gemini`, default model `"gemini-decision-2"`) or Typesafe's JEV endpoint
  (`:jev`, default model `"jev-latest"`).

  ## Design highlights

    * Zero external HTTP or JSON dependencies (`:httpc`, `:ssl`, built-in `JSON`).
    * Maps priority decisions and 6 prompt families onto batched `noul`,
      `choice`, and `score` questions in a single forward pass per decision.
    * Assigns shuffled neutral option keys (`o000`, `o001`, ...) to prevent
      alphabetical tie-breaking bias.
    * Samples over calibrated choice probabilities with power-temperature
      scaling (`p_i^(1/T)`) for fuzzing diversity, with optional shared
      sliding-window TPM pacing (`start_pacer/1`) and automatic fallback to
      `Preme.Playtest.Policy.Heuristic` on API failures or unsupported prompt
      kinds.
    * Provides `audit_turn/4` to screen turn transitions for silent rules
      anomalies.
  """

  @behaviour Preme.Playtest.Policy

  alias Preme.Playtest.Policy
  alias Preme.Playtest.Policy.Heuristic
  alias Preme.Playtest.StateFormatter
  alias Preme.Templates.CreatureTypes

  @gemini_endpoint ~c"https://generativelanguage.googleapis.com/v1beta/decisions"
  @jev_endpoint ~c"https://api.typesafe.ai/v1/systemone"
  @default_model "gemini-decision-2"
  @cost_per_million_input_gemini 0.10
  @cost_per_million_input_jev 0.042
  @max_choice_options 255

  @doc """
  Initializes HTTP/SSL applications and builds a policy context map for
  `choose_action/4`, `answer_prompt/4`, and `audit_turn/4`.

  Raises if no API key is provided via `:api_key` or the backend's environment
  variable (`GEMINI_API_KEY` for `:gemini`; `JEV_KEY` or `TYPESAFE_API_KEY` for
  `:jev`).

  ## Options

    * `:backend` — `:gemini` (default) or `:jev`.
    * `:api_key` — explicit API key overriding environment lookup.
    * `:model` — model name (defaults to `"gemini-decision-2"` for `:gemini` or
      `"jev-latest"` for `:jev`).
    * `:temperature` — choice sampling temperature (default `0.35`; values
      `<= 0.05` pick greedily).
    * `:tpm_limit` — nominal tokens-per-minute budget stored in context
      (default `45_000` for `:gemini`, `0` for `:jev`); pass `:pacer_pid` from
      `start_pacer/1` to enforce active rate pacing.
    * `:pacer_pid` — shared pacer `Agent` pid from `start_pacer/1`, or `nil`.
    * `:seed` — integer seed for `:exsss` option shuffling and temperature
      sampling (default `1`).
    * `:card_store` — optional `Preme.CardStore` passed through to heuristic
      fallback.
    * `:deck_card_names` — candidate card names included for `:choose_card_name`
      prompts (default `[]`).
  """
  @spec new_ctx(keyword()) :: map()
  def new_ctx(opts \\ []) do
    Application.ensure_all_started(:inets)
    Application.ensure_all_started(:ssl)
    :httpc.set_options(max_keep_alive_length: 0, max_pipeline_length: 0, max_sessions: 32)

    backend = Keyword.get(opts, :backend, :gemini)

    {api_key, default_model} =
      case backend do
        :jev ->
          key =
            Keyword.get(opts, :api_key) || System.get_env("JEV_KEY") ||
              System.get_env("TYPESAFE_API_KEY")

          unless is_binary(key) and key != "" do
            raise "JEV_KEY / TYPESAFE_API_KEY is not set in environment"
          end

          {key, "jev-latest"}

        :gemini ->
          key = Keyword.get(opts, :api_key) || System.get_env("GEMINI_API_KEY")

          unless is_binary(key) and key != "" do
            raise "GEMINI_API_KEY is not set in environment"
          end

          {key, @default_model}
      end

    %{
      backend: backend,
      api_key: api_key,
      model: Keyword.get(opts, :model, default_model),
      temperature: Keyword.get(opts, :temperature, 0.35),
      tpm_limit: Keyword.get(opts, :tpm_limit, if(backend == :jev, do: 0, else: 45_000)),
      pacer_pid: Keyword.get(opts, :pacer_pid),
      rng: :rand.seed_s(:exsss, Keyword.get(opts, :seed, 1)),
      card_store: Keyword.get(opts, :card_store),
      deck_card_names: Keyword.get(opts, :deck_card_names, []),
      stats: %{
        api_calls: 0,
        input_tokens: 0,
        output_tokens: 0,
        total_latency_ms: 0,
        latencies_ms: [],
        api_errors: 0,
        retries: 0,
        last_error: nil,
        fallbacks: 0
      }
    }
  end

  @doc """
  Starts a shared sliding-window (~60.5 s) tokens-per-minute pacer `Agent` to
  coordinate rate limits across concurrent games.

  Pass the returned pid as `:pacer_pid` to `new_ctx/1`. Pass `0` or `nil` for
  unlimited throughput (`nil`).
  """
  @spec start_pacer(non_neg_integer() | nil) :: pid() | nil
  def start_pacer(nil), do: nil
  def start_pacer(0), do: nil

  def start_pacer(tpm_limit) when is_integer(tpm_limit) and tpm_limit > 0 do
    {:ok, pid} = Agent.start_link(fn -> %{limit: tpm_limit, window: []} end)
    pid
  end

  @doc """
  Aggregates call counts, input tokens, average/p50/p95 latencies, HTTP error
  and retry counts, fallback count, and estimated USD input-token cost from
  `ctx.stats`.
  """
  @spec summarize_stats(map()) :: map()
  def summarize_stats(%{stats: s} = ctx) do
    sorted = Enum.sort(s.latencies_ms)
    n = length(sorted)
    p50 = if n > 0, do: Enum.at(sorted, div(n, 2)), else: 0
    p95 = if n > 0, do: Enum.at(sorted, min(n - 1, trunc(n * 0.95))), else: 0
    avg = if n > 0, do: Float.round(s.total_latency_ms / n, 1), else: 0.0

    rate =
      case Map.get(ctx, :backend, :gemini) do
        :jev -> @cost_per_million_input_jev
        _ -> @cost_per_million_input_gemini
      end

    cost = Float.round(s.input_tokens * rate / 1_000_000, 6)

    %{
      backend: Map.get(ctx, :backend, :gemini),
      model: Map.get(ctx, :model),
      api_calls: s.api_calls,
      input_tokens: s.input_tokens,
      avg_latency_ms: avg,
      p50_latency_ms: p50,
      p95_latency_ms: p95,
      api_errors: s.api_errors,
      http_retries: s.retries,
      last_error: s.last_error,
      fallbacks: s.fallbacks,
      est_cost_usd: cost
    }
  end

  # --- Priority actions ---

  @doc """
  Chooses a legal priority action via a single `choice` question over
  `Preme.Playtest.StateFormatter.format_view/2` (filtering out `:concede` and
  mana abilities, capped at 255 options).

  Short-circuits without an API call when zero or one actionable choice exists,
  and falls back to `Preme.Playtest.Policy.Heuristic.choose_action/4` on API
  failure.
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
        # Trim to <= 255 options if ever huge
        candidates = Enum.take(many, @max_choice_options)
        input = StateFormatter.format_view(proj, recent_events)

        items =
          Enum.map(candidates, fn act ->
            {act, StateFormatter.describe_legal_action(act, proj)}
          end)

        instructions =
          "You are player #{proj.viewer_id} playing Magic: The Gathering to win. " <>
            "Which legal action should you take right now? Prefer playing lands and casting permanents on your main phase; " <>
            "pass priority rather than wasting combat tricks/pump instants outside combat or casting removal with no good opponent target."

        ask_choice(input, "action", instructions, items, ctx, fn c ->
          Heuristic.choose_action(proj, legal_actions, recent_events, c)
        end)
    end
  end

  # --- Prompt handling (6 structural families) ---

  @doc """
  Answers `prompt` by mapping its kind onto one of six structural API patterns
  (binary `noul`, single-select `choice`, target selection, parallel combat or
  partition classification, score-based subset selection, or score-based
  ordering).

  Unsupported prompt kinds and API failures fall back to
  `Preme.Playtest.Policy.Heuristic.answer_prompt/4`.
  """
  @impl true
  def answer_prompt(proj, %{kind: kind, options: opts} = prompt, recent_events, ctx) do
    input =
      StateFormatter.format_view(proj, recent_events) <>
        "\n\nPENDING PROMPT (#{kind}): #{prompt.message}"

    fallback = fn c ->
      c2 = bump_fallback(c)
      Heuristic.answer_prompt(proj, prompt, recent_events, c2)
    end

    case kind do
      # Family 1: Binary (noul)
      :confirm_may ->
        desc = Map.get(opts, :description) || prompt.message

        ask_noul(
          input,
          "may",
          "As #{proj.viewer_id}, should you choose YES for: #{desc}?",
          ctx,
          fallback
        )

      :choose_kicker ->
        cost = Map.get(opts, :kicker_cost_text, "the kicker cost")

        ask_noul(
          input,
          "kicker",
          "As #{proj.viewer_id}, should you pay kicker (#{cost})?",
          ctx,
          fallback
        )

      :choose_buyback ->
        cost = Map.get(opts, :buyback_cost_text, "the buyback cost")

        ask_noul(
          input,
          "buyback",
          "As #{proj.viewer_id}, should you pay buyback (#{cost})?",
          ctx,
          fallback
        )

      :mulligan_decision ->
        choices = Map.get(opts, :choices, [:keep, :mulligan])

        if :mulligan not in choices do
          {:keep, ctx}
        else
          {keep?, ctx} =
            ask_noul(
              input,
              "keep",
              "As #{proj.viewer_id}, should you KEEP this opening hand (yes=keep, no=mulligan)? Consider land/spell balance (2-4 lands is usually good).",
              ctx,
              fn c ->
                {ans, c2} = fallback.(c)
                {ans == :keep, c2}
              end
            )

          {if(keep?, do: :keep, else: :mulligan), ctx}
        end

      :pay_optional_cost ->
        cost = Map.get(opts, :cost_text, "the optional cost")

        optional_x_spec =
          case Map.get(prompt, :choice_spec) do
            {:optional_amount, spec} -> spec
            _ when is_map(opts) -> if Map.get(opts, :has_x?, false), do: opts
            _ -> nil
          end

        if optional_x_spec do
          min_x = Map.get(optional_x_spec, :min, 0)
          mana = Preme.Projection.mana_summary(proj, proj.viewer_id)
          avail = mana.floating_plus_untapped_sources
          upper = min(Map.get(optional_x_spec, :max) || max(min_x, avail), max(min_x, avail + 1))

          items =
            [{Map.get(optional_x_spec, :default_decline, false), "Decline payment"}] ++
              Enum.map(min_x..upper, &{{:auto_pay_x, &1, :auto}, "Pay X = #{&1}"})

          ask_choice(
            input,
            "pay_opt_x",
            "As #{proj.viewer_id}, decline or choose X to pay #{cost} (floating mana: #{mana.floating_total}, untapped mana sources: #{mana.untapped_sources}; estimate only)?",
            items,
            ctx,
            fallback
          )
        else
          ask_noul(
            input,
            "pay_opt",
            "As #{proj.viewer_id}, should you pay #{cost}?",
            ctx,
            fallback
          )
        end

      # Family 2: Single-select (choice)
      :choose_starting_player ->
        players = Map.get(opts, :players, [])

        items =
          Enum.map(players, fn p ->
            {p,
             if(p == proj.viewer_id,
               do: "#{p} (You go first / play)",
               else: "#{p} (Opponent goes first / you draw)"
             )}
          end)

        ask_choice(input, "starter", "Who should play first?", items, ctx, fallback)

      :choose_color ->
        items = Enum.map([:white, :blue, :black, :red, :green], &{&1, Atom.to_string(&1)})
        ask_choice(input, "color", "Which color is best to choose here?", items, ctx, fallback)

      :choose_mana ->
        items = opts |> Map.get(:allowed, [:W]) |> Enum.map(&{&1, "Add {#{&1}} mana"})

        {picked, ctx} =
          ask_choice(input, "mana", "Which mana color should you produce?", items, ctx, fallback)

        if Map.get(opts, :any_combination?, false) do
          {List.duplicate(picked, Map.get(opts, :amount, 1)), ctx}
        else
          {picked, ctx}
        end

      :choose_player ->
        items = opts |> Map.get(:players, []) |> Enum.map(&{&1, "Player #{&1}"})

        ask_choice(
          input,
          "player",
          "Which player should you choose for: #{prompt.message}?",
          items,
          ctx,
          fallback
        )

      :choose_option ->
        items = opts |> Map.get(:options, []) |> Enum.map(&{&1, to_string_label(&1)})
        ask_choice(input, "option", "Which option should you choose?", items, ctx, fallback)

      :choose_pile ->
        fu =
          opts
          |> Map.get(:face_up, [])
          |> Enum.map_join(", ", &StateFormatter.format_object(&1, false))

        fd_n = Map.get(opts, :face_down_count, "?")

        items = [
          {:face_up, "Face-up pile: #{fu}"},
          {:face_down, "Face-down pile (#{fd_n} hidden cards)"}
        ]

        ask_choice(input, "pile", "Which pile should you choose?", items, ctx, fallback)

      :choose_cast_plan ->
        items = opts |> Map.get(:plans, []) |> Enum.map(&{&1.id, inspect(&1)})
        ask_choice(input, "plan", "Which cast plan should you use?", items, ctx, fallback)

      :choose_additional_cost ->
        items =
          opts |> Map.get(:choices, []) |> Enum.map(&{&1.index, Map.get(&1, :label, inspect(&1))})

        ask_choice(
          input,
          "add_cost",
          "Which additional cost should you pay?",
          items,
          ctx,
          fallback
        )

      :choose_play_permission ->
        items = opts |> Map.get(:permissions, []) |> Enum.map(&{&1.id, inspect(&1)})
        ask_choice(input, "perm", "Which play permission should you use?", items, ctx, fallback)

      :choose_replacement ->
        items =
          opts
          |> Map.get(:candidates, [])
          |> Enum.map(&{&1.id, Map.get(&1, :description) || inspect(&1)})

        ask_choice(
          input,
          "repl",
          "Which replacement effect should apply first?",
          items,
          ctx,
          fallback
        )

      :choose_hybrid ->
        items = opts |> Map.get(:alternatives, []) |> Enum.map(&{&1, inspect(&1)})

        ask_choice(
          input,
          "hybrid",
          "Which hybrid mana option should you choose?",
          items,
          ctx,
          fallback
        )

      :choose_cast_from_exile ->
        cards = Map.get(opts, :cards, [])

        items =
          [{:done, "Stop casting from exile"}] ++
            Enum.map(cards, fn c ->
              {{:cast, card_id(c)}, "Cast " <> StateFormatter.format_object(c, false)}
            end)

        ask_choice(input, "exile_cast", "Cast an exiled card or finish?", items, ctx, fallback)

      :legend_rule ->
        items =
          opts
          |> Map.get(:candidates, [])
          |> Enum.map(&{card_id(&1), "Keep " <> describe_card(&1, proj)})

        ask_choice(
          input,
          "legend",
          "Which legendary permanent should you KEEP?",
          items,
          ctx,
          fallback
        )

      :choose_attach ->
        items = opts |> Map.get(:legal_targets, []) |> Enum.map(&{&1, describe_target(&1, proj)})
        ask_choice(input, "attach", "What should this attach to?", items, ctx, fallback)

      :choose_x ->
        min_x = Map.get(opts, :min, 0)
        mana = Preme.Projection.mana_summary(proj, proj.viewer_id)
        avail = mana.floating_plus_untapped_sources
        upper = min(Map.get(opts, :max) || max(min_x, avail), max(min_x, avail + 1))

        items =
          Enum.map(min_x..upper, fn x ->
            note =
              if x == 0, do: " (WARNING: X=0 may do nothing or kill a 0/0 creature)", else: ""

            {x, "X = #{x}#{note}"}
          end)

        ask_choice(
          input,
          "x_val",
          "Choose X (floating mana: #{mana.floating_total}, untapped mana sources: #{mana.untapped_sources}; estimate only — account for colored/fixed costs, multi-mana sources, restrictions, and discounts).",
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

        items = Enum.map(Enum.take(pool, @max_choice_options), &{&1, &1})
        ask_choice(input, "ctype", "Which creature type should you choose?", items, ctx, fallback)

      :choose_card_name ->
        looked = opts |> Map.get(:looked_hand, []) |> Enum.map(& &1.name)
        seen = Enum.map(proj.battlefield ++ proj.stack ++ proj.exile, & &1.name)

        pool =
          (looked ++ seen ++ Map.get(ctx, :deck_card_names, []))
          |> Enum.filter(&is_binary/1)
          |> Enum.uniq()
          |> Enum.take(@max_choice_options)

        if length(pool) < 2 do
          fallback.(ctx)
        else
          items = Enum.map(pool, &{&1, &1})
          ask_choice(input, "cname", "Which card name should you choose?", items, ctx, fallback)
        end

      # Family 3: Targets (1-of-N uses choice; multi-target uses parallel noul/score)
      :choose_targets ->
        answer_choose_targets(input, proj, opts, ctx, fallback)

      :choose_new_targets ->
        {keep?, ctx} =
          ask_noul(
            input,
            "keep_tgts",
            "Keep the current targets as-is (yes) or change them (no)?",
            ctx,
            fn c -> {true, c} end
          )

        if keep?, do: {:keep, ctx}, else: fallback.(ctx)

      # Family 4: Per-item parallel classification (1 batched call!)
      :declare_attackers ->
        answer_declare_attackers(input, proj, opts, ctx, fallback)

      :declare_blockers ->
        answer_declare_blockers(input, proj, opts, ctx, fallback)

      :scry ->
        answer_partition(
          input,
          proj,
          Map.get(opts, :cards, []),
          :top,
          :bottom,
          "Put this card on TOP of your library (yes) or BOTTOM (no)?",
          ctx,
          fallback
        )

      :surveil ->
        answer_partition(
          input,
          proj,
          Map.get(opts, :cards, []),
          :top,
          :graveyard,
          "Keep this card on TOP of your library (yes) or put it in your GRAVEYARD (no)?",
          ctx,
          fallback
        )

      :separate_piles ->
        answer_partition(
          input,
          proj,
          Map.get(opts, :cards, []),
          :face_up,
          :face_down,
          "Put this card in the FACE-UP pile (yes) or FACE-DOWN pile (no)?",
          ctx,
          fallback
        )

      # Family 5: Subset / K-of-N selection (parallel score -> top-K)
      kind when kind in [:discard, :cleanup_discard, :mulligan_bottom] ->
        cards = Map.get(opts, :hand, [])
        k = Map.get(opts, :count, 1)
        optional? = Map.get(opts, :optional?, false)

        if optional? do
          {do_it?, ctx} =
            ask_noul(
              input,
              "opt_disc",
              "Should you discard #{k} card(s) for this optional effect?",
              ctx,
              fn c -> {false, c} end
            )

          if do_it?,
            do:
              pick_k_by_score(
                input,
                proj,
                cards,
                k,
                k,
                "How willing are you to get rid of this card? (higher = discard/bottom it)",
                ctx,
                fallback
              ),
            else: {[], ctx}
        else
          pick_k_by_score(
            input,
            proj,
            cards,
            k,
            k,
            "How willing are you to get rid of this card? (higher = discard/bottom it)",
            ctx,
            fallback
          )
        end

      :sacrifice_objects ->
        cands = Map.get(opts, :candidates, [])
        min_k = Map.get(opts, :count) || Map.get(opts, :min, 1)
        max_k = Map.get(opts, :count) || Map.get(opts, :max, min_k)

        if Map.get(opts, :optional?, false) do
          {do_it?, ctx} =
            ask_noul(
              input,
              "opt_sac",
              "Should you sacrifice for this optional effect?",
              ctx,
              fn c -> {false, c} end
            )

          if do_it?,
            do:
              pick_k_by_score(
                input,
                proj,
                cands,
                min_k,
                max_k,
                "How expendable is this permanent to sacrifice? (higher = sacrifice it)",
                ctx,
                fallback
              ),
            else: {[], ctx}
        else
          pick_k_by_score(
            input,
            proj,
            cands,
            min_k,
            max_k,
            "How expendable is this permanent to sacrifice? (higher = sacrifice it)",
            ctx,
            fallback
          )
        end

      kind when kind in [:choose_objects, :search_library] ->
        cands = Map.get(opts, :candidates) || Map.get(opts, :cards, [])

        lib_by_id =
          opts |> Map.get(:library, []) |> Enum.filter(&is_map/1) |> Map.new(&{&1.object_id, &1})

        resolved =
          cands
          |> Enum.take(40)
          |> Enum.map(fn
            %{object_id: _} = c -> c
            oid when is_integer(oid) -> Map.get(lib_by_id, oid, oid)
          end)

        min_k = Map.get(opts, :min, 0)
        max_k = Map.get(opts, :max, length(cands))

        pick_k_by_score(
          input,
          proj,
          resolved,
          min_k,
          max_k,
          "How strongly do you want to choose this card for: #{prompt.message}?",
          ctx,
          fallback
        )

      :choose_modes ->
        answer_choose_modes(input, opts, ctx, fallback)

      # Family 6: Ordering & remaining rare prompts
      :order_triggers ->
        triggers = Map.get(opts, :triggers, [])
        ids = Map.get(opts, :trigger_ids, [])

        if length(ids) <= 1 do
          {ids, ctx}
        else
          items = Enum.zip(ids, Enum.map(triggers, &inspect/1))

          rank_by_score(
            input,
            items,
            "How early should this trigger be put on the stack (higher = resolves LATER)?",
            ctx,
            fallback
          )
        end

      kind when kind in [:order_library_cards, :order_graveyard_cards] ->
        cards = Map.get(opts, :cards, [])
        items = Enum.map(cards, &{card_id(&1), describe_card(&1, proj)})

        rank_by_score(
          input,
          items,
          "How close to the TOP should this card be placed?",
          ctx,
          fallback
        )

      _ ->
        fallback.(ctx)
    end
  end

  # --- Specialized prompt helpers ---

  defp answer_choose_targets(input, proj, opts, ctx, fallback) do
    legal = Map.get(opts, :legal_targets, [])
    min_t = Map.get(opts, :min_targets) || get_in(opts, [:spec, :min]) || 1
    max_t = Map.get(opts, :max_targets) || get_in(opts, [:spec, :max]) || min_t
    desc = get_in(opts, [:spec, :description]) || "target"

    cond do
      legal == [] ->
        {[], ctx}

      min_t == 1 and max_t == 1 ->
        items =
          legal |> Enum.take(@max_choice_options) |> Enum.map(&{&1, describe_target(&1, proj)})

        {picked, ctx} =
          ask_choice(
            input,
            "target",
            "Choose the best target (#{desc}). Remember: kill/damage opponent's threats, buff/protect your own.",
            items,
            ctx,
            fn c ->
              {[first | _], c2} = fallback.(c)
              {first, c2}
            end
          )

        {[picked], ctx}

      true ->
        items = legal |> Enum.take(40) |> Enum.map(&{&1, describe_target(&1, proj)})
        pick_targets_by_score(input, items, min_t, min(max_t, length(items)), desc, ctx, fallback)
    end
  end

  defp answer_choose_modes(input, opts, ctx, fallback) do
    legal = Map.get(opts, :legal_modes, [])
    modes = Map.get(opts, :modes, [])
    min_m = Map.get(opts, :min, 1)
    max_m = Map.get(opts, :max, 1)

    if min_m == 1 and max_m == 1 and legal != [] do
      mode_map =
        Map.new(modes, &{&1.id, Map.get(&1, :text) || Map.get(&1, :label) || inspect(&1)})

      items = Enum.map(legal, &{&1, Map.get(mode_map, &1, "Mode #{&1}")})

      {picked, ctx} =
        ask_choice(input, "mode", "Which mode is best?", items, ctx, fn c ->
          {[h | _], c2} = fallback.(c)
          {h, c2}
        end)

      {[picked], ctx}
    else
      fallback.(ctx)
    end
  end

  defp attack_target_keys(opts, aid) do
    Policy.attack_targets(opts, aid)
    |> Enum.with_index()
    |> Map.new(fn {target, idx} -> {"t#{idx}", target} end)
  end

  defp answer_declare_attackers(input, proj, opts, ctx, fallback) do
    candidates = Map.get(opts, :candidates, [])
    valid_targets = Map.get(opts, :valid_targets, [])

    if candidates == [] or valid_targets == [] do
      {%{}, ctx}
    else
      by_id = StateFormatter.index_objects(proj)

      questions =
        Map.new(candidates, fn aid ->
          label = StateFormatter.short_obj_label(Map.get(by_id, aid), aid)

          optional =
            if aid in Map.get(opts, :required_attackers, []),
              do: [],
              else: [{"stay", "Do not attack (keep #{label} back to block)"}]

          criteria =
            optional ++
              Enum.with_index(Policy.attack_targets(opts, aid), fn tgt, idx ->
                {"t#{idx}", "Attack #{describe_target(tgt, proj)} with #{label}"}
              end)

          {"atk_#{aid}",
           %{
             "type" => "choice",
             "instructions" =>
               "Should #{label} attack this combat? Attack when profitable or racing; hold back if opponent can profitably block and kill it.",
             "criteria" => Map.new(criteria)
           }}
        end)

      case call_api(input, questions, ctx) do
        {:ok, answers, ctx} ->
          {attackers, ctx} =
            Enum.reduce(candidates, {Policy.default_attacks([], opts), ctx}, fn aid, {acc, c} ->
              ans = Map.get(answers, "atk_#{aid}", %{})
              {key, c2} = sample_choice_answer(ans, c)

              case Map.fetch(attack_target_keys(opts, aid), key) do
                {:ok, tgt} -> {Map.put(acc, aid, tgt), c2}
                :error -> {acc, c2}
              end
            end)

          {attackers, ctx}

        {:error, ctx} ->
          fallback.(ctx)
      end
    end
  end

  defp answer_declare_blockers(input, proj, opts, ctx, fallback) do
    candidates = Map.get(opts, :candidates, [])
    attackers = Map.get(opts, :attackers, [])

    if candidates == [] or attackers == [] do
      {%{}, ctx}
    else
      by_id = StateFormatter.index_objects(proj)

      questions =
        Map.new(candidates, fn bid ->
          b_label = StateFormatter.short_obj_label(Map.get(by_id, bid), bid)

          criteria =
            [{"none", "Do not block with #{b_label}"}] ++
              Enum.map(attackers, fn aid ->
                a_label = StateFormatter.short_obj_label(Map.get(by_id, aid), aid)
                {"a_#{aid}", "Block #{a_label} with #{b_label}"}
              end)

          {"blk_#{bid}",
           %{
             "type" => "choice",
             "instructions" =>
               "Should #{b_label} block an attacker? Prefer profitable blocks, trades against bigger threats, or saving lethal life. Respect flying/evasion.",
             "criteria" => Map.new(criteria)
           }}
        end)

      case call_api(input, questions, ctx) do
        {:ok, answers, ctx} ->
          attacker_by_key = Map.new(attackers, &{"a_#{&1}", &1})

          {blocks, ctx} =
            Enum.reduce(candidates, {%{}, ctx}, fn bid, {acc, c} ->
              ans = Map.get(answers, "blk_#{bid}", %{})
              {key, c2} = sample_choice_answer(ans, c)

              case Map.fetch(attacker_by_key, key) do
                {:ok, aid} -> {Map.put(acc, bid, [aid]), c2}
                :error -> {acc, c2}
              end
            end)

          {blocks, ctx}

        {:error, ctx} ->
          fallback.(ctx)
      end
    end
  end

  defp answer_partition(input, proj, cards, yes_key, no_key, instruction, ctx, fallback) do
    if cards == [] do
      {%{yes_key => [], no_key => []}, ctx}
    else
      questions =
        Map.new(cards, fn c ->
          oid = card_id(c)

          {"c_#{oid}",
           %{"type" => "noul", "instructions" => "#{instruction} Card: #{describe_card(c, proj)}"}}
        end)

      case call_api(input, questions, ctx) do
        {:ok, answers, ctx} ->
          {yes_ids, no_ids} =
            Enum.split_with(Enum.map(cards, &card_id/1), fn oid ->
              get_in(answers, ["c_#{oid}", "noul"]) |> Kernel.||(0.5) >= 0.5
            end)

          {%{yes_key => yes_ids, no_key => no_ids}, ctx}

        {:error, ctx} ->
          fallback.(ctx)
      end
    end
  end

  defp pick_k_by_score(_input, _proj, [], _min_k, _max_k, _instruction, ctx, _fallback),
    do: {[], ctx}

  defp pick_k_by_score(input, proj, cards, min_k, max_k, instruction, ctx, fallback) do
    ids = Enum.map(cards, &card_id/1)

    if length(ids) <= min_k do
      {ids, ctx}
    else
      questions =
        Map.new(cards, fn c ->
          oid = card_id(c)

          {"c_#{oid}",
           %{
             "type" => "score",
             "instructions" => "#{instruction} Card: #{describe_card(c, proj)}",
             "criteria" => ["Strongly no", "Lean no", "Neutral", "Lean yes", "Strongly yes"]
           }}
        end)

      case call_api(input, questions, ctx) do
        {:ok, answers, ctx} ->
          scored =
            cards
            |> Enum.map(fn c ->
              oid = card_id(c)
              sc = get_in(answers, ["c_#{oid}", "score"]) || 2.0
              {oid, sc}
            end)
            |> Enum.sort_by(&(-elem(&1, 1)))

          want =
            if min_k == max_k do
              min_k
            else
              above = Enum.count(scored, fn {_oid, sc} -> sc >= 2.2 end)
              max(min_k, min(max_k, above))
            end

          {scored |> Enum.take(want) |> Enum.map(&elem(&1, 0)), ctx}

        {:error, ctx} ->
          fallback.(ctx)
      end
    end
  end

  defp pick_targets_by_score(input, items, min_k, max_k, desc, ctx, fallback) do
    questions =
      items
      |> Enum.with_index()
      |> Map.new(fn {{_tgt, label}, idx} ->
        {"t_#{idx}",
         %{
           "type" => "score",
           "instructions" => "How strongly should you target #{label} for (#{desc})?",
           "criteria" => ["Bad target", "Poor", "Neutral", "Good", "Best target"]
         }}
      end)

    case call_api(input, questions, ctx) do
      {:ok, answers, ctx} ->
        scored =
          items
          |> Enum.with_index()
          |> Enum.map(fn {{tgt, _label}, idx} ->
            {tgt, get_in(answers, ["t_#{idx}", "score"]) || 2.0}
          end)
          |> Enum.sort_by(&(-elem(&1, 1)))

        want =
          if min_k == max_k do
            min_k
          else
            above = Enum.count(scored, fn {_t, sc} -> sc >= 2.3 end)
            max(min_k, min(max_k, above))
          end

        {scored |> Enum.take(want) |> Enum.map(&elem(&1, 0)), ctx}

      {:error, ctx} ->
        fallback.(ctx)
    end
  end

  defp rank_by_score(_input, items, _instruction, ctx, _fallback) when length(items) <= 1 do
    {Enum.map(items, &elem(&1, 0)), ctx}
  end

  defp rank_by_score(input, items, instruction, ctx, fallback) do
    questions =
      items
      |> Enum.with_index()
      |> Map.new(fn {{_id, label}, idx} ->
        {"i_#{idx}",
         %{
           "type" => "score",
           "instructions" => "#{instruction} Item: #{label}",
           "criteria" => ["Lowest", "Low", "Medium", "High", "Highest"]
         }}
      end)

    case call_api(input, questions, ctx) do
      {:ok, answers, ctx} ->
        ordered =
          items
          |> Enum.with_index()
          |> Enum.sort_by(fn {_item, idx} -> -(get_in(answers, ["i_#{idx}", "score"]) || 2.0) end)
          |> Enum.map(fn {{id, _label}, _idx} -> id end)

        {ordered, ctx}

      {:error, ctx} ->
        fallback.(ctx)
    end
  end

  # --- Turn-level rules-anomaly screener ---

  @doc """
  Screens a turn transition in one batched `noul` request for three silent
  rules-anomaly signals: `:missed_trigger`, `:stat_or_life_anomaly`, and
  `:illegal_effect_or_target`.

  `before_text`, `after_text`, and `events_text` are interpolated into the
  request payload (callers pass formatted text for `events_text`). Returns
  `{:ok, scores_map, next_ctx}` with probabilities in `0.0..1.0` or
  `{:error, next_ctx}` on API failure.
  """
  @spec audit_turn(String.t(), String.t(), [map()], map()) ::
          {:ok, map(), map()} | {:error, map()}
  def audit_turn(before_text, after_text, events_text, ctx) do
    input =
      "BEFORE STATE:\n#{before_text}\n\n" <>
        "EVENTS THIS TURN:\n#{events_text}\n\n" <>
        "AFTER STATE:\n#{after_text}"

    questions = %{
      "missed_trigger" => %{
        "type" => "noul",
        "instructions" =>
          "Checking the exact Oracle texts in CARDS INVOLVED and BEFORE/AFTER states, did a permanent with a printed triggered ability clearly satisfy its exact trigger condition during these events without triggering or resolving?"
      },
      "stat_or_life_anomaly" => %{
        "type" => "noul",
        "instructions" =>
          "Accounting for ALL spells, pump effects, counters, and abilities listed in CARDS INVOLVED and EVENTS THIS TURN, is there an unexplained contradiction in life totals, combat damage, power/toughness, or zone transitions?"
      },
      "illegal_effect_or_target" => %{
        "type" => "noul",
        "instructions" =>
          "Distinguishing multiple copies of the same card by object_id (an older object_id attacking on the turn a new copy enters is legal), did a spell, ability, or block clearly violate a printed restriction (flying, hexproof, protection, summoning sickness, or target type)?"
      }
    }

    case call_api(input, questions, ctx) do
      {:ok, answers, next_ctx} ->
        scores = %{
          missed_trigger: get_in(answers, ["missed_trigger", "noul"]) || 0.0,
          stat_or_life_anomaly: get_in(answers, ["stat_or_life_anomaly", "noul"]) || 0.0,
          illegal_effect_or_target: get_in(answers, ["illegal_effect_or_target", "noul"]) || 0.0
        }

        {:ok, scores, next_ctx}

      {:error, next_ctx} ->
        {:error, next_ctx}
    end
  end

  # --- Core decisions API primitives ---

  defp ask_noul(input, qkey, instructions, ctx, fallback) do
    questions = %{qkey => %{"type" => "noul", "instructions" => instructions}}

    case call_api(input, questions, ctx) do
      {:ok, answers, ctx} ->
        p = get_in(answers, [qkey, "noul"]) || 0.5
        {p >= 0.5, ctx}

      {:error, ctx} ->
        fallback.(ctx)
    end
  end

  defp ask_choice(_input, _qkey, _instructions, [{only, _label}], ctx, _fallback), do: {only, ctx}

  defp ask_choice(_input, _qkey, _instructions, [], ctx, fallback), do: fallback.(ctx)

  defp ask_choice(input, qkey, instructions, items, ctx, fallback) do
    # Shuffle neutral key assignment (`o000`, `o001`, ...) so alphabetical
    # tie-breaking cannot introduce systematic positional bias.
    {shuffled_items, rng} = shuffle(items, ctx.rng)
    ctx = %{ctx | rng: rng}

    indexed =
      shuffled_items
      |> Enum.with_index()
      |> Enum.map(fn {{val, desc}, idx} ->
        key = "o" <> String.pad_leading(Integer.to_string(idx), 3, "0")
        {key, val, desc}
      end)

    criteria = Map.new(indexed, fn {k, _v, desc} -> {k, desc} end)
    by_key = Map.new(indexed, fn {k, v, _desc} -> {k, v} end)

    questions = %{
      qkey => %{
        "type" => "choice",
        "instructions" => instructions,
        "criteria" => criteria
      }
    }

    case call_api(input, questions, ctx) do
      {:ok, answers, ctx} ->
        ans = Map.get(answers, qkey, %{})
        {chosen_key, ctx} = sample_choice_answer(ans, ctx)

        case Map.fetch(by_key, chosen_key) do
          {:ok, val} -> {val, ctx}
          :error -> fallback.(ctx)
        end

      {:error, ctx} ->
        fallback.(ctx)
    end
  end

  defp sample_choice_answer(
         %{"probabilities" => probs} = ans,
         %{temperature: temp, rng: rng} = ctx
       )
       when is_map(probs) and map_size(probs) > 0 do
    if temp <= 0.05 do
      {Map.get(ans, "choice") || probs |> Enum.max_by(&elem(&1, 1)) |> elem(0), ctx}
    else
      # Power-temperature scaling over calibrated probabilities: p_i^(1/T)
      inv_t = 1.0 / temp

      weighted =
        Enum.map(probs, fn {k, p} ->
          w = :math.pow(max(p, 1.0e-6), inv_t)
          {k, w}
        end)

      total = Enum.reduce(weighted, 0.0, fn {_k, w}, acc -> acc + w end)
      {u, next_rng} = :rand.uniform_s(rng)
      target = u * total

      chosen =
        Enum.reduce_while(weighted, 0.0, fn {k, w}, acc ->
          next = acc + w
          if next >= target, do: {:halt, k}, else: {:cont, next}
        end)

      chosen = if is_binary(chosen), do: chosen, else: Map.get(ans, "choice")
      {chosen, %{ctx | rng: next_rng}}
    end
  end

  defp sample_choice_answer(ans, ctx), do: {Map.get(ans, "choice"), ctx}

  defp call_api(input, questions, ctx, attempt \\ 1) do
    {endpoint, payload, auth_header} =
      case Map.get(ctx, :backend, :gemini) do
        :jev ->
          {@jev_endpoint, %{"model" => ctx.model, "state" => input, "questions" => questions},
           {~c"authorization", String.to_charlist("Bearer " <> ctx.api_key)}}

        :gemini ->
          {@gemini_endpoint, %{"model" => ctx.model, "input" => input, "questions" => questions},
           {~c"x-goog-api-key", String.to_charlist(ctx.api_key)}}
      end

    body = JSON.encode!(payload)
    est_tokens = max(div(byte_size(body), 4), 100)
    pace_wait(ctx.pacer_pid, est_tokens)

    headers = [
      auth_header,
      {~c"content-type", ~c"application/json"},
      {~c"connection", ~c"close"}
    ]

    http_opts = [
      timeout: 15_000,
      connect_timeout: 6_000,
      ssl: [
        verify: :verify_peer,
        cacerts: :public_key.cacerts_get(),
        customize_hostname_check: [
          match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
        ]
      ]
    ]

    t0 = System.monotonic_time(:millisecond)

    case :httpc.request(:post, {endpoint, headers, ~c"application/json", body}, http_opts,
           body_format: :binary
         ) do
      {:ok, {{_ver, 200, _reason}, _resp_headers, resp_body}} ->
        dt = System.monotonic_time(:millisecond) - t0
        decoded = JSON.decode!(resp_body)
        usage = Map.get(decoded, "usage", %{})

        tokens =
          Map.get(usage, "total_input_tokens") || Map.get(usage, "input_tokens") || est_tokens

        out_tokens = Map.get(usage, "output_tokens", 0)
        pace_record(ctx.pacer_pid, tokens)
        ctx = record_call(ctx, tokens, out_tokens, dt)
        {:ok, Map.get(decoded, "answers", %{}), ctx}

      {:ok, {{_ver, 429, _reason}, resp_headers, resp_body}} when attempt < 6 ->
        sleep_ms = retry_after_ms(resp_headers, attempt)
        Process.sleep(sleep_ms)

        call_api(
          input,
          questions,
          bump_retry(ctx, {:http, 429, String.slice(to_string(resp_body), 0, 120)}),
          attempt + 1
        )

      {:ok, {{_ver, status, _reason}, _resp_headers, resp_body}}
      when status in [500, 502, 503, 504] and attempt < 4 ->
        Process.sleep(attempt * 1_000)

        call_api(
          input,
          questions,
          bump_retry(ctx, {:http, status, String.slice(to_string(resp_body), 0, 120)}),
          attempt + 1
        )

      {:ok, {{_ver, status, _reason}, _resp_headers, resp_body}} ->
        {:error, bump_api_error(ctx, {:http, status, String.slice(to_string(resp_body), 0, 120)})}

      {:error, reason} when attempt < 3 ->
        Process.sleep(attempt * 500)
        call_api(input, questions, bump_retry(ctx, {:transport, reason}), attempt + 1)

      {:error, reason} ->
        {:error, bump_api_error(ctx, {:transport, reason})}
    end
  end

  defp pace_wait(nil, _est_tokens), do: :ok

  defp pace_wait(pacer_pid, est_tokens) do
    wait_ms =
      Agent.get_and_update(pacer_pid, fn %{limit: limit, window: win} = st ->
        now = System.monotonic_time(:millisecond)
        cutoff = now - 60_500
        pruned = Enum.filter(win, fn {ts, _t} -> ts > cutoff end)
        used = Enum.reduce(pruned, 0, fn {_ts, t}, acc -> acc + t end)

        if used + est_tokens <= limit or pruned == [] do
          {0, %{st | window: pruned}}
        else
          {oldest_ts, _} = List.last(pruned)
          {max(oldest_ts + 60_500 - now, 250), %{st | window: pruned}}
        end
      end)

    if wait_ms > 0 do
      Process.sleep(min(wait_ms, 5_000))
      pace_wait(pacer_pid, est_tokens)
    else
      :ok
    end
  end

  defp pace_record(nil, _tokens), do: :ok

  defp pace_record(pacer_pid, tokens) do
    now = System.monotonic_time(:millisecond)

    Agent.update(pacer_pid, fn %{window: win} = st ->
      cutoff = now - 60_500
      pruned = Enum.filter(win, fn {ts, _t} -> ts > cutoff end)
      %{st | window: [{now, tokens} | pruned]}
    end)
  end

  defp retry_after_ms(resp_headers, attempt) do
    header_sec =
      Enum.find_value(resp_headers, fn {k, v} ->
        if String.downcase(to_string(k)) == "retry-after" do
          case Integer.parse(String.trim(to_string(v))) do
            {s, _} when s > 0 -> s
            _ -> nil
          end
        end
      end)

    if header_sec, do: header_sec * 1_000, else: min(attempt * 5_000, 20_000)
  end

  defp record_call(%{stats: s} = ctx, tokens, out_tokens, dt) do
    %{
      ctx
      | stats: %{
          s
          | api_calls: s.api_calls + 1,
            input_tokens: s.input_tokens + tokens,
            output_tokens: Map.get(s, :output_tokens, 0) + out_tokens,
            total_latency_ms: s.total_latency_ms + dt,
            latencies_ms: [dt | s.latencies_ms]
        }
    }
  end

  defp bump_retry(%{stats: s} = ctx, err),
    do: %{ctx | stats: %{s | retries: s.retries + 1, last_error: err}}

  defp bump_api_error(%{stats: s} = ctx, err),
    do: %{ctx | stats: %{s | api_errors: s.api_errors + 1, last_error: err}}

  defp bump_fallback(%{stats: s} = ctx), do: %{ctx | stats: %{s | fallbacks: s.fallbacks + 1}}

  defp card_id(%{object_id: oid}), do: oid
  defp card_id(oid) when is_integer(oid), do: oid

  defp describe_card(%{object_id: _} = card, _proj), do: StateFormatter.format_object(card, false)

  defp describe_card(oid, proj) when is_integer(oid) do
    case StateFormatter.find_object(proj, oid) do
      nil -> "Card ##{oid}"
      obj -> StateFormatter.format_object(obj, false)
    end
  end

  defp describe_target({:player, pid}, proj) do
    tag = if pid == proj.viewer_id, do: "YOU", else: "OPPONENT"
    life = get_in(proj.players, [pid, :life])
    "Player #{pid} (#{tag}, life=#{life})"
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

  defp to_string_label(v) when is_binary(v), do: v
  defp to_string_label(v) when is_atom(v), do: Atom.to_string(v)
  defp to_string_label(v), do: inspect(v)

  defp shuffle(list, rng) do
    {keyed, rng} =
      Enum.map_reduce(list, rng, fn item, r ->
        {k, r2} = :rand.uniform_s(r)
        {{k, item}, r2}
      end)

    {keyed |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1)), rng}
  end
end
