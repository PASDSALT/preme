defmodule Preme.OptionalXPaymentP13Test do
  @moduledoc """
  Synthetic P13 regression suite for replayable optional `{X}` payments,
  optional-amount prompt descriptors, and v4 Attempt/Reproducer round-trips.
  """
  use ExUnit.Case, async: true

  alias Preme.{
    CardDefinition,
    CardStore,
    Effects.VM,
    Engine,
    Events,
    ManaCost,
    ManaPool,
    PaymentPlanner,
    Projection,
    Prompt
  }

  alias Preme.Playtest.{Attempt, Auto, Policy.Heuristic, Reproducer, Runner, Session}

  @moduletag :tmp_dir

  # --- Synthetic card & setup helpers ---

  defp card(name, opts) do
    mc = Keyword.get(opts, :mana_cost, %{})
    mv = Keyword.get(opts, :mana_value, if(is_map(mc), do: ManaCost.mana_value(mc), else: 0))

    %CardDefinition{
      oracle_id: "p13-#{name}",
      name: name,
      layout: Keyword.get(opts, :layout, "normal"),
      mana_cost: mc,
      mana_value: mv,
      colors: Keyword.get(opts, :colors, []),
      supertypes: Keyword.get(opts, :supertypes, []),
      types: Keyword.get(opts, :types, [:creature]),
      subtypes: Keyword.get(opts, :subtypes, []),
      power: Keyword.get(opts, :power, nil),
      toughness: Keyword.get(opts, :toughness, nil),
      loyalty: Keyword.get(opts, :loyalty, nil),
      station_pt: nil,
      abilities: Keyword.get(opts, :abilities, []),
      faces: Keyword.get(opts, :faces, []),
      supported?: true
    }
  end

  defp basic_land(name, subtype) do
    card(name, supertypes: [:basic], types: [:land], subtypes: [subtype])
  end

  defp synthetic_tomb(name \\ "Synthetic Tomb") do
    card(name,
      types: [:land],
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          mana_ability?: true,
          source_zones: [:battlefield],
          cost: [:tap],
          effect: {:seq, [{:add_mana, :C, 2}, {:deal_damage, :controller, 2}]},
          text: "{T}: Add {C}{C}. #{name} deals 2 damage to you."
        }
      ]
    )
  end

  defp red_painland do
    card("Red Painland",
      types: [:land],
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          mana_ability?: true,
          source_zones: [:battlefield],
          cost: [:tap],
          effect: {:seq, [{:add_mana, :R, 1}, {:deal_damage, :controller, 1}]},
          text: "{T}: Add {R}. Red Painland deals 1 damage to you."
        }
      ]
    )
  end

  defp double_colorless_rock do
    card("Double Rock",
      types: [:artifact],
      mana_cost: %{generic: 1},
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          mana_ability?: true,
          source_zones: [:battlefield],
          cost: [:tap],
          effect: {:add_mana, :C, 2},
          text: "{T}: Add {C}{C}."
        }
      ]
    )
  end

  defp angel_only_source do
    card("Angel Fountain",
      types: [:artifact],
      mana_cost: %{W: 1},
      colors: [:white],
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          mana_ability?: true,
          source_zones: [:battlefield],
          cost: [:tap],
          effect: {:add_mana, :W, 1, %{only_for: {:subtype, "Angel"}}},
          text: "{T}: Add {W}. Spend this mana only to cast an Angel spell."
        }
      ]
    )
  end

  defp optional_well do
    card("Optional Well",
      types: [:land],
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          mana_ability?: true,
          source_zones: [:battlefield],
          cost: [:tap],
          effect: {:may, :controller, {:add_mana, :C, 1}},
          text: "{T}: You may add {C}."
        }
      ]
    )
  end

  defp x_blaze_spell do
    card("X Blaze",
      types: [:sorcery],
      mana_cost: %{X: 1, R: 1},
      colors: [:red],
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :spell,
          effect: {:change_life, :gain, :controller, :x}
        }
      ]
    )
  end

  defp simple_sorcery(name, mana_cost) do
    card(name,
      types: [:sorcery],
      mana_cost: mana_cost,
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :spell,
          effect: {:change_life, :gain, :controller, 1}
        }
      ]
    )
  end

  defp optional_x_draw_sorcery(name \\ "Optional X Decree") do
    card(name,
      types: [:sorcery],
      mana_cost: %{},
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :spell,
          effect:
            {:may_pay_cost, :controller, [{:mana, %{X: 1}}],
             %{
               if_paid:
                 {:seq,
                  [
                    {:change_life, :gain, :controller, 1},
                    {:draw_cards, :each_opponent, :x}
                  ]},
               if_not_paid: {:change_life, :lose, :controller, 5}
             }}
        }
      ]
    )
  end

  defp fixed_optional_sorcery(name \\ "Fixed Optional Tax") do
    card(name,
      types: [:sorcery],
      mana_cost: %{},
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :spell,
          effect:
            {:may_pay_cost, :controller, [{:mana, %{generic: 2}}],
             %{
               if_paid: {:draw_cards, :each_opponent, 2},
               if_not_paid: {:change_life, :lose, :controller, 5}
             }}
        }
      ]
    )
  end

  defp filler_card(name \\ "Blank Relic") do
    card(name, types: [:artifact], mana_cost: %{generic: 9})
  end

  defp setup_game(alice_opts, bob_opts \\ []) do
    {:ok, state, labels} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: :alice,
        step: :precombat_main,
        players: %{
          alice: Map.merge(%{name: "Alice", life: 20}, Map.new(alice_opts)),
          bob: Map.merge(%{name: "Bob", life: 20}, Map.new(bob_opts))
        }
      })

    {state, labels}
  end

  defp oid_for(state, labels, label),
    do: Projection.omniscient(state).entity_to_object[labels[label]]

  defp open_optional_x(state, costs \\ [{:mana, %{X: 1}}]) do
    {:awaiting_input, :alice, %Prompt{kind: :pay_optional_cost} = prompt, opt_state, _} =
      VM.run(
        state,
        {:may_pay_cost, :controller, costs,
         %{
           if_paid:
             {:seq,
              [{:change_life, :gain, :controller, 1}, {:change_life, :gain, :controller, :x}]},
           if_not_paid: {:change_life, :lose, :controller, 5}
         }},
        %{controller_id: :alice, source_object_id: nil}
      )

    {prompt, opt_state}
  end

  defp open_reflexive_optional_x(state, costs \\ [{:mana, %{X: 1}}]) do
    {:awaiting_input, :alice, %Prompt{kind: :pay_optional_cost} = prompt, opt_state, _} =
      VM.run(
        state,
        {:may_pay_cost, :controller, costs,
         {:reflexive_trigger,
          %{effect: {:change_life, :gain, :controller, :x}, text: "When you do, gain X life."}}},
        %{controller_id: :alice, source_object_id: nil}
      )

    {prompt, opt_state}
  end

  defp open_fixed_optional(state, costs \\ [{:mana, %{generic: 2}}]) do
    {:awaiting_input, :alice, %Prompt{kind: :pay_optional_cost} = prompt, opt_state, _} =
      VM.run(
        state,
        {:may_pay_cost, :controller, costs,
         %{
           if_paid: {:change_life, :gain, :controller, 3},
           if_not_paid: {:change_life, :lose, :controller, 5}
         }},
        %{controller_id: :alice, source_object_id: nil}
      )

    {prompt, opt_state}
  end

  # Starts a real card-deck game where Alice always opens with all cards in `alice_cards`
  # and plays a land + casts a {0} sorcery into its `:pay_optional_cost` prompt.
  defp start_deck_game_to_optional_prompt(alice_cards, bob_cards, store, seed) do
    decks = %{alice: alice_cards, bob: bob_cards}
    turn_order = [:alice, :bob]
    {:awaiting_input, _, _, state, _} = Attempt.new_game(store, decks, turn_order, seed)
    session = Session.new()
    acc = %{state: state, session: session, attempts: [], action_log: [], events: []}

    # Pregame: whoever won the coin flip chooses :alice to go first; both keep; advance to T1 main.
    chooser = acc.state.pending_prompt.player_id

    acc =
      acc
      |> run_step(chooser, {:respond, acc.state.pending_prompt.id, :alice}, card_store: store)
      |> then(
        &run_step(
          &1,
          &1.state.pending_prompt.player_id,
          {:respond, &1.state.pending_prompt.id, :keep},
          card_store: store
        )
      )
      |> then(
        &run_step(
          &1,
          &1.state.pending_prompt.player_id,
          {:respond, &1.state.pending_prompt.id, :keep},
          card_store: store
        )
      )
      |> drain_opening_hands(store)
      |> pass_until_turn_main(store, 1)

    # Play every Synthetic Tomb in Alice's hand (up to 1 per turn; pass turns if more than 1).
    tomb_oids =
      Enum.filter(acc.state.zones[{:hand, :alice}], fn oid ->
        acc.state.objects[oid].base.name =~ "Synthetic Tomb"
      end)

    acc =
      case tomb_oids do
        [first_tomb] ->
          run_step(acc, :alice, {:play_land, first_tomb}, card_store: store)

        [first_tomb, second_tomb] ->
          acc
          |> run_step(:alice, {:play_land, first_tomb}, card_store: store)
          |> advance_to_next_alice_main(store)
          |> run_step(:alice, {:play_land, second_tomb}, card_store: store)
      end

    spell_oid =
      Enum.find(acc.state.zones[{:hand, :alice}], fn oid ->
        :sorcery in acc.state.objects[oid].base.types
      end)

    acc =
      acc
      |> run_step(:alice, {:cast_spell, spell_oid, %{using: :normal}}, card_store: store)
      |> then(&run_step(&1, :alice, :pass_priority, card_store: store))
      |> then(&run_step(&1, :bob, :pass_priority, card_store: store))

    assert %Prompt{kind: :pay_optional_cost, player_id: :alice} = acc.state.pending_prompt
    {acc, decks}
  end

  defp drain_opening_hands(acc, store) do
    case acc.state.pending_prompt do
      %Prompt{kind: :opening_hand, player_id: pid, id: id} ->
        acc
        |> run_step(pid, {:respond, id, []}, card_store: store)
        |> drain_opening_hands(store)

      _ ->
        acc
    end
  end

  defp advance_to_next_alice_main(acc, store) do
    target_turn = acc.state.turn_number + 2
    pass_until_turn_main(acc, store, target_turn)
  end

  defp pass_until_turn_main(acc, store, target_turn) do
    st = acc.state

    if st.turn_number >= target_turn and st.active_player_id == :alice and
         st.phase == :precombat_main and st.pending_prompt == nil and
         st.priority_player_id == :alice do
      acc
    else
      acc =
        case st.pending_prompt do
          %Prompt{kind: :declare_attackers, player_id: pid, id: id} ->
            run_step(acc, pid, {:respond, id, %{}}, card_store: store)

          %Prompt{
            kind: :cleanup_discard,
            player_id: pid,
            id: id,
            options: %{hand: hand, count: n}
          } ->
            pick =
              hand
              |> Enum.reject(fn oid ->
                obj = st.objects[oid]
                obj.base.name =~ "Synthetic Tomb" or :sorcery in obj.base.types
              end)
              |> Enum.take(n)

            run_step(acc, pid, {:respond, id, pick}, card_store: store)

          nil ->
            run_step(acc, st.priority_player_id, :pass_priority, card_store: store)
        end

      pass_until_turn_main(acc, store, target_turn)
    end
  end

  defp run_step(acc, pid, action, opts) do
    {result, record, session} = Session.run(acc.session, acc.state, pid, action, opts)

    case result do
      {:ok, next_state, events} ->
        %{
          acc
          | state: next_state,
            session: session,
            attempts: acc.attempts ++ [record],
            action_log: acc.action_log ++ [{pid, action}],
            events: acc.events ++ [{record.attempt_index, events}]
        }

      {:error, _reason} ->
        %{
          acc
          | session: session,
            attempts: acc.attempts ++ [record]
        }
    end
  end

  defp to_bundle_result(acc, seed) do
    %{
      seed: seed,
      turn_order: [:alice, :bob],
      attempts: acc.attempts,
      action_log: acc.action_log,
      status: if(acc.state.status == :finished, do: :finished, else: :step_limit),
      outcome: acc.state.outcome,
      turns: acc.state.turn_number,
      steps: acc.session.step,
      findings: [],
      audit_flags: [],
      transcript: []
    }
  end

  defp replay_decoded_bundle(etf_path, store) do
    bundle = etf_path |> File.read!() |> :erlang.binary_to_term()

    decks =
      Map.new(bundle.deck_names, fn {pid, names} ->
        {pid,
         Enum.map(names, fn name ->
           {:ok, c} = CardStore.fetch_by_name(store, name)
           c
         end)}
      end)

    {:awaiting_input, _, _, init_state, _} =
      Attempt.new_game(store, decks, bundle.turn_order, bundle.seed)

    Enum.reduce(bundle.attempts, {init_state, Session.new(), [], []}, fn expected,
                                                                         {st, sess, recs, evs} ->
      opts = [card_store: store, manland_exclude_oid: expected[:manland_exclude_oid]]
      {res, rec, next_sess} = Session.run(sess, st, expected.player_id, expected.action, opts)

      case res do
        {:ok, next_st, step_evs} ->
          {next_st, next_sess, recs ++ [rec], evs ++ [{rec.attempt_index, step_evs}]}

        {:error, _} ->
          {st, next_sess, recs ++ [rec], evs}
      end
    end)
  end

  defp no_forbidden_terms?(term) do
    cond do
      is_struct(term) ->
        false

      is_map(term) ->
        not Map.has_key?(term, :continuation) and
          not Map.has_key?(term, :entity_id) and
          Enum.all?(term, fn {k, v} -> no_forbidden_terms?(k) and no_forbidden_terms?(v) end)

      is_list(term) ->
        Enum.all?(term, &no_forbidden_terms?/1)

      is_tuple(term) ->
        term |> Tuple.to_list() |> Enum.all?(&no_forbidden_terms?/1)

      true ->
        true
    end
  end

  # ============================================================================
  # 1. Core Synthetic Tomb optional {X} fixture (branch & reflexive trigger)
  # ============================================================================

  describe "Synthetic Tomb optional {X} fixture" do
    test "planner verdicts, optional-amount choice description, and replayable all-sources execution" do
      {state, labels} =
        setup_game(battlefield: [%{label: :tomb, card_def: synthetic_tomb()}])

      tomb_oid = oid_for(state, labels, :tomb)
      {prompt, opt_state} = open_optional_x(state)

      # Planner verdicts for X = 2: excluded under :auto / :lands_only, payable under :all_sources.
      assert {:error, :cannot_pay} ==
               PaymentPlanner.feasibility(opt_state, :alice, x_value: 2, sources: :auto)

      assert {:error, :cannot_pay} ==
               PaymentPlanner.feasibility(opt_state, :alice, x_value: 2, sources: :lands_only)

      assert :ok ==
               PaymentPlanner.feasibility(opt_state, :alice, x_value: 2, sources: :all_sources)

      # Public prompt descriptor describes both declining and choosing an amount, not boolean.
      described = Projection.describe_prompt(opt_state, :alice)
      assert described.stage == :payment
      assert described.trivial_answer == :none
      assert described.cancellable? == false
      assert described.allow_mana_abilities? == true
      assert described.options.cost_text == "{X}"

      assert {:optional_amount,
              %{
                decline_values: [false, :decline],
                default_decline: false,
                min: 0,
                max: nil,
                zero_distinct_from_decline?: true,
                mana_cost: %{X: 1},
                life_cost: 0,
                non_mana_payable?: true,
                pay_formats: [:pay_x, :auto_pay_x],
                auto_policies: [:auto, :lands_only],
                attempt_action: :auto_pay_optional_x,
                attempt_policies: [:auto, :lands_only, :all_sources]
              }} == described.choice_spec

      # Engine boolean `true` and `:all_sources` on `:auto_pay_x` remain rejected.
      assert {:error, :invalid_optional_cost_response} ==
               Engine.handle_action(opt_state, :alice, {:respond, prompt.id, true})

      assert {:error, :invalid_optional_cost_response} ==
               Engine.handle_action(
                 opt_state,
                 :alice,
                 {:respond, prompt.id, {:auto_pay_x, 2, :all_sources}}
               )

      # Safe :auto refuses Synthetic Tomb without declining or substituting another X.
      assert {:error, :insufficient_mana} ==
               Attempt.run(opt_state, :alice, {:auto_pay_optional_x, 2, :auto}, [])

      assert {:error, :insufficient_mana} ==
               Attempt.run(opt_state, :alice, {:auto_pay_optional_x, 2, :lands_only}, [])

      # Fixed-cost :auto_pay_optional does not guess X.
      assert {:error, :insufficient_mana} ==
               Attempt.run(opt_state, :alice, :auto_pay_optional, [])

      # Explicit opt-in :all_sources executes cleanly: Tomb taps once, deals 2 damage once,
      # spends {C}{C} once, and runs if_paid with X = 2 (+1 + 2 = +3 life -> net 21).
      assert {:ok, final_state, events} =
               Attempt.run(opt_state, :alice, {:auto_pay_optional_x, 2, :all_sources}, [])

      assert final_state.pending_prompt == nil
      assert final_state.objects[tomb_oid].tapped? == true
      assert final_state.players.alice.life == 21

      assert 1 ==
               Enum.count(events, &match?(%Events.TapPermanent{object_id: ^tomb_oid}, &1))

      assert [2] ==
               for(
                 %Events.DealDamage{source_id: ^tomb_oid, target: {:player, :alice}, amount: a} <-
                   events,
                 do: a
               )

      assert [%{C: 2}] ==
               for(%Events.SpendMana{player_id: :alice, allocation: alloc} <- events, do: alloc)
    end

    test "reflexive trigger optional {X} pays with Synthetic Tomb once and fires reflexive trigger with X = 2" do
      {state, labels} =
        setup_game(battlefield: [%{label: :tomb, card_def: synthetic_tomb()}])

      tomb_oid = oid_for(state, labels, :tomb)
      {_prompt, opt_state} = open_reflexive_optional_x(state)

      assert {:ok, after_pay, events} =
               Attempt.run(opt_state, :alice, {:auto_pay_optional_x, 2, :all_sources}, [])

      assert after_pay.pending_prompt == nil
      assert after_pay.objects[tomb_oid].tapped? == true
      assert after_pay.players.alice.life == 18

      assert 1 == Enum.count(events, &match?(%Events.TapPermanent{object_id: ^tomb_oid}, &1))

      assert [2] ==
               for(
                 %Events.DealDamage{source_id: ^tomb_oid, target: {:player, :alice}, amount: a} <-
                   events,
                 do: a
               )

      assert [%{C: 2}] ==
               for(%Events.SpendMana{player_id: :alice, allocation: alloc} <- events, do: alloc)

      # Reflexive trigger is queued with x_value: 2; passing priority resolves +2 life back to 20.
      assert Enum.any?(after_pay.pending_triggers, &(&1.x_value == 2))
    end
  end

  # ============================================================================
  # 2. Real Attempt + Session + v4 Reproducer round trip & tamper checks
  # ============================================================================

  describe "Attempt and v4 Reproducer round trip" do
    test "round-trips chosen X, policy, events, damage, final state, and failure attribution", %{
      tmp_dir: dir
    } do
      tomb = synthetic_tomb()
      spell = optional_x_draw_sorcery()
      filler = filler_card()
      store = CardStore.new([tomb, spell, filler])
      digest = CardStore.snapshot_digest(store)

      alice_deck = [tomb, spell | List.duplicate(filler, 5)]
      bob_deck = List.duplicate(filler, 8)
      {acc, decks} = start_deck_game_to_optional_prompt(alice_deck, bob_deck, store, 17)

      [tomb_oid] = acc.state.zones.battlefield
      opt_prompt = acc.state.pending_prompt

      # First attempt with :auto fails cleanly without widening permissions or advancing step.
      acc =
        run_step(acc, :alice, {:auto_pay_optional_x, 2, :auto},
          card_store: store,
          source: :policy
        )

      rejected = List.last(acc.attempts)
      assert rejected.outcome == {:error, :insufficient_mana}
      assert rejected.step_before == rejected.step_after
      assert rejected.prompt_id == opt_prompt.id
      assert rejected.prompt_kind == :pay_optional_cost
      assert Reproducer.classify_finding(rejected) == :policy_mistake
      assert acc.state.objects[tomb_oid].tapped? == false
      assert acc.state.players.alice.life == 20

      # Explicit opt-in recovery with :all_sources succeeds; links recovery_of and finishes game.
      acc =
        run_step(acc, :alice, {:auto_pay_optional_x, 2, :all_sources},
          card_store: store,
          source: :fallback
        )

      paid = List.last(acc.attempts)
      assert paid.outcome == :ok
      assert paid.action == {:auto_pay_optional_x, 2, :all_sources}
      assert paid.recovery_of == rejected.attempt_index
      assert paid.step_after == paid.step_before + 1
      assert acc.state.objects[tomb_oid].tapped? == true
      assert acc.state.players.alice.life == 19
      assert acc.state.status == :finished
      assert acc.state.outcome == {:win, :alice}

      # Crash attribution classifies optional-X planner crashes as :payment_planner_crash -> :engine_defect.
      assert Attempt.crash_kind({:auto_pay_optional_x, 2, :all_sources}) == :payment_planner_crash
      assert Reproducer.classify_finding(:payment_planner_crash) == :engine_defect

      # Save v4 bundle and verify via Reproducer.verify_bundle/2.
      result = to_bundle_result(acc, 17)
      path = Reproducer.save_bundle(dir, decks, result, %{card_store_digest: digest})
      assert {:clean, steps} = Reproducer.verify_bundle(path, store)
      assert steps == acc.session.step

      # Independent full replay from decoded .etf compares X, policy, events, damage, state, and records.
      {replayed_state, _replayed_sess, replayed_recs, replayed_evs} =
        replay_decoded_bundle(path, store)

      assert replayed_state == acc.state
      assert replayed_evs == acc.events

      keys = [
        :attempt_index,
        :step_before,
        :step_after,
        :player_id,
        :action,
        :prompt_id,
        :prompt_kind,
        :recovery_of,
        :outcome
      ]

      assert Enum.map(replayed_recs, &Map.take(&1, keys)) ==
               Enum.map(acc.attempts, &Map.take(&1, keys))

      # Verify Tomb tapped once and dealt 2 damage once in the replayed payment step.
      {_, pay_step_events} = List.last(replayed_evs)

      assert 1 ==
               Enum.count(
                 pay_step_events,
                 &match?(%Events.TapPermanent{object_id: ^tomb_oid}, &1)
               )

      assert [2] ==
               for(
                 %Events.DealDamage{source_id: ^tomb_oid, target: {:player, :alice}, amount: a} <-
                   pay_step_events,
                 do: a
               )

      assert [%{C: 2}] ==
               for(
                 %Events.SpendMana{player_id: :alice, allocation: alloc} <- pay_step_events,
                 do: alloc
               )
    end

    test "catches losing X, losing source policy, substituting X, or mismatched logs on replay",
         %{
           tmp_dir: dir
         } do
      tomb = synthetic_tomb()
      spell = optional_x_draw_sorcery()
      filler = filler_card()
      store = CardStore.new([tomb, spell, filler])
      digest = CardStore.snapshot_digest(store)

      alice_deck = [tomb, spell | List.duplicate(filler, 5)]
      bob_deck = List.duplicate(filler, 8)
      {acc, decks} = start_deck_game_to_optional_prompt(alice_deck, bob_deck, store, 19)
      opt_id = acc.state.pending_prompt.id

      acc =
        run_step(acc, :alice, {:auto_pay_optional_x, 2, :all_sources},
          card_store: store,
          source: :policy
        )

      assert acc.state.status == :finished
      assert acc.state.outcome == {:win, :alice}

      orig_path =
        Reproducer.save_bundle(dir, decks, to_bundle_result(acc, 19), %{card_store_digest: digest})

      assert {:clean, _} = Reproducer.verify_bundle(orig_path, store)
      bundle = orig_path |> File.read!() |> :erlang.binary_to_term()

      write_tampered = fn name, mutated ->
        p = Path.join(dir, "#{name}.etf")
        File.write!(p, :erlang.term_to_binary(mutated))
        Reproducer.verify_bundle(p, store)
      end

      replace_last_action = fn new_action ->
        attempts =
          List.update_at(bundle.attempts, -1, fn rec -> %{rec | action: new_action} end)

        action_log =
          List.update_at(bundle.action_log, -1, fn {pid, _} -> {pid, new_action} end)

        %{bundle | attempts: attempts, action_log: action_log}
      end

      # 1. Losing X (downgrading to fixed :auto_pay_optional) diverges at the payment step.
      assert {:error, {:diverged, _, _, {:error, :insufficient_mana}}} =
               write_tampered.("lost_x", replace_last_action.(:auto_pay_optional))

      # 2. Losing policy (downgrading :all_sources to :auto or Engine {:auto_pay_x, 2, :auto}) diverges.
      assert {:error, {:diverged, _, _, {:error, :insufficient_mana}}} =
               write_tampered.(
                 "lost_policy_attempt",
                 replace_last_action.({:auto_pay_optional_x, 2, :auto})
               )

      assert {:error, {:diverged, _, _, {:error, :insufficient_mana}}} =
               write_tampered.(
                 "lost_policy_engine",
                 replace_last_action.({:respond, opt_id, {:auto_pay_x, 2, :auto}})
               )

      # 3. Substituting another X (1 or 0) or declining fails to finish the game as recorded.
      assert {:error, {:incomplete, :unfinished_game}} =
               write_tampered.(
                 "wrong_x_1",
                 replace_last_action.({:auto_pay_optional_x, 1, :all_sources})
               )

      assert {:error, {:incomplete, :unfinished_game}} =
               write_tampered.(
                 "wrong_x_0",
                 replace_last_action.({:auto_pay_optional_x, 0, :all_sources})
               )

      assert {:error, {:incomplete, :unfinished_game}} =
               write_tampered.(
                 "substituted_decline",
                 replace_last_action.({:respond, opt_id, false})
               )

      # 4. Mismatched action_log vs attempts is caught as incomplete.
      mismatched_log = %{
        bundle
        | action_log:
            List.update_at(bundle.action_log, -1, fn {pid, _} -> {pid, :auto_pay_optional} end)
      }

      assert {:error, {:incomplete, :attempts}} ==
               write_tampered.("mismatched_log", mismatched_log)
    end
  end

  # ============================================================================
  # 3. Decline vs X = 0 across direct branches, reflexive triggers, {X}{R}, life
  # ============================================================================

  describe "decline vs X = 0 semantics" do
    test "decline and X = 0 are distinct on direct branches and round-trip through Reproducer", %{
      tmp_dir: dir
    } do
      tomb = synthetic_tomb()
      spell = optional_x_draw_sorcery()
      filler = filler_card()
      store = CardStore.new([tomb, spell, filler])
      alice_deck = [tomb, spell | List.duplicate(filler, 5)]
      bob_deck = List.duplicate(filler, 8)

      # Branch A: decline via false (and :decline on direct state) runs if_not_paid (-5 life -> 15).
      {acc_dec, decks} = start_deck_game_to_optional_prompt(alice_deck, bob_deck, store, 23)
      [tomb_oid] = acc_dec.state.zones.battlefield
      opt_id = acc_dec.state.pending_prompt.id

      assert {:ok, declined_atom, _} =
               Attempt.run(acc_dec.state, :alice, {:respond, opt_id, :decline}, card_store: store)

      assert declined_atom.players.alice.life == 15
      assert declined_atom.objects[tomb_oid].tapped? == false

      acc_dec = run_step(acc_dec, :alice, {:respond, opt_id, false}, card_store: store)
      assert acc_dec.state.players.alice.life == 15
      assert acc_dec.state.objects[tomb_oid].tapped? == false

      dec_path = Reproducer.save_bundle(dir, decks, to_bundle_result(acc_dec, 23))
      assert {:clean, _} = Reproducer.verify_bundle(dec_path, store)

      # Branch B: paying X = 0 runs if_paid (+1 life -> 21, draws 0) without tapping Tomb.
      for policy <- [:auto, :lands_only, :all_sources] do
        {acc_zero, _} = start_deck_game_to_optional_prompt(alice_deck, bob_deck, store, 23)
        [t_oid] = acc_zero.state.zones.battlefield

        acc_zero =
          run_step(acc_zero, :alice, {:auto_pay_optional_x, 0, policy}, card_store: store)

        assert acc_zero.state.players.alice.life == 21
        assert acc_zero.state.objects[t_oid].tapped? == false
        assert acc_zero.state.status == :in_progress

        {_, zero_evs} = List.last(acc_zero.events)
        assert [] == for(%Events.TapPermanent{} = e <- zero_evs, do: e)
        assert [] == for(%Events.DealDamage{} = e <- zero_evs, do: e)
        assert [] == for(%Events.SpendMana{} = e <- zero_evs, do: e)

        z_path =
          Reproducer.save_bundle(dir, decks, to_bundle_result(acc_zero, 23), %{policy: policy})

        assert {:clean, _} = Reproducer.verify_bundle(z_path, store)
      end
    end

    test "reflexive trigger fires on X = 0 and does not fire on decline" do
      {state, _} = setup_game([])
      {prompt, opt_state} = open_reflexive_optional_x(state)

      assert {:ok, declined, _} =
               Attempt.run(opt_state, :alice, {:respond, prompt.id, :decline}, [])

      assert declined.pending_triggers == []

      assert {:ok, paid_zero, _} =
               Attempt.run(opt_state, :alice, {:auto_pay_optional_x, 0, :all_sources}, [])

      assert Enum.any?(paid_zero.pending_triggers, &(&1.x_value == 0))
    end

    test "{X}{R} at X = 0 still requires {R} under the chosen source policy" do
      {state, labels} = setup_game(battlefield: [%{label: :pain, card_def: red_painland()}])
      pain_oid = oid_for(state, labels, :pain)
      {_prompt, opt_state} = open_optional_x(state, [{:mana, %{X: 1, R: 1}}])

      assert {:error, :insufficient_mana} ==
               Attempt.run(opt_state, :alice, {:auto_pay_optional_x, 0, :auto}, [])

      assert {:ok, paid, events} =
               Attempt.run(opt_state, :alice, {:auto_pay_optional_x, 0, :all_sources}, [])

      assert paid.objects[pain_oid].tapped? == true
      # 20 - 1 painland damage + 1 if_paid base + 0 X = 20
      assert paid.players.alice.life == 20
      assert [1] == for(%Events.DealDamage{amount: a} <- events, do: a)
      assert [%{R: 1}] == for(%Events.SpendMana{allocation: a} <- events, do: a)
    end

    test "optional {X} combined with pay_life checks life at X = 0 without declining" do
      {state, _} = setup_game([])
      {_prompt, opt_state} = open_optional_x(state, [{:mana, %{X: 1}}, {:pay_life, 2}])

      assert {:ok, paid_zero, _} =
               Attempt.run(opt_state, :alice, {:auto_pay_optional_x, 0, :all_sources}, [])

      # 20 - 2 life cost + 1 if_paid base = 19
      assert paid_zero.players.alice.life == 19

      low_life = put_in(opt_state.players.alice.life, 1)

      assert {:error, :insufficient_life} ==
               Attempt.run(low_life, :alice, {:auto_pay_optional_x, 0, :all_sources}, [])
    end
  end

  # ============================================================================
  # 4. Insufficient mana, restricted, excluded (manland_exclude_oid), unknown
  # ============================================================================

  describe "insufficient mana, restricted, excluded, and unknown sources" do
    test "insufficient mana fails without substituting lower X or declining" do
      {state, labels} = setup_game(battlefield: [%{label: :tomb, card_def: synthetic_tomb()}])
      tomb_oid = oid_for(state, labels, :tomb)
      {_prompt, opt_state} = open_optional_x(state)

      assert {:error, :cannot_pay} ==
               PaymentPlanner.feasibility(opt_state, :alice, x_value: 3, sources: :all_sources)

      assert {:error, :insufficient_mana} ==
               Attempt.run(opt_state, :alice, {:auto_pay_optional_x, 3, :all_sources}, [])

      assert opt_state.objects[tomb_oid].tapped? == false
    end

    test "restricted mana source cannot pay optional {X} even under :all_sources" do
      {state, _} = setup_game(battlefield: [%{label: :fountain, card_def: angel_only_source()}])
      {_prompt, opt_state} = open_optional_x(state)

      assert {:error, :cannot_pay} ==
               PaymentPlanner.feasibility(opt_state, :alice, x_value: 1, sources: :all_sources)

      assert {:error, :insufficient_mana} ==
               Attempt.run(opt_state, :alice, {:auto_pay_optional_x, 1, :all_sources}, [])
    end

    test "manland_exclude_oid is honored on live execution and round-tripped through Reproducer",
         %{tmp_dir: dir} do
      # Part 1: Single Tomb excluded -> fails; then non-excluded succeeds and round-trips.
      tomb = synthetic_tomb()
      spell = optional_x_draw_sorcery()
      filler = filler_card()
      store = CardStore.new([tomb, spell, filler])
      alice_deck = [tomb, spell | List.duplicate(filler, 5)]
      bob_deck = List.duplicate(filler, 8)
      {acc, decks} = start_deck_game_to_optional_prompt(alice_deck, bob_deck, store, 31)
      [tomb_oid] = acc.state.zones.battlefield

      acc =
        run_step(acc, :alice, {:auto_pay_optional_x, 2, :all_sources},
          card_store: store,
          manland_exclude_oid: tomb_oid
        )

      excl_rec = List.last(acc.attempts)
      assert excl_rec.outcome == {:error, :insufficient_mana}
      assert excl_rec.manland_exclude_oid == tomb_oid
      assert acc.state.objects[tomb_oid].tapped? == false

      acc = run_step(acc, :alice, {:auto_pay_optional_x, 2, :all_sources}, card_store: store)
      assert List.last(acc.attempts).outcome == :ok
      assert List.last(acc.attempts).recovery_of == excl_rec.attempt_index

      path = Reproducer.save_bundle(dir, decks, to_bundle_result(acc, 31))
      assert {:clean, _} = Reproducer.verify_bundle(path, store)

      # Dropping manland_exclude_oid on replay causes the previously excluded attempt to succeed -> diverged!
      bundle = path |> File.read!() |> :erlang.binary_to_term()

      tampered = %{
        bundle
        | attempts:
            Enum.map(bundle.attempts, fn rec ->
              if rec.attempt_index == excl_rec.attempt_index,
                do: %{rec | manland_exclude_oid: nil},
                else: rec
            end)
      }

      tampered_path = Path.join(dir, "dropped_exclude.etf")
      File.write!(tampered_path, :erlang.term_to_binary(tampered))

      assert {:error, {:diverged, _, _, :ok}} = Reproducer.verify_bundle(tampered_path, store)

      # Part 2: Two Synthetic Tombs with tomb1 excluded -> taps ONLY tomb2 and deals 2 damage once.
      {two_state, labels} =
        setup_game(
          battlefield: [
            %{label: :t1, card_def: synthetic_tomb("Synthetic Tomb A")},
            %{label: :t2, card_def: synthetic_tomb("Synthetic Tomb B")}
          ]
        )

      t1 = oid_for(two_state, labels, :t1)
      t2 = oid_for(two_state, labels, :t2)
      {_p, two_opt} = open_optional_x(two_state)

      assert {:ok, paid, events} =
               Attempt.run(two_opt, :alice, {:auto_pay_optional_x, 2, :all_sources},
                 manland_exclude_oid: t1
               )

      assert paid.objects[t1].tapped? == false
      assert paid.objects[t2].tapped? == true
      assert paid.players.alice.life == 21
      assert [t2] == for(%Events.TapPermanent{object_id: oid} <- events, do: oid)
      assert [2] == for(%Events.DealDamage{source_id: ^t2, amount: a} <- events, do: a)
    end

    test "unknown feasibility fails closed without declining or substituting X" do
      {state, labels} = setup_game(battlefield: [%{label: :well, card_def: optional_well()}])
      well_oid = oid_for(state, labels, :well)
      {_prompt, opt_state} = open_optional_x(state)

      assert {:unsure, :set_aside_sources} ==
               PaymentPlanner.feasibility(opt_state, :alice, x_value: 1, sources: :all_sources)

      assert {:error, {:unsure, :set_aside_sources}} ==
               Attempt.run(opt_state, :alice, {:auto_pay_optional_x, 1, :all_sources}, [])

      assert opt_state.objects[well_oid].tapped? == false

      # X = 0 still succeeds via direct pool check without touching Optional Well.
      assert {:ok, paid_zero, _} =
               Attempt.run(opt_state, :alice, {:auto_pay_optional_x, 0, :all_sources}, [])

      assert paid_zero.players.alice.life == 21
      assert paid_zero.objects[well_oid].tapped? == false

      # With both Optional Well and Synthetic Tomb, X = 2 resolves cleanly from Tomb alone.
      {both_state, both_labels} =
        setup_game(
          battlefield: [
            %{label: :well, card_def: optional_well()},
            %{label: :tomb, card_def: synthetic_tomb()}
          ]
        )

      b_well = oid_for(both_state, both_labels, :well)
      b_tomb = oid_for(both_state, both_labels, :tomb)
      {_p, both_opt} = open_optional_x(both_state)

      assert {:ok, paid_both, _} =
               Attempt.run(both_opt, :alice, {:auto_pay_optional_x, 2, :all_sources}, [])

      assert paid_both.objects[b_well].tapped? == false
      assert paid_both.objects[b_tomb].tapped? == true
      assert paid_both.players.alice.life == 21
    end
  end

  # ============================================================================
  # 5. Unsupported policy, malformed amounts, wrong actor or prompt
  # ============================================================================

  describe "validation of policy, amounts, actor, and prompt" do
    test "rejects unsupported source policies even when floating mana would otherwise cover X" do
      {state, _} = setup_game([])
      state = update_in(state.players.alice.mana_pool, &ManaPool.add(&1, :C, 4))
      {_prompt, opt_state} = open_optional_x(state)

      for bad_policy <- [:bogus, :all, nil, "all_sources", 1] do
        assert {:error, :invalid_source_policy} ==
                 Attempt.run(opt_state, :alice, {:auto_pay_optional_x, 2, bad_policy}, [])

        assert {:error, :invalid_source_policy} ==
                 PaymentPlanner.feasibility(opt_state, :alice, x_value: 2, sources: bad_policy)

        assert {:error, :invalid_source_policy} ==
                 PaymentPlanner.plan(opt_state, :alice, x_value: 2, sources: bad_policy)

        assert {:error, :invalid_source_policy} ==
                 PaymentPlanner.auto_pay(opt_state, :alice, x_value: 2, sources: bad_policy)

        assert {:error, :invalid_source_policy} ==
                 PaymentPlanner.max_payable_x(opt_state, :alice, %{X: 1}, sources: bad_policy)
      end
    end

    test "rejects malformed X amounts and malformed optional-X action tuples" do
      {state, _} = setup_game(battlefield: [%{label: :tomb, card_def: synthetic_tomb()}])
      {_prompt, opt_state} = open_optional_x(state)

      for bad_x <- [-1, -100, 1.5, "2", nil, :two, true, false] do
        assert {:error, :invalid_x_value} ==
                 Attempt.run(opt_state, :alice, {:auto_pay_optional_x, bad_x, :all_sources}, [])
      end

      for bad_tuple <- [
            {:auto_pay_optional_x},
            {:auto_pay_optional_x, 2},
            {:auto_pay_optional_x, 2, :all_sources, :extra}
          ] do
        assert {:error, :invalid_optional_x_action} ==
                 Attempt.run(opt_state, :alice, bad_tuple, [])
      end
    end

    test "rejects wrong actor, finished game, missing prompt, and non-optional-X prompts" do
      {state, labels} =
        setup_game(
          hand: [
            %{label: :xspell, card_def: x_blaze_spell()},
            %{label: :sorc, card_def: simple_sorcery("Pay Mana Sorc", %{generic: 2})}
          ],
          battlefield: [
            %{label: :tomb, card_def: synthetic_tomb()},
            %{label: :m, card_def: basic_land("Mountain", "Mountain")}
          ]
        )

      {opt_prompt, opt_state} = open_optional_x(state)

      # Wrong actor (opponent and unknown player) + lost actor + finished game.
      assert {:error, :wrong_prompt_player} ==
               Attempt.run(opt_state, :bob, {:auto_pay_optional_x, 2, :all_sources}, [])

      assert {:error, :wrong_prompt_player} ==
               Attempt.run(opt_state, :ghost, {:auto_pay_optional_x, 2, :all_sources}, [])

      lost_alice = put_in(opt_state.players.alice.lost?, true)

      assert {:error, :player_lost} ==
               Attempt.run(lost_alice, :alice, {:auto_pay_optional_x, 2, :all_sources}, [])

      finished = %{opt_state | status: :finished}

      assert {:error, :game_finished} ==
               Attempt.run(finished, :alice, {:auto_pay_optional_x, 2, :all_sources}, [])

      # Prompt ID mismatch on PaymentPlanner/Attempt opts and Engine {:respond, wrong_id, ...}.
      assert {:error, :prompt_id_mismatch} ==
               PaymentPlanner.feasibility(opt_state, :alice,
                 x_value: 2,
                 prompt_id: opt_prompt.id + 99
               )

      assert {:error, :invalid_prompt_id} ==
               PaymentPlanner.feasibility(opt_state, :alice, x_value: 2, prompt_id: :bad)

      assert {:error, :prompt_id_mismatch} ==
               Attempt.run(opt_state, :alice, {:respond, opt_prompt.id + 99, false}, [])

      # No pending prompt (priority window).
      assert {:error, :no_pending_payment} ==
               Attempt.run(state, :alice, {:auto_pay_optional_x, 2, :all_sources}, [])

      # Announcement :choose_x prompt (must NOT accept optional-X payment).
      x_oid = oid_for(state, labels, :xspell)

      {:awaiting_input, :alice, %Prompt{kind: :choose_x}, choose_x_state, _} =
        Engine.handle_action(state, :alice, {:cast_spell, x_oid, %{using: :normal}})

      assert {:error, :not_optional_x_payment} ==
               Attempt.run(choose_x_state, :alice, {:auto_pay_optional_x, 2, :all_sources}, [])

      # Spell :pay_mana prompt (must NOT silently pay :pay_mana ignoring X).
      sorc_oid = oid_for(state, labels, :sorc)

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, pay_mana_state, _} =
        Engine.handle_action(state, :alice, {:cast_spell, sorc_oid, %{using: :normal}})

      assert {:error, :not_optional_x_payment} ==
               Attempt.run(pay_mana_state, :alice, {:auto_pay_optional_x, 2, :all_sources}, [])

      # Fixed :pay_optional_cost (has_x?: false) must NOT silently pay fixed cost.
      {_fixed_prompt, fixed_opt_state} = open_fixed_optional(state)

      assert {:error, :not_optional_x_payment} ==
               Attempt.run(fixed_opt_state, :alice, {:auto_pay_optional_x, 2, :all_sources}, [])

      # Replacement entry :pay_optional_cost (non-VM continuation, e.g. pay 2 life) is rejected.
      repl_prompt = %Prompt{
        id: 77,
        player_id: :alice,
        kind: :pay_optional_cost,
        message: "Alice: Pay 2 life?",
        allow_mana_abilities?: false,
        options: %{has_x?: false, mana_cost: %{}, life_cost: 2, non_mana_payable?: true},
        continuation: {Preme.EventPipeline, :handle_replacement_choice, %{}}
      }

      assert {:error, :not_optional_x_payment} ==
               Attempt.run(
                 %{state | pending_prompt: repl_prompt},
                 :alice,
                 {:auto_pay_optional_x, 0, :all_sources},
                 []
               )
    end
  end

  # ============================================================================
  # 6. Public prompt descriptor, hidden info, P12 distinction & consumers
  # ============================================================================

  describe "Prompt.Choices, privacy, P12 distinction, and in-engine consumers" do
    test "distinguishes resolution optional X from P12 announcement :choose_x and fixed optional cost" do
      {state, labels} =
        setup_game(
          hand: [%{label: :xspell, card_def: x_blaze_spell()}],
          battlefield: [%{label: :tomb, card_def: synthetic_tomb()}]
        )

      {_p1, opt_x_state} = open_optional_x(state)
      {_p2, fixed_opt_state} = open_fixed_optional(state)

      {:awaiting_input, :alice, %Prompt{kind: :choose_x}, choose_x_state, _} =
        Engine.handle_action(
          state,
          :alice,
          {:cast_spell, oid_for(state, labels, :xspell), %{using: :normal}}
        )

      d_opt_x = Projection.describe_prompt(opt_x_state, :alice)
      d_fixed = Projection.describe_prompt(fixed_opt_state, :alice)
      d_ann = Projection.describe_prompt(choose_x_state, :alice)

      assert {d_opt_x.stage, d_opt_x.cancellable?, d_opt_x.allow_mana_abilities?,
              elem(d_opt_x.choice_spec, 0)} == {:payment, false, true, :optional_amount}

      assert {d_fixed.stage, d_fixed.cancellable?, elem(d_fixed.choice_spec, 0)} ==
               {:payment, false, :boolean}

      assert {d_ann.stage, d_ann.cancellable?, d_ann.allow_mana_abilities?,
              elem(d_ann.choice_spec, 0)} == {:announcement, true, false, :integer_range}
    end

    test "optional-amount descriptor excludes hidden information across hidden-card swaps" do
      secret_a = filler_card("Secret Alpha")
      secret_b = filler_card("Secret Beta")

      build_world = fn hand_card, lib_card ->
        {state, _} =
          setup_game(
            [battlefield: [%{label: :tomb, card_def: synthetic_tomb()}]],
            hand: [%{label: :bh, card_def: hand_card}],
            library: [%{label: :bl, card_def: lib_card}]
          )

        {_p, opt_state} = open_optional_x(state)
        opt_state
      end

      w1 = build_world.(secret_a, secret_b)
      w2 = build_world.(secret_b, secret_a)

      d1 = Projection.describe_prompt(w1, :alice)
      d2 = Projection.describe_prompt(w2, :alice)

      assert d1 == d2
      assert no_forbidden_terms?(d1)
      refute inspect(d1) =~ "Secret Alpha"
      refute inspect(d1) =~ "Secret Beta"
      assert nil == Projection.describe_prompt(w1, :bob)
      assert nil == Projection.describe_prompt(w1, :spectator)
    end

    test "Auto pauses at optional-X prompt, Heuristic declines cleanly, and Runner supports explicit opt-in",
         %{tmp_dir: dir} do
      {state, _} = setup_game(battlefield: [%{label: :tomb, card_def: synthetic_tomb()}])
      {_prompt, opt_state} = open_optional_x(state)

      # Playtest.Auto never auto-pays or auto-declines optional X; exposes {:optional_amount, ...}.
      assert {:decision_needed, decision, ^opt_state, [], []} = Auto.advance(opt_state)
      assert decision.kind == :prompt
      assert decision.player_id == :alice
      assert {:optional_amount, _} = decision.prompt_spec.choice_spec

      # Heuristic returns valid decline `false`.
      proj = Projection.for_player(opt_state, :alice)
      assert {false, %{}} == Heuristic.default_prompt_answer(proj, decision.prompt_spec, %{})

      # Runner executes a policy that explicitly opts into {:auto_pay_optional_x, 2, :all_sources}
      # and produces a clean v4 replay bundle.
      defmodule OptInPolicy do
        @behaviour Preme.Playtest.Policy
        alias Preme.Playtest.Policy.Heuristic

        @impl true
        def choose_action(proj, legal, recent, ctx),
          do: Heuristic.choose_action(proj, legal, recent, ctx)

        @impl true
        def answer_prompt(
              _proj,
              %{kind: :pay_optional_cost, choice_spec: {:optional_amount, _}},
              _recent,
              ctx
            ) do
          {{:auto_pay_optional_x, 2, :all_sources}, ctx}
        end

        def answer_prompt(proj, prompt, recent, ctx),
          do: Heuristic.answer_prompt(proj, prompt, recent, ctx)
      end

      tomb = synthetic_tomb()
      plains = basic_land("Plains", "Plains")
      spell = optional_x_draw_sorcery()
      filler = filler_card()
      store = CardStore.new([tomb, plains, spell, filler])
      # 4 Tombs + 3 Spells + 3 Fillers (10 cards) and Bob's 4 Plains + 4 Fillers (8 cards)
      # guarantee both seats keep their opening hands and Alice wins via X = 2 draw on Bob.
      decks = %{
        alice: List.duplicate(tomb, 4) ++ List.duplicate(spell, 3) ++ List.duplicate(filler, 3),
        bob: List.duplicate(plains, 4) ++ List.duplicate(filler, 4)
      }

      result =
        Runner.play_game(%{store: store}, decks,
          turn_order: [:alice, :bob],
          seed: 41,
          max_steps: 100,
          policies: %{alice: {OptInPolicy, %{}}, bob: {Heuristic, %{}}}
        )

      assert result.status == :finished
      assert result.outcome == {:win, :alice}

      assert Enum.any?(
               result.action_log,
               &(&1 == {:alice, {:auto_pay_optional_x, 2, :all_sources}})
             )

      bundle_path =
        Reproducer.save_bundle(dir, decks, result, %{
          card_store_digest: CardStore.snapshot_digest(store)
        })

      assert {:clean, _} = Reproducer.verify_bundle(bundle_path, store)

      # Runner must NOT route boolean `true` on has_x?: true to fixed-cost :auto_pay_optional;
      # it records the rejected policy response and recovers cleanly to false (decline).
      defmodule LegacyBoolPolicy do
        @behaviour Preme.Playtest.Policy
        alias Preme.Playtest.Policy.Heuristic

        @impl true
        def choose_action(proj, legal, recent, ctx),
          do: Heuristic.choose_action(proj, legal, recent, ctx)

        @impl true
        def answer_prompt(_proj, %{kind: :pay_optional_cost}, _recent, ctx), do: {true, ctx}

        def answer_prompt(proj, prompt, recent, ctx),
          do: Heuristic.answer_prompt(proj, prompt, recent, ctx)
      end

      bool_res =
        Runner.play_game(%{store: store}, decks,
          turn_order: [:alice, :bob],
          seed: 41,
          max_steps: 40,
          policies: %{alice: {LegacyBoolPolicy, %{}}, bob: {Heuristic, %{}}}
        )

      refute Enum.any?(bool_res.attempts, &(&1.action == :auto_pay_optional))

      assert Enum.any?(
               bool_res.attempts,
               &match?(
                 %{
                   prompt_kind: :pay_optional_cost,
                   action: {:respond, _, true},
                   outcome: {:error, :invalid_optional_cost_response}
                 },
                 &1
               )
             )

      assert Enum.any?(
               bool_res.attempts,
               &match?(
                 %{prompt_kind: :pay_optional_cost, action: {:respond, _, false}, outcome: :ok},
                 &1
               )
             )
    end

    test "Runner stops fail-closed on rejected explicit optional-X payments without implicit decline and reproduces via v4 bundle",
         %{tmp_dir: dir} do
      defmodule ConfiguredOptionalXPolicy do
        @behaviour Preme.Playtest.Policy
        alias Preme.Playtest.Policy.Heuristic

        @impl true
        def choose_action(proj, legal, recent, ctx),
          do: Heuristic.choose_action(proj, legal, recent, ctx)

        @impl true
        def answer_prompt(
              _proj,
              %{kind: :pay_optional_cost, choice_spec: {:optional_amount, _}},
              _recent,
              %{reply: reply} = ctx
            ) do
          {reply, ctx}
        end

        def answer_prompt(proj, prompt, recent, ctx),
          do: Heuristic.answer_prompt(proj, prompt, recent, ctx)
      end

      tomb = synthetic_tomb()
      plains = basic_land("Plains", "Plains")
      spell = optional_x_draw_sorcery()
      filler = filler_card()
      store = CardStore.new([tomb, plains, spell, filler])
      digest = CardStore.snapshot_digest(store)

      decks = %{
        alice: List.duplicate(tomb, 4) ++ List.duplicate(spell, 3) ++ List.duplicate(filler, 3),
        bob: List.duplicate(plains, 4) ++ List.duplicate(filler, 4)
      }

      # 1. Safe :auto on Synthetic Tomb, unsupported policy, malformed tagged tuples, and Engine
      #    explicit optional-X forms must all stall immediately without falling back to `false`.
      rejected_cases = [
        {"auto_on_tomb", {:auto_pay_optional_x, 2, :auto}, {:auto_pay_optional_x, 2, :auto},
         :insufficient_mana},
        {"invalid_policy", {:auto_pay_optional_x, 2, :bogus}, {:auto_pay_optional_x, 2, :bogus},
         :invalid_source_policy},
        {"malformed_2_tuple", {:auto_pay_optional_x, 2}, {:auto_pay_optional_x, 2},
         :invalid_optional_x_action},
        {"malformed_1_tuple", {:auto_pay_optional_x}, {:auto_pay_optional_x},
         :invalid_optional_x_action},
        {"malformed_negative_x", {:auto_pay_optional_x, -1, :all_sources},
         {:auto_pay_optional_x, -1, :all_sources}, :invalid_x_value},
        {"engine_auto_x_on_tomb", {:auto_pay_x, 2, :auto}, :respond, :insufficient_mana},
        {"engine_auto_x_all_sources", {:auto_pay_x, 2, :all_sources}, :respond,
         :invalid_optional_cost_response},
        {"engine_pay_x_empty_pool", {:pay_x, 2}, :respond, :insufficient_mana}
      ]

      prepare = fn _, _, prompt, _ ->
        %{prompt: prompt, disposition: :decide, forced_answer: :none, reason: nil}
      end

      for {label, reply, expected_action_kind, expected_reason} <- rejected_cases,
          hooks <- [%{}, %{alice: prepare}] do
        res =
          Runner.play_game(%{store: store}, decks,
            turn_order: [:alice, :bob],
            seed: 41,
            max_steps: 100,
            prepare_prompt: hooks,
            policies: %{
              alice: {ConfiguredOptionalXPolicy, %{reply: reply}},
              bob: {Heuristic, %{}}
            }
          )

        failed = List.last(res.attempts)

        expected_action =
          if expected_action_kind == :respond,
            do: {:respond, failed.prompt_id, reply},
            else: expected_action_kind

        assert res.status == :stalled
        assert res.outcome == {:optional_x_payment_rejected, expected_action, expected_reason}
        assert res.prompt_retries == 0
        assert res.auto_pays == 0

        assert failed.action == expected_action
        assert failed.source == :policy
        assert failed.decision_ref == res.policy_decisions
        assert failed.prompt_kind == :pay_optional_cost
        assert is_integer(failed.prompt_id)
        assert failed.step_before == res.steps
        assert failed.step_after == res.steps
        assert failed.outcome == {:error, expected_reason}
        assert Reproducer.classify_finding(failed) == :policy_mistake

        # No synthetic decline or follow-up attempt was emitted after the rejected payment.
        refute Enum.any?(
                 res.attempts,
                 &(&1.prompt_kind == :pay_optional_cost and
                     &1.attempt_index > failed.attempt_index)
               )

        refute Enum.any?(res.action_log, &(&1 == {:alice, expected_action}))

        # v4 bundle reproduces the stalled rejection and preserves the original open prompt and state.
        case_dir = Path.join(dir, label)
        bundle_path = Reproducer.save_bundle(case_dir, decks, res, %{card_store_digest: digest})
        assert {:clean, steps} = Reproducer.verify_bundle(bundle_path, store)
        assert steps == res.steps

        {replayed_state, _sess, replayed_recs, _evs} = replay_decoded_bundle(bundle_path, store)
        assert List.last(replayed_recs).outcome == {:error, expected_reason}

        assert %Prompt{kind: :pay_optional_cost, player_id: :alice} =
                 replayed_state.pending_prompt

        assert replayed_state.pending_prompt.id == failed.prompt_id
        assert replayed_state.pending_prompt.options.has_x? == true
        assert replayed_state.players.alice.life == 20

        assert Enum.all?(
                 replayed_state.zones.battlefield,
                 &(not replayed_state.objects[&1].tapped?)
               )

        # On the :auto case, verify tampering the failed attempt to :all_sources is caught as diverged.
        if label == "auto_on_tomb" do
          bundle = bundle_path |> File.read!() |> :erlang.binary_to_term()

          widened = %{
            bundle
            | attempts:
                List.update_at(bundle.attempts, -1, fn rec ->
                  %{rec | action: {:auto_pay_optional_x, 2, :all_sources}}
                end)
          }

          tampered_path = Path.join(case_dir, "widened.etf")
          File.write!(tampered_path, :erlang.term_to_binary(widened))

          assert {:error, {:diverged, _, _, :ok}} = Reproducer.verify_bundle(tampered_path, store)
        end
      end

      # 2. Unknown feasibility (bounded planner search cutoff on Loop Fountain at X = 200) fails
      #    closed in Runner without declining and reproduces cleanly via v4 Reproducer.
      loop_fountain =
        card("Loop Fountain",
          types: [:land],
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :activated,
              mana_ability?: true,
              source_zones: [:battlefield],
              cost: [{:pay_life, 1}],
              effect: {:seq, [{:add_mana, :W, 1}, {:change_life, :gain, :controller, 1}]},
              text: "Pay 1 life: Add {W}. You gain 1 life."
            }
          ]
        )

      dark_filler = card("Dark Relic", types: [:artifact], mana_cost: %{B: 9})
      unsure_store = CardStore.new([loop_fountain, plains, spell, dark_filler])
      unsure_digest = CardStore.snapshot_digest(unsure_store)

      unsure_decks = %{
        alice:
          List.duplicate(loop_fountain, 4) ++
            List.duplicate(spell, 3) ++
            List.duplicate(dark_filler, 3),
        bob: List.duplicate(plains, 4) ++ List.duplicate(dark_filler, 4)
      }

      unsure_res =
        Runner.play_game(%{store: unsure_store}, unsure_decks,
          turn_order: [:alice, :bob],
          seed: 41,
          max_steps: 100,
          policies: %{
            alice:
              {ConfiguredOptionalXPolicy, %{reply: {:auto_pay_optional_x, 200, :all_sources}}},
            bob: {Heuristic, %{}}
          }
        )

      unsure_failed = List.last(unsure_res.attempts)
      assert unsure_res.status == :stalled

      assert unsure_res.outcome ==
               {:optional_x_payment_rejected, {:auto_pay_optional_x, 200, :all_sources},
                {:unsure, :set_aside_sources}}

      assert unsure_res.prompt_retries == 0
      assert unsure_res.auto_pays == 0
      assert unsure_failed.source == :policy
      assert unsure_failed.decision_ref == unsure_res.policy_decisions
      assert unsure_failed.prompt_kind == :pay_optional_cost
      assert unsure_failed.outcome == {:error, {:unsure, :set_aside_sources}}

      unsure_dir = Path.join(dir, "unsure_repl")

      unsure_path =
        Reproducer.save_bundle(unsure_dir, unsure_decks, unsure_res, %{
          card_store_digest: unsure_digest
        })

      assert {:clean, steps} = Reproducer.verify_bundle(unsure_path, unsure_store)
      assert steps == unsure_res.steps

      {unsure_state, _, _, _} = replay_decoded_bundle(unsure_path, unsure_store)
      assert %Prompt{kind: :pay_optional_cost, id: id} = unsure_state.pending_prompt
      assert id == unsure_failed.prompt_id
      assert unsure_state.players.alice.life == 20
      assert Enum.all?(unsure_state.zones.battlefield, &(not unsure_state.objects[&1].tapped?))

      # 3. Explicit :decline and fixed-cost optional `true` (:auto_pay_optional) remain intact in Runner.
      decline_res =
        Runner.play_game(%{store: store}, decks,
          turn_order: [:alice, :bob],
          seed: 41,
          max_steps: 60,
          policies: %{
            alice: {ConfiguredOptionalXPolicy, %{reply: :decline}},
            bob: {Heuristic, %{}}
          }
        )

      assert Enum.any?(
               decline_res.attempts,
               &match?(
                 %{
                   prompt_kind: :pay_optional_cost,
                   source: :policy,
                   action: {:respond, _, :decline},
                   outcome: :ok
                 },
                 &1
               )
             )

      assert decline_res.prompt_retries == 0

      dec_path =
        Reproducer.save_bundle(Path.join(dir, "explicit_decline"), decks, decline_res, %{
          card_store_digest: digest
        })

      assert {:clean, _} = Reproducer.verify_bundle(dec_path, store)

      defmodule FixedPayPolicy do
        @behaviour Preme.Playtest.Policy
        alias Preme.Playtest.Policy.Heuristic

        @impl true
        def choose_action(proj, legal, recent, ctx),
          do: Heuristic.choose_action(proj, legal, recent, ctx)

        @impl true
        def answer_prompt(
              _proj,
              %{kind: :pay_optional_cost, choice_spec: {:boolean, _}},
              _recent,
              ctx
            ),
            do: {true, ctx}

        def answer_prompt(proj, prompt, recent, ctx),
          do: Heuristic.answer_prompt(proj, prompt, recent, ctx)
      end

      fixed_spell = fixed_optional_sorcery()
      fixed_store = CardStore.new([tomb, plains, fixed_spell, filler])

      fixed_decks = %{
        alice:
          List.duplicate(tomb, 4) ++ List.duplicate(fixed_spell, 3) ++ List.duplicate(filler, 3),
        bob: List.duplicate(plains, 4) ++ List.duplicate(filler, 4)
      }

      fixed_res =
        Runner.play_game(%{store: fixed_store}, fixed_decks,
          turn_order: [:alice, :bob],
          seed: 41,
          max_steps: 100,
          policies: %{alice: {FixedPayPolicy, %{}}, bob: {Heuristic, %{}}}
        )

      assert fixed_res.status == :finished
      assert fixed_res.outcome == {:win, :alice}
      assert Enum.any?(fixed_res.action_log, &(&1 == {:alice, :auto_pay_optional}))

      fixed_path =
        Reproducer.save_bundle(Path.join(dir, "fixed_opt"), fixed_decks, fixed_res, %{
          card_store_digest: CardStore.snapshot_digest(fixed_store)
        })

      assert {:clean, _} = Reproducer.verify_bundle(fixed_path, fixed_store)
    end
  end

  # ============================================================================
  # 7. Historical fixed-cost and optional-X behavior preserved
  # ============================================================================

  describe "historical fixed-cost and optional-X behavior" do
    test "fixed-cost :auto_pay_optional pays with Synthetic Tomb and round-trips through v4 Reproducer",
         %{tmp_dir: dir} do
      tomb = synthetic_tomb()
      spell = fixed_optional_sorcery()
      filler = filler_card()
      store = CardStore.new([tomb, spell, filler])
      alice_deck = [tomb, spell | List.duplicate(filler, 5)]
      bob_deck = List.duplicate(filler, 8)
      {acc, decks} = start_deck_game_to_optional_prompt(alice_deck, bob_deck, store, 53)

      assert {:boolean, %{true_value: true, false_value: false, default_decline: false}} ==
               Projection.describe_prompt(acc.state, :alice).choice_spec

      acc = run_step(acc, :alice, :auto_pay_optional, card_store: store)
      assert List.last(acc.attempts).outcome == :ok
      assert acc.state.status == :finished
      assert acc.state.outcome == {:win, :alice}
      assert acc.state.players.alice.life == 18

      path = Reproducer.save_bundle(dir, decks, to_bundle_result(acc, 53))
      assert {:clean, _} = Reproducer.verify_bundle(path, store)
    end

    test "historical {:auto_pay_x, x, :auto | :lands_only} and pool {:pay_x, x} remain intact" do
      {state, _} =
        setup_game(
          battlefield: [
            %{label: :rock, card_def: double_colorless_rock()},
            %{label: :plains, card_def: basic_land("Plains", "Plains")}
          ]
        )

      {prompt, opt_state} = open_optional_x(state)

      # :lands_only refuses Double Rock for X = 2, pays X = 1 from Plains.
      assert {:error, :insufficient_mana} ==
               Engine.handle_action(
                 opt_state,
                 :alice,
                 {:respond, prompt.id, {:auto_pay_x, 2, :lands_only}}
               )

      assert {:ok, lands_paid, _} =
               Engine.handle_action(
                 opt_state,
                 :alice,
                 {:respond, prompt.id, {:auto_pay_x, 1, :lands_only}}
               )

      assert lands_paid.players.alice.life == 22

      # :auto pays X = 3 using Double Rock + Plains.
      assert {:ok, auto_paid, _} =
               Engine.handle_action(
                 opt_state,
                 :alice,
                 {:respond, prompt.id, {:auto_pay_x, 3, :auto}}
               )

      assert auto_paid.players.alice.life == 24

      # Direct pool {:pay_x, 2} and {:pay_x, 2, %{pay: %{C: 2}}} still work.
      pooled = update_in(opt_state.players.alice.mana_pool, &ManaPool.add(&1, :C, 2))

      assert {:ok, pool_auto, _} =
               Engine.handle_action(pooled, :alice, {:respond, prompt.id, {:pay_x, 2}})

      assert pool_auto.players.alice.life == 23

      assert {:ok, pool_explicit, _} =
               Engine.handle_action(
                 pooled,
                 :alice,
                 {:respond, prompt.id, {:pay_x, 2, %{pay: %{C: 2}}}}
               )

      assert pool_explicit.players.alice.life == 23
    end
  end
end
