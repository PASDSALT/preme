defmodule Preme.Stack.ManaRollbackTest do
  use ExUnit.Case, async: true

  alias Preme.{CardDefinition, CardStore, Engine, Stack}
  alias Preme.Oracle.Setup

  setup do
    ability = %{
      id: {:line, 1},
      line: 1,
      kind: :activated,
      cost: [:tap, {:pay_life, 1}],
      effect: {:add_mana, :U, 1}
    }

    rock = %CardDefinition{
      oracle_id: "rock",
      name: "Rock",
      types: [:artifact],
      layout: "normal",
      abilities: [ability],
      supported?: true
    }

    spell = %{rock | oracle_id: "spell", name: "Spell", mana_cost: %{generic: 5}, abilities: []}
    alice = %{"filler" => 0, "hand" => ["Spell"], "battlefield" => ["Rock", "Rock"]}
    scenario = %{"setup" => %{"alice" => alice, "bob" => %{"filler" => 0}}}
    {:ok, before, _} = Setup.build(scenario, CardStore.new([rock, spell]))
    [id] = before.zones[{:hand, :alice}]

    {:awaiting_input, :alice, _, paying, _} =
      Engine.handle_action(before, :alice, {:cast_spell, id})

    [a, b] = before.zones.battlefield
    first = activate(paying, a)
    second = activate(first, b)
    {_, _, %{mana_abilities_activated: [newer, older]}} = second.pending_prompt.continuation
    %{before: before, first: first, second: second, older: older, newer: newer}
  end

  defp activate(state, id) do
    {:awaiting_input, :alice, %{kind: :pay_mana}, pending, _} =
      Engine.handle_action(state, :alice, {:activate_mana_ability, id, {:line, 1}})

    pending
  end

  defp reverse(ctx, entries) do
    Stack.reverse_mana_activations(ctx.second, ctx.before, %{mana_abilities_activated: entries})
  end

  test "full cancellation restores the original state and reports activations oldest first",
       ctx do
    assert {:full_rollback, restored, reversed, []} = reverse(ctx, [ctx.newer, ctx.older])
    assert restored == ctx.before
    assert Enum.map(reversed, & &1.object_id) == [ctx.older.object_id, ctx.newer.object_id]
    assert Enum.map(reversed, & &1.activation_id) == [1, 2]
  end

  test "the saved state already excludes a later activation without an undo diff", ctx do
    older = %{ctx.older | reversible?: false, after_state: ctx.first}
    newer = %{ctx.newer | undo_diff: nil}
    assert {:partial_rollback, restored, [reversed], [kept]} = reverse(ctx, [newer, older])
    assert reversed.object_id == newer.object_id
    assert kept.object_id == older.object_id
    assert kept.after_state == restored
    assert restored.players == ctx.first.players
    assert restored.objects == ctx.first.objects
    assert restored.frozen_library_tops == ctx.before.frozen_library_tops
  end

  test "an independent earlier activation restores life, tap status and mana", ctx do
    newer = %{ctx.newer | reversible?: false, after_state: ctx.second}
    assert {:partial_rollback, restored, [reversed], [kept]} = reverse(ctx, [newer, ctx.older])
    assert reversed.object_id == ctx.older.object_id
    assert kept.object_id == newer.object_id
    refute restored.objects[ctx.older.object_id].tapped?
    assert restored.objects[newer.object_id].tapped?
    assert restored.players.alice.life == 19
    assert restored.players.alice.mana_pool.mana[:U] == 1
  end

  test "an irreversible spend retains its mana source and returns entries newest first", ctx do
    spend = %{
      player_id: :alice,
      allocation: %{U: 1},
      prefer_tags: nil,
      spend_context: nil,
      spent_tags: []
    }

    newer = %{ctx.newer | reversible?: false, after_state: ctx.second, mana_spend: spend}
    assert {:partial_rollback, restored, [], [last, first]} = reverse(ctx, [newer, ctx.older])
    assert last.object_id == newer.object_id
    assert first == ctx.older
    assert restored.players.alice.mana_pool.mana[:U] == 1
    assert restored.players.alice.life == 18
  end

  test "reversing two zone moves restores the original identity unless the second move is kept",
       ctx do
    [rock, source] = ctx.before.zones.battlefield

    move = fn state, old, new, zone ->
      object = state.objects[old]
      moved = %{object | previous_object_id: old, object_id: new, zone: zone}

      zones =
        state.zones
        |> Map.update!(object.zone, &List.delete(&1, old))
        |> Map.update(zone, [new], &[new | &1])

      after_move = %{
        state
        | objects: state.objects |> Map.delete(old) |> Map.put(new, moved),
          zones: zones
      }

      params = %{
        before_self_state: state,
        player_id: :alice,
        after_cost_pools: Map.new(state.players, fn {id, p} -> {id, p.mana_pool} end)
      }

      {after_move, Stack.ManaRollback.entry(after_move, source, new, params, [])}
    end

    {first, a} = move.(ctx.before, rock, 101, {:graveyard, :alice})
    {last, b} = move.(first, 101, 102, :exile)

    cancel = fn second ->
      Stack.reverse_mana_activations(last, ctx.before, %{
        non_reversible?: true,
        mana_abilities_activated: [second, a]
      })
    end

    assert {:partial_rollback, restored, [_, _], []} = cancel.(b)
    assert restored.objects == ctx.before.objects
    assert restored.zones.battlefield == ctx.before.zones.battlefield
    assert {:partial_rollback, retained, [], [_, _]} = cancel.(%{b | reversible?: false})
    assert retained.objects == last.objects
  end
end
