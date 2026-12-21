defmodule Preme.VintageRecipientMatrixTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  import Preme.Test.CopyCost, only: [act: 2, reply: 2, passes: 1]
  alias Preme.{Engine, Events}

  defp free(name), do: %{card_def: %{card(name) | mana_cost: %{}, mana_value: 0}}

  defp queued(s, oid) do
    s = act(s, :pass_priority)
    result = checked_action(s, :b, :pass_priority)
    assert elem(result, 0) in [:ok, :awaiting_input]
    events = elem(result, tuple_size(result) - 1)
    for %Events.TriggerQueued{source_object_id: ^oid} = event <- events, do: event
  end

  # Exercise each printed recipient with a second creature as a negative control.
  for name <- [
        "Apex Altisaur",
        "Bellowing Aegisaur",
        "Broodhatch Nantuko",
        "Cacophodon",
        "Deep-Slumber Titan",
        "Dromad Purebred",
        "Frilled Deathspitter",
        "Fungus Sliver",
        "Fungusaur",
        "High Priest of Penance",
        "Hungering Hydra",
        "Imperial Ceratops",
        "Mockingbird, Bobbi Morse",
        "Needletooth Raptor",
        "Overgrown Armasaur",
        "Polyraptor",
        "Ranging Raptors",
        "Raphael, Ninja Destroyer",
        "Raptor Hatchling",
        "Ravenous Daggertooth",
        "Ripjaw Raptor",
        "Saber Ants",
        "Siegehorn Ceratops",
        "Snapping Sailback",
        "Sporeweb Weaver",
        "Sprouting Phytohydra",
        "Sun-Crowned Hunters",
        "Trapjaw Tyrant",
        "Urban Daggertooth"
      ] do
    test "#{name} senses its own damage" do
      recipient = Map.put(entry(unquote(name)), :counters, %{"+1/+1" => 4})

      {:ok, s, _} =
        Engine.from_setup(%{
          turn_order: [:a, :b],
          step: :precombat_main,
          players: %{
            a: %{hand: [free("Shock")], battlefield: [entry("Hill Giant")]},
            b: %{battlefield: [recipient, entry("Hill Giant")]}
          }
        })

      [burn] = s.zones[{:hand, :a}]
      [_, first, second] = s.zones.battlefield
      casting = act(s, {:cast_spell, burn})
      assert [_] = casting |> reply([{:object, first}]) |> queued(first)
      assert [] == casting |> reply([{:object, second}]) |> queued(first)
    end
  end

  test "Strength of Will grants the trigger to a creature without one" do
    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        step: :precombat_main,
        players: %{
          a: %{hand: [free("Strength of Will"), free("Shock")], battlefield: [entry("Bear Cub")]},
          b: %{}
        }
      })

    [grant, burn] = s.zones[{:hand, :a}]
    [id] = s.zones.battlefield

    out =
      s
      |> act({:cast_spell, grant})
      |> reply([{:object, id}])
      |> passes()
      |> act({:cast_spell, burn})
      |> reply([{:object, id}])
      |> passes()
      |> passes()

    assert out.objects[id].counters["+1/+1"] == 2
  end
end
