defmodule Preme.BatchTMechanicsTest do
  @moduledoc """
  Fresh unit tests covering Batch T (Format Wave 1, all 16 building blocks) and
  the five Item-4 engine fixes:
  multi-face layouts (Adventure, Modal DFC, Split) with per-face CardLoader
  derivation and PlayLand/prospective propagation; multi-blocking combat &
  CR 510.1d/510.1e damage assignment; look-top-library `:top_any_order` /
  `:bottom_any_order` / `max: 0`; cost helpers (Convoke, Improvise, Delve) and
  early next-spell continuous effect claiming; Buyback and Dash; Morph, Megamorph,
  Disguise, face-down visibility/reveal (CR 708.5/708.9); Madness exile replacement
  and CR 400.7k graveyard links; Suspend, Foretell (CR 406.3a / 702.143f), and Plot;
  World rule SBA 704.5k; negative-X floor (CR 107.1b); `"it"` after named
  `:triggering_object` (CR 608.2c); GameState `:safe` serialization; and
  Template library registration.
  """
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.CardLoader
  alias Preme.Characteristics
  alias Preme.ContinuousEffect
  alias Preme.CostSolver
  alias Preme.Engine
  alias Preme.Events
  alias Preme.GameState
  alias Preme.ManaCost
  alias Preme.Projection
  alias Preme.SBA
  alias Preme.SpecialActions
  alias Preme.Templates
  alias Preme.Templates.Matcher
  alias Preme.Templates.Normalizer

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

  defp tap_basic_land(state, pid, oid) do
    ab_id = hd(Characteristics.get!(state, oid).abilities).id

    case Engine.handle_action(state, pid, {:activate_mana_ability, oid, ab_id}) do
      {:ok, next_state, _} -> next_state
      {:awaiting_input, ^pid, _prompt, next_state, _} -> next_state
    end
  end

  defp synthetic_card(name, opts) do
    mc = Keyword.get(opts, :mana_cost, %{})
    mv = Keyword.get(opts, :mana_value, if(is_map(mc), do: ManaCost.mana_value(mc), else: 0))

    %CardDefinition{
      oracle_id: "batch-t-#{name}",
      name: name,
      layout: Keyword.get(opts, :layout, "normal"),
      mana_cost: mc,
      mana_value: mv,
      colors: Keyword.get(opts, :colors, []),
      supertypes: Keyword.get(opts, :supertypes, []),
      types: Keyword.get(opts, :types, [:creature]),
      subtypes: Keyword.get(opts, :subtypes, []),
      power: Keyword.get(opts, :power, 2),
      toughness: Keyword.get(opts, :toughness, 2),
      loyalty: Keyword.get(opts, :loyalty, nil),
      station_pt: Keyword.get(opts, :station_pt, nil),
      abilities: Keyword.get(opts, :abilities, []),
      faces: Keyword.get(opts, :faces, []),
      supported?: true
    }
  end

  defp forest_card do
    synthetic_card("Forest",
      supertypes: [:basic],
      types: [:land],
      subtypes: ["Forest"],
      mana_cost: nil,
      mana_value: 0,
      power: nil,
      toughness: nil
    )
  end

  defp island_card do
    synthetic_card("Island",
      supertypes: [:basic],
      types: [:land],
      subtypes: ["Island"],
      mana_cost: nil,
      mana_value: 0,
      power: nil,
      toughness: nil
    )
  end

  defp mountain_card do
    synthetic_card("Mountain",
      supertypes: [:basic],
      types: [:land],
      subtypes: ["Mountain"],
      mana_cost: nil,
      mana_value: 0,
      power: nil,
      toughness: nil
    )
  end

  defp pass_until_stack_empty(state) do
    view = Projection.omniscient(state)

    if view.stack == [] or view.status == :finished do
      state
    else
      pid = view.priority_player_id
      {:ok, next_state, _events} = Engine.handle_action(state, pid, :pass_priority)
      pass_until_stack_empty(next_state)
    end
  end

  describe "Blocks 1-3: Multi-face layouts (Adventure, Modal DFC, Split)" do
    test "CardLoader derives per-face mana_value and colors when Scryfall face fields are nil" do
      raw_split = %{
        "oracle_id" => "split-test-oid",
        "name" => "Spite // Malice",
        "layout" => "split",
        "cmc" => 8.0,
        "colors" => ["U", "B"],
        "card_faces" => [
          %{
            "name" => "Spite",
            "mana_cost" => "{3}{U}",
            "cmc" => nil,
            "colors" => nil,
            "type_line" => "Instant",
            "oracle_text" => ""
          },
          %{
            "name" => "Malice",
            "mana_cost" => "{3}{B}",
            "cmc" => nil,
            "colors" => nil,
            "type_line" => "Instant",
            "oracle_text" => ""
          }
        ]
      }

      defn = CardLoader.parse_card(raw_split)
      assert defn.supported? == true
      [f1, f2] = defn.faces
      assert f1.mana_value == 4
      assert f1.colors == [:blue]
      assert f2.mana_value == 4
      assert f2.colors == [:black]

      {off_base, off_names} = CardDefinition.effective_base(defn, {:hand, :alice}, 1)
      assert off_names == ["Spite", "Malice"]
      assert off_base.mana_value == 8
      assert off_base.colors == [:blue, :black]

      {stack_f2, stack_names} = CardDefinition.effective_base(defn, :stack, 2)
      assert stack_f2.name == "Malice"
      assert stack_names == nil
      assert stack_f2.mana_value == 4
      assert stack_f2.colors == [:black]
    end

    test "Modal DFC playing back-face land propagates active_face: 2 into PlayLand and prospective" do
      front =
        synthetic_card("Test Spell Front",
          types: [:instant],
          mana_cost: %{B: 2},
          mana_value: 2,
          colors: [:black],
          power: nil,
          toughness: nil
        )

      back =
        synthetic_card("Test Land Back",
          types: [:land],
          mana_cost: nil,
          mana_value: 0,
          colors: [],
          power: nil,
          toughness: nil,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :replacement,
              event: :enters_battlefield,
              applies_to: :self,
              replace_with: :enters_tapped
            }
          ]
        )

      mdfc =
        synthetic_card("Test Spell Front // Test Land Back",
          layout: "modal_dfc",
          types: [:instant],
          mana_cost: %{B: 2},
          mana_value: 2,
          colors: [:black],
          power: nil,
          toughness: nil,
          faces: [front, back]
        )

      {state, labels} = base_state(hand: [entry(:mdfc, mdfc)])
      oid = oid_for(state, labels, :mdfc)

      # Off-stack sees face 1 (Instant)
      assert Characteristics.get!(state, oid).types == [:instant]

      # Playing face 2 as a land enters the battlefield tapped as Test Land Back (verifies
      # PlayLand.active_face -> MoveZone.active_face -> prospective ETB replacement propagation)
      {:ok, state, _} = Engine.handle_action(state, :alice, {:play_land, oid, %{face: 2}})
      bf_oid = oid_for(state, labels, :mdfc)
      bf_obj = Projection.omniscient(state).objects[bf_oid]
      assert bf_obj.zone == :battlefield
      assert bf_obj.name == "Test Land Back"
      assert bf_obj.tapped? == true
    end

    test "Split card refuses Fuse casting (face: [1, 2])" do
      half1 =
        synthetic_card("Half One",
          types: [:sorcery],
          mana_cost: %{R: 1},
          colors: [:red],
          power: nil,
          toughness: nil,
          abilities: [%{id: {:line, 1}, line: 1, kind: :spell, effect: [{:gain_life, :you, 1}]}]
        )

      half2 =
        synthetic_card("Half Two",
          types: [:sorcery],
          mana_cost: %{W: 1},
          colors: [:white],
          power: nil,
          toughness: nil,
          abilities: [%{id: {:line, 1}, line: 1, kind: :spell, effect: [{:gain_life, :you, 2}]}]
        )

      split =
        synthetic_card("Half One // Half Two",
          layout: "split",
          types: [:sorcery],
          mana_cost: %{R: 1, W: 1},
          colors: [:white, :red],
          power: nil,
          toughness: nil,
          faces: [half1, half2]
        )

      {state, labels} = base_state(hand: [entry(:split, split)])
      oid = oid_for(state, labels, :split)

      assert {:error, :cannot_fuse} =
               Engine.handle_action(state, :alice, {:cast_spell, oid, %{face: [1, 2]}})
    end
  end

  describe "Blocks 4-5: Multi-blocking combat and Look-top-library" do
    test "creature with can_block_additional_creatures blocks two attackers and assigns CR 510.1d damage" do
      multi_blocker =
        synthetic_card("Twin Guard",
          power: 4,
          toughness: 5,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :static,
              filter: :self,
              modifications: [{:rule, {:block_additional, 1}}]
            }
          ]
        )

      attacker_a = synthetic_card("Attacker A", power: 2, toughness: 2)
      attacker_b = synthetic_card("Attacker B", power: 2, toughness: 2)

      {state, labels} =
        base_state(
          [battlefield: [entry(:a1, attacker_a), entry(:a2, attacker_b)]],
          [battlefield: [entry(:blk, multi_blocker)]],
          %{step: :beginning_of_combat}
        )

      a1 = oid_for(state, labels, :a1)
      a2 = oid_for(state, labels, :a2)
      blk = oid_for(state, labels, :blk)

      {:ok, state, _} = Engine.handle_action(state, :alice, :pass_priority)

      {:awaiting_input, :alice, atk_prompt, state, _} =
        Engine.handle_action(state, :bob, :pass_priority)

      assert atk_prompt.kind == :declare_attackers

      {:ok, state, _} =
        Engine.handle_action(
          state,
          :alice,
          {:respond, atk_prompt.id, %{a1 => {:player, :bob}, a2 => {:player, :bob}}}
        )

      {:ok, state, _} = Engine.handle_action(state, :alice, :pass_priority)

      {:awaiting_input, :bob, blk_prompt, state, _} =
        Engine.handle_action(state, :bob, :pass_priority)

      assert blk_prompt.kind == :declare_blockers

      # Bob blocks BOTH attackers with the single multi-blocker
      {:ok, state, _} =
        Engine.handle_action(state, :bob, {:respond, blk_prompt.id, %{blk => [a1, a2]}})

      {:ok, state, _} = Engine.handle_action(state, :alice, :pass_priority)

      {:awaiting_input, :bob, dmg_prompt, state, _} =
        Engine.handle_action(state, :bob, :pass_priority)

      assert dmg_prompt.kind == :assign_combat_damage

      # Bob splits 4 power as 2 to a1 and 2 to a2, killing both attackers
      {:awaiting_input, :alice, %Preme.Prompt{kind: :order_graveyard_cards} = order_pr, state,
       _evs} =
        Engine.handle_action(
          state,
          :bob,
          {:respond, dmg_prompt.id, %{blk => %{a1 => 2, a2 => 2}}}
        )

      # CR 404.3: both attackers entered Alice's graveyard at the same time.
      assert {:ok, state, _evs} =
               Engine.handle_action(
                 state,
                 :alice,
                 {:respond, order_pr.id, order_pr.options.cards}
               )

      view = Projection.omniscient(state)
      assert view.objects[oid_for(state, labels, :a1)].zone == :graveyard
      assert view.objects[oid_for(state, labels, :a2)].zone == :graveyard
      assert view.objects[oid_for(state, labels, :blk)].zone == :battlefield
    end

    test "look_top_library with max: 0 and :top_any_order emits LibraryTopPut without leaking to opponent" do
      reorder_spell =
        synthetic_card("Top Reorder",
          types: [:sorcery],
          mana_cost: %{},
          power: nil,
          toughness: nil,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :spell,
              effect:
                {:look_top_and_pick, :controller, 2, :any,
                 %{
                   max: 0,
                   reveal?: false,
                   destination: :hand,
                   rest_destination: :top_any_order
                 }}
            }
          ]
        )

      c1 = synthetic_card("Card One", power: 1, toughness: 1)
      c2 = synthetic_card("Card Two", power: 2, toughness: 2)

      {state, labels} =
        base_state(
          hand: [entry(:spell, reorder_spell)],
          library: [entry(:c1, c1), entry(:c2, c2)]
        )

      spell_oid = oid_for(state, labels, :spell)
      c1_oid = oid_for(state, labels, :c1)
      c2_oid = oid_for(state, labels, :c2)

      {:ok, state, _} = Engine.handle_action(state, :alice, {:cast_spell, spell_oid})
      {:ok, state, _} = Engine.handle_action(state, :alice, :pass_priority)

      {:awaiting_input, :alice, prompt, state, _} =
        Engine.handle_action(state, :bob, :pass_priority)

      assert prompt.kind == :order_library_cards

      {:ok, state_after, events} =
        Engine.handle_action(state, :alice, {:respond, prompt.id, [c2_oid, c1_oid]})

      assert Enum.any?(events, &match?(%Events.LibraryTopPut{}, &1))
      assert hd(Projection.omniscient(state_after).players.alice.library) == c2_oid

      # D13: Bob's projection and projected events must not leak the reordered library card names
      bob_evs = Projection.filter_events(events, state, state_after, :bob)
      bob_dump = inspect(bob_evs) <> inspect(Projection.for_player(state_after, :bob))
      refute String.contains?(bob_dump, "Card One")
      refute String.contains?(bob_dump, "Card Two")
    end
  end

  describe "Blocks 6-8: Cost helpers (Convoke, Improvise, Delve) & Finding #1 early claim" do
    test "CostSolver validates convoke color match, improvise artifact tap, and delve exile" do
      # Green creature pays {G}, 1 artifact pays {1}, 1 delve exile pays {1}, leaving {1} paid by {G}
      assert {:ok, %{generic: 1}} =
               CostSolver.validate_cost_helpers(
                 %{generic: 3, G: 1},
                 [[:green]],
                 1,
                 1,
                 %{G: 1}
               )

      # Non-matching color creature cannot pay {W} via convoke
      assert {:error, :invalid_cost_helper_payment} =
               CostSolver.validate_cost_helpers(
                 %{W: 1},
                 [[:green]],
                 0,
                 0,
                 %{}
               )
    end

    test "unclaimed next_spell_has_convoke binds before :pay_mana and rolls back cleanly on :cancel" do
      spell = synthetic_card("Big Beast", mana_cost: %{generic: 1, G: 1}, colors: [:green])
      helper = synthetic_card("Helper Elf", colors: [:green])

      {state, labels} =
        base_state(
          hand: [entry(:spell, spell)],
          battlefield: [entry(:elf, helper), entry(:f1, forest_card())]
        )

      {ce_id, state} = GameState.allocate_effect_id(state)
      {ts, state} = GameState.allocate_timestamp(state)

      ce = %ContinuousEffect{
        id: ce_id,
        source_object_id: oid_for(state, labels, :elf),
        controller_id: :alice,
        timestamp: ts,
        duration: :until_end_of_turn,
        unclaimed_next_spell_filter: :any,
        modifications: [{:layer6, {:grant_keyword, :convoke}}]
      }

      state = %{state | continuous_effects: [ce]}
      spell_oid = oid_for(state, labels, :spell)
      elf_oid = oid_for(state, labels, :elf)

      {:awaiting_input, :alice, prompt, state_paying, _} =
        Engine.handle_action(state, :alice, {:cast_spell, spell_oid})

      assert prompt.kind == :pay_mana
      assert prompt.options.has_convoke? == true

      # Cancel restores unclaimed continuous effect cleanly (CR 734.1)
      {:ok, rolled_back, _} =
        Engine.handle_action(state_paying, :alice, {:respond, prompt.id, :cancel})

      [rb_ce] = rolled_back.continuous_effects
      assert rb_ce.unclaimed_next_spell_filter == :any
      assert is_nil(rb_ce.affected_object_ids)

      # Cast again and actually pay using convoke + forest
      {:awaiting_input, :alice, prompt2, state_paying2, _} =
        Engine.handle_action(rolled_back, :alice, {:cast_spell, spell_oid})

      f1_oid = oid_for(state_paying2, labels, :f1)
      state_mana = tap_basic_land(state_paying2, :alice, f1_oid)

      {:ok, state_cast, _} =
        Engine.handle_action(
          state_mana,
          :alice,
          {:respond, prompt2.id, %{pay: %{G: 1}, convoke: [elf_oid]}}
        )

      assert Projection.omniscient(state_cast).objects[elf_oid].tapped? == true
    end
  end

  describe "Blocks 9-10: Buyback and Dash" do
    test "Buyback returns resolving spell to owner's hand when buyback cost is paid" do
      bb_spell =
        synthetic_card("Buyback Life",
          types: [:instant],
          mana_cost: %{},
          power: nil,
          toughness: nil,
          abilities: [
            %{id: {:line, 1}, line: 1, kind: :buyback, cost: [{:mana, %{generic: 1}}]},
            %{
              id: {:line, 2},
              line: 2,
              kind: :spell,
              effect: {:change_life, :gain, :controller, 2}
            }
          ]
        )

      {state, labels} =
        base_state(
          hand: [entry(:bb, bb_spell)],
          battlefield: [entry(:i1, island_card())]
        )

      bb_oid = oid_for(state, labels, :bb)
      i1_oid = oid_for(state, labels, :i1)

      {:awaiting_input, :alice, prompt, state, _} =
        Engine.handle_action(state, :alice, {:cast_spell, bb_oid, %{extra: [:buyback]}})

      assert prompt.kind == :pay_mana
      state = tap_basic_land(state, :alice, i1_oid)

      {:ok, state, _} =
        Engine.handle_action(state, :alice, {:respond, prompt.id, %{pay: %{U: 1}}})

      state = pass_until_stack_empty(state)

      view = Projection.omniscient(state)
      assert view.players.alice.life == 22
      assert view.objects[oid_for(state, labels, :bb)].zone == :hand
    end

    test "Dash grants haste and returns permanent to hand at beginning of next end step" do
      dasher =
        synthetic_card("Swift Dasher",
          mana_cost: %{generic: 2, R: 1},
          colors: [:red],
          abilities: [%{id: {:line, 1}, line: 1, kind: :dash, cost: %{R: 1}}]
        )

      {state, labels} =
        base_state(
          hand: [entry(:dasher, dasher)],
          battlefield: [entry(:m1, mountain_card())]
        )

      d_oid = oid_for(state, labels, :dasher)
      m1_oid = oid_for(state, labels, :m1)

      {:awaiting_input, :alice, prompt, state, _} =
        Engine.handle_action(state, :alice, {:cast_spell, d_oid, %{using: :dash}})

      state = tap_basic_land(state, :alice, m1_oid)

      {:ok, state, _} =
        Engine.handle_action(state, :alice, {:respond, prompt.id, %{pay: %{R: 1}}})

      state = pass_until_stack_empty(state)

      bf_oid = oid_for(state, labels, :dasher)
      assert :haste in Characteristics.get!(state, bf_oid).keywords
      assert Enum.any?(state.delayed_triggers, &(&1.event == {:step_begins, :end_step}))
    end
  end

  describe "Blocks 11-12: Morph, Megamorph, Disguise & D13 visibility" do
    test "Megamorph turns face up without using stack, places +1/+1 counter, and Disguise grants Ward {2}" do
      mega =
        synthetic_card("Mega Test",
          mana_cost: %{U: 2},
          colors: [:blue],
          power: 1,
          toughness: 1,
          abilities: [
            %{id: {:line, 1}, line: 1, kind: :morph, cost: [{:mana, %{U: 1}}], megamorph?: true}
          ]
        )

      disg =
        synthetic_card("Disguise Test",
          mana_cost: %{W: 2},
          colors: [:white],
          power: 3,
          toughness: 3,
          abilities: [
            %{id: {:line, 1}, line: 1, kind: :disguise, cost: [{:mana, %{W: 1}}]}
          ]
        )

      {state, labels} =
        base_state(
          battlefield: [
            entry(:mega, mega, %{face_down?: true, face_down_kind: :megamorph}),
            entry(:disg, disg, %{face_down?: true, face_down_kind: :disguise}),
            entry(:i1, island_card())
          ]
        )

      mega_oid = oid_for(state, labels, :mega)
      disg_oid = oid_for(state, labels, :disg)
      i1_oid = oid_for(state, labels, :i1)

      # Ensure face_down? and face_down_kind are set on battlefield permanents
      state = %{
        state
        | objects:
            state.objects
            |> update_in([mega_oid], fn o ->
              %{o | face_down?: true, meta: %{o.meta | face_down_kind: :megamorph}}
            end)
            |> update_in([disg_oid], fn o ->
              %{o | face_down?: true, meta: %{o.meta | face_down_kind: :disguise}}
            end)
      }

      # Controller-only visibility (CR 708.5) and Disguise Ward {2}
      assert Projection.visible_to(state, mega_oid) == [:alice]
      assert {:ward, [{:mana, %{generic: 2}}]} in Characteristics.get!(state, disg_oid).keywords

      # Turn megamorph face up via special action
      {:awaiting_input, :alice, prompt, state, _} =
        Engine.handle_action(state, :alice, {:special_action, mega_oid, :turn_face_up})

      # Prompt message has no snake_case identifiers
      refute String.contains?(prompt.message, "turn_face_up")

      state = tap_basic_land(state, :alice, i1_oid)

      {:ok, state, _} =
        Engine.handle_action(state, :alice, {:respond, prompt.id, %{pay: %{U: 1}}})

      view = Projection.omniscient(state)
      assert view.priority_player_id == :alice
      assert view.stack == []
      assert view.objects[mega_oid].face_down? == false
      assert view.objects[mega_oid].counters["+1/+1"] == 1
      assert view.objects[mega_oid].power == 2
      assert view.objects[mega_oid].toughness == 2
    end
  end

  describe "Blocks 13-16: Madness, Suspend, Foretell, Plot" do
    test "Foretell exiles face down with blank CR 406.3a chars, owner-only projection, and CR 702.143f concede reveal" do
      foreteller =
        synthetic_card("Foretell Bird",
          mana_cost: %{generic: 3, U: 1},
          colors: [:blue],
          power: 3,
          toughness: 3,
          abilities: [%{id: {:line, 1}, line: 1, kind: :foretell, cost: %{generic: 1, U: 1}}]
        )

      {state, labels} =
        base_state(
          hand: [entry(:bird, foreteller)],
          battlefield: [entry(:i1, island_card()), entry(:i2, island_card())]
        )

      bird_oid = oid_for(state, labels, :bird)
      i1 = oid_for(state, labels, :i1)
      i2 = oid_for(state, labels, :i2)

      {:awaiting_input, :alice, prompt, state, _} =
        Engine.handle_action(state, :alice, {:special_action, bird_oid, :foretell})

      state = tap_basic_land(state, :alice, i1)
      state = tap_basic_land(state, :alice, i2)

      {:ok, state, _} =
        Engine.handle_action(state, :alice, {:respond, prompt.id, %{pay: %{U: 2}}})

      ex_oid = oid_for(state, labels, :bird)
      # CR 406.3a: Game-state characteristics are blank
      assert Characteristics.get!(state, ex_oid).name == ""
      assert Characteristics.get!(state, ex_oid).types == []

      # D13 / CR 702.143a: Owner sees face-up name in projection; opponent sees nil
      alice_ex = Enum.find(Projection.for_player(state, :alice).exile, &(&1.object_id == ex_oid))
      bob_ex = Enum.find(Projection.for_player(state, :bob).exile, &(&1.object_id == ex_oid))
      assert alice_ex.name == "Foretell Bird"
      assert bob_ex.name == nil
      assert Projection.visible_to(state, ex_oid) == [:alice]

      # CR 702.143f: Conceding reveals the foretold card to all players
      bird_eid = labels[:bird]
      {:ok, _ended, events} = Engine.handle_action(state, :alice, :concede)
      assert Enum.any?(events, &match?(%Events.CardsShown{entity_ids: [^bird_eid]}, &1))
    end

    test "Plot and Suspend special actions exile from hand with expected tracking fields" do
      plotter =
        synthetic_card("Plot Bear",
          mana_cost: %{generic: 2, G: 1},
          colors: [:green],
          abilities: [%{id: {:line, 1}, line: 1, kind: :plot, cost: %{G: 1}}]
        )

      suspender =
        synthetic_card("Suspend Spell",
          mana_cost: nil,
          mana_value: 0,
          types: [:sorcery],
          power: nil,
          toughness: nil,
          abilities: [
            %{id: {:line, 1}, line: 1, kind: :suspend, count: 2, cost: %{U: 1}},
            %{
              id: {:line, 2},
              line: 2,
              kind: :spell,
              effect: {:change_life, :gain, :controller, 3}
            }
          ]
        )

      {state, labels} =
        base_state(
          hand: [entry(:plot, plotter), entry(:susp, suspender)],
          battlefield: [entry(:f1, forest_card()), entry(:i1, island_card())]
        )

      plot_oid = oid_for(state, labels, :plot)
      susp_oid = oid_for(state, labels, :susp)
      f1 = oid_for(state, labels, :f1)
      i1 = oid_for(state, labels, :i1)

      {:awaiting_input, :alice, p1, state, _} =
        Engine.handle_action(state, :alice, {:special_action, plot_oid, :plot})

      state = tap_basic_land(state, :alice, f1)
      {:ok, state, _} = Engine.handle_action(state, :alice, {:respond, p1.id, %{pay: %{G: 1}}})
      plot_ex_oid = oid_for(state, labels, :plot)
      assert state.objects[plot_ex_oid].meta.plotted_turn == state.turn_number

      {:awaiting_input, :alice, p2, state, _} =
        Engine.handle_action(state, :alice, {:special_action, susp_oid, :suspend})

      state = tap_basic_land(state, :alice, i1)
      {:ok, state, _} = Engine.handle_action(state, :alice, {:respond, p2.id, %{pay: %{U: 1}}})
      susp_ex_oid = oid_for(state, labels, :susp)
      assert Characteristics.suspended?(state, susp_ex_oid) == true
      assert state.objects[susp_ex_oid].counters["time"] == 2
    end

    test "SpecialActions exposes candidate_special_actions/3 for foretell, plot, suspend, turn_face_up" do
      foreteller =
        synthetic_card("Candidate Foretell",
          mana_cost: %{U: 2},
          abilities: [%{id: {:line, 1}, line: 1, kind: :foretell, cost: %{U: 1}}]
        )

      plotter =
        synthetic_card("Candidate Plot",
          mana_cost: %{G: 2},
          abilities: [%{id: {:line, 1}, line: 1, kind: :plot, cost: %{G: 1}}]
        )

      suspender =
        synthetic_card("Candidate Suspend",
          mana_cost: %{R: 2},
          abilities: [%{id: {:line, 1}, line: 1, kind: :suspend, count: 2, cost: %{R: 1}}]
        )

      morpher =
        synthetic_card("Candidate Morph",
          mana_cost: %{W: 2},
          abilities: [%{id: {:line, 1}, line: 1, kind: :morph, cost: [{:mana, %{W: 1}}]}]
        )

      {state, labels} =
        base_state(
          hand: [entry(:f, foreteller), entry(:p, plotter), entry(:s, suspender)],
          battlefield: [entry(:m, morpher, %{face_down?: true, face_down_kind: :morph})]
        )

      f_oid = oid_for(state, labels, :f)
      p_oid = oid_for(state, labels, :p)
      s_oid = oid_for(state, labels, :s)
      m_oid = oid_for(state, labels, :m)

      state = %{
        state
        | objects:
            Map.update!(state.objects, m_oid, fn o ->
              %{o | face_down?: true, meta: %{o.meta | face_down_kind: :morph}}
            end)
      }

      snapshot = Characteristics.snapshot(state)
      actions = SpecialActions.candidate_special_actions(state, :alice, snapshot)
      assert {:special_action, f_oid, :foretell, %{}} in actions
      assert {:special_action, p_oid, :plot, %{}} in actions
      assert {:special_action, s_oid, :suspend, %{}} in actions
      assert {:special_action, m_oid, :turn_face_up, %{using: :morph}} in actions
    end

    test "Adventure casting exiles on adventure and permits casting creature face from exile" do
      creature_face =
        synthetic_card("Questing Beastling",
          types: [:creature],
          subtypes: ["Beast"],
          mana_cost: %{G: 1},
          mana_value: 1,
          colors: [:green],
          power: 2,
          toughness: 2
        )

      adv_face =
        synthetic_card("Quick Boon",
          types: [:sorcery],
          subtypes: ["Adventure"],
          mana_cost: %{},
          mana_value: 0,
          colors: [],
          power: nil,
          toughness: nil,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :spell,
              effect: {:change_life, :gain, :controller, 2}
            }
          ]
        )

      adv_card =
        synthetic_card("Questing Beastling // Quick Boon",
          layout: "adventure",
          types: [:creature],
          subtypes: ["Beast"],
          mana_cost: %{G: 1},
          mana_value: 1,
          colors: [:green],
          power: 2,
          toughness: 2,
          faces: [creature_face, adv_face]
        )

      {state, labels} =
        base_state(
          hand: [entry(:adv, adv_card)],
          battlefield: [entry(:f1, forest_card())]
        )

      adv_oid = oid_for(state, labels, :adv)
      f1_oid = oid_for(state, labels, :f1)

      # Cast face 2 (Adventure) -> resolves, gains 2 life, and exiles on adventure
      {:ok, state, _} = Engine.handle_action(state, :alice, {:cast_spell, adv_oid, %{face: 2}})
      state = pass_until_stack_empty(state)

      assert Projection.omniscient(state).players.alice.life == 22
      ex_oid = oid_for(state, labels, :adv)
      assert state.objects[ex_oid].zone == :exile
      assert state.objects[ex_oid].meta.on_adventure_for == :alice

      # Cast face 1 (Creature) from exile using the adventure permission
      {:awaiting_input, :alice, prompt, state, _} =
        Engine.handle_action(state, :alice, {:cast_spell, ex_oid, %{face: 1}})

      state = tap_basic_land(state, :alice, f1_oid)

      {:ok, state, _} =
        Engine.handle_action(state, :alice, {:respond, prompt.id, %{pay: %{G: 1}}})

      state = pass_until_stack_empty(state)
      bf_oid = oid_for(state, labels, :adv)
      assert state.objects[bf_oid].zone == :battlefield
      assert Characteristics.get!(state, bf_oid).name == "Questing Beastling"
    end

    test "Madness exile replacement triggers cast-or-graveyard and records CR 400.7k link" do
      mad_card =
        synthetic_card("Madness Imp",
          mana_cost: %{generic: 2, B: 1},
          colors: [:black],
          abilities: [%{id: {:line, 1}, line: 1, kind: :madness, cost: [{:mana, %{}}]}]
        )

      discard_spell =
        synthetic_card("Self Discard",
          types: [:sorcery],
          mana_cost: %{},
          power: nil,
          toughness: nil,
          abilities: [
            %{id: {:line, 1}, line: 1, kind: :spell, effect: {:discard_cards, :controller, 1}}
          ]
        )

      {state, labels} =
        base_state(hand: [entry(:mad, mad_card), entry(:disc, discard_spell)])

      disc_oid = oid_for(state, labels, :disc)
      mad_oid = oid_for(state, labels, :mad)

      {:ok, state, _} = Engine.handle_action(state, :alice, {:cast_spell, disc_oid})
      {:ok, state, _} = Engine.handle_action(state, :alice, :pass_priority)

      # Discard prompt selects mad_oid; madness exiles it and queues the madness trigger
      {:awaiting_input, :alice, disc_pr, state, _} =
        Engine.handle_action(state, :bob, :pass_priority)

      assert disc_pr.kind == :discard
      {:ok, state, _} = Engine.handle_action(state, :alice, {:respond, disc_pr.id, [mad_oid]})

      ex_oid = oid_for(state, labels, :mad)
      assert state.objects[ex_oid].zone == :exile
      assert length(Projection.omniscient(state).stack) == 1

      # Resolve the madness trigger and decline to cast -> moves to graveyard with 400.7k link
      {:ok, state, _} = Engine.handle_action(state, :alice, :pass_priority)

      {:awaiting_input, :alice, prompt, state, _} =
        Engine.handle_action(state, :bob, :pass_priority)

      assert prompt.kind == :choose_cast_from_exile
      {:ok, state, _} = Engine.handle_action(state, :alice, {:respond, prompt.id, :done})

      gy_oid = oid_for(state, labels, :mad)
      assert state.objects[gy_oid].zone == {:graveyard, :alice}
      assert state.turn_history.madness_graveyard_links[ex_oid] == gy_oid
      assert state.turn_history.madness_graveyard_links[mad_oid] == gy_oid
    end
  end

  describe "Item 4 fixes, GameState serialization, and Template library registration" do
    test "CR 704.5k World rule sends older World permanent to graveyard, or all if tied" do
      world_a =
        synthetic_card("World A",
          supertypes: [:world],
          types: [:enchantment],
          power: nil,
          toughness: nil
        )

      world_b =
        synthetic_card("World B",
          supertypes: [:world],
          types: [:enchantment],
          power: nil,
          toughness: nil
        )

      {state, labels} =
        base_state(
          [battlefield: [entry(:wa, world_a)]],
          battlefield: [entry(:wb, world_b)]
        )

      wa_oid = oid_for(state, labels, :wa)
      wb_oid = oid_for(state, labels, :wb)

      # Distinct timestamps: older (wa) dies, newer (wb) survives
      state_distinct = %{
        state
        | objects:
            state.objects
            |> update_in([wa_oid], &%{&1 | timestamp: 10})
            |> update_in([wb_oid], &%{&1 | timestamp: 20})
      }

      {:ok, after_distinct, _} =
        SBA.check_and_continue(state_distinct, [], {__MODULE__, :sba_done, nil})

      assert Projection.omniscient(after_distinct).objects[oid_for(after_distinct, labels, :wa)].zone ==
               :graveyard

      assert Projection.omniscient(after_distinct).objects[oid_for(after_distinct, labels, :wb)].zone ==
               :battlefield

      # Tied timestamps: both die simultaneously
      state_tied = %{
        state
        | objects:
            state.objects
            |> update_in([wa_oid], &%{&1 | timestamp: 15})
            |> update_in([wb_oid], &%{&1 | timestamp: 15})
      }

      {:ok, after_tied, _} = SBA.check_and_continue(state_tied, [], {__MODULE__, :sba_done, nil})

      assert Projection.omniscient(after_tied).objects[oid_for(after_tied, labels, :wa)].zone ==
               :graveyard

      assert Projection.omniscient(after_tied).objects[oid_for(after_tied, labels, :wb)].zone ==
               :graveyard
    end

    test "CR 107.1b negative-X floor and CR 608.2c pronoun after named triggering_object", %{
      library: library
    } do
      # CR 107.1b: "+X/+X until end of turn, where X is {SELF}'s power" emits min: 0
      [pump_ab] =
        Normalizer.normalize(
          "{T}: Target creature gets +X/+X until end of turn, where X is Test Pump's power.",
          %{name: "Test Pump", types: [:creature]}
        )

      {:ok, pump_ir, _meta} = Matcher.match(library, pump_ab)
      assert inspect(pump_ir) =~ "{:max, {:object_stat, :power, :self}, 0}"

      # CR 608.2c: "tap that creature and it doesn't untap" resolves "it" to :triggering_object
      [snake_ab] =
        Normalizer.normalize(
          "Whenever Test Snake deals combat damage to a creature, tap that creature and it doesn't untap during its controller's next untap step.",
          %{name: "Test Snake", types: [:creature]}
        )

      {:ok, snake_ir, _meta} = Matcher.match(library, snake_ab)

      assert {:seq,
              [
                {:tap, :triggering_object},
                {:skip_next_untap, :triggering_object, _}
              ]} = snake_ir.effect
    end

    test "GameState round-trip :safe serialization preserves Batch T fields" do
      foreteller =
        synthetic_card("Serialized Bird",
          mana_cost: %{U: 2},
          abilities: [%{id: {:line, 1}, line: 1, kind: :foretell, cost: %{U: 1}}]
        )

      {state, labels} = base_state(exile: [entry(:b, foreteller)])
      oid = oid_for(state, labels, :b)

      state = %{
        state
        | objects:
            Map.update!(state.objects, oid, fn obj ->
              %{
                obj
                | active_face: 2,
                  face_down?: true,
                  meta: %{
                    obj.meta
                    | face_down_kind: :foretold,
                      foretold_turn: 1,
                      foretold_cost: %{U: 1},
                      plotted_turn: 2,
                      on_adventure_for: :alice,
                      convoked_by: [99],
                      dashed?: true
                  }
              }
            end),
          turn_history: %{state.turn_history | madness_graveyard_links: %{10 => 20}}
      }

      bin = GameState.to_binary(state)
      {:ok, restored} = GameState.from_binary(bin)
      obj = restored.objects[oid]
      assert obj.active_face == 2
      assert obj.meta.face_down_kind == :foretold
      assert obj.meta.foretold_turn == 1
      assert obj.meta.foretold_cost == %{U: 1}
      assert obj.meta.plotted_turn == 2
      assert obj.meta.on_adventure_for == :alice
      assert obj.meta.convoked_by == [99]
      assert obj.meta.dashed? == true
      assert restored.turn_history.madness_graveyard_links == %{10 => 20}
    end

    test "Template library version is 0.54.0 with all Batch T keywords registered", %{
      library: library
    } do
      assert library.library_version == "0.54.0"

      for kw <- ["convoke", "improvise", "delve"] do
        assert Map.has_key?(library.keywords, kw)
      end

      ab_ids = MapSet.new(library.abilities, & &1.id)

      for ab <- [
            "buyback_ability",
            "dash_ability",
            "morph_ability",
            "megamorph_ability",
            "disguise_ability",
            "madness_ability",
            "suspend_ability",
            "foretell_ability",
            "plot_ability"
          ] do
        assert MapSet.member?(ab_ids, ab)
      end
    end
  end
end
