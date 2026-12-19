defmodule Preme.SliceT01TriggerDivideTest do
  @moduledoc """
  Slice t01: SCENARIOS.md `divide` on a `trigger_targets` entry (CR 601.2d, 603.3d).

  The oracle run through `Preme.Oracle.Runner` is the acceptance test; these are the
  fresh unit tests for the adapter's internals (docs/CORE.md §36.5). Each case drives
  `Preme.Oracle.Runner.run_scenario/3`, so preflight, `Preme.Oracle.ChoicePool` and
  `Preme.Oracle.StepExecutor` all take part.
  """

  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.ModeSpec
  alias Preme.Oracle.ChoicePool
  alias Preme.Oracle.Runner
  alias Preme.Oracle.Setup
  alias Preme.Oracle.StepExecutor
  alias Preme.Oracle.TokenIndex
  alias Preme.TargetSpec
  alias Preme.TestCardStore

  setup_all do
    store = TestCardStore.default!()
    {:ok, token_index} = TokenIndex.load_default()
    %{store: store, token_index: token_index}
  end

  defp run(store, scenario), do: Runner.run_scenario(scenario, "t01.yaml", store)

  defp assert_pass(store, scenario) do
    res = run(store, scenario)
    assert res.status == :pass, "expected pass, got #{res.status}: #{res.reason}"
  end

  defp assert_fail(store, scenario, reason_pattern) do
    res = run(store, scenario)
    assert res.status == :fail, "expected fail, got #{res.status}: #{res.reason}"
    assert res.reason =~ reason_pattern, "unexpected reason: #{res.reason}"
  end

  defp assert_blocked(store, scenario, reason_pattern) do
    res = run(store, scenario)
    assert res.status == :blocked, "expected blocked, got #{res.status}: #{res.reason}"
    assert res.reason =~ reason_pattern, "unexpected reason: #{res.reason}"
  end

  # --- Fixtures ---------------------------------------------------------------

  # Alice casts Angel of Salvation on Bob's turn; its enters trigger divides a
  # 5-damage prevention shield as it is put on the stack (CR 603.3d).
  defp angel_scenario(choices) do
    %{
      "id" => "angel",
      "setup" => %{
        "alice" => %{
          "battlefield" => [
            %{"c1" => "Bear Cub"},
            %{"c2" => "Bear Cub"},
            %{"c3" => "Bear Cub"},
            %{"c4" => "Bear Cub"},
            %{"c5" => "Bear Cub"},
            %{"c6" => "Bear Cub"},
            %{"card" => "Plains", "count" => 8}
          ],
          "hand" => [%{"angel" => "Angel of Salvation"}]
        },
        "bob" => %{
          "battlefield" => [%{"card" => "Mountain", "count" => 4}],
          "hand" => [%{"bolt" => "Burst Lightning"}]
        }
      },
      "steps" => angel_steps(choices)
    }
  end

  defp angel_steps(choices) do
    [
      %{"cast" => %{"card" => "angel"}},
      %{"pass" => "alice"},
      %{"pass" => "bob", "choices" => choices}
    ]
  end

  # Alice casts Charming Prince: a modal enters trigger whose first two modes take
  # no targets and whose third targets a creature.
  defp prince_scenario(steps) do
    %{
      "id" => "prince",
      "setup" => %{
        "alice" => %{
          "battlefield" => [
            %{"cub" => "Bear Cub"},
            %{"card" => "Plains", "count" => 2}
          ],
          "hand" => [%{"prince" => "Charming Prince"}]
        },
        "bob" => %{}
      },
      "steps" => steps
    }
  end

  # --- 1. Preflight -----------------------------------------------------------

  describe "preflight" do
    test "accepts a divide on a legal trigger_targets entry", %{store: store} do
      assert_pass(
        store,
        angel_scenario(%{
          "alice" => %{
            "trigger_targets" => [
              %{"trigger" => "angel", "targets" => ["c1"], "divide" => %{"c1" => 5}}
            ]
          }
        })
      )
    end

    test "accepts a divide on an illegal trigger_targets entry", %{store: store} do
      assert_pass(
        store,
        angel_scenario(%{
          "alice" => %{
            "illegal" => %{
              "trigger_targets" => [
                %{
                  "trigger" => "angel",
                  "targets" => ["c1", "c2"],
                  "divide" => %{"c1" => 5, "c2" => 0}
                }
              ]
            },
            "trigger_targets" => [
              %{
                "trigger" => "angel",
                "targets" => ["c1"],
                "divide" => %{"c1" => 5}
              }
            ]
          }
        })
      )
    end

    test "blocks a divide that is not a map", %{store: store} do
      assert_blocked(
        store,
        angel_scenario(%{
          "alice" => %{
            "trigger_targets" => [
              %{"trigger" => "angel", "targets" => ["c1"], "divide" => [5]}
            ]
          }
        }),
        "unsupported trigger_targets.divide value"
      )
    end

    test "blocks a divide whose amount is not an integer", %{store: store} do
      assert_blocked(
        store,
        angel_scenario(%{
          "alice" => %{
            "trigger_targets" => [
              %{"trigger" => "angel", "targets" => ["c1"], "divide" => %{"c1" => "5"}}
            ]
          }
        }),
        "unsupported trigger_targets.divide value"
      )
    end

    test "blocks an entry with only a divide", %{store: store} do
      assert_blocked(
        store,
        angel_scenario(%{
          "alice" => %{"trigger_targets" => [%{"trigger" => "angel", "divide" => %{"c1" => 5}}]}
        }),
        "without targets or mode"
      )
    end

    test "keeps prevent blocked, so a scenario needing it stays blocked on prevent", %{
      store: store
    } do
      assert_blocked(
        store,
        angel_scenario(%{
          "alice" => %{
            "trigger_targets" => [
              %{"trigger" => "angel", "targets" => ["c1"], "divide" => %{"c1" => 5}}
            ],
            "prevent" => %{"alice" => %{"bolt" => 5}}
          }
        }),
        "unsupported choice key(s): prevent"
      )
    end
  end

  # --- 2. The division goes to the entry's own trigger instance ---------------

  describe "trigger instance binding" do
    test "answers the division of the trigger the entry names", %{store: store} do
      assert_pass(
        store,
        angel_scenario(%{
          "alice" => %{
            "trigger_targets" => [
              %{
                "trigger" => "angel",
                "targets" => ["c1", "c2", "c3"],
                "divide" => %{"c1" => 1, "c2" => 2, "c3" => 2}
              }
            ]
          }
        })
      )
    end

    test "never answers a trigger the entry's label does not name", %{store: store} do
      # `c1` is a Bear Cub on the battlefield, not the source of the pending trigger.
      assert_fail(
        store,
        angel_scenario(%{
          "alice" => %{
            "trigger_targets" => [
              %{"trigger" => "c1", "targets" => ["c2"], "divide" => %{"c2" => 5}}
            ]
          }
        }),
        "unanswered question: choose_targets"
      )
    end

    test "never answers a trigger whose oracle line does not match", %{store: store} do
      # Angel of Salvation's divided trigger is on line 3; line 1 is not it.
      assert_fail(
        store,
        angel_scenario(%{
          "alice" => %{
            "trigger_targets" => [
              %{
                "trigger" => "angel",
                "line" => 1,
                "targets" => ["c2"],
                "divide" => %{"c2" => 5}
              }
            ]
          }
        }),
        "unanswered question: choose_targets"
      )
    end

    test "never answers an ungranted trigger with a granted entry", %{store: store} do
      # `from` names an ability another object grants; the pending trigger is Angel's own.
      assert_fail(
        store,
        angel_scenario(%{
          "alice" => %{
            "trigger_targets" => [
              %{
                "trigger" => "angel",
                "from" => "c1",
                "line" => 3,
                "targets" => ["c2"],
                "divide" => %{"c2" => 5}
              }
            ]
          }
        }),
        "unanswered question: choose_targets"
      )
    end
  end

  # --- 3. `divide` vs. `targets` strictness -----------------------------------

  describe "divide strictness" do
    test "fails when divide names a label outside the entry's targets", %{store: store} do
      assert_fail(
        store,
        angel_scenario(%{
          "alice" => %{
            "trigger_targets" => [
              %{
                "trigger" => "angel",
                "targets" => ["c1"],
                "divide" => %{"c1" => 4, "c2" => 1}
              }
            ]
          }
        }),
        "not among its targets"
      )
    end

    test "fails when divide leaves one of the entry's targets out", %{store: store} do
      assert_fail(
        store,
        angel_scenario(%{
          "alice" => %{
            "trigger_targets" => [
              %{
                "trigger" => "angel",
                "targets" => ["c1", "c2"],
                "divide" => %{"c1" => 5}
              }
            ]
          }
        }),
        "does not match the targets of divided slot"
      )
    end

    test "fails on an empty divide with non-empty targets", %{store: store} do
      assert_fail(
        store,
        angel_scenario(%{
          "alice" => %{
            "trigger_targets" => [
              %{"trigger" => "angel", "targets" => ["c1"], "divide" => %{}}
            ]
          }
        }),
        "does not match the targets of divided slot"
      )
    end

    test "fails the same way under illegal rather than passing as a refusal", %{store: store} do
      assert_fail(
        store,
        angel_scenario(%{
          "alice" => %{
            "illegal" => %{
              "trigger_targets" => [
                %{
                  "trigger" => "angel",
                  "targets" => ["c1", "c2"],
                  "divide" => %{"c1" => 5, "c3" => 0}
                }
              ]
            },
            "trigger_targets" => [
              %{"trigger" => "angel", "targets" => ["c1"], "divide" => %{"c1" => 5}}
            ]
          }
        }),
        "not among its targets"
      )
    end

    test "fails a modal entry with mode and divide but no targets", %{store: store} do
      assert_fail(
        store,
        prince_scenario([
          %{"cast" => %{"card" => "prince"}},
          %{
            "pass_until" => "stack_empty",
            "choices" => %{
              "alice" => %{
                "trigger_targets" => [
                  %{"trigger" => "prince", "mode" => 3, "divide" => %{"cub" => 5}}
                ]
              }
            }
          }
        ]),
        "entry with divide but no targets"
      )
    end
  end

  # --- 4. A divide the engine never asks for is unused ------------------------

  describe "unused divide" do
    test "fails a divide on a trigger that divides nothing", %{store: store} do
      # Charming Prince's third mode targets but does not divide.
      assert_fail(
        store,
        prince_scenario([
          %{"cast" => %{"card" => "prince"}},
          %{
            "pass_until" => "stack_empty",
            "choices" => %{
              "alice" => %{
                "trigger_targets" => [
                  %{
                    "trigger" => "prince",
                    "mode" => 3,
                    "targets" => ["cub"],
                    "divide" => %{"cub" => 5}
                  }
                ]
              }
            }
          }
        ]),
        "unused choices: alice.trigger_targets.divide"
      )
    end

    test "fails a divide where the player chooses no targets", %{store: store} do
      # "any number of targets" allows none, so the engine never asks for a division.
      assert_fail(
        store,
        angel_scenario(%{
          "alice" => %{
            "trigger_targets" => [
              %{"trigger" => "angel", "targets" => [], "divide" => %{}}
            ]
          }
        }),
        "unused choices: alice.trigger_targets.divide"
      )
    end

    test "fails a divide on a targetless modal mode", %{store: store} do
      assert_fail(
        store,
        prince_scenario([
          %{"cast" => %{"card" => "prince"}},
          %{
            "pass_until" => "stack_empty",
            "choices" => %{
              "alice" => %{
                "trigger_targets" => [
                  %{"trigger" => "prince", "mode" => 2, "targets" => [], "divide" => %{}}
                ]
              }
            }
          }
        ]),
        "unused choices: alice.trigger_targets.divide"
      )
    end
  end

  # --- 5. `illegal.trigger_targets` with a divide -----------------------------

  describe "illegal trigger_targets with divide" do
    test "refuses a zero share, then takes the legal division", %{store: store} do
      assert_pass(
        store,
        angel_scenario(%{
          "alice" => %{
            "illegal" => %{
              "trigger_targets" => [
                %{
                  "trigger" => "angel",
                  "targets" => ["c1", "c2"],
                  "divide" => %{"c1" => 5, "c2" => 0}
                }
              ]
            },
            "trigger_targets" => [
              %{
                "trigger" => "angel",
                "targets" => ["c1", "c2"],
                "divide" => %{"c1" => 2, "c2" => 3}
              }
            ]
          }
        })
      )
    end

    test "refuses a division that adds up to less than the total", %{store: store} do
      assert_pass(
        store,
        angel_scenario(%{
          "alice" => %{
            "illegal" => %{
              "trigger_targets" => [
                %{
                  "trigger" => "angel",
                  "targets" => ["c1", "c2"],
                  "divide" => %{"c1" => 1, "c2" => 1}
                }
              ]
            },
            "trigger_targets" => [
              %{"trigger" => "angel", "targets" => ["c1"], "divide" => %{"c1" => 5}}
            ]
          }
        })
      )
    end

    test "refuses a division that adds up to more than the total", %{store: store} do
      assert_pass(
        store,
        angel_scenario(%{
          "alice" => %{
            "illegal" => %{
              "trigger_targets" => [
                %{
                  "trigger" => "angel",
                  "targets" => ["c1", "c2"],
                  "divide" => %{"c1" => 4, "c2" => 4}
                }
              ]
            },
            "trigger_targets" => [
              %{"trigger" => "angel", "targets" => ["c1"], "divide" => %{"c1" => 5}}
            ]
          }
        })
      )
    end

    test "refuses more targets than the division allows before it asks for one", %{store: store} do
      # The game refuses six targets for a five-point division at :choose_targets, so the
      # refused divide is not an unused answer (SCENARIOS.md).
      assert_pass(
        store,
        angel_scenario(%{
          "alice" => %{
            "illegal" => %{
              "trigger_targets" => [
                %{
                  "trigger" => "angel",
                  "targets" => ["c1", "c2", "c3", "c4", "c5", "c6"],
                  "divide" => %{
                    "c1" => 1,
                    "c2" => 1,
                    "c3" => 1,
                    "c4" => 1,
                    "c5" => 1,
                    "c6" => 0
                  }
                }
              ]
            },
            "trigger_targets" => [
              %{
                "trigger" => "angel",
                "targets" => ["c1", "c2", "c3", "c4", "c5"],
                "divide" => %{"c1" => 1, "c2" => 1, "c3" => 1, "c4" => 1, "c5" => 1}
              }
            ]
          }
        })
      )
    end

    test "fails when the game accepts the refused division", %{store: store} do
      assert_fail(
        store,
        angel_scenario(%{
          "alice" => %{
            "illegal" => %{
              "trigger_targets" => [
                %{
                  "trigger" => "angel",
                  "targets" => ["c1", "c2"],
                  "divide" => %{"c1" => 2, "c2" => 3}
                }
              ]
            },
            "trigger_targets" => [
              %{"trigger" => "angel", "targets" => ["c1"], "divide" => %{"c1" => 5}}
            ]
          }
        }),
        "was accepted by engine"
      )
    end

    test "fails when an undivided trigger accepts targets offered with a divide", %{store: store} do
      assert_fail(
        store,
        prince_scenario([
          %{"cast" => %{"card" => "prince"}},
          %{
            "pass_until" => "stack_empty",
            "choices" => %{
              "alice" => %{
                "illegal" => %{
                  "trigger_targets" => [
                    %{
                      "trigger" => "prince",
                      "mode" => 3,
                      "targets" => ["cub"],
                      "divide" => %{"cub" => 5}
                    }
                  ]
                },
                "trigger_targets" => [
                  %{"trigger" => "prince", "mode" => 3, "targets" => ["cub"]}
                ]
              }
            }
          }
        ]),
        "was accepted by engine"
      )
    end

    test "fails an invalid explicit divide outside illegal", %{store: store} do
      assert_fail(
        store,
        angel_scenario(%{
          "alice" => %{
            "trigger_targets" => [
              %{"trigger" => "angel", "targets" => ["c1"], "divide" => %{"c1" => 4}}
            ]
          }
        }),
        ~r/prompt response rejected|invalid_division|rejected/
      )
    end
  end

  # --- 6. An omitted divide ---------------------------------------------------

  describe "omitted divide" do
    test "still auto-answers a division with exactly one legal answer on one target", %{
      store: store
    } do
      assert_pass(
        store,
        angel_scenario(%{
          "alice" => %{"trigger_targets" => [%{"trigger" => "angel", "targets" => ["c1"]}]}
        })
      )
    end

    test "still auto-answers a division where every target gets one", %{store: store} do
      assert_pass(
        store,
        angel_scenario(%{
          "alice" => %{
            "trigger_targets" => [
              %{
                "trigger" => "angel",
                "targets" => ["c1", "c2", "c3", "c4", "c5"]
              }
            ]
          }
        })
      )
    end

    test "still fails loudly when more than one division is legal", %{store: store} do
      assert_fail(
        store,
        angel_scenario(%{
          "alice" => %{
            "trigger_targets" => [
              %{"trigger" => "angel", "targets" => ["c1", "c2"]}
            ]
          }
        }),
        "multiple legal divisions"
      )
    end

    test "consumes an explicit divide on a one-target trigger instead of auto-answering", %{
      store: store
    } do
      # { c1: 5 } is the only legal division here, so an explicit one must still be
      # checked: the wrong amount reaches the engine and fails.
      assert_fail(
        store,
        angel_scenario(%{
          "alice" => %{
            "trigger_targets" => [
              %{"trigger" => "angel", "targets" => ["c1"], "divide" => %{"c1" => 3}}
            ]
          }
        }),
        ~r/prompt response rejected|invalid_division|rejected/
      )
    end
  end

  # --- Synthetic-card fixtures (docs/CORE.md §36.5) ---------------------------
  #
  # No card in the Scryfall store has a *modal* ability whose chosen mode divides an amount,
  # so the single-integer-`mode` + `divide` path cannot be reached with real cards. These three
  # helpers put a made-up definition straight into a built state, the way
  # `test/preme/batch_y_test.exs` does; D8 restricts made-up cards to oracle scenario files,
  # not to ExUnit fixtures.

  defp build_state(setup_map, store, token_index) do
    {:ok, state, labels} = Setup.build(%{"setup" => setup_map}, store, token_index)
    {state, labels}
  end

  defp put_synthetic_card(state, card_def, owner_id, zone) do
    {oid, state} = GameState.allocate_object_id(state)
    {eid, state} = GameState.allocate_entity_id(state)
    {ts, state} = GameState.allocate_timestamp(state)

    obj = %GameObject{
      object_id: oid,
      entity_id: eid,
      kind: :card,
      definition_id: card_def.oracle_id,
      owner_id: owner_id,
      controller_id: owner_id,
      zone: zone,
      base: card_def,
      timestamp: ts,
      tapped?: false,
      counters: %{},
      attached_to: nil,
      linked_exiled_ids: [],
      controlled_since_turn_start: if(zone == :battlefield, do: owner_id)
    }

    next = %{state | objects: Map.put(state.objects, oid, obj)}
    next = %{next | zones: Map.update!(next.zones, zone, &(&1 ++ [oid]))}
    {oid, eid, next}
  end

  # "When this creature enters, choose one — • It deals 5 damage divided as you choose among
  # any number of targets. • You gain 3 life."
  defp modal_divider_def do
    %CardDefinition{
      oracle_id: "t01-synth-modal",
      name: "T01 Synthetic Modal Divider",
      layout: "normal",
      mana_cost: %{},
      mana_value: 0,
      supertypes: [],
      types: [:creature],
      subtypes: ["Bear"],
      colors: [],
      power: 2,
      toughness: 2,
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          filter: :self,
          text:
            "When this creature enters, choose one —\n• It deals 5 damage divided as you choose among any number of targets.\n• You gain 3 life.",
          modes: [
            %ModeSpec{
              id: 1,
              label: "It deals 5 damage divided as you choose among any number of targets.",
              effect: {:deal_damage, {:slot, :t1}, {:divided, :t1}},
              targets: [
                %TargetSpec{
                  id: :t1,
                  filter: :any_target,
                  count: {:range, 0, :infinity},
                  constraint: nil,
                  divide: 5
                }
              ]
            },
            %ModeSpec{
              id: 2,
              label: "You gain 3 life.",
              effect: {:change_life, :gain, :controller, 3},
              targets: []
            }
          ],
          kind: :triggered,
          event: :enters_battlefield,
          targets: [],
          condition: nil,
          source_zones: [:battlefield],
          mode_count: 1,
          allow_repeat_modes?: false
        }
      ]
    }
  end

  defp modal_scenario(state, labels, choices, steps_after, store) do
    {_oid, eid, state} = put_synthetic_card(state, modal_divider_def(), :alice, {:hand, :alice})
    labels = Map.put(labels, "synth", eid)

    StepExecutor.run_steps(
      state,
      [
        %{"cast" => %{"card" => "synth"}},
        %{"pass_until" => "stack_empty", "choices" => choices}
        | steps_after
      ],
      labels,
      card_store: store
    )
  end

  # --- ChoicePool internals (docs/CORE.md §36.3) ------------------------------

  describe "modal trigger with divide (synthetic card)" do
    test "refuses an illegal division on a single-integer mode", %{
      store: store,
      token_index: ti
    } do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"card" => "Plains", "count" => 4}],
              "hand" => []
            },
            "bob" => %{
              "battlefield" => [
                %{"c1" => "Bear Cub"},
                %{"c2" => "Bear Cub"}
              ]
            }
          },
          store,
          ti
        )

      # The illegal division { c1: 0, c2: 5 } gives a target a 0 share, so CR 601.2d forbids it:
      # `run_illegal_trigger_divide/8` offers it, the engine refuses it, and the legal entry then
      # divides all 5 onto c1. CR 704.5g: the 2/2 that took 5 damage is destroyed.
      assert :ok =
               modal_scenario(
                 state,
                 labels,
                 %{
                   "alice" => %{
                     "illegal" => %{
                       "trigger_targets" => [
                         %{
                           "trigger" => "synth",
                           "mode" => 1,
                           "targets" => ["c1", "c2"],
                           "divide" => %{"c1" => 0, "c2" => 5}
                         }
                       ]
                     },
                     "trigger_targets" => [
                       %{
                         "trigger" => "synth",
                         "mode" => 1,
                         "targets" => ["c1"],
                         "divide" => %{"c1" => 5}
                       }
                     ]
                   }
                 },
                 [
                   %{
                     "expect" => %{
                       "c1" => %{"zone" => "graveyard"},
                       "c2" => %{"zone" => "battlefield", "damage" => 0}
                     }
                   }
                 ],
                 store
               )
    end

    test "answers a legal single-integer mode with its targets and its division", %{
      store: store,
      token_index: ti
    } do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"card" => "Plains", "count" => 4}],
              "hand" => []
            },
            "bob" => %{
              "battlefield" => [
                %{"c1" => "Aegis Turtle"},
                %{"c2" => "Aegis Turtle"},
                %{"c3" => "Aegis Turtle"}
              ]
            }
          },
          store,
          ti
        )

      assert :ok =
               modal_scenario(
                 state,
                 labels,
                 %{
                   "alice" => %{
                     "trigger_targets" => [
                       %{
                         "trigger" => "synth",
                         "mode" => 1,
                         "targets" => ["c1", "c2"],
                         "divide" => %{"c1" => 3, "c2" => 2}
                       }
                     ]
                   }
                 },
                 [
                   %{
                     # The 0/4 turtles survive 3 and 2 marked damage, so the expectation pins the
                     # split itself: 3 to c1, 2 to c2, nothing to the untargeted c3.
                     "expect" => %{
                       "c1" => %{"damage" => 3},
                       "c2" => %{"damage" => 2},
                       "c3" => %{"damage" => 0}
                     }
                   }
                 ],
                 store
               )
    end

    test "fails an illegal entry with divide but no targets", %{store: store, token_index: ti} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"card" => "Plains", "count" => 4}],
              "hand" => []
            },
            "bob" => %{
              "battlefield" => [%{"c1" => "Bear Cub"}]
            }
          },
          store,
          ti
        )

      # Preflight allows this entry because "mode" satisfies the payload check, so the executor
      # must reject it: a `divide` with no `targets` has nothing to divide (Review, Finding 2).
      assert {:fail, msg} =
               modal_scenario(
                 state,
                 labels,
                 %{
                   "alice" => %{
                     "illegal" => %{
                       "trigger_targets" => [
                         %{"trigger" => "synth", "mode" => 2, "divide" => %{}}
                       ]
                     }
                   }
                 },
                 [],
                 store
               )

      assert msg =~ "entry with divide but no targets"
    end
  end

  describe "ChoicePool trigger_divide" do
    test "binds, reads and consumes a division for one trigger instance" do
      pool = ChoicePool.new(%{"alice" => %{"trigger_targets" => []}})
      pool = ChoicePool.put_trigger_divide(pool, :alice, 7, %{"c1" => 5})

      assert ChoicePool.get_trigger_divide(pool, :alice, 7) == %{"c1" => 5}
      assert ChoicePool.get_trigger_divide(pool, :alice, 8) == nil
      assert {:ok, %{"c1" => 5}, popped} = ChoicePool.pop_trigger_divide(pool, :alice, 7)
      assert ChoicePool.get_trigger_divide(popped, :alice, 7) == nil
      assert ChoicePool.pop_trigger_divide(popped, :alice, 7) == :none
    end

    test "reports a division left over from another trigger instance" do
      pool = ChoicePool.put_trigger_divide(ChoicePool.new(nil), :alice, 7, %{"c1" => 5})

      refute ChoicePool.has_other_trigger_divide?(pool, :alice, 7)
      assert ChoicePool.has_other_trigger_divide?(pool, :alice, 8)
      refute ChoicePool.has_other_trigger_divide?(pool, :bob, 8)
    end

    test "reports an unconsumed division as an unused choice" do
      pool = ChoicePool.put_trigger_divide(ChoicePool.new(nil), :alice, 7, %{"c1" => 5})

      assert {:error, msg} = ChoicePool.check_all_used(pool)
      assert msg =~ "alice.trigger_targets.divide(%{"
      assert msg =~ ~s("c1" => 5)
    end

    test "refuses to bind a division to a trigger with no instance id" do
      # Review Finding 4: there is no silent no-op clause, so a missing instance id cannot
      # quietly drop a division. `apply/3` with a runtime-chosen name keeps the call outside
      # the type checker so the offending argument can be exercised without loosening any spec.
      fun = :put_trigger_divide
      args = [ChoicePool.new(nil), :alice, nil, %{"c1" => 5}]

      assert_raise FunctionClauseError, fn -> apply(ChoicePool, fun, args) end
    end
  end
end
