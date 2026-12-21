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
end
