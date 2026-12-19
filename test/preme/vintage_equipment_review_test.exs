defmodule Preme.VintageEquipmentReviewTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{CardLoader, Characteristics, Engine, Events, GameState, Templates}

  @germ "Living weapon"
  @rebel "For Mirrodin!"

  setup_all do
    lib = Templates.load!()

    {:ok,
     lib: lib,
     counter: fixture(lib, "Instant", "Counter target triggered ability."),
     bounce: fixture(lib, "Instant", Preme.TestText.line!(:bounce_artifact)),
     steal: fixture(lib, "Instant", Preme.TestText.line!(:steal_untap))}
  end

  # Free spells and combined keywords isolate the printed rules.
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
      if type =~ "Creature", do: Map.merge(raw, %{"power" => "2", "toughness" => "2"}), else: raw

    card = CardLoader.parse_card(raw, lib)
    assert card.supported?, inspect({text, card.unsupported_reason})
    %{card_def: card}
  end

  defp gear(lib, word, path) do
    type = if path == :creature, do: "Artifact Creature — Equipment", else: "Artifact — Equipment"
    fixture(lib, type, "#{word}\nFlash\nEquipped creature gets +1/+1.")
  end

  defp other(:a), do: :b
  defp other(:b), do: :a

  defp pass(s, player) do
    assert {:ok, next, _} = checked_action(s, player, :pass_priority)
    next
  end

  defp resolve(s) do
    p = s.priority_player_id
    checked_action(pass(s, p), other(p), :pass_priority)
  end

  defp season(true), do: [entry("Doubling Season")]
  defp season(false), do: []

  defp start(c, word, p, doubler, path) do
    source = gear(c.lib, word, path)
    q = other(p)

    response =
      case path do
        :bounce -> [c.bounce]
        :steal -> [c.steal]
        :counter -> [c.counter]
        _ -> []
      end

    assert {:ok, s, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b],
               active_player_id: p,
               step: :precombat_main,
               players: %{
                 p => %{
                   hand: [source],
                   battlefield: [source, entry("Grizzly Bears") | season(p == doubler)]
                 },
                 q => %{hand: response, battlefield: season(q == doubler)}
               }
             })

    s
  end

  defp cast(s, p) do
    [spell] = s.zones[{:hand, p}]
    assert {:ok, s, _} = checked_action(s, p, {:cast_spell, spell})
    resolve(s)
  end

  defp arrived(s, p) do
    assert {:ok, ready, events} = cast(s, p)
    assert [source] = ready.zones.battlefield -- s.zones.battlefield
    assert [tid | rest] = ready.zones.stack
    assert rest == s.zones.stack

    assert %Events.TriggerStacked{
             source_object_id: ^source,
             controller_id: ^p,
             stack_object_id: ^tid
           } =
             single_event!(events, Events.TriggerStacked)

    assert is_nil(ready.objects[source].attached_to)
    no_creation(events)
    {ready, source, tid}
  end

  defp no_creation(events) do
    refute Enum.any?(events, &is_struct(&1, Events.CreateToken))
    refute Enum.any?(events, &is_struct(&1, Events.AttachPermanent))
  end

  defp respond(s, _, _, path) when path in [:leave, :creature], do: s

  defp respond(s, p, source, path) do
    q = other(p)
    [spell] = s.zones[{:hand, q}]
    [trigger] = s.zones.stack
    target = if path == :counter, do: trigger, else: source

    assert {:awaiting_input, ^q, %{kind: :choose_targets}, s, _} =
             checked_action(pass(s, p), q, {:cast_spell, spell})

    assert {:ok, s, _} = checked_action(s, q, {:respond, [{:object, target}]})
    assert {:ok, s, events} = resolve(s)
    no_creation(events)
    s
  end

  defp token(@germ), do: {"Phyrexian Germ Token", ["Phyrexian", "Germ"], [:black], 0}
  defp token(@rebel), do: {"Rebel Token", ["Rebel"], [:red], 2}

  defp created(events, word, p, n) do
    {name, types, colors, size} = token(word)
    creation = Enum.filter(events, &is_struct(&1, Events.CreateToken))
    assert Enum.sum_by(creation, & &1.amount) == n

    for ev <- creation do
      assert ev.controller_id == p
      assert ev.token_def.name == name
      assert ev.token_def.types == [:creature]
      assert ev.token_def.subtypes == types
      assert ev.token_def.colors == colors
      assert {ev.token_def.power, ev.token_def.toughness} == {size, size}
      assert length(ev.object_ids) == ev.amount
    end

    ids = Enum.flat_map(creation, & &1.object_ids)
    assert length(Enum.uniq(ids)) == n
    ids
  end

  # CR 301.5c. The Equipment controller chooses the host. Token creation
  # has taken place, but the 0/0 tokens cannot die during resolution.
  defp choose(s, word, p, controller, gear) do
    assert {:awaiting_input, ^controller, %{kind: :choose_objects, options: opts}, pending,
            events} = resolve(s)

    assert [first, _] = ids = created(events, word, p, 2)
    assert %{min: 1, max: 1, reason: :choose_attach_host, candidates: offered} = opts
    assert Enum.sort(offered) == Enum.sort(ids)
    assert Enum.sort(pending.zones.battlefield -- s.zones.battlefield) == Enum.sort(ids)
    assert is_nil(pending.objects[gear].attached_to)
    refute Enum.any?(events, &is_struct(&1, Events.AttachPermanent))
    assert {:ok, saved} = GameState.from_binary(GameState.to_binary(pending))
    bear = Enum.find(s.zones.battlefield, &(s.objects[&1].base.name == "Grizzly Bears"))
    assert bear
    assert {:error, _} = checked_action(saved, other(controller), {:respond, [first]})

    for selection <- [[], [bear], ids, [first, first]] do
      assert {:error, :invalid_choose_objects} =
               checked_action(saved, controller, {:respond, selection})
    end

    for id <- ids do
      assert {:ok, done, more} = checked_action(saved, controller, {:respond, [id]})
      {done, events ++ more, id}
    end
  end

  defp outcomes(s, word, p, path, gear, n) do
    legal = path in [:leave, :steal]
    controller = if path == :steal, do: other(p), else: p
    if path != :bounce, do: assert(Characteristics.get!(s, gear).controller_id == controller)

    if legal and n == 2 do
      choose(s, word, p, controller, gear)
    else
      assert {:ok, done, events} = resolve(s)
      ids = created(events, word, p, n)
      [{done, events, if(legal, do: hd(ids))}]
    end
  end

  defp attachment(state, events, source, nil) do
    refute Enum.any?(events, &is_struct(&1, Events.AttachPermanent))
    if source in state.zones.battlefield, do: assert(is_nil(state.objects[source].attached_to))
  end

  defp attachment(state, events, source, id) do
    assert %Events.AttachPermanent{object_id: ^source, target_id: ^id} =
             single_event!(events, Events.AttachPermanent)

    assert state.objects[source].attached_to == id

    assert Enum.find_index(events, &is_struct(&1, Events.CreateToken)) <
             Enum.find_index(events, &is_struct(&1, Events.AttachPermanent))
  end

  defp survivors(state, word, p, ids, chosen, events) do
    {_, _, _, size} = token(word)
    dead = if word == @germ, do: ids -- [chosen], else: []

    moves =
      for %Events.MoveZone{object_id: id, from: :battlefield, to: {:graveyard, ^p}} <- events,
          do: id

    assert Enum.sort(moves) == Enum.sort(dead)
    survivors = ids -- dead

    assert Enum.sort(for id <- state.zones.battlefield, state.objects[id].kind == :token, do: id) ==
             Enum.sort(survivors)

    for id <- survivors do
      assert %{owner_id: ^p, tapped?: false} = state.objects[id]
      chars = Characteristics.get!(state, id)
      assert chars.controller_id == p
      expected = size + if(id == chosen, do: 1, else: 0)
      assert {chars.power, chars.toughness} == {expected, expected}
    end
  end

  for word <- [@germ, @rebel], path <- [:leave, :steal, :bounce, :counter, :creature] do
    test "#{word} with response #{path} in both seats and all three doubler positions", c do
      for p <- [:a, :b], doubler <- [:a, :b, nil] do
        run_history(c, unquote(word), p, doubler, unquote(path))
      end
    end
  end

  defp run_history(c, word, p, doubler, path) do
    s = start(c, word, p, doubler, path)
    {s, source, tid} = arrived(s, p)
    s = respond(s, p, source, path)

    if path == :counter do
      assert s.zones.stack == []
      assert is_nil(s.objects[source].attached_to)
    else
      n = if doubler == p, do: 2, else: 1

      for {done, events, chosen} <- outcomes(s, word, p, path, source, n) do
        assert done.zones.stack == []

        assert %Events.ResolveAbility{object_id: ^tid, fizzled?: false} =
                 single_event!(events, Events.ResolveAbility)

        ids = created(events, word, p, n)
        attachment(done, events, source, chosen)
        survivors(done, word, p, ids, chosen, events)
      end
    end
  end

  test "a recast flash Equipment keeps its own host when the old trigger resolves", c do
    for word <- [@germ, @rebel] do
      {s, source, tid} = c |> start(word, :a, nil, :bounce) |> arrived(:a)
      entity = s.objects[source].entity_id
      {s, new, _} = s |> respond(:a, source, :bounce) |> arrived(:a)
      assert s.objects[new].entity_id == entity
      refute new == source
      assert {:ok, s, events} = resolve(s)
      assert [host] = created(events, word, :a, 1)
      attachment(s, events, new, host)
      assert s.zones.stack == [tid]
      assert {:ok, s, events} = resolve(s)
      assert [second] = created(events, word, :a, 1)
      attachment(s, events, source, nil)
      assert s.objects[new].attached_to == host
      survivors(s, word, :a, [host, second], host, events)
    end
  end

  test "each instance moves the same Equipment onto its own freshly created token", c do
    s = start(c, "#{@germ}\n#{@rebel}", :a, nil, :leave)
    assert {:awaiting_input, :a, %{kind: :order_triggers}, pending, events} = cast(s, :a)
    assert [source] = pending.zones.battlefield -- s.zones.battlefield

    assert [{1, germ}, {2, rebel}] =
             Enum.sort(
               for %Events.TriggerQueued{source_object_id: ^source, line: line, trigger_id: tid} <-
                     events,
                   do: {line, tid}
             )

    for {order, first, last} <- [{[germ, rebel], @rebel, @germ}, {[rebel, germ], @germ, @rebel}] do
      assert {:ok, s, _} = checked_action(pending, :a, {:respond, order})
      assert {:ok, s, events} = resolve(s)
      assert [before] = created(events, first, :a, 1)
      attachment(s, events, source, before)
      assert {:ok, s, events} = resolve(s)
      assert [after_id] = created(events, last, :a, 1)
      attachment(s, events, source, after_id)
      assert s.zones.stack == []
      assert before in s.zones.battlefield == (first == @rebel)
      assert after_id in s.zones.battlefield
    end
  end
end
