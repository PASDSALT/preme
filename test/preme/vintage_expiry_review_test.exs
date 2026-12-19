defmodule Preme.VintageExpiryReviewTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{CardLoader, Characteristics, Engine, Events, ManaPool, Templates}

  @printed [{"Fading", "fade", [1, 2, 3, 4, 5, 7]}, {"Vanishing", "time", [1, 2, 3, 4, 12]}]

  setup_all do
    %{lib: Templates.load!()}
  end

  defp creature(lib, text) do
    card =
      CardLoader.parse_card(
        %{
          "oracle_id" => "expiry-" <> text,
          "name" => "Test Scout",
          "layout" => "normal",
          "type_line" => "Creature — Scout",
          "power" => "2",
          "toughness" => "3",
          "mana_cost" => "{0}",
          "oracle_text" => text
        },
        lib
      )

    assert card.supported?, inspect({text, card.unsupported_reason})
    %{card_def: card}
  end

  defp free(name), do: %{card_def: %{card(name) | mana_cost: %{}, mana_value: 0}}

  # Keep Unsummon's target, replacing its effect with a counter change.
  defp counters(action, kind, amount) do
    %{card_def: spell} = free("Unsummon")
    [ability] = spell.abilities
    [slot] = ability.targets
    effect = {:modify_counters, action, {:slot, slot.id}, kind, amount}
    %{card_def: %{spell | abilities: [%{ability | effect: effect}]}}
  end

  defp game(players, step \\ :end_step) do
    order = Enum.sort(Map.keys(players))

    assert {:ok, s, _} =
             Engine.from_setup(%{
               players: players,
               step: step,
               active_player_id: if(step == :end_step, do: List.last(order), else: :a),
               turn_order: order
             })

    s
  end

  defp act(s, pid, action) do
    case checked_action(s, pid, action) do
      {:ok, next, events} -> {next, events}
      {:awaiting_input, _, _, next, events} -> {next, events}
      other -> flunk(inspect({pid, action, other}, limit: 10))
    end
  end

  defp pass(s) do
    Enum.reduce(Enum.reject(s.turn_order, &s.players[&1].lost?), {s, []}, fn _, {cur, events} ->
      assert is_nil(cur.pending_prompt)
      {next, more} = act(cur, cur.priority_player_id, :pass_priority)
      {next, events ++ more}
    end)
  end

  defp answer(s, reply) do
    assert %{id: id, player_id: pid} = s.pending_prompt
    act(s, pid, {:respond, id, reply})
  end

  defp respond(s, target, pid \\ :a) do
    s =
      if pid == s.priority_player_id,
        do: s,
        else: elem(act(s, s.priority_player_id, :pass_priority), 0)

    [spell | _] = s.zones[{:hand, pid}]
    {ask, _} = act(s, pid, {:cast_spell, spell})
    assert %{kind: :choose_targets} = ask.pending_prompt
    {stack, _} = answer(ask, [{:object, target}])
    pass(stack)
  end

  defp source("fade", n), do: Map.put(entry("Skyshroud Ridgeback"), :counters, values("fade", n))
  defp source("time", n), do: Map.put(entry("Waning Wurm"), :counters, values("time", n))

  defp values(_, 0), do: %{}
  defp values(kind, n), do: %{kind => n}

  defp waiting(kind, n, hand, opponent \\ []) do
    s = game(%{a: %{battlefield: [source(kind, n)], hand: hand}, b: %{hand: opponent}})
    [oid] = s.zones.battlefield
    {out, events} = pass(s)
    assert out.step == :upkeep
    trigger(out, events, oid, :a)
    {out, oid}
  end

  defp trigger(state, events, oid, pid) do
    assert %{source_object_id: ^oid, controller_id: ^pid, stack_object_id: id} =
             single_event!(events, Events.TriggerStacked)

    assert [^id | _] = state.zones.stack
    id
  end

  defp on_field(s, oid) do
    assert oid in s.zones.battlefield
    s.objects[oid].counters
  end

  defp sacrificed(s, oid) do
    assert oid in s.zones.battlefield
    assert length(s.zones.stack) == 1
    entity = s.objects[oid].entity_id
    {out, events} = pass(s)

    assert %{
             reason: :sacrifice,
             object_id: ^oid,
             from: :battlefield,
             to: {:graveyard, :a},
             new_object_id: id
           } = single_event!(events, Events.MoveZone)

    assert out.objects[id].entity_id == entity
    refute Map.has_key?(out.objects, oid)
    assert out.zones.stack == []
    out
  end

  test "CR 122.6 entry for every printed number, doubled or rounded down", c do
    for {keyword, kind, counts} <- @printed, n <- counts, mode <- [:plain, :double, :halve] do
      {ours, theirs, expected} =
        case mode do
          :plain -> {[], [], n}
          :double -> {[entry("Doubling Season")], [], 2 * n}
          :halve -> {[], [entry("Vorinclex, Monstrous Raider")], div(n, 2)}
        end

      card = creature(c.lib, "#{keyword} #{n}")

      s =
        game(%{a: %{hand: [card], battlefield: ours}, b: %{battlefield: theirs}}, :precombat_main)

      [oid] = s.zones[{:hand, :a}]
      {stack, _} = act(s, :a, {:cast_spell, oid})
      {out, events} = pass(stack)
      assert [entered] = out.zones.battlefield -- s.zones.battlefield
      assert out.objects[entered].entity_id == s.objects[oid].entity_id

      assert on_field(out, entered) == values(kind, expected),
             inspect({keyword, n, mode, on_field(out, entered)})

      assert out.zones.stack == []
      refute Enum.any?(events, &is_struct(&1, Events.TriggerQueued))
    end
  end

  test "CR 702.32a vs 702.63a at 0..3 counters, during either player's upkeep" do
    for kind <- ["fade", "time"], n <- 0..3, pid <- [:a, :b] do
      other = if kind == "fade", do: "time", else: "fade"
      src = source(kind, n)
      mixed = put_in(src.counters[other], 2)
      s = game(Map.put(%{a: %{}, b: %{}}, pid, %{battlefield: [mixed]}))
      [id] = s.zones.battlefield
      {out, events} = pass(s)
      assert out.step == :upkeep
      assert out.active_player_id == :a
      assert on_field(out, id) == mixed.counters

      if pid == :b or (kind == "time" and n == 0) do
        assert out.zones.stack == []
        refute Enum.any?(events, &is_struct(&1, Events.TriggerQueued))
      else
        assert length(out.zones.stack) == 1
        trigger(out, events, id, :a)

        if n == 0 do
          sacrificed(out, id)
        else
          {next, ev} = pass(out)

          assert %{object_id: ^id, kind: ^kind, amount: 1} =
                   single_event!(ev, Events.RemoveCounter)

          assert on_field(next, id) == Map.put(values(kind, n - 1), other, 2)

          if kind == "time" and n == 1 do
            trigger(next, ev, id, :a)
            sacrificed(next, id)
          else
            assert next.zones.stack == []
            refute Enum.any?(ev, &is_struct(&1, Events.TriggerQueued))
          end
        end
      end
    end
  end

  test "remove up to all time counters outside upkeep, one trigger per positive-to-zero transition" do
    for kind <- ["fade", "time"], n <- 1..3, remove <- 1..n do
      src = source(kind, n)
      twin = source(kind, 1)

      s =
        game(
          %{a: %{battlefield: [src, twin], hand: [counters(:remove, kind, remove)]}, b: %{}},
          :precombat_main
        )

      [id, other] = s.zones.battlefield
      {out, ev} = respond(s, id)
      assert on_field(out, id) == values(kind, n - remove)
      assert on_field(out, other) == twin.counters

      if kind == "time" and n == remove do
        trigger(out, ev, id, :a)
        done = sacrificed(out, id)
        assert done.zones.battlefield == [other]
      else
        assert out.zones.stack == []
      end
    end
  end

  test "adding before removal matters, adding after the last time counter does not save the source" do
    for {kind, n} <- [{"fade", 0}, {"fade", 1}, {"time", 1}] do
      {stack, id} = waiting(kind, n, [counters(:add, kind, 1)])
      {added, _} = respond(stack, id)
      assert on_field(added, id) == values(kind, n + 1)
      {out, _} = pass(added)
      assert on_field(out, id) == values(kind, n)
      assert out.zones.stack == []
    end

    {stack, id} = waiting("time", 1, [counters(:add, "time", 1)])
    {endgame, ev} = pass(stack)
    trigger(endgame, ev, id, :a)
    {added, _} = respond(endgame, id)
    assert on_field(added, id) == %{"time" => 1}
    sacrificed(added, id)
  end

  test "countering each stage separately stops only that trigger" do
    for {kind, n} <- [{"fade", 0}, {"fade", 1}, {"time", 1}] do
      {waiting, id} = waiting(kind, n, [free("Stifle")])
      [trigger] = waiting.zones.stack
      {out, _} = respond(waiting, trigger)
      assert out.zones.stack == []
      assert on_field(out, id) == values(kind, n)

      if kind == "time" do
        {last, ev} = pass(waiting)
        sacrifice = trigger(last, ev, id, :a)
        {saved, _} = respond(last, sacrifice)
        assert saved.zones.stack == []
        assert on_field(saved, id) == %{}
      end
    end
  end

  test "external removal in response and Stifle leave the original upkeep condition false" do
    {stack, id} = waiting("time", 1, [counters(:remove, "time", 1), free("Stifle")])
    {both, ev} = respond(stack, id)
    last = trigger(both, ev, id, :a)
    assert both.zones.stack == [last | stack.zones.stack]
    {saved, _} = respond(both, last)
    assert saved.zones.stack == stack.zones.stack
    {done, events} = pass(saved)
    assert on_field(done, id) == %{}
    assert done.zones.stack == []
    refute Enum.any?(events, &is_struct(&1, Events.RemoveCounter))
  end

  test "paying away the last fade counter in response makes the pending removal fail" do
    src = Map.put(entry("Phyrexian Prowler"), :counters, %{"fade" => 1})
    s = game(%{a: %{battlefield: [src]}, b: %{}})
    [id] = s.zones.battlefield
    {stack, _} = pass(s)
    {pumped, ev} = act(stack, :a, {:activate_ability, id, {:line, 2}})
    assert %{object_id: ^id, kind: "fade", amount: 1} = single_event!(ev, Events.RemoveCounter)
    assert length(pumped.zones.stack) == 2
    {out, _} = pass(pumped)
    assert out.zones.stack == stack.zones.stack
    assert on_field(out, id) == %{}
    sacrificed(out, id)
  end

  test "trigger remains after loss of ability, a fresh last-counter trigger needs the ability" do
    {waiting, id} = waiting("time", 1, [free("Turn to Frog")])
    {frog, _} = respond(waiting, id)
    {out, events} = pass(frog)
    assert %{object_id: ^id, kind: "time"} = single_event!(events, Events.RemoveCounter)
    assert on_field(out, id) == %{}
    assert out.zones.stack == []
    {last, _} = pass(waiting)
    {frog, _} = respond(last, id)
    sacrificed(frog, id)
  end

  test "control on removal sets the new trigger's controller, an old controller cannot sacrifice" do
    {stack, id} = waiting("time", 1, [], [free("Turn Against")])
    {stolen, _} = respond(stack, id, :b)
    assert Characteristics.get!(stolen, id).controller_id == :b
    {last, events} = pass(stolen)
    trigger(last, events, id, :b)
    sacrificed(last, id)

    for {kind, n} <- [{"fade", 0}, {"time", 1}] do
      {stack, id} = waiting(kind, n, [], [free("Turn Against")])
      before = if kind == "time", do: elem(pass(stack), 0), else: stack
      {stolen, _} = respond(before, id, :b)
      {done, events} = pass(stolen)
      assert id in done.zones.battlefield
      assert Characteristics.get!(done, id).controller_id == :b
      assert done.zones.stack == []
      refute Enum.any?(events, &match?(%Events.MoveZone{object_id: ^id}, &1))
    end
  end

  test "a blink leaves the same entity with a fresh object outside an old trigger's reach" do
    for {kind, n} <- [{"fade", 0}, {"fade", 1}, {"time", 1}] do
      s = game(%{a: %{battlefield: [source(kind, n), entry("Eldrazi Displacer")]}, b: %{}})
      [id, displacer] = s.zones.battlefield
      {stack, _} = pass(s)
      stack = if kind == "time", do: elem(pass(stack), 0), else: stack
      stack = put_in(stack.players.a.mana_pool, ManaPool.add(ManaPool.new(), :C, 3))
      {choose, _} = act(stack, :a, {:activate_ability, displacer, {:line, 2}})
      {pay, _} = answer(choose, [{:object, id}])
      {blink, _} = answer(pay, %{pay: %{C: 3}})
      {returned, _} = pass(blink)
      assert [new] = returned.zones.battlefield -- [displacer]
      assert new != id
      assert returned.objects[new].entity_id == s.objects[id].entity_id
      {out, _} = pass(returned)
      assert out.zones.stack == []
      assert on_field(out, new) == %{kind => 2}
    end
  end

  test "multiple Vanishing abilities each enter, remove and trigger independently", c do
    both = creature(c.lib, "Vanishing 1\nVanishing 1")
    s = game(%{a: %{hand: [both]}, b: %{}}, :precombat_main)
    {stack, _} = act(s, :a, {:cast_spell, hd(s.zones[{:hand, :a}])})
    {out, _} = pass(stack)
    assert [entered] = out.zones.battlefield
    assert on_field(out, entered) == %{"time" => 2}

    setup = game(%{a: %{battlefield: [Map.put(both, :counters, %{"time" => 2})]}, b: %{}})
    [id] = setup.zones.battlefield
    {order, _} = pass(setup)
    assert %{kind: :order_triggers, options: %{trigger_ids: [x, y]}} = order.pending_prompt
    {first, _} = answer(order, [x, y])
    {second, _} = pass(first)
    assert on_field(second, id) == %{"time" => 1}
    {last, _} = pass(second)
    assert %{kind: :order_triggers, options: %{trigger_ids: [a, b]}} = last.pending_prompt
    {two, _} = answer(last, [b, a])
    assert length(two.zones.stack) == 2
    {one, events} = pass(two)
    assert %{reason: :sacrifice, object_id: ^id} = single_event!(events, Events.MoveZone)
    {done, events} = pass(one)
    refute Enum.any?(events, &is_struct(&1, Events.MoveZone))
    assert done.zones.stack == []
  end

  test "mixed upkeep order survives an unrelated departure and is dropped when its controller leaves" do
    s = game(%{a: %{battlefield: [source("fade", 0), source("time", 1)]}, b: %{}, c: %{}, d: %{}})
    {order, _} = pass(s)

    assert %{kind: :order_triggers, id: prompt, options: %{trigger_ids: [x, y]}} =
             order.pending_prompt

    {gone, _} = act(order, :a, :concede)
    assert is_nil(gone.pending_prompt)
    assert gone.zones.stack == []
    {kept, _} = act(order, :c, :concede)
    assert %{id: ^prompt} = kept.pending_prompt
    assert {:error, _} = checked_action(kept, :a, {:respond, prompt, [x, x]})

    for ids <- [[x, y], [y, x]] do
      {stack, _} = answer(kept, ids)
      assert length(stack.zones.stack) == 2

      done =
        Enum.reduce(1..3, stack, fn _, cur ->
          assert cur.zones.stack != []
          elem(pass(cur), 0)
        end)

      assert done.zones.stack == []
      assert done.zones.battlefield == []
      assert length(done.zones[{:graveyard, :a}]) == 2
      assert done.players.c.lost?
    end
  end
end
