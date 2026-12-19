defmodule Preme.BatchOTest do
  use ExUnit.Case, async: true

  alias Preme.CardLoader
  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.Events
  alias Preme.ModeSpec
  alias Preme.Oracle.Preflight
  alias Preme.Oracle.Setup
  alias Preme.Oracle.StepExecutor
  alias Preme.Oracle.TokenIndex
  alias Preme.Prompt
  alias Preme.TargetSpec
  alias Preme.Templates
  alias Preme.Templates.Matcher
  alias Preme.Templates.Normalizer.NormalizedAbility
  alias Preme.Templates.RuntimeSemantics

  setup_all do
    {:ok, store} = CardLoader.load_default()
    {:ok, token_index} = TokenIndex.load_default()
    %{store: store, token_index: token_index}
  end

  defp build_state(setup_map, store, token_index) do
    {:ok, state, labels} = Setup.build(%{"setup" => setup_map}, store, token_index)
    {state, labels}
  end

  defp live_oid(state, labels, label) do
    eid = Map.fetch!(labels, label)

    Enum.find_value(state.objects, fn {oid, obj} ->
      if obj.entity_id == eid, do: oid
    end)
  end

  defp attach_modal_activated_ability(state, oid, modes, opts) do
    ab = %{
      id: {:line, 1},
      line: 1,
      kind: :activated,
      cost: [],
      timing: :instant,
      source_zones: [:battlefield],
      targets: [],
      effect: nil,
      modes: modes,
      mode_count: Keyword.get(opts, :mode_count, 1),
      allow_repeat_modes?: Keyword.get(opts, :allow_repeat_modes?, false)
    }

    update_in(state.objects[oid].base, fn base ->
      %{base | abilities: [ab]}
    end)
  end

  defp attach_modal_etb_trigger(state, oid, modes, opts) do
    ab = %{
      id: {:line, 1},
      line: 1,
      kind: :triggered,
      event: :enters_battlefield,
      filter: :self,
      source_zones: [:battlefield],
      targets: [],
      effect: nil,
      modes: modes,
      mode_count: Keyword.get(opts, :mode_count, 2),
      allow_repeat_modes?: Keyword.get(opts, :allow_repeat_modes?, false)
    }

    update_in(state.objects[oid].base, fn base ->
      %{base | abilities: [ab]}
    end)
  end

  describe "ModeSpec.compile_chosen/2 plain-data mode_slots (CR 700.2d)" do
    test "returns mode_slots in canonical printed order with repeated-mode remapping" do
      m1 = %ModeSpec{
        id: 1,
        label: "Gain 2 life.",
        targets: [],
        effect: {:change_life, :gain, :controller, 2}
      }

      m2 = %ModeSpec{
        id: 2,
        label: "Deal 1 damage to target creature.",
        targets: [
          %TargetSpec{id: :t1, filter: {:and, [:permanent, {:type, :creature}]}, count: 1}
        ],
        effect: {:deal_damage, {:slot, :t1}, 1}
      }

      m3 = %ModeSpec{
        id: 3,
        label: "Target player draws a card.",
        targets: [%TargetSpec{id: :t1, filter: :player, count: 1}],
        effect: {:draw_cards, {:slot, :t1}, 1}
      }

      compiled = ModeSpec.compile_chosen([m1, m2, m3], [3, 2, 1, 2])

      assert compiled.mode_slots == [
               %{mode_id: 1, slot_ids: []},
               %{mode_id: 2, slot_ids: [:t1]},
               %{mode_id: 2, slot_ids: [:t2]},
               %{mode_id: 3, slot_ids: [:t3]}
             ]

      assert Enum.map(compiled.targets, & &1.id) == [:t1, :t2, :t3]
    end
  end

  describe "Modal activated abilities in Stack, LegalActions, Preflight, and StepExecutor (CR 700.2a)" do
    test "activate_ability prompts choose_modes, supports cancel rollback, and resolves in printed order",
         %{store: store, token_index: token_index} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{"battlefield" => [%{"lions" => "Savannah Lions"}]},
            "bob" => %{"battlefield" => [%{"cub" => "Bear Cub"}]}
          },
          store,
          token_index
        )

      lions_oid = live_oid(state, labels, "lions")

      modes = [
        %ModeSpec{
          id: 1,
          label: "Deal 1 damage to target creature.",
          targets: [
            %TargetSpec{id: :t1, filter: {:and, [:permanent, {:type, :creature}]}, count: 1}
          ],
          effect: {:deal_damage, {:slot, :t1}, 1}
        },
        %ModeSpec{
          id: 2,
          label: "You gain 3 life.",
          targets: [],
          effect: {:change_life, :gain, :controller, 3}
        }
      ]

      state = attach_modal_activated_ability(state, lions_oid, modes, mode_count: 2)

      # LegalActions enumerates modal activated abilities
      actions = Engine.legal_actions(state, :alice)
      assert {:activate_ability, lions_oid, {:line, 1}} in actions

      # Cancel rollback from choose_modes restores pre-activation state
      assert {:awaiting_input, :alice, %Prompt{kind: :choose_modes, options: opts}, st_modes, _} =
               Engine.handle_action(state, :alice, {:activate_ability, lions_oid, {:line, 1}})

      assert opts.source_kind == :activated_ability
      assert opts.legal_modes == [1, 2]

      assert {:ok, st_cancelled, _} = Engine.handle_action(st_modes, :alice, {:respond, :cancel})
      assert st_cancelled.priority_player_id == :alice
      assert st_cancelled.pending_prompt == nil

      # StepExecutor runs activate with out-of-order list mode + per-mode nested targets
      steps = [
        %{
          "activate" => %{
            "card" => "lions",
            "line" => 1,
            "mode" => [2, 1],
            "targets" => [[], ["cub"]]
          }
        },
        %{"pass_until" => "stack_empty"},
        %{
          "expect" => %{
            "alice" => %{"life" => 23},
            "cub" => %{"damage" => 1}
          }
        }
      ]

      assert :ok = StepExecutor.run_steps(state, steps, labels)

      # Non-empty targets on a targetless mode are rejected
      bad_steps = [
        %{
          "activate" => %{
            "card" => "lions",
            "line" => 1,
            "mode" => [2, 1],
            "targets" => [["cub"], ["cub"]]
          }
        }
      ]

      assert {:fail, msg} = StepExecutor.run_steps(state, bad_steps, labels)
      assert msg =~ "targetless mode 2"
    end
  end

  describe "Multi-mode trigger_targets and Preflight validation (SCENARIOS.md 2026-12-05)" do
    test "Preflight accepts list mode + nested targets, activate.mode, nested new_targets, and using: bestow",
         %{store: store, token_index: token_index} do
      scenario = %{
        "setup" => %{
          "alice" => %{
            "battlefield" => [%{"lions" => "Savannah Lions"}],
            "hand" => [%{"cmd" => "Silverquill Command"}]
          },
          "bob" => %{"battlefield" => [%{"cub" => "Bear Cub"}]}
        },
        "steps" => [
          %{"cast" => %{"card" => "cmd", "mode" => [1, 4], "targets" => [["cub"], ["bob"]]}},
          %{
            "activate" => %{
              "card" => "lions",
              "line" => 1,
              "mode" => [1, 2],
              "targets" => [["cub"], []]
            }
          },
          %{
            "illegal" => %{
              "cast" => %{"card" => "lions", "using" => "bestow", "targets" => ["cub"]}
            }
          },
          %{
            "pass_until" => "stack_empty",
            "choices" => %{
              "alice" => %{
                "new_targets" => [["cub"], []],
                "trigger_targets" => [
                  %{"trigger" => "lions", "mode" => [2, 1], "targets" => [[], ["cub"]]}
                ]
              }
            }
          }
        ]
      }

      assert :ok = Preflight.check(scenario, store, token_index)

      # Mismatched targets length vs mode list length is rejected by Preflight
      bad_len =
        put_in(scenario["steps"], [
          %{"cast" => %{"card" => "cmd", "mode" => [1, 4], "targets" => [["cub"]]}}
        ])

      assert {:blocked, msg} = Preflight.check(bad_len, store, token_index)
      assert msg =~ "does not match mode list length"

      # Flat targets with list mode is rejected by Preflight
      bad_flat =
        put_in(scenario["steps"], [
          %{"cast" => %{"card" => "cmd", "mode" => [1, 4], "targets" => ["cub", "bob"]}}
        ])

      assert {:blocked, _} = Preflight.check(bad_flat, store, token_index)
    end

    test "StepExecutor handles multi-mode trigger_targets with out-of-order modes and illegal targets",
         %{store: store, token_index: token_index} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => ["Plains"],
              "hand" => [%{"lions" => "Savannah Lions"}]
            },
            "bob" => %{"battlefield" => [%{"cub" => "Bear Cub"}]}
          },
          store,
          token_index
        )

      lions_oid = live_oid(state, labels, "lions")

      modes = [
        %ModeSpec{
          id: 1,
          label: "Deal 1 damage to target creature.",
          targets: [
            %TargetSpec{id: :t1, filter: {:and, [:permanent, {:type, :creature}]}, count: 1}
          ],
          effect: {:deal_damage, {:slot, :t1}, 1}
        },
        %ModeSpec{
          id: 2,
          label: "You gain 2 life.",
          targets: [],
          effect: {:change_life, :gain, :controller, 2}
        },
        %ModeSpec{
          id: 3,
          label: "Target opponent loses 1 life.",
          targets: [%TargetSpec{id: :t1, filter: :opponent, count: 1}],
          effect: {:change_life, :lose, {:slot, :t1}, 1}
        }
      ]

      state = attach_modal_etb_trigger(state, lions_oid, modes, mode_count: 2)

      steps = [
        %{"cast" => %{"card" => "lions"}},
        %{"pass" => "alice"},
        %{
          "pass" => "bob",
          "choices" => %{
            "alice" => %{
              "illegal" => %{
                "trigger_targets" => [
                  %{"trigger" => "lions", "mode" => [2, 3], "targets" => [[], ["alice"]]}
                ]
              },
              "trigger_targets" => [
                %{"trigger" => "lions", "mode" => [3, 1], "targets" => [["bob"], ["cub"]]}
              ]
            }
          }
        },
        %{"pass_until" => "stack_empty"},
        %{
          "expect" => %{
            "cub" => %{"damage" => 1},
            "bob" => %{"life" => 19}
          }
        }
      ]

      assert :ok = StepExecutor.run_steps(state, steps, labels)
    end
  end

  describe "Nested new_targets on copy of spell cast with out-of-order modes (CR 707.10c)" do
    test "reorders nested new_targets according to cast mode order and rejects targetless-mode targets",
         %{store: store, token_index: token_index} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"m1" => "Mountain"},
                %{"m2" => "Mountain"},
                %{"m3" => "Mountain"},
                %{"m4" => "Mountain"},
                %{"s1" => "Swamp"}
              ],
              "hand" => [
                %{"teach" => "Teach by Example"},
                %{"kcmd" => "Kolaghan's Command"}
              ]
            },
            "bob" => %{
              "battlefield" => [
                %{"gear_a" => "Adventuring Gear"},
                %{"gear_b" => "Adventuring Gear"},
                %{"cub_a" => "Bear Cub"},
                %{"cub_b" => "Bear Cub"}
              ]
            }
          },
          store,
          token_index
        )

      # Cast Kolaghan's Command with modes listed OUT OF ORDER: [4, 3]
      # Mode 4 = 2 damage to any target (cub_a), Mode 3 = destroy target artifact (gear_a)
      # Copy redirects with new_targets in the SAME [4, 3] order: [[cub_b], [gear_b]]
      steps = [
        %{"cast" => %{"card" => "teach", "pay" => ["m1", "m2"]}},
        %{"pass_until" => "stack_empty"},
        %{
          "cast" => %{
            "card" => "kcmd",
            "mode" => [4, 3],
            "targets" => [["cub_a"], ["gear_a"]],
            "pay" => ["s1", "m3", "m4"]
          }
        },
        %{
          "pass_until" => "stack_empty",
          "choices" => %{
            "alice" => %{
              # Swapping artifact and creature in [4, 3] order puts cub_b on mode 3 -> illegal!
              "illegal" => %{"new_targets" => [["gear_b"], ["cub_b"]]},
              "new_targets" => [["cub_b"], ["gear_b"]]
            }
          }
        },
        %{
          "expect" => %{
            "gear_a" => %{"zone" => "graveyard"},
            "gear_b" => %{"zone" => "graveyard"},
            "cub_a" => %{"zone" => "graveyard"},
            "cub_b" => %{"zone" => "graveyard"}
          }
        }
      ]

      assert :ok = StepExecutor.run_steps(state, steps, labels)
    end
  end

  describe "VM.effective_may_guard/1 and RuntimeSemantics for {:may, _, inner} (CR 701.17b, 608.2d)" do
    test "reports guards for mill, discard, sacrifice, self-counter, and wrapped ops, and unguarded for draw/search" do
      assert {:guarded, mill_desc} = VM.effective_may_guard({:mill, :controller, 2})
      assert mill_desc =~ "701.17b"
      assert mill_desc =~ "may_option_legal?"

      assert {:guarded, discard_desc} = VM.effective_may_guard({:discard_cards, :controller, 1})
      assert discard_desc =~ "608.2d"

      assert {:guarded, sac_desc} = VM.effective_may_guard({:sacrifice, :self})
      assert sac_desc =~ "608.2d"

      assert {:guarded, ^sac_desc} = VM.effective_may_guard({:sacrifice_by, :controller, :self})

      assert {:guarded, choose_sac_desc} =
               VM.effective_may_guard({:choose_and_sacrifice, :controller, :permanent, 1})

      assert choose_sac_desc =~ "608.2d"

      assert {:guarded, counter_desc} =
               VM.effective_may_guard({:modify_counters, :add, :self, "+1/+1", 1})

      assert counter_desc =~ "608.2d"

      # Wrapper unwrapping matches may_option_legal?/6
      assert {:guarded, ^mill_desc} =
               VM.effective_may_guard(
                 {:seq, [{:mill, :controller, 2}, {:draw_cards, :controller, 1}]}
               )

      assert {:guarded, ^mill_desc} =
               VM.effective_may_guard(
                 {:let, :milled, {:mill, :controller, 2}, {:draw_cards, :controller, 1}}
               )

      assert {:guarded, ^sac_desc} =
               VM.effective_may_guard({:let_objects, :objs, :self, {:sacrifice, {:var, :objs}}})

      assert {:guarded, ^mill_desc} =
               VM.effective_may_guard({:let_int, :n, 2, {:mill, :controller, {:var_int, :n}}})

      # Exempt / unguarded ops
      assert :unguarded = VM.effective_may_guard({:draw_cards, :controller, 1})
      assert :unguarded = VM.effective_may_guard({:search_library, :controller, :any, %{}})

      # RuntimeSemantics surfaces the guard in Effective runtime semantics markdown
      sem =
        RuntimeSemantics.analyze_ability(%{
          kind: :triggered,
          event: :enters_battlefield,
          source_zones: [:battlefield],
          effect: {:may, :controller, {:mill, :controller, 2}}
        })

      md = sem |> RuntimeSemantics.format_markdown() |> Enum.join("\n")
      assert md =~ "Op `:may` runtime semantics:"
      assert md =~ "701.17b"
      assert md =~ "may_option_legal?"

      # Unguarded :may emits no spurious :may op note
      draw_sem =
        RuntimeSemantics.analyze_ability(%{
          kind: :triggered,
          event: :enters_battlefield,
          source_zones: [:battlefield],
          effect: {:may, :controller, {:draw_cards, :controller, 1}}
        })

      draw_md = draw_sem |> RuntimeSemantics.format_markdown() |> Enum.join("\n")
      refute draw_md =~ "Op `:may` runtime semantics:"
    end

    test "Finding 3: VM.run/4 evaluates :let_int and :let_objects bindings in may_option_legal?",
         %{store: store, token_index: token_index} do
      # :let_int mill: short library auto-declines; sufficient library prompts :confirm_may
      {st_short, _} =
        build_state(
          %{"alice" => %{"library" => ["Plains"], "filler" => 0}, "bob" => %{"filler" => 0}},
          store,
          token_index
        )

      let_int_mill = {:may, :controller, {:let_int, :n, 2, {:mill, :controller, {:var_int, :n}}}}

      assert {:ok, _st, [%Events.OptionalActionDeclined{player_id: :alice}]} =
               VM.run(st_short, let_int_mill, %{controller_id: :alice})

      {st_ok, _} =
        build_state(
          %{
            "alice" => %{"library" => ["Plains", "Island"], "filler" => 0},
            "bob" => %{"filler" => 0}
          },
          store,
          token_index
        )

      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may}, _st_prompt, []} =
               VM.run(st_ok, let_int_mill, %{controller_id: :alice})

      # :let_objects sacrifice: live controlled permanent prompts :confirm_may; absent auto-declines
      {st_bf, labels_bf} =
        build_state(
          %{"alice" => %{"battlefield" => [%{"lions" => "Savannah Lions"}]}, "bob" => %{}},
          store,
          token_index
        )

      lions_oid = live_oid(st_bf, labels_bf, "lions")

      let_obj_sac =
        {:may, :controller, {:let_objects, :objs, :self, {:sacrifice, {:var, :objs}}}}

      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may}, _st_prompt, []} =
               VM.run(st_bf, let_obj_sac, %{controller_id: :alice, source_object_id: lions_oid})

      assert {:ok, _st, [%Events.OptionalActionDeclined{player_id: :alice}]} =
               VM.run(st_bf, let_obj_sac, %{controller_id: :alice, source_object_id: 999_999})
    end
  end

  describe "Code review regression tests (Findings 1, 2, 4, 6, 7, 8)" do
    test "Finding 1: nested new_targets fails on non-modal spell even under illegal, and flat new_targets fails for list-mode spell",
         %{store: store, token_index: token_index} do
      # 1a. Non-modal spell (Burst Lightning) copied with Teach by Example:
      # nested new_targets must FAIL even under illegal (never silently pass when mode_slots is nil).
      {st_nonmodal, lbl_nm} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"m1" => "Mountain"},
                %{"m2" => "Mountain"},
                %{"m3" => "Mountain"}
              ],
              "hand" => [%{"teach" => "Teach by Example"}, %{"bolt" => "Burst Lightning"}]
            },
            "bob" => %{"battlefield" => [%{"cub" => "Bear Cub"}]}
          },
          store,
          token_index
        )

      steps_nonmodal = [
        %{"cast" => %{"card" => "teach", "pay" => ["m1", "m2"]}},
        %{"pass_until" => "stack_empty"},
        %{"cast" => %{"card" => "bolt", "targets" => ["bob"], "pay" => ["m3"]}},
        %{
          "pass_until" => "stack_empty",
          "choices" => %{
            "alice" => %{
              "illegal" => %{"new_targets" => [["cub"]]},
              "new_targets" => ["cub"]
            }
          }
        }
      ]

      assert {:fail, msg} = StepExecutor.run_steps(st_nonmodal, steps_nonmodal, lbl_nm)
      assert msg =~ "missing mode_slots"

      # 1b. Spell cast with list mode: flat new_targets is rejected, and wrong total target count
      # in nested illegal.new_targets is submitted to the engine and rejected by the engine.
      {st_modal, lbl_m} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"m1" => "Mountain"},
                %{"m2" => "Mountain"},
                %{"m3" => "Mountain"},
                %{"m4" => "Mountain"},
                %{"s1" => "Swamp"}
              ],
              "hand" => [%{"teach" => "Teach by Example"}, %{"kcmd" => "Kolaghan's Command"}]
            },
            "bob" => %{
              "battlefield" => [
                %{"gear_a" => "Adventuring Gear"},
                %{"gear_b" => "Adventuring Gear"},
                %{"cub_a" => "Bear Cub"},
                %{"cub_b" => "Bear Cub"}
              ]
            }
          },
          store,
          token_index
        )

      steps_flat_on_modal = [
        %{"cast" => %{"card" => "teach", "pay" => ["m1", "m2"]}},
        %{"pass_until" => "stack_empty"},
        %{
          "cast" => %{
            "card" => "kcmd",
            "mode" => [4, 3],
            "targets" => [["cub_a"], ["gear_a"]],
            "pay" => ["s1", "m3", "m4"]
          }
        },
        %{
          "pass_until" => "stack_empty",
          "choices" => %{"alice" => %{"new_targets" => ["cub_b", "gear_b"]}}
        }
      ]

      assert {:fail, flat_msg} = StepExecutor.run_steps(st_modal, steps_flat_on_modal, lbl_m)
      assert flat_msg =~ "flat new_targets"

      steps_wrong_total_illegal = [
        %{"cast" => %{"card" => "teach", "pay" => ["m1", "m2"]}},
        %{"pass_until" => "stack_empty"},
        %{
          "cast" => %{
            "card" => "kcmd",
            "mode" => [4, 3],
            "targets" => [["cub_a"], ["gear_a"]],
            "pay" => ["s1", "m3", "m4"]
          }
        },
        %{
          "pass_until" => "stack_empty",
          "choices" => %{
            "alice" => %{
              "illegal" => %{"new_targets" => [["cub_b"]]},
              "new_targets" => [["cub_b"], ["gear_b"]]
            }
          }
        }
      ]

      assert :ok = StepExecutor.run_steps(st_modal, steps_wrong_total_illegal, lbl_m)
    end

    test "Finding 2: targets on targetless mode under illegal rolls back cleanly, and malformed mode/targets fails even under illegal",
         %{store: store, token_index: token_index} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"lions" => "Savannah Lions"}, "Plains"],
              "hand" => [%{"lions_h" => "Savannah Lions"}]
            },
            "bob" => %{"battlefield" => [%{"cub" => "Bear Cub"}]}
          },
          store,
          token_index
        )

      lions_oid = live_oid(state, labels, "lions")
      lions_h_oid = live_oid(state, labels, "lions_h")

      modes = [
        %ModeSpec{
          id: 1,
          label: "Deal 1 damage to target creature.",
          targets: [
            %TargetSpec{id: :t1, filter: {:and, [:permanent, {:type, :creature}]}, count: 1}
          ],
          effect: {:deal_damage, {:slot, :t1}, 1}
        },
        %ModeSpec{
          id: 2,
          label: "You gain 3 life.",
          targets: [],
          effect: {:change_life, :gain, :controller, 3}
        }
      ]

      state =
        state
        |> attach_modal_activated_ability(lions_oid, modes, mode_count: 2)
        |> attach_modal_etb_trigger(lions_h_oid, modes, mode_count: 2)

      # 2a. Illegal activate with non-empty targets on targetless mode 2 must roll back cleanly
      steps_illegal_targetless = [
        %{
          "illegal" => %{
            "activate" => %{
              "card" => "lions",
              "line" => 1,
              "mode" => [2, 1],
              "targets" => [["cub"], ["cub"]]
            }
          }
        },
        %{"expect" => %{"stack" => [], "priority" => "alice"}}
      ]

      assert :ok = StepExecutor.run_steps(state, steps_illegal_targetless, labels)

      # 2b. Malformed length mismatch in illegal.trigger_targets must fail (not pass as refusal)
      steps_malformed_trigger = [
        %{"cast" => %{"card" => "lions_h"}},
        %{"pass" => "alice"},
        %{
          "pass" => "bob",
          "choices" => %{
            "alice" => %{
              "illegal" => %{
                "trigger_targets" => [
                  %{"trigger" => "lions_h", "mode" => [2, 1], "targets" => [["cub"]]}
                ]
              },
              "trigger_targets" => [
                %{"trigger" => "lions_h", "mode" => [2, 1], "targets" => [[], ["cub"]]}
              ]
            }
          }
        }
      ]

      assert {:fail, err_msg} = StepExecutor.run_steps(state, steps_malformed_trigger, labels)
      assert err_msg =~ "does not match mode list"
    end

    test "Finding 4: pt_and_cant_be_blocked_duration keeps cant_be_blocked_by scoped to until_end_of_turn" do
      lib = Templates.load!()

      norm = %NormalizedAbility{
        line: 1,
        raw:
          "Target creature gets +1/+0 until the end of your next turn and can't be blocked this turn.",
        text:
          "Target creature gets +1/+0 until the end of your next turn and can't be blocked this turn.",
        bullets: nil
      }

      assert {:ok, compiled, _meta} = Matcher.match(lib, norm, spell_card?: true)

      assert {:seq,
              [
                {:register_effect, :continuous,
                 %{
                   duration: :until_end_of_your_next_turn,
                   modifications: [layer7c: {:modify_pt, {1, 0}}],
                   target: {:slot, :t1}
                 }},
                {:register_effect, :continuous,
                 %{
                   duration: :until_end_of_turn,
                   modifications: [rule: {:cant_be_blocked_by, :any}],
                   target: {:slot, :t1}
                 }}
              ]} = compiled.effect
    end

    test "Finding 6: {:attach, src, target} prompts :choose_objects when multiple live hosts exist",
         %{store: store, token_index: token_index} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"gear" => "Adventuring Gear"},
                %{"lions_a" => "Savannah Lions"},
                %{"lions_b" => "Savannah Lions"}
              ]
            },
            "bob" => %{}
          },
          store,
          token_index
        )

      gear_oid = live_oid(state, labels, "gear")
      lions_a_oid = live_oid(state, labels, "lions_a")
      lions_b_oid = live_oid(state, labels, "lions_b")

      attach_op =
        {:attach, :self,
         {:objects_in, :battlefield,
          {:and, [:permanent, {:type, :creature}, {:controller, :you}]}}}

      assert {:awaiting_input, :alice, %Prompt{kind: :choose_objects, options: opts}, st_prompt,
              []} = VM.run(state, attach_op, %{controller_id: :alice, source_object_id: gear_oid})

      assert opts.reason == :choose_attach_host
      assert opts.min == 1
      assert opts.max == 1
      assert MapSet.new(opts.candidates) == MapSet.new([lions_a_oid, lions_b_oid])

      # Rejects wrong count or unknown candidate
      assert {:error, :invalid_choose_objects} =
               Engine.handle_action(st_prompt, :alice, {:respond, []})

      assert {:error, :invalid_choose_objects} =
               Engine.handle_action(st_prompt, :alice, {:respond, [999_999]})

      # Attaches to the player's chosen host (lions_b, not silently lions_a)
      assert {:ok, st_after, _evs} =
               Engine.handle_action(st_prompt, :alice, {:respond, [lions_b_oid]})

      assert st_after.objects[gear_oid].attached_to == lions_b_oid
    end

    test "only legal hosts count toward an attachment choice", %{store: store, token_index: index} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"gear" => "Adventuring Gear"}, "Plains", %{"cub" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          store,
          index
        )

      gear = live_oid(state, labels, "gear")
      cub = live_oid(state, labels, "cub")
      ctx = %{controller_id: :alice, source_object_id: gear}
      effect = {:attach, :self, {:objects_in, :battlefield, :permanent}}

      assert {:ok, out, [%Preme.Events.AttachPermanent{object_id: ^gear, target_id: ^cub}]} =
               VM.run(state, effect, ctx)

      assert out.objects[gear].attached_to == cub
    end

    test "Finding 7: modal spell with targeted prefix ability shifts stack_data.mode_slots",
         %{store: store, token_index: token_index} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => ["Mountain"],
              "hand" => [%{"bolt" => "Burst Lightning"}]
            },
            "bob" => %{"battlefield" => [%{"cub" => "Bear Cub"}]}
          },
          store,
          token_index
        )

      bolt_oid = live_oid(state, labels, "bolt")

      prefix_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :spell,
        targets: [%TargetSpec{id: :t1, filter: :player, count: 1}],
        effect: {:deal_damage, {:slot, :t1}, 1}
      }

      modal_ab = %{
        id: {:line, 2},
        line: 2,
        kind: :spell,
        targets: [],
        effect: nil,
        mode_count: 1,
        allow_repeat_modes?: false,
        modes: [
          %ModeSpec{
            id: 1,
            label: "Gain 1 life.",
            targets: [],
            effect: {:change_life, :gain, :controller, 1}
          },
          %ModeSpec{
            id: 2,
            label: "Deal 2 damage to target creature.",
            targets: [
              %TargetSpec{id: :t1, filter: {:and, [:permanent, {:type, :creature}]}, count: 1}
            ],
            effect: {:deal_damage, {:slot, :t1}, 2}
          }
        ]
      }

      state =
        update_in(state.objects[bolt_oid].base, fn base ->
          %{base | abilities: [prefix_ab, modal_ab]}
        end)

      assert {:awaiting_input, :alice, %Prompt{kind: :choose_modes, options: mode_opts}, st_modes,
              _} = Engine.handle_action(state, :alice, {:cast_spell, bolt_oid})

      spell_oid = mode_opts.spell_id

      assert {:awaiting_input, :alice, %Prompt{kind: :choose_targets}, st_after_mode, _} =
               Engine.handle_action(st_modes, :alice, {:respond, 2})

      sd = st_after_mode.objects[spell_oid].stack_data
      assert Enum.map(sd.target_specs, & &1.id) == [:t1, :t2]
      assert sd.mode_slots == [%{mode_id: 2, slot_ids: [:t2]}]
    end

    test "Finding 8: cast_mode_orders propagates to spell copies and modal triggers for nested new_targets",
         %{store: store, token_index: token_index} do
      # 8a. Copy of a copy of an out-of-order modal spell preserves [4, 3] mode order:
      # Alice casts Teach by Example, casts Kolaghan's Command with mode: [4, 3] (giving Copy 1),
      # then casts a second copy effect (Reverberate-style via synthetic copy spell) targeting Copy 1.
      {st_copy, lbl_copy} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"m1" => "Mountain"},
                %{"m2" => "Mountain"},
                %{"m3" => "Mountain"},
                %{"m4" => "Mountain"},
                %{"m5" => "Mountain"},
                %{"s1" => "Swamp"}
              ],
              "hand" => [
                %{"teach" => "Teach by Example"},
                %{"kcmd" => "Kolaghan's Command"},
                %{"reverb" => "Burst Lightning"}
              ]
            },
            "bob" => %{
              "battlefield" => [
                %{"gear_a" => "Adventuring Gear"},
                %{"gear_b" => "Adventuring Gear"},
                %{"gear_c" => "Adventuring Gear"},
                %{"cub_a" => "Bear Cub"},
                %{"cub_b" => "Bear Cub"},
                %{"cub_c" => "Bear Cub"}
              ]
            }
          },
          store,
          token_index
        )

      # Give `reverb` a single-target copy_spell effect targeting any spell on the stack
      reverb_oid = live_oid(st_copy, lbl_copy, "reverb")

      copy_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :spell,
        targets: [%TargetSpec{id: :t1, filter: :spell, count: 1}],
        effect: {:copy_spell, {:slot, :t1}, %{new_targets?: true}}
      }

      st_copy =
        update_in(st_copy.objects[reverb_oid].base, fn base ->
          %{base | abilities: [copy_ab]}
        end)

      steps_copy_of_copy = [
        %{"cast" => %{"card" => "teach", "pay" => ["m1", "m2"]}},
        %{"pass_until" => "stack_empty"},
        %{
          "cast" => %{
            "card" => "kcmd",
            "mode" => [4, 3],
            "targets" => [["cub_a"], ["gear_a"]],
            "pay" => ["s1", "m3", "m4"]
          }
        },
        # Resolve Teach by Example's delayed trigger -> creates Copy 1 of kcmd
        %{"pass" => "alice"},
        %{
          "pass" => "bob",
          "choices" => %{"alice" => %{"new_targets" => [["cub_b"], ["gear_b"]]}}
        },
        %{
          "expect" => %{
            "bind" => %{"copy1" => %{"zone" => "stack", "name" => "Kolaghan's Command"}}
          }
        },
        # Now copy Copy 1 itself; its nested new_targets must STILL follow [4, 3] order!
        %{"cast" => %{"card" => "reverb", "targets" => ["copy1"], "pay" => ["m5"]}},
        %{"pass" => "alice"},
        %{
          "pass" => "bob",
          "choices" => %{
            "alice" => %{
              "illegal" => %{"new_targets" => [["gear_c"], ["cub_c"]]},
              "new_targets" => [["cub_c"], ["gear_c"]]
            }
          }
        },
        %{"pass_until" => "stack_empty"},
        %{
          "expect" => %{
            "gear_a" => %{"zone" => "graveyard"},
            "gear_b" => %{"zone" => "graveyard"},
            "gear_c" => %{"zone" => "graveyard"},
            "cub_a" => %{"zone" => "graveyard"},
            "cub_b" => %{"zone" => "graveyard"},
            "cub_c" => %{"zone" => "graveyard"}
          }
        }
      ]

      assert :ok = StepExecutor.run_steps(st_copy, steps_copy_of_copy, lbl_copy)

      # 8b. Modal triggered ability stacked via trigger_targets with out-of-order mode: [3, 1],
      # then retargeted with a :retarget spell: nested new_targets follows [3, 1] order!
      {st_trig, lbl_trig} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"p1" => "Plains"}, %{"m1" => "Mountain"}],
              "hand" => [%{"lions" => "Savannah Lions"}, %{"bend" => "Burst Lightning"}]
            },
            "bob" => %{
              "battlefield" => [%{"cub_a" => "Bear Cub"}, %{"cub_b" => "Bear Cub"}]
            }
          },
          store,
          token_index
        )

      lions_oid = live_oid(st_trig, lbl_trig, "lions")
      bend_oid = live_oid(st_trig, lbl_trig, "bend")

      trig_modes = [
        %ModeSpec{
          id: 1,
          label: "Deal 1 damage to target creature.",
          targets: [
            %TargetSpec{id: :t1, filter: {:and, [:permanent, {:type, :creature}]}, count: 1}
          ],
          effect: {:deal_damage, {:slot, :t1}, 1}
        },
        %ModeSpec{
          id: 2,
          label: "Gain 2 life.",
          targets: [],
          effect: {:change_life, :gain, :controller, 2}
        },
        %ModeSpec{
          id: 3,
          label: "Target player loses 1 life.",
          targets: [%TargetSpec{id: :t1, filter: :player, count: 1}],
          effect: {:change_life, :lose, {:slot, :t1}, 1}
        }
      ]

      retarget_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :spell,
        targets: [%TargetSpec{id: :t1, filter: :stack_object, count: 1}],
        effect: {:retarget, {:slot, :t1}, :change_all}
      }

      st_trig =
        st_trig
        |> attach_modal_etb_trigger(lions_oid, trig_modes, mode_count: 2)
        |> update_in([Access.key(:objects), bend_oid, Access.key(:base)], fn base ->
          %{base | abilities: [retarget_ab]}
        end)

      steps_retarget_trigger = [
        %{"cast" => %{"card" => "lions", "pay" => ["p1"]}},
        %{"pass" => "alice"},
        %{
          "pass" => "bob",
          "choices" => %{
            "alice" => %{
              "trigger_targets" => [
                %{"trigger" => "lions", "mode" => [3, 1], "targets" => [["bob"], ["cub_a"]]}
              ]
            }
          }
        },
        %{"cast" => %{"card" => "bend", "targets" => [%{"trigger" => "lions"}], "pay" => ["m1"]}},
        %{"pass" => "alice"},
        %{
          "pass" => "bob",
          "choices" => %{
            "alice" => %{
              # Swapping [3, 1] order puts a creature in player mode 3 -> illegal!
              "illegal" => %{"new_targets" => [["cub_b"], ["alice"]]},
              "new_targets" => [["alice"], ["cub_b"]]
            }
          }
        },
        %{"pass_until" => "stack_empty"},
        %{
          "expect" => %{
            "alice" => %{"life" => 19},
            "bob" => %{"life" => 20},
            "cub_a" => %{"damage" => 0},
            "cub_b" => %{"damage" => 1}
          }
        }
      ]

      assert :ok = StepExecutor.run_steps(st_trig, steps_retarget_trigger, lbl_trig)
    end
  end
end
