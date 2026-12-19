defmodule Preme.BatchPMechanicsTest do
  @moduledoc """
  Fresh unit tests covering Batch P (Mechanics Wave 1): devoid, landwalk,
  activated discard costs, predefined tokens + investigate, cycling, echo,
  unearth, regenerate, dynamic/static protection, slot back-references,
  ScenarioGate keyword coverage, and GameState v4 serialization.
  """
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.CardStore
  alias Preme.Characteristics
  alias Preme.ContinuousEffect
  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameState
  alias Preme.IR.Eval
  alias Preme.IR.Validator
  alias Preme.ManaPool
  alias Preme.Oracle.Expectations
  alias Preme.Oracle.PlainDataCheck
  alias Preme.Projection
  alias Preme.Projection.Descriptions
  alias Preme.Projection.Details
  alias Preme.Prompt
  alias Preme.ReplacementEffect
  alias Preme.Replacements
  alias Preme.RuleEffects
  alias Preme.SBA
  alias Preme.Targeting
  alias Preme.Templates
  alias Preme.Templates.Matcher
  alias Preme.Templates.Normalizer.NormalizedAbility
  alias Preme.Templates.ScenarioGate
  alias Preme.Templates.Slots
  alias Preme.TestCardStore
  alias Preme.TurnHistory

  setup_all do
    {:ok, library} = Templates.load()
    store = TestCardStore.default!()
    %{library: library, store: store}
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

  defp oid_for(state, labels, lbl) do
    Projection.omniscient(state).entity_to_object[labels[lbl]]
  end

  defp plain_creature(name, opts \\ []) do
    %CardDefinition{
      oracle_id: "bp-" <> name,
      name: name,
      layout: "normal",
      types: Keyword.get(opts, :types, [:creature]),
      subtypes: Keyword.get(opts, :subtypes, ["Bear"]),
      supertypes: Keyword.get(opts, :supertypes, []),
      colors: Keyword.get(opts, :colors, [:green]),
      mana_cost: Keyword.get(opts, :mana_cost, %{generic: 1, G: 1}),
      mana_value: Keyword.get(opts, :mana_value, 2),
      power: Keyword.get(opts, :power, 2),
      toughness: Keyword.get(opts, :toughness, 2),
      abilities: Keyword.get(opts, :abilities, []),
      supported?: true
    }
  end

  describe "kw:devoid (CR 702.114a)" do
    test "devoid CDA makes object colorless in all zones, survives Layer 6 ability loss, and yields to Layer 5 color change" do
      devoid_ab = %{id: {:line, 1}, line: 1, kind: :keyword, keywords: [:devoid]}

      eldrazi =
        plain_creature("Devoid Test",
          colors: [:red],
          mana_cost: %{generic: 1, R: 1},
          abilities: [devoid_ab]
        )

      {state, labels} =
        base_state(
          battlefield: [%{card_def: eldrazi, label: "bf"}],
          hand: [%{card_def: eldrazi, label: "hand"}],
          graveyard: [%{card_def: eldrazi, label: "gy"}]
        )

      bf_oid = oid_for(state, labels, "bf")
      hand_oid = oid_for(state, labels, "hand")
      gy_oid = oid_for(state, labels, "gy")

      assert Characteristics.get!(state, bf_oid).colors == []
      assert Characteristics.get!(state, hand_oid).colors == []
      assert Characteristics.get!(state, gy_oid).colors == []

      # Layer 6 lose_all_abilities removes :devoid, but Layer 5 devoid CDA already ran (CR 613.1e–f)
      lose_all = %ContinuousEffect{
        id: 100,
        controller_id: :bob,
        timestamp: 50,
        duration: :until_end_of_turn,
        affected_object_ids: MapSet.new([bf_oid]),
        modifications: [{:layer6, :lose_all_abilities}]
      }

      st_lost = %{state | continuous_effects: [lose_all]}
      chars_lost = Characteristics.get!(st_lost, bf_oid)
      assert chars_lost.colors == []
      refute MapSet.member?(chars_lost.keywords, :devoid)

      # Layer 5 color-setting effect applies after CDA regardless of earlier timestamp (CR 613.3)
      make_black = %ContinuousEffect{
        id: 101,
        controller_id: :bob,
        timestamp: 1,
        duration: :permanent,
        affected_object_ids: MapSet.new([bf_oid]),
        modifications: [{:layer5, {:set_colors, [:black]}}]
      }

      st_black = %{state | continuous_effects: [make_black]}
      chars_black = Characteristics.get!(st_black, bf_oid)
      assert chars_black.colors == [:black]
      assert MapSet.member?(chars_black.keywords, :devoid)
    end
  end

  describe "kw:landwalk and {=slot} back-references (CR 702.14)" do
    test "back-reference rejects mismatched landwalk keywords and accepts identical ones", %{
      library: lib
    } do
      ab_ok = %NormalizedAbility{
        line: 1,
        raw: Preme.TestText.line!(:swampwalk),
        text: Preme.TestText.line!(:swampwalk),
        bullets: nil
      }

      ab_bad = %NormalizedAbility{
        line: 1,
        raw: "Creatures with swampwalk can be blocked as though they didn't have islandwalk.",
        text: "Creatures with swampwalk can be blocked as though they didn't have islandwalk.",
        bullets: nil
      }

      assert {:ok, %{modifications: [{:rule, {:ignore_landwalk, :swampwalk}}]}, _} =
               Matcher.match(lib, ab_ok)

      assert :nomatch = Matcher.match(lib, ab_bad)
    end

    test "matches_landwalk? handles basic, artifact, nonbasic, legendary, and snow landwalks" do
      snow_forest = %Characteristics{
        types: [:land],
        supertypes: [:basic, :snow],
        subtypes: ["Forest"]
      }

      legendary_artifact_land = %Characteristics{
        types: [:artifact, :land],
        supertypes: [:legendary],
        subtypes: []
      }

      assert Characteristics.matches_landwalk?(snow_forest, :forestwalk)
      assert Characteristics.matches_landwalk?(snow_forest, :snow_forestwalk)
      refute Characteristics.matches_landwalk?(snow_forest, :snow_swampwalk)
      refute Characteristics.matches_landwalk?(snow_forest, :nonbasic_landwalk)

      assert Characteristics.matches_landwalk?(legendary_artifact_land, :artifact_landwalk)
      assert Characteristics.matches_landwalk?(legendary_artifact_land, :nonbasic_landwalk)
      assert Characteristics.matches_landwalk?(legendary_artifact_land, :legendary_landwalk)
      refute Characteristics.matches_landwalk?(legendary_artifact_land, :plainswalk)
    end
  end

  describe "cost_activated_discard (CR 701.9)" do
    test ":discard_hand cost is legal when hand is empty and discards all cards when non-empty" do
      hand_discarder = %CardDefinition{
        oracle_id: "bp-discard-hand",
        name: "Hand Discarder",
        layout: "normal",
        types: [:artifact],
        mana_cost: %{generic: 1},
        mana_value: 1,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            cost: [:discard_hand],
            targets: [],
            effect: {:change_life, :gain, :controller, 2},
            source_zones: [:battlefield]
          }
        ],
        supported?: true
      }

      dummy = plain_creature("Filler")

      # Empty hand: legal to activate
      {st_empty, lbl_empty} =
        base_state(battlefield: [%{card_def: hand_discarder, label: "art"}], hand: [])

      art_oid = oid_for(st_empty, lbl_empty, "art")

      assert {:ok, st_after, _evs} =
               Engine.handle_action(st_empty, :alice, {:activate_ability, art_oid, {:line, 1}})

      assert length(st_after.zones[:stack]) == 1

      # Non-empty hand: discards every card in hand
      {st_full, lbl_full} =
        base_state(
          battlefield: [%{card_def: hand_discarder, label: "art"}],
          hand: [%{card_def: dummy, label: "c1"}, %{card_def: dummy, label: "c2"}]
        )

      art_oid2 = oid_for(st_full, lbl_full, "art")

      # CR 404.3: both discarded cards enter the graveyard at the same time.
      {:awaiting_input, :alice, %Prompt{kind: :order_graveyard_cards} = order_prompt, st_order,
       _evs} = Engine.handle_action(st_full, :alice, {:activate_ability, art_oid2, {:line, 1}})

      assert {:ok, st_after2, _evs2} =
               Engine.handle_action(
                 st_order,
                 :alice,
                 {:respond, order_prompt.id, order_prompt.options.cards}
               )

      assert st_after2.zones[{:hand, :alice}] == []
      assert length(st_after2.zones[{:graveyard, :alice}]) == 2
    end
  end

  describe "predefined_tokens_extra (CR 111.10, CR 701.16)" do
    test "all 12 CR 111.10 predefined tokens are indexed and compiled", %{store: store} do
      all_tokens = [
        :treasure,
        :food,
        :clue,
        :blood,
        :gold,
        :powerstone,
        :junk,
        :shard,
        :lander,
        :mutagen,
        :vibranium,
        :heartwood
      ]

      for tok <- all_tokens do
        assert {:ok, %CardDefinition{supported?: true} = defn} =
                 CardStore.fetch_predefined_token(store, tok),
               "expected predefined token #{inspect(tok)} to resolve and compile"

        assert defn.types != []
      end

      assert {:ok, shard} = CardStore.fetch_predefined_token(store, :shard)
      assert shard.types == [:enchantment]
      assert shard.subtypes == ["Shard"]

      assert {:ok, heartwood} = CardStore.fetch_predefined_token(store, :heartwood)
      assert heartwood.colors == [:red, :green]
      assert heartwood.subtypes == ["Heartwood"]
    end

    test "ManaPool enforces {:forbid_spell, pred} on spells while permitting abilities" do
      pool =
        ManaPool.new()
        |> ManaPool.add_restricted(:C, {:forbid_spell, {:not, {:type, :artifact}}}, 1)

      nonartifact_spell = %{
        kind: :spell,
        chars: %{types: [:instant], subtypes: [], keywords: MapSet.new()}
      }

      artifact_spell = %{
        kind: :spell,
        chars: %{types: [:artifact], subtypes: [], keywords: MapSet.new()}
      }

      refute ManaPool.can_pay?(pool, %{generic: 1}, spend_context: nonartifact_spell)
      assert ManaPool.can_pay?(pool, %{generic: 1}, spend_context: artifact_spell)
      assert ManaPool.can_pay?(pool, %{generic: 1}, spend_context: %{kind: :ability})
    end
  end

  describe "kw:cycling (CR 702.29)" do
    test "cycling cost reductions reduce generic and colored symbols to minimum {0}" do
      rules = %RuleEffects{
        special_rules: %RuleEffects.SpecialRules{
          ability_cost_reductions: %{{:cycling, :alice} => [%{generic: 2}, %{U: 1}]}
        }
      }

      assert RuleEffects.apply_cycling_cost_reductions(rules, :alice, %{generic: 2, U: 1}) == %{}

      assert RuleEffects.apply_cycling_cost_reductions(rules, :alice, %{generic: 1, R: 1}) == %{
               R: 1
             }

      assert RuleEffects.apply_cycling_cost_reductions(rules, :bob, %{generic: 2, U: 1}) == %{
               generic: 2,
               U: 1
             }
    end
  end

  describe "kw:echo (CR 702.30a) and GameState v4 serialization" do
    test "per-player control_acquired_at_upkeep preserves original controller's intervening-if after control steal" do
      echo_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :triggered,
        echo?: true,
        event: {:step_begins, :upkeep},
        filter: :controller,
        condition: :came_under_control_since_last_upkeep,
        effect:
          {:may_pay_cost, :controller, [{:mana, %{G: 1}}],
           %{if_paid: nil, if_not_paid: {:sacrifice, :self}}},
        source_zones: [:battlefield]
      }

      troll = plain_creature("Echo Test", abilities: [echo_ab])

      {state, labels} =
        base_state([battlefield: [%{card_def: troll, label: "troll", sick?: true}]], [], %{
          step: :upkeep
        })

      troll_oid = oid_for(state, labels, "troll")
      assert Map.get(state.objects[troll_oid].control_acquired_at_upkeep, :alice) == 1

      # Simulate Bob stealing troll while Alice's echo trigger is on the stack
      {st_stolen, _} =
        EventPipeline.apply_event(state, %Events.ControlChanged{
          object_id: troll_oid,
          from: :alice,
          to: :bob
        })

      # Both Alice's and Bob's acquisition upkeeps are tracked independently
      acq = st_stolen.objects[troll_oid].control_acquired_at_upkeep
      assert Map.get(acq, :alice) == 1
      assert Map.get(acq, :bob) == 1

      # Advance Alice's upkeeps_begun to 2 (triggering upkeep): condition still holds for :alice
      st_upkeep = put_in(st_stolen.players[:alice].upkeeps_begun, 2)
      ctx = %{controller_id: :alice, source_object_id: troll_oid}
      assert Eval.eval_bool(st_upkeep, :came_under_control_since_last_upkeep, ctx, %{})
    end

    test "GameState v4 serialization round-trips all Batch P persisted fields" do
      {state, labels} =
        base_state(battlefield: [%{card_def: plain_creature("SerTest"), label: "c", sick?: true}])

      oid = oid_for(state, labels, "c")
      state = put_in(state.objects[oid].unearthed?, true)
      {1, th} = TurnHistory.record_cycle(state.turn_history, :alice)
      state = %{state | turn_history: th}

      shield = %ReplacementEffect{
        id: 1,
        controller_id: :alice,
        kind: :replacement,
        duration: :until_end_of_turn,
        affected_object_ids: MapSet.new([oid]),
        pattern: :destroy,
        modification: :regenerate,
        one_shot?: true
      }

      state = %{state | replacement_effects: [shield]}

      bin = GameState.to_binary(state)
      assert {:ok, restored} = GameState.from_binary(bin)
      assert restored.objects[oid].unearthed? == true
      assert restored.objects[oid].control_acquired_at_upkeep == %{alice: 1}
      assert restored.players[:alice].upkeeps_begun == 1
      assert TurnHistory.cards_cycled(restored.turn_history, :alice) == 1
      assert hd(restored.replacement_effects).one_shot? == true
    end
  end

  describe "action_regenerate (CR 701.19a)" do
    test "regenerating an already-tapped permanent emits no TapPermanent event and consumes shield" do
      bear = plain_creature("Regen Bear")

      {state, labels} =
        base_state(battlefield: [%{card_def: bear, label: "bear", tapped?: true}])

      bear_oid = oid_for(state, labels, "bear")

      shield = %ReplacementEffect{
        id: 1,
        controller_id: :alice,
        source_object_id: bear_oid,
        text: "Regenerate",
        timestamp: 2,
        kind: :replacement,
        duration: :until_end_of_turn,
        affected_object_ids: MapSet.new([bear_oid]),
        pattern: :destroy,
        modification: :regenerate,
        one_shot?: true
      }

      state = %{state | replacement_effects: [shield]}
      state = put_in(state.objects[bear_oid].damage_marked, 2)

      {:ok, st_after, evs} =
        EventPipeline.apply_all_and_continue(
          state,
          [%Events.DestroyPermanent{object_id: bear_oid, reason: :effect}],
          {__MODULE__, :noop_done, %{}},
          []
        )

      assert st_after.objects[bear_oid].zone == :battlefield
      assert st_after.objects[bear_oid].damage_marked == 0
      assert st_after.objects[bear_oid].tapped? == true
      assert st_after.replacement_effects == []
      assert Enum.any?(evs, &match?(%Events.RegeneratePermanent{object_id: ^bear_oid}, &1))
      refute Enum.any?(evs, &match?(%Events.TapPermanent{}, &1))
    end

    test "indestructible drops destroy without consuming a regeneration shield" do
      indestr =
        plain_creature("Indestr Bear",
          abilities: [%{id: {:line, 1}, line: 1, kind: :keyword, keywords: [:indestructible]}]
        )

      {state, labels} = base_state(battlefield: [%{card_def: indestr, label: "bear"}])
      bear_oid = oid_for(state, labels, "bear")

      shield = %ReplacementEffect{
        id: 1,
        controller_id: :alice,
        source_object_id: bear_oid,
        text: "Regenerate",
        kind: :replacement,
        duration: :until_end_of_turn,
        affected_object_ids: MapSet.new([bear_oid]),
        pattern: :destroy,
        modification: :regenerate,
        one_shot?: true
      }

      state = %{state | replacement_effects: [shield]}

      {:ok, st_after, evs} =
        EventPipeline.apply_all_and_continue(
          state,
          [%Events.DestroyPermanent{object_id: bear_oid, reason: :effect}],
          {__MODULE__, :noop_done, %{}},
          []
        )

      assert st_after.objects[bear_oid].zone == :battlefield
      assert length(st_after.replacement_effects) == 1
      refute Enum.any?(evs, &match?(%Events.RegeneratePermanent{}, &1))
    end
  end

  describe "grant_protection_dynamic & compound protection (CR 702.16)" do
    test "compound protection tokenizes cleanly in Stage 1 and excludes 'everything' from protection_quality_list",
         %{library: lib} do
      ab3 = %NormalizedAbility{
        line: 1,
        raw: "Flying, protection from white, from blue, and from black",
        text: "Flying, protection from white, from blue, and from black",
        bullets: nil
      }

      assert {:ok, %{kind: :keyword, keywords: kws}, meta} = Matcher.match(lib, ab3)

      assert kws == [
               :flying,
               {:protection, {:color, :white}},
               {:protection, {:color, :blue}},
               {:protection, {:color, :black}}
             ]

      assert "keyword:protection_from" in meta.template_ids

      assert {:error, {:protection_everything_excluded, "everything"}} =
               Slots.parse_value(:protection_quality_list, "everything", %{})

      ab_every = %NormalizedAbility{
        line: 1,
        raw: "Protection from everything",
        text: "Protection from everything",
        bullets: nil
      }

      assert {:ok, %{keywords: [{:protection, :everything}]}, meta_e} =
               Matcher.match(lib, ab_every)

      assert meta_e.template_ids == ["keyword:protection_from_everything"]
    end

    test "player protection blocks targeting, prevents damage, and sheds red Aura via SBA" do
      red_source = plain_creature("Red Attacker", colors: [:red])

      red_curse = %CardDefinition{
        oracle_id: "bp-red-curse",
        name: "Red Curse",
        layout: "normal",
        types: [:enchantment],
        subtypes: ["Aura"],
        colors: [:red],
        mana_cost: %{R: 1},
        mana_value: 1,
        abilities: [%{id: {:line, 1}, line: 1, kind: :enchant, filter: :player}],
        supported?: true
      }

      {state, labels} =
        base_state(
          [],
          battlefield: [
            %{card_def: red_source, label: "red"},
            %{card_def: red_curse, label: "curse", attached_to: :alice}
          ]
        )

      red_oid = oid_for(state, labels, "red")

      prot_eff = %ContinuousEffect{
        id: 200,
        controller_id: :alice,
        timestamp: 50,
        duration: :until_end_of_turn,
        filter: {:player, :you},
        modifications: [{:player, {:grant_keyword, {:protection, {:color, :red}}}}]
      }

      state = %{state | continuous_effects: [prot_eff]}

      # T: targeting Alice from red source is blocked
      refute Targeting.can_be_targeted?(
               state,
               {:player, :alice},
               %{controller_id: :bob, source_object_id: red_oid}
             )

      # D: red damage to Alice is prevented
      assert {:done, []} =
               Replacements.plan_batch(state, [
                 %Events.DealDamage{source_id: red_oid, target: {:player, :alice}, amount: 3}
               ])

      # E: red Aura enchanting Alice goes to graveyard via SBA 704.5m
      {:ok, st_sba, _} = SBA.check_and_continue(state, [], {__MODULE__, :noop_sba_done, %{}})
      curse_new_oid = oid_for(st_sba, labels, "curse")
      assert st_sba.objects[curse_new_oid].zone == {:graveyard, :bob}
    end
  end

  describe "ScenarioGate keyword coverage (D5)" do
    test "ScenarioGate includes keywords.yaml and Stage 1 parameterized keywords", %{library: lib} do
      assert "keyword:protection_from" in Matcher.parameterized_keyword_ids()
      assert "keyword:protection_from_everything" in Matcher.parameterized_keyword_ids()
      assert :ok = Validator.validate_keyword({:protection, {:color, :red}})

      assert {:error, errors} = ScenarioGate.check(lib, %{}, [], [])
      missing_ids = for {:missing_template_scenario, tid} <- errors, do: tid
      assert "keyword:devoid" in missing_ids
      assert "keyword:plainswalk" in missing_ids
      assert "keyword:protection_from" in missing_ids
    end
  end

  describe "Review Finding #1: CR 702.16n Aura self-exemption scoped strictly to attachment" do
    test "exempt Aura stays attached via SBA, yet cannot target or deal unprevented damage to host" do
      bear = plain_creature("Host Bear")

      white_ward = %CardDefinition{
        oracle_id: "bp-exempt-aura",
        name: "Exempt Aura",
        layout: "normal",
        types: [:enchantment],
        subtypes: ["Aura"],
        colors: [:white],
        mana_cost: %{W: 1},
        mana_value: 1,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :enchant,
            filter: {:and, [:permanent, {:type, :creature}]}
          },
          %{
            id: {:line, 2},
            line: 2,
            kind: :static,
            filter: {:and, [:attached, :permanent]},
            modifications: [{:layer6, {:grant_protection, [{:color, :white}], :exempt_self}}]
          }
        ],
        supported?: true
      }

      {state, labels} =
        base_state(
          battlefield: [
            %{card_def: bear, label: "bear"},
            %{card_def: white_ward, label: "aura", attached_to_label: "bear"}
          ]
        )

      bear_oid = oid_for(state, labels, "bear")
      aura_oid = oid_for(state, labels, "aura")

      # Attachment check (SBA 704.5m): Aura stays attached despite granting protection from white
      {:ok, st_sba, _} = SBA.check_and_continue(state, [], {__MODULE__, :noop_sba_done, %{}})
      assert st_sba.objects[aura_oid].zone == :battlefield
      assert st_sba.objects[aura_oid].attached_to == bear_oid

      # Targeting check (CR 702.16b): Aura's own ability CANNOT target the enchanted creature
      refute Targeting.can_be_targeted?(
               st_sba,
               {:object, bear_oid},
               %{controller_id: :alice, source_object_id: aura_oid}
             )

      # Damage check (CR 702.16e): Damage from the Aura to the enchanted creature IS prevented
      assert {:done, []} =
               Replacements.plan_batch(st_sba, [
                 %Events.DealDamage{source_id: aura_oid, target: {:object, bear_oid}, amount: 2}
               ])
    end
  end

  describe "Review Finding #2 & #11: Expectations & Projection on protection qualities" do
    test "Expectations.check handles quality and self-exempt protection keywords without crashing" do
      bear =
        plain_creature("Protected Flyer",
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :keyword,
              keywords: [:flying, {:protection, {:color, :red}}]
            }
          ]
        )

      white_ward = %CardDefinition{
        oracle_id: "bp-exp-ward",
        name: "Exp Ward",
        layout: "normal",
        types: [:enchantment],
        subtypes: ["Aura"],
        colors: [:white],
        mana_cost: %{W: 1},
        mana_value: 1,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :enchant,
            filter: {:and, [:permanent, {:type, :creature}]}
          },
          %{
            id: {:line, 2},
            line: 2,
            kind: :static,
            filter: {:and, [:attached, :permanent]},
            modifications: [{:layer6, {:grant_protection, [{:color, :white}], :exempt_self}}]
          }
        ],
        supported?: true
      }

      {state, labels} =
        base_state(
          battlefield: [
            %{card_def: bear, label: "bear"},
            %{card_def: white_ward, label: "ward", attached_to_label: "bear"}
          ]
        )

      expect = %{
        "bear" => %{
          "has" => ["flying", "protection from red", "protection from white"],
          "lacks" => ["trample"]
        }
      }

      assert {:ok, _} = Expectations.check(state, expect, labels, [], [])
    end

    test "describe_hexproof_quality formats all protection qualities cleanly and project_keywords deduplicates" do
      for {raw, expected} <- [
            {"tokens", "tokens"},
            {"noncreature spells", "noncreature spells"},
            {"colorless spells", "colorless spells"},
            {"instant and sorcery spells", "instant and sorcery spells"},
            {"artifact creatures", "artifact creatures"},
            {"legendary creatures", "legendary creatures"},
            {"snow permanents", "snow permanents"},
            {"Arcane", "Arcane"}
          ] do
        assert {:ok, [pred]} = Slots.parse_value(:protection_quality_list, raw, %{})
        assert Descriptions.describe_hexproof_quality(pred) == expected
      end

      dup_set =
        MapSet.new([
          {:protection, {:color, :white}},
          {:protection, {:color, :white}, {:exempt, 99}}
        ])

      assert Details.project_keywords_for_viewer(dup_set) == [{:protection, "white"}]
    end
  end

  describe "Review Finding #3, #4, #5: Discard-cost ordering, CR 701.9c rollback, and hybrid cycling reduction" do
    test "cycling with random discard never discards self as :cost and emits CardCycled" do
      cycler = %CardDefinition{
        oracle_id: "bp-rand-cycler",
        name: "Rand Cycler",
        layout: "normal",
        types: [:creature],
        subtypes: ["Beast"],
        colors: [:red],
        mana_cost: %{generic: 2, R: 1},
        mana_value: 3,
        power: 3,
        toughness: 3,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            cycling?: true,
            cost: [{:discard_random, :card, 1}, {:discard, :self}],
            targets: [],
            effect: {:draw_cards, :controller, 1},
            source_zones: [:hand]
          }
        ],
        supported?: true
      }

      other = plain_creature("Other Hand Card")

      {state, labels} =
        base_state(
          hand: [%{card_def: cycler, label: "cyc"}, %{card_def: other, label: "other"}],
          library: [%{card_def: other, label: "top"}]
        )

      cyc_oid = oid_for(state, labels, "cyc")

      # CR 404.3: the randomly discarded card and the cycled card enter the graveyard together.
      # D16: the batch's events ride the transition where the moves happened, i.e. the pause.
      {:awaiting_input, :alice, %Prompt{kind: :order_graveyard_cards} = order_prompt, st_order,
       evs} = Engine.handle_action(state, :alice, {:activate_ability, cyc_oid, {:line, 1}})

      assert {:ok, st_after, []} =
               Engine.handle_action(
                 st_order,
                 :alice,
                 {:respond, order_prompt.id, order_prompt.options.cards}
               )

      assert Enum.any?(evs, &match?(%Events.CardCycled{player_id: :alice}, &1))
      assert st_after.zones[{:hand, :alice}] == []
      assert length(st_after.zones[{:graveyard, :alice}]) == 2
    end

    test "CR 701.9c rolls back filtered discard cost redirected to hidden library without reveal" do
      discarder = %CardDefinition{
        oracle_id: "bp-filt-discard",
        name: "Filtered Discarder",
        layout: "normal",
        types: [:artifact],
        mana_cost: %{generic: 1},
        mana_value: 1,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            cost: [{:discard, {:type, :creature}, 1}],
            targets: [],
            effect: {:change_life, :gain, :controller, 3},
            source_zones: [:battlefield]
          },
          %{
            id: {:line, 2},
            line: 2,
            kind: :activated,
            cost: [{:discard, :card, 1}],
            targets: [],
            effect: {:change_life, :gain, :controller, 1},
            source_zones: [:battlefield]
          }
        ],
        supported?: true
      }

      bear = plain_creature("Hand Bear")

      {state, labels} =
        base_state(
          battlefield: [%{card_def: discarder, label: "art"}],
          hand: [%{card_def: bear, label: "bear"}]
        )

      art_oid = oid_for(state, labels, "art")
      bear_oid = oid_for(state, labels, "bear")

      hidden_redirect = %ReplacementEffect{
        id: 50,
        controller_id: :alice,
        source_object_id: art_oid,
        text: "Put discarded cards on bottom of library without revealing",
        timestamp: 5,
        kind: :replacement,
        duration: :permanent,
        pattern: {:zone_move, %{object: :any, from: :any, to: :graveyard}},
        modification: {:redirect, :owner_library, %{position: :bottom, reveal?: false}}
      }

      state = %{state | replacement_effects: [hidden_redirect]}

      # Filtered discard cost rolls back under CR 701.9c
      assert {:awaiting_input, :alice, %Prompt{kind: :pay_cost_objects} = pr, st1, _} =
               Engine.handle_action(state, :alice, {:activate_ability, art_oid, {:line, 1}})

      assert {:ok, st_rolled, evs} =
               Engine.handle_action(st1, :alice, {:respond, pr.id, [bear_oid]})

      assert Enum.any?(evs, &match?(%Events.ActionCancelled{}, &1))
      assert st_rolled.zones[{:hand, :alice}] == [bear_oid]
      assert st_rolled.zones[:stack] == []

      # Unfiltered discard cost succeeds (no characteristic specified)
      assert {:awaiting_input, :alice, %Prompt{kind: :pay_cost_objects} = pr2, st2, _} =
               Engine.handle_action(state, :alice, {:activate_ability, art_oid, {:line, 2}})

      assert {:ok, st_ok, _evs2} =
               Engine.handle_action(st2, :alice, {:respond, pr2.id, [bear_oid]})

      assert st_ok.zones[{:hand, :alice}] == []
      assert length(st_ok.zones[:stack]) == 1
    end

    test "cycling cost reduction applies after CR 601.2b hybrid mana choice" do
      hybrid_cycler = %CardDefinition{
        oracle_id: "bp-hybrid-cyc",
        name: "Hybrid Cycler",
        layout: "normal",
        types: [:instant],
        colors: [:black, :red],
        mana_cost: %{B: 1, R: 1},
        mana_value: 2,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            cycling?: true,
            cost: [{:mana, %{{:hybrid, :B, :R} => 1}}, {:discard, :self}],
            targets: [],
            effect: {:draw_cards, :controller, 1},
            source_zones: [:hand]
          }
        ],
        supported?: true
      }

      reducer = %CardDefinition{
        oracle_id: "bp-cyc-red",
        name: "Black Cycling Reducer",
        layout: "normal",
        types: [:artifact],
        mana_cost: %{generic: 2},
        mana_value: 2,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :static,
            filter: {:player, :you},
            modifications: [{:rule, {:cycling_cost_reduction, %{B: 1}}}]
          }
        ],
        supported?: true
      }

      {state, labels} =
        base_state(
          battlefield: [%{card_def: reducer, label: "red"}],
          hand: [%{card_def: hybrid_cycler, label: "cyc"}],
          library: [%{card_def: plain_creature("Draw"), label: "top"}]
        )

      cyc_oid = oid_for(state, labels, "cyc")

      # Step 1: CR 601.2b hybrid choice prompt appears BEFORE reduction
      assert {:awaiting_input, :alice, %Prompt{kind: :choose_hybrid} = pr, st1, _} =
               Engine.handle_action(state, :alice, {:activate_ability, cyc_oid, {:line, 1}})

      # Choosing {B} lets the {B} cycling reduction bring the cost to {0} (commits immediately!)
      assert {:ok, st_done, evs} = Engine.handle_action(st1, :alice, {:respond, pr.id, %{B: 1}})
      assert Enum.any?(evs, &match?(%Events.CardCycled{player_id: :alice}, &1))
      assert length(st_done.zones[:stack]) == 1
    end
  end

  describe "Review Findings #6, #7, #8, #9, #10, #12, #13, #14" do
    test "discard cost filter rejects duplicate/multi color words (#6) and emblems reject hand/gy self costs (#12)",
         %{library: lib} do
      assert {:error, _} = Slots.parse_value(:cost_list, "Discard a red red card", %{})

      assert {:error, _} =
               Slots.parse_value(:cost_list, "Discard a white blue green creature card", %{})

      assert {:ok, [{:discard, {:and, [:card, {:color, :red}, {:type, :creature}]}, 1}]} =
               Slots.parse_value(:cost_list, "Discard a red creature card", %{})

      assert {:error, _} =
               Slots.parse_value(:emblem_ability, "{1}, Discard {SELF}: Draw a card.", %{
                 library: lib
               })

      assert {:error, _} =
               Slots.parse_value(
                 :emblem_ability,
                 "Exile {SELF} from your graveyard: Draw a card.",
                 %{library: lib}
               )
    end

    test "cycling_cost_ability rejects {X} and permanent-only costs (#7) and bare cycling/echo/unearth cannot be granted (#9)",
         %{library: lib} do
      for bad_text <- ["Cycling—{T}.", "Cycling—{X}.", "Cycling—Sacrifice {SELF}."] do
        ab = %NormalizedAbility{line: 1, raw: bad_text, text: bad_text, bullets: nil}
        assert :nomatch = Matcher.match(lib, ab)
      end

      for kw <- [:cycling, :echo, :unearth] do
        assert {:error, {:unsupported_keyword, ^kw}} = Validator.validate_keyword(kw)
        assert :ok = Validator.validate_predicate({:keyword, kw})
      end
    end

    test "Matcher accepts cycling trigger anaphora for that player and that card (#8)", %{
      library: lib
    } do
      ab_player = %NormalizedAbility{
        line: 1,
        raw: "Whenever a player cycles a card, that player loses 1 life.",
        text: "Whenever a player cycles a card, that player loses 1 life.",
        bullets: nil
      }

      assert {:ok, %{kind: :triggered, event: :cycled}, _} = Matcher.match(lib, ab_player)

      ab_card = %NormalizedAbility{
        line: 1,
        raw: "Whenever you cycle a card, exile that card.",
        text: "Whenever you cycle a card, exile that card.",
        bullets: nil
      }

      assert {:ok, %{kind: :triggered, event: :cycled}, _} = Matcher.match(lib, ab_card)
    end

    test "VM.handle_other_player_departed skips :handle_choose_color_for_protection when target left (#10)" do
      bear = plain_creature("Bob Bear")
      {state, labels} = base_state([], battlefield: [%{card_def: bear, label: "bear"}])
      bear_oid = oid_for(state, labels, "bear")

      prompt = %Prompt{
        id: 1,
        player_id: :alice,
        kind: :choose_color,
        message: "Choose a color.",
        options: %{},
        continuation:
          {VM, :handle_choose_color_for_protection,
           %{
             duration: :until_end_of_turn,
             target: {:slot, :t1},
             frames: [],
             ctx: %{controller_id: :alice, targets: %{t1: [{:object, bear_oid}]}},
             env: %{},
             on_complete: {__MODULE__, :noop_done, %{}}
           }}
      }

      # Simulate Bob's permanent leaving when Bob departs
      state_gone = %{state | objects: Map.delete(state.objects, bear_oid), pending_prompt: prompt}

      {:ok, st_done, _evs} =
        VM.handle_other_player_departed(
          state_gone,
          prompt,
          :handle_choose_color_for_protection,
          {:bob, elem(prompt.continuation, 2)},
          []
        )

      assert st_done.pending_prompt == nil
    end

    test "Projection.Events CardCycled fallback, Investigate filtering, and PlainDataCheck protection placeholder (#13, #14)" do
      bear = plain_creature("Cycled Bear")
      {state, labels} = base_state(hand: [%{card_def: bear, label: "bear"}])
      bear_oid = oid_for(state, labels, "bear")
      bear_eid = labels["bear"]

      # CardCycled with hidden new_object_id (999) falls back to Alice's visible hand OID
      ev_cyc = %Events.CardCycled{
        player_id: :alice,
        object_id: bear_oid,
        new_object_id: 999,
        entity_id: bear_eid
      }

      [alice_cyc] = Projection.filter_events([ev_cyc], state, state, :alice)
      assert alice_cyc.card.object_id == bear_oid

      # Investigate filters out non-visible OIDs instead of emitting nil
      ev_inv = %Events.Investigate{player_id: :alice, object_ids: [bear_oid, 999]}
      [alice_inv] = Projection.filter_events([ev_inv], state, state, :alice)
      assert alice_inv.object_ids == [bear_oid]

      # PlainDataCheck rejects template placeholder leaked inside {:protection, s}
      view = Projection.for_player(state, :alice)
      bad_obj = %{hd(view.players[:alice].hand) | keywords: [{:protection, "{SELF}"}]}
      bad_view = put_in(view.players[:alice].hand, [bad_obj])
      assert {:fail, _} = PlainDataCheck.check_projection(bad_view, :alice)

      # Manifest tables include promoted cycling_type & discard_card_filter_types (#14a)
      tables = Slots.manifest_tables()
      assert Map.has_key?(tables, :cycling_type_card_types)
      assert Map.has_key?(tables, :discard_card_filter_types)

      # Player {:chosen, :color} protection resolves chosen color & multi-grant IDs don't collide (#14c)
      chosen_aura = %CardDefinition{
        oracle_id: "bp-chosen-player-ward",
        name: "Chosen Player Ward",
        layout: "normal",
        types: [:enchantment],
        subtypes: ["Aura"],
        colors: [:white],
        mana_cost: %{W: 1},
        mana_value: 1,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :static,
            filter: {:player, :you},
            modifications: [
              {:player, {:grant_keyword, {:protection, {:color, {:chosen, :color}}}}},
              {:player, {:grant_keyword, {:protection, {:color, :blue}}}}
            ]
          }
        ],
        supported?: true
      }

      {st_p, lbl_p} =
        base_state(battlefield: [%{card_def: chosen_aura, label: "ward"}])

      ward_oid = oid_for(st_p, lbl_p, "ward")
      st_p = put_in(st_p.objects[ward_oid].choices, %{color: :red})
      rules = Characteristics.rule_effects(st_p)
      assert RuleEffects.player_has_keyword?(rules, :alice, {:protection, {:color, :red}})
      assert RuleEffects.player_has_keyword?(rules, :alice, {:protection, {:color, :blue}})

      # Multi-modification grant_protection on a permanent produces distinct ability IDs (#14c)
      multi_bear = plain_creature("Multi Prot Bear")
      {st_m, lbl_m} = base_state(battlefield: [%{card_def: multi_bear, label: "mb"}])
      mb_oid = oid_for(st_m, lbl_m, "mb")

      eff = %ContinuousEffect{
        id: 99,
        source_object_id: mb_oid,
        controller_id: :alice,
        timestamp: 10,
        duration: :until_end_of_turn,
        affected_object_ids: MapSet.new([mb_oid]),
        modifications: [
          {:layer6, {:grant_protection, [{:color, :red}, {:color, :white}], :exempt_self}},
          {:layer6, {:grant_protection, [{:color, :blue}, {:color, :black}], :exempt_self}}
        ]
      }

      st_m = %{st_m | continuous_effects: [eff | st_m.continuous_effects]}
      mb_chars = Characteristics.get!(st_m, mb_oid)

      granted_ids =
        mb_chars.abilities
        |> Enum.filter(&Map.get(&1, :granted?, false))
        |> Enum.map(& &1.id)

      assert length(granted_ids) == 4
      assert length(Enum.uniq(granted_ids)) == 4
      assert :ok = PlainDataCheck.check_projection(Projection.for_player(st_m, :alice), :alice)
    end
  end

  @doc false
  def noop_done(state, _ctx, events), do: {:ok, state, events}

  @doc false
  def noop_sba_done(state, _ctx, events, _sba?), do: {:ok, state, events}
end
