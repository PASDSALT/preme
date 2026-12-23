defmodule Preme.Triggers.DamageBatchTest do
  use ExUnit.Case, async: true
  alias Preme.Triggers.DamageBatch

  defp queries(batch, matcher) do
    units = Preme.Triggers.Definition.units(matcher, Preme.Triggers.Damage)
    DamageBatch.candidates(batch, units)
  end

  defp hit(source, target, combat?, n),
    do: %{source_id: source, target: target, combat?: combat?, amount: n}

  defp batch(hits), do: DamageBatch.new(Enum.with_index(hits, &{&2, &1}))

  test "source, recipient and pair queries refer to the same hits" do
    targets = [{:object, 2}, {:object, 1}, {:player, :alice}]

    alphabet =
      for source <- [2, 1, nil],
          target <- targets,
          combat? <- [false, true],
          amount <- [0, 1, 2],
          do: hit(source, target, combat?, amount)

    assert queries(batch([]), {:damage, {:either, :any}}) == []

    for a <- alphabet,
        b <- alphabet,
        c <- [hit(2, {:object, 1}, true, 2), hit(1, {:player, :alice}, false, 1)] do
      hits = [a, b, c]
      positive = Enum.filter(hits, &(&1.amount > 0))
      batch = batch(hits)

      for id <- [1, 2] do
        outgoing = Enum.filter(positive, &(&1.source_id == id))
        assert DamageBatch.dealt_by(batch, id) == Enum.sum_by(outgoing, & &1.amount)
        assert DamageBatch.recipients(batch, id) == Enum.uniq(Enum.map(outgoing, & &1.target))

        for target <- targets do
          assert DamageBatch.between(batch, id, target) ==
                   Enum.sum(for %{target: ^target, amount: n} <- outgoing, do: n)
        end
      end

      for target <- targets do
        assert DamageBatch.received_by(batch, target) ==
                 Enum.sum(for %{target: ^target, amount: n} <- positive, do: n)
      end

      keys =
        queries(
          batch,
          {:any_of,
           [{:damage, {:either, :any}}, {:damage, {:either, :self}}, {:damage, {:combat, :any}}]}
        )

      {empty, ordered} = DamageBatch.schedule(batch, Enum.map(keys, &{&1, &1}))
      assert empty == %{}

      objects =
        for id <- [1, 2], Enum.any?(positive, &(&1.target == {:object, id})), do: {:received, id}

      sources =
        for %{source_id: id, combat?: combat?} <- positive,
            id != nil,
            uniq: true,
            do: {:dealt, id, combat?}

      assert ordered == objects ++ sources

      for key <- ordered do
        expected =
          case key do
            {:received, id} ->
              Enum.filter(positive, &(&1.target == {:object, id}))

            {:dealt, id, combat?} ->
              Enum.filter(positive, &(&1.source_id == id and &1.combat? == combat?))
          end

        assert DamageBatch.hits(batch, key) == expected
        assert DamageBatch.amount(batch, key) == Enum.sum_by(expected, & &1.amount)
      end
    end
  end

  test "distinct positions survive identical hits and unrelated intervening events" do
    hit = hit(2, {:player, :a}, true, 3)
    batch = DamageBatch.new([{1, hit}, {4, hit}])
    keys = queries(batch, {:damage, {:combat, :player}})
    assert Enum.sort(keys) == [hit: 1, hit: 4]
    assert DamageBatch.hits(batch, {:dealt, 2, true}) == [hit, hit]
    matches = for observer <- [:a, :b], key <- keys, do: {key, observer}
    assert DamageBatch.schedule(batch, matches) == {%{1 => [:a, :b], 4 => [:a, :b]}, []}
    # All hit predicates see the same positions. Damage tests qualification.
    assert queries(batch, {:damage, {:noncombat, :opponent}}) == keys
    assert queries(batch, {:damage, {:combat, :creature}}) == keys
    assert queries(batch, :dies) == []
  end
end
