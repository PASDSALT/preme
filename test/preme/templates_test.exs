defmodule Preme.TemplatesTest do
  use ExUnit.Case, async: true

  alias Preme.IR.Validator
  alias Preme.Templates
  alias Preme.Templates.Checker
  alias Preme.Templates.Normalizer
  alias Preme.Templates.Slots

  setup_all do
    lib = Templates.load!()

    fdn =
      Path.join([File.cwd!(), "data", "derived", "fdn.json"]) |> File.read!() |> JSON.decode!()

    {:ok, lib: lib, fdn: fdn}
  end

  describe "Normalizer" do
    test "preserves 1-based Oracle line numbers across reminder-only lines" do
      text = "#{Preme.TestText.line!(:hybrid_reminder)}\nFlying"
      abilities = Normalizer.normalize(text, %{name: "Hybrid Bird", supertypes: []})

      assert [%{line: 2, text: "Flying"}] = abilities
    end

    test "groups modal bullets onto header line and preserves following line numbers" do
      bullet = Preme.TestText.line!(:modal_counters)

      text =
        "#{Preme.TestText.line!(:vigilance_reminder)}\n" <>
          "When this creature enters, choose one —\n" <>
          "#{bullet}\n" <>
          "• You gain 4 life.\n" <>
          "Flying"

      abilities = Normalizer.normalize(text, %{name: "Modal Beast", supertypes: []})

      assert [
               %{line: 1, text: "Vigilance", bullets: nil},
               %{
                 line: 2,
                 bullets: [
                   ^bullet,
                   "• You gain 4 life."
                 ]
               },
               %{line: 5, text: "Flying", bullets: nil}
             ] = abilities
    end

    test "normalizes self-references outside quotes while preserving quotes, named predicates, and non-self phrases" do
      # Self-references + non-self phrases ("this turn")
      text1 = "This land enters tapped. This creature gains haste until end of this turn."
      [ab1] = Normalizer.normalize(text1, %{name: "Test Card", supertypes: []})
      assert ab1.text == "{SELF} enters tapped. {SELF} gains haste until end of this turn."

      # Quoted text rewrites owning card's name to {GRANTOR} (CR 201.5a, Batch 10)
      text2 =
        Preme.TestText.line!(:fishing_pole)

      [ab2] = Normalizer.normalize(text2, %{name: "Fishing Pole", supertypes: []})

      assert ab2.text ==
               ~s(Equipped creature has "{1}, {T}, Tap {GRANTOR}: Put a bait counter on {GRANTOR}.")

      # "named <Name>" excluded (CR 201.5)
      text3 = Preme.TestText.line!(:hare_apparent)
      [ab3] = Normalizer.normalize(text3, %{name: "Hare Apparent", supertypes: []})
      assert ab3.text == text3

      # Legendary shortened name (CR 201.5c) for comma and " the " forms
      [ab4] =
        Normalizer.normalize(
          "Whenever Alesha attacks, put a +1/+1 counter on Alesha's friend.",
          %{name: "Alesha, Who Laughs at Fate", supertypes: [:legendary]}
        )

      assert ab4.text == "Whenever {SELF} attacks, put a +1/+1 counter on {SELF}'s friend."

      [ab5] =
        Normalizer.normalize(
          "Whenever Arcanis attacks, draw a card.",
          %{name: "Arcanis the Omnipotent", supertypes: [:legendary]}
        )

      assert ab5.text == "Whenever {SELF} attacks, draw a card."
    end
  end

  describe "Matcher & Slots" do
    test "matches single keywords and comma-separated keyword lists, rejecting unknown keywords loudly",
         %{lib: lib} do
      assert {:ok, [%{line: 1, kind: :keyword, keywords: [:reach, :first_strike]}]} =
               Templates.compile("Reach, first strike", %{name: "Archer", supertypes: []}, lib)

      assert {:ok,
              [
                %{
                  line: 1,
                  kind: :keyword,
                  keywords: [:flying, :double_strike, :vigilance, :trample, :indestructible]
                }
              ]} =
               Templates.compile(
                 Preme.TestText.line!(:keyword_list),
                 %{name: "Zetalpa, Primal Dawn", supertypes: [:legendary]},
                 lib
               )

      assert {:ok,
              [%{line: 1, kind: :keyword, keywords: [:flying, {:ward, [mana: %{generic: 2}]}]}]} =
               Templates.compile("Flying, ward {2}", %{name: "Ward Bird", supertypes: []}, lib)

      assert {:unsupported, {:unmatched_ability, 1, "Flying, banding"}} =
               Templates.compile("Flying, banding", %{name: "Old Bird", supertypes: []}, lib)
    end

    test "matches whole-ability enters-tapped and rejects partial multi-sentence text", %{
      lib: lib
    } do
      assert {:ok,
              [
                %{
                  line: 1,
                  kind: :replacement,
                  event: :enters_battlefield,
                  applies_to: :self,
                  replace_with: :enters_tapped
                }
              ]} =
               Templates.compile("This land enters tapped.", %{name: "Gate", supertypes: []}, lib)

      assert {:ok, [%{line: 1, kind: :replacement, replace_with: :enters_tapped}]} =
               Templates.compile(
                 "This creature enters tapped.",
                 %{name: "Ghoul", supertypes: []},
                 lib
               )

      # Partial match MUST be rejected (whole-ability-or-nothing)
      assert {:unsupported, {:unmatched_ability, 1, _}} =
               Templates.compile(
                 "This land enters tapped. As it enters, flip a coin.",
                 %{name: "Uncharted Coin", supertypes: []},
                 lib
               )
    end

    test "matches slotted mana abilities, Treasure, and Food through composition", %{lib: lib} do
      assert {:ok, [%{kind: :activated, cost: [:tap], effect: {:add_mana, %{C: 2}, 1}}]} =
               Templates.compile("{T}: Add {C}{C}.", %{name: "Archive", supertypes: []}, lib)

      assert {:ok, [%{kind: :activated, cost: [:tap], effect: {:add_mana_choice, [:W, :U], 1}}]} =
               Templates.compile("{T}: Add {W} or {U}.", %{name: "Gate", supertypes: []}, lib)

      assert {:ok,
              [
                %{
                  kind: :activated,
                  cost: [:tap, {:sacrifice, :self}],
                  effect: {:add_mana_choice, [:W, :U, :B, :R, :G], 1}
                }
              ]} =
               Templates.compile(
                 Preme.TestText.line!(:treasure_mana),
                 %{name: "Treasure", supertypes: []},
                 lib
               )

      assert {:ok,
              [
                %{
                  kind: :activated,
                  cost: [{:mana, %{generic: 2}}, :tap, {:sacrifice, :self}],
                  effect: {:change_life, :gain, :controller, 3}
                }
              ]} =
               Templates.compile(
                 Preme.TestText.line!(:food_life),
                 %{name: "Food", supertypes: []},
                 lib
               )
    end

    test "enforces strict typed slot bounds and domain separation", %{lib: lib} do
      assert {:error, _} = Slots.parse_value(:pos_number, "0", lib.subjects_by_domain)
      assert {:ok, 0} = Slots.parse_value(:number, "0", lib.subjects_by_domain)
      assert {:error, _} = Slots.parse_value(:player_subject, "{SELF}", lib.subjects_by_domain)
      assert {:ok, :self} = Slots.parse_value(:object_subject, "{SELF}", lib.subjects_by_domain)
      assert {:error, _} = Slots.parse_value(:cost_list, "{T}, {T}", lib.subjects_by_domain)

      # Batch 8 allows {X} in :cost_list (e.g. Steel Hellkite), while :mana_cost still rejects {X}.
      assert {:ok, [{:mana, %{X: 1}}, :tap]} =
               Slots.parse_value(:cost_list, "{X}, {T}", lib.subjects_by_domain)

      assert {:error, _} = Slots.parse_value(:mana_cost, "{X}", lib.subjects_by_domain)
      assert {:error, _} = Slots.parse_value(:cost_list, "{B/P}, {T}", lib.subjects_by_domain)

      assert {:error, {:non_player_subject, :self, _}} =
               Validator.validate_effect({:change_life, :gain, :self, 3})

      assert {:error, {:unsupported_effect, {:mfa, {Kernel, :+, []}}}} =
               Validator.validate_effect({:mfa, {Kernel, :+, []}})

      assert {:error, {:unsupported_effect, nil}} = Validator.validate_effect(nil)
    end
  end

  describe "Checker & Versioning (D18 / D19)" do
    test "real templates/ library passes all checks and reports version + sha256 digest", %{
      lib: lib,
      fdn: fdn
    } do
      assert :ok = Templates.check(lib, fdn)
      ver = Templates.version(lib)
      assert ver.schema_version == 2
      assert is_binary(ver.library_version) and ver.library_version != ""
      assert String.starts_with?(ver.digest, "sha256:")
    end

    test "checker catches unused slots, unbound refs, invalid IR, card names, and ambiguity", %{
      lib: lib,
      fdn: fdn
    } do
      # 1. Unused slot
      bad_unused = %{
        lib
        | clauses: [
            %{
              id: "bad_unused",
              pattern: "Add {mana:mana_symbols}.",
              raw_ir: ["add_mana", "G", 1],
              ir: {:add_mana, :G, 1},
              compiled: elem(Slots.compile_pattern("Add {mana:mana_symbols}.", %{}, false), 1),
              slots: [{"mana", :mana_symbols}],
              slot_refs: []
            }
          ]
      }

      assert {:error, errs} = Checker.check_all(bad_unused, fdn)
      assert Enum.any?(errs, &match?({:unused_slots, {:clauses, "bad_unused", ["mana"]}}, &1))

      # 2. Unbound slot reference
      bad_unbound = %{
        lib
        | clauses: [
            %{
              id: "bad_unbound",
              pattern: "Add one mana of any color.",
              raw_ir: ["add_mana", "$missing", 1],
              ir: {:add_mana, {:slot_ref, "missing"}, 1},
              compiled: elem(Slots.compile_pattern("Add one mana of any color.", %{}, false), 1),
              slots: [],
              slot_refs: ["missing"]
            }
          ]
      }

      assert {:error, errs} = Checker.check_all(bad_unbound, fdn)

      assert Enum.any?(
               errs,
               &match?({:unbound_slot_refs, {:clauses, "bad_unbound", ["missing"]}}, &1)
             )

      # 3. Card name in template (exact, lowercase, and snake_case id)
      bad_name = %{
        lib
        | abilities: [
            %{
              id: "llanowar_elves_mana",
              kind: :replacement,
              pattern: "bear cub enters tapped.",
              raw_ir: %{},
              ir: %{
                kind: :replacement,
                event: :enters_battlefield,
                applies_to: :self,
                replace_with: :enters_tapped
              },
              compiled: elem(Slots.compile_pattern("bear cub enters tapped.", %{}, true), 1),
              slots: [],
              slot_refs: []
            }
          ]
      }

      assert {:error, errs} = Checker.check_all(bad_name, fdn)

      assert Enum.any?(
               errs,
               &match?(
                 {:card_name_in_template,
                  {:abilities, "llanowar_elves_mana", "llanowar elves", _}},
                 &1
               )
             )

      assert Enum.any?(
               errs,
               &match?(
                 {:card_name_in_template, {:abilities, "llanowar_elves_mana", "bear cub", _}},
                 &1
               )
             )

      # 4. Ambiguous duplicate template matching Foundations text
      enters_tapped =
        Enum.find(lib.abilities, &(&1.pattern == "{SELF} enters tapped.")) ||
          Enum.find(lib.abilities, &(&1.id == "enters_tapped"))

      dup_ab = %{enters_tapped | id: "duplicate_enters_tapped"}
      bad_ambig = %{lib | abilities: [enters_tapped, dup_ab]}

      assert {:error, errs} = Checker.check_all(bad_ambig, fdn)
      assert Enum.any?(errs, &match?({:ambiguous_match, _}, &1))
    end
  end
end
