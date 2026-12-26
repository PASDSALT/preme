defmodule Preme.PredicateFactsTest do
  @moduledoc """
  Ownership and contract tests for `Preme.Predicate.Facts` (P18).

  Verifies positive, negative, and unavailable facts across all observation
  modes (`:live`, `:partial_layer`, `:last_known`, `:stack_preview`, payment),
  zero vs absent X, Layer 2 control changes, distinct source and subject,
  stale/departed LKI protection, partial-layer recursion guards, RuleEffects
  block-restriction symmetry, and single-snapshot reuse on hot counts.
  """
  use ExUnit.Case, async: false

  alias Preme.{
    CardDefinition,
    Characteristics,
    CombatState,
    Engine,
    EventPipeline,
    Events,
    IR.Eval,
    Layers,
    LKI,
    Predicate,
    Predicate.Facts,
    RuleEffects,
    TargetSpec,
    Targeting
  }

  alias Preme.Effects.ObjectChoices
  alias Preme.Stack.CostCandidates

  defp creature_def(name, opts) do
    %CardDefinition{
      name: name,
      oracle_id: "p18-facts-" <> String.downcase(String.replace(name, " ", "-")),
      layout: "normal",
      types: Keyword.get(opts, :types, [:creature]),
      subtypes: Keyword.get(opts, :subtypes, []),
      colors: Keyword.get(opts, :colors, []),
      mana_cost: Keyword.get(opts, :mana_cost, %{}),
      mana_value: Keyword.get(opts, :mana_value, 0),
      power: Keyword.get(opts, :power, 2),
      toughness: Keyword.get(opts, :toughness, 2),
      abilities: Keyword.get(opts, :abilities, []),
      supported?: true
    }
  end

  defp build_board do
    src_def =
      creature_def("Big Source",
        colors: [:green],
        mana_cost: %{G: 1, generic: 4},
        mana_value: 5,
        power: 5,
        toughness: 5
      )

    subj_def =
      creature_def("Attacking Bear",
        colors: [:red],
        mana_cost: %{R: 1, generic: 1},
        mana_value: 2,
        power: 2,
        toughness: 2
      )

    zero_def =
      creature_def("Zero Thopter",
        types: [:artifact, :creature],
        colors: [],
        mana_cost: %{},
        mana_value: 0,
        power: 0,
        toughness: 2
      )

    artifact_def =
      creature_def("Relic",
        types: [:artifact],
        colors: [],
        mana_cost: %{generic: 1},
        mana_value: 1,
        power: nil,
        toughness: nil
      )

    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: :alice,
        step: :declare_attackers,
        seed: 1,
        players: %{
          alice: %{
            battlefield: [
              %{card_def: src_def},
              %{card_def: subj_def},
              %{card_def: zero_def},
              %{card_def: artifact_def}
            ]
          },
          bob: %{}
        }
      })

    [src_id, subj_id, zero_id, relic_id] = state.zones.battlefield

    state =
      state
      |> put_in([Access.key(:objects), src_id, Access.key(:choices)], %{color: :red})
      |> put_in([Access.key(:objects), src_id, Access.key(:attached_to)], subj_id)
      |> put_in(
        [Access.key(:turn_history), Access.key(:damage_dealt_this_turn)],
        MapSet.new([{src_id, subj_id}])
      )
      |> Map.put(:combat, %CombatState{attackers: %{subj_id => {:player, :bob}}})

    ctx = %{
      controller_id: :alice,
      source_object_id: src_id,
      x_value: 2,
      targets: %{t1: [{:object, subj_id}]}
    }

    %{
      state: state,
      src_def: src_def,
      src_id: src_id,
      subj_id: subj_id,
      zero_id: zero_id,
      relic_id: relic_id,
      ctx: ctx
    }
  end

  defp trace_calls(mfas, fun) do
    parent = self()
    tracer = spawn_link(fn -> trace_loop(parent, %{}) end)

    for {m, f, a} <- mfas do
      :erlang.trace_pattern({m, f, a}, true, [:local])
    end

    :erlang.trace(self(), true, [:call, {:tracer, tracer}])

    try do
      result = fun.()
      :erlang.trace(self(), false, [:call])
      send(tracer, {:stop, self()})

      counts =
        receive do
          {:trace_counts, c} -> c
        end

      {result, counts}
    after
      :erlang.trace(self(), false, [:call])

      for {m, f, a} <- mfas do
        :erlang.trace_pattern({m, f, a}, false, [:local])
      end
    end
  end

  defp trace_loop(parent, counts) do
    receive do
      {:trace, _pid, :call, {m, f, args}} ->
        key = {m, f, length(args)}
        trace_loop(parent, Map.update(counts, key, 1, &(&1 + 1)))

      {:stop, ^parent} ->
        send(parent, {:trace_counts, counts})
    end
  end

  describe "unified live fact supply across entry points" do
    test "X, source_power, chosen color, combat, and attachment agree across targeting, Eval counts/conditions/player_cond, and ObjectChoices" do
      %{state: state, src_id: src_id, subj_id: subj_id, ctx: ctx} = build_board()
      chars_map = Characteristics.all(state)

      for {filter, expected} <- [
            {:attacking, true},
            {{:not, :attacking}, false},
            {:attached, true},
            {{:not, :attached}, false},
            {:dealt_damage_by_self_this_turn, true},
            {{:not, :dealt_damage_by_self_this_turn}, false},
            {{:mana_value_eq, :x}, true},
            {{:not, {:mana_value_eq, :x}}, false},
            {{:mana_value_cmp, :lte, {:source_stat, :power}}, true},
            {{:not, {:mana_value_cmp, :lte, {:source_stat, :power}}}, false},
            {{:stat_cmp, :power, :lt, {:source_stat, :power}}, true},
            {{:not, {:stat_cmp, :power, :lt, {:source_stat, :power}}}, false},
            {{:color, {:chosen, :color}}, true},
            {{:not, {:color, {:chosen, :color}}}, false}
          ] do
        spec = %TargetSpec{id: :t1, filter: filter}

        assert {:object, subj_id} in Targeting.legal_targets(state, spec, ctx, chars_map) ==
                 expected,
               "target failed for #{inspect(filter)}"

        assert {:object, subj_id} in Eval.resolve_refs(
                 state,
                 {:objects_in, :battlefield, filter},
                 ctx,
                 %{}
               ) == expected,
               "objects_in failed for #{inspect(filter)}"

        assert Eval.eval_int(
                 state,
                 {:count, {:objects_in, :battlefield, {:and, [{:same_object, subj_id}, filter]}}},
                 ctx,
                 %{}
               ) == 1 == expected,
               "count failed for #{inspect(filter)}"

        assert Eval.eval_bool(state, {:matches, {:slot, :t1}, filter}, ctx, %{}) == expected,
               "condition failed for #{inspect(filter)}"

        assert Eval.eval_bool(
                 state,
                 {:any_player_satisfies, :any_player,
                  {:controls_count_cmp, {:and, [{:same_object, subj_id}, filter]}, :gte, 1}},
                 ctx,
                 %{}
               ) == expected,
               "player_cond failed for #{inspect(filter)}"

        assert subj_id in ObjectChoices.controlled_battlefield_candidates(
                 state,
                 :alice,
                 filter,
                 ctx
               ) == expected,
               "ObjectChoices failed for #{inspect(filter)}"
      end

      # Distinct source vs subject: src_id is 5/5 (not < own power 5, not attacking, not attached to itself).
      refute Eval.eval_bool(
               state,
               {:matches, :self, {:stat_cmp, :power, :lt, {:source_stat, :power}}},
               ctx,
               %{}
             )

      assert Eval.eval_int(
               state,
               {:count,
                {:objects_in, :battlefield,
                 {:and, [:other, {:stat_cmp, :power, :lt, {:source_stat, :power}}]}}},
               ctx,
               %{}
             ) == 2

      # Live noncreature source (Relic, power: nil) normalizes source_power to 0 (CR 208.3 / 107.2).
      relic_facts =
        Facts.live(state,
          chars_map: chars_map,
          controller_id: :alice,
          source_object_id: state.zones.battlefield |> List.last()
        )

      assert Facts.source_power(relic_facts) == {:ok, 0}

      # Unknown source yields source_power {:ok, nil}, failing even MV 0.
      missing_facts =
        Facts.live(state,
          chars_map: chars_map,
          controller_id: :alice,
          source_object_id: state.counters.next_object_id
        )

      assert Facts.source_power(missing_facts) == {:ok, nil}

      assert Eval.eval_int(
               state,
               {:count,
                {:objects_in, :battlefield, {:mana_value_cmp, :lte, {:source_stat, :power}}}},
               %{ctx | source_object_id: state.counters.next_object_id},
               %{}
             ) == 0

      # Departed source preserves LKI power 5 in counts and targeting alike.
      {gone, _} = EventPipeline.apply_all(state, [%Events.DestroyPermanent{object_id: src_id}])

      assert Eval.eval_int(
               gone,
               {:count,
                {:objects_in, :battlefield, {:mana_value_cmp, :lte, {:source_stat, :power}}}},
               ctx,
               %{}
             ) == 3
    end

    test "RuleEffects can_block_attacker? and blocker_can_block_attacker? both receive canonical source_power and source-relative facts" do
      %{state: state, src_id: src_id, subj_id: subj_id} = build_board()
      chars_map = Characteristics.all(state)
      fallback_ctx = Predicate.context_for_object(state, state.objects[subj_id], %{})

      for pred <- [
            {:stat_cmp, :power, :lt, {:source_stat, :power}},
            :attached,
            :dealt_damage_by_self_this_turn
          ] do
        entry = %{pred: pred, controller_id: :alice, source_object_id: src_id}
        rules_att = %RuleEffects{cant_be_blocked_by: %{src_id => [entry]}}
        rules_blk = %RuleEffects{cant_block_attackers: %{src_id => [entry]}}

        refute RuleEffects.can_block_attacker?(
                 rules_att,
                 src_id,
                 subj_id,
                 chars_map[subj_id],
                 fallback_ctx,
                 chars_map,
                 state
               ),
               "can_block_attacker? should block for #{inspect(pred)}"

        refute RuleEffects.blocker_can_block_attacker?(
                 rules_blk,
                 src_id,
                 subj_id,
                 chars_map[subj_id],
                 fallback_ctx,
                 chars_map,
                 state
               ),
               "blocker_can_block_attacker? should block for #{inspect(pred)}"
      end
    end
  end

  describe "zero vs absent X" do
    test "explicit X=0 matches MV 0 while absent or nil X is unavailable and raises KeyError on positive and negated filters" do
      %{state: state, zero_id: zero_id, subj_id: subj_id, ctx: ctx} = build_board()
      chars_map = Characteristics.all(state)
      spec_x = %TargetSpec{id: :t1, filter: {:mana_value_eq, :x}}
      spec_not_x = %TargetSpec{id: :t1, filter: {:not, {:mana_value_eq, :x}}}

      ctx_x0 = %{ctx | x_value: 0}
      assert Facts.x_value(Facts.from_eval_ctx(state, ctx_x0)) == {:ok, 0}
      assert Targeting.legal_targets(state, spec_x, ctx_x0, chars_map) == [{:object, zero_id}]

      assert Eval.eval_int(
               state,
               {:count, {:objects_in, :battlefield, {:mana_value_eq, :x}}},
               ctx_x0,
               %{}
             ) == 1

      assert Eval.eval_bool(
               state,
               {:any_player_satisfies, :any_player,
                {:controls_count_cmp, {:mana_value_eq, :x}, :eq, 1}},
               ctx_x0,
               %{}
             )

      assert ObjectChoices.controlled_battlefield_candidates(
               state,
               :alice,
               {:mana_value_eq, :x},
               ctx_x0
             ) == [zero_id]

      refute {:object, subj_id} in Targeting.legal_targets(state, spec_x, ctx_x0, chars_map)
      assert {:object, subj_id} in Targeting.legal_targets(state, spec_not_x, ctx_x0, chars_map)
      assert Eval.eval_int_checked(state, :x, ctx_x0, %{}) == {:ok, 0}

      # Absent X (omitted key or explicit nil) must never silently become 0 in Predicate.Match.
      for absent_ctx <- [Map.delete(ctx, :x_value), %{ctx | x_value: nil}] do
        assert Facts.x_value(Facts.from_eval_ctx(state, absent_ctx)) == :unavailable
        # Numeric Eval(:x) preserves CR 107.3g/h fallback to 0.
        assert Eval.eval_int_checked(state, :x, absent_ctx, %{}) == {:ok, 0}

        for filter <- [
              {:mana_value_eq, :x},
              {:not, {:mana_value_eq, :x}},
              {:mana_value_cmp, :lte, :x}
            ] do
          assert_raise KeyError, fn ->
            Targeting.legal_targets(
              state,
              %TargetSpec{id: :t1, filter: filter},
              absent_ctx,
              chars_map
            )
          end

          assert_raise KeyError, fn ->
            Eval.eval_int(state, {:count, {:objects_in, :battlefield, filter}}, absent_ctx, %{})
          end

          assert_raise KeyError, fn ->
            ObjectChoices.controlled_battlefield_candidates(state, :alice, filter, absent_ctx)
          end
        end
      end

      # Direct Predicate.Match call with explicit x_value: nil also raises KeyError.
      assert_raise KeyError, fn ->
        Predicate.matches_object?(%{mana_value: 0}, {:mana_value_eq, :x}, %{x_value: nil})
      end

      assert_raise KeyError, fn ->
        Predicate.matches_object?(%{mana_value: 2}, {:not, {:mana_value_eq, :x}}, %{x_value: nil})
      end
    end
  end

  describe "observation-mode isolation (last_known, stack_preview, partial_layer, payment)" do
    test "last_known rejects live GameObjects and reads strictly from LKI records" do
      %{state: state, src_id: src_id, subj_id: subj_id} = build_board()

      {gone, _} =
        EventPipeline.apply_all(state, [
          %Events.DestroyPermanent{object_id: src_id},
          %Events.DestroyPermanent{object_id: subj_id}
        ])

      cleared = %{gone | combat: nil}
      subj_lki = Preme.ObjectInfo.record(cleared, subj_id)
      assert %LKI{attacking?: true} = subj_lki

      lk_facts = Facts.last_known(cleared, controller_id: :alice, source_object_id: src_id)
      assert Facts.source_power(lk_facts) == {:ok, 5}
      assert Facts.matches_object?(lk_facts, subj_lki, subj_lki.characteristics, :attacking)
      assert Facts.matches_object?(lk_facts, subj_lki, subj_lki.characteristics, :attached)

      assert Facts.matches_object?(
               lk_facts,
               subj_lki,
               subj_lki.characteristics,
               {:stat_cmp, :power, :lt, {:source_stat, :power}}
             )

      # Passing a live GameObject into a :last_known context raises ArgumentError.
      live_obj = Map.fetch!(state.objects, subj_id)

      assert_raise ArgumentError, ~r/cannot read live GameObject/, fn ->
        Facts.object_context(lk_facts, live_obj)
      end

      # Even when src_id is still live in `state`, Facts.last_known(state, source_object_id: src_id)
      # must not read live state.objects for source_power (no LKI record exists yet -> nil).
      live_lk = Facts.last_known(state, controller_id: :alice, source_object_id: src_id)
      assert Facts.source_power(live_lk) == {:ok, nil}
    end

    test "stack_preview forces zone :stack and combat flags false even if object is in combat" do
      %{state: state, subj_id: subj_id} = build_board()
      subj_obj = Map.fetch!(state.objects, subj_id)
      chars = Characteristics.get!(state, subj_id)

      preview = Facts.stack_preview(state, controller_id: :alice)
      ctx = Facts.object_context(preview, subj_obj)
      assert ctx.zone == :stack
      assert ctx.kind == :card
      refute ctx.attacking?
      refute ctx.blocking?
      refute ctx.in_combat?
      assert Predicate.matches_object?(chars, :spell, ctx)
      refute Predicate.matches_object?(chars, :attacking, ctx)
      refute Predicate.matches_object?(chars, :permanent, ctx)
    end

    test "partial_layer never calls Characteristics.all or Characteristics.get and marks source_power and x_value unavailable" do
      %{state: state, src_def: src_def, src_id: src_id, subj_id: subj_id} = build_board()
      Layers.clear_process_caches()
      working = Characteristics.all(state)

      pl_facts =
        Facts.partial_layer(state, working, controller_id: :alice, source_object_id: src_id)

      assert Facts.source_power(pl_facts) == :unavailable
      assert Facts.x_value(pl_facts) == :unavailable

      # Evaluating a conditional static ability inside Layers must not re-enter Characteristics.all/1 or get/2.
      cond_static = %{
        kind: :static,
        condition:
          {:and,
           [
             {:cmp, :gte,
              {:count,
               {:objects_in, :battlefield,
                {:and, [:permanent, {:type, :creature}, {:controller, :you}]}}}, 3},
             {:any_player_satisfies, :any_player,
              {:controls_more_than_controller, {:and, [:permanent, {:type, :land}]}}}
           ]},
        filter: {:and, [:permanent, {:type, :creature}, {:controller, :you}]},
        modifications: [{:layer6, {:grant_keyword, :flying}}]
      }

      s2 = put_in(state.objects[src_id].base, %{src_def | abilities: [cond_static]})
      Layers.clear_process_caches()

      {snap, calls} =
        trace_calls(
          [
            {Characteristics, :all, 1},
            {Characteristics, :get, 2},
            {Characteristics, :get!, 2}
          ],
          fn -> Layers.evaluate_snapshot(s2) end
        )

      assert %{} = snap.chars
      assert Map.get(calls, {Characteristics, :all, 1}, 0) == 0
      assert Map.get(calls, {Characteristics, :get, 2}, 0) == 0
      assert Map.get(calls, {Characteristics, :get!, 2}, 0) == 0

      # Partial-layer static filter rejects unavailable source_power and x_value loudly.
      for pred <- [{:mana_value_eq, :x}, {:stat_cmp, :power, :lt, {:source_stat, :power}}] do
        assert_raise KeyError, fn ->
          Facts.matches_object?(pl_facts, state.objects[subj_id], working[subj_id], pred)
        end
      end
    end

    test "payment facts mark x_value, choices, source_power, and target slots unavailable" do
      %{state: state, src_id: src_id, subj_id: subj_id} = build_board()
      chars_map = Characteristics.all(state)

      pay_facts =
        Facts.payment(state,
          chars_map: chars_map,
          controller_id: :alice,
          source_object_id: src_id
        )

      assert Facts.x_value(pay_facts) == :unavailable
      assert Facts.source_power(pay_facts) == :unavailable
      assert pay_facts.choices == :unavailable
      assert pay_facts.source_entity_id == state.objects[src_id].entity_id

      for pred <- [
            {:mana_value_eq, :x},
            {:color, {:chosen, :color}},
            {:stat_cmp, :power, :lt, {:source_stat, :power}},
            {:not_in_slot, :t1}
          ] do
        assert_raise KeyError, fn ->
          CostCandidates.activation(
            state,
            :alice,
            state.objects[src_id],
            :sacrifice,
            pred,
            MapSet.new(),
            chars_map
          )
        end
      end

      assert subj_id in CostCandidates.activation(
               state,
               :alice,
               state.objects[src_id],
               :sacrifice,
               :attacking,
               MapSet.new(),
               chars_map
             )
    end
  end

  describe "hot count snapshot reuse" do
    test "hot battlefield counts, stat sums, distinct counts, and 4-player control comparisons construct one snapshot" do
      bear = creature_def("Bear", colors: [:green], mana_value: 2, power: 2, toughness: 2)
      elf = creature_def("Elf", colors: [:green], mana_value: 1, power: 1, toughness: 1)

      {:ok, state, _} =
        Engine.from_setup(%{
          turn_order: [:p1, :p2, :p3, :p4],
          active_player_id: :p1,
          step: :precombat_main,
          seed: 7,
          players: %{
            p1: %{battlefield: [%{card_def: bear}, %{card_def: elf}]},
            p2: %{battlefield: [%{card_def: bear}, %{card_def: bear}, %{card_def: elf}]},
            p3: %{battlefield: [%{card_def: bear}, %{card_def: elf}]},
            p4: %{
              battlefield: [
                %{card_def: bear},
                %{card_def: bear},
                %{card_def: bear},
                %{card_def: elf}
              ]
            }
          }
        })

      [src_id | _] = state.zones.battlefield
      ctx = %{controller_id: :p1, source_object_id: src_id}
      creature_pred = {:and, [:permanent, {:type, :creature}]}

      # 1. Direct {:count, {:objects_in, :battlefield, pred}}
      Layers.clear_process_caches()

      {count_res, count_calls} =
        trace_calls(
          [
            {Layers, :evaluate_snapshot, 1},
            {Characteristics, :all, 1},
            {Characteristics, :get, 2}
          ],
          fn ->
            Eval.eval_int(state, {:count, {:objects_in, :battlefield, creature_pred}}, ctx, %{})
          end
        )

      assert count_res == 11
      assert Map.get(count_calls, {Layers, :evaluate_snapshot, 1}, 0) == 1
      assert Map.get(count_calls, {Characteristics, :get, 2}, 0) == 0

      # 2. {:sum_stat, :power, {:objects_in, :battlefield, pred}}
      Layers.clear_process_caches()

      {sum_res, sum_calls} =
        trace_calls(
          [
            {Layers, :evaluate_snapshot, 1},
            {Characteristics, :all, 1},
            {Characteristics, :get, 2}
          ],
          fn ->
            Eval.eval_int(
              state,
              {:sum_stat, :power, {:objects_in, :battlefield, creature_pred}},
              ctx,
              %{}
            )
          end
        )

      assert sum_res == 18
      assert Map.get(sum_calls, {Layers, :evaluate_snapshot, 1}, 0) == 1
      assert Map.get(sum_calls, {Characteristics, :get, 2}, 0) == 0

      # 3. {:count_distinct, :mana_value, {:objects_in, :battlefield, pred}}
      Layers.clear_process_caches()

      {distinct_res, distinct_calls} =
        trace_calls(
          [
            {Layers, :evaluate_snapshot, 1},
            {Characteristics, :all, 1},
            {Characteristics, :get, 2}
          ],
          fn ->
            Eval.eval_int(
              state,
              {:count_distinct, :mana_value, {:objects_in, :battlefield, creature_pred}},
              ctx,
              %{}
            )
          end
        )

      assert distinct_res == 2
      assert Map.get(distinct_calls, {Layers, :evaluate_snapshot, 1}, 0) == 1
      assert Map.get(distinct_calls, {Characteristics, :get, 2}, 0) == 0

      # 4. 4-player {:any_player_satisfies, :opponent, {:controls_more_than_controller, pred}}
      Layers.clear_process_caches()

      {more_res, more_calls} =
        trace_calls(
          [
            {Layers, :evaluate_snapshot, 1},
            {Characteristics, :all, 1},
            {Characteristics, :get, 2}
          ],
          fn ->
            Eval.eval_bool(
              state,
              {:any_player_satisfies, :opponent, {:controls_more_than_controller, creature_pred}},
              ctx,
              %{}
            )
          end
        )

      assert more_res == true
      assert Map.get(more_calls, {Layers, :evaluate_snapshot, 1}, 0) == 1
      assert Map.get(more_calls, {Characteristics, :get, 2}, 0) == 0
    end
  end
end
