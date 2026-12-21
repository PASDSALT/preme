defmodule Preme.Stack.PaymentResources do
  @moduledoc """
  Life and energy dependencies of mana activations (CR 119.4, 107.14, 734.1).

  For each payment, subtract gains already received in this part of the
  activation and include prior spending. The largest such requirement is
  the minimum starting balance that makes all its payments possible. A
  subsequent refund changes the net balance but cannot lower this minimum.
  """

  alias Preme.Events
  alias Preme.Stack.ResourcePlan

  def record(requirements, initial, after_batch, events) do
    Enum.reduce(events, requirements, fn
      %Events.LifeChange{reason: :cost, player_id: pid, delta: delta, new_life: left}, acc
      when delta < 0 ->
        ResourcePlan.require_balance(acc, {pid, :life}, initial.players[pid].life - left)

      %Events.RemovePlayerCounter{kind: "energy", player_id: pid}, acc ->
        ResourcePlan.require_balance(
          acc,
          {pid, :energy},
          energy(initial.players[pid]) - energy(after_batch.players[pid])
        )

      _, acc ->
        acc
    end)
  end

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

  def payable?(state, entries, kept), do: ResourcePlan.payable?(balances(state), entries, kept)

  def balances(state) do
    Enum.reduce(state.players, %{}, fn {pid, p}, acc ->
      acc |> Map.put({pid, :life}, p.life) |> Map.put({pid, :energy}, energy(p))
    end)
  end
end
