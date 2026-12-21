defmodule Preme.Combat.DamageTest do
  use ExUnit.Case, async: true
  alias Preme.Combat.{DamageAssignment, DamageStep}

  test "all changes in strike abilities between steps" do
    sets = [[], [:first_strike], [:double_strike], [:first_strike, :double_strike]]

    for before <- sets, after_step <- sets do
      initial = MapSet.new(before)
      now = MapSet.new(after_step)
      fast = DamageStep.strikes_first?(initial)
      assert fast == (before != [])
      assert DamageStep.eligible?(:first_strike, fast, initial) == fast

      assert DamageStep.eligible?(:regular, fast, now) ==
               (before == [] or :double_strike in after_step)
    end
  end

  test "a single blocker prompts exactly when more than one division can be legal" do
    target = {:player, :bob}

    for power <- 1..4,
        toughness <- 1..5,
        marked <- 0..3,
        dt <- [true, false],
        other <- 0..4,
        other_dt <- [true, false] do
      attacker = %{power: power, deathtouch?: dt, trample?: true, target: target}
      blockers = %{3 => {toughness, marked}}

      legal =
        Enum.filter(0..power, fn n ->
          n == power or marked + n + other >= toughness or (n > 0 and dt) or
            (other > 0 and other_dt)
        end)

      offer = DamageAssignment.offer(attacker, [3], blockers, [{other, other_dt}])
      assert match?({:ok, _}, offer) == length(legal) > 1

      if match?({:ok, _}, offer) do
        {:ok, spec} = offer

        for n <- 0..power do
          dist = %{3 => n, target => power - n}
          assert {:ok, _} = DamageAssignment.validate(%{1 => dist}, %{1 => spec})
          sources = %{1 => {dist, dt}, 2 => {%{3 => other}, other_dt}}
          result = DamageAssignment.check_trample(%{1 => spec}, blockers, sources)
          assert result == :ok == n in legal
        end
      end
    end
  end

  test "a planeswalker target is distinct from a bare blocker and each blocker needs lethal" do
    target = {:object, 7}
    attacker = %{power: 4, deathtouch?: false, trample?: true, target: target}
    blockers = %{3 => {2, 0}, 4 => {1, 0}}
    {:ok, spec} = DamageAssignment.offer(attacker, [3, 4], blockers, [])
    specs = %{1 => spec}

    for a <- 0..5, b <- 0..5, c <- 0..5 do
      dist = %{3 => a, 4 => b, target => c}
      result = DamageAssignment.validate(%{1 => dist}, specs)
      assert match?({:ok, _}, result) == (a + b + c == 4)

      if a + b + c == 4 do
        check = DamageAssignment.check_trample(specs, blockers, %{1 => {dist, false}})
        assert check == :ok == (c == 0 or (a >= 2 and b >= 1))
      end
    end

    assert {:error, {:illegal_damage_recipient, 7}} =
             DamageAssignment.validate(%{1 => %{7 => 4}}, specs)

    assert {:error, :damage_assignment_attacker_mismatch} =
             DamageAssignment.validate(%{2 => %{}}, specs)

    for amount <- [-1, 1.0, nil] do
      assert {:error, {:invalid_damage_amount, ^amount}} =
               DamageAssignment.validate(%{1 => %{3 => amount}}, specs)
    end
  end
end
