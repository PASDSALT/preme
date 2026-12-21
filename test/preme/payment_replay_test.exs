Code.require_file("../support/payment_helper.exs", __DIR__)

defmodule Preme.PaymentReplayTest do
  use ExUnit.Case, async: true
  alias Preme.{Engine, Events}
  alias Preme.Test.Payment

  defp activate(state, oid) when is_integer(oid) do
    case Engine.handle_action(state, :a, {:activate_mana_ability, oid, {:line, 1}}) do
      {:ok, next, _} -> next
      {:awaiting_input, :a, %{kind: :pay_mana}, next, _} -> next
    end
  end

  defp activate(state, :leave) do
    case Engine.handle_action(state, :b, :concede) do
      {:ok, next, _} -> next
      {:awaiting_input, :a, %{kind: :pay_mana}, next, _} -> next
    end
  end

  defp subsets([]), do: [[]]
  defp subsets([h | t]), do: for(rest <- subsets(t), prefix <- [[], [h]], do: prefix ++ rest)

  defp orders([]), do: [[]]
  defp orders(ids), do: for(id <- ids, rest <- orders(List.delete(ids, id)), do: [id | rest])

  test "keeping any subset of independent activations matches replaying only those actions" do
    main = Payment.card("Life", [{:mana, %{generic: 4}}], {:change_life, :gain, :controller, 1})

    sources =
      for {color, i} <- Enum.with_index([:C, :U, :C]) do
        Payment.card(
          "Mana#{i}",
          [:tap],
          {:seq, [{:change_life, :gain, :controller, 1}, {:add_mana, color, 1}]}
        )
      end

    {:ok, start, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b, :c],
        players: %{a: %{battlefield: [main | sources]}, b: %{}, c: %{}},
        step: :precombat_main
      })

    [ability | ids] = start.zones.battlefield

    {:awaiting_input, :a, p, paying, _} =
      Engine.handle_action(start, :a, {:activate_ability, ability, {:line, 1}})

    # Compare no departure with each possible insertion point for a bystander leaving.
    for order <- orders(ids), at <- [nil, 0, 1, 2, 3] do
      history = if is_nil(at), do: order, else: List.insert_at(order, at, :leave)
      paid = Enum.reduce(history, paying, &activate(&2, &1))

      for keep <- subsets(order) do
        retained = Enum.filter(history, &(&1 == :leave or &1 in keep))
        expected = Enum.reduce(retained, start, &activate(&2, &1))

        assert {:ok, restored, events} =
                 Engine.handle_action(paid, :a, {:respond, p.id, {:cancel, keep: keep}})

        assert [%Events.ActionCancelled{reversed_mana_abilities: reversed}] = events
        assert Enum.map(reversed, & &1.object_id) == order -- keep
        assert restored.players == expected.players
        assert restored.zones == expected.zones
        assert restored.objects == expected.objects
        assert restored.priority_player_id == expected.priority_player_id
        assert restored.pending_prompt == nil
      end
    end
  end
end
