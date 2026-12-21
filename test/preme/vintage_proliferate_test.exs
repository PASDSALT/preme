defmodule Preme.VintageProliferateTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  import Preme.Test.CopyCost, only: [act: 2, reply: 2, passes: 1]
  alias Preme.{Engine, Playtest.Policy.Heuristic, Projection}

  defp board do
    spell = %{card_def: %{card("Contentious Plan") | mana_cost: %{}, mana_value: 0}}
    cub = Map.put(entry("Bear Cub"), :counters, %{"+1/+1" => 2, "stun" => 1})
    land = Map.put(entry("Island"), :counters, %{"charge" => 3})

    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        step: :precombat_main,
        players: %{
          a: %{hand: [spell], library: [entry("Forest")], battlefield: [land]},
          b: %{battlefield: [cub, entry("Hill Giant")]}
        }
      })

    s = put_in(s.players.b.counters, %{"poison" => 2, "energy" => 1})
    [id] = s.zones[{:hand, :a}]
    [l, c, g] = s.zones.battlefield
    {s |> act({:cast_spell, id}) |> passes(), l, c, g}
  end

  for mask <- 0..7 do
    test "proliferate subset #{mask} adds one of each kind and resumes the spell" do
      {s, l, c, _} = board()
      refs = [{:object, l}, {:object, c}, {:player, :b}]
      assert s.pending_prompt.kind == :proliferate
      assert MapSet.new(s.pending_prompt.options.candidates) == MapSet.new(refs)

      chosen =
        for {ref, i} <- Enum.with_index(refs),
            Bitwise.band(unquote(mask), Bitwise.bsl(1, i)) != 0,
            do: ref

      out = reply(s, chosen)

      for {ref, original, updated} <- [
            {{:object, l}, s.objects[l], out.objects[l]},
            {{:object, c}, s.objects[c], out.objects[c]},
            {{:player, :b}, s.players.b, out.players.b}
          ] do
        extra = if ref in chosen, do: 1, else: 0
        assert updated.counters == Map.new(original.counters, fn {k, n} -> {k, n + extra} end)
      end

      assert [_] = out.zones[{:hand, :a}]
    end
  end

  test "invalid selections fail before adding counters" do
    {s, _, c, g} = board()

    for bad <- [[{:player, :a}], [{:object, g}], [{:object, c}, {:object, c}], [c], :all] do
      assert {:error, _} = checked_action(s, :a, {:respond, bad})
    end
  end

  test "projected first choice is legal" do
    {s, _, _, _} = board()
    view = Projection.for_player(s, :a)
    {answer, _} = Heuristic.default_prompt_answer(view, view.pending_prompt, %{})
    assert [_] = answer
    assert {:ok, _, _} = checked_action(s, :a, {:respond, answer})
  end
end
