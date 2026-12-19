defmodule Preme.VintageBlockerLimitTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  import Preme.Test.Vintage
  alias Preme.{ContinuousEffect, Events}

  @names [
    "Bristling Boar",
    "Charging Rhino",
    "Huang Zhong, Shu General",
    "Ironhoof Ox",
    "Norwood Riders",
    "Professional Wrestler",
    "Safewright Cavalry",
    "Stalking Tiger",
    "Sunder Shaman",
    "Tenacious Tosk"
  ]

  for name <- @names do
    test "#{name} accepts zero or one blocker and rejects two or three before committing" do
      {s, [a], [x, y, z]} = combat([entry(unquote(name))], List.duplicate(entry("Bear Cub"), 3))
      assert {:error, {:too_many_blockers, ^a}} = declare(s, %{x => a, y => a, z => a})
      assert {:error, {:too_many_blockers, ^a}} = declare(s, %{x => a, y => a})
      assert {:ok, open, _} = declare(s, %{})
      refute MapSet.member?(open.combat.blocked_attackers, a)

      for id <- [x, y, z] do
        assert {:ok, blocked, events} = declare(s, %{id => a})
        assert MapSet.member?(blocked.combat.blocked_attackers, a)
        assert single_event!(events, Events.DeclareBlockers).blockers == %{id => [a]}
      end
    end
  end

  test "two attacking copies can each receive a different blocker" do
    {s, [a, b], [x, y]} =
      combat(List.duplicate(entry("Stalking Tiger"), 2), List.duplicate(entry("Bear Cub"), 2), 2)

    for id <- [a, b] do
      assert {:error, {:too_many_blockers, ^id}} = declare(s, %{x => id, y => id})
    end

    assert {:ok, out, events} = declare(s, %{x => a, y => b})
    assert single_event!(events, Events.DeclareBlockers).blockers == %{x => [a], y => [b]}
    assert out.combat.blocked_by == %{a => [x], b => [y]}
    assert out.combat.blocked_attackers == MapSet.new([a, b])
  end

  test "an idle Rhino and defending Oxen leave an unrestricted attacker's blocks alone" do
    {s, [a, _idle], [x, y]} =
      combat(
        [entry("Hill Giant"), entry("Charging Rhino")],
        List.duplicate(entry("Ironhoof Ox"), 2)
      )

    assert {:ok, out, events} = declare(s, %{x => a, y => a})
    assert single_event!(events, Events.DeclareBlockers).blockers == %{x => [a], y => [a]}
    assert Enum.sort(out.combat.blocked_by[a]) == Enum.sort([x, y])
  end

  test "gaining a limit after declaration leaves both blockers in combat through damage" do
    {s, [a], [x, y]} = combat([entry("Hill Giant")], List.duplicate(entry("Bear Cub"), 2))
    assert {:ok, blocked, _} = declare(s, %{x => a, y => a})

    # Model the resolution of a grant after blockers have been declared.
    grant = %ContinuousEffect{
      id: 42,
      timestamp: 42,
      controller_id: :a,
      affected_object_ids: MapSet.new([a]),
      duration: :until_end_of_turn,
      modifications: [{:rule, :max_one_blocker}]
    }

    changed = %{blocked | continuous_effects: [grant | blocked.continuous_effects]}
    assert Preme.Projection.omniscient(changed).objects[a].max_one_blocker?
    assert {:ok, waiting, _} = checked_action(changed, :a, :pass_priority)

    assert {:awaiting_input, :a, %{kind: :assign_combat_damage}, damage, _} =
             checked_action(waiting, :b, :pass_priority)

    assert {:ok, out, events} = checked_action(damage, :a, {:respond, %{a => %{x => 2, y => 1}}})

    hits =
      for %Events.DealDamage{source_id: id, target: {:object, ^a}, amount: 2} <- events, do: id

    assert Enum.sort(hits) == Enum.sort([x, y])
    assert out.objects[y].damage_marked == 1
    assert out.players.b.life == 20
  end

  test "a larger unrestricted block cannot hide an illegal pair on Charging Rhino" do
    {s, [a, b], [x, y, z, u, v]} =
      combat(
        [entry("Charging Rhino"), entry("Hill Giant")],
        List.duplicate(entry("Bear Cub"), 5),
        2
      )

    assert {:error, {:too_many_blockers, ^a}} =
             declare(s, %{x => a, y => a, z => b, u => b, v => b})

    assert {:ok, out, _} = declare(s, %{x => a, z => b, u => b, v => b})
    assert out.combat.blocked_by[a] == [x]
    assert Enum.sort(out.combat.blocked_by[b]) == Enum.sort([z, u, v])
  end

  test "one blocker may guard two restricted attackers, but a second cannot join either" do
    guard = modified("Bear Cub", [{:rule, {:block_additional, 1}}])

    {s, [a, b], [x, y]} =
      combat(List.duplicate(entry("Stalking Tiger"), 2), [guard, entry("Bear Cub")], 2)

    assert {:ok, _, events} = declare(s, %{x => [a, b]})
    assert single_event!(events, Events.DeclareBlockers).blockers == %{x => [a, b]}

    for id <- [a, b] do
      assert {:error, {:too_many_blockers, ^id}} = declare(s, %{x => [a, b], y => id})
    end
  end

  test "losing abilities before declaration removes the restriction" do
    {s, [a], [x, y]} = combat([entry("Norwood Riders")], List.duplicate(entry("Bear Cub"), 2))

    loss = %ContinuousEffect{
      id: 42,
      timestamp: 42,
      controller_id: :b,
      affected_object_ids: MapSet.new([a]),
      duration: :until_end_of_turn,
      modifications: [{:layer6, :lose_all_abilities}]
    }

    assert {:ok, _, _} = declare(%{s | continuous_effects: [loss]}, %{x => a, y => a})
  end

  property "changing attacker order and blocker identities preserves the local limit" do
    check all(
            name <- member_of(@names),
            first <- boolean(),
            n <- integer(2..7),
            i <- integer(0..(n - 1)),
            max_runs: 32
          ) do
      pair = [entry(name), entry("Hill Giant")]

      {s, ids, bs} =
        combat(
          if(first, do: pair, else: Enum.reverse(pair)),
          List.duplicate(entry("Bear Cub"), n),
          2
        )

      [a, b] = if first, do: ids, else: Enum.reverse(ids)
      {one, rest} = List.pop_at(bs, i)
      split = Map.put(Map.new(rest, &{&1, b}), one, a)
      assert {:ok, _, _} = declare(s, split)
      assert {:error, {:too_many_blockers, ^a}} = declare(s, Map.put(split, hd(rest), a))
    end
  end

  # Each of three ordinary blockers independently chooses neither, left, or right.
  # Enumerate all legal declarations first, then maximize satisfied requirements.
  test "CR 509.1b-c agrees with exhaustive assignment and requirement scoring" do
    for menace <- [false, true], left <- [false, true], right <- [false, true] do
      mods = if menace, do: [{:layer6, {:grant_keyword, :menace}}], else: []

      attackers = [
        modified("Norwood Riders", mods ++ required(left)),
        modified("Hill Giant", required(right))
      ]

      {s, [a, b], bs} = combat(attackers, List.duplicate(entry("Bear Cub"), 3), 2)
      choices = [nil, a, b]

      rows =
        for x <- choices, y <- choices, z <- choices do
          targets = [x, y, z]
          count = Enum.count(targets, &(&1 == a))
          allowed = if menace, do: count == 0, else: count in [0, 1]
          score = Enum.count([left and a in targets, right and b in targets], & &1)
          answer = Map.new(Enum.reject(Enum.zip(bs, targets), fn {_, id} -> is_nil(id) end))
          {answer, allowed, score}
        end

      best = Enum.max(for {_, true, n} <- rows, do: n)

      for {answer, allowed, n} <- rows do
        result = declare(s, answer)

        if allowed and n == best do
          assert {:ok, out, _} = result
          assert out.combat.blocked_attackers == MapSet.new(Map.values(answer))
        else
          assert {:error, _} = result
        end
      end
    end
  end

  defp required(true), do: [{:rule, :must_be_blocked}]
  defp required(false), do: []
  defp modified(name, []), do: entry(name)

  defp modified(name, mods) do
    base = card(name)
    extra = %{id: {:line, 9}, line: 9, kind: :static, filter: :self, modifications: mods}
    %{card_def: %{base | abilities: base.abilities ++ [extra]}}
  end

  defp declare(s, answer), do: checked_action(s, :b, {:respond, answer})
end
