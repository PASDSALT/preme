defmodule Preme.Review.Printed40 do
  use ExUnit.Case
  alias Preme.Engine
  alias Preme.Test.Branch
  import Preme.Test.Vintage, only: [entry: 1]

  defp attack(seats) do
    players =
      Map.new(seats, &{&1, %{}})
      |> Map.put(:a, %{battlefield: [entry("Mourning Thrull"), entry("Ingris Stingerquill")]})

    assert {:ok, state, _} =
             Engine.from_setup(%{
               turn_order: seats,
               active_player_id: :a,
               step: :beginning_of_combat,
               players: players
             })

    [attacker, _] = state.zones.battlefield
    pass = fn branch -> Enum.reduce(seats, branch, &Branch.act(&2, &1, :pass_priority)) end
    start = Branch.start(state) |> pass.()
    branch = Branch.reply(start, %{attacker => {:player, :b}})
    assert length(branch.state.zones.stack) == 1
    result = pass.(branch)
    Branch.assert_replay(start, result)
    for p <- tl(seats), do: assert(result.state.players[p].life == 19)
    assert result.state.players.a.life == 20

    ordered =
      case result.state.pending_prompt do
        nil ->
          result

        %{kind: :order_triggers, options: %{triggers: triggers}} ->
          assert Enum.all?(
                   triggers,
                   &(&1.source_object_id == attacker and &1.event == :deals_damage)
                 )

          Branch.reply(result, Enum.map(triggers, & &1.id))
      end

    for id <- ordered.state.zones.stack do
      data = ordered.state.objects[id].stack_data
      assert data.source_object_id == attacker
      data.triggering_event.amount
    end
  end

  @tag :interpretation
  test "Mourning Thrull deals simultaneous damage through Ingris" do
    assert attack([:a, :b]) == [1]
    assert attack([:a, :b, :c]) == [2]
  end
end
