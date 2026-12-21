defmodule Preme.VintageCombatPairsTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  import Preme.Test.CopyCost, only: [act: 2, reply: 2, passes: 1]
  alias Preme.{CardStore, Characteristics, CombatState, Engine, Events, TestCardStore}

  @sizes [
    {"Brushwagg", {1, 4}},
    {"Chub Toad", {3, 3}},
    {"Dromosaur", {4, 1}},
    {"Escaped Null", {6, 2}},
    {"Goblin Elite Infantry", {1, 1}},
    {"Jukai Trainee", {3, 3}},
    {"Raging Gorilla", {4, 1}},
    {"Slinking Giant", {1, 4}}
  ]

  defp size(s, id) do
    c = Characteristics.get!(s, id)
    {c.power, c.toughness}
  end

  for {name, expected} <- @sizes do
    test "#{name} changes once in either role and never when unblocked" do
      source = entry(unquote(name))
      cub = entry("Bear Cub")
      {s, [a], [b, c]} = combat([source], [cub, cub])
      open = reply(s, %{})
      assert open.zones.stack == []
      assert size(open, a) == size(s, a)

      for blocks <- [%{b => a}, %{b => a, c => a}] do
        assert {:ok, stack, events} = checked_action(s, :b, {:respond, blocks})
        assert %{source_object_id: ^a} = single_event!(events, Events.TriggerQueued)
        assert [_] = stack.zones.stack
        assert size(stack, a) == size(s, a)
        resolved = passes(stack)
        assert size(resolved, a) == unquote(expected)
        assert size(resolved, b) == {2, 2}
      end

      {s, [a], [b]} = combat([cub], [source])
      stack = reply(s, %{b => a})
      assert [_] = stack.zones.stack
      resolved = passes(stack)
      assert size(resolved, b) == unquote(expected)
      assert size(resolved, a) == {2, 2}
    end
  end

  test "Goblin Cadets switch sides and leave combat in both roles" do
    for side <- [:a, :b] do
      cards = %{side => entry("Goblin Cadets")}

      {s, [a], [b]} =
        combat([Map.get(cards, :a, entry("Bear Cub"))], [Map.get(cards, :b, entry("Bear Cub"))])

      {cadets, other} = if side == :a, do: {a, :b}, else: {b, :a}
      target = reply(s, %{b => a})
      assert %{kind: :choose_targets, player_id: ^side} = target.pending_prompt
      done = target |> reply([{:player, other}]) |> passes()
      assert Characteristics.get!(done, cadets).controller_id == other
      refute CombatState.attacking?(done.combat, cadets)
      refute CombatState.blocking?(done.combat, cadets)
    end
  end

  defp attack(name, count, first \\ "Bear Cub") do
    assert {:ok, s, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b],
               step: :beginning_of_combat,
               predefined_tokens: CardStore.predefined_tokens(TestCardStore.default!()),
               players: %{
                 a: %{
                   battlefield: [entry(first), entry("Bear Cub"), entry(name)],
                   library: [entry("Forest")]
                 },
                 b: %{battlefield: [entry("Hill Giant")]}
               }
             })

    [one, two, source, target] = s.zones.battlefield
    attackers = Map.new(Enum.take([one, two], count), &{&1, {:player, :b}})
    {s |> passes() |> reply(attackers), one, source, target}
  end

  defp order(%{pending_prompt: %{kind: :order_triggers, options: %{trigger_ids: ids}}} = s) do
    assert length(ids) == 2
    reply(s, ids)
  end

  defp order(s), do: s

  defp drain(%{zones: %{stack: []}, pending_prompt: nil} = s), do: s
  defp drain(%{pending_prompt: nil} = s), do: drain(passes(s))

  for {name, bonus, keywords} <- [
        {"Agents of S.H.I.E.L.D.", 1, []},
        {"Peggy Carter, Secret Agent", 0, [:indestructible]},
        {"Black Panther, Claws of Bast", 1, []},
        {"Angelic Exaltation", 2, []},
        {"Thoughtweft Imbuer", 1, []},
        {"Battlegrace Angel", 1, [:lifelink]},
        {"Rafiq of the Many", 1, [:double_strike]},
        {"Squall, SeeD Mercenary", 0, [:double_strike]},
        {"Black Widow, Double Agent", 0, [:first_strike, :menace]}
      ] do
    test "#{name} rewards the sole declared creature, not the source" do
      name = unquote(name)
      {pair, one, _, _} = attack(name, 2)
      assert pair.zones.stack == [] and pair.pending_prompt == nil
      assert size(pair, one) == {2, 2}
      {s, one, source, _} = attack(name, 1)
      stack = order(s)

      assert length(stack.zones.stack) ==
               if(name in ["Battlegrace Angel", "Rafiq of the Many"], do: 2, else: 1)

      done = drain(stack)
      assert size(done, one) == {2 + unquote(bonus), 2 + unquote(bonus)}
      assert size(done, source) == size(s, source)
      for kw <- unquote(keywords), do: assert(kw in Characteristics.get!(done, one).keywords)

      if name == "Black Panther, Claws of Bast",
        do: assert(done.objects[one].counters == %{"+1/+1" => 1})
    end
  end

  test "Angelic Benediction may tap a defender and also grants exalted" do
    {s, one, _, target} = attack("Angelic Benediction", 1)
    choose = order(s)
    assert %{kind: :choose_targets} = choose.pending_prompt
    stack = reply(choose, [{:object, target}])

    for tap <- [true, false] do
      first = passes(stack)
      ask = if first.pending_prompt, do: first, else: passes(first)
      assert %{kind: :confirm_may} = ask.pending_prompt
      done = ask |> reply(tap) |> drain()
      assert done.objects[target].tapped? == tap
      assert size(done, one) == {3, 3}
    end
  end

  test "HYDRA Infiltration targets only the opponent and transfers one life" do
    {s, _, _, _} = attack("HYDRA Infiltration", 1)
    assert %{kind: :choose_targets, options: %{legal_targets: [{:player, :b}]}} = s.pending_prompt
    done = s |> reply([{:player, :b}]) |> passes()
    assert {done.players.a.life, done.players.b.life} == {21, 19}
  end

  test "Agent 13 creates one Clue for the attacker's controller" do
    {s, _, _, _} = attack("Agent 13, Sharon Carter", 1)
    done = passes(s)
    assert [id] = done.zones.battlefield -- s.zones.battlefield
    assert "Clue" in Characteristics.get!(done, id).subtypes
    assert done.objects[id].controller_id == :a
  end

  test "Tempered in Solitude exiles the top land and permits playing it this turn" do
    {s, _, source, _} = attack("Tempered in Solitude", 1)
    done = passes(s)
    assert [id] = done.zones.exile
    assert done.objects[id].base.name == "Forest"
    blocks = passes(done)
    main = blocks |> reply(%{}) |> passes() |> passes() |> passes()
    action = {:play_land, id, %{with: source}}
    assert action in Engine.legal_actions(main, :a)
    assert id not in act(main, action).zones.exile
  end

  test "each subset of three attackers checks the controller and sole identity" do
    for holder <- [:a, :b] do
      squad = [entry("Bear Cub"), entry("Bear Cub"), entry("Agents of S.H.I.E.L.D.")]

      players = %{
        a: %{battlefield: if(holder == :a, do: squad, else: List.duplicate(entry("Bear Cub"), 3))},
        b: %{battlefield: if(holder == :b, do: [entry("Agents of S.H.I.E.L.D.")], else: [])}
      }

      {:ok, s, _} =
        Engine.from_setup(%{turn_order: [:a, :b], step: :beginning_of_combat, players: players})

      ids = Enum.take(s.zones.battlefield, 3)
      ready = passes(s)

      for mask <- 0..7 do
        selected = for {id, bit} <- Enum.zip(ids, [1, 2, 4]), Bitwise.band(mask, bit) != 0, do: id
        announced = reply(ready, Map.new(selected, &{&1, {:player, :b}}))
        reward = if holder == :a and length(selected) == 1, do: selected, else: []
        assert length(announced.zones.stack) == length(reward)
        done = drain(announced)

        for id <- ids do
          {p, t} = size(s, id)
          delta = if id in reward, do: 1, else: 0
          assert size(done, id) == {p + delta, t + delta}
        end
      end
    end
  end

  test "one blocker assigned to two attackers triggers only once" do
    toad = card("Chub Toad")

    extra = %{
      id: {:line, 2},
      line: 2,
      kind: :static,
      filter: :self,
      modifications: [{:rule, {:block_additional, 1}}]
    }

    blocker = %{card_def: %{toad | abilities: toad.abilities ++ [extra]}}
    {s, [a, b], [guard]} = combat([entry("Bear Cub"), entry("Bear Cub")], [blocker], 2)
    stack = reply(s, %{guard => [a, b]})
    assert [_] = stack.zones.stack
    assert size(passes(stack), guard) == {3, 3}
  end

  test "both roles trigger in active-player order" do
    {s, [toad], [giant]} = combat([entry("Chub Toad")], [entry("Slinking Giant")])
    assert {:ok, stack, events} = checked_action(s, :b, {:respond, %{giant => toad}})
    assert for(%Events.TriggerStacked{source_object_id: id} <- events, do: id) == [toad, giant]
    first = passes(stack)
    assert size(first, giant) == {1, 4}
    assert size(first, toad) == {1, 1}
    assert size(passes(first), toad) == {3, 3}
  end

  test "Mobilize changes the creature count at resolution but not the declaration" do
    {s, pack, banner, _} = attack("Angelic Exaltation", 1, "Dalkovan Packbeasts")
    assert %{kind: :order_triggers, options: %{triggers: triggers}} = s.pending_prompt
    ids = Map.new(triggers, &{&1.source_object_id, &1.id})
    {p, t} = size(s, pack)

    for {bottom, top, bonus} <- [{banner, pack, 5}, {pack, banner, 2}] do
      done = s |> reply([ids[bottom], ids[top]]) |> drain()
      assert length(done.zones.battlefield -- s.zones.battlefield) == 3
      assert size(done, pack) == {p + bonus, t + bonus}
    end
  end
end
