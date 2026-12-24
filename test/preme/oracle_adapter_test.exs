defmodule Preme.OracleAdapterTest do
  use ExUnit.Case, async: true

  alias Preme.Oracle.Runner
  alias Preme.TestCardStore

  setup_all do
    store = TestCardStore.default!()
    {:ok, store: store}
  end

  test "illegal activation requires a real line and a real grant", %{store: store} do
    for spec <- [
          %{"card" => "prod", "line" => 99},
          %{"card" => "prod", "line" => 1, "from" => "elves"}
        ] do
      scenario = %{
        "id" => "missing-activation",
        "setup" => %{
          "alice" => %{
            "battlefield" => [%{"prod" => "Prodigal Sorcerer"}, %{"elves" => "Llanowar Elves"}]
          }
        },
        "steps" => [%{"illegal" => %{"activate" => spec}}]
      }

      assert %{status: :fail, reason: "unresolved activation " <> _} =
               Runner.run_scenario(scenario, "test.yaml", store)
    end
  end

  test "a pending blocker must match exactly" do
    alias Preme.Oracle.Pending

    row = %{
      file: "oracle/scenarios/cards/a.yaml",
      id: "a",
      kind: :scenario,
      status: :blocked,
      reason: "missing format"
    }

    pending = %{"#{row.file}#a" => {:blocked, row.reason}}
    assert [%{status: :pending}] = Pending.apply_to_results([row], pending)
    assert [%{status: :fail}] = Pending.apply_to_results([%{row | reason: "other"}], pending)
  end

  test "illegal cannot manufacture rejection by missing a copy-added line", %{store: store} do
    for {line, reason} <- [{2, "accepted"}, {999, "unresolved copy ability"}] do
      scenario = %{
        "id" => "illegal-copy-line",
        "setup" => %{
          "alice" => %{
            "battlefield" => [%{"elves" => "Llanowar Elves"}, %{"card" => "Island", "count" => 4}],
            "hand" => [%{"effigy" => "Machine God's Effigy"}]
          },
          "bob" => %{}
        },
        "steps" => [
          %{"cast" => %{"card" => "effigy"}},
          %{"pass_until" => "stack_empty", "choices" => %{"alice" => %{"choose" => ["elves"]}}},
          %{"illegal" => %{"activate" => %{"card" => "effigy", "line" => line}}}
        ]
      }

      result = Runner.run_scenario(scenario, "test.yaml", store)
      assert result.status == :fail
      assert result.reason =~ reason
    end
  end

  test "adapter fails on unused choice and unanswered prompt", %{store: store} do
    unused_scenario = %{
      "id" => "unused-choice",
      "setup" => %{
        "alice" => %{"hand" => [%{"p" => "Plains"}]}
      },
      "steps" => [
        %{"play_land" => "p", "choices" => %{"alice" => %{"discard" => ["p"]}}}
      ]
    }

    res = Runner.run_scenario(unused_scenario, "test.yaml", store)
    assert res.status == :fail
    assert res.reason =~ "unused choices"

    unanswered_scenario = %{
      "id" => "unanswered-discard",
      "setup" => %{
        "turn" => %{"active" => "alice", "step" => "end"},
        "alice" => %{
          "hand" => [
            %{"a" => "Bear Cub"},
            %{"b" => "Savannah Lions"},
            %{"card" => "Plains", "count" => 7}
          ]
        }
      },
      "steps" => [
        %{"pass_until" => "upkeep"}
      ]
    }

    res2 = Runner.run_scenario(unanswered_scenario, "test.yaml", store)
    assert res2.status == :fail
    assert res2.reason =~ "unanswered question"
  end

  test "adapter fails when an illegal step or illegal choice is accepted, or when pay has a bad label",
       %{store: store} do
    accepted_illegal_step = %{
      "id" => "illegal-accepted",
      "setup" => %{
        "alice" => %{"hand" => [%{"p" => "Plains"}]}
      },
      "steps" => [
        %{"illegal" => %{"play_land" => "p"}}
      ]
    }

    res = Runner.run_scenario(accepted_illegal_step, "test.yaml", store)
    assert res.status == :fail
    assert res.reason =~ "illegal step was accepted"

    bad_pay_label = %{
      "id" => "bad-pay-label",
      "setup" => %{
        "alice" => %{
          "battlefield" => [%{"card" => "Forest", "count" => 2}],
          "hand" => [%{"cub" => "Bear Cub"}]
        }
      },
      "steps" => [
        %{"illegal" => %{"cast" => %{"card" => "cub", "pay" => ["nonexistent_typo_label"]}}}
      ]
    }

    res_typo = Runner.run_scenario(bad_pay_label, "test.yaml", store)
    assert res_typo.status == :fail
    assert res_typo.reason =~ "not found"

    accepted_illegal_choice = %{
      "id" => "illegal-choice-accepted",
      "setup" => %{
        "turn" => %{"active" => "alice", "step" => "end"},
        "alice" => %{
          "hand" => [
            %{"a" => "Bear Cub"},
            %{"b" => "Savannah Lions"},
            %{"card" => "Plains", "count" => 7}
          ]
        }
      },
      "steps" => [
        %{
          "pass_until" => "upkeep",
          "choices" => %{
            "alice" => %{
              "illegal" => %{"discard" => ["a", "b"]},
              "discard" => ["a", "b"]
            }
          }
        }
      ]
    }

    res2 = Runner.run_scenario(accepted_illegal_choice, "test.yaml", store)
    assert res2.status == :fail
    assert res2.reason =~ "illegal choice"
  end

  test "pass_until after illegal attack advances to next turn's declare_attackers, never the current one",
       %{store: store} do
    scenario = %{
      "id" => "pass-until-after-illegal-attack",
      "setup" => %{
        "alice" => %{
          "battlefield" => [%{"tapped_cub" => %{"card" => "Bear Cub", "tapped" => true}}]
        },
        "bob" => %{}
      },
      "steps" => [
        %{"illegal" => %{"attack" => ["tapped_cub"]}},
        %{"pass_until" => "declare_attackers"},
        %{"expect" => %{"priority" => "bob"}}
      ]
    }

    res = Runner.run_scenario(scenario, "test.yaml", store)
    assert res.status == :pass
  end

  test "includes matches without replacement and top requires labels", %{store: store} do
    dup_includes = %{
      "id" => "dup-includes",
      "setup" => %{
        "alice" => %{"hand" => ["Plains"]}
      },
      "steps" => [
        %{"expect" => %{"alice" => %{"hand" => %{"includes" => ["Plains", "Plains"]}}}}
      ]
    }

    res = Runner.run_scenario(dup_includes, "test.yaml", store)
    assert res.status == :fail

    top_by_name = %{
      "id" => "top-by-name",
      "setup" => %{
        "alice" => %{"library" => [%{"p" => "Plains"}], "filler" => 0}
      },
      "steps" => [
        %{"expect" => %{"alice" => %{"library" => %{"top" => ["Plains"]}}}}
      ]
    }

    res2 = Runner.run_scenario(top_by_name, "test.yaml", store)
    assert res2.status == :fail
  end

  test "adapter blocks unsupported cards, unsupported counters, unknown setup options, and unsupported illegal keys",
       %{store: store} do
    unsupported_in_illegal = %{
      "id" => "blocked-illegal",
      "setup" => %{"alice" => %{"hand" => [%{"c" => "Bear Cub"}]}},
      "steps" => [%{"illegal" => %{"cast" => %{"card" => "c", "using" => "escape"}}}]
    }

    assert %{status: :blocked} = Runner.run_scenario(unsupported_in_illegal, "test.yaml", store)

    unsupported_counter = %{
      "id" => "blocked-unsupported-counter",
      "setup" => %{
        "alice" => %{
          "battlefield" => [%{"c" => %{"card" => "Bear Cub", "counters" => %{"shield" => 1}}}]
        }
      },
      "steps" => []
    }

    assert %{status: :blocked} = Runner.run_scenario(unsupported_counter, "test.yaml", store)

    unknown_opt = %{
      "id" => "blocked-unknown-opt",
      "setup" => %{
        "alice" => %{"battlefield" => [%{"c" => %{"card" => "Bear Cub", "mystery_flag" => true}}]}
      },
      "steps" => []
    }

    assert %{status: :blocked} = Runner.run_scenario(unknown_opt, "test.yaml", store)
  end

  test "Batch T adapter strictness: name null/list, face_down, unused special.x, empty helper list, out-of-range activate.ability, and library_order map",
       %{store: store} do
    # 1. `name: null` fails on face-up permanent; `face_down: true` fails on face-up permanent
    name_null_fail = %{
      "id" => "name-null-on-face-up",
      "setup" => %{"alice" => %{"battlefield" => [%{"c" => "Bear Cub"}]}},
      "steps" => [%{"expect" => %{"c" => %{"name" => nil}}}]
    }

    assert %{status: :fail} = Runner.run_scenario(name_null_fail, "test.yaml", store)

    fd_true_fail = %{
      "id" => "face-down-on-face-up",
      "setup" => %{"alice" => %{"battlefield" => [%{"c" => "Bear Cub"}]}},
      "steps" => [%{"expect" => %{"c" => %{"face_down" => true}}}]
    }

    assert %{status: :fail} = Runner.run_scenario(fd_true_fail, "test.yaml", store)

    # 2. `name: [A, B]` passes on off-stack split card and fails on mismatch
    split_names_ok = %{
      "id" => "split-names-list-ok",
      "setup" => %{"alice" => %{"hand" => [%{"ff" => "Fast // Furious"}]}},
      "steps" => [%{"expect" => %{"ff" => %{"name" => ["Fast", "Furious"]}}}]
    }

    assert %{status: :pass} = Runner.run_scenario(split_names_ok, "test.yaml", store)

    split_names_fail = %{
      "id" => "split-names-list-fail",
      "setup" => %{"alice" => %{"hand" => [%{"ff" => "Fast // Furious"}]}},
      "steps" => [%{"expect" => %{"ff" => %{"name" => ["Fast", "Wrong"]}}}]
    }

    assert %{status: :fail} = Runner.run_scenario(split_names_fail, "test.yaml", store)

    # 3. Empty `convoke: []` on a normal cast must fail as unused answer (Finding #8)
    empty_convoke = %{
      "id" => "empty-convoke-unused",
      "setup" => %{
        "alice" => %{
          "hand" => [%{"c" => "Bear Cub"}],
          "battlefield" => [%{"f1" => "Forest"}, %{"f2" => "Forest"}]
        }
      },
      "steps" => [
        %{"cast" => %{"card" => "c", "pay" => ["f1", "f2"], "convoke" => []}}
      ]
    }

    assert %{status: :fail, reason: reason} =
             Runner.run_scenario(empty_convoke, "test.yaml", store)

    assert String.contains?(reason, "convoke")

    # 4. Unused `x` on a non-X special action must fail as unused answer (Finding #6)
    unused_special_x = %{
      "id" => "unused-special-x",
      "setup" => %{
        "alice" => %{
          "hand" => [%{"s" => "Saw It Coming"}],
          "battlefield" => [%{"i1" => "Island"}, %{"i2" => "Island"}]
        }
      },
      "steps" => [
        %{"special" => %{"card" => "s", "action" => "foretell", "pay" => ["i1", "i2"], "x" => 1}}
      ]
    }

    assert %{status: :fail, reason: x_reason} =
             Runner.run_scenario(unused_special_x, "test.yaml", store)

    assert String.contains?(x_reason, "x")

    # 5. Out-of-range `activate.ability` must not fall back to ability 1 (Finding #5)
    bad_ability_idx = %{
      "id" => "out-of-range-activate-ability",
      "setup" => %{"alice" => %{"battlefield" => [%{"i1" => "Island"}]}},
      "steps" => [%{"illegal" => %{"activate" => %{"card" => "i1", "line" => 1, "ability" => 2}}}]
    }

    assert %{status: :fail, reason: "unresolved activation " <> _} =
             Runner.run_scenario(bad_ability_idx, "test.yaml", store)

    # 6. `library_order: { top: [...], bottom: [...] }` map form accepted by Preflight & ChoicePool
    lib_order_map_scen = %{
      "id" => "library-order-map-form",
      "setup" => %{
        "alice" => %{
          "hand" => [%{"imp" => "Impulse"}],
          "battlefield" => [%{"i1" => "Island"}, %{"i2" => "Island"}],
          "library" => [
            %{"a" => "Plains"},
            %{"b" => "Mountain"},
            %{"c" => "Forest"},
            %{"d" => "Swamp"}
          ]
        }
      },
      "steps" => [
        %{"cast" => %{"card" => "imp", "pay" => ["i1", "i2"]}},
        %{
          "pass_until" => "stack_empty",
          "choices" => %{
            "alice" => %{
              "choose" => ["a"],
              "library_order" => %{"bottom" => ["d", "c", "b"]}
            }
          }
        },
        %{"expect" => %{"alice" => %{"library" => %{"bottom" => ["d", "c", "b"]}}}}
      ]
    }

    assert %{status: :pass} = Runner.run_scenario(lib_order_map_scen, "test.yaml", store)
  end

  test "asked checks player prompt order and fails on wrong order or invalid shape", %{
    store: store
  } do
    scenario = fn asked ->
      %{
        "id" => "asked-order-check",
        "setup" => %{
          "turn" => %{"active" => "bob", "step" => "precombat_main"},
          "alice" => %{"battlefield" => [%{"alice_cub" => "Bear Cub"}]},
          "bob" => %{
            "battlefield" => [%{"bob_cub" => "Bear Cub"}, "Swamp"],
            "hand" => [%{"blood" => "Innocent Blood"}]
          }
        },
        "steps" => [
          %{"cast" => %{"card" => "blood"}},
          %{"pass" => "bob"},
          %{
            "pass" => "alice",
            "asked" => asked,
            "choices" => %{
              "bob" => %{"sacrifice" => ["bob_cub"]},
              "alice" => %{"sacrifice" => ["alice_cub"]}
            }
          }
        ]
      }
    end

    assert %{status: :pass} = Runner.run_scenario(scenario.(["bob", "alice"]), "test.yaml", store)

    assert %{status: :fail, reason: reason} =
             Runner.run_scenario(scenario.(["alice", "bob"]), "test.yaml", store)

    assert reason =~ "asked order mismatch"

    assert %{status: :blocked} =
             Runner.run_scenario(scenario.(["bob", "bob"]), "test.yaml", store)
  end

  test "phased_out expectation passes on matching status and fails on mismatch", %{store: store} do
    phased_out_scenario = fn expect_out, expect_in ->
      %{
        "id" => "phased-out-check",
        "setup" => %{
          "alice" => %{
            "battlefield" => [
              %{"efreet" => "Rainbow Efreet"},
              %{"card" => "Island", "count" => 2}
            ]
          },
          "bob" => %{}
        },
        "steps" => [
          %{"expect" => %{"efreet" => %{"phased_out" => expect_in}}},
          %{"activate" => %{"card" => "efreet", "line" => 2}},
          %{"pass_until" => "stack_empty"},
          %{"expect" => %{"efreet" => %{"phased_out" => expect_out}}}
        ]
      }
    end

    assert %{status: :pass} =
             Runner.run_scenario(phased_out_scenario.(true, false), "test.yaml", store)

    assert %{status: :fail, reason: reason_in} =
             Runner.run_scenario(phased_out_scenario.(true, true), "test.yaml", store)

    assert reason_in =~ "efreet.phased_out: expected true, got false"

    assert %{status: :fail, reason: reason_out} =
             Runner.run_scenario(phased_out_scenario.(false, false), "test.yaml", store)

    assert reason_out =~ "efreet.phased_out: expected false, got true"

    assert %{status: :blocked} =
             Runner.run_scenario(phased_out_scenario.("yes", false), "test.yaml", store)
  end

  test "replacement_order { each: [...] } answers sequential prompts and fails on swapped or bad lists",
       %{store: store} do
    prismari_scenario = fn replacement_order ->
      %{
        "id" => "replacement-order-each-check",
        "setup" => %{
          "alice" => %{
            "battlefield" => [
              %{"tyrant" => "Twinflame Tyrant"},
              %{"rip" => "Rest in Peace"},
              %{"card" => "Island", "count" => 2},
              "Mountain"
            ],
            "hand" => [%{"command" => "Prismari Command"}]
          },
          "bob" => %{
            "filler" => 0,
            "battlefield" => [
              %{"armor" => "Urza's Armor"},
              %{"weapon" => "Legacy Weapon"}
            ]
          }
        },
        "steps" => [
          %{
            "cast" => %{
              "card" => "command",
              "mode" => [1, 4],
              "targets" => [["bob"], ["weapon"]]
            }
          },
          %{"pass" => "alice"},
          %{
            "pass" => "bob",
            "choices" => %{"bob" => %{"replacement_order" => replacement_order}}
          },
          %{"expect" => %{"bob" => %{"life" => 18}, "weapon" => %{"zone" => "library"}}}
        ]
      }
    end

    assert %{status: :pass} =
             Runner.run_scenario(
               prismari_scenario.(%{"each" => [["armor", "tyrant"], ["weapon", "rip"]]}),
               "test.yaml",
               store
             )

    # Swapping the two replacement lists fails because the first event offers [armor, tyrant].
    assert %{status: :fail, reason: swapped_reason} =
             Runner.run_scenario(
               prismari_scenario.(%{"each" => [["weapon", "rip"], ["armor", "tyrant"]]}),
               "test.yaml",
               store
             )

    assert swapped_reason =~ "replacement_order"

    # Swapping order within an entry changes the damage math from 18 to 17 life and fails expect.
    assert %{status: :fail, reason: life_reason} =
             Runner.run_scenario(
               prismari_scenario.(%{"each" => [["tyrant", "armor"], ["weapon", "rip"]]}),
               "test.yaml",
               store
             )

    assert life_reason =~ "bob.life: expected 18, got 17"

    # Extra entry fails as unused choice.
    assert %{status: :fail, reason: unused_reason} =
             Runner.run_scenario(
               prismari_scenario.(%{
                 "each" => [["armor", "tyrant"], ["weapon", "rip"], ["armor", "tyrant"]]
               }),
               "test.yaml",
               store
             )

    assert unused_reason =~ "unused choices: bob.replacement_order"

    # Single-entry each is blocked by preflight.
    assert %{status: :blocked} =
             Runner.run_scenario(
               prismari_scenario.(%{"each" => [["armor", "tyrant"]]}),
               "test.yaml",
               store
             )
  end

  test "lacks_ability checks own, granted, intrinsic, crew, and copy-added activated abilities",
       %{
         store: store
       } do
    pass_scen = %{
      "id" => "lacks-ability-pass",
      "setup" => %{
        "alice" => %{
          "battlefield" => [
            %{"aspirant" => "Blood Aspirant"},
            %{"surgeons" => "Wire Surgeons"},
            %{"sink" => "Snowfield Sinkhole"}
          ],
          "graveyard" => [%{"cub" => "Bear Cub"}]
        }
      },
      "steps" => [
        %{
          "expect" => %{
            "aspirant" => %{"lacks_ability" => [%{"line" => 1}]},
            "cub" => %{"lacks_ability" => [%{"line" => 2, "from" => "surgeons"}]},
            "sink" => %{"lacks_ability" => [%{"line" => 1, "ability" => 3}]}
          }
        }
      ]
    }

    assert %{status: :pass} = Runner.run_scenario(pass_scen, "test.yaml", store)

    for {label, setup_entry, entry} <- [
          {"aspirant", %{"aspirant" => "Blood Aspirant"}, %{"line" => 2}},
          {"caravan", %{"caravan" => "Cultivator's Caravan"}, %{"line" => 2}},
          {"plains", %{"plains" => "Plains"}, %{"line" => 1}},
          {"sink", %{"sink" => "Snowfield Sinkhole"}, %{"line" => 1, "ability" => 2}}
        ] do
      fail_scen = %{
        "id" => "lacks-ability-present-#{label}",
        "setup" => %{"alice" => %{"battlefield" => [setup_entry]}},
        "steps" => [%{"expect" => %{label => %{"lacks_ability" => [entry]}}}]
      }

      assert %{status: :fail, reason: reason} = Runner.run_scenario(fail_scen, "test.yaml", store)
      assert reason =~ "unexpectedly has activated ability"
    end

    active_grant_fail = %{
      "id" => "lacks-ability-active-grant",
      "setup" => %{
        "alice" => %{
          "battlefield" => [%{"surgeons" => "Wire Surgeons"}],
          "graveyard" => [%{"mascot" => "Three Tree Mascot"}]
        }
      },
      "steps" => [
        %{
          "expect" => %{
            "mascot" => %{"lacks_ability" => [%{"line" => 2, "from" => "surgeons"}]}
          }
        }
      ]
    }

    assert %{status: :fail, reason: grant_reason} =
             Runner.run_scenario(active_grant_fail, "test.yaml", store)

    assert grant_reason =~ "unexpectedly has activated ability"

    copy_added_fail = %{
      "id" => "lacks-ability-copy-added",
      "setup" => %{
        "alice" => %{
          "battlefield" => [%{"elves" => "Llanowar Elves"}, %{"card" => "Island", "count" => 4}],
          "hand" => [%{"effigy" => "Machine God's Effigy"}]
        }
      },
      "steps" => [
        %{"cast" => %{"card" => "effigy"}},
        %{"pass_until" => "stack_empty", "choices" => %{"alice" => %{"choose" => ["elves"]}}},
        %{"expect" => %{"effigy" => %{"lacks_ability" => [%{"line" => 2}]}}}
      ]
    }

    assert %{status: :fail, reason: copy_reason} =
             Runner.run_scenario(copy_added_fail, "test.yaml", store)

    assert copy_reason =~ "unexpectedly has activated ability"

    for bad_val <- [
          [],
          [%{"line" => 0}],
          [%{"line" => 1, "ability" => 0}],
          [%{"line" => 1, "from" => "alice"}],
          [%{"line" => 1, "extra" => true}]
        ] do
      blocked_scen = %{
        "id" => "lacks-ability-blocked",
        "setup" => %{"alice" => %{"battlefield" => [%{"c" => "Bear Cub"}]}},
        "steps" => [%{"expect" => %{"c" => %{"lacks_ability" => bad_val}}}]
      }

      assert %{status: :blocked} = Runner.run_scenario(blocked_scen, "test.yaml", store)
    end

    unknown_from = %{
      "id" => "lacks-ability-unknown-from",
      "setup" => %{"alice" => %{"battlefield" => [%{"c" => "Bear Cub"}]}},
      "steps" => [
        %{"expect" => %{"c" => %{"lacks_ability" => [%{"line" => 1, "from" => "ghost"}]}}}
      ]
    }

    assert %{status: :fail, reason: unk_reason} =
             Runner.run_scenario(unknown_from, "test.yaml", store)

    assert unk_reason =~ "unknown from label"
  end
end
