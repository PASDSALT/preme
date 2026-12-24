defmodule Preme.VintageProliferateReviewTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Engine, Events}

  defp free(name), do: %{card_def: %{card(name) | mana_cost: %{}, mana_value: 0}}
  defp marked(name, counters), do: Map.put(entry(name), :counters, counters)

  defp start(ours, theirs, a \\ %{}, b \\ %{}, extra \\ []) do
    assert {:ok, s, _} =
             Engine.from_setup(%{
               players: %{
                 a: %{
                   hand: [free("Contentious Plan") | extra],
                   battlefield: ours,
                   counters: a,
                   library: [entry("Island"), entry("Forest")]
                 },
                 b: %{battlefield: theirs, counters: b}
               },
               turn_order: [:a, :b],
               step: :precombat_main
             })

    s
  end

  defp act(s, action) do
    pid = if s.pending_prompt, do: s.pending_prompt.player_id, else: s.priority_player_id

    case checked_action(s, pid, action) do
      {:ok, next, events} -> {next, events}
      {:awaiting_input, _, _, next, events} -> {next, events}
      other -> flunk(inspect({action, other}, limit: 8))
    end
  end

  defp reply(s, value), do: act(s, {:respond, s.pending_prompt.id, value})

  defp cast(s) do
    [id | _] = s.zones[{:hand, :a}]
    {stack, _} = act(s, {:cast_spell, id})
    assert is_nil(stack.pending_prompt)
    assert length(stack.zones.stack) == 1
    stack
  end

  defp passes(s) do
    {s, _} = act(s, :pass_priority)
    act(s, :pass_priority)
  end

  defp ask(stack) do
    {choice, events} = passes(stack)
    assert %{player_id: :a} = choice.pending_prompt
    assert is_nil(choice.priority_player_id)
    assert choice.zones[{:library, :a}] == stack.zones[{:library, :a}]
    refute Enum.any?(events, &is_struct(&1, Events.DrawCard))
    choice
  end

  defp drawn(done, events) do
    assert is_nil(done.pending_prompt)
    assert done.zones.stack == []
    assert [_] = done.zones[{:library, :a}]
    assert [_] = done.zones[{:hand, :a}]
    single_event!(events, Events.DrawCard)
  end

  defp subsets([]), do: [[]]
  defp subsets([h | t]), do: for(rest <- subsets(t), prefix <- [[], [h]], do: prefix ++ rest)

  test "any subset of both players, a land and a rival with shroud, all existing kinds" do
    s =
      start(
        [marked("Island", %{"charge" => 3})],
        [marked("Argothian Enchantress", %{"charge" => 2, "+1/+1" => 4})],
        %{"energy" => 3, "poison" => 2},
        %{"poison" => 4}
      )

    [land, creature] = s.zones.battlefield
    ask = ask(cast(s))
    refs = [player: :b, object: creature, player: :a, object: land]

    for subset <- subsets(refs) do
      {done, ev} = reply(ask, subset)
      drawn(done, ev)

      for {kind, id} = ref <- refs do
        key = if kind == :player, do: :players, else: :objects
        n = if ref in subset, do: 1, else: 0

        assert Map.fetch!(done, key)[id].counters ==
                 Map.new(Map.fetch!(s, key)[id].counters, fn {k, v} -> {k, v + n} end)
      end
    end
  end

  test "reject duplicate, mixed invalid, stale and wrong-seat decisions before valid decline" do
    s = start([entry("Island")], [], %{"energy" => 1})
    [bare] = s.zones.battlefield
    ask = ask(cast(s))
    id = ask.pending_prompt.id

    for bad <- [{:player, :a}, {:player, :b}, {:object, bare}, {:player, :c}] do
      assert {:error, _} = checked_action(ask, :a, {:respond, id, [{:player, :a}, bad]})
    end

    assert {:error, _} = checked_action(ask, :a, {:respond, id + 1, []})
    assert {:error, _} = checked_action(ask, :b, {:respond, id, []})
    {done, events} = reply(ask, [])
    drawn(done, events)
    assert done.players.a.counters == %{"energy" => 1}
  end

  test "bouncing the only marked permanent in response leaves a draw" do
    s = start([], [marked("Memnite", %{"+1/+1" => 2})], %{}, %{}, [free("Unsummon")])
    [id] = s.zones.battlefield
    stack = cast(s)
    [bounce] = stack.zones[{:hand, :a}]
    {ask, _} = act(stack, {:cast_spell, bounce})
    {ready, _} = reply(ask, [{:object, id}])
    {back, _} = passes(ready)
    assert back.zones.battlefield == []
    assert [_] = back.zones[{:hand, :b}]
    {out, ev} = passes(back)

    {done, ev} =
      if out.pending_prompt do
        assert {:error, _} = checked_action(out, :a, {:respond, [{:object, id}]})
        reply(out, [])
      else
        {out, ev}
      end

    drawn(done, ev)
    refute Enum.any?(ev, &is_struct(&1, Events.AddCounter))
  end

  test "the caster places counters even on a rival permanent or player" do
    s =
      start([], [marked("Vorinclex, Monstrous Raider", %{"charge" => 3})], %{}, %{"poison" => 3})

    [id] = s.zones.battlefield
    {done, ev} = reply(ask(cast(s)), object: id, player: :b)
    drawn(done, ev)
    assert done.objects[id].counters == %{"charge" => 3}
    assert done.players.b.counters == %{"poison" => 3}
  end

  test "the rival chooses replacement order on their land before the caster draws" do
    s =
      start([], [
        marked("Island", %{"charge" => 3}),
        entry("Doubling Season"),
        entry("Vorinclex, Monstrous Raider")
      ])

    [id | _] = s.zones.battlefield
    {pending, ev} = reply(ask(cast(s)), object: id)

    assert %{kind: :choose_replacement, player_id: :b, options: %{candidates: choices}} =
             pending.pending_prompt

    assert length(choices) == 2
    assert pending.zones[{:hand, :a}] == []
    refute Enum.any?(ev, &is_struct(&1, Events.DrawCard))

    for c <- choices do
      {done, events} = reply(pending, c.id)
      drawn(done, events)
      expected = if c.source_name == "Doubling Season", do: 4, else: 3
      assert done.objects[id].counters == %{"charge" => expected}
    end
  end

  test "poison ten waits for the following draw before the opponent loses" do
    s = start([], [], %{}, %{"poison" => 9})
    {done, ev} = reply(ask(cast(s)), player: :b)
    assert done.players.b.lost?

    assert %{kind: "poison", amount: 1, player_id: :b} =
             single_event!(ev, Events.AddPlayerCounter)

    order =
      Enum.map([Events.AddPlayerCounter, Events.DrawCard, Events.PlayerLost], fn type ->
        event = single_event!(ev, type)
        Enum.find_index(ev, &(&1 == event))
      end)

    assert order == Enum.sort(order)
  end

  test "a let around counter placement captures only the resolved batch across replacement order" do
    alias Preme.Effects.VM

    s =
      start([], [
        marked("Island", %{"charge" => 3}),
        entry("Doubling Season"),
        entry("Vorinclex, Monstrous Raider")
      ])

    [land | _] = s.zones.battlefield
    ctx = %{controller_id: :a, targets: %{land: [object: land]}}
    change = {:modify_counters, :add, {:slot, :land}, "charge", 1}
    gain = {:change_life, :gain, :controller, 1}
    producer = {:seq, [gain, change, gain]}

    op =
      {:seq,
       [{:change_life, :gain, :controller, 2}, {:let, :seen, producer, {:may, :controller, gain}}]}

    assert {:awaiting_input, :b, choice, pending,
            [%Events.LifeChange{}, %Events.LifeChange{} = inside]} =
             VM.run(s, op, ctx)

    assert choice.kind == :choose_replacement
    assert length(choice.options.candidates) == 2

    for c <- choice.options.candidates do
      {done, events} = reply(pending, c.id)
      assert {Preme.Effects.EachPlayer, :handle_answer, meta} = done.pending_prompt.continuation
      assert [^inside | captured] = meta.env.seen
      assert captured == events
      assert done.players.a.life == 24
    end
  end
end
