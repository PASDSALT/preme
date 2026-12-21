defmodule Preme.IR.TriggerReferences do
  @moduledoc "Computes the available trigger referents and checks their scope through nested IR."
  use Preme.Templates.ClauseRecorder, functions: [:validate_trigger_referents]
  import Preme.IR.Validation, only: [validate_list: 2]
  alias Preme.Predicate
  alias Preme.TargetSpec

  @no_trigger_refs %{
    allow_object?: false,
    allow_player?: false,
    allow_damage_amount?: false,
    allow_cast_spell?: false,
    allow_grantor?: false
  }

  def none, do: @no_trigger_refs

  # --- Contextual Trigger-Referent Checks (D18 / No Silent No-Ops) ---

  def trigger_event_refs(event) do
    %{
      allow_object?: trigger_event_yields_object?(event),
      allow_player?: trigger_event_yields_player?(event),
      allow_damage_amount?: trigger_event_yields_damage_amount?(event),
      allow_life_amount?: trigger_event_yields_life_amount?(event),
      allow_event_amount?: trigger_event_yields_event_amount?(event),
      allow_cast_spell?: trigger_event_yields_cast_spell?(event),
      allow_grantor?: false,
      allow_was_cast?: false
    }
  end

  defp trigger_event_yields_damage_amount?({:any_of, evs}) when is_list(evs),
    do: evs != [] and Enum.all?(evs, &trigger_event_yields_damage_amount?/1)

  defp trigger_event_yields_damage_amount?(ev)
       when ev in [
              :deals_damage,
              :deals_combat_damage,
              :is_dealt_damage,
              :deals_combat_damage_to_player,
              :deals_combat_damage_to_creature,
              :deals_noncombat_damage_to_opponent
            ],
       do: true

  defp trigger_event_yields_damage_amount?(_), do: false

  defp trigger_event_yields_life_amount?({:any_of, evs}) when is_list(evs),
    do: evs != [] and Enum.all?(evs, &trigger_event_yields_life_amount?/1)

  defp trigger_event_yields_life_amount?(ev) when ev in [:life_gained, :life_lost], do: true
  defp trigger_event_yields_life_amount?(_), do: false

  defp trigger_event_yields_event_amount?({:any_of, evs}) when is_list(evs),
    do: evs != [] and Enum.all?(evs, &trigger_event_yields_event_amount?/1)

  defp trigger_event_yields_event_amount?(ev)
       when ev in [
              :player_counters_added,
              :counters_put,
              :life_gained,
              :life_lost,
              :deals_damage,
              :deals_combat_damage,
              :is_dealt_damage,
              :deals_combat_damage_to_player,
              :deals_combat_damage_to_creature,
              :deals_noncombat_damage_to_opponent
            ],
       do: true

  defp trigger_event_yields_event_amount?(_), do: false

  defp trigger_event_yields_cast_spell?({:any_of, evs}) when is_list(evs),
    do: evs != [] and Enum.all?(evs, &trigger_event_yields_cast_spell?/1)

  defp trigger_event_yields_cast_spell?(:cast_spell), do: true
  defp trigger_event_yields_cast_spell?(_), do: false

  defp trigger_event_yields_object?({:any_of, evs}) when is_list(evs),
    do: Enum.all?(evs, &trigger_event_yields_object?/1)

  defp trigger_event_yields_object?(ev)
       when ev in [
              :enters_battlefield,
              :dies,
              :leaves_battlefield,
              :sacrificed,
              :attacks,
              :attacks_alone,
              :blocks,
              :becomes_blocked,
              :blocks_creature,
              :becomes_blocked_by,
              :is_dealt_damage,
              :deals_combat_damage_to_player,
              :deals_combat_damage_to_creature,
              :deals_damage,
              :deals_combat_damage,
              :cast_spell,
              :becomes_targeted,
              :becomes_tapped,
              :becomes_untapped,
              :counters_put,
              :explores,
              :discards_card,
              :cycled,
              :turned_face_up,
              :became_plotted,
              :foretold,
              :investigate,
              :sacrificed_batch,
              :time_counter_removed,
              :last_time_counter_removed
            ],
       do: true

  defp trigger_event_yields_object?(_), do: false

  defp trigger_event_yields_player?({:any_of, evs}) when is_list(evs),
    do: Enum.all?(evs, &trigger_event_yields_player?/1)

  defp trigger_event_yields_player?(ev)
       when ev in [
              :life_gained,
              :life_lost,
              :activates_nonmana_ability,
              :draws_card,
              :dies,
              :leaves_battlefield,
              :sacrificed,
              :attacks,
              :is_dealt_damage,
              :deals_combat_damage_to_player,
              :cast_spell,
              :becomes_targeted,
              :discards_card,
              :cycled,
              :player_counters_added,
              :explores,
              :turned_face_up,
              :became_plotted,
              :foretold,
              :investigate,
              :sacrificed_batch
            ],
       do: true

  defp trigger_event_yields_player?({:step_begins, _}), do: true
  defp trigger_event_yields_player?({:nth_card_drawn, _}), do: true
  defp trigger_event_yields_player?({:attacks_with_count, _}), do: true
  defp trigger_event_yields_player?(_), do: false

  def target_spec_can_match_player?(%TargetSpec{filter: filter}) do
    filter |> Predicate.normalize() |> pred_can_match_player?()
  end

  defp pred_can_match_player?(:any), do: true
  defp pred_can_match_player?(:player), do: true
  defp pred_can_match_player?(:opponent), do: true
  defp pred_can_match_player?(:controller), do: true
  defp pred_can_match_player?({:not_in_slot, _}), do: true

  defp pred_can_match_player?({:or, preds}) when is_list(preds),
    do: Enum.any?(preds, &pred_can_match_player?/1)

  defp pred_can_match_player?({:and, preds}) when is_list(preds) and preds != [],
    do: Enum.all?(preds, &pred_can_match_player?/1)

  defp pred_can_match_player?(_), do: false

  defp target_spec_can_match_object?(%TargetSpec{filter: filter}) do
    filter |> Predicate.normalize() |> pred_can_match_object?()
  end

  defp pred_can_match_object?(:player), do: false
  defp pred_can_match_object?(:opponent), do: false
  defp pred_can_match_object?(:controller), do: false

  defp pred_can_match_object?({:or, preds}) when is_list(preds),
    do: Enum.any?(preds, &pred_can_match_object?/1)

  defp pred_can_match_object?({:and, preds}) when is_list(preds) and preds != [],
    do: Enum.all?(preds, &pred_can_match_object?/1)

  defp pred_can_match_object?(_), do: true

  def validate_trigger_referents(:grantor, allowed, root) do
    if Map.get(allowed, :allow_grantor?, false) do
      :ok
    else
      {:error, {:grantor_outside_granted_ability, root}}
    end
  end

  def validate_trigger_referents(:sacrificed_cost_object, allowed, root) do
    if Map.get(allowed, :allow_sacrificed_cost_object?, false) do
      :ok
    else
      {:error, {:sacrificed_cost_object_without_sacrifice_cost, root}}
    end
  end

  def validate_trigger_referents(:triggering_object, %{allow_object?: false}, root) do
    {:error, {:invalid_triggering_object_context, root}}
  end

  def validate_trigger_referents(:triggering_player, %{allow_player?: false}, root) do
    {:error, {:invalid_triggering_player_context, root}}
  end

  def validate_trigger_referents(
        {:controller, :triggering_player},
        %{allow_player?: false},
        root
      ) do
    {:error, {:invalid_triggering_player_context, root}}
  end

  def validate_trigger_referents(%TargetSpec{filter: filter}, allowed, root) do
    validate_trigger_referents(filter, allowed, root)
  end

  def validate_trigger_referents({:mana_spent_to_cast, _}, allowed, root) do
    if Map.get(allowed, :allow_self_entry?, false),
      do: :ok,
      else: {:error, {:invalid_mana_spent_to_cast_context, root}}
  end

  def validate_trigger_referents(:triggering_damage_amount, allowed, root) do
    if Map.get(allowed, :allow_damage_amount?, false) do
      :ok
    else
      {:error, {:invalid_triggering_damage_amount_context, root}}
    end
  end

  def validate_trigger_referents(:triggering_life_amount, allowed, root) do
    if Map.get(allowed, :allow_life_amount?, false) do
      :ok
    else
      {:error, {:invalid_triggering_life_amount_context, root}}
    end
  end

  def validate_trigger_referents(:triggering_event_amount, allowed, root) do
    if Map.get(allowed, :allow_event_amount?, false) do
      :ok
    else
      {:error, {:invalid_triggering_event_amount_context, root}}
    end
  end

  def validate_trigger_referents(tag, allowed, root)
      when tag in [:was_cast, :was_cast_from_hand] do
    if Map.get(allowed, :allow_was_cast?, false) do
      :ok
    else
      {:error, {:invalid_was_cast_context, root}}
    end
  end

  def validate_trigger_referents({:copy_spell, :triggering_object, opts}, allowed, root) do
    if Map.get(allowed, :allow_cast_spell?, false) or Map.get(allowed, :allow_copy_spell?, false) do
      validate_trigger_referents(opts, allowed, root)
    else
      {:error, {:invalid_copy_spell_context, root}}
    end
  end

  def validate_trigger_referents(
        {:spells_cast_before_this_turn, player_subj, pred},
        allowed,
        root
      ) do
    if Map.get(allowed, :allow_cast_spell?, false) do
      with :ok <- validate_trigger_referents(player_subj, allowed, root) do
        validate_trigger_referents(pred, allowed, root)
      end
    else
      {:error, {:invalid_spells_cast_before_context, root}}
    end
  end

  def validate_trigger_referents({:lki_counter_count, :self, _kind}, allowed, root) do
    if Map.get(allowed, :allow_self_move_trigger?, false) do
      :ok
    else
      {:error, {:invalid_lki_counter_count_context, root}}
    end
  end

  # CR 603.7: a delayed trigger's body is its own triggered ability; its referents are
  # checked when the body is validated (`validate_delayed_spec/2`), not as the creator's.
  # However, `tracked_source: :triggering_move` requires a self-dies/leaves trigger context.
  def validate_trigger_referents(
        {:create_delayed_trigger, %{tracked_source: :triggering_move}},
        allowed,
        root
      ) do
    if Map.get(allowed, :allow_triggering_move_track?, false) do
      :ok
    else
      {:error, {:invalid_triggering_move_delayed_context, root}}
    end
  end

  def validate_trigger_referents(
        {:create_delayed_trigger, %{tracked_subject: subj}},
        allowed,
        root
      ) do
    validate_trigger_referents(subj, allowed, root)
  end

  def validate_trigger_referents({:create_delayed_trigger, _spec}, _allowed, _root), do: :ok

  # Granted abilities, custom token specs, and emblems are validated recursively by
  # `validate_ability/1` with their own trigger event scope; keyword/restriction predicates
  # evaluated later on the battlefield or at mana spend time have no trigger referents.
  def validate_trigger_referents({:layer6, {:grant_ability, _ab}}, _allowed, _root), do: :ok

  def validate_trigger_referents({:custom, _spec, kws}, _allowed, root),
    do: validate_trigger_referents(kws, @no_trigger_refs, root)

  def validate_trigger_referents({:copy_of, obj_subj, exc}, allowed, root) do
    with :ok <- validate_trigger_referents(obj_subj, allowed, root) do
      validate_trigger_referents(Map.get(exc, :add_keywords, []), @no_trigger_refs, root)
    end
  end

  def validate_trigger_referents({:create_emblem, subj, _inner_ab}, allowed, root),
    do: validate_trigger_referents(subj, allowed, root)

  def validate_trigger_referents({:add_mana, _m, mult, opts}, allowed, root) when is_map(opts) do
    with :ok <- validate_trigger_referents(mult, allowed, root) do
      validate_trigger_referents(opts, @no_trigger_refs, root)
    end
  end

  def validate_trigger_referents({:add_mana_choice, _a, mult, opts}, allowed, root)
      when is_map(opts) do
    with :ok <- validate_trigger_referents(mult, allowed, root) do
      validate_trigger_referents(opts, @no_trigger_refs, root)
    end
  end

  def validate_trigger_referents({:add_mana_tracked, _m, mult, _spec}, allowed, root),
    do: validate_trigger_referents(mult, allowed, root)

  def validate_trigger_referents({:rule, {:play_permission, %{filter: pf}}}, _allowed, root),
    do: validate_trigger_referents(pf, @no_trigger_refs, root)

  def validate_trigger_referents({:rule, {:cost_reduction, %{filter: pf}}}, _allowed, root),
    do: validate_trigger_referents(pf, @no_trigger_refs, root)

  def validate_trigger_referents({:rule, {:cost_increase, %{filter: pf}}}, _allowed, root),
    do: validate_trigger_referents(pf, @no_trigger_refs, root)

  def validate_trigger_referents({:rule, {tag, pred}}, _allowed, root)
      when tag in [
             :cant_be_blocked_by,
             :can_block_only,
             :cant_block_attackers,
             :cant_be_countered_filter,
             :conditional_flash,
             :spend_any_mana
           ],
      do: validate_trigger_referents(pred, @no_trigger_refs, root)

  def validate_trigger_referents({tag, quality}, _allowed, root)
      when tag in [:hexproof_from, :protection_from],
      do: validate_trigger_referents(quality, @no_trigger_refs, root)

  def validate_trigger_referents(
        {:register_effect, :continuous, %{filter: filter} = spec},
        allowed,
        root
      ) do
    with :ok <- validate_trigger_referents(filter, @no_trigger_refs, root) do
      validate_trigger_referents(Map.delete(spec, :filter), allowed, root)
    end
  end

  def validate_trigger_referents(
        {:register_effect, :continuous, %{target: subj, modifications: mods}},
        allowed,
        root
      ) do
    with :ok <- validate_trigger_referents(subj, allowed, root) do
      validate_trigger_referents(mods, allowed, root)
    end
  end

  # CR 603.12: a reflexive trigger is its own triggered ability; check only payer & cost here.
  def validate_trigger_referents(
        {:may_pay_cost, payer, cost, {:reflexive_trigger, _body}},
        allowed,
        root
      ) do
    with :ok <- validate_trigger_referents(payer, allowed, root) do
      validate_trigger_referents(cost, allowed, root)
    end
  end

  def validate_trigger_referents({:queue_reflexive_trigger, _body}, _allowed, _root), do: :ok

  def validate_trigger_referents(
        {:register_effect, :replacement, %{affected: subj, pattern: pat, modification: mod}},
        allowed,
        root
      ) do
    with :ok <- validate_trigger_referents(subj, allowed, root),
         :ok <- validate_trigger_referents(pat, @no_trigger_refs, root) do
      validate_trigger_referents(mod, @no_trigger_refs, root)
    end
  end

  def validate_trigger_referents(
        {:register_effect, :prevention, spec},
        allowed,
        root
      ) do
    party = Map.get(spec, :to) || Map.get(spec, :from)

    with :ok <- validate_trigger_referents(party, allowed, root) do
      validate_trigger_referents(spec.amount, allowed, root)
    end
  end

  def validate_trigger_referents(
        {:layer7c, {:modify_pt_scaled, _pt, count_expr}},
        _allowed,
        root
      ) do
    validate_trigger_referents(count_expr, @no_trigger_refs, root)
  end

  def validate_trigger_referents({:layer7a, {tag, val_expr}}, _allowed, root)
      when tag in [:set_pt_cda, :set_cda_power] do
    validate_trigger_referents(val_expr, @no_trigger_refs, root)
  end

  def validate_trigger_referents({:layer7a, {:set_pt_cda_pair, p_expr, t_expr}}, _allowed, root) do
    with :ok <- validate_trigger_referents(p_expr, @no_trigger_refs, root) do
      validate_trigger_referents(t_expr, @no_trigger_refs, root)
    end
  end

  def validate_trigger_referents(
        {:move_zone, subj, dest, %{effects: effects} = opts},
        allowed,
        root
      )
      when is_list(effects) and effects != [] do
    with :ok <- validate_trigger_referents(subj, allowed, root),
         :ok <- validate_trigger_referents(dest, allowed, root),
         :ok <- validate_trigger_referents(Map.delete(opts, :effects), allowed, root) do
      validate_trigger_referents(effects, @no_trigger_refs, root)
    end
  end

  def validate_trigger_referents(tuple, allowed, root) when is_tuple(tuple) do
    tuple |> Tuple.to_list() |> validate_list(&validate_trigger_referents(&1, allowed, root))
  end

  def validate_trigger_referents(list, allowed, root) when is_list(list) do
    validate_list(list, &validate_trigger_referents(&1, allowed, root))
  end

  def validate_trigger_referents(map, allowed, root) when is_map(map) and not is_struct(map) do
    map |> Map.values() |> validate_list(&validate_trigger_referents(&1, allowed, root))
  end

  def validate_trigger_referents(_other, _allowed, _root), do: :ok

  def triggered_cond_refs(event, filter, allow_grantor?) do
    event
    |> trigger_event_refs()
    |> Map.put(:allow_grantor?, allow_grantor?)
    |> Map.put(:allow_self_entry?, event == :enters_battlefield and filter == :self)
    |> Map.put(:self_filter?, filter == :self)
    |> Map.put(
      :allow_self_move_trigger?,
      event in [:dies, :leaves_battlefield, :sacrificed] and filter == :self
    )
    |> Map.put(:allow_triggering_move_track?, trigger_event_allows_move_track?(event))
  end

  defp trigger_event_allows_move_track?(ev) when ev in [:dies, :leaves_battlefield, :sacrificed],
    do: true

  defp trigger_event_allows_move_track?({:any_of, evs}) when is_list(evs) and evs != [],
    do: Enum.all?(evs, &trigger_event_allows_move_track?/1)

  defp trigger_event_allows_move_track?(_), do: false

  def triggered_eff_refs(cond_refs, targets) do
    %{
      cond_refs
      | allow_object?:
          cond_refs.allow_object? and
            (not Enum.any?(targets, &target_spec_can_match_object?/1) or
               not Map.get(cond_refs, :self_filter?, false)),
        allow_player?:
          cond_refs.allow_player? and not Enum.any?(targets, &target_spec_can_match_player?/1)
    }
  end
end
