defmodule Preme.Stack.TargetGroupTest do
  use ExUnit.Case, async: true
  alias Preme.Stack.TargetGroup

  defp subsets([]), do: [[]]

  defp subsets([x | xs]) do
    tail = subsets(xs)
    tail ++ Enum.map(tail, &[x | &1])
  end

  defp valid?(:same_zone, keys), do: nil not in keys and length(Enum.uniq(keys)) <= 1
  defp valid?(:different_controllers, keys), do: nil not in keys and Enum.uniq(keys) == keys

  test "capacity and incremental selection agree with every subset of four targets" do
    keys = [nil, :a, :b, :c]

    for kind <- [:same_zone, :different_controllers],
        a <- keys,
        b <- keys,
        c <- keys,
        d <- keys do
      pool = [a, b, c, d]
      sizes = for selection <- subsets(pool), valid?(kind, selection), do: length(selection)
      assert TargetGroup.maximum(kind, pool) == Enum.max(sizes)

      incremental =
        Enum.reduce_while(pool, %{}, fn key, used ->
          case TargetGroup.advance(kind, key, used) do
            {:ok, next} -> {:cont, next}
            :error -> {:halt, :error}
          end
        end)

      assert incremental != :error == valid?(kind, pool)
      # A conflict between peers alone never eliminates this target.
      expected =
        a != nil and Enum.all?([b, c, d], fn peer -> is_nil(peer) or valid?(kind, [a, peer]) end)

      assert TargetGroup.survives?(kind, a, [b, c, d]) == expected
    end
  end
end
