defmodule Preme.VintageGraftReviewTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{CardLoader, Characteristics, Engine, Events, ManaPool, Templates}

  @plus "+1/+1"
  @land "Llanowar Reborn"

  setup_all do
    %{lib: Templates.load!()}
  end

  defp scout(lib, text) do
    card =
      CardLoader.parse_card(
        %{
          "name" => "Test Scout",
          "oracle_id" => "scout-" <> text,
          "type_line" => "Creature — Scout",
          "layout" => "normal",
          "mana_cost" => "{0}",
          "oracle_text" => text,
          "power" => "2",
          "toughness" => "3"
        },
        lib
      )

    assert card.supported?, inspect({text, card.unsupported_reason})
    %{card_def: card}
  end

  defp free(name), do: %{card_def: %{card(name) | mana_cost: %{}, mana_value: 0}}
  defp marked(name, n), do: Map.put(entry(name), :counters, Map.put(amount(n), "charge", 2))
  defp amount(0), do: %{}
  defp amount(n), do: %{@plus => n}

  defp start(a, others \\ %{b: %{}}) do
    players = Map.put(others, :a, a)

    assert {:ok, s, _} =
             Engine.from_setup(%{
               players: players,
               turn_order: Enum.sort(Map.keys(players)),
               step: :precombat_main
             })

    s
  end

  defp act(s, pid, action) do
    case checked_action(s, pid, action) do
      {:ok, out, ev} -> {out, ev}
      {:awaiting_input, _, _, out, ev} -> {out, ev}
      other -> flunk(inspect({pid, action, other}, limit: 10))
    end
  end

  defp answer(s, choice) do
    assert %{id: id, player_id: pid} = s.pending_prompt
    act(s, pid, {:respond, id, choice})
  end

  defp pass(s) do
    live = Enum.reject(s.turn_order, &s.players[&1].lost?)

    Enum.reduce(live, {s, []}, fn _, {cur, ev} ->
      assert is_nil(cur.pending_prompt)
      {out, more} = act(cur, cur.priority_player_id, :pass_priority)
      {out, ev ++ more}
    end)
  end

  defp cast(s, target \\ nil) do
    pid = s.priority_player_id
    assert [spell | _] = s.zones[{:hand, pid}]
    {stack, _} = act(s, pid, {:cast_spell, spell})

    if target do
      assert %{kind: :choose_targets} = stack.pending_prompt
      {ready, _} = answer(stack, [{:object, target}])
      pass(ready)
    else
      pass(stack)
    end
  end

  defp counters(s, id) do
    assert id in s.zones.battlefield
    s.objects[id].counters
  end

  defp ask(s, pid) do
    {choice, ev} = pass(s)
    assert %{kind: :confirm_may, player_id: ^pid} = choice.pending_prompt
    assert is_nil(choice.priority_player_id)
    unchanged(ev)
    choice
  end

  defp unchanged(events) do
    refute Enum.any?(
             events,
             &(is_struct(&1, Events.AddCounter) or is_struct(&1, Events.RemoveCounter))
           )
  end

  defp delta(events, from, to, by, placed \\ 1) do
    assert %{object_id: ^from, kind: @plus, amount: 1} =
             single_event!(events, Events.RemoveCounter)

    if placed == 0 do
      refute Enum.any?(events, &is_struct(&1, Events.AddCounter))
    else
      assert %{object_id: ^to, kind: @plus, amount: ^placed, by_player_id: ^by} =
               single_event!(events, Events.AddCounter)
    end
  end

  test "all six printed counts, ordinary entry, doubling, halving and no self trigger", c do
    for n <- 1..6, mode <- [:none, :double, :half] do
      {ours, theirs, expected} =
        case mode do
          :none -> {[], [], n}
          :double -> {[entry("Doubling Season")], [], n * 2}
          :half -> {[], [entry("Vorinclex, Monstrous Raider")], div(n, 2)}
        end

      s =
        start(%{hand: [scout(c.lib, "Graft #{n}")], battlefield: ours}, %{
          b: %{battlefield: theirs}
        })

      {out, ev} = cast(s)
      assert [id] = out.zones.battlefield -- s.zones.battlefield
      assert counters(out, id) == amount(expected)
      assert out.zones.stack == []
      refute Enum.any?(ev, &is_struct(&1, Events.TriggerQueued))
    end
  end

  test "CR 702.58a a land sees either player's creatures, including shroud and existing counters" do
    for seat <- [:a, :b],
        n <- 0..2,
        {name, initial} <- [
          {"Argothian Enchantress", 0},
          {"Arcbound Worker", 1},
          {"Doubling Season", nil}
        ] do
      land = marked(@land, n)
      players = put_in(%{a: %{hand: [free(name)]}, b: %{}}[seat][:battlefield], [land])
      s = start(players.a, %{b: players.b})
      [id] = s.zones.battlefield
      {stack, ev} = cast(s)
      assert [to] = stack.zones.battlefield -- [id]
      assert counters(stack, id) == land.counters

      if n == 0 or is_nil(initial) do
        assert stack.zones.stack == []
        refute Enum.any?(ev, &is_struct(&1, Events.TriggerQueued))
      else
        assert %{controller_id: ^seat, source_object_id: ^id, stack_object_id: trigger} =
                 single_event!(ev, Events.TriggerStacked)

        assert stack.zones.stack == [trigger]
        assert counters(stack, to) == amount(initial)
        choice = ask(stack, seat)
        wrong = if seat == :a, do: :b, else: :a
        assert {:error, :wrong_prompt_player} = checked_action(choice, wrong, {:respond, true})
        assert {:error, _} = checked_action(choice, seat, {:respond, [to]})

        assert {:error, :prompt_id_mismatch} =
                 checked_action(choice, seat, {:respond, choice.pending_prompt.id + 1, true})

        for take <- [false, true] do
          {out, events} = answer(choice, take)
          assert out.zones.stack == []
          assert is_nil(out.pending_prompt)
          k = if take, do: 1, else: 0
          assert counters(out, id) == Map.put(amount(n - k), "charge", 2)
          assert counters(out, to) == amount(initial + k)
          if take, do: delta(events, id, to, seat), else: unchanged(events)
        end
      end
    end
  end

  test "a simultaneous entrant sees another one, commits the transfer then dies at zero toughness" do
    s =
      start(
        %{hand: [free("Rise of the Dark Realms")], graveyard: [entry("Simic Initiate")]},
        %{b: %{graveyard: [entry("Memnite")]}}
      )

    {stack, ev} = cast(s)
    assert %{source_object_id: id, controller_id: :a} = single_event!(ev, Events.TriggerStacked)
    assert [to] = stack.zones.battlefield -- [id]
    assert counters(stack, id) == amount(1)
    assert stack.objects[to].owner_id == :b
    {out, events} = stack |> ask(:a) |> answer(true)
    delta(events, id, to, :a)

    assert %{object_id: ^id, reason: :zero_toughness, to: {:graveyard, :a}} =
             single_event!(events, Events.MoveZone)

    assert Enum.find_index(events, &is_struct(&1, Events.AddCounter)) <
             Enum.find_index(events, &is_struct(&1, Events.MoveZone))

    assert out.zones.battlefield == [to]
    assert counters(out, to) == amount(1)
  end

  test "two Soldiers, either trigger order and every feasible sequence of decisions" do
    for n <- [1, 2] do
      s = start(%{battlefield: [marked(@land, n)], hand: [free("Raise the Alarm")]})
      [id] = s.zones.battlefield
      {order, _} = cast(s)
      assert %{kind: :order_triggers, options: %{triggers: [x, y]}} = order.pending_prompt
      assert x.refers_to_event_object? and y.refers_to_event_object?

      assert Enum.sort([x.triggering_object_id, y.triggering_object_id]) ==
               Enum.sort(order.zones.battlefield -- [id])

      assert {:error, _} = checked_action(order, :a, {:respond, [x.id, x.id]})

      for [lower, upper] <- [[x, y], [y, x]], first <- [true, false] do
        {stack, _} = answer(order, [lower.id, upper.id])
        assert length(stack.zones.stack) == 2
        {next, ev} = stack |> ask(:a) |> answer(first)
        k = if first, do: 1, else: 0
        if first, do: delta(ev, id, upper.triggering_object_id, :a), else: unchanged(ev)
        assert counters(next, upper.triggering_object_id) == amount(k)
        assert counters(next, lower.triggering_object_id) == %{}

        if n == k do
          {out, ev} = pass(next)
          assert is_nil(out.pending_prompt)
          assert out.zones.stack == []
          unchanged(ev)
        else
          pick = ask(next, :a)

          for second <- [true, false] do
            {out, ev} = answer(pick, second)
            j = if second, do: 1, else: 0
            if second, do: delta(ev, id, lower.triggering_object_id, :a), else: unchanged(ev)
            assert counters(out, lower.triggering_object_id) == amount(j)
            assert counters(out, upper.triggering_object_id) == amount(k)
            assert counters(out, id) == Map.put(amount(n - k - j), "charge", 2)
            assert out.zones.stack == []
          end
        end
      end
    end
  end

  test "CR 702.58b repeated instances enter and decide separately", c do
    s = start(%{hand: [scout(c.lib, "Graft 1\nGraft 1"), entry("Memnite")]})
    {first, _} = cast(s)
    assert [id] = first.zones.battlefield
    assert counters(first, id) == amount(2)
    {order, _} = cast(first)
    assert [to] = order.zones.battlefield -- [id]
    assert %{kind: :order_triggers, options: %{trigger_ids: [x, y]}} = order.pending_prompt
    {stack, _} = answer(order, [x, y])

    for one <- [true, false], two <- [true, false] do
      {second, _} = stack |> ask(:a) |> answer(one)
      {done, _} = second |> ask(:a) |> answer(two)
      n = Enum.count([one, two], & &1)
      assert counters(done, id) == amount(2 - n)
      assert counters(done, to) == amount(n)
    end
  end

  test "Stifle, bounce either endpoint or strip Graft after the trigger is on the stack" do
    for {name, which} <- [
          {"Stifle", :trigger},
          {"Unsummon", :source},
          {"Unsummon", :recipient},
          {"Turn to Frog", :source}
        ] do
      s =
        start(%{
          battlefield: [marked("Vigean Hydropon", 2)],
          hand: [entry("Memnite"), free(name)]
        })

      [id] = s.zones.battlefield
      {stack, _} = cast(s)
      assert [to] = stack.zones.battlefield -- [id]
      assert [trigger] = stack.zones.stack
      target = Map.fetch!(%{source: id, recipient: to, trigger: trigger}, which)
      {resolved, _} = cast(stack, target)

      case name do
        "Turn to Frog" ->
          {out, ev} = resolved |> ask(:a) |> answer(true)
          delta(ev, id, to, :a)
          assert counters(out, to) == amount(1)

        "Stifle" ->
          assert resolved.zones.stack == []
          assert counters(resolved, id) == counters(s, id)
          assert counters(resolved, to) == %{}

        "Unsummon" ->
          {done, ev} = pass(resolved)
          assert is_nil(done.pending_prompt)
          unchanged(ev)
          assert done.zones.stack == []

          if which == :source,
            do: assert(counters(done, to) == %{}),
            else: assert(counters(done, id) == counters(s, id))
      end
    end
  end

  test "new object after a blink has its own choice and never inherits the old one" do
    s =
      start(%{
        hand: [entry("Memnite")],
        battlefield: [marked(@land, 2), entry("Eldrazi Displacer")]
      })

    [id, blink] = s.zones.battlefield
    {stack, _} = cast(s)
    assert [to] = stack.zones.battlefield -- s.zones.battlefield
    stack = put_in(stack.players.a.mana_pool, ManaPool.add(ManaPool.new(), :C, 3))
    {target, _} = act(stack, :a, {:activate_ability, blink, {:line, 2}})
    {pay, _} = answer(target, [{:object, to}])
    {blinking, _} = answer(pay, %{pay: %{C: 3}})
    {new_stack, _} = pass(blinking)
    assert [new] = new_stack.zones.battlefield -- s.zones.battlefield
    assert new != to
    assert new_stack.objects[new].entity_id == stack.objects[to].entity_id
    assert length(new_stack.zones.stack) == 2
    {old, _} = new_stack |> ask(:a) |> answer(false)
    {done, events} = pass(old)
    assert is_nil(done.pending_prompt)
    assert done.zones.stack == []
    unchanged(events)
    assert counters(done, new) == %{}
    assert counters(done, id) == counters(s, id)
  end

  test "stealing either object neither transfers the decision nor prevents the move" do
    for which <- [:source, :recipient] do
      s =
        start(
          %{hand: [entry("Memnite")], battlefield: [marked("Vigean Hydropon", 2)]},
          %{b: %{hand: [free("Turn Against")]}}
        )

      [id] = s.zones.battlefield
      {stack, _} = cast(s)
      assert [to] = stack.zones.battlefield -- [id]
      {priority, _} = act(stack, :a, :pass_priority)
      target = if which == :source, do: id, else: to
      {stolen, _} = cast(priority, target)
      assert Characteristics.get!(stolen, target).controller_id == :b
      {done, ev} = stolen |> ask(:a) |> answer(true)
      delta(ev, id, to, :a)
      assert counters(done, id) == Map.put(amount(1), "charge", 2)
      assert counters(done, to) == amount(1)
    end
  end

  defp competing do
    s =
      start(%{hand: [entry("Memnite")], battlefield: [entry("Doubling Season")]}, %{
        b: %{battlefield: [marked(@land, 2)]},
        c: %{battlefield: [entry("Vorinclex, Monstrous Raider")]},
        d: %{}
      })

    [_, id, _] = s.zones.battlefield
    {stack, _} = cast(s)
    assert [to] = stack.zones.battlefield -- s.zones.battlefield
    choice = ask(stack, :b)
    {pending, ev} = answer(choice, true)
    unchanged(ev)

    assert %{kind: :choose_replacement, player_id: :a, options: %{candidates: [_, _]}} =
             pending.pending_prompt

    assert counters(pending, id) == counters(s, id)
    assert counters(pending, to) == %{}
    {choice, pending, id, to}
  end

  test "recipient orders doubling and halving, the acting player removes just one" do
    {_, pending, id, to} = competing()

    for c <- pending.pending_prompt.options.candidates do
      {done, ev} = answer(pending, c.id)
      n = if c.source_name == "Doubling Season", do: 1, else: 0
      assert done.zones.stack == []
      assert counters(done, id) == Map.put(amount(1), "charge", 2)
      assert counters(done, to) == amount(n)
      delta(ev, id, to, :b, n)
    end
  end

  test "departure before commitment cannot leave either side of a move behind" do
    {decision, pending, id, to} = competing()

    for state <- [decision, pending], pid <- [:a, :b] do
      {done, events} = act(state, pid, :concede)
      assert %{player_id: ^pid} = single_event!(events, Events.PlayerConceded)
      assert done.players[pid].lost?
      assert is_nil(done.pending_prompt)
      assert done.zones.stack == []
      unchanged(events)

      if pid == :a,
        do: assert(counters(done, id) == counters(state, id)),
        else: assert(counters(done, to) == %{})
    end
  end

  test "an unrelated departure retains the may decision and a lost multiplier forces the remaining choice" do
    {decision, pending, id, to} = competing()
    {kept, ev} = act(decision, :d, :concede)
    assert %{id: prompt, player_id: :b} = kept.pending_prompt
    assert prompt == decision.pending_prompt.id
    unchanged(ev)
    {declined, ev} = answer(kept, false)
    assert declined.zones.stack == []
    unchanged(ev)

    {done, events} = act(pending, :c, :concede)
    assert %{player_id: :c} = single_event!(events, Events.PlayerConceded)
    assert is_nil(done.pending_prompt)
    delta(events, id, to, :b, 2)
    assert counters(done, id) == Map.put(amount(1), "charge", 2)
    assert counters(done, to) == amount(2)
    assert done.zones.stack == []
  end
end
