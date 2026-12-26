defmodule Preme.Playtest.Reproducer do
  @moduledoc """
  Classifies playtest findings, persists self-contained `.etf` + `.json`
  reproducer bundles, and deterministically replays saved bundles against
  `Preme.Engine` and `Preme.PaymentPlanner` with zero policy or model API calls.

  ## Bundle versions

    * **Version 2** — legacy bundles containing only `action_log` (completed
      `{player_id, action}` pairs, each expected to succeed).
    * **Version 3** — tuple-based `attempts` log (`{step_before, pid, action,
      expected_outcome}`) alongside `action_log`.
    * **Version 4** — structured `t:Preme.Playtest.Attempt.t/0` maps capturing
      step counters, prompt metadata, recovery links, source filters, and
      CR 734.1 cancellation rollbacks.
  """

  alias Preme.CardStore
  alias Preme.Engine
  alias Preme.Events
  alias Preme.Playtest.Attempt
  alias Preme.Playtest.Invariants

  alias Preme.Playtest.Session

  @doc """
  Classifies an attempt record, finding map, or finding-kind atom as
  `:engine_defect`, `:policy_mistake`, or `:unknown`.

  For structured attempt records, crashes and errors/cancellations on
  `confirmed_legal?: true` actions classify as `:engine_defect`, whereas
  rejected `:policy` prompt responses classify as `:policy_mistake`.
  """
  @spec classify_finding(map() | atom()) :: :engine_defect | :policy_mistake | :unknown
  def classify_finding(%{outcome: {:crash, _, _}}), do: :engine_defect

  def classify_finding(%{outcome: {kind, _}, confirmed_legal?: true})
      when kind in [:error, :cancelled], do: :engine_defect

  def classify_finding(%{outcome: {:error, _}, source: :policy, prompt_id: id})
      when not is_nil(id), do: :policy_mistake

  def classify_finding(%{kind: kind}), do: classify_finding(kind)

  def classify_finding(kind)
      when kind in [
             :engine_crash,
             :payment_planner_crash,
             :confirmed_legal_action_rejected,
             :confirmed_legal_action_cancelled,
             :invariant_violation,
             :cancellable_prompt_rejected_cancel,
             :concession_rolled_back,
             :dangling_attachment_at_priority,
             :dangling_zone_object_id,
             :dead_player_has_priority,
             :dead_player_prompted,
             :departure_crash,
             :duplicate_cast_spell_event,
             :duplicate_counter_event,
             :duplicate_move_zone_event,
             :duplicate_object_in_zones,
             :duplicate_resolve_ability_event,
             :duplicate_resolve_spell_event,
             :event_filter_contract_violation,
             :event_filter_crash,
             :gamestate_roundtrip_error,
             :gamestate_roundtrip_mismatch,
             :gamestate_serialization_crash,
             :layers_crash,
             :layers_nondeterministic,
             :life_change_event_mismatch,
             :live_player_concede_rejected,
             :omniscient_projection_crash,
             :orphan_state_object,
             :post_departure_cancel_rejected,
             :projection_contract_violation,
             :projection_crash,
             :rollback_crash,
             :rollback_state_leak,
             :hidden_card_leak,
             :shadow_confirmed_legal_cancelled,
             :shadow_confirmed_legal_rejected,
             :shadow_legal_action_crash,
             :shadow_mana_rollback_crash,
             :single_survivor_not_finished,
             :zone_field_mismatch
           ],
      do: :engine_defect

  def classify_finding(kind) when kind in [:invalid_prompt_answer, :illegal_policy_action],
    do: :policy_mistake

  def classify_finding(_), do: :unknown

  @doc """
  Persists a binary `.etf` replay bundle and a companion `.json` summary into
  `<out_dir>/findings/`, returning the written `.etf` file path.

  Selects bundle version `2`, `3`, or `4` based on the shape of
  `result[:attempts]`, storing decks by card name, `turn_order`, `seed`,
  `action_log`, `attempts`, `findings`, `audit_flags`, and `extra_meta`.
  """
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
      version:
        case Map.get(result, :attempts) do
          nil -> 2
          [first | _] when is_tuple(first) -> 3
          _ -> 4
        end,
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

    display =
      if length(Enum.uniq_by(turn_order, &to_string/1)) == length(turn_order),
        do: &to_string/1,
        else: &inspect/1

    summary_json = %{
      "seed" => result.seed,
      "turn_order" => Enum.map(turn_order, display),
      "status" => Atom.to_string(result.status),
      "outcome" => inspect(result.outcome),
      "turns" => result.turns,
      "steps" => result.steps,
      "etf_bundle" => Path.basename(etf_path),
      "decks" =>
        Map.new(deck_names, fn {pid, list} -> {display.(pid), Enum.frequencies(list)} end),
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
            "scores" => Map.new(af.scores, fn {k, v} -> {display.(k), v} end),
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
  Deterministically replays a saved `.etf` bundle directly against
  `Preme.Engine` and `Preme.PaymentPlanner` with zero model calls.

  Verifies `meta.card_store_digest` when present, validates attempt-log
  completeness for bundle versions 2–4, checks `Preme.Playtest.Invariants`
  (with `probe_rollback?: true`) after each completed step, and runs shadow
  legal-action probes at the target step when replaying a `shadow_*` finding.

  Returns:

    * `{:reproduced, details}` — the primary recorded finding recurred at its
      exact step, action, and metadata.
    * `{:clean, steps}` — the full bundle replayed cleanly with no target
      finding and matching final turn/outcome.
    * `{:error, reason}` — the card store digest mismatched, the bundle history
      was incomplete, or replay diverged from recorded outcomes or findings.
  """
  @spec verify_bundle(Path.t(), CardStore.t()) ::
          {:reproduced, term()} | {:clean, non_neg_integer()} | {:error, term()}
  def verify_bundle(etf_path, %CardStore{} = store) do
    bundle = etf_path |> File.read!() |> :erlang.binary_to_term()
    turn_order = Map.get(bundle, :turn_order, [:p1, :p2])

    digest = get_in(bundle, [:meta, :card_store_digest])

    if digest && digest != CardStore.snapshot_digest(store) do
      {:error, {:diverged, :card_store_digest}}
    else
      verify(bundle, store, turn_order)
    end
  end

  defp verify(bundle, store, turn_order) do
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
      |> Enum.reduce_while({state, Session.new()}, fn {{before, pid, action, expected}, index},
                                                      {current, session} ->
        step = session.step

        if before != step do
          {:halt, {:error, {:incomplete, index, step}}}
        else
          check_attempt(current, session, pid, action, expected, index, target, opts)
        end
      end)
      |> finish(bundle, target)
    end
  end

  defp attempts(%{version: 4, attempts: log, action_log: actions}) when is_list(log) do
    completed =
      for %{player_id: p, action: a, outcome: o} <- log,
          o == :ok or match?({:cancelled, _}, o),
          do: {p, a}

    if completed == actions and
         Enum.all?(
           log,
           &match?(%{step_before: _, player_id: _, action: _, outcome: o} when o != :started, &1)
         ) do
      {:ok, Enum.map(log, &{&1.step_before, &1.player_id, &1.action, &1})}
    else
      {:error, {:incomplete, :attempts}}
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

  defp finish({%Preme.GameState{} = state, %{step: step}}, bundle, target) do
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

  defp check_attempt(state, session, pid, action, expected, index, target, opts) do
    step = session.step
    shadow = shadow_findings(state, step, pid, target, opts)

    if shadow != [] do
      finding_result(shadow, target, index)
    else
      opts = if is_map(expected), do: Attempt.replay_opts(expected, opts), else: opts

      {result, record, session} = Session.run(session, state, pid, action, opts)
      structured = is_map(expected)
      actual = if structured, do: record.outcome, else: Attempt.outcome(result)

      keys = [
        :attempt_index,
        :step_before,
        :step_after,
        :prompt_id,
        :prompt_kind,
        :recovery_of,
        :outcome
      ]

      mismatch =
        if structured do
          Map.take(expected, keys) != Map.take(record, keys) or
            Map.get(expected, :expected_prompt_id) != Map.get(record, :expected_prompt_id) or
            Map.get(expected, :expected_prompt_kind) != Map.get(record, :expected_prompt_kind)
        else
          actual != expected
        end

      same_action? = match?(%{step: ^step, meta: %{player: ^pid, action: ^action}}, target)

      cond do
        mismatch ->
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
             else: {:cont, {state, session}}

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
              [] -> {:cont, {next, session}}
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

  # Only trigger shadow legal-action probing on the exact step recorded for a
  # `shadow_*` finding so replay stays deterministic and fast.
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
