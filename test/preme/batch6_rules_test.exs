defmodule Preme.Batch6RulesTest do
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.CardStore
  alias Preme.Characteristics
  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.IR.Validator
  alias Preme.ModeSpec
  alias Preme.Oracle.Preflight
  alias Preme.Oracle.Runner
  alias Preme.Oracle.StepExecutor
  alias Preme.Projection
  alias Preme.Prompt
  alias Preme.Targeting
  alias Preme.TargetSpec
  alias Preme.Templates
  alias Preme.Templates.Loader
  alias Preme.Templates.Slots
  alias Preme.TurnHistory

  setup_all do
    {:ok, lib} = Loader.load()
    %{lib: lib}
  end

  defp compile_def!(name, attrs, lib) do
    text = Keyword.get(attrs, :text, "")
    supertypes = Keyword.get(attrs, :supertypes, [])
    types = Keyword.get(attrs, :types, [:creature])

    abilities =
      if text == "" do
        []
      else
        {:ok, abs} =
          Templates.compile(text, %{name: name, supertypes: supertypes, types: types}, lib)

        abs
      end

    %CardDefinition{
      oracle_id: "test-" <> String.downcase(String.replace(name, ~r/[^a-z0-9]+/i, "-")),
      name: name,
      layout: "normal",
      mana_cost: Keyword.get(attrs, :mana_cost, %{}),
      mana_value: Keyword.get(attrs, :mana_value, 0),
      supertypes: supertypes,
      types: types,
      subtypes: Keyword.get(attrs, :subtypes, []),
      colors: Keyword.get(attrs, :colors, []),
      power: Keyword.get(attrs, :power),
      toughness: Keyword.get(attrs, :toughness),
      loyalty: Keyword.get(attrs, :loyalty),
      oracle_text: text,
      stripped_text: text,
      abilities: abilities,
      supported?: true
    }
  end

  defp make_state(alice_zones, bob_zones, opts \\ []) do
    {:ok, state, labels} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: Keyword.get(opts, :active, :alice),
        step: Keyword.get(opts, :step, :precombat_main),
        seed: 42,
        players: %{
          alice:
            Map.merge(%{name: "alice", life: Keyword.get(opts, :alice_life, 20)}, alice_zones),
          bob: Map.merge(%{name: "bob", life: Keyword.get(opts, :bob_life, 20)}, bob_zones)
        }
      })

    {state, labels}
  end

  defp oid_of(state, labels, lbl) do
    view = Projection.omniscient(state)
    Map.fetch!(view.entity_to_object, Map.fetch!(labels, lbl))
  end

  describe "Ward, CR 601.2c (PIE finding #13), and multi-instance Prowess/Ward" do
    test "PIE #13: Ward collected at CR 601.2c survives payment-window departure and is discarded on :cancel",
         %{lib: lib} do
      # Bob controls a Ward {2} creature; Alice casts a {1} targeted spell.
      ward_creature =
        compile_def!(
          "Warded Bear",
          [types: [:creature], power: 2, toughness: 2, text: "Ward {2}"],
          lib
        )

      bolt =
        compile_def!(
          "Test Ping",
          [
            types: [:instant],
            mana_cost: %{generic: 1},
            mana_value: 1,
            text: "Test Ping deals 1 damage to target creature."
          ],
          lib
        )

      mana_land =
        compile_def!(
          "Test Island",
          [types: [:land], text: "{T}: Add {U}."],
          lib
        )

      {state, labels} =
        make_state(
          %{
            hand: [%{card_def: bolt, label: "bolt"}],
            battlefield: [%{card_def: mana_land, label: "land"}]
          },
          %{
            battlefield: [%{card_def: ward_creature, label: "warded"}]
          }
        )

      bolt_oid = oid_of(state, labels, "bolt")
      ward_oid = oid_of(state, labels, "warded")
      land_oid = oid_of(state, labels, "land")

      # Step 1: Cast -> :choose_targets -> choose warded -> enters :pay_mana (CR 601.2g).
      {:awaiting_input, :alice, %Prompt{kind: :choose_targets}, st1, _} =
        Engine.handle_action(state, :alice, {:cast_spell, bolt_oid})

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana} = pay_pr, st2, _} =
        Engine.handle_action(st1, :alice, {:respond, [{:object, ward_oid}]})

      # 1a: Cancelling at :pay_mana discards the deferred CR 601.2c ward trigger cleanly.
      {:ok, rolled_back, _} = Engine.handle_action(st2, :alice, {:respond, :cancel})
      assert rolled_back.pending_triggers == []
      assert Projection.omniscient(rolled_back).stack == []

      # 1b: Even if the warded permanent leaves the battlefield DURING CR 601.2g–h payment,
      # the snapshotted CR 601.2c ward trigger STILL queues at CR 601.2i and goes on the stack!
      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, st3, _} =
        Engine.handle_action(st2, :alice, {:activate_mana_ability, land_oid, {:line, 1}})

      {st3_removed, _} =
        EventPipeline.apply_event(st3, %Events.MoveZone{
          object_id: ward_oid,
          to: {:graveyard, :bob},
          controller_id: :bob,
          reason: :sacrifice,
          position: :top
        })

      assert Map.get(st3_removed.objects, ward_oid) == nil
      assert pay_pr.kind == :pay_mana

      {:ok, st4, _} = Engine.handle_action(st3_removed, :alice, {:respond, :auto_pay})
      view4 = Projection.omniscient(st4)
      # Stack has Ward trigger on top of Test Ping!
      assert length(view4.stack) == 2
      [top_oid, bottom_oid] = view4.stack
      assert get_in(view4.objects[top_oid], [:stack_data, :kind]) == :triggered_ability
      assert get_in(view4.objects[top_oid], [:stack_data, :source_name]) == "Warded Bear"
      assert get_in(view4.objects[bottom_oid], [:stack_data, :kind]) == :spell
    end

    test "CR 702.108b & CR 702.21a: Multiple instances of Prowess and Ward trigger separately", %{
      lib: lib
    } do
      double_prowess =
        compile_def!(
          "Double Prowess",
          [types: [:creature], power: 1, toughness: 1, text: "Prowess\nProwess"],
          lib
        )

      double_ward =
        compile_def!(
          "Double Ward",
          [types: [:creature], power: 2, toughness: 2, text: "Ward {1}\nWard {1}"],
          lib
        )

      ping =
        compile_def!(
          "Zero Ping",
          [
            types: [:instant],
            mana_cost: %{},
            mana_value: 0,
            text: "Zero Ping deals 1 damage to target creature."
          ],
          lib
        )

      {state, labels} =
        make_state(
          %{
            battlefield: [%{card_def: double_prowess, label: "monk"}],
            hand: [%{card_def: ping, label: "ping"}]
          },
          %{
            battlefield: [%{card_def: double_ward, label: "warded"}]
          }
        )

      ping_oid = oid_of(state, labels, "ping")
      ward_oid = oid_of(state, labels, "warded")
      monk_oid = oid_of(state, labels, "monk")

      {:awaiting_input, :alice, %Prompt{kind: :choose_targets}, st1, _} =
        Engine.handle_action(state, :alice, {:cast_spell, ping_oid})

      # Both Prowess triggers (Alice, AP) and both Ward triggers (Bob, NAP) must trigger!
      {:awaiting_input, :alice, %Prompt{kind: :order_triggers} = ap_pr, st2, _} =
        Engine.handle_action(st1, :alice, {:respond, [{:object, ward_oid}]})

      assert length(ap_pr.options.trigger_ids) == 2

      {:awaiting_input, :bob, %Prompt{kind: :order_triggers} = nap_pr, st3, _} =
        Engine.handle_action(st2, :alice, {:respond, ap_pr.options.trigger_ids})

      assert length(nap_pr.options.trigger_ids) == 2

      {:ok, st4, _} = Engine.handle_action(st3, :bob, {:respond, nap_pr.options.trigger_ids})
      view4 = Projection.omniscient(st4)
      # Stack: [ward2, ward1, prowess2, prowess1, ping]
      assert length(view4.stack) == 5

      # Monk has 2 synthesized prowess abilities with distinct lines 1 and 2
      monk_chars = Characteristics.get!(st4, monk_oid)

      prowess_lines =
        monk_chars.abilities |> Enum.filter(&(&1.kind == :triggered)) |> Enum.map(& &1.line)

      assert Enum.sort(prowess_lines) == [1, 2]
    end
  end

  describe "Equipment, CR 704.5n/p, and timestamp preservation" do
    test "CR 704.5n/p unattaches illegal attachments and AttachPermanent preserves timestamp on same host",
         %{lib: lib} do
      gear =
        compile_def!(
          "Test Sword",
          [
            types: [:artifact],
            subtypes: ["Equipment"],
            text: "Equipped creature gets +2/+0.\nEquip {1}"
          ],
          lib
        )

      bear = compile_def!("Bear", [types: [:creature], power: 2, toughness: 2], lib)
      rock = compile_def!("Rock", [types: [:artifact]], lib)

      {state, labels} =
        make_state(
          %{
            battlefield: [
              %{card_def: bear, label: "bear"},
              %{card_def: gear, label: "gear", attached_to_label: "bear"},
              %{card_def: rock, label: "rock"}
            ]
          },
          %{}
        )

      gear_oid = oid_of(state, labels, "gear")
      bear_oid = oid_of(state, labels, "bear")
      rock_oid = oid_of(state, labels, "rock")

      orig_ts = state.objects[gear_oid].timestamp

      # Re-attaching Equipment to the same creature does NOT refresh timestamp (CR 613.7e).
      {st_same, _} =
        EventPipeline.apply_event(state, %Events.AttachPermanent{
          object_id: gear_oid,
          target_id: bear_oid
        })

      assert st_same.objects[gear_oid].timestamp == orig_ts
      assert Characteristics.get!(st_same, bear_oid).power == 4

      # AttachPermanent refuses attaching Equipment to non-creature artifact (CR 701.3a/b).
      {st_bad, _} =
        EventPipeline.apply_event(state, %Events.AttachPermanent{
          object_id: gear_oid,
          target_id: rock_oid
        })

      assert st_bad.objects[gear_oid].attached_to == bear_oid

      # CR 704.5n: If Equipment is somehow attached to a non-creature (e.g. host stopped being creature),
      # SBA unattaches it without destroying it.
      forced = put_in(state.objects[gear_oid].attached_to, rock_oid)
      {:ok, after_sba, _} = Preme.SBA.check_and_continue(forced, [], {__MODULE__, :sba_done, %{}})
      assert after_sba.objects[gear_oid].zone == :battlefield
      assert after_sba.objects[gear_oid].attached_to == nil
    end
  end

  def sba_done(state, _ctx, events, _any?),
    do: {:ok, %{state | priority_player_id: state.active_player_id}, events}

  describe "Planeswalkers, CR 704.5i/j, Loyalty Cost Rules, and Emblems" do
    test "CR 704.5i kills indestructible 0-loyalty planeswalker; CR 704.5j Legend Rule prompts and validates",
         %{lib: lib} do
      pw =
        compile_def!(
          "Test Walker",
          [
            supertypes: [:legendary],
            types: [:planeswalker],
            subtypes: ["Walker"],
            loyalty: 3,
            text: "Indestructible\n+1: You gain 1 life.\n0: You gain 1 life."
          ],
          lib
        )

      {state, labels} =
        make_state(
          %{
            battlefield: [
              %{card_def: pw, label: "pw1", counters: %{"loyalty" => 0}},
              %{card_def: pw, label: "pw2", counters: %{"loyalty" => 3}},
              %{card_def: pw, label: "pw3", counters: %{"loyalty" => 3}}
            ]
          },
          %{}
        )

      pw1_oid = oid_of(state, labels, "pw1")
      pw2_oid = oid_of(state, labels, "pw2")
      pw3_oid = oid_of(state, labels, "pw3")

      # Running SBAs triggers :legend_rule first (all 3 share legendary name "Test Walker")
      # while simultaneously putting 0-loyalty pw1 into graveyard!
      {:awaiting_input, :alice, %Prompt{kind: :legend_rule} = pr, st1, _} =
        Preme.SBA.check_and_continue(state, [], {__MODULE__, :sba_done, %{}})

      assert Enum.sort(pr.options.candidates) == Enum.sort([pw1_oid, pw2_oid, pw3_oid])

      assert {:error, :invalid_legend_rule_choice} =
               Engine.handle_action(st1, :alice, {:respond, []})

      # Choosing pw1 (0 loyalty, indestructible) puts pw2 & pw3 into graveyard via CR 704.5j
      # AND pw1 into graveyard via CR 704.5i (proving CR 704.5i independently of CR 704.5j).
      # CR 404.3: pw1, pw2 and pw3 entered the graveyard at the same time.
      {:awaiting_input, :alice, %Prompt{kind: :order_graveyard_cards} = zero_pr, st_zero_order,
       _evs} = Engine.handle_action(st1, :alice, {:respond, [pw1_oid]})

      assert {:ok, st_keep_zero, _evs} =
               Engine.handle_action(
                 st_zero_order,
                 :alice,
                 {:respond, zero_pr.id, zero_pr.options.cards}
               )

      view_zero = Projection.omniscient(st_keep_zero)
      assert view_zero.battlefield == []
      assert length(view_zero.players[:alice].graveyard) == 3

      # Choosing pw2 puts pw1 and pw3 into graveyard; pw2 remains on battlefield.
      # CR 404.3: pw1 and pw3 entered the graveyard at the same time.
      {:awaiting_input, :alice, %Prompt{kind: :order_graveyard_cards} = pair_pr, st_pair_order,
       _evs} = Engine.handle_action(st1, :alice, {:respond, [pw2_oid]})

      assert {:ok, st2, _evs} =
               Engine.handle_action(
                 st_pair_order,
                 :alice,
                 {:respond, pair_pr.id, pair_pr.options.cards}
               )

      view2 = Projection.omniscient(st2)
      assert view2.objects[pw2_oid].zone == :battlefield
      assert length(view2.battlefield) == 1
      assert length(view2.players[:alice].graveyard) == 2

      # Activating 0-loyalty ability emits NO AddCounter/RemoveCounter event (CR 606.4)
      # and blocks a second loyalty activation in the same turn (CR 606.3).
      {:ok, st3, evs3} =
        Engine.handle_action(st2, :alice, {:activate_ability, pw2_oid, {:line, 3}})

      refute Enum.any?(evs3, &match?(%Events.AddCounter{}, &1))
      refute Enum.any?(evs3, &match?(%Events.RemoveCounter{}, &1))
      assert TurnHistory.loyalty_activated?(st3.turn_history, pw2_oid)

      # Resolve the 0-loyalty ability so stack is empty, then verify CR 606.3 blocks a second activation.
      {:ok, st3a, _} = Engine.handle_action(st3, :alice, :pass_priority)
      {:ok, st3b, _} = Engine.handle_action(st3a, :bob, :pass_priority)

      assert {:error, :loyalty_ability_already_activated} =
               Engine.handle_action(st3b, :alice, {:activate_ability, pw2_oid, {:line, 2}})
    end

    test "CR 114.4: Emblem in :command zone buffs creatures and is visible in Projection.for_player/2",
         %{lib: lib} do
      pw =
        compile_def!(
          "Emblem Maker",
          [
            supertypes: [:legendary],
            types: [:planeswalker],
            loyalty: 1,
            text:
              "−1: You get an emblem with \"Creatures you control get +2/+2 and have vigilance.\""
          ],
          lib
        )

      bear = compile_def!("Bear", [types: [:creature], power: 2, toughness: 2], lib)

      {state, labels} =
        make_state(
          %{
            battlefield: [
              %{card_def: pw, label: "pw", counters: %{"loyalty" => 1}},
              %{card_def: bear, label: "bear"}
            ]
          },
          %{}
        )

      pw_oid = oid_of(state, labels, "pw")
      bear_oid = oid_of(state, labels, "bear")

      {:ok, st1, _} = Engine.handle_action(state, :alice, {:activate_ability, pw_oid, {:line, 1}})
      # Planeswalker died to 0 loyalty via SBA, ability is still on stack.
      assert length(Projection.omniscient(st1).battlefield) == 1

      {:ok, st2, _} = Engine.handle_action(st1, :alice, :pass_priority)
      {:ok, st3, _} = Engine.handle_action(st2, :bob, :pass_priority)

      bear_chars = Characteristics.get!(st3, bear_oid)
      assert bear_chars.power == 4
      assert bear_chars.toughness == 4
      assert MapSet.member?(bear_chars.keywords, :vigilance)

      bob_view = Projection.for_player(st3, :bob)
      assert bob_view.players[:alice].emblems == ["Emblem Maker Emblem"]
      assert length(bob_view.command) == 1
      refute Map.has_key?(hd(bob_view.command), :entity_id)
    end
  end

  describe "Modes, Hexproof-From LKI, Changeling, Once-Per-Turn, and Different-Controllers" do
    test "ModeSpec canonical ordering & slot remapping + modal trigger unambiguous_targets?", %{
      lib: lib
    } do
      modes = [
        %ModeSpec{
          id: 1,
          label: "Mode 1",
          targets: [%TargetSpec{id: :t1, filter: {:type, :creature}, count: 1}],
          effect: {:destroy, {:slot, :t1}}
        },
        %ModeSpec{
          id: 2,
          label: "Mode 2",
          targets: [%TargetSpec{id: :t1, filter: {:type, :artifact}, count: 1}],
          effect: {:destroy, {:slot, :t1}}
        }
      ]

      # Choosing [2, 1] reorders canonically to [1, 2] and remaps second mode's :t1 -> :t2!
      assert {:ok, [1, 2]} = ModeSpec.validate_selection(modes, [1, 2], [2, 1], 2, false)
      compiled = ModeSpec.compile_chosen(modes, [2, 1])
      assert Enum.map(compiled.targets, & &1.id) == [:t1, :t2]
      assert compiled.effect == {:seq, [{:destroy, {:slot, :t1}}, {:destroy, {:slot, :t2}}]}

      # Modal trigger with 2 legal modes reports unambiguous_targets?: false on :order_triggers.
      modal_trig =
        compile_def!(
          "Modal Dude",
          [
            types: [:creature],
            power: 2,
            toughness: 2,
            text: "When Modal Dude enters, choose one —\n• You gain 2 life.\n• You draw a card."
          ],
          lib
        )

      {state, labels} =
        make_state(
          %{
            hand: [
              %{card_def: modal_trig, label: "m1"},
              %{card_def: modal_trig, label: "m2"}
            ]
          },
          %{}
        )

      # Move both from :hand to :battlefield so real Triggers.collect/3 queues both ETB triggers.
      m1_oid = oid_of(state, labels, "m1")
      m2_oid = oid_of(state, labels, "m2")

      {st1, _} =
        EventPipeline.apply_all(state, [
          %Events.MoveZone{
            object_id: m1_oid,
            to: :battlefield,
            controller_id: :alice,
            reason: :effect
          },
          %Events.MoveZone{
            object_id: m2_oid,
            to: :battlefield,
            controller_id: :alice,
            reason: :effect
          }
        ])

      assert length(st1.pending_triggers) == 2

      {:awaiting_input, :alice, %Prompt{kind: :order_triggers} = pr, _paused, _} =
        Preme.Triggers.flush_pending(st1, [], {__MODULE__, :sba_done, %{}})

      assert Enum.all?(pr.options.triggers, &(&1.unambiguous_targets? == false))
    end

    test "CR 602.5b: Activate only once each turn enforced on mana ability and not consumed on :cancel",
         %{lib: lib} do
      mascot =
        compile_def!(
          "Test Mascot",
          [
            types: [:artifact, :creature],
            subtypes: ["Shapeshifter"],
            power: 2,
            toughness: 1,
            text: "Changeling\n{G}: Add one mana of any color. Activate only once each turn."
          ],
          lib
        )

      forest = compile_def!("Test Forest", [types: [:land], text: "{T}: Add {G}."], lib)

      {state, labels} =
        make_state(
          %{
            battlefield: [
              %{card_def: mascot, label: "mascot"},
              %{card_def: forest, label: "f1"},
              %{card_def: forest, label: "f2"}
            ]
          },
          %{}
        )

      mascot_oid = oid_of(state, labels, "mascot")
      f1_oid = oid_of(state, labels, "f1")
      f2_oid = oid_of(state, labels, "f2")

      # Changeling grants all CR 205.3m creature types (e.g. Elf, Dragon, Time Lord).
      chars = Characteristics.get!(state, mascot_oid)
      assert "Elf" in chars.subtypes
      assert "Dragon" in chars.subtypes
      assert "Time Lord" in chars.subtypes

      # Start activating mascot ability, then cancel at :pay_mana -> limit NOT consumed.
      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, st_pay, _} =
        Engine.handle_action(state, :alice, {:activate_ability, mascot_oid, {:line, 2}})

      {:ok, st_cancelled, _} = Engine.handle_action(st_pay, :alice, {:respond, :cancel})

      # Activate for real -> succeeds once, second attempt in same turn rejected!
      {:ok, st_g1, _} =
        Engine.handle_action(st_cancelled, :alice, {:activate_mana_ability, f1_oid, {:line, 1}})

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, st_p2, _} =
        Engine.handle_action(st_g1, :alice, {:activate_ability, mascot_oid, {:line, 2}})

      {:awaiting_input, :alice, %Prompt{kind: :choose_mana}, st_cm, _} =
        Engine.handle_action(st_p2, :alice, {:respond, :auto_pay})

      {:ok, st_done, _} = Engine.handle_action(st_cm, :alice, {:respond, :U})
      assert Projection.omniscient(st_done).players[:alice].mana_pool == %{U: 1}

      {:ok, st_g2, _} =
        Engine.handle_action(st_done, :alice, {:activate_mana_ability, f2_oid, {:line, 1}})

      assert {:error, :activation_limit_reached} =
               Engine.handle_action(st_g2, :alice, {:activate_ability, mascot_oid, {:line, 2}})
    end

    test "TargetSpec :different_controllers satisfiability, validation, and LKI revalidation", %{
      lib: lib
    } do
      bear = compile_def!("Bear", [types: [:creature], power: 2, toughness: 2], lib)

      # Only Alice controls 2 creatures -> unsatisfiable!
      {state_one_ctrl, _} =
        make_state(
          %{battlefield: [%{card_def: bear, label: "a1"}, %{card_def: bear, label: "a2"}]},
          %{}
        )

      spec = %TargetSpec{
        id: :t1,
        filter: {:and, [:permanent, {:type, :creature}]},
        count: 2,
        constraint: :different_controllers
      }

      refute Targeting.satisfiable?(state_one_ctrl, [spec], %{controller_id: :alice})

      # Both Alice and Bob control a creature -> satisfiable, rejects same-controller pair.
      {state_two_ctrl, labels} =
        make_state(
          %{battlefield: [%{card_def: bear, label: "a1"}, %{card_def: bear, label: "a2"}]},
          %{battlefield: [%{card_def: bear, label: "b1"}]}
        )

      a1 = oid_of(state_two_ctrl, labels, "a1")
      a2 = oid_of(state_two_ctrl, labels, "a2")
      b1 = oid_of(state_two_ctrl, labels, "b1")

      assert Targeting.satisfiable?(state_two_ctrl, [spec], %{controller_id: :alice})

      assert {:error, :targets_must_have_different_controllers} =
               Targeting.validate_slot_selection(
                 state_two_ctrl,
                 spec,
                 [{:object, a1}, {:object, a2}],
                 %{controller_id: :alice}
               )

      assert {:ok, [{:object, a1}, {:object, b1}]} =
               Targeting.validate_slot_selection(
                 state_two_ctrl,
                 spec,
                 [{:object, a1}, {:object, b1}],
                 %{controller_id: :alice}
               )

      # If b1 leaves the battlefield before resolution, a1 stays legal via b1's LKI controller (:bob != :alice).
      {st_after_death, _} =
        EventPipeline.apply_event(state_two_ctrl, %Events.MoveZone{
          object_id: b1,
          to: {:graveyard, :bob},
          controller_id: :bob,
          reason: :destroy,
          position: :top
        })

      fake_stack_obj = %GameObject{
        object_id: 999,
        entity_id: 999,
        timestamp: 1,
        kind: :card,
        definition_id: "fake",
        owner_id: :alice,
        controller_id: :alice,
        zone: :stack,
        base: bear,
        stack_data: %{
          kind: :spell,
          controller_id: :alice,
          target_specs: [spec],
          targets: %{t1: [{:object, a1}, {:object, b1}]}
        }
      }

      assert {:ok, %{t1: [{:object, ^a1}]}, %{t1: [{:object, ^b1}]}} =
               Targeting.revalidate_targets(st_after_death, fake_stack_obj)
    end

    test "Preflight validates choose, pay_cost, and mode choice shapes (Finding #13)" do
      plains = %CardDefinition{
        oracle_id: "plains",
        name: "Plains",
        layout: "normal",
        supertypes: [:basic],
        types: [:land],
        subtypes: ["Plains"],
        stripped_text: "",
        supported?: true
      }

      store = CardStore.new([plains])

      base = fn pchoices ->
        %{
          "setup" => %{"alice" => %{}, "bob" => %{}},
          "steps" => [%{"pass" => "alice", "choices" => %{"alice" => pchoices}}]
        }
      end

      assert :ok = Preflight.check(base.(%{"choose" => ["a"]}), store)
      # Batch 7 implements `choose: [{ match }]` (SCENARIOS.md); other entries stay blocked.
      assert :ok =
               Preflight.check(
                 base.(%{"choose" => [%{"match" => %{"types" => ["Creature"]}}]}),
                 store
               )

      assert {:blocked, _} = Preflight.check(base.(%{"choose" => [7]}), store)
      assert :ok = Preflight.check(base.(%{"pay_cost" => true}), store)
      # Batch 8 implements integer `pay_cost` for {X} optional costs (Wildborn Preserver).
      assert :ok = Preflight.check(base.(%{"pay_cost" => 3}), store)
      assert {:blocked, _} = Preflight.check(base.(%{"pay_cost" => -1}), store)
      assert {:blocked, _} = Preflight.check(base.(%{"pay_cost" => "yes"}), store)
      assert :ok = Preflight.check(base.(%{"mode" => 1}), store)
      assert {:blocked, _} = Preflight.check(base.(%{"mode" => 0}), store)
    end
  end

  describe "Code review regression coverage (Findings #1–#11)" do
    test "Finding #1: deal_damage_from uses targeted creature as damage source (with lifelink) and buffed power",
         %{lib: lib} do
      bite_spell =
        compile_def!(
          "Test Bite",
          [
            types: [:instant],
            mana_cost: %{},
            mana_value: 0,
            text:
              "Target creature you control gets +1/+1 until end of turn. It deals damage equal to its power to target creature an opponent controls."
          ],
          lib
        )

      lifelinker =
        compile_def!(
          "Test Cat",
          [types: [:creature], power: 2, toughness: 2, text: "Lifelink"],
          lib
        )

      target_bear =
        compile_def!("Target Bear", [types: [:creature], power: 2, toughness: 4], lib)

      {state, labels} =
        make_state(
          %{
            hand: [%{card_def: bite_spell, label: "bite"}],
            battlefield: [%{card_def: lifelinker, label: "cat"}]
          },
          %{
            battlefield: [%{card_def: target_bear, label: "bear"}]
          },
          alice_life: 15
        )

      bite_oid = oid_of(state, labels, "bite")
      cat_oid = oid_of(state, labels, "cat")
      bear_oid = oid_of(state, labels, "bear")

      {:awaiting_input, :alice, %Prompt{kind: :choose_targets}, st1, _} =
        Engine.handle_action(state, :alice, {:cast_spell, bite_oid})

      {:awaiting_input, :alice, %Prompt{kind: :choose_targets}, st2, _} =
        Engine.handle_action(st1, :alice, {:respond, [{:object, cat_oid}]})

      {:ok, st3, _} = Engine.handle_action(st2, :alice, {:respond, [{:object, bear_oid}]})
      {:ok, st4, _} = Engine.handle_action(st3, :alice, :pass_priority)
      {:ok, st5, _} = Engine.handle_action(st4, :bob, :pass_priority)

      view = Projection.omniscient(st5)

      # Cat buffed to 3/3 deals 3 lifelink damage to Bear -> Bear has 3 damage, Alice gains 3 life!
      assert view.objects[bear_oid].damage_marked == 3
      assert view.players[:alice].life == 18
    end

    test "Finding #4: Ward rejects non-mana/non-life costs in Slots, Validator, and VM" do
      assert {:error, {:unsupported_ward_cost_element, "{T}"}} =
               Slots.parse_value(:ward_cost_list, "{T}", %{})

      assert {:error, {:unsupported_ward_cost_element, "Sacrifice {SELF}"}} =
               Slots.parse_value(:ward_cost_list, "Sacrifice {SELF}", %{})

      assert {:ok, [{:mana, %{generic: 2}}, {:pay_life, 3}]} =
               Slots.parse_value(:ward_cost_list, "{2}, Pay 3 life", %{})

      assert {:error, {:unsupported_ward_cost_element, :tap}} =
               Validator.validate_keyword({:ward, [:tap]})

      assert {:error, {:unsupported_ward_cost_element, {:sacrifice, :self}}} =
               Validator.validate_effect(
                 {:counter_unless_pays, :controller, [{:sacrifice, :self}], :self}
               )

      {state, _} = make_state(%{}, %{})

      assert {:error, {:unsupported_ward_cost_element, :tap}} =
               VM.run(
                 state,
                 {:counter_unless_pays, :controller, [:tap], :self},
                 %{controller_id: :alice, source_object_id: 999}
               )
    end

    test "Finding #5: look_top_and_pick emits %Events.LibraryBottomPut{} through EventPipeline",
         %{
           lib: lib
         } do
      look_spell =
        compile_def!(
          "Test Impulse",
          [
            types: [:sorcery],
            mana_cost: %{},
            mana_value: 0,
            text:
              "Look at the top three cards of your library. You may reveal a creature or land card from among them and put it into your hand. Put the rest on the bottom of your library in a random order."
          ],
          lib
        )

      bear = compile_def!("Bear", [types: [:creature], power: 2, toughness: 2], lib)

      bolt =
        compile_def!("Bolt", [types: [:instant], text: "Bolt deals 1 damage to any target."], lib)

      {state, labels} =
        make_state(
          %{
            hand: [%{card_def: look_spell, label: "imp"}],
            library: [
              %{card_def: bear, label: "c1"},
              %{card_def: bolt, label: "c2"},
              %{card_def: bolt, label: "c3"}
            ]
          },
          %{}
        )

      imp_oid = oid_of(state, labels, "imp")
      c1_oid = oid_of(state, labels, "c1")

      {:ok, st1, _} = Engine.handle_action(state, :alice, {:cast_spell, imp_oid})
      {:ok, st2, _} = Engine.handle_action(st1, :alice, :pass_priority)

      {:awaiting_input, :alice, %Prompt{kind: :choose_objects}, st3, _} =
        Engine.handle_action(st2, :bob, :pass_priority)

      {:ok, st4, evs4} = Engine.handle_action(st3, :alice, {:respond, [c1_oid]})

      assert Enum.any?(evs4, fn
               %Events.LibraryBottomPut{player_id: :alice, object_ids: ids, random?: true} ->
                 length(ids) == 2

               _ ->
                 false
             end)

      assert length(Projection.omniscient(st4).players[:alice].library) == 2
    end

    test "Finding #6: Equipment with Equip exposes :equip in Characteristics.keywords (CR 702.6a)",
         %{lib: lib} do
      gear =
        compile_def!(
          "Test Sword",
          [
            types: [:artifact],
            subtypes: ["Equipment"],
            text: "Equipped creature gets +1/+1.\nEquip {2}"
          ],
          lib
        )

      {state, labels} = make_state(%{battlefield: [%{card_def: gear, label: "gear"}]}, %{})
      gear_oid = oid_of(state, labels, "gear")
      assert MapSet.member?(Characteristics.get!(state, gear_oid).keywords, :equip)
    end

    test "Finding #8: CR 303.4d / CR 704.5p->704.5m unattaches Aura-creature in pass 1 and bins it in pass 2",
         %{lib: lib} do
      aura_creature =
        compile_def!(
          "Living Aura",
          [
            types: [:enchantment, :creature],
            subtypes: ["Aura"],
            power: 2,
            toughness: 2,
            text: "Enchant creature"
          ],
          lib
        )

      bear = compile_def!("Bear", [types: [:creature], power: 2, toughness: 2], lib)

      {state, labels} =
        make_state(
          %{
            battlefield: [
              %{card_def: bear, label: "bear"},
              %{card_def: aura_creature, label: "aura", attached_to_label: "bear"}
            ]
          },
          %{}
        )

      aura_oid = oid_of(state, labels, "aura")

      {:ok, after_sba, evs} =
        Preme.SBA.check_and_continue(state, [], {__MODULE__, :sba_done, %{}})

      # First SBA pass emits UnattachPermanent (CR 704.5p), second pass moves to graveyard (CR 704.5m).
      unattach_idx =
        Enum.find_index(evs, &match?(%Events.UnattachPermanent{object_id: ^aura_oid}, &1))

      gy_idx =
        Enum.find_index(
          evs,
          &match?(
            %Events.MoveZone{
              object_id: ^aura_oid,
              to: {:graveyard, :alice},
              reason: :illegal_aura_attachment
            },
            &1
          )
        )

      assert is_integer(unattach_idx)
      assert is_integer(gy_idx)
      assert unattach_idx < gy_idx
      assert length(Projection.omniscient(after_sba).players[:alice].graveyard) == 1
    end

    test "Finding #10: :becomes_targeted without source_controller triggers on own spell, while Ward only triggers on opponent",
         %{lib: lib} do
      heroic_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :triggered,
        event: :becomes_targeted,
        filter: :self,
        condition: nil,
        targets: [],
        effect: {:change_life, :gain, :controller, 1},
        source_zones: [:battlefield]
      }

      hero = %CardDefinition{
        oracle_id: "hero-test",
        name: "Test Hero",
        layout: "normal",
        types: [:creature],
        power: 2,
        toughness: 2,
        abilities: [heroic_ab],
        supported?: true
      }

      warded =
        compile_def!(
          "Warded Bear",
          [types: [:creature], power: 2, toughness: 2, text: "Ward {1}"],
          lib
        )

      ping =
        compile_def!(
          "Zero Ping",
          [
            types: [:instant],
            mana_cost: %{},
            mana_value: 0,
            text: "Zero Ping deals 1 damage to target creature."
          ],
          lib
        )

      {state, labels} =
        make_state(
          %{
            battlefield: [
              %{card_def: hero, label: "hero"},
              %{card_def: warded, label: "warded"}
            ],
            hand: [
              %{card_def: ping, label: "p1"},
              %{card_def: ping, label: "p2"}
            ]
          },
          %{}
        )

      hero_oid = oid_of(state, labels, "hero")
      warded_oid = oid_of(state, labels, "warded")
      p1_oid = oid_of(state, labels, "p1")
      p2_oid = oid_of(state, labels, "p2")

      # Alice targets her own Warded Bear -> Ward (source_controller: :opponent) does NOT trigger!
      {:awaiting_input, :alice, %Prompt{kind: :choose_targets}, s1, _} =
        Engine.handle_action(state, :alice, {:cast_spell, p1_oid})

      {:ok, s2, _} = Engine.handle_action(s1, :alice, {:respond, [{:object, warded_oid}]})
      assert length(Projection.omniscient(s2).stack) == 1

      # Alice targets her own Test Hero -> :becomes_targeted (source_controller: nil) DOES trigger!
      {:awaiting_input, :alice, %Prompt{kind: :choose_targets}, s3, _} =
        Engine.handle_action(s2, :alice, {:cast_spell, p2_oid})

      {:ok, s4, _} = Engine.handle_action(s3, :alice, {:respond, [{:object, hero_oid}]})
      # Stack: [hero trigger, p2, p1]
      assert length(Projection.omniscient(s4).stack) == 3
    end

    test "Finding #11: Modal spell preserves non-modal spell lines and floating effects preserve source_line" do
      modal_plus_draw = %CardDefinition{
        oracle_id: "modal-plus-draw",
        name: "Modal Plus Draw",
        layout: "normal",
        mana_cost: %{},
        mana_value: 0,
        types: [:sorcery],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :spell,
            modes: [
              %ModeSpec{
                id: 1,
                label: "Gain 2 life",
                targets: [],
                effect: {:change_life, :gain, :controller, 2}
              },
              %ModeSpec{
                id: 2,
                label: "Gain 4 life",
                targets: [],
                effect: {:change_life, :gain, :controller, 4}
              }
            ],
            mode_count: 1,
            allow_repeat_modes?: false
          },
          %{
            id: {:line, 2},
            line: 2,
            kind: :spell,
            targets: [],
            effect: {:draw_cards, :controller, 1}
          }
        ],
        supported?: true
      }

      filler = %CardDefinition{
        oracle_id: "filler",
        name: "Filler",
        layout: "normal",
        types: [:land],
        supported?: true
      }

      {state, labels} =
        make_state(
          %{
            hand: [%{card_def: modal_plus_draw, label: "spell"}],
            library: [%{card_def: filler, label: "lib1"}]
          },
          %{}
        )

      spell_oid = oid_of(state, labels, "spell")

      {:awaiting_input, :alice, %Prompt{kind: :choose_modes}, st1, _} =
        Engine.handle_action(state, :alice, {:cast_spell, spell_oid})

      {:ok, st2, _} = Engine.handle_action(st1, :alice, {:respond, 1})
      {:ok, st3, _} = Engine.handle_action(st2, :alice, :pass_priority)
      {:ok, st4, _} = Engine.handle_action(st3, :bob, :pass_priority)

      view = Projection.omniscient(st4)
      assert view.players[:alice].life == 22
      assert length(view.players[:alice].hand) == 1
    end

    test "Finding #2 & #3 & #7: StepExecutor Ward non-land payability, compound illegal Ward, incoming attachment interchangeability, and illegal trigger mode+targets",
         %{lib: lib} do
      warded =
        compile_def!(
          "Warded Bear",
          [types: [:creature], power: 2, toughness: 2, text: "Ward {1}"],
          lib
        )

      compound_ward =
        compile_def!(
          "Compound Ward",
          [types: [:creature], power: 2, toughness: 2, text: "Ward—{1}, Pay 3 life."],
          lib
        )

      elf =
        compile_def!(
          "Mana Elf",
          [types: [:creature], power: 1, toughness: 1, text: "{T}: Add {G}."],
          lib
        )

      plains =
        compile_def!("Plains", [supertypes: [:basic], types: [:land], subtypes: ["Plains"]], lib)

      island =
        compile_def!(
          "Island",
          [supertypes: [:basic], types: [:land], subtypes: ["Island"], text: "{T}: Add {U}."],
          lib
        )

      ping =
        compile_def!(
          "Zero Ping",
          [
            types: [:instant],
            mana_cost: %{},
            mana_value: 0,
            text: "Zero Ping deals 1 damage to target creature."
          ],
          lib
        )

      legend_bear =
        compile_def!(
          "Legend Bear",
          [supertypes: [:legendary], types: [:creature], power: 2, toughness: 2],
          lib
        )

      sword =
        compile_def!(
          "Test Sword",
          [
            types: [:artifact],
            subtypes: ["Equipment"],
            text: "Equipped creature gets +1/+0.\nEquip {1}"
          ],
          lib
        )

      store =
        CardStore.new([plains, warded, compound_ward, elf, island, ping, legend_bear, sword])

      # Finding #2a: Alice has a non-summoning-sick Mana Elf (no lands) -> Ward {1} IS payable,
      # so omitting pay_cost must FAIL as unanswered (NOT auto-decline).
      sc_elf_ward = %{
        "id" => "elf-ward-unanswered",
        "setup" => %{
          "alice" => %{
            "hand" => [%{"p" => "Zero Ping"}],
            "battlefield" => ["Mana Elf"]
          },
          "bob" => %{
            "battlefield" => [%{"w" => "Warded Bear"}]
          }
        },
        "steps" => [
          %{"cast" => %{"card" => "p", "targets" => ["w"]}},
          %{"pass_until" => "stack_empty"}
        ]
      }

      assert %{status: :fail, reason: reason} =
               Runner.run_scenario(sc_elf_ward, "test.yaml", store)

      assert reason =~ "unanswered question: pay_optional_cost"

      # Finding #2b: Compound Ward "{1}, Pay 3 life" with 1 untapped Island and 2 life:
      # illegal: {pay_cost: true} taps Island on trial state and exercises engine's life refusal!
      sc_compound_illegal = %{
        "id" => "compound-ward-illegal",
        "setup" => %{
          "alice" => %{
            "life" => 2,
            "hand" => [%{"p" => "Zero Ping"}],
            "battlefield" => ["Island"]
          },
          "bob" => %{
            "battlefield" => [%{"w" => "Compound Ward"}]
          }
        },
        "steps" => [
          %{"cast" => %{"card" => "p", "targets" => ["w"]}},
          %{
            "pass_until" => "stack_empty",
            "choices" => %{"alice" => %{"illegal" => %{"pay_cost" => true}}}
          },
          %{"expect" => %{"alice" => %{"life" => 2}, "p" => %{"zone" => "graveyard"}}}
        ]
      }

      assert %{status: :pass} =
               Runner.run_scenario(sc_compound_illegal, "test.yaml", store)

      # Finding #3: Two unlabeled Legend Bears where one has a 0/+0 Equipment attached
      # (identical stats/characteristics, differing ONLY by incoming attachment) are NOT
      # interchangeable -> StepExecutor with empty labels must FAIL as unanswered!
      zero_sword =
        compile_def!(
          "Zero Sword",
          [types: [:artifact], subtypes: ["Equipment"], text: "Equip {1}"],
          lib
        )

      {s_att, _lbls_att} =
        make_state(
          %{
            battlefield: [
              %{card_def: legend_bear, label: "b1"},
              %{card_def: zero_sword, label: "sw", attached_to_label: "b1"},
              %{card_def: legend_bear, label: "b2"}
            ]
          },
          %{}
        )

      assert {:fail, r_leg} =
               StepExecutor.run_steps(
                 s_att,
                 [%{"pass" => "alice"}, %{"pass" => "bob"}],
                 %{}
               )

      assert r_leg =~ "unanswered question: legend_rule"

      # Finding #3b: Two unlabeled identical Legend Bears EACH carrying an identical unlabeled
      # Zero Sword ARE interchangeable -> StepExecutor auto-resolves legend rule cleanly!
      {s_both_att, _} =
        make_state(
          %{
            battlefield: [
              %{card_def: legend_bear, label: "b1"},
              %{card_def: zero_sword, label: "sw1", attached_to_label: "b1"},
              %{card_def: legend_bear, label: "b2"},
              %{card_def: zero_sword, label: "sw2", attached_to_label: "b2"}
            ]
          },
          %{}
        )

      assert :ok =
               StepExecutor.run_steps(
                 s_both_att,
                 [%{"pass" => "alice"}, %{"pass" => "bob"}],
                 %{}
               )

      # Finding #7: Illegal trigger_targets with mode 1 + illegal target is tested under mode 1
      # even when the legal choice picks mode 2 (which takes no targets)!
      modal_etb =
        compile_def!(
          "Modal Trigger Dude",
          [
            types: [:creature],
            mana_cost: %{},
            mana_value: 0,
            power: 2,
            toughness: 2,
            text:
              "When Modal Trigger Dude enters, choose one —\n• Destroy target artifact.\n• You gain 2 life."
          ],
          lib
        )

      rock = compile_def!("Test Rock", [types: [:artifact]], lib)
      store_m = CardStore.new([plains, modal_etb, rock, legend_bear])

      sc_modal_illegal_tgt = %{
        "id" => "modal-trigger-illegal-mode-and-target",
        "setup" => %{
          "alice" => %{
            "hand" => [%{"m" => "Modal Trigger Dude"}],
            "battlefield" => [
              %{"rock" => "Test Rock"},
              %{"bear" => "Legend Bear"}
            ]
          },
          "bob" => %{}
        },
        "steps" => [
          %{"cast" => %{"card" => "m"}},
          %{
            "pass_until" => "stack_empty",
            "choices" => %{
              "alice" => %{
                "illegal" => %{
                  "trigger_targets" => [%{"trigger" => "m", "mode" => 1, "targets" => ["bear"]}]
                },
                "trigger_targets" => [%{"trigger" => "m", "mode" => 2}]
              }
            }
          },
          %{"expect" => %{"alice" => %{"life" => 22}}}
        ]
      }

      assert %{status: :pass} =
               Runner.run_scenario(sc_modal_illegal_tgt, "test.yaml", store_m)
    end
  end
end
