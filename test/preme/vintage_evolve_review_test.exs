defmodule Preme.VintageEvolveReviewTest do
  use ExUnit.Case, async: true

  import Preme.Test.Vintage
  alias Preme.{Characteristics, Engine, Events, Zones}

  @sources [{"Cloudfin Raptor", 0, 1}, {"Battering Krasis", 2, 1}, {"Crocanura", 1, 3}]
  @entrants [
    {"Memnite", 1, 1},
    {"Grizzly Bears", 2, 2},
    {"Ornithopter", 0, 2},
    {"Savannah Lions", 2, 1},
    {"Centaur Courser", 3, 3},
    {"Giant Spider", 2, 4},
    {"Colossal Dreadmaw", 6, 6}
  ]

  # CR 702.100a / 603.4. No trigger or counter when the source is at
  # least as large in both dimensions. Use only the printed table above.
  defp gain({p, t}, {x, y}) when p >= x and t >= y, do: 0
  defp gain(_, _), do: 1

  for {name, p, t} <- @sources, n <- [0, 1] do
    test "#{name} starting with #{n} counter(s) against seven entrants and responses" do
      source_stats = {unquote(p + n), unquote(t + n)}
      source = Map.put(entry(unquote(name)), :counters, counters(unquote(n)))

      for {name, power, toughness} <- @entrants do
        s = game([source], [name, "Giant Growth", "Diminish"])
        id = find(s, :battlefield, unquote(name))
        {waiting, events} = resolve(cast(s, name))
        entrant = find(waiting, :battlefield, name)
        stats = {power, toughness}
        depth = gain(source_stats, stats)

        assert length(waiting.zones.stack) == depth, name
        assert waiting.objects[id].counters == counters(unquote(n))
        assert waiting.objects[entrant].counters == %{}

        assert for(%Events.TriggerQueued{source_object_id: oid} <- events, do: oid) ==
                 List.duplicate(id, depth)

        if depth == 1 do
          stacked = single_event!(events, Events.TriggerStacked)
          assert stacked.source_object_id == id
          assert stacked.controller_id == :a

          for {state, own, other} <- [
                {waiting, source_stats, stats},
                {respond_with(waiting, "Giant Growth", id),
                 {unquote(p + n + 3), unquote(t + n + 3)}, stats},
                {respond_with(waiting, "Diminish", entrant), source_stats, {1, 1}}
              ] do
            delta = gain(own, other)
            final = pop(state, id, delta)
            assert final.zones.stack == []
            assert final.objects[id].counters == counters(unquote(n) + delta)
            assert final.objects[entrant].counters == %{}
          end
        end
      end
    end
  end

  test "a switch from toughness to power still satisfies the intervening if" do
    {s, krasis, bears} = bears_enter("Battering Krasis", ["Shrink", "Diminish"])
    s = s |> respond_with("Shrink", krasis) |> respond_with("Diminish", bears)
    chars = Characteristics.all(s)
    assert {chars[krasis].power, chars[krasis].toughness} == {-3, 1}
    assert {chars[bears].power, chars[bears].toughness} == {1, 1}
    assert pop(s, krasis, 1).objects[krasis].counters == counters(1)
  end

  test "a bounced entrant uses its last battlefield stats, including a later Diminish" do
    {s, krasis, bears} = bears_enter("Battering Krasis", ["Diminish", "Unsummon"])

    for {before_bounce, expected} <- [{s, 1}, {respond_with(s, "Diminish", bears), 0}] do
      waiting = respond_with(before_bounce, "Unsummon", bears)
      hand = find(waiting, {:hand, :a}, "Grizzly Bears")
      assert hand != bears
      assert waiting.objects[hand].entity_id == s.objects[bears].entity_id
      final = pop(waiting, krasis, expected)
      assert final.objects[krasis].counters == counters(expected)
      assert final.objects[hand].counters == %{}
    end
  end

  test "a recast Shambleshark cannot receive a counter from its previous object" do
    {s, shark, _} = bears_enter("Shambleshark", ["Unsummon", "Giant Growth"])

    # CR 113.7a / 608.2h. The departed 2/1 would evolve, the 5/4 would not.
    # Neither can put a counter on the new object (CR 400.7).
    for {before_bounce, fizzled?} <- [{s, false}, {respond_with(s, "Giant Growth", shark), true}] do
      bounced = respond_with(before_bounce, "Unsummon", shark)
      {waiting, _} = resolve(cast(bounced, "Shambleshark"))
      fresh = find(waiting, :battlefield, "Shambleshark")
      assert fresh != shark
      assert waiting.objects[fresh].entity_id == s.objects[shark].entity_id
      assert waiting.zones.stack == s.zones.stack
      {final, events} = resolve(waiting)
      assert single_event!(events, Events.ResolveAbility).fizzled? == fizzled?
      refute Enum.any?(events, &is_struct(&1, Events.AddCounter))
      assert final.objects[fresh].counters == %{}
    end
  end

  test "only the Raptor controlled by the entering creature's controller grows" do
    s =
      game([], ["Act of Treason", "Memnite"], [entry("Cloudfin Raptor"), entry("Cloudfin Raptor")])

    [stolen, other] = Enum.filter(s.zones.battlefield, &(s.objects[&1].owner_id == :b))
    s = respond_with(s, "Act of Treason", stolen)
    assert Characteristics.all(s)[stolen].controller_id == :a
    {waiting, events} = resolve(cast(s, "Memnite"))
    trigger = single_event!(events, Events.TriggerStacked)
    assert trigger.controller_id == :a
    assert trigger.source_object_id == stolen
    final = pop(waiting, stolen, 1)
    assert final.objects[stolen].counters == counters(1)
    assert final.objects[other].counters == %{}
  end

  test "changing control of the entrant does not invalidate an existing trigger" do
    s = game([entry("Cloudfin Raptor")], ["Memnite"], [], ["Word of Seizing"])
    raptor = find(s, :battlefield, "Cloudfin Raptor")
    {s, _} = resolve(cast(s, "Memnite"))
    memnite = find(s, :battlefield, "Memnite")
    assert {:ok, s, _} = checked_action(s, :a, :pass_priority)
    s = respond_with(s, "Word of Seizing", memnite)
    assert Characteristics.all(s)[memnite].controller_id == :b
    assert pop(s, raptor, 1).objects[raptor].counters == counters(1)
  end

  test "two Soldiers queue separately and only the first to resolve grows the Raptor" do
    s = game([entry("Cloudfin Raptor")], ["Raise the Alarm"])
    id = find(s, :battlefield, "Cloudfin Raptor")

    assert {:awaiting_input, :a, %{kind: :order_triggers} = prompt, s, events} =
             pass_pair(cast(s, "Raise the Alarm"))

    assert [first, second] = prompt.options.trigger_ids
    assert first != second
    assert for(%Events.TriggerQueued{source_object_id: oid} <- events, do: oid) == [id, id]
    assert {:error, :wrong_prompt_player} = checked_action(s, :b, {:respond, [first, second]})
    assert {:error, :invalid_trigger_order} = checked_action(s, :a, {:respond, [first, first]})

    for order <- [[first, second], [second, first]] do
      assert {:ok, waiting, events} = checked_action(s, :a, {:respond, order})
      assert for(%Events.TriggerStacked{trigger_id: tid} <- events, do: tid) == order
      assert length(waiting.zones.stack) == 2
      assert waiting.objects[id].counters == %{}
      first_done = pop(waiting, id, 1)
      assert length(first_done.zones.stack) == 1
      assert first_done.objects[id].counters == counters(1)
      final = pop(first_done, id, 0)
      assert final.zones.stack == []
      assert final.objects[id].counters == counters(1)
    end
  end

  test "controlled Soldiers gain evolve in time to see Propagator Drone enter and keep their triggers if it leaves" do
    s = game([], ["Raise the Alarm", "Propagator Drone", "Unsummon"])
    {s, _} = resolve(cast(s, "Raise the Alarm"))

    assert [one, two] =
             for(obj <- Zones.objects(s, :battlefield), obj.kind == :token, do: obj.object_id)

    assert {:awaiting_input, :a, %{kind: :order_triggers} = prompt, s, events} =
             pass_pair(cast(s, "Propagator Drone"))

    assert Enum.sort(for(%Events.TriggerQueued{source_object_id: oid} <- events, do: oid)) ==
             Enum.sort([one, two])

    assert {:ok, s, _} = checked_action(s, :a, {:respond, prompt.options.trigger_ids})
    drone = find(s, :battlefield, "Propagator Drone")
    s = respond_with(s, "Unsummon", drone)
    {s, _} = resolve(s)
    {s, _} = resolve(s)
    for id <- [one, two], do: assert(s.objects[id].counters == counters(1))
    assert s.zones.stack == []
  end

  test "enemy tokens cannot evolve under an opposing Drone" do
    s = game([entry("Propagator Drone")], [], [], ["Raise the Alarm", "Shambleshark"])
    assert {:ok, s, _} = checked_action(s, :a, :pass_priority)
    {s, _} = resolve(cast(s, "Raise the Alarm"))

    assert [_, _] =
             for(obj <- Zones.objects(s, :battlefield), obj.kind == :token, do: obj.object_id)

    assert {:ok, s, _} = checked_action(s, :a, :pass_priority)
    {s, events} = resolve(cast(s, "Shambleshark"))
    refute Enum.any?(events, &is_struct(&1, Events.TriggerQueued))
    assert s.zones.stack == []
  end

  test "Arcbound Worker enters with its modular counter in time to evolve a Cloudfin Raptor" do
    s = game([entry("Cloudfin Raptor")], ["Arcbound Worker"])
    raptor = find(s, :battlefield, "Cloudfin Raptor")
    {s, events} = resolve(cast(s, "Arcbound Worker"))
    worker = find(s, :battlefield, "Arcbound Worker")
    assert s.objects[worker].counters == counters(1)
    assert single_event!(events, Events.TriggerStacked).source_object_id == raptor
    assert pop(s, raptor, 1).objects[raptor].counters == counters(1)
  end

  defp counters(0), do: %{}
  defp counters(n), do: %{"+1/+1" => n}

  defp pop(state, id, delta) do
    {final, events} = resolve(state)

    assert for(%Events.AddCounter{} = e <- events, do: {e.object_id, e.kind, e.amount}) ==
             List.duplicate({id, "+1/+1", 1}, delta)

    final
  end

  defp bears_enter(name, spells) do
    reserve = if name == "Shambleshark", do: [entry("Forest"), entry("Island")], else: []
    s = game([entry(name) | reserve], ["Grizzly Bears" | spells])
    {s, _} = resolve(cast(s, "Grizzly Bears"))
    assert length(s.zones.stack) == 1
    {s, find(s, :battlefield, name), find(s, :battlefield, "Grizzly Bears")}
  end

  defp game(field, hand, other_field \\ [], other_hand \\ []) do
    player = fn permanents, spells ->
      lands = Enum.flat_map(spells, &mana/1)
      %{battlefield: permanents ++ Enum.map(lands, &entry/1), hand: Enum.map(spells, &entry/1)}
    end

    assert {:ok, s, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b],
               players: %{a: player.(field, hand), b: player.(other_field, other_hand)}
             })

    s
  end

  defp mana("Act of Treason"), do: List.duplicate("Mountain", 3)
  defp mana("Word of Seizing"), do: List.duplicate("Mountain", 5)
  defp mana("Raise the Alarm"), do: ["Plains", "Plains"]
  defp mana("Savannah Lions"), do: ["Plains"]
  defp mana("Shambleshark"), do: ["Forest", "Island"]
  defp mana(name) when name in ["Unsummon", "Diminish"], do: ["Island"]
  defp mana(name), do: List.duplicate("Forest", card(name).mana_value)

  defp find(s, zone, name) do
    assert [id] = for(obj <- Zones.objects(s, zone), obj.base.name == name, do: obj.object_id)
    id
  end

  defp cast(s, name, target \\ nil) do
    pid = s.priority_player_id
    id = find(s, {:hand, pid}, name)
    start = checked_action(s, pid, {:cast_spell, id})

    payment =
      if target do
        assert {:awaiting_input, ^pid, %{kind: :choose_targets}, s, _} = start
        checked_action(s, pid, {:respond, {:object, target}})
      else
        start
      end

    case mana(name) do
      [] ->
        assert {:ok, s, _} = payment
        s

      lands ->
        assert {:awaiting_input, ^pid, %{kind: :pay_mana}, s, _} = payment

        s =
          Enum.reduce(lands, s, fn land, state ->
            obj =
              Enum.find(
                Zones.objects(state, :battlefield),
                &(&1.owner_id == pid and not &1.tapped? and &1.base.name == land)
              )

            tap = {:activate_mana_ability, obj.object_id, {:intrinsic_mana, land}}

            assert {:awaiting_input, ^pid, %{kind: :pay_mana}, next, _} =
                     checked_action(state, pid, tap)

            next
          end)

        assert {:ok, s, _} = checked_action(s, pid, {:respond, :auto_pay})
        s
    end
  end

  defp respond_with(s, name, target) do
    {next, _} = resolve(cast(s, name, target))
    assert next.zones.stack == s.zones.stack
    next
  end

  defp pass_pair(s) do
    assert {:ok, next, _} = checked_action(s, s.priority_player_id, :pass_priority)
    checked_action(next, next.priority_player_id, :pass_priority)
  end

  defp resolve(s) do
    assert {:ok, next, events} = pass_pair(s)
    {next, events}
  end
end
