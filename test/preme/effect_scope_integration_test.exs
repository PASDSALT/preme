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
end
