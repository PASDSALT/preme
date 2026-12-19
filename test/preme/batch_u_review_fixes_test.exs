defmodule Preme.BatchUReviewFixesTest do
  use ExUnit.Case, async: true

  alias Preme.CardStore
  alias Preme.Projection.Descriptions
  alias Preme.Templates
  alias Preme.Templates.Matcher
  alias Preme.Templates.Normalizer.NormalizedAbility
  alias Preme.TestCardStore

  setup_all do
    {:ok, library} = Templates.load()
    store = TestCardStore.default!()
    {:ok, library: library, store: store}
  end

  defp norm(text), do: %NormalizedAbility{line: 1, raw: text, text: text}

  describe "Finding 1: deal_damage_to_triggering_creatures_controller anaphora & ambiguity" do
    test "binds to targeted creature's controller (with zero ambiguity) when a prior clause targets a creature",
         %{library: library} do
      for text <- [
            "Whenever another creature enters, destroy target creature. {SELF} deals 2 damage to that creature's controller.",
            "Whenever a creature dies, exile target creature. {SELF} deals 2 damage to that creature's controller."
          ] do
        ab = norm(text)
        assert [] = Matcher.diagnose_ambiguities(library, ab)
        assert {:ok, compiled, meta} = Matcher.match(library, ab)

        assert {:seq, [_first, {:deal_damage, {:controller_of, {:slot, :t1}}, 2}]} =
                 compiled.effect

        assert "deal_damage" in meta.template_ids
        refute "deal_damage_to_triggering_creatures_controller" in meta.template_ids
      end
    end

    test "rejects triggers with no creature antecedent (self ETB, noncreature artifact dies)",
         %{library: library} do
      for text <- [
            "When {SELF} enters, {SELF} deals 2 damage to that creature's controller.",
            "Whenever an artifact dies, {SELF} deals 2 damage to that creature's controller."
          ] do
        assert :nomatch = Matcher.match(library, norm(text))
      end
    end

    test "matches creature-triggering and enchanted-creature-tapped abilities unambiguously",
         %{library: library} do
      for text <- [
            "Whenever a creature dies, {SELF} deals 2 damage to that creature's controller.",
            "Whenever another creature enters, {SELF} deals 1 damage to that creature's controller.",
            "Whenever enchanted creature becomes tapped, {SELF} deals 2 damage to that creature's controller."
          ] do
        ab = norm(text)
        assert [] = Matcher.diagnose_ambiguities(library, ab)
        assert {:ok, compiled, meta} = Matcher.match(library, ab)
        assert {:deal_damage, {:controller_of, :triggering_object}, _n} = compiled.effect
        assert "deal_damage_to_triggering_creatures_controller" in meta.template_ids
      end
    end
  end

  describe "Finding 2: Descriptions for monocolored and colorless target specs on C1 cards" do
    test "formats monocolored and colorless target specs cleanly on compiling C1 cards",
         %{store: store} do
      expected = [
        {"Ultimate Price", "target monocolored creature"},
        {"Vanishing Verse", "target monocolored permanent"},
        {"Forerunner of Slaughter", "target colorless creature"},
        {"Ceremonious Rejection", "target colorless spell"}
      ]

      for {card_name, expected_desc} <- expected do
        {:ok, defn} = CardStore.fetch_by_name(store, card_name)
        assert defn.supported?

        descs =
          defn.abilities
          |> Enum.flat_map(&Map.get(&1, :targets, []))
          |> Enum.map(fn ts ->
            {:ok, formatted} = Descriptions.format_target_spec(ts, {1, 1})
            formatted.description
          end)

        assert expected_desc in descs,
               "expected #{inspect(expected_desc)} in #{card_name} descriptions, got #{inspect(descs)}"
      end
    end
  end
end
