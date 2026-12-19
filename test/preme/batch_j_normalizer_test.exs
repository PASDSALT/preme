defmodule Preme.BatchJNormalizerTest do
  use ExUnit.Case, async: true

  alias Preme.Templates.Normalizer
  alias Preme.Templates.Normalizer.NormalizedAbility

  describe "Block #1: flavor-word stripping (CR 207.2c + CR 614.12c anchor guard)" do
    test "strips top-level flavor words while preserving keyword actions and rules dash prefixes" do
      # Plain top-level flavor words stripped:
      assert [%NormalizedAbility{text: "Whenever {SELF} attacks, you gain 2 life."}] =
               Normalizer.normalize(
                 "Chainsword — Whenever Test Creature attacks, you gain 2 life.",
                 %{name: "Test Creature", types: [:creature], subtypes: ["Human"]}
               )

      assert [%NormalizedAbility{text: "{1}{B}, {T}: Draw a card."}] =
               Normalizer.normalize(
                 "Dark Gift — {1}{B}, {T}: Draw a card.",
                 %{name: "Test Creature", types: [:creature]}
               )

      # Non-flavor rules dash prefixes preserved (Channel is a CR 207.2c ability word and is stripped):
      for text <- [
            "Boast — {1}{R}: Create a 1/1 red Dwarf Berserker creature token.",
            "Exhaust — {3}{G}: Put two +1/+1 counters on {SELF}.",
            "Choose one —\n• Draw a card.\n• You gain 2 life.",
            "Ward—Pay 7 life.",
            "1 or 2 — You gain 2 life.",
            "1 | Trapped! — You lose 1 life."
          ] do
        [%NormalizedAbility{text: norm}] =
          Normalizer.normalize(text, %{name: "Test Card", types: [:creature]})

        prefix = text |> String.split("—") |> hd() |> String.trim_trailing()

        assert String.starts_with?(norm, prefix),
               "expected prefix #{inspect(prefix)} preserved in #{inspect(norm)}"
      end

      # Known CR 207.2c ability words (including Corrupted) are stripped:
      assert [%NormalizedAbility{text: "At the beginning of your end step, record a sample."}] =
               Normalizer.normalize(
                 "Corrupted — At the beginning of your end step, record a sample.",
                 %{name: "Test Card", types: [:creature]}
               )
    end

    test "strips modal and Tiered bullet flavor words" do
      modal = """
      When Test Cleric enters, choose one —
      • First Sample — Mark the first item.
      • Second Sample — Mark the second item.
      • Last Sample — Mark the last item.
      """

      assert [%NormalizedAbility{text: norm, bullets: bullets}] =
               Normalizer.normalize(modal, %{name: "Test Cleric", types: [:creature]})

      assert bullets == [
               "• Mark the first item.",
               "• Mark the second item.",
               "• Mark the last item."
             ]

      assert norm ==
               "When {SELF} enters, choose one —\n• Mark the first item.\n• Mark the second item.\n• Mark the last item."

      tiered = """
      Tiered (Choose one additional cost.)
      • Thunder — {0} — Deal 2 damage to target creature.
      • Thundara — {2} — Deal 4 damage to target creature.
      """

      assert [%NormalizedAbility{bullets: t_bullets}] =
               Normalizer.normalize(tiered, %{name: "Test Spell", types: [:instant]})

      assert t_bullets == [
               "• {0} — Deal 2 damage to target creature.",
               "• {2} — Deal 4 damage to target creature."
             ]
    end

    test "preserves numeric/rules bullet prefixes and villainous choices" do
      class_text = """
      Choose one —
      • 2 — Menace
      • 3 — Draw a card.
      """

      assert [%NormalizedAbility{bullets: bullets}] =
               Normalizer.normalize(class_text, %{name: "Test Card", types: [:enchantment]})

      assert bullets == ["• 2 — Menace", "• 3 — Draw a card."]
    end

    test "preserves CR 614.12c Siege / anchor-word choice bullets (Reviewer Finding #1)" do
      compass = """
      As Test Compass enters, choose North or South.
      • North — Record the northern path.
      • South — Record the southern path.
      """

      assert [%NormalizedAbility{bullets: bullets}] =
               Normalizer.normalize(compass, %{
                 name: "Test Compass",
                 types: [:enchantment]
               })

      assert bullets == [
               "• North — Record the northern path.",
               "• South — Record the southern path."
             ]

      dial = """
      As Test Dial enters, choose Rise or Fall.
      • Rise — Move the dial up.
      • Fall — Move the dial down.
      """

      assert [%NormalizedAbility{bullets: dial_bullets}] =
               Normalizer.normalize(dial, %{
                 name: "Test Dial",
                 types: [:enchantment]
               })

      assert Enum.all?(dial_bullets, &String.contains?(&1, " — "))
    end

    test "strips Saga chapter flavor words while preserving chapter numerals" do
      saga = "III — Sample Chapter — Record the third item."

      assert [%NormalizedAbility{text: norm}] =
               Normalizer.normalize(saga, %{
                 name: "Test Saga",
                 types: [:enchantment],
                 subtypes: ["Saga"]
               })

      assert norm == "III — Record the third item."
    end
  end

  describe "Block #2: generalized self-reference normalization (CR 201.5c)" do
    test "rewrites 'this <type/subtype>' gated on card types/subtypes and keeps 'this spell'" do
      assert [%NormalizedAbility{text: "Whenever {SELF} attacks, draw a card."}] =
               Normalizer.normalize("Whenever this Vehicle attacks, draw a card.", %{
                 name: "Sky Skiff",
                 types: [:artifact],
                 subtypes: ["Vehicle"]
               })

      assert [%NormalizedAbility{text: "{SELF} enters tapped."}] =
               Normalizer.normalize("This Spacecraft enters tapped.", %{
                 name: "Test Craft",
                 types: [:artifact],
                 subtypes: ["Spacecraft"]
               })

      assert [%NormalizedAbility{text: "{SELF} marks a sample."}] =
               Normalizer.normalize("This spell marks a sample.", %{
                 name: "Test Counter",
                 types: [:instant]
               })

      # Non-matching gated subtype on a card does NOT falsely rewrite when types/subtypes are supplied:
      assert [%NormalizedAbility{text: "Sacrifice this Vehicle: Draw a card."}] =
               Normalizer.normalize("Sacrifice this Vehicle: Draw a card.", %{
                 name: "Test Beast",
                 types: [:creature],
                 subtypes: ["Beast"]
               })

      # Non-self-reference nouns are never rewritten:
      for phrase <- [
            "Activate this ability only once each turn.",
            "Draw a card this turn.",
            "Cards exiled this way remain exiled.",
            "When you unlock this door, draw a card."
          ] do
        assert [%NormalizedAbility{text: ^phrase}] =
                 Normalizer.normalize(phrase, %{
                   name: "Test Room",
                   types: [:enchantment],
                   subtypes: ["Room"]
                 })
      end
    end

    test "shortens legendary names via CR 201.5c (comma, 'of' before 'the', titles, first-word) with subtype & named guards" do
      # Comma legendary + <3 byte short name ("Me, the Immortal" -> "Me"):
      assert [%NormalizedAbility{text: "Put a +1/+1 counter on {SELF}."}] =
               Normalizer.normalize("Put a +1/+1 counter on Me.", %{
                 name: "Me, the Immortal",
                 supertypes: [:legendary],
                 types: [:creature],
                 subtypes: ["Human"]
               })

      # " of " before " the " ("Gwenna, Eyes of Gaea" / "Beregond of the Guard"):
      assert [%NormalizedAbility{text: "Whenever {SELF} attacks, you gain 1 life."}] =
               Normalizer.normalize("Whenever Beregond attacks, you gain 1 life.", %{
                 name: "Beregond of the Guard",
                 supertypes: [:legendary],
                 types: [:creature],
                 subtypes: ["Human", "Soldier"]
               })

      # Titled legend ("Dr. Beverly Crusher" -> "Dr. Crusher", "Commander Musiker"):
      assert [%NormalizedAbility{text: "Whenever {SELF} attacks, draw a card."}] =
               Normalizer.normalize("Whenever Dr. Crusher attacks, draw a card.", %{
                 name: "Dr. Beverly Crusher",
                 supertypes: [:legendary],
                 types: [:creature],
                 subtypes: ["Human", "Doctor"]
               })

      # First-word planeswalker legend ("Ajani Vengeant" -> "Ajani") works (Reviewer Finding #4):
      assert [%NormalizedAbility{text: "{SELF} deals 3 damage to any target."}] =
               Normalizer.normalize("Ajani deals 3 damage to any target.", %{
                 name: "Ajani Vengeant",
                 supertypes: [:legendary],
                 types: [:planeswalker],
                 subtypes: ["Ajani"]
               })

      # First-word legend does NOT rewrite creature/non-planeswalker subtype word ("Sliver Overlord"):
      assert [%NormalizedAbility{text: "Sliver creatures you control get +7/+9."}] =
               Normalizer.normalize("Sliver creatures you control get +7/+9.", %{
                 name: "Sliver Overlord",
                 supertypes: [:legendary],
                 types: [:creature],
                 subtypes: ["Sliver", "Mutant"]
               })

      # Subtype-position guard ("Garruk, Unleashed" does not corrupt "Garruk planeswalker"):
      assert [%NormalizedAbility{text: "Search your library for a Garruk planeswalker card."}] =
               Normalizer.normalize("Search your library for a Garruk planeswalker card.", %{
                 name: "Garruk, Unleashed",
                 supertypes: [:legendary],
                 types: [:planeswalker],
                 subtypes: ["Garruk"]
               })

      # Multi-word "named ..." guard:
      assert [%NormalizedAbility{text: "Search your library for a card named Shield of Kaldra."}] =
               Normalizer.normalize("Search your library for a card named Shield of Kaldra.", %{
                 name: "Kaldra",
                 supertypes: [:legendary],
                 types: [:artifact]
               })

      # " and the " legend shortening takes precedence over " the " (Review Finding #3):
      assert [%NormalizedAbility{text: "Whenever {SELF} attacks, draw a card."}] =
               Normalizer.normalize("Whenever Shang-Chi attacks, draw a card.", %{
                 name: "Shang-Chi and the Ten Rings",
                 supertypes: [:legendary],
                 types: [:creature],
                 subtypes: ["Human", "Warrior"]
               })
    end

    test "preserves multi-word 'Time Lord' subtype and never corrupts 'this time' (Review Finding #2)" do
      # Type-line-only normalization (as used by DryRun / Checker / Coverage):
      assert [%NormalizedAbility{text: "Whenever {SELF} attacks, do this time."}] =
               Normalizer.normalize("Whenever this Time Lord attacks, do this time.", %{
                 name: "The Tenth Doctor",
                 type_line: "Legendary Creature — Time Lord Doctor"
               })

      # Explicit types + subtypes + type_line (as used by PoolCoverage / CardLoader):
      assert [%NormalizedAbility{text: "Whenever {SELF} attacks, do this time."}] =
               Normalizer.normalize("Whenever this Time Lord attacks, do this time.", %{
                 name: "The Tenth Doctor",
                 supertypes: [:legendary],
                 types: [:creature],
                 subtypes: ["Time Lord", "Doctor"],
                 type_line: "Legendary Creature — Time Lord Doctor"
               })
    end

    test "normalizes gendered pronouns only on legendary cards and distinguishes possessive vs object 'her' (Reviewer Finding #5)" do
      # Object "her" -> "it", possessive "her power" -> "its power":
      assert [
               %NormalizedAbility{
                 text: "Select it and record its power."
               }
             ] =
               Normalizer.normalize(
                 "Select her and record her power.",
                 %{
                   name: "Test Heroine, the Example",
                   supertypes: [:legendary],
                   types: [:creature],
                   subtypes: ["Human", "Assassin"]
                 }
               )

      assert [%NormalizedAbility{text: "It gets +2/+2 until end of turn. Untap it."}] =
               Normalizer.normalize("He gets +2/+2 until end of turn. Untap him.", %{
                 name: "Test Hero",
                 supertypes: [:legendary],
                 types: [:creature]
               })

      # Non-legendary card does NOT rewrite gendered pronouns:
      assert [%NormalizedAbility{text: "If she was a Liliana planeswalker, draw a card."}] =
               Normalizer.normalize("If she was a Liliana planeswalker, draw a card.", %{
                 name: "Liliana's Defeat",
                 supertypes: [],
                 types: [:sorcery]
               })
    end
  end
end
