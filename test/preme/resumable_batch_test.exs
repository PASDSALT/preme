defmodule Preme.ResumableBatchTest do
  use ExUnit.Case, async: true

  alias Preme.{
    CardDefinition,
    Engine,
    EventPipeline,
    Events,
    GameState,
    Projection
  }

  def done(state, _ctx, events), do: {:ok, state, events}

  defp card(name, attrs) do
    struct!(
      CardDefinition,
      [oracle_id: name, name: name, layout: "normal", supported?: true] ++ attrs
    )
  end

  defp life_repl(name, add_n, text) do
    card(name,
      types: [:enchantment],
      abilities: [
        %{
          kind: :replacement,
          id: {:line, 1},
          line: 1,
          pattern: {:gain_life, :you},
          modification: {:add_amount, add_n},
          text: text
        }
      ]
    )
  end

  defp counter_repl(name, mod, text) do
    card(name,
      types: [:enchantment],
      abilities: [
        %{
          kind: :replacement,
          id: {:line, 1},
          line: 1,
          pattern: {:put_counters, :any},
          modification: mod,
          text: text
        }
      ]
    )
  end

  defp lifegain_watcher(name) do
    card(name,
      types: [:enchantment],
      abilities: [
        %{
          kind: :triggered,
          id: {:line, 1},
          line: 1,
          event: :life_gained,
          filter: :controller,
          targets: [],
          effect: {:draw_cards, :controller, 1}
        }
      ]
    )
  end

  defp creature(name, keywords, p, t) do
    card(name,
      types: [:creature],
      power: p,
      toughness: t,
      abilities:
        if(keywords == [],
          do: [],
          else: [%{kind: :keyword, id: {:line, 1}, line: 1, keywords: keywords}]
        )
    )
  end

  test "shared lifelink source pauses for non-interchangeable life-gain replacements, survives save/restore and finalizes triggers once" do
    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: :alice,
        step: :precombat_main,
        players: %{
          alice: %{
            battlefield: [
              %{card_def: creature("Vampire", [:lifelink], 4, 4)},
              %{card_def: life_repl("Plus One", 1, "Gain 1 extra life")},
              %{card_def: life_repl("Plus Two", 2, "Gain 2 extra life")},
              %{card_def: lifegain_watcher("Watcher")}
            ]
          },
          bob: %{
            battlefield: [
              %{card_def: creature("Bear A", [], 2, 2)},
              %{card_def: creature("Bear B", [], 2, 2)}
            ]
          }
        }
      })

    vamp = Enum.find(state.zones.battlefield, &(state.objects[&1].base.name == "Vampire"))
    bear_a = Enum.find(state.zones.battlefield, &(state.objects[&1].base.name == "Bear A"))
    bear_b = Enum.find(state.zones.battlefield, &(state.objects[&1].base.name == "Bear B"))

    # One lifelink source dealing simultaneous damage to two recipients aggregates into
    # ONE life-gain event of 4 -> +1 +2 = 7 life gained, firing the life-gain trigger ONCE.
    damage_batch = [
      %Events.DealDamage{source_id: vamp, target: {:object, bear_a}, amount: 2, combat?: true},
      %Events.DealDamage{source_id: vamp, target: {:object, bear_b}, amount: 2, combat?: true}
    ]

    k = {__MODULE__, :done, %{}}

    assert {:awaiting_input, :alice, prompt, paused, []} =
             EventPipeline.apply_all_and_continue(state, damage_batch, k, [])

    assert prompt.kind == :choose_replacement
    assert %{choice_spec: {:one_of, [first, second]}} = Projection.describe_prompt(paused, :alice)

    # Compare uninterrupted reply vs save/restore + same reply for both replacement orders.
    for chosen <- [first.value, second.value] do
      assert {:ok, restored} = GameState.from_binary(GameState.to_binary(paused))

      assert {:ok, direct_state, direct_events} =
               Engine.handle_action(paused, :alice, {:respond, prompt.id, chosen})

      assert {:ok, restored_state, restored_events} =
               Engine.handle_action(restored, :alice, {:respond, prompt.id, chosen})

      assert direct_state == restored_state
      assert direct_events == restored_events
      assert direct_state.players.alice.life == 27

      life_gains =
        Enum.filter(
          direct_events,
          &match?(%Events.LifeChange{player_id: :alice, delta: d} when d > 0, &1)
        )

      assert [%Events.LifeChange{delta: 7, new_life: 27, reason: :lifelink, source_id: ^vamp}] =
               life_gains

      # Single aggregated lifelink gain fires the watcher trigger exactly once.
      watcher_triggers =
        Enum.filter(direct_events, &match?(%Events.TriggerQueued{}, &1))

      assert length(watcher_triggers) == 1
    end
  end

  test "combined wither counter replacement and lifelink life-gain replacement pause sequentially and finalize once" do
    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: :alice,
        step: :precombat_main,
        players: %{
          alice: %{
            battlefield: [
              %{card_def: creature("Witherlink", [:lifelink, :wither], 3, 3)},
              %{card_def: life_repl("Plus One", 1, "Gain 1 extra life")},
              %{card_def: life_repl("Plus Two", 2, "Gain 2 extra life")},
              %{card_def: lifegain_watcher("Watcher")}
            ]
          },
          bob: %{
            battlefield: [
              %{card_def: creature("Target", [], 5, 5)},
              %{card_def: counter_repl("Doubler", {:multiply_amount, 2}, "Double counters")},
              %{card_def: counter_repl("Halver", :halve_floor, "Halve counters")}
            ]
          }
        }
      })

    src = Enum.find(state.zones.battlefield, &(state.objects[&1].base.name == "Witherlink"))
    tgt = Enum.find(state.zones.battlefield, &(state.objects[&1].base.name == "Target"))

    damage = [
      %Events.DealDamage{source_id: src, target: {:object, tgt}, amount: 3, combat?: false}
    ]

    k = {__MODULE__, :done, %{}}

    # Pause 1: Bob orders counter replacements (Doubler vs Halver) on 3 -1/-1 counters.
    assert {:awaiting_input, :bob, p1, paused1, []} =
             EventPipeline.apply_all_and_continue(state, damage, k, [])

    assert p1.kind == :choose_replacement
    {:ok, restored1} = GameState.from_binary(GameState.to_binary(paused1))

    # Pick Halver first: floor(3 / 2) = 1, then * 2 = 2 counters.
    halver = Enum.find(p1.options.candidates, &(&1.text == "Halver" or &1.text =~ "Halve"))

    assert {:awaiting_input, :alice, p2, paused2, []} =
             Engine.handle_action(restored1, :bob, {:respond, p1.id, halver.id})

    # Pause 2: Alice orders life-gain replacements on 3 lifelink life -> 3 + 1 + 2 = 6.
    assert p2.kind == :choose_replacement
    {:ok, restored2} = GameState.from_binary(GameState.to_binary(paused2))

    [choice | _] = p2.options.candidates

    assert {:ok, done, events} =
             Engine.handle_action(restored2, :alice, {:respond, p2.id, choice.id})

    assert done.objects[tgt].counters["-1/-1"] == 2
    assert done.players.alice.life == 26

    # Ordered batch events: DealDamage -> AddCounter -> LifeChange -> single TriggerQueued.
    kinds =
      Enum.map(events, fn
        %Events.DealDamage{} -> :damage
        %Events.AddCounter{kind: "-1/-1", amount: 2} -> :counter
        %Events.LifeChange{delta: 6, reason: :lifelink} -> :lifelink
        %Events.TriggerQueued{} -> :trigger
        _ -> :other
      end)
      |> Enum.reject(&(&1 == :other))

    assert kinds == [:damage, :counter, :lifelink, :trigger]
  end

  test "two separate lifelink sources produce two ordered life-gain events with running totals and two triggers" do
    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: :alice,
        step: :precombat_main,
        players: %{
          alice: %{
            battlefield: [
              %{card_def: creature("Angel A", [:lifelink], 2, 2)},
              %{card_def: creature("Angel B", [:lifelink], 3, 3)},
              %{card_def: life_repl("Plus One", 1, "Gain 1 extra life")},
              %{card_def: life_repl("Plus Two", 2, "Gain 2 extra life")},
              %{card_def: lifegain_watcher("Watcher")}
            ]
          },
          bob: %{}
        }
      })

    a = Enum.find(state.zones.battlefield, &(state.objects[&1].base.name == "Angel A"))
    b = Enum.find(state.zones.battlefield, &(state.objects[&1].base.name == "Angel B"))

    batch = [
      %Events.DealDamage{source_id: a, target: {:player, :bob}, amount: 2, combat?: true},
      %Events.DealDamage{source_id: b, target: {:player, :bob}, amount: 3, combat?: true}
    ]

    k = {__MODULE__, :done, %{}}

    assert {:awaiting_input, :alice, p1, s1, []} =
             EventPipeline.apply_all_and_continue(state, batch, k, [])

    assert {:awaiting_input, :alice, p2, s2, []} =
             Engine.handle_action(s1, :alice, {:respond, p1.id, hd(p1.options.candidates).id})

    assert {:ok, done, events} =
             Engine.handle_action(s2, :alice, {:respond, p2.id, hd(p2.options.candidates).id})

    # Angel A: 2 + 1 + 2 = 5 (20 -> 25), Angel B: 3 + 1 + 2 = 6 (25 -> 31)
    assert done.players.alice.life == 31

    gains =
      Enum.filter(events, &match?(%Events.LifeChange{reason: :lifelink}, &1))

    assert [
             %Events.LifeChange{source_id: ^a, delta: 5, new_life: 25, gain_number: 1},
             %Events.LifeChange{source_id: ^b, delta: 6, new_life: 31, gain_number: 2}
           ] = gains

    assert length(Enum.filter(events, &match?(%Events.TriggerQueued{}, &1))) == 2
  end

  test "a concession during a paused lifelink replacement choice replans cleanly without crashing" do
    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob, :carol],
        active_player_id: :alice,
        step: :precombat_main,
        players: %{
          alice: %{
            battlefield: [
              %{card_def: creature("Vampire", [:lifelink], 3, 3)},
              %{card_def: life_repl("Plus One", 1, "Gain 1 extra life")},
              %{card_def: life_repl("Plus Two", 2, "Gain 2 extra life")}
            ]
          },
          bob: %{},
          carol: %{}
        }
      })

    vamp = Enum.find(state.zones.battlefield, &(state.objects[&1].base.name == "Vampire"))

    batch = [
      %Events.DealDamage{source_id: vamp, target: {:player, :bob}, amount: 3, combat?: false}
    ]

    k = {__MODULE__, :done, %{}}

    assert {:awaiting_input, :alice, _p1, paused, []} =
             EventPipeline.apply_all_and_continue(state, batch, k, [])

    # Carol concedes while Alice's lifelink replacement choice is pending.
    assert {:awaiting_input, :alice, p2, after_concede, _} =
             Engine.handle_action(paused, :carol, :concede)

    assert p2.kind == :choose_replacement

    assert {:ok, done, _} =
             Engine.handle_action(
               after_concede,
               :alice,
               {:respond, p2.id, hd(p2.options.candidates).id}
             )

    assert done.players.carol.lost?
    assert done.players.alice.life == 26
  end

  test "cascade pauses cleanly for competing CR 616.1 MoveZone replacements instead of crashing" do
    # Two competing replacements on any card moving from library to exile
    repl = fn name, dest ->
      card(name,
        types: [:enchantment],
        abilities: [
          %{
            kind: :replacement,
            id: {:line, 1},
            line: 1,
            pattern: {:zone_move, %{object: :any, from: :library, to: :exile}},
            modification: {:redirect, dest},
            text: "Redirect #{name}"
          }
        ]
      )
    end

    cheap =
      card("CheapSpell",
        types: [:sorcery],
        mana_cost: %{generic: 1},
        mana_value: 1,
        abilities: [
          %{
            kind: :spell,
            id: {:line, 1},
            line: 1,
            targets: [],
            effect: {:change_life, :gain, :controller, 1}
          }
        ]
      )

    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: :alice,
        step: :precombat_main,
        players: %{
          alice: %{
            battlefield: [
              %{card_def: repl.("ToGY", :graveyard)},
              %{card_def: repl.("ToHand", :hand)}
            ],
            library: [%{card_def: cheap}]
          },
          bob: %{}
        }
      })

    # Cascade with spell_mv=3 pauses cleanly for CR 616.1 choice on the exiled library card
    assert {:awaiting_input, :alice, p1, paused, _} =
             Preme.Effects.VM.run(
               %{state | lki: Map.put(state.lki, 99999, %{characteristics: %{mana_value: 3}})},
               {:cascade, :self},
               %{
                 controller_id: :alice,
                 source_object_id: 99999
               },
               {__MODULE__, :done, %{}}
             )

    assert p1.kind == :choose_replacement

    # Choose the :hand replacement -> CheapSpell moves to hand instead of exile and Cascade finishes cleanly
    hand_cand =
      Enum.find(p1.options.candidates, &String.contains?(&1.source_name, "ToHand"))

    assert {:ok, done_s, _} =
             Engine.handle_action(paused, :alice, {:respond, p1.id, hand_cand.id})

    assert length(done_s.zones[{:hand, :alice}]) == 1
    assert done_s.zones[{:library, :alice}] == []
    assert done_s.zones[:exile] == []
  end

  test "DrawCard with competing MoveZone replacements pauses cleanly via EventPipeline.Batch" do
    repl = fn name, dest ->
      card(name,
        types: [:enchantment],
        abilities: [
          %{
            kind: :replacement,
            id: {:line, 1},
            line: 1,
            pattern: {:zone_move, %{object: :any, from: :library, to: :hand}},
            modification: {:redirect, dest},
            text: "Redirect #{name}"
          }
        ]
      )
    end

    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: :alice,
        step: :precombat_main,
        players: %{
          alice: %{
            battlefield: [
              %{card_def: repl.("ToExile", :exile)},
              %{card_def: repl.("ToGY", :owner_graveyard)}
            ],
            library: [%{card_def: creature("TopCard", [], 2, 2)}]
          },
          bob: %{}
        }
      })

    k = {__MODULE__, :done, %{}}

    assert {:awaiting_input, :alice, p1, paused, _} =
             EventPipeline.apply_all_and_continue(
               state,
               [%Events.DrawCard{player_id: :alice}],
               k,
               []
             )

    assert p1.kind == :choose_replacement
    exile_cand = Enum.find(p1.options.candidates, &String.contains?(&1.source_name, "ToExile"))

    assert {:ok, done_s, evs} =
             Engine.handle_action(paused, :alice, {:respond, p1.id, exile_cand.id})

    assert length(done_s.zones[:exile]) == 1
    assert done_s.zones[{:hand, :alice}] == []
    assert Enum.any?(evs, &match?(%Events.DrawCard{failed?: false}, &1))

    assert Enum.any?(
             evs,
             &match?(%Events.MoveZone{to: :exile, batch_id: id} when is_integer(id), &1)
           )
  end

  test "primary MoveZone and deferred DrawCard sub-batch share the same move_batch_id" do
    repl = fn name, dest ->
      card(name,
        types: [:enchantment],
        abilities: [
          %{
            kind: :replacement,
            id: {:line, 1},
            line: 1,
            pattern: {:zone_move, %{object: :any, from: :library, to: :hand}},
            modification: {:redirect, dest},
            text: "Redirect #{name}"
          }
        ]
      )
    end

    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: :alice,
        step: :precombat_main,
        players: %{
          alice: %{
            battlefield: [
              %{card_def: repl.("ToExile", :exile)},
              %{card_def: repl.("ToGY", :owner_graveyard)}
            ],
            hand: [%{card_def: creature("HandBear", [], 2, 2)}],
            library: [%{card_def: creature("LibBear", [], 2, 2)}]
          },
          bob: %{}
        }
      })

    [hand_bear] = state.zones[{:hand, :alice}]
    k = {__MODULE__, :done, %{}}

    batch = [
      %Events.MoveZone{
        object_id: hand_bear,
        to: :battlefield,
        controller_id: :alice,
        reason: :effect,
        position: :bottom
      },
      %Events.DrawCard{player_id: :alice}
    ]

    assert {:awaiting_input, :alice, p1, paused, _} =
             EventPipeline.apply_all_and_continue(state, batch, k, [])

    assert p1.kind == :choose_replacement
    exile_cand = Enum.find(p1.options.candidates, &String.contains?(&1.source_name, "ToExile"))

    assert {:ok, done_s, evs} =
             Engine.handle_action(paused, :alice, {:respond, p1.id, exile_cand.id})

    bf_bear = Enum.find(done_s.zones[:battlefield], &(done_s.objects[&1].base.name == "HandBear"))
    [exiled_bear] = done_s.zones[:exile]

    bf_batch_id = done_s.objects[bf_bear].meta.move_batch_id
    exile_batch_id = done_s.objects[exiled_bear].meta.move_batch_id
    assert is_integer(bf_batch_id)
    assert bf_batch_id == exile_batch_id

    move_batch_ids =
      evs
      |> Enum.filter(&match?(%Events.MoveZone{}, &1))
      |> Enum.map(& &1.batch_id)

    assert move_batch_ids == [bf_batch_id, bf_batch_id]
  end

  test "multi-draw batch defers subsequent draws in order and handles empty library cleanly" do
    # Replacements only apply to creature cards moving from library to hand.
    # Library order: [TopCreature, SecondLand]. Without deferred_draw_players tracking,
    # the second DrawCard would execute synchronously BEFORE the first paused DrawCard
    # and steal TopCreature out of order!
    creature_repl = fn name, dest ->
      card(name,
        types: [:enchantment],
        abilities: [
          %{
            kind: :replacement,
            id: {:line, 1},
            line: 1,
            pattern: {:zone_move, %{object: {:type, :creature}, from: :library, to: :hand}},
            modification: {:redirect, dest},
            text: "Redirect #{name}"
          }
        ]
      )
    end

    land = card("Forest", types: [:land], subtypes: ["Forest"], mana_cost: %{}, mana_value: 0)

    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: :alice,
        step: :precombat_main,
        players: %{
          alice: %{
            battlefield: [
              %{card_def: creature_repl.("ToExile", :exile)},
              %{card_def: creature_repl.("ToGY", :owner_graveyard)}
            ],
            library: [
              %{card_def: creature("TopCreature", [], 2, 2)},
              %{card_def: land}
            ]
          },
          bob: %{}
        }
      })

    k = {__MODULE__, :done, %{}}
    two_draws = [%Events.DrawCard{player_id: :alice}, %Events.DrawCard{player_id: :alice}]

    assert {:awaiting_input, :alice, p1, paused, _} =
             EventPipeline.apply_all_and_continue(state, two_draws, k, [])

    assert p1.kind == :choose_replacement
    # Second draw must NOT have stolen TopCreature or moved Forest yet.
    assert length(paused.zones[{:library, :alice}]) == 2
    assert paused.zones[{:hand, :alice}] == []

    exile_cand = Enum.find(p1.options.candidates, &String.contains?(&1.source_name, "ToExile"))

    assert {:ok, done_s, evs} =
             Engine.handle_action(paused, :alice, {:respond, p1.id, exile_cand.id})

    # Draw 1 redirected TopCreature to exile (draw_number 1); Draw 2 drew Forest to hand (draw_number 2).
    assert [exiled_oid] = done_s.zones[:exile]
    assert done_s.objects[exiled_oid].base.name == "TopCreature"
    assert [hand_oid] = done_s.zones[{:hand, :alice}]
    assert done_s.objects[hand_oid].base.name == "Forest"
    assert done_s.zones[{:library, :alice}] == []

    draw_evs = Enum.filter(evs, &match?(%Events.DrawCard{}, &1))

    assert [
             %Events.DrawCard{failed?: false, draw_number: 1},
             %Events.DrawCard{failed?: false, draw_number: 2}
           ] = draw_evs

    # Empty library on second deferred draw (1-card library + 2 draws -> CR 121.4 / CR 704.5b)
    {:ok, one_card_state, _} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: :alice,
        step: :precombat_main,
        players: %{
          alice: %{
            battlefield: [
              %{card_def: creature_repl.("ToExile", :exile)},
              %{card_def: creature_repl.("ToGY", :owner_graveyard)}
            ],
            library: [%{card_def: creature("OnlyCard", [], 2, 2)}]
          },
          bob: %{}
        }
      })

    assert {:awaiting_input, :alice, p_one, paused_one, _} =
             EventPipeline.apply_all_and_continue(one_card_state, two_draws, k, [])

    exile_cand_one =
      Enum.find(p_one.options.candidates, &String.contains?(&1.source_name, "ToExile"))

    assert {:ok, done_empty, evs_empty} =
             Engine.handle_action(paused_one, :alice, {:respond, p_one.id, exile_cand_one.id})

    assert done_empty.players.alice.drew_from_empty_library?
    assert length(done_empty.zones[:exile]) == 1

    assert [
             %Events.DrawCard{failed?: false},
             %Events.DrawCard{failed?: true}
           ] = Enum.filter(evs_empty, &match?(%Events.DrawCard{}, &1))
  end

  test "sub-batch emitting PlayerLost terminates the game via maybe_end_game_after_losses" do
    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: :alice,
        step: :precombat_main,
        players: %{
          alice: %{
            battlefield: [
              %{card_def: life_repl("Plus One", 1, "Gain 1 extra life")},
              %{card_def: life_repl("Plus Two", 2, "Gain 2 extra life")}
            ]
          },
          bob: %{}
        }
      })

    k = {__MODULE__, :done, %{}}

    assert {:awaiting_input, :alice, p1, paused, _} =
             EventPipeline.apply_all_and_continue(
               state,
               [%Events.LifeChange{player_id: :alice, delta: 2, new_life: 22}],
               k,
               []
             )

    # Inject a pending sub-batch emitting PlayerLost into the paused EventPipeline continuation
    {EventPipeline, :handle_replacement_choice, ctx} = paused.pending_prompt.continuation

    batch =
      EventPipeline.Batch.new(
        state,
        %{},
        [],
        [[%Events.PlayerLost{player_id: :bob, reason: :effect}]],
        state.counters.next_timestamp
      )

    paused_with_loss =
      put_in(
        paused.pending_prompt.continuation,
        {EventPipeline, :handle_replacement_choice, Map.put(ctx, :batch, batch)}
      )

    assert {:ok, finished, evs} =
             Engine.handle_action(
               paused_with_loss,
               :alice,
               {:respond, p1.id, hd(p1.options.candidates).id}
             )

    assert finished.status == :finished
    assert finished.outcome == {:win, :alice}
    assert finished.players.bob.lost?
    assert Enum.any?(evs, &match?(%Events.GameEnded{outcome: {:win, :alice}}, &1))
  end
end
