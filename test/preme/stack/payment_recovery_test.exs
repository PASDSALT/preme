defmodule Preme.Stack.PaymentRecoveryTest do
  use ExUnit.Case, async: true
  alias Preme.Stack.PaymentRecovery

  test "a departure can preserve a shortfall but cannot introduce one" do
    for now <- [:blocked, :short, :payable], before <- [:short, :payable] do
      reachable = fn
        :now, :commit -> now == :payable
        :now, :payment -> now != :blocked
        :before, :commit -> before == :payable
      end

      assert PaymentRecovery.completable?(reachable) ==
               {before, now} in [{:short, :short}, {:short, :payable}, {:payable, :payable}]
    end
  end

  test "do not search the old board or payment paths once commitment is reachable" do
    assert PaymentRecovery.completable?(fn
             :now, :commit -> true
             when_, stage -> flunk("unexpected search #{when_} #{stage}")
           end)
  end

  test "rollback can restore a snapshot exactly when it erases no independent change" do
    for a <- [true, false],
        b <- [true, false],
        keep <- [[], [1], [2], [3], [1, 2], :all],
        irreversible <- [true, false],
        departed <- [true, false] do
      entries = [%{object_id: 2, reversible?: b}, %{object_id: 1, reversible?: a}]

      expected =
        for {id, reversible} <- [{1, a}, {2, b}],
            not reversible or keep == :all or id in keep,
            do: id

      retained = for entry <- entries, PaymentRecovery.retain?(entry, keep), do: entry.object_id
      assert retained == Enum.reverse(expected)

      assert PaymentRecovery.restore_snapshot?(entries, keep, irreversible, departed) ==
               ({expected, irreversible, departed} == {[], false, false})
    end
  end
end
