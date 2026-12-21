defmodule Preme.Review.Undo40 do
  use ExUnit.Case
  alias Preme.{CardDefinition, Engine, IR.Validator}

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

    if b != [],
      do:
        assert(MapSet.member?(control.turn_history.damage_dealt_this_turn, {creature, creature}))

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
end
