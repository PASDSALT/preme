defmodule Preme.VintageTimingReviewTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  import Preme.Test.CopyCost, only: [act: 2, reply: 2, passes: 1]
  alias Preme.{Characteristics, Engine, ManaPool, PaymentPlanner}

  defp upkeep(field, grave) do
    assert {:ok, s, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b],
               step: :upkeep,
               players: %{
                 a: %{
                   battlefield: Enum.map(field, &entry/1),
                   graveyard: Enum.map(grave, &entry/1),
                   library: [entry("Island")]
                 },
                 b: %{battlefield: [entry("Hill Giant")]}
               }
             })

    pool = Enum.reduce([:B, :U, :W], ManaPool.new(), &ManaPool.add(&2, &1, 10))
    put_in(s.players.a.mana_pool, pool)
  end

  defp pay(s) do
    assert %{kind: :pay_mana} = s.pending_prompt
    assert {:ok, out, _} = PaymentPlanner.auto_pay(s, :a, [])
    out
  end

  defp activate(s, id, line) do
    action = {:activate_ability, id, {:line, line}}
    assert action in Engine.legal_actions(s, :a)
    act(s, action)
  end

  defp denied(s, id, line) do
    action = {:activate_ability, id, {:line, line}}
    refute action in Engine.legal_actions(s, :a)
    assert {:error, :activation_condition_not_met} = checked_action(s, :a, action)
  end

  test "an Augur sacrifice enables morbid immediately and shroud saves just one target" do
    s = upkeep(["Aven Augur", "Svyelunite Priest", "Caged Zombie"], [])
    [augur, priest, zombie, giant] = s.zones.battlefield
    denied(s, zombie, 1)
    paid = s |> activate(augur, 2) |> reply([{:object, zombie}, {:object, giant}])
    refute augur in paid.zones.battlefield

    stack =
      paid
      |> activate(zombie, 1)
      |> pay()
      |> activate(priest, 1)
      |> reply([{:object, zombie}])
      |> pay()

    assert [_, _, _] = stack.zones.stack
    saved = passes(stack)
    assert :shroud in Characteristics.get!(saved, zombie).keywords
    assert saved.players.b.life == 20
    drained = passes(saved)
    assert drained.players.b.life == 18
    assert giant in drained.zones.battlefield
    done = passes(drained)
    assert zombie in done.zones.battlefield
    assert [returned] = done.zones[{:hand, :b}]
    assert done.objects[returned].entity_id == s.objects[giant].entity_id
    assert done.zones.stack == []
  end

  test "an old Devourer activation cannot return the new card but still demands a sacrifice" do
    s = upkeep(["Bear Cub", "Ornithopter"], ["Nim Devourer"])
    [cub, thopter, _] = s.zones.battlefield
    [devourer] = s.zones[{:graveyard, :a}]
    stack = s |> activate(devourer, 2) |> pay() |> activate(devourer, 2) |> pay()
    assert [_, _] = stack.zones.stack
    top = passes(stack)
    assert [returned] = top.zones.battlefield -- s.zones.battlefield
    paid = reply(top, [returned])
    assert [fresh] = paid.zones[{:graveyard, :a}]
    assert fresh != devourer
    assert paid.objects[fresh].entity_id == s.objects[devourer].entity_id
    lower = passes(paid)
    assert [fresh] == lower.zones[{:graveyard, :a}]
    assert %{kind: :sacrifice_objects, options: %{candidates: options}} = lower.pending_prompt
    assert Enum.sort(options) == Enum.sort([cub, thopter])
    done = reply(lower, [cub])
    refute cub in done.zones.battlefield
    assert thopter in done.zones.battlefield
    assert fresh in done.zones[{:graveyard, :a}]
  end

  test "sacrificing a pumped creature closes ferocious without cancelling an earlier draw" do
    s =
      upkeep(
        [
          "Bonders' Enclave",
          "Bonders' Enclave",
          "Llanowar Augur",
          "Bear Cub",
          "Life Chisel"
        ],
        []
      )

    [land, second_land, augur, cub, chisel, _] = s.zones.battlefield
    denied(s, land, 2)
    pumped = s |> activate(augur, 1) |> reply([{:object, cub}]) |> passes()
    assert {:activate_ability, second_land, {:line, 2}} in Engine.legal_actions(pumped, :a)
    stack = pumped |> activate(land, 2) |> pay() |> activate(chisel, 1) |> reply([cub])
    denied(stack, second_land, 2)
    gained = passes(stack)
    assert gained.players.a.life == 25
    assert gained.zones[{:hand, :a}] == []
    done = passes(gained)
    assert [drawn] = done.zones[{:hand, :a}]
    [top] = s.zones[{:library, :a}]
    assert done.objects[drawn].entity_id == s.objects[top].entity_id
  end
end
