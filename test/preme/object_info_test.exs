defmodule Preme.ObjectInfoTest do
  use ExUnit.Case, async: true

  alias Preme.{
    Characteristics,
    EventPipeline,
    Events,
    IR.Eval,
    LKI,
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
      controller_id: :alice,
      source_lki: LKI.from_object(obj, Characteristics.get!(s, id))
    }

    {buffed, _} =
      EventPipeline.apply_all(s, [%Events.AddCounter{object_id: id, kind: "+1/+1", amount: 3}])

    {gone, _} = EventPipeline.apply_all(buffed, [%Events.DestroyPermanent{object_id: id}])
    %{live: buffed, gone: gone, ctx: ctx, obj: obj, id: id}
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
end
