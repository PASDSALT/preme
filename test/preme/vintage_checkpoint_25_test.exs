defmodule Preme.VintageCheckpoint25Test do
  use ExUnit.Case, async: true

  import Preme.Test.Vintage
  import Preme.Test.CopyCost, only: [act: 2, passes: 1, reply: 2]
  alias Preme.{Characteristics, Engine, Events, ManaPool, PaymentPlanner}

  defp board(step, field, extra) do
    a = Map.put(extra, :battlefield, Enum.map(field, &entry/1))

    assert {:ok, s, _} =
             Engine.from_setup(%{turn_order: [:a, :b], step: step, players: %{a: a, b: %{}}})

    put_in(s.players.a.mana_pool, ManaPool.add(ManaPool.new(), :B, 2))
  end

  test "a solitary attacker enables a graveyard return before its bonus is counted" do
    s =
      board(:beginning_of_combat, ["Stalwart Aven", "Angelic Exaltation", "Swamp", "Swamp"], %{
        graveyard: [entry("Bloodsoaked Champion")]
      })

    [aven | _] = s.zones.battlefield
    [champion] = s.zones[{:graveyard, :a}]
    action = {:activate_ability, champion, {:line, 2}}
    refute action in Engine.legal_actions(s, :a)
    attack = s |> passes() |> reply(%{aven => {:player, :b}})
    assert [_] = attack.zones.stack
    assert action in Engine.legal_actions(attack, :a)
    assert Characteristics.get!(passes(attack), aven).power == 2

    assert {:ok, stack, _} =
             PaymentPlanner.auto_pay(act(attack, action), :a, sources: :lands_only)

    ready = passes(stack)
    assert [returned] = ready.zones.battlefield -- s.zones.battlefield
    assert ready.objects[returned].entity_id == s.objects[champion].entity_id
    assert Characteristics.get!(ready, aven).power == 1
    boosted = passes(ready)
    assert Characteristics.get!(boosted, aven).power == 3
    assert Characteristics.get!(boosted, returned).power == 2
  end

  test "a departure trigger resolves above the upkeep activation that caused it" do
    s = board(:upkeep, ["Life Chisel", "Thragtusk", "Caged Zombie"], %{})
    [chisel, tusk, zombie] = s.zones.battlefield
    drain = {:activate_ability, zombie, {:line, 1}}
    refute drain in Engine.legal_actions(s, :a)
    stack = s |> act({:activate_ability, chisel, {:line, 1}}) |> reply([tusk])
    assert [_, _] = stack.zones.stack
    assert drain in Engine.legal_actions(stack, :a)
    assert stack.players.a.life == 20
    beast = passes(stack)
    assert [token] = beast.zones.battlefield -- s.zones.battlefield
    assert "Beast" in Characteristics.get!(beast, token).subtypes
    assert beast.players.a.life == 20
    done = passes(beast)
    assert done.players.a.life == 23
  end

  test "Afterlife resolves before Diabolic Intent opens the library" do
    s =
      board(:precombat_main, ["Syndicate Messenger"], %{
        hand: [entry("Diabolic Intent")],
        library: [entry("Aven Augur"), entry("Island")]
      })

    [messenger] = s.zones.battlefield
    [spell] = s.zones[{:hand, :a}]
    [augur, island] = s.zones[{:library, :a}]
    pay = act(s, {:cast_spell, spell})

    assert {:awaiting_input, :a, %{kind: :pay_cost_objects}, sacrifice, _} =
             PaymentPlanner.auto_pay(pay, :a, [])

    assert {:ok, stack, events} = checked_action(sacrifice, :a, {:respond, [messenger]})
    refute Enum.any?(events, &is_struct(&1, Events.CardsShown))
    assert [_, _] = stack.zones.stack
    first = passes(stack)
    assert [spirit] = first.zones.battlefield
    assert "Spirit" in Characteristics.get!(first, spirit).subtypes
    assert first.zones[{:library, :a}] == [augur, island]
    search = passes(first)

    assert %{kind: :search_library, options: %{candidates: [^augur, ^island]}} =
             search.pending_prompt

    done = reply(search, [augur])
    assert [found] = done.zones[{:hand, :a}]
    assert done.objects[found].entity_id == s.objects[augur].entity_id
    assert done.zones[{:library, :a}] == [island]
  end

  test "an indirectly phased Gift cannot return alone after its host leaves the game" do
    {out, efreet, gift} = phased_pair()
    assert {:ok, left, events} = checked_action(out, :a, :concede)
    refute Map.has_key?(left.phased_out, efreet)
    refute Enum.any?(events, &is_struct(&1, Events.TriggerQueued))
    next = upkeep_for(left, :b)
    assert Map.has_key?(next.phased_out, gift)
    assert next.zones.stack == []
    assert next.zones[{:graveyard, :b}] == []
  end

  test "an indirectly phased Gift returns with a surviving host after a third player leaves" do
    {out, efreet, gift} = phased_pair()
    assert {:ok, left, _} = checked_action(out, :c, :concede)
    next = upkeep_for(left, :a)
    assert efreet in next.zones.battlefield
    assert next.objects[gift].attached_to == efreet
    assert next.zones.stack == []
  end

  defp phased_pair do
    host = Map.put(entry("Rainbow Efreet"), :label, "host")
    aura = Map.put(entry("Gift of Wrath"), :attached_to_label, "host")

    assert {:ok, s, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b, :c],
               step: :precombat_main,
               players: %{
                 a: %{battlefield: [host]},
                 b: %{battlefield: [aura], library: [entry("Island")]},
                 c: %{}
               }
             })

    [efreet, gift] = s.zones.battlefield
    s = put_in(s.players.a.mana_pool, ManaPool.add(ManaPool.new(), :U, 2))

    out =
      s
      |> act({:activate_ability, efreet, {:line, 2}})
      |> reply(%{pay: %{U: 2}})
      |> passes()
      |> act(:pass_priority)

    assert out.zones.stack == []
    assert Map.has_key?(out.phased_out, gift)

    assert {:ok, restored} = Preme.GameState.from_binary(Preme.GameState.to_binary(out))
    {restored, efreet, gift}
  end

  defp upkeep_for(left, pid) do
    next =
      Enum.reduce_while(1..90, left, fn _, z ->
        cond do
          z.step == :upkeep and z.active_player_id == pid -> {:halt, z}
          z.pending_prompt -> {:cont, reply(z, %{})}
          true -> {:cont, act(z, :pass_priority)}
        end
      end)

    assert next.step == :upkeep and next.active_player_id == pid
    next
  end
end
