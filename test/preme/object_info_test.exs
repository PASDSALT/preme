defmodule Preme.ObjectInfoTest do
  use ExUnit.Case, async: true

  alias Preme.{
    EventPipeline,
    Events,
    IR.Eval,
    Oracle.Setup,
    Projection.Details
  }

  setup_all do
    store = Preme.TestCardStore.default!()

    {:ok, s, _} =
      Setup.build(
        %{
          "setup" => %{
            "alice" => %{"battlefield" => [%{"src" => "Murderous Redcap"}]},
            "bob" => %{}
          }
        },
        store
      )

    {id, obj} = Enum.find(s.objects, fn {_, o} -> o.zone == :battlefield end)

    ctx = %{
      source_object_id: id,
      controller_id: :alice
    }

    {buffed, _} =
      EventPipeline.apply_all(s, [%Events.AddCounter{object_id: id, kind: "+1/+1", amount: 3}])

    {gone, _} = EventPipeline.apply_all(buffed, [%Events.DestroyPermanent{object_id: id}])
    %{live: buffed, gone: gone, ctx: ctx, obj: obj, id: id}
  end

  test "missing source power cannot match even a zero mana value target" do
    {:ok, s, _} =
      Setup.build(
        %{
          "setup" => %{"alice" => %{"battlefield" => [%{"zero" => "Ornithopter"}]}, "bob" => %{}}
        },
        Preme.TestCardStore.default!()
      )

    spec = %Preme.TargetSpec{
      id: :t1,
      filter: {:and, [:permanent, {:mana_value_cmp, :lte, {:source_stat, :power}}]}
    }

    [id] = s.zones.battlefield
    ctx = %{controller_id: :alice, source_object_id: id}
    assert Preme.Targeting.legal_targets(s, spec, ctx) == [{:object, id}]

    assert Preme.Targeting.legal_targets(s, spec, %{
             ctx
             | source_object_id: s.counters.next_object_id
           }) ==
             []
  end

  test "CR 113.7a and 400.7 use the original Redcap even after it returns", %{
    live: live,
    gone: gone,
    id: id,
    ctx: ctx,
    obj: obj
  } do
    {grave, _} = Enum.find(gone.objects, fn {_, o} -> o.entity_id == obj.entity_id end)

    {back, _} =
      EventPipeline.apply_all(gone, [
        %Events.MoveZone{object_id: grave, to: :battlefield, controller_id: :alice}
      ])

    assert Enum.any?(back.objects, fn {oid, o} ->
             oid != id and o.entity_id == obj.entity_id and o.zone == :battlefield and
               o.counters == %{}
           end)

    for s <- [live, gone, back] do
      assert Eval.eval_int(s, {:object_stat, :power, :self}, ctx, %{}) == 5
      assert Eval.eval_int(s, {:object_stat, {:counters, "+1/+1"}, :self}, ctx, %{}) == 3
    end
  end

  test "retargeting a copy describes the final power to either viewer", %{
    gone: s,
    ctx: ctx,
    obj: obj
  } do
    copy = %{obj | stack_data: ctx}

    prompt =
      struct(Preme.Prompt, continuation: {Preme.Effects.VM, :handle_new_targets, %{copy: copy}})

    for viewer <- [:alice, :bob] do
      desc =
        Details.target_description_ctx(s, %{}, struct(Preme.RuleEffects), viewer, prompt, %{
          source: nil,
          self_label: "",
          grantor_label: ""
        })

      assert desc.source_power == 5
    end
  end

  test "a delayed ability can still read its departed source after cleanup", %{
    gone: s,
    id: id,
    ctx: ctx
  } do
    dt = %Preme.DelayedTrigger{
      id: 42,
      controller_id: :alice,
      source_object_id: id,
      event: {:step_begins, :end_step},
      effect: :noop
    }

    cleanup = %{s | phase: :ending, step: :cleanup, pending_triggers: [], delayed_triggers: [dt]}
    {:ok, next, _} = Preme.Turn.advance_step(cleanup, [])
    assert next.turn_number == s.turn_number + 1
    assert Eval.eval_int(next, {:object_stat, :power, :self}, ctx, %{}) == 5
  end

  test "phasing out leaves neither current nor departed facts", %{live: s, id: id} do
    {obj, objects} = Map.pop!(s.objects, id)
    phased = %{s | objects: objects, phased_out: %{id => {:alice, obj}}}

    for f <- [:fetch, :record, :attached_to, :counters, :choices, :entity_id, :characteristics] do
      assert apply(Preme.ObjectInfo, f, [phased, id]) == nil
    end
  end

  test "the final characteristics survive a copy, a token, control change and a face-down departure",
       %{live: s, id: id, obj: obj} do
    {:ok, bear} = Preme.CardStore.fetch_by_name(Preme.TestCardStore.default!(), "Bear Cub")

    for {source, power, name, ctrl} <- [
          {%{obj | kind: :token}, 2, "Murderous Redcap", :alice},
          {%{obj | controller_id: :bob}, 2, "Murderous Redcap", :bob},
          {put_in(obj.meta.copy_base, bear), 2, "Bear Cub", :alice},
          {%{obj | face_down?: true}, 2, "", :alice}
        ] do
      state = put_in(s.objects[id], source)
      {gone, _} = EventPipeline.apply_all(state, [%Events.DestroyPermanent{object_id: id}])
      assert %{power: ^power} = Preme.ObjectInfo.characteristics(gone, id)
      assert Preme.ObjectInfo.controller(gone, id, nil) == ctrl
      assert Preme.ObjectInfo.name(gone, id, nil) == name
    end
  end

  test "the equipment's final host depends on the departure batch" do
    {:ok, s, _} =
      Setup.build(
        %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [
                %{"host" => "Bear Cub"},
                %{"gear" => %{"card" => "Adventuring Gear", "attached_to" => "host"}}
              ]
            },
            "bob" => %{}
          }
        },
        Preme.TestCardStore.default!()
      )

    {gear, %{attached_to: host}} = Enum.find(s.objects, fn {_, o} -> o.attached_to != nil end)
    a = %Events.DestroyPermanent{object_id: host}
    b = %Events.DestroyPermanent{object_id: gear}
    {together, _} = EventPipeline.apply_all(s, [a, b])
    {first, _} = EventPipeline.apply_all(s, [a])
    {later, _} = EventPipeline.apply_all(first, [b])
    assert Preme.ObjectInfo.host_id(together, gear) == host
    assert Preme.ObjectInfo.host_id(later, gear) == nil
  end

  test "departure filters use final types and copied values omit counters", %{
    gone: s,
    id: id,
    ctx: ctx
  } do
    destroyed = %Events.DestroyPermanent{object_id: id}
    moved = %Events.MoveZone{object_id: id, from: :battlefield, to: {:graveyard, :alice}}
    env = %{destroyed: [destroyed], moved: [moved]}

    for {type, count} <- [creature: 1, land: 0] do
      pred = {:type, type}
      assert Eval.eval_int(s, {:count_destroyed, {:var, :destroyed}, pred}, ctx, env) == count

      assert Eval.eval_bool(s, {:moved_matches?, {:var, :moved}, pred, :before}, ctx, env) ==
               (count == 1)
    end

    assert Eval.eval_int(s, {:lki_counter_count, :self, "+1/+1"}, ctx, %{}) == 3
    assert %{name: "Murderous Redcap", power: 2} = Preme.Layers.copiable_values(s, id)
  end

  test "departure preserves links only for objects that remain in exile", %{
    gone: s,
    id: id,
    ctx: ctx
  } do
    {grave, obj} = Enum.find(s.objects, fn {_, o} -> o.previous_object_id == id end)
    s = put_in(s.lki[id].linked_exiled_ids, [grave, 999])
    assert Eval.resolve_objects(s, {:linked_exiled, :self}, ctx, %{}) == []
    s = put_in(s.objects[999], %{obj | object_id: 999, entity_id: 999, zone: :exile})
    assert Eval.resolve_objects(s, {:linked_exiled, :self}, ctx, %{}) == [999]
  end
end
