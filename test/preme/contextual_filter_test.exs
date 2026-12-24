defmodule Preme.ContextualFilterTest do
  use ExUnit.Case, async: true
  alias Preme.{CombatState, GameState, Predicate}

  # Instantiate each accepted head, including predicates restricted to particular modes.
  defp predicates do
    ast = File.read!("lib/preme/ir/validator.ex") |> Code.string_to_quoted!()

    {_, heads} =
      Macro.prewalk(ast, [], fn
        {:defp, _, [head, _]} = node, acc ->
          head =
            case head do
              {:when, _, [h, _]} -> h
              h -> h
            end

          case head do
            {:do_validate_predicate, _, [p, _, _]} -> {node, [p | acc]}
            _ -> {node, acc}
          end

        node, acc ->
          {node, acc}
      end)

    atoms = Preme.IR.Validator.manifest_tables().predicate_atoms
    Enum.uniq(atoms ++ Enum.flat_map(heads, &examples/1))
  end

  defp examples({var, _, nil}) when var in [:atom, :other], do: []
  defp examples({{:comb, _, nil}, _}), do: [{:and, [:token, :tapped]}, {:or, [:token, :tapped]}]
  defp examples(head), do: [sample(head)]

  defp sample({:{}, _, items}), do: List.to_tuple(Enum.map(items, &sample/1))
  defp sample({a, b}), do: {sample(a), sample(b)}

  defp sample({var, _, nil}) do
    Map.fetch!(
      %{
        t: :artifact,
        s: "Elf",
        st: :legendary,
        c: :red,
        kw: :flying,
        rel: :you,
        id: :t1,
        name: "Body",
        z: :battlefield,
        oid: 7,
        stat: :power,
        op: :lte,
        n: 3,
        kind: "charge",
        zone_req: :any,
        inner: :tapped
      },
      var
    )
  end

  defp sample(atom) when is_atom(atom), do: atom

  test "every predicate has target and cost wording, alone and as a qualifier" do
    for pred <- predicates(),
        filter <- [pred, {:not, pred}],
        plural <- [true, false],
        phrase <- [filter, {:and, [{:type, :creature}, filter]}] do
      assert {:ok, text} = Preme.RulesText.format_predicate(phrase, %{}, plural?: plural)
      assert text != ""
      n = if plural, do: 2, else: 1
      spec = %Preme.TargetSpec{id: :t1, filter: phrase}
      assert {:ok, _} = Preme.RulesText.format_target_spec(spec, {n, n})
      assert {:ok, _} = Preme.RulesText.format_cost_element({:sacrifice, phrase, n})
    end
  end

  test "damage and suspension qualify the creature" do
    assert "creature that wasn't dealt damage this turn" ==
             Preme.RulesText.describe_predicate(
               {:and, [{:type, :creature}, {:not, :was_dealt_damage}]}
             )

    assert "creature that is a suspended card" ==
             Preme.RulesText.describe_predicate({:and, [{:type, :creature}, :suspended_card]})
  end

  test "unknown filters name the missing rule" do
    assert_raise ArgumentError, ~r/missing_rule/, fn ->
      Predicate.matches_object?(%{}, :missing_rule, %{})
    end

    assert_raise ArgumentError, ~r/missing_rule/, fn ->
      Predicate.matches_player?(:alice, :missing_rule, %{})
    end
  end

  test "contextual predicates select the same objects for payments, effects and counts" do
    alias Preme.Stack.{CostCandidates, CounterRemoval}
    alias Preme.IR.Eval

    card = %Preme.CardDefinition{
      name: "Body",
      oracle_id: "body",
      layout: "normal",
      types: [:creature],
      power: 2,
      toughness: 2,
      supported?: true
    }

    obj = %{card_def: card, counters: %{"charge" => 1}}
    board = %{battlefield: [obj, Map.put(obj, :tapped?, true)]}

    {:ok, s, _} =
      Preme.Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: :alice,
        step: :precombat_main,
        seed: 1,
        players: %{alice: board, bob: %{}}
      })

    [src, oid] = s.zones.battlefield
    s = put_in(s.turn_history.damage_dealt_this_turn, MapSet.new([{src, oid}]))
    s = %{s | combat: %CombatState{attackers: %{oid => {:player, :bob}}}}
    ctx = %{controller_id: :alice, source_object_id: src}

    cast = %{
      spell_id: src,
      object_id: src,
      selected_cost_events: [],
      selected_cost_oids: MapSet.new()
    }

    chars = Preme.Characteristics.all(s)

    for pred <- predicates(),
        # Keep the existing history probes even outside their validator modes.
        pred in [:was_dealt_damage, :dealt_damage_by_self_this_turn] or
          Preme.IR.Validator.validate_cost_element({:sacrifice, pred, 1}) == :ok,
        filter <- [pred, {:not, pred}] do
      expected =
        Enum.filter([src, oid], fn id ->
          positive =
            case pred do
              :self ->
                id == src

              :token ->
                false

              :nontoken ->
                true

              {:has_counter, _} ->
                true

              p
              when p in [
                     :attacking,
                     :attacking_or_blocking,
                     :tapped,
                     :was_dealt_damage,
                     :dealt_damage_by_self_this_turn,
                     :other
                   ] ->
                id == oid

              _ ->
                Predicate.matches_object?(
                  chars[id],
                  pred,
                  Predicate.context_for_object(s, s.objects[id], ctx)
                )
            end

          positive == (filter == pred)
        end)

      assert expected == CostCandidates.spell(s, :alice, :sacrifice, filter, cast, chars),
             inspect(filter)

      assert expected ==
               CostCandidates.activation(
                 s,
                 :alice,
                 s.objects[src],
                 :sacrifice,
                 filter,
                 MapSet.new(),
                 chars
               ),
             inspect(filter)

      assert expected == CostCandidates.special_action(s, :alice, :sacrifice, filter, cast, chars),
             inspect(filter)

      assert expected ==
               Enum.map(
                 CounterRemoval.candidates(s, :alice, filter, :any, cast, chars),
                 & &1.object_id
               ),
             inspect(filter)

      assert expected ==
               Preme.Effects.ObjectChoices.controlled_battlefield_candidates(
                 s,
                 :alice,
                 filter,
                 ctx
               ),
             inspect(filter)

      assert length(expected) ==
               Eval.eval_int(s, {:count, {:objects_in, :battlefield, filter}}, ctx, %{}),
             inspect(filter)

      assert Eval.eval_bool(
               s,
               {:any_player_satisfies, :any_player, {:controls_count_cmp, filter, :gte, 1}},
               ctx,
               %{}
             ) == (expected != []),
             inspect(filter)
    end
  end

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

    chars = %{
      types: [:creature],
      supertypes: [],
      keywords: [],
      power: 2,
      name: "Body",
      controller_id: :bob,
      mana_value: 3,
      colors: [:red],
      subtypes: ["Elf"]
    }

    gone = struct(Preme.LKI, Map.put(obj, :attacking?, true))

    for {s, o} <- [{state, obj}, {%{state | combat: nil}, gone}] do
      ctx = Predicate.context_for_object(s, o, caller)

      for pred <- predicates() do
        positive = Predicate.matches_object?(chars, pred, ctx)
        assert is_boolean(positive)
        assert Predicate.matches_object?(chars, {:not, pred}, ctx) == not positive
        assert is_boolean(Predicate.matches_player?(:bob, pred, ctx))
        assert is_boolean(Predicate.matches_player?(:bob, {:not, pred}, ctx))
      end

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

  test "payment predicates cannot depend on unavailable choices or X" do
    for pred <- [
          {:color, {:chosen, :color}},
          {:subtype, {:chosen, :creature_type}},
          {:mana_value_eq, :x},
          {:mana_value_cmp, :lte, :x}
        ] do
      cost = {:sacrifice, {:and, [:permanent, {:not, pred}]}, 1}
      assert {:error, _} = Preme.IR.Validator.validate_cost_element(cost)
      assert {:error, _} = Preme.IR.Validator.validate_spell_cost_list([cost])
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
