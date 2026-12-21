defmodule Preme.BatchTReviewFixesTest do
  @moduledoc """
  Targeted regression tests for every Batch T review finding (Findings 1–31),
  each structured so it fails without the corresponding fix.
  """
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.CardLoader
  alias Preme.CardStore
  alias Preme.Characteristics
  alias Preme.ContinuousEffect
  alias Preme.CostSolver
  alias Preme.Engine
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameState
  alias Preme.IR.Eval
  alias Preme.IR.Validator
  alias Preme.Layers
  alias Preme.ManaCost
  alias Preme.Oracle.Checks
  alias Preme.Oracle.Expectations
  alias Preme.PaymentPlanner
  alias Preme.Predicate
  alias Preme.Projection
  alias Preme.Replacements
  alias Preme.RuleEffects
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

  defp synthetic_card(name, opts \\ []) do
    mc = Keyword.get(opts, :mana_cost, %{})
    mv = Keyword.get(opts, :mana_value, if(is_map(mc), do: ManaCost.mana_value(mc), else: 0))

    %CardDefinition{
      oracle_id: "rev-#{name}",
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

  defp basic_land(name, subtype) do
    synthetic_card(name,
      supertypes: [:basic],
      types: [:land],
      subtypes: [subtype],
      mana_cost: nil,
      mana_value: 0,
      power: nil,
      toughness: nil
    )
  end

  defp tap_mana(state, pid, oid) do
    ab_id = hd(Characteristics.get!(state, oid).abilities).id

    case Engine.handle_action(state, pid, {:activate_mana_ability, oid, ab_id}) do
      {:ok, st, _} -> st
      {:awaiting_input, ^pid, _pr, st, _} -> st
    end
  end

  describe "Findings 1-3: D13 projection" do
    test "face-down CastSpell and ResolveSpell redact face-up name for opponent/spectator, normalize megamorph->morph, expose controller :face_up, and pass Checks" do
      mega =
        synthetic_card("Secret Megamorph",
          mana_cost: %{G: 2},
          colors: [:green],
          power: 4,
          toughness: 4,
          abilities: [
            %{id: {:line, 1}, line: 1, kind: :morph, cost: [{:mana, %{G: 1}}], megamorph?: true}
          ]
        )

      {state0, labels} =
        base_state(
          hand: [entry(:m, mega)],
          battlefield: [
            entry(:f1, basic_land("Forest", "Forest")),
            entry(:f2, basic_land("Forest", "Forest")),
            entry(:f3, basic_land("Forest", "Forest"))
          ]
        )

      m_oid = oid_for(state0, labels, :m)

      {:awaiting_input, :alice, prompt, state_pay, _} =
        Engine.handle_action(state0, :alice, {:cast_spell, m_oid, %{using: :megamorph}})

      state_pay =
        [:f1, :f2, :f3]
        |> Enum.reduce(state_pay, fn lbl, s -> tap_mana(s, :alice, oid_for(s, labels, lbl)) end)

      {:ok, state_stack, cast_evs} =
        Engine.handle_action(state_pay, :alice, {:respond, prompt.id, %{pay: %{G: 3}}})

      stack_oid = oid_for(state_stack, labels, :m)

      # Finding 1: CastSpell projected for bob and spectator must not leak "Secret Megamorph"
      bob_cast_evs = Projection.filter_events(cast_evs, state_pay, state_stack, :bob)
      spec_cast_evs = Projection.filter_events(cast_evs, state_pay, state_stack, :spectator)
      refute String.contains?(inspect(bob_cast_evs), "Secret Megamorph")
      refute String.contains?(inspect(spec_cast_evs), "Secret Megamorph")

      # Finding 2: Controller projection keeps Layer 1 name: nil + exposes :face_up; opponent omits :face_up
      alice_view = Projection.for_player(state_stack, :alice)
      bob_view = Projection.for_player(state_stack, :bob)
      spec_view = Projection.for_player(state_stack, :spectator)

      alice_stack = Enum.find(alice_view.stack, &(&1.object_id == stack_oid))
      bob_stack = Enum.find(bob_view.stack, &(&1.object_id == stack_oid))
      spec_stack = Enum.find(spec_view.stack, &(&1.object_id == stack_oid))

      assert alice_stack.name == nil
      assert alice_stack.face_down? == true
      assert alice_stack.face_up.name == "Secret Megamorph"
      assert bob_stack.name == nil
      assert Map.get(bob_stack, :face_up) == nil
      assert Map.get(spec_stack, :face_up) == nil

      # Finding 3a: :megamorph cast_method normalized to :morph for non-controllers/spectators
      assert alice_stack.stack_info.cast_method == :megamorph
      assert bob_stack.stack_info.cast_method == :morph
      assert spec_stack.stack_info.cast_method == :morph

      # Finding 1 + 3d: Resolving face-down spell must not leak face-up name in ResolveSpell or entering_battlefield
      {:ok, state_p1, _} = Engine.handle_action(state_stack, :alice, :pass_priority)
      {:ok, state_bf, res_evs} = Engine.handle_action(state_p1, :bob, :pass_priority)

      bob_res_evs = Projection.filter_events(res_evs, state_p1, state_bf, :bob)
      spec_res_evs = Projection.filter_events(res_evs, state_p1, state_bf, :spectator)
      refute String.contains?(inspect(bob_res_evs), "Secret Megamorph")
      refute String.contains?(inspect(spec_res_evs), "Secret Megamorph")

      bf_oid = oid_for(state_bf, labels, :m)

      alice_bf =
        Enum.find(Projection.for_player(state_bf, :alice).battlefield, &(&1.object_id == bf_oid))

      bob_bf =
        Enum.find(Projection.for_player(state_bf, :bob).battlefield, &(&1.object_id == bf_oid))

      assert alice_bf.face_up.name == "Secret Megamorph"
      assert Map.get(bob_bf, :face_up) == nil

      # Finding 2: Expectations checks :face_up on face-down objects
      assert {:ok, _} =
               Expectations.check(
                 state_bf,
                 %{"m" => %{"face_down" => true, "name" => nil}},
                 %{"m" => labels[:m]},
                 %{}
               )

      # Finding 1: Checks verifies cast_evs and res_evs cleanly
      assert :ok = Checks.check_events_no_leak(state_pay, state_stack, cast_evs)
      assert :ok = Checks.check_events_no_leak(state_p1, state_bf, res_evs)

      # Finding 3b: Conceding emits CardsShown with the live face-up name
      {:ok, ended, end_evs} = Engine.handle_action(state_bf, :alice, :concede)
      bob_end_evs = Projection.filter_events(end_evs, state_bf, ended, :bob)
      assert String.contains?(inspect(bob_end_evs), "Secret Megamorph")
    end

    test "generic face-down exiled card does not leak on MoveZone to its owner (Finding 3c)" do
      card = synthetic_card("Hidden Exile Secret", mana_cost: %{U: 1}, colors: [:blue])
      {state, labels} = base_state(exile: [entry(:c, card)])
      oid = oid_for(state, labels, :c)

      state = %{
        state
        | objects:
            Map.update!(state.objects, oid, fn o ->
              %{o | face_down?: true, meta: %{o.meta | face_down_kind: :exile}}
            end)
      }

      move = %Events.MoveZone{
        object_id: oid,
        to: {:library, :alice},
        controller_id: :alice,
        reason: :effect,
        position: :top
      }

      {after_st, evs} = EventPipeline.apply_all(state, [move])
      alice_evs = Projection.filter_events(evs, state, after_st, :alice)
      refute String.contains?(inspect(alice_evs), "Hidden Exile Secret")
      assert :ok = Checks.check_events_no_leak(state, after_st, evs)
    end
  end

  describe "Findings 4-11: Cost helpers & rollback" do
    test "zero-mana spell rejects requested cost helpers in Stack (Finding 4)" do
      zero_spell =
        synthetic_card("Free Spell",
          mana_cost: %{},
          types: [:sorcery],
          power: nil,
          toughness: nil,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :spell,
              effect: {:change_life, :gain, :controller, 1}
            }
          ]
        )

      zero_convoke =
        synthetic_card("Free Convoke",
          mana_cost: %{},
          types: [:sorcery],
          power: nil,
          toughness: nil,
          abilities: [
            %{id: {:line, 1}, line: 1, kind: :keyword, keywords: [:convoke]},
            %{
              id: {:line, 2},
              line: 2,
              kind: :spell,
              effect: {:change_life, :gain, :controller, 1}
            }
          ]
        )

      {state, labels} = base_state(hand: [entry(:z, zero_spell), entry(:zc, zero_convoke)])

      assert {:error, :spell_lacks_convoke} =
               Engine.handle_action(
                 state,
                 :alice,
                 {:cast_spell, oid_for(state, labels, :z), %{requested_helpers: [:convoke]}}
               )

      assert {:error, :invalid_cost_helper_payment} =
               Engine.handle_action(
                 state,
                 :alice,
                 {:cast_spell, oid_for(state, labels, :zc), %{requested_helpers: [:convoke]}}
               )
    end

    test "non-X special actions reject :x; X-morph prompts :choose_x and propagates x_value (Finding 6)" do
      x_morph =
        synthetic_card("X Morph Creature",
          mana_cost: %{B: 2},
          colors: [:black],
          abilities: [
            %{id: {:line, 1}, line: 1, kind: :morph, cost: [{:mana, %{X: 1, B: 1}}]},
            %{
              id: {:line, 2},
              line: 2,
              kind: :triggered,
              event: :turned_face_up,
              filter: :self,
              effect: {:change_life, :gain, :controller, :x}
            }
          ]
        )

      foreteller =
        synthetic_card("Plain Foretell",
          mana_cost: %{U: 2},
          abilities: [%{id: {:line, 1}, line: 1, kind: :foretell, cost: %{U: 1}}]
        )

      {state, labels} =
        base_state(
          hand: [entry(:f, foreteller)],
          battlefield: [
            entry(:xm, x_morph),
            entry(:s1, basic_land("Swamp", "Swamp")),
            entry(:s2, basic_land("Swamp", "Swamp")),
            entry(:s3, basic_land("Swamp", "Swamp"))
          ]
        )

      xm_oid = oid_for(state, labels, :xm)

      state = %{
        state
        | objects:
            Map.update!(state.objects, xm_oid, fn o ->
              %{o | face_down?: true, meta: %{o.meta | face_down_kind: :morph}}
            end)
      }

      assert {:error, :unexpected_x} =
               Engine.handle_action(
                 state,
                 :alice,
                 {:special_action, oid_for(state, labels, :f), :foretell, %{x: 1}}
               )

      {:awaiting_input, :alice, x_prompt, state, _} =
        Engine.handle_action(state, :alice, {:special_action, xm_oid, :turn_face_up})

      assert x_prompt.kind == :choose_x
      assert x_prompt.options.min == 0

      {:awaiting_input, :alice, pay_prompt, state, _} =
        Engine.handle_action(state, :alice, {:respond, x_prompt.id, 2})

      assert pay_prompt.options.cost == %{generic: 2, B: 1}

      state =
        [:s1, :s2, :s3]
        |> Enum.reduce(state, fn lbl, s -> tap_mana(s, :alice, oid_for(s, labels, lbl)) end)

      {:ok, state, evs} =
        Engine.handle_action(state, :alice, {:respond, pay_prompt.id, %{pay: %{B: 3}}})

      assert Enum.any?(evs, &match?(%Events.TurnedFaceUp{object_id: ^xm_oid, x_value: 2}, &1))

      {:ok, state, _} = Engine.handle_action(state, :alice, :pass_priority)
      {:ok, state, _} = Engine.handle_action(state, :bob, :pass_priority)
      assert Projection.omniscient(state).players.alice.life == 22
    end

    test "CostSolver caps non-convoke flow and Stack parses unit-keyed allocations with convoke (Finding 9)" do
      assert :error =
               CostSolver.solve_pool_with_helpers(%{W: 1, U: 1}, [[:white], [:green]], 0, 0, %{
                 U: 1
               })

      assert :error =
               CostSolver.select_lands_for_helpers(
                 %{W: 1, U: 1},
                 [[:white], [:green]],
                 0,
                 0,
                 %{},
                 [{1, [:U]}]
               )

      assert {:ok, %{}} =
               CostSolver.solve_pool_with_helpers(
                 %{W: 1, U: 1},
                 [[:white, :blue], [:blue]],
                 0,
                 0,
                 %{W: 1, U: 1}
               )

      # Stack accepts unit-keyed mana allocation alongside convoke
      convoke_creature =
        synthetic_card("Convoke Creature",
          mana_cost: %{G: 1, B: 1},
          colors: [:black, :green],
          abilities: [%{id: {:line, 1}, line: 1, kind: :keyword, keywords: [:convoke]}]
        )

      helper = synthetic_card("Green Helper", colors: [:green])

      {state, labels} =
        base_state(
          hand: [entry(:cc, convoke_creature)],
          battlefield: [entry(:h, helper)],
          mana_pool: %{}
        )

      # Put restricted black mana in Alice's mana pool
      alice = state.players.alice
      pool = Preme.ManaPool.add_restricted(alice.mana_pool, :B, {:type, :creature}, 1)
      state = %{state | players: %{state.players | alice: %{alice | mana_pool: pool}}}

      {:awaiting_input, :alice, pr, state_pay, _} =
        Engine.handle_action(state, :alice, {:cast_spell, oid_for(state, labels, :cc)})

      {:ok, state_cast, _} =
        Engine.handle_action(
          state_pay,
          :alice,
          {:respond, pr.id,
           %{pay: %{{:B, {:type, :creature}} => 1}, convoke: [oid_for(state_pay, labels, :h)]}}
        )

      assert length(Projection.omniscient(state_cast).stack) == 1
    end

    test "SpecialActions freezes library tops (CR 401.5), excludes self from PaymentPlanner, revalidates object, and uses CR 734.1 partial rollback (Finding 10)" do
      foreteller =
        synthetic_card("Foretell Card",
          mana_cost: %{U: 2},
          abilities: [%{id: {:line, 1}, line: 1, kind: :foretell, cost: %{U: 1}}]
        )

      top_card = synthetic_card("Top Card")

      {state, labels} =
        base_state(
          hand: [entry(:f, foreteller)],
          library: [entry(:top, top_card)]
        )

      f_oid = oid_for(state, labels, :f)
      top_oid = oid_for(state, labels, :top)

      {:awaiting_input, :alice, prompt, st_paying, _} =
        Engine.handle_action(state, :alice, {:special_action, f_oid, :foretell})

      # CR 401.5: Library tops are frozen during special action payment
      assert st_paying.frozen_library_tops[:alice] == top_oid

      # PaymentPlanner excludes ctx.object_id via self_leave_excluded
      assert {:error, :cannot_pay} = PaymentPlanner.plan(st_paying, :alice)

      # Simulate object leaving hand during :pay_mana -> payment must be rejected cleanly
      st_gone = %{
        st_paying
        | objects: Map.delete(st_paying.objects, f_oid),
          zones: Map.update!(st_paying.zones, {:hand, :alice}, &List.delete(&1, f_oid))
      }

      assert {:error, :object_no_longer_valid} =
               Engine.handle_action(st_gone, :alice, {:respond, prompt.id, %{pay: %{}}})

      # Cancelling after a non-reversible mana ability performs partial rollback & clears frozen tops
      {_, _, cont_ctx} = prompt.continuation

      non_rev_prompt = %{
        prompt
        | continuation: {SpecialActions, :handle_pay_mana, %{cont_ctx | non_reversible?: true}}
      }

      st_non_rev = %{st_paying | pending_prompt: non_rev_prompt}

      {:ok, st_cancelled, evs} =
        Engine.handle_action(st_non_rev, :alice, {:respond, prompt.id, :cancel})

      assert st_cancelled.frozen_library_tops == %{}
      assert Enum.any?(evs, &match?(%Events.ActionCancelled{}, &1))
    end

    test "Stack partial rollback restores unclaimed_next_spell_filter (Finding 11)" do
      spell = synthetic_card("Spell", mana_cost: %{generic: 2})
      elf = synthetic_card("Elf", colors: [:green])

      {state, labels} =
        base_state(
          hand: [entry(:sp, spell)],
          battlefield: [entry(:elf, elf)]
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

      {:awaiting_input, :alice, prompt, st_paying, _} =
        Engine.handle_action(state, :alice, {:cast_spell, oid_for(state, labels, :sp)})

      # Mark continuation as non-reversible to trigger :partial_rollback branch
      {mod, fun, cont_ctx} = prompt.continuation

      st_non_rev = %{
        st_paying
        | pending_prompt: %{
            prompt
            | continuation: {mod, fun, %{cont_ctx | non_reversible?: true}}
          }
      }

      {:ok, restored, _} =
        Engine.handle_action(st_non_rev, :alice, {:respond, prompt.id, :cancel})

      [restored_ce] = restored.continuous_effects
      assert restored_ce.unclaimed_next_spell_filter == :any
      assert is_nil(restored_ce.affected_object_ids)
    end
  end

  describe "Findings 12-21: Mechanics fixes" do
    test "copiable_values flattens MDFC/split/adventure-face-2 copies and preserves Adventure copy exceptions (Finding 12)" do
      f1 =
        synthetic_card("Front Spell",
          types: [:sorcery],
          mana_cost: %{U: 1},
          power: nil,
          toughness: nil
        )

      f2 =
        synthetic_card("Back Creature",
          types: [:creature],
          subtypes: ["Spirit"],
          mana_cost: nil,
          power: 3,
          toughness: 3
        )

      mdfc =
        synthetic_card("Front Spell // Back Creature",
          layout: "modal_dfc",
          types: [:sorcery],
          mana_cost: %{U: 1},
          power: nil,
          toughness: nil,
          faces: [f1, f2]
        )

      {state, labels} = base_state(battlefield: [entry(:m, mdfc)])
      m_oid = oid_for(state, labels, :m)
      state = %{state | objects: Map.update!(state.objects, m_oid, &%{&1 | active_face: 2})}

      copied = Layers.copiable_values(state, m_oid)
      assert copied.name == "Back Creature"
      assert copied.layout == "normal"
      assert copied.faces == []

      assert CardDefinition.effective_base(copied, :battlefield, 1) |> elem(0) |> Map.get(:name) ==
               "Back Creature"
    end

    test "TurnedFaceUp runs through Replacements against face-up characteristics (Finding 13)" do
      green_mega =
        synthetic_card("Green Megamorph",
          mana_cost: %{G: 2},
          colors: [:green],
          power: 1,
          toughness: 1,
          abilities: [
            %{id: {:line, 1}, line: 1, kind: :morph, cost: [{:mana, %{}}], megamorph?: true},
            %{
              id: {:line, 2},
              line: 2,
              kind: :replacement,
              event: :turned_face_up,
              applies_to: :self,
              replace_with: {:enters_with_counters, "+1/+1", 1}
            }
          ]
        )

      green_doubler =
        synthetic_card("Green Counter Doubler",
          types: [:enchantment],
          power: nil,
          toughness: nil,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :replacement,
              pattern: {:put_counters, {:and, [:permanent, {:color, :green}]}},
              modification: {:multiply_amount, 2}
            }
          ]
        )

      {state, labels} =
        base_state(battlefield: [entry(:gm, green_mega), entry(:gd, green_doubler)])

      gm_oid = oid_for(state, labels, :gm)

      state = %{
        state
        | objects:
            Map.update!(state.objects, gm_oid, fn o ->
              %{o | face_down?: true, meta: %{o.meta | face_down_kind: :megamorph}}
            end)
      }

      {:awaiting_input, :alice, rep_prompt, state_rep, _} =
        Engine.handle_action(state, :alice, {:special_action, gm_oid, :turn_face_up})

      assert rep_prompt.kind == :choose_replacement
      first_cand_id = hd(rep_prompt.options.candidates).id

      {:ok, state_up, _} =
        Engine.handle_action(state_rep, :alice, {:respond, rep_prompt.id, first_cand_id})

      # Megamorph (+1) + self as_turned_face_up (+1) = 2, then green doubler (*2) sees face-up green -> 4!
      assert state_up.objects[gm_oid].counters["+1/+1"] == 4

      # Validator rejects unsupported :turned_face_up transforms
      bad_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :replacement,
        event: :turned_face_up,
        applies_to: :self,
        replace_with: :enters_tapped
      }

      assert {:error, {:unsupported_turned_face_up_replacement, :enters_tapped, _}} =
               Validator.validate_ability(bad_ab)
    end

    test "Layer 3 set_name clears split names; layer filter ctx includes face_down?/base; :has_adventure is false when face_down? (Finding 17)" do
      f1 =
        synthetic_card("Left", types: [:instant], mana_cost: %{R: 1}, power: nil, toughness: nil)

      f2 =
        synthetic_card("Right", types: [:instant], mana_cost: %{W: 1}, power: nil, toughness: nil)

      split =
        synthetic_card("Left // Right",
          layout: "split",
          types: [:instant],
          faces: [f1, f2]
        )

      adv =
        synthetic_card("Giant // Stomp",
          layout: "adventure",
          faces: [
            synthetic_card("Giant"),
            synthetic_card("Stomp",
              types: [:instant],
              subtypes: ["Adventure"],
              power: nil,
              toughness: nil
            )
          ]
        )

      {state, labels} = base_state(hand: [entry(:sp, split)], battlefield: [entry(:adv, adv)])
      sp_oid = oid_for(state, labels, :sp)
      adv_oid = oid_for(state, labels, :adv)

      {ce_id, state} = GameState.allocate_effect_id(state)
      {ts, state} = GameState.allocate_timestamp(state)

      rename_ce = %ContinuousEffect{
        id: ce_id,
        source_object_id: adv_oid,
        controller_id: :alice,
        timestamp: ts,
        duration: :until_end_of_turn,
        affected_object_ids: MapSet.new([sp_oid]),
        modifications: [{:layer3, {:set_name, "Renamed"}}]
      }

      state = %{state | continuous_effects: [rename_ce]}
      sp_chars = Layers.evaluate_object(state, sp_oid)
      assert sp_chars.name == "Renamed"
      assert sp_chars.names == nil

      # :has_adventure predicate must return false when face_down?: true
      assert Predicate.matches_object?(%{}, :has_adventure, %{base: adv, face_down?: false}) ==
               true

      assert Predicate.matches_object?(%{}, :has_adventure, %{base: adv, face_down?: true}) ==
               false
    end

    test "multiple madness instances produce distinct replacement candidates and preserve non-mana costs (Finding 18)" do
      multi_mad =
        synthetic_card("Double Madness",
          mana_cost: %{B: 3},
          abilities: [
            %{id: {:line, 1}, line: 1, kind: :madness, cost: [{:mana, %{B: 1}}]},
            %{id: {:line, 2}, line: 2, kind: :madness, cost: [{:pay_life, 3}]}
          ]
        )

      {state, labels} = base_state(hand: [entry(:mm, multi_mad)])
      mm_oid = oid_for(state, labels, :mm)

      move = %Events.MoveZone{
        object_id: mm_oid,
        to: {:graveyard, :alice},
        controller_id: :alice,
        reason: :effect,
        discard?: true,
        position: :top
      }

      # Two distinct madness instances must prompt replacement order choice
      assert {:choose, :alice, :choose_replacement, opts, _plan} =
               Replacements.plan_batch(state, [move])

      assert length(opts.candidates) == 2

      # Non-mana madness cost preserved in Stack
      {state_ex, labels_ex} = base_state(exile: [entry(:mm, multi_mad)])
      ex_oid = oid_for(state_ex, labels_ex, :mm)

      {:ok, st_cast, _} =
        Engine.handle_action(
          state_ex,
          :alice,
          {:cast_spell, ex_oid, %{using: :madness, madness_cost: [{:pay_life, 3}]}}
        )

      assert Projection.omniscient(st_cast).players.alice.life == 17
    end

    test "plotted and foretold multi-face cards can be cast as face 2 (Finding 19)" do
      f1 = synthetic_card("Main Creature", mana_cost: %{G: 2})

      f2 =
        synthetic_card("Side Adventure",
          types: [:sorcery],
          subtypes: ["Adventure"],
          mana_cost: %{G: 1},
          power: nil,
          toughness: nil,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :spell,
              effect: {:change_life, :gain, :controller, 1}
            }
          ]
        )

      adv =
        synthetic_card("Main Creature // Side Adventure", layout: "adventure", faces: [f1, f2])

      {state, labels} = base_state(exile: [entry(:p, adv), entry(:ft, adv)], extra: %{})
      state = %{state | turn_number: 3}
      p_oid = oid_for(state, labels, :p)
      ft_oid = oid_for(state, labels, :ft)

      state = %{
        state
        | objects:
            state.objects
            |> Map.update!(p_oid, &%{&1 | meta: %{&1.meta | plotted_turn: 1}})
            |> Map.update!(
              ft_oid,
              &%{
                &1
                | face_down?: true,
                  meta: %{
                    &1.meta
                    | face_down_kind: :foretold,
                      foretold_turn: 1,
                      foretold_cost: %{}
                  }
              }
            )
      }

      assert {:ok, _, _} =
               Engine.handle_action(state, :alice, {:cast_spell, p_oid, %{using: :plot, face: 2}})

      assert {:ok, _, _} =
               Engine.handle_action(
                 state,
                 :alice,
                 {:cast_spell, ft_oid, %{using: :foretell, face: 2}}
               )
    end

    test "Suspend honors :conditional_flash_cost timing and enforces CR 205.4e legendary sorcery restriction (Finding 20)" do
      flash_susp =
        synthetic_card("Flash Cost Suspend",
          types: [:sorcery],
          power: nil,
          toughness: nil,
          abilities: [
            %{id: {:line, 1}, line: 1, kind: :suspend, count: 1, cost: %{}},
            %{id: {:line, 2}, line: 2, kind: :conditional_flash_cost, cost: %{generic: 2}}
          ]
        )

      leg_susp =
        synthetic_card("Legendary Suspend",
          supertypes: [:legendary],
          types: [:sorcery],
          power: nil,
          toughness: nil,
          abilities: [%{id: {:line, 1}, line: 1, kind: :suspend, count: 1, cost: %{}}]
        )

      # Bob's turn (not sorcery speed), Alice has priority: conditional_flash_cost permits suspend
      {state_opp, labels_opp} =
        base_state(
          [hand: [entry(:fs, flash_susp)]],
          [],
          %{active_player_id: :bob}
        )

      state_opp = %{state_opp | priority_player_id: :alice}

      assert {:ok, _, _} =
               Engine.handle_action(
                 state_opp,
                 :alice,
                 {:special_action, oid_for(state_opp, labels_opp, :fs), :suspend}
               )

      # Own main phase without a legendary creature/planeswalker: legendary sorcery cannot be suspended
      {state_leg, labels_leg} = base_state(hand: [entry(:ls, leg_susp)])

      assert {:error, :legendary_spell_requires_legendary_creature_or_planeswalker} =
               Engine.handle_action(
                 state_leg,
                 :alice,
                 {:special_action, oid_for(state_leg, labels_leg, :ls), :suspend}
               )
    end

    test "Engine.play_land on exiled Land // Adventure with explicit :with falls through to permission lookup (Finding 21)" do
      land_f1 =
        synthetic_card("Adv Land", types: [:land], mana_cost: nil, power: nil, toughness: nil)

      adv_f2 =
        synthetic_card("Adv Spell",
          types: [:instant],
          subtypes: ["Adventure"],
          mana_cost: %{R: 1},
          power: nil,
          toughness: nil
        )

      land_adv =
        synthetic_card("Adv Land // Adv Spell",
          layout: "adventure",
          types: [:land],
          faces: [land_f1, adv_f2]
        )

      perm_src =
        synthetic_card("Exile Land Perm", types: [:enchantment], power: nil, toughness: nil)

      {state, labels} =
        base_state(
          exile: [entry(:la, land_adv)],
          battlefield: [entry(:ps, perm_src)]
        )

      la_oid = oid_for(state, labels, :la)
      ps_oid = oid_for(state, labels, :ps)
      {ce_id, state} = GameState.allocate_effect_id(state)
      {ts, state} = GameState.allocate_timestamp(state)

      perm_ce = %ContinuousEffect{
        id: ce_id,
        source_object_id: ps_oid,
        controller_id: :alice,
        timestamp: ts,
        duration: :until_end_of_turn,
        filter: {:player, :you},
        affected_object_ids: MapSet.new([la_oid]),
        modifications: [
          {:rule,
           {:play_permission,
            %{
              from: :exile,
              filter: :affected,
              allow_lands?: true,
              as_adventure?: false
            }}}
        ]
      }

      state = %{
        state
        | continuous_effects: [perm_ce],
          objects:
            Map.update!(
              state.objects,
              la_oid,
              &%{&1 | meta: %{&1.meta | on_adventure_for: :alice}}
            )
      }

      assert {:ok, after_play, _} =
               Engine.handle_action(state, :alice, {:play_land, la_oid, %{face: 1, with: ps_oid}})

      assert after_play.objects[oid_for(after_play, labels, :la)].zone == :battlefield
    end
  end

  describe "Findings 14-31: Core & minor fixes" do
    test "the self-reference block template has one match", %{library: library} do
      name = "Sample Brigade"

      [ability] =
        Normalizer.normalize(
          "Sample Brigade can block an additional creature each combat.",
          %{name: name, types: [:creature]}
        )

      assert [_] = Matcher.all_matches(library, ability)
    end

    @tag :snapshot
    test "multi-block and optional and mandatory copy templates are unambiguous", %{
      library: library
    } do
      names = ["Brave the Sands", "Cenn's Tactician", "Gorion, Wise Mentor", "Lucky Clover"]
      [file] = Path.wildcard("data/scryfall/oracle-cards-*.jsonl.gz")

      cards =
        file
        |> File.stream!(:line, [:compressed])
        |> Stream.map(&JSON.decode!/1)
        |> Stream.filter(&(&1["name"] in names))
        |> Map.new(&{&1["name"], &1["oracle_text"]})

      for {name, type} <- Enum.zip(names, [:enchantment, :creature, :creature, :artifact]) do
        text = cards |> Map.fetch!(name) |> String.split("\n") |> List.last()
        # Exercise the same Adventure filter with and without optional copying.
        text = String.replace(text, "Adventure instant or sorcery spell", "Adventure spell")
        [ab] = Normalizer.normalize(text, %{name: name, types: [type]})
        assert [_] = Matcher.all_matches(library, ab)
      end
    end

    test "CardStore prioritizes standard cards over low-priority funny cards by name (Finding 15)" do
      funny = %{
        synthetic_card("Fast // Furious", layout: "split")
        | oracle_id: "funny-id",
          supported?: false
      }

      real = %{
        synthetic_card("Fast // Furious", layout: "split")
        | oracle_id: "real-id",
          supported?: true
      }

      store =
        CardStore.new([])
        |> CardStore.put(funny, low_priority?: true)
        |> CardStore.put(real, low_priority?: false)

      assert store.by_name["Fast // Furious"].oracle_id == "real-id"
      assert store.by_name["Fast // Furious"].supported? == true
    end

    test "IR.Eval propagates illegal target slot through {:objects_in, {:hand_of, slot}, pred} (Finding 22)" do
      {state, _labels} = base_state(hand: [entry(:c, synthetic_card("Bear"))])

      res =
        Eval.resolve_objects(
          state,
          {:objects_in, {:hand_of, {:slot, :t1}}, :any},
          %{
            controller_id: :alice,
            valid_targets: %{t1: []},
            chosen_targets: %{t1: [{:player, :bob}]}
          },
          %{}
        )

      assert res == []
    end

    test "madness_graveyard_links survives TurnStarted and kept-LKI pruning (Finding 24)" do
      {state, _labels} = base_state([])

      state = %{
        state
        | lki: %{
            10 => %Preme.LKI{
              object_id: 10,
              entity_id: 10,
              owner_id: :alice,
              controller_id: :alice,
              zone: :exile,
              timestamp: 1,
              characteristics: %{},
              linked_exiled_ids: [50]
            }
          },
          pending_triggers: [%{source_object_id: 10}],
          turn_history: %{state.turn_history | madness_graveyard_links: %{50 => 99}}
      }

      # Survives TurnStarted
      {after_turn, _} =
        EventPipeline.apply_all(state, [
          %Events.TurnStarted{turn_number: 2, active_player_id: :bob}
        ])

      assert after_turn.turn_history.madness_graveyard_links == %{50 => 99}

      # Survives prune_lki when referenced through a kept LKI entry
      pruned = GameState.prune_lki(after_turn)
      assert pruned.turn_history.madness_graveyard_links == %{50 => 99}
    end

    test "TurnedFaceUp allocates fresh CR 613.7f timestamp so newly face-up World permanent beats older World permanent (Finding 25)" do
      world_face_down =
        synthetic_card("Morph World",
          supertypes: [:world],
          types: [:enchantment],
          power: nil,
          toughness: nil,
          abilities: [%{id: {:line, 1}, line: 1, kind: :morph, cost: [{:mana, %{}}]}]
        )

      world_existing =
        synthetic_card("Older World",
          supertypes: [:world],
          types: [:enchantment],
          power: nil,
          toughness: nil
        )

      {state, labels} =
        base_state(battlefield: [entry(:wfd, world_face_down), entry(:wold, world_existing)])

      wfd_oid = oid_for(state, labels, :wfd)
      wold_oid = oid_for(state, labels, :wold)

      state = %{
        state
        | objects:
            state.objects
            |> Map.update!(wfd_oid, fn o ->
              %{
                o
                | timestamp: 1,
                  face_down?: true,
                  meta: %{o.meta | face_down_kind: :morph, move_batch_id: 1}
              }
            end)
            |> Map.update!(wold_oid, fn o ->
              %{o | timestamp: 2, meta: %{o.meta | move_batch_id: 2}}
            end)
      }

      {:ok, after_flip, _} =
        Engine.handle_action(state, :alice, {:special_action, wfd_oid, :turn_face_up})

      assert after_flip.objects[wfd_oid].timestamp > 2

      assert Projection.omniscient(after_flip).objects[oid_for(after_flip, labels, :wfd)].zone ==
               :battlefield

      assert Projection.omniscient(after_flip).objects[oid_for(after_flip, labels, :wold)].zone ==
               :graveyard
    end

    test "fast_characteristics synthesizes keyword counter triggers and ignores face-down exile counters (Finding 26)" do
      card = synthetic_card("Exalted Counter Bear")
      {state, labels} = base_state(battlefield: [entry(:b, card)], exile: [entry(:ex, card)])
      b_oid = oid_for(state, labels, :b)
      ex_oid = oid_for(state, labels, :ex)

      state = %{
        state
        | objects:
            state.objects
            |> Map.update!(b_oid, &%{&1 | counters: %{"exalted" => 1}})
            |> Map.update!(ex_oid, &%{&1 | face_down?: true, counters: %{"flying" => 1}})
      }

      b_chars = Layers.fast_characteristics(state.objects[b_oid])
      assert Enum.any?(b_chars.abilities, &(&1.kind == :triggered))

      ex_chars = Layers.evaluate_object(state, ex_oid)
      refute :flying in ex_chars.keywords
    end

    test "GameState.from_binary rejects invalid object meta or active_face (Finding 27b)" do
      {state, labels} = base_state(battlefield: [entry(:c, synthetic_card("Bear"))])
      oid = oid_for(state, labels, :c)
      bad_state = %{state | objects: Map.update!(state.objects, oid, &%{&1 | active_face: 3})}
      bin = GameState.to_binary(bad_state)
      assert {:error, :invalid_saved_state} = GameState.from_binary(bin)
    end

    test "Validator rejects copy_spell outside cast_spell/mana_spent and X in buyback/madness (Finding 28)" do
      bad_copy = %{
        id: {:line, 1},
        line: 1,
        kind: :triggered,
        event: :dies,
        filter: :self,
        effect: {:copy_spell, :triggering_object, %{new_targets?: true}}
      }

      assert {:error, {:invalid_copy_spell_context, _}} = Validator.validate_ability(bad_copy)

      bad_bb = %{id: {:line, 1}, line: 1, kind: :buyback, cost: [{:mana, %{X: 1}}]}
      bad_mad = %{id: {:line, 1}, line: 1, kind: :madness, cost: [{:mana, %{X: 1}}]}

      assert {:error, {:unsupported_x_in_spell_cost, _}} = Validator.validate_ability(bad_bb)
      assert {:error, {:unsupported_x_in_spell_cost, _}} = Validator.validate_ability(bad_mad)
    end

    test "Combat suppresses unnecessary shared-blocker trample prompt when combined power <= toughness (Finding 29)" do
      {state, _, _} = shared_blocker(10)
      assert {:ok, _after_dmg, _} = Engine.handle_action(state, :bob, :pass_priority)
    end

    test "combined damage validation counts the two forced points actually dealt" do
      {state, trampler, wall} = shared_blocker(3)

      assert {:awaiting_input, :alice, prompt, choice, _} =
               Engine.handle_action(state, :bob, :pass_priority)

      for assigned <- 0..2 do
        answer = %{trampler => %{wall => assigned, {:player, :bob} => 2 - assigned}}
        result = Engine.handle_action(choice, :alice, {:respond, prompt.id, answer})

        if assigned == 0 do
          assert {:error, {:trample_less_than_lethal, ^wall}} = result
        else
          assert {:ok, after_damage, events} = result
          assert after_damage.players.bob.life == choice.players.bob.life - (2 - assigned)

          assert (for %Preme.Events.DealDamage{target: {:object, ^wall}, amount: n} <- events,
                      reduce: 0 do
                    total -> total + n
                  end) == 2 + assigned
        end
      end
    end

    test "one point of deathtouch cannot trample over a wall with only two ordinary points assigned" do
      {state, _, _} = shared_blocker(4, 1, [:trample, :deathtouch])
      assert {:ok, after_damage, events} = Engine.handle_action(state, :bob, :pass_priority)
      assert after_damage.players.bob.life == state.players.bob.life
      assert Enum.count(events, &match?(%Preme.Events.DealDamage{}, &1)) == 2
    end

    defp shared_blocker(toughness, power \\ 2, keywords \\ [:trample]) do
      trample_2_2 =
        synthetic_card("Small Trampler",
          power: power,
          toughness: 2,
          abilities: [%{id: {:line, 1}, line: 1, kind: :keyword, keywords: keywords}]
        )

      vanilla_2_2 = synthetic_card("Vanilla", power: 2, toughness: 2)

      wall_0_10 =
        synthetic_card("Giant Multi Wall",
          power: 0,
          toughness: toughness,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :static,
              filter: :self,
              modifications: [{:rule, :block_any_number}]
            }
          ]
        )

      {state, labels} =
        base_state(
          [battlefield: [entry(:t, trample_2_2), entry(:v, vanilla_2_2)]],
          [battlefield: [entry(:w, wall_0_10)]],
          %{step: :beginning_of_combat}
        )

      t_oid = oid_for(state, labels, :t)
      v_oid = oid_for(state, labels, :v)
      w_oid = oid_for(state, labels, :w)

      {:ok, state, _} = Engine.handle_action(state, :alice, :pass_priority)

      {:awaiting_input, :alice, atk_pr, state, _} =
        Engine.handle_action(state, :bob, :pass_priority)

      {:ok, state, _} =
        Engine.handle_action(
          state,
          :alice,
          {:respond, atk_pr.id, %{t_oid => {:player, :bob}, v_oid => {:player, :bob}}}
        )

      {:ok, state, _} = Engine.handle_action(state, :alice, :pass_priority)

      {:awaiting_input, :bob, blk_pr, state, _} =
        Engine.handle_action(state, :bob, :pass_priority)

      {:ok, state, _} =
        Engine.handle_action(state, :bob, {:respond, blk_pr.id, %{w_oid => [t_oid, v_oid]}})

      {:ok, state, _} = Engine.handle_action(state, :alice, :pass_priority)

      {state, t_oid, w_oid}
    end

    test "Finding 31 minor items: split non_mana_name_blocked?, adventure guard, source_zones, prospective until_control_changes, face-down mana_cost nil" do
      # 31a: RuleEffects.non_mana_name_blocked? accepts split name list
      rules = %RuleEffects{blocked_non_mana_names: MapSet.new(["Furious"])}
      assert RuleEffects.non_mana_name_blocked?(rules, ["Fast", "Furious"]) == true
      assert RuleEffects.non_mana_name_blocked?(rules, ["Spite", "Malice"]) == false

      # 31b: CardLoader rejects layout "adventure" when face 2 lacks "Adventure" subtype
      raw_bad_adv = %{
        "oracle_id" => "bad-adv",
        "name" => "Foo // Bar",
        "layout" => "adventure",
        "card_faces" => [
          %{
            "name" => "Foo",
            "mana_cost" => "{1}",
            "type_line" => "Creature — Human",
            "power" => "1",
            "toughness" => "1",
            "oracle_text" => ""
          },
          %{"name" => "Bar", "mana_cost" => "{1}", "type_line" => "Instant", "oracle_text" => ""}
        ]
      }

      parsed_bad = CardLoader.parse_card(raw_bad_adv)
      assert parsed_bad.supported? == false
      assert parsed_bad.unsupported_reason == {:unsupported_layout, :non_adventure_second_face}

      # 31c: Characteristics.source_zones covers Batch T structured kinds and stack keywords
      assert Characteristics.source_zones(%{kind: :buyback}) == [:stack]
      assert Characteristics.source_zones(%{kind: :madness}) == [:hand]
      assert :stack in Characteristics.source_zones(%{kind: :keyword, keywords: [:convoke]})
      assert :stack in Characteristics.source_zones(%{kind: :keyword, keywords: [:improvise]})
      assert :stack in Characteristics.source_zones(%{kind: :keyword, keywords: [:delve]})

      # 31d: Layers.prospective drops {:until_control_changes, orig} when entering under another controller
      {state, labels} = base_state(hand: [entry(:c, synthetic_card("Spell Creature"))])

      {:ok, state, _} =
        Engine.handle_action(state, :alice, {:cast_spell, oid_for(state, labels, :c)})

      sp_oid = oid_for(state, labels, :c)
      {ce_id, state} = GameState.allocate_effect_id(state)
      {ts, state} = GameState.allocate_timestamp(state)

      haste_ce = %ContinuousEffect{
        id: ce_id,
        source_object_id: sp_oid,
        controller_id: :alice,
        timestamp: ts,
        duration: {:until_control_changes, :alice},
        affected_object_ids: MapSet.new([sp_oid]),
        modifications: [{:layer6, {:grant_keyword, :haste}}]
      }

      state = %{state | continuous_effects: [haste_ce]}
      template = %{state.objects[sp_oid] | controller_id: :bob}
      prosp_chars = Layers.prospective(state, template)
      refute :haste in prosp_chars.keywords

      # 31e: IR.Eval LKI fallbacks for :was_foretold? and {:cast_from_zone, _}
      lki_state = %{
        state
        | lki: %{
            999 => %Preme.LKI{
              object_id: 999,
              entity_id: 999,
              owner_id: :alice,
              controller_id: :alice,
              zone: :stack,
              timestamp: 1,
              characteristics: %{},
              stack_data: %{was_foretold?: true, cast_from_zone: :exile, convoked_by: [1, 2]}
            }
          }
      }

      assert Eval.eval_bool(lki_state, :was_foretold?, %{source_object_id: 999}, %{}) == true

      assert Eval.eval_bool(lki_state, {:cast_from_zone, :exile}, %{source_object_id: 999}, %{}) ==
               true
    end
  end
end
