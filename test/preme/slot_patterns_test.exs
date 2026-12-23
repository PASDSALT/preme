defmodule Preme.SlotPatternsTest do
  use ExUnit.Case, async: true
  alias Preme.Templates.Slots

  test "slot vocabulary alternatives survive capture and parsing" do
    tables = Slots.manifest_tables()
    slots = Slots.slot_types()
    assert length(slots) == 138

    cases =
      for slot <- slots,
          table = Map.get(tables, slot),
          is_map(table),
          raw <- Map.keys(table),
          do: {slot, raw}

    assert length(cases) > 100

    for {slot, raw} <- cases do
      # Parser keys are lowercase while printed basic land types are proper nouns.
      raw =
        case {slot, raw} do
          {:card_filter, "basic " <> name} when name != "land" ->
            "basic " <> String.capitalize(name)

          _ ->
            raw
        end

      {:ok, pattern} = Slots.compile_pattern("{value:#{slot}}")
      assert Regex.match?(pattern.regex, raw), "slots.ex #{slot} does not capture #{inspect(raw)}"

      assert {:ok, _} = Slots.parse_value(slot, raw, %{}),
             "slots.ex #{slot} cannot parse #{inspect(raw)}"
    end
  end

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
