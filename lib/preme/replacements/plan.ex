defmodule Preme.Replacements.Plan do
  @moduledoc """
  Immutable bookkeeping for one simultaneous batch of Stage 1 replacement
  decisions in `Preme.Replacements`.

  A plan is a plain, serializable map that rides in prompt continuations while
  Stage 1 collects choices across a batch before Stage 2 executes any event.
  In addition to per-item queues and APNAP processing order, the plan tracks
  cross-item state committed by already-planned items in the same batch:

  - `:consumed_shields` — regeneration shields already spent by earlier items.
  - `:shield_remaining` — remaining capacity of finite damage prevention shields
    (CR 615.7), emitted canonically during finalization.
  - `:reserved_life_paid` — optional life payments already committed per player
    so later items check remaining payable life accurately.
  - `:reserved_return_oids` — battlefield object IDs already scheduled to leave
    the battlefield or claimed by an earlier return/sacrifice choice in this
    batch (CR 614.13a).
  """

  alias Preme.Events
  alias Preme.GameObject

  @doc """
  Builds an initial Stage 1 replacement plan for lowered `items` in APNAP `order`.

  Pre-populates `:reserved_return_oids` with every battlefield permanent already
  scheduled to leave the battlefield in this batch (`MoveZone` off the
  battlefield, `DestroyPermanent`, or `CeaseToExist`).
  """
  def new(state, items, order) do
    %{
      items: Map.new(items, &{&1.idx, &1}),
      order: order,
      size: length(items),
      consumed_shields: MapSet.new(),
      shield_remaining: %{},
      reserved_life_paid: %{},
      reserved_return_oids: collect_leaving_battlefield_oids(state, items)
    }
  end

  @doc """
  Merges the plan's shared shield and reservation state into the base
  replacement context `ctx` for item `idx`, including any non-battlefield
  `side_subs` moves already staged on item `idx`.
  """
  def item_context(ctx, plan, idx) do
    ctx
    |> Map.put(:consumed_shields, Map.get(plan, :consumed_shields, MapSet.new()))
    |> Map.put(:shield_remaining, Map.get(plan, :shield_remaining, %{}))
    |> Map.put(:reserved_life_paid, Map.get(plan, :reserved_life_paid, %{}))
    |> Map.put(:reserved_return_oids, Map.get(plan, :reserved_return_oids, MapSet.new()))
    |> reserve_sides(Map.get(plan.items, idx))
  end

  @doc """
  Adds non-battlefield `MoveZone` object IDs from `item.side_subs` into
  `ctx.reserved_return_oids` (CR 614.13a).

  Expanded tokens share a single plan item, so moves already chosen for earlier
  tokens remain reserved for later tokens even while the batch is paused.
  """
  def reserve_sides(ctx, %{side_subs: [_ | _] = subs}) do
    moves = Enum.map(subs, & &1.event)
    %{ctx | reserved_return_oids: reserve_moves(ctx.reserved_return_oids, moves)}
  end

  def reserve_sides(ctx, _), do: ctx

  @doc """
  Folds object IDs of non-battlefield `MoveZone` events in `moves` into the
  `reserved` `MapSet`.
  """
  def reserve_moves(reserved, moves) do
    Enum.reduce(moves, reserved, fn
      %Events.MoveZone{object_id: oid, to: dest}, acc when dest != :battlefield ->
        MapSet.put(acc, oid)

      _, acc ->
        acc
    end)
  end

  @doc """
  Stores paused `item` at `idx` and records `pending: idx` on `plan`.
  """
  def pause(plan, idx, item) do
    %{plan | items: Map.put(plan.items, idx, item)} |> Map.put(:pending, idx)
  end

  @doc """
  Stores completed `item` at `idx` and updates cross-item plan tracking.

  Consumed regeneration shields and finite prevention shield capacities from
  `item.done` are always recorded. When `mode` is `:normal`, life-payment and
  leaving-battlefield reservations from `item.side_done` are also recorded;
  when `mode` is `:departure`, only shield updates are recorded.
  """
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
