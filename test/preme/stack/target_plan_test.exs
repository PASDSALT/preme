defmodule Preme.Stack.TargetPlanTest do
  use ExUnit.Case, async: true
  alias Preme.Stack.TargetPlan

  # Deliberately different from slot name order. The same player may appear twice.
  @slots [%{id: :t2, divide: 2}, %{id: :t1, divide: nil}, %{id: :t3, divide: :x}]

  defp cases do
    for a <- [:missing, [], [player: :a]],
        b <- [:missing, [], [player: :b]],
        c <- [:missing, [], [player: :a]],
        source <- [
          %{spell_id: 7, target_specs: @slots},
          %{source_oid: 9, stack_oid: 7, ability: %{targets: @slots}}
        ] do
      answers = [a, b, c]

      chosen =
        for {s, refs} <- Enum.zip(@slots, answers), refs != :missing, into: %{}, do: {s.id, refs}

      {answers, Map.merge(source, %{chosen_targets: chosen, x_value: 3})}
    end
  end

  test "an activated ability can target its source while excluding itself on the stack" do
    for {_, action} <- cases() do
      ctx = TargetPlan.context(:a, action)
      assert ctx.stack_object_id == 7
      assert ctx.source_object_id == if(Map.has_key?(action, :spell_id), do: 7, else: 9)
      assert ctx.chosen_targets == action.chosen_targets
      assert ctx.x_value == 3
    end
  end

  test "recheck only the answered prefix, including explicit empty choices, before payment" do
    for {answers, action} <- cases() do
      for kind <- [:choose_targets, :divide_among_targets] do
        checks = TargetPlan.rechecks(kind, action)
        assert length(checks) == (Enum.find_index(answers, &(&1 == :missing)) || 3)

        for {{spec, refs, prior}, i} <- Enum.with_index(checks) do
          assert spec == Enum.at(@slots, i)
          assert refs == Enum.at(answers, i)
          assert prior == Map.take(action.chosen_targets, Enum.take([:t2, :t1, :t3], i))
        end
      end

      assert TargetPlan.rechecks(:pay_mana, action) == []
    end
  end

  test "divide only nonempty slots with a declared total, preserving their order" do
    for {[a, _, c], action} <- cases() do
      expected =
        for {slot, answer} <- [{:t2, a}, {:t3, c}], answer not in [:missing, []], do: slot

      assert Enum.map(TargetPlan.divisions(action), & &1.id) == expected
    end
  end

  test "a repeated target appears only once for becomes-targeted triggers" do
    for {answers, action} <- cases() do
      recipients = TargetPlan.recipients(action)
      assert Enum.uniq(recipients) == recipients

      assert MapSet.new(recipients) ==
               MapSet.new(for refs <- answers, is_list(refs), r <- refs, do: r)
    end
  end

  test "a trigger action with base_context merges chosen_targets and supports rechecks and divisions" do
    base = %{controller_id: :a, source_object_id: 11, stack_object_id: nil, x_value: 4}
    action = %{target_specs: @slots, chosen_targets: %{t2: [{:player, :b}]}, base_context: base}
    ctx = TargetPlan.context(:a, action)
    assert ctx.source_object_id == 11
    assert ctx.chosen_targets == %{t2: [{:player, :b}]}
    assert [{%{id: :t2}, [{:player, :b}], %{}}] = TargetPlan.rechecks(:choose_targets, action)
    assert [%{id: :t2}] = TargetPlan.divisions(action)
  end
end
