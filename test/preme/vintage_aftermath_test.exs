defmodule Preme.VintageAftermathTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Characteristics, Engine, ManaPool, PaymentPlanner}

  @spells [
    {"Claim // Fame", 2, [:own]},
    {"Consign // Oblivion", 5, [:opponent]},
    {"Farm // Market", 3, []},
    {"Heaven // Earth", 4, []},
    {"Mouth // Feed", 4, []},
    {"Never // Return", 4, [:buried]},
    {"Onward // Victory", 3, [:own]},
    {"Prepare // Fight", 4, [:own, :enemy]},
    {"Road // Ruin", 3, [:enemy]},
    {"Spring // Mind", 6, []},
    {"Start // Finish", 3, [:enemy]},
    {"Struggle // Survive", 2, []}
  ]

  for {name, cost, targets} <- @spells do
    test "#{name} casts its second half, pays its own costs and exiles the whole card" do
      name = unquote(name)

      s =
        case name do
          "Mouth // Feed" -> game(name, fourth: "Hill Giant")
          "Road // Ruin" -> game(name, enemy: "Serra Angel")
          "Struggle // Survive" -> game(name, buried: ["Mountain"])
          _ -> game(name)
        end

      [oid | _] = s.zones[{:graveyard, :a}]
      [own, _, _, _, enemy, flyer] = s.zones.battlefield
      [buried] = s.zones[{:graveyard, :b}]

      ids = %{
        own: {:object, own},
        enemy: {:object, enemy},
        buried: {:object, buried},
        opponent: {:player, :b}
      }

      choices = Enum.map(unquote(targets), &Map.fetch!(ids, &1))

      assert {:error, _} = checked_action(s, :a, {:cast_spell, oid, %{face: 1}})
      assert {:error, _} = checked_action(s, :a, {:cast_spell, oid, %{face: [1, 2]}})
      assert {:cast_spell, oid, %{face: 2, using: :normal}} in Engine.legal_actions(s, :a)
      announced = act(s, {:cast_spell, oid, %{face: 2}})
      announced = if name == "Heaven // Earth", do: act(announced, {:respond, 2}), else: announced
      pay = Enum.reduce(choices, announced, fn choice, st -> act(st, {:respond, [choice]}) end)
      assert %{kind: :pay_mana} = pay.pending_prompt
      assert act(pay, {:respond, :cancel}) == s
      stack = pay(pay)
      assert [spell] = stack.zones.stack

      stack =
        if name == "Start // Finish" do
          assert %{kind: :pay_cost_objects, player_id: :a} = stack.pending_prompt
          assert {:error, _} = checked_action(stack, :a, {:respond, [enemy]})
          act(stack, {:respond, [own]})
        else
          stack
        end

      assert is_nil(stack.pending_prompt)

      assert ManaPool.total(s.players.a.mana_pool) - ManaPool.total(stack.players.a.mana_pool) ==
               unquote(cost)

      assert stack.objects[spell].stack_data.cast_from_zone == :graveyard
      assert stack.objects[spell].active_face == 2
      half = List.last(String.split(name, " // "))
      assert Characteristics.get!(stack, spell).name == half
      assert own in stack.zones.battlefield == (half != "Finish")
      out = resolve(stack)

      out =
        if half in ["Market", "Oblivion"] do
          who = if half == "Oblivion", do: :b, else: :a
          assert %{kind: :discard, player_id: ^who, options: %{count: 2}} = out.pending_prompt
          order = act(out, {:respond, out.zones[{:hand, who}]})

          assert %{kind: :order_graveyard_cards, player_id: ^who, options: %{cards: cards}} =
                   order.pending_prompt

          act(order, {:respond, cards})
        else
          out
        end

      assert is_nil(out.pending_prompt)
      assert out.zones.stack == []
      assert [exiled] = Enum.filter(out.zones.exile, &(out.objects[&1].base.name == name))
      assert out.objects[exiled].entity_id == s.objects[oid].entity_id
      assert {:error, _} = checked_action(out, :a, {:cast_spell, exiled, %{face: 2}})
      effect(half, out, own, enemy, flyer)
    end
  end

  defp effect("Fame", s, own, _, _) do
    c = Characteristics.get!(s, own)
    assert c.power == 5
    assert :haste in c.keywords
  end

  defp effect("Oblivion", s, _, _, _) do
    assert s.zones[{:hand, :b}] == []
    assert length(s.zones[{:graveyard, :b}]) == 3
  end

  defp effect("Market", s, _, _, _) do
    assert length(s.zones[{:library, :a}]) == 1
    assert length(s.zones[{:graveyard, :a}]) == 2
    assert s.zones[{:hand, :a}] == []
  end

  defp effect("Earth", s, own, enemy, flyer) do
    assert s.objects[own].damage_marked == 2
    refute enemy in s.zones.battlefield
    assert s.objects[flyer].damage_marked == 0
  end

  defp effect("Feed", s, _, _, _), do: assert(length(s.zones[{:hand, :a}]) == 2)

  defp effect("Return", s, _, _, _) do
    assert s.zones[{:graveyard, :b}] == []
    assert Enum.any?(s.zones.exile, &(s.objects[&1].base.name == "Island"))
    assert Enum.any?(s.zones.battlefield, &(s.objects[&1].base.name == "Zombie Token"))
  end

  defp effect("Victory", s, own, _, _),
    do: assert(:double_strike in Characteristics.get!(s, own).keywords)

  defp effect("Fight", s, own, enemy, _) do
    assert s.objects[own].damage_marked == 2
    refute enemy in s.zones.battlefield
  end

  defp effect("Ruin", s, _, enemy, flyer) do
    assert enemy in s.zones.battlefield
    assert s.objects[enemy].damage_marked == 3
    assert s.objects[flyer].damage_marked == 0
  end

  defp effect("Mind", s, _, _, _), do: assert(length(s.zones[{:hand, :a}]) == 2)

  defp effect("Finish", s, own, enemy, _) do
    refute own in s.zones.battlefield
    refute enemy in s.zones.battlefield
  end

  defp effect("Survive", s, _, _, _) do
    assert s.zones[{:graveyard, :a}] == []
    assert length(s.zones[{:library, :a}]) == 4
    assert Enum.any?(s.zones[{:library, :a}], &(s.objects[&1].base.name == "Mountain"))
    assert s.zones[{:graveyard, :b}] == []
    assert length(s.zones[{:library, :b}]) == 1
  end

  test "losing the last target exiles Fame even though its effect cannot resolve" do
    s = game("Claim // Fame", hand: ["Unsummon"])
    [spell] = s.zones[{:graveyard, :a}]
    [bounce] = s.zones[{:hand, :a}]
    [target | _] = s.zones.battlefield

    fame =
      s |> act({:cast_spell, spell, %{face: 2}}) |> act({:respond, [{:object, target}]}) |> pay()

    gone =
      fame
      |> act({:cast_spell, bounce})
      |> act({:respond, [{:object, target}]})
      |> pay()
      |> resolve()

    assert [waiting] = gone.zones.stack
    assert gone.objects[waiting].base.name == "Claim // Fame"
    out = resolve(gone)
    assert [exiled] = out.zones.exile
    assert out.objects[exiled].base.name == "Claim // Fame"
    assert [returned] = out.zones[{:hand, :a}]
    assert out.objects[returned].base.name == "Hill Giant"
    assert out.zones.stack == []
  end

  test "either order with Rest in Peace exiles a resolved Feed exactly once" do
    s = game("Mouth // Feed", extra: ["Rest in Peace"])
    [id] = s.zones[{:graveyard, :a}]
    choice = s |> act({:cast_spell, id, %{face: 2}}) |> pay() |> resolve()

    assert %{kind: :choose_replacement, player_id: :a, options: %{candidates: choices}} =
             choice.pending_prompt

    assert length(choices) == 2
    assert Enum.sort(Enum.map(choices, & &1.source_name)) == ["Feed", "Rest in Peace"]

    for c <- choices do
      out = act(choice, {:respond, c.id})
      assert out.pending_prompt == nil
      assert out.zones.stack == []
      assert [exiled] = out.zones.exile
      assert out.objects[exiled].entity_id == s.objects[id].entity_id
      assert length(out.zones[{:hand, :a}]) == 1
    end
  end

  test "Snapcaster Mage grants both halves flashback while only Feed has its own permission" do
    s = game("Mouth // Feed", hand: ["Snapcaster Mage"])
    [meal] = s.zones[{:graveyard, :a}]
    [snap] = s.zones[{:hand, :a}]
    select = s |> act({:cast_spell, snap}) |> pay() |> resolve()
    assert %{kind: :choose_targets} = select.pending_prompt
    ready = select |> act({:respond, [{:object, meal}]}) |> resolve()
    actions = Engine.legal_actions(ready, :a)
    assert {:cast_spell, meal, %{face: 2, using: :normal}} in actions
    assert {:cast_spell, meal, %{face: 2, using: :flashback}} in actions
    assert {:cast_spell, meal, %{using: :flashback}} in actions
    refute {:cast_spell, meal, %{using: :normal}} in actions

    for {face, cost} <- [{1, 3}, {2, 4}] do
      stack = ready |> act({:cast_spell, meal, %{face: face, using: :flashback}}) |> pay()

      assert ManaPool.total(ready.players.a.mana_pool) - ManaPool.total(stack.players.a.mana_pool) ==
               cost

      resolved = resolve(stack)

      out =
        if face == 2 do
          assert %{kind: :choose_replacement, options: %{candidates: [one, two]}} =
                   resolved.pending_prompt

          assert one.id != two.id
          act(resolved, {:respond, one.id})
        else
          resolved
        end

      assert [id] = out.zones.exile
      assert out.objects[id].base.name == "Mouth // Feed"
    end
  end

  defp game(name, opts \\ []) do
    fourth = Keyword.get(opts, :fourth, "Forest")
    extra = Keyword.get(opts, :extra, [])
    enemy = Keyword.get(opts, :enemy, "Bear Cub")
    hand = Keyword.get(opts, :hand, [])
    buried = Keyword.get(opts, :buried, [])

    assert {:ok, s, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b],
               active_player_id: :a,
               step: :precombat_main,
               players: %{
                 a: %{
                   hand: Enum.map(hand, &entry/1),
                   graveyard: Enum.map([name | buried], &entry/1),
                   battlefield:
                     Enum.map(["Hill Giant", "Forest", "Forest", fourth] ++ extra, &entry/1),
                   library: Enum.map(["Plains", "Forest", "Swamp"], &entry/1)
                 },
                 b: %{
                   graveyard: [entry("Island")],
                   battlefield: [entry(enemy), entry("Wind Drake")],
                   hand: [entry("Mountain"), entry("Swamp")]
                 }
               }
             })

    pool = Enum.reduce([:W, :U, :B, :R, :G, :C], ManaPool.new(), &ManaPool.add(&2, &1, 8))
    put_in(s.players.a.mana_pool, pool)
  end

  defp resolve(s), do: s |> act(:pass_priority) |> act(:pass_priority)
  defp pay(s), do: unpack(PaymentPlanner.auto_pay(s, :a, []))

  defp act(s, a) do
    pid = if s.pending_prompt, do: s.pending_prompt.player_id, else: s.priority_player_id
    unpack(checked_action(s, pid, a))
  end

  defp unpack({:ok, s, _}), do: s
  defp unpack({:awaiting_input, _, _, s, _}), do: s
  defp unpack(other), do: flunk(inspect(other, limit: 8))
end
