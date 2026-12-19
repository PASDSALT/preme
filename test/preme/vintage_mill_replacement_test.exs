defmodule Preme.VintageMillReplacementTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Engine, Events}

  # The person choosing a replacement can stay while an effect's owner
  # leaves. Repeat the departure before and after planning the first card.
  for already_chosen <- [0, 1] do
    test "departing replacement owners during mill with #{already_chosen} choices made" do
      {:ok, s, _} =
        Engine.from_setup(%{
          turn_order: [:a, :b, :c, :d],
          step: :upkeep,
          players: %{
            a: %{graveyard: [entry("Dakmor Salvage")], library: [entry("Forest"), entry("Swamp")]},
            b: %{battlefield: [entry("Leyline of the Void")]},
            c: %{battlefield: [entry("Leyline of the Void")]},
            d: %{battlefield: [entry("Rest in Peace")]}
          }
        })

      [source] = s.zones[{:graveyard, :a}]
      top = s.zones[{:library, :a}]

      draw =
        Enum.reduce(s.turn_order, s, fn pid, cur -> elem(act(cur, pid, :pass_priority), 0) end)

      {first, _} = act(draw, :a, {:respond, draw.pending_prompt.id, {:dredge, source, 2}})
      [one, _, _] = choices(first)
      pending = advance(first, one, unquote(already_chosen))
      old_id = pending.pending_prompt.id
      {two, events} = act(pending, :b, :concede)
      assert [_, _] = choices(two)
      assert two.pending_prompt.id != old_id
      assert {:error, _} = checked_action(two, :a, {:respond, old_id, one.id})
      refute Enum.any?(events, &match?(%Events.MoveZone{reason: :mill}, &1))
      assert two.zones[{:library, :a}] == top

      {done, events} = act(two, :c, :concede)
      assert is_nil(done.pending_prompt)
      assert done.priority_player_id == :a
      assert done.step == :draw
      assert done.zones[{:library, :a}] == []
      assert length(done.zones.exile) == 2
      assert [returned] = done.zones[{:hand, :a}]
      assert done.objects[returned].entity_id == s.objects[source].entity_id
      assert for(%Events.MoveZone{object_id: id, to: :exile} <- events, do: id) == top
      assert for(%Events.MoveZone{reason: :dredge, object_id: id} <- events, do: id) == [source]
    end
  end

  defp choices(s) do
    assert %{kind: :choose_replacement, player_id: :a, options: %{candidates: options}} =
             s.pending_prompt

    options
  end

  defp advance(s, _, 0), do: s
  defp advance(s, one, 1), do: elem(act(s, :a, {:respond, s.pending_prompt.id, one.id}), 0)

  defp act(s, pid, action) do
    case checked_action(s, pid, action) do
      {:ok, next, evs} -> {next, evs}
      {:awaiting_input, _, _, next, evs} -> {next, evs}
      other -> flunk(inspect(other, limit: 5))
    end
  end
end
