defmodule Preme.Batch14Test do
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.Characteristics
  alias Preme.CombatState
  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.IR.Eval
  alias Preme.IR.Validator
  alias Preme.ManaPool
  alias Preme.Projection
  alias Preme.Prompt
  alias Preme.Stack
  alias Preme.Templates
  alias Preme.Templates.Checker
  alias Preme.Templates.Coverage
  alias Preme.Templates.Slots
  alias Preme.Turn
  alias Preme.Zones

  @batch14_cards [
    "Ashroot Animist",
    "Battle-Rattle Shaman",
    "Battlesong Berserker",
    "Brass's Bounty",
    "Deathmark",
    "Desecration Demon",
    "Dictate of Kruphix",
    "Empyrean Eagle",
    "Felidar Cub",
    "Flashfreeze",
    "Frenzied Goblin",
    "Ghitu Lavarunner",
    "Goblin Oriflamme",
    "Gutless Plunderer",
    "Heroic Reinforcements",
    "Incinerating Blast",
    "Ingenious Leonin",
    "Jazal Goldmane",
    "Kargan Dragonrider",
    "Kitesail Corsair",
    "Krenko, Mob Boss",
    "Lathril, Blade of the Elves",
    "Linden, the Steadfast Queen",
    "Make Your Move",
    "Nessian Hornbeetle",
    "Shipwreck Dowser",
    "Sower of Chaos",
    "Surrak, the Hunt Caller",
    "Syr Alin, the Lion's Claw",
    "Tempest Djinn",
    "Uncharted Haven",
    "Vampire Gourmand",
    "Vile Entomber",
    "Volley Veteran"
  ]

  setup_all do
    {:ok, library} = Templates.load()

    fdn =
      Path.join([File.cwd!(), "data", "derived", "fdn.json"]) |> File.read!() |> JSON.decode!()

    cards_by_name = Map.new(fdn["cards"], &{&1["name"], &1})
    %{library: library, fdn: fdn, cards_by_name: cards_by_name}
  end

  defp base_state(opts \\ []) do
    players =
      Keyword.get(opts, :players, %{
        alice: %{name: "Alice", life: Keyword.get(opts, :alice_life, 20)},
        bob: %{name: "Bob", life: Keyword.get(opts, :bob_life, 20)}
      })

    turn_order = Keyword.get(opts, :turn_order, [:alice, :bob])

    {:ok, state, _labels} =
      Engine.from_setup(%{
        turn_order: turn_order,
        players: players,
        active_player_id: Keyword.get(opts, :active, :alice),
        step: Keyword.get(opts, :step, :precombat_main),
        turn_number: Keyword.get(opts, :turn_number, 1),
        objects: Keyword.get(opts, :objects, [])
      })

    state
  end

  defp add_card_to_zone(state, card_def, owner, zone, opts \\ []) do
    {oid, state} = GameState.allocate_object_id(state)
    {eid, state} = GameState.allocate_entity_id(state)
    {ts, state} = GameState.allocate_timestamp(state)
    ctrl = Keyword.get(opts, :controller, owner)

    obj = %GameObject{
      object_id: oid,
      entity_id: eid,
      definition_id: card_def.oracle_id,
      base: card_def,
      owner_id: owner,
      controller_id: ctrl,
      zone: zone,
      tapped?: Keyword.get(opts, :tapped?, false),
      controlled_since_turn_start:
        if(Keyword.get(opts, :summoning_sick?, false), do: nil, else: ctrl),
      choices: Keyword.get(opts, :choices, %{}),
      counters: Keyword.get(opts, :counters, %{}),
      timestamp: ts,
      entered_turn: state.turn_number
    }

    state = %{
      state
      | objects: Map.put(state.objects, oid, obj),
        zones: Map.update(state.zones, zone, [oid], &(&1 ++ [oid]))
    }

    {oid, state}
  end

  defp synthetic_permanent(name, types, opts \\ []) do
    %CardDefinition{
      oracle_id: "synth:" <> name,
      name: name,
      layout: "normal",
      types: types,
      supertypes: Keyword.get(opts, :supertypes, []),
      subtypes: Keyword.get(opts, :subtypes, []),
      colors: Keyword.get(opts, :colors, []),
      mana_cost: Keyword.get(opts, :mana_cost, %{}),
      mana_value: Keyword.get(opts, :mana_value, 0),
      power: Keyword.get(opts, :power),
      toughness: Keyword.get(opts, :toughness),
      abilities: Keyword.get(opts, :abilities, [])
    }
  end

  describe "Batch 14 template coverage & validation (D18 / D19)" do
    test "all 34 Batch 14 cards compile cleanly and Foundations reaches 100% (517/517)", %{
      library: library,
      fdn: fdn,
      cards_by_name: cards_by_name
    } do
      assert Version.compare(library.library_version, "0.15.0") in [:eq, :gt]
      assert :ok == Checker.check_all(library, fdn)

      cov = Coverage.report(library, fdn)
      assert cov.cards.fully_matched == 517
      assert cov.cards.total == 517
      assert cov.cards.abilities_unmatched == 0
      assert cov.tokens.fully_matched == 30
      assert cov.tokens.total == 30
      assert cov.emblems.fully_matched == 2
      assert cov.emblems.total == 2

      matched_set = MapSet.new(cov.cards.matched_names)

      for name <- @batch14_cards do
        assert Map.has_key?(cards_by_name, name), "missing Foundations card: #{name}"
        assert MapSet.member?(matched_set, name), "#{name} not fully matched"
      end
    end

    test "Slots parses and validates new Batch 14 slot types and extensions" do
      assert {:ok, "Island"} = Slots.parse_value(:basic_land_type, "Island", %{})
      assert {:error, _} = Slots.parse_value(:basic_land_type, "Desert", %{})

      assert {:ok, {:matches, :self, :attacking}} =
               Slots.parse_value(:self_as_long_as_condition, "it's attacking", %{})

      assert {:ok, {:cmp, :gte, {:object_stat, {:counters, "divinity"}, :self}, 1}} =
               Slots.parse_value(
                 :self_as_long_as_condition,
                 "it has a divinity counter on it",
                 %{}
               )

      assert {:ok, :draw} = Slots.parse_value(:step_name, "draw step", %{})

      assert {:ok,
              [
                :tap,
                {:tap_objects, {:and, [:permanent, {:subtype, "Elf"}, {:controller, :you}]}, 10}
              ]} =
               Slots.parse_value(:cost_list, "{T}, Tap ten untapped Elves you control", %{})

      # CR 701.26a: plural_number rejects singular "one" before plural subtype, and duplicates are rejected.
      assert {:error, _} =
               Slots.parse_value(:cost_list, "Tap one untapped Elves you control", %{})

      assert {:error, {:duplicate_tap_objects_cost, _}} =
               Slots.parse_value(
                 :cost_list,
                 "Tap two untapped Elves you control, Tap three untapped Goblins you control",
                 %{}
               )

      assert {:ok,
              {:predicate,
               {:and, [:permanent, {:type, :creature}, {:color, :white}, {:controller, :you}]}}} =
               Slots.parse_value(:permanent_trigger_filter, "a white creature you control", %{})

      assert {:ok, {:object_stat, :power, :self}} =
               Slots.parse_value(:dynamic_value, "{SELF}'s power", %{})

      assert {:ok,
              {:count,
               {:objects_in, :battlefield,
                {:and, [:permanent, {:type, :land}, {:controller, :you}]}}}} =
               Slots.parse_value(:for_each_value, "each land you control", %{})
    end

    test "Validator checks new Batch 14 IR constructs and rejects invalid forms" do
      # {:tap_objects, pred, n}
      valid_tap = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [
          :tap,
          {:tap_objects, {:and, [:permanent, {:subtype, "Elf"}, {:controller, :you}]}, 3}
        ],
        targets: [],
        effect: {:change_life, :gain, :controller, 1},
        source_zones: [:battlefield]
      }

      assert :ok == Validator.validate_ability(valid_tap)

      assert {:error, _} =
               Validator.validate_ability(%{
                 valid_tap
                 | cost: [{:tap_objects, {:subtype, "Elf"}, 0}]
               })

      # {:step_begins, :draw}
      valid_draw_trig = %{
        id: {:line, 1},
        line: 1,
        kind: :triggered,
        event: {:step_begins, :draw},
        filter: :any,
        targets: [],
        effect: {:draw_cards, :triggering_player, 1},
        source_zones: [:battlefield]
      }

      assert :ok == Validator.validate_ability(valid_draw_trig)

      # {:matches, subj, pred}
      assert :ok ==
               Validator.validate_effect(
                 {:if, {:matches, :self, :attacking}, {:draw_cards, :controller, 1}, nil},
                 MapSet.new()
               )

      assert {:error, _} =
               Validator.validate_effect(
                 {:if, {:matches, {:slot, :t1}, :attacking}, {:draw_cards, :controller, 1}, nil},
                 MapSet.new()
               )

      # {:enters_tapped_and_choose, :color | :creature_type}
      valid_repl = %{
        id: {:line, 1},
        line: 1,
        kind: :replacement,
        event: :enters_battlefield,
        applies_to: :self,
        replace_with: {:enters_tapped_and_choose, :color}
      }

      assert :ok == Validator.validate_ability(valid_repl)

      assert {:error, _} =
               Validator.validate_ability(%{
                 valid_repl
                 | replace_with: {:enters_tapped_and_choose, :card_name}
               })

      # :may_pay_cost bind_players? boolean
      assert :ok ==
               Validator.validate_effect(
                 {:may_pay_cost, :each_opponent, [{:sacrifice, {:type, :creature}, 1}],
                  %{if_paid: {:tap, :self}, if_not_paid: nil, bind_players?: false}},
                 MapSet.new()
               )

      assert {:error, _} =
               Validator.validate_effect(
                 {:may_pay_cost, :each_opponent, [{:sacrifice, {:type, :creature}, 1}],
                  %{if_paid: {:tap, :self}, if_not_paid: nil, bind_players?: :nope}},
                 MapSet.new()
               )
    end
  end

  describe "CR 701.26a / CR 302.6 / CR 118.3 / CR 605.3b: {:tap_objects, pred, count}" do
    test "non-mana ability excludes self when {T} is also paid, allows summoning-sick creatures, and supports cancel rollback" do
      tapper_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [
          :tap,
          {:tap_objects, {:and, [:permanent, {:subtype, "Elf"}, {:controller, :you}]}, 2}
        ],
        targets: [],
        effect: {:change_life, :lose, :each_opponent, 5},
        source_zones: [:battlefield]
      }

      tapper =
        synthetic_permanent("Elf Lord", [:creature],
          subtypes: ["Elf"],
          power: 2,
          toughness: 2,
          abilities: [tapper_ab]
        )

      elf =
        synthetic_permanent("Elf Token", [:creature], subtypes: ["Elf"], power: 1, toughness: 1)

      state = base_state()
      {lord_oid, state} = add_card_to_zone(state, tapper, :alice, :battlefield)
      # One Elf is summoning sick (allowed per CR 302.6), one is already tapped (disallowed).
      {e1, state} = add_card_to_zone(state, elf, :alice, :battlefield, summoning_sick?: true)
      {e2, state} = add_card_to_zone(state, elf, :alice, :battlefield, tapped?: true)

      # Only 1 untapped other Elf exists -> unpayable (self cannot double-pay {T} + tap_objects per CR 118.3).
      assert {:error, :unpayable_cost} =
               Stack.activate_ability(state, :alice, lord_oid, {:line, 1})

      # Add a second untapped summoning-sick Elf -> now payable.
      {e3, state} = add_card_to_zone(state, elf, :alice, :battlefield, summoning_sick?: true)

      assert {:awaiting_input, :alice, %Prompt{kind: :pay_cost_objects, options: opts}, st1, _} =
               Stack.activate_ability(state, :alice, lord_oid, {:line, 1})

      assert opts.cost_kind == :tap
      assert opts.min == 2
      assert opts.max == 2
      assert Enum.sort(opts.candidates) == Enum.sort([e1, e3])
      refute lord_oid in opts.candidates
      refute e2 in opts.candidates

      # CR 734.1: Cancel restores pre-action state cleanly.
      assert {:ok, rolled_back, _} = Engine.handle_action(st1, :alice, {:respond, :cancel})
      assert rolled_back.pending_prompt == nil
      assert rolled_back.objects[lord_oid].tapped? == false
      assert rolled_back.objects[e1].tapped? == false
      assert Zones.ids(rolled_back, :stack) == []

      # Now actually pay by tapping e1 and e3.
      assert {:awaiting_input, :alice, %Prompt{kind: :pay_cost_objects}, st2, _} =
               Stack.activate_ability(state, :alice, lord_oid, {:line, 1})

      assert {:ok, st3, _} = Engine.handle_action(st2, :alice, {:respond, [e1, e3]})
      assert st3.objects[lord_oid].tapped? == true
      assert st3.objects[e1].tapped? == true
      assert st3.objects[e3].tapped? == true
      assert length(Zones.ids(st3, :stack)) == 1
    end

    test "mana ability with {:tap_objects, pred, count} prompts :pay_cost_objects without using the stack (CR 605.3b)" do
      mana_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [{:tap_objects, {:and, [:permanent, {:subtype, "Elf"}, {:controller, :you}]}, 2}],
        targets: [],
        effect: {:add_mana, %{G: 2}, 1},
        source_zones: [:battlefield]
      }

      source = synthetic_permanent("Heritage Shrine", [:artifact], abilities: [mana_ab])

      elf =
        synthetic_permanent("Elf Scout", [:creature], subtypes: ["Elf"], power: 1, toughness: 1)

      state = base_state()
      {src_oid, state} = add_card_to_zone(state, source, :alice, :battlefield)
      {e1, state} = add_card_to_zone(state, elf, :alice, :battlefield, summoning_sick?: true)
      {e2, state} = add_card_to_zone(state, elf, :alice, :battlefield, summoning_sick?: true)

      assert {:awaiting_input, :alice, %Prompt{kind: :pay_cost_objects, options: opts}, st1, _} =
               Stack.activate_ability(state, :alice, src_oid, {:line, 1})

      assert opts.cost_kind == :tap
      assert opts.ability_stack_id == nil
      assert Enum.sort(opts.candidates) == Enum.sort([e1, e2])

      assert {:ok, st2, _} = Engine.handle_action(st1, :alice, {:respond, [e1, e2]})
      assert st2.objects[e1].tapped? == true
      assert st2.objects[e2].tapped? == true
      assert Zones.ids(st2, :stack) == []
      assert ManaPool.total(st2.players.alice.mana_pool) == 2
      assert ManaPool.count(st2.players.alice.mana_pool, :G) == 2
    end
  end

  describe "CR 504.1 / CR 504.2 / CR 103.8a: {:step_begins, :draw}" do
    test "draw-step trigger fires after the turn-based draw and is skipped when CR 103.8a skips the draw step" do
      draw_trigger = %{
        id: {:line, 1},
        line: 1,
        kind: :triggered,
        event: {:step_begins, :draw},
        filter: :any,
        targets: [],
        effect: {:draw_cards, :triggering_player, 1},
        source_zones: [:battlefield]
      }

      enchantment = synthetic_permanent("Draw Font", [:enchantment], abilities: [draw_trigger])
      filler = synthetic_permanent("Filler", [:creature], power: 1, toughness: 1)

      # CR 103.8a: Starting player in 2-player game skips the entire first draw step -> no draw, no trigger.
      base = base_state(step: :upkeep, turn_number: 1, active: :alice)

      state_skip = %{
        base
        | turn_schedule: %{base.turn_schedule | skip_first_draw?: true}
      }

      {_enc_oid, state_skip} = add_card_to_zone(state_skip, enchantment, :alice, :battlefield)
      {_c1, state_skip} = add_card_to_zone(state_skip, filler, :alice, {:library, :alice})

      {:ok, st_main, _} = Turn.advance_step(state_skip, [])
      assert st_main.phase == :precombat_main
      assert Zones.ids(st_main, {:hand, :alice}) == []
      assert Zones.ids(st_main, :stack) == []

      # Normal draw step (CR 504.1 + CR 504.2): TBA draw happens FIRST (hand has 1 while trigger
      # is on the stack), then resolving the draw-step trigger draws the additional card (hand has 2).
      state_t2 = base_state(step: :upkeep, turn_number: 2, active: :alice)
      {_enc_oid, state_t2} = add_card_to_zone(state_t2, enchantment, :alice, :battlefield)
      {_a1, state_t2} = add_card_to_zone(state_t2, filler, :alice, {:library, :alice})
      {_a2, state_t2} = add_card_to_zone(state_t2, filler, :alice, {:library, :alice})

      {:ok, st_draw2, _} = Turn.advance_step(state_t2, [])
      assert st_draw2.step == :draw
      assert length(Zones.ids(st_draw2, {:hand, :alice})) == 1
      assert length(Zones.ids(st_draw2, :stack)) == 1

      {:ok, st_t2a, _} = Engine.handle_action(st_draw2, :alice, :pass_priority)
      {:ok, st_t2b, _} = Engine.handle_action(st_t2a, :bob, :pass_priority)
      assert length(Zones.ids(st_t2b, {:hand, :alice})) == 2
    end
  end

  describe "CR 613.1f / CR 608.2b: {:matches, subj, pred}" do
    test "Layers.condition_met? evaluates {:matches, :self, :attacking} cleanly without recursion" do
      attack_fly = %{
        id: {:line, 1},
        line: 1,
        kind: :static,
        filter: :self,
        condition: {:matches, :self, :attacking},
        modifications: [{:layer6, {:grant_keyword, :flying}}],
        source_zones: [:battlefield]
      }

      corsair =
        synthetic_permanent("Attack Flyer", [:creature],
          power: 2,
          toughness: 1,
          abilities: [attack_fly]
        )

      state = base_state()
      {oid, state} = add_card_to_zone(state, corsair, :alice, :battlefield)

      {:ok, before_chars} = Characteristics.get(state, oid)
      refute :flying in before_chars.keywords

      attacking_state = %{
        state
        | combat: %CombatState{attackers: %{oid => {:player, :bob}}}
      }

      {:ok, attacking_chars} = Characteristics.get(attacking_state, oid)
      assert :flying in attacking_chars.keywords
    end

    test "Eval.eval_bool_checked returns :no_information for illegal target slots (CR 608.2b)" do
      state = base_state()
      ctx = %{controller_id: :alice, targets: %{t1: []}, illegal_targets: %{t1: [{:object, 99}]}}

      assert :no_information ==
               Eval.eval_bool_checked(
                 state,
                 {:matches, {:slot, :t1}, {:subtype, "Cat"}},
                 ctx,
                 %{}
               )
    end
  end

  describe "CR 101.4 / D17: :may_pay_cost with bind_players?: false in 3-player APNAP" do
    test "asks every live opponent in APNAP order, sacrifices simultaneously, and runs if_paid only once" do
      state =
        base_state(
          turn_order: [:alice, :bob, :carol],
          active: :alice,
          players: %{
            alice: %{name: "Alice", life: 20},
            bob: %{name: "Bob", life: 20},
            carol: %{name: "Carol", life: 20}
          }
        )

      demon = synthetic_permanent("Big Demon", [:creature], power: 6, toughness: 6)
      fodder = synthetic_permanent("Fodder", [:creature], power: 1, toughness: 1)

      {demon_oid, state} = add_card_to_zone(state, demon, :alice, :battlefield)
      {bob_c, state} = add_card_to_zone(state, fodder, :bob, :battlefield)
      {carol_c, state} = add_card_to_zone(state, fodder, :carol, :battlefield)

      op =
        {:may_pay_cost, :each_opponent,
         [{:sacrifice, {:and, [:permanent, {:type, :creature}]}, 1}],
         %{
           if_paid: {:seq, [{:tap, :self}, {:modify_counters, :add, :self, "+1/+1", 1}]},
           if_not_paid: nil,
           bind_players?: false
         }}

      ctx = %{controller_id: :alice, source_object_id: demon_oid}

      # Active player is :alice, so APNAP order over opponents is :bob then :carol.
      assert {:awaiting_input, :bob,
              %Prompt{kind: :sacrifice_objects, options: %{optional?: true}}, st1, _} =
               VM.run(state, op, ctx)

      # Bob sacrifices his creature -> Carol is STILL prompted (ruling a87dd31e) and Bob's creature
      # has NOT left the battlefield yet (CR 101.4 simultaneous execution, avoiding PIE #6).
      assert {:awaiting_input, :carol,
              %Prompt{kind: :sacrifice_objects, options: %{optional?: true}}, st2, _} =
               Engine.handle_action(st1, :bob, {:respond, [bob_c]})

      assert st2.objects[bob_c].zone == :battlefield

      # Carol also sacrifices her creature -> both sacrifice simultaneously, demon taps and gets ONLY ONE +1/+1 counter.
      assert {:ok, st3, _} = Engine.handle_action(st2, :carol, {:respond, [carol_c]})
      assert Zones.ids(st3, {:graveyard, :bob}) |> length() == 1
      assert Zones.ids(st3, {:graveyard, :carol}) |> length() == 1
      assert st3.objects[demon_oid].tapped? == true
      assert Map.get(st3.objects[demon_oid].counters, "+1/+1", 0) == 1
    end
  end

  describe "CR 701.23d & CR 701.20e / D13: graveyard search & look-top-back-to-top" do
    test "search_library to graveyard refuses empty choice on quantity-only :any/:card filter when non-empty" do
      state = base_state()
      card = synthetic_permanent("Target Card", [:artifact])
      {c1, state} = add_card_to_zone(state, card, :alice, {:library, :alice})

      op =
        {:search_library, :controller, :card,
         %{
           max: 1,
           up_to?: false,
           destination: :graveyard,
           tapped?: false,
           reveal?: false,
           shuffle?: true
         }}

      assert {:awaiting_input, :alice, %Prompt{kind: :search_library, options: %{min: 1, max: 1}},
              st1, _} =
               VM.run(state, op, %{controller_id: :alice})

      # CR 701.23d: Cannot fail to find when searching for "a card" with no stated quality.
      assert {:error, :invalid_search_choice} = Engine.handle_action(st1, :alice, {:respond, []})

      assert {:ok, st2, _} = Engine.handle_action(st1, :alice, {:respond, [c1]})
      assert Zones.ids(st2, {:library, :alice}) == []
      assert length(Zones.ids(st2, {:graveyard, :alice})) == 1
    end

    test "look_top_and_pick with destination: :library_top keeps picked card hidden on top and puts rest in graveyard" do
      state = base_state()
      c_a = synthetic_permanent("Card A", [:creature], power: 1, toughness: 1)
      c_b = synthetic_permanent("Card B", [:creature], power: 2, toughness: 2)
      c_c = synthetic_permanent("Card C", [:creature], power: 3, toughness: 3)
      c_d = synthetic_permanent("Card D", [:creature], power: 4, toughness: 4)

      {_oid_a, state} = add_card_to_zone(state, c_a, :alice, {:library, :alice})
      {_oid_b, state} = add_card_to_zone(state, c_b, :alice, {:library, :alice})
      {oid_c, state} = add_card_to_zone(state, c_c, :alice, {:library, :alice})
      {oid_d, state} = add_card_to_zone(state, c_d, :alice, {:library, :alice})

      op =
        {:look_top_and_pick, :controller, 3, :card,
         %{max: 1, destination: :library_top, reveal?: false, rest_destination: :graveyard}}

      assert {:awaiting_input, :alice, %Prompt{kind: :choose_objects, options: %{min: 0, max: 1}},
              st1, _} =
               VM.run(state, op, %{controller_id: :alice})

      # Pick oid_c to put back on top of library; oid_a and oid_b go to graveyard; oid_d stays below oid_c.
      # D16: the batch's events ride the transition where the moves happened, i.e. the pause.
      {:awaiting_input, :alice, %Prompt{kind: :order_graveyard_cards} = order_prompt, st_order,
       evs} = Engine.handle_action(st1, :alice, {:respond, [oid_c]})

      # CR 404.3: oid_a and oid_b entered the graveyard at the same time.
      assert {:ok, st2, []} =
               Engine.handle_action(
                 st_order,
                 :alice,
                 {:respond, order_prompt.id, order_prompt.options.cards}
               )

      assert Zones.ids(st2, {:library, :alice}) == [oid_c, oid_d]
      assert length(Zones.ids(st2, {:graveyard, :alice})) == 2
      # D16: Emits typed %Events.LibraryTopPut{} event (non-reversible per CR 734.1).
      assert Enum.any?(
               evs,
               &match?(%Events.LibraryTopPut{player_id: :alice, object_ids: [^oid_c]}, &1)
             )

      assert Events.non_reversible?([
               %Events.LibraryTopPut{player_id: :alice, object_ids: [oid_c]}
             ])

      # D13: Card kept on top of library is NOT revealed to Bob.
      bob_view = Projection.for_player(st2, :bob)
      assert bob_view.players.alice.library == %{count: 2}
    end
  end

  describe "CR 614.1c / CR 614.12a: {:enters_tapped_and_choose, :color}" do
    test "tapped-and-choose replacement enters tapped and prompts choose_color atomically", %{
      library: library
    } do
      {:ok, abilities} =
        Templates.compile(
          "#{Preme.TestText.line!(:choose_land_color)}\n{T}: Add one mana of the chosen color.",
          %{name: "Uncharted Haven", supertypes: [], types: [:land]},
          library
        )

      haven = synthetic_permanent("Uncharted Haven", [:land], abilities: abilities)
      state = base_state()
      {hand_oid, state} = add_card_to_zone(state, haven, :alice, {:hand, :alice})

      assert {:awaiting_input, :alice, %Prompt{kind: :choose_color}, st1, _} =
               Engine.handle_action(state, :alice, {:play_land, hand_oid})

      assert {:ok, st2, _} = Engine.handle_action(st1, :alice, {:respond, :blue})
      [bf_oid] = Zones.ids(st2, :battlefield)
      assert st2.objects[bf_oid].tapped? == true
      assert st2.objects[bf_oid].choices == %{color: :blue}
    end
  end

  describe "Batch 14 audit fixes (CR 104.3a, CR 601.2h, CR 118.3, D16, D18)" do
    test "Finding 1: :may_pay_cost skips conceded players in 3-player APNAP and drops vanished payment events" do
      state =
        base_state(
          turn_order: [:alice, :bob, :carol],
          active: :alice,
          players: %{
            alice: %{name: "Alice", life: 20},
            bob: %{name: "Bob", life: 20},
            carol: %{name: "Carol", life: 20}
          }
        )

      demon = synthetic_permanent("Big Demon", [:creature], power: 6, toughness: 6)
      fodder = synthetic_permanent("Fodder", [:creature], power: 1, toughness: 1)

      {demon_oid, state} = add_card_to_zone(state, demon, :alice, :battlefield)
      {bob_c, state} = add_card_to_zone(state, fodder, :bob, :battlefield)
      {_carol_c, state} = add_card_to_zone(state, fodder, :carol, :battlefield)

      op =
        {:may_pay_cost, :each_opponent,
         [{:sacrifice, {:and, [:permanent, {:type, :creature}]}, 1}],
         %{
           if_paid: {:seq, [{:tap, :self}, {:modify_counters, :add, :self, "+1/+1", 1}]},
           if_not_paid: nil,
           bind_players?: false
         }}

      ctx = %{controller_id: :alice, source_object_id: demon_oid}

      # Bob is prompted first; Carol concedes while Bob holds the prompt (CR 104.3a).
      assert {:awaiting_input, :bob, %Prompt{kind: :sacrifice_objects}, st1, _} =
               VM.run(state, op, ctx)

      assert {:awaiting_input, :bob, %Prompt{kind: :sacrifice_objects}, st1_after_concede, _} =
               Engine.handle_action(st1, :carol, :concede)

      assert st1_after_concede.players.carol.lost? == true

      # Bob responds: Carol is skipped cleanly (no deadlock prompt for conceded Carol).
      assert {:ok, st2, _} = Engine.handle_action(st1_after_concede, :bob, {:respond, [bob_c]})
      assert st2.pending_prompt == nil
      assert st2.objects[demon_oid].tapped? == true
      assert Map.get(st2.objects[demon_oid].counters, "+1/+1", 0) == 1

      # Now test Bob conceding while Carol holds the prompt after Bob chose to sacrifice:
      # Bob's deferred payment event is dropped and if_paid does not run if Carol declines.
      assert {:awaiting_input, :bob, %Prompt{kind: :sacrifice_objects}, st_a, _} =
               VM.run(state, op, ctx)

      assert {:awaiting_input, :carol, %Prompt{kind: :sacrifice_objects}, st_b, _} =
               Engine.handle_action(st_a, :bob, {:respond, [bob_c]})

      assert {:awaiting_input, :carol, %Prompt{kind: :sacrifice_objects}, st_c, _} =
               Engine.handle_action(st_b, :bob, :concede)

      assert {:ok, st_d, _} = Engine.handle_action(st_c, :carol, {:respond, []})
      assert st_d.objects[demon_oid].tapped? == false
      assert Map.get(st_d.objects[demon_oid].counters, "+1/+1", 0) == 0
    end

    test "Finding 2a: tap_objects executes before sacrifice_self so self taps and LKI records tapped?: true (CR 601.2h)" do
      ab = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [
          {:sacrifice, :self},
          {:tap_objects, {:and, [:permanent, {:subtype, "Elf"}, {:controller, :you}]}, 1}
        ],
        targets: [],
        effect: {:change_life, :gain, :controller, 1},
        source_zones: [:battlefield]
      }

      elf =
        synthetic_permanent("Self Tap Sac Elf", [:creature],
          subtypes: ["Elf"],
          power: 1,
          toughness: 1,
          abilities: [ab]
        )

      state = base_state()
      {elf_oid, state} = add_card_to_zone(state, elf, :alice, :battlefield)

      assert {:awaiting_input, :alice, %Prompt{kind: :pay_cost_objects, options: opts}, st1, _} =
               Stack.activate_ability(state, :alice, elf_oid, {:line, 1})

      assert elf_oid in opts.candidates

      assert {:ok, st2, evs} = Engine.handle_action(st1, :alice, {:respond, [elf_oid]})

      tap_idx = Enum.find_index(evs, &match?(%Events.TapPermanent{object_id: ^elf_oid}, &1))

      sac_idx =
        Enum.find_index(
          evs,
          &match?(%Events.MoveZone{object_id: ^elf_oid, reason: :sacrifice}, &1)
        )

      assert is_integer(tap_idx) and is_integer(sac_idx) and tap_idx < sac_idx
      assert st2.lki[elf_oid].tapped? == true
    end

    test "Finding 2b: initial_excluded_tap_oids excludes grantor permanent when {:tap_object, :grantor} is in cost (CR 118.3)" do
      state = base_state()

      grantor =
        synthetic_permanent("Grantor Elf", [:creature], subtypes: ["Elf"], power: 1, toughness: 1)

      {grantor_oid, state} = add_card_to_zone(state, grantor, :alice, :battlefield)

      granted_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        from_object_id: grantor_oid,
        cost: [
          {:tap_object, :grantor},
          {:tap_objects, {:and, [:permanent, {:subtype, "Elf"}, {:controller, :you}]}, 1}
        ],
        targets: [],
        effect: {:change_life, :gain, :controller, 1},
        source_zones: [:battlefield]
      }

      holder = synthetic_permanent("Holder", [:artifact], abilities: [granted_ab])
      {holder_oid, state} = add_card_to_zone(state, holder, :alice, :battlefield)

      # Only grantor_oid is an Elf -> unpayable because grantor_oid cannot double-pay both tap costs.
      assert {:error, :unpayable_cost} =
               Stack.activate_ability(state, :alice, holder_oid, {:line, 1})

      # Adding a second Elf makes it payable, and grantor_oid is excluded from tap_objects candidates.
      other_elf =
        synthetic_permanent("Other Elf", [:creature], subtypes: ["Elf"], power: 1, toughness: 1)

      {other_oid, state} = add_card_to_zone(state, other_elf, :alice, :battlefield)

      assert {:awaiting_input, :alice, %Prompt{kind: :pay_cost_objects, options: opts}, _st1, _} =
               Stack.activate_ability(state, :alice, holder_oid, {:line, 1})

      assert opts.candidates == [other_oid]
      refute grantor_oid in opts.candidates
    end

    test "Finding 3: Validator rejects duplicate tap_objects, sacrifice, and tap_object grantor costs (CR 118.3)" do
      elf_pred = {:and, [:permanent, {:subtype, "Elf"}, {:controller, :you}]}

      dup_tap_objs = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [{:tap_objects, elf_pred, 2}, {:tap_objects, elf_pred, 2}],
        targets: [],
        effect: {:change_life, :gain, :controller, 1},
        source_zones: [:battlefield]
      }

      assert {:error, {:duplicate_tap_objects_cost, _}} = Validator.validate_ability(dup_tap_objs)

      dup_sac_objs = %{
        dup_tap_objs
        | cost: [{:sacrifice, elf_pred, 1}, {:sacrifice, elf_pred, 1}]
      }

      assert {:error, {:duplicate_sacrifice_cost, _}} = Validator.validate_ability(dup_sac_objs)

      dup_grantor = %{dup_tap_objs | cost: [{:tap_object, :grantor}, {:tap_object, :grantor}]}

      assert {:error, {:duplicate_tap_grantor_cost, _}} =
               Validator.validate_ability(dup_grantor, allow_grantor?: true)
    end

    test "Finding 5: Matcher rejects ungrammatical 'discard an card' and '{X}' in non-reflexive may_pay_cost",
         %{
           library: library
         } do
      assert {:unsupported, _} =
               Templates.compile(
                 "You may discard an card. If you do, draw a card.",
                 %{name: "Bad Grammar Spell", supertypes: [], types: [:sorcery]},
                 library
               )

      assert {:unsupported, _} =
               Templates.compile(
                 "You may pay {X}. If you do, draw a card.",
                 %{name: "Bad X Spell", supertypes: [], types: [:sorcery]},
                 library
               )
    end
  end
end
