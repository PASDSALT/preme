defmodule Preme.VintageBattleCryTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Characteristics, Engine, Projection}
  alias Preme.Oracle.PlainDataCheck

  for {name, power} <- [
        {"Accorder Paladin", 3},
        {"Goblin Wardriver", 2},
        {"Kuldotha Ringleader", 4},
        {"Loxodon Partisan", 3},
        {"Primaris Chaplain", 3},
        {"Rhox Veteran", 2},
        {"Rosnakht, Heir of Rohgahh", 0},
        {"Sanguine Evangelist", 2},
        {"Signal Pest", 0}
      ] do
    test "#{name} boosts the other attacker but neither itself nor the creature held back" do
      {s, [leader, bear, idle]} = start([unquote(name), "Bear Cub", "Bear Cub"])
      assert :battle_cry in Characteristics.get!(s, leader).keywords
      assert :ok == PlainDataCheck.check_projection(Projection.for_player(s, :b), :b)
      announced = attack(s, [leader, bear])
      stacked = order(announced)

      assert Enum.count(
               stacked.zones.stack,
               &(stacked.objects[&1].stack_data.text == "Battle cry")
             ) == 1

      stats(stacked, bear, 2, 2)
      done = drain(stacked)
      stats(done, bear, 3, 2)
      stats(done, idle, 2, 2)
      assert Characteristics.get!(done, leader).power == unquote(power)
      combat = done |> passes() |> act({:respond, %{}}) |> passes()
      assert combat.players.b.life == 20 - 3 - unquote(power)
    end
  end

  test "Reckless Pyrosurfer only gains the ability after its landfall trigger resolves" do
    {s, [source, bear]} = start(["Reckless Pyrosurfer", "Bear Cub"], [entry("Forest")])
    [land] = s.zones[{:hand, :a}]
    refute :battle_cry in Characteristics.get!(s, source).keywords
    trigger = act(s, {:play_land, land})
    refute :battle_cry in Characteristics.get!(trigger, source).keywords
    after_land = passes(trigger)
    assert :battle_cry in Characteristics.get!(after_land, source).keywords
    assert :ok == PlainDataCheck.check_projection(Projection.for_player(after_land, :a), :a)

    for {main, power} <- [{s, 2}, {after_land, 3}] do
      done = main |> passes() |> attack([source, bear]) |> drain()
      stats(done, source, 2, 2)
      stats(done, bear, power, 2)
    end
  end

  test "Mobilize Warriors receive Battle cry only if they enter before it resolves" do
    {s, [leader, pack]} = start(["Goblin Wardriver", "Dalkovan Packbeasts"])
    ordered = attack(s, [leader, pack])
    assert %{kind: :order_triggers, options: %{triggers: triggers}} = ordered.pending_prompt
    ids = Map.new(triggers, &{&1.source_object_id, &1.id})

    for {bottom, top, expected} <- [{leader, pack, 2}, {pack, leader, 1}] do
      done = ordered |> act({:respond, [ids[bottom], ids[top]]}) |> drain()
      warriors = done.zones.battlefield -- [leader, pack]
      assert length(warriors) == 3
      for id <- warriors, do: stats(done, id, expected, 1)
      stats(done, leader, 2, 2)
      stats(done, pack, 1, 4)
    end
  end

  defp stats(s, id, p, t) do
    assert %{power: ^p, toughness: ^t} = Characteristics.get!(s, id)
  end

  defp start(names, hand \\ []) do
    assert {:ok, s, _} =
             Engine.from_setup(%{
               step: if(hand == [], do: :beginning_of_combat, else: :precombat_main),
               turn_order: [:a, :b],
               players: %{a: %{battlefield: Enum.map(names, &entry/1), hand: hand}, b: %{}}
             })

    {s, s.zones.battlefield}
  end

  defp attack(s, ids) do
    ready = passes(s)
    assert %{kind: :declare_attackers} = ready.pending_prompt
    act(ready, {:respond, Map.new(ids, &{&1, {:player, :b}})})
  end

  defp order(%{pending_prompt: %{kind: :order_triggers, options: %{trigger_ids: ids}}} = s),
    do: act(s, {:respond, ids})

  defp order(s), do: s
  defp drain(%{zones: %{stack: []}} = s), do: s
  defp drain(s), do: drain(passes(s))
  defp passes(s), do: s |> act(:pass_priority) |> act(:pass_priority)

  defp act(s, a) do
    pid = if s.pending_prompt, do: s.pending_prompt.player_id, else: s.priority_player_id

    case checked_action(s, pid, a) do
      {:ok, out, _} -> out
      {:awaiting_input, _, _, out, _} -> out
      err -> flunk(inspect({s.step, a, err}, limit: 8))
    end
  end
end
