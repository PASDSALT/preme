defmodule Preme.Review.VM40 do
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

    {VM, :handle_confirm_may, meta} = p.continuation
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
  test "lexical capture name", do: lexical(:"$let_stack")

  defp damage(zone, transition) do
    s = state(zone)
    obj = s.objects[100]
    creature = %{obj.base | types: [:creature], power: 3, toughness: 3}
    s = put_in(s.objects[100].base, creature)
    body = {:seq, transition ++ [{:tap, {:var, :subject}}, {:deal_damage, {:var, :subject}, 2}]}
    {:ok, done, _} = execute(s, {:let_objects, :subject, :self, body})
    [id] = done.zones.battlefield -- [101]
    assert done.objects[id].tapped?
    assert done.objects[id].damage_marked == 2
  end

  test "control damage unchanged", do: damage(:battlefield, [])

  test "damage returned creature",
    do: damage({:graveyard, :a}, [{:move_zone, {:var, :subject}, :battlefield, %{}}])
end
