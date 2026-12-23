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
    shared = [
      "you attacked this turn",
      "a creature died this turn",
      "an opponent lost life this turn",
      "there are two or more cards in your graveyard",
      "creatures you control have total power 2 or greater",
      "you control two or more lands",
      "you control a creature with power 2 or greater",
      "you have no cards in hand",
      "an opponent has no cards in hand",
      "you have a card in hand",
      "you have two or more cards in hand",
      "you have 2 or fewer cards in hand",
      "you have exactly two cards in your hand",
      "you own a card in exile",
      "an opponent owns a card in exile"
    ]

    for {slot, samples} <- [
          sentence_if_condition:
            Enum.map(shared, &("If " <> &1)) ++
              [
                "If you've gained two or more life this turn",
                "If there are 3 or more creatures on the battlefield",
                "If you control another creature with power two or greater",
                "If you control an artifact"
              ],
          activation_condition:
            shared ++
              [
                "you control no creatures",
                "you control two or more green creatures",
                "you have at least 2 life more than your starting life total",
                "{SELF}'s power is two or greater",
                "there are two or more charge counters on {SELF}",
                "{SELF} has 2 or more charge counters on it",
                "enchanted creature is untapped",
                "a player has two or less life",
                "a player has no cards in hand",
                "an opponent has 2 or more cards in their graveyard",
                "an opponent has 2 or more poison counters",
                "an opponent is poisoned",
                "an opponent controls 2 or more artifacts",
                "an opponent controls a red permanent",
                "an opponent controls more lands than you",
                "an opponent has more cards in hand than you",
                "an opponent discarded a card this turn",
                "an opponent was dealt damage this turn",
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
