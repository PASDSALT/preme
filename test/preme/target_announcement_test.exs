defmodule Preme.TargetAnnouncementTest do
  use ExUnit.Case, async: true
  alias Preme.{Engine, CardDefinition, TargetSpec, Stack}

  defp start(kind) do
    ability = %{
      kind: kind,
      id: {:line, 1},
      line: 1,
      targets: [
        %TargetSpec{id: :t1, filter: :player},
        %TargetSpec{id: :t2, filter: :player, count: {:range, 1, 2}, divide: 3}
      ],
      effect: {:deal_damage, {:slot, :t2}, {:divided, :t2}}
    }

    ability =
      if kind == :activated, do: Map.put(ability, :cost, [{:mana, %{generic: 1}}]), else: ability

    card = %CardDefinition{
      name: "Test",
      oracle_id: "test",
      layout: "normal",
      types: [if(kind == :spell, do: :instant, else: :artifact)],
      mana_cost: %{generic: 1},
      mana_value: 1,
      abilities: [ability],
      supported?: true
    }

    zone = if kind == :spell, do: :hand, else: :battlefield

    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b, :c],
        players: %{a: %{zone => [%{card_def: card}]}, b: %{}, c: %{}},
        step: :precombat_main
      })

    action =
      if kind == :spell,
        do: {:cast_spell, hd(s.zones[{:hand, :a}])},
        else: {:activate_ability, hd(s.zones.battlefield), {:line, 1}}

    {:awaiting_input, :a, _, state, _} = Engine.handle_action(s, :a, action)
    state
  end

  defp respond(state, answer) do
    restored = state |> :erlang.term_to_binary() |> :erlang.binary_to_term([:safe])
    Engine.handle_action(restored, :a, {:respond, restored.pending_prompt.id, answer})
  end

  defp advance(state, answer, kind) do
    assert {:awaiting_input, :a, %{kind: ^kind}, next, []} = respond(state, answer)
    next
  end

  defp refresh(state, pid) do
    old = state.pending_prompt
    assert {:awaiting_input, :a, p, next, _} = Engine.handle_action(state, pid, :concede)
    assert {p.id, p.kind} == {old.id, old.kind}
    assert next.players[pid].lost?
    assert next.zones.stack == state.zones.stack
    next
  end

  for {kind, target, division} <- [
        {:spell, :handle_cast_choose_targets, :handle_cast_divide_among_targets},
        {:activated, :handle_activate_choose_targets, :handle_activate_divide_among_targets}
      ] do
    test "#{kind} rechecks earlier targets through division and locks them at payment" do
      first = start(unquote(kind))
      assert {Stack, unquote(target), _} = first.pending_prompt.continuation
      assert first.pending_prompt.options.slot_index == 1
      second = advance(first, [player: :b], :choose_targets)
      assert second.pending_prompt.options.slot_index == 2
      divide = advance(second, [player: :b], :divide_among_targets)
      assert {Stack, unquote(division), _} = divide.pending_prompt.continuation

      for state <- [second, divide] do
        assert {:ok, restored, _} = Engine.handle_action(state, :b, :concede)
        assert restored.zones.stack == []
        assert restored.players.b.lost?
        assert is_nil(restored.pending_prompt)
      end

      payment = advance(divide, %{{:player, :b} => 3}, :pay_mana)
      kept = refresh(payment, :b)
      [id] = kept.zones.stack
      assert kept.objects[id].stack_data.targets == %{t1: [player: :b], t2: [player: :b]}
      assert kept.objects[id].stack_data.divisions == %{t2: %{{:player, :b} => 3}}
      assert {:ok, cancelled, _} = respond(kept, :cancel)
      assert cancelled.players.b.lost?
      assert cancelled.zones.stack == []
    end

    test "#{kind} can resume a refreshed prompt at each slot or at division" do
      first = start(unquote(kind))
      second = advance(first, [player: :b], :choose_targets)
      divide = advance(second, [player: :b, player: :a], :divide_among_targets)

      for state <- [first, second] do
        live = refresh(state, :c)
        refute {:player, :c} in live.pending_prompt.options.legal_targets
        assert {:error, _} = respond(live, player: :c)
        assert {:awaiting_input, :a, _, _, []} = respond(live, player: :b)
      end

      live = refresh(divide, :c)
      assert live.pending_prompt.options.targets == [player: :b, player: :a]
      assert {:error, :division_targets_mismatch} = respond(live, %{{:player, :b} => 3})
      advance(live, %{{:player, :b} => 1, {:player, :a} => 2}, :pay_mana)
      assert {:ok, _, _} = respond(live, :cancel)
    end
  end
end
