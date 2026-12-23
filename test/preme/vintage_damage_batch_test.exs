defmodule Preme.VintageDamageBatchTest do
  use ExUnit.Case

  alias Preme.{
    CardDefinition,
    Engine,
    EventPipeline,
    Events,
    IR.Validator,
    Test.Branch
  }

  import Preme.Test.Vintage, only: [entry: 1]

  defp board(event, filter, effect, watchers \\ [1]) do
    ab = %{kind: :triggered, id: :watch, line: 1, event: event, filter: filter, effect: effect}
    assert :ok = Validator.validate_ability(ab)

    [a, b, c] =
      for i <- 1..3,
          do: %{
            card_def: %CardDefinition{
              oracle_id: "id#{i}",
              name: "card#{i}",
              layout: "normal",
              types: [:creature],
              power: 5,
              toughness: 5,
              abilities: if(i in watchers, do: [ab], else: []),
              supported?: true
            }
          }

    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b, :c],
        players: %{a: %{battlefield: [a]}, b: %{battlefield: [b, c]}, c: %{}}
      })

    assert [1, 2, 3] = s.zones.battlefield
    s
  end

  test "simultaneous split damage and sequential control" do
    s =
      board(
        {:damage, {:either, :any}},
        :self,
        {:change_life, :gain, :controller, :triggering_damage_amount}
      )

    events =
      for i <- [2, 3], do: %Events.DealDamage{source_id: 1, target: {:object, i}, amount: i}

    amounts = fn t -> Enum.map(t.pending_triggers, & &1.triggering_event.amount) end
    seq = Enum.reduce(events, s, fn e, t -> elem(EventPipeline.apply_event(t, e), 0) end)
    assert amounts.(seq) == [2, 3]
    {combat, _} = EventPipeline.apply_all(s, Enum.map(events, &%{&1 | combat?: true}))
    assert amounts.(combat) == [5]
    {split, _} = EventPipeline.apply_all(s, events)
    assert amounts.(split) == [5]
  end

  defp attack(seats) do
    players =
      Map.new(seats, &{&1, %{}})
      |> Map.put(:a, %{battlefield: [entry("Mourning Thrull"), entry("Ingris Stingerquill")]})

    assert {:ok, state, _} =
             Engine.from_setup(%{
               turn_order: seats,
               active_player_id: :a,
               step: :beginning_of_combat,
               players: players
             })

    [attacker, _] = state.zones.battlefield
    pass = fn branch -> Enum.reduce(seats, branch, &Branch.act(&2, &1, :pass_priority)) end
    start = Branch.start(state) |> pass.()
    branch = Branch.reply(start, %{attacker => {:player, :b}})
    assert length(branch.state.zones.stack) == 1
    result = pass.(branch)
    for p <- tl(seats), do: assert(result.state.players[p].life == 19)
    assert result.state.players.a.life == 20

    assert result.state.pending_prompt == nil
    assert [id] = result.state.zones.stack
    data = result.state.objects[id].stack_data
    assert data.source_object_id == attacker
    assert data.triggering_event.amount == length(tl(seats))
    resolved = pass.(result)
    assert resolved.state.players.a.life == 20 + length(tl(seats))
    assert resolved.state.zones.stack == []
    Branch.assert_replay(start, resolved)
  end

  test "Mourning Thrull gains life once for all opponents damaged through Ingris" do
    for seats <- [[:a, :b], [:a, :b, :c], [:a, :b, :c, :d]], do: attack(seats)
  end

  defp hit(src, target, n), do: %Events.DealDamage{source_id: src, target: target, amount: n}
  defp gain, do: {:change_life, :gain, :controller, :triggering_damage_amount}

  defp summary(s),
    do: Enum.map(s.pending_triggers, &{&1.source_object_id, &1.triggering_event.amount})

  test "interleaved sources stay separate and raw hits retain their recipients" do
    s = board({:damage, {:either, :any}}, :self, gain(), [1, 2])

    hits = [
      hit(2, {:player, :a}, 2),
      hit(1, {:object, 3}, 1),
      hit(2, {:object, 3}, 2),
      hit(1, {:player, :b}, 4)
    ]

    for batch <- [hits, Enum.reverse(hits)] do
      {t, ev} = EventPipeline.apply_all(s, batch)
      assert Enum.sort(summary(t)) == [{1, 5}, {2, 4}]
      assert t.objects[3].damage_marked == 3

      assert Enum.map(for(%Events.DealDamage{} = e <- ev, do: e), &{&1.target, &1.amount}) ==
               Enum.map(batch, &{&1.target, &1.amount})
    end
  end

  test "combat-only watchers ignore noncombat hits" do
    s = board({:damage, {:combat, :any}}, :self, gain())
    hits = [hit(1, {:object, 2}, 2), hit(1, {:object, 3}, 3)]
    {t, _} = EventPipeline.apply_all(s, hits)
    assert summary(t) == []
    {u, _} = EventPipeline.apply_all(s, Enum.map(hits, &%{&1 | combat?: true}))
    assert summary(u) == [{1, 5}]
  end

  test "opponent-specific watchers see each opponent separately" do
    s = board({:damage, {:noncombat, :opponent}}, :controller, gain())

    {t, _} =
      EventPipeline.apply_all(s, [
        hit(1, {:player, :a}, 3),
        hit(1, {:player, :b}, 1),
        hit(1, {:player, :c}, 2)
      ])

    assert Enum.map(t.pending_triggers, &{&1.triggering_event.target, &1.triggering_event.amount}) ==
             [{{:player, :b}, 1}, {{:player, :c}, 2}]
  end

  test "shielded damage is counted after prevention" do
    s = board({:damage, {:either, :any}}, :self, gain())

    shield =
      {:register_effect, :prevention,
       %{duration: :until_end_of_turn, combat: :any, amount: 2, to: :controller}}

    assert :ok = Validator.validate_effect(shield)
    {:ok, s, _} = Preme.Effects.VM.run(s, shield, %{controller_id: :a, source_object_id: 1})

    {prevented, _} = EventPipeline.apply_event(s, hit(1, {:player, :a}, 2))
    assert summary(prevented) == []

    for {amount, total} <- [{1, 3}, {2, 3}, {4, 5}] do
      {t, _} =
        EventPipeline.apply_all(s, [hit(1, {:player, :a}, amount), hit(1, {:object, 2}, 3)])

      assert summary(t) == [{1, total}]
    end
  end
end
