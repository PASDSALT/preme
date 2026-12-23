defmodule Preme.VintageRetrospectiveTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  import Preme.Test.CopyCost, only: [act: 2, passes: 1, reply: 2]
  alias Preme.{Characteristics, Engine, IR.TriggerReferences}
  alias Preme.Playtest.Policy.Heuristic

  test "taking damage names an object and an amount without naming a player" do
    refs = TriggerReferences.trigger_event_refs({:damage, {:either, :self}})
    assert refs.allow_object? and refs.allow_damage_amount? and refs.allow_event_amount?

    assert {:error, {:invalid_triggering_player_context, :body}} =
             TriggerReferences.validate_trigger_referents(:triggering_player, refs, :body)
  end

  defp free(name), do: %{card_def: %{card(name) | mana_cost: %{}, mana_value: 0}}

  test "the owner conceding removes a borrowed permanent under the borrower's control" do
    players = %{
      a: %{hand: [free("Act of Treason"), free("Greenwheel Liberator")]},
      b: %{battlefield: [entry("Bear Cub")]},
      c: %{}
    }

    {:ok, s, _} =
      Engine.from_setup(%{turn_order: [:a, :b, :c], step: :precombat_main, players: players})

    [steal, liberator] = s.zones[{:hand, :a}]
    [cub] = s.zones.battlefield

    s =
      s |> act({:cast_spell, steal}) |> reply([{:object, cub}]) |> passes() |> act(:pass_priority)

    assert Characteristics.get!(s, cub).controller_id == :a
    {:ok, s, _} = checked_action(s, :b, :concede)
    assert s.zones.battlefield == []
    s = s |> act({:cast_spell, liberator}) |> passes()
    [id] = s.zones.battlefield
    assert s.objects[id].counters["+1/+1"] == 2
  end

  for {creatures, needed} <- [{["Bear Cub", "Bear Cub"], 2}, {["Hill Giant"], 1}] do
    test "the projected crew payment is legal on the first response with #{needed} creatures" do
      team = Enum.map(unquote(creatures), &entry/1)
      players = %{a: %{battlefield: [entry("Cultivator's Caravan") | team]}, b: %{}}

      {:ok, s, _} =
        Engine.from_setup(%{turn_order: [:a, :b], step: :precombat_main, players: players})

      [vehicle | _] = s.zones.battlefield
      s = act(s, {:activate_ability, vehicle, {:keyword_trigger, {:line, 2}, 0}})
      view = Preme.Projection.for_player(s, :a)
      assert view.pending_prompt.kind == :pay_cost_objects

      {answer, _} =
        Heuristic.default_prompt_answer(view, view.pending_prompt, %{})

      assert {:ok, _, _} = checked_action(s, :a, {:respond, answer})
      assert length(answer) == unquote(needed)
    end
  end

  for {keep, prior, count} <- [{false, false, 0}, {true, false, 2}, {false, true, 2}] do
    test "revolt after cancelling payment with retained sacrifice #{keep} and prior departure #{prior}" do
      players = %{
        a: %{
          hand: [free("Unsummon"), entry("Shivan Dragon"), free("Greenwheel Liberator")],
          battlefield: Enum.map(["Lotus Petal", "Mountain", "Bear Cub"], &entry/1)
        },
        b: %{}
      }

      {:ok, s, _} =
        Engine.from_setup(%{turn_order: [:a, :b], step: :precombat_main, players: players})

      [petal, land, cub] = s.zones.battlefield
      [bounce, dragon, liberator] = s.zones[{:hand, :a}]

      s =
        if unquote(prior),
          do: s |> act({:cast_spell, bounce}) |> reply([{:object, cub}]) |> passes(),
          else: s

      mana = fn s, id ->
        ability =
          Enum.find(Characteristics.get!(s, id).abilities, &Characteristics.mana_ability?/1)

        act(s, {:activate_mana_ability, id, ability.id})
      end

      paid = s |> act({:cast_spell, dragon}) |> mana.(petal) |> reply(:G) |> mana.(land)
      retained = if unquote(keep), do: petal, else: land
      s = reply(paid, {:cancel, keep: [retained]})
      assert petal in s.zones.battlefield == not unquote(keep)
      s = s |> act({:cast_spell, liberator}) |> passes()
      id = Enum.find(s.zones.battlefield, &(&1 not in [petal, land, cub]))
      assert Map.get(s.objects[id].counters, "+1/+1", 0) == unquote(count)
    end
  end
end
