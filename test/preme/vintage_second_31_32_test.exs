defmodule Preme.VintageSecond3132Test do
  use ExUnit.Case, async: true

  alias Preme.Engine

  import Preme.Test.Vintage, only: [entry: 1]

  defp game(spells, lands) do
    mana = Enum.flat_map(lands, fn {name, n} -> List.duplicate(entry(name), n) end)
    bear = Map.put(entry("Bear Cub"), :counters, %{"+1/+1" => 1, "charge" => 2})

    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        step: :precombat_main,
        players: %{
          a: %{
            hand: Enum.map(spells, &entry/1),
            battlefield: [entry("Hill Giant") | mana],
            library: [entry("Island"), entry("Plains")]
          },
          b: %{
            battlefield: [bear, entry("Centaur Courser")],
            counters: %{"poison" => 1, "energy" => 3}
          }
        }
      })

    state
  end

  defp find(s, name, zone \\ :battlefield) do
    Enum.find(s.zones[zone], &(s.objects[&1].base.name == name))
  end

  defp act(s, action) do
    case Engine.handle_action(
           s,
           (s.pending_prompt && s.pending_prompt.player_id) || s.priority_player_id,
           action
         ) do
      {:ok, next, _} ->
        next

      {:awaiting_input, _, _, next, _} ->
        next

      {:error, reason} ->
        flunk(inspect({action, reason, s.pending_prompt && s.pending_prompt.options}))
    end
  end

  defp answer(s, kind, choice) do
    assert %{kind: ^kind, player_id: :a} = s.pending_prompt
    act(s, {:respond, choice})
  end

  defp resolve(s), do: s |> act(:pass_priority) |> act(:pass_priority)

  defp cast(s, name, target \\ nil) do
    id = find(s, name, {:hand, :a})
    pending = act(s, {:cast_spell, id})
    payment = if target, do: answer(pending, :choose_targets, [target]), else: pending
    answer(payment, :pay_mana, :auto_pay)
  end

  defp second_mode(s) do
    assert [_, second] = s.pending_prompt.options.legal_modes
    answer(s, :choose_modes, [second])
  end

  defp shock(s, target), do: s |> cast("Shock", target) |> resolve()

  test "Brutalizer payment gates proliferate and every selected kind increases once" do
    s = game(["Venomous Brutalizer"], [{"Forest", 6}])
    bear = find(s, "Bear Cub")
    offered = s |> cast("Venomous Brutalizer") |> resolve() |> resolve()
    declined = answer(offered, :pay_optional_cost, false)
    assert declined.pending_prompt == nil
    assert declined.players.b.counters == s.players.b.counters
    assert declined.objects[bear].counters == s.objects[bear].counters

    paid = answer(offered, :pay_optional_cost, true)
    done = answer(paid, :proliferate, [{:object, bear}, {:player, :b}])
    assert done.players.b.counters == %{"poison" => 2, "energy" => 4}
    assert done.objects[bear].counters == %{"+1/+1" => 2, "charge" => 3}
  end

  test "Sporesinger second mode permits none and rejects duplicate or counterless choices" do
    s = game(["Adaptive Sporesinger"], [{"Forest", 3}])
    offered = s |> cast("Adaptive Sporesinger") |> resolve() |> second_mode() |> resolve()

    for choices <- [[{:player, :b}, {:player, :b}], [{:object, find(s, "Hill Giant")}]] do
      assert {:error, _} = Engine.handle_action(offered, :a, {:respond, choices})
    end

    done = answer(offered, :proliferate, [])
    assert done.pending_prompt == nil
    assert done.players.b.counters == s.players.b.counters
    bear = find(s, "Bear Cub")
    assert done.objects[bear].counters == s.objects[bear].counters
  end

  test "Volt Charge saves its 3/3 target before lethal damage is checked and Avenged can still destroy it" do
    s = game(["Volt Charge", "Mirrodin Avenged"], [{"Mountain", 3}, {"Swamp", 3}])
    bear = find(s, "Bear Cub")
    target = {:object, bear}
    offered = s |> cast("Volt Charge", target) |> resolve()
    assert offered.objects[bear].damage_marked == 3
    saved = answer(offered, :proliferate, [target])
    assert find(saved, "Bear Cub") == bear
    assert saved.objects[bear].counters["+1/+1"] == 2
    assert saved.players.b.counters == s.players.b.counters
    done = saved |> cast("Mirrodin Avenged", target) |> resolve()
    assert find(done, "Bear Cub", {:graveyard, :b})
    assert find(done, "Island", {:hand, :a})
  end

  test "Avenged can target one's own damaged creature but draws nothing if another copy gets there first" do
    s =
      game(["Shock", "Mirrodin Avenged", "Mirrodin Avenged"], [
        {"Mountain", 1},
        {"Swamp", 2}
      ])

    own = {:object, find(s, "Hill Giant")}
    pending = s |> shock(own) |> cast("Mirrodin Avenged", own) |> cast("Mirrodin Avenged", own)
    done = pending |> resolve() |> resolve()
    assert find(done, "Hill Giant", {:graveyard, :a})
    assert find(done, "Island", {:hand, :a})
    assert find(done, "Plains", {:library, :a})
  end

  test "Ambusher destroy mode filters both controller and damage" do
    s = game(["Shock", "Shock", "Downwind Ambusher"], [{"Mountain", 2}, {"Swamp", 4}])
    own = {:object, find(s, "Hill Giant")}
    enemy = {:object, find(s, "Bear Cub")}

    pending =
      s |> shock(own) |> shock(enemy) |> cast("Downwind Ambusher") |> resolve() |> second_mode()

    assert pending.pending_prompt.options.legal_targets == [enemy]
    done = pending |> answer(:choose_targets, [enemy]) |> resolve()
    assert find(done, "Bear Cub", {:graveyard, :b})
    assert find(done, "Hill Giant")
    assert find(done, "Centaur Courser")
  end

  test "Cutthroat loses its trigger with only friendly damage but destroys a wounded opponent creature" do
    s = game(["Shock", "Fathom Fleet Cutthroat"], [{"Mountain", 1}, {"Swamp", 4}])
    enter = fn ref -> s |> shock(ref) |> cast("Fathom Fleet Cutthroat") |> resolve() end
    friendly = enter.({:object, find(s, "Hill Giant")})
    assert friendly.pending_prompt == nil
    assert friendly.zones.stack == []
    assert find(friendly, "Hill Giant")
    enemy = {:object, find(s, "Centaur Courser")}
    pending = enter.(enemy)
    assert pending.pending_prompt.options.legal_targets == [enemy]
    done = pending |> answer(:choose_targets, [enemy]) |> resolve()
    assert find(done, "Centaur Courser", {:graveyard, :b})
  end
end
