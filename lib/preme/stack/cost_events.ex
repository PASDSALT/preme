defmodule Preme.Stack.CostEvents do
  @moduledoc """
  Builds cost events without applying them. Both activation paths reserve
  selected cards, advance the game RNG for random discards and split taps
  from the remaining events. Stack supplies the fixed ability cost events.
  """

  alias Preme.Events
  alias Preme.GameState
  alias Preme.Stack.CostCandidates
  alias Preme.Stack.CostFeasibility
  alias Preme.Zones

  def reserve_life(state, player_id, ctx, amount) when is_integer(amount) and amount > 0 do
    available = CostFeasibility.available_life(state, player_id, ctx)

    unless CostFeasibility.can_pay_life?(available, amount) do
      {:error, :unpayable_cost}
    else
      life_ev = %Events.LifeChange{
        player_id: player_id,
        delta: -amount,
        new_life: available - amount,
        reason: :cost
      }

      updated_ctx = %{
        ctx
        | selected_cost_events: ctx.selected_cost_events ++ [life_ev]
      }

      {:ok, updated_ctx}
    end
  end

  def activation(state, player_id, obj, ability, selected, fixed_events) do
    excluded =
      for %Events.DiscardCard{object_id: oid} <- selected,
          into: CostFeasibility.excluded_leavers(obj.object_id, ability.cost),
          do: oid

    {groups, {next_state, _excluded}} =
      ability.cost
      |> Enum.sort_by(&discard_order/1)
      |> Enum.map_reduce({state, excluded}, fn cost, acc ->
        build(cost, acc, player_id, obj, ability, fixed_events)
      end)

    built = groups |> Enum.concat() |> order()
    {taps, others} = Enum.split_with(built ++ selected, &match?(%Events.TapPermanent{}, &1))
    {next_state, taps, order(others)}
  end

  # Reserve self before random choices. Discard the remaining hand last.
  defp discard_order({:discard, :self}), do: 0
  defp discard_order({:discard_random, _, _}), do: 1
  defp discard_order(:discard_hand), do: 3
  defp discard_order(_), do: 2

  defp build({:discard, :self}, {state, excluded}, player_id, obj, ability, _) do
    event = %Events.DiscardCard{
      player_id: player_id,
      object_id: obj.object_id,
      reason: if(Map.get(ability, :cycling?, false), do: :cycling, else: :cost),
      caused_by_controller_id: player_id
    }

    {[event], {state, MapSet.put(excluded, obj.object_id)}}
  end

  defp build({:discard, _, _}, acc, _, _, _, _), do: {[], acc}

  defp build(:discard_hand, {state, excluded}, player_id, _, _, _) do
    ids = state |> Zones.ids({:hand, player_id}) |> Enum.reject(&MapSet.member?(excluded, &1))
    discard_group(state, excluded, ids, player_id, false)
  end

  defp build({:discard_random, pred, count}, {state, excluded}, player_id, obj, _, _)
       when is_integer(count) and count > 0 do
    candidates = CostCandidates.discard(state, player_id, obj, pred, excluded)
    {picked, next_state} = GameState.pick_random(state, candidates, count)
    discard_group(next_state, excluded, picked, player_id, filtered_discard?(pred))
  end

  defp build(cost, {state, _} = acc, player_id, obj, ability, fixed_events) do
    {fixed_events.(cost, state, player_id, obj, ability), acc}
  end

  defp discard_group(state, excluded, ids, player_id, filtered?) do
    {discards(ids, player_id, filtered?), {state, Enum.into(ids, excluded)}}
  end

  def filtered_discard?(pred), do: pred not in [:any, :card]

  def discards(oids, player_id, filtered?) do
    Enum.map(oids, fn oid ->
      %Events.DiscardCard{
        player_id: player_id,
        object_id: oid,
        reason: :cost,
        caused_by_controller_id: player_id,
        filtered_cost?: filtered?
      }
    end)
  end

  def selected(_state, player_id, :add_counters_other, oids, meta) do
    kind = Map.fetch!(meta, :counter_kind)
    Enum.map(oids, &add_counter(&1, player_id, kind, 1))
  end

  def selected(_state, player_id, :discard, oids, meta) do
    discards(oids, player_id, Map.get(meta, :filtered_cost?, false))
  end

  def selected(_state, player_id, :tap, oids, _meta) do
    Enum.map(oids, &%Events.TapPermanent{object_id: &1, player_id: player_id})
  end

  def selected(state, _player_id, kind, oids, _meta)
      when kind in [:sacrifice, :return, :exile_from_graveyard, :exile_permanent] do
    Enum.map(oids, &move(Map.fetch!(state.objects, &1), kind))
  end

  def selected(state, _player_id, :reveal_from_hand, oids, _meta) do
    eids = Enum.map(oids, fn oid -> Map.fetch!(state.objects, oid).entity_id end)

    [
      %Events.CardsShown{
        entity_ids: eids,
        viewers: state.turn_order,
        reason: :reveal,
        from_library?: false
      }
    ]
  end

  # Special actions use the selected zone key as the event ID.
  def special_action(state, _player_id, kind, oids, _filtered?)
      when kind in [:sacrifice, :return, :exile_from_graveyard, :exile_permanent] do
    Enum.map(oids, fn oid -> move(oid, Map.fetch!(state.objects, oid).owner_id, kind) end)
  end

  def special_action(state, player_id, kind, oids, filtered?)
      when kind in [:discard, :reveal_from_hand] do
    selected(state, player_id, kind, oids, %{filtered_cost?: filtered?})
  end

  def move(obj, kind), do: move(obj.object_id, obj.owner_id, kind)

  defp move(oid, owner_id, kind) do
    {zone, reason, position} =
      case kind do
        :sacrifice -> {{:graveyard, owner_id}, :sacrifice, :top}
        :return -> {{:hand, owner_id}, :cost, :top}
        exile when exile in [:exile_from_graveyard, :exile_permanent] -> {:exile, :cost, :bottom}
      end

    %Events.MoveZone{
      object_id: oid,
      to: zone,
      controller_id: owner_id,
      reason: reason,
      position: position
    }
  end

  def add_counter(oid, player_id, kind, amount) do
    %Events.AddCounter{
      object_id: oid,
      kind: kind,
      amount: amount,
      from_effect?: false,
      by_player_id: player_id
    }
  end

  def order(events) when is_list(events) do
    {in_place, leaving} =
      Enum.split_with(events, fn
        %Events.MoveZone{} -> false
        %Events.DiscardCard{} -> false
        _ -> true
      end)

    in_place ++ leaving
  end
end
