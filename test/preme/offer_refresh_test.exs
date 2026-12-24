defmodule Preme.OfferRefreshTest do
  use ExUnit.Case, async: true
  alias Preme.{CardDefinition, Engine}
  alias Preme.Effects.VM

  test "a bystander's departure preserves the full sacrifice or optional offer" do
    body = %{
      card_def: %CardDefinition{
        oracle_id: "body",
        name: "Body",
        types: [:creature],
        layout: "normal",
        power: 2,
        toughness: 2,
        abilities: [],
        supported?: true
      }
    }

    for n <- 1..3 do
      {:ok, state, _} =
        Engine.from_setup(%{
          turn_order: [:a, :b, :c],
          active_player_id: :a,
          step: :precombat_main,
          players: %{a: %{battlefield: List.duplicate(body, n)}, b: %{}, c: %{}}
        })

      for op <- [
            {:choose_and_sacrifice, :controller, :any, 2},
            {:may, :controller, {:change_life, :gain, :controller, 1}}
          ] do
        assert {:awaiting_input, :a, prompt, pending, []} =
                 VM.run(state, op, %{controller_id: :a})

        {mod, fun, meta} = prompt.continuation
        departed = put_in(pending.players.c.lost?, true)

        assert {:awaiting_input, :a, ^prompt, %{pending_prompt: ^prompt}, []} =
                 mod.handle_other_player_departed(departed, prompt, fun, {:c, meta}, [])
      end
    end
  end
end
