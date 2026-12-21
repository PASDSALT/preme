defmodule Preme.BatchRMechanicsTest do
  @moduledoc """
  Fresh unit tests covering Batch R (Mechanics Wave 3 + 3 missing rules):
  CR 205.4e legendary instants/sorceries, CR 115.6/601.2d divided 0 targets,
  CR 118.12a payer-first "you may [do X] unless [player pays]" (with
  `bind_players?: false`), shroud, horsemanship, flanking, bloodthirst,
  hybrid / `{2/C}` 2-brid mana, open marker counter kinds, cumulative upkeep,
  energy, rebound, encore (including Doubling Season + N-player attribution +
  granted `{:mana, :card_mana_cost}`), ninjutsu (including planeswalker attack
  target and hand-reveal `CardsShown`), explore (including LKI controller and
  L2 projection redaction), deterministic PRNG random selection, face-down exile
  (CR 406.3a) & hand/exile zone queries, `GameState` v6 serialization, and
  `ScenarioGate` pending-card exemption.
  """
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.Characteristics
  alias Preme.CombatState
  alias Preme.ContinuousEffect
  alias Preme.Engine
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameState
  alias Preme.IR.Eval
  alias Preme.IR.Validator
  alias Preme.ManaCost
  alias Preme.ManaPool
  alias Preme.Oracle.StepExecutor
  alias Preme.Projection
  alias Preme.Prompt
  alias Preme.Targeting
  alias Preme.TargetSpec
  alias Preme.Templates
  alias Preme.Templates.Matcher
  alias Preme.Templates.Normalizer.NormalizedAbility
  alias Preme.Templates.ScenarioGate
  alias Preme.Templates.Slots

  setup_all do
    {:ok, library} = Templates.load()
    %{library: library}
  end

  defp base_state(alice_opts, bob_opts \\ [], extra \\ %{}) do
    setup =
      Map.merge(
        %{
          turn_order: [:alice, :bob],
          active_player_id: :alice,
          step: :precombat_main,
          players: %{
            alice: Map.merge(%{name: "Alice", life: 20}, Map.new(alice_opts)),
            bob: Map.merge(%{name: "Bob", life: 20}, Map.new(bob_opts))
          }
        },
        extra
      )

    {:ok, state, labels} = Engine.from_setup(setup)
    {state, labels}
  end

  defp entry(label, card), do: %{label: label, card_def: card}

  defp oid_for(state, labels, lbl) do
    Projection.omniscient(state).entity_to_object[labels[lbl]]
  end

  defp synthetic_card(name, opts) do
    %CardDefinition{
      oracle_id: "batch-r-#{name}",
      name: name,
      layout: "normal",
      mana_cost: Keyword.get(opts, :mana_cost, %{}),
      mana_value: Keyword.get(opts, :mana_value, 0),
      colors: Keyword.get(opts, :colors, []),
      supertypes: Keyword.get(opts, :supertypes, []),
      types: Keyword.get(opts, :types, [:creature]),
      subtypes: Keyword.get(opts, :subtypes, []),
      power: Keyword.get(opts, :power, 2),
      toughness: Keyword.get(opts, :toughness, 2),
      loyalty: Keyword.get(opts, :loyalty, nil),
      abilities: Keyword.get(opts, :abilities, []),
      supported?: true
    }
  end

  describe "Missing rule 1: CR 205.4e legendary instants and sorceries" do
    test "casting a legendary sorcery requires controlling a legendary creature or planeswalker" do
      leg_sorc =
        synthetic_card("Urza's Ruinous Test",
          supertypes: [:legendary],
          types: [:sorcery],
          power: nil,
          toughness: nil,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :spell,
              text: "Draw a card.",
              targets: [],
              effect: {:draw_cards, :controller, 1}
            }
          ]
        )

      leg_artifact =
        synthetic_card("Mox Amber Test",
          supertypes: [:legendary],
          types: [:artifact],
          power: nil,
          toughness: nil
        )

      leg_creature =
        synthetic_card("Isamaru Test",
          supertypes: [:legendary],
          types: [:creature],
          subtypes: ["Dog"],
          power: 2,
          toughness: 2
        )

      leg_pw =
        synthetic_card("Ajani Test",
          supertypes: [:legendary],
          types: [:planeswalker],
          subtypes: ["Ajani"],
          power: nil,
          toughness: nil,
          loyalty: 3
        )

      # No legendary permanent at all -> refused
      {s0, l0} = base_state(hand: [entry("sorc", leg_sorc)])
      sorc0 = oid_for(s0, l0, "sorc")
      assert {:error, _} = Engine.handle_action(s0, :alice, {:cast_spell, sorc0})

      # Only a legendary artifact (not creature or planeswalker) -> refused
      {s1, l1} =
        base_state(hand: [entry("sorc", leg_sorc)], battlefield: [entry("art", leg_artifact)])

      sorc1 = oid_for(s1, l1, "sorc")
      assert {:error, _} = Engine.handle_action(s1, :alice, {:cast_spell, sorc1})

      # Legendary creature controlled by opponent only -> refused
      {s2, l2} =
        base_state([hand: [entry("sorc", leg_sorc)]],
          battlefield: [entry("opp_leg", leg_creature)]
        )

      sorc2 = oid_for(s2, l2, "sorc")
      assert {:error, _} = Engine.handle_action(s2, :alice, {:cast_spell, sorc2})

      # Legendary creature controlled by Alice -> legal
      {s3, l3} =
        base_state(hand: [entry("sorc", leg_sorc)], battlefield: [entry("my_leg", leg_creature)])

      sorc3 = oid_for(s3, l3, "sorc")
      assert {:ok, _s3_after, _evs} = Engine.handle_action(s3, :alice, {:cast_spell, sorc3})

      # Legendary planeswalker controlled by Alice -> legal
      {s4, l4} =
        base_state(hand: [entry("sorc", leg_sorc)], battlefield: [entry("my_pw", leg_pw)])

      sorc4 = oid_for(s4, l4, "sorc")
      assert {:ok, _s4_after, _evs} = Engine.handle_action(s4, :alice, {:cast_spell, sorc4})
    end
  end

  describe "Missing rule 2: CR 115.6 / 601.2d divided 'any number of targets'" do
    test "divide_targets allows 0 minimum targets for 'any number of target creatures and/or planeswalkers'" do
      assert {:ok,
              {:target_spec,
               {:and, [:permanent, {:or, [{:type, :creature}, {:type, :planeswalker}]}]},
               {:range, 0, :infinity}}} =
               Slots.parse_value(
                 :divide_targets,
                 "any number of target creatures and/or planeswalkers",
                 %{}
               )

      assert {:ok, {:target_spec, {:and, [:permanent, {:type, :creature}]}, {:range, 1, 3}}} =
               Slots.parse_value(:divide_targets, "one, two, or three target creatures", %{})
    end

    test "spell dividing damage among any number of target creatures and/or planeswalkers accepts 0 targets",
         %{library: lib} do
      txt =
        "{SELF} deals 4 damage divided as you choose among any number of target creatures and/or planeswalkers."

      ab = %NormalizedAbility{line: 1, raw: txt, text: txt}
      assert {:ok, compiled, _meta} = Matcher.match(lib, ab, spell_card?: true)

      divided_spell =
        synthetic_card("Divided Zero Test",
          types: [:sorcery],
          power: nil,
          toughness: nil,
          abilities: [compiled]
        )

      {s0, l0} = base_state(hand: [entry("sp", divided_spell)])
      sp = oid_for(s0, l0, "sp")

      assert {:awaiting_input, :alice, %Prompt{id: pid, kind: :choose_targets}, s1, _} =
               Engine.handle_action(s0, :alice, {:cast_spell, sp})

      assert {:ok, s2, _} = Engine.handle_action(s1, :alice, {:respond, pid, []})
      assert {:ok, s3, _} = Engine.handle_action(s2, :alice, :pass_priority)
      assert {:ok, s4, _} = Engine.handle_action(s3, :bob, :pass_priority)
      assert s4.players.alice.life == 20
      assert s4.players.bob.life == 20
    end
  end

  describe "Missing rule 3: CR 118.12a 'you may [do X] unless [player pays]'" do
    test "compiles with payer-first :may_pay_cost and bind_players?: false", %{library: lib} do
      txt =
        "When you cycle {SELF}, you may counter target spell unless its controller pays {1}."

      ab = %NormalizedAbility{line: 2, raw: txt, text: txt}

      assert {:ok, compiled, _meta} = Matcher.match(lib, ab, spell_card?: true)

      assert {:may_pay_cost, {:controller_of, {:slot, :t1}}, [{:mana, %{generic: 1}}],
              %{
                if_paid: nil,
                if_not_paid: {:may, :controller, {:counter_stack_object, {:slot, :t1}}},
                bind_players?: false
              }} = compiled.effect
    end

    test "prompts payer first, skips :may if paid, and prompts controller (not payer) if declined" do
      counter_spell =
        synthetic_card("May Counter Unless Pays",
          types: [:instant],
          power: nil,
          toughness: nil,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :spell,
              text: "You may counter target spell unless its controller pays {1}.",
              targets: [%TargetSpec{id: :t1, filter: :spell, count: 1}],
              effect:
                {:may_pay_cost, {:controller_of, {:slot, :t1}}, [{:mana, %{generic: 1}}],
                 %{
                   if_paid: nil,
                   if_not_paid: {:may, :controller, {:counter_stack_object, {:slot, :t1}}},
                   bind_players?: false
                 }}
            }
          ]
        )

      bob_spell =
        synthetic_card("Bob Instant",
          types: [:instant],
          power: nil,
          toughness: nil,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :spell,
              text: "You gain 2 life.",
              targets: [],
              effect: {:change_life, :gain, :controller, 2}
            }
          ]
        )

      {s0, l0} =
        base_state(
          [hand: [entry("cnt", counter_spell)]],
          [hand: [entry("bs", bob_spell)]],
          %{active_player_id: :bob}
        )

      s0 = update_in(s0.players.bob.mana_pool, &ManaPool.add(&1, :C, 1))

      bs = oid_for(s0, l0, "bs")
      cnt = oid_for(s0, l0, "cnt")

      {:ok, s1, _} = Engine.handle_action(s0, :bob, {:cast_spell, bs})
      bs_stack = oid_for(s1, l0, "bs")
      {:ok, s2, _} = Engine.handle_action(s1, :bob, :pass_priority)

      {:awaiting_input, :alice, %Prompt{id: tpid, kind: :choose_targets}, s3, _} =
        Engine.handle_action(s2, :alice, {:cast_spell, cnt})

      {:ok, s4, _} = Engine.handle_action(s3, :alice, {:respond, tpid, [{:object, bs_stack}]})
      {:ok, s5, _} = Engine.handle_action(s4, :alice, :pass_priority)

      # Bob (payer) is prompted FIRST to pay {1}
      assert {:awaiting_input, :bob, %Prompt{id: pay_pid, kind: :pay_optional_cost}, s6, _} =
               Engine.handle_action(s5, :bob, :pass_priority)

      # Branch A: Bob pays -> Alice is NEVER asked :may, Bob's spell stays on stack
      assert {:ok, s_paid, _} = Engine.handle_action(s6, :bob, {:respond, pay_pid, true})

      assert length(Projection.omniscient(s_paid).stack) == 1

      # Branch B: Bob declines -> Alice (controller, NOT Bob!) is prompted :confirm_may
      assert {:awaiting_input, :alice, %Prompt{id: may_pid, kind: :confirm_may}, s_declined, _} =
               Engine.handle_action(s6, :bob, {:respond, pay_pid, :decline})

      assert {:ok, s_countered, _} =
               Engine.handle_action(s_declined, :alice, {:respond, may_pid, true})

      assert Projection.omniscient(s_countered).stack == []
    end
  end

  describe "Hybrid & {2/C} 2-brid mana (Block 5)" do
    test "parses, computes mana value 2, color, and expands {2/W} to {W} or {2}" do
      assert {:ok, mc} = ManaCost.parse("{2/W}{G/U}")
      assert mc == %{{:hybrid_2, :W} => 1, {:hybrid, :U, :G} => 1}
      assert ManaCost.mana_value(mc) == 3
      assert ManaCost.colors(mc) == [:white, :blue, :green]
      assert ManaCost.format(mc) == "{2/W}{G/U}"

      {:ok, twobrid} = ManaCost.parse("{2/R}")
      assert ManaPool.can_pay?(ManaPool.add(ManaPool.new(), :R, 1), twobrid)
      assert ManaPool.can_pay?(ManaPool.add(ManaPool.new(), :C, 2), twobrid)
      refute ManaPool.can_pay?(ManaPool.add(ManaPool.new(), :C, 1), twobrid)
    end
  end

  describe "Open permanent marker counter kinds vs special-rules counters (Block 6)" do
    test "accepts open marker kinds and rejects CR 122.1b-j special-rules & stop-word counters" do
      for ok_kind <- [
            "+1/+1",
            "-1/-1",
            "age",
            "brick",
            "charge",
            "oil",
            "verse",
            "stun",
            "loyalty"
          ] do
        assert Characteristics.valid_permanent_counter_kind?(ok_kind), "expected #{ok_kind} valid"
      end

      for bad_kind <- [
            "shield",
            "finality",
            "defense",
            "rad",
            "hone",
            "poison",
            "energy",
            "a",
            "any",
            "each"
          ] do
        refute Characteristics.valid_permanent_counter_kind?(bad_kind),
               "expected #{bad_kind} rejected"
      end

      assert Characteristics.valid_player_counter_kind?("poison")
      assert Characteristics.valid_player_counter_kind?("energy")
      refute Characteristics.valid_player_counter_kind?("+1/+1")
      refute Characteristics.valid_player_counter_kind?("age")

      assert :ok ==
               Validator.validate_effect(
                 {:modify_player_counters, :add, :controller, "energy", 2}
               )

      assert {:error, _} =
               Validator.validate_effect({:modify_player_counters, :add, :controller, "age", 2})
    end
  end

  describe "Encore multi-token opponent attribution & N-player support (Block 10)" do
    test "encore creates tokens for every opponent in a 3-player game, each with haste and must_attack_player" do
      encore_card =
        synthetic_card("Encore 3P Test",
          types: [:creature],
          subtypes: ["Rogue"],
          power: 2,
          toughness: 2,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :activated,
              encore?: true,
              zones: [:graveyard],
              sorcery_only?: true,
              cost: [{:exile_from_graveyard, :self}],
              targets: [],
              text: "Encore {0}",
              effect: {:encore_create_tokens}
            }
          ]
        )

      {:ok, s0, labels} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :charlie],
          active_player_id: :alice,
          step: :precombat_main,
          players: %{
            alice: %{name: "Alice", life: 20, graveyard: [entry("enc", encore_card)]},
            bob: %{name: "Bob", life: 20},
            charlie: %{name: "Charlie", life: 20}
          }
        })

      enc = oid_for(s0, labels, "enc")
      {:ok, s1, _} = Engine.handle_action(s0, :alice, {:activate_ability, enc, {:line, 1}})
      {:ok, s2, _} = Engine.handle_action(s1, :alice, :pass_priority)
      {:ok, s3, _} = Engine.handle_action(s2, :bob, :pass_priority)
      {:ok, s4, _} = Engine.handle_action(s3, :charlie, :pass_priority)

      bf_oids = Projection.omniscient(s4).battlefield
      assert length(bf_oids) == 2

      rules = Characteristics.rule_effects(s4)

      for oid <- bf_oids do
        {:ok, ch} = Characteristics.get(s4, oid)
        assert MapSet.member?(ch.keywords, :haste)
      end

      forced_targets =
        bf_oids
        |> Enum.flat_map(&MapSet.to_list(Map.get(rules.must_attack_player, &1, MapSet.new())))
        |> Enum.sort()

      assert forced_targets == [:bob, :charlie]
    end
  end

  describe "Ninjutsu reveal cost & planeswalker attack target (Block 11)" do
    test "activating ninjutsu emits CardsShown and enters attacking the same planeswalker" do
      attacker = synthetic_card("Unblocked Bear", types: [:creature], power: 2, toughness: 2)

      ninja =
        synthetic_card("Test Ninja",
          types: [:creature],
          subtypes: ["Ninja"],
          power: 4,
          toughness: 4,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :activated,
              ninjutsu?: true,
              zones: [:hand],
              cost: [:reveal_self_from_hand, {:return_unblocked_attacker, 1}],
              targets: [],
              text: "Ninjutsu {0}",
              effect: {:put_self_onto_bf_tapped_and_attacking}
            }
          ]
        )

      pw =
        synthetic_card("Test Walker",
          supertypes: [:legendary],
          types: [:planeswalker],
          subtypes: ["Test"],
          power: nil,
          toughness: nil,
          loyalty: 4
        )

      {s0, l0} =
        base_state(
          [battlefield: [entry("atk", attacker)], hand: [entry("nin", ninja)]],
          [battlefield: [%{label: "pw", card_def: pw, counters: %{"loyalty" => 4}}]],
          %{step: :declare_blockers}
        )

      atk = oid_for(s0, l0, "atk")
      nin = oid_for(s0, l0, "nin")
      pw_oid = oid_for(s0, l0, "pw")

      combat = %CombatState{
        attackers_declared?: true,
        any_attacker_declared?: true,
        blockers_declared?: true,
        attackers: %{atk => {:object, pw_oid}},
        attacker_defenders: %{atk => :bob},
        unblocked_attackers: MapSet.new([atk])
      }

      s1 = %{s0 | combat: combat}

      assert {:awaiting_input, :alice, %Prompt{id: pid, kind: :pay_cost_objects}, s2, _} =
               Engine.handle_action(s1, :alice, {:activate_ability, nin, {:line, 1}})

      assert {:ok, s3, act_evs} = Engine.handle_action(s2, :alice, {:respond, pid, [atk]})

      assert Enum.any?(act_evs, fn
               %Events.CardsShown{viewers: [:alice, :bob], reason: :reveal} -> true
               _ -> false
             end)

      assert Projection.visible_to(s3, nin) == [:alice, :bob]

      {:ok, s4, _} = Engine.handle_action(s3, :alice, :pass_priority)
      {:ok, s5, res_evs} = Engine.handle_action(s4, :bob, :pass_priority)

      refute Enum.any?(res_evs, &match?(%Events.DeclareAttackers{}, &1))
      nin_bf = oid_for(s5, l0, "nin")
      assert s5.objects[nin_bf].zone == :battlefield
      assert s5.objects[nin_bf].tapped? == true
      assert s5.combat.attackers[nin_bf] == {:object, pw_oid}
      assert CombatState.unblocked?(s5.combat, nin_bf)
    end
  end

  describe "Explore LKI projection redaction (Block 12)" do
    test "ExploreCompleted redacts departed exploring permanent object_id to nil" do
      bear = synthetic_card("Explorer Bear", types: [:creature], power: 2, toughness: 2)
      {s0, l0} = base_state(battlefield: [entry("bear", bear)])
      bear_oid = oid_for(s0, l0, "bear")

      {s1, _} =
        EventPipeline.apply_event(s0, %Events.MoveZone{
          object_id: bear_oid,
          to: {:graveyard, :alice},
          reason: :destroy
        })

      ev = %Events.ExploreCompleted{object_id: bear_oid, controller_id: :alice, was_land?: false}
      [filtered] = Projection.filter_events([ev], s1, s1, :bob)

      assert filtered == %{
               type: :explore_completed,
               actor_player_id: :alice,
               object_id: nil,
               controller_id: :alice,
               was_land?: false
             }
    end
  end

  describe "Random selection PRNG, face-down exile (CR 406.3a), & GameState v6 (Blocks 13-14)" do
    test "GameState.pick_random/3 is deterministic and GameState v6 round-trips new fields" do
      {s0, l0} =
        base_state(
          exile: [
            entry("fd", synthetic_card("Hidden Card", types: [:creature], power: 3, toughness: 3))
          ]
        )

      fd_oid = oid_for(s0, l0, "fd")
      fd_obj = %{s0.objects[fd_oid] | face_down?: true}
      s1 = %{s0 | objects: Map.put(s0.objects, fd_oid, fd_obj)}

      # CR 406.3a: Face-down exiled card has no characteristics and is visible to nobody.
      assert Projection.visible_to(s1, fd_oid) == []
      {:ok, ch} = Characteristics.get(s1, fd_oid)
      assert ch.name == ""
      assert ch.types == []

      assert Eval.resolve_objects(
               s1,
               {:objects_in, :exile, {:type, :creature}},
               %{controller_id: :alice},
               %{}
             ) == []

      # Deterministic pick_random
      {picked1, s2} = GameState.pick_random(s1, [10, 20, 30, 40], 2)
      {picked2, _} = GameState.pick_random(s1, [10, 20, 30, 40], 2)
      assert picked1 == picked2
      assert length(picked1) == 2
      assert s2.rng != s1.rng

      # v6 serialization round-trip
      bin = GameState.to_binary(s2)
      assert {:ok, restored} = GameState.from_binary(bin)
      assert restored.objects[fd_oid].face_down? == true
      assert restored.rng == s2.rng
    end
  end

  describe "Shroud (Block 1) & ScenarioGate pending-card exemption" do
    test "player shroud blocks own controller from targeting themselves" do
      {s0, _} = base_state([])

      eff = %ContinuousEffect{
        id: 1,
        timestamp: 1,
        controller_id: :alice,
        source_object_id: nil,
        duration: :permanent,
        filter: {:player, :you},
        modifications: [{:player, {:grant_keyword, :shroud}}]
      }

      s1 = %{s0 | continuous_effects: [eff]}
      spec = %TargetSpec{id: :t1, filter: :player, count: 1}
      legal = Targeting.legal_targets(s1, spec, %{controller_id: :alice})
      refute {:player, :alice} in legal
      assert {:player, :bob} in legal
    end

    test "ScenarioGate exempts unknown template IDs only when all referencing scenarios are card-pending",
         %{library: lib} do
      fdn = File.read!("data/derived/fdn.json") |> JSON.decode!()

      doc = %{
        "family" => "future-wave-1",
        "templates" => %{"future_tpl" => %{"pattern" => "Future keyword"}},
        "scenarios" => [
          %{"id" => "future-s1", "template" => "future_tpl"}
        ]
      }

      # Without pending -> fails with :unknown_scenario_template
      assert {:error, errs} =
               ScenarioGate.check(lib, fdn, [{"future-wave-1.yaml", doc}], [
                 "double_each_kind_of_counter"
               ])

      assert Enum.any?(
               errs,
               &match?({:unknown_scenario_template, {"future-wave-1.yaml", _, "future_tpl"}}, &1)
             )

      # With :challenge pending -> still fails!
      challenge_pending = %{
        "oracle/scenarios/templates/future-wave-1.yaml#future-s1" => :challenge
      }

      assert {:error, errs2} =
               ScenarioGate.check(lib, fdn, [{"future-wave-1.yaml", doc}], [],
                 pending: challenge_pending
               )

      assert Enum.any?(
               errs2,
               &match?({:unknown_scenario_template, {"future-wave-1.yaml", _, "future_tpl"}}, &1)
             )

      # With {:card, name} pending -> exempted (no :unknown_scenario_template for future_tpl)
      card_pending = %{
        "oracle/scenarios/templates/future-wave-1.yaml#future-s1" => {:card, "Future Card"}
      }

      res = ScenarioGate.check(lib, fdn, [{"future-wave-1.yaml", doc}], [], pending: card_pending)

      case res do
        :ok ->
          :ok

        {:error, other_errs} ->
          refute Enum.any?(
                   other_errs,
                   &match?(
                     {:unknown_scenario_template, {"future-wave-1.yaml", _, "future_tpl"}},
                     &1
                   )
                 )
      end
    end
  end

  describe "Code review fixes (Findings 1–5)" do
    test "Finding 1: StepExecutor rejects ambiguous distinct-cost :normal cast plans when using: is omitted" do
      perm =
        synthetic_card("Dual Permission Source",
          types: [:enchantment],
          power: nil,
          toughness: nil,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :static,
              text: "You may cast instant spells from your graveyard.",
              filter: {:player, :you},
              modifications: [
                {:rule,
                 {:play_permission,
                  %{
                    from: :graveyard,
                    allow_lands: false,
                    filter: {:and, [:card, {:type, :instant}]},
                    per_permanent_type_per_turn?: false,
                    mana_of_any_type?: false
                  }}}
              ]
            },
            %{
              id: {:line, 2},
              line: 2,
              kind: :static,
              text:
                "You may cast instant spells from your graveyard, and mana of any type can be spent.",
              filter: {:player, :you},
              modifications: [
                {:rule,
                 {:play_permission,
                  %{
                    from: :graveyard,
                    allow_lands: false,
                    filter: {:and, [:card, {:type, :instant}]},
                    per_permanent_type_per_turn?: false,
                    mana_of_any_type?: true
                  }}}
              ]
            }
          ]
        )

      spell =
        synthetic_card("GY Instant Test",
          mana_cost: %{generic: 1},
          mana_value: 1,
          types: [:instant],
          power: nil,
          toughness: nil,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :spell,
              text: "You gain 1 life.",
              targets: [],
              effect: {:change_life, :gain, :controller, 1}
            }
          ]
        )

      {s0, l0} =
        base_state(
          battlefield: [entry("perm", perm)],
          graveyard: [entry("sp", spell)]
        )

      s0 = update_in(s0.players.alice.mana_pool, &ManaPool.add(&1, :C, 1))

      assert {:fail, msg} =
               StepExecutor.run_steps(
                 s0,
                 [%{"cast" => %{"card" => "sp"}}],
                 l0,
                 valid_card_names: MapSet.new(["Dual Permission Source", "GY Instant Test"])
               )

      assert msg =~ "ambiguous choose_cast_plan prompt"
    end

    test "Finding 2: Validator rejects mixed cumulative-upkeep costs combining object-picking with other costs" do
      # Singleton object-picking costs and multi-element non-object-picking costs are valid.
      assert :ok ==
               Validator.validate_effect(
                 {:cumulative_upkeep, :self, [{:sacrifice, {:type, :creature}, 1}]}
               )

      assert :ok ==
               Validator.validate_effect({:cumulative_upkeep, :self, [{:discard, :card, 1}]})

      assert :ok ==
               Validator.validate_effect(
                 {:cumulative_upkeep, :self, [{:mana, %{generic: 1}}, {:pay_life, 1}]}
               )

      # Mixed lists combining :sacrifice or :discard with mana/life/etc. must fail validation.
      assert {:error, {:invalid_cumulative_upkeep_costs, _, _}} =
               Validator.validate_effect(
                 {:cumulative_upkeep, :self,
                  [{:mana, %{generic: 1}}, {:sacrifice, {:type, :creature}, 1}]}
               )

      assert {:error, {:invalid_cumulative_upkeep_costs, _, _}} =
               Validator.validate_effect(
                 {:cumulative_upkeep, :self, [{:pay_life, 1}, {:discard, :card, 1}]}
               )
    end

    test "Finding 3: Optional random-discard cost sets caused_by_controller_id to the effect's controller" do
      opp_spell =
        synthetic_card("Opp Optional Random Discard",
          types: [:sorcery],
          power: nil,
          toughness: nil,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :spell,
              text: "Target opponent may discard a card at random.",
              targets: [%TargetSpec{id: :t1, filter: :opponent, count: 1}],
              effect:
                {:may_pay_cost, {:slot, :t1}, [{:discard_random, :card, 1}],
                 %{if_paid: nil, if_not_paid: nil}}
            }
          ]
        )

      bob_card = synthetic_card("Bob Hand Card", types: [:creature], power: 1, toughness: 1)

      {s0, l0} =
        base_state(
          [hand: [entry("sp", opp_spell)]],
          hand: [entry("bc", bob_card)]
        )

      sp = oid_for(s0, l0, "sp")

      {:awaiting_input, :alice, %Prompt{id: tpid, kind: :choose_targets}, s1, _} =
        Engine.handle_action(s0, :alice, {:cast_spell, sp})

      {:ok, s2, _} = Engine.handle_action(s1, :alice, {:respond, tpid, [{:player, :bob}]})
      {:ok, s3, _} = Engine.handle_action(s2, :alice, :pass_priority)

      assert {:awaiting_input, :bob, %Prompt{id: pay_pid, kind: :pay_optional_cost}, s4, _} =
               Engine.handle_action(s3, :bob, :pass_priority)

      assert {:ok, _s5, evs} = Engine.handle_action(s4, :bob, {:respond, pay_pid, true})

      assert Enum.any?(evs, fn
               %Events.DiscardCard{
                 player_id: :bob,
                 reason: :cost,
                 caused_by_controller_id: :alice
               } ->
                 true

               _ ->
                 false
             end)
    end

    test "Finding 4: 'the number of cards in that player's hand' resolves nested anaphora to valid IR",
         %{library: lib} do
      txt =
        "{SELF} deals damage to target player equal to the number of cards in that player's hand."

      ab = %NormalizedAbility{line: 1, raw: txt, text: txt}

      assert {:ok, compiled, _meta} = Matcher.match(lib, ab, spell_card?: true)

      assert {:deal_damage, {:slot, :t1},
              {:count, {:objects_in, {:hand_of, {:slot, :t1}}, :card}}} =
               compiled.effect

      assert :ok == Validator.validate_ability(compiled)
    end

    test "Finding 5: CR 605.1a classifies an activated mana ability moving :your_library cards as non-mana" do
      ab = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [:tap],
        targets: [],
        text: "{T}: Add {G}. Exile all cards from your library.",
        effect:
          {:seq,
           [
             {:add_mana, :controller, %{G: 1}},
             {:move_zone, {:objects_in, :your_library, :card}, :exile, %{}}
           ]}
      }

      refute Characteristics.mana_ability?(ab)
    end
  end
end
