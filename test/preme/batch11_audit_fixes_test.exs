defmodule Preme.Batch11AuditFixesTest do
  @moduledoc """
  Regression tests for every finding from the Batch 11 audit (D1–D6).
  Each test fails without its corresponding fix.
  """
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.CardStore
  alias Preme.ContinuousEffect
  alias Preme.DelayedTrigger
  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.ManaCost
  alias Preme.ManaPool
  alias Preme.Oracle.StepExecutor
  alias Preme.Projection
  alias Preme.Prompt
  alias Preme.ReplacementEffect
  alias Preme.TestCardStore
  alias Preme.Zones

  @doc false
  def on_vm_done(state, _ctx, events), do: {:ok, state, events}

  setup_all do
    store = TestCardStore.default!()
    %{store: store}
  end

  defp base_state(players_list, opts \\ []) do
    players =
      Map.new(players_list, fn pid ->
        {pid, %{name: pid |> Atom.to_string() |> String.capitalize(), life: 20}}
      end)

    {:ok, state, _labels} =
      Engine.from_setup(%{
        turn_order: players_list,
        players: players,
        active_player_id: Keyword.get(opts, :active, hd(players_list)),
        step: Keyword.get(opts, :step, :precombat_main),
        seed: 42
      })

    state
  end

  defp put_custom_obj(state, owner, ctrl, name, opts \\ []) do
    {oid, state} = GameState.allocate_object_id(state)
    {eid, state} = GameState.allocate_entity_id(state)
    {ts, state} = GameState.allocate_timestamp(state)
    zone = Keyword.get(opts, :zone, :battlefield)

    card_def = %CardDefinition{
      oracle_id: "b11-audit-#{oid}",
      name: name,
      layout: "normal",
      types: Keyword.get(opts, :types, [:creature]),
      subtypes: Keyword.get(opts, :subtypes, []),
      mana_cost: Keyword.get(opts, :mana_cost),
      mana_value: Keyword.get(opts, :mana_value, 0),
      power: Keyword.get(opts, :power, 2),
      toughness: Keyword.get(opts, :toughness, 2),
      abilities: Keyword.get(opts, :abilities, []),
      supported?: true
    }

    obj = %GameObject{
      object_id: oid,
      entity_id: eid,
      kind: Keyword.get(opts, :kind, :card),
      definition_id: card_def.oracle_id,
      owner_id: owner,
      controller_id: ctrl,
      observed_controller_id: ctrl,
      zone: zone,
      base: card_def,
      attached_to: Keyword.get(opts, :attached_to),
      timestamp: ts,
      tapped?: Keyword.get(opts, :tapped?, false),
      counters: Keyword.get(opts, :counters, %{}),
      damage_marked: Keyword.get(opts, :damage_marked, 0),
      damaged_by_deathtouch?: Keyword.get(opts, :damaged_by_deathtouch?, false),
      chosen_modes: Keyword.get(opts, :chosen_modes, %{}),
      linked_exiled_ids: Keyword.get(opts, :linked_exiled_ids, []),
      entered_turn: 0,
      controlled_since_turn_start: ctrl
    }

    state = %{
      state
      | objects: Map.put(state.objects, oid, obj),
        zones: Map.update!(state.zones, zone, &(&1 ++ [oid]))
    }

    {state, oid}
  end

  defp add_card(state, store, name, owner, ctrl, zone) do
    {:ok, card_def} = CardStore.fetch_by_name(store, name)
    {oid, state} = GameState.allocate_object_id(state)
    {eid, state} = GameState.allocate_entity_id(state)
    {ts, state} = GameState.allocate_timestamp(state)

    obj = %GameObject{
      object_id: oid,
      entity_id: eid,
      kind: :card,
      definition_id: card_def.oracle_id,
      owner_id: owner,
      controller_id: ctrl,
      observed_controller_id: ctrl,
      zone: zone,
      base: card_def,
      timestamp: ts,
      entered_turn: 0,
      controlled_since_turn_start: ctrl
    }

    state = %{
      state
      | objects: Map.put(state.objects, oid, obj),
        zones: Map.update!(state.zones, zone, &(&1 ++ [oid]))
    }

    {state, oid}
  end

  defp parse_mana!(str) do
    {:ok, mc} = ManaCost.parse(str)
    mc
  end

  # ============================================================================
  # D1: Multiplayer continuations ({:player_list, ...}) & CR 101.4 APNAP untap
  # ============================================================================

  describe "D1: multiplayer continuations in reveal_hand_and_choose_discard and choose_and_untap" do
    test "reveal_hand_and_choose_discard over :each_opponent reveals all hands first and discards simultaneously (CR 101.4)" do
      state = base_state([:alice, :bob, :carol])
      {state, bob_spell} = put_custom_obj(state, :bob, :bob, "Bob Spell", zone: {:hand, :bob})

      {state, carol_spell} =
        put_custom_obj(state, :carol, :carol, "Carol Spell", zone: {:hand, :carol})

      bob_eid = state.objects[bob_spell].entity_id
      carol_eid = state.objects[carol_spell].entity_id

      op = {:reveal_hand_and_choose_discard, :controller, :each_opponent, {:not, {:type, :land}}}
      ctx = %{controller_id: :alice, source_object_id: nil}

      {:awaiting_input, :alice, %Prompt{kind: :choose_objects} = p1, st1, evs1} =
        VM.run(state, op, ctx, {__MODULE__, :on_vm_done, %{}})

      # Both opponents' hands are revealed simultaneously before any choice is made.
      assert p1.options.candidates == [bob_spell]

      assert Enum.any?(
               evs1,
               &match?(
                 %Events.CardsShown{
                   entity_ids: [^bob_eid, ^carol_eid],
                   reason: :reveal,
                   viewers: [:alice, :bob, :carol]
                 },
                 &1
               )
             )

      {:awaiting_input, :alice, %Prompt{kind: :choose_objects} = p2, st2, evs2} =
        Engine.handle_action(st1, :alice, {:respond, [bob_spell]})

      # CR 101.4: Bob has NOT discarded yet while Alice chooses Carol's card.
      assert Zones.ids(st2, {:hand, :bob}) == [bob_spell]
      assert Zones.ids(st2, {:graveyard, :bob}) == []
      refute Enum.any?(evs2, &match?(%Events.DiscardCard{}, &1))
      assert p2.options.candidates == [carol_spell]

      {:ok, final, evs3} = Engine.handle_action(st2, :alice, {:respond, [carol_spell]})

      # Both discards execute together in one simultaneous batch.
      discarded_pairs =
        for %Events.DiscardCard{player_id: pid, object_id: oid} <- evs3, do: {pid, oid}

      assert discarded_pairs == [{:bob, bob_spell}, {:carol, carol_spell}]
      assert Zones.ids(final, {:hand, :bob}) == []
      assert length(Zones.ids(final, {:graveyard, :bob})) == 1
      assert Zones.ids(final, {:hand, :carol}) == []
      assert length(Zones.ids(final, {:graveyard, :carol})) == 1
    end

    test "choose_and_untap over :each_player gathers APNAP choices before untapping all simultaneously (CR 101.4)" do
      state = base_state([:alice, :bob, :carol])
      {state, a_perm} = put_custom_obj(state, :alice, :alice, "Alice Perm", tapped?: true)
      {state, b_perm} = put_custom_obj(state, :bob, :bob, "Bob Perm", tapped?: true)
      {state, c_perm} = put_custom_obj(state, :carol, :carol, "Carol Perm", tapped?: true)

      op =
        {:choose_and_untap, :each_player, {:and, [:permanent, {:controller, :you}]}, {:up_to, 1}}

      ctx = %{controller_id: :alice, source_object_id: nil}

      {:awaiting_input, :alice, %Prompt{kind: :choose_objects} = p1, st1, _evs1} =
        VM.run(state, op, ctx, {__MODULE__, :on_vm_done, %{}})

      assert p1.options.candidates == [a_perm]

      {:awaiting_input, :bob, %Prompt{kind: :choose_objects} = p2, st2, evs2} =
        Engine.handle_action(st1, :alice, {:respond, [a_perm]})

      # CR 101.4: Alice's permanent has NOT untapped yet while Bob chooses.
      assert p2.options.candidates == [b_perm]
      assert Map.fetch!(st2.objects, a_perm).tapped? == true
      refute Enum.any?(evs2, &match?(%Events.UntapPermanent{}, &1))

      {:awaiting_input, :carol, %Prompt{kind: :choose_objects} = p3, st3, evs3} =
        Engine.handle_action(st2, :bob, {:respond, [b_perm]})

      # Neither Alice's nor Bob's permanent has untapped while Carol chooses.
      assert p3.options.candidates == [c_perm]
      assert Map.fetch!(st3.objects, a_perm).tapped? == true
      assert Map.fetch!(st3.objects, b_perm).tapped? == true
      refute Enum.any?(evs3, &match?(%Events.UntapPermanent{}, &1))

      {:ok, final, evs4} = Engine.handle_action(st3, :carol, {:respond, [c_perm]})

      # All three untap simultaneously in the final batch.
      untapped_ids =
        for %Events.UntapPermanent{object_id: oid, changed?: true} <- evs4, do: oid

      assert untapped_ids == [a_perm, b_perm, c_perm]
      assert Map.fetch!(final.objects, a_perm).tapped? == false
      assert Map.fetch!(final.objects, b_perm).tapped? == false
      assert Map.fetch!(final.objects, c_perm).tapped? == false
    end
  end

  # ============================================================================
  # D2: Projection.omniscient/1 & StepExecutor.interchangeable_signature/5
  # ============================================================================

  describe "D2: interchangeability check includes must_be_blocked_count, linked_exiled_ids, and other per-object state" do
    defp pause_sacrifice_prompt(state, cands) do
      op = {:choose_and_sacrifice, :controller, :creature, 1}
      ctx = %{controller_id: :alice, source_object_id: nil}

      {:awaiting_input, :alice, %Prompt{kind: :sacrifice_objects} = prompt, paused, _evs} =
        VM.run(state, op, ctx, {__MODULE__, :on_vm_done, %{}})

      assert Enum.sort(prompt.options.candidates) == Enum.sort(cands)
      paused
    end

    test "unlabeled creatures differing in must_be_blocked_count are not interchangeable" do
      state = base_state([:alice, :bob])
      {state, cub1} = put_custom_obj(state, :alice, :alice, "Bear Cub")
      {state, cub2} = put_custom_obj(state, :alice, :alice, "Bear Cub")

      {eid1, state} = GameState.allocate_effect_id(state)
      {ts1, state} = GameState.allocate_timestamp(state)

      ce = %ContinuousEffect{
        id: eid1,
        source_object_id: cub1,
        controller_id: :alice,
        timestamp: ts1,
        duration: :until_end_of_turn,
        affected_object_ids: MapSet.new([cub1]),
        modifications: [{:rule, :must_be_blocked}]
      }

      state = %{state | continuous_effects: [ce]}

      view = Projection.omniscient(state)
      assert view.objects[cub1].must_be_blocked_count == 1
      assert view.objects[cub2].must_be_blocked_count == 0

      paused = pause_sacrifice_prompt(state, [cub1, cub2])

      assert {:fail, reason} = StepExecutor.resolve_pending_prompt(paused, %{}, %{})
      assert reason =~ "unanswered"
    end

    test "unlabeled creatures differing in linked_exiled_ids are not interchangeable" do
      state = base_state([:alice, :bob])

      {state, exiled_art} =
        put_custom_obj(state, :alice, :alice, "Relic", zone: :exile, types: [:artifact])

      {state, d1} =
        put_custom_obj(state, :alice, :alice, "Hoarding Dragon", linked_exiled_ids: [exiled_art])

      {state, d2} =
        put_custom_obj(state, :alice, :alice, "Hoarding Dragon", linked_exiled_ids: [])

      view = Projection.omniscient(state)
      assert view.objects[d1].linked_exiled_ids == [exiled_art]
      assert view.objects[d2].linked_exiled_ids == []

      paused = pause_sacrifice_prompt(state, [d1, d2])

      assert {:fail, reason} = StepExecutor.resolve_pending_prompt(paused, %{}, %{})
      assert reason =~ "unanswered"
    end

    test "unlabeled permanents differing in exile_links, chosen_modes, or damaged_by_deathtouch? are not interchangeable" do
      # Case 1: exile_links (Banishing Light style)
      state = base_state([:alice, :bob])
      {state, ex_card} = put_custom_obj(state, :bob, :bob, "Bear Cub", zone: :exile)
      {state, c1} = put_custom_obj(state, :alice, :alice, "Jailer")
      {state, c2} = put_custom_obj(state, :alice, :alice, "Jailer")
      state = %{state | exile_links: [%{source_object_id: c1, exiled_object_id: ex_card}]}

      view = Projection.omniscient(state)
      assert view.objects[c1].exile_linked_ids == [ex_card]
      assert view.objects[c2].exile_linked_ids == []

      paused = pause_sacrifice_prompt(state, [c1, c2])
      assert {:fail, _} = StepExecutor.resolve_pending_prompt(paused, %{}, %{})

      # Case 2: chosen_modes (CR 700.2)
      state2 = base_state([:alice, :bob])

      {state2, m1} =
        put_custom_obj(state2, :alice, :alice, "Pact Creature",
          chosen_modes: %{{:line, 1} => MapSet.new([1])}
        )

      {state2, m2} = put_custom_obj(state2, :alice, :alice, "Pact Creature", chosen_modes: %{})

      paused2 = pause_sacrifice_prompt(state2, [m1, m2])
      assert {:fail, _} = StepExecutor.resolve_pending_prompt(paused2, %{}, %{})

      # Case 3: damaged_by_deathtouch?
      state3 = base_state([:alice, :bob])

      {state3, dt1} =
        put_custom_obj(state3, :alice, :alice, "Sturdy",
          damage_marked: 1,
          damaged_by_deathtouch?: true
        )

      {state3, dt2} =
        put_custom_obj(state3, :alice, :alice, "Sturdy",
          damage_marked: 1,
          damaged_by_deathtouch?: false
        )

      paused3 = pause_sacrifice_prompt(state3, [dt1, dt2])
      assert {:fail, _} = StepExecutor.resolve_pending_prompt(paused3, %{}, %{})
    end

    test "unlabeled creatures with distinct identically-statted labeled attachments are not interchangeable" do
      state = base_state([:alice, :bob])
      {state, c1} = put_custom_obj(state, :alice, :alice, "Bear Cub")
      {state, c2} = put_custom_obj(state, :alice, :alice, "Bear Cub")

      {state, aura_a} =
        put_custom_obj(state, :bob, :bob, "Aura",
          types: [:enchantment],
          subtypes: ["Aura"],
          power: nil,
          toughness: nil,
          attached_to: c1
        )

      {state, aura_b} =
        put_custom_obj(state, :bob, :bob, "Aura",
          types: [:enchantment],
          subtypes: ["Aura"],
          power: nil,
          toughness: nil,
          attached_to: c2
        )

      labels = %{
        "aura_a" => state.objects[aura_a].entity_id,
        "aura_b" => state.objects[aura_b].entity_id
      }

      paused = pause_sacrifice_prompt(state, [c1, c2])
      assert {:fail, reason} = StepExecutor.resolve_pending_prompt(paused, labels, %{})
      assert reason =~ "unanswered"
    end

    test "unlabeled creatures differing in delayed triggers, locked replacements, continuous effect durations, or turn history are not interchangeable" do
      # (a) tracking delayed trigger
      state_dt = base_state([:alice, :bob])
      {state_dt, a1} = put_custom_obj(state_dt, :alice, :alice, "Token")
      {state_dt, a2} = put_custom_obj(state_dt, :alice, :alice, "Token")

      dt = %DelayedTrigger{
        id: 1,
        controller_id: :alice,
        event: {:step_begins, :end_step},
        effect: {:sacrifice, {:tracked, 0}},
        tracked_object_ids: [a1]
      }

      state_dt = %{state_dt | delayed_triggers: [dt]}
      paused_dt = pause_sacrifice_prompt(state_dt, [a1, a2])
      assert {:fail, _} = StepExecutor.resolve_pending_prompt(paused_dt, %{}, %{})

      # (b) locked replacement effect
      state_re = base_state([:alice, :bob])
      {state_re, b1} = put_custom_obj(state_re, :alice, :alice, "Bear Cub")
      {state_re, b2} = put_custom_obj(state_re, :alice, :alice, "Bear Cub")

      re = %ReplacementEffect{
        id: 1,
        controller_id: :alice,
        kind: :replacement,
        timestamp: 1,
        duration: :until_end_of_turn,
        affected_object_ids: MapSet.new([b1]),
        pattern: {:zone_move, %{from: :battlefield, to: :graveyard, object: :affected}},
        modification: {:redirect, :exile}
      }

      state_re = %{state_re | replacement_effects: [re]}
      paused_re = pause_sacrifice_prompt(state_re, [b1, b2])
      assert {:fail, _} = StepExecutor.resolve_pending_prompt(paused_re, %{}, %{})

      # (c) locked continuous effects with different durations (:permanent vs :until_end_of_turn)
      state_ce = base_state([:alice, :bob])
      {state_ce, c1} = put_custom_obj(state_ce, :alice, :alice, "Bear Cub")
      {state_ce, c2} = put_custom_obj(state_ce, :alice, :alice, "Bear Cub")

      ce_perm = %ContinuousEffect{
        id: 1,
        controller_id: :alice,
        timestamp: 1,
        duration: :permanent,
        affected_object_ids: MapSet.new([c1]),
        modifications: [{:layer7c, {:modify_pt, {1, 1}}}]
      }

      ce_eot = %ContinuousEffect{
        id: 2,
        controller_id: :alice,
        timestamp: 2,
        duration: :until_end_of_turn,
        affected_object_ids: MapSet.new([c2]),
        modifications: [{:layer7c, {:modify_pt, {1, 1}}}]
      }

      state_ce = %{state_ce | continuous_effects: [ce_perm, ce_eot]}
      paused_ce = pause_sacrifice_prompt(state_ce, [c1, c2])
      assert {:fail, _} = StepExecutor.resolve_pending_prompt(paused_ce, %{}, %{})

      # (d) per-object turn history (attack_counts / combat_damage_to_players / damage_dealt_this_turn)
      state_th = base_state([:alice, :bob])
      {state_th, d1} = put_custom_obj(state_th, :alice, :alice, "Bear Cub")
      {state_th, d2} = put_custom_obj(state_th, :alice, :alice, "Bear Cub")

      th = %{state_th.turn_history | attack_counts: %{d1 => 1}}
      state_th = %{state_th | turn_history: th}
      paused_th = pause_sacrifice_prompt(state_th, [d1, d2])
      assert {:fail, _} = StepExecutor.resolve_pending_prompt(paused_th, %{}, %{})
    end
  end

  # ============================================================================
  # D3: Multi-plan :choose_cast_plan ambiguity check for nested casts
  # ============================================================================

  describe "D3: multi-plan :choose_cast_plan ambiguity detection on nested casts" do
    defp dual_exile_cast_abilities do
      [
        %{id: {:line, 1}, line: 1, kind: :spell, effect: {:gain_life, :controller, 1}},
        %{id: {:line, 2}, line: 2, kind: :cast_permission, from: :exile, additional_cost: []},
        %{
          id: {:line, 3},
          line: 3,
          kind: :cast_permission,
          from: :exile,
          additional_cost: [{:mana, parse_mana!("{1}")}]
        }
      ]
    end

    test "fails as ambiguous when nested cast produces :nested_next across two payable distinct-cost plans" do
      state = base_state([:alice, :bob])
      pool = ManaPool.new() |> ManaPool.add(:R, 2)
      state = put_in(state.players[:alice].mana_pool, pool)

      {state, spell_a} =
        put_custom_obj(state, :alice, :alice, "Dual Exile Cast",
          zone: :exile,
          types: [:instant],
          mana_cost: parse_mana!("{R}"),
          mana_value: 1,
          abilities: dual_exile_cast_abilities()
        )

      {state, spell_b} =
        put_custom_obj(state, :alice, :alice, "Second Exile Cast",
          zone: :exile,
          types: [:instant],
          mana_cost: parse_mana!("{R}"),
          mana_value: 1,
          abilities: [
            %{id: {:line, 1}, line: 1, kind: :spell, effect: {:gain_life, :controller, 1}},
            %{id: {:line, 2}, line: 2, kind: :cast_permission, from: :exile, additional_cost: []}
          ]
        )

      op =
        {:cast_from_objects, :controller, {:var, :pool},
         %{without_paying?: false, any_number?: true}}

      ctx = %{controller_id: :alice, source_object_id: nil, env: %{pool: [spell_a, spell_b]}}

      {:awaiting_input, :alice, %Prompt{kind: :choose_cast_from_exile}, paused, _evs} =
        VM.run(state, op, ctx, {__MODULE__, :on_vm_done, %{}})

      labels = %{
        "spell_a" => Map.fetch!(paused.objects, spell_a).entity_id,
        "spell_b" => Map.fetch!(paused.objects, spell_b).entity_id
      }

      choices = %{
        "alice" => %{
          "casts" => [%{"card" => "spell_a"}]
        }
      }

      assert {:fail, reason} = StepExecutor.resolve_pending_prompt(paused, labels, choices)
      assert reason =~ "ambiguous choose_cast_plan"
    end

    test "fails as ambiguous when nested cast produces :nested_done_prompt across two payable distinct-cost plans" do
      state = base_state([:alice, :bob])
      pool = ManaPool.new() |> ManaPool.add(:R, 2)
      state = put_in(state.players[:alice].mana_pool, pool)

      # Follow-up :choose_and_sacrifice in :seq ensures casting the lone nested spell
      # transitions directly into a post-commit prompt (`:nested_done_prompt`).
      {state, v1} = put_custom_obj(state, :alice, :alice, "Victim A")
      {state, v2} = put_custom_obj(state, :alice, :alice, "Victim B")

      {state, spell_a} =
        put_custom_obj(state, :alice, :alice, "Dual Exile Cast",
          zone: :exile,
          types: [:instant],
          mana_cost: parse_mana!("{R}"),
          mana_value: 1,
          abilities: dual_exile_cast_abilities()
        )

      op =
        {:seq,
         [
           {:cast_from_objects, :controller, {:var, :pool},
            %{without_paying?: false, any_number?: true}},
           {:choose_and_sacrifice, :controller, :creature, 1}
         ]}

      ctx = %{controller_id: :alice, source_object_id: nil, env: %{pool: [spell_a]}}

      {:awaiting_input, :alice, %Prompt{kind: :choose_cast_from_exile}, paused, _evs} =
        VM.run(state, op, ctx, {__MODULE__, :on_vm_done, %{}})

      labels = %{
        "spell_a" => Map.fetch!(paused.objects, spell_a).entity_id,
        "v1" => Map.fetch!(paused.objects, v1).entity_id,
        "v2" => Map.fetch!(paused.objects, v2).entity_id
      }

      # Supply the follow-up sacrifice choice so without the fix List.last(results)
      # would silently succeed instead of failing as ambiguous.
      choices = %{
        "alice" => %{
          "casts" => [%{"card" => "spell_a"}],
          "sacrifice" => ["v1"]
        }
      }

      assert {:fail, reason} = StepExecutor.resolve_pending_prompt(paused, labels, choices)
      assert reason =~ "ambiguous choose_cast_plan"
    end
  end

  # ============================================================================
  # D4: EmptyManaPool preserves persistent tagged mana & skips empty events
  # ============================================================================

  describe "D4: EmptyManaPool with persistent and tagged mana (CR 106.4, 106.6, 500.5)" do
    test "emits no EmptyManaPool event when all mana in the pool persists" do
      state = base_state([:alice, :bob])
      pool = ManaPool.new() |> ManaPool.add_persistent(:R, 2)
      state = put_in(state.players[:alice].mana_pool, pool)

      {next, events} = EventPipeline.apply_event(state, %Events.EmptyManaPool{player_id: :alice})

      assert events == []
      assert ManaPool.to_map(next.players[:alice].mana_pool)[:R] == 2
    end

    test "preserves delayed triggers for persistent tagged mana while pruning lost tags" do
      state = base_state([:alice, :bob])

      persist_tagged = %{type: :R, tag: :t_persist, restriction: nil, persist_until_eot?: true}
      normal_tagged = %{type: :G, tag: :t_normal, restriction: nil, persist_until_eot?: false}

      pool = %ManaPool{
        mana: %{W: 0, U: 0, B: 0, R: 1, G: 1, C: 0},
        units: [persist_tagged, normal_tagged]
      }

      dt_persist = %DelayedTrigger{
        id: 1,
        source_object_id: 1,
        controller_id: :alice,
        event: {:mana_spent, :t_persist},
        effect: {:gain_life, :controller, 1}
      }

      dt_normal = %DelayedTrigger{
        id: 2,
        source_object_id: 1,
        controller_id: :alice,
        event: {:mana_spent, :t_normal},
        effect: {:gain_life, :controller, 1}
      }

      state = %{
        put_in(state.players[:alice].mana_pool, pool)
        | delayed_triggers: [dt_persist, dt_normal]
      }

      {next, events} = EventPipeline.apply_event(state, %Events.EmptyManaPool{player_id: :alice})

      assert [%Events.EmptyManaPool{player_id: :alice, removed: %{G: 1}}] = events
      assert ManaPool.to_map(next.players[:alice].mana_pool)[:R] == 1
      assert ManaPool.to_map(next.players[:alice].mana_pool)[:G] == 0
      assert ManaPool.tags(next.players[:alice].mana_pool) == [:t_persist]
      assert Enum.map(next.delayed_triggers, & &1.event) == [{:mana_spent, :t_persist}]
    end
  end

  # ============================================================================
  # D5 & D6: valid_card_names opts contract & multiplayer :choose_player prompt
  # ============================================================================

  describe "D5: valid_card_names explicit error & StepExecutor.resolve_pending_prompt/4" do
    test "omitting valid_card_names on :choose_card_name returns :missing_valid_card_names; passing it accepts any Oracle card name",
         %{store: store} do
      state = base_state([:alice, :bob])

      {state, spyglass} =
        add_card(state, store, "Sorcerous Spyglass", :alice, :alice, {:hand, :alice})

      {state, _bear} = add_card(state, store, "Bear Cub", :bob, :bob, {:hand, :bob})

      {:awaiting_input, :alice, %Prompt{kind: :choose_card_name}, paused, _evs} =
        EventPipeline.apply_all_and_continue(
          state,
          [
            %Events.MoveZone{
              object_id: spyglass,
              from: {:hand, :alice},
              to: :battlefield,
              controller_id: :alice
            }
          ],
          {__MODULE__, :on_vm_done, %{}},
          []
        )

      # Omitting valid_card_names fails explicitly even for a card present in state.objects.
      assert {:error, :missing_valid_card_names} =
               Engine.handle_action(paused, :alice, {:respond, "Bear Cub"})

      assert {:error, :missing_valid_card_names} =
               Engine.handle_action(paused, :alice, {:respond, "Lightning Bolt"})

      # Passing valid_card_names accepts any Oracle card name (CR 201.4a) and rejects non-cards.
      assert {:error, {:invalid_card_name, "Not a Real Magic Card"}} =
               Engine.handle_action(paused, :alice, {:respond, "Not a Real Magic Card"},
                 valid_card_names: store.valid_card_names
               )

      assert {:ok, final_state, _evs} =
               Engine.handle_action(paused, :alice, {:respond, "Lightning Bolt"},
                 card_store: store
               )

      [bf_spyglass] = Zones.ids(final_state, :battlefield)
      assert final_state.objects[bf_spyglass].choices[:card_name] == "Lightning Bolt"

      # StepExecutor.resolve_pending_prompt/4 threads valid_card_names cleanly.
      assert {:ok, resolved} =
               StepExecutor.resolve_pending_prompt(
                 paused,
                 %{},
                 %{"alice" => %{"card_name" => "Lightning Bolt"}},
                 valid_card_names: store.valid_card_names
               )

      [resolved_spyglass] = Zones.ids(resolved, :battlefield)
      assert resolved.objects[resolved_spyglass].choices[:card_name] == "Lightning Bolt"

      # Missing valid_card_names must not falsely pass an illegal.card_name check.
      assert {:fail, reason} =
               StepExecutor.resolve_pending_prompt(paused, %{}, %{
                 "alice" => %{
                   "illegal" => %{"card_name" => "Not a Real Magic Card"},
                   "card_name" => "Bear Cub"
                 }
               })

      assert reason =~ "valid_card_names"
    end
  end

  describe "D6: multiplayer :choose_player prompt from Sorcerous Spyglass" do
    test "engine prompts :choose_player with >1 opponent and StepExecutor fails clearly", %{
      store: store
    } do
      state = base_state([:alice, :bob, :carol])

      {state, spyglass} =
        add_card(state, store, "Sorcerous Spyglass", :alice, :alice, {:hand, :alice})

      {state, _bob_card} = add_card(state, store, "Bear Cub", :bob, :bob, {:hand, :bob})
      {state, carol_card} = add_card(state, store, "Plains", :carol, :carol, {:hand, :carol})
      carol_eid = state.objects[carol_card].entity_id

      {:awaiting_input, :alice, %Prompt{kind: :choose_player} = prompt, paused, _evs} =
        EventPipeline.apply_all_and_continue(
          state,
          [
            %Events.MoveZone{
              object_id: spyglass,
              from: {:hand, :alice},
              to: :battlefield,
              controller_id: :alice
            }
          ],
          {__MODULE__, :on_vm_done, %{}},
          []
        )

      assert prompt.options == %{players: [:bob, :carol], reason: :look_hand}

      # Two-player oracle adapter fails explicitly on :choose_player without inventing a key.
      assert {:fail, reason} = StepExecutor.resolve_pending_prompt(paused, %{}, %{})
      assert reason =~ ":choose_player"

      # Multiplayer driver can answer :choose_player -> looks at Carol's hand -> :choose_card_name.
      {:awaiting_input, :alice, %Prompt{kind: :choose_card_name} = p2, paused2, evs2} =
        Engine.handle_action(paused, :alice, {:respond, :carol})

      assert p2.options.looked_player == :carol

      assert Enum.any?(
               evs2,
               &match?(
                 %Events.CardsShown{entity_ids: [^carol_eid], viewers: [:alice], reason: :look},
                 &1
               )
             )

      {:ok, final, _evs3} =
        Engine.handle_action(paused2, :alice, {:respond, "Lightning Bolt"},
          valid_card_names: store.valid_card_names
        )

      [bf_spyglass] = Zones.ids(final, :battlefield)
      assert final.objects[bf_spyglass].choices[:card_name] == "Lightning Bolt"
    end

    test "refreshes or collapses :choose_player from Sorcerous Spyglass when an opponent concedes",
         %{
           store: store
         } do
      # 3-player game: Carol conceding leaves only Bob, collapsing directly to :choose_card_name.
      state3 = base_state([:alice, :bob, :carol])

      {state3, spyglass3} =
        add_card(state3, store, "Sorcerous Spyglass", :alice, :alice, {:hand, :alice})

      {:awaiting_input, :alice, %Prompt{kind: :choose_player}, paused3, _evs} =
        EventPipeline.apply_all_and_continue(
          state3,
          [
            %Events.MoveZone{
              object_id: spyglass3,
              from: {:hand, :alice},
              to: :battlefield,
              controller_id: :alice
            }
          ],
          {__MODULE__, :on_vm_done, %{}},
          []
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_card_name} = p3, _after_concede3, _} =
        Engine.handle_action(paused3, :carol, :concede)

      assert p3.options.looked_player == :bob

      # 4-player game: Carol conceding leaves Bob and Dave, refreshing :choose_player and rejecting :carol.
      state4 = base_state([:alice, :bob, :carol, :dave])

      {state4, spyglass4} =
        add_card(state4, store, "Sorcerous Spyglass", :alice, :alice, {:hand, :alice})

      {:awaiting_input, :alice, %Prompt{kind: :choose_player}, paused4, _evs} =
        EventPipeline.apply_all_and_continue(
          state4,
          [
            %Events.MoveZone{
              object_id: spyglass4,
              from: {:hand, :alice},
              to: :battlefield,
              controller_id: :alice
            }
          ],
          {__MODULE__, :on_vm_done, %{}},
          []
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_player} = p4, after_concede4, _} =
        Engine.handle_action(paused4, :carol, :concede)

      assert p4.options.players == [:bob, :dave]

      assert {:error, {:invalid_player_choice, :carol}} =
               Engine.handle_action(after_concede4, :alice, {:respond, :carol})
    end

    test "choose_and_untap skips untapping permanents of a player who lost mid-prompt" do
      state = base_state([:alice, :bob, :carol])
      {state, a_perm} = put_custom_obj(state, :alice, :alice, "Alice Perm", tapped?: true)
      {state, b_perm} = put_custom_obj(state, :bob, :bob, "Bob Perm", tapped?: true)
      {state, c_perm} = put_custom_obj(state, :carol, :carol, "Carol Perm", tapped?: true)

      op =
        {:choose_and_untap, :each_player, {:and, [:permanent, {:controller, :you}]}, {:up_to, 1}}

      ctx = %{controller_id: :alice, source_object_id: nil}

      {:awaiting_input, :alice, _, st1, _} =
        VM.run(state, op, ctx, {__MODULE__, :on_vm_done, %{}})

      {:awaiting_input, :bob, _, st2, _} = Engine.handle_action(st1, :alice, {:respond, [a_perm]})
      {:awaiting_input, :carol, _, st3, _} = Engine.handle_action(st2, :bob, {:respond, [b_perm]})

      # Bob concedes after choosing but before Carol finishes choosing.
      {:awaiting_input, :carol, %Prompt{}, st3_after_concede, _} =
        Engine.handle_action(st3, :bob, :concede)

      {:ok, _final, evs} = Engine.handle_action(st3_after_concede, :carol, {:respond, [c_perm]})

      untapped_pids = for %Events.UntapPermanent{player_id: pid} <- evs, do: pid
      assert untapped_pids == [:alice, :carol]
    end
  end
end
