defmodule Preme.VintageUmbraArmorReviewTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{CardLoader, Characteristics, Engine, Events, GameState, Projection, Templates}
  alias Preme.Oracle.PlainDataCheck

  setup_all do
    lib = Templates.load!()

    body = fn text ->
      card(lib, "Creature — Scout", text, %{"power" => "2", "toughness" => "2"})
    end

    spell = fn text -> card(lib, "Instant", text) end
    aura = fn text -> card(lib, "Enchantment — Aura", text) end

    {:ok,
     host: body.(""),
     durable: body.("Indestructible"),
     fang: body.("Deathtouch"),
     armor: aura.("Enchant creature\nUmbra armor"),
     eternal: aura.("Enchant creature\nUmbra armor\nIndestructible"),
     outer: aura.("Enchant permanent\nUmbra armor"),
     plain: aura.("Enchant creature"),
     rip: graveyard_redirect(lib),
     wipe: spell.("Destroy all nonland permanents."),
     sweep: spell.("Destroy all creatures."),
     kill: spell.("Destroy target permanent."),
     bury: creature_test_spell({:destroy, {:slot, :t1}, %{cant_be_regenerated?: true}}),
     shield: spell.("Regenerate target permanent."),
     ping: spell.("Ray deals 1 damage to target creature."),
     touch: spell.("Deathtouch\nRay deals 1 damage to target creature."),
     steal: spell.("Gain control of target creature. Untap it."),
     shrink: stat_test_spell(-2),
     exile: spell.("Exile target creature."),
     bounce: creature_test_spell({:move_zone, {:slot, :t1}, :hand, %{}}),
     edict: spell.("Target player sacrifices a creature.")}
  end

  # Exercise the replacement ordering directly, independent of card wording.
  defp graveyard_redirect(lib) do
    %{card_def: base} = card(lib, "Enchantment", "")

    redirect = %{
      id: {:line, 1},
      line: 1,
      text: "Test graveyard redirect",
      kind: :replacement,
      source_zones: [:battlefield],
      pattern: {:zone_move, %{from: :any, to: :graveyard, object: {:or, [:card, :token]}}},
      modification: {:redirect, :exile}
    }

    %{card_def: %{base | abilities: [redirect]}}
  end

  defp card(lib, type, text, attrs \\ %{}) do
    raw = %{
      "name" => if(type == "Instant", do: "Ray", else: type),
      "type_line" => type,
      "oracle_id" => type <> text,
      "layout" => "normal",
      "mana_cost" => "{0}",
      "oracle_text" => text
    }

    parsed = CardLoader.parse_card(Map.merge(raw, attrs), lib)
    assert parsed.supported?, inspect({text, parsed.unsupported_reason})
    %{card_def: parsed}
  end

  defp on(aura, label \\ "host"), do: Map.put(aura, :attached_to_label, label)
  defp host(body), do: Map.put(body, :label, "host")

  defp game(hand, b, c, a \\ [], step \\ :precombat_main) do
    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b, :c],
        step: step,
        players: %{a: %{battlefield: a, hand: hand}, b: %{battlefield: b}, c: %{battlefield: c}}
      })

    {s, s.zones.battlefield}
  end

  defp act(s, pid, action) do
    case checked_action(s, pid, action) do
      {:ok, next, evs} -> {next, evs}
      {:awaiting_input, _, _, next, evs} -> {next, evs}
      other -> flunk(inspect({s.step, pid, action, other}, limit: 10))
    end
  end

  defp pass(s) do
    live = Enum.reject(s.turn_order, &s.players[&1].lost?)

    Enum.reduce(live, {s, []}, fn _, {current, events} ->
      assert is_nil(current.pending_prompt)
      {next, evs} = act(current, current.priority_player_id, :pass_priority)
      {next, events ++ evs}
    end)
  end

  defp cast(s, target) do
    [spell | _] = s.zones[{:hand, :a}]
    {choose, _} = act(s, :a, {:cast_spell, spell})
    assert %{kind: :choose_targets} = choose.pending_prompt

    {top, _} =
      act(choose, :a, {:respond, [if(target == :b, do: {:player, :b}, else: {:object, target})]})

    pass(top)
  end

  defp choose(s, pid) do
    assert %{kind: :choose_replacement, player_id: ^pid, options: %{candidates: [x, y]}} =
             s.pending_prompt

    assert x.id != y.id
    assert {:error, _} = checked_action(s, pid, {:respond, :missing})
    assert {:ok, saved} = GameState.from_binary(GameState.to_binary(s))
    assert saved.pending_prompt == s.pending_prompt
    {saved, [x, y]}
  end

  defp destroyed(evs, expected) do
    assert for(%Events.DestroyPermanent{object_id: oid} <- evs, do: oid) == expected
  end

  defp moved(before, after_state, id, destination) do
    entity = before.objects[id].entity_id

    assert [new_id] =
             Enum.filter(
               after_state.zones[destination],
               &(after_state.objects[&1].entity_id == entity)
             )

    assert new_id != id
    refute id in after_state.zones.battlefield
  end

  # CR 701.8b, 704.5g–h, 702.89a. A 2/2 takes 0 or 1 damage first.
  # The next event either leaves damage marked, destroys it or costs one chosen Aura.
  defp model(marked, attack, armor) do
    damage = marked + if(attack in [:ping, :touch], do: 1, else: 0)

    cond do
      attack == :ping and damage < 2 -> [{nil, damage}]
      armor == [] -> [{:host, nil}]
      true -> Enum.map(armor, &{&1, 0})
    end
  end

  for attack <- [:ping, :touch, :kill, :bury] do
    test "a 2/2 facing #{attack} matches every starting damage and armor choice", c do
      attack = unquote(attack)

      for marked <- 0..1, count <- 0..2 do
        spells = List.duplicate(c.ping, marked) ++ [c[attack]]

        {s, [body, idle | armor]} =
          game(spells, [host(c.host), c.host], List.duplicate(on(c.armor), count))

        {start, _} = if marked == 1, do: cast(s, body), else: {s, []}
        assert start.objects[body].damage_marked == marked
        {pending, early} = cast(start, body)
        choices = model(marked, attack, armor)

        results =
          if length(choices) == 2 do
            {saved, candidates} = choose(pending, :b)
            assert {:error, _} = checked_action(saved, :c, {:respond, hd(candidates).id})
            assert Enum.sort(Enum.map(candidates, & &1.source_object_id)) == Enum.sort(armor)

            view = Projection.for_player(saved, :b)
            assert :ok == PlainDataCheck.check_projection(view, :b)

            assert view.pending_prompt.options.candidates ==
                     Enum.map(candidates, &Map.delete(&1, :source_entity_id))

            for candidate <- candidates, into: %{} do
              {out, late} = act(saved, :b, {:respond, candidate.id})
              {candidate.source_object_id, {out, early ++ late}}
            end
          else
            [{id, _}] = choices
            %{id => {pending, early}}
          end

        for {id, damage} <- choices do
          {out, evs} = Map.fetch!(results, id)
          assert is_nil(out.pending_prompt)
          assert out.zones.stack == []
          refute Enum.any?(evs, &is_struct(&1, Events.RegeneratePermanent))
          assert idle in out.zones.battlefield
          assert out.objects[idle].damage_marked == 0

          if id == :host do
            destroyed(evs, [body])
            moved(s, out, body, {:graveyard, :b})
          else
            assert body in out.zones.battlefield
            assert out.objects[body].damage_marked == damage
            refute out.objects[body].tapped?
            destroyed(evs, List.wrap(id))
            if id, do: moved(s, out, id, {:graveyard, :c})
            for other <- armor -- [id], do: assert(out.objects[other].attached_to == body)
          end
        end
      end
    end
  end

  test "the affected permanent's new controller orders same-name armor", c do
    {s, [body, first, second]} =
      game([c.steal, c.kill, c.kill, c.kill], [host(c.host)], [on(c.armor), on(c.armor)])

    {stolen, _} = cast(s, body)
    assert Characteristics.get!(stolen, body).controller_id == :a
    {pending, _} = cast(stolen, body)
    {saved, choices} = choose(pending, :a)

    for pick <- choices do
      assert {:error, _} = checked_action(saved, :b, {:respond, pick.id})
      {one, evs} = act(saved, :a, {:respond, pick.id})
      destroyed(evs, [pick.source_object_id])
      {two, evs} = cast(one, body)
      destroyed(evs, [first, second] -- [pick.source_object_id])
      assert two.zones.battlefield == [body]
      {three, evs} = cast(two, body)
      destroyed(evs, [body])
      moved(s, three, body, {:graveyard, :b})
    end
  end

  test "regeneration competes once and the unchosen effect remains available", c do
    {s, [body, armor]} = game([c.shield, c.kill, c.kill], [host(c.host)], [on(c.armor)])
    {shielded, _} = cast(s, body)
    {pending, _} = cast(shielded, body)
    {saved, candidates} = choose(pending, :b)
    assert Enum.count(candidates, &(&1.source_object_id == armor)) == 1

    for pick <- candidates do
      armor_first = pick.source_object_id == armor
      {first, evs} = act(saved, :b, {:respond, pick.id})
      assert first.objects[body].tapped? == not armor_first
      assert armor in first.zones.battlefield == not armor_first
      {second, later} = cast(first, body)
      assert second.zones.battlefield == [body]
      assert second.objects[body].tapped?
      destroyed(evs ++ later, [armor])
      assert %{object_id: ^body} = single_event!(evs ++ later, Events.RegeneratePermanent)
    end
  end

  test "cannot regenerate excludes the host's shield but leaves it for next time", c do
    {s, [body, armor]} = game([c.shield, c.bury, c.kill], [host(c.host)], [on(c.armor)])
    {ready, _} = cast(s, body)
    {protected, evs} = cast(ready, body)
    assert is_nil(protected.pending_prompt)
    destroyed(evs, [armor])
    {out, evs} = cast(protected, body)
    assert %{object_id: ^body} = single_event!(evs, Events.RegeneratePermanent)
    assert out.objects[body].tapped?
  end

  test "the new destruction of the Aura can be regenerated, even under a burial spell", c do
    {s, [body, armor]} = game([c.shield, c.ping, c.bury], [host(c.host)], [on(c.armor)])
    {ready, _} = cast(s, armor)
    {marked, _} = cast(ready, body)
    {out, evs} = cast(marked, body)
    assert %{object_id: ^armor} = single_event!(evs, Events.RegeneratePermanent)
    destroyed(evs, [])
    assert out.objects[armor].tapped?
    assert out.objects[armor].attached_to == body
    refute out.objects[body].tapped?
    assert out.objects[body].damage_marked == 0
  end

  test "nested armor redirects destruction again and clears the original creature", c do
    inner = Map.put(on(c.armor), :label, "inside")

    {s, [body, armor, outer]} =
      game([c.ping, c.kill], [host(c.host), inner], [on(c.outer, "inside")])

    {marked, _} = cast(s, body)
    {out, evs} = cast(marked, body)
    destroyed(evs, [outer])
    moved(s, out, outer, {:graveyard, :c})
    assert out.objects[body].damage_marked == 0
    assert out.objects[armor].attached_to == body
  end

  test "the new graveyard event is still replaceable", c do
    {s, [_, body, armor]} = game([c.kill], [host(c.host)], [on(c.armor)], [c.rip])
    {out, _} = cast(s, body)
    moved(s, out, armor, :exile)
    assert body in out.zones.battlefield
    assert out.zones[{:graveyard, :c}] == []
  end

  test "an indestructible host retains its damage and all armor", c do
    {s, [body | _]} =
      game([c.ping, c.kill, c.ping], [host(c.durable)], [on(c.armor), on(c.armor)])

    {marked, _} = cast(s, body)
    {saved, evs} = cast(marked, body)
    destroyed(evs, [])
    assert is_nil(saved.pending_prompt)
    assert saved.objects[body].damage_marked == 1
    {out, _} = cast(saved, body)
    assert out.zones.battlefield == s.zones.battlefield
    assert out.objects[body].damage_marked == 2
  end

  test "an indestructible Aura saves twice despite its impossible destruction", c do
    {s, [body, armor]} = game([c.ping, c.kill, c.touch], [host(c.host)], [on(c.eternal)])
    {marked, _} = cast(s, body)
    {first, early} = cast(marked, body)
    assert %{zone: :battlefield, damage_marked: 0} = first.objects[body]
    {out, later} = cast(first, body)
    destroyed(early ++ later, [])
    assert out.objects[body].damage_marked == 0
    assert out.objects[armor].attached_to == body
  end

  test "a nearby armor, a plain Aura and a departed source cannot protect", c do
    {s, [body, idle, plain, armor]} =
      game(
        [c.kill, c.kill],
        [host(c.host), Map.put(c.host, :label, "other"), on(c.plain, "other")],
        [on(c.armor)]
      )

    {out, evs} = cast(s, idle)
    destroyed(evs, [idle])
    moved(s, out, plain, {:graveyard, :b})
    assert out.objects[armor].attached_to == body
    {left, _} = act(out, :c, :concede)
    {done, evs} = cast(left, body)
    destroyed(evs, [body])
    assert done.zones.battlefield == []
  end

  test "zero toughness, sacrifice, exile and bounce never destroy either permanent", c do
    for {spell, zone} <- [
          shrink: {:graveyard, :b},
          edict: {:graveyard, :b},
          exile: :exile,
          bounce: {:hand, :b}
        ] do
      {s, [body, armor]} = game([c[spell]], [host(c.host)], [on(c.armor)])
      {pending, early} = cast(s, if(spell == :edict, do: :b, else: body))

      {out, late} =
        if match?(%{kind: :sacrifice_objects}, pending.pending_prompt),
          do: act(pending, :b, {:respond, [body]}),
          else: {pending, []}

      assert is_nil(out.pending_prompt)
      destroyed(early ++ late, [])
      moved(s, out, body, zone)
      moved(s, out, armor, {:graveyard, :c})
    end
  end

  test "armor saves an untapped blocker and keeps it in combat", c do
    {s, [attacker, body, armor]} =
      game([c.kill], [host(c.host)], [on(c.armor)], [c.fang], :beginning_of_combat)

    {ready, _} = pass(s)
    {attack, _} = act(ready, :a, {:respond, %{attacker => {:player, :b}}})
    {declare, _} = pass(attack)
    {blocked, _} = act(declare, :b, {:respond, %{body => attacker}})
    {saved, evs} = cast(blocked, body)
    destroyed(evs, [armor])
    refute saved.objects[body].tapped?
    assert saved.combat.blockers == blocked.combat.blockers
    {damage, _} = pass(saved)
    refute attacker in damage.zones.battlefield
    refute body in damage.zones.battlefield
  end

  test "a concession during ordering leaves one mandatory choice", c do
    {s, [body, stay, _]} = game([c.kill], [host(c.host), on(c.armor)], [on(c.armor)])
    {pending, _} = cast(s, body)
    {saved, _} = choose(pending, :b)
    {left, evs} = act(saved, :c, :concede)
    assert is_nil(left.pending_prompt)
    destroyed(evs, [stay])
    assert left.zones.battlefield == [body]
  end

  test "losing both armor sources during ordering restores the original destruction", c do
    {s, [body, _, _]} = game([c.kill], [host(c.host)], [on(c.armor), on(c.armor)])
    {pending, _} = cast(s, body)
    {saved, _} = choose(pending, :b)
    {left, evs} = act(saved, :c, :concede)
    assert is_nil(left.pending_prompt)
    destroyed(evs, [body])
    assert left.zones.battlefield == []
  end

  defp mass_destroy(s) do
    [spell] = s.zones[{:hand, :a}]
    {top, _} = act(s, :a, {:cast_spell, spell})
    pass(top)
  end

  test "destroying the Aura and its host simultaneously moves the Aura only once", c do
    {s, [body, armor]} = game([c.wipe], [host(c.host)], [on(c.armor)])
    {out, evs} = mass_destroy(s)
    assert is_nil(out.pending_prompt)
    destroyed(evs, [armor])
    moved(s, out, armor, {:graveyard, :c})
    assert out.zones.battlefield == [body]
  end

  test "controllers choose in APNAP order before either host's armor is destroyed", c do
    second = Map.put(c.host, :label, "other")

    {s, [first_body, second_body | _]} =
      game([c.sweep], [host(c.host)], [
        second,
        on(c.armor),
        on(c.armor),
        on(c.armor, "other"),
        on(c.armor, "other")
      ])

    {pick, early} = mass_destroy(s)
    {saved, [one | _]} = choose(pick, :b)
    {next, more} = act(saved, :b, {:respond, one.id})
    destroyed(early ++ more, [])
    assert next.zones.battlefield == s.zones.battlefield
    {saved, [two | _]} = choose(next, :c)
    {out, last} = act(saved, :c, {:respond, two.id})
    destroyed(last, [one.source_object_id, two.source_object_id])
    assert first_body in out.zones.battlefield
    assert second_body in out.zones.battlefield
  end
end
