defmodule Preme.BatchKToolingTest do
  use ExUnit.Case, async: true

  alias Preme.CardPool
  alias Preme.Effects.LibraryActions
  alias Preme.Effects.VM
  alias Preme.Layers
  alias Preme.Oracle.Pending
  alias Preme.Replacements
  alias Preme.Stack
  alias Preme.Templates
  alias Preme.Templates.Checker
  alias Preme.Templates.Loader
  alias Preme.Templates.Matcher
  alias Preme.Templates.MeaningDump
  alias Preme.Templates.RuntimeSemantics
  alias Preme.Templates.ScenarioGate

  # Fixed initial upper bound of Foundations-unused templates in
  # templates/{abilities,clauses,prefixes}.yaml. Held strictly to shrinking:
  # removing an entry passes; adding a new entry fails.
  @initial_exceptions MapSet.new([
                        "double_each_kind_of_counter",
                        "trigger_enchanted_becomes_untapped"
                      ])

  defp tmp_dir!(prefix) do
    dir = Path.join(System.tmp_dir!(), "#{prefix}_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  defp build_fixture_library!(dir) do
    File.write!(Path.join(dir, "manifest.yaml"), """
    schema_version: 1
    library_version: "0.0.1-test"
    """)

    File.write!(Path.join(dir, "keywords.yaml"), """
    keywords:
      - text: "flying"
        atom: "flying"
        cr: "702.9"
    """)

    File.write!(Path.join(dir, "subjects.yaml"), """
    subjects:
      - id: "subj_you"
        domain: "player"
        pattern: "you"
        ir: "controller"
      - id: "subj_target_creature"
        domain: "object"
        pattern: "target creature"
        ir: ["target_spec", ["and", ["permanent", ["type", "creature"]]]]
      - id: "subj_unused_non_fdn"
        domain: "object"
        pattern: "target tapped creature"
        ir: ["target_spec", ["and", ["permanent", ["type", "creature"], "tapped"]]]
    """)

    File.write!(Path.join(dir, "prefixes.yaml"), """
    prefixes:
      - id: "pfx_self_enters"
        kind: "triggered"
        pattern: "When {SELF} enters, "
        envelope:
          kind: "triggered"
          event: "enters_battlefield"
          filter: "self"
      - id: "pfx_self_dies"
        kind: "triggered"
        pattern: "When {SELF} dies, "
        envelope:
          kind: "triggered"
          event: "dies"
          filter: "self"
    """)

    File.write!(Path.join(dir, "clauses.yaml"), """
    clauses:
      - id: "cl_draw_one"
        pattern: "Draw a card."
        ir: ["draw_cards", "controller", 1]
      - id: "cl_gain_life"
        pattern: "{who:player_subject} gain {amount:pos_number} life."
        ir: ["change_life", "gain", "$who", "$amount"]
      - id: "cl_exile_target"
        pattern: "Exile {target:object_subject}."
        ir: ["move_zone", "$target", "exile", {}]
      - id: "cl_create_emblem"
        pattern: "You get an emblem with \\"{ability:quoted_ability}\\""
        ir: ["create_emblem", "controller", "$ability"]
    """)

    File.write!(Path.join(dir, "abilities.yaml"), """
    abilities:
      - id: "ab_enters_tapped"
        kind: "replacement"
        pattern: "{SELF} enters tapped."
        ir:
          kind: "replacement"
          event: "enters_battlefield"
          applies_to: "self"
          replace_with: ["tapped"]
      - id: "ab_cant_block"
        kind: "static"
        pattern: "{SELF} can't block."
        ir:
          kind: "static"
          filter: "self"
          modifications:
            - ["rule", "cant_block"]
      - id: "ab_creatures_cant_block"
        kind: "static"
        pattern: "Creatures you control can't block."
        ir:
          kind: "static"
          filter: ["and", ["permanent", ["type", "creature"], ["controller", "you"]]]
          modifications:
            - ["rule", "cant_block"]
    """)

    Templates.load!(dir)
  end

  defp fixture_fdn do
    # Foundations uses: pfx_self_enters, cl_draw_one (under may:), ab_enters_tapped, keyword:flying.
    # Non-Foundations entries in abilities/clauses/prefixes:
    #   pfx_self_dies, cl_gain_life, cl_exile_target, ab_cant_block.
    # subj_unused_non_fdn is in subjects.yaml and excluded from the required check.
    %{
      "cards" => [
        %{
          "name" => "Fixture FDN Seer",
          "type_line" => "Creature — Bird",
          "lines" => ["Flying", "When Fixture FDN Seer enters, you may draw a card."]
        },
        %{
          "name" => "Fixture FDN Land",
          "type_line" => "Land",
          "lines" => ["Fixture FDN Land enters tapped."]
        }
      ],
      "tokens" => []
    }
  end

  describe "Matcher template-ID normalization and built-in tag table" do
    test "normalize_template_id/1 strips repeated wrapper prefixes and :if suffixes" do
      assert Matcher.normalize_template_id("may:draw_card_singular") == "draw_card_singular"
      assert Matcher.normalize_template_id("modal:trigger_self_enters") == "trigger_self_enters"
      assert Matcher.normalize_template_id("if_kicked:may:deal_damage:if") == "deal_damage"
      assert Matcher.normalize_template_id("keyword:flying") == "keyword:flying"
    end

    test "builtin_template_tags/0 includes modal, optional-cost, post-move, keyword, and restriction tags" do
      tags = Matcher.builtin_template_tags()

      for expected <- [
            "keyword:ward",
            "keyword:hexproof_from",
            "keyword:protection_from_everything",
            "modal_spell",
            "modal_spell_repeat",
            "may_pay_mana",
            "may_discard",
            "may_sacrifice",
            "if_moved",
            "sorcery_only",
            "once_per_turn",
            "max_per_turn",
            "once",
            "triggers_once_per_turn",
            "activation_condition"
          ] do
        assert Map.has_key?(tags, expected)
      end
    end
  end

  describe "ScenarioGate on fixture template libraries and fixture oracle files (Item 3)" do
    test "passes when every non-Foundations ability/clause/prefix/subject/keyword is covered by a scenario or excepted" do
      lib_dir = tmp_dir!("preme_sg_lib_pass")
      scen_dir = tmp_dir!("preme_sg_scen_pass")
      lib = build_fixture_library!(lib_dir)

      File.write!(Path.join(scen_dir, "death-and-life.yaml"), """
      family: death-and-life
      templates:
        pfx_self_dies:
          pattern: "When {SELF} dies, "
        cl_gain_life:
          pattern: "{who:player_subject} gain {amount:pos_number} life."
        subj_unused_non_fdn:
          pattern: "target tapped creature"
        subj_target_creature:
          pattern: "target creature"
        subj_you:
          pattern: "you"
      scenarios:
        - id: s1
          template: pfx_self_dies
        - id: s2
          template: cl_gain_life
        - id: s3
          template: subj_unused_non_fdn
        - id: s4
          template: subj_target_creature
        - id: s5
          template: subj_you
      """)

      assert :ok =
               ScenarioGate.check(
                 lib,
                 fixture_fdn(),
                 scen_dir,
                 [
                   "ab_cant_block",
                   "ab_creatures_cant_block",
                   "cl_create_emblem",
                   "cl_exile_target"
                 ] ++ Matcher.parameterized_keyword_ids()
               )
    end

    test "rejects invalid templates: header entries (non-string keys, non-map specs, unknown keys, missing/empty pattern)" do
      lib_dir = tmp_dir!("preme_sg_lib_hdr")
      scen_dir = tmp_dir!("preme_sg_scen_hdr")
      lib = build_fixture_library!(lib_dir)

      File.write!(Path.join(scen_dir, "bad-key.yaml"), """
      family: bad-key
      templates:
        123:
          pattern: "Draw a card."
      scenarios:
        - id: s1
          template: pfx_self_dies
      """)

      File.write!(Path.join(scen_dir, "bad-spec.yaml"), """
      family: bad-spec
      templates:
        pfx_self_dies: null
      scenarios:
        - id: s1
          template: pfx_self_dies
      """)

      File.write!(Path.join(scen_dir, "bad-pattern.yaml"), """
      family: bad-pattern
      templates:
        pfx_self_dies:
          pattern: ""
      scenarios:
        - id: s1
          template: pfx_self_dies
      """)

      File.write!(Path.join(scen_dir, "extra-key.yaml"), """
      family: extra-key
      templates:
        pfx_self_dies:
          pattern: "When {SELF} dies, "
          bogus: true
      scenarios:
        - id: s1
          template: pfx_self_dies
      """)

      assert {:error, errs} =
               ScenarioGate.check(lib, fixture_fdn(), scen_dir, [
                 "ab_cant_block",
                 "ab_creatures_cant_block",
                 "cl_create_emblem",
                 "cl_exile_target",
                 "cl_gain_life",
                 "pfx_self_dies"
               ])

      assert {:invalid_template_scenario_file,
              {"bad-key.yaml", {:invalid_template_header_key, 123}}} in errs

      assert {:invalid_template_scenario_file,
              {"bad-spec.yaml", {:invalid_template_header_entry, "pfx_self_dies", nil}}} in errs

      assert {:invalid_template_scenario_file,
              {"bad-pattern.yaml", {:invalid_template_header_pattern, "pfx_self_dies", ""}}} in errs

      assert {:invalid_template_scenario_file,
              {"extra-key.yaml", {:unknown_template_header_keys, "pfx_self_dies", ["bogus"]}}} in errs
    end
  end

  describe "Global template ID namespace and strict ID format (Finding 5)" do
    test "Loader rejects invalid ID formats (colons, uppercase, hyphens), cross-section duplicates, and collisions with built-in matcher tags" do
      for bad_id <- ["may:cl_bad", "cl_bad:if", "BadUpper", "bad-hyphen", ""] do
        dir = tmp_dir!("preme_id_fmt")
        build_fixture_library!(dir)

        clauses_path = Path.join(dir, "clauses.yaml")

        File.write!(clauses_path, """
        clauses:
          - id: #{JSON.encode!(bad_id)}
            pattern: "Draw a card."
            ir: ["draw_cards", "controller", 1]
        """)

        assert {:error, {:invalid_template_id, :clauses, ^bad_id}} = Loader.load(dir)
      end

      # Cross-section collision: ability reusing a subject ID
      dir_dup = tmp_dir!("preme_id_dup")
      build_fixture_library!(dir_dup)

      File.write!(Path.join(dir_dup, "abilities.yaml"), """
      abilities:
        - id: "subj_you"
          kind: "static"
          pattern: "{SELF} can't block."
          ir:
            kind: "static"
            filter: "self"
            modifications:
              - ["rule", "cant_block"]
      """)

      assert {:error, {:duplicate_global_id, "subj_you", :subjects, :abilities}} =
               Loader.load(dir_dup)

      # Built-in matcher tag collision: clause using "modal_spell" or "sorcery_only"
      dir_builtin = tmp_dir!("preme_id_builtin")
      build_fixture_library!(dir_builtin)

      File.write!(Path.join(dir_builtin, "clauses.yaml"), """
      clauses:
        - id: "modal_spell"
          pattern: "Draw a card."
          ir: ["draw_cards", "controller", 1]
      """)

      assert {:error, {:reserved_builtin_id, :clauses, "modal_spell"}} = Loader.load(dir_builtin)

      # load_with_additions also rejects proposed cross-section collisions and built-in collisions
      dir_base = tmp_dir!("preme_id_prop_base")
      build_fixture_library!(dir_base)
      prop_path = Path.join(dir_base, "proposed.yaml")

      File.write!(prop_path, """
      clauses:
        - id: "subj_you"
          pattern: "Scry 1."
          ir: ["scry", "controller", 1]
        - id: "sorcery_only"
          pattern: "Scry 2."
          ir: ["scry", "controller", 2]
        - id: "may:bad_prop"
          pattern: "Scry 3."
          ir: ["scry", "controller", 3]
      """)

      assert {:error, {:proposed_entry_errors, prop_errs}} =
               Loader.load_with_additions(dir_base, prop_path)

      assert {:clauses, "subj_you", {:duplicate_id, :clauses, "subj_you"}} in prop_errs
      assert {:clauses, "sorcery_only", {:duplicate_id, :clauses, "sorcery_only"}} in prop_errs

      assert {:clauses, "may:bad_prop", {:invalid_template_id, :clauses, "may:bad_prop"}} in prop_errs

      # Checker.check_all/2 also catches synthetic in-memory Library collisions & bad IDs
      lib_ok = build_fixture_library!(tmp_dir!("preme_chk_id"))
      bad_ab = %{hd(lib_ok.abilities) | id: "subj_you"}
      bad_lib = %{lib_ok | abilities: [bad_ab | tl(lib_ok.abilities)]}
      assert {:error, chk_errs} = Checker.check_all(bad_lib, %{"cards" => [], "tokens" => []})
      assert {:duplicate_global_id, {"subj_you", :subjects, :abilities}} in chk_errs
    end

    test "fails on missing scenarios, header-only template without scenario, unknown templates, stale exceptions, and malformed files" do
      lib_dir = tmp_dir!("preme_sg_lib_fail")
      scen_dir = tmp_dir!("preme_sg_scen_fail")
      lib = build_fixture_library!(lib_dir)

      File.write!(Path.join(scen_dir, "broken.yaml"), """
      family: broken
      templates:
        pfx_self_dies:
          pattern: "When {SELF} dies, "
        header_only_no_scenario:
          pattern: "Unknown header."
        cl_gain_life:
          pattern: "Header-only without a scenario does not count."
      scenarios:
        - id: s1
          template: pfx_self_dies
        - id: s2
          template: nonexistent_template_id
      """)

      File.write!(Path.join(scen_dir, "malformed.yaml"), """
      family: malformed
      templates: "not-a-map"
      scenarios: []
      """)

      assert {:error, errs} =
               ScenarioGate.check(lib, fixture_fdn(), scen_dir, [
                 "cl_draw_one",
                 "pfx_self_dies",
                 "deleted_template"
               ])

      assert {:invalid_template_scenario_file,
              {"malformed.yaml", :missing_or_invalid_templates_map}} in errs

      assert {:missing_template_scenario, "ab_cant_block"} in errs
      assert {:missing_template_scenario, "cl_create_emblem"} in errs
      assert {:missing_template_scenario, "cl_exile_target"} in errs
      assert {:missing_template_scenario, "cl_gain_life"} in errs

      assert {:unknown_scenario_template, {"broken.yaml", "s2", "nonexistent_template_id"}} in errs

      assert {:unknown_scenario_template,
              {"broken.yaml", :templates_header, "header_only_no_scenario"}} in errs

      assert {:stale_template_exception, {"cl_draw_one", :used_by_foundations}} in errs
      assert {:stale_template_exception, {"pfx_self_dies", :covered_by_scenario}} in errs
      assert {:stale_template_exception, {"deleted_template", :not_in_library}} in errs
    end

    test "rejects mismatched family filename, empty templates/scenarios, missing scenario template, and unlisted scenario template (Finding #3)" do
      lib_dir = tmp_dir!("preme_sg_lib_f3")
      scen_dir = tmp_dir!("preme_sg_scen_f3")
      lib = build_fixture_library!(lib_dir)

      File.write!(Path.join(scen_dir, "wrong-file.yaml"), """
      family: expected-other
      templates:
        pfx_self_dies:
          pattern: "When {SELF} dies, "
      scenarios:
        - id: s1
          template: pfx_self_dies
      """)

      File.write!(Path.join(scen_dir, "empty-templates.yaml"), """
      family: empty-templates
      templates: {}
      scenarios:
        - id: s1
          template: pfx_self_dies
      """)

      File.write!(Path.join(scen_dir, "empty-scenarios.yaml"), """
      family: empty-scenarios
      templates:
        pfx_self_dies:
          pattern: "When {SELF} dies, "
      scenarios: []
      """)

      File.write!(Path.join(scen_dir, "unlisted-and-missing.yaml"), """
      family: unlisted-and-missing
      templates:
        pfx_self_dies:
          pattern: "When {SELF} dies, "
      scenarios:
        - id: s_ok
          template: pfx_self_dies
        - id: s_unlisted
          template: cl_gain_life
        - id: s_missing
          intent: missing template key
      """)

      assert {:error, errs} =
               ScenarioGate.check(lib, fixture_fdn(), scen_dir, [
                 "ab_cant_block",
                 "ab_creatures_cant_block",
                 "cl_create_emblem",
                 "cl_exile_target"
               ])

      assert {:invalid_template_scenario_file,
              {"wrong-file.yaml", {:family_filename_mismatch, "expected-other", "wrong-file"}}} in errs

      assert {:invalid_template_scenario_file, {"empty-templates.yaml", :empty_templates_map}} in errs

      assert {:invalid_template_scenario_file, {"empty-scenarios.yaml", :empty_scenarios_list}} in errs

      assert {:invalid_template_scenario_file,
              {"unlisted-and-missing.yaml",
               {:unlisted_scenario_template, "s_unlisted", "cl_gain_life"}}} in errs

      assert {:invalid_template_scenario_file,
              {"unlisted-and-missing.yaml", {:missing_scenario_template, "s_missing", nil}}} in errs

      # Unlisted template must NOT count as covered
      assert {:missing_template_scenario, "cl_gain_life"} in errs
    end
  end

  describe "Live D5 main-line template gate & shrinking exceptions ratchet (Item 3)" do
    test "real templates/ passes ScenarioGate and baselines/template_scenario_exceptions.txt only shrinks" do
      lib = Templates.load!()

      fdn =
        Path.join([File.cwd!(), "data", "derived", "fdn.json"]) |> File.read!() |> JSON.decode!()

      {:ok, exc_list} = ScenarioGate.read_exceptions()

      # Sorted and unique
      assert exc_list == Enum.sort(Enum.uniq(exc_list))

      # Strictly shrinking ratchet: never adds any ID outside @initial_exceptions
      current_set = MapSet.new(exc_list)
      added = MapSet.difference(current_set, @initial_exceptions) |> MapSet.to_list()
      assert added == [], "Unexpected new template exception(s) added: #{inspect(added)}"
      assert MapSet.size(current_set) <= MapSet.size(@initial_exceptions)

      # Live gate passes (also catches any stale exception once covered or FDN-used)
      {:ok, pending} = Pending.read()

      assert :ok =
               ScenarioGate.check(lib, fdn, ScenarioGate.default_scenarios_dir(), exc_list,
                 pending: pending
               )
    end
  end

  describe "MeaningDump deterministic output, warnings, and safety (Item 4)" do
    test "both Markdown layouts sort nested IR map keys" do
      ir = %{event: :dies, condition: %{tapped?: false, reveal?: true}}
      expected = "%{condition: %{reveal?: true, tapped?: false}, event: :dies}"
      assert MeaningDump.Markdown.pretty_term(ir) == expected
      assert MeaningDump.Markdown.compact_term(ir) == expected
    end

    test "writes deterministic index and per-template files across own, subject, and nested IDs, non-compiling cards, unknown names, and CR 607.2a warnings" do
      lib_dir = tmp_dir!("preme_md_lib")
      out_a = tmp_dir!("preme_md_out_a")
      out_b = tmp_dir!("preme_md_out_b")
      lib = build_fixture_library!(lib_dir)

      pool = %CardPool{
        name: :vintage,
        source_files: [],
        cards: [
          %{
            "oracle_id" => "md-1",
            "name" => "Alpha Exile Watcher",
            "layout" => "normal",
            "mana_cost" => "{2}{W}",
            "type_line" => "Creature — Human",
            "power" => "2",
            "toughness" => "2",
            "oracle_text" =>
              "When Alpha Exile Watcher enters, exile target creature.\nWhen Alpha Exile Watcher dies, you may play cards exiled with Alpha Exile Watcher."
          },
          %{
            "oracle_id" => "md-2",
            "name" => "Beta Seer",
            "layout" => "normal",
            "mana_cost" => "{1}{U}",
            "type_line" => "Creature — Bird",
            "power" => "1",
            "toughness" => "2",
            "oracle_text" => "Flying\nWhen Beta Seer enters, draw a card."
          },
          %{
            "oracle_id" => "md-3",
            "name" => "Gamma Dual // Gamma Back",
            "layout" => "transform",
            "card_faces" => [
              %{
                "name" => "Gamma Dual",
                "mana_cost" => "{U}",
                "type_line" => "Creature — Bird",
                "power" => "1",
                "toughness" => "1",
                "oracle_text" => "Flying"
              },
              %{
                "name" => "Gamma Back",
                "mana_cost" => "",
                "type_line" => "Creature — Bird",
                "power" => "2",
                "toughness" => "2",
                "oracle_text" => "Flying\nUnmatched back ability.\nSecond unmatched\nmultiline."
              }
            ]
          },
          %{
            "oracle_id" => "md-4",
            "name" => "Delta Emblem Maker",
            "layout" => "normal",
            "mana_cost" => "{3}{W}",
            "type_line" => "Sorcery",
            "in_fdn" => false,
            "rulings" => [
              %{
                "id" => "abcd1234",
                "cards_sharing" => 1,
                "text" => "The emblem stays in the command zone."
              }
            ],
            "oracle_text" => "You get an emblem with \"Creatures you control can't block.\""
          },
          %{
            "oracle_id" => "md-5",
            "name" => "Epsilon Dual Land",
            "layout" => "normal",
            "mana_cost" => "",
            "type_line" => "Land — Plains Island",
            "in_fdn" => false,
            "rulings" => [
              %{
                "id" => "ef567890",
                "cards_sharing" => 10,
                "text" => "Has basic land types."
              }
            ],
            "oracle_text" => ""
          }
        ],
        stats: %{
          vintage_legal_or_restricted: 5,
          detected_un_cards: 0,
          excluded_un_cards: 0,
          missing_from_default_cards: 0,
          total: 5
        }
      }

      names = [
        "Beta Seer",
        "Alpha Exile Watcher",
        "Gamma Dual // Gamma Back",
        "Delta Emblem Maker",
        "Epsilon Dual Land",
        "Not A Card"
      ]

      dump1 = MeaningDump.build(names, pool, lib)
      dump2 = MeaningDump.build(Enum.reverse(names), pool, lib)

      # Seed a stale file in out_a/templates/ to verify cleanup on write
      File.mkdir_p!(Path.join(out_a, "templates"))
      File.write!(Path.join([out_a, "templates", "stale_leftover.md"]), "old")

      assert :ok = MeaningDump.write(dump1, out_a)
      assert :ok = MeaningDump.write(dump2, out_b)

      refute File.exists?(Path.join([out_a, "templates", "stale_leftover.md"]))

      # Byte-for-byte determinism across independent runs and input orderings
      files_a =
        out_a
        |> Path.join("**/*")
        |> Path.wildcard()
        |> Enum.filter(&File.regular?/1)
        |> Enum.map(&Path.relative_to(&1, out_a))
        |> Enum.sort()

      files_b =
        out_b
        |> Path.join("**/*")
        |> Path.wildcard()
        |> Enum.filter(&File.regular?/1)
        |> Enum.map(&Path.relative_to(&1, out_b))
        |> Enum.sort()

      assert files_a == files_b

      for rel <- files_a do
        assert File.read!(Path.join(out_a, rel)) == File.read!(Path.join(out_b, rel))
      end

      index_md = File.read!(Path.join(out_a, "index.md"))
      assert String.contains?(index_md, "CR 607.2a Linked-Exile Warnings (1)")
      assert String.contains?(index_md, "Alpha Exile Watcher")
      assert String.contains?(index_md, "Cards That Do Not Compile in Full (2)")
      assert String.contains?(index_md, "Compiling Cards with No Template Abilities (1)")
      assert String.contains?(index_md, "Epsilon Dual Land")
      assert String.contains?(index_md, "{T}: Add {W}.")
      assert String.contains?(index_md, "{T}: Add {U}.")
      assert String.contains?(index_md, "Unknown Card Names (1)")
      assert String.contains?(index_md, "`Not A Card`")
      assert String.contains?(index_md, "`subj_target_creature`")
      assert String.contains?(index_md, "`ab_creatures_cant_block`")
      assert String.contains?(index_md, "nested=1")

      # Nested template file contains Delta Emblem Maker with role nested, rulings, and effective semantics
      nested_md = File.read!(Path.join([out_a, "templates", "ab_creatures_cant_block.md"]))
      assert String.contains?(nested_md, "Delta Emblem Maker")
      assert String.contains?(nested_md, "**Role for this template:** nested")
      assert String.contains?(nested_md, "**Nested template IDs:** `ab_creatures_cant_block`")
      assert String.contains?(nested_md, "`abcd1234` (cards_sharing: 1, own ruling)")
      assert String.contains?(nested_md, "**Effective runtime semantics:**")

      # Subject file contains full Oracle text, normalized text, pretty IR,
      # effective semantics, and inline CR 607.2a warning
      subj_md = File.read!(Path.join([out_a, "templates", "subj_target_creature.md"]))
      assert String.contains?(subj_md, "**Pattern:**")
      assert String.contains?(subj_md, "target creature")
      assert String.contains?(subj_md, "Alpha Exile Watcher")
      assert String.contains?(subj_md, "CR 607.2a warning")
      assert String.contains?(subj_md, "**Compiled IR:**")
      assert String.contains?(subj_md, "**Effective runtime semantics:**")

      # Multi-face card displays per-face 1-based numbering
      flying_md = File.read!(Path.join([out_a, "templates", "keyword__flying.md"]))
      assert String.contains?(flying_md, "Face 0 (Gamma Dual)")
      assert String.contains?(flying_md, "Face 1 (Gamma Back)")

      # Safety guard refuses repo root ("."), templates/, oracle/, and lib/ (Finding #1)
      assert {:error, {:forbidden_out_dir, _, _}} =
               MeaningDump.validate_out_dir(".")

      assert {:error, {:forbidden_out_dir, _, _}} =
               MeaningDump.validate_out_dir(File.cwd!())

      assert {:error, {:forbidden_out_dir, _, _}} =
               MeaningDump.validate_out_dir(Path.join(File.cwd!(), "templates/sub"))

      assert {:error, {:forbidden_out_dir, _, _}} =
               MeaningDump.validate_out_dir(Path.join(File.cwd!(), "oracle"))

      assert {:error, {:forbidden_out_dir, _, _}} =
               MeaningDump.validate_out_dir(Path.join(File.cwd!(), "lib/preme"))
    end

    test "RuntimeSemantics and MeaningDump surface effective overrides, defaults, synthesized abilities, rulings, per-line IDs, and fenced multi-line text on real pool cards" do
      # Shared engine default functions agree with RuntimeSemantics
      assert Replacements.self_entering_replacement?(%{
               kind: :replacement,
               event: :enters_battlefield,
               applies_to: :self
             })

      assert %{reveal?: false, shuffle_after?: false} =
               Replacements.effective_owner_library_redirect_opts(%{})

      assert MapSet.member?(Layers.ability_keywords(%{kind: :activated, equip?: true}), :equip)

      assert MapSet.member?(
               Layers.ability_keywords(%{kind: :cost_reduction, affinity?: true}),
               :affinity
             )

      loyalty_ab = %{
        kind: :activated,
        cost: [{:loyalty, 1}],
        targets: [],
        effect: {:draw_cards, :controller, 1}
      }

      assert Stack.effective_activation_timing(loyalty_ab) == :sorcery
      assert Stack.loyalty_ability_limit(loyalty_ab) == :once_per_turn_per_permanent

      sorcery_mana_ab = %{
        kind: :activated,
        cost: [:tap],
        targets: [],
        timing: :sorcery,
        effect: {:add_mana, %{R: 1}, 1}
      }

      assert Stack.effective_activation_timing(sorcery_mana_ab) == :sorcery
      assert Stack.loyalty_ability_limit(sorcery_mana_ab) == nil

      untimed_mana_ab = Map.delete(sorcery_mana_ab, :timing)
      assert Stack.effective_activation_timing(untimed_mana_ab) == :mana_window

      assert %{allows_zero?: true, up_to?: false} =
               LibraryActions.effective_search_library_opts({:type, :land}, %{up_to?: false})

      assert %{allows_zero?: false, up_to?: false} =
               LibraryActions.effective_search_library_opts(:any, %{up_to?: false})

      assert %{up_to?: true, allows_zero?: true} =
               LibraryActions.effective_look_top_and_pick_opts({:type, :creature}, %{})

      assert %{chosen_dest: :hand, other_dest: :graveyard} =
               LibraryActions.effective_pile_split_opts(%{})

      assert %{controller: :controller, tapped?: false} =
               VM.effective_move_zone_opts(:battlefield, %{})

      assert %{zone_owner: :owner, position: :top} = VM.effective_move_zone_opts(:library, %{})
      assert %{tapped?: false} = VM.effective_create_token_opts()
      assert %{once?: true, expires: :never} = VM.effective_delayed_trigger_opts(%{})
      assert %{min: 0, max: 1, prompt_reason: :return} = VM.effective_choose_and_move_opts(%{})

      assert %{duration: :until_end_of_turn, allow_lands?: false} =
               VM.effective_grant_play_permission_opts(%{})

      assert %{without_paying?: true, any_number?: true} = VM.effective_cast_from_exile_opts(%{})
      assert %{count: 1, new_targets?: false} = VM.effective_copy_spell_opts(%{})
      assert %{persist_until_eot?: false} = VM.effective_add_mana_opts(%{})

      assert %{bind_players?: :auto_for_non_controller_or_multi_player} =
               VM.effective_may_pay_opts(%{})

      # Real pool cards end-to-end through MeaningDump with real pool.json metadata
      lib = Templates.load!()
      {:ok, pool} = CardPool.load(:vintage)
      {:ok, fdn_ids} = CardPool.foundations_oracle_ids()
      {:ok, pool_meta} = MeaningDump.load_pool_metadata()

      targets = [
        "Reassembling Skeleton",
        "Squee, Goblin Nabob",
        "Terramorphic Expanse",
        "Grinning Ignus",
        "Tundra",
        "Abrade"
      ]

      dump = MeaningDump.build(targets, pool, lib, foundations_ids: fdn_ids, pool_meta: pool_meta)
      index_md = MeaningDump.render_index(dump)

      # Tundra appears in index.md with CR 305.6 intrinsic land abilities and embedded rulings
      assert String.contains?(index_md, "### Tundra")
      assert String.contains?(index_md, "{T}: Add {W}.")
      assert String.contains?(index_md, "{T}: Add {U}.")
      assert String.contains?(index_md, "`f8000a72`")

      by_tid = Map.new(dump.templates, &{&1.id, &1})

      # Reassembling Skeleton: source_zones override + move_zone_battlefield controller default + in_fdn: true
      skel_group =
        Enum.find(dump.templates, fn g ->
          Enum.any?(g.abilities, &(&1.card_name == "Reassembling Skeleton"))
        end)

      skel_md = MeaningDump.render_template_file(skel_group, dump)
      assert String.contains?(skel_md, "**overrides** IR `source_zones: [:battlefield]`")
      assert String.contains?(skel_md, "`[:graveyard]`")
      assert String.contains?(skel_md, "controller: :controller")
      assert String.contains?(skel_md, "yes (`in_fdn: true`; untiered)")

      # Squee, Goblin Nabob: triggered graveyard override + embedded own ruling 2e23a33b
      squee_group =
        Enum.find(dump.templates, fn g ->
          Enum.any?(g.abilities, &(&1.card_name == "Squee, Goblin Nabob"))
        end)

      squee_md = MeaningDump.render_template_file(squee_group, dump)
      assert String.contains?(squee_md, "**overrides** IR `source_zones: [:battlefield]`")
      assert String.contains?(squee_md, "`2e23a33b` (cards_sharing: 1, own ruling)")

      # Terramorphic Expanse: CR 701.23b effective_min: 0 override on search_library
      terra_group =
        Enum.find(dump.templates, fn g ->
          Enum.any?(g.abilities, &(&1.card_name == "Terramorphic Expanse"))
        end)

      terra_md = MeaningDump.render_template_file(terra_group, dump)

      assert String.contains?(
               terra_md,
               "effective_min: 0 (CR 701.23b filtered search, overrides IR up_to?: false)"
             )

      # Grinning Ignus: mana_ability?: true + effective_timing: :sorcery + rulings
      ignus_group =
        Enum.find(dump.templates, fn g ->
          Enum.any?(g.abilities, &(&1.card_name == "Grinning Ignus"))
        end)

      ignus_md = MeaningDump.render_template_file(ignus_group, dump)
      assert String.contains?(ignus_md, "**Mana ability (CR 605.1a):** `true`")

      assert String.contains?(
               ignus_md,
               "`:sorcery` (mana ability with `sorcery` restriction requires priority"
             )

      assert String.contains?(ignus_md, "`00ca23dd`")

      # Abrade: modal multi-line fenced text block + per-line template IDs
      abrade_md = MeaningDump.render_template_file(by_tid["modal_spell"], dump)
      assert String.contains?(abrade_md, "**Raw:**\n```text\nChoose one —")
      assert String.contains?(abrade_md, "**Normalized:**\n```text\nChoose one —")
      refute String.contains?(abrade_md, "- **Raw:** `Choose one —\n")

      assert String.contains?(
               abrade_md,
               "**Per-line template IDs:** line 1: `modal_spell`; line 2: `deal_damage`, `subj_hdr_target`, `subj_head_creature`; line 3: `destroy_permanent`, `subj_hdr_target`, `subj_head_artifact`"
             )

      # Synthesized keyword trigger check via RuntimeSemantics
      ward_sem =
        RuntimeSemantics.analyze_ability(%{
          id: {:line, 1},
          line: 1,
          kind: :keyword,
          keywords: [{:ward, [{:mana, %{generic: 2}}]}]
        })

      assert length(ward_sem.synthesized_abilities) == 1
      assert hd(ward_sem.synthesized_abilities).kind == :triggered

      # End-to-end RuntimeSemantics.analyze_ability/1 coverage for all IR op shapes & edge cases
      cast_objs_sem =
        RuntimeSemantics.analyze_ability(%{
          kind: :spell,
          effect: {:cast_from_objects, :controller, {:var, :exiled}, %{}}
        })

      assert [%{op: :cast_from_objects, defaults: cast_defs}] = cast_objs_sem.op_notes
      assert "without_paying?: true" in cast_defs
      assert "any_number?: true" in cast_defs

      pile_sem =
        RuntimeSemantics.analyze_ability(%{
          kind: :triggered,
          event: :enters_battlefield,
          filter: :self,
          effect: {:look_top_and_pile_split, :controller, :each_opponent, 5, %{}}
        })

      assert [%{op: :look_top_and_pile_split, defaults: pile_defs}] = pile_sem.op_notes
      assert "chosen_dest: :hand" in pile_defs
      assert "other_dest: :graveyard" in pile_defs

      redir_sem =
        RuntimeSemantics.analyze_ability(%{
          kind: :replacement,
          pattern: {:zone_move, %{object: :self, from: :any, to: :graveyard}},
          modification: {:redirect, :owner_library, %{}}
        })

      assert [%{op: :redirect_owner_library, defaults: redir_defs}] = redir_sem.op_notes
      assert "reveal?: false" in redir_defs
      assert "shuffle?: false" in redir_defs

      refl_sem =
        RuntimeSemantics.analyze_ability(%{
          kind: :spell,
          effect:
            {:queue_reflexive_trigger,
             %{effect: {:create_token, :controller, {:predefined, :treasure}, 1}}}
        })

      assert Enum.any?(refl_sem.op_notes, &(&1.op == :create_token))

      grant_sem =
        RuntimeSemantics.analyze_ability(%{
          kind: :spell,
          effect:
            {:register_effect, :continuous,
             %{
               duration: :until_end_of_turn,
               target: :self,
               modifications: [
                 {:layer6,
                  {:grant_ability,
                   %{
                     kind: :activated,
                     cost: [:tap],
                     effect: {:move_zone, :self, :battlefield, %{}}
                   }}}
               ]
             }}
        })

      assert Enum.any?(grant_sem.op_notes, &(&1.op == :move_zone_battlefield))

      custom_tok_sem =
        RuntimeSemantics.analyze_ability(%{
          kind: :spell,
          effect:
            {:create_token, :controller,
             {:custom,
              %{
                power: 1,
                toughness: 1,
                colors: [:white],
                types: [:creature],
                subtypes: ["Soldier"],
                abilities: [
                  %{
                    kind: :triggered,
                    event: :dies,
                    filter: :self,
                    effect: {:move_zone, :self, :hand, %{}}
                  }
                ]
              }, []}, 1}
        })

      assert Enum.any?(custom_tok_sem.op_notes, &(&1.op == :create_token))
      assert Enum.any?(custom_tok_sem.op_notes, &(&1.op == :move_zone_hand))

      mana_choice_sem =
        RuntimeSemantics.analyze_ability(%{
          kind: :activated,
          cost: [:tap],
          targets: [],
          effect: {:add_mana_choice, [:W, :U], 1, %{}}
        })

      assert [%{op: :add_mana_choice, defaults: ["persist_until_eot?: false"]}] =
               mana_choice_sem.op_notes

      # Filtered search_library with omitted :up_to? still surfaces CR 701.23b effective_min: 0
      omitted_search_sem =
        RuntimeSemantics.analyze_ability(%{
          kind: :spell,
          effect: {:search_library, :controller, {:type, :land}, %{max: 1}}
        })

      assert [%{op: :search_library, overrides: [ov], defaults: srch_defs}] =
               omitted_search_sem.op_notes

      assert String.contains?(ov, "effective_min: 0")
      assert "up_to?: false" in srch_defs

      # Static-group source_zones preserves actual raw source_zones on overrides
      sg_same_raw =
        RuntimeSemantics.analyze_ability(%{
          kind: :static_group,
          statics: [
            %{
              kind: :static,
              source_zones: [:battlefield],
              modifications: [{:rule, :cant_be_countered}]
            },
            %{
              kind: :static,
              source_zones: [:battlefield],
              modifications: [{:rule, :cant_be_countered}]
            }
          ]
        })

      assert sg_same_raw.source_zones.effective == [:stack]
      assert sg_same_raw.source_zones.raw == [:battlefield]
      assert sg_same_raw.source_zones.overrides_ir? == true

      sg_same_md = sg_same_raw |> RuntimeSemantics.format_markdown() |> Enum.join("\n")

      assert String.contains?(
               sg_same_md,
               "`[:stack]` (**overrides** IR `source_zones: [:battlefield]`)"
             )

      sg_mixed =
        RuntimeSemantics.analyze_ability(%{
          kind: :static_group,
          statics: [
            %{
              kind: :static,
              source_zones: [:battlefield],
              modifications: [{:rule, :cant_be_countered}]
            },
            %{
              kind: :static,
              modifications: [{:rule, :cant_block}]
            }
          ]
        })

      assert sg_mixed.source_zones.effective == [{1, [:stack]}, {2, [:battlefield]}]
      assert sg_mixed.source_zones.raw == [{1, [:battlefield]}, {2, :omitted}]
      assert sg_mixed.source_zones.overrides_ir? == true

      sg_mixed_md = sg_mixed |> RuntimeSemantics.format_markdown() |> Enum.join("\n")

      assert String.contains?(
               sg_mixed_md,
               "**overrides** IR `source_zones: [{1, [:battlefield]}, {2, :omitted}]`"
             )
    end
  end
end
