defmodule Preme.FabricateIndependentTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{CardLoader, Characteristics, Engine, Events, Templates}

  # Zero-cost spells isolate the targeted operation. Every zone move after setup
  # goes through casting, target selection, priority and spell resolution.
  setup_all do
    {:ok, lib} = Templates.load(Templates.default_dir(File.cwd!()))

    {:ok,
     return:
       sample(
         lib,
         "Return",
         "Instant",
         Preme.TestText.line!(:graveyard_return)
       ),
     kill: sample(lib, "Kill", "Instant", "Destroy target creature."),
     steal: sample(lib, "Steal", "Instant", "Gain control of target creature until end of turn."),
     three: sample(lib, "Three", "Creature — Human", "Fabricate 3"),
     two_lines: sample(lib, "Twice", "Creature — Human", "Fabricate 1\nFabricate 2")}
  end

  defp sample(lib, name, type, text) do
    raw = %{
      "name" => name,
      "oracle_id" => "independent-" <> name,
      "layout" => "normal",
      "oracle_text" => text,
      "type_line" => type,
      "mana_cost" => "{0}",
      "cmc" => 0,
      "colors" => [],
      "power" => "1",
      "toughness" => "1"
    }

    %{card_def: CardLoader.parse_card(raw, lib)}
  end

  defp other(:a), do: :b
  defp other(:b), do: :a

  defp pass(s, p) do
    assert {:ok, s, _} = checked_action(s, p, :pass_priority)
    s
  end

  defp resolve(s) do
    p = s.priority_player_id
    checked_action(pass(s, p), other(p), :pass_priority)
  end

  defp target(s, p, name, oid) do
    s = if s.priority_player_id == p, do: s, else: pass(s, other(p))
    assert id = Enum.find(s.zones[{:hand, p}], &(s.objects[&1].base.name == name))

    assert {:awaiting_input, ^p, %{kind: :choose_targets}, s, _} =
             checked_action(s, p, {:cast_spell, id})

    assert {:ok, s, _} = checked_action(s, p, {:respond, [{:object, oid}]})
    resolve(s)
  end

  # The opponent is both active and the owner of the returned card. Another
  # copy with the same name already in play must never get the new counters.
  defp start(c, p, source) do
    assert source.card_def.supported?
    opponent = other(p)

    assert {:ok, s, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b],
               active_player_id: opponent,
               players: %{
                 p => %{hand: [c.return, c.return]},
                 opponent => %{
                   hand: [c.kill, c.steal],
                   battlefield: [source],
                   graveyard: [source]
                 }
               }
             })

    assert [grave] = s.zones[{:graveyard, opponent}]
    target(s, p, "Return", grave)
  end

  defp enter(c, p, source) do
    assert {:ok, s, events} = start(c, p, source)
    q = single_event!(events, Events.TriggerQueued)
    t = single_event!(events, Events.TriggerStacked)
    assert q.trigger_id == t.trigger_id
    assert t.controller_id == p
    assert [t.stack_object_id] == s.zones.stack
    id = t.source_object_id
    assert id in s.zones.battlefield
    assert s.objects[id].owner_id == other(p)
    assert Characteristics.get!(s, id).controller_id == p
    assert s.objects[id].counters == %{}
    assert length(s.zones.battlefield) == 2
    assert is_nil(s.pending_prompt)
    assert s.priority_player_id == other(p)
    {s, id}
  end

  defp choose(s, p, yes) do
    assert {:awaiting_input, ^p, %{kind: :pay_optional_cost, id: prompt}, pending, events} =
             resolve(s)

    assert is_nil(pending.priority_player_id)
    refute pending.pending_prompt.allow_mana_abilities?
    assert pending.pending_prompt.options.non_mana_payable?

    refute Enum.any?(
             events,
             &(is_struct(&1, Events.AddCounter) or is_struct(&1, Events.CreateToken))
           )

    assert {:error, _} = checked_action(pending, other(p), {:respond, prompt, yes})
    assert {:error, _} = checked_action(pending, p, {:respond, prompt, :both})
    assert {:error, _} = checked_action(pending, p, {:respond, prompt, :cancel})
    assert {:ok, after_choice, events} = checked_action(pending, p, {:respond, prompt, yes})
    assert is_nil(after_choice.pending_prompt)
    refute single_event!(events, Events.ResolveAbility).fizzled?
    {after_choice, events}
  end

  # An impossible nonmana cost can still produce a prompt. There must be
  # exactly one legal outcome, including after re-entry.
  defp forced_servos(s, p) do
    assert {:awaiting_input, ^p,
            %{kind: :pay_optional_cost, options: %{non_mana_payable?: false}}, pending, _} =
             resolve(s)

    assert {:error, _} = checked_action(pending, p, {:respond, true})
    assert {:error, _} = checked_action(pending, p, {:respond, :auto_pay})
    assert {:ok, done, events} = checked_action(pending, p, {:respond, false})
    {done, events}
  end

  defp counters(before, s, events, id, n) do
    assert %Events.AddCounter{object_id: ^id, amount: ^n, kind: "+1/+1"} =
             single_event!(events, Events.AddCounter)

    refute Enum.any?(events, &is_struct(&1, Events.CreateToken))
    assert s.zones.battlefield == before.zones.battlefield

    for obj <- s.zones.battlefield do
      old = before.objects[obj].counters
      expected = if obj == id, do: Map.update(old, "+1/+1", n, &(&1 + n)), else: old
      assert s.objects[obj].counters == expected
    end
  end

  defp servos(before, s, events, p, n, effective_pt \\ 1) do
    refute Enum.any?(events, &is_struct(&1, Events.AddCounter))
    additions = s.zones.battlefield -- before.zones.battlefield
    assert length(Enum.uniq(additions)) == n

    created = Enum.filter(events, &is_struct(&1, Events.CreateToken))
    assert Enum.all?(created, &(&1.controller_id == p))
    assert Enum.sum(Enum.map(created, & &1.amount)) == n
    ids = Enum.flat_map(created, & &1.object_ids)

    assert Enum.sort(additions) == Enum.sort(ids)
    assert length(Enum.uniq_by(ids, &s.objects[&1].entity_id)) == n

    for id <- additions do
      assert %{kind: :token, owner_id: ^p, tapped?: false, base: %{power: 1, toughness: 1}} =
               s.objects[id]

      chars = Characteristics.get!(s, id)
      assert chars.name == "Servo Token"
      assert chars.controller_id == p
      assert Enum.sort(chars.types) == [:artifact, :creature]
      assert chars.subtypes == ["Servo"]
      assert chars.colors == []
      assert {chars.power, chars.toughness} == {effective_pt, effective_pt}
    end

    for old <- before.zones.battlefield do
      assert old in s.zones.battlefield
      assert s.objects[old].counters == before.objects[old].counters
    end
  end

  test "both seats and all printed quantities, alive or removed before resolution", c do
    for p <- [:a, :b],
        {n, source} <- [
          {1, entry("Highspire Artisan")},
          {2, entry("Visionary Augmenter")},
          {3, c.three}
        ] do
      {s, id} = enter(c, p, source)
      {kept, events} = choose(s, p, true)
      counters(s, kept, events, id, n)
      assert kept.zones.stack == []
      {declined, events} = choose(s, p, false)
      servos(s, declined, events, p, n)
      assert declined.zones.stack == []
      assert {:ok, removed, _} = target(s, other(p), "Kill", id)
      refute id in removed.zones.battlefield
      assert removed.zones.stack == s.zones.stack
      {done, events} = forced_servos(removed, p)
      refute single_event!(events, Events.ResolveAbility).fizzled?
      servos(removed, done, events, p, n)
      assert done.zones.stack == []
    end
  end

  test "old trigger cannot put counters on the returned card or its same-name neighbor", c do
    {s, id} = enter(c, :b, entry("Visionary Augmenter"))
    original = s.objects[id].entity_id
    assert {:ok, s, _} = target(s, :a, "Kill", id)
    assert dead = Enum.find(s.zones[{:graveyard, :a}], &(s.objects[&1].entity_id == original))
    assert {:ok, s, events} = target(s, :b, "Return", dead)
    returned = single_event!(events, Events.TriggerStacked).source_object_id
    assert returned != id
    assert s.objects[returned].entity_id == original
    assert length(s.zones.stack) == 2
    {kept, events} = choose(s, :b, true)
    counters(s, kept, events, returned, 2)
    {done, events} = forced_servos(kept, :b)
    servos(kept, done, events, :b, 2)
    assert done.zones.stack == []
  end

  test "control changes preserve the original chooser and same live counter recipient", c do
    {s, id} = enter(c, :b, entry("Weaponcraft Enthusiast"))
    assert {:ok, stolen, _} = target(s, :a, "Steal", id)
    assert Characteristics.get!(stolen, id).controller_id == :a
    {kept, events} = choose(stolen, :b, true)
    counters(stolen, kept, events, id, 2)
    {declined, events} = choose(stolen, :b, false)
    servos(stolen, declined, events, :b, 2)
  end

  test "Angel of Invention buffs each Servo only while present", c do
    {s, id} = enter(c, :a, entry("Angel of Invention"))
    {done, events} = choose(s, :a, false)
    servos(s, done, events, :a, 2, 2)
    assert {:ok, removed, _} = target(done, :b, "Kill", id)

    for token <- done.zones.battlefield -- s.zones.battlefield do
      assert %{power: 1, toughness: 1} = Characteristics.get!(removed, token)
    end
  end

  test "two instances can be ordered and answered separately", c do
    assert {:awaiting_input, :a, %{kind: :order_triggers, options: %{trigger_ids: ids}}, pending,
            events} =
             start(c, :a, c.two_lines)

    assert length(ids) == 2
    q = Enum.filter(events, &is_struct(&1, Events.TriggerQueued))
    assert length(q) == 2
    assert [source] = Enum.uniq(Enum.map(q, & &1.source_object_id))
    by_line = Enum.sort_by(q, & &1.line) |> Enum.map(& &1.trigger_id)

    for {order, top, bottom} <- [{by_line, 2, 1}, {Enum.reverse(by_line), 1, 2}] do
      assert {:ok, s, _} = checked_action(pending, :a, {:respond, order})
      assert length(s.zones.stack) == 2
      {first, events} = choose(s, :a, true)
      counters(s, first, events, source, top)
      assert length(first.zones.stack) == 1
      {second, events} = choose(first, :a, true)
      counters(first, second, events, source, bottom)
      assert second.objects[source].counters == %{"+1/+1" => 3}
      assert second.zones.stack == []
      {other, events} = choose(first, :a, false)
      servos(first, other, events, :a, bottom)
      assert other.zones.stack == []
    end
  end
end
