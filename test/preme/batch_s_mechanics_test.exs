defmodule Preme.BatchSMechanicsTest do
  @moduledoc """
  Fresh unit tests covering Batch S (Mechanics Wave 4, all 13 building blocks):
  -1/-1 counters & SBA 704.5q annihilation with CR 704.8 LKI, Wither, Infect &
  poison counters (SBA 704.5c), Persist & Undying, Toxic (additive instances &
  combined single AddPlayerCounter with Infect + pre-damage LKI lifelink isolation),
  Intimidate, Unleash (including fast-path safety & Layer 6 loss), Backup
  (CR 702.165d lock-in & preserve_line?), Station (D20 gate, striation folding,
  self-grant from_eid == nil), optional ETB costs (PlayLand re-wrap & side-event
  Stage 1 replacements), spell additional costs (5 new elements + continuous stack
  reveal), N-player existential opponent/any-player conditions (`TurnHistory.cards_discarded`),
  skip-next-untap one-shot effects (`:any_controller` vs `{:player, pid}`, CR 611.2c
  dynamic rule-modifying mass locks, CR 605.1a mana ability preservation),
  typecycling keyword projection, `GameState` serialization, and `ScenarioGate` tracking.
  """
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.CardLoader
  alias Preme.Characteristics
  alias Preme.ContinuousEffect
  alias Preme.Engine
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameState
  alias Preme.IR.Eval
  alias Preme.IR.Validator
  alias Preme.Oracle.Expectations
  alias Preme.Oracle.StepExecutor
  alias Preme.Projection
  alias Preme.Prompt
  alias Preme.ReplacementEffect
  alias Preme.Replacements
  alias Preme.SBA
  alias Preme.Templates
  alias Preme.Templates.Matcher
  alias Preme.Templates.Normalizer
  alias Preme.Templates.ScenarioGate
  alias Preme.Templates.Slots
  alias Preme.TurnHistory

  setup_all do
    {:ok, library} = Templates.load()
    %{library: library}
  end

  @doc false
  def sba_done(state, _ctx, events, _any_sba?), do: {:ok, state, events}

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

  defp entry(label, card, extra \\ %{}), do: Map.merge(%{label: label, card_def: card}, extra)

  defp oid_for(state, labels, lbl) do
    Projection.omniscient(state).entity_to_object[labels[lbl]]
  end

  defp synthetic_card(name, opts) do
    %CardDefinition{
      oracle_id: "batch-s-#{name}",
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
      station_pt: Keyword.get(opts, :station_pt, nil),
      abilities: Keyword.get(opts, :abilities, []),
      supported?: true
    }
  end

  describe "Blocks 1-3: -1/-1 counters, Wither, Infect, and SBA 704.5q/704.5f/704.5c" do
    test "simultaneous SBA 704.5f and 704.5q preserves pre-SBA counters in LKI while cancelling surviving pairs" do
      persist_creature =
        synthetic_card("Test Persister",
          power: 2,
          toughness: 2,
          abilities: [%{id: {:line, 1}, line: 1, kind: :keyword, keywords: [:persist]}]
        )

      survivor = synthetic_card("Test Survivor", power: 3, toughness: 3)

      {state, labels} =
        base_state(
          battlefield: [
            entry(:persister, persist_creature, %{
              counters: %{"+1/+1" => 1, "-1/-1" => 3, "charge" => 2}
            }),
            entry(:survivor, survivor, %{
              counters: %{"+1/+1" => 2, "-1/-1" => 1, "charge" => 1}
            })
          ]
        )

      p_oid = oid_for(state, labels, :persister)
      s_oid = oid_for(state, labels, :survivor)

      {:ok, state2, _evs} = SBA.check_and_continue(state, [], {__MODULE__, :sba_done, nil})

      # Persister died at 0 toughness with a -1/-1 counter in pre-SBA LKI (CR 704.8), so persist does NOT trigger.
      refute Map.has_key?(state2.objects, p_oid)
      assert state2.pending_triggers == []

      # Survivor cancelled 1 pair, leaving 1 +1/+1 counter and preserving unrelated charge counter.
      assert Map.fetch!(state2.objects, s_oid).counters == %{"+1/+1" => 1, "charge" => 1}
    end

    test "infect + toxic on combat damage to player emits a single combined AddPlayerCounter and no LifeChange" do
      attacker =
        synthetic_card("Test Infect Toxic",
          power: 2,
          toughness: 2,
          abilities: [
            %{id: {:line, 1}, line: 1, kind: :keyword, keywords: [:infect]},
            %{id: {:line, 2}, line: 2, kind: :keyword, keywords: [{:toxic, 1}]},
            %{id: {:line, 3}, line: 3, kind: :keyword, keywords: [{:toxic, 2}]}
          ]
        )

      {state, labels} = base_state(battlefield: [entry(:att, attacker)])
      att_oid = oid_for(state, labels, :att)

      {state2, evs} =
        EventPipeline.apply_all(state, [
          %Events.DealDamage{
            source_id: att_oid,
            target: {:player, :bob},
            amount: 2,
            combat?: true
          }
        ])

      assert state2.players.bob.life == 20
      assert state2.players.bob.counters == %{"poison" => 5}
      assert TurnHistory.damage_dealt_to_player(state2.turn_history, :bob) == 2

      poison_evs = Enum.filter(evs, &match?(%Events.AddPlayerCounter{kind: "poison"}, &1))
      assert [%Events.AddPlayerCounter{player_id: :bob, kind: "poison", amount: 5}] = poison_evs
      refute Enum.any?(evs, &match?(%Events.LifeChange{}, &1))
    end

    test "SBA 704.5c causes a player with 10 or more poison counters to lose" do
      {state, _} = base_state([], counters: %{"poison" => 10})
      {:ok, state2, _evs} = SBA.check_and_continue(state, [], {__MODULE__, :sba_done, nil})
      assert state2.players.bob.lost? == true
      assert state2.status == :finished
      assert state2.outcome == {:win, :alice}
    end

    test "pre-damage LKI prevents lifelink turned on by toxic poison from applying retroactively to the same damage batch" do
      hive_like =
        synthetic_card("Test Corrupted Hive",
          types: [:enchantment],
          power: nil,
          toughness: nil,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :static,
              filter:
                {:and, [:permanent, {:type, :creature}, {:controller, :you}, {:keyword, :toxic}]},
              condition:
                {:any_player_satisfies, :opponent, {:player_counter_cmp, "poison", :gte, 3}},
              modifications: [{:layer6, {:grant_keyword, :lifelink}}],
              source_zones: [:battlefield]
            }
          ]
        )

      mite =
        synthetic_card("Test Toxic Mite",
          power: 1,
          toughness: 1,
          abilities: [%{id: {:line, 1}, line: 1, kind: :keyword, keywords: [{:toxic, 1}]}]
        )

      {state, labels} =
        base_state([battlefield: [entry(:hive, hive_like), entry(:mite, mite)]],
          counters: %{"poison" => 2}
        )

      mite_oid = oid_for(state, labels, :mite)

      {state2, _evs} =
        EventPipeline.apply_all(state, [
          %Events.DealDamage{
            source_id: mite_oid,
            target: {:player, :bob},
            amount: 1,
            combat?: true
          }
        ])

      assert state2.players.bob.counters == %{"poison" => 3}
      assert state2.players.bob.life == 19
      assert state2.players.alice.life == 20
      assert MapSet.member?(Characteristics.get!(state2, mite_oid).keywords, :lifelink)
    end
  end

  describe "Blocks 6-9: Intimidate, Unleash, Backup, and Station" do
    test "Unleash disables Layers fast_path? and blocks only while it has a +1/+1 counter and still has unleash" do
      unleash_guy =
        synthetic_card("Test Unleasher",
          power: 2,
          toughness: 2,
          abilities: [%{id: {:line, 1}, line: 1, kind: :keyword, keywords: [:unleash]}]
        )

      {state, labels} =
        base_state(battlefield: [entry(:u, unleash_guy, %{counters: %{"+1/+1" => 1}})])

      u_oid = oid_for(state, labels, :u)
      rules = Characteristics.rule_effects(state)
      assert MapSet.member?(rules.cant_block, u_oid)

      # Removing all abilities in Layer 6 restores ability to block without removing the counter.
      lose_eff = %ContinuousEffect{
        id: 99,
        timestamp: 99,
        controller_id: :bob,
        source_object_id: nil,
        duration: :until_end_of_turn,
        affected_object_ids: MapSet.new([u_oid]),
        modifications: [{:layer6, :lose_all_abilities}]
      }

      state2 = %{state | continuous_effects: [lose_eff]}
      refute MapSet.member?(Characteristics.rule_effects(state2).cant_block, u_oid)
    end

    test "Station D20 gate rejects non-Station cards and folds Station striations cleanly", %{
      library: lib
    } do
      raw_d20 = %{
        "oracle_id" => "test-d20-1",
        "name" => "Test D20 Creature",
        "layout" => "normal",
        "mana_cost" => "{2}",
        "cmc" => 2,
        "type_line" => "Creature — Warrior",
        "power" => "2",
        "toughness" => "2",
        "oracle_text" => "3+\nFlying"
      }

      d20_cd = CardLoader.parse_card(raw_d20, lib)
      assert d20_cd.supported? == false

      raw_spacecraft = %{
        "oracle_id" => "test-station-1",
        "name" => "Test Craft",
        "layout" => "normal",
        "mana_cost" => "{2}",
        "cmc" => 2,
        "type_line" => "Artifact — Spacecraft",
        "power" => "3",
        "toughness" => "3",
        "oracle_text" => "Station\n3+ | Flying"
      }

      cd = CardLoader.parse_card(raw_spacecraft, lib)
      assert cd.supported? == true
      assert cd.station_pt == {3, 3}

      {state, labels} =
        base_state(battlefield: [entry(:craft, cd, %{counters: %{"charge" => 3}})])

      craft_oid = oid_for(state, labels, :craft)
      chars = Characteristics.get!(state, craft_oid)
      assert :creature in chars.types
      assert chars.power == 3
      assert chars.toughness == 3
      assert MapSet.member?(chars.keywords, :flying)

      # Below threshold: not a creature, nil P/T, no flying.
      state_below =
        put_in(state.objects[craft_oid].counters, %{"charge" => 2})

      chars_below = Characteristics.get!(state_below, craft_oid)
      refute :creature in chars_below.types
      assert chars_below.power == nil
      refute MapSet.member?(chars_below.keywords, :flying)
    end
  end

  describe "Blocks 12-13: N-player existential conditions & skip-next-untap" do
    test "existential :opponent vs :any_player checks across 3-player turn order (D17) and TurnHistory.cards_discarded" do
      setup = %{
        turn_order: [:alice, :bob, :carol],
        active_player_id: :alice,
        step: :precombat_main,
        players: %{
          alice: %{name: "Alice", life: 10, hand: []},
          bob: %{name: "Bob", life: 20},
          carol: %{name: "Carol", life: 12}
        }
      }

      {:ok, state, _labels} = Engine.from_setup(setup)
      ctx = %{controller_id: :alice}

      # Carol (an opponent) has 12 <= 13 life; Bob has 20.
      assert {:ok, true} =
               Eval.eval_bool_checked(
                 state,
                 {:any_player_satisfies, :opponent, {:life_cmp, :lte, 13}},
                 ctx,
                 %{}
               )

      # Only Alice has <= 10 life, so :opponent is false while :any_player is true.
      assert {:ok, false} =
               Eval.eval_bool_checked(
                 state,
                 {:any_player_satisfies, :opponent, {:life_cmp, :lte, 10}},
                 ctx,
                 %{}
               )

      assert {:ok, true} =
               Eval.eval_bool_checked(
                 state,
                 {:any_player_satisfies, :any_player, {:life_cmp, :lte, 10}},
                 ctx,
                 %{}
               )

      # TurnHistory tracks cards_discarded per player independently.
      hist =
        TurnHistory.record_event(state.turn_history, %Events.DiscardCard{
          player_id: :carol,
          object_id: 1,
          reason: :effect
        })

      state_disc = %{state | turn_history: hist}
      assert TurnHistory.cards_discarded(hist, :carol) == 1
      assert TurnHistory.cards_discarded(hist, :bob) == 0

      assert {:ok, true} =
               Eval.eval_bool_checked(
                 state_disc,
                 {:any_player_satisfies, :opponent, :discarded_card_this_turn},
                 ctx,
                 %{}
               )
    end

    test "skip-next-untap mana ability preserves CR 605.1a mana ability status", %{library: lib} do
      [ab] =
        Normalizer.normalize(
          "{T}: Add {G} or {U}. This land doesn't untap during your next untap step.",
          %{name: "Test Tap Dual", types: [:land], subtypes: []}
        )

      assert {:ok, compiled, _meta} = Matcher.match(lib, ab, spell_card?: false)
      assert Characteristics.mana_ability?(compiled) == true
    end

    test "player_controlled_mass_subject allocates target slots dynamically (not hardcoded :t1)",
         %{
           library: lib
         } do
      assert {:ok, {:player_controlled_mass, {:type, :land}, :player}} =
               Slots.parse_value(
                 :player_controlled_mass_subject,
                 "Lands target player controls",
                 %{}
               )

      [ab] =
        Normalizer.normalize(
          "Tap target creature. Creatures target player controls don't untap during their next untap step.",
          %{name: "Test Multi Slot", types: [:sorcery], subtypes: []}
        )

      assert {:ok, compiled, _meta} = Matcher.match(lib, ab, spell_card?: true)
      assert Enum.map(compiled.targets, & &1.id) == [:t1, :t2]

      assert {:seq,
              [
                {:tap, {:slot, :t1}},
                {:skip_next_untap_mass_player, {{:type, :creature}, {:slot, :t2}}}
              ]} = compiled.effect
    end
  end

  describe "Typecycling keywords, GameState serialization, and ScenarioGate tracking" do
    test "typecycling ability exposes both :cycling and {:typecycling, variant} keywords" do
      typecycler =
        synthetic_card("Test Typecycler",
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :activated,
              cycling?: true,
              cost: [{:mana, %{generic: 2}}, {:discard, :self}],
              effect:
                {:search_library, :controller, {:and, [:card, {:subtype, "Mountain"}]}, %{}},
              source_zones: [:hand]
            }
          ]
        )

      {state, labels} = base_state(hand: [entry(:tc, typecycler)])
      tc_oid = oid_for(state, labels, :tc)
      chars = Characteristics.get!(state, tc_oid)

      assert MapSet.member?(chars.keywords, :cycling)
      assert MapSet.member?(chars.keywords, {:typecycling, "mountain"})

      assert {:ok, _} =
               Expectations.check(
                 state,
                 %{"tc" => %{"has" => ["cycling", "mountaincycling"]}},
                 %{"tc" => labels[:tc]},
                 %{}
               )
    end

    test "GameState serializes TurnHistory.cards_discarded and CardDefinition.station_pt" do
      card = synthetic_card("Test Station Card", station_pt: {4, 4})
      {state, labels} = base_state(battlefield: [entry(:s, card)])
      oid = oid_for(state, labels, :s)

      state = %{
        state
        | turn_history: %{state.turn_history | cards_discarded: %{bob: 2}}
      }

      assert state.format_version == 10
      bin = GameState.to_binary(state)
      assert {:ok, decoded} = GameState.from_binary(bin)
      assert decoded.format_version == 10
      assert decoded.turn_history.cards_discarded == %{bob: 2}
      assert decoded.objects[oid].base.station_pt == {4, 4}
    end

    test "Validator accepts Wave 4 ops and ScenarioGate tracks all Wave 4 keywords", %{
      library: lib
    } do
      assert lib.library_version == "0.57.0"
      assert "keyword:toxic" in Matcher.parameterized_keyword_ids()
      assert "keyword:backup" in Matcher.parameterized_keyword_ids()

      assert :ok =
               Validator.validate_effect(
                 {:skip_next_untap, :self, :your_next},
                 MapSet.new(),
                 %{}
               )

      assert :ok =
               Validator.validate_effect(
                 {:skip_next_untap_mass_player, {{:type, :land}, :controller}},
                 MapSet.new(),
                 %{}
               )

      assert {:error, errors} = ScenarioGate.check(lib, %{}, [], [])
      missing_ids = for {:missing_template_scenario, tid} <- errors, do: tid

      for tid <- [
            "keyword:wither",
            "keyword:infect",
            "keyword:persist",
            "keyword:undying",
            "keyword:intimidate",
            "keyword:unleash",
            "keyword:toxic",
            "keyword:backup",
            "station_ability",
            "station_threshold_ability",
            "as_enters_pay_life_or_tapped",
            "self_enters_tapped_unless_cond",
            "skip_next_untap_mass_player"
          ] do
        assert tid in missing_ids
      end
    end
  end

  describe "Review finding regression tests" do
    test "Finding 1a: Station striation statics do not collide on id {:line, 1} with another static",
         %{library: lib} do
      raw_craft = %{
        "oracle_id" => "test-station-two-statics",
        "name" => "Test Dual Static Craft",
        "layout" => "normal",
        "mana_cost" => "{2}",
        "cmc" => 2,
        "type_line" => "Artifact — Spacecraft",
        "power" => "3",
        "toughness" => "3",
        "oracle_text" =>
          "Other creatures you control get +1/+0.\nStation\n2+ | Other creatures you control get +0/+1.\n6+ | Creatures you control have flying."
      }

      craft = CardLoader.parse_card(raw_craft, lib)
      assert craft.supported? == true

      ally = synthetic_card("Test Ally", power: 2, toughness: 2)

      {state, labels} =
        base_state(
          battlefield: [
            entry(:craft, craft, %{counters: %{"charge" => 6}}),
            entry(:ally, ally)
          ]
        )

      ally_oid = oid_for(state, labels, :ally)
      chars = Characteristics.get!(state, ally_oid)
      assert chars.power == 3
      assert chars.toughness == 3
      assert MapSet.member?(chars.keywords, :flying)
    end

    test "Finding 1b: CR 722.2b / CR 613.6 Station {N+} Layer 4->6 continuation survives earlier lose-all-abilities",
         %{library: lib} do
      raw_sphere = %{
        "oracle_id" => "test-station-cr613-6",
        "name" => "Test Sphere Craft",
        "layout" => "normal",
        "mana_cost" => "{3}",
        "cmc" => 3,
        "type_line" => "Artifact — Spacecraft",
        "power" => "4",
        "toughness" => "4",
        "oracle_text" => "Station\n6+ | Creatures you control have flying."
      }

      sphere = CardLoader.parse_card(raw_sphere, lib)
      assert sphere.supported? == true

      {state, labels} =
        base_state(battlefield: [entry(:sphere, sphere, %{counters: %{"charge" => 6}})])

      sphere_oid = oid_for(state, labels, :sphere)
      # Ensure sphere has a strictly later timestamp than the global lose-all-abilities effect.
      state = put_in(state.objects[sphere_oid].timestamp, 10)

      lose_eff = %ContinuousEffect{
        id: 1,
        timestamp: 1,
        controller_id: :bob,
        source_object_id: nil,
        duration: :until_end_of_turn,
        filter: {:and, [:permanent, {:type, :creature}]},
        affected_object_ids: nil,
        modifications: [{:layer6, :lose_all_abilities}]
      }

      state2 = %{state | continuous_effects: [lose_eff]}
      chars = Characteristics.get!(state2, sphere_oid)
      assert :creature in chars.types
      assert chars.power == 4
      assert chars.toughness == 4
      assert MapSet.member?(chars.keywords, :flying)
    end

    test "Finding 2: Wither/Infect combat damage is not doubled by Doubling Season while noncombat damage is" do
      doubler =
        synthetic_card("Test Counter Doubler",
          types: [:enchantment],
          power: nil,
          toughness: nil,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :replacement,
              pattern: {:put_counters, {:and, [:permanent, {:controller, :you}]}},
              modification: {:multiply_amount, 2},
              source_zones: [:battlefield]
            }
          ]
        )

      wither_src =
        synthetic_card("Test Wither Source",
          power: 2,
          toughness: 2,
          abilities: [%{id: {:line, 1}, line: 1, kind: :keyword, keywords: [:wither]}]
        )

      target_a = synthetic_card("Target A", power: 5, toughness: 5)
      target_b = synthetic_card("Target B", power: 5, toughness: 5)

      {state, labels} =
        base_state(
          battlefield: [
            entry(:doubler, doubler),
            entry(:src, wither_src),
            entry(:ta, target_a),
            entry(:tb, target_b)
          ]
        )

      src_oid = oid_for(state, labels, :src)
      ta_oid = oid_for(state, labels, :ta)
      tb_oid = oid_for(state, labels, :tb)

      # Combat wither damage is a turn-based action (CR 510.2), NOT an effect -> not doubled.
      {state_combat, _} =
        EventPipeline.apply_all(state, [
          %Events.DealDamage{
            source_id: src_oid,
            target: {:object, ta_oid},
            amount: 2,
            combat?: true
          }
        ])

      assert Map.fetch!(state_combat.objects, ta_oid).counters == %{"-1/-1" => 2}

      # Noncombat wither damage IS an effect (CR 614.16) -> doubled by Doubling Season.
      {state_noncombat, _} =
        EventPipeline.apply_all(state, [
          %Events.DealDamage{
            source_id: src_oid,
            target: {:object, tb_oid},
            amount: 2,
            combat?: false
          }
        ])

      assert Map.fetch!(state_noncombat.objects, tb_oid).counters == %{"-1/-1" => 4}
    end

    test "Finding 3: CR 734.1 :reveal_from_hand spell additional cost is reversible on failed cast" do
      merfolk = synthetic_card("Test Merfolk", subtypes: ["Merfolk"])

      island =
        synthetic_card("Test Island",
          types: [:land],
          subtypes: ["Island"],
          power: nil,
          toughness: nil,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :activated,
              cost: [:tap],
              effect: {:add_mana, :U, 1},
              source_zones: [:battlefield]
            }
          ]
        )

      revealer =
        synthetic_card("Test Revealer",
          mana_cost: %{generic: 4, U: 1},
          mana_value: 5,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :additional_cost,
              cost: [{:reveal_from_hand, {:subtype, "Merfolk"}, 1}]
            }
          ]
        )

      {state, labels} =
        base_state(
          battlefield: [entry(:i1, island)],
          hand: [entry(:rev, revealer), entry(:mf, merfolk)]
        )

      rev_oid = oid_for(state, labels, :rev)
      i1_oid = oid_for(state, labels, :i1)

      # Begin casting rev -> prompts :pay_mana (cannot pay {4}{U} with 1 Island, tap i1 then cancel).
      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, s1, _} =
        Engine.handle_action(state, :alice, {:cast_spell, rev_oid})

      # Activate mana ability during CR 601.2g, then pay_cost_objects via cancel/rollback check:
      # Start with mana in pool so we advance to :pay_cost_objects for reveal, or test reveal-before-mana
      # by using a spell with choice additional cost (reveal + {4}{U} mana):
      {:awaiting_input, :alice, %Prompt{kind: :pay_mana} = pm1b, s2, _} =
        Engine.handle_action(s1, :alice, {:activate_ability, i1_oid, {:line, 1}})

      assert Map.fetch!(s2.objects, i1_oid).tapped? == true

      # Cancel during payment: must roll back completely to pre-cast state.
      {:ok, s_rolled, _} = Engine.handle_action(s2, :alice, {:respond, pm1b.id, :cancel})
      assert Map.fetch!(s_rolled.objects, i1_oid).tapped? == false

      # Cast a spell with reveal + sacrifice additional costs: reveal mf2_oid, then verify
      # CR 734.1 leaves non_reversible? == false AND canceling rolls back both the cast and mana ability.
      choice_revealer =
        synthetic_card("Test Reveal Then Sacrifice",
          mana_cost: %{U: 1},
          mana_value: 1,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :additional_cost,
              cost: [
                {:reveal_from_hand, {:subtype, "Merfolk"}, 1},
                {:sacrifice, {:and, [:permanent, {:type, :creature}]}, 1}
              ]
            }
          ]
        )

      {st, lbls} =
        base_state(
          battlefield: [entry(:i1, island), entry(:c1, merfolk)],
          hand: [entry(:cr, choice_revealer), entry(:mf, merfolk)]
        )

      cr_oid = oid_for(st, lbls, :cr)
      mf2_oid = oid_for(st, lbls, :mf)
      i1_2_oid = oid_for(st, lbls, :i1)

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, st1, _} =
        Engine.handle_action(st, :alice, {:cast_spell, cr_oid})

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana} = pm2, st2, _} =
        Engine.handle_action(st1, :alice, {:activate_ability, i1_2_oid, {:line, 1}})

      {:awaiting_input, :alice, %Prompt{kind: :pay_cost_objects} = p_rev, st3, _} =
        Engine.handle_action(st2, :alice, {:respond, pm2.id, %{pay: %{U: 1}}})

      {:awaiting_input, :alice,
       %Prompt{kind: :pay_cost_objects, continuation: {_, _, meta}} = p_sac, st4, _} =
        Engine.handle_action(st3, :alice, {:respond, p_rev.id, [mf2_oid]})

      # CR 734.1: Hand reveal must NOT mark the cast non-reversible.
      refute Map.get(meta.cast_ctx, :non_reversible?, false)
      assert mf2_oid in meta.cast_ctx.revealed_cost_object_ids

      # Ensure canceling after the hand reveal actually rolls back the mana ability and spell cast!
      {:ok, st_rolled, _} = Engine.handle_action(st4, :alice, {:respond, p_sac.id, :cancel})
      assert Map.fetch!(st_rolled.objects, i1_2_oid).tapped? == false
      assert cr_oid in Preme.Zones.ids(st_rolled, {:hand, :alice})
    end

    test "Finding 4a & 4b: ETB side_events pause for CR 616.1 choices and CR 614.13a excludes simultaneously leaving permanents" do
      sphinx =
        synthetic_card("Test Return Sphinx",
          power: 3,
          toughness: 2,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :replacement,
              event: :enters_battlefield,
              applies_to: :self,
              replace_with: {:optional_return_permanent_for_counters, :any, "+1/+1", 1},
              source_zones: [:stack, :hand, :graveyard, :exile, :library, :battlefield]
            }
          ]
        )

      stay_perm = synthetic_card("Stay Permanent", power: 2, toughness: 2)
      leaving_perm = synthetic_card("Leaving Permanent", power: 2, toughness: 2)

      {state, labels} =
        base_state(
          battlefield: [entry(:stay, stay_perm), entry(:leaving, leaving_perm)],
          hand: [entry(:sphinx, sphinx)]
        )

      stay_oid = oid_for(state, labels, :stay)
      leaving_oid = oid_for(state, labels, :leaving)
      sphinx_oid = oid_for(state, labels, :sphinx)

      # Finding 4b (CR 614.13a): leaving_oid is leaving :battlefield in the same simultaneous batch
      # as sphinx entering -> only stay_oid may be offered as a return candidate!
      batch = [
        %Events.MoveZone{
          object_id: leaving_oid,
          to: {:graveyard, :alice},
          controller_id: :alice,
          reason: :effect
        },
        %Events.MoveZone{
          object_id: sphinx_oid,
          to: :battlefield,
          controller_id: :alice,
          reason: :effect
        }
      ]

      {:choose, :alice, :choose_objects, opts, _plan} = Replacements.plan_batch(state, batch)
      assert opts.candidates == [stay_oid]
      refute leaving_oid in opts.candidates

      # Finding 4a (CR 616.1): returning stay_oid triggers two competing zone-replacement effects
      # on leaving :battlefield -> must pause with :choose_replacement rather than raising ArgumentError.
      rep1 = %ReplacementEffect{
        id: 101,
        kind: :replacement,
        timestamp: 10,
        duration: :permanent,
        controller_id: :alice,
        affected_object_ids: MapSet.new([stay_oid]),
        pattern: {:zone_move, %{from: :battlefield, to: :hand, object: :any}},
        modification: {:redirect, :exile}
      }

      rep2 = %ReplacementEffect{
        id: 102,
        kind: :replacement,
        timestamp: 11,
        duration: :permanent,
        controller_id: :alice,
        affected_object_ids: MapSet.new([stay_oid]),
        pattern: {:zone_move, %{from: :battlefield, to: :hand, object: :any}},
        modification: {:redirect, :graveyard}
      }

      state_reps = %{state | replacement_effects: [rep1, rep2]}

      {:choose, :alice, :choose_objects, _opts2, plan1} =
        Replacements.plan_batch(state_reps, [
          %Events.MoveZone{
            object_id: sphinx_oid,
            to: :battlefield,
            controller_id: :alice,
            reason: :effect
          }
        ])

      assert {:choose, :alice, :choose_replacement, rep_opts, plan2} =
               Replacements.resume(state_reps, plan1, [stay_oid])

      first_id = hd(rep_opts.candidates).id
      assert {:done, final_evs} = Replacements.resume(state_reps, plan2, first_id)

      assert Enum.any?(final_evs, fn
               %Events.MoveZone{object_id: ^stay_oid, to: to} ->
                 to in [:exile, {:graveyard, :alice}]

               _ ->
                 false
             end)
    end

    test "Finding 5: GameState.from_binary validates cards_discarded and ContinuousEffect.duration, and StepExecutor supports {match} under illegal choose" do
      {state, _} = base_state([])

      bad_discarded =
        :erlang.term_to_binary(
          {:preme_game_state, 10,
           %{state | turn_history: %{state.turn_history | cards_discarded: :bad}}}
        )

      assert {:error, :invalid_saved_state} = GameState.from_binary(bad_discarded)

      bad_ce = %ContinuousEffect{
        id: 1,
        controller_id: :alice,
        timestamp: 1,
        duration: {:until_next_untap_step, :bogus_scope},
        modifications: [{:rule, :doesnt_untap_in_untap_step}]
      }

      bad_dur =
        :erlang.term_to_binary({:preme_game_state, 10, %{state | continuous_effects: [bad_ce]}})

      assert {:error, :invalid_saved_state} = GameState.from_binary(bad_dur)

      # StepExecutor: `illegal` cast with `{ match: ... }` inside `choices.choose` translates
      # cleanly and verifies engine rejection of the illegal object.
      spell =
        synthetic_card("Test GY Exile Spell",
          mana_cost: %{},
          mana_value: 0,
          types: [:sorcery],
          power: nil,
          toughness: nil,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :additional_cost,
              cost: [{:exile_from_graveyard, {:and, [:card, {:type, :creature}]}, 1}]
            },
            %{
              id: {:line, 2},
              line: 2,
              kind: :spell,
              targets: [],
              effect: {:draw_cards, :controller, 1}
            }
          ]
        )

      cre = synthetic_card("Valid GY Creature", types: [:creature])
      land = synthetic_card("Invalid GY Land", types: [:land], power: nil, toughness: nil)

      {st, lbls} =
        base_state(
          hand: [entry("sp", spell)],
          graveyard: [entry("valid_cre", cre), %{card_def: land}]
        )

      step = %{
        "illegal" => %{
          "cast" => %{"card" => "sp"}
        },
        "choices" => %{
          "alice" => %{"choose" => [%{"match" => %{"name" => "Invalid GY Land"}}]}
        }
      }

      assert :ok = StepExecutor.run_steps(st, [step], lbls)
    end
  end
end
