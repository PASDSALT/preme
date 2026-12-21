defmodule Preme.BatchKOracleTest do
  use ExUnit.Case, async: true

  alias Mix.Tasks.Preme.Oracle, as: OracleTask
  alias Preme.CardDefinition
  alias Preme.CardLoader
  alias Preme.CardStore
  alias Preme.Deck
  alias Preme.Deck.Pool
  alias Preme.Oracle.Preflight
  alias Preme.Oracle.Runner
  alias Preme.Oracle.Setup
  alias Preme.Oracle.TokenIndex
  alias Preme.Templates
  alias Preme.Templates.Baseline
  alias Preme.Templates.Fingerprint

  setup_all do
    store = Preme.TestCardStore.default!()
    lib = Templates.load!()
    {:ok, tidx} = TokenIndex.load_default()
    {:ok, baseline} = Baseline.read()
    {:ok, store: store, lib: lib, tidx: tidx, baseline: baseline}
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

  describe "TokenIndex pool support and Foundations deck pool (Item 1)" do
    test "from_pool/2 resolves non-Foundations pool card tokens, keeps ambiguity errors, and preserves Foundations-only card_oracle_ids",
         %{store: store} do
      {:ok, storm_crow} = CardStore.fetch_by_name(store, "Storm Crow")
      {:ok, bear_cub} = CardStore.fetch_by_name(store, "Bear Cub")
      {:ok, plains} = CardStore.fetch_by_name(store, "Plains")

      tok_a =
        CardLoader.parse_card(%{
          "oracle_id" => "tok-wurm-dt",
          "name" => "Wurm",
          "layout" => "token",
          "type_line" => "Token Artifact Creature — Wurm",
          "colors" => [],
          "power" => "3",
          "toughness" => "3",
          "oracle_text" => "Deathtouch"
        })

      tok_b =
        CardLoader.parse_card(%{
          "oracle_id" => "tok-wurm-ll",
          "name" => "Wurm",
          "layout" => "token",
          "type_line" => "Token Artifact Creature — Wurm",
          "colors" => [],
          "power" => "3",
          "toughness" => "3",
          "oracle_text" => "Lifelink"
        })

      tok_bird =
        CardLoader.parse_card(%{
          "oracle_id" => "tok-bird-1",
          "name" => "Bird",
          "layout" => "token",
          "type_line" => "Token Creature — Bird",
          "colors" => ["U"],
          "power" => "1",
          "toughness" => "1",
          "oracle_text" => "Flying"
        })

      local_store =
        store
        |> CardStore.put(tok_a)
        |> CardStore.put(tok_b)
        |> CardStore.put(tok_bird)

      pool = %{
        "scope" => "vintage",
        "cards" => [
          %{
            "name" => "Bear Cub",
            "oracle_id" => bear_cub.oracle_id,
            "in_fdn" => true,
            "makes_tokens" => []
          },
          %{
            "name" => "Plains",
            "oracle_id" => plains.oracle_id,
            "in_fdn" => true,
            "makes_tokens" => []
          },
          %{
            "name" => "Storm Crow",
            "oracle_id" => storm_crow.oracle_id,
            "in_fdn" => false,
            "makes_tokens" => ["tok-bird-1"]
          },
          %{
            "name" => "Dual Wurm Maker",
            "oracle_id" => "maker-wurm",
            "in_fdn" => false,
            "makes_tokens" => ["tok-wurm-dt", "tok-wurm-ll"]
          },
          %{
            "name" => "Mixed Maker",
            "oracle_id" => "maker-mixed",
            "in_fdn" => false,
            "makes_tokens" => ["tok-bird-1", "tok-wurm-dt"]
          }
        ],
        "tokens" => [
          %{
            "oracle_id" => "tok-bird-1",
            "name" => "Bird",
            "type_line" => "Token Creature — Bird"
          },
          %{
            "oracle_id" => "tok-wurm-dt",
            "name" => "Wurm",
            "type_line" => "Token Artifact Creature — Wurm"
          },
          %{
            "oracle_id" => "tok-wurm-ll",
            "name" => "Wurm",
            "type_line" => "Token Artifact Creature — Wurm"
          }
        ]
      }

      fdn = %{
        "cards" => [
          %{"name" => "Bear Cub", "oracle_id" => bear_cub.oracle_id},
          %{"name" => "Plains", "oracle_id" => plains.oracle_id}
        ],
        "tokens" => []
      }

      idx = TokenIndex.from_pool(pool, fdn)
      assert Enum.sort(idx.card_oracle_ids) == Enum.sort([bear_cub.oracle_id, plains.oracle_id])

      # Single-token non-Foundations pool card resolves cleanly
      assert {:ok, %CardDefinition{oracle_id: "tok-bird-1"}} =
               TokenIndex.resolve(idx, local_store, "Storm Crow")

      # Multi-token maker requires token_name and disambiguates by name
      assert {:error, {:ambiguous_token_of, "Mixed Maker", ["tok-bird-1", "tok-wurm-dt"]}} =
               TokenIndex.resolve(idx, local_store, "Mixed Maker")

      assert {:ok, %CardDefinition{oracle_id: "tok-bird-1"}} =
               TokenIndex.resolve(idx, local_store, "Mixed Maker", "Bird")

      assert {:error, {:unknown_token_name, "Mixed Maker", "Goblin"}} =
               TokenIndex.resolve(idx, local_store, "Mixed Maker", "Goblin")

      # Same-name multi-token maker (like Wurmcoil Engine) still errors ambiguously
      assert {:error,
              {:ambiguous_token_name, "Dual Wurm Maker", "Wurm", ["tok-wurm-dt", "tok-wurm-ll"]}} =
               TokenIndex.resolve(idx, local_store, "Dual Wurm Maker", "Wurm")

      assert {:error, {:unknown_token_maker, "No Such Card"}} =
               TokenIndex.resolve(idx, local_store, "No Such Card")

      # Deck pool built from TokenIndex stays strictly Foundations-only (D14):
      # Storm Crow compiles in CardStore, yet is not_in_scope for Foundations decks.
      deck_pool = Pool.from_oracle_ids(local_store, idx.card_oracle_ids)
      assert Pool.member?(deck_pool, "Bear Cub")
      refute Pool.member?(deck_pool, "Storm Crow")

      assert {:error, [{:not_in_scope, ["Storm Crow"]}]} =
               Deck.validate([{"Storm Crow", 4}, {"Plains", 56}], deck_pool)
    end

    test "load_default/2 loads pool.json when present and respects require_pool?" do
      dir = tmp_dir!("preme_tidx_root")
      derived = Path.join([dir, "data", "derived"])
      File.mkdir_p!(derived)

      fdn = %{
        "cards" => [%{"name" => "Plains", "oracle_id" => "oid-plains", "makes_tokens" => []}],
        "tokens" => []
      }

      File.write!(Path.join(derived, "fdn.json"), JSON.encode!(fdn))

      assert {:ok, idx_fb} = TokenIndex.load_default(dir, require_pool?: false)
      assert idx_fb.card_oracle_ids == ["oid-plains"]
      assert idx_fb.by_maker == %{}

      assert {:error, {:pool_file_not_found, _}} = TokenIndex.load_default(dir)

      pool = %{
        "scope" => "vintage",
        "cards" => [
          %{
            "name" => "Plains",
            "oracle_id" => "oid-plains",
            "in_fdn" => true,
            "makes_tokens" => []
          },
          %{
            "name" => "Pool Maker",
            "oracle_id" => "oid-maker",
            "in_fdn" => false,
            "makes_tokens" => ["oid-tok"]
          }
        ],
        "tokens" => [
          %{"oracle_id" => "oid-tok", "name" => "Beast", "type_line" => "Token Creature — Beast"}
        ]
      }

      File.write!(Path.join(derived, "pool.json"), JSON.encode!(pool))

      assert {:ok, idx_pool} = TokenIndex.load_default(dir)
      assert idx_pool.card_oracle_ids == ["oid-plains"]
      assert idx_pool.by_maker == %{"Pool Maker" => ["oid-tok"]}
    end

    test "load_default() against real data/derived/pool.json resolves tokens, reports Wurmcoil Engine ambiguity, and rejects emblems and non-string token fields",
         %{store: store, tidx: tidx} do
      # Real Wurmcoil Engine has two distinct 3/3 Wurm tokens -> ambiguous_token_name
      assert {:error, {:ambiguous_token_name, "Wurmcoil Engine", "Wurm", [_, _]}} =
               TokenIndex.resolve(tidx, store, "Wurmcoil Engine", "Wurm")

      # Non-string token_of / token_name never raise FunctionClauseError
      assert {:error, {:invalid_token_of, 123}} = TokenIndex.resolve(tidx, store, 123, nil)

      assert {:error, {:invalid_token_name, "Cat Collector", 456}} =
               TokenIndex.resolve(tidx, store, "Cat Collector", 456)

      # Real Vivien Reid emblem rejected as token_of (CR 114) across Preflight, Setup, and Runner
      emblem_scen = %{
        "id" => "vivien-emblem-as-token",
        "setup" => %{
          "alice" => %{"battlefield" => [%{"e" => %{"token_of" => "Vivien Reid"}}]}
        },
        "steps" => [%{"expect" => %{"e" => %{"zone" => "battlefield"}}}]
      }

      assert {:fail, msg} = Preflight.check(emblem_scen, store, tidx)
      assert String.contains?(msg, "emblem")
      assert String.contains?(msg, "CR 114")

      assert {:error, {:emblem_as_token, "Vivien Reid Emblem"}} =
               Setup.build(emblem_scen, store, tidx)

      res_emb = Runner.run_scenario(emblem_scen, "fixture.yaml", store, tidx)
      assert res_emb.status == :fail
      assert String.contains?(res_emb.reason, "emblem")

      # Token+emblem maker (Kaito, Cunning Infiltrator): emblem rejected, Ninja token accepted
      kaito_emblem_scen = %{
        "id" => "kaito-emblem-as-token",
        "setup" => %{
          "alice" => %{
            "battlefield" => [
              %{
                "e" => %{
                  "token_of" => "Kaito, Cunning Infiltrator",
                  "token_name" => "Kaito, Cunning Infiltrator Emblem"
                }
              }
            ]
          }
        },
        "steps" => []
      }

      assert {:fail, k_msg} = Preflight.check(kaito_emblem_scen, store, tidx)
      assert String.contains?(k_msg, "emblem")

      kaito_ninja_scen = %{
        "id" => "kaito-ninja-token",
        "setup" => %{
          "alice" => %{
            "battlefield" => [
              %{
                "n" => %{
                  "token_of" => "Kaito, Cunning Infiltrator",
                  "token_name" => "Ninja"
                }
              }
            ]
          }
        },
        "steps" => [%{"expect" => %{"n" => %{"zone" => "battlefield", "token" => true}}}]
      }

      assert :ok = Preflight.check(kaito_ninja_scen, store, tidx)
      assert %{status: :pass} = Runner.run_scenario(kaito_ninja_scen, "fixture.yaml", store, tidx)

      # Token with BOTH unsupported setup opt (shield counter) AND ambiguous/uncompiled token_of
      # must fail (never return :blocked)
      combo_scen = %{
        "id" => "token-ambiguous-with-unsupported-opt",
        "setup" => %{
          "alice" => %{
            "battlefield" => [
              %{
                "w" => %{
                  "token_of" => "Wurmcoil Engine",
                  "token_name" => "Wurm",
                  "counters" => %{"shield" => 1}
                }
              }
            ]
          }
        },
        "steps" => []
      }

      assert {:fail, combo_msg} = Preflight.check(combo_scen, store, tidx)
      assert String.contains?(combo_msg, "Wurmcoil Engine")

      # Non-string token_of / token_name fail cleanly in Preflight and Runner without raising
      non_str_maker = %{
        "id" => "non-str-maker",
        "setup" => %{"alice" => %{"battlefield" => [%{"t" => %{"token_of" => 123}}]}},
        "steps" => []
      }

      assert {:fail, ns_msg} = Preflight.check(non_str_maker, store, tidx)
      assert String.contains?(ns_msg, "non-string token_of")
      assert %{status: :fail} = Runner.run_scenario(non_str_maker, "fixture.yaml", store, tidx)

      non_str_tname = %{
        "id" => "non-str-tname",
        "setup" => %{
          "alice" => %{
            "battlefield" => [
              %{"t" => %{"token_of" => "Cat Collector", "token_name" => 456}}
            ]
          }
        },
        "steps" => []
      }

      assert {:fail, nst_msg} = Preflight.check(non_str_tname, store, tidx)
      assert String.contains?(nst_msg, "non-string token_name")
      assert %{status: :fail} = Runner.run_scenario(non_str_tname, "fixture.yaml", store, tidx)

      # Non-string card fails cleanly in Preflight without raising FunctionClauseError
      for bad_entry <- [%{"card" => 123}, %{"c" => %{"card" => 123}}] do
        non_str_card = %{
          "id" => "non-str-card",
          "setup" => %{"alice" => %{"hand" => [bad_entry]}},
          "steps" => []
        }

        assert {:fail, nsc_msg} = Preflight.check(non_str_card, store, tidx)
        assert String.contains?(nsc_msg, "non-string card")
        assert %{status: :fail} = Runner.run_scenario(non_str_card, "fixture.yaml", store, tidx)
      end
    end
  end

  describe "uncompiled cards and tokens in setup fail loudly (Item 1)" do
    test "Preflight and Runner fail (not block or crash) on uncompiled normal, unsupported-layout, unknown cards, and uncompiled/ambiguous tokens",
         %{store: store, tidx: tidx} do
      uncompiled_normal =
        Enum.find(Map.values(store.by_name), fn d ->
          d.layout == "normal" and not d.supported? and
            match?({:unmatched_ability, _, _}, d.unsupported_reason)
        end)

      assert uncompiled_normal != nil

      unsupported_layout =
        Enum.find(Map.values(store.by_oracle_id), fn d ->
          d.layout not in ["normal", "token", "emblem"] and not d.supported?
        end)

      assert unsupported_layout != nil

      for name <- [
            uncompiled_normal.name,
            unsupported_layout.name,
            "Definitely Not A Real Card XYZ"
          ] do
        scen = %{
          "id" => "uncompiled-setup",
          "setup" => %{"alice" => %{"hand" => [%{"c" => name}]}},
          "steps" => []
        }

        assert {:fail, msg} = Preflight.check(scen, store, tidx)
        assert String.contains?(msg, name)

        res = Runner.run_scenario(scen, "fixture.yaml", store, tidx)
        assert res.status == :fail
        assert String.contains?(res.reason, name)
      end

      # Uncompiled token and unknown token_of maker also fail naming the maker
      bad_tok = %CardDefinition{
        oracle_id: "tok-bad-1",
        name: "Weird Token",
        layout: "token",
        supported?: false,
        unsupported_reason: {:unmatched_ability, 1, "Banding"}
      }

      local_store = CardStore.put(store, bad_tok)

      local_tidx = %{
        by_maker: %{"Weird Maker" => ["tok-bad-1"]},
        token_meta: %{"tok-bad-1" => %{name: "Weird", type_line: "Token Creature — Weird"}},
        card_oracle_ids: tidx.card_oracle_ids
      }

      tok_scen = %{
        "id" => "uncompiled-token",
        "setup" => %{"alice" => %{"battlefield" => [%{"t" => %{"token_of" => "Weird Maker"}}]}},
        "steps" => []
      }

      res_tok = Runner.run_scenario(tok_scen, "fixture.yaml", local_store, local_tidx)
      assert res_tok.status == :fail
      assert String.contains?(res_tok.reason, "Weird Maker")

      unknown_maker_scen = %{
        "id" => "unknown-maker",
        "setup" => %{"alice" => %{"battlefield" => [%{"t" => %{"token_of" => "No Such Maker"}}]}},
        "steps" => []
      }

      res_unk = Runner.run_scenario(unknown_maker_scen, "fixture.yaml", store, tidx)
      assert res_unk.status == :fail
      assert String.contains?(res_unk.reason, "No Such Maker")

      # Direct Setup.build defense-in-depth refuses uncompiled cards AND uncompiled filler Plains
      direct_scen = %{
        "setup" => %{"alice" => %{"hand" => [%{"c" => uncompiled_normal.name}], "filler" => 0}},
        "steps" => []
      }

      assert {:error, {:unsupported_card, name, _}} = Setup.build(direct_scen, store, tidx)
      assert name == uncompiled_normal.name

      bad_plains = %CardDefinition{
        oracle_id: "bad-plains",
        name: "Plains",
        layout: "normal",
        supertypes: [:basic],
        types: [:land],
        subtypes: ["Plains"],
        stripped_text: "",
        supported?: false,
        unsupported_reason: :synthetic_failure
      }

      bad_filler_store = CardStore.new([bad_plains])

      assert {:error, {:unsupported_card, "Plains", :synthetic_failure}} =
               Setup.build(%{"setup" => %{"alice" => %{"filler" => 1}}}, bad_filler_store, tidx)
    end
  end

  describe "Runner template files (scenarios/templates/*.yaml, Item 2)" do
    test "passes for own, wrapped, subject, and nested template IDs (including modal bullet lines) and is discovered under oracle/scenarios/templates",
         %{store: store, tidx: tidx, lib: lib, baseline: baseline} do
      dir = tmp_dir!("preme_tpl_runner_pass")

      # 1. Own ID + subject ID + wrapped (may:) ID + nested ID (emblem on Vivien Reid or modal on Abrade)
      write_yaml!(dir, "oracle/scenarios/templates/sample-family.yaml", """
      family: sample-family
      templates:
        draw_card_singular:
          pattern: "Draw a card."
        subj_head_creature:
          pattern: "creature / creatures"
        search_library_top_reveal:
          pattern: "#{Preme.TestText.line!(:basic_land_search) |> String.slice(35, 92)}"
        deal_damage:
          pattern: "{SELF} deals {amount:pos_number} damage to {target:damage_subject}."
      scenarios:
        - id: own-clause-draw
          template: draw_card_singular
          intent: Divination/Opt-like card uses draw_card_singular.
          cites: { card: Opt, lines: [2] }
          setup:
            alice:
              hand:
                - opt: Opt
              battlefield:
                - i1: Island
          steps:
            - expect: { priority: alice }
        - id: subject-id-target-creature
          template: subj_head_creature
          intent: Giant Growth uses subj_head_creature as a subject template ID.
          cites: { card: Giant Growth, lines: [1] }
          setup:
            alice:
              hand:
                - gg: Giant Growth
          steps:
            - expect: { priority: alice }
        - id: wrapped-may-clause
          template: search_library_top_reveal
          intent: "Campus Guide uses search_library_top_reveal under may: wrapper."
          cites: { card: Campus Guide, lines: [1] }
          setup:
            alice:
              hand:
                - cg: Campus Guide
          steps:
            - expect: { priority: alice }
        - id: modal-bullet-line
          template: deal_damage
          intent: Abrade bullet line 2 cites inside modal group starting at line 1.
          cites: { card: Abrade, lines: [2] }
          setup:
            alice:
              hand:
                - ab: Abrade
          steps:
            - expect: { priority: alice }
      """)

      assert {:ok, results} =
               Runner.run([],
                 root: dir,
                 card_store: store,
                 token_index: tidx,
                 library: lib,
                 baseline: baseline,
                 max_concurrency: 1
               )

      assert length(results) == 4
      assert Enum.all?(results, &(&1.status == :pass))
    end

    test "passes when template is matched as a nested_template_id (Vivien Reid emblem)",
         %{store: store, tidx: tidx, lib: lib, baseline: baseline} do
      dir = tmp_dir!("preme_tpl_nested")

      path =
        write_yaml!(dir, "nested.yaml", """
        family: nested
        templates:
          static_plural_pt_keywords:
            pattern: "{who:static_plural} get {pt:pt_mod} and have {kws:keyword_list}."
        scenarios:
          - id: vivien-emblem-nested
            template: static_plural_pt_keywords
            intent: Vivien Reid line 3 uses static_plural_pt_keywords as a nested template ID.
            cites: { card: Vivien Reid, lines: [3] }
            setup:
              alice:
                battlefield:
                  - vr: Vivien Reid
            steps:
              - expect: { priority: alice }
        """)

      assert {:ok, [res]} =
               Runner.run([path],
                 root: dir,
                 card_store: store,
                 token_index: tidx,
                 library: lib,
                 baseline: baseline,
                 max_concurrency: 1
               )

      assert res.status == :pass
    end

    test "fails when card does not use template (reporting used IDs), line out of range, cites.card absent from setup, uncovered header, or blocked with bad provenance",
         %{store: store, tidx: tidx, lib: lib, baseline: baseline} do
      dir = tmp_dir!("preme_tpl_runner_fail")

      path =
        write_yaml!(dir, "bad-family.yaml", """
        family: bad-family
        templates:
          draw_card_singular:
            pattern: "Draw a card."
          uncovered_tmpl:
            pattern: "Unused."
        scenarios:
          - id: wrong-template-for-card
            template: draw_card_singular
            intent: Giant Growth does not use draw_card_singular.
            cites: { card: Giant Growth, lines: [1] }
            setup:
              alice:
                hand:
                  - gg: Giant Growth
            steps:
              - expect: { priority: alice }
          - id: out-of-range-line
            template: draw_card_singular
            intent: Opt has 2 lines, not 99.
            cites: { card: Opt, lines: [2, 99] }
            setup:
              alice:
                hand:
                  - opt: Opt
            steps:
              - expect: { priority: alice }
          - id: card-not-in-setup
            template: draw_card_singular
            intent: Opt is cited but omitted from setup.
            cites: { card: Opt, lines: [2] }
            setup:
              alice:
                hand:
                  - cub: Bear Cub
            steps:
              - expect: { priority: alice }
          - id: blocked-scenario-bad-provenance
            template: draw_card_singular
            intent: Blocked format construct must not mask invalid provenance.
            cites: { card: Giant Growth, lines: [1] }
            setup:
              alice:
                hand:
                  - gg: Giant Growth
            steps:
              - illegal: { cast: { card: gg, using: escape } }
        """)

      assert {:ok, results} =
               Runner.run([path],
                 root: dir,
                 card_store: store,
                 token_index: tidx,
                 library: lib,
                 baseline: baseline,
                 max_concurrency: 1
               )

      by_id = Map.new(results, &{&1.id, &1})

      assert by_id["<templates>"].status == :fail
      assert String.contains?(by_id["<templates>"].reason, "uncovered_tmpl")

      assert by_id["wrong-template-for-card"].status == :fail
      assert String.contains?(by_id["wrong-template-for-card"].reason, "draw_card_singular")
      assert String.contains?(by_id["wrong-template-for-card"].reason, "modify_pt_duration")

      assert by_id["out-of-range-line"].status == :fail
      assert String.contains?(by_id["out-of-range-line"].reason, "99")

      assert by_id["card-not-in-setup"].status == :fail
      assert String.contains?(by_id["card-not-in-setup"].reason, "does not appear in setup")

      assert by_id["blocked-scenario-bad-provenance"].status == :fail

      assert String.contains?(
               by_id["blocked-scenario-bad-provenance"].reason,
               "draw_card_singular"
             )

      # Finding #3: template file whose family does not match its filename fails <format>
      mismatch_path =
        write_yaml!(dir, "actual-name.yaml", """
        family: different-name
        templates:
          draw_card_singular:
            pattern: "Draw a card."
        scenarios:
          - id: s1
            template: draw_card_singular
            intent: Mismatched family name.
            cites: { card: Opt, lines: [2] }
            setup:
              alice:
                hand:
                  - opt: Opt
            steps: []
        """)

      assert {:ok, [res_mismatch]} =
               Runner.run([mismatch_path],
                 root: dir,
                 card_store: store,
                 token_index: tidx,
                 library: lib,
                 baseline: baseline,
                 max_concurrency: 1
               )

      assert res_mismatch.id == "<format>"
      assert res_mismatch.status == :fail
      assert String.contains?(res_mismatch.reason, "does not match file name")
    end

    test "enforces per-line provenance, directory dispatch, empty scenarios, and template headers",
         %{store: store, tidx: tidx, lib: lib, baseline: baseline} do
      dir = tmp_dir!("preme_tpl_audit_checks")

      uncompiled_normal =
        Enum.find(Map.values(store.by_name), fn d ->
          d.layout == "normal" and not d.supported? and
            match?({:unmatched_ability, _, _}, d.unsupported_reason)
        end)

      # 1. Per-line provenance: Opt line 1 is scry (not draw_card_singular); Abrade line 1 is modal_spell,
      # line 2 is deal_damage (not destroy_permanent), line 3 is destroy_permanent.
      per_line_path =
        write_yaml!(dir, "oracle/scenarios/templates/per-line.yaml", """
        family: per-line
        templates:
          draw_card_singular:
            pattern: "Draw a card."
          modal_spell:
            pattern: "Choose one —"
          destroy_permanent:
            pattern: "Destroy {target:object_subject}."
        scenarios:
          - id: opt-wrong-line
            template: draw_card_singular
            intent: Opt line 1 is Scry 1, not Draw a card.
            cites: { card: Opt, lines: [1] }
            setup:
              alice:
                hand:
                  - opt: Opt
            steps:
              - expect: { priority: alice }
          - id: abrade-wrong-bullet
            template: destroy_permanent
            intent: Abrade line 2 is damage bullet, not destroy artifact bullet.
            cites: { card: Abrade, lines: [2] }
            setup:
              alice:
                hand:
                  - ab: Abrade
            steps:
              - expect: { priority: alice }
          - id: abrade-header-only-for-bullet-template
            template: destroy_permanent
            intent: Abrade line 1 is only the modal header, not destroy_permanent.
            cites: { card: Abrade, lines: [1] }
            setup:
              alice:
                hand:
                  - ab: Abrade
            steps:
              - expect: { priority: alice }
          - id: abrade-header-for-modal-spell
            template: modal_spell
            intent: Abrade line 1 uses modal_spell.
            cites: { card: Abrade, lines: [1] }
            setup:
              alice:
                hand:
                  - ab: Abrade
            steps:
              - expect: { priority: alice }
          - id: abrade-right-bullet
            template: destroy_permanent
            intent: Abrade line 3 uses destroy_permanent.
            cites: { card: Abrade, lines: [3] }
            setup:
              alice:
                hand:
                  - ab: Abrade
            steps:
              - expect: { priority: alice }
          - id: uncompiled-cites-card
            template: draw_card_singular
            intent: Uncompiled cites.card fails provenance.
            cites: { card: #{JSON.encode!(uncompiled_normal.name)}, lines: [1] }
            setup:
              alice:
                hand:
                  - u: #{JSON.encode!(uncompiled_normal.name)}
            steps: []
        """)

      assert {:ok, results} =
               Runner.run([per_line_path],
                 root: dir,
                 card_store: store,
                 token_index: tidx,
                 library: lib,
                 baseline: baseline,
                 max_concurrency: 1
               )

      by_id = Map.new(results, &{&1.id, &1})

      assert by_id["opt-wrong-line"].status == :fail
      assert by_id["opt-wrong-line"].kind == :template_scenario
      assert String.contains?(by_id["opt-wrong-line"].reason, "draw_card_singular")

      assert by_id["abrade-wrong-bullet"].status == :fail
      assert String.contains?(by_id["abrade-wrong-bullet"].reason, "destroy_permanent")
      assert String.contains?(by_id["abrade-wrong-bullet"].reason, "deal_damage")

      assert by_id["abrade-header-only-for-bullet-template"].status == :fail

      assert String.contains?(
               by_id["abrade-header-only-for-bullet-template"].reason,
               "modal_spell"
             )

      assert by_id["abrade-header-for-modal-spell"].status == :pass
      assert by_id["abrade-right-bullet"].status == :pass
      assert by_id["uncompiled-cites-card"].status == :fail

      # 1b. cites.card appearing ONLY via token_of (unlabeled or labeled) must NOT pass setup check
      token_only_path =
        write_yaml!(dir, "oracle/scenarios/templates/token-only.yaml", """
        family: token-only
        templates:
          raid_token:
            pattern: "#{Preme.TestText.line!(:raid_token) |> String.slice(7, 101)}"
        scenarios:
          - id: token-of-unlabeled-only
            template: raid_token
            intent: Unlabeled token_of Searslicer Goblin does not put Searslicer Goblin in setup.
            cites: { card: Searslicer Goblin, lines: [1] }
            setup:
              alice:
                battlefield:
                  - { token_of: Searslicer Goblin }
            steps:
              - expect: { priority: alice }
          - id: token-of-labeled-only
            template: raid_token
            intent: Labeled token_of Searslicer Goblin does not put Searslicer Goblin in setup.
            cites: { card: Searslicer Goblin, lines: [1] }
            setup:
              alice:
                battlefield:
                  - gob: { token_of: Searslicer Goblin }
            steps:
              - expect: { priority: alice }
        """)

      assert {:ok, tok_only_results} =
               Runner.run([token_only_path],
                 root: dir,
                 card_store: store,
                 token_index: tidx,
                 library: lib,
                 baseline: baseline,
                 max_concurrency: 1
               )

      assert length(tok_only_results) == 2

      for res <- tok_only_results do
        assert res.status == :fail
        assert String.contains?(res.reason, "does not appear in setup")
      end

      # 2. Directory dispatch: file under scenarios/templates/ omitting family: MUST fail <format>
      no_family_path =
        write_yaml!(dir, "oracle/scenarios/templates/missing-family.yaml", """
        templates:
          nonexistent_tmpl:
            pattern: "Nope."
        scenarios:
          - id: bypass
            template: nonexistent_tmpl
            intent: Missing family should not bypass template checks.
            cites: { card: Giant Growth, lines: [99] }
            setup: {}
            steps:
              - expect: { priority: alice }
        """)

      assert {:ok, [res_no_fam]} =
               Runner.run([no_family_path],
                 root: dir,
                 card_store: store,
                 token_index: tidx,
                 library: lib,
                 baseline: baseline,
                 max_concurrency: 1
               )

      assert res_no_fam.id == "<format>"
      assert res_no_fam.kind == :template_scenario
      assert res_no_fam.status == :fail
      assert String.contains?(res_no_fam.reason, "family")

      # 3. Empty scenarios in template file AND in non-tiered file both fail <format>
      empty_tpl_path =
        write_yaml!(dir, "oracle/scenarios/templates/empty-scens.yaml", """
        family: empty-scens
        templates:
          draw_card_singular:
            pattern: "Draw a card."
        scenarios: []
        """)

      assert {:ok, [res_empty_tpl]} =
               Runner.run([empty_tpl_path],
                 root: dir,
                 card_store: store,
                 token_index: tidx,
                 library: lib,
                 baseline: baseline,
                 max_concurrency: 1
               )

      assert res_empty_tpl.id == "<format>"
      assert res_empty_tpl.status == :fail

      empty_core_path =
        write_yaml!(dir, "oracle/scenarios/core/empty-core.yaml", """
        topic: empty-core
        rules: ["100.1"]
        rulings: {}
        scenarios: []
        """)

      assert {:ok, [res_empty_core]} =
               Runner.run([empty_core_path],
                 root: dir,
                 card_store: store,
                 token_index: tidx,
                 library: lib,
                 baseline: baseline,
                 max_concurrency: 1
               )

      assert res_empty_core.id == "<format>"
      assert res_empty_core.status == :fail
      assert String.contains?(res_empty_core.reason, "empty scenarios")

      # 4. Template header validation: non-string key, null spec, missing pattern, extra key
      for {name, yaml_templates, expected_substr} <- [
            {"bad-key", "123:\n    pattern: \"Draw a card.\"",
             "non-string or empty template key"},
            {"null-spec", "draw_card_singular: null", "must be a map with pattern"},
            {"empty-pattern", "draw_card_singular:\n    pattern: \"\"",
             "pattern must be a non-empty string"},
            {"extra-key", "draw_card_singular:\n    pattern: \"Draw a card.\"\n    extra: 1",
             "unknown key(s) extra"}
          ] do
        p =
          write_yaml!(dir, "oracle/scenarios/templates/#{name}.yaml", """
          family: #{name}
          templates:
            #{yaml_templates}
          scenarios:
            - id: s1
              template: draw_card_singular
              intent: Bad header.
              cites: { card: Opt, lines: [2] }
              setup:
                alice:
                  hand: [Opt]
              steps: []
          """)

        assert {:ok, [res]} =
                 Runner.run([p],
                   root: dir,
                   card_store: store,
                   token_index: tidx,
                   library: lib,
                   baseline: baseline,
                   max_concurrency: 1
                 )

        assert res.id == "<format>"
        assert res.status == :fail
        assert String.contains?(res.reason, expected_substr)
      end
    end
  end

  describe "Runner tiered card files and baseline IR enforcement (Item 2)" do
    test "Tier 1 passes as 1 result when compiling and matching baseline, and fails on stale lines, Foundations card, non-empty scenarios, unmatched abilities, and baseline drift",
         %{store: store, tidx: tidx, lib: lib, baseline: baseline} do
      dir = tmp_dir!("preme_tier1_runner")
      {:ok, crow} = CardStore.fetch_by_name(store, "Storm Crow")
      {:ok, bear_cub} = CardStore.fetch_by_name(store, "Bear Cub")

      uncompiled =
        Enum.find(Map.values(store.by_name), fn d ->
          d.layout == "normal" and not d.supported? and
            match?({:unmatched_ability, _, _}, d.unsupported_reason)
        end)

      # 1. Valid Tier 1
      crow_lines_yaml =
        crow.oracle_text
        |> String.split(~r/\r?\n/, trim: true)
        |> Enum.map_join("\n", &"  - #{JSON.encode!(&1)}")

      pass_path =
        write_yaml!(dir, "storm-crow.yaml", """
        card: Storm Crow
        oracle_id: #{crow.oracle_id}
        tier: 1
        lines:
        #{crow_lines_yaml}
        rulings: {}
        """)

      assert {:ok, [res]} =
               Runner.run([pass_path],
                 root: dir,
                 card_store: store,
                 token_index: tidx,
                 library: lib,
                 baseline: baseline,
                 max_concurrency: 1
               )

      assert res.id == "<tier1>"
      assert res.status == :pass

      # 2. Baseline IR fingerprint mismatch fails naming the card
      bad_baseline =
        put_in(
          baseline,
          [:entries, crow.oracle_id, :ir_fingerprint],
          "sha256:00000000000000000000000000000000"
        )

      assert {:ok, [res_drift]} =
               Runner.run([pass_path],
                 root: dir,
                 card_store: store,
                 token_index: tidx,
                 library: lib,
                 baseline: bad_baseline,
                 max_concurrency: 1
               )

      assert res_drift.status == :fail
      assert String.contains?(res_drift.reason, "Storm Crow")
      assert String.contains?(res_drift.reason, "IR fingerprint differs from baseline")

      # 3. Missing baseline row fails naming the card
      empty_baseline = %{baseline | entries: %{}}

      assert {:ok, [res_miss]} =
               Runner.run([pass_path],
                 root: dir,
                 card_store: store,
                 token_index: tidx,
                 library: lib,
                 baseline: empty_baseline,
                 max_concurrency: 1
               )

      assert res_miss.status == :fail
      assert String.contains?(res_miss.reason, "Storm Crow")
      assert String.contains?(res_miss.reason, "has no row in baselines/pool_coverage.tsv")

      # 4. Stale lines fails
      stale_path =
        write_yaml!(dir, "storm-crow-stale.yaml", """
        card: Storm Crow
        oracle_id: #{crow.oracle_id}
        tier: 1
        lines:
          - "Reach"
        rulings: {}
        """)

      assert {:ok, [res_stale]} =
               Runner.run([stale_path],
                 root: dir,
                 card_store: store,
                 token_index: tidx,
                 library: lib,
                 baseline: baseline,
                 max_concurrency: 1
               )

      assert res_stale.status == :fail
      assert String.contains?(res_stale.reason, "stale or mismatched lines")

      # 5. Foundations card with tier fails
      fdn_tier_path =
        write_yaml!(dir, "bear-cub.yaml", """
        card: Bear Cub
        oracle_id: #{bear_cub.oracle_id}
        tier: 1
        lines: []
        rulings: {}
        """)

      assert {:ok, [res_fdn]} =
               Runner.run([fdn_tier_path],
                 root: dir,
                 card_store: store,
                 token_index: tidx,
                 library: lib,
                 baseline: baseline,
                 max_concurrency: 1
               )

      assert res_fdn.status == :fail
      assert String.contains?(res_fdn.reason, "Foundations card Bear Cub")

      # 6. Non-compiling card fails naming the card and unmatched abilities
      uncomp_lines =
        uncompiled.oracle_text
        |> String.split(~r/\r?\n/, trim: true)
        |> Enum.map_join("\n", &"  - #{JSON.encode!(&1)}")

      uncomp_path =
        write_yaml!(dir, "uncompiled.yaml", """
        card: #{JSON.encode!(uncompiled.name)}
        oracle_id: #{uncompiled.oracle_id}
        tier: 1
        lines:
        #{uncomp_lines}
        rulings: {}
        """)

      assert {:ok, [res_uncomp]} =
               Runner.run([uncomp_path],
                 root: dir,
                 card_store: store,
                 token_index: tidx,
                 library: lib,
                 baseline: baseline,
                 max_concurrency: 1
               )

      assert res_uncomp.status == :fail
      assert String.contains?(res_uncomp.reason, uncompiled.name)
      assert String.contains?(res_uncomp.reason, "unmatched abilities")

      # 7. Tier 1 with scenarios fails
      with_scen_path =
        write_yaml!(dir, "storm-crow-scens.yaml", """
        card: Storm Crow
        oracle_id: #{crow.oracle_id}
        tier: 1
        lines:
          - "Flying"
        rulings: {}
        scenarios:
          - id: bogus
            intent: Should not be here.
            cites: { lines: [1] }
            setup: {}
            steps: []
        """)

      assert {:ok, [res_scens]} =
               Runner.run([with_scen_path],
                 root: dir,
                 card_store: store,
                 token_index: tidx,
                 library: lib,
                 baseline: baseline,
                 max_concurrency: 1
               )

      assert res_scens.status == :fail
      assert String.contains?(res_scens.reason, "must not have scenarios")

      # 8. Finding #5: unsupported-layout card in Tier 1 reports :unsupported_layout (not stale lines)
      unsupported_layout =
        Enum.find(Map.values(store.by_oracle_id), fn d ->
          d.layout not in ["normal", "token", "emblem"] and not d.supported?
        end)

      layout_path =
        write_yaml!(dir, "unsupported-layout.yaml", """
        card: #{JSON.encode!(unsupported_layout.name)}
        oracle_id: #{unsupported_layout.oracle_id}
        tier: 1
        lines:
          - "Some front face line"
        rulings: {}
        """)

      assert {:ok, [res_layout]} =
               Runner.run([layout_path],
                 root: dir,
                 card_store: store,
                 token_index: tidx,
                 library: lib,
                 baseline: baseline,
                 max_concurrency: 1
               )

      assert res_layout.status == :fail
      assert String.contains?(res_layout.reason, "unsupported_layout")
      refute String.contains?(res_layout.reason, "stale or mismatched lines")

      # 9. Tier 1 rejects "tested" rulings and cards with own rulings (cards_sharing < 3)
      tested_t1_path =
        write_yaml!(dir, "storm-crow-tested-ruling.yaml", """
        card: Storm Crow
        oracle_id: #{crow.oracle_id}
        tier: 1
        lines:
          - "Flying"
        rulings:
          deadbeef: tested
        """)

      assert {:ok, [res_t1_tested]} =
               Runner.run([tested_t1_path],
                 root: dir,
                 card_store: store,
                 token_index: tidx,
                 library: lib,
                 baseline: baseline,
                 max_concurrency: 1
               )

      assert res_t1_tested.id == "<tier1>"
      assert res_t1_tested.kind == :tier1
      assert res_t1_tested.status == :fail
      assert String.contains?(res_t1_tested.reason, "must not have tested rulings")

      {:ok, squee} = CardStore.fetch_by_name(store, "Squee, Goblin Nabob")

      squee_lines_yaml =
        squee.oracle_text
        |> String.split(~r/\r?\n/, trim: true)
        |> Enum.map_join("\n", &"  - #{JSON.encode!(&1)}")

      own_ruling_t1_path =
        write_yaml!(dir, "squee-t1.yaml", """
        card: Squee, Goblin Nabob
        oracle_id: #{squee.oracle_id}
        tier: 1
        lines:
        #{squee_lines_yaml}
        rulings:
          "2e23a33b": { out_of_scope: "own ruling cannot be Tier 1" }
        """)

      assert {:ok, [res_t1_own]} =
               Runner.run([own_ruling_t1_path],
                 root: dir,
                 card_store: store,
                 token_index: tidx,
                 library: lib,
                 baseline: baseline,
                 max_concurrency: 1
               )

      assert res_t1_own.status == :fail
      assert String.contains?(res_t1_own.reason, "own rulings")
    end

    test "Tier 2 enforces scenarios: [] rules, rejects lines:, and reports 1 + N results",
         %{store: store, tidx: tidx, lib: lib, baseline: baseline} do
      dir = tmp_dir!("preme_tier2_runner")
      {:ok, crow} = CardStore.fetch_by_name(store, "Storm Crow")
      {:ok, squee} = CardStore.fetch_by_name(store, "Squee, Goblin Nabob")

      t2_path =
        write_yaml!(dir, "storm-crow-t2.yaml", """
        card: Storm Crow
        oracle_id: #{crow.oracle_id}
        tier: 2
        rulings: {}
        scenarios:
          - id: crow-has-flying
            intent: Storm Crow has flying on the battlefield.
            cites: { lines: [1] }
            setup:
              alice:
                battlefield:
                  - crow: Storm Crow
            steps:
              - expect:
                  crow: { has: [flying], power: 1, toughness: 2 }
        """)

      assert {:ok, [r_card, r_scen]} =
               Runner.run([t2_path],
                 root: dir,
                 card_store: store,
                 token_index: tidx,
                 library: lib,
                 baseline: baseline,
                 max_concurrency: 1
               )

      assert r_card.id == "<tier2>"
      assert r_card.kind == :tier2
      assert r_card.status == :pass
      assert r_scen.id == "crow-has-flying"
      assert r_scen.kind == :scenario
      assert r_scen.status == :pass

      # Tier 2 with own ruling marked out_of_scope/not_applicable and scenarios: [] passes as 1 result
      t2_own_oos_empty =
        write_yaml!(dir, "squee-t2-empty.yaml", """
        card: Squee, Goblin Nabob
        oracle_id: #{squee.oracle_id}
        tier: 2
        rulings:
          "2e23a33b": { out_of_scope: "fixture: card with own ruling all out_of_scope may have scenarios: []" }
        scenarios: []
        """)

      assert {:ok, [r_squee_empty]} =
               Runner.run([t2_own_oos_empty],
                 root: dir,
                 card_store: store,
                 token_index: tidx,
                 library: lib,
                 baseline: baseline,
                 max_concurrency: 1
               )

      assert r_squee_empty.id == "<tier2>"
      assert r_squee_empty.status == :pass

      # Tier 2 with rulings: {} (no own rulings) and scenarios: [] MUST fail (SCENARIOS.md)
      t2_empty =
        write_yaml!(dir, "storm-crow-t2-empty.yaml", """
        card: Storm Crow
        oracle_id: #{crow.oracle_id}
        tier: 2
        rulings: {}
        scenarios: []
        """)

      assert {:ok, [r_empty_card, r_empty_fmt]} =
               Runner.run([t2_empty],
                 root: dir,
                 card_store: store,
                 token_index: tidx,
                 library: lib,
                 baseline: baseline,
                 max_concurrency: 1
               )

      assert r_empty_card.id == "<tier2>"
      assert r_empty_card.status == :pass
      assert r_empty_fmt.id == "<format>"
      assert r_empty_fmt.kind == :tier2
      assert r_empty_fmt.status == :fail
      assert String.contains?(r_empty_fmt.reason, "at least one scenario")

      # Tier 2 with top-level lines: key MUST fail
      t2_with_lines =
        write_yaml!(dir, "squee-t2-lines.yaml", """
        card: Squee, Goblin Nabob
        oracle_id: #{squee.oracle_id}
        tier: 2
        lines:
          - "#{Preme.TestText.line!(:squee_upkeep)}"
        rulings:
          "2e23a33b": { out_of_scope: "fixture" }
        scenarios: []
        """)

      assert {:ok, [r_t2_lines]} =
               Runner.run([t2_with_lines],
                 root: dir,
                 card_store: store,
                 token_index: tidx,
                 library: lib,
                 baseline: baseline,
                 max_concurrency: 1
               )

      assert r_t2_lines.id == "<tier2>"
      assert r_t2_lines.status == :fail
      assert String.contains?(r_t2_lines.reason, "must not have lines:")

      # Tier 2 missing scenarios key fails <format>
      t2_no_scens =
        write_yaml!(dir, "storm-crow-t2-missing.yaml", """
        card: Storm Crow
        oracle_id: #{crow.oracle_id}
        tier: 2
        rulings: {}
        """)

      assert {:ok, [r_c, r_fmt]} =
               Runner.run([t2_no_scens],
                 root: dir,
                 card_store: store,
                 token_index: tidx,
                 library: lib,
                 baseline: baseline,
                 max_concurrency: 1
               )

      assert r_c.status == :pass
      assert r_fmt.id == "<format>"
      assert r_fmt.status == :fail

      # Finding #2: tiered file missing card: with scenarios: [] must fail (never silently return [])
      t2_no_card =
        write_yaml!(dir, "missing-card-t2.yaml", """
        oracle_id: #{crow.oracle_id}
        tier: 2
        rulings: {}
        scenarios: []
        """)

      assert {:ok, [r_no_card | _]} =
               Runner.run([t2_no_card],
                 root: dir,
                 card_store: store,
                 token_index: tidx,
                 library: lib,
                 baseline: baseline,
                 max_concurrency: 1
               )

      assert r_no_card.id == "<tier2>"
      assert r_no_card.status == :fail
      assert String.contains?(r_no_card.reason, "missing or invalid card")

      # Finding #4: Tier 2 with non-map scenario entry (and direct run_scenario/4) fails cleanly without crashing
      t2_non_map_scen =
        write_yaml!(dir, "non-map-scen-t2.yaml", """
        card: Storm Crow
        oracle_id: #{crow.oracle_id}
        tier: 2
        rulings: {}
        scenarios:
          - "not-a-map"
        """)

      assert {:ok, [r_c2, r_non_map]} =
               Runner.run([t2_non_map_scen],
                 root: dir,
                 card_store: store,
                 token_index: tidx,
                 library: lib,
                 baseline: baseline,
                 max_concurrency: 1
               )

      assert r_c2.status == :pass
      assert r_non_map.id == "<format>"
      assert r_non_map.status == :fail
      assert String.contains?(r_non_map.reason, "non-map scenario entry")

      direct_non_map = Runner.run_scenario("not-a-map", "fixture.yaml", store, tidx)
      assert direct_non_map.id == "<format>"
      assert direct_non_map.status == :fail
    end

    test "Mix.Tasks.Preme.Oracle.format_totals/1 prints overall and per-kind breakdown" do
      sample = [
        %{file: "a.yaml", id: "s1", kind: :scenario, status: :pass, reason: nil},
        %{file: "b.yaml", id: "s2", kind: :scenario, status: :blocked, reason: "x"},
        %{
          file: "p.yaml",
          id: "s3",
          kind: :scenario,
          status: :pending,
          reason: "card Foo",
          pending_reason: "card Foo"
        },
        %{file: "t.yaml", id: "t1", kind: :template_scenario, status: :pass, reason: nil},
        %{file: "c1.yaml", id: "<tier1>", kind: :tier1, status: :pass, reason: nil},
        %{file: "c2.yaml", id: "<tier2>", kind: :tier2, status: :fail, reason: "drift"},
        %{file: "d.yaml", id: "d1", kind: :deck, status: :pass, reason: nil}
      ]

      formatted = OracleTask.format_totals(sample)

      assert String.contains?(
               formatted,
               "Totals: 4 passed, 1 failed, 1 pending, 1 blocked (7 total)"
             )

      assert String.contains?(formatted, "scenarios: 1 passed, 0 failed, 1 pending, 1 blocked")

      assert String.contains?(
               formatted,
               "template scenarios: 1 passed, 0 failed, 0 pending, 0 blocked"
             )

      assert String.contains?(formatted, "tier1: 1 passed, 0 failed, 0 pending, 0 blocked")
      assert String.contains?(formatted, "tier2: 0 passed, 1 failed, 0 pending, 0 blocked")
      assert String.contains?(formatted, "decks: 1 passed, 0 failed, 0 pending, 0 blocked")
    end

    test "CardDefinition Fingerprint.ir_hash matches ALL rows in baselines/pool_coverage.tsv",
         %{store: store, baseline: baseline} do
      assert map_size(baseline.entries) == 13_458

      for {oid, entry} <- baseline.entries do
        {:ok, defn} = CardStore.fetch_by_oracle_id(store, oid)
        assert defn.supported?

        face_lists =
          case defn.faces do
            [_ | _] = faces -> Enum.map(faces, & &1.abilities)
            _ -> [defn.abilities]
          end

        assert Fingerprint.ir_hash(face_lists) == entry.ir_fingerprint
      end
    end
  end
end
