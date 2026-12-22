defmodule Preme.CostLimits do
  @moduledoc """
  Duplicate limits in diagnostic order. Text accepts a subset of executable
  forms. At spell lock only the random discard limit spans multiple lines.
  """
  @spec check(list(), :text | :ir | :locked) :: :ok | {:error, {atom(), list()}}
  def check([_, _ | _] = costs, context) do
    Enum.find_value(checks(), :ok, fn {scope, error, matches} ->
      if applies?(scope, context) and Enum.count(costs, matches) > 1, do: {:error, {error, costs}}
    end)
  end

  def check(_, _), do: :ok

  defp applies?(:all, _), do: true
  defp applies?(:both, context), do: context in [:text, :ir]
  defp applies?(scope, context), do: scope == context

  defp checks do
    [
      {:both, :duplicate_tap_cost, &(&1 == :tap)},
      {:both, :duplicate_tap_grantor_cost, &(&1 == {:tap_object, :grantor})},
      {:both, :duplicate_tap_objects_cost, &match?({:tap_objects, _, _}, &1)},
      {:ir, :duplicate_tap_creatures_total_power_cost,
       &match?({:tap_creatures_total_power, _}, &1)},
      {:both, :duplicate_sacrifice_self_cost, &(&1 == {:sacrifice, :self})},
      {:both, :duplicate_sacrifice_cost, &match?({:sacrifice, _, _}, &1)},
      {:both, :duplicate_discard_self_cost, &(&1 == {:discard, :self})},
      {:both, :duplicate_discard_hand_cost, &(&1 == :discard_hand)},
      {:both, :duplicate_discard_cost, &match?({:discard, _, _}, &1)},
      {:all, :duplicate_discard_random_cost, &match?({:discard_random, _, _}, &1)},
      {:text, :duplicate_exile_self_cost, &(&1 == {:exile, :self})},
      {:text, :duplicate_exile_from_graveyard_cost, &(&1 == {:exile_from_graveyard, :self})},
      {:text, :duplicate_return_to_hand_cost, &(&1 == {:return_to_hand, :self})},
      {:text, :duplicate_return_to_hand_other_cost, &match?({:return_to_hand, _, _}, &1)},
      {:text, :duplicate_reveal_from_hand_cost, &match?({:reveal_from_hand, _, _}, &1)},
      {:both, :duplicate_mana_cost, &match?({:mana, _}, &1)},
      {:ir, :duplicate_loyalty_cost, &match?({:loyalty, _}, &1)},
      {:both, :duplicate_pay_life_cost, &match?({:pay_life, _}, &1)},
      {:both, :duplicate_pay_energy_cost, &match?({:pay_energy, _}, &1)},
      {:ir, :duplicate_reveal_self_cost, &(&1 == :reveal_self_from_hand)},
      {:ir, :duplicate_return_unblocked_attacker_cost,
       &match?({:return_unblocked_attacker, _}, &1)},
      {:text, :duplicate_remove_counters_cost, &match?({:remove_counters, :self, _, _}, &1)},
      {:text, :duplicate_add_counters_cost, &match?({:add_counters, :self, _, _}, &1)}
    ]
  end
end
