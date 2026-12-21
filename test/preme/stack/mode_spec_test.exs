defmodule Preme.Stack.ModeSpecTest do
  use ExUnit.Case, async: true

  alias Preme.{ModeSpec, TargetSpec}

  test "the prompt exists exactly when a legal answer exists" do
    for size <- 1..3,
        ids = Enum.take([3, 1, 2], size),
        modes = Enum.map(ids, &mode/1),
        legal <- subsets(ids),
        repeat? <- [false, true],
        {count, low, high} <- [
          {nil, 1, 1},
          {2, 2, 2},
          {3, 3, 3},
          {{:up_to, 3}, 1, 3},
          {{:range, 2, 3}, 2, 3}
        ] do
      cap = if repeat?, do: 3, else: size
      bounds = min(low, cap)..min(high, cap)
      legal_modes = Enum.filter(modes, &(&1.id in legal))

      answers =
        for n <- bounds,
            answer <- sequences(legal, n),
            repeat? or Enum.uniq(answer) == answer,
            into: MapSet.new(),
            do: answer

      expected = if MapSet.size(answers) == 0, do: :none, else: {:ok, bounds.first, bounds.last}
      assert ModeSpec.offer(count, modes, repeat?, legal_modes) == expected

      for chosen <-
            [nil, :bad, [1 | 2], 1, 2, 3, [1, 1, 1, 1]] ++
              Enum.flat_map(0..3, &sequences([1, 2, 3, 4], &1)) do
        list = List.wrap(chosen)

        expected =
          if MapSet.member?(answers, list) do
            {:ok, for(id <- ids, selected <- list, id == selected, do: id)}
          else
            {:error, :invalid_modes}
          end

        assert ModeSpec.validate_selection(modes, legal, chosen, count, repeat?) == expected
      end
    end
  end

  test "each repeated occurrence takes its own target slot in printed order" do
    modes = for id <- [3, 1], do: %{mode(id) | targets: [%TargetSpec{id: :t1, filter: :any}]}
    result = ModeSpec.compile_chosen(modes, [1, 3, 1])
    assert Enum.map(result.targets, & &1.id) == [:t1, :t2, :t3]

    assert result.mode_slots == [
             %{mode_id: 3, slot_ids: [:t1]},
             %{mode_id: 1, slot_ids: [:t2]},
             %{mode_id: 1, slot_ids: [:t3]}
           ]
  end

  defp mode(id), do: %ModeSpec{id: id, label: to_string(id), effect: :noop}

  defp subsets([]), do: [[]]

  defp subsets([id | ids]) do
    tails = subsets(ids)
    tails ++ Enum.map(tails, &[id | &1])
  end

  defp sequences(_, 0), do: [[]]
  defp sequences(ids, n), do: for(id <- ids, tail <- sequences(ids, n - 1), do: [id | tail])
end
