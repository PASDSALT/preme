defmodule Preme.VintageAfterlifeIndependentTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage, only: [checked_action: 3, single_event!: 2]
  alias Preme.{CardLoader, Characteristics, Engine, Events, Templates}

  setup_all do
    {:ok, lib} = Templates.load(Templates.default_dir(File.cwd!()))
    %{lib: lib}
  end

  # Zero-cost spells isolate trigger ordering, targeting and resolution.
  defp fixture(lib, type, text) do
    raw = %{
      "oracle_id" => type <> text,
      "name" => "Fixture",
      "type_line" => type,
      "layout" => "normal",
      "mana_cost" => "{0}",
      "oracle_text" => text
    }

    raw =
      if type == "Creature", do: Map.merge(raw, %{"power" => "2", "toughness" => "2"}), else: raw

    card = CardLoader.parse_card(raw, lib)
    assert card.supported?, inspect({text, card.unsupported_reason})
    %{card_def: card}
  end

  defp afterlife(lib, n), do: fixture(lib, "Creature", "Afterlife #{n}")

  defp start(lib, spells, a, b \\ %{}) do
    hand = Enum.map(spells, &fixture(lib, "Instant", &1))

    assert {:ok, state, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b],
               step: :precombat_main,
               players: %{a: Map.put(a, :hand, hand), b: b}
             })

    state
  end

  defp cast(s, target \\ nil) do
    [spell | _] = s.zones[{:hand, :a}]
    result = checked_action(s, :a, {:cast_spell, spell})

    result =
      if target do
        assert {:awaiting_input, :a, %{kind: :choose_targets}, s, _} = result
        checked_action(s, :a, {:respond, [{:object, target}]})
      else
        result
      end

    assert {:ok, s, _} = result
    s
  end

  defp priority(s) do
    assert {:ok, s, _} = checked_action(s, :a, :pass_priority)
    checked_action(s, :b, :pass_priority)
  end

  defp resolve(s) do
    assert {:ok, s, events} = priority(s)
    {s, events}
  end

  defp check_spirits(s, pid, n) do
    {next, events} = resolve(s)
    created = Enum.filter(events, &is_struct(&1, Events.CreateToken))
    assert Enum.all?(created, &(&1.controller_id == pid))
    assert Enum.sum_by(created, & &1.amount) == n
    ids = next.zones.battlefield -- s.zones.battlefield
    assert length(Enum.uniq(ids)) == n
    assert Enum.sort(ids) == Enum.sort(Enum.flat_map(created, & &1.object_ids))
    assert length(Enum.uniq_by(ids, &next.objects[&1].entity_id)) == n

    for id <- ids do
      assert %{kind: :token, owner_id: ^pid, tapped?: false} = next.objects[id]
      chars = Characteristics.get!(next, id)
      assert chars.controller_id == pid
      assert chars.name == "Spirit Token"
      assert {chars.power, chars.toughness} == {1, 1}
      assert chars.types == [:creature]
      assert chars.subtypes == ["Spirit"]
      assert Enum.sort(chars.colors) == [:black, :white]
      assert chars.keywords == MapSet.new([:flying])
    end

    next
  end

  test "former controller gets the untargeted trigger even after the card leaves its owner's graveyard",
       %{lib: lib} do
    for n <- 1..3 do
      source = Map.put(afterlife(lib, n), :label, :host)

      aura =
        fixture(lib, "Enchantment — Aura", "Enchant creature\nYou control enchanted creature.")
        |> Map.put(:attached_to_label, :host)

      s =
        start(
          lib,
          [
            "Destroy target creature.",
            "Exile target card from a graveyard.",
            "Destroy target creature."
          ],
          %{battlefield: [source]},
          %{battlefield: [aura]}
        )

      [host, _] = s.zones.battlefield
      assert Characteristics.get!(s, host).controller_id == :b
      entity = s.objects[host].entity_id
      {s, events} = s |> cast(host) |> resolve()
      assert s.zones.battlefield == []
      assert [trigger] = s.zones.stack
      queued = single_event!(events, Events.TriggerQueued)
      assert {queued.controller_id, queued.source_entity_id} == {:b, entity}
      stacked = single_event!(events, Events.TriggerStacked)
      assert {stacked.trigger_id, stacked.stack_object_id} == {queued.trigger_id, trigger}
      refute Enum.any?(events, &is_struct(&1, Events.CreateToken))
      assert [card] = Enum.filter(s.zones[{:graveyard, :a}], &(s.objects[&1].entity_id == entity))
      {s, _} = s |> cast(card) |> resolve()
      assert [exiled] = s.zones.exile
      assert s.objects[exiled].entity_id == entity
      assert s.zones.stack == [trigger]
      s = check_spirits(s, :b, n)
      assert s.zones.stack == []
      [spirit | rest] = s.zones.battlefield
      {s, _} = s |> cast(spirit) |> resolve()
      assert s.zones.battlefield == rest
      assert s.zones.stack == []
    end
  end

  test "a noncreature permanent also triggers and the trigger can be countered", %{lib: lib} do
    permanent = fixture(lib, "Enchantment", "Afterlife 2")

    s =
      start(lib, ["Destroy target enchantment.", "Counter target triggered ability."], %{
        battlefield: [permanent]
      })

    {s, _} = s |> cast(hd(s.zones.battlefield)) |> resolve()
    assert [trigger] = s.zones.stack
    {s, events} = s |> cast(trigger) |> resolve()
    assert s.zones.stack == []
    assert s.zones.battlefield == []
    refute Enum.any?(events, &is_struct(&1, Events.CreateToken))
  end

  test "other deaths, milling and exile do not trigger", %{lib: lib} do
    source = afterlife(lib, 2)

    s =
      start(lib, ["Destroy target creature.", "Mill one card.", "Exile target creature."], %{
        battlefield: [source, fixture(lib, "Creature", "Flying")],
        library: [source]
      })

    [host, other] = s.zones.battlefield
    {s, _} = s |> cast(other) |> resolve()
    assert s.zones.stack == []
    assert s.zones.battlefield == [host]
    {s, _} = s |> cast() |> resolve()
    assert s.zones[{:library, :a}] == []
    assert s.zones.stack == []
    assert s.zones.battlefield == [host]
    {s, _} = s |> cast(host) |> resolve()
    assert [_] = s.zones.exile
    assert s.zones.stack == []
    assert s.zones.battlefield == []
  end

  test "simultaneous deaths resolve in reverse APNAP order", %{lib: lib} do
    for a <- 1..3, b <- 1..3 do
      s =
        start(lib, ["Destroy all creatures."], %{battlefield: [afterlife(lib, a)]}, %{
          battlefield: [afterlife(lib, b)]
        })

      {s, events} = s |> cast() |> resolve()
      assert s.zones.battlefield == []
      assert length(s.zones.stack) == 2
      assert for(%Events.TriggerStacked{controller_id: p} <- events, do: p) == [:a, :b]
      s = check_spirits(s, :b, b)
      assert length(s.zones.stack) == 1
      s = check_spirits(s, :a, a)
      assert length(s.zones.battlefield) == a + b
      assert s.zones.stack == []
    end
  end

  test "each instance stacks separately, including identical instances", %{lib: lib} do
    for n <- [1, 2], first <- [1, 2] do
      source = fixture(lib, "Creature", "Afterlife 1\nAfterlife #{n}")
      s = start(lib, ["Destroy target creature."], %{battlefield: [source]})

      assert {:awaiting_input, :a, %{kind: :order_triggers, options: options}, s, _} =
               s |> cast(hd(s.zones.battlefield)) |> priority()

      assert [t1, t2] = Enum.sort_by(options.triggers, & &1.line)
      assert {t1.line, t2.line} == {1, 2}
      assert {:error, :invalid_trigger_order} = checked_action(s, :a, {:respond, [t1.id, t1.id]})
      {order, x, y} = if first == 1, do: {[t2.id, t1.id], 1, n}, else: {[t1.id, t2.id], n, 1}
      assert {:ok, s, _} = checked_action(s, :a, {:respond, order})
      assert length(s.zones.stack) == 2
      s = check_spirits(s, :a, x)
      assert length(s.zones.stack) == 1
      s = check_spirits(s, :a, y)
      assert length(s.zones.battlefield) == 1 + n
      assert s.zones.stack == []
    end
  end
end
