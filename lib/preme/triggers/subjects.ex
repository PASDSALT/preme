defmodule Preme.Triggers.Subjects do
  @moduledoc """
  Trigger ability filtering and resolved-subject projection (CR 603.2,
  CR 603.10, CR 702.29, CR 702.78, CR 702.153, CR 702.154).

  Called by `Preme.Triggers.Collection` and `Preme.Triggers.Deferred` via
  `matching_subjects/7`. Bridges raw occurrence extraction in
  `Preme.Triggers.Occurrences` with ability-level filtering and payload
  rewriting:

    * Handles keyword abilities gated on per-instance optional cost payments
      (`entry_copy_cost` for squad/offspring, `copy_cost` for conspire/casualty,
      and `:enlist`).
    * Expands multi-arm matchers for the active observation pass (`look_back?`)
      and enforces `first_time_each_turn?`, `:during`, `:caster`,
      `:source_controller`, `:sacrificer`, `:counter_kind`, `:other_card?`,
      `:other_filter`, and general object/player filters.
    * Resolves the triggering subject exposed to `Preme.Triggers.Queue` and
      effect evaluation (for example, remapping `:becomes_targeted` to the
      targeting stack object, `:combat_pair` to the secondary combatant or
      damaged creature, and `%CounterBatch{}` to the selected counter placement).
  """
  alias Preme.Characteristics
  alias Preme.CombatState
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.Predicate
  alias Preme.Triggers.CounterBatch
  alias Preme.Triggers.Occurrences
  alias Preme.TurnHistory
  import Preme.Triggers.Observation, only: [expand_matchers_for_pass: 2]

  @doc """
  Matches triggered ability `ab` on observer `source_oid` (controlled by `ctrl`)
  against `event` on the `scan_state` / `chars_map` board for the current pass
  (`look_back?`).

  Returns a list of `{triggering_subject_ref, triggering_payload}` tuples — one
  per surviving trigger occurrence — ready for condition evaluation and
  queueing in `Preme.Triggers.Queue`.
  """
  # CR 702.157a / CR 702.175a: Paid entry-copy triggers (squad, offspring).
  # Tokens and later zone changes carry no entry_copy_payments record.
  def matching_subjects(
        %{entry_copy_cost: _, id: id},
        %Events.MoveZone{to: :battlefield, new_object_id: oid} = event,
        false,
        oid,
        _ctrl,
        _state,
        _chars_map
      ) do
    payments = Events.MoveZone.meta(event, :entry_copy_payments, %{})
    if Map.get(payments, id, 0) > 0, do: [{{:object, oid}, event}], else: []
  end

  # Catch-all prevents unpaid or non-MoveZone entries (such as token copies)
  # from falling through to the generic `:enters_battlefield` matcher.
  def matching_subjects(%{entry_copy_cost: _}, _, _, _, _, _, _), do: []

  # CR 702.78b / CR 702.153b: Paid cast-copy triggers (conspire, casualty).
  # Another instance on the same spell may have been paid, so verify both
  # the spell object ID and this specific trigger ID.
  def matching_subjects(
        %{copy_cost: _, id: id},
        %Events.CastSpell{object_id: oid} = event,
        false,
        oid,
        _ctrl,
        state,
        _chars_map
      ) do
    paid = Map.get(state.objects[oid].stack_data, :paid_copy_triggers, [])
    if id in paid, do: [{{:object, oid}, event}], else: []
  end

  # CR 702.154d: Enlist cost belongs to a specific keyword instance; expose the
  # enlisted helper creature paid for `{source_oid, id}` as the triggering subject.
  def matching_subjects(
        %{event: :enlist, id: id},
        %Events.DeclareAttackers{enlisted: paid} = event,
        false,
        source_oid,
        _ctrl,
        _scan_state,
        _chars_map
      ) do
    case Map.fetch(paid, {source_oid, id}) do
      {:ok, helper} -> [{{:object, helper}, event}]
      :error -> []
    end
  end

  def matching_subjects(
        %{event: matcher} = ab,
        event,
        look_back?,
        source_oid,
        ctrl,
        scan_state,
        chars_map
      ) do
    ctx = %{
      ab: ab,
      filter: Map.get(ab, :filter, :self),
      event: event,
      source_oid: source_oid,
      ctrl: ctrl,
      scan_state: scan_state,
      chars_map: chars_map
    }

    # `Damage.extract_subjects/3` reads `ctrl` from `ctx` to check `:opponent` hits;
    # all other domains expect `scan_state`.
    matcher
    |> expand_matchers_for_pass(look_back?)
    |> Occurrences.select(
      event,
      if(is_struct(event, Events.DealDamage), do: ctx, else: scan_state)
    )
    |> Enum.flat_map(fn {subject, payload} = match ->
      if first_time_ok?(ab, payload, subject, scan_state),
        do: match_extracted_subject(match, ctx),
        else: []
    end)
  end

  # --- Event-specific filtering and subject projection ---

  # Expose the targeting spell or ability on `:stack` as the triggering subject.
  defp match_extracted_subject(
         {subject_ref,
          %Events.BecomesTargeted{stack_object_id: stack_oid, controller_id: src_ctrl} = sub_ev},
         %{ab: ab, ctrl: ctrl} = ctx
       ) do
    if source_controller_matches?(Map.get(ab, :source_controller), src_ctrl, ctrl) and
         subject_matches_common?(subject_ref, ctx) do
      [{{:object, stack_oid}, sub_ev}]
    else
      []
    end
  end

  # Filter on the discarding player, then expose the discarded card's destination OID when known.
  defp match_extracted_subject(
         {subject_ref, %Events.DiscardCard{new_object_id: new_oid, entity_id: eid} = sub_ev},
         %{ab: ab, source_oid: source_oid, scan_state: scan_state} = ctx
       ) do
    if other_card_ok?(ab, eid, source_oid, scan_state) and
         subject_matches_common?(subject_ref, ctx) do
      trig_subj = if is_integer(new_oid), do: {:object, new_oid}, else: subject_ref
      [{trig_subj, sub_ev}]
    else
      []
    end
  end

  # CR 702.29a: "When you cycle this card" — check `entity_id` in addition to
  # `new_object_id` so replacement effects moving the cycled card still match.
  defp match_extracted_subject(
         {{:player, pid}, %Events.CardCycled{new_object_id: new_oid, entity_id: eid} = sub_ev},
         %{ab: ab, filter: :self, source_oid: source_oid, ctrl: ctrl, scan_state: scan_state}
       ) do
    same_card? =
      new_oid == source_oid or
        match?(%{entity_id: ^eid}, Map.get(scan_state.objects, source_oid))

    if pid == ctrl and same_card? and
         during_matches?(Map.get(ab, :during), scan_state.active_player_id, ctrl) do
      [{{:object, source_oid}, sub_ev}]
    else
      []
    end
  end

  defp match_extracted_subject(
         {subject_ref, %Events.CardCycled{new_object_id: new_oid, entity_id: eid} = sub_ev},
         %{ab: ab, source_oid: source_oid, scan_state: scan_state} = ctx
       ) do
    if other_card_ok?(ab, eid, source_oid, scan_state) and
         subject_matches_common?(subject_ref, ctx) do
      trig_subj = if is_integer(new_oid), do: {:object, new_oid}, else: subject_ref
      [{trig_subj, sub_ev}]
    else
      []
    end
  end

  defp match_extracted_subject(
         {subject_ref, %Events.CastSpell{player_id: caster_pid} = sub_ev},
         %{ab: ab, ctrl: ctrl} = ctx
       ) do
    if caster_matches?(Map.get(ab, :caster), caster_pid, ctrl) and
         subject_matches_common?(subject_ref, ctx) do
      [{subject_ref, sub_ev}]
    else
      []
    end
  end

  # Replace the simultaneous `%CounterBatch{}` with the selected matching placement.
  defp match_extracted_subject(
         {subject_ref, %CounterBatch{} = batch},
         %{ab: ab, ctrl: ctrl, chars_map: chars_map} = ctx
       ) do
    with %{} = placement <- CounterBatch.select(batch, ab, ctrl, chars_map),
         true <- subject_matches_common?(subject_ref, ctx) do
      [{subject_ref, placement}]
    else
      _ -> []
    end
  end

  # Two-object pairs (`:blocks_creature`, `:becomes_blocked_by`, and damage to a creature):
  # match `actor_oid` against `filter`, `other_oid` against `other_filter`, and expose `other_oid`.
  defp match_extracted_subject(
         {{:combat_pair, actor_oid, other_oid}, sub_ev},
         %{
           ab: ab,
           ctrl: ctrl,
           source_oid: source_oid,
           scan_state: scan_state,
           chars_map: chars_map
         } =
           ctx
       ) do
    creature = {:and, [:permanent, {:type, :creature}]}
    # Damage-to-creature triggers still require a creature even when an extra
    # restriction (such as another permanent you control) is specified.
    other_filter =
      case {sub_ev, Map.fetch(ab, :other_filter)} do
        {%Events.DealDamage{}, {:ok, pred}} -> {:and, [creature, pred]}
        {_, {:ok, pred}} -> pred
        _ -> creature
      end

    other_matches? =
      case {Map.get(scan_state.objects, other_oid), Map.get(chars_map, other_oid)} do
        {%GameObject{} = other_obj, %Characteristics{} = other_chars} ->
          pred_ctx =
            Predicate.context_for_object(other_obj, %{
              controller_id: ctrl,
              source_object_id: source_oid
            })

          Predicate.matches_object?(other_chars, Predicate.normalize(other_filter), pred_ctx)

        _ ->
          false
      end

    if other_matches? and subject_matches_common?({:object, actor_oid}, ctx) do
      [{{:object, other_oid}, sub_ev}]
    else
      []
    end
  end

  defp match_extracted_subject(
         {subject_ref, %Events.AddPlayerCounter{kind: kind} = sub_ev},
         %{ab: ab} = ctx
       ) do
    if counter_kind_matches?(Map.get(ab, :counter_kind), kind) and
         subject_matches_common?(subject_ref, ctx) do
      [{subject_ref, sub_ev}]
    else
      []
    end
  end

  # CR 603.2c: Fire once per sacrificer batch if at least one sacrificed permanent matches.
  defp match_extracted_subject(
         {{:sacrificed_batch, sac_pid, oids}, %{events: [first_ev | _]}},
         %{ab: ab, ctrl: ctrl} = ctx
       ) do
    if sacrificer_matches?(Map.get(ab, :sacrificer), sac_pid, ctrl) and
         Enum.any?(oids, &subject_matches_common?({:object, &1}, ctx)) do
      [{{:player, sac_pid}, first_ev}]
    else
      []
    end
  end

  defp match_extracted_subject(
         {{:object, old_oid} = subject_ref, %Events.MoveZone{reason: :sacrifice} = sub_ev},
         %{
           ab: %{sacrificer: sac_req},
           ctrl: ctrl,
           chars_map: chars_map
         } =
           ctx
       )
       when not is_nil(sac_req) do
    sac_pid =
      case Map.get(chars_map, old_oid) do
        %{controller_id: c} -> c
        _ -> nil
      end

    if sacrificer_matches?(sac_req, sac_pid, ctrl) and
         subject_matches_common?(subject_ref, ctx) do
      [{subject_ref, sub_ev}]
    else
      []
    end
  end

  defp match_extracted_subject({subject_ref, sub_ev}, ctx) do
    if subject_matches_common?(subject_ref, ctx) do
      [{subject_ref, sub_ev}]
    else
      []
    end
  end

  # --- Common qualifier and predicate checks ---

  defp subject_matches_common?(subject_ref, ctx) do
    during_matches?(Map.get(ctx.ab, :during), ctx.scan_state.active_player_id, ctx.ctrl) and
      matches_filter?(ctx.filter, subject_ref, ctx)
  end

  defp counter_kind_matches?(nil, _kind), do: true
  defp counter_kind_matches?(:any, _kind), do: true
  defp counter_kind_matches?(req, kind), do: req == kind

  defp caster_matches?(nil, _caster_pid, _ctrl), do: true
  defp caster_matches?(:any, _caster_pid, _ctrl), do: true
  defp caster_matches?(:you, caster_pid, ctrl), do: caster_pid == ctrl
  defp caster_matches?(:opponent, caster_pid, ctrl), do: caster_pid != ctrl

  defp sacrificer_matches?(nil, _sac_pid, _ctrl), do: true
  defp sacrificer_matches?(:any, _sac_pid, _ctrl), do: true
  defp sacrificer_matches?(:controller, sac_pid, ctrl), do: sac_pid == ctrl
  defp sacrificer_matches?(:you, sac_pid, ctrl), do: sac_pid == ctrl
  defp sacrificer_matches?(:opponent, sac_pid, ctrl), do: not is_nil(sac_pid) and sac_pid != ctrl

  defp during_matches?(nil, _active_pid, _ctrl), do: true
  defp during_matches?(:your_turn, active_pid, ctrl), do: active_pid == ctrl
  defp during_matches?(:opponents_turn, active_pid, ctrl), do: active_pid != ctrl

  defp first_time_ok?(
         %{first_time_each_turn?: true},
         %Events.DeclareAttackers{},
         {:object, att_oid},
         scan_state
       ) do
    TurnHistory.attack_count(scan_state.turn_history, att_oid) == 1
  end

  defp first_time_ok?(
         %{first_time_each_turn?: true},
         %Events.LifeChange{gain_number: gn},
         {:player, _pid},
         _scan_state
       ) do
    gn == 1
  end

  defp first_time_ok?(
         %{first_time_each_turn?: true},
         %Events.CardCycled{cycle_number: cn},
         {:player, _pid},
         _scan_state
       ) do
    cn == 1
  end

  defp first_time_ok?(
         %{first_time_each_turn?: true},
         %Events.Investigate{investigate_number: n},
         {:player, _pid},
         _scan_state
       ) do
    n == 1
  end

  defp first_time_ok?(_ab, _sub_ev, _subject_ref, _scan_state), do: true

  defp other_card_ok?(%{other_card?: true}, eid, source_oid, scan_state) when not is_nil(eid) do
    case Map.get(scan_state.objects, source_oid) do
      %{entity_id: src_eid} when not is_nil(src_eid) -> eid != src_eid
      _ -> true
    end
  end

  defp other_card_ok?(_ab, _eid, _source_oid, _scan_state), do: true

  defp source_controller_matches?(nil, _src_ctrl, _obs_ctrl), do: true
  defp source_controller_matches?(:opponent, src_ctrl, obs_ctrl), do: src_ctrl != obs_ctrl
  defp source_controller_matches?(:you, src_ctrl, obs_ctrl), do: src_ctrl == obs_ctrl

  defp matches_filter?(:self, {:object, oid}, ctx), do: oid == ctx.source_oid

  defp matches_filter?(who, {:player, pid}, ctx) when who in [:controller, :you],
    do: pid == ctx.ctrl

  defp matches_filter?(:opponent, {:player, pid}, ctx), do: pid != ctx.ctrl
  defp matches_filter?(:any, _, _), do: true

  # "Whenever a source you control deals damage to an opponent" encodes
  # `filter: :controller` on an object subject (the damage source).
  defp matches_filter?(:controller, {:object, _} = source, %{event: %Events.DealDamage{}} = ctx),
    do: matches_filter?({:predicate, {:controller, :you}}, source, ctx)

  defp matches_filter?({:predicate, pred}, {:object, id}, ctx) do
    case subject_object(id, ctx) do
      {obj, chars} ->
        pred_ctx = build_predicate_context(obj, id, ctx.source_oid, ctx.ctrl, ctx.scan_state)
        Predicate.matches_object?(chars, pred, pred_ctx)

      nil ->
        false
    end
  end

  defp matches_filter?(_, _, _), do: false

  # CR 113.7a / CR 608.2h / CR 701.44b–c: A damage source or exploring permanent
  # can leave its zone before triggers are collected; prefer live characteristics
  # and fall back to LKI when the object is no longer on the board.
  defp subject_object(id, %{scan_state: state, chars_map: chars, event: event}) do
    case Map.fetch(state.objects, id) do
      {:ok, obj} ->
        if current = chars[id], do: {obj, current}

      :error ->
        if is_struct(event, Events.ExploreCompleted) or is_struct(event, Events.DealDamage) or
             match?(%{damage_batch: true}, event) do
          if lki = Preme.ObjectInfo.record(state, id), do: {lki, lki.characteristics}
        end
    end
  end

  defp build_predicate_context(subj_obj, subj_oid, source_oid, ctrl, scan_state) do
    src_obj = Map.get(scan_state.objects, source_oid)

    {attacking?, blocking?} =
      case subj_obj do
        %Preme.LKI{} ->
          {subj_obj.attacking?, subj_obj.blocking?}

        _ ->
          {CombatState.attacking?(scan_state.combat, subj_oid),
           CombatState.blocking?(scan_state.combat, subj_oid)}
      end

    Predicate.context_for_object(subj_obj, %{
      controller_id: ctrl,
      source_object_id: source_oid,
      source_entity_id: src_obj && src_obj.entity_id,
      attached_to_source?: attached_to_object?(src_obj, subj_oid),
      attacking?: attacking?,
      in_combat?: attacking? or blocking?,
      dealt_damage_by_self_this_turn?:
        TurnHistory.dealt_damage_this_turn?(scan_state.turn_history, source_oid, subj_oid),
      choices: (src_obj && src_obj.choices) || %{},
      chosen_targets: stack_chosen_targets(subj_obj.stack_data)
    })
  end

  defp attached_to_object?(%{attached_to: subj_oid}, subj_oid), do: true
  defp attached_to_object?(_src_obj, _subj_oid), do: false

  defp stack_chosen_targets(%{targets: t}) when is_map(t), do: t
  defp stack_chosen_targets(_stack_data), do: nil
end
