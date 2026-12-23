defmodule Preme.SlotPatternsTest do
  use ExUnit.Case, async: true
  alias Preme.Templates.Slots

  test "the sentence slot does not advertise unsupported revolt text" do
    text = "If a permanent left the battlefield under your control this turn"
    assert {:ok, pattern} = Slots.compile_pattern("{value:sentence_if_condition}")
    refute Regex.match?(pattern.regex, text)
    assert {:error, _} = Slots.parse_value(:sentence_if_condition, text, %{})
  end

  test "sentence and activation condition alternatives survive capture and parsing" do
    for {slot, samples} <- [
          sentence_if_condition: [
            "If you attacked this turn",
            "If a creature died this turn",
            "If an opponent lost life this turn"
          ],
          activation_condition: [
            "you control a Time Lord creature",
            "you control a Goblin creature",
            "you control a Time Lord creature or a Goblin creature"
          ]
        ] do
      assert {:ok, pattern} = Slots.compile_pattern("{value:#{slot}}")

      for sample <- samples do
        assert Regex.match?(pattern.regex, sample), "slots.ex #{slot} rejects #{sample}"

        assert {:ok, _} = Slots.parse_value(slot, sample, %{}),
               "slots.ex #{slot} cannot parse #{sample}"
      end
    end
  end
end
