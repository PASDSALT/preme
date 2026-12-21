defmodule Preme.VintageCompanyTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  import Preme.Test.CopyCost, only: [passes: 1, reply: 2]
  alias Preme.Engine

  @attack [
    "Pet Sehlat",
    "Trusty Companion",
    "Raging Kronch",
    "Bonded Construct",
    "Militia Rallier"
  ]
  @both [
    "Loyal Pegasus",
    "Ember Beast",
    "Wojek Bodyguard",
    "Mogg Flunkies",
    "Bonded Horncrest",
    "Jackal Familiar"
  ]

  defp begin_attack(names) do
    assert {:ok, s, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b],
               step: :beginning_of_combat,
               players: %{a: %{battlefield: Enum.map(names, &entry/1)}, b: %{}}
             })

    passes(s)
  end

  for name <- @attack ++ @both do
    test "#{name} needs another declared attacker" do
      name = unquote(name)
      solo = begin_attack([name])
      assert solo.pending_prompt.options.candidates == []
      assert {:ok, _, _} = checked_action(solo, :a, {:respond, %{}})
      s = begin_attack([name, "Hill Giant"])
      [a, b] = s.zones.battlefield

      assert {:error, {:cant_attack_alone, ^a}} =
               checked_action(s, :a, {:respond, %{a => {:player, :b}}})

      out = reply(s, %{a => {:player, :b}, b => {:player, :b}})
      assert map_size(out.combat.attackers) == 2
    end

    test "#{name} checks its own blocking clause" do
      name = unquote(name)
      {s, [a], [b, c]} = combat([entry("Bear Cub")], [entry(name), entry("Hill Giant")])
      check_solo(s, a, b, name in @both)
      assert {:ok, out, _} = checked_action(s, :b, {:respond, %{b => a, c => a}})
      assert a in out.combat.blocked_attackers
    end
  end

  defp check_solo(s, a, b, true) do
    assert {:error, {:cant_block_alone, ^b}} = checked_action(s, :b, {:respond, %{b => a}})
  end

  defp check_solo(s, a, b, false) do
    assert {:ok, _, _} = checked_action(s, :b, {:respond, %{b => a}})
  end

  test "two restricted creatures can attack and block together" do
    group = [entry("Ember Beast"), entry("Mogg Flunkies")]
    {s, [a, b], [c, d]} = combat(group, group, 2)
    assert {:ok, out, _} = checked_action(s, :b, {:respond, %{c => a, d => b}})
    assert MapSet.new([a, b]) == out.combat.blocked_attackers
  end

  defp with_rules(name, rules) do
    base = card(name)

    extra = %{
      id: {:line, 8},
      line: 8,
      kind: :static,
      filter: :self,
      modifications: Enum.map(rules, &{:rule, &1})
    }

    %{card_def: %{base | abilities: base.abilities ++ [extra]}}
  end

  test "one creature assigned twice is still a lone blocker" do
    guard = with_rules("Ember Beast", [{:block_additional, 1}])
    {s, [a, b], [c]} = combat([entry("Bear Cub"), entry("Bear Cub")], [guard], 2)
    assert {:error, {:cant_block_alone, ^c}} = checked_action(s, :b, {:respond, %{c => [a, b]}})
  end

  test "a mandatory block needs a legal partner even under a one-blocker limit" do
    source = with_rules("Bear Cub", [:max_one_blocker, :must_be_blocked])
    pair = [entry("Ember Beast"), entry("Mogg Flunkies")]
    {solo, _, _} = combat([source], pair)
    assert {:ok, _, _} = checked_action(solo, :b, {:respond, %{}})
    {s, [a, b], [x, y]} = combat([source, entry("Bear Cub")], pair, 2)
    assert {:error, :must_be_blocked_requirement_unmet} = checked_action(s, :b, {:respond, %{}})
    assert {:ok, _, _} = checked_action(s, :b, {:respond, %{x => a, y => b}})
  end

  test "a restricted flyer must reserve one block to join a companion against menace" do
    flyer = with_rules("Wind Drake", [:must_be_blocked])
    guard = with_rules("Loyal Pegasus", [{:block_additional, 1}])

    {s, [a, b, menace], [x, y]} =
      combat([flyer, flyer, entry("Boggart Brute")], [guard, entry("Bear Cub")], 3)

    assert {:error, :must_be_blocked_requirement_unmet} = checked_action(s, :b, {:respond, %{}})

    for id <- [a, b] do
      assert {:ok, _, _} = checked_action(s, :b, {:respond, %{x => [id, menace], y => menace}})
    end

    assert {:error, {:cant_block_alone, ^x}} = checked_action(s, :b, {:respond, %{x => [a, b]}})
  end
end
