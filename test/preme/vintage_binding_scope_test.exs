defmodule Preme.VintageBindingScopeTest do
  use ExUnit.Case, async: true
  alias Preme.{Effects.VM, Engine, Events, IR.Validator}
  alias Preme.Test.Branch

  setup do
    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        step: :precombat_main,
        players: %{a: %{}, b: %{}}
      })

    %{state: state}
  end

  defp gain(n), do: {:change_life, :gain, :controller, n}
  defp lose(n), do: {:change_life, :lose, :controller, n}
  defp may(op), do: {:may, :controller, op}

  defp run(state, effect, ctx \\ %{}) do
    assert :ok = Validator.validate_effect(effect, Map.keys(Map.get(ctx, :targets, %{})))
    VM.run(state, effect, Map.put(ctx, :controller_id, :a))
  end

  defp deltas(state, effect, ctx \\ %{}) do
    assert {:ok, _, events} = run(state, effect, ctx)
    for %Events.LifeChange{delta: delta} <- events, do: delta
  end

  test "the next instruction sees the outer binding again", %{state: state} do
    gain = gain({:var_int, :n})
    effect = {:let_int, :n, 2, {:seq, [{:let_int, :n, 3, gain}, gain]}}
    assert {:ok, out, _} = run(state, effect)
    assert out.players.a.life - state.players.a.life == 5
  end

  test "initializer sees its parent and multiple shadows unwind in reverse", %{state: state} do
    n = {:var_int, :n}
    deep = {:let_int, :n, 7, gain(n)}
    middle = {:let_int, :n, n, {:seq, [gain(n), deep, gain(n)]}}
    effect = {:let_int, :n, 3, {:seq, [middle, gain(n)]}}
    assert deltas(state, effect) == [3, 7, 3, 3]
  end

  test "both answers resume inside the body and exit before the next prompt", %{state: state} do
    g = gain({:var_int, :n})
    inner = {:let_int, :n, 3, {:seq, [may(g), g]}}
    effect = {:let_int, :n, 2, {:seq, [inner, may(g), g]}}
    assert {:awaiting_input, :a, _, paused, _} = run(state, effect)
    start = Branch.start(paused)

    for first <- [true, false], second <- [true, false] do
      mid = Branch.reply(start, first)
      assert mid.state.players.a.life == if(first, do: 26, else: 23)
      last = Branch.reply(mid, second)
      assert last.state.players.a.life - mid.state.players.a.life == if(second, do: 4, else: 2)
      assert last.state.pending_prompt == nil
      Branch.assert_replay(start, last)
      Branch.assert_replay(mid, last)
    end
  end

  test "a new variable disappears and an existing caller value survives", %{state: state} do
    local = {:let_int, :temporary, 8, gain(1)}
    effect = {:seq, [{:let_int, :n, 4, local}, may(gain(1))]}
    caller = %{n: 0, unrelated: 9}
    assert {:awaiting_input, :a, prompt, _, _} = run(state, effect, %{env: caller})
    assert {_, _, %{env: ^caller}} = prompt.continuation
  end

  test "event results return after a same-name event or integer body", %{state: state} do
    sum = gain({:sum_life_lost, {:var, :n}})
    inner = {:let, :n, lose(3), sum}
    cross = {:let_int, :n, 4, gain({:var_int, :n})}
    effect = {:let, :n, lose(2), {:seq, [inner, sum, cross, sum]}}
    assert deltas(state, effect) == [-2, -3, 3, 2, 4, 2]
  end

  test "enclosing producer includes inner batches once across a prompt", %{state: state} do
    inner = {:let, :n, may(lose(3)), lose(2)}
    producer = {:seq, [lose(1), inner, {:let_int, :k, 4, lose({:var_int, :k})}]}
    effect = {:let, :n, producer, gain({:sum_life_lost, {:var, :n}})}
    assert {:awaiting_input, :a, _, paused, _} = run(state, effect)
    start = Branch.start(paused)

    for answer <- [true, false] do
      last = Branch.reply(start, answer)
      assert last.state.players.a.life == state.players.a.life
      Branch.assert_replay(start, last)
    end
  end

  test "object shadows restore references as well as legality", %{state: state} do
    count = {:count, {:var, :v}}
    check = {:if, {:cmp, :eq, count, 0}, gain(9), gain(1)}
    ctx = %{targets: %{t1: [], t2: []}, illegal_targets: %{t1: [{:object, 999}]}}

    for {outer, inner, expected} <- [{:t1, :t2, [9]}, {:t2, :t1, [9]}] do
      body = {:seq, [{:let_objects, :v, {:slot, inner}, check}, check]}
      assert deltas(state, {:let_objects, :v, {:slot, outer}, body}, ctx) == expected
    end
  end

  test "a missing integer initializer skips its body without disturbing the outer value", %{
    state: state
  } do
    ctx = %{targets: %{t1: []}, illegal_targets: %{t1: [{:object, 999}]}}
    skip = {:let_int, :n, {:count, {:slot, :t1}}, gain(7)}
    effect = {:let_int, :n, 2, {:seq, [skip, gain({:var_int, :n})]}}
    assert deltas(state, effect, ctx) == [2]
  end

  test "a restored object binding still tracks public moves from the inner body" do
    card = %Preme.CardDefinition{
      layout: :normal,
      oracle_id: "scope",
      name: "Scope",
      types: [:artifact],
      supported?: true
    }

    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        step: :precombat_main,
        players: %{a: %{battlefield: [%{card_def: card}, %{card_def: card}]}, b: %{}}
      })

    [a, b] = state.zones.battlefield
    ctx = %{targets: %{t1: [{:object, a}], t2: [{:object, b}]}}

    inner =
      {:let_objects, :v, {:slot, :t2},
       {:seq,
        [
          {:move_zone, {:var, :v}, :exile, %{}},
          {:move_zone, {:slot, :t1}, :graveyard, %{}}
        ]}}

    effect =
      {:let_objects, :v, {:slot, :t1}, {:seq, [inner, {:move_zone, {:var, :v}, :hand, %{}}]}}

    assert {:ok, _, events} = run(state, effect, ctx)

    assert [{^b, :exile, _}, {^a, {:graveyard, :a}, new_id}, {new_id, {:hand, :a}, _}] =
             for(
               %Events.MoveZone{object_id: id, to: to, new_object_id: dest} <- events,
               do: {id, to, dest}
             )
  end

  test "a delayed body captures only free references, including its initializer", %{state: state} do
    n = {:var_int, :n}
    body = {:seq, [gain(n), {:let_int, :n, 7, gain(n)}, {:let_int, :n, n, gain(n)}, gain(n)]}

    delayed =
      {:create_delayed_trigger, %{event: {:step_begins, :end_step}, body: %{effect: body}}}

    assert {:ok, _, events} = run(state, {:let_int, :n, 2, delayed})

    [saved] =
      for %Events.CreateDelayedTrigger{delayed_trigger: trigger} <- events, do: trigger.effect

    assert deltas(state, saved) == [2, 7, 2, 2]
  end
end
