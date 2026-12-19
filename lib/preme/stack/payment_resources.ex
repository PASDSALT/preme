defmodule Preme.Stack.PaymentResources do
  @moduledoc """
  Life and energy dependencies of mana activations (CR 119.4, 107.14, 734.1).

  For each payment, subtract gains already received in this part of the
  activation and include prior spending. The largest such requirement is
  the minimum starting balance that makes all its payments possible. A
  subsequent refund changes the net balance but cannot lower this minimum.
  """

  alias Preme.Events

  def record(requirements, initial, after_batch, events) do
    Enum.reduce(events, requirements, fn
      %Events.LifeChange{reason: :cost, player_id: pid, delta: delta, new_life: left}, acc
      when delta < 0 ->
        require_balance(acc, {pid, :life}, initial.players[pid].life - left)

      %Events.RemovePlayerCounter{kind: "energy", player_id: pid}, acc ->
        require_balance(
          acc,
          {pid, :energy},
          energy(initial.players[pid]) - energy(after_batch.players[pid])
        )

      _, acc ->
        acc
    end)
  end

  defp require_balance(acc, key, amount), do: Map.update(acc, key, amount, &max(&1, amount))

  def changes(nil, _state), do: %{}

  def changes(before, state) do
    for {pid, player} <- before.players,
        current = state.players[pid],
        {kind, delta} <- [
          life: current.life - player.life,
          energy: energy(current) - energy(player)
        ],
        delta != 0,
        into: %{},
        do: {{pid, kind}, delta}
  end

  defp energy(player), do: Map.get(player.counters, "energy", 0)

  def payable?(state, entries, kept) do
    entries
    |> Enum.with_index()
    |> Enum.reduce_while(%{}, fn {entry, i}, deltas ->
      if MapSet.member?(kept, i), do: apply_entry(state, entry, deltas), else: {:cont, deltas}
    end)
    |> is_map()
  end

  defp apply_entry(state, entry, deltas) do
    payable? =
      Enum.all?(Map.get(entry, :resource_requirements, %{}), fn {{pid, kind} = key, need} ->
        player = state.players[pid]
        initial = if kind == :life, do: player.life, else: energy(player)
        initial + Map.get(deltas, key, 0) >= need
      end)

    if payable? do
      {:cont, Map.merge(deltas, Map.get(entry, :resource_changes, %{}), fn _, a, b -> a + b end)}
    else
      {:halt, :unpayable}
    end
  end
end
