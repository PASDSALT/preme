defmodule Preme.Triggers.Subjects do
  @moduledoc "Apply ability filters and resolve the subject exposed to the effect."
  alias Preme.Characteristics
  alias Preme.CombatState
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.Predicate
  alias Preme.Triggers.CounterBatch
  alias Preme.Triggers.Occurrences
  alias Preme.TurnHistory
  import Preme.Triggers.Observation, only: [expand_matchers_for_pass: 2]

  # A token or a new entry after a zone change has no payment record.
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

  def matching_subjects(%{entry_copy_cost: _}, _, _, _, _, _, _), do: []

  # CR 702.78b / 702.153b. A different instance on the same spell
  # might have been paid, so test the trigger ID as well as the source.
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

  # CR 702.154d. The cost belongs to one keyword instance. Its helper
  # supplies the power even if another instance on this attacker was paid.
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
      source_oid: source_oid,
      ctrl: ctrl,
      scan_state: scan_state,
      chars_map: chars_map
    }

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
    # Damage to a creature still requires a creature when a further
    # restriction (for example, another permanent you control) is present.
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

  # CR 701.44b–c: When a permanent explores after leaving the battlefield, evaluate
  # `:explores` predicate filters against its LKI snapshot.
  defp match_extracted_subject(
         {{:object, subj_oid} = subject_ref, %Events.ExploreCompleted{} = sub_ev},
         %{
           ab: ab,
           filter: filter,
           source_oid: source_oid,
           ctrl: ctrl,
           scan_state: scan_state
         } = ctx
       ) do
    matched? =
      if Map.has_key?(scan_state.objects, subj_oid) do
        subject_matches_common?(subject_ref, ctx)
      else
        during_matches?(Map.get(ab, :during), scan_state.active_player_id, ctrl) and
          matches_lki_filter?(filter, subj_oid, source_oid, ctrl, scan_state)
      end

    if matched?, do: [{subject_ref, sub_ev}], else: []
  end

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

  defp subject_matches_common?(subject_ref, %{
         ab: ab,
         filter: filter,
         source_oid: source_oid,
         ctrl: ctrl,
         scan_state: scan_state,
         chars_map: chars_map
       }) do
    during_matches?(Map.get(ab, :during), scan_state.active_player_id, ctrl) and
      matches_filter?(filter, subject_ref, source_oid, ctrl, scan_state, chars_map)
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

  defp matches_filter?(:self, {:object, oid}, source_oid, _ctrl, _scan_state, _chars_map),
    do: oid == source_oid

  defp matches_filter?(:controller, {:player, pid}, _source_oid, ctrl, _scan_state, _chars_map),
    do: pid == ctrl

  defp matches_filter?(:you, {:player, pid}, _source_oid, ctrl, _scan_state, _chars_map),
    do: pid == ctrl

  defp matches_filter?(:opponent, {:player, pid}, _source_oid, ctrl, _scan_state, _chars_map),
    do: pid != ctrl

  defp matches_filter?(
         :controller,
         {:noncombat_damage, src_oid, _victim_pid},
         _source_oid,
         ctrl,
         scan_state,
         chars_map
       ) do
    src_ctrl =
      case Map.fetch(chars_map, src_oid) do
        {:ok, %{controller_id: c}} when not is_nil(c) ->
          c

        _ ->
          case Map.get(scan_state.lki, src_oid) do
            %{controller_id: c} -> c
            _ -> nil
          end
      end

    src_ctrl == ctrl
  end

  defp matches_filter?(:any, _subject, _source_oid, _ctrl, _scan_state, _chars_map), do: true

  defp matches_filter?(
         {:predicate, pred},
         {:object, subj_oid},
         source_oid,
         ctrl,
         scan_state,
         chars_map
       ) do
    with {:ok, subj_obj} <- Map.fetch(scan_state.objects, subj_oid),
         {:ok, subj_chars} <- Map.fetch(chars_map, subj_oid) do
      pred_ctx = build_predicate_context(subj_obj, subj_oid, source_oid, ctrl, scan_state)
      Predicate.matches_object?(subj_chars, pred, pred_ctx)
    else
      _ -> false
    end
  end

  defp matches_filter?(_filter, _subject, _source_oid, _ctrl, _scan_state, _chars_map), do: false

  defp matches_lki_filter?(:self, subj_oid, source_oid, _ctrl, _scan_state),
    do: subj_oid == source_oid

  defp matches_lki_filter?(:any, _subj_oid, _source_oid, _ctrl, _scan_state), do: true

  defp matches_lki_filter?({:predicate, pred}, subj_oid, source_oid, ctrl, scan_state) do
    case Map.get(scan_state.lki, subj_oid) do
      %Preme.LKI{characteristics: %{} = subj_chars} = lki ->
        src_obj = Map.get(scan_state.objects, source_oid)

        pred_ctx =
          Predicate.context_for_object(lki, %{
            controller_id: ctrl,
            source_object_id: source_oid,
            source_entity_id: src_obj && src_obj.entity_id,
            choices: (src_obj && src_obj.choices) || %{}
          })

        Predicate.matches_object?(subj_chars, pred, pred_ctx)

      _ ->
        false
    end
  end

  defp matches_lki_filter?(_filter, _subj_oid, _source_oid, _ctrl, _scan_state), do: false

  defp build_predicate_context(subj_obj, subj_oid, source_oid, ctrl, scan_state) do
    src_obj = Map.get(scan_state.objects, source_oid)
    attacking? = CombatState.attacking?(scan_state.combat, subj_oid)
    blocking? = CombatState.blocking?(scan_state.combat, subj_oid)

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
