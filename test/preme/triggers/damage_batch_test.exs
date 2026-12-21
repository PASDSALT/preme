defmodule Preme.Triggers.DamageBatchTest do
  use ExUnit.Case, async: true
  alias Preme.Triggers.DamageBatch

  test "simultaneous hits produce independent recipient and source occurrences" do
    alphabet =
      for source <- [2, 1, nil],
          target <- [{:object, 2}, {:object, 1}, {:player, :alice}],
          combat? <- [false, true],
          amount <- [0, 1, 2],
          do: {source, target, combat?, amount}

    assert DamageBatch.occurrences([]) == []

    for a <- alphabet,
        b <- alphabet,
        c <- [{2, {:object, 1}, true, 2}, {1, {:player, :alice}, false, 1}] do
      hits = [a, b, c]

      recipients =
        for id <- [1, 2],
            total = Enum.sum(for {_, {:object, ^id}, _, n} <- hits, do: n),
            total > 0,
            do: %{damage_received_by: id, amount: total}

      keys = for {id, _, combat?, n} <- hits, id != nil and n > 0, uniq: true, do: {id, combat?}

      sources =
        for {id, combat?} <- keys do
          total = Enum.sum(for {^id, _, ^combat?, n} <- hits, do: n)
          %{damage_batch: true, source_id: id, combat?: combat?, amount: total}
        end

      assert DamageBatch.occurrences(hits) == recipients ++ sources
    end
  end
end
