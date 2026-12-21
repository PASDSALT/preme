Code.require_file("../support/payment_helper.exs", __DIR__)

defmodule Preme.PaymentReplayTest do
  use ExUnit.Case, async: true
  alias Preme.{Engine, Events}
  alias Preme.Test.Payment

  defp activate(state, {oid, color}) do
    {:awaiting_input, :a, p, payment, _} =
      Engine.handle_action(state, :a, {:activate_mana_ability, oid, {:line, 1}})

    finish(Engine.handle_action(payment, :a, {:respond, p.id, %{pay: %{color => 1}}}))
  end

  defp activate(state, oid) when is_integer(oid) do
    finish(Engine.handle_action(state, :a, {:activate_mana_ability, oid, {:line, 1}}))
  end

  defp activate(state, :leave), do: finish(Engine.handle_action(state, :b, :concede))

  defp finish(result) do
    case result do
      {:ok, next, _} -> next
      {:awaiting_input, :a, %{kind: :pay_mana}, next, _} -> next
    end
  end

  defp subsets([]), do: [[]]
  defp subsets([h | t]), do: for(rest <- subsets(t), prefix <- [[], [h]], do: prefix ++ rest)

  defp orders([]), do: [[]]
  defp orders(ids), do: for(id <- ids, rest <- orders(List.delete(ids, id)), do: [id | rest])

  defp game(sources) do
    main = Payment.card("Life", [{:mana, %{generic: 4}}], {:change_life, :gain, :controller, 1})

    {:ok, start, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b, :c],
        players: %{a: %{battlefield: [main | sources]}, b: %{}, c: %{}},
        step: :precombat_main
      })

    [ability | ids] = start.zones.battlefield

    {:awaiting_input, :a, p, paying, _} =
      Engine.handle_action(start, :a, {:activate_ability, ability, {:line, 1}})

    {start, ids, p, paying}
  end

  test "keeping a mana filter also keeps every earlier activation needed to pay for it" do
    sources = [
      Payment.card("Input", [:tap], {:add_mana, :C, 1}),
      Payment.card("Blue", [:tap, {:mana, %{C: 1}}], {:add_mana, :U, 1}),
      Payment.card("Green", [:tap, {:mana, %{U: 1}}], {:add_mana, :G, 1}),
      Payment.card("Independent", [:tap], {:add_mana, :R, 1})
    ]

    {start, [input, blue, green, red], p, paying} = game(sources)

    for at <- 0..3 do
      order = List.insert_at([input, blue, green], at, red)
      steps = %{input => input, blue => {blue, :C}, green => {green, :U}, red => red}
      paid = Enum.reduce(order, paying, &activate(&2, steps[&1]))

      for keep <- subsets(order) do
        required =
          cond do
            green in keep -> [input, blue, green]
            blue in keep -> [input, blue]
            true -> []
          end

        retained = Enum.filter(order, &(&1 in keep or &1 in required))
        expected = Enum.reduce(retained, start, &activate(&2, steps[&1]))
        check_cancel(paid, p.id, keep, expected, order -- retained)
      end
    end
  end

  test "keeping any subset of independent activations matches replaying only those actions" do
    sources =
      for {color, i} <- Enum.with_index([:C, :U, :C]) do
        Payment.card(
          "Mana#{i}",
          [:tap],
          {:seq, [{:change_life, :gain, :controller, 1}, {:add_mana, color, 1}]}
        )
      end

    {start, ids, p, paying} = game(sources)

    # Compare no departure with each possible insertion point for a bystander leaving.
    for order <- orders(ids), at <- [nil, 0, 1, 2, 3] do
      history = if is_nil(at), do: order, else: List.insert_at(order, at, :leave)
      paid = Enum.reduce(history, paying, &activate(&2, &1))

      for keep <- subsets(order) do
        retained = Enum.filter(history, &(&1 == :leave or &1 in keep))
        expected = Enum.reduce(retained, start, &activate(&2, &1))

        check_cancel(paid, p.id, keep, expected, order -- keep)
      end
    end
  end

  test "interchangeable mana keeps the earliest sufficient source and never borrows from a later one" do
    sources = [
      Payment.card("First", [:tap], {:add_mana, :R, 1}),
      Payment.card("Second", [:tap], {:add_mana, :R, 1}),
      Payment.card("Later", [:tap], {:add_mana, :R, 1}),
      Payment.card("Filter", [:tap, {:mana, %{R: 1}}], {:add_mana, :G, 1})
    ]

    {start, [a, b, c, filter], p, paying} = game(sources)

    for [first, second, last] <- orders([a, b, c]) do
      order = [first, second, filter, last]
      step = fn id, st -> activate(st, if(id == filter, do: {filter, :R}, else: id)) end
      paid = Enum.reduce(order, paying, step)

      for keep <- subsets(order) do
        need = filter in keep and second not in keep
        retained = Enum.filter(order, &(&1 in keep or (need and &1 == first)))
        expected = Enum.reduce(retained, start, step)
        check_cancel(paid, p.id, keep, expected, order -- retained)
      end
    end
  end

  test "a spent restricted unit cannot be replaced by an equal amount of ordinary mana" do
    restricted = {:add_mana, :R, 1, %{only_for: {:forbid_spell, :any}}}

    sources = [
      Payment.card("Plain", [:tap], {:add_mana, :R, 1}),
      Payment.card("Restricted", [:tap], restricted),
      Payment.card("Filter", [:tap, {:mana, %{R: 1}}], {:add_mana, :G, 1})
    ]

    {start, [plain, special, filter], p, paying} = game(sources)

    for order <- [
          [plain, special, filter],
          [special, plain, filter],
          [plain, filter, special],
          [special, filter, plain]
        ] do
      step = fn id, st -> activate(st, if(id == filter, do: {filter, :R}, else: id)) end
      paid = Enum.reduce(order, paying, step)
      spent = if List.last(order) == special, do: plain, else: special

      for keep <- subsets(order) do
        retained = Enum.filter(order, &(&1 in keep or (filter in keep and &1 == spent)))
        expected = Enum.reduce(retained, start, step)
        check_cancel(paid, p.id, keep, expected, order -- retained)
      end
    end
  end

  test "spending and refunding the same resource still needs a producer at the time of payment" do
    for {resource, gain, cost} <- [
          {:energy, {:modify_player_counters, :add, :controller, "energy", 1}, {:pay_energy, 1}},
          {:mana, {:add_mana, :R, 1}, {:mana, %{R: 1}}},
          {:life, {:change_life, :gain, :controller, 1}, {:pay_life, 21}}
        ] do
      refund = if resource == :life, do: {:change_life, :gain, :controller, 21}, else: gain
      produce = {:seq, [gain, {:add_mana, :C, 1}]}
      spend = {:seq, [refund, {:add_mana, :G, 1}]}

      sources = [
        Payment.card("Gain", [:tap], produce),
        Payment.card("Refund", [:tap, cost], spend),
        Payment.card("Repeat", [:tap, cost], spend),
        Payment.card("Late", [:tap], produce)
      ]

      {start, [input, one, two, _late] = order, p, paying} = game(sources)

      step = fn id, st ->
        activate(st, if(resource == :mana and id in [one, two], do: {id, :R}, else: id))
      end

      paid = Enum.reduce(order, paying, step)

      for keep <- subsets(order) do
        need = one in keep or two in keep
        retained = Enum.filter(order, &(&1 in keep or (need and &1 == input)))
        expected = Enum.reduce(retained, start, step)
        check_cancel(paid, p.id, keep, expected, order -- retained)
      end
    end
  end

  defp check_cancel(paid, id, keep, expected, undone) do
    assert {:ok, restored, events} =
             Engine.handle_action(paid, :a, {:respond, id, {:cancel, keep: keep}})

    assert [%Events.ActionCancelled{reversed_mana_abilities: reversed}] = events
    assert Enum.map(reversed, & &1.object_id) == undone
    assert restored.players == expected.players
    assert restored.zones == expected.zones
    assert restored.objects == expected.objects
    assert restored.priority_player_id == expected.priority_player_id
    assert restored.pending_prompt == nil
  end
end
