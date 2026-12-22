defmodule Preme.DrawDepartureTest do
  use ExUnit.Case
  alias Preme.{CardDefinition, Engine, EventPipeline, Events}
  def done(s, _c, e), do: {:ok, s, e}

  defp redirect(name, destination) do
    ability = %{
      kind: :replacement,
      id: {:line, 1},
      line: 1,
      pattern: {:zone_move, %{object: :any, from: :library, to: :hand}},
      modification: {:redirect, destination},
      text: name
    }

    %{
      card_def: %CardDefinition{
        oracle_id: name,
        name: name,
        layout: "normal",
        supported?: true,
        types: [:enchantment],
        abilities: [ability]
      }
    }
  end

  test "pending draw of a departed player" do
    land = Preme.Test.Vintage.entry("Island")

    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob, :carol],
        active_player_id: :alice,
        step: :precombat_main,
        players: %{
          alice: %{
            battlefield: [redirect("ToExile", :exile), redirect("ToGY", :owner_graveyard)],
            library: [land, land]
          },
          bob: %{library: [land]},
          carol: %{}
        }
      })

    {:awaiting_input, :alice, _, s1, _} =
      EventPipeline.apply_all_and_continue(
        s,
        [%Events.DrawCard{player_id: :alice}, %Events.DrawCard{player_id: :bob}],
        {__MODULE__, :done, %{}},
        []
      )

    {:awaiting_input, :alice, p2, s2, _} = Engine.handle_action(s1, :bob, :concede)

    {:ok, f, evs} =
      Engine.handle_action(s2, :alice, {:respond, p2.id, hd(p2.options.candidates).id})

    refute f.players.bob.drew_from_empty_library?
    assert for(%Events.DrawCard{player_id: pid} <- evs, do: pid) == [:alice]
  end
end
