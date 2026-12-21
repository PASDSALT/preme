defmodule Preme.VintagePartialRollbackTest do
  use ExUnit.Case, async: true
  alias Preme.{CardDefinition, Engine, IR.Validator}
  alias Preme.Test.{Branch, Vintage}

  defp card(name, opts) do
    %{
      card_def:
        struct!(
          %CardDefinition{
            oracle_id: name,
            name: name,
            layout: "normal",
            supported?: true,
            types: [:artifact]
          },
          opts
        )
    }
  end

  defp rock(name, ops) do
    ability = %{
      id: :make,
      line: 1,
      kind: :activated,
      source_zones: [:battlefield],
      targets: [],
      cost: [:tap],
      effect: {:seq, [{:add_mana, :C, 1} | ops]},
      text: "Make mana"
    }

    assert :ok == Validator.validate_ability(ability)
    card(name, abilities: [ability])
  end

  defp act(state, action) do
    if elem(action, 0) != :respond, do: assert(action in Engine.legal_actions(state, :a))

    case Engine.handle_action(state, :a, action) do
      {:awaiting_input, :a, _, next, _} -> next
      {:ok, next, _} -> next
      other -> flunk(inspect({action, other}, limit: 15))
    end
  end

  defp attempt(a, b) do
    bf = [rock("A", a), rock("B", b), card("Dummy", types: [:creature], power: 1, toughness: 5)]
    hand = [card("Spell", mana_cost: %{generic: 2}, mana_value: 2)]

    {:ok, s, _} =
      Engine.from_setup(%{turn_order: [:a, :b], players: %{a: %{battlefield: bf, hand: hand}}})

    [one, two, creature] = s.zones.battlefield
    [spell] = s.zones[{:hand, :a}]

    p =
      s
      |> act({:cast_spell, spell, %{using: :normal}})
      |> act({:activate_mana_ability, one, :make})
      |> act({:activate_mana_ability, two, :make})

    assert p.players.a.mana_pool.mana[:C] == 2
    assert act(p, {:respond, :cancel}) == s
    r = act(p, {:respond, {:cancel, keep: [two]}})

    control =
      s
      |> act({:cast_spell, spell, %{using: :normal}})
      |> act({:activate_mana_ability, two, :make})
      |> act({:respond, {:cancel, keep: [two]}})

    assert control.phased_out == %{}
    assert control.turn_schedule == s.turn_schedule

    assert control.turn_history.damage_dealt_this_turn == r.turn_history.damage_dealt_this_turn

    assert r.players.a.mana_pool.mana[:C] == 1
    assert r.objects[two].tapped?
    refute r.objects[one].tapped?
    {s, p, r, one, creature}
  end

  test "phase out" do
    {s, p, r, id, _} = attempt([{:phase_out, :self}], [])
    assert Map.has_key?(p.phased_out, id)
    assert Map.keys(r.phased_out) == Map.keys(s.phased_out)
  end

  test "extra combat" do
    {s, p, r, _, _} = attempt([{:add_extra_phase, :combat, :after_current}], [])
    assert p.turn_schedule != s.turn_schedule
    assert r.turn_schedule == s.turn_schedule
  end

  test "shared damage" do
    body = {:objects_in, :battlefield, {:type, :creature}}
    damage = [{:deal_damage_from, body, body, 1}]
    {_, p, r, _, id} = attempt(damage, damage)
    assert p.objects[id].damage_marked == 2
    assert r.objects[id].damage_marked == 1
    assert MapSet.member?(p.turn_history.damage_dealt_this_turn, {id, id})
    assert MapSet.member?(r.turn_history.damage_dealt_this_turn, {id, id})
  end

  test "plain" do
    attempt([], [])
  end

  defp payment(prior?, opts \\ []) do
    creatures = {:objects_in, :battlefield, {:type, :creature}}
    damage = {:deal_damage_from, creatures, creatures, 1}
    combat = {:add_extra_phase, :combat, :after_current}
    phase = {:phase_out, :self}
    gain = {:change_life, :gain, :controller, 1}

    abilities = Keyword.get(opts, :abilities, [])
    effects = [damage | Keyword.get(opts, :side_effects, [combat, gain, phase])]

    bf = [
      rock("A", effects),
      rock("B", effects),
      rock("C", [gain]),
      rock("Prior", [damage, combat, phase]),
      card("Dummy", types: [:creature], power: 1, toughness: 8, abilities: abilities),
      Vintage.entry("Shimmering Grotto")
    ]

    spell = card("Spell", mana_cost: %{generic: 6}, mana_value: 6)

    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        players: %{a: %{battlefield: bf, hand: [spell]}, b: %{}}
      })

    [a, b, c, prior, _, grotto] = s.zones.battlefield
    [spell_id] = s.zones[{:hand, :a}]
    start = Branch.start(s)
    start = if prior?, do: activate(start, [prior]), else: start
    {Branch.act(start, :a, {:cast_spell, spell_id, %{using: :normal}}), [a, b, c], grotto}
  end

  defp activate(branch, ids) do
    Enum.reduce(ids, branch, fn id, b ->
      Branch.act(b, :a, {:activate_mana_ability, id, :make})
    end)
  end

  defp cancel(branch, []), do: Branch.reply(branch, :cancel)
  defp cancel(branch, ids), do: Branch.reply(branch, {:cancel, keep: ids})

  defp compare(actual, expected) do
    for {key, value} <- Map.from_struct(expected.state) do
      assert {key, Map.fetch!(actual.state, key)} == {key, value}
    end
  end

  for prior <- [false, true] do
    test "each order and retained subset matches direct execution, prior effects #{prior}" do
      {paying, ids, _} = payment(unquote(prior))

      for a <- ids, b <- ids -- [a], [c] = ids -- [a, b] do
        paid = activate(paying, [a, b, c])

        for keep <- [[], [a], [b], [c], [a, b], [a, c], [b, c], [a, b, c]] do
          actual = cancel(paid, keep)
          expected = paying |> activate(keep) |> cancel(keep)
          compare(actual, expected)
          Branch.assert_replay(paid, actual)
        end
      end
    end
  end

  test "outer payment can reverse a shared hit retained by inner cancellation" do
    {paying, [a, b, c], grotto} = payment(false)

    inner =
      paying
      |> Branch.act(:a, {:activate_mana_ability, grotto, {:line, 2}})
      |> activate([a, b, c])

    outer = cancel(inner, [b, c])
    assert outer.state.pending_prompt.kind == :pay_mana

    for keep <- [[b], [c], [b, c]] do
      actual = cancel(outer, keep)
      expected = paying |> activate(keep) |> cancel(keep)
      # The extra Grotto payment consumes exactly one prompt ID.
      expected = update_in(expected.state.counters.next_prompt_id, &(&1 + 1))
      compare(actual, expected)
      Branch.assert_replay(inner, actual)
      Branch.assert_replay(outer, actual)
    end
  end

  test "reversing the last retained hit also removes deathtouch" do
    ability = %{id: {:line, 2}, line: 2, kind: :keyword, keywords: [:deathtouch]}
    {paying, [a, b, c], grotto} = payment(false, abilities: [ability], side_effects: [])

    inner =
      paying
      |> Branch.act(:a, {:activate_mana_ability, grotto, {:line, 2}})
      |> activate([a, b, c])

    outer = cancel(inner, [b, c])
    [id] = for {id, obj} <- outer.state.objects, obj.damage_marked == 1, do: id
    assert outer.state.objects[id].damaged_by_deathtouch?
    result = cancel(outer, [c])
    Branch.assert_replay(outer, result)
    assert %{damage_marked: 0, damaged_by_deathtouch?: false} = result.state.objects[id]
  end

  test "indirect phasing cancels the attachment's return but keeps the other activation" do
    %{card_def: host} = rock("Host", [{:phase_out, :self}])

    host = %{
      label: :host,
      card_def: %{host | types: [:artifact, :creature], power: 1, toughness: 2}
    }

    equip = card("Gear", subtypes: ["Equipment"]) |> Map.put(:attached_to_label, :host)
    other = rock("Other", [{:phase_out, :self}])
    spell = card("Spell", mana_cost: %{generic: 3}, mana_value: 3)

    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        players: %{a: %{battlefield: [host, equip, other], hand: [spell]}, b: %{}}
      })

    [a, gear, b] = state.zones.battlefield
    [id] = state.zones[{:hand, :a}]
    paying = Branch.act(Branch.start(state), :a, {:cast_spell, id})
    both = activate(paying, [a, b])
    assert Map.has_key?(both.state.phased_out, gear)
    result = cancel(both, [b])
    compare(result, paying |> activate([b]) |> cancel([b]))
    assert result.state.objects[gear].attached_to == a
    assert Map.keys(result.state.phased_out) == [b]
    Branch.assert_replay(both, result)
  end

  test "damage to the same victim from a different source does not preserve the first pair" do
    creatures = {:objects_in, :battlefield, {:type, :creature}}
    damage = [{:deal_damage_from, :self, creatures, 1}]
    {_, _, out, first, id} = attempt(damage, damage)
    refute MapSet.member?(out.turn_history.damage_dealt_this_turn, {first, id})
    assert MapSet.size(out.turn_history.damage_dealt_this_turn) == 1
  end
end
