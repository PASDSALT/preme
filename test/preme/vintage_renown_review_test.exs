defmodule Preme.VintageRenownReviewTest do
  use ExUnit.Case, async: true

  import Preme.Test.Vintage
  alias Preme.{Engine, Events, PaymentPlanner, Templates}
  alias Preme.Projection.View

  setup_all do
    {:ok, templates: Templates.load!()}
  end

  # Synthetic combinations of printed abilities. Recompile the lines so each
  # instance gets a distinct identity, even on the same permanent.
  defp with_renown(templates, name, amounts) do
    base = card(name)
    text = Enum.join([base.oracle_text | Enum.map(amounts, &"Renown #{&1}")], "\n")
    assert {:ok, abilities} = Templates.compile(text, base, templates)
    %{card_def: %{base | oracle_text: text, abilities: abilities}}
  end

  defp pass_both(state) do
    assert {:ok, state, _} = checked_action(state, :a, :pass_priority)
    checked_action(state, :b, :pass_priority)
  end

  defp damage(state, blocks \\ %{}) do
    assert {:ok, state, _} = checked_action(state, :b, {:respond, blocks})
    pass_both(state)
  end

  defp fresh(state, id, counters \\ %{}) do
    assert state.objects[id].meta.renowned? == false
    assert state.objects[id].counters == counters
  end

  defp no_effect(events) do
    refute Enum.any?(events, &is_struct(&1, Events.AddCounter))
    refute Enum.any?(events, &is_struct(&1, Events.BecomeRenowned))
  end

  defp no_trigger(state, events) do
    assert state.zones.stack == []
    refute Enum.any?(events, &is_struct(&1, Events.TriggerQueued))
    no_effect(events)
  end

  defp queued(state, events, source) do
    assert %Events.TriggerQueued{source_object_id: ^source, controller_id: :a} =
             single_event!(events, Events.TriggerQueued)

    assert [_] = state.zones.stack
    no_effect(events)
  end

  defp resolve(state, id, amount) do
    assert {:ok, state, events} = pass_both(state)

    if amount == 0 do
      refute Enum.any?(events, &is_struct(&1, Events.AddCounter))
    else
      assert %Events.AddCounter{object_id: ^id, kind: "+1/+1", amount: ^amount, by_player_id: :a} =
               single_event!(events, Events.AddCounter)
    end

    assert %{object_id: ^id} = single_event!(events, Events.BecomeRenowned)
    assert state.objects[id].meta.renowned?
    assert View.omniscient(state).objects[id].renowned?
    state
  end

  # CR 702.112 and 603.4. Double strike supplies the second observation
  # without modifying the first hit's permanent or skipping priority.
  test "18 two-hit histories distinguish existing counters, replacements and the designation",
       %{templates: templates} do
    for n <- [1, 2, 6],
        initial <- [0, 1],
        {friends, enemies, added} <- [
          {[], [], n},
          {[entry("Doubling Season")], [], 2 * n},
          {[], [entry("Vorinclex, Monstrous Raider")], div(n, 2)}
        ] do
      counters = if initial == 0, do: %{}, else: %{"+1/+1" => initial}
      ace = Map.put(with_renown(templates, "Fencing Ace", [n]), :counters, counters)
      {state, [id | _], _} = combat([ace | friends], enemies)
      assert {:ok, first, events} = damage(state)
      assert first.players.b.life == 20 - (1 + initial)
      queued(first, events, id)
      fresh(first, id, counters)

      marked = resolve(first, id, added)
      assert marked.zones.stack == []
      assert Map.get(marked.objects[id].counters, "+1/+1", 0) == initial + added
      assert {:ok, second, events} = pass_both(marked)
      assert second.players.b.life == 20 - 2 * (1 + initial) - added
      no_trigger(second, events)
      assert second.objects[id].meta.renowned?
    end
  end

  test "the same creature hitting a wall cannot earn renown for either copy" do
    pair = List.duplicate(entry("Citadel Castellan"), 2)
    {state, [id, other], [wall]} = combat(pair, [entry("Wall of Stone")])
    assert {:ok, blocked, events} = damage(state, %{wall => id})
    assert blocked.objects[wall].damage_marked == 2
    assert blocked.players.b.life == 20
    no_trigger(blocked, events)
    fresh(blocked, id)
    fresh(blocked, other)

    assert {:ok, hit, events} = damage(state)
    queued(hit, events, id)
    marked = resolve(hit, id, 2)
    assert marked.objects[id].counters == %{"+1/+1" => 2}
    fresh(marked, other)
  end

  test "the creature's own noncombat damage to a player is insufficient", %{templates: templates} do
    source = with_renown(templates, "Prodigal Pyromancer", [2])

    assert {:ok, state, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b],
               players: %{a: %{battlefield: [source]}, b: %{}}
             })

    [id] = state.zones.battlefield

    assert {:awaiting_input, :a, %{kind: :choose_targets}, state, _} =
             checked_action(state, :a, {:activate_ability, id, {:line, 1}})

    assert {:ok, state, _} = checked_action(state, :a, {:respond, [{:player, :b}]})
    assert {:ok, state, events} = pass_both(state)

    assert %Events.DealDamage{source_id: ^id, target: {:player, :b}, combat?: false} =
             single_event!(events, Events.DealDamage)

    assert state.players.b.life == 19
    no_trigger(state, events)
    fresh(state, id)
  end

  test "both instances queue and either may win, with a second intervening-if check",
       %{templates: templates} do
    source = with_renown(templates, "Grizzly Bears", [1, 2])
    {state, [id], []} = combat([source], [])
    assert {:awaiting_input, :a, %{kind: :order_triggers}, pending, events} = damage(state)

    assert [{1, one}, {2, two}] =
             Enum.sort(
               for %Events.TriggerQueued{source_object_id: ^id, line: line, trigger_id: tid} <-
                     events,
                   do: {line, tid}
             )

    assert one != two
    assert {:error, :invalid_trigger_order} = checked_action(pending, :a, {:respond, [one, one]})

    for {order, n} <- [{[one, two], 2}, {[two, one], 1}] do
      assert {:ok, stacked, _} = checked_action(pending, :a, {:respond, order})
      assert length(stacked.zones.stack) == 2
      fresh(stacked, id)
      marked = resolve(stacked, id, n)
      assert [_] = marked.zones.stack
      assert {:ok, done, events} = pass_both(marked)
      no_trigger(done, events)
      assert done.objects[id].counters == %{"+1/+1" => n}
      assert done.objects[id].meta.renowned?
    end
  end

  defp target_and_pay(state, pid, action, id) do
    assert {:awaiting_input, ^pid, %{kind: :choose_targets}, state, _} =
             checked_action(state, pid, action)

    assert {:awaiting_input, ^pid, %{kind: :pay_mana}, state, _} =
             checked_action(state, pid, {:respond, [{:object, id}]})

    assert {:ok, paid, _} = PaymentPlanner.auto_pay(state, pid, sources: :lands_only)
    assert {:ok, state, _} = checked_action(paid, pid, :pass_priority)
    other = if pid == :a, do: :b, else: :a
    assert {:ok, state, _} = checked_action(state, other, :pass_priority)
    state
  end

  test "blink before or after resolution makes a fresh object of the same card" do
    field = [
      entry("Topan Freeblade"),
      entry("Eldrazi Displacer") | List.duplicate(entry("Wastes"), 3)
    ]

    {state, [id, displacer | _], _} = combat(field, [])
    assert {:ok, hit, events} = damage(state)
    queued(hit, events, id)
    entity = hit.objects[id].entity_id

    for before <- [true, false] do
      state = if before, do: hit, else: resolve(hit, id, 1)
      blinked = target_and_pay(state, :a, {:activate_ability, displacer, {:line, 2}}, id)
      new = View.omniscient(blinked).entity_to_object[entity]
      assert new != id
      assert new in blinked.zones.battlefield
      fresh(blinked, new)

      if before do
        assert [_] = blinked.zones.stack
        assert {:ok, done, events} = pass_both(blinked)
        no_trigger(done, events)
        fresh(done, new)
      end
    end
  end

  test "after theft the original trigger controller still puts the counters" do
    field = [entry("Vorinclex, Monstrous Raider") | List.duplicate(entry("Mountain"), 5)]

    assert {:ok, state, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b],
               step: :beginning_of_combat,
               players: %{
                 a: %{battlefield: [entry("Citadel Castellan")]},
                 b: %{battlefield: field, hand: [entry("Turn Against")]}
               }
             })

    [id | _] = state.zones.battlefield
    [spell] = state.zones[{:hand, :b}]
    assert {:awaiting_input, :a, %{kind: :declare_attackers}, state, _} = pass_both(state)
    assert {:ok, state, _} = checked_action(state, :a, {:respond, %{id => {:player, :b}}})
    assert {:awaiting_input, :b, %{kind: :declare_blockers}, state, _} = pass_both(state)
    assert {:ok, state, events} = damage(state)
    queued(state, events, id)
    assert {:ok, state, _} = checked_action(state, :a, :pass_priority)
    stolen = target_and_pay(state, :b, {:cast_spell, spell}, id)
    assert View.omniscient(stolen).objects[id].controller_id == :b
    fresh(stolen, id)
    marked = resolve(stolen, id, 1)
    assert marked.objects[id].counters == %{"+1/+1" => 1}
    assert View.omniscient(marked).objects[id].controller_id == :b
  end
end
