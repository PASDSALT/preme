defmodule Preme.VintageBranchTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Characteristics, Engine}
  alias Preme.Test.Branch

  defp game do
    players = %{
      a: %{
        hand: [entry("Shivan Dragon")],
        battlefield: [entry("Lotus Petal"), entry("Forest"), entry("Shimmering Grotto")]
      },
      b: %{}
    }

    {:ok, state, _} =
      Engine.from_setup(%{turn_order: [:a, :b], step: :precombat_main, players: players})

    [petal, forest, grotto] = state.zones.battlefield
    [dragon] = state.zones[{:hand, :a}]
    {Branch.start(state), %{petal: petal, forest: forest, grotto: grotto, dragon: dragon}}
  end

  defp activate(branch, id) do
    ability =
      Enum.find(
        Characteristics.get!(branch.state, id).abilities,
        &Characteristics.mana_ability?/1
      )

    Branch.act(branch, :a, {:activate_mana_ability, id, ability.id})
  end

  test "a nested mana choice can be saved and replayed through cancellation" do
    {start, ids} = game()
    paying = Branch.act(start, :a, {:cast_spell, ids.dragon})
    nested = activate(paying, ids.petal)
    paid = Branch.reply(nested, :G)
    assert paid.state.pending_prompt.kind == :pay_mana
    cancelled = Branch.reply(paid, :cancel)
    Branch.assert_same(cancelled, start, & &1)
    Branch.assert_replay(nested, cancelled)
    [step | prior] = paid.steps
    assert {:respond, id, :G} = step.action
    assert id == nested.state.pending_prompt.id

    # A later cancellation restores the same game, so checking only the end
    # state would miss either of these corruptions of the intermediate step.
    [cancel | _] = cancelled.steps

    for changed <- [%{step | events: []}, %{step | after: nested.state}] do
      corrupted = %{cancelled | steps: [cancel, changed | prior]}
      assert_raise ExUnit.AssertionError, fn -> Branch.assert_replay(nested, corrupted) end
    end

    for viewer <- [:a, :b, :spectator] do
      assert [%{type: :add_mana, player_id: :a, mana_type: :G, amount: 1}] =
               Branch.visible_events(step, viewer)
    end
  end

  test "a stale reply fails at the action that sent it" do
    {start, ids} = game()
    paying = Branch.act(start, :a, {:cast_spell, ids.dragon})

    assert_raise ExUnit.AssertionError, ~r/Step 2.*prompt_id_mismatch/, fn ->
      Branch.act(paying, :a, {:respond, :stale, :cancel})
    end
  end

  test "cancelling an inner payment retains a land, then cancelling the outer payment restores it" do
    {start, ids} = game()
    paying = Branch.act(start, :a, {:cast_spell, ids.dragon})
    inner = Branch.act(paying, :a, {:activate_mana_ability, ids.grotto, {:line, 2}})
    outer = inner |> activate(ids.forest) |> Branch.reply({:cancel, keep: [ids.forest]})
    direct = activate(paying, ids.forest)
    assert outer.state.pending_prompt.kind == :pay_mana
    assert outer.state.pending_prompt.options.pool == %{G: 1}

    Branch.assert_same(outer, direct, fn s ->
      {s.players.a.mana_pool, s.objects[ids.forest].tapped?, s.replacement_effects,
       s.turn_history}
    end)

    cancelled = Branch.reply(outer, :cancel)
    Branch.assert_same(cancelled, start, & &1)
    Branch.assert_replay(inner, cancelled)
  end

  test "comparing different branches exposes missing history" do
    {start, ids} = game()
    paying = Branch.act(start, :a, {:cast_spell, ids.dragon})
    paid = paying |> activate(ids.petal) |> Branch.reply(:G)
    cancelled = Branch.reply(paid, :cancel)
    kept = Branch.reply(paid, {:cancel, keep: [ids.petal]})

    assert_raise ExUnit.AssertionError, fn ->
      Branch.assert_same(cancelled, kept, & &1.turn_history.permanent_departures)
    end
  end
end
