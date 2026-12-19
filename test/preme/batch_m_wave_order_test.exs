defmodule Preme.BatchMWaveOrderTest do
  @moduledoc """
  Batch M unit tests covering:
    * D18 card-name check (`Normalizer` dot-abbreviation guard + `Checker` ID/pattern/IR checks)
    * CR 702.33a / 113.6d–e kicker and cast-cost source-zone derivation
    * `Preme.Templates.WaveOrder` greedy wave ordering, co-required bridge pairs,
      D5 citation card selection (most shared line, preferring no own rulings),
      non-completing tail ordering, fail-loud error/invariant checks, output path
      guards, and `Mix.Tasks.Preme.WaveOrder` CLI validation
  """
  use ExUnit.Case, async: true

  alias Mix.Tasks.Preme.WaveOrder, as: WaveOrderTask
  alias Preme.CardPool
  alias Preme.Characteristics
  alias Preme.Templates
  alias Preme.Templates.Checker
  alias Preme.Templates.Loader
  alias Preme.Templates.Normalizer
  alias Preme.Templates.RuntimeSemantics
  alias Preme.Templates.WaveOrder

  describe "D18 card-name check (Normalizer legend shorts & Checker ID/pattern/IR)" do
    test "only printed keywords may overlap a one-word legendary shorthand" do
      legend = %{"name" => "Living Example", "type_line" => "Legendary Artifact"}
      gear = %{"name" => "Example Axe", "keywords" => ["Living weapon"]}
      proposal = fn text -> %{keywords: [%{text: text, atom: :living_weapon}]} end

      assert [] == Checker.check_proposed_card_names(proposal.("living weapon"), [legend, gear])

      for {text, pool} <- [
            {"living weapon", [legend]},
            {"living elsewhere", [legend, gear]},
            {"living weapon", [gear, %{"name" => "Living Weapon"}]},
            {"living weapon", [gear, %{"name" => "Living"}]}
          ] do
        assert [{:card_name_in_template, _}] =
                 Checker.check_proposed_card_names(proposal.(text), pool)
      end
    end

    test "a title collision requires a closed keyword printed on a different card" do
      title = %{"name" => "Battle Cry"}

      card = %{
        "name" => "Test Warrior",
        "keywords" => ["Battle Cry"],
        "oracle_text" => "Haste\nBattle cry (Reminder.)"
      }

      keyword = %{text: "battle cry", atom: :battle_cry}
      check = fn kw, c -> Checker.check_proposed_card_names(%{keywords: [kw]}, [title, c]) end
      assert [] == check.(keyword, card)

      for bad <- [
            Map.delete(card, "keywords"),
            Map.delete(card, "oracle_text"),
            %{card | "name" => "Battle Cry"},
            %{card | "oracle_text" => "Battle cry deals damage."}
          ] do
        assert [{:card_name_in_template, _}] = check.(keyword, bad)
      end

      assert [{:card_name_in_template, _}] = check.(%{keyword | atom: :mentor}, card)
      clause = %{id: "example", pattern: "Battle cry", raw_ir: %{}}

      assert [{:card_name_in_template, _}] =
               Checker.check_proposed_card_names(%{clauses: [clause]}, [title, card])
    end

    test "Normalizer.short_legend_names/2 rejects dot-abbreviated titles like Lt. while keeping valid stems" do
      refute "Lt." in Normalizer.short_legend_names("Lt. Cmdr. Geordi La Forge", true)
      refute "Dr." in Normalizer.short_legend_names("Dr. Ian Malcolm", true)
      assert "Éowyn" in Normalizer.short_legend_names("Éowyn, Shieldmaiden", true)
    end

    test "catches full card names in IDs and all card/legend names in patterns and IR without flagging generic single-word legend stems in IDs" do
      pool_cards = [
        %{
          "name" => "Mass of Mysteries",
          "type_line" => "Legendary Creature — Elemental",
          "oracle_text" => "Flying"
        },
        %{
          "name" => "Lt. Cmdr. Geordi La Forge",
          "type_line" => "Legendary Creature — Human Artificer",
          "oracle_text" => "Vigilance"
        },
        %{
          "name" => "Tarmogoyf",
          "type_line" => "Creature — Lhurgoyf",
          "oracle_text" => "Flying"
        },
        %{
          "name" => "Maze's End",
          "type_line" => "Land",
          "oracle_text" => "Maze's End enters tapped."
        }
      ]

      clean_ids = %{
        prefixes: [
          %{
            id: "trigger_opponent_creature_dies_if_toughness_lt",
            pattern: "Whenever a creature an opponent controls dies, ",
            raw_ir: %{"kind" => "triggered"}
          }
        ],
        clauses: [
          %{
            id: "exile_mass",
            pattern: "Exile {target:mass_object_subject}.",
            raw_ir: ["move_zone", "$target", "exile", %{}],
            raw_targets: []
          },
          %{
            id: "destroy_mass",
            pattern: "Destroy {target:mass_object_subject}.",
            raw_ir: ["destroy", "$target"],
            raw_targets: []
          }
        ]
      }

      assert [] == Checker.check_proposed_card_names(clean_ids, pool_cards)

      bad_entries = %{
        clauses: [
          # Multi-word full card name in snake_case ID (with dropped apostrophe)
          %{
            id: "mazes_end_search",
            pattern: "Draw a card.",
            raw_ir: ["draw_cards", "controller", 1],
            raw_targets: []
          },
          # Multi-word full legend name in snake_case ID
          %{
            id: "mass_of_mysteries_trigger",
            pattern: "Draw a card.",
            raw_ir: ["draw_cards", "controller", 1],
            raw_targets: []
          },
          # Full single-word non-rules card name in ID
          %{
            id: "tarmogoyf_clause",
            pattern: "Draw a card.",
            raw_ir: ["draw_cards", "controller", 1],
            raw_targets: []
          },
          # Card name in pattern
          %{
            id: "generic_clause_a",
            pattern: "Destroy Tarmogoyf.",
            raw_ir: ["destroy", "self"],
            raw_targets: []
          },
          # Card name in raw_ir
          %{
            id: "generic_clause_b",
            pattern: "Draw a card.",
            raw_ir: %{"note" => "Tarmogoyf"},
            raw_targets: []
          },
          # Card name in raw_targets
          %{
            id: "generic_clause_c",
            pattern: "Draw two cards.",
            raw_ir: ["draw_cards", "controller", 2],
            raw_targets: [%{"note" => "Mass of Mysteries"}]
          },
          # Single-word legend stem still caught in pattern
          %{
            id: "generic_clause_d",
            pattern: "When Mass enters, draw a card.",
            raw_ir: ["draw_cards", "controller", 1],
            raw_targets: []
          }
        ]
      }

      errs = Checker.check_proposed_card_names(bad_entries, pool_cards)
      flagged_ids = MapSet.new(errs, fn {:card_name_in_template, {:clauses, id, _, _}} -> id end)

      for expected <- [
            "mazes_end_search",
            "mass_of_mysteries_trigger",
            "tarmogoyf_clause",
            "generic_clause_a",
            "generic_clause_b",
            "generic_clause_c",
            "generic_clause_d"
          ] do
        assert MapSet.member?(flagged_ids, expected),
               "expected #{expected} to be flagged, got: #{inspect(errs)}"
      end
    end

    test "main-line templates pass check_proposed_card_names on a corpus containing Mass and Lt. legends" do
      lib = Templates.load!()

      pool_cards = [
        %{
          "name" => "Mass of Mysteries",
          "type_line" => "Legendary Creature — Elemental",
          "oracle_text" => "Flying"
        },
        %{
          "name" => "Lt. Cmdr. Geordi La Forge",
          "type_line" => "Legendary Creature — Human Artificer",
          "oracle_text" => "Vigilance"
        }
      ]

      main_entries = %{
        subject_parts: Templates.SubjectGrammar.all_entries(lib.subject_parts),
        subjects: lib.subjects,
        prefixes: lib.prefixes,
        clauses: lib.clauses,
        abilities: lib.abilities,
        keywords: lib.keyword_list
      }

      assert [] == Checker.check_proposed_card_names(main_entries, pool_cards)
    end
  end

  describe "CR 702.33a / 113.6d–e kicker and cast-cost source zones" do
    test "Characteristics.source_zones/2 derives [:stack] for :kicker and CR 113.6d cost abilities, and castable zones for :conditional_flash_cost" do
      kicker_ab = %{id: {:line, 1}, line: 1, kind: :kicker, cost: %{R: 1}}

      assert Characteristics.source_zones(kicker_ab) == [:stack]
      assert Characteristics.functions_in_zone?(kicker_ab, :stack)
      refute Characteristics.functions_in_zone?(kicker_ab, :hand)
      refute Characteristics.functions_in_zone?(kicker_ab, :battlefield)

      for kind <- [:cost_reduction, :additional_cost, :alternative_cost] do
        assert Characteristics.source_zones(%{kind: kind}) == [:stack]
      end

      assert Characteristics.source_zones(%{kind: :conditional_flash_cost}) == [
               :stack,
               :hand,
               :graveyard,
               :exile,
               :library
             ]
    end

    test "RuntimeSemantics reports derived [:stack] source zones for kicker_ability" do
      kicker_ab = %{id: {:line, 1}, line: 1, kind: :kicker, cost: [{:mana, %{generic: 2, U: 1}}]}
      sem = RuntimeSemantics.analyze_ability(kicker_ab)

      assert sem.source_zones.effective == [:stack]
      assert sem.source_zones.raw == :omitted
      assert sem.source_zones.derived_from_omitted? == true
      assert sem.source_zones.overrides_ir? == false
    end
  end

  describe "Preme.Templates.WaveOrder on a synthetic fixture library" do
    test "orders greedily, handles co-required bridge pairs, picks D5 citation cards, and places non-completing entries last" do
      tmp = tmp_dir!("wave_order_fixture")
      base_dir = Path.join(tmp, "base_templates")
      proposed_path = Path.join(tmp, "proposed.yaml")
      order_tsv = Path.join(tmp, "wave-order.tsv")
      cards_tsv = Path.join(tmp, "wave-cards.tsv")

      write_fixture_base_library!(base_dir)
      write_fixture_proposed!(proposed_path)

      pool = fixture_pool()

      pool_meta = %{
        # Card with own ruling (cards_sharing < 3) on the shared gain-2-life line
        "oid-life-own-ruling" => %{
          in_fdn: false,
          rulings: [%{id: "r1", text: "Card-specific ruling.", cards_sharing: 1}]
        },
        # Card with only a shared ruling (cards_sharing >= 3) on the shared gain-2-life line
        "oid-life-shared-ruling" => %{
          in_fdn: false,
          rulings: [%{id: "r2", text: "Shared ruling.", cards_sharing: 10}]
        },
        # Card with no rulings at all on a less-shared gain-5-life line
        "oid-life-rare-line" => %{in_fdn: false, rulings: []}
      }

      {:ok, res} =
        WaveOrder.build(proposed_path, pool,
          templates_dir: base_dir,
          pool_meta: pool_meta,
          concurrency: 2
        )

      # Newly compiling cards:
      #   3 single-entry cards using clause `fx_gain_life`:
      #     - Alpha Healer (own ruling, "You gain 2 life." shared by 2 pool cards)
      #     - Beta Healer (shared ruling only -> no own ruling, same 2-card shared line)
      #     - Gamma Healer (no rulings, rare 1-card "You gain 5 life." line)
      #   2 single-entry cards using subject part `subj_pre_legendary`:
      #     - Delta Slayer ("Destroy target legendary creature.")
      #     - Epsilon Slayer ("Destroy target legendary creature.")
      #   1 card using `fx_gain_life` + `fx_etb_prefix`:
      #     - Zeta Cleric ("When Zeta Cleric enters, you gain 2 life.") -> completes at rank 3
      #   1 card using co-required pair `fx_bridge_prefix` + `fx_bridge_clause`:
      #     - Eta Ritual ("When Eta Ritual dies, scry 1.") -> needs BOTH bridge entries
      #   1 card already compiling in base (`Vanilla Bear`): NOT newly compiling.
      #   1 non-compiling card (`Blocked Giant`) that matches `fx_unused_completer` on line 1
      #     but fails on line 2 -> `fx_unused_completer` completes 0 cards, matches 1 pool ability.
      #   1 completely unused staged combinator `subj_comb_list_shared_mv` -> 0 cards, 0 abilities.
      assert res.newly_compiling_count == 7
      assert res.cumulative_at_last_completing == 7
      assert res.total_entries == 7
      assert res.completing_entries == 4
      assert res.bridge_entries == 1
      assert res.non_completing_entries == 2

      by_rank = Map.new(res.order, &{&1.rank, &1})

      # Rank 1 must be `fx_gain_life` (completes 3 cards immediately).
      # Citation must pick "Beta Healer": Alpha & Beta share "You gain 2 life."
      # (2 pool cards), and Beta Healer has no own ruling (cards_sharing: 10 >= 3)
      # whereas Alpha Healer has an own ruling (cards_sharing: 1).
      assert by_rank[1].id == "fx_gain_life"
      assert by_rank[1].kind == "clause"
      assert by_rank[1].cards_completed == 3
      assert by_rank[1].cumulative_cards == 3
      assert by_rank[1].cite_card == "Beta Healer"
      assert by_rank[1].cite_oracle_id == "oid-life-shared-ruling"
      assert by_rank[1].cite_line_cards == 2
      assert by_rank[1].cite_own_rulings == false

      # Rank 2 must be `subj_pre_legendary` (completes 2 cards immediately).
      assert by_rank[2].id == "subj_pre_legendary"
      assert by_rank[2].kind == "subject_part"
      assert by_rank[2].cards_completed == 2
      assert by_rank[2].cumulative_cards == 5
      assert by_rank[2].cite_card == "Delta Slayer"

      # Rank 3 must be `fx_etb_prefix` (now completes Zeta Cleric since `fx_gain_life` landed at rank 1!).
      assert by_rank[3].id == "fx_etb_prefix"
      assert by_rank[3].kind == "prefix"
      assert by_rank[3].cards_completed == 1
      assert by_rank[3].cumulative_cards == 6
      assert by_rank[3].cite_card == "Zeta Cleric"

      # Ranks 4 & 5: co-required bridge pair (`fx_bridge_clause` + `fx_bridge_prefix`) for Eta Ritual.
      # Rank 4 completes 0 cards (prerequisite); rank 5 completes Eta Ritual (cumulative = 7).
      assert MapSet.new([by_rank[4].id, by_rank[5].id]) ==
               MapSet.new(["fx_bridge_clause", "fx_bridge_prefix"])

      assert by_rank[4].cards_completed == 0
      assert by_rank[4].cumulative_cards == 6
      assert by_rank[4].cite_card == nil
      assert by_rank[5].cards_completed == 1
      assert by_rank[5].cumulative_cards == 7
      assert by_rank[5].cite_card == "Eta Ritual"
      assert res.last_completing_rank == 5

      # Ranks 6 & 7: non-completing entries ordered by pool_abilities desc.
      assert by_rank[6].id == "fx_unused_completer"
      assert by_rank[6].kind == "ability"
      assert by_rank[6].cards_completed == 0
      assert by_rank[6].cumulative_cards == 7
      assert by_rank[6].pool_abilities == 1
      assert by_rank[6].cite_card == nil

      assert by_rank[7].id == "subj_comb_list_shared_mv"
      assert by_rank[7].kind == "combinator"
      assert by_rank[7].cards_completed == 0
      assert by_rank[7].cumulative_cards == 7
      assert by_rank[7].pool_abilities == 0
      assert by_rank[7].cite_card == nil

      # Verify wave-cards.tsv records every newly compiling card with exact completion rank & needed entries
      card_by_name = Map.new(res.cards, &{&1.name, &1})
      assert map_size(card_by_name) == 7
      assert card_by_name["Alpha Healer"].rank == 1
      assert card_by_name["Alpha Healer"].own_rulings? == true
      assert card_by_name["Alpha Healer"].needed_entries == ["fx_gain_life"]
      assert card_by_name["Zeta Cleric"].rank == 3
      assert card_by_name["Zeta Cleric"].needed_entries == ["fx_etb_prefix", "fx_gain_life"]
      assert card_by_name["Eta Ritual"].rank == 5
      assert card_by_name["Eta Ritual"].needed_entries == ["fx_bridge_clause", "fx_bridge_prefix"]

      # Verify TSV output structure and determinism
      assert :ok == WaveOrder.write_tsvs(res, order_tsv, cards_tsv, root: tmp)
      order_lines = File.read!(order_tsv) |> String.split("\n", trim: true)
      cards_lines = File.read!(cards_tsv) |> String.split("\n", trim: true)

      assert length(order_lines) == 8
      assert length(cards_lines) == 8

      assert hd(order_lines) ==
               "rank\tid\tkind\tcards_completed\tcumulative_cards\tpool_abilities\tcite_card\tcite_oracle_id\tcite_line_cards\tcite_own_rulings"

      assert hd(cards_lines) == "rank\tname\toracle_id\town_rulings\tneeded_entries"
      assert WaveOrder.format_order_tsv(res) == File.read!(order_tsv)
      assert WaveOrder.format_cards_tsv(res) == File.read!(cards_tsv)
    end

    test "fails loudly when pool.json is missing or :pool_meta is invalid" do
      tmp = tmp_dir!("wave_order_pool_meta_err")
      base_dir = Path.join(tmp, "base_templates")
      proposed_path = Path.join(tmp, "proposed.yaml")

      write_fixture_base_library!(base_dir)
      write_fixture_proposed!(proposed_path)

      pool = fixture_pool()

      assert {:error, {:pool_json_read_error, _, :enoent}} =
               WaveOrder.build(proposed_path, pool,
                 templates_dir: base_dir,
                 root: tmp,
                 concurrency: 1
               )

      assert {:error, {:invalid_pool_meta, :not_a_map}} =
               WaveOrder.build(proposed_path, pool,
                 templates_dir: base_dir,
                 pool_meta: :not_a_map,
                 concurrency: 1
               )
    end

    test "attributes changed-IR newly compiling cards and fails loudly if a newly compiling card has empty needed entries" do
      tmp = tmp_dir!("wave_order_invariants")
      base_dir = Path.join(tmp, "base_templates")
      proposed_path = Path.join(tmp, "proposed.yaml")

      write_fixture_base_library!(base_dir)
      write_fixture_proposed!(proposed_path)

      {:ok, loaded} = Loader.load_with_additions(base_dir, proposed_path)

      single_card_pool = %CardPool{
        name: :vintage,
        source_files: %{},
        cards: [
          fixture_card("oid-life-1", "Solo Healer", "Sorcery", "{W}", "You gain 2 life.")
        ],
        stats: %{
          vintage_legal_or_restricted: 1,
          excluded_un_cards: 0,
          missing_from_default_cards: 0,
          total: 1
        }
      }

      # If proposed_ids omits the entry that made the card compile, compute/6 fails loudly
      assert {:error,
              {:newly_compiling_card_without_proposed_ids, [{"Solo Healer", "oid-life-1"}]}} =
               WaveOrder.compute(
                 loaded.base,
                 loaded.merged,
                 loaded.proposed_entries,
                 MapSet.new(),
                 single_card_pool,
                 pool_meta: %{},
                 concurrency: 1
               )

      # Changed-IR shadowing case: base matches a */* creature with a non-CDA static
      # (blocked by dynamic_pt_without_cda), while proposed entry overrides it with a
      # Layer 7a CDA so the card newly compiles -> attributed to the proposed entry.
      base_dir_cda = Path.join(tmp, "base_cda")
      prop_cda = Path.join(tmp, "prop_cda.yaml")
      write_fixture_base_library!(base_dir_cda)

      File.write!(Path.join(base_dir_cda, "abilities.yaml"), """
      abilities:
        - id: "base_non_cda"
          kind: "static"
          pattern: "{SELF}'s power and toughness are each equal to the number of lands you control."
          ir:
            kind: "static"
            filter: "self"
            modifications:
              - ["layer6", ["grant_keyword", "flying"]]
      """)

      File.write!(prop_cda, """
      abilities:
        - id: "prop_real_cda"
          kind: "static"
          pattern: "{SELF}'s power and toughness are each equal to the number of lands you control."
          ir:
            kind: "static"
            filter: "self"
            modifications:
              - ["layer7a", ["set_pt_cda", ["count", ["objects_in", "battlefield", ["and", ["permanent", ["type", "land"], ["controller", "you"]]]]]]]
      """)

      {:ok, loaded_cda} = Loader.load_with_additions(base_dir_cda, prop_cda)

      # Put proposed entry first so Matcher selects it over base_non_cda
      reordered_merged = %{
        loaded_cda.merged
        | abilities: Enum.reverse(loaded_cda.merged.abilities)
      }

      star_card = %{
        "oracle_id" => "oid-star",
        "name" => "Star Elemental",
        "layout" => "normal",
        "type_line" => "Creature — Elemental",
        "mana_cost" => "{3}{G}",
        "power" => "*",
        "toughness" => "*",
        "loyalty" => nil,
        "oracle_text" =>
          "Star Elemental's power and toughness are each equal to the number of lands you control."
      }

      cda_pool = %CardPool{
        name: :vintage,
        source_files: %{},
        cards: [star_card],
        stats: %{
          vintage_legal_or_restricted: 1,
          excluded_un_cards: 0,
          missing_from_default_cards: 0,
          total: 1
        }
      }

      assert {:ok, cda_res} =
               WaveOrder.compute(
                 loaded_cda.base,
                 reordered_merged,
                 loaded_cda.proposed_entries,
                 loaded_cda.proposed_ids,
                 cda_pool,
                 pool_meta: %{},
                 concurrency: 1
               )

      assert cda_res.newly_compiling_count == 1
      assert cda_res.cumulative_at_last_completing == 1
      assert [%{name: "Star Elemental", needed_entries: ["prop_real_cda"]}] = cda_res.cards
    end

    test "refuses writing TSV outputs into templates/, oracle/, or lib/ and validates CLI options" do
      tmp = tmp_dir!("wave_order_guards")

      for forbidden <- ["templates/out.tsv", "oracle/out.tsv", "lib/out.tsv"] do
        path = Path.join(tmp, forbidden)
        assert {:error, {:forbidden_out_path, _, _}} = WaveOrder.validate_out_path(path, tmp)
      end

      allowed = Path.join(tmp, "data/pass/wave-order.tsv")
      assert :ok == WaveOrder.validate_out_path(allowed, tmp)

      dummy_res = %{order: [], cards: []}

      assert {:error, {:forbidden_out_path, _, _}} =
               WaveOrder.write_tsvs(
                 dummy_res,
                 Path.join(tmp, "oracle/wave-order.tsv"),
                 Path.join(tmp, "ok-cards.tsv"),
                 root: tmp
               )

      assert {:error, {:forbidden_out_path, _, _}} =
               WaveOrder.write_tsvs(
                 dummy_res,
                 Path.join(tmp, "ok-order.tsv"),
                 Path.join(tmp, "templates/wave-cards.tsv"),
                 root: tmp
               )

      assert_raise Mix.Error, ~r/Usage: mix preme\.wave_order/, fn ->
        WaveOrderTask.run([])
      end

      assert_raise Mix.Error, ~r/Invalid options/, fn ->
        WaveOrderTask.run(["proposed.yaml", "--bogus"])
      end

      assert_raise Mix.Error, ~r/Unknown --pool/, fn ->
        WaveOrderTask.run(["proposed.yaml", "--pool", "legacy"])
      end

      assert_raise Mix.Error, ~r/Refusing forbidden output path/, fn ->
        WaveOrderTask.run(["proposed.yaml", "--order-out", "oracle/bad.tsv"])
      end

      assert_raise Mix.Error, ~r/Refusing forbidden output path/, fn ->
        WaveOrderTask.run(["proposed.yaml", "--cards-out", "templates/bad.tsv"])
      end
    end
  end

  # --- Fixture Builders ---

  defp tmp_dir!(label) do
    dir =
      Path.join([
        System.tmp_dir!(),
        "preme_batch_m_#{label}_#{System.unique_integer([:positive])}"
      ])

    File.rm_rf!(dir)
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  defp write_fixture_base_library!(dir) do
    File.mkdir_p!(dir)

    File.write!(Path.join(dir, "manifest.yaml"), """
    schema_version: 2
    library_version: "0.0.1-fixture"
    description: "Fixture template library for WaveOrder tests"
    """)

    File.write!(Path.join(dir, "keywords.yaml"), """
    keywords:
      - text: "Flying"
        atom: "flying"
        cr: "702.9"
    """)

    File.write!(Path.join(dir, "subject_parts.yaml"), """
    headers:
      - id: "subj_hdr_target"
        pattern: "target"
        mode: "target"
        number: "singular"
        count: 1
        other: false
        each_of: false
    pre_modifiers: []
    heads:
      - id: "subj_head_creature"
        singular: "creature"
        plural: "creatures"
        ir: [["type", "creature"]]
        kind: "card_type"
        card_type: "creature"
        damageable: true
        allow_before_card: true
        allow_before_spell: true
    controllers: []
    qualifiers: []
    zones: []
    combinators: []
    """)

    File.write!(Path.join(dir, "subjects.yaml"), """
    subjects:
      - id: "you"
        domain: "player"
        verb_form: "plural"
        pattern: "you"
        ir: "controller"
    """)

    File.write!(Path.join(dir, "prefixes.yaml"), """
    prefixes: []
    """)

    File.write!(Path.join(dir, "clauses.yaml"), """
    clauses:
      - id: "fx_destroy"
        pattern: "Destroy {target:object_subject}."
        ir: ["destroy", "$target"]
    """)

    File.write!(Path.join(dir, "abilities.yaml"), """
    abilities: []
    """)
  end

  defp write_fixture_proposed!(path) do
    File.write!(path, """
    subject_parts:
      pre_modifiers:
        - id: "subj_pre_legendary"
          pattern: "legendary"
          ir: ["supertype", "legendary"]
          scope_class: "universal"
          allowed_zones: ["battlefield"]
      combinators:
        - id: "subj_comb_list_shared_mv"
          pattern: "<head_list> with mana value <limit>"
          description: "Unused fixture combinator"
    prefixes:
      - id: "fx_etb_prefix"
        kind: "triggered"
        pattern: "When {SELF} enters, "
        envelope:
          kind: "triggered"
          event: "enters_battlefield"
          filter: "self"
      - id: "fx_bridge_prefix"
        kind: "triggered"
        pattern: "When {SELF} dies, "
        envelope:
          kind: "triggered"
          event: "dies"
          filter: "self"
    clauses:
      - id: "fx_gain_life"
        pattern: "You gain {n:pos_number} life."
        ir: ["change_life", "gain", "controller", "$n"]
      - id: "fx_bridge_clause"
        pattern: "Scry {n:pos_number}."
        ir: ["scry", "controller", "$n"]
    abilities:
      - id: "fx_unused_completer"
        kind: "replacement"
        pattern: "{SELF} enters tapped."
        ir:
          kind: "replacement"
          event: "enters_battlefield"
          applies_to: "self"
          replace_with: "enters_tapped"
    """)
  end

  defp fixture_pool do
    cards = [
      # Already compiles under base_lib
      fixture_card("oid-vanilla", "Vanilla Bear", "Creature — Bear", "{1}{G}", "Flying"),
      # 3 single-entry cards needing `fx_gain_life`
      fixture_card("oid-life-own-ruling", "Alpha Healer", "Sorcery", "{W}", "You gain 2 life."),
      fixture_card("oid-life-shared-ruling", "Beta Healer", "Sorcery", "{W}", "You gain 2 life."),
      fixture_card("oid-life-rare-line", "Gamma Healer", "Sorcery", "{2}{W}", "You gain 5 life."),
      # 2 single-entry cards needing `subj_pre_legendary`
      fixture_card(
        "oid-leg-1",
        "Delta Slayer",
        "Sorcery",
        "{1}{B}",
        "Destroy target legendary creature."
      ),
      fixture_card(
        "oid-leg-2",
        "Epsilon Slayer",
        "Instant",
        "{2}{B}",
        "Destroy target legendary creature."
      ),
      # 2-entry card needing `fx_etb_prefix` + `fx_gain_life`
      fixture_card(
        "oid-etb-life",
        "Zeta Cleric",
        "Creature — Cleric",
        "{1}{W}",
        "When Zeta Cleric enters, you gain 2 life."
      ),
      # Co-required pair needing `fx_bridge_prefix` + `fx_bridge_clause`
      fixture_card(
        "oid-bridge",
        "Eta Ritual",
        "Creature — Spirit",
        "{U}",
        "When Eta Ritual dies, scry 1."
      ),
      # Non-compiling card (matches `fx_unused_completer` on line 1, unmatched on line 2)
      fixture_card(
        "oid-blocked",
        "Blocked Giant",
        "Creature — Giant",
        "{3}{R}",
        "Blocked Giant enters tapped.\nFlip a coin and do something unsupported."
      )
    ]

    %CardPool{
      name: :vintage,
      cards: cards,
      source_files: %{},
      stats: %{
        vintage_legal_or_restricted: length(cards),
        excluded_un_cards: 0,
        missing_from_default_cards: 0,
        total: length(cards)
      }
    }
  end

  defp fixture_card(oid, name, type_line, mana_cost, oracle_text) do
    %{
      "oracle_id" => oid,
      "name" => name,
      "layout" => "normal",
      "type_line" => type_line,
      "mana_cost" => mana_cost,
      "power" => if(String.contains?(type_line, "Creature"), do: "2", else: nil),
      "toughness" => if(String.contains?(type_line, "Creature"), do: "2", else: nil),
      "loyalty" => nil,
      "oracle_text" => oracle_text
    }
  end
end
