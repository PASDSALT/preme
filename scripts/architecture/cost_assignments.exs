# Exercise the public Stack entry points against both compiled engines.
defmodule CostAssignments do
  alias Preme.{CardDefinition, CardStore, Prompt, Stack}
  alias Preme.Oracle.Setup

  def run do
    card = %CardDefinition{
      oracle_id: "c",
      name: "Creature",
      layout: "normal",
      types: [:creature],
      power: 2,
      toughness: 2,
      abilities: [],
      supported?: true
    }

    pair = ["Creature", "Creature"]

    alice = %{
      "filler" => 0,
      "battlefield" => ["Creature" | pair],
      "graveyard" => pair,
      "hand" => pair
    }

    scenario = %{"setup" => %{"alice" => alice, "bob" => %{"filler" => 0}}}
    {:ok, state, _} = Setup.build(scenario, CardStore.new([card]))
    [source, second, _] = field = state.zones.battlefield
    hand = state.zones[{:hand, :alice}]
    grave = state.zones[{:graveyard, :alice}]
    state = put_in(state.objects[source].counters, %{"a" => 2, "b" => 1})
    cast = %{spell_id: source, selected_cost_oids: MapSet.new(), selected_cost_events: []}

    costs = [
      [],
      [:tap, {:tap_objects, :any, 3}],
      [{:tap_objects, :any, 1}, {:tap_creatures_total_power, 4}],
      [{:tap_creatures_total_power, 1}, {:tap_creatures_total_power, 1}],
      [{:sacrifice, :any, 2}, {:return_to_hand, :any, 2}],
      [{:sacrifice, :self}, {:return_to_hand, :self}],
      [{:discard, :any, 2}, {:discard_random, :any, 1}],
      [{:reveal_from_hand, :any, 2}, {:discard, :any, 2}],
      [{:exile_from_graveyard, :any, 3}],
      [{:sacrifice, :self, 1}, {:sacrifice, :any, 2}],
      [{:sacrifice, :any, 4}]
    ]

    checks =
      for cost <- costs,
          fun <- [:handle_pay_mana, :handle_activate_pay_mana, :handle_mana_ability_pay_mana] do
        ctx = %{
          source_oid: source,
          ability: %{cost: cost},
          cast_ctx: Map.put(cast, :non_mana_costs, cost)
        }

        Stack.check_pre_mana_battlefield_costs(state, :alice, prompt(fun, ctx, :pay_mana))
      end

    record("feasibility", checks)

    variants = [
      {:sacrifice, field, [{:return_to_hand, :self, 1}]},
      {:return, field, [{:sacrifice, :any, 2}]},
      {:exile_permanent, field, [{:exile_permanent, :other, 2}]},
      {:discard, hand, [{:discard, :any, 1}]},
      {:reveal_from_hand, hand, []},
      {:exile_from_graveyard, grave, [{:exile_from_graveyard, :any, 1}]},
      {:add_counters_other, field, []},
      {:tap, field, [{:tap_creatures_total_power, 4}]},
      {:tap, field, [{:tap_objects, :self, 1}]}
    ]

    answers =
      for {kind, ids, rest} <- variants,
          fun <- [
            :handle_pay_cost_objects,
            :handle_activate_pay_cost_objects,
            :handle_mana_ability_pay_cost_objects
          ],
          count <- [1, 2, 4],
          order <- [ids, Enum.reverse(ids)],
          prefer <- [nil, hd(ids)],
          excluded <- [MapSet.new(), MapSet.new([second])] do
        ability = %{cost: if(kind == :discard, do: [{:discard_random, :any, 1}], else: [])}

        pay = %{
          source_oid: source,
          ability: ability,
          selected_cost_oids: excluded,
          selected_tap_oids: excluded
        }

        ctx = %{
          cost_kind: kind,
          count: count,
          candidates: order,
          pay_ctx: pay,
          cast_ctx: %{cast | selected_cost_oids: excluded},
          remaining_costs: rest,
          remaining_non_mana: rest
        }

        Stack.solve_pending_cost_prompt(state, prompt(fun, ctx, :pay_cost_objects),
          prefer_non_self: prefer
        )
      end

    record("objects", answers)

    crews =
      for power <- 1..7,
          rest <- [[], [{:tap_objects, :any, 2}], [{:tap_creatures_total_power, 1}]] do
        ctx = %{
          cost_kind: :tap,
          mode: :min_total_power,
          min_power: power,
          candidate_powers: Map.new(field, &{&1, 2}),
          pay_ctx: %{source_oid: source},
          remaining_costs: rest
        }

        Stack.solve_pending_cost_prompt(
          state,
          prompt(:handle_activate_pay_cost_objects, ctx, :pay_cost_objects)
        )
      end

    record("crew", crews)

    counters =
      for total <- 1..4, kind <- [:any, "a", "b"], n <- 0..3 do
        ctx = %{
          total: total,
          cast_ctx: cast,
          candidates: [%{object_id: source, counters: %{"a" => 2, "b" => 1}}],
          remaining_non_mana: [{:remove_counters_among, :any, kind, n}]
        }

        Stack.solve_pending_cost_prompt(
          state,
          prompt(:handle_pay_remove_counters, ctx, :remove_counters)
        )
      end

    record("counters", counters)
  end

  defp prompt(fun, ctx, kind),
    do: struct(Prompt, player_id: :alice, kind: kind, continuation: {Stack, fun, ctx})

  defp record(name, results) do
    digest = :crypto.hash(:sha256, :erlang.term_to_binary(results, [:deterministic]))
    IO.puts("#{name} #{length(results)} #{Base.encode16(digest, case: :lower)}")
  end
end

CostAssignments.run()
