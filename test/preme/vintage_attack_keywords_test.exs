defmodule Preme.VintageAttackKeywordsTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Engine, Events}

  test "Mentor targets the attacking Packbeasts before Mobilize resolves in either order" do
    {ready, [instructor, pack]} = start("Dalkovan Packbeasts")
    {order, _} = answer(ready, %{instructor => {:player, :b}, pack => {:player, :b}})
    assert %{kind: :order_triggers, options: %{triggers: [one, two]}} = order.pending_prompt

    for ids <- [[one.id, two.id], [two.id, one.id]] do
      {pick, _} = answer(order, ids)

      assert %{kind: :choose_targets, options: %{legal_targets: [{:object, ^pack}]}} =
               pick.pending_prompt

      {stack, _} = answer(pick, [{:object, pack}])
      assert length(stack.zones.stack) == 2
      assert stack.zones.battlefield == [instructor, pack]
      {next, e1} = passes(stack)
      {done, e2} = passes(next)
      assert done.zones.stack == []
      assert %{object_id: ^pack, amount: 1} = single_event!(e1 ++ e2, Events.AddCounter)
      assert [^instructor, ^pack, x, y, z] = done.zones.battlefield
      assert done.objects[pack].counters == %{"+1/+1" => 1}
      assert [%{tracked_object_ids: [^x, ^y, ^z]}] = done.delayed_triggers

      for token <- [x, y, z] do
        assert done.objects[token].counters == %{}
        assert done.combat.attackers[token] == {:player, :b}
      end
    end
  end

  test "a targetless Mentor cannot wait for the attacking Warriors" do
    {ready, [instructor, lancer]} = start("Dragonback Lancer")
    {stack, events} = answer(ready, %{instructor => {:player, :b}, lancer => {:player, :b}})
    assert %{source_object_id: ^lancer} = single_event!(events, Events.TriggerStacked)
    assert %{source_object_id: ^instructor} = single_event!(events, Events.TriggerRemoved)
    {done, events} = passes(stack)
    assert %{object_ids: [id]} = single_event!(events, Events.CreateToken)
    assert done.objects[id].counters == %{}
    assert done.zones.stack == []
    assert is_nil(done.pending_prompt)
  end

  defp start(name) do
    assert {:ok, s, _} =
             Engine.from_setup(%{
               step: :beginning_of_combat,
               turn_order: [:a, :b],
               players: %{a: %{battlefield: [entry("Blade Instructor"), entry(name)]}, b: %{}}
             })

    {ready, _} = passes(s)
    {ready, s.zones.battlefield}
  end

  defp answer(s, pick) do
    case checked_action(s, :a, {:respond, pick}) do
      {:ok, out, ev} -> {out, ev}
      {:awaiting_input, _, _, out, ev} -> {out, ev}
    end
  end

  defp passes(s) do
    assert {:ok, next, _} = checked_action(s, :a, :pass_priority)

    case checked_action(next, :b, :pass_priority) do
      {:ok, out, ev} -> {out, ev}
      {:awaiting_input, _, _, out, ev} -> {out, ev}
    end
  end
end
