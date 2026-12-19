defmodule Preme.SliceT05GraveyardOrderTest do
  @moduledoc """
  Slice t05 (CORE.md §39): CR 404.1–404.3 graveyard order.

  Covers the ordered graveyard (setup, `top` and `bottom` expectations), the CR 404.3
  question a batch that puts two or more cards into one graveyard raises, the adapter's
  own answer where the scenario gives none, and every strictness case.
  """

  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.CardStore
  alias Preme.Characteristics
  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameState
  alias Preme.Oracle.Runner
  alias Preme.Oracle.Setup
  alias Preme.Oracle.StepExecutor
  alias Preme.Oracle.TokenIndex
  alias Preme.PaymentPlanner.Prober
  alias Preme.Projection
  alias Preme.Prompt
  alias Preme.ReplacementEffect
  alias Preme.TestCardStore
  alias Preme.Zones

  setup_all do
    store = TestCardStore.default!()
    {:ok, tidx} = TokenIndex.load_default()
    %{store: store, tidx: tidx}
  end

  # --- Setup order, and `top` / `bottom` on a graveyard (CR 404.1–404.2) ---

  test "setup lists a graveyard top first, and top/bottom expectations check that order", %{
    store: store
  } do
    res =
      Runner.run_scenario(
        %{
          "id" => "setup-order",
          "setup" => %{
            "alice" => %{"graveyard" => [%{"g1" => "Bear Cub"}, %{"g2" => "Swab Goblin"}]}
          },
          "steps" => [
            %{
              "expect" => %{
                "alice" => %{
                  "graveyard" => %{
                    "count" => 2,
                    "top" => ["g1", "g2"],
                    "bottom" => ["g1", "g2"]
                  }
                }
              }
            }
          ]
        },
        "test.yaml",
        store
      )

    assert res.status == :pass, inspect(res)
  end

  test "a reversed setup order fails the top expectation", %{store: store} do
    res =
      Runner.run_scenario(
        %{
          "id" => "setup-order-reversed",
          "setup" => %{
            "alice" => %{"graveyard" => [%{"g1" => "Bear Cub"}, %{"g2" => "Swab Goblin"}]}
          },
          "steps" => [
            %{
              "expect" => %{
                "alice" => %{"graveyard" => %{"top" => ["g2", "g1"]}}
              }
            }
          ]
        },
        "test.yaml",
        store
      )

    assert res.status == :fail
    assert res.reason =~ "top"
  end

  # --- CR 404.3: two cards milled at once, in both orders (Millstone line 1) ---

  test "the owner arranges the two milled cards, in either order, above the graveyard", %{
    store: store
  } do
    res =
      Runner.run_scenario(
        %{
          "id" => "millstone-order",
          "setup" => %{
            "alice" => %{
              "battlefield" => [
                %{"millstone_a" => "Millstone"},
                %{"millstone_b" => "Millstone"},
                %{"card" => "Plains", "count" => 4}
              ]
            },
            "bob" => %{
              "graveyard" => [%{"existing" => "Forest"}],
              "library" => [
                %{"c1" => "Bear Cub"},
                %{"c2" => "Savannah Lions"},
                %{"c3" => "Swab Goblin"},
                %{"c4" => "Highborn Vampire"}
              ]
            }
          },
          "steps" => [
            %{"activate" => %{"card" => "millstone_a", "line" => 1, "targets" => ["bob"]}},
            %{"pass" => "alice"},
            %{
              "pass" => "bob",
              "choices" => %{"bob" => %{"graveyard_order" => ["c2", "c1"]}}
            },
            %{
              "expect" => %{
                "bob" => %{
                  "graveyard" => %{"count" => 3, "top" => ["c2", "c1"], "bottom" => ["existing"]},
                  "library" => %{"top" => ["c3"]}
                }
              }
            },
            %{"activate" => %{"card" => "millstone_b", "line" => 1, "targets" => ["bob"]}},
            %{"pass" => "alice"},
            %{
              "pass" => "bob",
              "choices" => %{"bob" => %{"graveyard_order" => ["c3", "c4"]}}
            },
            %{
              "expect" => %{
                "bob" => %{
                  "graveyard" => %{
                    "count" => 5,
                    "top" => ["c3", "c4", "c2", "c1"],
                    "bottom" => ["existing"]
                  }
                }
              }
            }
          ]
        },
        "test.yaml",
        store
      )

    assert res.status == :pass, inspect(res)
  end

  test "with no graveyard_order the adapter answers it and the pile keeps the batch's order", %{
    store: store
  } do
    res =
      Runner.run_scenario(
        %{
          "id" => "millstone-unanswered",
          "setup" => %{
            "alice" => %{
              "battlefield" => [
                %{"millstone" => "Millstone"},
                %{"card" => "Plains", "count" => 2}
              ]
            },
            "bob" => %{
              "library" => [%{"c1" => "Bear Cub"}, %{"c2" => "Savannah Lions"}],
              "filler" => 0
            }
          },
          "steps" => [
            %{"activate" => %{"card" => "millstone", "line" => 1, "targets" => ["bob"]}},
            %{"pass_until" => "stack_empty"},
            %{
              "expect" => %{
                "bob" => %{
                  "graveyard" => %{"count" => 2, "top" => ["c2", "c1"], "bottom" => ["c1"]}
                }
              }
            }
          ]
        },
        "test.yaml",
        store
      )

    assert res.status == :pass, inspect(res)
  end

  # --- Engine: the question, its answer and its refusals ---

  test "two milled cards raise one question per owner and take an exact permutation", %{store: _} do
    state = mill_state()

    assert {:awaiting_input, :alice, %Prompt{kind: :order_graveyard_cards} = prompt, paused, evs} =
             VM.run(state, {:mill, :controller, 2}, %{controller_id: :alice})

    assert prompt.player_id == :alice
    assert prompt.options.cards == Zones.ids(paused, {:graveyard, :alice})

    # D16: one call, one transition. The pause is the transition where the moves happened, so it
    # hands the driver the whole batch, and the settling transition hands out nothing.
    assert length(Enum.filter(evs, &match?(%Events.MoveZone{to: {:graveyard, :alice}}, &1))) == 2

    # CR 404.3: the owner may arrange them in any order.
    {:ok, arranged, settle_evs} =
      Engine.handle_action(
        paused,
        :alice,
        {:respond, prompt.id, Enum.reverse(prompt.options.cards)}
      )

    assert Zones.ids(arranged, {:graveyard, :alice}) == Enum.reverse(prompt.options.cards)
    assert settle_evs == []

    # A pending prompt is not answered twice.
    assert {:error, :no_pending_prompt} =
             Engine.handle_action(arranged, :alice, {:respond, prompt.id, []})
  end

  test "the engine refuses an answer that is not an exact permutation", %{store: _} do
    state = mill_state()

    {:awaiting_input, :alice, %Prompt{kind: :order_graveyard_cards} = prompt, paused, _} =
      VM.run(state, {:mill, :controller, 2}, %{controller_id: :alice})

    [c1 | _] = prompt.options.cards

    for answer <- [[c1], [], [c1, c1], [c1, :not_a_card], c1, {:bad, :term}] do
      assert {:error, :invalid_graveyard_order} =
               Engine.handle_action(paused, :alice, {:respond, prompt.id, answer}),
             inspect(answer)
    end

    # A refused answer leaves the prompt pending (D16): nothing else may be done.
    assert {:error, :prompt_pending} = Engine.handle_action(paused, :alice, :pass_priority)
  end

  # --- Strictness: every wrong or unused `graveyard_order` fails ---

  test "a graveyard_order naming a card already in the graveyard fails", %{store: store} do
    res =
      run_millstone(
        store,
        %{"graveyard_order" => ["existing", "c1"]},
        [
          %{"c1" => "Bear Cub"},
          %{"c2" => "Savannah Lions"}
        ]
      )

    assert res.status == :fail
    assert res.reason =~ "invalid_graveyard_order"
  end

  test "a graveyard_order that leaves a card out, or repeats one, fails", %{store: store} do
    for order <- [["c1"], ["c1", "c1"]] do
      res =
        run_millstone(
          store,
          %{"graveyard_order" => order},
          [
            %{"c1" => "Bear Cub"},
            %{"c2" => "Savannah Lions"}
          ]
        )

      assert res.status == :fail, inspect(order)
      assert res.reason =~ "invalid_graveyard_order"
    end
  end

  test "a graveyard_order no question uses is unused", %{store: store} do
    res =
      run_millstone(
        store,
        %{"graveyard_order" => ["c1"]},
        [%{"c1" => "Bear Cub"}]
      )

    assert res.status == :fail
    assert res.reason =~ "unused choices"
  end

  test "a graveyard_order given by the wrong player is unused", %{store: store} do
    res =
      Runner.run_scenario(
        %{
          "id" => "millstone-wrong-player",
          "setup" => %{
            "alice" => %{
              "battlefield" => [
                %{"millstone" => "Millstone"},
                %{"card" => "Plains", "count" => 2}
              ]
            },
            "bob" => %{
              "library" => [%{"c1" => "Bear Cub"}, %{"c2" => "Savannah Lions"}],
              "filler" => 0
            }
          },
          "steps" => [
            %{"activate" => %{"card" => "millstone", "line" => 1, "targets" => ["bob"]}},
            %{"pass" => "alice"},
            %{
              "pass" => "bob",
              # CR 404.3: Bob owns the milled cards, so Alice has no answer to give.
              "choices" => %{"alice" => %{"graveyard_order" => ["c2", "c1"]}}
            }
          ]
        },
        "test.yaml",
        store
      )

    assert res.status == :fail
    assert res.reason =~ "unused choices"
  end

  test "an illegal graveyard_order the engine accepts fails, and one it refuses passes", %{
    store: store
  } do
    library = [
      %{"c1" => "Bear Cub"},
      %{"c2" => "Savannah Lions"}
    ]

    # SCENARIOS.md: a scenario fails if the game accepts the illegal answer, so the illegal
    # answer here is a permutation the engine has no reason to refuse.
    accepted =
      run_millstone(
        store,
        %{
          "graveyard_order" => ["c1", "c2"],
          "illegal" => %{"graveyard_order" => ["c2", "c1"]}
        },
        library
      )

    assert accepted.status == :fail, inspect(accepted)
    assert accepted.reason =~ "illegal graveyard_order choice was accepted"

    refused =
      run_millstone(
        store,
        %{
          "graveyard_order" => ["c1", "c2"],
          "illegal" => %{"graveyard_order" => ["c1", "c1"]}
        },
        library
      )

    assert refused.status == :pass, inspect(refused)
  end

  test "Preflight blocks a graveyard_order that is not a list of labels", %{store: store} do
    for value <- [%{"each" => [["c1"]]}, "c1", [%{"match" => %{}}]] do
      res =
        run_millstone(
          store,
          %{"graveyard_order" => value},
          [
            %{"c1" => "Bear Cub"},
            %{"c2" => "Savannah Lions"}
          ]
        )

      assert res.status == :blocked, inspect(value)
    end
  end

  # --- CR 404.3 with a departure in the middle (D17, CR 800.4a) ---

  test "a third player conceding while the arrangement is pending refreshes the prompt and delivers each event once",
       %{store: store} do
    state = three_hand_state(store, 2)

    {:awaiting_input, :alice, %Prompt{kind: :order_graveyard_cards} = prompt, paused, pause_evs} =
      VM.run(state, {:discard_hand, :each_player}, discard_ctx())

    {:awaiting_input, :alice, %Prompt{id: id, kind: :order_graveyard_cards} = refreshed, mid,
     dep_evs} = Engine.handle_action(paused, :carol, :concede)

    # CR 800.4a: the same prompt survives, and its list is the re-verified one.
    assert id == prompt.id
    assert refreshed.options.cards == Zones.ids(mid, {:graveyard, :alice})
    assert Enum.any?(dep_evs, &match?(%Events.PlayerConceded{player_id: :carol}, &1))

    {:awaiting_input, :bob, %Prompt{kind: :order_graveyard_cards} = bob_prompt, after_alice, _} =
      Engine.handle_action(mid, :alice, {:respond, id, refreshed.options.cards})

    # CR 800.4a: Carol's plan was pruned with her, so Bob's answer settles the batch.
    {:ok, _done, settle_evs} =
      Engine.handle_action(after_alice, :bob, {:respond, bob_prompt.id, bob_prompt.options.cards})

    every = pause_evs ++ dep_evs ++ settle_evs
    assert length(every) == length(Enum.uniq(every))
    conceded = Enum.filter(every, &match?(%Events.PlayerConceded{}, &1))
    assert [%Events.PlayerConceded{player_id: :carol}] = conceded
  end

  test "the owner conceding while their own arrangement is pending leaves the question to the next owner",
       %{store: store} do
    # Carol holds one card, so CR 404.3 raises no question for her.
    state = three_hand_state(store, 1)

    {:awaiting_input, :alice, %Prompt{kind: :order_graveyard_cards}, paused, _evs} =
      VM.run(state, {:discard_hand, :each_player}, discard_ctx())

    {:awaiting_input, :bob, %Prompt{kind: :order_graveyard_cards} = bob_prompt, mid, dep_evs} =
      Engine.handle_action(paused, :alice, :concede)

    # The concession's events ride the transition that produced them, once.
    assert length(dep_evs) == length(Enum.uniq(dep_evs))

    assert Enum.any?(dep_evs, &match?(%Events.PlayerConceded{player_id: :alice}, &1))
    # CR 800.4a: Alice's own arrangement is moot; Bob still answers his.
    assert length(bob_prompt.options.cards) == 2

    {:ok, _done, settle_evs} =
      Engine.handle_action(mid, :bob, {:respond, bob_prompt.id, bob_prompt.options.cards})

    assert settle_evs == []
  end

  defp discard_ctx, do: %{controller_id: :alice, source_object_id: nil, targets: %{}, x_value: 0}

  defp three_hand_state(store, carol_count) do
    defn = fn name ->
      {:ok, card} = CardStore.fetch_by_name(store, name)
      card
    end

    hand = fn -> [%{card_def: defn.("Bear Cub")}, %{card_def: defn.("Savannah Lions")}] end

    {:ok, state, _labels} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob, :carol],
        players: %{
          alice: %{hand: hand.()},
          bob: %{hand: hand.()},
          carol: %{hand: Enum.take(hand.(), carol_count)}
        },
        active_player_id: :alice,
        step: :precombat_main,
        seed: 7
      })

    state
  end

  # --- CR 404.1 on a move that asked for the bottom ---

  test "a MoveZone into a graveyard with position: :bottom still puts the card on top and sets position: :top",
       %{store: store} do
    {:ok, state, labels} =
      Setup.build(
        %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [%{"bear" => "Bear Cub"}],
              "graveyard" => [%{"g1" => "Savannah Lions"}, %{"g2" => "Forest"}]
            },
            "bob" => %{}
          }
        },
        store
      )

    view = Projection.omniscient(state)
    bear_oid = Map.fetch!(view.entity_to_object, Map.fetch!(labels, "bear"))
    g1_oid = Map.fetch!(view.entity_to_object, Map.fetch!(labels, "g1"))
    g2_oid = Map.fetch!(view.entity_to_object, Map.fetch!(labels, "g2"))

    {next, evs} =
      EventPipeline.apply_event(state, %Events.MoveZone{
        object_id: bear_oid,
        to: {:graveyard, :alice},
        position: :bottom,
        reason: :effect
      })

    assert [%Events.MoveZone{to: {:graveyard, :alice}, position: :top, new_object_id: new_oid}] =
             Enum.filter(evs, &match?(%Events.MoveZone{to: {:graveyard, :alice}}, &1))

    # CR 404.1–404.2: goes on top above the existing graveyard in its preserved order.
    assert Zones.ids(next, {:graveyard, :alice}) == [new_oid, g1_oid, g2_oid]
  end

  test "a {:redirect, :graveyard} replacement on a :bottom move puts the card on top with position: :top",
       %{store: store} do
    {:ok, state, labels} =
      Setup.build(
        %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [%{"bear" => "Bear Cub"}],
              "graveyard" => [%{"g1" => "Savannah Lions"}, %{"g2" => "Forest"}]
            },
            "bob" => %{}
          }
        },
        store
      )

    view = Projection.omniscient(state)
    bear_oid = Map.fetch!(view.entity_to_object, Map.fetch!(labels, "bear"))
    g1_oid = Map.fetch!(view.entity_to_object, Map.fetch!(labels, "g1"))
    g2_oid = Map.fetch!(view.entity_to_object, Map.fetch!(labels, "g2"))

    rep = %ReplacementEffect{
      id: 901,
      kind: :replacement,
      timestamp: 10,
      duration: :permanent,
      controller_id: :alice,
      affected_object_ids: MapSet.new([bear_oid]),
      pattern: {:zone_move, %{from: :battlefield, to: :hand, object: :any}},
      modification: {:redirect, :graveyard}
    }

    state_with_rep = %{state | replacement_effects: [rep]}

    {next, evs} =
      EventPipeline.apply_event(state_with_rep, %Events.MoveZone{
        object_id: bear_oid,
        to: :hand,
        position: :bottom,
        reason: :effect
      })

    assert [%Events.MoveZone{to: {:graveyard, :alice}, position: :top, new_object_id: new_oid}] =
             Enum.filter(evs, &match?(%Events.MoveZone{to: {:graveyard, :alice}}, &1))

    assert Zones.ids(next, {:graveyard, :alice}) == [new_oid, g1_oid, g2_oid]
  end

  # --- Board wipe, CR 111.6 tokens, and CR 614.6 replacements ---

  test "a board wipe with multiple creatures per player passes with no graveyard_order answer", %{
    store: store
  } do
    res =
      Runner.run_scenario(
        %{
          "id" => "board-wipe-unanswered",
          "setup" => %{
            "alice" => %{
              "battlefield" => [
                %{"a1" => "Bear Cub"},
                %{"a2" => "Savannah Lions"},
                %{"card" => "Plains", "count" => 4}
              ],
              "hand" => [%{"wrath" => "Day of Judgment"}]
            },
            "bob" => %{
              "battlefield" => [%{"b1" => "Swab Goblin"}, %{"b2" => "Highborn Vampire"}]
            }
          },
          "steps" => [
            %{"cast" => %{"card" => "wrath"}},
            %{"pass_until" => "stack_empty"},
            %{
              "expect" => %{
                "alice" => %{"graveyard" => %{"count" => 3}},
                "bob" => %{"graveyard" => %{"count" => 2}}
              }
            }
          ]
        },
        "test.yaml",
        store
      )

    assert res.status == :pass, inspect(res)
  end

  test "CR 111.6: 1 card + 1 token dying simultaneously raises no graveyard_order prompt", %{
    store: store,
    tidx: tidx
  } do
    # Engine check: resolving Day of Judgment with 1 card + 1 token completes without pausing.
    {:ok, state, labels} =
      Setup.build(
        %{
          "setup" => %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"bear" => "Bear Cub"},
                %{"cat" => %{"token_of" => "Cat Collector", "token_name" => "Cat"}},
                %{"card" => "Plains", "count" => 4}
              ],
              "hand" => [%{"wrath" => "Day of Judgment"}]
            },
            "bob" => %{}
          }
        },
        store,
        tidx
      )

    wrath_oid = obj_id_for(state, labels, "wrath")

    {:awaiting_input, :alice, %Prompt{id: pay_id}, st_pay, _} =
      Engine.handle_action(state, :alice, {:cast_spell, wrath_oid})

    {:ok, st_stack, _} = Engine.handle_action(st_pay, :alice, {:respond, pay_id, :auto_pay})
    {:ok, st_p1, _} = Engine.handle_action(st_stack, :alice, :pass_priority)
    assert {:ok, after_wrath, _} = Engine.handle_action(st_p1, :bob, :pass_priority)
    assert after_wrath.pending_prompt == nil

    # Adapter check: providing graveyard_order when 1 card + 1 token die fails as unused.
    res =
      Runner.run_scenario(
        %{
          "id" => "one-card-one-token-unused",
          "setup" => %{
            "alice" => %{
              "battlefield" => [
                %{"bear" => "Bear Cub"},
                %{"cat" => %{"token_of" => "Cat Collector", "token_name" => "Cat"}},
                %{"card" => "Plains", "count" => 4}
              ],
              "hand" => [%{"wrath" => "Day of Judgment"}]
            },
            "bob" => %{}
          },
          "steps" => [
            %{"cast" => %{"card" => "wrath"}},
            %{"pass" => "alice"},
            %{"pass" => "bob", "choices" => %{"alice" => %{"graveyard_order" => ["bear"]}}}
          ]
        },
        "test.yaml",
        store,
        tidx
      )

    assert res.status == :fail
    assert res.reason =~ "unused choices"
  end

  test "CR 111.6: 2 cards + 1 token dying prompts only the 2 cards and preserves chosen order after SBAs",
       %{store: store, tidx: tidx} do
    {:ok, state, labels} =
      Setup.build(
        %{
          "setup" => %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"bear" => "Bear Cub"},
                %{"lions" => "Savannah Lions"},
                %{"cat" => %{"token_of" => "Cat Collector", "token_name" => "Cat"}},
                %{"card" => "Plains", "count" => 4}
              ],
              "graveyard" => [%{"existing" => "Forest"}],
              "hand" => [%{"wrath" => "Day of Judgment"}]
            },
            "bob" => %{}
          }
        },
        store,
        tidx
      )

    wrath_oid = obj_id_for(state, labels, "wrath")

    {:awaiting_input, :alice, %Prompt{id: pay_id}, st_pay, _} =
      Engine.handle_action(state, :alice, {:cast_spell, wrath_oid})

    {:ok, st_stack, _} = Engine.handle_action(st_pay, :alice, {:respond, pay_id, :auto_pay})
    {:ok, st_p1, _} = Engine.handle_action(st_stack, :alice, :pass_priority)

    assert {:awaiting_input, :alice, %Prompt{kind: :order_graveyard_cards} = prompt, paused, _} =
             Engine.handle_action(st_p1, :bob, :pass_priority)

    # Only the 2 creature cards are offered; the Cat token is excluded per CR 111.6.
    assert length(prompt.options.cards) == 2

    for oid <- prompt.options.cards do
      assert Map.fetch!(paused.objects, oid).kind == :card
    end

    chosen = Enum.reverse(prompt.options.cards)

    assert {:ok, after_wrath, _} =
             Engine.handle_action(paused, :alice, {:respond, prompt.id, chosen})

    # After Day of Judgment finishes resolving and SBAs remove the token (CR 704.5d),
    # Day of Judgment sits on top (CR 608.2n), followed by the 2 cards in chosen order,
    # above the pre-existing graveyard card.
    gy = Zones.ids(after_wrath, {:graveyard, :alice})
    assert length(gy) == 4
    assert Enum.slice(gy, 1, 2) == chosen

    # Adapter check: ordering only the 2 cards succeeds in either order.
    for order <- [["bear", "lions"], ["lions", "bear"]] do
      res =
        Runner.run_scenario(
          %{
            "id" => "two-cards-one-token",
            "setup" => %{
              "alice" => %{
                "battlefield" => [
                  %{"bear" => "Bear Cub"},
                  %{"lions" => "Savannah Lions"},
                  %{"cat" => %{"token_of" => "Cat Collector", "token_name" => "Cat"}},
                  %{"card" => "Plains", "count" => 4}
                ],
                "graveyard" => [%{"existing" => "Forest"}],
                "hand" => [%{"wrath" => "Day of Judgment"}]
              },
              "bob" => %{}
            },
            "steps" => [
              %{"cast" => %{"card" => "wrath"}},
              %{"pass" => "alice"},
              %{"pass" => "bob", "choices" => %{"alice" => %{"graveyard_order" => order}}},
              %{
                "expect" => %{
                  "alice" => %{
                    "graveyard" => %{
                      "count" => 4,
                      "top" => ["wrath" | order],
                      "bottom" => ["existing"]
                    }
                  }
                }
              }
            ]
          },
          "test.yaml",
          store,
          tidx
        )

      assert res.status == :pass, inspect({order, res})
    end
  end

  test "CR 614.6: 2 cards milled with 1 redirected to exile raises no graveyard_order prompt", %{
    store: store
  } do
    # Dryad Militant exiles instants/sorceries instead of putting them in a graveyard.
    base_setup = %{
      "alice" => %{
        "battlefield" => [
          %{"millstone" => "Millstone"},
          %{"militant" => "Dryad Militant"},
          %{"card" => "Plains", "count" => 2}
        ]
      },
      "bob" => %{
        "library" => [%{"bolt" => "Burst Lightning"}, %{"bear" => "Bear Cub"}],
        "filler" => 0
      }
    }

    ok_res =
      Runner.run_scenario(
        %{
          "id" => "replacement-exiles-one-ok",
          "setup" => base_setup,
          "steps" => [
            %{"activate" => %{"card" => "millstone", "line" => 1, "targets" => ["bob"]}},
            %{"pass_until" => "stack_empty"},
            %{
              "expect" => %{
                "bob" => %{
                  "exile" => %{"includes" => ["bolt"]},
                  "graveyard" => %{"count" => 1, "top" => ["bear"]}
                }
              }
            }
          ]
        },
        "test.yaml",
        store
      )

    assert ok_res.status == :pass, inspect(ok_res)

    unused_res =
      Runner.run_scenario(
        %{
          "id" => "replacement-exiles-one-unused",
          "setup" => base_setup,
          "steps" => [
            %{"activate" => %{"card" => "millstone", "line" => 1, "targets" => ["bob"]}},
            %{"pass" => "alice"},
            %{"pass" => "bob", "choices" => %{"bob" => %{"graveyard_order" => ["bear"]}}}
          ]
        },
        "test.yaml",
        store
      )

    assert unused_res.status == :fail
    assert unused_res.reason =~ "unused choices"
  end

  # --- Mana ability whose cost puts 2+ cards into a graveyard (CR 605.1a / 605.3b / 404.3) ---

  test "mana ability cost discarding 2+ cards exercises Stack.after_mana_ability_costs/4 before :choose_mana",
       %{store: store} do
    prism_defn = discard_mana_prism_defn()
    assert Characteristics.mana_ability?(hd(prism_defn.abilities))
    custom_store = put_custom_card(store, prism_defn.name, prism_defn)

    {:ok, state, labels} =
      Setup.build(
        %{
          "setup" => %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"prism" => prism_defn.name}],
              "hand" => [%{"h1" => "Bear Cub"}, %{"h2" => "Savannah Lions"}],
              "graveyard" => [%{"existing" => "Forest"}]
            },
            "bob" => %{}
          }
        },
        custom_store
      )

    prism_oid = obj_id_for(state, labels, "prism")
    existing_oid = obj_id_for(state, labels, "existing")

    assert {:awaiting_input, :alice, %Prompt{kind: :order_graveyard_cards} = ord_pr, st_ord,
            cost_evs} =
             Engine.handle_action(state, :alice, {:activate_ability, prism_oid, {:line, 1}})

    assert length(ord_pr.options.cards) == 2
    assert Enum.any?(cost_evs, &match?(%Events.TapPermanent{object_id: ^prism_oid}, &1))
    assert length(Enum.filter(cost_evs, &match?(%Events.DiscardCard{}, &1))) == 2

    chosen = Enum.reverse(ord_pr.options.cards)

    # Answering :order_graveyard_cards invokes Stack.after_mana_ability_costs/4 and reaches :choose_mana
    # without re-emitting the tap or discard events.
    assert {:awaiting_input, :alice, %Prompt{kind: :choose_mana} = mana_pr, st_mana, mid_evs} =
             Engine.handle_action(st_ord, :alice, {:respond, ord_pr.id, chosen})

    assert mid_evs == []

    assert {:ok, done, finish_evs} =
             Engine.handle_action(st_mana, :alice, {:respond, mana_pr.id, :R})

    assert done.players[:alice].mana_pool.mana[:R] == 1
    assert Zones.ids(done, {:graveyard, :alice}) == chosen ++ [existing_oid]

    all_evs = cost_evs ++ mid_evs ++ finish_evs
    assert length(all_evs) == length(Enum.uniq(all_evs))
  end

  test "StepExecutor.handle_action_result answers :order_graveyard_cards on activate with mana choice",
       %{store: store} do
    prism_defn = discard_mana_prism_defn()
    custom_store = put_custom_card(store, prism_defn.name, prism_defn)

    base_setup = %{
      "alice" => %{
        "battlefield" => [%{"prism" => prism_defn.name}],
        "hand" => [%{"h1" => "Bear Cub"}, %{"h2" => "Savannah Lions"}],
        "graveyard" => [%{"existing" => "Forest"}]
      },
      "bob" => %{}
    }

    # Explicit graveyard_order in both orders, preserving `mana: "R"` on the action.
    for order <- [["h1", "h2"], ["h2", "h1"]] do
      res =
        Runner.run_scenario(
          %{
            "id" => "activate-discard-mana-ordered",
            "setup" => base_setup,
            "steps" => [
              %{
                "activate" => %{"card" => "prism", "line" => 1, "mana" => "R"},
                "choices" => %{"alice" => %{"graveyard_order" => order}}
              },
              %{
                "expect" => %{
                  "alice" => %{
                    "mana_pool" => %{"R" => 1},
                    "graveyard" => %{"count" => 3, "top" => order, "bottom" => ["existing"]}
                  }
                }
              }
            ]
          },
          "test.yaml",
          custom_store
        )

      assert res.status == :pass, inspect({order, res})
    end

    # Omitted graveyard_order: adapter auto-answers and still consumes `mana: "R"`.
    auto_res =
      Runner.run_scenario(
        %{
          "id" => "activate-discard-mana-auto",
          "setup" => base_setup,
          "steps" => [
            %{"activate" => %{"card" => "prism", "line" => 1, "mana" => "R"}},
            %{
              "expect" => %{
                "alice" => %{"mana_pool" => %{"R" => 1}, "graveyard" => %{"count" => 3}}
              }
            }
          ]
        },
        "test.yaml",
        custom_store
      )

    assert auto_res.status == :pass, inspect(auto_res)

    # Illegal graveyard_order refused passes; invalid legal graveyard_order fails.
    illegal_ok =
      Runner.run_scenario(
        %{
          "id" => "activate-discard-mana-illegal-refused",
          "setup" => base_setup,
          "steps" => [
            %{
              "activate" => %{"card" => "prism", "line" => 1, "mana" => "R"},
              "choices" => %{
                "alice" => %{
                  "graveyard_order" => ["h1", "h2"],
                  "illegal" => %{"graveyard_order" => ["h1"]}
                }
              }
            }
          ]
        },
        "test.yaml",
        custom_store
      )

    assert illegal_ok.status == :pass, inspect(illegal_ok)
  end

  test "StepExecutor.continue_explicit_mana_source answers :order_graveyard_cards during pay: [{ability, line}]",
       %{store: store} do
    prism_defn = discard_mana_prism_defn()
    custom_store = put_custom_card(store, prism_defn.name, prism_defn)

    base_setup = %{
      "alice" => %{
        "battlefield" => [%{"prism" => prism_defn.name}],
        "hand" => [
          %{"bolt" => "Burst Lightning"},
          %{"h1" => "Bear Cub"},
          %{"h2" => "Savannah Lions"}
        ],
        "graveyard" => [%{"existing" => "Forest"}]
      },
      "bob" => %{}
    }

    # Explicit graveyard_order in both orders while casting a spell via `pay: [{ability, line}]`.
    for order <- [["h1", "h2"], ["h2", "h1"]] do
      res =
        Runner.run_scenario(
          %{
            "id" => "pay-explicit-discard-mana-ordered",
            "setup" => base_setup,
            "steps" => [
              %{
                "cast" => %{
                  "card" => "bolt",
                  "targets" => ["bob"],
                  "pay" => [%{"ability" => "prism", "line" => 1}]
                },
                "choices" => %{"alice" => %{"graveyard_order" => order}}
              },
              %{
                "expect" => %{
                  "alice" => %{
                    "graveyard" => %{"count" => 3, "top" => order, "bottom" => ["existing"]}
                  }
                }
              }
            ]
          },
          "test.yaml",
          custom_store
        )

      assert res.status == :pass, inspect({order, res})
    end

    # Omitted graveyard_order: adapter auto-answers inside continue_explicit_mana_source.
    auto_res =
      Runner.run_scenario(
        %{
          "id" => "pay-explicit-discard-mana-auto",
          "setup" => base_setup,
          "steps" => [
            %{
              "cast" => %{
                "card" => "bolt",
                "targets" => ["bob"],
                "pay" => [%{"ability" => "prism", "line" => 1}]
              }
            },
            %{"expect" => %{"alice" => %{"graveyard" => %{"count" => 3}}}}
          ]
        },
        "test.yaml",
        custom_store
      )

    assert auto_res.status == :pass, inspect(auto_res)

    # Invalid graveyard_order inside continue_explicit_mana_source fails loudly.
    bad_res =
      Runner.run_scenario(
        %{
          "id" => "pay-explicit-discard-mana-invalid",
          "setup" => base_setup,
          "steps" => [
            %{
              "cast" => %{
                "card" => "bolt",
                "targets" => ["bob"],
                "pay" => [%{"ability" => "prism", "line" => 1}]
              },
              "choices" => %{"alice" => %{"graveyard_order" => ["h1"]}}
            }
          ]
        },
        "test.yaml",
        custom_store
      )

    assert bad_res.status == :fail
    assert bad_res.reason =~ "invalid_graveyard_order"
  end

  test "PaymentPlanner.Prober.drive_probe handles :order_graveyard_cards and marks extra_choice?: true",
       %{store: store} do
    prism_defn = discard_mana_prism_defn()
    custom_store = put_custom_card(store, prism_defn.name, prism_defn)

    {:ok, state, labels} =
      Setup.build(
        %{
          "setup" => %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"prism" => prism_defn.name}],
              "hand" => [
                %{"lions" => "Savannah Lions"},
                %{"h1" => "Bear Cub"},
                %{"h2" => "Swab Goblin"}
              ]
            },
            "bob" => %{}
          }
        },
        custom_store
      )

    prism_oid = obj_id_for(state, labels, "prism")
    lions_oid = obj_id_for(state, labels, "lions")

    # Cast Savannah Lions ({W}, no targets or kicker) to enter a real engine payment window.
    {:awaiting_input, :alice, %Prompt{kind: :pay_mana, allow_mana_abilities?: true}, st_pay, _} =
      Engine.handle_action(state, :alice, {:cast_spell, lions_oid})

    catalog = Prober.probe_sources(st_pay, :alice)

    # Without the :order_graveyard_cards clause in Prober.drive_probe/7, this source would
    # abort into `set_aside_abilities` with no outcomes.
    refute MapSet.member?(catalog.set_aside_abilities, {prism_oid, {:line, 1}})
    outcomes = Map.fetch!(catalog.outcomes_by_oid, prism_oid)
    assert length(outcomes) == 5
    assert Enum.all?(outcomes, &(not &1.auto_eligible? and not &1.d1_self_only?))
  end

  # --- Departure edge case (length(live_cards) < 2) and StepExecutor bypass of Preflight ---

  test "handle_other_player_departed clears pending_prompt and advances when fewer than 2 prompted cards remain",
       %{store: store} do
    # Branch 1: another owner (:bob) is still queued in pending_plans -> advances to :bob.
    state1 = three_hand_state(store, 2)

    {:awaiting_input, :alice, %Prompt{kind: :order_graveyard_cards} = pr1, paused1, _} =
      VM.run(state1, {:discard_hand, :each_player}, discard_ctx())

    [drop_oid | _keep] = pr1.options.cards

    mutated1 = %{
      paused1
      | zones: Map.update!(paused1.zones, {:graveyard, :alice}, &List.delete(&1, drop_oid)),
        objects: Map.delete(paused1.objects, drop_oid)
    }

    assert {:awaiting_input, :bob, %Prompt{kind: :order_graveyard_cards} = bob_pr, mid1, dep_evs1} =
             Engine.handle_action(mutated1, :carol, :concede)

    assert Enum.any?(dep_evs1, &match?(%Events.PlayerConceded{player_id: :carol}, &1))
    assert mid1.pending_prompt.id == bob_pr.id

    assert {:ok, done1, _} =
             Engine.handle_action(mid1, :bob, {:respond, bob_pr.id, bob_pr.options.cards})

    assert done1.pending_prompt == nil

    # Branch 2: no other owner queued -> clears pending_prompt and settles cleanly (no stale prompt).
    {:ok, state2, _} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob, :carol],
        players: %{
          alice: %{
            hand: [
              %{card_def: elem(CardStore.fetch_by_name(store, "Bear Cub"), 1)},
              %{card_def: elem(CardStore.fetch_by_name(store, "Savannah Lions"), 1)}
            ]
          },
          bob: %{hand: []},
          carol: %{hand: []}
        },
        active_player_id: :alice,
        step: :precombat_main,
        seed: 7
      })

    {:awaiting_input, :alice, %Prompt{kind: :order_graveyard_cards} = pr2, paused2, _} =
      VM.run(state2, {:discard_hand, :each_player}, discard_ctx())

    [drop_oid2 | _] = pr2.options.cards

    mutated2 = %{
      paused2
      | zones: Map.update!(paused2.zones, {:graveyard, :alice}, &List.delete(&1, drop_oid2)),
        objects: Map.delete(paused2.objects, drop_oid2)
    }

    assert {:ok, settled, dep_evs2} = Engine.handle_action(mutated2, :carol, :concede)
    assert Enum.any?(dep_evs2, &match?(%Events.PlayerConceded{player_id: :carol}, &1))
    assert settled.pending_prompt == nil
  end

  test "StepExecutor fails cleanly on malformed non-list graveyard_order bypassing Preflight", %{
    store: store
  } do
    # 1) resolve_prompts path (both legal and illegal non-list values)
    {:ok, state, labels} =
      Setup.build(
        %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [
                %{"millstone" => "Millstone"},
                %{"card" => "Plains", "count" => 2}
              ]
            },
            "bob" => %{
              "library" => [%{"c1" => "Bear Cub"}, %{"c2" => "Savannah Lions"}],
              "filler" => 0
            }
          }
        },
        store
      )

    assert {:fail, reason_legal} =
             StepExecutor.run_steps(
               state,
               [
                 %{"activate" => %{"card" => "millstone", "line" => 1, "targets" => ["bob"]}},
                 %{"pass" => "alice"},
                 %{"pass" => "bob", "choices" => %{"bob" => %{"graveyard_order" => "c1"}}}
               ],
               labels
             )

    assert reason_legal =~ "invalid graveyard_order choice"

    assert {:fail, reason_illegal} =
             StepExecutor.run_steps(
               state,
               [
                 %{"activate" => %{"card" => "millstone", "line" => 1, "targets" => ["bob"]}},
                 %{"pass" => "alice"},
                 %{
                   "pass" => "bob",
                   "choices" => %{"bob" => %{"illegal" => %{"graveyard_order" => "c1"}}}
                 }
               ],
               labels
             )

    assert reason_illegal =~ "invalid illegal graveyard_order choice"

    # 2) pop_graveyard_order path (non-list legal value on open activate action)
    prism_defn = discard_mana_prism_defn()
    custom_store = put_custom_card(store, prism_defn.name, prism_defn)

    {:ok, prism_state, prism_labels} =
      Setup.build(
        %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [%{"prism" => prism_defn.name}],
              "hand" => [%{"h1" => "Bear Cub"}, %{"h2" => "Savannah Lions"}]
            },
            "bob" => %{}
          }
        },
        custom_store
      )

    assert {:fail, reason_pop} =
             StepExecutor.run_steps(
               prism_state,
               [
                 %{
                   "activate" => %{"card" => "prism", "line" => 1, "mana" => "R"},
                   "choices" => %{"alice" => %{"graveyard_order" => "h1"}}
                 }
               ],
               prism_labels
             )

    assert reason_pop =~ "invalid graveyard_order choice"
  end

  # --- Binary serialization (`:safe`) ---

  test "a serialization round trip keeps a pending arrangement", %{store: store} do
    state = mill_state_with(store, 2)

    {:awaiting_input, :alice, %Prompt{kind: :order_graveyard_cards} = prompt, paused, _} =
      VM.run(state, {:mill, :controller, 2}, %{controller_id: :alice})

    assert {:ok, restored} = GameState.from_binary(GameState.to_binary(paused))
    assert restored.pending_prompt.id == prompt.id
    assert restored.pending_prompt.options.cards == prompt.options.cards

    {:ok, arranged, _} =
      Engine.handle_action(restored, :alice, {:respond, prompt.id, prompt.options.cards})

    assert Zones.ids(arranged, {:graveyard, :alice}) == prompt.options.cards
  end

  # --- Projection: the graveyard is public, so the question is too (D13) ---

  test "the arrangement prompt is visible to its owner and redacted from everyone else", %{
    store: store
  } do
    state = mill_state_with(store, 2)

    {:awaiting_input, :alice, %Prompt{kind: :order_graveyard_cards}, paused, _} =
      VM.run(state, {:mill, :controller, 2}, %{controller_id: :alice})

    owner = Projection.for_player(paused, :alice)
    opponent = Projection.for_player(paused, :bob)

    assert owner.pending_prompt.kind == :order_graveyard_cards
    assert length(owner.pending_prompt.options.cards) == 2
    assert opponent.pending_prompt.kind == :order_graveyard_cards
    refute Map.has_key?(opponent.pending_prompt, :options)
  end

  # --- Strictness: an `illegal` answer no question uses is unused ---

  test "an illegal graveyard_order no question uses is unused", %{store: store} do
    res =
      run_millstone(
        store,
        %{
          "graveyard_order" => ["c1", "c2"],
          "illegal" => %{"graveyard_order" => ["c1", "c2"]}
        },
        [%{"c1" => "Bear Cub"}]
      )

    assert res.status == :fail
    assert res.reason =~ "unused"
  end

  # --- Helpers ---

  defp obj_id_for(state, labels, label) do
    eid = Map.fetch!(labels, label)
    Projection.omniscient(state).entity_to_object |> Map.fetch!(eid)
  end

  defp put_custom_card(store, name, %CardDefinition{} = defn) do
    %{
      store
      | by_name: Map.put(store.by_name, name, defn),
        by_oracle_id: Map.put(store.by_oracle_id, defn.oracle_id, defn)
    }
  end

  defp discard_mana_prism_defn do
    %CardDefinition{
      oracle_id: "slice-t05-discard-mana-prism",
      name: "Discard Prism",
      mana_cost: %{generic: 0},
      mana_value: 0,
      colors: [],
      supertypes: [],
      types: [:artifact],
      subtypes: [],
      layout: "normal",
      supported?: true,
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          source_zones: [:battlefield],
          cost: [:tap, :discard_hand],
          effect: {:add_mana_choice, [:W, :U, :B, :R, :G], 1},
          targets: []
        }
      ]
    }
  end

  defp mill_state do
    {:ok, state, _labels} =
      Setup.build(
        %{
          "setup" => %{
            "alice" => %{
              "library" => [%{"c1" => "Bear Cub"}, %{"c2" => "Savannah Lions"}],
              "filler" => 0
            },
            "bob" => %{"filler" => 0}
          }
        },
        TestCardStore.default!()
      )

    state
  end

  defp mill_state_with(store, count) do
    library =
      for i <- 1..count do
        {"c#{i}", if(rem(i, 2) == 1, do: "Bear Cub", else: "Savannah Lions")}
      end
      |> Enum.map(fn {label, name} -> %{label => name} end)

    {:ok, state, _labels} =
      Setup.build(
        %{
          "setup" => %{
            "alice" => %{"library" => library, "filler" => 0},
            "bob" => %{"filler" => 0}
          }
        },
        store
      )

    state
  end

  defp run_millstone(store, bob_choices, library) do
    Runner.run_scenario(
      %{
        "id" => "millstone-strict",
        "setup" => %{
          "alice" => %{
            "battlefield" => [%{"millstone" => "Millstone"}, %{"card" => "Plains", "count" => 2}]
          },
          "bob" => %{
            "graveyard" => [%{"existing" => "Forest"}],
            "library" => library,
            "filler" => 0
          }
        },
        "steps" => [
          %{"activate" => %{"card" => "millstone", "line" => 1, "targets" => ["bob"]}},
          %{"pass" => "alice"},
          %{"pass" => "bob", "choices" => %{"bob" => bob_choices}}
        ]
      },
      "test.yaml",
      store
    )
  end
end
