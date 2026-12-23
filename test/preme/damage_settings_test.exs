defmodule Preme.DamageSettingsTest do
  use ExUnit.Case, async: true
  alias Preme.{CardDefinition, Engine, Events, Triggers}
  alias Preme.IR.Validator

  @filters %{
    "self" => :self,
    "predicate" => {:predicate, {:and, [{:type, :creature}, {:controller, :you}]}},
    "controller" => :controller,
    "any" => :any,
    "opponent" => :opponent
  }
  @objects %{"x" => 1, "y" => 2, "z" => 3, "w" => 4}
  @players %{"A" => :a, "B" => :b, "C" => :c}

  defp board(abilities) do
    [x, y, z, w] =
      for i <- 1..4 do
        %{
          card_def: %CardDefinition{
            oracle_id: "id#{i}",
            name: "watch#{i}",
            layout: "normal",
            types: if(i == 4, do: [:planeswalker], else: [:creature]),
            power: 2,
            toughness: 5,
            abilities: if(i == 1, do: abilities, else: []),
            supported?: true
          }
        }
      end

    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b, :c],
        players: %{a: %{battlefield: [x, y]}, b: %{battlefield: [z, w]}, c: %{}}
      })

    assert [1, 2, 3, 4] = s.zones.battlefield
    s
  end

  defp ability(event, filter, id) do
    %{
      id: id,
      line: id,
      kind: :triggered,
      event: event,
      filter: filter,
      effect: {:change_life, :gain, :controller, :triggering_damage_amount}
    }
  end

  defp target(nil), do: nil
  defp target(key) when is_map_key(@objects, key), do: {:object, Map.fetch!(@objects, key)}
  defp target(key), do: {:player, Map.fetch!(@players, key)}

  defp observation(%{triggering_event: %{damage_received_by: id, amount: n}}),
    do: {nil, {:object, id}, n}

  defp observation(%{triggering_event: e}), do: {e.source_id, Map.get(e, :target), e.amount}

  # python3 scripts/damage_model.py triggers > test/fixtures/damage_triggers.json
  test "every status, recipient and filter against the independent damage model" do
    [settings, boards] = File.read!("test/fixtures/damage_triggers.json") |> JSON.decode!()
    assert length(Enum.uniq_by(settings, &Enum.take(&1, 3))) == 75

    accepted =
      for {[filter, recipient, status, allowed], id} <- Enum.with_index(settings, 1),
          reduce: [] do
        acc ->
          ab =
            ability(
              {:damage, {String.to_existing_atom(status), String.to_existing_atom(recipient)}},
              Map.fetch!(@filters, filter),
              id
            )

          result = Validator.validate_ability(ab)

          if allowed do
            assert :ok == result
            [ab | acc]
          else
            assert result in [
                     {:error, {:incompatible_trigger_filter, ab.event, ab.filter}},
                     {:error, {:invalid_damage_trigger, ab.event}}
                   ]

            acc
          end
      end
      |> Enum.reverse()

    assert length(accepted) == 28
    initial = board(accepted)

    assert length(boards) == 88

    for [left, combat, source, hits, predictions] <- boards do
      s = put_in(initial.players.c.lost?, left)

      s =
        if source do
          id = Map.fetch!(@objects, source)
          owner = s.objects[id].owner_id

          {after_cost, _} =
            Preme.EventPipeline.apply_event(s, %Events.MoveZone{
              object_id: id,
              from: :battlefield,
              to: {:graveyard, owner},
              reason: :sacrifice
            })

          refute Map.has_key?(after_cost.objects, id)
          assert Map.has_key?(after_cost.lki, id)
          after_cost
        else
          s
        end

      events =
        for [a, b, n] <- hits,
            do: %Events.DealDamage{
              source_id: @objects[a],
              target: target(b),
              amount: n,
              combat?: combat
            }

      {out, _} = Triggers.collect(s, events, s)
      actual = Enum.group_by(out.pending_triggers, & &1.ability_id, &observation/1)
      # In the same three-seat game a departed observer cannot queue
      # triggers, even if the source is still in the observation snapshot.
      departed = put_in(initial.players.a.lost?, true)
      {after_loss, _} = Triggers.collect(departed, events, departed)
      assert after_loss.pending_triggers == []
      assert length(predictions) == length(accepted)

      for {ab, expected} <- Enum.zip(accepted, predictions) do
        want = for [src, to, n] <- expected, do: {@objects[src], target(to), n}

        assert {ab.event, ab.filter, hits, Enum.sort(Map.get(actual, ab.id, []))} ==
                 {ab.event, ab.filter, hits, Enum.sort(want)}
      end
    end
  end

  test "the decoder and validator reject unknown or inapplicable settings" do
    for {status, recipient} <- [unknown: :player, combat: :unknown, noncombat: :self] do
      event = {:damage, {status, recipient}}

      assert {:error, {:invalid_damage_trigger, ^event}} =
               Validator.validate_ability(ability(event, :self, 1))

      assert {:error, _} =
               Preme.Templates.Decoder.Triggers.decode_trigger_event([
                 "damage",
                 Atom.to_string(status),
                 Atom.to_string(recipient)
               ])
    end

    assert {:ok, {:damage, {:combat, :opponent}}} =
             Preme.Templates.Decoder.Triggers.decode_trigger_event([
               "damage",
               "combat",
               "opponent"
             ])
  end

  test "combat damage to an opponent composes and overlapping arms count once" do
    opponent = {:damage, {:combat, :opponent}}
    player = {:damage, {:either, :player}}

    for ev <- [opponent, {:any_of, [player, opponent]}, {:any_of, [opponent, player]}] do
      ab = ability(ev, :self, 1)
      assert :ok = Validator.validate_ability(ab)
      s = board([ab])

      events =
        for pid <- [:a, :b, :c],
            do: %Events.DealDamage{source_id: 1, target: {:player, pid}, amount: 2, combat?: true}

      {out, _} = Triggers.collect(s, events, s)

      assert Enum.map(out.pending_triggers, & &1.triggering_player_id) ==
               if(ev == opponent, do: [:b, :c], else: [:a, :b, :c])
    end
  end

  test "an additional recipient predicate cannot make a planeswalker a creature" do
    ab = ability({:damage, {:combat, :creature}}, :self, 1) |> Map.put(:other_filter, :permanent)
    assert :ok = Validator.validate_ability(ab)
    s = board([ab])

    hits =
      for id <- [3, 4],
          do: %Events.DealDamage{source_id: 1, target: {:object, id}, amount: 2, combat?: true}

    {out, _} = Triggers.collect(s, hits, s)
    assert Enum.map(out.pending_triggers, & &1.triggering_subject) == [{:object, 3}]
  end

  defp shoot(name, event, filter, owner, creature?) do
    ab = ability(event, filter, 1)
    assert :ok = Validator.validate_ability(ab)
    enchantment = %{Preme.Test.Vintage.card("Larceny") | abilities: [ab]}
    source = Preme.Test.Vintage.entry(name)

    players = %{
      a: %{battlefield: [%{card_def: enchantment}]},
      b: %{battlefield: [Preme.Test.Vintage.entry("Bear Cub")]}
    }

    players = update_in(players[owner].battlefield, &(&1 ++ [source]))
    {:ok, s, _} = Engine.from_setup(%{turn_order: [:a, :b], players: players})
    id = Enum.find(s.zones.battlefield, &(s.objects[&1].base.name == name))

    target =
      if creature?,
        do: {:object, Enum.find(s.zones.battlefield, &(s.objects[&1].base.name == "Bear Cub"))},
        else: {:player, :b}

    s =
      if owner == :b do
        effect = %Preme.ContinuousEffect{
          id: 101,
          timestamp: 101,
          controller_id: :a,
          affected_object_ids: MapSet.new([id]),
          duration: :until_end_of_turn,
          modifications: [layer2: {:set_controller, {:player, :a}}]
        }

        %{s | continuous_effects: [effect]}
      else
        s
      end

    assert Preme.Characteristics.get!(s, id).controller_id == :a

    assert {:awaiting_input, :a, %{kind: :choose_targets}, s, _} =
             Engine.handle_action(s, :a, {:activate_ability, id, {:line, 1}})

    assert {:ok, s, _} = Engine.handle_action(s, :a, {:respond, [target]})

    if name == "Mogg Fanatic" do
      refute Map.has_key?(s.objects, id)
      assert s.lki[id].controller_id == :a
    end

    assert {:ok, s, _} = Engine.handle_action(s, :a, :pass_priority)
    assert {:ok, s, events} = Engine.handle_action(s, :b, :pass_priority)

    assert [%Events.DealDamage{source_id: ^id, target: ^target, amount: 1}] =
             Enum.filter(events, &is_struct(&1, Events.DealDamage))

    assert [trigger] = s.zones.stack
    assert s.objects[trigger].stack_data.triggering_event.amount == 1
    assert {:ok, s, _} = Engine.handle_action(s, :a, :pass_priority)
    assert {:ok, s, _} = Engine.handle_action(s, :b, :pass_priority)
    assert s.players.a.life == 21
  end

  test "noncombat triggers see both live creatures and creatures sacrificed as a cost" do
    for status <- [:noncombat, :either],
        recipient <- [:any, :player, :opponent, :creature],
        filter <-
          if(recipient == :opponent,
            do: [:controller, @filters["predicate"]],
            else: [@filters["predicate"]]
          ),
        name <- ["Prodigal Pyromancer", "Mogg Fanatic"] do
      shoot(name, {:damage, {status, recipient}}, filter, :a, recipient == :creature)
    end
  end

  test "damage uses control at sacrifice even when the opponent owns the source" do
    for filter <- [:controller, @filters["predicate"]] do
      shoot("Mogg Fanatic", {:damage, {:noncombat, :opponent}}, filter, :b, false)
    end
  end

  test "an object reference requires agreement on which end of the hit it names" do
    player = {:damage, {:combat, :player}}
    creature = {:damage, {:combat, :creature}}
    effect = {:modify_counters, :add, :triggering_object, "+1/+1", 1}

    for arms <- [[player, creature], [creature, player]] do
      ab = ability({:any_of, arms}, :self, 1)
      assert :ok = Validator.validate_ability(ab)

      assert {:error, {:invalid_triggering_object_context, _}} =
               Validator.validate_ability(%{ab | effect: effect})
    end

    ab = %{ability(creature, :self, 1) | effect: effect}

    assert :ok =
             Validator.validate_ability(%{
               ab
               | event: {:any_of, [creature, {:damage, {:noncombat, :creature}}]}
             })
  end

  test "a self-filtered creature hit identifies the damaged creature for trigger ordering" do
    ab = %{
      ability({:damage, {:combat, :creature}}, :self, 1)
      | effect: {:modify_counters, :add, :triggering_object, "+1/+1", 1}
    }

    assert :ok = Validator.validate_ability(ab)
    s = board([ab])

    hits =
      for id <- [2, 3],
          do: %Events.DealDamage{source_id: 1, target: {:object, id}, amount: 1, combat?: true}

    {out, _} = Triggers.collect(s, hits, s)

    assert Enum.map(out.pending_triggers, &Triggers.for_entity_id/1) ==
             Enum.map([2, 3], &s.objects[&1].entity_id)
  end

  test "all pairs of different damage units conflict in both orders" do
    groups = [
      [either: :self],
      [either: :any, combat: :any, noncombat: :any],
      [combat: :player, noncombat: :opponent, either: :creature]
    ]

    for a <- groups, b <- groups, x <- a, y <- b, x != y do
      arms = [{:damage, x}, {:damage, y}]
      result = Validator.validate_ability(ability({:any_of, arms}, :self, 1))

      if a == b,
        do: assert(result == :ok),
        else: assert(result == {:error, {:ambiguous_trigger_grouping, arms}})
    end
  end
end
