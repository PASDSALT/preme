defmodule Preme.Playtest.Reproducer do
  @moduledoc """
  Saves and deterministically replays zero-API reproducer bundles for any
  engine crash, `PaymentPlanner` crash, invariant violation, or high-confidence
  rules-audit flag discovered during playtesting.
  """

  alias Preme.CardStore
  alias Preme.Engine
  alias Preme.PaymentPlanner
  alias Preme.Playtest.Invariants

  @spec save_bundle(Path.t(), map(), map(), map()) :: Path.t()
  def save_bundle(out_dir, decks, result, extra_meta \\ %{}) do
    findings_dir = Path.join(out_dir, "findings")
    File.mkdir_p!(findings_dir)

    primary_kind =
      case result.findings do
        [first | _] -> Atom.to_string(first.kind)
        [] -> if(result.audit_flags != [], do: "audit_flag", else: Atom.to_string(result.status))
      end

    base = "seed_#{result.seed}_t#{result.turns}_s#{result.steps}_#{primary_kind}"
    etf_path = Path.join(findings_dir, base <> ".etf")
    json_path = Path.join(findings_dir, base <> ".json")

    deck_names =
      Map.new(decks, fn {pid, cards} -> {pid, Enum.map(cards, & &1.name)} end)

    turn_order = Map.get(extra_meta, :turn_order) || Enum.sort(Map.keys(decks))

    bundle = %{
      version: 2,
      seed: result.seed,
      turn_order: turn_order,
      deck_names: deck_names,
      action_log: result.action_log,
      status: result.status,
      outcome: result.outcome,
      turns: result.turns,
      steps: result.steps,
      findings: result.findings,
      audit_flags: result.audit_flags,
      meta: extra_meta
    }

    File.write!(etf_path, :erlang.term_to_binary(bundle))

    summary_json = %{
      "seed" => result.seed,
      "turn_order" => Enum.map(turn_order, &Atom.to_string/1),
      "status" => Atom.to_string(result.status),
      "outcome" => inspect(result.outcome),
      "turns" => result.turns,
      "steps" => result.steps,
      "etf_bundle" => Path.basename(etf_path),
      "decks" =>
        Map.new(deck_names, fn {pid, list} -> {Atom.to_string(pid), Enum.frequencies(list)} end),
      "findings" =>
        Enum.map(result.findings, fn f ->
          %{
            "kind" => Atom.to_string(f.kind),
            "step" => f.step,
            "turn" => f.turn,
            "detail" => f.detail,
            "meta" => inspect(f.meta, limit: 20)
          }
        end),
      "audit_flags" =>
        Enum.map(result.audit_flags, fn af ->
          %{
            "turn" => af.turn,
            "scores" => Map.new(af.scores, fn {k, v} -> {Atom.to_string(k), v} end),
            "events_count" => af.events_count,
            "snippet" => Map.get(af, :snippet, "")
          }
        end),
      "transcript_tail" => Enum.take(result.transcript, -30)
    }

    File.write!(json_path, JSON.encode!(summary_json))
    etf_path
  end

  @doc """
  Deterministically replays a saved `.etf` bundle directly against `Preme.Engine`
  and `Preme.PaymentPlanner` with zero model calls, returning `:reproduced` if an
  error/crash/finding triggers again or `:clean` if it passes cleanly.
  """
  @spec verify_bundle(Path.t(), CardStore.t()) ::
          {:reproduced, term()} | {:clean, non_neg_integer()} | {:error, term()}
  def verify_bundle(etf_path, %CardStore{} = store) do
    bundle = etf_path |> File.read!() |> :erlang.binary_to_term()
    turn_order = Map.get(bundle, :turn_order, [:p1, :p2])

    resolved =
      Enum.reduce_while(turn_order, {:ok, %{}}, fn pid, {:ok, acc} ->
        case resolve_deck(Map.fetch!(bundle.deck_names, pid), store) do
          {:ok, cards} -> {:cont, {:ok, Map.put(acc, pid, cards)}}
          err -> {:halt, err}
        end
      end)

    with {:ok, decks} <- resolved do
      player_names =
        Map.new(turn_order, fn pid -> {pid, pid |> Atom.to_string() |> String.upcase()} end)

      spec = %{
        turn_order: turn_order,
        decks: decks,
        seed: bundle.seed,
        player_names: player_names,
        predefined_tokens: CardStore.predefined_tokens(store)
      }

      needs_shadow_legal? =
        Enum.any?(Map.get(bundle, :findings, []), fn f ->
          f.kind |> Atom.to_string() |> String.starts_with?("shadow_")
        end)

      case Engine.new_game(spec) do
        {:awaiting_input, _, _, state, _} ->
          replay_actions(state, bundle.action_log, [card_store: store], 0, needs_shadow_legal?)

        {:ok, state, _} ->
          replay_actions(state, bundle.action_log, [card_store: store], 0, needs_shadow_legal?)

        {:error, reason} ->
          {:reproduced, {:new_game_error, reason}}
      end
    end
  end

  defp resolve_deck(names, store) do
    Enum.reduce_while(names, {:ok, []}, fn name, {:ok, acc} ->
      case CardStore.fetch_by_name(store, name) do
        {:ok, defn} -> {:cont, {:ok, [defn | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      err -> err
    end
  end

  defp replay_actions(_state, [], _opts, step, _shadow?), do: {:clean, step}

  defp replay_actions(state, [{pid, action} | rest], engine_opts, step, shadow?) do
    next_step = step + 1

    shadow_findings =
      if shadow? and state.status == :in_progress and is_nil(state.pending_prompt) and
           state.priority_player_id == pid do
        {legal, stats} = Engine.legal_actions_with_stats(state, pid)

        Invariants.check_shadow_legal_actions(
          state,
          pid,
          legal,
          stats.unsure_actions,
          step,
          engine_opts
        )
      else
        []
      end

    if shadow_findings != [] do
      {:reproduced, {:shadow_legal_invariants, step, shadow_findings}}
    else
      res =
        try do
          case action do
            :auto_pay_mana ->
              PaymentPlanner.auto_pay(state, pid, sources: :auto)

            :auto_pay_all_sources ->
              PaymentPlanner.auto_pay(state, pid, sources: :all_sources)

            :auto_pay_optional ->
              PaymentPlanner.auto_pay(state, pid, sources: :all_sources)

            _ ->
              Engine.handle_action(state, pid, action, engine_opts)
          end
        rescue
          e -> {:crash, next_step, pid, action, e, Exception.format_stacktrace(__STACKTRACE__)}
        end

      case res do
        {:ok, next_state, events} ->
          case Invariants.check_transition(state, next_state, events, next_step,
                 probe_rollback?: true,
                 engine_opts: engine_opts
               ) do
            [] -> replay_actions(next_state, rest, engine_opts, next_step, shadow?)
            findings -> {:reproduced, {:invariants, next_step, findings}}
          end

        {:awaiting_input, _, _, next_state, events} ->
          case Invariants.check_transition(state, next_state, events, next_step,
                 probe_rollback?: true,
                 engine_opts: engine_opts
               ) do
            [] -> replay_actions(next_state, rest, engine_opts, next_step, shadow?)
            findings -> {:reproduced, {:invariants, next_step, findings}}
          end

        {:error, reason} ->
          {:reproduced, {:engine_error, next_step, pid, action, reason}}

        {:crash, s, p, a, e, st} ->
          {:reproduced, {:crash, s, p, a, Exception.message(e), st}}
      end
    end
  end
end
