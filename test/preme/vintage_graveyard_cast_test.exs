defmodule Preme.VintageGraveyardCastTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Engine, ManaPool, PaymentPlanner, Projection}
  alias Preme.Oracle.PlainDataCheck

  test "Snapcaster Mage offers two distinct casts of Flame Jab with different costs and exits" do
    {:ok, s, _} =
      Engine.from_setup(%{
        step: :precombat_main,
        turn_order: [:a, :b],
        players: %{
          a: %{hand: [entry("Snapcaster Mage"), entry("Forest")], graveyard: [entry("Flame Jab")]},
          b: %{}
        }
      })

    pool = ManaPool.new() |> ManaPool.add(:U, 2) |> ManaPool.add(:R, 2)
    s = put_in(s.players.a.mana_pool, pool)
    [snap, land] = s.zones[{:hand, :a}]
    [jab] = s.zones[{:graveyard, :a}]
    trigger = s |> act({:cast_spell, snap}) |> pay() |> resolve()
    ready = trigger |> reply([{:object, jab}]) |> resolve()
    actions = Engine.legal_actions(ready, :a)

    for method <- [:flashback, :retrace],
        do: assert({:cast_spell, jab, %{using: method}} in actions)

    refute {:cast_spell, jab, %{using: :normal}} in actions
    choose = act(ready, {:cast_spell, jab})
    view = Projection.for_player(choose, :a)
    assert :ok == PlainDataCheck.check_projection(view, :a)
    assert %{kind: :choose_cast_plan, options: %{plans: plans}} = view.pending_prompt
    assert %{flashback: [], retrace: [cost]} = Map.new(plans, &{&1.using, &1.non_mana_costs})
    assert cost =~ ~r/discard a land card/i
    assert reply(choose, :cancel) == ready

    flashback = choose |> reply(:flashback) |> reply([{:player, :b}]) |> pay() |> resolve()
    assert flashback.players.b.life == 19
    assert flashback.zones[{:hand, :a}] == [land]
    assert [exiled] = flashback.zones.exile
    assert flashback.objects[exiled].entity_id == s.objects[jab].entity_id

    retrace =
      choose |> reply(:retrace) |> reply([{:player, :b}]) |> pay() |> reply([land]) |> resolve()

    assert retrace.players.b.life == 19
    assert retrace.zones[{:hand, :a}] == []
    assert retrace.zones.exile == []
    assert [returned, discarded] = retrace.zones[{:graveyard, :a}]
    assert retrace.objects[returned].entity_id == s.objects[jab].entity_id
    assert retrace.objects[discarded].entity_id == s.objects[land].entity_id
    refute {:cast_spell, returned, %{using: :flashback}} in Engine.legal_actions(retrace, :a)
  end

  defp resolve(s), do: s |> act(:pass_priority) |> act(:pass_priority)
  defp pay(s), do: unpack(PaymentPlanner.auto_pay(s, :a, []))

  defp reply(s, answer) do
    assert %{id: id} = s.pending_prompt
    act(s, {:respond, id, answer})
  end

  defp act(s, a) do
    pid = if s.pending_prompt, do: s.pending_prompt.player_id, else: s.priority_player_id
    unpack(checked_action(s, pid, a))
  end

  defp unpack({:ok, s, _}), do: s
  defp unpack({:awaiting_input, _, _, s, _}), do: s
  defp unpack(other), do: flunk(inspect(other, limit: 8))
end
