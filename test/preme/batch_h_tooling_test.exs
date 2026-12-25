defmodule Preme.BatchHToolingTest do
  @moduledoc """
  Batch H (`docs/TEMPLATES.md` §19) unit and integration tests for:
    * `Preme.CardPool` (Vintage-minus-Un and Foundations pools)
    * `Preme.Templates.Fingerprint` & `Preme.Templates.PoolCoverage`
    * `Preme.Templates.Baseline` (including fast Foundations IR ratchet)
    * `Preme.Templates.Manifest` (including committed manifest ratchet) & `ManifestGaps`
    * `Preme.Templates.DryRun` & `Loader.load_with_additions/2`
  """
  use ExUnit.Case, async: true

  alias Mix.Tasks.Preme.Coverage, as: CoverageTask
  alias Mix.Tasks.Preme.DryRun, as: DryRunTask
  alias Mix.Tasks.Preme.Manifest, as: ManifestTask
  alias Preme.CardLoader
  alias Preme.CardPool
  alias Preme.Effects.LibraryActions
  alias Preme.Effects.VM
  alias Preme.Subtypes
  alias Preme.Templates
  alias Preme.Templates.AbilityWords
  alias Preme.Templates.Baseline
  alias Preme.Templates.Checker
  alias Preme.Templates.AmountGrammar
  alias Preme.Templates.ConditionGrammar
  alias Preme.Templates.CreatureTypes
  alias Preme.Templates.DryRun
  alias Preme.Templates.Fingerprint
  alias Preme.Templates.Loader
  alias Preme.Templates.Manifest
  alias Preme.Templates.ManifestGaps
  alias Preme.Templates.Matcher
  alias Preme.Templates.Normalizer
  alias Preme.Templates.NounPositions
  alias Preme.Templates.PoolCoverage
  alias Preme.Templates.SentenceModifiers
  alias Preme.Templates.Slots
  alias Preme.Templates.SubjectGrammar
  alias Preme.Templates.SubjectGrammar.Parser, as: SubjectGrammarParser

  setup_all do
    library = Templates.load!()
    {:ok, fdn_pool} = CardPool.foundations()
    {:ok, fdn_ids} = CardPool.foundations_oracle_ids()

    fdn_raw =
      Path.join([File.cwd!(), "data", "derived", "fdn.json"]) |> File.read!() |> JSON.decode!()

    %{library: library, fdn_pool: fdn_pool, fdn_ids: fdn_ids, fdn_raw: fdn_raw}
  end

  describe "Preme.CardPool" do
    test "filters Vintage legal/restricted and excludes only cards whose every default-cards printing is funny" do
      tmp = tmp_dir!("pool_filter")
      oracle_path = Path.join(tmp, "oracle.jsonl")
      default_path = Path.join(tmp, "default.jsonl")

      oracle_records = [
        # Legal non-funny card
        %{
          "oracle_id" => "oid-legal",
          "name" => "Alpha Card",
          "layout" => "normal",
          "legalities" => %{"vintage" => "legal"}
        },
        # Restricted card
        %{
          "oracle_id" => "oid-restricted",
          "name" => "Beta Restricted",
          "layout" => "normal",
          "legalities" => %{"vintage" => "restricted"}
        },
        # Banned card (excluded)
        %{
          "oracle_id" => "oid-banned",
          "name" => "Gamma Banned",
          "layout" => "normal",
          "legalities" => %{"vintage" => "banned"}
        },
        # True Un-card: every printing in default-cards has set_type == "funny"
        %{
          "oracle_id" => "oid-un-only",
          "name" => "Delta Un",
          "layout" => "normal",
          "legalities" => %{"vintage" => "legal"}
        },
        # Hybrid printing card: one funny printing AND one non-funny printing -> KEPT
        %{
          "oracle_id" => "oid-reprinted",
          "name" => "Epsilon Reprinted",
          "layout" => "normal",
          "legalities" => %{"vintage" => "legal"}
        },
        # Reversible printing whose oracle_id appears on card_faces in default-cards
        %{
          "oracle_id" => "oid-reversible",
          "name" => "Zeta Reversible",
          "layout" => "normal",
          "legalities" => %{"vintage" => "legal"}
        }
      ]

      default_records = [
        %{"oracle_id" => "oid-legal", "set" => "lea", "set_type" => "core"},
        %{"oracle_id" => "oid-restricted", "set" => "lea", "set_type" => "core"},
        %{"oracle_id" => "oid-un-only", "set" => "unf", "set_type" => "funny"},
        %{"oracle_id" => "oid-un-only", "set" => "sunf", "set_type" => "funny"},
        %{"oracle_id" => "oid-reprinted", "set" => "unf", "set_type" => "funny"},
        %{"oracle_id" => "oid-reprinted", "set" => "mb2", "set_type" => "masters"},
        %{
          "oracle_id" => nil,
          "set" => "sld",
          "set_type" => "box",
          "card_faces" => [%{"oracle_id" => "oid-reversible"}, %{"oracle_id" => "oid-reversible"}]
        }
      ]

      write_jsonl!(oracle_path, oracle_records)
      write_jsonl!(default_path, default_records)

      {:ok, pool} = CardPool.vintage(oracle_path: oracle_path, default_path: default_path)

      assert pool.name == :vintage
      assert pool.stats.vintage_legal_or_restricted == 5
      assert pool.stats.detected_un_cards == 1
      assert pool.stats.excluded_un_cards == 1
      assert pool.stats.missing_from_default_cards == 0
      assert pool.stats.total == 4

      ids = Enum.map(pool.cards, & &1["oracle_id"])
      assert ids == ["oid-legal", "oid-reprinted", "oid-restricted", "oid-reversible"]
      assert [%{oracle_id: "oid-un-only", name: "Delta Un"}] = pool.excluded

      {:ok, with_un} =
        CardPool.vintage(oracle_path: oracle_path, default_path: default_path, include_un?: true)

      assert length(with_un.cards) == 5
      assert with_un.excluded == []
      assert with_un.stats.detected_un_cards == 1
      assert with_un.stats.excluded_un_cards == 0
      assert with_un.stats.total == 5
    end

    test "mix preme.coverage refuses combining --include-un with --write-baseline, --diff, or --fail-on-diff, and all three tasks reject unknown/unexpected args" do
      assert_raise Mix.Error, ~r/--include-un cannot be combined/, fn ->
        CoverageTask.run(["--include-un", "--diff"])
      end

      assert_raise Mix.Error, ~r/--include-un cannot be combined/, fn ->
        CoverageTask.run(["--include-un", "--write-baseline"])
      end

      assert_raise Mix.Error, ~r/--include-un cannot be combined/, fn ->
        CoverageTask.run(["--include-un", "--fail-on-diff"])
      end

      assert_raise Mix.Error, ~r/Unexpected arguments/, fn ->
        CoverageTask.run(["extra_positional"])
      end

      assert_raise Mix.Error, ~r/Invalid options/, fn ->
        CoverageTask.run(["--no-such-flag"])
      end

      assert_raise Mix.Error, ~r/Unexpected arguments/, fn ->
        ManifestTask.run(["extra_positional"])
      end

      assert_raise Mix.Error, ~r/Invalid options/, fn ->
        ManifestTask.run(["--no-such-flag"])
      end

      assert_raise Mix.Error, ~r/Invalid options/, fn ->
        DryRunTask.run(["/tmp/p.yaml", "--no-such-flag"])
      end

      assert_raise Mix.Error, ~r/Usage: mix preme\.dry_run/, fn ->
        DryRunTask.run(["/tmp/a.yaml", "/tmp/b.yaml"])
      end
    end

    test "mix preme.coverage --fail-on-diff implies --diff and fails loudly on mismatch" do
      tmp = tmp_dir!("cov_fail_on_diff")
      baseline = Path.join(tmp, "fake_baseline.tsv")

      File.write!(baseline, """
      # schema=1 pool=foundations pool_size=517 compiling=1 foundations=1
      fake-oid\tsha256:00000000000000000000000000000000\tFake Card
      """)

      assert_raise Mix.Error, ~r/Baseline diff failed/, fn ->
        CoverageTask.run(["--pool", "foundations", "--baseline", baseline, "--fail-on-diff"])
      end
    end

    test "Foundations pool has 517 cards sorted deterministically", %{fdn_pool: fdn_pool} do
      assert fdn_pool.name == :foundations
      assert length(fdn_pool.cards) == 517
      oids = Enum.map(fdn_pool.cards, & &1["oracle_id"])
      assert oids == Enum.sort(oids)
    end
  end

  describe "Preme.Templates.Fingerprint and PoolCoverage" do
    test "Fingerprint.ir_hash/1 is deterministic across map key insertion orders and distinct for distinct IR terms" do
      m1 = %{a: 1, b: %{x: 10, y: 20}, c: [:flying, :haste]}
      m2 = Map.new([{:c, [:flying, :haste]}, {:b, Map.new([{:y, 20}, {:x, 10}])}, {:a, 1}])
      m3 = %{a: 2, b: %{x: 10, y: 20}, c: [:flying, :haste]}
      m4 = %{a: 1, b: %{x: 10, y: 20}, c: [:haste, :flying]}

      assert Fingerprint.ir_hash(m1) == Fingerprint.ir_hash(m2)
      assert Fingerprint.ir_hash(m1) != Fingerprint.ir_hash(m3)
      assert Fingerprint.ir_hash(m1) != Fingerprint.ir_hash(m4)
      assert String.starts_with?(Fingerprint.ir_hash(m1), "sha256:")
      assert byte_size(Fingerprint.ir_hash(m1)) == 7 + 32
    end

    test "PoolCoverage emits missing_from_default_cards warning and handles non-binary mana_cost cleanly",
         %{library: library} do
      synthetic_pool = %CardPool{
        name: :vintage,
        source_files: [],
        cards: [
          %{
            "oracle_id" => "syn-bad-mana",
            "name" => "Bad Mana Card",
            "layout" => "normal",
            "type_line" => "Creature — Goblin",
            "mana_cost" => 123,
            "power" => "1",
            "toughness" => "1",
            "oracle_text" => ""
          }
        ],
        stats: %{
          vintage_legal_or_restricted: 1,
          detected_un_cards: 0,
          excluded_un_cards: 0,
          missing_from_default_cards: 3,
          total: 1
        }
      }

      rep = PoolCoverage.analyze(synthetic_pool, library)
      assert rep.summary["missing_from_default_cards"] == 3
      assert String.contains?(PoolCoverage.format_summary(rep), "WARNING: 3 card(s)")

      [card_res] = rep.cards
      refute card_res.compiles?

      assert [
               %{
                 "kind" => "mana_symbol",
                 "face_index" => 0,
                 "reason" => "non_binary_mana_cost"
               }
             ] = card_res.blockers
    end

    test "analyze_card/4 collects all blockers and all unmatched abilities across multi-face cards without short-circuiting",
         %{library: library} do
      synthetic = %{
        "oracle_id" => "syn-1",
        "name" => "Front // Back",
        "layout" => "transform",
        "card_faces" => [
          %{
            "name" => "Front",
            "type_line" => "Creature — Instant",
            "mana_cost" => "{2/W}{B/P}",
            "power" => "*-1",
            "toughness" => "*",
            "loyalty" => nil,
            "oracle_text" => "Flying\nUnmatched ability one.\nUnmatched ability two."
          },
          %{
            "name" => "Back",
            "type_line" => "WeirdType — Goblin",
            "mana_cost" => "not-braces",
            "power" => nil,
            "toughness" => nil,
            "loyalty" => "X",
            "oracle_text" => "Unmatched back ability."
          }
        ]
      }

      res = PoolCoverage.analyze_card(synthetic, library)

      refute res.compiles?
      assert res.ir_fingerprint == nil
      assert res.face_count == 2
      assert res.abilities_total == 4
      assert res.abilities_matched == 1
      assert res.abilities_unmatched == 3

      # Subtype "Instant" on right side of " — " must not mark face 0 as spell_card?.
      front_abs = Enum.filter(res.abilities, &(&1.face_index == 0))
      assert Enum.all?(front_abs, &(not &1.spell_card?))

      blocker_kinds = Enum.map(res.blockers, & &1["kind"]) |> Enum.sort()

      assert blocker_kinds == [
               "layout",
               "mana_symbol",
               "mana_symbol",
               "stat",
               "stat",
               "type_line"
             ]

      mana_blockers = Enum.filter(res.blockers, &(&1["kind"] == "mana_symbol"))
      front_mana = Enum.find(mana_blockers, &(&1["face_index"] == 0))
      back_mana = Enum.find(mana_blockers, &(&1["face_index"] == 1))
      assert front_mana["symbols"] == ["B/P"]
      assert back_mana["symbols"] == ["not-braces"]
      assert back_mana["reason"] == "invalid_mana_cost_string"
    end

    test "Foundations coverage matches CardLoader.parse_card/2 parity and writes deterministic JSONL",
         %{fdn_pool: fdn_pool, fdn_ids: fdn_ids, library: library} do
      rep1 = PoolCoverage.analyze(fdn_pool, library, foundations_ids: fdn_ids)
      rep2 = PoolCoverage.analyze(fdn_pool, library, foundations_ids: fdn_ids)

      assert rep1.summary["cards_compiling"] == 517
      assert rep1.summary["abilities_unmatched"] == 0

      assert Enum.map(rep1.cards, &{&1.oracle_id, &1.ir_fingerprint}) ==
               Enum.map(rep2.cards, &{&1.oracle_id, &1.ir_fingerprint})

      # Check exact parity with CardLoader.parse_card/2 on all 517 Foundations cards.
      for {raw, res} <- Enum.zip(fdn_pool.cards, rep1.cards) do
        defn = CardLoader.parse_card(raw, library)
        assert res.compiles? == defn.supported?
        assert res.ir_fingerprint == Fingerprint.ir_hash([defn.abilities])
      end

      tmp = tmp_dir!("cov_jsonl")
      assert :ok = PoolCoverage.write_out_dir(rep1, tmp)

      card_lines = Path.join(tmp, "cards.jsonl") |> File.read!() |> String.split("\n", trim: true)

      ab_lines =
        Path.join(tmp, "abilities.jsonl") |> File.read!() |> String.split("\n", trim: true)

      assert length(card_lines) == 517
      assert length(ab_lines) == rep1.summary["abilities_total"]
      assert JSON.decode!(hd(card_lines))["record"] == "card"
      assert JSON.decode!(hd(ab_lines))["record"] == "ability"
    end
  end

  describe "Preme.Templates.Baseline" do
    test "all 517 Foundations cards match the committed baseline exactly (fast ratchet)",
         %{fdn_pool: fdn_pool, fdn_ids: fdn_ids, library: library} do
      {:ok, baseline_doc} = Baseline.read()
      assert baseline_doc.pool == "vintage"

      rep = PoolCoverage.analyze(fdn_pool, library, foundations_ids: fdn_ids)
      diff = Baseline.diff_foundations(rep.cards, baseline_doc, fdn_ids)

      assert diff.foundations_ok?,
             "Foundations IR changed against baselines/pool_coverage.tsv:\n#{Baseline.format_diff(diff)}"

      assert diff.clean?
    end

    test "diff/3 detects newly compiling, no longer compiling, changed IR, and fails on Foundations changes" do
      base_tsv = """
      # schema=1 pool=vintage pool_size=3 compiling=2 foundations=1
      fdn-1\tsha256:aaa\tFoundations Card
      non-1\tsha256:bbb\tOld Non-Foundations
      """

      {:ok, base_doc} = Baseline.parse(base_tsv)
      fdn_ids = MapSet.new(["fdn-1"])

      current_cards = [
        %{
          oracle_id: "fdn-1",
          name: "Foundations Card",
          compiles?: true,
          ir_fingerprint: "sha256:CHANGED"
        },
        %{
          oracle_id: "non-2",
          name: "New Non-Foundations",
          compiles?: true,
          ir_fingerprint: "sha256:ccc"
        }
      ]

      diff = Baseline.diff(current_cards, base_doc, fdn_ids)
      refute diff.foundations_ok?
      refute diff.clean?
      assert [%{oracle_id: "non-2"}] = diff.newly_compiling
      assert [%{oracle_id: "non-1"}] = diff.no_longer_compiling
      assert [%{oracle_id: "fdn-1"}] = diff.changed_ir
      assert [%{oracle_id: "fdn-1", kind: :changed_ir}] = diff.foundations_changes
    end
  end

  describe "Preme.Templates.Manifest and ManifestGaps" do
    test "committed compiler manifest snapshot matches the live code (ratchet)" do
      assert :ok = Manifest.check_snapshot()
    end

    test "manifest builds complete JSON and readable text from code tables" do
      manifest = Manifest.build()
      json = Manifest.to_json(manifest)
      text = Manifest.to_text(manifest)

      decoded = JSON.decode!(json)

      for key <-
            ~w(slots subjects predicates ir_terms durations trigger_events counter_kinds cost_elements prefixes_and_clauses normalization) do
        assert Map.has_key?(decoded, key)
      end

      assert String.contains?(text, "# PREME Template Compiler Manifest")
      assert String.contains?(text, "## 1. Slot Types")
      assert String.contains?(text, "## 9. Prefixes, Clauses & Matcher Shapes")
      assert String.contains?(text, "## 10. Normalization & Ability Words")

      # Verify body-dispatched fn/if clauses and additional_cost forms are populated (not empty).
      assert decoded["cost_elements"]["slots_additional_cost_forms"] != []

      choose_move = decoded["ir_terms"]["option_decoders"]["choose_and_move"]
      assert [%{"body_patterns" => cm_pats}] = choose_move
      assert Enum.any?(cm_pats, &String.contains?(&1, "\"min\""))
      assert Enum.any?(cm_pats, &String.contains?(&1, "\"exclude_from_var\""))

      matcher_clauses = decoded["prefixes_and_clauses"]["matcher_clauses"]

      for key <- ~w(
            strip_sorcery_timing/1
            strip_activation_condition/1
            strip_activation_limit/1
            strip_trigger_restrictions/1
          ) do
        assert Map.get(matcher_clauses, key, []) != []
      end
    end

    test "ManifestGaps mechanically detects remaining validator/runtime gaps and excludes closed Batch J & false gaps" do
      gaps = ManifestGaps.compute()
      items = MapSet.new(gaps, &{&1.category, &1.item})

      # Genuine remaining gaps still detected:
      assert MapSet.member?(items, {:option_key, "look_top_and_pick.tapped"})
      refute MapSet.member?(items, {:option_key, "create_delayed_trigger (end_step).filter"})
      refute MapSet.member?(items, {:value_expr, "add"})
      assert MapSet.member?(items, {:value_expr, "min"})

      assert MapSet.member?(
               items,
               {:ability_field, "triggered (prefixes.yaml envelope): max_triggers_per_turn"}
             )

      refute MapSet.member?(items, {:modification, "layer6:grant_ability (literal ability map)"})
      assert MapSet.member?(items, {:modification, "layer3:set_name (literal string)"})

      assert MapSet.member?(
               items,
               {:activated_cost_element, "cost_list: add_counters (plural count > 1)"}
             )

      assert MapSet.member?(
               items,
               {:spell_cost_element, "additional_cost: remove_counters_among"}
             )

      # Closed Batch J gaps and fixed false gaps are absent:
      refute MapSet.member?(items, {:trigger_event, "leaves_battlefield"})
      refute MapSet.member?(items, {:value_expr, "sum_stat"})
      refute MapSet.member?(items, {:value_expr, "neg"})
      refute MapSet.member?(items, {:modification, "layer2:set_controller (subject expression)"})
      refute MapSet.member?(items, {:cost_element, "{T} literal brace in template patterns"})
      refute MapSet.member?(items, {:option_key, "look_top_and_pick.up_to"})
      refute MapSet.member?(items, {:option_key, "create_delayed_trigger.once"})
      refute MapSet.member?(items, {:ir_op, "create_token:copy_of (literal exceptions map)"})
      refute MapSet.member?(items, {:cond_expr, "during_your_turn"})
      refute MapSet.member?(items, {:cond_expr, "creature_died_this_turn"})
      refute MapSet.member?(items, {:keyword, "equip"})
      refute MapSet.member?(items, {:ir_op, "may_pay_cost (single-branch map)"})
      refute MapSet.member?(items, {:ir_op, "counter_unless_pays"})

      refute MapSet.member?(
               items,
               {:ability_field, "triggered (prefixes.yaml envelope): source_controller"}
             )

      refute MapSet.member?(
               items,
               {:ability_field, "triggered (prefixes.yaml envelope): unique_modes_per_object"}
             )

      refute MapSet.member?(
               items,
               {:activated_cost_element, "cost_list: sacrifice (general predicate/count)"}
             )

      refute MapSet.member?(
               items,
               {:activated_cost_element, "cost_list: tap_objects (general predicate)"}
             )

      # ClauseRecorder captures Map.fetch!/2 (e.g., :max in run_search_library/6) and all
      # runtime option-reading helpers checked by ManifestGaps have matching recorded arities.
      la_clauses = LibraryActions.__manifest_clauses__()
      vm_clauses = VM.__manifest_clauses__()

      assert Enum.any?(la_clauses["run_search_library/6"], &(":max" in &1.opt_reads))

      assert Enum.any?(
               la_clauses["effective_search_library_opts/2"],
               &(":reveal?" in &1.opt_reads and ":shuffle?" in &1.opt_reads)
             )

      assert Enum.any?(vm_clauses["dispatch_play_permission/6"], &(":choose" in &1.opt_reads))

      assert Enum.any?(
               vm_clauses["register_granted_play_permission/6"],
               &(":from" in &1.opt_reads)
             )

      assert Enum.any?(
               vm_clauses["effective_grant_play_permission_opts/1"],
               &(":duration" in &1.opt_reads and ":allow_lands?" in &1.opt_reads)
             )

      assert Enum.any?(
               vm_clauses["effective_cast_from_exile_opts/1"],
               &(":without_paying?" in &1.opt_reads and ":any_number?" in &1.opt_reads)
             )

      assert Enum.any?(
               vm_clauses["effective_choose_and_move_opts/1"],
               &(":min" in &1.opt_reads and ":max" in &1.opt_reads)
             )
    end

    test "manifest completeness: every recorded function and every closed table (with values) from all 7 compiler modules appears in Manifest.build/0" do
      manifest = Manifest.build()
      all_values = collect_manifest_nodes(manifest)

      # 1. Every recorded function across Loader, Slots, Matcher, Normalizer, AbilityWords.
      loader_keys = Map.keys(Loader.__manifest_clauses__()) |> MapSet.new()

      manifest_loader_keys =
        MapSet.union(
          MapSet.new([
            "decode_subject_ir/1",
            "decode_subject_entry_ir/2",
            "decode_target_count_ir/1",
            "decode_predicate_ir/1",
            "decode_op_ir/1",
            "decode_value_ir/1",
            "decode_cond_ir/1",
            "decode_modification_ir/1",
            "decode_ability_ir/1",
            "decode_ability_targets/1",
            "decode_replacement_pattern/1",
            "decode_replacement_modification/1",
            "decode_replacement_transform/1",
            "decode_move_zone_opt/1",
            "decode_search_opts/1",
            "decode_look_pick_opts/1",
            "do_decode_choose_and_move_opts/1",
            "decode_add_mana_opts/1",
            "decode_trigger_event/1",
            "decode_trigger_filter/1",
            "decode_cost_elem_ir/1",
            "decode_manifest/1",
            "decode_keywords/1",
            "decode_subject_entry/3",
            "decode_prefixes/2",
            "decode_clauses/2",
            "decode_abilities/2",
            "decode_envelope/1"
          ]),
          manifest["ir_terms"]["helper_decoders"] |> Map.keys() |> MapSet.new()
        )

      assert MapSet.difference(loader_keys, manifest_loader_keys) == MapSet.new()

      slots_keys = Map.keys(Slots.__manifest_clauses__()) |> MapSet.new()

      manifest_slots_keys =
        manifest["slots"]["helper_parsers"]
        |> Map.keys()
        |> MapSet.new()
        |> MapSet.put("parse_value/3")

      assert MapSet.difference(slots_keys, manifest_slots_keys) == MapSet.new()
      assert MapSet.member?(slots_keys, "slot_regex_fragment/2")

      assert Map.keys(Matcher.__manifest_clauses__()) |> Enum.sort() ==
               manifest["prefixes_and_clauses"]["matcher_clauses"] |> Map.keys() |> Enum.sort()

      assert Map.keys(Normalizer.__manifest_clauses__()) |> Enum.sort() ==
               manifest["normalization"]["normalizer_clauses"] |> Map.keys() |> Enum.sort()

      assert Map.keys(AbilityWords.__manifest_clauses__()) |> Enum.sort() ==
               manifest["normalization"]["ability_words_clauses"] |> Map.keys() |> Enum.sort()

      assert Map.keys(SubjectGrammar.__manifest_clauses__()) |> Enum.sort() ==
               manifest["subject_grammar"]["clauses"] |> Map.keys() |> Enum.sort()

      assert Map.keys(SubjectGrammarParser.__manifest_clauses__()) |> Enum.sort() ==
               manifest["subject_grammar"]["parser_clauses"] |> Map.keys() |> Enum.sort()

      assert Map.keys(ConditionGrammar.__manifest_clauses__()) |> Enum.sort() ==
               manifest["condition_grammar"]["clauses"] |> Map.keys() |> Enum.sort()

      assert Map.keys(AmountGrammar.__manifest_clauses__()) |> Enum.sort() ==
               manifest["amount_grammar"]["clauses"] |> Map.keys() |> Enum.sort()

      assert Map.keys(NounPositions.__manifest_clauses__()) |> Enum.sort() ==
               manifest["noun_positions"]["clauses"] |> Map.keys() |> Enum.sort()

      assert Map.keys(SentenceModifiers.__manifest_clauses__()) |> Enum.sort() ==
               manifest["sentence_modifiers"]["clauses"] |> Map.keys() |> Enum.sort()

      # 2. Every table (with values, not just keys!) from all 10 table-owning modules' manifest_tables/0.
      for mod <- [
            Loader,
            Slots,
            Matcher,
            Normalizer,
            AbilityWords,
            SubjectGrammar,
            ConditionGrammar,
            AmountGrammar,
            NounPositions,
            SentenceModifiers
          ],
          {table_key, raw_val} <- mod.manifest_tables() do
        expected =
          case {mod, table_key} do
            {_, :domain_contracts} ->
              Map.new(raw_val, fn {k, v} -> {to_string(k), stringify_nested_manifest_map(v)} end)

            {ConditionGrammar, :position_contracts} ->
              Map.new(raw_val, fn {k, c} ->
                {to_string(k),
                 %{
                   "prefix" => c.prefix,
                   "allowed_categories" => Enum.map(c.allowed_categories, &to_string/1),
                   "allowed_referents" => Enum.map(c.allowed_referents, &to_string/1),
                   "error_tag" => to_string(c.error_tag),
                   "sample" => inspect(c.sample),
                   "sentence_forms" => c.sentence_forms,
                   "overlap_exclusions" =>
                     Map.new(c.overlap_exclusions, fn {rid, info} ->
                       {to_string(rid), %{"templates" => info.templates, "reason" => info.reason}}
                     end)
                 }}
              end)

            {AmountGrammar, :position_contracts} ->
              Map.new(raw_val, fn {k, c} ->
                {to_string(k),
                 %{
                   "surface_style" => to_string(c.surface_style),
                   "allowed_categories" => Enum.map(c.allowed_categories, &to_string/1),
                   "allowed_referents" => Enum.map(c.allowed_referents, &to_string/1),
                   "error_tag" => to_string(c.error_tag),
                   "sample" => inspect(c.sample),
                   "sentence_forms" => c.sentence_forms,
                   "overlap_exclusions" =>
                     Map.new(c.overlap_exclusions, fn {rid, info} ->
                       {to_string(rid), %{"templates" => info.templates, "reason" => info.reason}}
                     end)
                 }}
              end)

            {NounPositions, :modifier_noun_specs} ->
              Map.new(raw_val, fn {pos, spec} ->
                {to_string(pos),
                 %{
                   "noun_source" => to_string(spec.noun_source),
                   "allowed_nouns" => spec.allowed_nouns,
                   "determiners" => spec.determiners,
                   "simple_modifiers" =>
                     Map.new(spec.simple_modifiers, fn {k, v} -> {to_string(k), inspect(v)} end),
                   "allow_color?" => spec.allow_color?,
                   "allow_noncolor?" => spec.allow_noncolor?,
                   "allow_color_or?" => spec.allow_color_or?,
                   "forbid_same_color_or?" => spec.forbid_same_color_or?,
                   "allow_subtype_permanent?" => spec.allow_subtype_permanent?,
                   "suffix" => spec.suffix,
                   "case_insensitive?" => spec.case_insensitive?,
                   "error_tag" => to_string(spec.error_tag)
                 }}
              end)

            {SentenceModifiers, :modifier_specs} ->
              Map.new(raw_val, fn {kind, spec} ->
                {to_string(kind),
                 %{
                   "position" => to_string(spec.position),
                   "body_scope" => to_string(spec.body_scope),
                   "allowed_modes" => to_string(spec.allowed_modes),
                   "allow_slot_targets?" => spec.allow_slot_targets?,
                   "allow_static_yaml_targets?" => spec.allow_static_yaml_targets?,
                   "suppress_explicit_prefix" => spec.suppress_explicit_prefix,
                   "decoration" => inspect(spec.decoration)
                 }}
              end)

            {_, key} when key in [:rules_by_position, :parameterized_rules_by_position] ->
              Map.new(raw_val, fn {k, v} -> {to_string(k), Enum.map(v, &to_string/1)} end)

            {_, :literal_surfaces_by_position} ->
              Map.new(raw_val, fn {pos, lits} ->
                {to_string(pos), Map.new(lits, fn {k, v} -> {to_string(k), inspect(v)} end)}
              end)

            _ ->
              normalize_table_for_manifest_check(raw_val)
          end

        assert MapSet.member?(all_values, expected),
               "Table #{inspect(mod)}.#{table_key} (with values) is missing from Manifest.build/0"
      end

      # 3. CreatureTypes and Subtypes full lists appear in the manifest.
      assert manifest["slots"]["creature_types"] == Enum.sort(CreatureTypes.all())

      assert manifest["slots"]["permanent_subtypes"] ==
               Enum.sort(Subtypes.all_permanent_subtypes())
    end
  end

  describe "Preme.Templates.DryRun and Loader.load_with_additions/2" do
    test "rejects proposed files inside templates/ directory" do
      tdir = Templates.default_dir()

      assert {:error, {:proposed_file_inside_templates_dir, _, _}} =
               DryRun.validate_outside_templates_dir(Path.join(tdir, "proposed.yaml"), tdir)

      assert :ok = DryRun.validate_outside_templates_dir("/tmp/proposed.yaml", tdir)
      # Prefix collision check: templates_extra/ is outside templates/
      assert :ok = DryRun.validate_outside_templates_dir(tdir <> "_extra/proposed.yaml", tdir)
    end

    test "reports multiple per-entry decode errors in one pass without writing templates/",
         %{fdn_pool: fdn_pool, fdn_raw: fdn_raw} do
      tmp = tmp_dir!("dry_run_errs")
      prop = Path.join(tmp, "bad.yaml")

      File.write!(prop, """
      keywords:
        - text: "flying"
          atom: "flying"
          cr: "702.9"
        - text: "boguskw"
          atom: "not_a_keyword"
          cr: "702.999"
      clauses:
        - id: "bad_clause_one"
          pattern: "Do {x:nonexistent_slot}."
          ir: ["draw_cards", "controller", "$x"]
        - id: "bad_clause_two"
          pattern: "Draw a card."
          ir: ["totally_bogus_op", 1]
      """)

      before_digest = Templates.load!().digest
      {:ok, res} = DryRun.run(prop, fdn_pool, fdn: fdn_raw)
      after_digest = Templates.load!().digest

      assert before_digest == after_digest
      refute res.ok?
      assert length(res.decode_errors) == 4
    end

    test "catches Vintage card names in proposed templates while allowing rules words",
         %{fdn_raw: fdn_raw} do
      tmp = tmp_dir!("dry_run_card_name")
      prop = Path.join(tmp, "named.yaml")

      File.write!(prop, """
      clauses:
        - id: "bad_tarmogoyf_clause"
          pattern: "Exile Tarmogoyf."
          ir: ["move_zone", "self", "exile", {}]
      """)

      pool = %CardPool{
        name: :vintage,
        source_files: [],
        cards: [
          %{
            "oracle_id" => "v-tarmo",
            "name" => "Tarmogoyf",
            "layout" => "normal",
            "type_line" => "Creature — Lhurgoyf",
            "oracle_text" =>
              (Preme.TestText.line!(:graveyard_types) |> String.slice(99, 84)) <> "."
          },
          %{
            "oracle_id" => "v-exile-card",
            "name" => "Exile",
            "layout" => "normal",
            "type_line" => "Instant",
            "oracle_text" => Preme.TestText.line!(:exile_attacker)
          },
          %{
            "oracle_id" => "v-other-exile-rule",
            "name" => "Swords of Testing",
            "layout" => "normal",
            "type_line" => "Instant",
            "oracle_text" => "Exile target creature. If you do, exile another card."
          }
        ],
        stats: %{
          vintage_legal_or_restricted: 3,
          excluded_un_cards: 0,
          missing_from_default_cards: 0,
          total: 3
        }
      }

      {:ok, res} = DryRun.run(prop, pool, fdn: fdn_raw)
      refute res.ok?

      assert Enum.any?(res.check_errors, fn
               {:card_name_in_template, {:clauses, "bad_tarmogoyf_clause", "Tarmogoyf", _}} ->
                 true

               _ ->
                 false
             end)

      refute Enum.any?(res.check_errors, fn
               {:card_name_in_template, {:clauses, "bad_tarmogoyf_clause", "Exile", _}} ->
                 true

               _ ->
                 false
             end)
    end

    test "pool-wide D18 card-name check handles Unicode names cleanly and ignores closed IR tags and slot placeholders" do
      pool_cards = [
        %{
          "name" => "Óin the Brave",
          "type_line" => "Legendary Creature — Dwarf",
          "oracle_text" =>
            "Whenever Óin the Brave enters, return target card in your graveyard to your hand."
        },
        %{
          "name" => "Éowyn, Shieldmaiden",
          "type_line" => "Legendary Creature — Human Knight",
          "oracle_text" => "First strike"
        },
        %{
          "name" => "Redirect",
          "type_line" => "Instant",
          "oracle_text" => Preme.TestText.line!(:retarget)
        },
        %{
          "name" => "Exclude",
          "type_line" => "Instant",
          "oracle_text" => "Counter target creature spell."
        },
        %{
          "name" => "Never // Return",
          "type_line" => "Sorcery // Sorcery",
          "card_faces" => [
            %{
              "name" => "Never",
              "type_line" => "Sorcery",
              "oracle_text" => Preme.TestText.line!(:destroy_creature_planeswalker)
            },
            %{
              "name" => "Return",
              "type_line" => "Sorcery",
              "oracle_text" => "Exile target card from a graveyard."
            }
          ]
        },
        %{
          "name" => "Fae of Wishes // Granted",
          "type_line" => "Creature — Faerie Wizard // Sorcery — Adventure",
          "card_faces" => [
            %{
              "name" => "Fae of Wishes",
              "type_line" => "Creature — Faerie Wizard",
              "oracle_text" => "Flying"
            },
            %{
              "name" => "Granted",
              "type_line" => "Sorcery — Adventure",
              "oracle_text" => "You may reveal a noncreature card you own from outside the game."
            }
          ]
        },
        %{
          "name" => "Profit // Loss",
          "type_line" => "Instant // Instant",
          "card_faces" => [
            %{
              "name" => "Profit",
              "type_line" => "Instant",
              "oracle_text" => Preme.TestText.line!(:team_boost)
            },
            %{
              "name" => "Loss",
              "type_line" => "Instant",
              "oracle_text" => Preme.TestText.line!(:opponent_shrink)
            }
          ]
        }
      ]

      clean_proposed = %{
        clauses: [
          %{
            id: "exile_gy_in_zone_check",
            pattern:
              "Exile target card in your graveyard and it gains \"{inner:granted_ability}\". Each opponent loses {loss:pos_number} life.",
            raw_ir: %{
              "expires" => "never",
              "modification" => ["redirect", "exile"],
              "var" => "exclude_var"
            }
          }
        ]
      }

      assert [] == Checker.check_proposed_card_names(clean_proposed, pool_cards)

      bad_proposed = %{
        clauses: [
          %{
            id: "bad_oin_clause",
            pattern: "When Óin enters, draw a card.",
            raw_ir: %{}
          },
          %{
            id: "bad_eowyn_clause",
            pattern: "When Éowyn enters, draw a card.",
            raw_ir: %{}
          }
        ]
      }

      errs = Checker.check_proposed_card_names(bad_proposed, pool_cards)
      hits = Enum.map(errs, fn {:card_name_in_template, {_, id, hit, _}} -> {id, hit} end)
      assert {"bad_oin_clause", "Óin"} in hits
      assert {"bad_eowyn_clause", "Éowyn"} in hits
    end

    test "succeeds on a clean non-Foundations template, reports newly matched ability + IR, and catches non-Foundations pool shadowing and inner-slot ambiguity",
         %{fdn_raw: fdn_raw} do
      tmp = tmp_dir!("dry_run_ok")
      prop = Path.join(tmp, "unblockable.yaml")
      jsonl_out = Path.join(tmp, "out.jsonl")

      File.write!(prop, """
      abilities:
        - id: "static_self_cant_be_blocked_by_artifact_enchantment"
          kind: "static"
          pattern: "{SELF} can't be blocked by artifact enchantment creatures."
          ir:
            kind: "static"
            filter: "self"
            modifications:
              - ["rule", ["cant_be_blocked_by", ["and", [["type", "artifact"], ["type", "enchantment"], ["type", "creature"]]]]]
            source_zones: ["battlefield"]
      """)

      synthetic_pool = %CardPool{
        name: :vintage,
        source_files: [],
        cards: [
          %{
            "oracle_id" => "v-unblockable-1",
            "name" => "Invisible Walker",
            "layout" => "normal",
            "mana_cost" => "{1}{U}",
            "type_line" => "Creature — Illusion",
            "power" => "1",
            "toughness" => "1",
            "oracle_text" =>
              "Invisible Walker can't be blocked by artifact enchantment creatures."
          }
        ],
        stats: %{
          vintage_legal_or_restricted: 1,
          detected_un_cards: 0,
          excluded_un_cards: 0,
          missing_from_default_cards: 0,
          total: 1
        }
      }

      before_digest = Templates.load!().digest
      {:ok, res} = DryRun.run(prop, synthetic_pool, fdn: fdn_raw)
      assert Templates.load!().digest == before_digest

      assert res.ok?
      assert res.foundations_ok?
      assert res.decode_errors == []
      assert res.check_errors == []
      assert res.pool_ambiguity_errors == []

      assert [
               %{
                 card_name: "Invisible Walker",
                 template_ids: ["static_self_cant_be_blocked_by_artifact_enchantment"]
               }
             ] =
               res.newly_matched

      assert [%{name: "Invisible Walker", kind: :newly_compiling}] = res.newly_compiling

      formatted = DryRun.format(res)
      assert String.contains?(formatted, "static_self_cant_be_blocked_by_artifact_enchantment")
      assert String.contains?(formatted, "Invisible Walker")
      assert String.contains?(formatted, ":cant_be_blocked_by")

      assert :ok = DryRun.write_jsonl(res, jsonl_out)
      lines = jsonl_out |> File.read!() |> String.split("\n", trim: true)
      assert length(lines) == 2

      # Test lower-precedence shadowing on a non-Foundations card whose text does NOT appear in
      # Foundations (so Foundations check_all passes with check_errors == [] and pool_ambiguity_errors
      # itself must catch the overlap!).
      shadow_prop = Path.join(tmp, "shadow.yaml")

      File.write!(shadow_prop, """
      clauses:
        - id: "shadow_gain_nine_life_clause"
          pattern: "You gain 9 life."
          ir: ["change_life", "gain", "controller", 9]
      """)

      shadow_pool = %CardPool{
        name: :vintage,
        source_files: [],
        cards: [
          %{
            "oracle_id" => "v-gain9-1",
            "name" => "Nine Life Sprite",
            "layout" => "normal",
            "mana_cost" => "{3}{W}",
            "type_line" => "Creature — Faerie",
            "power" => "2",
            "toughness" => "2",
            "oracle_text" => "When Nine Life Sprite enters, you gain 9 life."
          }
        ],
        stats: %{
          vintage_legal_or_restricted: 1,
          detected_un_cards: 0,
          excluded_un_cards: 0,
          missing_from_default_cards: 0,
          total: 1
        }
      }

      {:ok, shadow_res} = DryRun.run(shadow_prop, shadow_pool, fdn: fdn_raw)
      refute shadow_res.ok?
      assert shadow_res.decode_errors == []
      assert shadow_res.check_errors == []

      assert [{:ambiguous_match, {:card, "Nine Life Sprite", 1, _, _}}] =
               shadow_res.pool_ambiguity_errors

      # Test inner-slot ambiguity on an unmatched non-Foundations card (e.g. a planeswalker emblem
      # whose quoted ability becomes ambiguous between two proposed templates, causing Matcher.match
      # to return :nomatch).
      inner_prop = Path.join(tmp, "inner_amb.yaml")

      File.write!(inner_prop, """
      abilities:
        - id: "static_creatures_unblockable_a"
          kind: "static"
          pattern: "Creatures you control can't be blocked."
          ir:
            kind: "static"
            filter: ["and", ["permanent", ["type", "creature"], ["controller", "you"]]]
            modifications:
              - ["rule", ["cant_be_blocked_by", "any"]]
            source_zones: ["battlefield"]
        - id: "static_creatures_unblockable_b"
          kind: "static"
          pattern: "{target:static_plural} can't be blocked."
          ir:
            kind: "static"
            filter: "$target"
            modifications:
              - ["rule", ["cant_be_blocked_by", "any"]]
            source_zones: ["battlefield"]
      """)

      inner_pool = %CardPool{
        name: :vintage,
        source_files: [],
        cards: [
          %{
            "oracle_id" => "v-pw-emblem-1",
            "name" => "Shadow Emblem Walker",
            "layout" => "normal",
            "mana_cost" => "{4}{U}",
            "type_line" => "Legendary Planeswalker — Test",
            "loyalty" => "4",
            "oracle_text" =>
              "-6: You get an emblem with \"Creatures you control can't be blocked.\""
          }
        ],
        stats: %{
          vintage_legal_or_restricted: 1,
          detected_un_cards: 0,
          excluded_un_cards: 0,
          missing_from_default_cards: 0,
          total: 1
        }
      }

      {:ok, inner_res} = DryRun.run(inner_prop, inner_pool, fdn: fdn_raw)
      refute inner_res.ok?
      assert inner_res.decode_errors == []
      assert inner_res.check_errors == []

      assert Enum.any?(inner_res.pool_ambiguity_errors, fn
               {:ambiguous_inner_match, {:card, "Shadow Emblem Walker", 1, _, _}} -> true
               _ -> false
             end)
    end

    test "recompiles base clauses when proposed YAML adds a new subject", %{fdn_raw: fdn_raw} do
      tmp = tmp_dir!("dry_run_subject_recompile")
      prop = Path.join(tmp, "subject.yaml")

      File.write!(prop, """
      subjects:
        - id: "target_frosted_creature"
          domain: "object"
          damageable: true
          pattern: "target frosted creature"
          ir: ["target_spec", ["and", ["permanent", ["supertype", "snow"], ["type", "creature"]]]]
      """)

      synthetic_pool = %CardPool{
        name: :vintage,
        source_files: [],
        cards: [
          %{
            "oracle_id" => "v-frosted-kill",
            "name" => "Melt Frost",
            "layout" => "normal",
            "mana_cost" => "{B}",
            "type_line" => "Instant",
            "oracle_text" => "Destroy target frosted creature."
          }
        ],
        stats: %{
          vintage_legal_or_restricted: 1,
          excluded_un_cards: 0,
          missing_from_default_cards: 0,
          total: 1
        }
      }

      {:ok, res} = DryRun.run(prop, synthetic_pool, fdn: fdn_raw)
      assert res.ok?

      assert [%{card_name: "Melt Frost", normalized: "Destroy target frosted creature."}] =
               res.newly_matched

      assert [%{name: "Melt Frost"}] = res.newly_compiling
    end

    test "Foundations gate catches changes to Foundations tokens and emblems too",
         %{fdn_pool: fdn_pool, fdn_raw: fdn_raw} do
      # Verify a synthetic fdn corpus with a newly matched token fails Foundations invariance.
      fake_fdn = %{
        "cards" => Map.get(fdn_raw, "cards", []),
        "tokens" => [
          %{
            "name" => "Ghost",
            "oracle_id" => "fake-tok-1",
            "type_line" => "Token Creature — Spirit",
            "power" => "1",
            "toughness" => "1",
            "lines" => ["This token can't be blocked by artifact enchantment creatures."]
          }
        ]
      }

      tmp = tmp_dir!("dry_run_fdn_token")
      prop = Path.join(tmp, "unblockable_tok.yaml")

      File.write!(prop, """
      abilities:
        - id: "static_self_cant_be_blocked_by_artifact_enchantment"
          kind: "static"
          pattern: "{SELF} can't be blocked by artifact enchantment creatures."
          ir:
            kind: "static"
            filter: "self"
            modifications:
              - ["rule", ["cant_be_blocked_by", ["and", [["type", "artifact"], ["type", "enchantment"], ["type", "creature"]]]]]
            source_zones: ["battlefield"]
      """)

      {:ok, res} = DryRun.run(prop, fdn_pool, fdn: fake_fdn)
      refute res.foundations_ok?
      refute res.ok?
      assert [%{kind: :token, name: "Ghost"}] = res.foundations_changes
    end

    test "F1: DryRun fails on overlapping proposed subjects (both direct and slotted-pool overlaps) and breaks to previously compiling cards",
         %{fdn_raw: fdn_raw} do
      tmp = tmp_dir!("dry_run_f1_subjects")

      # 1. Direct overlap: "target frosted Goblin" vs "target frosted {st:creature_type}" (non-grammar flat overlap).
      direct_prop = Path.join(tmp, "direct_subj.yaml")

      File.write!(direct_prop, """
      subjects:
        - id: "target_frosted_goblin_obj"
          domain: "object"
          damageable: true
          pattern: "target frosted Goblin"
          ir: ["target_spec", ["and", ["permanent", ["supertype", "snow"], ["subtype", "Goblin"]]]]
        - id: "target_frosted_creature_type_obj"
          domain: "object"
          damageable: true
          pattern: "target frosted {st:creature_type}"
          ir: ["target_spec", ["and", ["permanent", ["supertype", "snow"], ["subtype", "$st"]]]]
      """)

      goblin_pool = %CardPool{
        name: :vintage,
        source_files: [],
        cards: [
          %{
            "oracle_id" => "v-goblin-kill",
            "name" => "Goblin Removal",
            "layout" => "normal",
            "mana_cost" => "{B}",
            "type_line" => "Instant",
            "oracle_text" => "Destroy target frosted Goblin."
          }
        ],
        stats: %{
          vintage_legal_or_restricted: 1,
          excluded_un_cards: 0,
          missing_from_default_cards: 0,
          total: 1
        }
      }

      {:ok, direct_res} = DryRun.run(direct_prop, goblin_pool, fdn: fdn_raw)
      refute direct_res.ok?
      assert Enum.any?(direct_res.check_errors, &match?({:ambiguous_subject, _}, &1))

      # 2. Subtle slotted overlap that passes static sample check (sample color="white",
      # sample creature_type="Elf") but collides on "target frosted red Goblin" in a non-Foundations card
      # AND breaks a previously compiling card!
      slotted_prop = Path.join(tmp, "slotted_subj.yaml")

      File.write!(slotted_prop, """
      subjects:
        - id: "target_frosted_color_goblin"
          domain: "object"
          damageable: true
          pattern: "target frosted {c:color} Goblin"
          ir: ["target_spec", ["and", ["permanent", ["supertype", "snow"], ["color", "$c"], ["subtype", "Goblin"]]]]
        - id: "target_frosted_red_creature_type"
          domain: "object"
          damageable: true
          pattern: "target frosted red {st:creature_type}"
          ir: ["target_spec", ["and", ["permanent", ["supertype", "snow"], ["color", "red"], ["subtype", "$st"]]]]
        - id: "target_creature_clash"
          domain: "object"
          damageable: true
          pattern: "target frosted green {st:creature_type}"
          ir: ["target_spec", ["and", ["permanent", ["supertype", "snow"], ["color", "green"], ["subtype", "$st"]]]]
      """)

      slotted_pool = %CardPool{
        name: :vintage,
        source_files: [],
        cards: [
          %{
            "oracle_id" => "v-red-goblin",
            "name" => "Red Goblin Snipe",
            "layout" => "normal",
            "mana_cost" => "{W}",
            "type_line" => "Instant",
            "oracle_text" => "Destroy target frosted red Goblin."
          }
        ],
        stats: %{
          vintage_legal_or_restricted: 1,
          excluded_un_cards: 0,
          missing_from_default_cards: 0,
          total: 1
        }
      }

      {:ok, slotted_res} = DryRun.run(slotted_prop, slotted_pool, fdn: fdn_raw)
      refute slotted_res.ok?
      assert slotted_res.check_errors == []

      assert Enum.any?(slotted_res.pool_ambiguity_errors, fn
               {:ambiguous_subject,
                {:card, "Red Goblin Snipe", 1, "Destroy target frosted red Goblin.",
                 "target frosted red Goblin", _ids}} ->
                 true

               _ ->
                 false
             end)

      # 3. Breaking a previously compiling non-Foundations card: under base_lib the reflexive
      # trigger card compiles; proposing a shadowing clause for "You gain 9 life." passes
      # Foundations check_all, breaks compilation (no_longer_compiling), AND triggers
      # pool_ambiguity_errors, naming both the card and the broken ability.
      break_prop = Path.join(tmp, "break_compiling.yaml")

      File.write!(break_prop, """
      clauses:
        - id: "shadow_gain_nine_life_break"
          pattern: "You gain 9 life."
          ir: ["change_life", "gain", "controller", 9]
      """)

      compiling_pool = %CardPool{
        name: :vintage,
        source_files: [],
        cards: [
          %{
            "oracle_id" => "v-reflex-compiling",
            "name" => "Reflexive Healer",
            "layout" => "normal",
            "mana_cost" => "{2}{W}",
            "type_line" => "Creature — Cleric",
            "power" => "2",
            "toughness" => "2",
            "oracle_text" =>
              "When Reflexive Healer enters, you may pay {X}. When you do, you gain 9 life."
          }
        ],
        stats: %{
          vintage_legal_or_restricted: 1,
          excluded_un_cards: 0,
          missing_from_default_cards: 0,
          total: 1
        }
      }

      {:ok, break_res} = DryRun.run(break_prop, compiling_pool, fdn: fdn_raw)
      refute break_res.ok?
      assert break_res.check_errors == []

      assert [
               %{
                 name: "Reflexive Healer",
                 kind: :no_longer_compiling,
                 broken_abilities: [
                   %{
                     line: 1,
                     normalized:
                       "When {SELF} enters, you may pay {X}. When you do, you gain 9 life."
                   }
                 ]
               }
             ] = break_res.no_longer_compiling

      formatted_break = DryRun.format(break_res)
      assert String.contains?(formatted_break, "Reflexive Healer")

      assert String.contains?(
               formatted_break,
               "When {SELF} enters, you may pay {X}. When you do, you gain 9 life."
             )
    end

    test "F1: DryRun catches a second reflexive/delayed inner body in a modal ability and derives new inner-body markers from the merged library",
         %{fdn_raw: fdn_raw} do
      tmp = tmp_dir!("dry_run_f1_inner")

      # 1. Second occurrence in a modal ability: bullet 1 is unambiguous, bullet 2 has an
      # ambiguous reflexive body ("When you do, you gain 9 life."). Previously Regex.run only
      # checked bullet 1 and passed!
      modal_prop = Path.join(tmp, "modal_reflexive.yaml")

      File.write!(modal_prop, """
      clauses:
        - id: "shadow_gain_nine_life_modal"
          pattern: "You gain 9 life."
          ir: ["change_life", "gain", "controller", 9]
      """)

      modal_pool = %CardPool{
        name: :vintage,
        source_files: [],
        cards: [
          %{
            "oracle_id" => "v-modal-reflex",
            "name" => "Modal Reflexive Test",
            "layout" => "normal",
            "mana_cost" => "{3}{W}",
            "type_line" => "Sorcery",
            "oracle_text" =>
              "Choose one —\n• You may pay {X}. When you do, draw a card.\n• You may pay {X}. When you do, you gain 9 life."
          }
        ],
        stats: %{
          vintage_legal_or_restricted: 1,
          excluded_un_cards: 0,
          missing_from_default_cards: 0,
          total: 1
        }
      }

      {:ok, modal_res} = DryRun.run(modal_prop, modal_pool, fdn: fdn_raw)
      refute modal_res.ok?
      assert modal_res.check_errors == []

      assert Enum.any?(modal_res.pool_ambiguity_errors, fn
               {:ambiguous_inner_match, {:card, "Modal Reflexive Test", 1, "you gain 9 life.", _}} ->
                 true

               _ ->
                 false
             end)

      # 2. Brand-new delayed trigger phrasing NOT in any hardcoded list:
      # "At the beginning of the next end step, {body:delayed_body}" + overlapping body clause.
      new_delayed_prop = Path.join(tmp, "new_delayed.yaml")

      File.write!(new_delayed_prop, """
      clauses:
        - id: "new_delayed_phrasing_clause"
          pattern: "At the beginning of the next end step, {body:delayed_body}"
          ir: ["create_delayed_trigger", {"event": "cast_spell", "filter": "any", "body": "$body", "expires": "end_of_turn"}]
        - id: "shadow_gain_nine_life_delayed"
          pattern: "You gain 9 life."
          ir: ["change_life", "gain", "controller", 9]
      """)

      new_delayed_pool = %CardPool{
        name: :vintage,
        source_files: [],
        cards: [
          %{
            "oracle_id" => "v-new-delayed",
            "name" => "New Delayed Phrasing Card",
            "layout" => "normal",
            "mana_cost" => "{2}{W}",
            "type_line" => "Instant",
            "oracle_text" =>
              "Unsupported opening sentence. At the beginning of the next end step, you gain 9 life."
          }
        ],
        stats: %{
          vintage_legal_or_restricted: 1,
          excluded_un_cards: 0,
          missing_from_default_cards: 0,
          total: 1
        }
      }

      {:ok, delayed_res} = DryRun.run(new_delayed_prop, new_delayed_pool, fdn: fdn_raw)
      refute delayed_res.ok?
      assert delayed_res.check_errors == []

      assert Enum.any?(delayed_res.pool_ambiguity_errors, fn
               {:ambiguous_inner_match,
                {:card, "New Delayed Phrasing Card", 1, "you gain 9 life.", _}} ->
                 true

               _ ->
                 false
             end)

      # 3. Lowercase-initial delayed lead-in after a comma on an unmatched card (Finding 4).
      lc_delayed_pool = %CardPool{
        name: :vintage,
        source_files: [],
        cards: [
          %{
            "oracle_id" => "v-lc-delayed",
            "name" => "Lowercase Delayed",
            "layout" => "normal",
            "mana_cost" => "{2}{W}",
            "type_line" => "Creature — Spirit",
            "power" => "2",
            "toughness" => "2",
            "oracle_text" =>
              "When Lowercase Delayed enters, unsupported thing, at the beginning of the next end step, you gain 9 life."
          }
        ],
        stats: %{
          vintage_legal_or_restricted: 1,
          excluded_un_cards: 0,
          missing_from_default_cards: 0,
          total: 1
        }
      }

      {:ok, lc_delayed_res} = DryRun.run(new_delayed_prop, lc_delayed_pool, fdn: fdn_raw)
      refute lc_delayed_res.ok?
      assert lc_delayed_res.check_errors == []

      assert Enum.any?(lc_delayed_res.pool_ambiguity_errors, fn
               {:ambiguous_inner_match, {:card, "Lowercase Delayed", 1, "you gain 9 life.", _}} ->
                 true

               _ ->
                 false
             end)
    end

    test "DryRun catches proposed-keyword subject overlap and cross-domain :damage union overlap",
         %{fdn_raw: fdn_raw} do
      tmp = tmp_dir!("dry_run_kw_and_damage")

      # Finding 2: proposed keyword "soaring" + overlapping {kw:keyword} subject (using non-grammar "frosted" prefix).
      kw_prop = Path.join(tmp, "kw_overlap.yaml")

      File.write!(kw_prop, """
      keywords:
        - text: "soaring"
          atom: "flying"
          cr: "702.9"
      subjects:
        - id: "target_frosted_creature_with_soaring"
          domain: "object"
          damageable: true
          pattern: "target frosted creature with soaring"
          ir: ["target_spec", ["and", ["permanent", ["supertype", "snow"], ["type", "creature"], ["keyword", "flying"]]]]
        - id: "target_frosted_creature_with_kw"
          domain: "object"
          damageable: true
          pattern: "target frosted creature with {kw:keyword}"
          ir: ["target_spec", ["and", ["permanent", ["supertype", "snow"], ["type", "creature"], ["keyword", "$kw"]]]]
      """)

      kw_pool = %CardPool{
        name: :vintage,
        source_files: [],
        cards: [
          %{
            "oracle_id" => "v-soaring",
            "name" => "Soaring Unmatched",
            "layout" => "normal",
            "mana_cost" => "{1}{U}",
            "type_line" => "Instant",
            "oracle_text" => "Frob target frosted creature with soaring."
          }
        ],
        stats: %{
          vintage_legal_or_restricted: 1,
          excluded_un_cards: 0,
          missing_from_default_cards: 0,
          total: 1
        }
      }

      {:ok, kw_res} = DryRun.run(kw_prop, kw_pool, fdn: fdn_raw)
      refute kw_res.ok?
      assert Enum.any?(kw_res.check_errors, &match?({:ambiguous_subject, _}, &1))

      # Finding 3 (static): cross-domain :damage union overlap (mass_creature vs object, both damageable).
      dmg_static_prop = Path.join(tmp, "dmg_static_overlap.yaml")

      File.write!(dmg_static_prop, """
      subjects:
        - id: "each_frosted_creature_mass"
          domain: "mass_creature"
          damageable: true
          pattern: "each frosted creature"
          ir: ["objects_in", "battlefield", ["and", ["permanent", ["supertype", "snow"], ["type", "creature"]]]]
        - id: "each_frosted_creature_obj"
          domain: "object"
          damageable: true
          pattern: "each frosted creature"
          ir: ["objects_in", "battlefield", ["and", ["permanent", ["supertype", "snow"], ["type", "creature"]]]]
      """)

      dmg_pool = %CardPool{
        name: :vintage,
        source_files: [],
        cards: [
          %{
            "oracle_id" => "v-dmg-frosted",
            "name" => "Frost Blast",
            "layout" => "normal",
            "mana_cost" => "{2}{R}",
            "type_line" => "Sorcery",
            "oracle_text" => "Frob deals 3 damage to each frosted creature."
          }
        ],
        stats: %{
          vintage_legal_or_restricted: 1,
          excluded_un_cards: 0,
          missing_from_default_cards: 0,
          total: 1
        }
      }

      {:ok, dmg_static_res} = DryRun.run(dmg_static_prop, dmg_pool, fdn: fdn_raw)
      refute dmg_static_res.ok?

      assert Enum.any?(
               dmg_static_res.check_errors,
               &match?({:ambiguous_subject, {:damage, _, _, _}}, &1)
             )

      # Finding 3 (pool scan): slotted cross-domain :damage union overlap passing static samples
      # (sample color="white", creature_type="Elf") but colliding on "each frosted red Goblin" in the pool.
      dmg_pool_prop = Path.join(tmp, "dmg_pool_overlap.yaml")

      File.write!(dmg_pool_prop, """
      subjects:
        - id: "each_frosted_color_goblin_obj"
          domain: "object"
          damageable: true
          pattern: "each frosted {c:color} Goblin"
          ir: ["objects_in", "battlefield", ["and", ["permanent", ["supertype", "snow"], ["color", "$c"], ["subtype", "Goblin"]]]]
        - id: "each_frosted_red_subtype_mass"
          domain: "mass_creature"
          damageable: true
          pattern: "each frosted red {st:creature_type}"
          ir: ["objects_in", "battlefield", ["and", ["permanent", ["supertype", "snow"], ["color", "red"], ["subtype", "$st"]]]]
      """)

      dmg_slotted_pool = %CardPool{
        name: :vintage,
        source_files: [],
        cards: [
          %{
            "oracle_id" => "v-dmg-red-goblin",
            "name" => "Goblin Roast",
            "layout" => "normal",
            "mana_cost" => "{1}{R}",
            "type_line" => "Instant",
            "oracle_text" => "Frob deals 2 damage to each frosted red Goblin."
          }
        ],
        stats: %{
          vintage_legal_or_restricted: 1,
          excluded_un_cards: 0,
          missing_from_default_cards: 0,
          total: 1
        }
      }

      {:ok, dmg_pool_res} = DryRun.run(dmg_pool_prop, dmg_slotted_pool, fdn: fdn_raw)
      refute dmg_pool_res.ok?
      assert dmg_pool_res.check_errors == []

      assert Enum.any?(dmg_pool_res.pool_ambiguity_errors, fn
               {:ambiguous_subject,
                {:card, "Goblin Roast", 1, "Frob deals 2 damage to each frosted red Goblin.",
                 "each frosted red Goblin", _ids}} ->
                 true

               _ ->
                 false
             end)
    end
  end

  # --- Helpers ---

  defp collect_manifest_nodes(term), do: do_collect_nodes(term, MapSet.new())

  defp do_collect_nodes(map, acc) when is_map(map) do
    acc1 = MapSet.put(acc, map)
    Enum.reduce(map, acc1, fn {_k, v}, a -> do_collect_nodes(v, a) end)
  end

  defp do_collect_nodes(list, acc) when is_list(list) do
    acc1 = MapSet.put(acc, list)
    Enum.reduce(list, acc1, &do_collect_nodes/2)
  end

  defp do_collect_nodes(other, acc), do: MapSet.put(acc, other)

  defp normalize_table_for_manifest_check(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {to_string(k), inspect(v)} end)
  end

  defp normalize_table_for_manifest_check(list) when is_list(list) do
    Enum.map(list, fn
      a when is_atom(a) -> Atom.to_string(a)
      other -> other
    end)
  end

  defp normalize_table_for_manifest_check(other), do: other

  defp stringify_nested_manifest_map(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {to_string(k), stringify_nested_manifest_val(v)} end)
  end

  defp stringify_nested_manifest_val(v) when is_list(v),
    do: Enum.map(v, &stringify_nested_manifest_val/1)

  defp stringify_nested_manifest_val(v) when is_atom(v) and not is_boolean(v) and not is_nil(v),
    do: Atom.to_string(v)

  defp stringify_nested_manifest_val(v), do: v

  defp tmp_dir!(suffix) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "preme_batch_h_#{suffix}_#{System.unique_integer([:positive])}"
      )

    File.rm_rf!(dir)
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  defp write_jsonl!(path, records) do
    content = Enum.map(records, fn rec -> JSON.encode!(rec) <> "\n" end)
    File.write!(path, content)
  end
end
