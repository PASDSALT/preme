defmodule Preme.Triggers.DefinitionTest do
  use ExUnit.Case, async: true

  alias Preme.Events

  alias Preme.Triggers.{
    Combat,
    Damage,
    DamageBatch,
    Definition,
    Departure,
    Observation,
    Occurrences
  }

  test "every recorded predicate belongs to its registered domain and observation pass" do
    recorded =
      for domain <- Definition.domains(),
          %{head: [head | _]} <- domain.__manifest_clauses__()["extract_subjects/3"] do
        [_, tag] = Regex.run(~r/^\{?:(\w+)/, head)
        matcher = String.to_existing_atom(tag)
        assert {^domain, _} = Definition.lookup(matcher)
        assert Observation.matcher_in_pass?(matcher, domain == Departure)
        refute Observation.matcher_in_pass?(matcher, domain != Departure)
        matcher
      end

    assert Enum.sort(Enum.uniq(recorded)) == Enum.sort(Definition.matchers())
  end

  test "overlap depends on the occurrence key even when payloads differ" do
    a = {{:object, 1}, :first}
    b = {{:object, 1}, :second}
    assert Occurrences.union([{:draw, [a]}, {:draw, [b, b]}]) == [a, b]
    assert Occurrences.union([{:entry, [a]}, {:placement, [a]}]) == [a, a]
  end

  test "damage selects compatible predicates once per source or per hit" do
    hits =
      for target <- [{:object, 1}, {:object, 2}, {:player, :a}],
          do: %Events.DealDamage{source_id: 3, amount: 2, combat?: true, target: target}

    batch = DamageBatch.new(Enum.with_index(hits, &{&2, &1}))

    select = fn arms ->
      for key <- DamageBatch.candidates(batch, Definition.units({:any_of, arms}, Damage)),
          match <- Occurrences.select(arms, Damage.payload(batch, key), %{}),
          do: match
    end

    for arms <- [
          [{:damage, {:either, :any}}, {:damage, {:combat, :any}}],
          [{:damage, {:combat, :any}}, {:damage, {:either, :any}}]
        ] do
      assert [{{:object, 3}, %{amount: 6}}] = select.(arms)
    end

    assert Enum.sort(
             Enum.map(
               select.([{:damage, {:combat, :player}}, {:damage, {:combat, :creature}}]),
               &elem(&1, 0)
             )
           ) ==
             Enum.sort([{:object, 3}, {:combat_pair, 3, 1}, {:combat_pair, 3, 2}])
  end

  test "CR 700.1 all two-by-three block assignments give the right individuals and pairs" do
    for mask <- 0..63 do
      pairs =
        for b <- 1..2,
            a <- 3..5,
            Bitwise.band(mask, Bitwise.bsl(1, (b - 1) * 3 + a - 3)) != 0,
            do: {b, a}

      blockers = Enum.group_by(pairs, &elem(&1, 0), &elem(&1, 1))
      event = %Events.DeclareBlockers{player_id: :b, blockers: blockers}

      for {individual, pair, index} <- [
            {:blocks, :blocks_creature, 0},
            {:becomes_blocked, :becomes_blocked_by, 1}
          ] do
        expected = pairs |> Enum.map(&elem(&1, index)) |> Enum.uniq() |> Enum.sort()

        assert Combat.extract_subjects(individual, event, %{}) ==
                 Enum.map(expected, &{{:object, &1}, event})

        ordered = Enum.sort(for p <- pairs, do: {elem(p, index), elem(p, 1 - index)})

        assert Occurrences.select([pair, pair], event, %{}) ==
                 for({x, y} <- ordered, do: {{:combat_pair, x, y}, event})
      end
    end
  end

  test "sacrifice groups follow the pre-departure controller and first event order" do
    moves =
      for id <- 1..3,
          do: %Events.MoveZone{object_id: id, from: :battlefield, to: :exile, reason: :sacrifice}

    for a <- [:a, :b], b <- [:a, :b], c <- [:a, :b], order <- [moves, Enum.reverse(moves)] do
      controllers = %{1 => a, 2 => b, 3 => c}
      chars = Map.new(controllers, fn {id, pid} -> {id, %{controller_id: pid}} end)
      batch = Departure.index(order, %{objects: %{}}, chars)
      groups = Departure.candidates(batch, Definition.units(:sacrificed_batch, Departure))
      pids = Enum.uniq(Enum.map(order, &controllers[&1.object_id]))
      assert Enum.map(groups, &elem(&1, 0)) == Enum.map(pids, &{:group, &1})

      for {{:group, pid}, group} <- groups do
        expected = Enum.filter(order, &(controllers[&1.object_id] == pid))
        assert group.events == expected
        assert group.object_ids == Enum.map(expected, & &1.object_id)
      end

      assert Enum.map(
               Departure.candidates(batch, Definition.units(:sacrificed, Departure)),
               &elem(&1, 1)
             ) == order
    end
  end

  test "a last removal and ordinary removals retain counter multiplicity in either order" do
    for n <- 1..5,
        arms <- [
          [:time_counter_removed, :last_time_counter_removed],
          [:last_time_counter_removed, :time_counter_removed]
        ] do
      event = %Events.RemoveCounter{object_id: 1, kind: "time", amount: n}
      state = %{objects: %{1 => %{counters: %{}}}}
      assert length(Occurrences.select(arms, event, state)) == n

      assert Occurrences.select(
               [:last_time_counter_removed],
               {:earlier_time_removal, event},
               state
             ) == []
    end
  end

  test "each damage predicate filters the same observation independently of query routing" do
    for combat? <- [true, false], target <- [{:player, :b}, {:object, 2}], amount <- [0, 1, 4] do
      hit = %Events.DealDamage{source_id: 1, target: target, combat?: combat?, amount: amount}
      player? = target == {:player, :b}

      for {matcher, qualifies?} <- [
            {{:damage, {:combat, :player}}, combat? and player?},
            {{:damage, {:combat, :creature}}, combat? and not player?},
            {{:damage, {:noncombat, :opponent}}, not combat? and player?}
          ] do
        assert Damage.extract_subjects(matcher, hit, %{ctrl: :a}) != [] ==
                 (qualifies? and amount > 0)
      end
    end
  end

  test "opponent damage needs the observer controller" do
    hit = %Events.DealDamage{source_id: 1, target: {:player, :b}, amount: 1, combat?: false}

    assert_raise MatchError, fn ->
      Damage.extract_subjects({:damage, {:noncombat, :opponent}}, hit, %{})
    end
  end

  test "one entry can produce independent entry and placement observations" do
    event = %Events.MoveZone{
      object_id: 1,
      from: :stack,
      to: :battlefield,
      new_object_id: 2,
      enters_with_counters: %{"charge" => 1}
    }

    arms = [:enters_battlefield, :counters_put]

    assert [{{:object, 2}, ^event}, {{:object, 2}, %Preme.Triggers.CounterBatch{}}] =
             Occurrences.select(arms, event, %{})
  end

  test "source-grouped and opponent-hit damage predicates conflict under any_of" do
    assert {:error, {:ambiguous_trigger_grouping, _}} =
             Definition.validate([{:damage, {:either, :any}}, {:damage, {:noncombat, :opponent}}])

    assert {:error, {:ambiguous_trigger_grouping, _}} =
             Definition.validate([{:damage, {:combat, :any}}, {:damage, {:noncombat, :opponent}}])
  end
end
