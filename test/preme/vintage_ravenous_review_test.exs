defmodule Preme.VintageRavenousReviewTest do
  use ExUnit.Case, async: true
  import Preme.Test.CopyCost, only: [act: 2, passes: 1, reply: 2]
  import Preme.Test.Vintage
  alias Preme.{CardLoader, Engine, Events, GameState, ManaPool, Templates}

  setup_all do
    %{lib: Templates.load!()}
  end

  defp beast(c, text \\ "Ravenous", cost \\ "{X}{1}{G}") do
    card =
      CardLoader.parse_card(
        %{
          "name" => "Test Beast",
          "oracle_id" => "test-beast-" <> text <> cost,
          "layout" => "normal",
          "type_line" => "Creature — Beast",
          "mana_cost" => cost,
          "power" => "2",
          "toughness" => "2",
          "oracle_text" => text
        },
        c.lib
      )

    assert card.supported?, inspect(card.unsupported_reason)
    %{card_def: card}
  end

  defp start(spell, a \\ %{}, b \\ %{}) do
    a = Map.merge(%{hand: [spell], library: List.duplicate(entry("Forest"), 5)}, a)

    assert {:ok, s, _} =
             Engine.from_setup(%{
               step: :precombat_main,
               players: %{a: a, b: b},
               turn_order: [:a, :b]
             })

    pool = ManaPool.new() |> ManaPool.add(:C, 20) |> ManaPool.add(:G, 1)
    put_in(s.players.a.mana_pool, pool)
  end

  defp cast(s) do
    [id] = s.zones[{:hand, :a}]
    act(s, {:cast_spell, id})
  end

  defp choose(s, x, generic) do
    assert %{kind: :choose_x} = s.pending_prompt
    pay = reply(s, x)
    assert %{kind: :pay_mana, options: %{cost: %{G: 1, generic: ^generic}}} = pay.pending_prompt
    reply(pay, %{pay: %{C: generic, G: 1}})
  end

  defp draw(s) do
    first = act(s, :pass_priority)
    assert {:ok, out, ev} = checked_action(first, :b, :pass_priority)
    assert %Events.DrawCard{player_id: :a, failed?: false} = single_event!(ev, Events.DrawCard)
    assert length(out.zones[{:hand, :a}]) == length(s.zones[{:hand, :a}]) + 1
    out
  end

  defp placed(0), do: %{}
  defp placed(n), do: %{"+1/+1" => n}

  # CR 107.3m, 603.4 and 702.156a. The spell's chosen X supplies both
  # abilities, while the counter replacement changes only the placement.
  test "vary X, final counters, controller of the multiplier and mana paid independently", c do
    spell = beast(c)

    for x <- 0..7,
        {us, them, expected} <- [
          {[], [], x},
          {[entry("Doubling Season")], [], 2 * x},
          {[], [entry("Vorinclex, Monstrous Raider")], div(x, 2)}
        ] do
      s = start(spell, %{battlefield: us}, %{battlefield: them})
      stack = s |> cast() |> choose(x, x + 1)
      assert [spell_id] = stack.zones.stack
      first = act(stack, :pass_priority)
      assert {:ok, entered, events} = checked_action(first, :b, :pass_priority)
      assert [id] = entered.zones.battlefield -- s.zones.battlefield

      assert [%{new_object_id: ^id} = move] =
               for(
                 %Events.MoveZone{from: :stack, object_id: ^spell_id, to: :battlefield} = ev <-
                   events,
                 do: ev
               )

      assert (move.enters_with_counters || %{}) == placed(expected)
      assert entered.objects[id].counters == placed(expected)
      assert entered.zones[{:hand, :a}] == []
      assert entered.pending_prompt == nil
      refute Enum.any?(events, &is_struct(&1, Events.DrawCard))

      if x >= 5 do
        assert [trigger] = entered.zones.stack
        assert entered.objects[trigger].stack_data.source_object_id == id
        assert {:ok, saved} = GameState.from_binary(GameState.to_binary(entered))
        assert draw(saved).zones.stack == []
      else
        assert entered.zones.stack == []
      end
    end
  end

  test "paying twice for X leaves the declared value unchanged and cancellation resets it", c do
    s = start(beast(c, "Ravenous", "{X}{X}{G}"))
    choice = cast(s)
    assert choice |> reply(5) |> reply(:cancel) == s

    for x <- [4, 5] do
      out = choice |> choose(x, 2 * x) |> passes()
      assert [id] = out.zones.battlefield
      assert out.objects[id].counters == placed(x)
      if x == 4, do: assert(out.zones.stack == []), else: assert(draw(out).zones.stack == [])
    end
  end

  defp free(name), do: %{card_def: %{card(name) | mana_cost: %{}, mana_value: 0}}

  defp react(stack, target) do
    [answer] = stack.zones[{:hand, :b}]

    stack
    |> act(:pass_priority)
    |> act({:cast_spell, answer})
    |> reply([{:object, target}])
    |> passes()
  end

  test "Stifle stops the draw without undoing the entry counters", c do
    top = beast(c) |> start(%{}, %{hand: [free("Stifle")]}) |> cast() |> choose(5, 6) |> passes()
    assert [tr] = top.zones.stack
    assert [id] = top.zones.battlefield
    done = react(top, tr)
    assert done.zones.stack == []
    assert done.zones[{:hand, :a}] == []
    assert done.objects[id].counters == placed(5)
  end

  test "a draw survives removal of its source", c do
    top =
      beast(c) |> start(%{}, %{hand: [free("Unsummon")]}) |> cast() |> choose(5, 6) |> passes()

    assert [id] = top.zones.battlefield
    bounced = react(top, id)
    assert bounced.zones.battlefield == []
    assert [_] = bounced.zones.stack
    done = draw(bounced)
    assert length(done.zones[{:hand, :a}]) == 2
    assert done.zones.stack == []
  end

  test "the Casualty copy keeps X, gets counters and draws before the original resolves", c do
    s = start(beast(c, "Casualty 1\nRavenous"), %{battlefield: [entry("Bear Cub")]})
    [bear] = s.zones.battlefield
    top = s |> cast() |> reply(:casualty) |> choose(5, 6) |> reply([bear]) |> passes()
    assert [copy, original] = top.zones.stack
    assert top.objects[copy].kind == :copy
    first = passes(top)
    assert [_, ^original] = first.zones.stack
    assert [child] = first.zones.battlefield
    assert first.objects[child].kind == :token
    assert first.objects[child].counters == placed(5)
    mid = draw(first)
    assert [^original] = mid.zones.stack
    second = passes(mid)
    assert [parent] = second.zones.battlefield -- [child]
    assert second.objects[parent].counters == placed(5)
    assert draw(second).zones.stack == []
  end

  test "the Squad token copies the permanent with no X and the extra cost cannot push X to five",
       c do
    s = start(beast(c, "Ravenous\nSquad {1}"))
    original = s |> cast() |> reply(1) |> choose(4, 6) |> passes()
    assert [parent] = original.zones.battlefield
    assert original.objects[parent].counters == placed(4)
    assert [_] = original.zones.stack
    done = passes(original)
    assert [copy] = done.zones.battlefield -- [parent]
    assert done.objects[copy].kind == :token
    assert done.objects[copy].counters == %{}
    assert done.zones.stack == []
    assert done.zones[{:hand, :a}] == []
  end

  test "two instances yield two placements and two triggers", c do
    ask = beast(c, "Ravenous\nRavenous") |> start() |> cast() |> choose(5, 6) |> passes()
    assert [id] = ask.zones.battlefield
    assert ask.objects[id].counters == placed(10)
    assert %{kind: :order_triggers, options: %{triggers: [a, b]}} = ask.pending_prompt
    assert a.id != b.id

    for order <- [[a.id, b.id], [b.id, a.id]] do
      top = reply(ask, order)
      assert [_, _] = top.zones.stack
      done = top |> draw() |> draw()
      assert done.zones.stack == []
    end
  end

  test "entry as a copy acquires Ravenous and uses the casting spell's X", c do
    spell =
      beast(c, Preme.TestText.line!(:copy_entry))

    s = start(spell, %{}, %{battlefield: [beast(c)]})
    [target] = s.zones.battlefield
    choice = s |> cast() |> choose(5, 6) |> passes()
    assert %{kind: :choose_objects} = choice.pending_prompt
    copied = reply(choice, [target])
    assert [id] = copied.zones.battlefield -- [target]
    assert copied.objects[id].counters == placed(5)
    assert copied.objects[target].counters == %{}
    assert draw(copied).zones.stack == []
    normal = reply(choice, [])
    assert [other] = normal.zones.battlefield -- [target]
    assert normal.objects[other].counters == %{}
    assert normal.zones.stack == []
  end
end
