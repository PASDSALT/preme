defmodule Preme.EffectScopeIntegrationTest do
  use ExUnit.Case, async: true

  alias Preme.IR.TriggerReferences
  alias Preme.ModeSpec
  alias Preme.TargetSpec
  alias Preme.Triggers.EventObject

  test "validation and event-object tracking agree across outer, isolated and nested-ability scopes" do
    allowed = TriggerReferences.trigger_event_refs(:dies)
    disallowed = TriggerReferences.none()

    # Outer scope: valid only when triggering_object is allowed, and tracked by EventObject.
    outer_ops = [
      {:destroy, :triggering_object},
      {:create_delayed_trigger,
       %{
         event: {:step_begins, :end_step},
         tracked_subject: :triggering_object,
         body: %{effect: :noop}
       }},
      {:copy_of, :triggering_object, %{}},
      {:create_emblem, :triggering_object, %{effect: :noop}},
      {:may_pay_cost, :controller, [{:sacrifice, :triggering_object}],
       {:reflexive_trigger, %{effect: :noop}}}
    ]

    for op <- outer_ops do
      assert :ok == TriggerReferences.validate_trigger_referents(op, allowed, op)

      assert {:error, {:invalid_triggering_object_context, ^op}} =
               TriggerReferences.validate_trigger_referents(op, disallowed, op)

      assert EventObject.refers_to_event_object?(%{effect: op})
    end

    # Isolated scope: rejected even when outer allows triggering_object, and NOT tracked as outer event object.
    isolated_ops = [
      {:move_zone, :self, :battlefield, %{effects: [{:destroy, :triggering_object}]}},
      {:register_effect, :continuous,
       %{filter: {:same_name_as, :triggering_object}, modifications: []}},
      {:register_effect, :replacement,
       %{affected: :self, pattern: {:same_name_as, :triggering_object}, modification: :exile}},
      {:rule, {:cant_be_blocked_by, {:same_name_as, :triggering_object}}},
      {:hexproof_from, {:same_name_as, :triggering_object}},
      {:layer7c, {:modify_pt_scaled, {1, 1}, {:object_stat, :power, :triggering_object}}}
    ]

    for op <- isolated_ops do
      assert {:error, {:invalid_triggering_object_context, ^op}} =
               TriggerReferences.validate_trigger_referents(op, allowed, op)

      refute EventObject.refers_to_event_object?(%{effect: op})
    end

    # Nested-ability scope: outer validator ignores inner body (validated in its own scope),
    # and outer EventObject does not attribute inner :triggering_object to the outer trigger.
    nested_ops = [
      {:create_delayed_trigger, %{event: :dies, body: %{effect: {:destroy, :triggering_object}}}},
      {:layer6, {:grant_ability, %{kind: :triggered, effect: {:destroy, :triggering_object}}}},
      {:create_emblem, :controller, %{kind: :triggered, effect: {:destroy, :triggering_object}}},
      {:may_pay_cost, :controller, [],
       {:reflexive_trigger, %{effect: {:destroy, :triggering_object}}}},
      {:queue_reflexive_trigger, %{effect: {:destroy, :triggering_object}}}
    ]

    for op <- nested_ops do
      assert :ok == TriggerReferences.validate_trigger_referents(op, disallowed, op)
      refute EventObject.refers_to_event_object?(%{effect: op})
    end
  end

  test "modal target remapping rewrites delayed trigger tracked_subject without altering its nested body" do
    spec = %TargetSpec{id: :t1, filter: :creature, count: 1}

    mode1 = %ModeSpec{
      id: 1,
      label: "First",
      targets: [spec],
      effect: {:destroy, {:slot, :t1}}
    }

    mode2 = %ModeSpec{
      id: 2,
      label: "Second",
      targets: [spec],
      effect:
        {:create_delayed_trigger,
         %{
           event: {:step_begins, :end_step},
           tracked_subject: {:slot, :t1},
           body: %{targets: [spec], effect: {:destroy, {:slot, :t1}}}
         }}
    }

    %{targets: combined_targets, effect: {:seq, [eff1, eff2]}} =
      ModeSpec.compile_chosen([mode1, mode2], [1, 2])

    assert Enum.map(combined_targets, & &1.id) == [:t1, :t2]
    assert eff1 == {:destroy, {:slot, :t1}}

    assert {:create_delayed_trigger,
            %{
              tracked_subject: {:slot, :t2},
              body: %{targets: [%TargetSpec{id: :t1}], effect: {:destroy, {:slot, :t1}}}
            }} = eff2
  end

  test "isolated protection, unclaimed_next_spell_filter, and cant_block_object follow scope boundaries across consumers" do
    allowed = %{
      allow_object?: true,
      allow_player?: true,
      allow_damage_amount?: false,
      allow_life_amount?: false,
      allow_event_amount?: false,
      allow_cast_spell?: false,
      allow_grantor?: false,
      allow_was_cast?: false
    }

    disallowed = %{allowed | allow_object?: false, allow_player?: false}

    # Protection and grant_protection isolate their predicates from outer trigger referents
    prot_op = {:protection, {:controller, :triggering_player}}

    grant_prot_op =
      {:layer6, {:grant_protection, [{:controller, :triggering_player}], :exempt_self}}

    for op <- [prot_op, grant_prot_op] do
      assert {:error, {:invalid_triggering_player_context, _}} =
               TriggerReferences.validate_trigger_referents(op, allowed, op)
    end

    # unclaimed_next_spell_filter is isolated from outer trigger referents
    next_spell_op =
      {:register_effect, :continuous,
       %{
         duration: :until_end_of_turn,
         unclaimed_next_spell_filter: {:controller, :triggering_player},
         modifications: []
       }}

    assert {:error, {:invalid_triggering_player_context, _}} =
             TriggerReferences.validate_trigger_referents(next_spell_op, allowed, next_spell_op)

    # {:rule, {:cant_block_object, subj}} keeps subj in outer scope across TriggerReferences and EventObject
    cant_block_op = {:rule, {:cant_block_object, :triggering_object}}

    assert :ok ==
             TriggerReferences.validate_trigger_referents(cant_block_op, allowed, cant_block_op)

    assert {:error, {:invalid_triggering_object_context, _}} =
             TriggerReferences.validate_trigger_referents(
               cant_block_op,
               disallowed,
               cant_block_op
             )

    assert EventObject.refers_to_event_object?(%{effect: cant_block_op})

    # Delayed :dies trigger filter cannot reference outer trigger referents
    bad_delayed_dies =
      {:create_delayed_trigger,
       %{
         event: :dies,
         filter: {:controller, :triggering_player},
         body: %{targets: [], effect: {:change_life, :gain, :controller, 1}}
       }}

    assert {:error, {:invalid_triggering_player_context, _}} =
             Preme.IR.Validator.validate_effect(bad_delayed_dies)

    # CR 605.1a mana_ability? treats nested emblem/granted abilities via EffectScope
    emblem_mana = %{
      id: {:line, 1},
      line: 1,
      kind: :activated,
      source_zones: [:battlefield],
      cost: [:tap],
      targets: [],
      effect:
        {:seq,
         [
           {:add_mana, :C, 1},
           {:create_emblem, :controller,
            %{
              id: {:line, 1},
              line: 1,
              kind: :triggered,
              event: {:step_begins, :upkeep},
              filter: :controller,
              targets: [],
              effect: {:mill, :controller, 1}
            }}
         ]}
    }

    assert Preme.Characteristics.mana_ability?(emblem_mana)
  end

  test "adding a structurally valid instruction without a scope still fails validation" do
    # All shipped instructions are classified. Let the fallback accept any
    # future instruction in an isolated copy, leaving the scope gate intact.
    source = File.read!("lib/preme/ir/validator.ex")

    rejection =
      "defp do_validate_effect(other, _slots, _vars), do: {:error, {:unsupported_effect, other}}"

    assert source =~ rejection
    module = Module.concat(__MODULE__, "FutureValidator")

    source
    |> String.replace("defmodule Preme.IR.Validator do", "defmodule #{inspect(module)} do")
    |> String.replace(rejection, "defp do_validate_effect(_, _, _), do: :ok")
    |> Code.compile_string()

    assert :unknown = Preme.IR.EffectScope.classify(:future_leaf)

    assert {:error, {:unsupported_effect, :future_leaf}} =
             module.validate_effect({:seq, [:future_leaf]})
  end

  test "unclassified effects fail validation even inside a sequence" do
    op = {:new_effect, :controller}
    assert :unknown = Preme.IR.EffectScope.classify(op)
    assert :unknown = Preme.IR.EffectScope.classify({:destroy, :self, %{}, :new_scope})
    assert {:error, {:unsupported_effect, ^op}} = Preme.IR.Validator.validate_effect({:seq, [op]})
  end
end
