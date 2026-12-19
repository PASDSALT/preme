defmodule Preme.Replacements.Plan do
  @moduledoc "Immutable bookkeeping for one simultaneous batch of replacement decisions."
  alias Preme.Events
  alias Preme.GameObject

  def new(state, items, order) do
    %{
      items: Map.new(items, &{&1.idx, &1}),
      order: order,
      size: length(items),
      consumed_shields: MapSet.new(),
      shield_remaining: %{},
      shield_splits: %{},
      split_decided: MapSet.new(),
      reserved_life_paid: %{},
      reserved_return_oids: collect_leaving_battlefield_oids(state, items)
    }
  end

  def item_context(ctx, plan, idx) do
    ctx
    |> Map.put(:consumed_shields, Map.get(plan, :consumed_shields, MapSet.new()))
    |> Map.put(:shield_remaining, Map.get(plan, :shield_remaining, %{}))
    |> Map.put(:shield_splits, Map.get(plan, :shield_splits, %{}))
    |> Map.put(:reserved_life_paid, Map.get(plan, :reserved_life_paid, %{}))
    |> Map.put(:reserved_return_oids, Map.get(plan, :reserved_return_oids, MapSet.new()))
    |> Map.put(:current_item_idx, idx)
    |> reserve_sides(Map.get(plan.items, idx))
  end

  # CR 614.13a. Expanded tokens share an item. Reserve moves already
  # chosen for earlier tokens even while the batch is paused.
  def reserve_sides(ctx, %{side_subs: [_ | _] = subs}) do
    moves = Enum.map(subs, & &1.event)
    %{ctx | reserved_return_oids: reserve_moves(ctx.reserved_return_oids, moves)}
  end

  def reserve_sides(ctx, _), do: ctx

  def reserve_moves(reserved, moves) do
    Enum.reduce(moves, reserved, fn
      %Events.MoveZone{object_id: oid, to: dest}, acc when dest != :battlefield ->
        MapSet.put(acc, oid)

      _, acc ->
        acc
    end)
  end

  def pause(plan, idx, item) do
    %{plan | items: Map.put(plan.items, idx, item)} |> Map.put(:pending, idx)
  end

  # Departure has historically recorded shields only. Keep this distinct from a normal answer.
  def complete(plan, idx, item, mode) do
    updated = %{plan | items: Map.put(plan.items, idx, item)} |> record_consumed_shields(item)

    case mode do
      :normal -> record_item_reservations(updated, item)
      :departure -> updated
    end
  end

  defp record_consumed_shields(plan, %{done: done}) when is_list(done) do
    {consumed, shield_rem} =
      Enum.reduce(
        done,
        {Map.get(plan, :consumed_shields, MapSet.new()), Map.get(plan, :shield_remaining, %{})},
        fn
          %Events.RegeneratePermanent{shield_effect_id: sid}, {c_acc, r_acc} ->
            {MapSet.put(c_acc, {:floating, sid}), r_acc}

          %Events.UpdatePreventionShield{effect_id: eid, remaining: rem}, {c_acc, r_acc} ->
            {c_acc, Map.put(r_acc, eid, rem)}

          _, acc ->
            acc
        end
      )

    %{plan | consumed_shields: consumed, shield_remaining: shield_rem}
  end

  defp record_item_reservations(plan, item) do
    sides = Map.get(item, :side_done, [])

    Enum.reduce(sides, plan, fn
      %Events.LifeChange{player_id: pid, delta: d}, acc when is_integer(d) and d < 0 ->
        Map.update(acc, :reserved_life_paid, %{pid => -d}, fn m ->
          Map.update(m, pid, -d, &(&1 + -d))
        end)

      %Events.MoveZone{object_id: oid, to: dest}, acc
      when is_integer(oid) and dest != :battlefield ->
        Map.update(acc, :reserved_return_oids, MapSet.new([oid]), &MapSet.put(&1, oid))

      _, acc ->
        acc
    end)
  end

  defp collect_leaving_battlefield_oids(state, items) do
    items
    |> Enum.flat_map(& &1.subs)
    |> Enum.reduce(MapSet.new(), fn %{event: ev}, acc ->
      case leaving_battlefield_oid(state, ev) do
        oid when is_integer(oid) -> MapSet.put(acc, oid)
        nil -> acc
      end
    end)
  end

  defp leaving_battlefield_oid(state, %Events.MoveZone{object_id: oid, to: dest})
       when is_integer(oid) and dest != :battlefield do
    if match?(%GameObject{zone: :battlefield}, Map.get(state.objects, oid)), do: oid, else: nil
  end

  defp leaving_battlefield_oid(state, %Events.DestroyPermanent{object_id: oid})
       when is_integer(oid) do
    if match?(%GameObject{zone: :battlefield}, Map.get(state.objects, oid)), do: oid, else: nil
  end

  defp leaving_battlefield_oid(state, %Events.CeaseToExist{object_id: oid})
       when is_integer(oid) do
    if match?(%GameObject{zone: :battlefield}, Map.get(state.objects, oid)), do: oid, else: nil
  end

  defp leaving_battlefield_oid(_state, _ev), do: nil
end
