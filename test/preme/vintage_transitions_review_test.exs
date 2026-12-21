defmodule Preme.VintageTransitionsReviewTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  import Preme.Test.CopyCost, only: [act: 2, reply: 2, passes: 1]
  alias Preme.{Characteristics, CombatState, Engine, Events, ManaPool}

  test "Battlegrace Angel grants lifelink for Shambler's damage after it leaves combat and play" do
    assert {:ok, s, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b],
               step: :beginning_of_combat,
               players: %{
                 a: %{
                   battlefield: [
                     entry("Subterranean Shambler"),
                     entry("Battlegrace Angel"),
                     entry("Bear Cub")
                   ],
                   hand: [entry("Unsummon")]
                 },
                 b: %{battlefield: [entry("Hill Giant")]}
               }
             })

    [shambler, angel, cub, giant] = s.zones.battlefield
    [bounce] = s.zones[{:hand, :a}]
    attack = s |> passes() |> reply(%{shambler => {:player, :b}})
    assert %{kind: :order_triggers, options: %{trigger_ids: [x, y]}} = attack.pending_prompt

    for order <- [[x, y], [y, x]] do
      ready = attack |> reply(order) |> passes() |> passes()
      assert :lifelink in Characteristics.get!(ready, shambler).keywords

      out =
        ready
        |> put_in(
          [Access.key(:players), :a, Access.key(:mana_pool)],
          ManaPool.add(ManaPool.new(), :U, 1)
        )
        |> act({:cast_spell, bounce})
        |> reply([{:object, shambler}])
        |> reply(%{pay: %{U: 1}})
        |> passes()

      assert [_] = out.zones.stack
      assert out.players.a.life == 20
      refute shambler in out.zones.battlefield
      assert {:ok, done, events} = checked_action(act(out, :pass_priority), :b, :pass_priority)
      assert done.objects[cub].damage_marked == 1
      assert done.objects[giant].damage_marked == 1
      assert done.objects[angel].damage_marked == 0
      assert done.players.a.life == 22

      assert %{delta: 2, reason: :lifelink, source_id: ^shambler} =
               single_event!(events, Events.LifeChange)
    end
  end

  test "the owner's concession rewards the surviving controller of Aven Riftwatcher" do
    assert {:ok, s, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b, :c],
               step: :precombat_main,
               players: %{
                 a: %{hand: [entry("Act of Treason")]},
                 b: %{battlefield: [entry("Aven Riftwatcher")]},
                 c: %{}
               }
             })

    [bird] = s.zones.battlefield
    [spell] = s.zones[{:hand, :a}]
    s = put_in(s.players.a.mana_pool, ManaPool.add(ManaPool.new(), :R, 3))

    stolen =
      s
      |> act({:cast_spell, spell})
      |> reply([{:object, bird}])
      |> reply(%{pay: %{R: 3}})
      |> passes()
      |> act(:pass_priority)

    assert Characteristics.get!(stolen, bird).controller_id == :a
    assert {:ok, out, events} = checked_action(stolen, :b, :concede)
    refute bird in out.zones.battlefield
    assert %{source_object_id: ^bird} = single_event!(events, Events.TriggerQueued)
    assert [_] = out.zones.stack
    done = passes(out)
    assert {done.players.a.life, done.players.c.life} == {22, 20}
  end

  test "Goblin Cadets leaving combat preserves blocked status and any other blocker" do
    {s, [giant], [cadets, shambler]} =
      combat([entry("Hill Giant")], [entry("Goblin Cadets"), entry("Subterranean Shambler")])

    for blocks <- [%{cadets => giant}, %{cadets => giant, shambler => giant}] do
      ready = s |> reply(blocks) |> reply([{:player, :a}]) |> passes()
      assert Characteristics.get!(ready, cadets).controller_id == :a
      assert CombatState.blocked?(ready.combat, giant)
      damage = passes(ready)
      assert damage.players.b.life == 20

      if Map.has_key?(blocks, shambler) do
        refute shambler in damage.zones.battlefield
        assert [_] = damage.zones.stack
        assert damage.objects[giant].damage_marked == 2
        done = passes(damage)
        refute giant in done.zones.battlefield
        refute cadets in done.zones.battlefield
      else
        assert damage.objects[giant].damage_marked == 0
        assert damage.zones.stack == []
      end
    end
  end
end
