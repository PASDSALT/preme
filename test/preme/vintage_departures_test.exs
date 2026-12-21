defmodule Preme.VintageDeparturesTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  import Preme.Test.CopyCost, only: [act: 2, reply: 2, passes: 1]
  alias Preme.{CardStore, Characteristics, Engine, ManaPool, PaymentPlanner, TestCardStore}

  defp board(names, spells, opponents \\ []) do
    lib = List.duplicate(entry("Forest"), 6)

    assert {:ok, s, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b],
               step: :precombat_main,
               predefined_tokens: CardStore.predefined_tokens(TestCardStore.default!()),
               players: %{
                 a: %{
                   battlefield: Enum.map(names, &entry/1),
                   hand: Enum.map(spells, &entry/1),
                   library: lib
                 },
                 b: %{battlefield: Enum.map(opponents, &entry/1), library: lib}
               }
             })

    mana = Enum.reduce([:W, :U, :B, :R, :G, :C], ManaPool.new(), &ManaPool.add(&2, &1, 10))
    {put_in(s.players.a.mana_pool, mana), s.zones.battlefield}
  end

  defp cast(s, id \\ nil) do
    [spell | _] = s.zones[{:hand, :a}]
    next = act(s, {:cast_spell, spell})
    pay = if id, do: reply(next, [{:object, id}]), else: next
    assert %{kind: :pay_mana} = pay.pending_prompt
    assert {:ok, stack, _} = PaymentPlanner.auto_pay(pay, :a, [])
    passes(stack)
  end

  defp leave(name) do
    {s, [id]} = board([name], ["Boomerang"])
    out = cast(s, id)
    assert [returned] = out.zones[{:hand, :a}]
    assert returned != id
    assert out.objects[returned].entity_id == s.objects[id].entity_id
    out
  end

  defp resolve(s) do
    assert [_] = s.zones.stack
    done = passes(s)
    assert done.zones.stack == []
    done
  end

  for {name, subtype} <- [
        {"Brandywine Farmer", "Food"},
        {"City Pigeon", "Food"},
        {"Featherbrained Filcher", "Food"},
        {"Zoo Escapees", "Mutagen"},
        {"Thragtusk", "Beast"},
        {"Chittering Dispatcher", "Spawn"},
        {"Grixis Slavedriver", "Zombie"},
        {"Spider-Girl, Legacy Hero", "Citizen"},
        {"Mouser Foundry", "Robot"}
      ] do
    test "#{name} makes one #{subtype} on return to hand" do
      done = unquote(name) |> leave() |> resolve()
      token(done, unquote(subtype), :a)
    end
  end

  defp token(s, subtype, player) do
    assert [id] = for(id <- s.zones.battlefield, s.objects[id].kind == :token, do: id)
    assert s.objects[id].controller_id == player
    assert subtype in Characteristics.get!(s, id).subtypes
  end

  for name <- [
        "Circuit Mender",
        "Thalakos Seer",
        "Spellgorger Barbarian",
        "Cryogen Relic",
        "Clockwork Fox"
      ] do
    test "#{name} draws on departure" do
      name = unquote(name)
      done = name |> leave() |> resolve()
      assert length(done.zones[{:hand, :a}]) == if(name == "Clockwork Fox", do: 3, else: 2)
      assert length(done.zones[{:hand, :b}]) == if(name == "Clockwork Fox", do: 1, else: 0)
    end
  end

  for {name, delta} <- [
        {"Tocasia's Onulet", 2},
        {"Aven Riftwatcher", 2},
        {"Delusions of Mediocrity", -10},
        {"Illusions of Grandeur", -20}
      ] do
    test "#{name} changes the former controller's life" do
      s = leave(unquote(name))
      done = resolve(put_in(s.players.a.life, 40))
      assert done.players.a.life == 40 + unquote(delta)
      assert done.players.b.life == 20
    end
  end

  test "Deadwood Treefolk cannot return itself but can return a simultaneous casualty" do
    for others <- [[], ["Bear Cub"]] do
      {s, _} = board(["Deadwood Treefolk" | others], ["Day of Judgment"])
      out = cast(s)

      if others == [] do
        assert out.pending_prompt == nil
        assert out.zones.stack == []
      else
        assert %{kind: :order_graveyard_cards, options: %{cards: cards}} = out.pending_prompt

        for order <- [cards, Enum.reverse(cards)] do
          out = reply(out, order)

          assert %{kind: :choose_targets, options: %{legal_targets: [{:object, cub}]}} =
                   out.pending_prompt

          assert out.objects[cub].base.name == "Bear Cub"
          done = out |> reply([{:object, cub}]) |> resolve()
          assert [id] = done.zones[{:hand, :a}]
          assert done.objects[id].entity_id == out.objects[cub].entity_id
        end
      end
    end
  end

  test "blink queues one trigger for each identity" do
    {s, [bird, displacer]} = board(["Aven Riftwatcher", "Eldrazi Displacer"], [])

    out =
      s
      |> act({:activate_ability, displacer, {:line, 2}})
      |> reply([{:object, bird}])
      |> reply(%{pay: %{C: 3}})
      |> passes()

    assert [new] = out.zones.battlefield -- s.zones.battlefield
    assert out.objects[new].entity_id == s.objects[bird].entity_id
    assert %{kind: :order_triggers, options: %{triggers: triggers}} = out.pending_prompt
    assert Enum.sort(Enum.map(triggers, & &1.source_object_id)) == Enum.sort([bird, new])
    done = out |> reply(Enum.map(triggers, & &1.id)) |> passes() |> resolve()
    assert done.players.a.life == 24
  end

  test "a stolen Onulet rewards its last controller while returning to its owner" do
    {s, [id]} = board([], ["Act of Treason", "Unsummon"], ["Tocasia's Onulet"])
    stolen = cast(s, id)
    assert Characteristics.get!(stolen, id).controller_id == :a
    done = stolen |> cast(id) |> resolve()
    assert done.players.a.life == 22
    assert done.players.b.life == 20
    assert [returned] = done.zones[{:hand, :b}]
    assert done.objects[returned].entity_id == s.objects[id].entity_id
  end

  test "a token copy triggers once on exile even though it ceases to exist" do
    {s, [id]} = board(["Aven Riftwatcher"], ["Scour from Existence"])
    copy = put_in(s.objects[id].kind, :token)
    out = cast(copy, id)
    assert out.players.a.life == 20
    refute Enum.any?(out.objects, fn {_, o} -> o.entity_id == s.objects[id].entity_id end)
    assert resolve(out).players.a.life == 22
  end

  test "Baffling End gives the opposing player one Dinosaur" do
    {s, [cub]} = board([], ["Baffling End", "Boomerang"], ["Bear Cub"])
    trapped = s |> cast() |> reply([{:object, cub}]) |> resolve()
    assert [id] = trapped.zones.battlefield
    assert [exiled] = trapped.zones.exile
    assert trapped.objects[exiled].entity_id == s.objects[cub].entity_id
    done = trapped |> cast(id) |> reply([{:player, :b}]) |> resolve()
    assert done.zones.exile == [exiled]
    token(done, "Dinosaur", :b)
  end

  test "losing its host puts Gift of Wrath in the graveyard and makes a Spirit" do
    {s, [cub]} = board(["Bear Cub"], ["Gift of Wrath", "Unsummon"])
    attached = cast(s, cub)
    assert [aura] = attached.zones.battlefield -- [cub]
    assert attached.objects[aura].attached_to == cub
    done = attached |> cast(cub) |> resolve()
    token(done, "Spirit", :a)
  end

  test "Experimental Synthesizer grants permission after it leaves" do
    {s, [id]} = board(["Experimental Synthesizer"], ["Boomerang"])
    done = s |> cast(id) |> resolve()
    assert [land] = done.zones.exile
    play = {:play_land, land, %{with: id}}
    assert play in Engine.legal_actions(done, :a)
    assert act(done, play).zones.exile == []
  end

  test "Keldon Marauders damage the selected player after leaving" do
    done = leave("Keldon Marauders") |> reply([{:player, :b}]) |> resolve()
    assert done.players.b.life == 19
  end

  test "Thought-Knot Seer draws for the opponent" do
    done = leave("Thought-Knot Seer") |> reply([{:player, :b}]) |> resolve()
    assert [_] = done.zones[{:hand, :b}]
  end

  test "Firemaw Kavu deals four from its previous identity" do
    {s, [id, giant]} = board(["Firemaw Kavu"], ["Unsummon"], ["Colossal Dreadmaw"])
    done = s |> cast(id) |> reply([{:object, giant}]) |> resolve()
    assert %{damage_marked: 4} = done.objects[giant]
  end

  test "Phyrexian Bloodstock can destroy only the white creature" do
    {s, [id, white, green]} =
      board(["Phyrexian Bloodstock"], ["Unsummon"], ["Savannah Lions", "Bear Cub"])

    out = cast(s, id)
    assert %{options: %{legal_targets: [{:object, ^white}]}} = out.pending_prompt
    done = out |> reply([{:object, white}]) |> resolve()
    assert done.zones.battlefield == [green]
  end

  test "Subterranean Shambler misses flyers" do
    {s, [id, cub, bird]} =
      board(["Subterranean Shambler"], ["Unsummon"], ["Bear Cub", "Aven Riftwatcher"])

    done = s |> cast(id) |> resolve()
    assert done.objects[cub].damage_marked == 1
    assert done.objects[bird].damage_marked == 0
  end

  test "Servant of Volrath requires its controller to sacrifice" do
    {s, [id, cub, giant]} = board(["Servant of Volrath", "Bear Cub", "Hill Giant"], ["Unsummon"])
    out = s |> cast(id) |> passes()
    assert %{kind: :sacrifice_objects, player_id: :a} = out.pending_prompt
    assert reply(out, [cub]).zones.battlefield == [giant]
  end

  test "Momo's controller can select the Food mode" do
    out = leave("Momo, Playful Pet")
    assert %{kind: :choose_modes} = out.pending_prompt
    done = out |> reply([1]) |> resolve()
    token(done, "Food", :a)
  end

  test "Papercraft Decoy draws only on payment" do
    out = leave("Papercraft Decoy") |> passes()
    assert out.pending_prompt
    assert [_] = reply(out, false).zones[{:hand, :a}]
    assert [_, _] = reply(out, true).zones[{:hand, :a}]
  end
end
