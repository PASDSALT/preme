defmodule Preme.InterveningIfTest do
  use ExUnit.Case, async: true

  @tag :snapshot
  test "supported intervening if triggers retain their trigger-time condition" do
    cards =
      Preme.TestCardStore.default!().by_name
      |> Map.values()
      |> Enum.uniq_by(& &1.oracle_id)
      |> Enum.filter(& &1.supported?)

    triggers =
      for card <- cards,
          face <- [card | List.wrap(Map.get(card, :faces))],
          ability <- face.abilities,
          is_map(ability) and ability[:kind] == :triggered,
          text = to_string(ability[:text] || ""),
          String.match?(text, ~r/^(When|Whenever|At)\b[^.]*?, if /),
          do: {face.name, text, ability[:condition]}

    assert triggers != []
    missing = for {name, text, nil} <- triggers, do: {name, text}
    assert missing == []
  end
end
