defmodule Preme.DepartedAbilityTest do
  use ExUnit.Case, async: true

  alias Preme.{
    Engine,
    EventPipeline,
    Events,
    ObjectInfo,
    PendingTrigger,
    Targeting,
    TestCardStore,
    Triggers,
    TargetSpec
  }

  def complete(state, _, events), do: {:ok, state, events}

  defp departed(name, choices \\ %{}) do
    store = TestCardStore.default!()
    card = Map.fetch!(store.by_name, name)
    assert card.supported?
    knight = Map.fetch!(store.by_name, "Silver Knight")

    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: :alice,
        step: :precombat_main,
        seed: 9,
        players: %{
          alice: %{battlefield: [%{card_def: card}]},
          bob: %{battlefield: [%{card_def: knight}]}
        }
      })

    id = Enum.find(s.zones.battlefield, &(s.objects[&1].controller_id == :alice))
    s = put_in(s.objects[id].choices, choices)

    trigger = %PendingTrigger{
      id: 1,
      controller_id: :alice,
      source_object_id: id,
      source_entity_id: s.objects[id].entity_id,
      source_name: name,
      ability_id: {:line, 1},
      line: 1,
      event: :enters_battlefield
    }

    {gone, _} = EventPipeline.apply_all(s, [%Events.DestroyPermanent{object_id: id}])
    {gone, trigger, hd(card.abilities)}
  end

  defp flush(state, trigger) do
    Triggers.flush_pending(
      %{state | pending_triggers: [trigger]},
      [],
      {__MODULE__, :complete, %{}}
    )
  end

  test "Adaptive Automaton retains the chosen creature type after leaving" do
    {state, trigger, _} = departed("Adaptive Automaton", %{creature_type: "Goblin"})
    assert ObjectInfo.choices(state, trigger.source_object_id) == %{creature_type: "Goblin"}
  end

  test "a second pending Demonic Pact trigger cannot reuse a mode chosen after departure" do
    {state, trigger, ab} = departed("Demonic Pact")

    trigger = %{
      trigger
      | event: :upkeep,
        modes: ab.modes,
        mode_count: 1,
        unique_modes: %{per_object?: true, prior_chosen: MapSet.new()}
    }

    {:awaiting_input, :alice, p, s, _} = flush(state, trigger)
    assert 3 in p.options.legal_modes
    {:ok, s, _} = Engine.handle_action(s, :alice, {:respond, p.id, 3})

    assert MapSet.member?(
             ObjectInfo.record(s, trigger.source_object_id).chosen_modes[trigger.ability_id],
             3
           )

    {:awaiting_input, :alice, p, _, _} = flush(s, %{trigger | id: 2})
    refute 3 in p.options.legal_modes
  end

  test "Boon-Bringer Valkyrie grants the keywords after backup even if it has left" do
    {state, trigger, _} = departed("Boon-Bringer Valkyrie")

    trigger = %{
      trigger
      | effect: {:backup_resolve, 1, {:slot, :t1}},
        targets: [%TargetSpec{id: :t1, filter: {:and, [:permanent, {:type, :creature}]}}]
    }

    [knight] = state.zones.battlefield
    {:awaiting_input, :alice, p, s, _} = flush(state, trigger)
    {:ok, s, _} = Engine.handle_action(s, :alice, {:respond, p.id, [{:object, knight}]})
    [oid] = s.zones.stack
    assert {:layer6, {:grant_keyword, :flying}} in s.objects[oid].stack_data.backup_granted_mods
  end

  test "retargeting Murderous Redcap still respects protection from red" do
    {state, trigger, ab} = departed("Murderous Redcap")
    [knight] = state.zones.battlefield

    {:awaiting_input, :alice, p, s, _} =
      flush(state, %{trigger | targets: ab.targets, effect: ab.effect})

    {:ok, s, _} = Engine.handle_action(s, :alice, {:respond, p.id, [{:player, :bob}]})
    [oid] = s.zones.stack
    assert {:ok, %{slots: [slot]}} = Targeting.build_retarget_options(s, oid)
    assert {:player, :alice} in slot.legal_targets
    refute {:object, knight} in slot.legal_targets
  end
end
