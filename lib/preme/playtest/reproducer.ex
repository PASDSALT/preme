defmodule Preme.Playtest.Reproducer do
  @moduledoc """
  Saves and deterministically replays zero-API reproducer bundles for any
  engine crash, `PaymentPlanner` crash, invariant violation, or high-confidence
  rules-audit flag discovered during playtesting.
  """

  alias Preme.CardStore
  alias Preme.Engine
  alias Preme.Events
  alias Preme.Playtest.Attempt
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

    turn_order =
      Map.get(result, :turn_order) || Map.get(extra_meta, :turn_order) ||
        Enum.sort(Map.keys(decks))

    bundle = %{
      version: if(Map.has_key?(result, :attempts), do: 3, else: 2),
      attempts: Map.get(result, :attempts),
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
  original finding recurs at the recorded position. Incomplete and divergent
  histories are errors. Version 2 has only the completed action log.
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
      target = List.first(Map.get(bundle, :findings, []))
      opts = [card_store: store]

      case Attempt.new_game(store, decks, turn_order, bundle.seed) do
        {:awaiting_input, _, _, state, _} ->
          replay(state, bundle, target, opts)

        {:ok, state, _} ->
          replay(state, bundle, target, opts)

        {:error, reason} ->
          if bundle.outcome == {:new_game_error, reason},
            do: {:reproduced, bundle.outcome},
            else: {:error, {:diverged, :new_game, reason}}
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

  defp replay(state, bundle, target, opts) do
    with {:ok, attempts} <- attempts(bundle) do
      attempts
      |> Enum.with_index(1)
      |> Enum.reduce_while({state, 0}, fn {{before, pid, action, expected}, index},
                                          {current, step} ->
        if before != step do
          {:halt, {:error, {:incomplete, index, step}}}
        else
          check_attempt(current, step, pid, action, expected, index, target, opts)
        end
      end)
      |> finish(bundle, target)
    end
  end

  defp attempts(%{version: 3, attempts: log, action_log: actions}) when is_list(log) do
    if for({_, pid, action, :ok} <- log, do: {pid, action}) == actions,
      do: {:ok, log},
      else: {:error, {:incomplete, :action_log}}
  end

  defp attempts(%{version: 2, action_log: log}) do
    {:ok, Enum.with_index(log, fn {pid, action}, step -> {step, pid, action, :ok} end)}
  end

  defp attempts(_), do: {:error, {:incomplete, :attempts}}

  defp finish({%Preme.GameState{} = state, step}, bundle, target) do
    cond do
      step != Map.get(bundle, :steps, step) ->
        {:error, {:incomplete, step}}

      bundle.status == :crashed ->
        {:error, {:incomplete, :crash}}

      target != nil ->
        {:error, {:diverged, :missing_finding, target.kind, target.step}}

      bundle.status == :finished and state.status != :finished ->
        {:error, {:incomplete, :unfinished_game}}

      state.status == :finished and
          (bundle.status != :finished or state.outcome != bundle.outcome) ->
        {:error, {:diverged, :outcome, bundle.outcome, state.outcome}}

      Map.get(bundle, :turns, state.turn_number) != state.turn_number ->
        {:error, {:diverged, :turn, bundle.turns, state.turn_number}}

      true ->
        {:clean, step}
    end
  end

  defp finish(result, _, _), do: result

  defp check_attempt(state, step, pid, action, expected, index, target, opts) do
    shadow = shadow_findings(state, step, pid, target, opts)

    if shadow != [] do
      finding_result(shadow, target, index)
    else
      result = Attempt.run(state, pid, action, opts)
      actual = Attempt.outcome(result)
      same_action? = match?(%{step: ^step, meta: %{player: ^pid, action: ^action}}, target)

      cond do
        actual != expected ->
          {:halt, {:error, {:diverged, index, expected, actual}}}

        match?({:crash, _, _}, actual) ->
          if same_action? and target.kind == Attempt.crash_kind(action) and
               target.meta.exception == elem(actual, 1),
             do: {:halt, {:reproduced, {target.kind, index, step, pid, action, actual}}},
             else: {:halt, {:error, {:diverged, index, actual}}}

        match?({:error, _}, actual) ->
          if same_action? and target.kind == :confirmed_legal_action_rejected and
               target.meta.reason == elem(actual, 1) and confirmed?(state, pid, action),
             do: {:halt, {:reproduced, {target.kind, index, step, pid, action}}},
             else: {:cont, {state, step}}

        true ->
          {:ok, next, events} = result

          if same_action? and target.kind == :confirmed_legal_action_cancelled and
               Events.cancelled?(events) and confirmed?(state, pid, action) do
            {:halt, {:reproduced, {target.kind, index, step, pid, action}}}
          else
            case Invariants.check_transition(state, next, events, step + 1,
                   probe_rollback?: true,
                   engine_opts: opts
                 ) do
              [] -> {:cont, {next, step + 1}}
              findings -> finding_result(findings, target, index)
            end
          end
      end
    end
  end

  defp confirmed?(state, pid, action) do
    {legal, stats} = Engine.legal_actions_with_stats(state, pid)
    Attempt.confirmed?(action, legal, stats)
  end

  defp finding_result(findings, target, index) do
    if target &&
         Enum.any?(
           findings,
           &(&1.kind == target.kind and &1.step == target.step and &1.meta == target.meta)
         ),
       do: {:halt, {:reproduced, {target.kind, index, target.step, findings}}},
       else: {:halt, {:error, {:diverged, index, findings}}}
  end

  defp shadow_findings(state, step, pid, %{step: step, kind: kind}, opts) do
    if String.starts_with?(Atom.to_string(kind), "shadow_") and state.status == :in_progress and
         is_nil(state.pending_prompt) and state.priority_player_id == pid do
      {legal, stats} = Engine.legal_actions_with_stats(state, pid)
      Invariants.check_shadow_legal_actions(state, pid, legal, stats.unsure_actions, step, opts)
    else
      []
    end
  end

  defp shadow_findings(_, _, _, _, _), do: []
end
