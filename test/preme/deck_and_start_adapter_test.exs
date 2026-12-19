defmodule Preme.DeckAndStartAdapterTest do
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.CardStore
  alias Preme.Deck
  alias Preme.Deck.Pool
  alias Preme.Engine
  alias Preme.Oracle.Runner
  alias Preme.Oracle.Setup
  alias Preme.Oracle.TokenIndex
  alias Preme.Prompt
  alias Preme.TestCardStore

  setup_all do
    store = TestCardStore.default!()
    {:ok, tidx} = TokenIndex.load_default()
    fdn_pool = Pool.from_oracle_ids(store, tidx.card_oracle_ids)
    supported_pool = Pool.from_supported(store)
    {:ok, store: store, tidx: tidx, fdn_pool: fdn_pool, supported_pool: supported_pool}
  end

  describe "Preme.Deck.Pool" do
    test "from_supported/1 includes all 517 Foundations cards plus supported non-Foundations cards and excludes tokens/emblems",
         %{store: store, fdn_pool: fdn_pool, supported_pool: supported_pool} do
      assert Pool.size(fdn_pool) == 517
      assert Pool.size(supported_pool) > 517
      assert Pool.member?(fdn_pool, "Plains")
      assert Pool.member?(supported_pool, "Plains")

      # Tokens and emblems are never in either pool (CR 108.2b, 114.5)
      refute Pool.member?(fdn_pool, "Scion of the Deep")
      refute Pool.member?(fdn_pool, "Vivien Reid Emblem")
      refute Pool.member?(supported_pool, "Scion of the Deep")
      refute Pool.member?(supported_pool, "Vivien Reid Emblem")
      refute Pool.member?(supported_pool, "Treasure Token")

      # Non-Foundations supported basic land (Snow-Covered Plains) is in supported_pool, not fdn_pool
      refute Pool.member?(fdn_pool, "Snow-Covered Plains")
      assert Pool.member?(supported_pool, "Snow-Covered Plains")
      assert {:ok, _} = Pool.fetch(supported_pool, "Snow-Covered Plains")
      assert :error = Pool.fetch(fdn_pool, "Snow-Covered Plains")

      # Verify Pool.from_oracle_ids/2 and Pool.from_definitions/1 reject nontraditional cards, and
      # that deck scope (D14) is independent of whether the engine can compile the card yet.
      {:ok, plains} = CardStore.fetch_by_name(store, "Plains")
      unsupported = %{plains | oracle_id: "u1", name: "Unsupported Card", supported?: false}
      token_def = %{plains | oracle_id: "t1", name: "Some Token", layout: "token"}
      emblem_def = %{plains | oracle_id: "e1", name: "Some Emblem", layout: "emblem"}
      conspiracy = %{plains | oracle_id: "c1", name: "Some Conspiracy", types: [:conspiracy]}

      attraction = %{
        plains
        | oracle_id: "a1",
          name: "Some Attraction",
          types: [:artifact],
          subtypes: ["Attraction"]
      }

      contraption = %{
        plains
        | oracle_id: "k1",
          name: "Some Contraption",
          types: [:artifact],
          subtypes: ["Contraption"]
      }

      custom_store =
        CardStore.new([
          plains,
          unsupported,
          token_def,
          emblem_def,
          conspiracy,
          attraction,
          contraption
        ])

      p_ids =
        Pool.from_oracle_ids(custom_store, [plains.oracle_id, "u1", "t1", "e1", "c1", "a1", "k1"])

      p_defs =
        Pool.from_definitions([
          plains,
          unsupported,
          token_def,
          emblem_def,
          conspiracy,
          attraction,
          contraption
        ])

      # The unsupported card is in deck scope (it is a traditional Magic card) but not playable.
      assert Pool.size(p_ids) == 2
      assert Pool.member?(p_ids, "Plains")
      assert Pool.member?(p_ids, "Unsupported Card")
      assert Pool.size(p_defs) == 2
      assert Pool.member?(p_defs, "Unsupported Card")

      refute Pool.playable_card?(unsupported)
      assert Pool.playable_card?(plains)
      refute Pool.eligible_card?(token_def)
      refute Pool.eligible_card?(emblem_def)
    end
  end

  describe "Preme.Deck validation and expansion" do
    test "accepts tuple and map entries, rejects malformed inputs and extra map keys", %{
      fdn_pool: pool
    } do
      assert :ok == Deck.validate([{"Plains", 60}], pool)
      assert :ok == Deck.validate([%{card: "Plains", count: 60}], pool)

      assert {:error, [{:too_few_cards, %{actual: 0, minimum: 60}}]} == Deck.validate([], pool)

      assert {:error, [{:invalid_deck, _}]} = Deck.validate(:not_a_list, pool)
      assert {:error, [{:invalid_deck, _}]} = Deck.validate([{"Plains", 60} | :tail], pool)
      assert {:error, [{:invalid_deck, _}]} = Deck.validate([{"Plains", 0}], pool)
      assert {:error, [{:invalid_deck, _}]} = Deck.validate([{"Plains", -1}], pool)
      assert {:error, [{:invalid_deck, _}]} = Deck.validate([{"", 60}], pool)

      assert {:error, [{:invalid_deck, _}]} =
               Deck.validate([%{card: "Plains", count: 60, extra: true}], pool)
    end

    test "reports multiple violations together and expands legal decks directly into Engine.new_game/1",
         %{fdn_pool: pool, store: store} do
      bad_deck = [
        {"Lightning Bolt", 2},
        {"Llanowar Elves", 5},
        {"Forest", 40}
      ]

      assert {:error, violations} = Deck.validate(bad_deck, pool)

      assert violations == [
               {:not_in_scope, ["Lightning Bolt"]},
               {:too_few_cards, %{actual: 47, minimum: 60}},
               {:too_many_copies, [{"Llanowar Elves", 5, 4}]}
             ]

      legal_deck = [
        {"Hare Apparent", 12},
        {"Plains", 48}
      ]

      assert {:ok, cards} = Deck.expand(legal_deck, pool)
      assert length(cards) == 60
      assert Enum.all?(cards, &match?(%CardDefinition{}, &1))

      assert {:awaiting_input, :alice, %Prompt{kind: :choose_starting_player}, _state, []} =
               Engine.new_game(%{
                 turn_order: [:alice, :bob],
                 decks: %{alice: cards, bob: cards},
                 seed: 1,
                 chooser: :alice,
                 predefined_tokens: CardStore.predefined_tokens(store)
               })
    end
  end

  describe "Oracle Runner deck case strictness" do
    test "rejects malformed deck YAML schemas and reason mismatches", %{fdn_pool: pool} do
      valid_legal = %{
        "deck" => "Valid 60 Plains",
        "cards" => [%{"card" => "Plains", "count" => 60}],
        "legal" => true
      }

      assert %{status: :pass} = Runner.run_deck_case(valid_legal, "test/valid.yaml", pool)

      # Unknown top-level key
      assert %{status: :fail, reason: reason} =
               Runner.run_deck_case(Map.put(valid_legal, "extra", 1), "test/bad.yaml", pool)

      assert reason =~ "unknown deck case key"

      # Unknown card-entry key
      bad_entry = %{
        valid_legal
        | "cards" => [%{"card" => "Plains", "count" => 60, "foil" => true}]
      }

      assert %{status: :fail, reason: reason} =
               Runner.run_deck_case(bad_entry, "test/bad.yaml", pool)

      assert reason =~ "unknown deck card entry key"

      # Non-boolean legal
      assert %{status: :fail} =
               Runner.run_deck_case(%{valid_legal | "legal" => "yes"}, "test/bad.yaml", pool)

      # Reason present on legal: true
      assert %{status: :fail, reason: reason} =
               Runner.run_deck_case(
                 Map.put(valid_legal, "reason", "too_few_cards"),
                 "test/bad.yaml",
                 pool
               )

      assert reason =~ "must not specify reason"

      # Missing/unknown reason on legal: false
      assert %{status: :fail} =
               Runner.run_deck_case(%{valid_legal | "legal" => false}, "test/bad.yaml", pool)

      assert %{status: :fail} =
               Runner.run_deck_case(
                 %{valid_legal | "legal" => false} |> Map.put("reason", "bogus"),
                 "test/bad.yaml",
                 pool
               )

      # Wrong reason fails
      wrong_reason = %{
        "deck" => "59 Plains",
        "cards" => [%{"card" => "Plains", "count" => 59}],
        "legal" => false,
        "reason" => "too_many_copies"
      }

      assert %{status: :fail, reason: reason} =
               Runner.run_deck_case(wrong_reason, "test/wrong.yaml", pool)

      assert reason =~ "expected reason too_many_copies"

      # Multi-violation fails exact single-reason check
      multi_bad = %{
        "deck" => "59 cards and 5 copies",
        "cards" => [
          %{"card" => "Llanowar Elves", "count" => 5},
          %{"card" => "Forest", "count" => 54}
        ],
        "legal" => false,
        "reason" => "too_few_cards"
      }

      assert %{status: :fail} = Runner.run_deck_case(multi_bad, "test/multi.yaml", pool)

      # Unexpected exceptions inside run_deck_case/3 report :fail rather than crashing the runner
      corrupted_pool = %Pool{cards: :not_a_map}

      assert %{status: :fail, reason: reason} =
               Runner.run_deck_case(valid_legal, "test/crash.yaml", corrupted_pool)

      assert reason =~ "exception:"
    end
  end

  describe "Oracle Adapter strictness for step: start" do
    test "Preflight and Setup.build/3 reject invalid start setups and forbidden illegal keys", %{
      store: store,
      tidx: tidx
    } do
      # Missing chooser in start
      missing_chooser = %{
        "id" => "missing-chooser",
        "setup" => %{"turn" => %{"step" => "start"}, "alice" => %{}, "bob" => %{}},
        "steps" => []
      }

      assert %{status: :blocked} = Runner.run_scenario(missing_chooser, "t.yaml", store, tidx)
      assert {:error, :missing_chooser_in_start_setup} = Setup.build(missing_chooser, store, tidx)

      # Chooser outside start
      chooser_non_start = %{
        "id" => "chooser-outside-start",
        "setup" => %{
          "turn" => %{"step" => "pregame", "chooser" => "alice"},
          "alice" => %{},
          "bob" => %{}
        },
        "steps" => []
      }

      assert %{status: :blocked} = Runner.run_scenario(chooser_non_start, "t.yaml", store, tidx)
      assert {:error, :chooser_outside_start} = Setup.build(chooser_non_start, store, tidx)

      # turn.active, life, counters, non-empty hand forbidden in start
      for {bad_setup, expected_err} <- [
            {%{
               "turn" => %{"step" => "start", "chooser" => "alice", "active" => "alice"},
               "alice" => %{},
               "bob" => %{}
             }, :active_in_start_setup},
            {%{
               "turn" => %{"step" => "start", "chooser" => "alice"},
               "alice" => %{"life" => 20},
               "bob" => %{}
             }, :life_in_start_setup},
            {%{
               "turn" => %{"step" => "start", "chooser" => "alice"},
               "alice" => %{"counters" => %{"poison" => 1}},
               "bob" => %{}
             }, :counters_in_start_setup},
            {%{
               "turn" => %{"step" => "start", "chooser" => "alice"},
               "alice" => %{"hand" => ["Plains"]},
               "bob" => %{}
             }, :non_empty_zone_in_start_setup},
            {%{
               "turn" => %{"step" => "start", "chooser" => "alice"},
               "alice" => %{"hand" => "Plains"},
               "bob" => %{}
             }, :non_empty_zone_in_start_setup},
            {%{
               "turn" => %{"step" => "start", "chooser" => "alice"},
               "alice" => %{"battlefield" => %{}},
               "bob" => %{}
             }, :non_empty_zone_in_start_setup}
          ] do
        scen = %{"id" => "bad-start", "setup" => bad_setup, "steps" => []}
        assert %{status: :blocked} = Runner.run_scenario(scen, "t.yaml", store, tidx)
        assert {:error, ^expected_err} = Setup.build(scen, store, tidx)
      end

      # illegal.mulligans, illegal.starting_player, and pass_until: start are blocked
      for bad_step <- [
            %{"pass_until" => "start"},
            %{
              "pass_until" => "upkeep",
              "choices" => %{
                "alice" => %{
                  "starting_player" => "alice",
                  "mulligans" => 0,
                  "illegal" => %{"mulligans" => 1}
                },
                "bob" => %{"mulligans" => 0}
              }
            },
            %{
              "pass_until" => "upkeep",
              "choices" => %{
                "alice" => %{
                  "starting_player" => "alice",
                  "mulligans" => 0,
                  "illegal" => %{"starting_player" => "bob"}
                },
                "bob" => %{"mulligans" => 0}
              }
            }
          ] do
        scen = %{
          "id" => "bad-step",
          "setup" => %{
            "turn" => %{"step" => "start", "chooser" => "alice"},
            "alice" => %{},
            "bob" => %{}
          },
          "steps" => [bad_step]
        }

        assert %{status: :blocked} = Runner.run_scenario(scen, "t.yaml", store, tidx)
      end
    end

    test "StepExecutor fails on non-chooser starting_player, omitted non-interchangeable bottom, exhausted bottom, and unmet pass_until target",
         %{store: store, tidx: tidx} do
      labeled_seven = [
        %{"a1" => "Plains"},
        %{"a2" => "Island"},
        %{"a3" => "Swamp"},
        %{"a4" => "Mountain"},
        %{"a5" => "Forest"},
        %{"a6" => "Bear Cub"},
        %{"a7" => "Savannah Lions"}
      ]

      # Non-chooser providing starting_player fails as unused
      non_chooser_sp = %{
        "id" => "non-chooser-sp",
        "setup" => %{
          "turn" => %{"step" => "start", "chooser" => "alice"},
          "alice" => %{},
          "bob" => %{}
        },
        "steps" => [
          %{
            "pass_until" => "upkeep",
            "choices" => %{
              "alice" => %{"starting_player" => "alice", "mulligans" => 0},
              "bob" => %{"starting_player" => "bob", "mulligans" => 0}
            }
          }
        ]
      }

      res = Runner.run_scenario(non_chooser_sp, "t.yaml", store, tidx)
      assert res.status == :fail and res.reason =~ "unused choices"

      # Omitted bottom on 7th mulligan with non-interchangeable labeled cards must FAIL (order matters)
      omitted_non_interchangeable = %{
        "id" => "omitted-bottom-labeled",
        "setup" => %{
          "turn" => %{"step" => "start", "chooser" => "alice"},
          "alice" => %{"filler" => 0, "library" => labeled_seven},
          "bob" => %{}
        },
        "steps" => [
          %{
            "pass_until" => "precombat_main",
            "choices" => %{
              "alice" => %{"starting_player" => "alice", "mulligans" => 7},
              "bob" => %{"mulligans" => 0}
            }
          }
        ]
      }

      res2 = Runner.run_scenario(omitted_non_interchangeable, "t.yaml", store, tidx)
      assert res2.status == :fail and res2.reason =~ "unanswered question"

      # Exhausted bottom (provided 1 round for 2 mulligans, even on interchangeable Plains) must FAIL
      exhausted_bottom = %{
        "id" => "exhausted-bottom",
        "setup" => %{
          "turn" => %{"step" => "start", "chooser" => "alice"},
          "alice" => %{},
          "bob" => %{}
        },
        "steps" => [
          %{
            "pass_until" => "precombat_main",
            "choices" => %{
              "alice" => %{
                "starting_player" => "alice",
                "mulligans" => 2,
                "bottom" => [[%{"match" => %{"name" => "Plains"}}]]
              },
              "bob" => %{"mulligans" => 0}
            }
          }
        ]
      }

      res3 = Runner.run_scenario(exhausted_bottom, "t.yaml", store, tidx)
      assert res3.status == :fail and res3.reason =~ "fewer rounds"

      # 5-card deck losing at Turn 1 upkeep SBA: pass_until: upkeep succeeds, pass_until: precombat_main fails
      five_card_setup = %{
        "turn" => %{"step" => "start", "chooser" => "alice"},
        "alice" => %{"filler" => 0, "library" => [%{"card" => "Plains", "count" => 5}]},
        "bob" => %{}
      }

      upkeep_step = %{
        "pass_until" => "upkeep",
        "choices" => %{
          "alice" => %{"starting_player" => "alice", "mulligans" => 0},
          "bob" => %{"mulligans" => 0}
        }
      }

      assert %{status: :pass} =
               Runner.run_scenario(
                 %{
                   "id" => "small-deck-upkeep",
                   "setup" => five_card_setup,
                   "steps" => [upkeep_step, %{"expect" => %{"winner" => "bob"}}]
                 },
                 "t.yaml",
                 store,
                 tidx
               )

      assert %{status: :fail} =
               Runner.run_scenario(
                 %{
                   "id" => "small-deck-main-unreached",
                   "setup" => five_card_setup,
                   "steps" => [%{upkeep_step | "pass_until" => "precombat_main"}]
                 },
                 "t.yaml",
                 store,
                 tidx
               )

      # F2: Adapter auto-answers :opening_hand when candidates == [], but STILL fails when a
      # player holds an opening-hand card (Leyline Axe) and omits `opening_hand`.
      missing_opening_hand = %{
        "id" => "missing-opening-hand-with-candidate",
        "setup" => %{
          "turn" => %{"step" => "pregame", "active" => "alice"},
          "alice" => %{"hand" => [%{"axe" => "Leyline Axe"}]},
          "bob" => %{}
        },
        "steps" => [%{"pass_until" => "upkeep"}]
      }

      res_oh = Runner.run_scenario(missing_opening_hand, "t.yaml", store, tidx)
      assert res_oh.status == :fail and res_oh.reason =~ "unanswered question: opening_hand"

      # Review Finding 2: Providing `opening_hand` (or `illegal.opening_hand`) for a player
      # with no opening-hand card MUST fail as unused rather than being silently consumed.
      spurious_opening_hand = %{
        "id" => "spurious-opening-hand-no-candidate",
        "setup" => %{
          "turn" => %{"step" => "pregame", "active" => "alice"},
          "alice" => %{"hand" => [%{"a1" => "Plains"}]},
          "bob" => %{"hand" => [%{"b1" => "Plains"}]}
        },
        "steps" => [
          %{
            "pass_until" => "upkeep",
            "choices" => %{"bob" => %{"opening_hand" => []}}
          }
        ]
      }

      res_spurious = Runner.run_scenario(spurious_opening_hand, "t.yaml", store, tidx)
      assert res_spurious.status == :fail and res_spurious.reason =~ "unused choices"

      spurious_illegal_oh = %{
        "id" => "spurious-illegal-opening-hand-no-candidate",
        "setup" => %{
          "turn" => %{"step" => "pregame", "active" => "alice"},
          "alice" => %{"hand" => [%{"a1" => "Plains"}]},
          "bob" => %{"hand" => [%{"b1" => "Plains"}]}
        },
        "steps" => [
          %{
            "pass_until" => "upkeep",
            "choices" => %{
              "bob" => %{"illegal" => %{"opening_hand" => ["b1"]}, "opening_hand" => []}
            }
          }
        ]
      }

      res_spurious_ill = Runner.run_scenario(spurious_illegal_oh, "t.yaml", store, tidx)
      assert res_spurious_ill.status == :fail and res_spurious_ill.reason =~ "unused choices"
    end
  end
end
