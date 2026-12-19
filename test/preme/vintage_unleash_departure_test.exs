defmodule Preme.VintageUnleashDepartureTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Engine, Events, Projection}

  defp act(s, pid, action) do
    case checked_action(s, pid, action) do
      {:ok, out, ev} -> {out, ev}
      {:awaiting_input, _, _, out, ev} -> {out, ev}
      result -> flunk(inspect(result, limit: 10))
    end
  end

  defp answer(s, id, take), do: act(s, :a, {:respond, id, take})

  defp decision(s) do
    assert %{
             kind: :confirm_may,
             player_id: :a,
             id: prompt,
             options: %{source_object_id: oid, source_name: "Rakdos Cackler"}
           } =
             Projection.for_player(s, :a).pending_prompt

    assert is_integer(oid)
    assert oid in s.zones[{:graveyard, s.objects[oid].owner_id}]
    {prompt, oid}
  end

  setup do
    rise = %{card("Rise of the Dark Realms") | mana_cost: %{}, mana_value: 0}
    yard = %{graveyard: [entry("Rakdos Cackler")]}

    assert {:ok, s, _} =
             Engine.from_setup(%{
               step: :precombat_main,
               turn_order: [:a, :b, :c, :d],
               players: %{a: %{hand: [%{card_def: rise}]}, b: yard, c: yard, d: %{}}
             })

    [card] = s.zones[{:hand, :a}]
    {stack, _} = act(s, :a, {:cast_spell, card})

    first =
      Enum.reduce(s.turn_order, stack, fn pid, cur -> elem(act(cur, pid, :pass_priority), 0) end)

    {p, x} = decision(first)
    {second, _} = answer(first, p, true)
    {q, y} = decision(second)
    assert x != y
    assert p != q
    left = first.objects[x].owner_id
    right = first.objects[y].owner_id
    assert Enum.sort([left, right]) == [:b, :c]
    %{first: first, second: second, p: p, q: q, x: x, y: y, left: left, right: right}
  end

  defp entrants(s, events, expected) do
    assert is_nil(s.pending_prompt)
    assert s.zones.stack == []
    moves = for %Events.MoveZone{to: :battlefield} = move <- events, do: move
    assert Enum.sort(Enum.map(moves, & &1.object_id)) == Enum.sort(Map.keys(expected))
    assert Enum.sort(Enum.map(moves, & &1.new_object_id)) == Enum.sort(s.zones.battlefield)

    for move <- moves do
      {owner, counters} = Map.fetch!(expected, move.object_id)

      assert %{owner_id: ^owner, controller_id: :a, counters: ^counters} =
               s.objects[move.new_object_id]
    end
  end

  test "when the pending creature leaves, only its sibling has a live Unleash question", c do
    {next, _} = act(c.first, c.left, :concede)
    {p, oid} = decision(next)
    assert oid == c.y
    refute p == c.p
    assert {:error, _} = checked_action(next, :a, {:respond, c.p, true})
    {done, events} = answer(next, p, false)
    entrants(done, events, %{c.y => {c.right, %{}}})
  end

  test "losing the last pending creature commits the earlier counter exactly once", c do
    {done, events} = act(c.second, c.right, :concede)
    entrants(done, events, %{c.x => {c.left, %{"+1/+1" => 1}}})
  end

  test "a later creature leaving before its turn to choose does not invalidate the first choice",
       c do
    {kept, _} = act(c.first, c.right, :concede)
    assert decision(kept) == {c.p, c.x}
    {done, events} = answer(kept, c.p, true)
    entrants(done, events, %{c.x => {c.left, %{"+1/+1" => 1}}})
  end

  test "the unchanged choice survives the other owner's or a bystander's concession", c do
    for pid <- [c.left, :d] do
      {kept, _} = act(c.second, pid, :concede)
      assert decision(kept) == {c.q, c.y}
      {done, events} = answer(kept, c.q, false)
      expected = %{c.y => {c.right, %{}}}

      expected =
        if pid == :d, do: Map.put(expected, c.x, {c.left, %{"+1/+1" => 1}}), else: expected

      entrants(done, events, expected)
    end
  end
end
