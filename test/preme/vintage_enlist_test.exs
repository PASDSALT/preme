defmodule Preme.VintageEnlistTest do
  use ExUnit.Case, async: true

  import Preme.Test.Vintage
  alias Preme.{Characteristics, Engine, Events, Projection}
  alias Preme.Oracle.PlainDataCheck

  for {name, power, toughness} <- [
        {"Argivian Cavalier", 2, 2},
        {"Balduvian Berserker", 1, 3},
        {"Barkweave Crusher", 2, 5},
        {"Benalish Faithbonder", 1, 3},
        {"Coalition Skyknight", 2, 2},
        {"Coalition Warbrute", 3, 4},
        {"Hexbane Tortoise", 3, 2},
        {"Linebreaker Baloth", 4, 5},
        {"Yavimaya Steelcrusher", 2, 2}
      ] do
    test "#{name} can decline or enlist once and deal the increased damage" do
      {s, [source, helper]} = start([unquote(name), "Hill Giant"])
      assert :enlist in Characteristics.get!(s, source).keywords
      offer = act(s, {:respond, %{source => {:player, :b}}})

      assert %{
               kind: :choose_objects,
               options: %{source_object_id: ^source, candidates: [^helper]}
             } = offer.pending_prompt

      assert {:error, _} = checked_action(offer, :a, {:respond, [source]})
      assert {:error, _} = checked_action(offer, :a, {:respond, [helper, helper]})
      skipped = act(offer, {:respond, []})
      assert skipped.zones.stack == []
      refute skipped.objects[helper].tapped?

      assert {:ok, paid, events} = checked_action(offer, :a, {:respond, [helper]})
      assert paid.objects[helper].tapped?
      assert paid.objects[source].tapped? == (unquote(name) != "Benalish Faithbonder")

      assert single_event!(events, Events.DeclareAttackers).attackers == %{
               source => {:player, :b}
             }

      assert [_] = paid.zones.stack
      assert Characteristics.get!(paid, source).power == unquote(power)
      assert :ok == PlainDataCheck.check_projection(Projection.for_player(paid, :b), :b)

      resolved = passes(paid)
      assert %{power: p, toughness: unquote(toughness)} = Characteristics.get!(resolved, source)
      assert p == unquote(power) + 3
      assert Characteristics.get!(resolved, helper).power == 3
      damage = resolved |> passes() |> act({:respond, %{}}) |> passes()
      assert damage.players.b.life == 20 - unquote(power) - 3
    end
  end

  test "each attacker and helper pair stays distinct while ordering and responding" do
    {s, [a, b, x, y]} =
      start(["Coalition Warbrute", "Coalition Warbrute", "Eager Cadet", "Hill Giant"])

    first = act(s, {:respond, %{a => {:player, :b}, b => {:player, :b}}})
    second = act(first, {:respond, [x]})
    assert second.pending_prompt.options.candidates == [y]
    assert {:error, _} = checked_action(second, :a, {:respond, [x]})
    ordered = act(second, {:respond, [y]})
    assert %{kind: :order_triggers, options: %{trigger_ids: ids}} = ordered.pending_prompt
    expected = %{a => x, b => y}
    triggers = Projection.for_player(ordered, :a).pending_prompt.options.triggers
    assert Map.new(triggers, &{&1.source_object_id, &1[:enlisted_object_id]}) == expected

    for order <- [ids, Enum.reverse(ids)] do
      stacked = act(ordered, {:respond, order})

      for pid <- [:a, :b] do
        view = Projection.for_player(stacked, pid)

        assert Map.new(
                 view.stack,
                 &{&1.stack_info.source.object_id, &1.stack_info[:enlisted_object_id]}
               ) == expected

        assert :ok == PlainDataCheck.check_projection(view, pid)
      end

      done = stacked |> passes() |> passes()
      assert Characteristics.get!(done, a).power == 4
      assert Characteristics.get!(done, b).power == 6
    end
  end

  defp start(names) do
    assert {:ok, s, _} =
             Engine.from_setup(%{
               step: :beginning_of_combat,
               turn_order: [:a, :b],
               players: %{a: %{battlefield: Enum.map(names, &entry/1)}, b: %{}}
             })

    {passes(s), s.zones.battlefield}
  end

  defp passes(s), do: s |> act(:pass_priority) |> act(:pass_priority)

  defp act(s, action) do
    pid = if s.pending_prompt, do: s.pending_prompt.player_id, else: s.priority_player_id

    case checked_action(s, pid, action) do
      {:ok, out, _} -> out
      {:awaiting_input, _, _, out, _} -> out
      err -> flunk(inspect({s.step, action, err}, limit: 8))
    end
  end
end
