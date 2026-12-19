defmodule Preme.SliceT02DeckCasesTest do
  @moduledoc """
  Slice t02: deck cases past Foundations. Deck scope is membership in the Vintage card pool
  (D14, 2026-12-10); each card's copy limit is read from its own text through the template
  library whether or not its other lines compile; and an unreadable deck-construction line fails
  loudly instead of defaulting to four copies or to unlimited.
  """

  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.CardLoader
  alias Preme.CardStore
  alias Preme.Deck
  alias Preme.Deck.Pool
  alias Preme.Oracle.Runner
  alias Preme.Oracle.TokenIndex
  alias Preme.Templates
  alias Preme.Templates.Baseline
  alias Preme.Templates.Checker
  alias Preme.Templates.Loader
  alias Preme.Templates.Loader.Library
  alias Preme.Templates.Normalizer
  alias Preme.Templates.ScenarioGate

  # The eleven Vintage-pool cards whose text frees the card from the four-copy limit entirely.
  @any_number_cards [
    "Cid, Timeless Artificer",
    "Dragon's Approach",
    "Hare Apparent",
    "Persistent Petitioners",
    "Rat Colony",
    "Relentless Rats",
    "Shadowborn Apostle",
    "Slime Against Humanity",
    "Sphinx's Approach",
    "Tempest Hawk",
    "Templar Knight"
  ]

  # The two that set a different finite limit instead.
  @finite_limit_cards [{"Seven Dwarves", 7}, {"Nazgûl", 9}]

  setup_all do
    store = Preme.TestCardStore.default!()
    lib = Templates.load!()
    {:ok, tidx} = TokenIndex.load_default()
    fdn = "data/derived/fdn.json" |> File.read!() |> JSON.decode!()

    {:ok,
     store: store,
     lib: lib,
     tidx: tidx,
     fdn: fdn,
     vintage_pool: Pool.from_oracle_ids(store, tidx.pool_oracle_ids)}
  end

  defp defn!(store, name) do
    {:ok, defn} = CardStore.fetch_by_name(store, name)
    defn
  end

  defp pool_with!(store, names), do: Pool.from_definitions(Enum.map(names, &defn!(store, &1)))

  # `CardStore.by_name` indexes only the four layouts `Preme.CardLoader` compiles, while the deck
  # pool is keyed by every pool card's name, so an uncompiled non-normal layout is read from the
  # pool itself.
  defp pool_defn!(pool, name) do
    case Pool.fetch(pool, name) do
      {:ok, %CardDefinition{name: ^name} = defn} -> defn
      other -> flunk("expected #{name} in the pool, got #{inspect(other)}")
    end
  end

  defp tmp_dir!(prefix) do
    dir = Path.join(System.tmp_dir!(), "#{prefix}_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  defp write_yaml!(dir, rel, content) do
    path = Path.join(dir, rel)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
    path
  end

  describe "copy limits read from each card's own text (CR 100.2a)" do
    test "Seven Dwarves states a limit of seven: seven copies legal, eight not", %{
      store: store,
      vintage_pool: pool
    } do
      dwarves = defn!(store, "Seven Dwarves")

      # Its first line does not compile yet, yet its deck-construction line is still read.
      refute dwarves.supported?
      assert dwarves.abilities == []
      assert dwarves.deck_rules == [{:max_in_deck, "Seven Dwarves", 7}]
      assert dwarves.unreadable_deck_rules == []

      assert :ok == Deck.validate([{"Seven Dwarves", 7}, {"Swamp", 53}], pool)

      assert {:error, [{:too_many_copies, [{"Seven Dwarves", 8, 7}]}]} ==
               Deck.validate([{"Seven Dwarves", 8}, {"Swamp", 52}], pool)

      # A card with no readable rule of its own is held to the default four, never freed.
      {:ok, swamp} = CardStore.fetch_by_name(store, "Swamp")
      bare = Pool.from_definitions([%{dwarves | deck_rules: []}, swamp])

      assert {:error, [{:too_many_copies, [{"Seven Dwarves", 5, 4}]}]} ==
               Deck.validate([{"Seven Dwarves", 5}, {"Swamp", 55}], bare)
    end

    test "Nazgûl states a limit of nine, with a non-ASCII proper name", %{store: store} do
      pool = pool_with!(store, ["Nazgûl", "Swamp"])
      nazgul = defn!(store, "Nazgûl")

      refute nazgul.supported?
      assert nazgul.deck_rules == [{:max_in_deck, "Nazgûl", 9}]
      assert nazgul.unreadable_deck_rules == []

      assert :ok == Deck.validate([{"Nazgûl", 9}, {"Swamp", 51}], pool)

      assert {:error, [{:too_many_copies, [{"Nazgûl", 10, 9}]}]} ==
               Deck.validate([{"Nazgûl", 10}, {"Swamp", 50}], pool)
    end

    test "a deck rule is read although another of the card's lines does not compile", %{
      store: store,
      vintage_pool: pool
    } do
      rats = defn!(store, "Relentless Rats")

      assert match?({:unmatched_ability, 1, _}, rats.unsupported_reason)
      assert rats.abilities == []
      assert rats.deck_rules == [{:any_number_in_deck, "Relentless Rats"}]
      assert rats.unreadable_deck_rules == []

      assert :ok == Deck.validate([{"Relentless Rats", 20}, {"Swamp", 40}], pool)
    end

    test "all thirteen Vintage-pool copy-limit cards state their own limit, compiled or not", %{
      store: store,
      vintage_pool: pool
    } do
      for name <- @any_number_cards do
        defn = defn!(store, name)

        assert defn.deck_rules == [{:any_number_in_deck, name}], name
        assert defn.unreadable_deck_rules == [], name
      end

      for {name, limit} <- @finite_limit_cards do
        defn = defn!(store, name)

        assert defn.deck_rules == [{:max_in_deck, name, limit}], name
        assert defn.unreadable_deck_rules == [], name
      end

      # Every one of the thirteen is in deck scope however the rest of its text compiles.
      for name <- @any_number_cards ++ Enum.map(@finite_limit_cards, &elem(&1, 0)) do
        assert Pool.member?(pool, name), name
      end
    end

    test "basic lands are unlimited at any count, including a basic land with no land type", %{
      store: store
    } do
      pool = pool_with!(store, ["Wastes", "Snow-Covered Wastes", "Snow-Covered Plains", "Plains"])

      assert :ok == Deck.validate([{"Wastes", 5}, {"Plains", 55}], pool)
      assert :ok == Deck.validate([{"Wastes", 60}], pool)
      assert :ok == Deck.validate([{"Snow-Covered Wastes", 60}], pool)
      assert :ok == Deck.validate([{"Snow-Covered Plains", 60}], pool)
    end

    test "a nonbasic land with a basic land type is not exempt (CR 205.4c)", %{store: store} do
      pool = pool_with!(store, ["Plateau", "Swamp"])
      plateau = defn!(store, "Plateau")

      refute :basic in plateau.supertypes
      assert "Mountain" in plateau.subtypes

      assert :ok == Deck.validate([{"Plateau", 4}, {"Swamp", 56}], pool)

      assert {:error, [{:too_many_copies, [{"Plateau", 5, 4}]}]} ==
               Deck.validate([{"Plateau", 5}, {"Swamp", 55}], pool)
    end
  end

  describe "deck scope is Vintage pool membership (D14, 2026-12-10)" do
    test "the live Vintage pool is the deck scope and no card has an unreadable deck line", %{
      tidx: tidx,
      vintage_pool: pool
    } do
      assert length(tidx.card_oracle_ids) == 517
      assert length(tidx.pool_oracle_ids) == 32_454
      # The 7 combined meld back faces in pool.json are not deckable cards (CR 713.1b, 713.5a).
      assert Pool.size(pool) == 32_447

      unreadable =
        Enum.flat_map(pool.cards, fn {name, defn} ->
          Enum.map(defn.unreadable_deck_rules, fn {line, text} -> {name, line, text} end)
        end)

      assert unreadable == []
    end

    test "a pool card the engine cannot compile yet is in scope but not playable", %{
      store: store,
      vintage_pool: pool
    } do
      for name <- [
            "Relentless Rats",
            "Seven Dwarves",
            "Nazgûl",
            # A saga and a transforming DFC: layouts the engine does not compile at all yet.
            "The Naked Time",
            "Thing in the Ice // Awoken Horror"
          ] do
        defn = pool_defn!(pool, name)

        assert Pool.eligible_card?(defn), name
        refute defn.supported?, name
        refute Pool.playable_card?(defn), name
      end

      uncompiled_pool =
        Pool.from_definitions([
          pool_defn!(pool, "Thing in the Ice // Awoken Horror"),
          pool_defn!(pool, "The Naked Time"),
          defn!(store, "Plains")
        ])

      assert :ok ==
               Deck.validate(
                 [
                   {"Thing in the Ice // Awoken Horror", 4},
                   {"The Naked Time", 4},
                   {"Plains", 52}
                 ],
                 uncompiled_pool
               )
    end

    test "a Magic card outside the pool is not in scope, and a token is not a card", %{
      store: store
    } do
      pool = pool_with!(store, ["Mountain"])

      # Chaos Orb is a traditional Magic card the engine reads fine, but it is banned in Vintage
      # and so absent from data/derived/pool.json: scope is pool membership, not cardness.
      {:ok, chaos_orb} = CardStore.fetch_by_name(store, "Chaos Orb")
      assert Pool.eligible_card?(chaos_orb)
      refute Pool.member?(pool, "Chaos Orb")

      assert {:error, [{:not_in_scope, ["Chaos Orb"]}]} ==
               Deck.validate([{"Chaos Orb", 4}, {"Mountain", 60}], pool)

      # A non-Vintage split record is out of scope for the same reason.
      assert {:error, [{:not_in_scope, ["Fear (split card) // Loathing"]}]} ==
               Deck.validate([{"Fear (split card) // Loathing", 4}, {"Mountain", 60}], pool)

      {:ok, plains} = CardStore.fetch_by_name(store, "Plains")
      token = %{plains | oracle_id: "tok", name: "Some Token", layout: "token"}
      emblem = %{plains | oracle_id: "emb", name: "Some Emblem", layout: "emblem"}

      refute Pool.eligible_card?(token)
      refute Pool.eligible_card?(emblem)
      refute Pool.member?(Pool.from_definitions([token, emblem]), "Some Token")
    end

    test "combined meld back faces are excluded from deck scope while front meld cards remain (CR 713.1b, 713.5a)",
         %{store: store, vintage_pool: pool, lib: lib} do
      meld_results = [
        "Brisela, Voice of Nightmares",
        "Chittering Host",
        "Hanweir, the Writhing Township",
        "Mishra, Lost to Phyrexia",
        "Ragnarok, Divine Deliverance",
        "Titania, Gaea Incarnate",
        "Urza, Planeswalker"
      ]

      meld_fronts = [
        "Argoth, Sanctum of Nature",
        "Bruna, the Fading Light",
        "Fang, Fearless l'Cie",
        "Gisela, the Broken Blade",
        "Graf Rats",
        "Hanweir Battlements",
        "Hanweir Garrison",
        "Midnight Scavengers",
        "Mishra, Claimed by Gix",
        "Phyrexian Dragon Engine",
        "The Mightstone and Weakstone",
        "Titania, Voice of Gaea",
        "Urza, Lord Protector",
        "Vanille, Cheerful l'Cie"
      ]

      by_name = Map.new(store.by_oracle_id, fn {_oid, defn} -> {defn.name, defn} end)

      for name <- meld_results do
        defn = Map.fetch!(by_name, name)
        assert defn.meld_result?, name
        refute Pool.eligible_card?(defn), name
        refute Pool.member?(pool, name), name

        assert {:error, [{:not_in_scope, [^name]}]} =
                 Deck.validate([{name, 1}, {"Plains", 59}], pool)
      end

      for name <- meld_fronts do
        defn = Map.fetch!(by_name, name)
        refute defn.meld_result?, name
        assert Pool.eligible_card?(defn), name
        assert Pool.member?(pool, name), name
        assert :ok == Deck.validate([{name, 4}, {"Plains", 56}], pool)
      end

      # Structural check on CardLoader: detects meld_result by matching id or printed name
      # (covering oracle snapshots whose all_parts references another printing's id), and never
      # tags a meld_part front card.
      synthetic_result_by_name =
        CardLoader.parse_card(
          %{
            "id" => "printing-a",
            "oracle_id" => "t02-meld-res",
            "name" => "Melded Back",
            "layout" => "meld",
            "type_line" => "Creature — Test",
            "all_parts" => [
              %{"component" => "meld_part", "id" => "part-1", "name" => "Front One"},
              %{"component" => "meld_part", "id" => "part-2", "name" => "Front Two"},
              %{"component" => "meld_result", "id" => "printing-b", "name" => "Melded Back"}
            ]
          },
          lib
        )

      synthetic_front =
        CardLoader.parse_card(
          %{
            "id" => "part-1",
            "oracle_id" => "t02-meld-front",
            "name" => "Front One",
            "layout" => "meld",
            "type_line" => "Creature — Test",
            "all_parts" => [
              %{"component" => "meld_part", "id" => "part-1", "name" => "Front One"},
              %{"component" => "meld_result", "id" => "printing-b", "name" => "Melded Back"}
            ]
          },
          lib
        )

      assert synthetic_result_by_name.meld_result?
      refute Pool.eligible_card?(synthetic_result_by_name)
      refute synthetic_front.meld_result?
      assert Pool.eligible_card?(synthetic_front)
    end
  end

  describe "multi-face outside-game names and foreign deck rules (CR 709.4a, 712.6a, D18 #6)" do
    test "a non-split multi-face card's front-face deck rule applies under its combined pool name",
         %{lib: lib} do
      transform_card =
        CardLoader.parse_card(
          %{
            "oracle_id" => "t02-transform-any",
            "name" => "Swarming Front // Transformed Back",
            "layout" => "transform",
            "card_faces" => [
              %{
                "name" => "Swarming Front",
                "type_line" => "Creature — Rat",
                "oracle_text" => "A deck can have any number of cards named Swarming Front."
              },
              %{
                "name" => "Transformed Back",
                "type_line" => "Creature — Horror",
                "oracle_text" => ""
              }
            ]
          },
          lib
        )

      modal_dfc_card =
        CardLoader.parse_card(
          %{
            "oracle_id" => "t02-mdfc-seven",
            "name" => "Seven Front // Back Land",
            "layout" => "modal_dfc",
            "card_faces" => [
              %{
                "name" => "Seven Front",
                "mana_cost" => "{1}{R}",
                "type_line" => "Creature — Dwarf",
                "power" => "2",
                "toughness" => "2",
                "oracle_text" => "A deck can have up to seven cards named Seven Front."
              },
              %{
                "name" => "Back Land",
                "mana_cost" => "",
                "type_line" => "Land",
                "oracle_text" => ""
              }
            ]
          },
          lib
        )

      assert transform_card.faces == []
      assert transform_card.deck_rules == [{:any_number_in_deck, "Swarming Front"}]
      assert modal_dfc_card.supported?
      assert modal_dfc_card.faces != []
      assert modal_dfc_card.deck_rules == [{:max_in_deck, "Seven Front", 7}]

      pool = Pool.from_definitions([transform_card, modal_dfc_card, plains_defn()])

      assert :ok ==
               Deck.validate(
                 [{"Swarming Front // Transformed Back", 20}, {"Plains", 40}],
                 pool
               )

      assert :ok ==
               Deck.validate([{"Seven Front // Back Land", 7}, {"Plains", 53}], pool)

      assert {:error, [{:too_many_copies, [{"Seven Front // Back Land", 8, 7}]}]} ==
               Deck.validate([{"Seven Front // Back Land", 8}, {"Plains", 52}], pool)
    end

    test "a split card's deck rule naming either half applies whether compiled or not (CR 709.4a)",
         %{lib: lib} do
      compiled_split =
        CardLoader.parse_card(
          %{
            "oracle_id" => "t02-split-compiled",
            "name" => "Left Half // Right Half",
            "layout" => "split",
            "card_faces" => [
              %{
                "name" => "Left Half",
                "mana_cost" => "{U}",
                "type_line" => "Instant",
                "oracle_text" => "Draw a card."
              },
              %{
                "name" => "Right Half",
                "mana_cost" => "{R}",
                "type_line" => "Instant",
                "oracle_text" => "A deck can have up to seven cards named Right Half."
              }
            ]
          },
          lib
        )

      uncompiled_split =
        CardLoader.parse_card(
          %{
            "oracle_id" => "t02-split-uncompiled",
            "name" => "Alpha Half // Beta Half",
            "layout" => "split",
            "card_faces" => [
              %{
                "name" => "Alpha Half",
                "mana_cost" => "{U}",
                "type_line" => "Instant",
                "oracle_text" =>
                  "A deck can have any number of cards named Alpha Half.\nUnmatched nonsense line."
              },
              %{
                "name" => "Beta Half",
                "mana_cost" => "{R}",
                "type_line" => "Instant",
                "oracle_text" => "Draw a card."
              }
            ]
          },
          lib
        )

      assert compiled_split.supported?
      assert compiled_split.deck_rules == [{:max_in_deck, "Right Half", 7}]
      refute uncompiled_split.supported?
      assert uncompiled_split.faces == []
      assert uncompiled_split.deck_rules == [{:any_number_in_deck, "Alpha Half"}]

      pool = Pool.from_definitions([compiled_split, uncompiled_split, plains_defn()])

      assert :ok ==
               Deck.validate([{"Left Half // Right Half", 7}, {"Plains", 53}], pool)

      assert {:error, [{:too_many_copies, [{"Left Half // Right Half", 8, 7}]}]} ==
               Deck.validate([{"Left Half // Right Half", 8}, {"Plains", 52}], pool)

      assert :ok ==
               Deck.validate([{"Alpha Half // Beta Half", 20}, {"Plains", 40}], pool)
    end

    test "a deck rule naming another card or a non-split back face fails loudly as unreadable", %{
      lib: lib
    } do
      foreign_rule_card =
        CardLoader.parse_card(
          %{
            "oracle_id" => "t02-foreign-rule",
            "name" => "Foreign Rule Card",
            "layout" => "normal",
            "type_line" => "Creature — Test",
            "oracle_text" => "A deck can have any number of cards named Someone Else."
          },
          lib
        )

      # Outside the game, a DFC has only its front face's name (CR 712.6a), so a rule naming its
      # back face names none of its own outside-game names and must not silently default to four.
      back_named_dfc =
        CardLoader.parse_card(
          %{
            "oracle_id" => "t02-back-named-dfc",
            "name" => "Front Only // Hidden Back",
            "layout" => "transform",
            "card_faces" => [
              %{
                "name" => "Front Only",
                "type_line" => "Creature — Test",
                "oracle_text" => "A deck can have any number of cards named Hidden Back."
              },
              %{
                "name" => "Hidden Back",
                "type_line" => "Creature — Test",
                "oracle_text" => ""
              }
            ]
          },
          lib
        )

      hand_built_unknown = %CardDefinition{
        oracle_id: "t02-hand-built-unknown",
        name: "Hand Built Foreign",
        layout: "normal",
        types: [:creature],
        abilities: [%{kind: :deck_rule, rule: {:max_in_deck, "Another Card", 7}}]
      }

      pool =
        Pool.from_definitions([
          foreign_rule_card,
          back_named_dfc,
          hand_built_unknown,
          plains_defn()
        ])

      for name <- ["Foreign Rule Card", "Front Only // Hidden Back", "Hand Built Foreign"],
          count <- [1, 4, 5] do
        assert {:error, [{:unreadable_deck_rule, [{^name, 1, text}]}]} =
                 Deck.validate([{name, count}, {"Plains", 60 - count}], pool)

        assert text =~ "unrecognized deck rule"
      end
    end
  end

  describe "an unreadable deck-construction line fails loudly" do
    test "a copy-limit line no template reads is reported, never defaulted or freed", %{
      store: store,
      lib: lib
    } do
      defn =
        CardLoader.parse_card(
          %{
            "name" => "Unreadable Deck Card",
            "oracle_id" => "t02-unreadable",
            "layout" => "normal",
            "type_line" => "Creature — Test",
            "oracle_text" =>
              "A deck can have up to twenty-five cards named Unreadable Deck Card.\nFlying"
          },
          lib
        )

      assert defn.deck_rules == []
      assert [{1, text}] = defn.unreadable_deck_rules
      assert text =~ "A deck can have up to twenty-five cards named Unreadable Deck Card."

      pool = Pool.from_definitions([defn, defn!(store, "Plains")])

      # At any count the deck fails the same way: the validator neither holds the card to four
      # copies nor frees it from the limit.
      for count <- [1, 4, 5, 25] do
        assert {:error, [{:unreadable_deck_rule, entries}]} =
                 Deck.validate([{"Unreadable Deck Card", count}, {"Plains", 60 - count}], pool)

        assert [{"Unreadable Deck Card", 1, text}] = entries
        assert text =~ "up to twenty-five cards named Unreadable Deck Card"
      end
    end

    test "a real card whose limit template is missing from the library is unreadable too", %{
      store: store,
      lib: lib
    } do
      without_finite = %{
        lib
        | abilities: Enum.reject(lib.abilities, &(&1.id == "deck_up_to_named"))
      }

      defn = CardLoader.parse_card(scyll_record(store, "Seven Dwarves"), without_finite)

      assert defn.deck_rules == []
      assert [{2, text}] = defn.unreadable_deck_rules
      assert text =~ Preme.TestText.line!(:seven_dwarves)

      pool = Pool.from_definitions([defn, defn!(store, "Plains")])

      assert {:error, [{:unreadable_deck_rule, entries}]} =
               Deck.validate([{"Seven Dwarves", 3}, {"Plains", 57}], pool)

      assert [{"Seven Dwarves", 2, _text}] = entries
    end

    test "companion, ante, draft-reveal and deckbuilding text states no copy limit", %{
      store: store,
      lib: lib
    } do
      for name <- [
            "Gyruda, Doom of Depths",
            "Caller of the Untamed",
            "Tempest Efreet",
            "Cryptic Spires"
          ] do
        defn = defn!(store, name)

        assert defn.unreadable_deck_rules == [], name
        assert defn.deck_rules == [], name
      end

      assert Templates.extract_deck_rules(
               "Companion — Your starting deck contains only cards with power 3 or less.",
               %{name: "Test", types: [:creature]},
               lib
             ) == {[], []}
    end
  end

  describe "deck-rule templates (D18)" do
    test "a :deck_rule template needs no gameplay scenario but is still checked", %{
      lib: lib,
      fdn: fdn
    } do
      # An empty scenario directory covers nothing, so every non-Foundations template would be
      # reported missing except the `:deck_rule` ones (D14: checked before a game starts).
      assert {:error, errs} =
               ScenarioGate.check(lib, fdn, Path.join(System.tmp_dir!(), "no-such-scenarios"), [])

      missing = for {:missing_template_scenario, id} <- errs, do: id

      refute "deck_up_to_named" in missing
      refute "deck_any_number_named" in missing
      assert "double_each_kind_of_counter" in missing

      # An exception naming a :deck_rule template is stale: the template needs no scenario, so an
      # exception "covering" one would hide it from the missing-scenario report forever.
      assert {:error, errs} =
               ScenarioGate.check(
                 lib,
                 fdn,
                 Path.join(System.tmp_dir!(), "no-such-scenarios"),
                 ["deck_up_to_named"]
               )

      assert Enum.any?(errs, &match?({:stale_template_exception, {"deck_up_to_named", _}}, &1))

      # Every D18/D19 check still runs over both deck-rule templates.
      assert :ok == Checker.check_all(lib, fdn)

      assert Enum.any?(
               lib.abilities,
               &(&1.id == "deck_up_to_named" and &1.kind == :deck_rule)
             )
    end

    test "a :deck_rule template may not embed a card name as an IR literal" do
      dir = tmp_dir!("preme_t02_deck_rule_literal")
      write_fixture_library!(dir, "any_number")

      File.write!(
        Path.join(dir, "abilities.yaml"),
        """
        abilities:
          - id: "deck_literal_name"
            kind: "deck_rule"
            cr: "100.2a"
            pattern: "A deck can have any number of cards named {name:proper_name}."
            ir:
              kind: "deck_rule"
              rule: ["any_number_in_deck", "Some Card Name"]
        """
      )

      assert {:error, {:invalid_deck_rule_name_ref, "Some Card Name"}} = Templates.load(dir)
    end

    test "a :deck_rule template's IR binds the name and the limit through slots" do
      dir = tmp_dir!("preme_t02_deck_rule_slots")
      write_fixture_library!(dir, "up_to")

      assert {:ok, %Library{} = lib} = Templates.load(dir)
      [entry] = Enum.filter(lib.abilities, &(&1.id == "deck_up_to_named"))

      # Both the card name and the finite limit are slot bindings, never IR literals.
      assert entry.ir == %{
               kind: :deck_rule,
               rule: {:max_in_deck, {:slot_ref, "name"}, {:slot_ref, "limit"}}
             }

      assert {:ok, %{kind: :deck_rule, rule: {:max_in_deck, "Some Name", 7}}} =
               Loader.instantiate(entry.ir, %{"name" => "Some Name", "limit" => 7})
    end

    test "the library's deck_up_to_named pattern reads a finite limit and an unlimited rule" do
      lib = Templates.load!()
      info = %{name: "Test", types: [:creature]}

      assert Templates.extract_deck_rules(
               "A deck can have up to seven cards named Test.",
               info,
               lib
             ) == {[{:max_in_deck, "Test", 7}], []}

      assert Templates.extract_deck_rules(
               "A deck can have any number of cards named Test.",
               info,
               lib
             ) == {[{:any_number_in_deck, "Test"}], []}

      assert {[], [{1, text}]} =
               Templates.extract_deck_rules("A deck can have one card named Test.", info, lib)

      assert text =~ "A deck can have one card named Test."
    end
  end

  describe "a compiled card cannot hide an unreadable deck rule" do
    test "an ambiguous deck rule on a compiled card is still unreadable, not silently defaulted" do
      dir = tmp_dir!("preme_t02_ambiguous_deck_rule")
      write_fixture_library!(dir, "up_to")

      File.write!(
        Path.join(dir, "abilities.yaml"),
        """
        abilities:
          - id: "deck_up_to_named"
            kind: "deck_rule"
            cr: "100.2a"
            pattern: "A deck can have up to {limit:plural_number} cards named {name:proper_name}."
            ir:
              kind: "deck_rule"
              rule: ["max_in_deck", "$name", "$limit"]
          - id: "deck_up_to_named_clone"
            kind: "deck_rule"
            cr: "100.2a"
            pattern: "A deck can have up to {limit:plural_number} cards named {name:proper_name}."
            ir:
              kind: "deck_rule"
              rule: ["max_in_deck", "$name", "$limit"]
        """
      )

      assert {:ok, lib} = Templates.load(dir)

      defn =
        CardLoader.parse_card(
          %{
            "name" => "Ambiguous Deck Card",
            "oracle_id" => "t02-ambiguous",
            "layout" => "normal",
            "type_line" => "Creature — Test",
            "oracle_text" => "A deck can have up to seven cards named Ambiguous Deck Card."
          },
          lib
        )

      # The line matches more than one template, so no rule is collected; the compiled card
      # reports the line as unreadable rather than hiding it behind a match (D18 #6, D19 #2).
      assert defn.supported?
      assert defn.deck_rules == []
      assert [{1, text}] = defn.unreadable_deck_rules
      assert text =~ "up to seven cards named Ambiguous Deck Card"

      pool = Pool.from_definitions([defn, plains_defn()])

      assert {:error, [{:unreadable_deck_rule, entries}]} =
               Deck.validate([{"Ambiguous Deck Card", 4}, {"Plains", 56}], pool)

      assert [{"Ambiguous Deck Card", 1, _text}] = entries
    end
  end

  describe "a card the validator has not read gets no fabricated copy limit" do
    test "an out-of-scope card is reported out of scope, not for too many copies", %{
      store: store
    } do
      {:ok, plains} = CardStore.fetch_by_name(store, "Plains")
      pool = Pool.from_definitions([plains])

      # `Snow-Covered Plains` is a basic land card, but this pool has no definition for it: the
      # only fault is that it is out of scope, so no `{:max, 4}` limit is invented for it.
      assert {:error, [{:not_in_scope, ["Snow-Covered Plains"]}]} =
               Deck.validate([{"Snow-Covered Plains", 5}, {"Plains", 60}], pool)
    end
  end

  describe "a card's own copy limit overrides the default four (CR 101.1)" do
    test "a stricter finite limit binds below four copies and a looser one above", %{
      store: store
    } do
      two = limit_defn!("t02-two-copies", "Two-Copy Card", 2)
      one = limit_defn!("t02-one-copy", "One-Copy Card", 1)
      pool = Pool.from_definitions([two, one, defn!(store, "Plains")])

      assert :ok =
               Deck.validate([{"Two-Copy Card", 2}, {"One-Copy Card", 1}, {"Plains", 57}], pool)

      # The card's own limit is stricter than the default, and the default never raises it.
      assert {:error, [{:too_many_copies, entries}]} =
               Deck.validate([{"Two-Copy Card", 3}, {"Plains", 57}], pool)

      assert [{"Two-Copy Card", 3, 2} | _] = entries

      assert {:error, [{:too_many_copies, entries}]} =
               Deck.validate([{"One-Copy Card", 2}, {"Plains", 58}], pool)

      assert [{"One-Copy Card", 2, 1} | _] = entries
    end
  end

  describe "Pool.from_supported/1 admits whole traditional records" do
    test "a multi-face record is judged by its own identity, not by its faces' names" do
      # A funny record whose halves are each separately printed as ordinary cards: the halves'
      # names are choosable card names (CR 201.4a), but the record itself is not a traditional
      # Magic card (CR 100.2a, D1), so naming the halves may not admit it.
      store =
        CardStore.new([funny_multiface_defn("t02-not-a-card", "Bind // Liberate")])
        |> CardStore.put_valid_card_names(["Bind", "Liberate"])
        |> CardStore.put_valid_oracle_ids(["t02-some-record"])
        |> CardStore.put(
          funny_multiface_defn("t02-known-record", "Known Half One // Known Half Two")
        )
        |> CardStore.put_valid_oracle_ids(["t02-known-record"])

      pool = Pool.from_supported(store)

      assert Pool.member?(pool, "Known Half One // Known Half Two")
      refute Pool.member?(pool, "Bind // Liberate")
    end

    test "a store with only valid names still judges a multi-face card face by face" do
      defn = funny_multiface_defn("t02-not-a-card", "Bind // Liberate")

      store = CardStore.new([defn]) |> CardStore.put_valid_card_names(["Bind", "Liberate"])

      assert Pool.member?(Pool.from_supported(store), "Bind // Liberate")
    end
  end

  describe "a non-ASCII card name (CR 201.1)" do
    test "Normalizer masks a multi-word name whose letters are outside ASCII" do
      # A legendary card, so `:legendary` pronoun rewriting runs on the line: an ASCII
      # `@proper_word` masks only "Nazg", leaving "His Rider" to be rewritten as "Its Rider".
      info = %{name: "Nazgûl, His Rider", supertypes: [:legendary], types: [:creature]}

      assert [%{text: text}] =
               Normalizer.normalize(
                 "A deck can have up to nine cards named Nazgûl, His Rider.",
                 info
               )

      assert text == "A deck can have up to nine cards named Nazgûl, His Rider."
    end

    test "a name of letters outside ASCII is not split by a shorter card's name" do
      # The lookaround classes must treat a non-ASCII letter as part of a word, or the shorter
      # name rewrites the prefix of the longer one and leaves the rest as ordinary text.
      info = %{name: "Nazg", supertypes: [], types: [:creature]}

      assert [%{text: text}] =
               Normalizer.normalize(
                 "Destroy target creature named Lim-Dûl or Nazgûl. Nazg enters tapped.",
                 info
               )

      assert text == "Destroy target creature named Lim-Dûl or Nazgûl. {SELF} enters tapped."
    end

    test "Templates reads the deck rule of a multi-word non-ASCII name" do
      lib = Templates.load!()
      info = %{name: "Éomer, Éomer", types: [:creature]}

      assert Templates.extract_deck_rules(
               "A deck can have any number of cards named Éomer, Éomer.",
               info,
               lib
             ) == {[{:any_number_in_deck, "Éomer, Éomer"}], []}
    end
  end

  describe "oracle adapter deck pool (D5, D14)" do
    test "a Foundations card file with a tier is still rejected, a non-Foundations one is not", %{
      store: store,
      lib: lib,
      tidx: tidx
    } do
      {:ok, baseline} = Baseline.read()
      {:ok, fdn_card} = CardStore.fetch_by_name(store, "Bear Cub")
      {:ok, pool_card} = CardStore.fetch_by_name(store, "Lightning Bolt")
      dir = tmp_dir!("preme_t02_tier")

      fdn_path =
        write_yaml!(
          dir,
          "bear-cub.yaml",
          """
          card: Bear Cub
          oracle_id: #{fdn_card.oracle_id}
          tier: 1
          lines: []
          rulings: {}
          """
        )

      assert {:ok, [res]} =
               Runner.run([fdn_path],
                 root: dir,
                 card_store: store,
                 token_index: tidx,
                 library: lib,
                 baseline: baseline,
                 max_concurrency: 1
               )

      assert res.status == :fail
      assert res.reason =~ "Foundations card Bear Cub"

      pool_path =
        write_yaml!(
          dir,
          "lightning-bolt.yaml",
          """
          card: Lightning Bolt
          oracle_id: #{pool_card.oracle_id}
          tier: 1
          lines:
          #{oracle_lines(pool_card)}
          rulings: {}
          """
        )

      assert {:ok, [pool_res]} =
               Runner.run([pool_path],
                 root: dir,
                 card_store: store,
                 token_index: tidx,
                 library: lib,
                 baseline: baseline,
                 max_concurrency: 1
               )

      # Lightning Bolt is in the Vintage pool and compiles, so its tiered file is not the
      # Foundations-tier fault; only its own tier-1 checks apply.
      assert pool_res.status == :pass
    end

    test "the runner judges deck scope by the Vintage pool, not Foundations", %{
      store: store,
      lib: lib,
      tidx: tidx
    } do
      dir = tmp_dir!("preme_t02_deck")

      rats_path =
        write_yaml!(
          dir,
          "relentless-rats.yaml",
          """
          deck: Relentless Rats is exempt from the four-copy limit
          cards:
            - { card: Relentless Rats, count: 20 }
            - { card: Swamp, count: 40 }
          legal: true
          """
        )

      assert {:ok, [res]} =
               Runner.run([rats_path],
                 root: dir,
                 card_store: store,
                 token_index: tidx,
                 library: lib,
                 max_concurrency: 1
               )

      assert res.kind == :deck
      assert res.status == :pass

      plains_path =
        write_yaml!(
          dir,
          "snow-covered-plains.yaml",
          """
          deck: A basic land outside Foundations is in Vintage scope
          cards:
            - { card: Snow-Covered Plains, count: 4 }
            - { card: Plains, count: 60 }
          legal: true
          """
        )

      assert {:ok, [plains_res]} =
               Runner.run([plains_path],
                 root: dir,
                 card_store: store,
                 token_index: tidx,
                 library: lib,
                 max_concurrency: 1
               )

      assert plains_res.status == :pass
    end
  end

  describe "Pool.from_supported/1 keeps compiled multi-face cards" do
    test "multi-face cards indexed under a combined name survive the valid-name check", %{
      store: store
    } do
      pool = Pool.from_supported(store)

      {:ok, multiface} = CardStore.fetch_by_name(store, "Gollum, Silent Slinker // Meager Meal")
      assert multiface.faces != []
      assert Pool.playable_card?(multiface)
      assert Pool.member?(pool, "Gollum, Silent Slinker // Meager Meal")

      # A non-Vintage split record whose face name is not a choosable card name is excluded.
      refute Pool.member?(pool, "Fear (split card) // Loathing")

      assert Enum.all?(pool.cards, fn {_name, defn} -> Pool.playable_card?(defn) end)

      assert Enum.any?(
               pool.cards,
               fn {_name, defn} ->
                 defn.faces != [] and
                   Enum.all?(defn.faces, &MapSet.member?(store.valid_card_names, &1.name))
               end
             )
    end

    test "eligible_card?/1 is deck scope while playable_card?/1 is gameplay playability", %{
      store: store
    } do
      {:ok, plains} = CardStore.fetch_by_name(store, "Plains")
      {:ok, rats} = CardStore.fetch_by_name(store, "Relentless Rats")

      assert Pool.eligible_card?(plains)
      assert Pool.playable_card?(plains)
      assert Pool.eligible_card?(rats)
      refute Pool.playable_card?(rats)

      supported_only = %CardStore{by_name: %{"Relentless Rats" => rats}}
      refute Pool.member?(Pool.from_supported(supported_only), "Relentless Rats")
      assert Pool.member?(Pool.from_definitions([rats]), "Relentless Rats")
    end
  end

  # --- helpers ---

  defp oracle_lines(%CardDefinition{oracle_text: text}) do
    text
    |> String.split(~r/\r?\n/, trim: true)
    |> Enum.map_join("\n", &"  - #{JSON.encode!(&1)}")
  end

  # Rebuilds the raw Scryfall record shape `Preme.CardLoader.parse_card/2` reads from a compiled
  # definition, so a card can be re-parsed against a modified template library.
  defp scyll_record(store, name) do
    defn = defn!(store, name)

    types = Enum.map_join(defn.types, " ", &(&1 |> Atom.to_string() |> String.capitalize()))

    type_line =
      case defn.subtypes do
        [] -> types
        subtypes -> types <> " — " <> Enum.join(subtypes, " ")
      end

    %{
      "name" => defn.name,
      "oracle_id" => defn.oracle_id,
      "layout" => defn.layout,
      "type_line" => type_line,
      "oracle_text" => defn.oracle_text
    }
  end

  defp plains_defn do
    %CardDefinition{
      oracle_id: "t02-plains",
      name: "Plains",
      layout: "normal",
      supertypes: [:basic],
      types: [:land]
    }
  end

  defp limit_defn!(oracle_id, name, limit) do
    %CardDefinition{
      oracle_id: oracle_id,
      name: name,
      layout: "normal",
      types: [:creature],
      deck_rules: [{:max_in_deck, name, limit}]
    }
  end

  defp funny_multiface_defn(oracle_id, name) do
    face = fn name ->
      %{
        name: name,
        mana_cost: nil,
        mana_value: 0,
        supertypes: [],
        types: [:instant],
        subtypes: [],
        colors: [],
        power: nil,
        toughness: nil,
        station_pt: nil,
        loyalty: nil,
        oracle_text: "",
        stripped_text: "",
        abilities: [],
        line_offset: 0,
        raw_line_count: 0
      }
    end

    %CardDefinition{
      oracle_id: oracle_id,
      name: name,
      layout: "split",
      supertypes: [],
      types: [:instant],
      colors: [],
      supported?: true,
      faces: [face.("Bind"), face.("Liberate")]
    }
  end

  defp write_fixture_library!(dir, deck_rule) do
    File.write!(Path.join(dir, "manifest.yaml"), """
    schema_version: 1
    library_version: "0.0.1-test"
    """)

    File.write!(Path.join(dir, "keywords.yaml"), "keywords: []\n")

    File.write!(Path.join(dir, "subjects.yaml"), """
    subjects:
      - id: "subj_you"
        domain: "player"
        pattern: "you"
        ir: "controller"
    """)

    File.write!(Path.join(dir, "prefixes.yaml"), "prefixes: []\n")
    File.write!(Path.join(dir, "clauses.yaml"), "clauses: []\n")
    File.write!(Path.join(dir, "abilities.yaml"), fixture_deck_rule!(deck_rule))
  end

  defp fixture_deck_rule!("any_number") do
    """
    abilities:
      - id: "deck_any_number_named"
        kind: "deck_rule"
        cr: "100.2a"
        pattern: "A deck can have any number of cards named {name:proper_name}."
        ir:
          kind: "deck_rule"
          rule: ["any_number_in_deck", "$name"]
    """
  end

  defp fixture_deck_rule!("up_to") do
    """
    abilities:
      - id: "deck_up_to_named"
        kind: "deck_rule"
        cr: "100.2a"
        pattern: "A deck can have up to {limit:plural_number} cards named {name:proper_name}."
        ir:
          kind: "deck_rule"
          rule: ["max_in_deck", "$name", "$limit"]
    """
  end
end
