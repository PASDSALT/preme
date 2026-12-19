defmodule Preme.VintageCasualtyTest do
  use ExUnit.Case, async: true
  import Preme.Test.CopyCost
  alias Preme.{Characteristics, ManaPool, PaymentPlanner}

  test "Join the Maestros trades a two-power creature for two Ogres" do
    {s, [id]} = board("Join the Maestros", ["Bear Cub"], [])
    done = copied(s, :casualty, [id]) |> passes() |> passes()
    assert [_, _] = done.zones.battlefield

    for token <- done.zones.battlefield do
      assert %{power: 4, toughness: 3, subtypes: types} = Characteristics.get!(done, token)
      assert "Ogre" in types
    end
  end

  test "Light 'Em Up splits the damage between two creatures" do
    {s, [id, a, b]} = board("Light 'Em Up", ["Bear Cub"], ["Hill Giant", "Hill Giant"])
    mid = copied(s, :casualty, [id], {:object, a}, [{:object, b}]) |> passes()
    assert mid.objects[b].damage_marked == 2
    assert mid.objects[a].damage_marked == 0
    assert passes(mid).objects[a].damage_marked == 2
  end

  test "Rooftop Nuisance skips one untap for each target and draws twice" do
    {s, [id, a, b]} = board("Rooftop Nuisance", ["Eager Cadet"], ["Hill Giant", "Hill Giant"])
    done = copied(s, :casualty, [id], {:object, a}, [{:object, b}]) |> passes() |> passes()
    assert done.objects[a].tapped? and done.objects[b].tapped?
    assert [_, _] = done.zones[{:hand, :a}]

    first = next_upkeep(done, :b)
    assert first.objects[a].tapped? and first.objects[b].tapped?
    second = first |> next_upkeep(:a) |> next_upkeep(:b)
    refute second.objects[a].tapped?
    refute second.objects[b].tapped?
  end

  defp next_upkeep(s, player) do
    Enum.reduce_while(1..32, s, fn _, state ->
      case state do
        %{step: :upkeep, active_player_id: ^player} -> {:halt, state}
        %{pending_prompt: %{kind: :declare_attackers}} -> {:cont, reply(state, %{})}
        _ -> {:cont, act(state, :pass_priority)}
      end
    end)
    |> then(fn state ->
      assert %{step: :upkeep, active_player_id: ^player} = state
      state
    end)
  end

  test "Illicit Shipment searches the library once for each spell" do
    {s, [id]} = board("Illicit Shipment", ["Hill Giant"], [])

    done =
      Enum.reduce([9, 8], copied(s, :casualty, [id]), fn n, acc ->
        ask = passes(acc)
        assert %{kind: :search_library, options: %{candidates: [first | _]}} = ask.pending_prompt
        out = reply(ask, [first])
        assert length(out.zones[{:library, :a}]) == n
        out
      end)

    assert [_, _] = done.zones[{:hand, :a}]
  end

  test "Dig Up the Body mills twice and can recover the sacrificed creature" do
    {s, [id]} = board("Dig Up the Body", ["Eager Cadet"], [])
    top = copied(s, :casualty, [id])
    [dead] = top.zones[{:graveyard, :a}]
    ask = mill(top)
    assert %{kind: :choose_objects} = ask.pending_prompt
    mid = reply(ask, [dead])
    assert [returned] = mid.zones[{:hand, :a}]
    assert mid.objects[returned].base.name == "Eager Cadet"
    done = mill(mid)
    assert length(done.zones[{:library, :a}]) == 6
    assert done.zones.stack == []
  end

  defp mill(s) do
    order = passes(s)
    assert %{kind: :order_graveyard_cards, options: %{cards: cards}} = order.pending_prompt
    reply(order, cards)
  end

  test "Make Disappear can counter a different spell with the copy" do
    {s, [id]} = board("Make Disappear", ["Eager Cadet"], [], ["Shock", "Lightning Bolt"])
    [_, shock, bolt] = s.zones[{:hand, :a}]
    s = put_in(s.players.a.mana_pool, ManaPool.new() |> ManaPool.add(:R, 2))
    ready = s |> cast(shock) |> cast(bolt)
    [first, second] = ready.zones.stack
    mid = copied(ready, :casualty, [id], {:object, first}, [{:object, second}])
    [_, original, ^first, ^second] = mid.zones.stack
    countered = mid |> passes() |> reply(:decline)
    assert countered.zones.stack == [original, first]
    done = countered |> passes() |> reply(:decline)
    assert done.zones.stack == []
    assert done.players.b.life == 20
  end

  defp cast(s, id) do
    pay = act(s, {:cast_spell, id}) |> reply([{:player, :b}])
    assert {:ok, top, _} = PaymentPlanner.auto_pay(pay, :a, [])
    top
  end
end
