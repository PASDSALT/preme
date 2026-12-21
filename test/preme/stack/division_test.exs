defmodule Preme.DivisionTest do
  use ExUnit.Case, async: true
  alias Preme.Division

  test "enumerate allocations and every surviving subset of two targets with the same numeric id" do
    refs = [player: 1, object: 1]

    for total <- 1..6 do
      valid =
        for left <- 1..total,
            left < total,
            do: %{{:player, 1} => left, {:object, 1} => total - left}

      for a <- -1..7, b <- -1..7 do
        proposed = %{{:player, 1} => a, {:object, 1} => b}

        if proposed in valid do
          assert {:ok, ^proposed} = Division.validate(refs, total, proposed)

          for survivors <- [[], [player: 1], [object: 1], Enum.reverse(refs)] do
            assert Division.remaining(survivors, proposed) ==
                     Enum.map(survivors, &{&1, Map.fetch!(proposed, &1)})
          end
        else
          assert {:error, _} = Division.validate(refs, total, proposed)
        end
      end
    end
  end

  test "reject mismatched keys before checking positive shares and the total" do
    ref = {:object, 1}
    assert {:error, :invalid_division} = Division.validate([ref], 1, [{ref, 1}])

    assert {:error, :division_targets_mismatch} =
             Division.validate([ref], 1, %{{:player, 1} => 0})

    assert {:error, :division_share_must_be_positive} = Division.validate([ref], 1, %{ref => 1.0})

    assert {:error, {:division_sum_mismatch, expected: 1, got: 2}} =
             Division.validate([ref], 1, %{ref => 2})
  end
end
