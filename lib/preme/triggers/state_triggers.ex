defmodule Preme.Triggers.StateTriggers do
  @moduledoc "CR 603.8. Queue state triggers and suppress duplicates until resolution."
  alias Preme.Characteristics
  alias Preme.ContinuousEffect
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.Layers.CardMeta
  alias Preme.Layers.ObjectCache
  alias Preme.PendingTrigger
  alias Preme.Zones
  import Preme.Triggers.Source, only: [observer: 4, observer_lki: 2]
  import Preme.Triggers.Queue, only: [player_lost?: 2, maybe_queue_trigger: 4]

  @doc """
  CR 603.8: Checks all live objects for state-triggered abilities (`event: :state_trigger`)
  whose `trigger_condition` currently holds and that do not already have an instance
  waiting in `pending_triggers` or on `:stack`.
  """
  @spec collect_state_triggers(GameState.t()) :: {GameState.t(), [Events.event()]}
  def collect_state_triggers(%GameState{status: :finished} = state) do
    {state, []}
  end

  def collect_state_triggers(%GameState{} = state) do
    if has_possible_state_triggers?(state) do
      chars_map = Characteristics.all(state)

      state.objects
      |> Map.keys()
      |> Enum.sort()
      |> Enum.reduce({state, []}, fn oid, acc ->
        collect_state_triggers_for_object(acc, oid, chars_map)
      end)
    else
      {state, []}
    end
  end

  defp collect_state_triggers_for_object({acc_state, acc_evs}, oid, chars_map) do
    obj = Map.fetch!(acc_state.objects, oid)
    chars = Map.fetch!(chars_map, oid)
    source = observer(:state, oid, obj, chars)

    if player_lost?(acc_state, source.identity.controller_id) do
      {acc_state, acc_evs}
    else
      zone_kind = Zones.zone_kind(obj.zone)

      chars
      |> state_trigger_abilities_in_zone(zone_kind)
      |> Enum.reduce({acc_state, acc_evs}, fn ab, acc ->
        maybe_queue_state_trigger(acc, ab, source)
      end)
    end
  end

  defp state_trigger_abilities_in_zone(chars, zone_kind) do
    Enum.filter(chars.abilities, fn
      %{kind: :triggered, event: :state_trigger} = ab ->
        Characteristics.functions_in_zone?(ab, zone_kind, subtypes: chars.subtypes)

      _ ->
        false
    end)
  end

  defp maybe_queue_state_trigger({s_cur, evs_cur}, ab, source) do
    if state_trigger_active?(s_cur, source.oid, ab.id) do
      {s_cur, evs_cur}
    else
      maybe_queue_trigger(
        s_cur,
        evs_cur,
        ab,
        Map.merge(source.identity, %{
          source_lki: observer_lki(s_cur, source),
          x_value: nil,
          prior_chosen_modes: MapSet.new(),
          triggering_event: nil,
          triggering_subject: {:object, source.oid}
        })
      )
    end
  end

  defp has_possible_state_triggers?(%GameState{continuous_effects: ces, objects: objects}) do
    ObjectCache.sync(objects).state_trigger_count > 0 or
      Enum.any?(ces, &ce_has_state_trigger?/1)
  end

  defp ce_has_state_trigger?(%ContinuousEffect{modifications: mods}),
    do: CardMeta.mods_have_state_trigger?(mods)

  defp ce_has_state_trigger?(_), do: false

  # CR 603.8: A state-triggered ability doesn't trigger again while an instance of it is
  # waiting to go on the stack (including in-flight during `flush_pending`) or is on `:stack`.
  defp state_trigger_active?(%GameState{} = state, source_oid, ab_id) do
    in_pending? =
      Enum.any?(state.pending_triggers, fn
        %PendingTrigger{source_object_id: ^source_oid, ability_id: ^ab_id} -> true
        _ -> false
      end)

    in_flight? = MapSet.member?(state.in_flight_state_triggers, {source_oid, ab_id})

    in_pending? or in_flight? or
      Enum.any?(Zones.ids(state, :stack), fn stack_oid ->
        case Map.get(state.objects, stack_oid) do
          %GameObject{
            kind: :ability,
            stack_data: %{
              kind: :triggered_ability,
              source_object_id: ^source_oid,
              ability_id: ^ab_id
            }
          } ->
            true

          _ ->
            false
        end
      end)
  end
end
