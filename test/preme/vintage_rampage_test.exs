defmodule Preme.VintageRampageTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Characteristics, Events, Projection}
  alias Preme.Oracle.PlainDataCheck

  for {name, power, toughness, n} <- [
        {"Aerathi Berserker", 2, 4, 3},
        {"Balduvian War-Makers", 3, 3, 1},
        {"Chromium", 7, 7, 2},
        {"Craw Giant", 6, 4, 2},
        {"Frost Giant", 4, 4, 2},
        {"Horrible Hordes", 2, 2, 1},
        {"Hunding Gjornersen", 5, 4, 1},
        {"Marhault Elsdragon", 4, 6, 1},
        {"Wolverine Pack", 2, 4, 2}
      ] do
    test "#{name} triggers once for Rampage #{n} with one or more blockers of its own" do
      {s, [attacker, other], [guard | blockers]} =
        combat(
          [entry(unquote(name)), entry("Bear Cub")],
          List.duplicate(entry("Ornithopter"), 4),
          2
        )

      n = unquote(n)
      assert {:rampage, n} in Characteristics.get!(s, attacker).keywords

      for {count, extra} <- [{0, 0}, {1, 0}, {2, n}, {3, 2 * n}] do
        declaration =
          blockers |> Enum.take(count) |> Map.new(&{&1, attacker}) |> Map.put(guard, other)

        assert {:ok, stack, events} = checked_action(s, :b, {:respond, declaration})
        stats(stack, attacker, unquote(power), unquote(toughness))
        assert :ok == PlainDataCheck.check_projection(Projection.for_player(stack, :b), :b)
        done = resolve(stack, events, attacker, count)
        stats(done, attacker, unquote(power) + extra, unquote(toughness) + extra)
        stats(done, other, 2, 2)
        for id <- [guard | blockers], do: stats(done, id, 0, 2)
      end
    end
  end

  defp resolve(stack, events, _, 0) do
    assert stack.zones.stack == []
    refute Enum.any?(events, &is_struct(&1, Events.TriggerQueued))
    stack
  end

  defp resolve(stack, events, id, _) do
    assert %{source_object_id: ^id, controller_id: :a, stack_object_id: trigger} =
             single_event!(events, Events.TriggerStacked)

    assert stack.zones.stack == [trigger]
    assert {:ok, s, _} = checked_action(stack, :a, :pass_priority)
    assert {:ok, done, _} = checked_action(s, :b, :pass_priority)
    assert done.zones.stack == []
    done
  end

  defp stats(s, id, p, t) do
    assert %{power: ^p, toughness: ^t} = Characteristics.get!(s, id)
  end
end
