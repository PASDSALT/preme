defmodule Preme.IR.TriggerReferences do
  @moduledoc """
  Computes available trigger-referent capabilities and validates their use
  across nested IR scopes.

  Prevents silent no-ops by rejecting context-dependent referents
  (`:triggering_object`, `:triggering_player`, `:grantor`,
  `:sacrificed_cost_object`, `:was_cast`, `:was_cast_from_hand`,
  `{:mana_spent_to_cast, _}`, trigger-amount references, `:copy_spell`,
  `:spells_cast_before_this_turn`, `:lki_counter_count`, and
  `tracked_source: :triggering_move`) wherever the enclosing ability or event
  cannot supply them.

  Traversal respects scope boundaries owned by `Preme.IR.EffectScope`: outer
  arguments are validated against the enclosing capability map, isolated
  sub-expressions are validated against `none/0`, and nested ability bodies are
  validated independently in their own scope.

  Imported by `Preme.IR.Validator` and queried by `Preme.Templates.Matcher`.
  """

  use Preme.Templates.ClauseRecorder, functions: [:validate_trigger_referents]
  import Preme.IR.Validation, only: [validate_list: 2]
  alias Preme.IR.EffectScope
  alias Preme.IR.TriggerAmounts
  alias Preme.Predicate
  alias Preme.TargetSpec

  @no_trigger_refs %{
    allow_object?: false,
    allow_player?: false,
    allow_damage_amount?: false,
    allow_cast_spell?: false,
    allow_grantor?: false
  }

  @doc """
  Returns the empty referent-capability map disallowing all trigger and
  granted-ability referents, used inside isolated sub-expressions and
  non-triggered contexts.
  """
  def none, do: @no_trigger_refs

  # --- Trigger-event referent capabilities ---

  @doc """
  Computes the base referent-capability map supplied by trigger `event`.

  Reports whether the event supplies `:triggering_object`,
  `:triggering_player`, damage/life/event amounts (via
  `Preme.IR.TriggerAmounts`), and `:cast_spell`-specific expressions.
  """
  def trigger_event_refs(event) do
    %{
      allow_object?: supports?(event, :object),
      allow_player?: supports?(event, :player),
      allow_damage_amount?: TriggerAmounts.supports?(event, :triggering_damage_amount),
      allow_life_amount?: TriggerAmounts.supports?(event, :triggering_life_amount),
      allow_event_amount?: TriggerAmounts.supports?(event, :triggering_event_amount),
      allow_cast_spell?: trigger_event_yields_cast_spell?(event),
      allow_grantor?: false,
      allow_was_cast?: false
    }
  end

  defp trigger_event_yields_cast_spell?({:any_of, evs}) when is_list(evs),
    do: evs != [] and Enum.all?(evs, &trigger_event_yields_cast_spell?/1)

  defp trigger_event_yields_cast_spell?(:cast_spell), do: true
  defp trigger_event_yields_cast_spell?(_), do: false

  # Register each scalar atom trigger event with the singular referent role(s)
  # it names (`:object`, `:player`, `:both`, or `:neither`). A batched event may
  # record object IDs internally without naming a single object for the ability.
  @subjects %{
    enters_battlefield: :object,
    dies: :both,
    leaves_battlefield: :both,
    sacrificed: :both,
    state_trigger: :neither,
    life_gained: :player,
    life_lost: :player,
    draws_card: :player,
    attacks: :both,
    attacks_alone: :object,
    blocks: :object,
    becomes_blocked: :object,
    blocks_creature: :object,
    becomes_blocked_by: :object,
    activates_nonmana_ability: :player,
    cast_spell: :both,
    becomes_targeted: :both,
    becomes_tapped: :object,
    becomes_untapped: :object,
    counters_put: :object,
    player_counters_added: :player,
    explores: :both,
    discards_card: :both,
    cycled: :both,
    turned_face_up: :both,
    became_plotted: :both,
    foretold: :both,
    investigate: :player,
    sacrificed_batch: :player,
    time_counter_removed: :object,
    last_time_counter_removed: :object
  }

  @doc """
  Returns the list of registered scalar atom trigger events supported by the
  engine.
  """
  def base_events, do: Map.keys(@subjects)

  # For compound `{:any_of, events}`, every alternative must supply `ref`, and
  # any damage arms must agree on whether `:triggering_object` names source or
  # recipient (`Preme.IR.DamageTrigger.consistent_object?/1`).
  defp supports?({:any_of, events}, ref) when is_list(events),
    do:
      events != [] and Enum.all?(events, &supports?(&1, ref)) and
        (ref != :object or Preme.IR.DamageTrigger.consistent_object?(events))

  defp supports?({:damage, _} = event, ref), do: Preme.IR.DamageTrigger.supports?(event, ref)

  defp supports?({tag, _}, :player)
       when tag in [:step_begins, :nth_card_drawn, :attacks_with_count], do: true

  defp supports?(event, ref), do: Map.get(@subjects, event) in [:both, ref]

  @doc """
  Returns `true` if `target_spec`'s normalized filter can match a player
  reference.

  Used by `triggered_eff_refs/2` and `Preme.IR.Validator` to detect when a
  player-matching target claims player references in an ability's effect body.
  """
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

  # --- Recursive referent validation ---

  @doc """
  Validates that every trigger- or context-dependent referent inside `term` is
  permitted by `allowed`, returning `:ok` or `{:error, {reason, root}}`.

  Scope boundaries classified by `Preme.IR.EffectScope.classify/1` validate
  `:outer` children under `allowed` and `:isolated` children under `none/0`.
  Non-effect terms (`:transparent` or `:unknown`) are walked structurally.
  """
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

  # CR 603.7: `tracked_source: :triggering_move` requires a dies/leaves/sacrificed
  # trigger context that records the moved object.
  def validate_trigger_referents(
        {:create_delayed_trigger, %{tracked_source: :triggering_move} = spec},
        allowed,
        root
      ) do
    if Map.get(allowed, :allow_triggering_move_track?, false) do
      case Map.fetch(spec, :tracked_subject) do
        {:ok, subj} -> validate_trigger_referents(subj, allowed, root)
        :error -> :ok
      end
    else
      {:error, {:invalid_triggering_move_delayed_context, root}}
    end
  end

  def validate_trigger_referents(term, allowed, root) do
    case EffectScope.classify(term) do
      {_, %{outer: outer, isolated: isolated}} ->
        with :ok <- validate_list(outer, &validate_trigger_referents(&1, allowed, root)) do
          validate_list(isolated, &validate_trigger_referents(&1, @no_trigger_refs, root))
        end

      # Walkers also visit non-effect operands (subjects, predicates and values).
      kind when kind in [:transparent, :unknown] ->
        validate_transparent(term, allowed, root)
    end
  end

  defp validate_transparent(tuple, allowed, root) when is_tuple(tuple) do
    tuple |> Tuple.to_list() |> validate_list(&validate_trigger_referents(&1, allowed, root))
  end

  defp validate_transparent(list, allowed, root) when is_list(list) do
    validate_list(list, &validate_trigger_referents(&1, allowed, root))
  end

  defp validate_transparent(map, allowed, root) when is_map(map) and not is_struct(map) do
    map |> Map.values() |> validate_list(&validate_trigger_referents(&1, allowed, root))
  end

  defp validate_transparent(_other, _allowed, _root), do: :ok

  # --- Triggered ability condition & effect capability builders ---

  @doc """
  Derives the referent-capability map for a triggered ability's condition
  (`:condition` / `:trigger_condition`) from its `event`, `filter`, and
  `allow_grantor?` flag.

  In addition to `trigger_event_refs/1`, sets `:allow_self_entry?` for
  `:enters_battlefield` with `:self` filter, `:allow_self_move_trigger?` for
  self-departure triggers (`:dies`, `:leaves_battlefield`, `:sacrificed`), and
  `:allow_triggering_move_track?` for delayed-trigger move tracking.
  """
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

  @doc """
  Narrows `cond_refs` for a triggered ability's effect body once `targets` are
  declared.

  Disallows `:triggering_object` on `:self`-filtered triggers that also declare
  an object-matching target, and disallows `:triggering_player` whenever any
  declared target can match a player, ensuring effect references bind to the
  target slot rather than silently aliasing trigger context.
  """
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
