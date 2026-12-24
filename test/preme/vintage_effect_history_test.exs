defmodule Preme.VintageEffectHistoryTest do
  use ExUnit.Case

  alias Preme.{
    CardDefinition,
    Effects.VM,
    Engine,
    Events,
    GameObject,
    GameState,
    IR.Eval,
    IR.Validator,
    Player,
    Zones
  }

  defp state(zone) do
    players = Map.new([:a, :b], &{&1, %Player{id: &1, name: to_string(&1)}})

    card = %CardDefinition{
      name: "Hill",
      layout: "normal",
      oracle_id: "hill",
      types: [:land],
      supported?: true
    }

    obj = %GameObject{
      object_id: 100,
      owner_id: :a,
      controller_id: :a,
      entity_id: 100,
      base: card,
      zone: zone,
      timestamp: 1
    }

    second = %{obj | object_id: 101, entity_id: 101, timestamp: 2}

    {zones, objects} =
      if zone != {:library, :a} do
        {Map.put(Zones.init([:a, :b]), zone, [100, 101]), %{100 => obj, 101 => second}}
      else
        spell = %{card | name: "Source", oracle_id: "source", types: [:sorcery], mana_value: 4}
        src = %{obj | zone: :stack, base: spell, stack_data: %{kind: :spell}}

        {Zones.init([:a, :b]) |> Map.put(zone, [101]) |> Map.put(:stack, [100]),
         %{100 => src, 101 => second}}
      end

    %GameState{
      seed: 1,
      rng: GameState.init_rng(1),
      players: players,
      active_player_id: :a,
      turn_order: [:a, :b],
      zones: zones,
      objects: objects
    }
  end

  defp execute(s, op) do
    assert :ok == Validator.validate_effect(op)
    VM.run(s, op, %{controller_id: :a, source_object_id: 100})
  end

  defp count_moves(producer) do
    op =
      {:let, :m, producer,
       {:change_life, :gain, :controller, {:count_moved, {:var, :m}, :any, :exile}}}

    {:ok, s, ev} = execute(state({:library, :a}), op)

    assert [%Events.MoveZone{to: :exile}] =
             Enum.filter(ev, &match?(%Events.MoveZone{to: :exile}, &1))

    assert {:ok, 1} ==
             Eval.eval_int_checked(
               s,
               {:count_moved, {:var, :m}, :any, :exile},
               %{controller_id: :a},
               %{m: ev}
             )

    assert s.players.a.life == 21
  end

  test "control count exile top", do: count_moves({:exile_top, :controller, 1})
  test "cascade producer tracks exile", do: count_moves({:cascade, :self})

  defp exclude(transition) do
    all = {:objects_in, :battlefield, :any}

    body =
      {:seq, transition ++ [{:may, :controller, {:tap, {:exclude_var, all, {:var, :chosen}}}}]}

    {:awaiting_input, :a, p, s, _} =
      execute(state(:battlefield), {:let_objects, :chosen, :self, body})

    {Preme.Effects.EachPlayer, :handle_answer, meta} = p.continuation
    [id] = s.zones.battlefield -- [101]
    assert [id] == Eval.resolve_objects(s, {:var, :chosen}, meta.ctx, meta.env)
    {:ok, done, _} = Engine.handle_action(s, :a, {:respond, p.id, true})
    assert done.objects[101].tapped?
    refute done.objects[id].tapped?
  end

  test "control exclude unchanged", do: exclude([])

  test "exclude chosen after blink",
    do:
      exclude([
        {:move_zone, {:var, :chosen}, :exile, %{}},
        {:move_zone, {:var, :chosen}, :battlefield, %{}}
      ])

  defp lexical(name) do
    lose = {:may, :controller, {:change_life, :lose, :controller, {:var_int, name}}}

    op =
      {:let_int, name, 3,
       {:let, :loss, lose, {:change_life, :gain, :controller, {:sum_life_lost, {:var, :loss}}}}}

    {:awaiting_input, :a, p, s, _} = execute(state(:battlefield), op)
    {:ok, done, events} = Engine.handle_action(s, :a, {:respond, p.id, true})
    assert [-3, 3] == for(%Events.LifeChange{delta: d} <- events, do: d)
    assert done.players.a.life == 20
  end

  test "control lexical", do: lexical(:amount)

  defp creature_state(zone) do
    s = state(zone)
    obj = s.objects[100]
    creature = %{obj.base | types: [:creature], power: 3, toughness: 3}
    put_in(s.objects[100].base, creature)
  end

  defp damage(zone, transition) do
    s = creature_state(zone)
    body = {:seq, transition ++ [{:tap, {:var, :subject}}, {:deal_damage, {:var, :subject}, 2}]}
    {:ok, done, _} = execute(s, {:let_objects, :subject, :self, body})
    [id] = done.zones.battlefield -- [101]
    assert done.objects[id].tapped?
    assert done.objects[id].damage_marked == 2
  end

  test "control damage unchanged", do: damage(:battlefield, [])

  test "damage returned creature",
    do: damage({:graveyard, :a}, [{:move_zone, {:var, :subject}, :battlefield, %{}}])

  test "cascade records the exile before a cast choice, then the bottom move once" do
    s = state({:library, :a})
    hit = %{s.objects[101].base | types: [:creature], power: 2, toughness: 2, mana_value: 1}
    s = put_in(s.objects[101].base, hit)
    count = {:count_moved, {:var, :moves}, :any, :exile}

    op =
      {:let, :moves, {:cascade, :self},
       {:may, :controller, {:change_life, :gain, :controller, count}}}

    {:awaiting_input, :a, p, s, first} = execute(s, op)
    assert p.kind == :choose_cast_from_exile

    {:awaiting_input, :a, next_prompt, s, second} =
      Engine.handle_action(s, :a, {:respond, p.id, :done})

    {Preme.Effects.EachPlayer, :handle_answer, meta} = next_prompt.continuation
    moves = fn events -> Enum.filter(events, &match?(%Events.MoveZone{}, &1)) end

    assert [%Events.MoveZone{to: :exile}, %Events.MoveZone{to: {:library, :a}}] =
             moves.(first ++ second)

    assert moves.(meta.env.moves) == moves.(first ++ second)
    {:ok, s, _} = Engine.handle_action(s, :a, {:respond, next_prompt.id, true})
    assert s.players.a.life == 21
  end

  for name <- [:"$illegal_vars", :"$moved_objects", :"$let_stack"] do
    test "integer #{name} inside an event producer" do
      lexical(unquote(name))
    end

    test "object and event bindings named #{name} preserve move history" do
      name = unquote(name)
      chosen = {:var, name}

      body =
        {:seq,
         [
           {:move_zone, chosen, :exile, %{}},
           {:let, name, {:move_zone, chosen, :battlefield, %{}},
            {:change_life, :gain, :controller, {:count_moved, chosen, :any, :battlefield}}},
           {:tap, chosen}
         ]}

      {:ok, s, _} = execute(state(:battlefield), {:let_objects, name, :self, body})
      [id] = s.zones.battlefield -- [101]
      assert s.objects[id].tapped?
      assert s.players.a.life == 21
    end
  end

  for kind <- [:deal_damage, :deal_damage_batch, :deal_damage_from] do
    test "#{kind} reaches a blinked creature once" do
      s = creature_state(:battlefield)
      x = {:var, :x}
      hit = damage_op(unquote(kind), x)

      op =
        {:let_objects, :x, :self,
         {:seq, [{:move_zone, x, :exile, %{}}, {:move_zone, x, :battlefield, %{}}, hit]}}

      {:ok, s, ev} = execute(s, op)
      [id] = s.zones.battlefield -- [101]
      assert [{:object, id}] == for(%Events.DealDamage{target: ref} <- ev, do: ref)
      assert s.objects[id].damage_marked == 2
    end
  end

  defp damage_op(:deal_damage, x), do: {:deal_damage, x, 2}
  defp damage_op(:deal_damage_batch, x), do: {:deal_damage_batch, [{x, 2}]}
  defp damage_op(:deal_damage_from, x), do: {:deal_damage_from, :self, x, 2}

  test "a trip through hand breaks the original link" do
    s = creature_state(:battlefield)
    x = {:var, :x}
    all = {:objects_in, :battlefield, :any}

    op =
      {:let_objects, :x, :self,
       {:seq,
        [
          {:move_zone, x, :hand, %{}},
          {:move_zone, {:objects_in, {:hand_of, :controller}, :any}, :battlefield, %{}},
          {:deal_damage, x, 2},
          {:tap, {:exclude_var, all, x}}
        ]}}

    {:ok, s, _} = execute(s, op)
    [id] = s.zones.battlefield -- [101]
    assert s.objects[id].tapped?
    assert s.objects[id].damage_marked == 0
  end

  test "prevention and damage refer to the same returned creature" do
    s = creature_state(:battlefield)
    x = {:var, :x}

    shield =
      {:register_effect, :prevention,
       %{duration: :until_end_of_turn, combat: :any, amount: 1, to: x}}

    op =
      {:let_objects, :x, :self,
       {:seq,
        [
          {:move_zone, x, :exile, %{}},
          {:move_zone, x, :battlefield, %{}},
          shield,
          {:deal_damage, {:objects_in, :battlefield, {:type, :creature}}, 2}
        ]}}

    {:ok, s, _} = execute(s, op)
    [id] = s.zones.battlefield -- [101]
    assert s.objects[id].damage_marked == 1
  end

  test "synchronous batches capture exactly the producer's events" do
    shield =
      {:register_effect, :prevention,
       %{duration: :until_end_of_turn, combat: :any, amount: 1, to: :controller}}

    producer = {:seq, [{:add_mana, :C, 1}, {:add_mana, %{G: 1}, 1}, shield]}
    body = {:may, :controller, {:change_life, :gain, :controller, 1}}
    op = {:seq, [{:change_life, :gain, :controller, 1}, {:let, :seen, producer, body}]}
    {:awaiting_input, :a, p, _, events} = execute(state(:battlefield), op)
    {Preme.Effects.EachPlayer, :handle_answer, meta} = p.continuation
    assert [%Events.LifeChange{} | emitted] = events
    assert [%Events.AddMana{}, %Events.AddMana{}, %Events.RegisterReplacementEffect{}] = emitted
    assert meta.env.seen == emitted
  end

  test "reserved names survive save and restore at a nested choice" do
    alias Preme.Test.Branch

    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        step: :precombat_main,
        players: %{a: %{}, b: %{}}
      })

    for name <- [:"$let_stack", :"$illegal_vars", :"$moved_objects"] do
      gain = {:change_life, :gain, :controller, {:var_int, name}}
      body = {:seq, [{:let_int, name, 3, {:may, :controller, gain}}, gain]}
      op = {:let_int, name, 2, body}
      assert :ok = Validator.validate_effect(op)
      {:awaiting_input, :a, _, paused, _} = VM.run(state, op, %{controller_id: :a})
      start = Branch.start(paused)

      for {answer, expected} <- [{true, 25}, {false, 22}] do
        out = Branch.reply(start, answer)
        assert out.state.players.a.life == expected
        Branch.assert_replay(start, out)
      end
    end
  end
end
