defmodule Preme.TVTriggersTest do
  use ExUnit.Case, async: true

  import Preme.Test.Vintage

  alias Preme.{Characteristics, Engine, ManaPool}

  defp game(board, hand, other \\ []) do
    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        active_player_id: :a,
        step: :precombat_main,
        players: %{
          a: %{battlefield: board, hand: Enum.map(hand, &entry/1)},
          b: %{battlefield: other}
        }
      })

    pool = Enum.reduce([:W, :G, :R, :U, :C], ManaPool.new(), &ManaPool.add(&2, &1, 4))
    put_in(state.players.a.mana_pool, pool)
  end

  defp act(s, action) do
    pid = if s.pending_prompt, do: s.pending_prompt.player_id, else: s.priority_player_id

    case checked_action(s, pid, action) do
      {:ok, next, _} -> next
      {:awaiting_input, _, _, next, _} -> next
      other -> flunk(inspect({action, other}, limit: 8))
    end
  end

  defp respond(s, answer), do: act(s, {:respond, answer})
  defp resolve(s), do: s |> act(:pass_priority) |> act(:pass_priority)
  defp activate(s, oid, line), do: act(s, {:activate_ability, oid, {:line, line}})

  defp cast(s, payment) do
    [oid] = s.zones[{:hand, :a}]
    s |> act({:cast_spell, oid}) |> respond(%{pay: payment})
  end

  for {name, cost} <- [
        {"Arcbound Ravager", %{C: 2}},
        {"Arcbound Mouser", %{W: 1}},
        {"Arcbound Slith", %{C: 2}},
        {"Arcbound Stinger", %{C: 2}},
        {"Arcbound Worker", %{C: 1}}
      ] do
    test "#{name} enters with a counter before state-based actions" do
      s = game([], [unquote(name)]) |> cast(unquote(Macro.escape(cost))) |> resolve()
      [id] = s.zones.battlefield
      assert s.objects[id].counters == %{"+1/+1" => 1}
      assert Characteristics.get!(s, id).power == 1
      assert s.zones.stack == []
    end
  end

  test "modular uses the last counter count and can target an opponent's artifact creature" do
    s = game([entry("Sol Ring"), entry("Bear Cub")], ["Arcbound Ravager"], [entry("Ornithopter")])
    [ring, cub, flyer] = s.zones.battlefield
    s = s |> cast(%{C: 2}) |> resolve()
    [ravager] = s.zones.battlefield -- [ring, cub, flyer]
    s = s |> activate(ravager, 1) |> respond([ring]) |> resolve()
    assert s.objects[ravager].counters == %{"+1/+1" => 2}

    s = s |> activate(ravager, 1) |> respond([ravager])
    assert s.pending_prompt.kind == :choose_targets
    assert s.pending_prompt.options.legal_targets == [{:object, flyer}]
    s = s |> respond([{:object, flyer}]) |> resolve()
    assert s.pending_prompt.kind == :confirm_may
    assert respond(s, false).objects[flyer].counters == %{}
    s = s |> respond(true) |> resolve()
    assert s.objects[flyer].counters == %{"+1/+1" => 2}
    assert s.zones.stack == []
  end

  test "Disciple targets an opponent on an artifact land's death and offers the choice later" do
    s = game([entry("Disciple of the Vault"), entry("Ancient Den")], ["Arcbound Ravager"])
    [disciple, land] = s.zones.battlefield
    s = s |> cast(%{C: 2}) |> resolve()
    [ravager] = s.zones.battlefield -- [disciple, land]
    s = s |> activate(ravager, 1) |> respond([land])
    assert s.pending_prompt.options.legal_targets == [{:player, :b}]
    s = s |> respond([{:player, :b}]) |> resolve()
    assert s.pending_prompt.kind == :confirm_may
    assert respond(s, false).players.b.life == 20
    assert respond(s, true).players.b.life == 19
  end

  for name <- [
        "Exalted Angel",
        "Doubtless One",
        "El-Hajjâj",
        "Horned Cheetah",
        "Kjeldoran Gargoyle",
        "Mourning Thrull",
        "Warrior Angel",
        "Zebra Unicorn"
      ] do
    test "#{name} gains life on resolution equal to actual damage" do
      {s, [source], []} = combat([entry(unquote(name))], [])
      power = Characteristics.get!(s, source).power
      s = s |> respond(%{}) |> resolve()
      assert s.players.b.life == 20 - power
      assert s.players.a.life == 20
      assert [_] = s.zones.stack
      assert resolve(s).players.a.life == 20 + power
    end
  end

  test "the Angel also triggers on noncombat damage dealt to a creature" do
    s = game([entry("Exalted Angel")], ["Prey Upon"], [entry("Bear Cub")])
    [angel, cub] = s.zones.battlefield
    [fight] = s.zones[{:hand, :a}]

    s =
      s
      |> act({:cast_spell, fight})
      |> respond([{:object, angel}])
      |> respond([{:object, cub}])
      |> respond(%{pay: %{G: 1}})
      |> resolve()

    assert s.players.a.life == 20
    assert resolve(s).players.a.life == 24
  end

  test "the Shaman ignores mana abilities and damages the activating player first" do
    s = game([entry("Sol Ring"), entry("Prodigal Sorcerer")], [], [entry("Burning-Tree Shaman")])
    [ring, mage, _] = s.zones.battlefield
    s = activate(s, ring, 1)
    assert s.zones.stack == []
    s = s |> activate(mage, 1) |> respond([{:player, :b}])
    assert [_, _] = s.zones.stack
    s = resolve(s)
    assert s.players.a.life == 19
    assert s.players.b.life == 20
    assert resolve(s).players.b.life == 19
  end

  test "the Hooligan checks the mana spent even when both colors remain available" do
    s = game([], ["Tin Street Hooligan"], [entry("Sol Ring")])
    [ring] = s.zones.battlefield
    red = s |> cast(%{R: 2}) |> resolve()
    assert ring in red.zones.battlefield
    assert red.zones.stack == []
    assert red.pending_prompt == nil

    green = s |> cast(%{R: 1, G: 1}) |> resolve()
    assert green.pending_prompt.options.legal_targets == [{:object, ring}]
    green = green |> respond([{:object, ring}]) |> resolve()
    refute ring in green.zones.battlefield
  end

  test "equipped combat damage charges the Jitte and the three modes pay immediately" do
    {s, [giant, blade], [cub]} =
      combat(
        [
          %{card_def: card("Hill Giant"), label: :host},
          %{card_def: card("Umezawa's Jitte"), attached_to_label: :host}
        ],
        [entry("Bear Cub")]
      )

    s = s |> respond(%{}) |> resolve()
    assert s.objects[blade].counters == %{}
    s = resolve(s)
    assert s.objects[blade].counters == %{"charge" => 2}

    choosing = activate(s, blade, 2)
    assert choosing.pending_prompt.kind == :choose_modes
    assert respond(choosing, :cancel).objects[blade].counters == %{"charge" => 2}
    pump = respond(choosing, [1])
    assert pump.objects[blade].counters == %{"charge" => 1}
    assert Characteristics.get!(pump, giant).power == 3
    assert Characteristics.get!(resolve(pump), giant).power == 5

    shrink = choosing |> respond([2]) |> respond([{:object, cub}]) |> resolve()
    assert Characteristics.get!(shrink, cub).toughness == 1
    gain = shrink |> activate(blade, 2) |> respond([3]) |> resolve()
    assert gain.players.a.life == 22
    assert gain.objects[blade].counters == %{}
    refute {:activate_ability, blade, {:line, 2}} in Engine.legal_actions(gain, :a)
  end

  test "the Hooligan's entry trigger retains its payment when the creature leaves" do
    s = game([], ["Tin Street Hooligan", "Unsummon"], [entry("Sol Ring")])
    [hooligan, bounce] = s.zones[{:hand, :a}]
    [ring] = s.zones.battlefield

    s =
      s
      |> act({:cast_spell, hooligan})
      |> respond(%{pay: %{R: 1, G: 1}})
      |> resolve()
      |> respond([{:object, ring}])

    [goblin] = s.zones.battlefield -- [ring]

    s =
      s
      |> act({:cast_spell, bounce})
      |> respond([{:object, goblin}])
      |> respond(%{pay: %{U: 1}})
      |> resolve()

    refute goblin in s.zones.battlefield
    refute ring in resolve(s).zones.battlefield
  end

  test "the Jitte's first mode remembers its wearer when the Equipment leaves" do
    s =
      game(
        [
          %{card_def: card("Bear Cub"), label: :host},
          %{
            card_def: card("Umezawa's Jitte"),
            attached_to_label: :host,
            counters: %{"charge" => 1}
          }
        ],
        ["Shatter"]
      )

    [cub, blade] = s.zones.battlefield
    [spell] = s.zones[{:hand, :a}]

    s =
      s
      |> activate(blade, 2)
      |> respond([1])
      |> act({:cast_spell, spell})
      |> respond([{:object, blade}])
      |> respond(%{pay: %{R: 1, C: 1}})
      |> resolve()

    refute blade in s.zones.battlefield
    assert Characteristics.get!(resolve(s), cub).power == 4
  end
end
