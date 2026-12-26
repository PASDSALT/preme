defmodule Preme.FactSupplyBaselineTest do
  @moduledoc """
  Independent P18 characterization suite committed on untouched 734977c before
  production edits.

  Exercises the attacking-creature comparison across the original eight entry
  points (plus counted collections), traces the same subject through targeting,
  counted collections, computed comparisons, effects, triggers, and layers, and
  pins control-change, source/subject distinction, zero-vs-unavailable X, LKI,
  and partial-layer behavior using independent expected values.
  """
  use ExUnit.Case, async: true

  alias Preme.{
    CardDefinition,
    Characteristics,
    CombatState,
    ContinuousEffect,
    Engine,
    EventPipeline,
    Events,
    IR.Eval,
    Layers,
    LKI,
    Predicate,
    RuleEffects,
    TargetSpec,
    Targeting
  }

  alias Preme.Effects.ObjectChoices
  alias Preme.Stack.CostCandidates
  alias Preme.Triggers.Subjects

  defp creature_def(name, opts) do
    %CardDefinition{
      name: name,
      oracle_id: "p18-baseline-" <> String.downcase(String.replace(name, " ", "-")),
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
              %{card_def: zero_def}
            ]
          },
          bob: %{}
        }
      })

    [src_id, subj_id, zero_id] = state.zones.battlefield

    state =
      state
      |> put_in([Access.key(:objects), src_id, Access.key(:choices)], %{color: :red})
      |> put_in([Access.key(:objects), src_id, Access.key(:attached_to)], subj_id)
      |> Map.put(:combat, %CombatState{attackers: %{subj_id => {:player, :bob}}})

    ctx = %{
      controller_id: :alice,
      source_object_id: src_id,
      source_entity_id: state.objects[src_id].entity_id,
      x_value: 2,
      targets: %{t1: [{:object, subj_id}]}
    }

    cast_ctx = %{
      spell_id: src_id,
      object_id: src_id,
      selected_cost_events: [],
      selected_cost_oids: MapSet.new(),
      selected_tap_oids: MapSet.new()
    }

    %{
      state: state,
      src_def: src_def,
      src_id: src_id,
      subj_id: subj_id,
      zero_id: zero_id,
      ctx: ctx,
      cast_ctx: cast_ctx
    }
  end

  defp eval_static_grant?(state, src_id, src_def, subj_id, filter) do
    static_ab = %{
      kind: :static,
      filter: filter,
      modifications: [{:layer6, {:grant_keyword, :flying}}]
    }

    s2 = put_in(state.objects[src_id].base, %{src_def | abilities: [static_ab]})
    snap = Layers.evaluate_snapshot(s2)
    MapSet.member?(snap.chars[subj_id].keywords, :flying)
  end

  describe "attacking-creature comparison across the original eight entry points plus counts" do
    test "combat, attachment, identity, and controller filters agree across all entry points" do
      %{
        state: state,
        src_def: src_def,
        src_id: src_id,
        subj_id: subj_id,
        ctx: ctx,
        cast_ctx: cast_ctx
      } = build_board()

      chars_map = Characteristics.all(state)

      cases = [
        {:attacking, true},
        {{:not, :attacking}, false},
        {:attached, true},
        {{:not, :attached}, false},
        {:other, true},
        {{:not, :other}, false},
        {:self, false},
        {{:controller, :you}, true},
        {{:controller, :opponent}, false}
      ]

      for {filter, expected} <- cases do
        spec = %TargetSpec{id: :t1, filter: filter}

        assert {:object, subj_id} in Targeting.legal_targets(state, spec, ctx, chars_map) ==
                 expected,
               "target mismatch for #{inspect(filter)}"

        assert {:object, subj_id} in Eval.resolve_refs(
                 state,
                 {:objects_in, :battlefield, filter},
                 ctx,
                 %{}
               ) == expected,
               "objects_in mismatch for #{inspect(filter)}"

        assert Eval.eval_int(
                 state,
                 {:count, {:objects_in, :battlefield, {:and, [{:same_object, subj_id}, filter]}}},
                 ctx,
                 %{}
               ) == 1 == expected,
               "count mismatch for #{inspect(filter)}"

        assert Eval.eval_bool(state, {:matches, {:slot, :t1}, filter}, ctx, %{}) == expected,
               "condition mismatch for #{inspect(filter)}"

        assert Eval.eval_bool(
                 state,
                 {:any_player_satisfies, :any_player,
                  {:controls_count_cmp, {:and, [{:same_object, subj_id}, filter]}, :gte, 1}},
                 ctx,
                 %{}
               ) == expected,
               "player_cond mismatch for #{inspect(filter)}"

        assert eval_static_grant?(state, src_id, src_def, subj_id, filter) == expected,
               "static mismatch for #{inspect(filter)}"

        assert subj_id in ObjectChoices.controlled_battlefield_candidates(
                 state,
                 :alice,
                 filter,
                 ctx
               ) == expected,
               "choice mismatch for #{inspect(filter)}"

        assert subj_id in CostCandidates.activation(
                 state,
                 :alice,
                 state.objects[src_id],
                 :sacrifice,
                 filter,
                 MapSet.new(),
                 chars_map
               ) == expected,
               "act_cost mismatch for #{inspect(filter)}"

        assert subj_id in CostCandidates.spell(
                 state,
                 :alice,
                 :sacrifice,
                 filter,
                 cast_ctx,
                 chars_map
               ) == expected,
               "spell_cost mismatch for #{inspect(filter)}"
      end
    end

    test "X and chosen-color filters match where available and reject unavailable static/payment contexts" do
      %{
        state: state,
        src_def: src_def,
        src_id: src_id,
        subj_id: subj_id,
        zero_id: zero_id,
        ctx: ctx,
        cast_ctx: cast_ctx
      } = build_board()

      chars_map = Characteristics.all(state)

      # With X = 2, subj (MV 2) matches {:mana_value_eq, :x} and zero (MV 0) does not.
      spec_x = %TargetSpec{id: :t1, filter: {:mana_value_eq, :x}}
      assert Targeting.legal_targets(state, spec_x, ctx, chars_map) == [{:object, subj_id}]

      assert Eval.resolve_refs(state, {:objects_in, :battlefield, {:mana_value_eq, :x}}, ctx, %{}) ==
               [{:object, subj_id}]

      assert Eval.eval_int(
               state,
               {:count, {:objects_in, :battlefield, {:mana_value_eq, :x}}},
               ctx,
               %{}
             ) == 1

      assert Eval.eval_bool(state, {:matches, {:slot, :t1}, {:mana_value_eq, :x}}, ctx, %{})

      refute Eval.eval_bool(
               state,
               {:matches, {:slot, :t1}, {:not, {:mana_value_eq, :x}}},
               ctx,
               %{}
             )

      assert ObjectChoices.controlled_battlefield_candidates(
               state,
               :alice,
               {:mana_value_eq, :x},
               ctx
             ) == [subj_id]

      # Explicit X = 0 matches zero (MV 0) and rejects subj (MV 2).
      ctx_x0 = %{ctx | x_value: 0}
      assert Targeting.legal_targets(state, spec_x, ctx_x0, chars_map) == [{:object, zero_id}]

      assert Eval.resolve_refs(
               state,
               {:objects_in, :battlefield, {:mana_value_eq, :x}},
               ctx_x0,
               %{}
             ) == [{:object, zero_id}]

      assert Eval.eval_int_checked(state, :x, ctx_x0, %{}) == {:ok, 0}
      assert Eval.eval_int_checked(state, :x, Map.delete(ctx, :x_value), %{}) == {:ok, 0}

      # Unavailable X raises KeyError in static and payment contexts (positive and negated).
      for filter <- [{:mana_value_eq, :x}, {:not, {:mana_value_eq, :x}}] do
        assert_raise KeyError, fn ->
          eval_static_grant?(state, src_id, src_def, subj_id, filter)
        end

        assert_raise KeyError, fn ->
          CostCandidates.activation(
            state,
            :alice,
            state.objects[src_id],
            :sacrifice,
            filter,
            MapSet.new(),
            chars_map
          )
        end

        assert_raise KeyError, fn ->
          CostCandidates.spell(state, :alice, :sacrifice, filter, cast_ctx, chars_map)
        end
      end

      # Chosen color matches subj (red) where choices are available, raises in payment contexts.
      color_pred = {:color, {:chosen, :color}}
      spec_c = %TargetSpec{id: :t1, filter: color_pred}
      assert Targeting.legal_targets(state, spec_c, ctx, chars_map) == [{:object, subj_id}]

      assert Eval.resolve_refs(state, {:objects_in, :battlefield, color_pred}, ctx, %{}) == [
               {:object, subj_id}
             ]

      assert Eval.eval_bool(state, {:matches, {:slot, :t1}, color_pred}, ctx, %{})
      assert eval_static_grant?(state, src_id, src_def, subj_id, color_pred)

      assert ObjectChoices.controlled_battlefield_candidates(state, :alice, color_pred, ctx) == [
               subj_id
             ]

      for filter <- [color_pred, {:not, color_pred}] do
        assert_raise KeyError, fn ->
          CostCandidates.activation(
            state,
            :alice,
            state.objects[src_id],
            :sacrifice,
            filter,
            MapSet.new(),
            chars_map
          )
        end

        assert_raise KeyError, fn ->
          CostCandidates.spell(state, :alice, :sacrifice, filter, cast_ctx, chars_map)
        end
      end
    end
  end

  describe "same-subject trace: targeting, computed comparisons, control change, LKI, triggers, and layers" do
    test "targeting and RuleEffects source_power comparisons distinguish live, departed, and missing sources" do
      %{state: state, src_id: src_id, subj_id: subj_id, zero_id: zero_id, ctx: ctx} =
        build_board()

      chars_map = Characteristics.all(state)

      mentor_filter =
        {:and,
         [
           :permanent,
           {:type, :creature},
           :attacking,
           {:stat_cmp, :power, :lt, {:source_stat, :power}}
         ]}

      mv_filter = {:and, [:permanent, {:mana_value_cmp, :lte, {:source_stat, :power}}]}

      # Live source (power 5): subj (2/2 attacking, MV 2) matches both; src (5/5, MV 5) matches mv only; zero (0/2, MV 0) matches mv only.
      assert Targeting.legal_targets(
               state,
               %TargetSpec{id: :t1, filter: mentor_filter},
               ctx,
               chars_map
             ) ==
               [{:object, subj_id}]

      assert Targeting.legal_targets(
               state,
               %TargetSpec{id: :t1, filter: mv_filter},
               ctx,
               chars_map
             ) ==
               [{:object, src_id}, {:object, subj_id}, {:object, zero_id}]

      # Departed source: uses LKI power 5.
      {gone_state, _} =
        EventPipeline.apply_all(state, [%Events.DestroyPermanent{object_id: src_id}])

      gone_chars = Characteristics.all(gone_state)

      assert Targeting.legal_targets(
               gone_state,
               %TargetSpec{id: :t1, filter: mentor_filter},
               ctx,
               gone_chars
             ) == [{:object, subj_id}]

      assert Targeting.legal_targets(
               gone_state,
               %TargetSpec{id: :t1, filter: mv_filter},
               ctx,
               gone_chars
             ) == [{:object, subj_id}, {:object, zero_id}]

      # Unknown / missing source: power is nil (not 0), so even zero_id (MV 0) cannot match.
      missing_ctx = %{ctx | source_object_id: state.counters.next_object_id}

      assert Targeting.legal_targets(
               state,
               %TargetSpec{id: :t1, filter: mv_filter},
               missing_ctx,
               chars_map
             ) == []

      # RuleEffects cant_be_blocked_by (Wandering Wolf): src (power 5) cannot be blocked by subj (power 2).
      blocker_ctx = Predicate.context_for_object(state, state.objects[subj_id], %{})

      rules = %RuleEffects{
        cant_be_blocked_by: %{
          src_id => [
            %{
              pred: {:stat_cmp, :power, :lt, {:source_stat, :power}},
              controller_id: :alice,
              source_object_id: src_id
            }
          ]
        }
      }

      refute RuleEffects.can_block_attacker?(
               rules,
               src_id,
               subj_id,
               chars_map[subj_id],
               blocker_ctx,
               chars_map
             )

      # With a creature of equal power (5/5 blocking 5/5), blocking is allowed.
      src_ctx = Predicate.context_for_object(state, state.objects[src_id], %{})

      assert RuleEffects.can_block_attacker?(
               rules,
               src_id,
               src_id,
               chars_map[src_id],
               src_ctx,
               chars_map
             )
    end

    test "Layer 2 control change flips {:controller, :you} across targeting, counts, player_cond, statics, and choices" do
      %{state: state, src_def: src_def, src_id: src_id, subj_id: subj_id, ctx: ctx} =
        build_board()

      steal = %ContinuousEffect{
        id: 99,
        timestamp: 100,
        controller_id: :bob,
        source_object_id: nil,
        affected_object_ids: MapSet.new([subj_id]),
        duration: :indefinite,
        modifications: [{:layer2, {:set_controller, {:player, :bob}}}]
      }

      stolen = %{state | continuous_effects: [steal]}
      chars_map = Characteristics.all(stolen)
      assert chars_map[subj_id].controller_id == :bob

      # Raw GameObject still records original controller_id :alice — facts must read Layer 2 chars!
      assert stolen.objects[subj_id].controller_id == :alice

      pred_you_att = {:and, [:permanent, {:controller, :you}, :attacking]}
      pred_opp_att = {:and, [:permanent, {:controller, :opponent}, :attacking]}

      assert Targeting.legal_targets(
               stolen,
               %TargetSpec{id: :t1, filter: pred_you_att},
               ctx,
               chars_map
             ) == []

      assert Targeting.legal_targets(
               stolen,
               %TargetSpec{id: :t1, filter: pred_opp_att},
               ctx,
               chars_map
             ) == [{:object, subj_id}]

      assert Eval.eval_int(stolen, {:count, {:objects_in, :battlefield, pred_you_att}}, ctx, %{}) ==
               0

      assert Eval.eval_int(stolen, {:count, {:objects_in, :battlefield, pred_opp_att}}, ctx, %{}) ==
               1

      assert Eval.eval_bool(
               stolen,
               {:any_player_satisfies, :opponent, {:controls_count_cmp, :attacking, :gte, 1}},
               ctx,
               %{}
             )

      refute Eval.eval_bool(
               stolen,
               {:any_player_satisfies, :opponent,
                {:controls_more_than_controller, {:type, :creature}}},
               ctx,
               %{}
             )

      refute eval_static_grant?(stolen, src_id, src_def, subj_id, pred_you_att)
      assert eval_static_grant?(stolen, src_id, src_def, subj_id, pred_opp_att)

      assert ObjectChoices.controlled_battlefield_candidates(stolen, :alice, :attacking, ctx) ==
               []

      assert ObjectChoices.controlled_battlefield_candidates(stolen, :bob, :attacking, ctx) == [
               subj_id
             ]
    end

    test "trigger subjects and departed LKI preserve combat and source-relative facts" do
      %{state: state, src_id: src_id, subj_id: subj_id} = build_board()
      chars_map = Characteristics.all(state)

      ev = %Events.DeclareAttackers{
        player_id: :alice,
        attackers: %{subj_id => {:player, :bob}}
      }

      ab = %{
        kind: :triggered,
        event: :attacks,
        filter: {:predicate, {:and, [:other, :attacking, {:color, {:chosen, :color}}]}},
        effect: :noop
      }

      matched = Subjects.matching_subjects(ab, ev, false, src_id, :alice, state, chars_map)

      assert [{^subj_id, ^ev}] = Enum.map(matched, fn {{:object, oid}, e} -> {oid, e} end)

      # Destroy subj while attacking, then clear live combat: LKI must still report attacking? == true.
      {gone, _} = EventPipeline.apply_all(state, [%Events.DestroyPermanent{object_id: subj_id}])
      cleared = %{gone | combat: nil}
      lki = Preme.ObjectInfo.record(cleared, subj_id)
      assert %LKI{attacking?: true} = lki

      assert Eval.eval_bool(
               cleared,
               {:lki_matches, {:slot, :t1}, {:and, [:attacking, {:type, :creature}]}},
               %{
                 controller_id: :alice,
                 source_object_id: src_id,
                 targets: %{t1: [{:object, subj_id}]}
               },
               %{}
             )
    end

    test "partial layer evaluation uses working characteristics without re-entering Layers" do
      %{state: state, src_def: src_def, src_id: src_id, subj_id: subj_id} = build_board()

      # Layer 4 makes subj an Artifact; a Layer 6 static conditioned on controlling >= 2 artifacts
      # grants flying to creatures you control. Zero Thopter is already an artifact, so the condition
      # becomes true only when Eval reads the partial Layer 4 working map.
      make_artifact = %ContinuousEffect{
        id: 101,
        timestamp: 10,
        controller_id: :alice,
        source_object_id: src_id,
        affected_object_ids: MapSet.new([subj_id]),
        duration: :indefinite,
        modifications: [{:layer4, {:type_change, %{card_types: {:add, [:artifact]}}}}]
      }

      cond_static = %{
        kind: :static,
        condition:
          {:cmp, :gte,
           {:count,
            {:objects_in, :battlefield,
             {:and, [:permanent, {:type, :artifact}, {:controller, :you}]}}}, 2},
        filter: {:and, [:permanent, {:type, :creature}, {:controller, :you}]},
        modifications: [{:layer6, {:grant_keyword, :flying}}]
      }

      s2 =
        state
        |> put_in([Access.key(:objects), src_id, Access.key(:base)], %{
          src_def
          | abilities: [cond_static]
        })
        |> Map.put(:continuous_effects, [make_artifact])

      snap = Layers.evaluate_snapshot(s2)
      assert :artifact in snap.chars[subj_id].types
      assert MapSet.member?(snap.chars[subj_id].keywords, :flying)
    end
  end
end
