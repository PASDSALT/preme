defmodule Preme.SliceT06ForOnTriggerEntriesTest do
  @moduledoc """
  Slice t06 (docs/core/40): `for` on trigger entries.

  Covers the engine metadata a trigger instance carries about the object its trigger
  event names (CR 603.2, 603.3b–d, 608.2h), the 2026-12-10 interchangeable-triggers
  rule, the adapter's `for` matching in `stack` expectations, `trigger_order` and
  `trigger_targets`, and every strictness case the batch names.
  """
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.Events
  alias Preme.IR.Eval
  alias Preme.Oracle.ChoicePool
  alias Preme.Oracle.Runner
  alias Preme.Oracle.Setup
  alias Preme.Oracle.StepExecutor
  alias Preme.PendingTrigger
  alias Preme.Projection
  alias Preme.TargetSpec
  alias Preme.TestCardStore
  alias Preme.Triggers

  setup_all do
    {:ok, store: TestCardStore.default!()}
  end

  defp run(store, scenario) do
    Runner.run_scenario(Map.put_new(scenario, "id", "t06"), "test.yaml", store)
  end

  # --- Engine: the object the trigger event names ----------------------------

  describe "Eval.triggering_object_id/2" do
    test "names the object subject for object-subjected triggers" do
      assert Eval.triggering_object_id({:object, 7}, nil) == 7
    end

    test "returns nil for player-subjected batch and attacker-count triggers" do
      # CR 603.2: `:sacrificed_batch` carries the first sacrificed permanent's move
      # event and `{:attacks_with_count, n}` a DeclareAttackers event, but the trigger
      # event itself names no object, so the instance must not borrow one.
      sac_ev = %Events.MoveZone{object_id: 3, from: :battlefield, to: :graveyard}
      assert Eval.triggering_object_id({:player, :alice}, sac_ev) == nil

      one_attacker = %Events.DeclareAttackers{player_id: :alice, attackers: %{5 => :alice}}
      assert Eval.triggering_object_id({:player, :alice}, one_attacker) == nil

      assert Eval.triggering_object_id({:player, :alice}, %Events.DeclareAttackers{
               player_id: :alice,
               attackers: %{}
             }) == nil
    end

    test "falls back to the event object for other subjects" do
      etb = %Events.MoveZone{object_id: 1, from: :hand, to: :battlefield, new_object_id: 9}
      assert Eval.triggering_object_id({:noncombat_damage, 1, :bob}, etb) == 9
      assert Eval.triggering_object_id(nil, etb) == 9

      assert Eval.triggering_object_id(nil, %Events.LifeChange{
               player_id: :alice,
               delta: 2,
               new_life: 22
             }) == nil
    end
  end

  describe "Triggers.refers_to_event_object?/1" do
    test "detects :triggering_object in the effect" do
      assert Triggers.refers_to_event_object?(%{effect: {:seq, [{:destroy, :triggering_object}]}})
    end

    test "ignores abilities whose effect does not refer to the event object" do
      refute Triggers.refers_to_event_object?(%{
               effect: {:create_token, :controller, {:custom, %{types: [:creature]}, []}, 1}
             })
    end

    test "inspects condition, target filters and mode specs" do
      assert Triggers.refers_to_event_object?(%{condition: {:has, :triggering_object}})

      spec = %Preme.TargetSpec{id: :t1, filter: {:same_name_as, :triggering_object}}
      assert Triggers.refers_to_event_object?(%{targets: [spec]})

      mode = %Preme.ModeSpec{id: 1, label: "m", effect: {:destroy, :triggering_object}}
      assert Triggers.refers_to_event_object?(%{modes: [mode]})
    end

    test "never attributes a nested trigger's, granted ability's or custom code's references" do
      refute Triggers.refers_to_event_object?(%{
               effect: {:create_delayed_trigger, %{body: {:destroy, :triggering_object}}}
             })

      assert Triggers.refers_to_event_object?(%{
               effect: {:create_delayed_trigger, %{tracked_source: :triggering_move}}
             })

      refute Triggers.refers_to_event_object?(%{
               effect: {:layer6, {:grant_ability, %{effect: {:destroy, :triggering_object}}}}
             })

      refute Triggers.refers_to_event_object?(%{
               effect: {:custom, %{types: [:creature]}, [{:destroy, :triggering_object}]}
             })

      refute Triggers.refers_to_event_object?(%{
               effect: {:queue_reflexive_trigger, {:destroy, :triggering_object}}
             })
    end

    test "ignores trigger_condition and trigger filters" do
      refute Triggers.refers_to_event_object?(%{trigger_condition: :triggering_object})

      refute Triggers.refers_to_event_object?(%{
               filter: {:predicate, {:same_name_as, :triggering_object}}
             })
    end
  end

  describe "Triggers.for_entity_id/1" do
    defp trig(extra) do
      Map.merge(
        %{
          event: {:any_of, [:blocks_creature, :becomes_blocked_by]},
          filter: :self,
          effect: {:destroy, :triggering_object},
          triggering_object_entity_id: 42
        },
        extra
      )
    end

    test "returns the event object's entity_id for a referring two-object trigger" do
      assert Triggers.for_entity_id(trig(%{})) == 42
    end

    test "returns nil when the text does not refer to the event object" do
      assert Triggers.for_entity_id(trig(%{effect: {:gain_life, 1}})) == nil
    end

    test "returns nil for self-only :self triggers (Persist, Undying, Cascade, Storm)" do
      persist = trig(%{event: :dies})
      assert Triggers.refers_to_event_object?(persist)
      assert Triggers.for_entity_id(persist) == nil

      storm = trig(%{event: :cast_spell, effect: {:copy_spell, :triggering_object, %{}}})
      assert Triggers.for_entity_id(storm) == nil
    end

    test "returns nil when the event names no object entity" do
      assert Triggers.for_entity_id(trig(%{triggering_object_entity_id: nil})) == nil
    end

    test "returns the answer a summary or `stack_data` already computed" do
      # `push_trigger_to_stack/4` builds `stack_data` without `:event` and `:filter`, so a
      # self-only trigger (Persist, Undying, Cascade, Storm) must not be recomputed into
      # having an identity: the value computed when the trigger was queued stands.
      stack_data = %{
        kind: :triggered_ability,
        source_entity_id: 100,
        effect: {:put_counter, :triggering_object, {:type, :plus1plus1}, 1},
        condition: nil,
        targets: [],
        modes: [],
        triggering_object_entity_id: 42,
        for_entity_id: nil
      }

      assert Triggers.for_entity_id(stack_data) == nil

      prompt_summary = %{event: :dies, filter: :self, for_entity_id: 77}
      assert Triggers.for_entity_id(prompt_summary) == 77
    end
  end

  describe "PendingTrigger :safe serialization" do
    test "round-trips the trigger event's object metadata" do
      trigger = %PendingTrigger{
        id: 1,
        controller_id: :alice,
        ability_id: {:line, 1},
        line: 1,
        event: {:any_of, [:blocks_creature, :becomes_blocked_by]},
        event_object: %{object_id: 7, entity_id: 42, refers?: true}
      }

      assert {:ok, back} =
               trigger |> :erlang.term_to_binary() |> safe_binary_to_term()

      assert back.event_object == %{object_id: 7, entity_id: 42, refers?: true}
    end
  end

  defp safe_binary_to_term(bin) do
    {:ok, :erlang.binary_to_term(bin, [:safe])}
  rescue
    _ -> :error
  end

  # --- Engine: the cached answer survives mode selection (CR 603.3c) ----------

  describe "Triggers.for_entity_id/1 after handle_trigger_choose_modes/4" do
    test "keeps the event object's entity_id when the chosen mode does not refer to it" do
      store = TestCardStore.default!()
      {:ok, state, labels} = Setup.build(venom_setup(), store)
      eid = Map.fetch!(labels, "wurm")
      oid = Projection.omniscient(state).entity_to_object |> Map.fetch!(eid)

      refers = %Preme.ModeSpec{
        id: 1,
        label: "Destroy it",
        targets: [],
        effect: {:destroy, :triggering_object}
      }

      plain = %Preme.ModeSpec{
        id: 2,
        label: "Gain 1 life",
        targets: [],
        effect: {:change_life, :gain, :controller, 1}
      }

      trig = %PendingTrigger{
        id: 1,
        controller_id: :alice,
        source_object_id: oid,
        source_entity_id: eid,
        ability_id: {:line, 1},
        line: 1,
        # A two-object `:self` event: the source matches while the event names the other
        # creature, so `for` has an identity here.
        event: {:any_of, [:blocks_creature, :becomes_blocked_by]},
        filter: :self,
        modes: [refers, plain],
        mode_count: 1,
        event_object: %{object_id: 55, entity_id: 900, refers?: true}
      }

      {:awaiting_input, :alice, prompt, state1, _events} =
        Triggers.flush_pending(
          %{state | pending_triggers: [trig]},
          [],
          {__MODULE__, :on_flush_done, %{}}
        )

      assert prompt.kind == :choose_modes
      # The mode prompt still knows the instance's event object.
      assert prompt.options.for_entity_id == 900

      # CR 603.3c: the ability on the stack keeps the text of the ability that created it,
      # so choosing the mode that does not refer must not drop the instance's `for`.
      {mod, fun, ctx} = prompt.continuation
      {:ok, _state2, events} = apply(mod, fun, [state1, prompt, [2], ctx])

      stacked = Enum.find(events, &match?(%Events.TriggerStacked{}, &1))
      assert stacked.stack_data.refers_to_event_object? == true
      assert stacked.stack_data.for_entity_id == 900
      assert Triggers.for_entity_id(stacked.stack_data) == 900
    end
  end

  @doc false
  def on_flush_done(state, _ctx, events), do: {:ok, state, events}

  defp venom_setup do
    %{
      "setup" => %{
        "alice" => %{"battlefield" => [%{"wurm" => "Engulfing Slagwurm"}]},
        "bob" => %{}
      }
    }
  end

  # --- ChoicePool: `for` on a trigger_targets entry --------------------------

  describe "ChoicePool trigger_targets entry matching" do
    @labels %{"wurm" => 100, "archdruid" => 200, "elves" => 300}

    defp pool(entries), do: ChoicePool.new(%{"alice" => %{"trigger_targets" => entries}})

    test "an entry's `for` matches only the instance whose event names that object" do
      entries = [
        %{"trigger" => "wurm", "for" => "archdruid", "targets" => ["x"]},
        %{"trigger" => "wurm", "for" => "elves", "targets" => ["y"]}
      ]

      # The prompt trigger naming `elves` pops the entry whose `for` names `elves`.
      assert {:ok, %{"targets" => ["y"]}, _pool} =
               ChoicePool.pop_trigger_target(pool(entries), :alice, 100, 1, @labels,
                 from_entity_id: nil,
                 from_line: nil,
                 for_entity_id: 300
               )

      # An instance with no event object never matches an entry carrying `for`.
      assert :none ==
               ChoicePool.pop_trigger_target(pool(entries), :alice, 100, 1, @labels,
                 from_entity_id: nil,
                 from_line: nil,
                 for_entity_id: nil
               )

      # A `for` naming another object never matches.
      assert :none ==
               ChoicePool.pop_trigger_target(pool(entries), :alice, 100, 1, @labels,
                 from_entity_id: nil,
                 from_line: nil,
                 for_entity_id: 999
               )
    end

    test "an explicit `for` entry wins over one that omits it in a mixed list" do
      entries = [
        %{"trigger" => "wurm", "targets" => ["x"]},
        %{"trigger" => "wurm", "for" => "elves", "targets" => ["y"]}
      ]

      assert {:ok, %{"targets" => ["y"]}, _pool} =
               ChoicePool.pop_trigger_target(pool(entries), :alice, 100, 1, @labels,
                 from_entity_id: nil,
                 from_line: nil,
                 for_entity_id: 300
               )

      # Without an event object the bare entry is the only candidate.
      assert {:ok, %{"targets" => ["x"]}, _pool} =
               ChoicePool.pop_trigger_target(pool(entries), :alice, 100, 1, @labels,
                 from_entity_id: nil,
                 from_line: nil,
                 for_entity_id: nil
               )
    end
  end

  # --- End-to-end: Engulfing Slagwurm blocked by two creatures ---------------

  defp slagwurm_setup do
    %{
      "setup" => %{
        "alice" => %{"battlefield" => [%{"wurm" => "Engulfing Slagwurm"}]},
        "bob" => %{
          "battlefield" => [
            %{"archdruid" => "Elvish Archdruid"},
            %{"elves" => "Llanowar Elves"}
          ]
        }
      }
    }
  end

  defp slagwurm_block(order) do
    choices =
      if order do
        %{
          "choices" => %{
            "alice" => %{
              "trigger_order" =>
                Enum.map(order, fn lbl -> %{"trigger" => "wurm", "for" => lbl} end)
            }
          }
        }
      else
        %{}
      end

    Map.merge(%{"block" => %{"archdruid" => "wurm", "elves" => "wurm"}}, choices)
  end

  test "both orders: elves' trigger on top destroys it at 2/2 and gains four", %{store: store} do
    scenario =
      Map.merge(slagwurm_setup(), %{
        "id" => "order-elves-first",
        "steps" => [
          %{"attack" => ["wurm"]},
          slagwurm_block(["elves", "archdruid"]),
          %{
            "expect" => %{
              "stack" => [
                %{"trigger" => "wurm", "for" => "elves"},
                %{"trigger" => "wurm", "for" => "archdruid"}
              ]
            }
          },
          %{"pass" => "alice"},
          %{"pass" => "bob"},
          %{
            "expect" => %{
              "elves" => %{"zone" => "graveyard"},
              "archdruid" => %{"zone" => "battlefield"},
              "alice" => %{"life" => 22},
              "stack" => [%{"trigger" => "wurm", "for" => "archdruid"}]
            }
          },
          %{"pass" => "alice"},
          %{"pass" => "bob"},
          %{
            "expect" => %{
              "stack" => [],
              "archdruid" => %{"zone" => "graveyard"},
              "alice" => %{"life" => 24}
            }
          }
        ]
      })

    assert %{status: :pass} = run(store, scenario)
  end

  test "both orders: archdruid's trigger on top shrinks elves and gains three", %{store: store} do
    scenario =
      Map.merge(slagwurm_setup(), %{
        "id" => "order-archdruid-first",
        "steps" => [
          %{"attack" => ["wurm"]},
          slagwurm_block(["archdruid", "elves"]),
          %{
            "expect" => %{
              "stack" => [
                %{"trigger" => "wurm", "for" => "archdruid"},
                %{"trigger" => "wurm", "for" => "elves"}
              ]
            }
          },
          %{"pass" => "alice"},
          %{"pass" => "bob"},
          %{
            "expect" => %{
              "archdruid" => %{"zone" => "graveyard"},
              "elves" => %{"zone" => "battlefield", "power" => 1, "toughness" => 1},
              "alice" => %{"life" => 22},
              "stack" => [%{"trigger" => "wurm", "for" => "elves"}]
            }
          },
          %{"pass" => "alice"},
          %{"pass" => "bob"},
          %{
            "expect" => %{
              "stack" => [],
              "elves" => %{"zone" => "graveyard"},
              "alice" => %{"life" => 23}
            }
          }
        ]
      })

    assert %{status: :pass} = run(store, scenario)
  end

  test "omitting trigger_order when two instances name different objects fails loudly", %{
    store: store
  } do
    scenario =
      Map.merge(slagwurm_setup(), %{
        "id" => "no-order-given",
        "steps" => [
          %{"attack" => ["wurm"]},
          slagwurm_block(nil)
        ]
      })

    assert %{status: :fail, reason: reason} = run(store, scenario)
    assert reason =~ "unanswered question: order_triggers", reason
  end

  test "trigger_order entries without `for` fail as ambiguous", %{store: store} do
    for order <- [
          ["wurm", "wurm"],
          [%{"trigger" => "wurm", "for" => "elves"}, "wurm"],
          ["wurm", %{"trigger" => "wurm", "for" => "elves"}]
        ] do
      scenario =
        Map.merge(slagwurm_setup(), %{
          "id" => "for-omitted",
          "steps" => [
            %{"attack" => ["wurm"]},
            %{
              "block" => %{"archdruid" => "wurm", "elves" => "wurm"},
              "choices" => %{"alice" => %{"trigger_order" => order}}
            }
          ]
        })

      assert %{status: :fail, reason: reason} = run(store, scenario), inspect(order)
      assert reason =~ "specify `for`", "#{inspect(order)}: #{reason}"
    end
  end

  test "`for` naming an object no instance names fails", %{store: store} do
    scenario =
      Map.merge(slagwurm_setup(), %{
        "id" => "for-no-instance",
        "steps" => [
          %{"attack" => ["wurm"]},
          %{
            "block" => %{"archdruid" => "wurm", "elves" => "wurm"},
            "choices" => %{
              "alice" => %{
                "trigger_order" => [
                  %{"trigger" => "wurm", "for" => "elves"},
                  %{"trigger" => "wurm", "for" => "elves"}
                ]
              }
            }
          }
        ]
      })

    assert %{status: :fail, reason: reason} = run(store, scenario)
    assert reason =~ "did not match any pending trigger", reason
  end

  test "`for` naming an unknown label fails", %{store: store} do
    scenario =
      Map.merge(slagwurm_setup(), %{
        "id" => "for-unknown-label",
        "steps" => [
          %{"attack" => ["wurm"]},
          %{
            "block" => %{"archdruid" => "wurm", "elves" => "wurm"},
            "choices" => %{
              "alice" => %{
                "trigger_order" => [
                  %{"trigger" => "wurm", "for" => "elves"},
                  %{"trigger" => "wurm", "for" => "nobody"}
                ]
              }
            }
          }
        ]
      })

    assert %{status: :fail, reason: reason} = run(store, scenario)
    assert reason =~ "unknown label", reason
  end

  # --- Strictness: `for` where no instance needs one -------------------------

  test "`for` on a `spell` stack entry is blocked", %{store: store} do
    scenario = %{
      "id" => "for-on-spell",
      "setup" => %{"alice" => %{"hand" => [%{"p" => "Plains"}]}},
      "steps" => [
        %{"expect" => %{"stack" => [%{"spell" => "p", "for" => "p"}]}}
      ]
    }

    assert %{status: :blocked, reason: reason} = run(store, scenario)
    assert reason =~ "unsupported stack expectation item", reason
  end

  test "`for` on an `ability` stack entry is blocked", %{store: store} do
    scenario = %{
      "id" => "for-on-ability",
      "setup" => %{"alice" => %{"hand" => [%{"p" => "Plains"}]}},
      "steps" => [
        %{"expect" => %{"stack" => [%{"ability" => "p", "line" => 1, "for" => "p"}]}}
      ]
    }

    assert %{status: :blocked, reason: reason} = run(store, scenario)
    assert reason =~ "unsupported stack expectation item", reason
  end

  test "non-string `for` is blocked in trigger_order and in stack", %{store: store} do
    order_case = %{
      "id" => "for-not-string-order",
      "setup" => %{"alice" => %{"hand" => [%{"p" => "Plains"}]}},
      "steps" => [
        %{
          "pass" => "alice",
          "choices" => %{"alice" => %{"trigger_order" => [%{"trigger" => "p", "for" => 1}]}}
        }
      ]
    }

    assert %{status: :blocked, reason: reason} = run(store, order_case)
    assert reason =~ "unsupported trigger_order.for", reason

    stack_case = %{
      "id" => "for-not-string-stack",
      "setup" => %{"alice" => %{"hand" => [%{"p" => "Plains"}]}},
      "steps" => [%{"expect" => %{"stack" => [%{"trigger" => "p", "for" => 1}]}}]
    }

    assert %{status: :blocked, reason: reason} = run(store, stack_case)
    assert reason =~ "unsupported stack expectation item", reason
  end

  test "`for` on a trigger whose text does not refer to its event object fails", %{store: store} do
    # Soul Warden's life-gain trigger: the event names the entering creature but the
    # text does not refer to it, so `for` names nothing the instance knows.
    scenario = %{
      "id" => "for-on-nonreferring",
      "setup" => %{
        "alice" => %{
          "battlefield" => [
            %{"warden" => "Soul Warden"},
            %{"card" => "Plains", "count" => 4}
          ],
          "hand" => [%{"raise" => "Raise the Past"}],
          "graveyard" => [%{"cub" => "Bear Cub"}, %{"lions" => "Savannah Lions"}]
        },
        "bob" => %{"battlefield" => [%{"ceratops" => "Quakestrider Ceratops"}]}
      },
      "steps" => [
        %{"cast" => %{"card" => "raise"}},
        %{"pass" => "alice"},
        # Raise the Past resolves as Bob passes, queueing both triggers and prompting
        # Alice inside this step, so the answer belongs to this step's pool.
        %{
          "pass" => "bob",
          "choices" => %{
            "alice" => %{
              "trigger_order" => [
                %{"trigger" => "warden", "for" => "cub"},
                %{"trigger" => "warden", "for" => "lions"}
              ]
            }
          }
        }
      ]
    }

    assert %{status: :fail, reason: reason} = run(store, scenario)
    assert reason =~ "does not refer to an event object", reason
  end

  # --- Interchangeability preserved ------------------------------------------

  test "two landfall-style instances whose text does not refer are auto-ordered", %{
    store: store
  } do
    # Soul Warden's "another creature enters" triggers are the landfall shape: the
    # trigger event names an object (here each entering creature) but the text does
    # not refer to it, so the two instances stay interchangeable and the adapter
    # orders them with no `trigger_order` given (SCENARIOS.md, interchangeable list).
    scenario = %{
      "id" => "nonreferring-auto-order",
      "setup" => %{
        "alice" => %{
          "battlefield" => [
            %{"warden" => "Soul Warden"},
            %{"card" => "Plains", "count" => 4}
          ],
          "hand" => [%{"raise" => "Raise the Past"}],
          "graveyard" => [%{"cub" => "Bear Cub"}, %{"lions" => "Savannah Lions"}]
        },
        "bob" => %{"battlefield" => [%{"ceratops" => "Quakestrider Ceratops"}]}
      },
      "steps" => [
        %{"cast" => %{"card" => "raise"}},
        %{"pass" => "alice"},
        %{"pass" => "bob"},
        %{"pass_until" => "stack_empty"},
        %{
          "expect" => %{
            "alice" => %{"life" => 22},
            "cub" => %{"zone" => "battlefield"},
            "lions" => %{"zone" => "battlefield"}
          }
        }
      ]
    }

    assert %{status: :pass} = run(store, scenario)
  end

  test "a non-string `trigger` label in trigger_order is blocked", %{store: store} do
    scenario = %{
      "id" => "trigger-order-not-string",
      "setup" => %{"alice" => %{"hand" => [%{"p" => "Plains"}]}},
      "steps" => [
        %{
          "pass" => "alice",
          "choices" => %{"alice" => %{"trigger_order" => [%{"trigger" => 1}]}}
        }
      ]
    }

    assert %{status: :blocked, reason: reason} = run(store, scenario)
    assert reason =~ "unsupported trigger_order entry", reason
  end

  test "`for` on a `trigger_targets` entry with no targets and no mode is blocked", %{
    store: store
  } do
    # The rules give no question to answer for a trigger with neither modes nor targets
    # (CR 603.3c–d), so such an entry is not an answer at all, `for` or not.
    scenario =
      Map.merge(slagwurm_setup(), %{
        "id" => "tt-for-no-question",
        "steps" => [
          %{"attack" => ["wurm"]},
          %{
            "block" => %{"archdruid" => "wurm", "elves" => "wurm"},
            "choices" => %{
              "alice" => %{
                "trigger_targets" => [
                  %{"trigger" => "wurm", "for" => "elves"},
                  %{"trigger" => "wurm", "for" => "archdruid"}
                ]
              }
            }
          }
        ]
      })

    assert %{status: :blocked, reason: reason} = run(store, scenario)
    assert reason =~ "unsupported trigger_targets entry without targets or mode", reason
  end

  # --- `trigger_targets` answers the stacking order too (CR 603.3b, 603.3c–d) ----

  # Two simultaneous deaths produce two targeted Stalking Vengeance triggers.
  # Each trigger refers to its own event. The caller must identify both instances
  # with `for` when choosing targets and ordering them on the stack.
  defp vengeance_setup do
    %{
      "setup" => %{
        "alice" => %{
          "battlefield" => [
            %{"vengeance" => "Stalking Vengeance"},
            %{"cub1" => "Bear Cub"},
            %{"cub2" => "Bear Cub"},
            %{"cub3" => "Bear Cub"}
          ]
        },
        "bob" => %{
          "battlefield" => [
            %{"cer1" => "Quakestrider Ceratops"},
            %{"cer2" => "Quakestrider Ceratops"}
          ]
        }
      }
    }
  end

  defp vengeance_tt(for1, for2) do
    [
      %{"trigger" => "vengeance", "for" => for1, "targets" => ["bob"]},
      %{"trigger" => "vengeance", "for" => for2, "targets" => ["bob"]}
    ]
  end

  defp vengeance_steps(tt, expected_stack \\ nil) do
    stacked =
      %{
        "expect" => %{
          "stack" =>
            expected_stack ||
              [
                %{"trigger" => "vengeance"},
                %{"trigger" => "vengeance"}
              ]
        }
      }

    [
      %{"attack" => ["cub1", "cub2"]},
      %{"block" => %{"cer1" => "cub1", "cer2" => "cub2"}},
      %{"pass" => "alice"},
      %{"pass" => "bob", "choices" => %{"alice" => %{"trigger_targets" => tt}}},
      stacked,
      %{"pass_until" => "stack_empty"},
      %{"expect" => %{"stack" => [], "bob" => %{"life" => 16}}}
    ]
  end

  test "`trigger_targets` with `for` orders the instances top-of-stack first", %{store: store} do
    scenario =
      Map.merge(vengeance_setup(), %{
        "id" => "tt-order-cub1-top",
        "steps" =>
          vengeance_steps(vengeance_tt("cub1", "cub2"), [
            %{"trigger" => "vengeance", "for" => "cub1"},
            %{"trigger" => "vengeance", "for" => "cub2"}
          ])
      })

    assert %{status: :pass} = run(store, scenario)
  end

  test "reversing the `trigger_targets` list reverses the stack", %{store: store} do
    scenario =
      Map.merge(vengeance_setup(), %{
        "id" => "tt-order-cub2-top",
        "steps" =>
          vengeance_steps(vengeance_tt("cub2", "cub1"), [
            %{"trigger" => "vengeance", "for" => "cub2"},
            %{"trigger" => "vengeance", "for" => "cub1"}
          ])
      })

    assert %{status: :pass} = run(store, scenario)
  end

  test "`trigger_targets` entries without `for` leave the order unanswered", %{store: store} do
    tt = [
      %{"trigger" => "vengeance", "targets" => ["bob"]},
      %{"trigger" => "vengeance", "targets" => ["bob"]}
    ]

    scenario =
      Map.merge(vengeance_setup(), %{
        "id" => "tt-no-for",
        "steps" => vengeance_steps(tt)
      })

    assert %{status: :fail, reason: reason} = run(store, scenario)
    assert reason =~ "unanswered question: order_triggers", reason
  end

  test "`trigger_targets` `for` naming an object no instance names fails", %{store: store} do
    scenario =
      Map.merge(vengeance_setup(), %{
        "id" => "tt-for-no-instance",
        "steps" => vengeance_steps(vengeance_tt("cub1", "cub3"))
      })

    assert %{status: :fail, reason: reason} = run(store, scenario)

    assert reason =~ "names an object no pending trigger instance names", reason
  end

  test "`trigger_targets` `for` naming an unknown label fails", %{store: store} do
    scenario =
      Map.merge(vengeance_setup(), %{
        "id" => "tt-for-unknown",
        "steps" => vengeance_steps(vengeance_tt("cub1", "nobody"))
      })

    assert %{status: :fail, reason: reason} = run(store, scenario)
    assert reason =~ "unknown label", reason
  end

  test "an `illegal.trigger_targets` entry whose `for` names no instance is never offered", %{
    store: store
  } do
    # `for` decides which instance an entry answers for, so an entry naming an object no
    # instance names matches no `:choose_targets` prompt: it stays unused and fails.
    scenario =
      Map.merge(vengeance_setup(), %{
        "id" => "tt-illegal-no-instance",
        "steps" => [
          %{"attack" => ["cub1", "cub2"]},
          %{"block" => %{"cer1" => "cub1", "cer2" => "cub2"}},
          %{"pass" => "alice"},
          %{
            "pass" => "bob",
            "choices" => %{
              "alice" => %{
                "illegal" => %{
                  "trigger_targets" => [
                    %{"trigger" => "vengeance", "for" => "cub3", "targets" => ["bob"]}
                  ]
                },
                "trigger_targets" => vengeance_tt("cub1", "cub2")
              }
            }
          },
          %{"pass_until" => "stack_empty"},
          %{"expect" => %{"stack" => [], "bob" => %{"life" => 16}}}
        ]
      })

    assert %{status: :fail, reason: reason} = run(store, scenario)
    assert reason =~ "unused choices: alice.illegal.trigger_targets", reason
  end

  test "an `illegal.trigger_targets` entry with a valid `for` is offered and refused", %{
    store: store
  } do
    # The `for` matches the instance being prompted, so the refused target is offered to it
    # and the game must refuse it (CR 115.1a: the ability targets a player or planeswalker).
    scenario =
      Map.merge(vengeance_setup(), %{
        "id" => "tt-illegal-refused",
        "steps" => [
          %{"attack" => ["cub1", "cub2"]},
          %{"block" => %{"cer1" => "cub1", "cer2" => "cub2"}},
          %{"pass" => "alice"},
          %{
            "pass" => "bob",
            "choices" => %{
              "alice" => %{
                "illegal" => %{
                  "trigger_targets" => [
                    %{"trigger" => "vengeance", "for" => "cub1", "targets" => ["cub2"]}
                  ]
                },
                "trigger_targets" => vengeance_tt("cub1", "cub2")
              }
            }
          },
          %{"pass_until" => "stack_empty"},
          %{"expect" => %{"stack" => [], "bob" => %{"life" => 16}}}
        ]
      })

    assert %{status: :pass} = run(store, scenario)
  end

  # --- `stack` expectations with `for` ---------------------------------------

  defp slagwurm_expect(store, expectation) do
    scenario =
      Map.merge(slagwurm_setup(), %{
        "id" => "slagwurm-expect",
        "steps" => [
          %{"attack" => ["wurm"]},
          %{
            "block" => %{"archdruid" => "wurm", "elves" => "wurm"},
            "choices" => %{
              "alice" => %{
                "trigger_order" => [
                  %{"trigger" => "wurm", "for" => "elves"},
                  %{"trigger" => "wurm", "for" => "archdruid"}
                ]
              }
            }
          },
          expectation
        ]
      })

    run(store, scenario)
  end

  test "a `stack` expectation in the wrong order fails", %{store: store} do
    res =
      slagwurm_expect(store, %{
        "expect" => %{
          "stack" => [
            %{"trigger" => "wurm", "for" => "archdruid"},
            %{"trigger" => "wurm", "for" => "elves"}
          ]
        }
      })

    assert %{status: :fail, reason: reason} = res
    assert reason =~ "expected stack", reason
  end

  test "a `stack` expectation with `for` on the wrong instance fails", %{store: store} do
    # Two entries, so the failure comes from `stack_entry_matches?/2`'s `for` check and
    # not from the stack having a different length.
    res =
      slagwurm_expect(store, %{
        "expect" => %{
          "stack" => [
            %{"trigger" => "wurm", "for" => "wurm"},
            %{"trigger" => "wurm", "for" => "archdruid"}
          ]
        }
      })

    assert %{status: :fail, reason: reason} = res
    assert reason =~ "expected stack", reason
  end

  test "a `stack` expectation with an unknown `for` label fails", %{store: store} do
    res =
      slagwurm_expect(store, %{
        "expect" => %{"stack" => [%{"trigger" => "wurm", "for" => "nobody"}]}
      })

    assert %{status: :fail, reason: reason} = res
    assert reason =~ "unknown label", reason
  end

  test "`from`, `line` and `for` on one stack entry are all matched", %{store: store} do
    # Neither trigger is granted, so an entry naming a granter cannot match even though
    # its `line` and `for` are right: every key is compared, not just the first.
    for first <- [
          %{"trigger" => "wurm", "from" => "wurm", "line" => 1, "for" => "elves"},
          %{"trigger" => "wurm", "from" => "wurm", "for" => "elves"}
        ] do
      res =
        slagwurm_expect(store, %{
          "expect" => %{
            "stack" => [first, %{"trigger" => "wurm", "for" => "archdruid"}]
          }
        })

      assert %{status: :fail, reason: reason} = res, inspect(first)
      assert reason =~ "expected stack", reason
    end
  end

  test "a bare entry matches any instance beside an explicit `for`", %{store: store} do
    res =
      slagwurm_expect(store, %{
        "expect" => %{
          "stack" => [%{"trigger" => "wurm"}, %{"trigger" => "wurm", "for" => "elves"}]
        }
      })

    assert %{status: :fail, reason: reason} = res
    # A bare entry matches the top instance only, so the second expectation slot is
    # compared against the other instance and fails: order still matters.
    assert reason =~ "expected stack", reason
  end

  # --- Projection hygiene ----------------------------------------------------

  test "projected order_triggers prompts leak none of the internal keys", %{store: store} do
    # Every projection the runner shows passes through PlainDataCheck, whose forbidden
    # keys now include the four internal ones, so a passing run proves the boundary holds.
    scenario =
      Map.merge(slagwurm_setup(), %{
        "id" => "projection-hygiene",
        "steps" => [
          %{"attack" => ["wurm"]},
          slagwurm_block(["elves", "archdruid"]),
          %{"pass" => "alice"},
          %{"pass" => "bob"},
          %{"pass" => "alice"},
          %{"pass" => "bob"}
        ]
      })

    assert %{status: :pass} = run(store, scenario)
  end

  # --- Regression tests: per-ability signature scoping in trigger_order ------

  defp put_custom_card(store, name, %CardDefinition{} = defn) do
    %{
      store
      | by_name: Map.put(store.by_name, name, defn),
        by_oracle_id: Map.put(store.by_oracle_id, defn.oracle_id, defn)
    }
  end

  describe "granted referring triggers in trigger_order" do
    defp granted_slayer_store(store) do
      # Equipment granting a referring becomes-blocked-by trigger ("Whenever this creature
      # becomes blocked by a creature, destroy that creature and you gain life equal to its
      # toughness") so double-blocking queues two granted instances naming different blockers.
      equip = %CardDefinition{
        layout: :normal,
        oracle_id: "test-t06-slayer-equip",
        name: "Test Slayer Equip",
        types: [:artifact],
        subtypes: ["Equipment"],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :static,
            filter: :attached,
            modifications: [
              {:layer6,
               {:grant_ability,
                %{
                  id: {:line, 1},
                  line: 1,
                  kind: :triggered,
                  event: :becomes_blocked_by,
                  filter: :self,
                  effect:
                    {:seq,
                     [
                       {:destroy, :triggering_object},
                       {:change_life, :gain, :controller,
                        {:object_stat, :toughness, :triggering_object}}
                     ]}
                }}}
            ]
          }
        ],
        supported?: true
      }

      put_custom_card(store, "Test Slayer Equip", equip)
    end

    defp granted_slayer_setup do
      %{
        "setup" => %{
          "alice" => %{
            "battlefield" => [
              %{"knight" => "Bear Cub"},
              %{"eq" => %{"card" => "Test Slayer Equip", "attached_to" => "knight"}}
            ]
          },
          "bob" => %{
            "battlefield" => [
              %{"archdruid" => "Elvish Archdruid"},
              %{"elves" => "Llanowar Elves"}
            ]
          }
        }
      }
    end

    test "omitting `for` on a later bare or map entry fails for granted referring triggers", %{
      store: store
    } do
      custom_store = granted_slayer_store(store)

      for order <- [
            [%{"trigger" => "knight", "from" => "eq", "for" => "elves"}, "knight"],
            ["knight", %{"trigger" => "knight", "from" => "eq", "for" => "elves"}],
            [
              %{"trigger" => "knight", "from" => "eq", "for" => "elves"},
              %{"trigger" => "knight", "from" => "eq"}
            ],
            ["knight", "knight"]
          ] do
        scenario =
          Map.merge(granted_slayer_setup(), %{
            "id" => "granted-for-omitted",
            "steps" => [
              %{"attack" => ["knight"]},
              %{
                "block" => %{"archdruid" => "knight", "elves" => "knight"},
                "choices" => %{"alice" => %{"trigger_order" => order}}
              }
            ]
          })

        assert %{status: :fail, reason: reason} = run(custom_store, scenario), inspect(order)
        assert reason =~ "specify `for`", "#{inspect(order)}: #{reason}"
      end
    end

    test "granted referring triggers with `for` on every entry pass in either order", %{
      store: store
    } do
      custom_store = granted_slayer_store(store)

      scenario =
        Map.merge(granted_slayer_setup(), %{
          "id" => "granted-for-explicit",
          "steps" => [
            %{"attack" => ["knight"]},
            %{
              "block" => %{"archdruid" => "knight", "elves" => "knight"},
              "choices" => %{
                "alice" => %{
                  "trigger_order" => [
                    %{"trigger" => "knight", "from" => "eq", "for" => "elves"},
                    %{"trigger" => "knight", "from" => "eq", "for" => "archdruid"}
                  ]
                }
              }
            },
            %{
              "expect" => %{
                "stack" => [
                  %{"trigger" => "knight", "from" => "eq", "for" => "elves"},
                  %{"trigger" => "knight", "from" => "eq", "for" => "archdruid"}
                ]
              }
            },
            %{"pass_until" => "stack_empty"},
            %{"expect" => %{"alice" => %{"life" => 24}}}
          ]
        })

      assert %{status: :pass} = run(custom_store, scenario)
    end
  end

  describe "printed and delayed referring triggers on one source in trigger_order" do
    defp printed_and_delayed_store(store, delayed_filter) do
      # Line 1: printed referring trigger on green creatures dying.
      # Line 2: activated ability creating a delayed referring trigger on `delayed_filter`
      # creatures dying (so it fires with `line: nil`).
      card = %CardDefinition{
        layout: :normal,
        oracle_id: "test-t06-printed-and-delayed",
        name: "Test Printed And Delayed",
        types: [:enchantment],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :triggered,
            event: :dies,
            filter: {:predicate, {:and, [{:type, :creature}, {:color, :green}]}},
            effect: {:change_life, :gain, :controller, {:object_stat, :power, :triggering_object}}
          },
          %{
            id: {:line, 2},
            line: 2,
            kind: :activated,
            cost: [],
            effect:
              {:create_delayed_trigger,
               %{
                 event: :dies,
                 filter: delayed_filter,
                 expires: :end_of_turn,
                 once?: false,
                 body: %{
                   targets: [],
                   effect:
                     {:change_life, :lose, :each_opponent,
                      {:object_stat, :power, :triggering_object}}
                 }
               }}
          }
        ],
        supported?: true
      }

      put_custom_card(store, "Test Printed And Delayed", card)
    end

    defp printed_and_delayed_setup do
      %{
        "setup" => %{
          "alice" => %{
            "battlefield" => [
              %{"src" => "Test Printed And Delayed"},
              %{"cub" => "Bear Cub"},
              %{"lions" => "Savannah Lions"}
            ]
          },
          "bob" => %{
            "battlefield" => [
              %{"cer1" => "Quakestrider Ceratops"},
              %{"cer2" => "Quakestrider Ceratops"}
            ]
          }
        }
      }
    end

    test "printed (line: 1) and delayed (line: nil) naming different objects pass in both orders",
         %{store: store} do
      custom_store =
        printed_and_delayed_store(store, {:and, [{:type, :creature}, {:color, :white}]})

      cases = [
        # Delayed first (bare and map), printed second.
        {
          ["src", %{"trigger" => "src", "line" => 1}],
          [
            %{"trigger" => "src", "for" => "lions"},
            %{"trigger" => "src", "line" => 1, "for" => "cub"}
          ]
        },
        {
          [%{"trigger" => "src"}, %{"trigger" => "src", "line" => 1}],
          [
            %{"trigger" => "src", "for" => "lions"},
            %{"trigger" => "src", "line" => 1, "for" => "cub"}
          ]
        },
        # Printed first, delayed second (bare and map — failed before per-signature scoping).
        {
          [%{"trigger" => "src", "line" => 1}, "src"],
          [
            %{"trigger" => "src", "line" => 1, "for" => "cub"},
            %{"trigger" => "src", "for" => "lions"}
          ]
        },
        {
          [%{"trigger" => "src", "line" => 1}, %{"trigger" => "src"}],
          [
            %{"trigger" => "src", "line" => 1, "for" => "cub"},
            %{"trigger" => "src", "for" => "lions"}
          ]
        }
      ]

      for {order, expected_stack} <- cases do
        scenario =
          Map.merge(printed_and_delayed_setup(), %{
            "id" => "printed-and-delayed-order",
            "steps" => [
              %{"activate" => %{"card" => "src", "line" => 2}},
              %{"pass_until" => "stack_empty"},
              %{"attack" => ["cub", "lions"]},
              %{"block" => %{"cer1" => "cub", "cer2" => "lions"}},
              %{"pass" => "alice"},
              %{"pass" => "bob", "choices" => %{"alice" => %{"trigger_order" => order}}},
              %{"expect" => %{"stack" => expected_stack}}
            ]
          })

        assert %{status: :pass} = run(custom_store, scenario), inspect(order)
      end
    end

    test "printed (line: 1) and delayed (line: nil) naming the same object pass with `for` in both orders",
         %{store: store} do
      custom_store =
        printed_and_delayed_store(store, {:and, [{:type, :creature}, {:color, :green}]})

      for {order, after_first} <- [
            {
              [
                %{"trigger" => "src", "for" => "cub"},
                %{"trigger" => "src", "line" => 1, "for" => "cub"}
              ],
              %{"alice" => %{"life" => 20}, "bob" => %{"life" => 18}}
            },
            {
              [
                %{"trigger" => "src", "line" => 1, "for" => "cub"},
                %{"trigger" => "src", "for" => "cub"}
              ],
              %{"alice" => %{"life" => 22}, "bob" => %{"life" => 20}}
            }
          ] do
        scenario =
          Map.merge(printed_and_delayed_setup(), %{
            "id" => "printed-and-delayed-same-obj",
            "steps" => [
              %{"activate" => %{"card" => "src", "line" => 2}},
              %{"pass_until" => "stack_empty"},
              %{"attack" => ["cub"]},
              %{"block" => %{"cer1" => "cub"}},
              %{"pass" => "alice"},
              %{"pass" => "bob", "choices" => %{"alice" => %{"trigger_order" => order}}},
              %{"pass" => "alice"},
              %{"pass" => "bob"},
              %{"expect" => after_first},
              %{"pass_until" => "stack_empty"},
              %{"expect" => %{"alice" => %{"life" => 22}, "bob" => %{"life" => 18}}}
            ]
          })

        assert %{status: :pass} = run(custom_store, scenario), inspect(order)
      end
    end

    test "two delayed referring triggers alongside a printed trigger still require `for`", %{
      store: store
    } do
      # Delayed trigger matches any creature dying -> two delayed instances (cub, lions)
      # plus one printed line: 1 instance (cub).
      custom_store = printed_and_delayed_store(store, {:type, :creature})

      for bad_order <- [
            [
              %{"trigger" => "src", "line" => 1},
              %{"trigger" => "src", "for" => "cub"},
              "src"
            ],
            [
              "src",
              %{"trigger" => "src", "for" => "cub"},
              %{"trigger" => "src", "line" => 1}
            ],
            [
              %{"trigger" => "src", "line" => 1},
              %{"trigger" => "src", "for" => "cub"},
              %{"trigger" => "src"}
            ]
          ] do
        scenario =
          Map.merge(printed_and_delayed_setup(), %{
            "id" => "two-delayed-need-for",
            "steps" => [
              %{"activate" => %{"card" => "src", "line" => 2}},
              %{"pass_until" => "stack_empty"},
              %{"attack" => ["cub", "lions"]},
              %{"block" => %{"cer1" => "cub", "cer2" => "lions"}},
              %{"pass" => "alice"},
              %{"pass" => "bob", "choices" => %{"alice" => %{"trigger_order" => bad_order}}}
            ]
          })

        assert %{status: :fail, reason: reason} = run(custom_store, scenario), inspect(bad_order)
        assert reason =~ "specify `for`", "#{inspect(bad_order)}: #{reason}"
      end

      good_scenario =
        Map.merge(printed_and_delayed_setup(), %{
          "id" => "two-delayed-with-for",
          "steps" => [
            %{"activate" => %{"card" => "src", "line" => 2}},
            %{"pass_until" => "stack_empty"},
            %{"attack" => ["cub", "lions"]},
            %{"block" => %{"cer1" => "cub", "cer2" => "lions"}},
            %{"pass" => "alice"},
            %{
              "pass" => "bob",
              "choices" => %{
                "alice" => %{
                  "trigger_order" => [
                    %{"trigger" => "src", "line" => 1},
                    %{"trigger" => "src", "for" => "cub"},
                    %{"trigger" => "src", "for" => "lions"}
                  ]
                }
              }
            },
            %{
              "expect" => %{
                "stack" => [
                  %{"trigger" => "src", "line" => 1, "for" => "cub"},
                  %{"trigger" => "src", "for" => "cub"},
                  %{"trigger" => "src", "for" => "lions"}
                ]
              }
            }
          ]
        })

      assert %{status: :pass} = run(custom_store, good_scenario)
    end
  end

  describe "two distinct granted referring abilities from one granter in trigger_order" do
    test "distinct granter lines are not conflated as one ability's event objects", %{
      store: store
    } do
      dual_equip = %CardDefinition{
        layout: :normal,
        oracle_id: "test-t06-dual-grant-equip",
        name: "Test Dual Grant Equip",
        types: [:artifact],
        subtypes: ["Equipment"],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :static,
            filter: :attached,
            modifications: [
              {:layer6,
               {:grant_ability,
                %{
                  id: {:line, 1},
                  line: 1,
                  kind: :triggered,
                  event: :dies,
                  filter: {:predicate, {:and, [{:type, :creature}, {:color, :green}]}},
                  effect:
                    {:change_life, :gain, :controller, {:object_stat, :power, :triggering_object}}
                }}}
            ]
          },
          %{
            id: {:line, 2},
            line: 2,
            kind: :static,
            filter: :attached,
            modifications: [
              {:layer6,
               {:grant_ability,
                %{
                  id: {:line, 2},
                  line: 2,
                  kind: :triggered,
                  event: :dies,
                  filter: {:predicate, {:and, [{:type, :creature}, {:color, :white}]}},
                  effect:
                    {:change_life, :lose, :each_opponent,
                     {:object_stat, :power, :triggering_object}}
                }}}
            ]
          }
        ],
        supported?: true
      }

      custom_store = put_custom_card(store, "Test Dual Grant Equip", dual_equip)

      setup_map = %{
        "setup" => %{
          "alice" => %{
            "battlefield" => [
              %{"holder" => "Soul Warden"},
              %{"eq" => %{"card" => "Test Dual Grant Equip", "attached_to" => "holder"}},
              %{"cub" => "Bear Cub"},
              %{"lions" => "Savannah Lions"}
            ]
          },
          "bob" => %{
            "battlefield" => [
              %{"cer1" => "Quakestrider Ceratops"},
              %{"cer2" => "Quakestrider Ceratops"}
            ]
          }
        }
      }

      # After line: 1 is popped, `{trigger: holder, from: eq}` resolves to the single
      # remaining line (line: 2) and must not be conflated with line: 1's event object.
      pass_scenario =
        Map.merge(setup_map, %{
          "id" => "dual-grant-line-then-unlined",
          "steps" => [
            %{"attack" => ["cub", "lions"]},
            %{"block" => %{"cer1" => "cub", "cer2" => "lions"}},
            %{"pass" => "alice"},
            %{
              "pass" => "bob",
              "choices" => %{
                "alice" => %{
                  "trigger_order" => [
                    %{"trigger" => "holder", "from" => "eq", "line" => 1},
                    %{"trigger" => "holder", "from" => "eq"}
                  ]
                }
              }
            },
            %{
              "expect" => %{
                "stack" => [
                  %{"trigger" => "holder", "from" => "eq", "line" => 1, "for" => "cub"},
                  %{"trigger" => "holder", "from" => "eq", "line" => 2, "for" => "lions"}
                ]
              }
            }
          ]
        })

      assert %{status: :pass} = run(custom_store, pass_scenario)

      # With both lines still remaining, omitting `line` is ambiguous on distinct abilities
      # (not on `for`).
      ambig_scenario =
        Map.merge(setup_map, %{
          "id" => "dual-grant-ambiguous-line",
          "steps" => [
            %{"attack" => ["cub", "lions"]},
            %{"block" => %{"cer1" => "cub", "cer2" => "lions"}},
            %{"pass" => "alice"},
            %{
              "pass" => "bob",
              "choices" => %{
                "alice" => %{
                  "trigger_order" => [
                    %{"trigger" => "holder", "from" => "eq"},
                    %{"trigger" => "holder", "from" => "eq", "line" => 2}
                  ]
                }
              }
            }
          ]
        })

      assert %{status: :fail, reason: reason} = run(custom_store, ambig_scenario)
      assert reason =~ "multiple distinct triggered abilities pending", reason
    end
  end

  # --- Regression tests: unlabelable event objects (`for_entity_id: nil`) & nil source_entity_id ---

  describe "triggers whose event object has `for_entity_id: nil`" do
    test "two stack abilities targeting one Ward permanent can be ordered without `for`", %{
      store: store
    } do
      # Two triggered abilities on the stack (each `entity_id: nil`) simultaneously target a
      # permanent with Ward: the two Ward triggers have different `triggering_object_id`s
      # (not interchangeable) but both have `for_entity_id: nil`, so `trigger_order` without
      # `for` must succeed rather than demanding an unsatisfiable `for`.
      ward_cre = %CardDefinition{
        layout: :normal,
        oracle_id: "test-t06-ward-cre",
        name: "Test Ward Creature",
        types: [:creature],
        power: 2,
        toughness: 2,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :keyword,
            keywords: [{:ward, [{:mana, %{generic: 1}}]}]
          }
        ],
        supported?: true
      }

      etb_tapper = %CardDefinition{
        layout: :normal,
        oracle_id: "test-t06-etb-tapper",
        name: "Test Etb Tapper",
        types: [:enchantment],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :triggered,
            event: :enters_battlefield,
            filter: {:predicate, {:type, :creature}},
            targets: [%TargetSpec{id: :t1, filter: {:type, :creature}, count: 1}],
            effect: {:tap, {:slot, :t1}}
          }
        ],
        supported?: true
      }

      custom_store =
        store
        |> put_custom_card("Test Ward Creature", ward_cre)
        |> put_custom_card("Test Etb Tapper", etb_tapper)

      base_setup = %{
        "setup" => %{
          "alice" => %{
            "battlefield" => [
              %{"tapper" => "Test Etb Tapper"},
              %{"card" => "Plains", "count" => 4}
            ],
            "hand" => [%{"raise" => "Raise the Past"}],
            "graveyard" => [%{"cub1" => "Bear Cub"}, %{"cub2" => "Bear Cub"}]
          },
          "bob" => %{"battlefield" => [%{"ward_cre" => "Test Ward Creature"}]}
        }
      }

      tt = [
        %{"trigger" => "tapper", "targets" => ["ward_cre"]},
        %{"trigger" => "tapper", "targets" => ["ward_cre"]}
      ]

      # With trigger_order naming the Ward permanent twice without `for`, the scenario passes.
      pass_scenario =
        Map.merge(base_setup, %{
          "id" => "ward-two-stack-abilities-ordered",
          "steps" => [
            %{"cast" => %{"card" => "raise"}},
            %{"pass" => "alice"},
            %{
              "pass" => "bob",
              "choices" => %{
                "alice" => %{"trigger_targets" => tt},
                "bob" => %{"trigger_order" => ["ward_cre", "ward_cre"]}
              }
            },
            %{
              "expect" => %{
                "stack" => [
                  %{"trigger" => "ward_cre"},
                  %{"trigger" => "ward_cre"},
                  %{"trigger" => "tapper"},
                  %{"trigger" => "tapper"}
                ]
              }
            }
          ]
        })

      assert %{status: :pass} = run(custom_store, pass_scenario)

      # Omitting trigger_order still fails loudly: the two Ward instances counter different
      # stack abilities and are not interchangeable.
      unanswered_scenario =
        Map.merge(base_setup, %{
          "id" => "ward-two-stack-abilities-unanswered",
          "steps" => [
            %{"cast" => %{"card" => "raise"}},
            %{"pass" => "alice"},
            %{"pass" => "bob", "choices" => %{"alice" => %{"trigger_targets" => tt}}}
          ]
        })

      assert %{status: :fail, reason: reason} = run(custom_store, unanswered_scenario)
      assert reason =~ "unanswered question: order_triggers for bob", reason
    end

    defp ward_prompt_setup(store, targets) do
      {:ok, state, labels} =
        Setup.build(
          %{
            "setup" => %{
              "alice" => %{
                "battlefield" => [%{"ward" => "Bear Cub"}],
                "hand" => [%{"spell" => "Plains"}]
              },
              "bob" => %{}
            }
          },
          store
        )

      ward_eid = Map.fetch!(labels, "ward")
      ward_oid = Projection.omniscient(state).entity_to_object |> Map.fetch!(ward_eid)
      spell_eid = Map.fetch!(labels, "spell")
      {state, labels, ward_eid, ward_oid, spell_eid, targets}
    end

    defp stack_objects(state) do
      view = Projection.omniscient(state)
      Enum.map(view.stack, &Map.fetch!(view.objects, &1))
    end

    defp make_ward_pending(id, ward_oid, ward_eid, event_oid, event_eid, targets) do
      %PendingTrigger{
        id: id,
        controller_id: :alice,
        source_object_id: ward_oid,
        source_entity_id: ward_eid,
        ability_id: {:line, 1},
        line: 1,
        event: :becomes_targeted,
        filter: :self,
        targets: targets,
        effect: {:counter_unless_pays, :triggering_object, [{:mana, %{generic: 1}}]},
        event_object: %{object_id: event_oid, entity_id: event_eid, refers?: true}
      }
    end

    test "mixed labeled (`for_entity_id != nil`) and unlabeled (`for_entity_id: nil`) triggers order in both orders and reject omitting `for` for the labeled one",
         %{store: store} do
      {state, labels, ward_eid, ward_oid, spell_eid, _} = ward_prompt_setup(store, [])

      t_spell = make_ward_pending(1, ward_oid, ward_eid, 50, spell_eid, [])
      t_ability = make_ward_pending(2, ward_oid, ward_eid, 51, nil, [])

      {:awaiting_input, :alice, prompt, paused, _evs} =
        Triggers.flush_pending(
          %{state | pending_triggers: [t_spell, t_ability]},
          [],
          {__MODULE__, :on_flush_done, %{}}
        )

      paused = %{paused | pending_prompt: prompt}

      # Labeled spell on top, unlabeled stack ability below.
      assert {:ok, final_spell_top} =
               StepExecutor.resolve_pending_prompt(paused, labels, %{
                 "alice" => %{
                   "trigger_order" => [%{"trigger" => "ward", "for" => "spell"}, "ward"]
                 }
               })

      top_spell_for =
        final_spell_top
        |> stack_objects()
        |> Enum.map(& &1.stack_data.for_entity_id)

      assert top_spell_for == [spell_eid, nil]

      # Unlabeled stack ability on top, labeled spell below.
      assert {:ok, final_ability_top} =
               StepExecutor.resolve_pending_prompt(paused, labels, %{
                 "alice" => %{
                   "trigger_order" => ["ward", %{"trigger" => "ward", "for" => "spell"}]
                 }
               })

      top_ability_for =
        final_ability_top
        |> stack_objects()
        |> Enum.map(& &1.stack_data.for_entity_id)

      assert top_ability_for == [nil, spell_eid]

      # Omitting `for` for the labeled spell instance fails loudly.
      assert {:fail, reason} =
               StepExecutor.resolve_pending_prompt(paused, labels, %{
                 "alice" => %{"trigger_order" => ["ward", "ward"]}
               })

      assert reason =~ "specify `for`", reason
    end

    test "`order_from_trigger_targets` allows omitting `for` when all instances have `for_entity_id: nil` and handles mixed batches",
         %{store: store} do
      targets = [%TargetSpec{id: :t1, filter: :player, count: 1}]
      {state, labels, ward_eid, ward_oid, spell_eid, targets} = ward_prompt_setup(store, targets)

      # Both instances have `for_entity_id: nil` with distinct `triggering_object_id`s.
      t1 = make_ward_pending(1, ward_oid, ward_eid, 50, nil, targets)
      t2 = make_ward_pending(2, ward_oid, ward_eid, 51, nil, targets)

      {:awaiting_input, :alice, prompt_nil, paused_nil, _evs} =
        Triggers.flush_pending(
          %{state | pending_triggers: [t1, t2]},
          [],
          {__MODULE__, :on_flush_done, %{}}
        )

      paused_nil = %{paused_nil | pending_prompt: prompt_nil}

      assert {:ok, final_nil} =
               StepExecutor.resolve_pending_prompt(paused_nil, labels, %{
                 "alice" => %{
                   "trigger_targets" => [
                     %{"trigger" => "ward", "targets" => ["bob"]},
                     %{"trigger" => "ward", "targets" => ["alice"]}
                   ]
                 }
               })

      assert length(Projection.omniscient(final_nil).stack) == 2

      # Mixed batch: one labeled (`spell_eid`), one unlabeled (`nil`).
      t_spell = make_ward_pending(1, ward_oid, ward_eid, 50, spell_eid, targets)
      t_ability = make_ward_pending(2, ward_oid, ward_eid, 51, nil, targets)

      {:awaiting_input, :alice, prompt_mix, paused_mix, _evs} =
        Triggers.flush_pending(
          %{state | pending_triggers: [t_spell, t_ability]},
          [],
          {__MODULE__, :on_flush_done, %{}}
        )

      paused_mix = %{paused_mix | pending_prompt: prompt_mix}

      # Both orders succeed and preserve exact stack order and targets.
      assert {:ok, mix_spell_top} =
               StepExecutor.resolve_pending_prompt(paused_mix, labels, %{
                 "alice" => %{
                   "trigger_targets" => [
                     %{"trigger" => "ward", "for" => "spell", "targets" => ["bob"]},
                     %{"trigger" => "ward", "targets" => ["alice"]}
                   ]
                 }
               })

      assert Enum.map(stack_objects(mix_spell_top), fn obj ->
               {obj.stack_data.for_entity_id, obj.stack_data.targets[:t1]}
             end) == [{spell_eid, [{:player, :bob}]}, {nil, [{:player, :alice}]}]

      assert {:ok, mix_ability_top} =
               StepExecutor.resolve_pending_prompt(paused_mix, labels, %{
                 "alice" => %{
                   "trigger_targets" => [
                     %{"trigger" => "ward", "targets" => ["alice"]},
                     %{"trigger" => "ward", "for" => "spell", "targets" => ["bob"]}
                   ]
                 }
               })

      assert Enum.map(stack_objects(mix_ability_top), fn obj ->
               {obj.stack_data.for_entity_id, obj.stack_data.targets[:t1]}
             end) == [{nil, [{:player, :alice}]}, {spell_eid, [{:player, :bob}]}]

      # Omitting `for` for the labeled spell leaves `:order_triggers` unanswered.
      assert {:fail, reason} =
               StepExecutor.resolve_pending_prompt(paused_mix, labels, %{
                 "alice" => %{
                   "trigger_targets" => [
                     %{"trigger" => "ward", "targets" => ["bob"]},
                     %{"trigger" => "ward", "targets" => ["alice"]}
                   ]
                 }
               })

      assert reason =~ "unanswered question: order_triggers", reason
    end

    test "`tt_origin_entries` does not match unknown labels against a nil `source_entity_id`", %{
      store: store
    } do
      targets = [%TargetSpec{id: :t1, filter: :player, count: 1}]

      {state, labels, _ward_eid, ward_oid, _spell_eid, targets} =
        ward_prompt_setup(store, targets)

      # Two triggers originating from a source with `source_entity_id: nil` (e.g. a spell copy).
      t1 = make_ward_pending(1, ward_oid, nil, 50, nil, targets)
      t2 = make_ward_pending(2, ward_oid, nil, 51, nil, targets)

      {:awaiting_input, :alice, prompt, paused, _evs} =
        Triggers.flush_pending(
          %{state | pending_triggers: [t1, t2]},
          [],
          {__MODULE__, :on_flush_done, %{}}
        )

      paused = %{paused | pending_prompt: prompt}

      # Unknown labels must not evaluate `Map.get(labels, "unknown") == nil` as an origin match
      # to answer `:order_triggers`.
      assert {:fail, reason} =
               StepExecutor.resolve_pending_prompt(paused, labels, %{
                 "alice" => %{
                   "trigger_targets" => [
                     %{"trigger" => "unknown_a", "targets" => ["bob"]},
                     %{"trigger" => "unknown_b", "targets" => ["alice"]}
                   ]
                 }
               })

      assert reason =~ "unanswered question: order_triggers for alice", reason
    end
  end

  # --- Interchangeable unlabeled event objects (Option A) --------------------

  describe "referring triggers whose event objects are interchangeable unlabeled objects" do
    test "two referring triggers naming two identical unlabeled tokens auto-order and pass", %{
      store: store
    } do
      scenario = %{
        "id" => "unicorn-identical-unlabeled-tokens",
        "setup" => %{
          "alice" => %{
            "battlefield" => [
              %{"unicorn" => "Good-Fortune Unicorn"},
              %{"card" => "Mountain", "count" => 2}
            ],
            "hand" => [%{"fodder" => "Dragon Fodder"}]
          },
          "bob" => %{}
        },
        "steps" => [
          %{"cast" => %{"card" => "fodder"}},
          %{"pass" => "alice"},
          %{"pass" => "bob"},
          %{
            "expect" => %{
              "alice" => %{
                "battlefield" => %{"tokens" => [%{"name" => "Goblin Token", "count" => 2}]}
              },
              "stack" => [%{"trigger" => "unicorn"}, %{"trigger" => "unicorn"}]
            }
          },
          %{"pass_until" => "stack_empty"},
          %{
            "expect" => %{
              "bind_any" => %{
                "goblin_a" => %{
                  "token" => true,
                  "name" => "Goblin Token",
                  "counters" => %{"+1/+1" => 1},
                  "power" => 2,
                  "toughness" => 2
                }
              }
            }
          },
          %{
            "expect" => %{
              "bind" => %{
                "goblin_b" => %{
                  "token" => true,
                  "name" => "Goblin Token",
                  "counters" => %{"+1/+1" => 1},
                  "power" => 2,
                  "toughness" => 2
                }
              }
            }
          }
        ]
      }

      assert %{status: :pass} = run(store, scenario)
    end

    test "two referring triggers naming two identical labeled creatures still fail without trigger_order",
         %{store: store} do
      scenario = %{
        "id" => "unicorn-identical-labeled-creatures",
        "setup" => %{
          "alice" => %{
            "battlefield" => [
              %{"unicorn" => "Good-Fortune Unicorn"},
              %{"card" => "Plains", "count" => 4}
            ],
            "hand" => [%{"raise" => "Raise the Past"}],
            "graveyard" => [%{"cub_a" => "Bear Cub"}, %{"cub_b" => "Bear Cub"}]
          },
          "bob" => %{}
        },
        "steps" => [
          %{"cast" => %{"card" => "raise"}},
          %{"pass" => "alice"},
          %{"pass" => "bob"}
        ]
      }

      assert %{status: :fail, reason: reason} = run(store, scenario)
      assert reason =~ "unanswered question: order_triggers for alice", reason
    end

    test "two referring triggers naming two unlabeled creatures with different characteristics or counters still fail without trigger_order",
         %{store: store} do
      diff_chars = %{
        "id" => "unicorn-unlabeled-different-chars",
        "setup" => %{
          "alice" => %{
            "battlefield" => [
              %{"unicorn" => "Good-Fortune Unicorn"},
              %{"card" => "Plains", "count" => 4}
            ],
            "hand" => [%{"raise" => "Raise the Past"}],
            "graveyard" => ["Bear Cub", "Savannah Lions"]
          },
          "bob" => %{}
        },
        "steps" => [
          %{"cast" => %{"card" => "raise"}},
          %{"pass" => "alice"},
          %{"pass" => "bob"}
        ]
      }

      assert %{status: :fail, reason: reason} = run(store, diff_chars)
      assert reason =~ "unanswered question: order_triggers for alice", reason

      # Two unlabeled Bear Cubs on the battlefield where one has a +1/+1 counter:
      # both trigger a referring pending prompt, so different counters prevent auto-ordering.
      {:ok, state, labels} =
        Setup.build(
          %{
            "setup" => %{
              "alice" => %{
                "battlefield" => [
                  %{"unicorn" => "Good-Fortune Unicorn"},
                  "Bear Cub",
                  %{"card" => "Bear Cub", "counters" => %{"+1/+1" => 1}}
                ]
              },
              "bob" => %{}
            }
          },
          store
        )

      view = Projection.omniscient(state)
      unicorn_eid = Map.fetch!(labels, "unicorn")
      unicorn_oid = Map.fetch!(view.entity_to_object, unicorn_eid)

      [cub1, cub2] =
        view.objects
        |> Map.values()
        |> Enum.filter(&(&1.zone_key == :battlefield and &1.name == "Bear Cub"))

      t1 = %PendingTrigger{
        id: 1,
        controller_id: :alice,
        source_object_id: unicorn_oid,
        source_entity_id: unicorn_eid,
        ability_id: {:line, 1},
        line: 1,
        event: :enters_battlefield,
        filter: {:predicate, {:type, :creature}},
        effect: {:put_counter, :triggering_object, {:type, :plus1plus1}, 1},
        event_object: %{object_id: cub1.object_id, entity_id: cub1.entity_id, refers?: true}
      }

      t2 = %{
        t1
        | id: 2,
          event_object: %{object_id: cub2.object_id, entity_id: cub2.entity_id, refers?: true}
      }

      {:awaiting_input, :alice, prompt, paused, _evs} =
        Triggers.flush_pending(
          %{state | pending_triggers: [t1, t2]},
          [],
          {__MODULE__, :on_flush_done, %{}}
        )

      paused = %{paused | pending_prompt: prompt}

      assert {:fail, counter_reason} = StepExecutor.resolve_pending_prompt(paused, labels, %{})
      assert counter_reason =~ "unanswered question: order_triggers for alice", counter_reason
    end
  end
end
