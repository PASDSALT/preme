defmodule Preme.VintageMentorTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Characteristics, Engine, Events, ManaPool, PaymentPlanner}

  for name <- [
        "Barging Sergeant",
        "Blade Instructor",
        "Boros Challenger",
        "Goblin Banneret",
        "Hammer Dropper",
        "Light of the Legion",
        "Nyxborn Unicorn",
        "Parhelion Patrol",
        "Sunhome Stalwart",
        "Tajic, Legion's Edge",
        "Tributary Instructor"
      ] do
    test "#{name} gives one counter to the smaller attacker" do
      {s, ids} = start([unquote(name), "Ornithopter", "Ornithopter", "Hill Giant"])
      [teacher, bird, other, giant] = ids
      {ready, _} = passes(s)
      {pick, _} = act(ready, {:respond, %{teacher => {:player, :b}, bird => {:player, :b}}})

      assert %{kind: :choose_targets, player_id: :a, options: %{legal_targets: legal}} =
               pick.pending_prompt

      assert legal == [{:object, bird}]
      assert {:error, _} = checked_action(pick, :a, {:respond, [{:object, other}]})
      {stack, events} = act(pick, {:respond, [{:object, bird}]})
      assert %{source_object_id: ^teacher} = single_event!(events, Events.TriggerStacked)
      assert stack.objects[bird].counters == %{}
      {done, events} = passes(stack)

      assert %{object_id: ^bird, amount: 1, kind: "+1/+1"} =
               single_event!(events, Events.AddCounter)

      assert done.objects[bird].counters == %{"+1/+1" => 1}
      for id <- [teacher, other, giant], do: assert(done.objects[id].counters == %{})
    end
  end

  test "equal power is ineligible and no target means no stack object" do
    {s, [teacher, giant]} = start(["Blade Instructor", "Hill Giant"])
    {ready, _} = passes(s)
    {done, events} = act(ready, {:respond, %{teacher => {:player, :b}, giant => {:player, :b}}})
    assert is_nil(done.pending_prompt)
    assert done.zones.stack == []
    refute Enum.any?(events, &is_struct(&1, Events.TriggerStacked))
  end

  test "a bestowed Unicorn gives Mentor and its power bonus to the host" do
    {s, [bear, giant]} = start(["Bear Cub", "Hill Giant"], ["Nyxborn Unicorn"])
    s = put_in(s.players.a.mana_pool, ManaPool.add(ManaPool.new(), :W, 4))
    {pick, _} = act(s, {:cast_spell, hd(s.zones[{:hand, :a}]), %{using: :bestow}})
    {pay, _} = act(pick, {:respond, [{:object, bear}]})
    assert {:ok, stack, _} = PaymentPlanner.auto_pay(pay, :a, [])
    {main, _} = passes(stack)
    assert Characteristics.get!(main, bear).power == 4
    assert :mentor in Characteristics.get!(main, bear).keywords
    {combat, _} = passes(main)
    {ready, _} = passes(combat)
    {target, _} = act(ready, {:respond, %{bear => {:player, :b}, giant => {:player, :b}}})

    assert %{kind: :choose_targets, options: %{legal_targets: [{:object, ^giant}]}} =
             target.pending_prompt

    {stack, events} = act(target, {:respond, [{:object, giant}]})
    assert %{source_object_id: ^bear} = single_event!(events, Events.TriggerStacked)
    {done, _} = passes(stack)
    assert done.objects[giant].counters == %{"+1/+1" => 1}
  end

  defp start(names, hand \\ []) do
    assert {:ok, s, _} =
             Engine.from_setup(%{
               step: if(hand == [], do: :beginning_of_combat, else: :precombat_main),
               turn_order: [:a, :b],
               players: %{
                 a: %{battlefield: Enum.map(names, &entry/1), hand: Enum.map(hand, &entry/1)},
                 b: %{}
               }
             })

    {s, s.zones.battlefield}
  end

  defp passes(s) do
    {next, _} = act(s, :pass_priority)
    act(next, :pass_priority)
  end

  defp act(s, action) do
    pid = if s.pending_prompt, do: s.pending_prompt.player_id, else: s.priority_player_id

    case checked_action(s, pid, action) do
      {:ok, out, ev} -> {out, ev}
      {:awaiting_input, _, _, out, ev} -> {out, ev}
      other -> flunk(inspect({action, other}, limit: 6))
    end
  end
end
