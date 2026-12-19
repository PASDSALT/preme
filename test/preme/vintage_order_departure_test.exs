defmodule Preme.VintageOrderDepartureTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Characteristics, Engine, Events, ManaPool, PaymentPlanner}

  # A controls two sources, and borrows C's attacker against B. C leaves
  # before A orders the triggers. Repeat with a pre-Mentor targeted trigger.
  for source <- ["Blade Instructor", "Trusted Pegasus"] do
    test "#{source} skips ordering after the sole eligible attacker leaves" do
      source = unquote(source)
      {order, [x, y, borrowed]} = attack([source, source])
      {out, events} = depart(order, borrowed)
      assert is_nil(out.pending_prompt)
      assert out.zones.stack == []
      assert removed(events) == Enum.sort([x, y])
    end

    test "#{source} refreshes both summaries after one of two eligible attackers leaves" do
      source = unquote(source)
      {order, [_, _, cub, borrowed]} = attack([source, source, "Bear Cub"])
      assert unique_targets(order) == [false, false]
      {out, events} = depart(order, borrowed)
      assert removed(events) == []
      assert unique_targets(out) == [true, true]
      assert out.pending_prompt.id == order.pending_prompt.id
      assert %{options: %{trigger_ids: [u, v]}} = out.pending_prompt

      for ids <- [[u, v], [v, u]] do
        {first, _} = act(out, :a, {:respond, order.pending_prompt.id, ids})
        second = choose(first, cub)
        stack = choose(second, cub)
        assert [_, _] = stack.zones.stack
      end
    end
  end

  test "one of two Mentors can still choose a target after the borrowed attacker leaves" do
    {order, [large, small, borrowed]} =
      attack(["Blade Instructor", "Sunhome Stalwart"], "Ornithopter")

    {out, events} = depart(order, borrowed)
    assert removed(events) == [small]
    assert %{options: %{source_object_id: ^large}} = out.pending_prompt
    refute out.pending_prompt.id == order.pending_prompt.id
    stack = choose(out, small)
    assert [_] = stack.zones.stack
    done = pass(stack)
    assert done.objects[small].counters == %{"+1/+1" => 1}
  end

  defp choose(s, cub) do
    assert %{kind: :choose_targets, options: %{legal_targets: [{:object, ^cub}]}} =
             s.pending_prompt

    {next, _} = act(s, :a, {:respond, [{:object, cub}]})
    next
  end

  defp depart(order, borrowed) do
    {out, events} = act(order, :c, :concede)
    refute Map.has_key?(out.objects, borrowed)
    {out, events}
  end

  defp removed(events) do
    ids =
      for %Events.TriggerRemoved{source_object_id: id, reason: :no_legal_targets} <- events,
          do: id

    Enum.sort(ids)
  end

  defp unique_targets(s) do
    assert %{kind: :order_triggers, options: %{triggers: triggers}} = s.pending_prompt
    Enum.map(triggers, & &1.unambiguous_targets?)
  end

  defp attack(names, stolen \\ "Bear Cub") do
    assert {:ok, s, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b, :c],
               step: :precombat_main,
               players: %{
                 a: %{battlefield: Enum.map(names, &entry/1), hand: [entry("Act of Treason")]},
                 b: %{},
                 c: %{battlefield: [entry(stolen)]}
               }
             })

    borrowed = List.last(s.zones.battlefield)
    s = put_in(s.players.a.mana_pool, ManaPool.add(ManaPool.new(), :R, 3))
    {pick, _} = act(s, :a, {:cast_spell, hd(s.zones[{:hand, :a}])})
    {pay, _} = act(pick, :a, {:respond, [{:object, borrowed}]})
    assert {:ok, stack, _} = PaymentPlanner.auto_pay(pay, :a, [])
    main = pass(stack)
    assert Characteristics.get!(main, borrowed).controller_id == :a
    ready = main |> pass() |> pass()
    {prompt, _} = act(ready, :a, {:respond, Map.new(s.zones.battlefield, &{&1, {:player, :b}})})
    assert %{kind: :order_triggers, options: %{trigger_ids: [_, _]}} = prompt.pending_prompt
    {prompt, s.zones.battlefield}
  end

  defp pass(s) do
    live = Enum.reject(s.turn_order, &s.players[&1].lost?)

    Enum.reduce(live, s, fn _, current ->
      {next, _} = act(current, current.priority_player_id, :pass_priority)
      next
    end)
  end

  defp act(s, player, action) do
    case checked_action(s, player, action) do
      {:ok, next, events} -> {next, events}
      {:awaiting_input, _, _, next, events} -> {next, events}
      other -> flunk(inspect({s.step, action, other}, limit: 10))
    end
  end
end
