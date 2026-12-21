Code.require_file("../support/payment_helper.exs", __DIR__)

defmodule Preme.PaymentDepartureTest do
  use ExUnit.Case, async: true
  alias Preme.{Engine, Events, ManaPool}
  alias Preme.Test.Payment

  defp depart(paying, _nested, :direct), do: Engine.handle_action(paying, :b, :concede)

  defp depart(_, nested, reply) do
    assert {:awaiting_input, :a, %{kind: :choose_mana} = p, waiting, _} =
             Engine.handle_action(nested, :b, :concede)

    restored = waiting |> :erlang.term_to_binary() |> :erlang.binary_to_term([:safe])
    Engine.handle_action(restored, :a, {:respond, p.id, reply})
  end

  for reply <- [:direct, :cancel, :C] do
    test "a departure with #{reply} distinguishes an existing shortage from lost payment resources" do
      check_departure(unquote(reply))
    end
  end

  defp check_departure(reply) do
    for tap <- [true, false], departing <- [:source, :mana, :neither], price <- [1, 2] do
      {outer, inner} = Payment.start(tap, departing, price)
      [source, mana] = outer.zones.battlefield
      result = depart(outer, inner, reply)
      missing_tap = tap and departing == :source
      lost_payment = departing == :mana and price == 1 and reply != :C

      final =
        if missing_tap or lost_payment do
          assert {:ok, restored, events} = result
          assert Enum.any?(events, &is_struct(&1, Events.ActionCancelled))
          restored
        else
          assert {:awaiting_input, :a, p, state, _} = result
          assert p.id == outer.pending_prompt.id
          assert p.kind == :pay_mana
          assert p.options.pool == if(reply == :C, do: %{C: 1}, else: %{})
          assert state.zones.stack == outer.zones.stack
          assert {:ok, restored, _} = Engine.handle_action(state, :a, {:respond, p.id, :cancel})
          restored
        end

      assert final.players.b.lost?
      assert final.zones.stack == []
      assert is_nil(final.pending_prompt)
      assert final.priority_player_id == :a
      assert ManaPool.non_zero_map(final.players.a.mana_pool) == %{}
      assert source in final.zones.battlefield == (departing != :source)
      assert mana in final.zones.battlefield == (departing != :mana)
      if departing != :mana, do: refute(final.objects[mana].tapped?)
    end
  end

  test "cancelling a spell or foretell after a nested departure reports only reversed mana" do
    for action <- [:spell, :foretell], keep <- [false, true] do
      {outer, inner} = Payment.from_hand(action)
      [mana] = outer.zones.battlefield
      assert {:awaiting_input, :a, p, resumed, _} = depart(outer, inner, :C)
      answer = if keep, do: {:cancel, keep: :all}, else: :cancel
      assert {:ok, done, events} = Engine.handle_action(resumed, :a, {:respond, p.id, answer})

      assert [%Events.ActionCancelled{player_id: :a, reversed_mana_abilities: reversed}] =
               Enum.filter(events, &is_struct(&1, Events.ActionCancelled))

      assert Enum.map(reversed, & &1.object_id) == if(keep, do: [], else: [mana])
      assert done.objects[mana].tapped? == keep
      assert ManaPool.non_zero_map(done.players.a.mana_pool) == if(keep, do: %{C: 1}, else: %{})
      assert done.players.b.lost?
      assert done.zones.stack == []
      assert [id] = done.zones[{:hand, :a}]
      assert done.objects[id].zone == {:hand, :a}
    end
  end
end
