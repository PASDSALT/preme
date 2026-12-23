defmodule Preme.Stack.PaymentResources do
  @moduledoc """
  Life and energy resource accounting for mana activations during CR 734.1
  partial rollback (CR 119.4, CR 107.14).

  Bridges `Preme.GameState` and `Preme.Events` with the pure balance planner in
  `Preme.Stack.ResourcePlan`, called by `Preme.Stack` and
  `Preme.Stack.ManaRollback`.

  For each life or energy payment within an activation part, the required
  starting balance is computed as `initial_balance - post_payment_balance`,
  which automatically credits earlier gains and charges earlier spending in the
  same part. Retaining the maximum across all payments yields the minimum
  starting balance that keeps every payment legal; a later refund adjusts the
  net delta in `changes/2` without lowering that watermark.
  """

  alias Preme.Events
  alias Preme.Stack.ResourcePlan

  @doc """
  Updates `requirements` with minimum starting life and energy balances derived
  from `events`, measured relative to `initial` (and `after_batch` for energy
  counter removals).
  """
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

  @doc """
  Returns a map of non-zero net `{player_id, :life | :energy} => delta` changes
  between `before` (or `nil`, returning `%{}`) and `state`.
  """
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

  @doc """
  Returns `true` if the retained subset `kept` of `entries` satisfies all
  recorded life and energy requirements starting from `state`.
  """
  def payable?(state, entries, kept), do: ResourcePlan.payable?(balances(state), entries, kept)

  @doc "Extracts starting `{player_id, :life | :energy} => balance` totals from `state`."
  def balances(state) do
    Enum.reduce(state.players, %{}, fn {pid, p}, acc ->
      acc |> Map.put({pid, :life}, p.life) |> Map.put({pid, :energy}, energy(p))
    end)
  end
end
