defmodule Preme.ContextualFilterTest do
  use ExUnit.Case, async: true
  alias Preme.{CombatState, GameState, Predicate}

  test "live and departed objects supply combat and history facts under negation" do
    obj = %{
      object_id: 7,
      entered_turn: 1,
      kind: :card,
      zone: :battlefield,
      tapped?: true,
      counters: %{"charge" => 1}
    }

    source = %{object_id: 8, attached_to: 7, zone: :battlefield}

    state =
      struct(GameState,
        objects: %{7 => obj, 8 => source},
        combat: %CombatState{attackers: %{7 => {:player, :bob}}}
      )

    state = put_in(state.turn_history.damage_dealt_this_turn, MapSet.new([{8, 7}]))
    state = put_in(state.turn_history.combat_damage_to_players, MapSet.new([{8, :bob}]))

    caller = %{
      controller_id: :alice,
      source_object_id: 8,
      x_value: 3,
      source_power: 4,
      choices: %{color: :red, type: "Elf"},
      chosen_targets: %{t1: []}
    }

    chars = %{controller_id: :bob, mana_value: 3, colors: [:red], subtypes: ["Elf"]}
    gone = struct(Preme.LKI, Map.put(obj, :attacking?, true))

    for {s, o} <- [{state, obj}, {%{state | combat: nil}, gone}] do
      ctx = Predicate.context_for_object(s, o, caller)

      for pred <- [
            :attached,
            :attacking,
            :attacking_or_blocking,
            :tapped,
            :was_dealt_damage,
            :dealt_damage_by_self_this_turn,
            :controller_dealt_combat_damage_by_self_this_turn,
            {:has_counter, "charge"},
            {:not_in_slot, :t1},
            {:mana_value_eq, :x},
            {:mana_value_cmp, :lte, :x},
            {:mana_value_cmp, :lte, {:source_stat, :power}},
            {:color, {:chosen, :color}},
            {:subtype, {:chosen, :type}}
          ] do
        assert Predicate.matches_object?(chars, pred, ctx), inspect(pred)
        refute Predicate.matches_object?(chars, {:not, pred}, ctx), inspect(pred)
      end
    end
  end

  test "a missing caller input never makes a negated predicate true" do
    for pred <- [
          {:mana_value_eq, :x},
          {:not_in_slot, :t1},
          {:subtype, {:chosen, :type}},
          {:mana_value_cmp, :lte, {:source_stat, :power}}
        ] do
      assert_raise KeyError, fn ->
        Predicate.matches_object?(%{mana_value: 1, subtypes: []}, {:not, pred}, %{})
      end
    end
  end

  test "a new predicate cannot read an undeclared context key" do
    {:ok, types} = Code.Typespec.fetch_types(Predicate)

    {:type, {:context, {:type, _, :map, fields}, []}} =
      Enum.find(types, fn {_, {name, _, _}} -> name == :context end)

    declared = for {:type, _, _, [{:atom, _, k}, _]} <- fields, into: MapSet.new(), do: k
    ast = File.read!("lib/preme/predicate/match.ex") |> Code.string_to_quoted!()

    {_, reads} =
      Macro.prewalk(ast, MapSet.new(), fn
        {{:., _, [{:__aliases__, _, [:Map]}, _]}, _, [{:ctx, _, _}, key | _]} = node, set
        when is_atom(key) ->
          {node, MapSet.put(set, key)}

        {:fact!, _, [{:ctx, _, _}, key]} = node, set when is_atom(key) ->
          {node, MapSet.put(set, key)}

        node, set ->
          {node, set}
      end)

    assert MapSet.size(reads) > 0
    missing = MapSet.difference(reads, declared)

    assert missing == MapSet.new(),
           "provide #{inspect(missing)} in predicate.ex before reading in predicate/match.ex"
  end
end
