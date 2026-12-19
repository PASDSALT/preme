defmodule Preme.PaymentPlanner.Resources do
  @moduledoc """
  Isolate a failed non-mana demand in the current window. A rejection of a
  proposed plan alone proves nothing about another order of activations.
  """

  alias Preme.Effects.OptionalPayment
  alias Preme.Effects.VM
  alias Preme.PaymentPlanner.Independence
  alias Preme.SpecialActions
  alias Preme.Stack
  alias Preme.Stack.ActivationCost
  alias Preme.Stack.CostFeasibility

  def missing(%{spec: %{remaining_costs: []}}, _), do: nil

  def missing(node, actions) do
    costs = node.spec.remaining_costs

    if only_mana_taps?(node, actions) and not reads_tapped?(costs) do
      if failed?(node, costs), do: :unrepairable
    else
      missing_resource(node)
    end
  end

  # CR 601.2g. With only ordinary taps left, tapping can consume
  # availability but cannot replenish any non-mana cost. A predicate
  # explicitly looking for tapped objects can still gain candidates.
  defp only_mana_taps?(node, actions) do
    Enum.all?(actions, &Independence.pure_mana_tap?(node.cat.entries[&1])) and
      not reads_tapped?(node.state.continuous_effects) and
      not Enum.any?(node.spec.snapshot.chars, fn {_, chars} ->
        Enum.any?(chars.abilities, &tap_dependent_layer?/1)
      end)
  end

  defp tap_dependent_layer?(%{kind: kind} = ab) do
    kind in [:static, :static_group] and reads_tapped?(ab)
  end

  defp reads_tapped?(:tapped), do: true
  defp reads_tapped?(term) when is_tuple(term), do: reads_tapped?(Tuple.to_list(term))
  defp reads_tapped?(terms) when is_list(terms), do: Enum.any?(terms, &reads_tapped?/1)
  defp reads_tapped?(term) when is_map(term), do: reads_tapped?(Map.values(term))
  defp reads_tapped?(_), do: false

  defp missing_resource(node) do
    node.spec.remaining_costs
    |> Enum.group_by(&resource/1)
    |> Enum.find_value(fn {kind, costs} ->
      if kind && failed?(node, costs), do: kind
    end)
  end

  defp resource({:pay_life, _}), do: :life
  defp resource({:pay_energy, _}), do: :energy
  defp resource({:remove_counters, :self, _, _}), do: :counters
  defp resource({:loyalty, _}), do: :counters

  defp resource({:remove_counters_among, pred, _, _}) do
    if Independence.fixed_predicate?(pred), do: :counters
  end

  defp resource({:add_counters_other, pred, _, _}) do
    if Independence.fixed_predicate?(pred), do: :battlefield
  end

  defp resource({kind, pred, _}) do
    if Independence.fixed_predicate?(pred), do: zone(kind)
  end

  defp resource(_), do: nil

  defp zone(kind) when kind in [:discard, :discard_random, :reveal_from_hand], do: :hand
  defp zone(:exile_from_graveyard), do: :graveyard

  defp zone(kind) when kind in [:sacrifice, :return_to_hand, :exile_permanent, :tap_objects],
    do: :battlefield

  defp zone(_), do: nil

  defp failed?(%{state: state, ctx: %{pid: pid}, spec: spec}, costs) do
    chars = spec.snapshot.chars

    case state.pending_prompt.continuation do
      {Stack, :handle_pay_mana, %{cast_ctx: cast}} ->
        CostFeasibility.spell(state, pid, cast, costs, chars) != :ok

      {Stack, _, %{source_oid: id, ability: ab}} when is_map_key(state.objects, id) ->
        if costs == spec.remaining_costs do
          ActivationCost.validate(state, pid, state.objects[id], chars[id], ab, chars) != :ok
        else
          CostFeasibility.activation(state, pid, state.objects[id], ab, costs, chars) != :ok
        end

      {VM, _, %{ctx: ctx}} ->
        case OptionalPayment.extract_optional_costs(costs) do
          {:ok, optional} ->
            not OptionalPayment.optional_non_mana_payable?(state, pid, optional, ctx)

          _ ->
            false
        end

      {SpecialActions, :handle_pay_mana, %{action_ctx: ctx}} ->
        SpecialActions.check_non_mana_costs(state, pid, ctx, costs, chars) != :ok

      _ ->
        false
    end
  end

  def repairs(node, actions, resource) do
    if Independence.stable_inventory?(
         node.state,
         node.ctx.pid,
         node.spec.snapshot,
         node.cat.entries
       ) do
      relevant = Enum.filter(actions, &changes?(node.cat.entries[&1].ability, resource))
      # A conditional or interacting producer may itself require an enabler.
      if Enum.any?(relevant, &dependent?(node.cat.entries[&1].ability)),
        do: relevant ++ (actions -- relevant),
        else: relevant
    else
      actions
    end
  end

  defp dependent?(ab), do: ab[:activation_condition] != nil or ab.cost != [:tap]

  defp changes?(ab, resource) do
    effect?(ab.effect, resource) or Enum.any?(ab.cost, &cost?(&1, resource))
  end

  defp effect?({:seq, ops}, resource), do: Enum.any?(ops, &effect?(&1, resource))
  defp effect?({op, _, _}, _) when op in [:add_mana, :add_mana_choice], do: false
  defp effect?({op, _, _, _}, _) when op in [:add_mana, :add_mana_choice], do: false
  # Without replacement effects, even lifelink can at most offset the
  # controller's own damage. Neither result funds an extra life payment.
  defp effect?({:deal_damage, :controller, _}, _), do: false
  defp effect?({:change_life, :gain, :controller, _}, resource), do: resource == :life
  defp effect?({:change_life, :lose, :controller, _}, _), do: false
  defp effect?({:modify_player_counters, :add, _, "energy", _}, r), do: r == :energy
  defp effect?({:move_counter, _, _, _}, r), do: r == :counters
  defp effect?({:modify_counters, _, _, _, _}, r), do: r == :counters
  defp effect?(_, _), do: true

  defp cost?(:tap, _), do: false
  defp cost?({:mana, _}, _), do: false
  defp cost?({kind, _}, r) when kind in [:discard, :sacrifice], do: r == :graveyard
  defp cost?({kind, _, _}, r) when kind in [:discard, :sacrifice], do: r == :graveyard
  defp cost?({:return_to_hand, _}, r), do: r == :hand
  defp cost?({:return_to_hand, _, _}, r), do: r == :hand
  defp cost?({:add_counters, _, _, _}, r), do: r == :counters
  defp cost?({:remove_counters, _, _, _}, _), do: false
  defp cost?({kind, _}, _) when kind in [:pay_life, :pay_energy], do: false
  defp cost?(_, _), do: true
end
