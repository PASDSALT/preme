defmodule Preme.Replacements.PreventionSplitTest do
  use ExUnit.Case, async: true
  alias Preme.Replacements.PreventionSplit

  test "automatic allocation requires identical single points and no competing effect" do
    sub = %{event: %{amount: 1, source_id: 1}, applied: []}
    first = {3, sub, []}
    assert PreventionSplit.decision([first, {7, sub, []}], 1) == :automatic

    for second <- [
          {7, sub, [:other]},
          {7, %{sub | applied: [:other]}, []},
          {7, put_in(sub.event.source_id, 2), []}
        ] do
      assert PreventionSplit.decision([first, second], 1) == :choose
    end

    two = put_in(sub.event.amount, 2)
    assert PreventionSplit.decision([{3, two, []}, {7, two, []}], 2) == :choose
  end

  test "all bounded allocations consume exactly the shield and translate stable item indices" do
    for a <- 1..4, b <- 1..4, remaining <- 1..(a + b + 1) do
      items = [
        {3, %{event: %{amount: a, source_id: 1}}, []},
        {7, %{event: %{amount: b, source_id: 2}}, []}
      ]

      assert PreventionSplit.decision(items, remaining) ==
               if(remaining < a + b, do: :choose, else: :skip)

      meta = %{
        entries: [%{index: 0, item_idx: 3, amount: a}, %{index: 1, item_idx: 7, amount: b}],
        eff_id: 9,
        total_to_prevent: remaining
      }

      for x <- -1..5, y <- -1..5 do
        answer = %{0 => x, 1 => y}
        result = PreventionSplit.validate(meta, answer)

        if x in 0..a and y in 0..b and x + y == remaining do
          assert result == {:ok, %{{9, 3} => x, {9, 7} => y}}

          assert PreventionSplit.validate(meta, Map.reject(answer, fn {_, v} -> v == 0 end)) ==
                   result
        else
          assert result == {:error, {:invalid_prevention_split, answer}}
        end
      end

      for bad <- [nil, %{0 => 1.0}, %{2 => 0, 0 => remaining}] do
        assert {:error, _} = PreventionSplit.validate(meta, bad)
      end
    end
  end
end
