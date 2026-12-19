defmodule Preme.VintageIslandTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  import Preme.Test.Vintage
  alias Preme.{ContinuousEffect, Engine, Projection}
  alias Preme.Playtest.Policy
  alias Preme.Playtest.Policy.Heuristic

  @names [
    "Armored Galleon",
    "Deep-Sea Serpent",
    "Ethereal Whiskergill",
    "Hammerhead Shark",
    "Red Cliffs Armada",
    "Sea Monster",
    "Serpent of the Endless Sea",
    "Slipstream Eel",
    "Steam Frigate",
    "Vodalian Serpent",
    "Wu Warship",
    "Zhou Yu, Chief Commander"
  ]

  test "mandatory attacks respect both the required player and the Island restriction" do
    for b <- [true, false], c <- [true, false], must <- [true, false] do
      s = game([entry("Hammerhead Shark")], side(b), side(c))
      [shark | _] = s.zones.battlefield
      s = modify(s, shark, {:rule, {:must_attack_player, :c}})
      s = if must, do: modify(s, shark, {:rule, :must_attack}), else: s
      ready = declare(s)
      view = Projection.for_player(ready, :a)
      opts = view.pending_prompt.options
      {answer, _} = Heuristic.answer_prompt(view, view.pending_prompt, [], %{})

      expected =
        cond do
          c -> %{shark => {:player, :c}}
          b -> %{shark => {:player, :b}}
          true -> %{}
        end

      assert answer == expected
      assert {:ok, _, _} = attack(ready, answer)
      if c, do: assert(opts.targets_by_attacker[shark] == [{:player, :c}])

      if c or (must and b) do
        assert {:error, {:must_attack_requirement_violated, ^shark}} = attack(ready, %{})
      else
        assert {:ok, _, _} = attack(ready, %{})
      end
    end
  end

  test "policy attacks even into a larger blocker when required" do
    s =
      game([entry("Hammerhead Shark"), entry("Bear Cub")], [entry("Island"), entry("Sea Monster")])

    [shark | _] = s.zones.battlefield
    ready = s |> modify(shark, {:rule, :must_attack}) |> declare()
    view = Projection.for_player(ready, :a)
    {answer, _} = Heuristic.answer_prompt(view, view.pending_prompt, [], %{})
    assert answer == %{shark => {:player, :b}}
    assert {:ok, _, _} = attack(ready, answer)
  end

  for name <- @names do
    test "#{name} depends on the opponent's battlefield, independently of other attackers" do
      for land <- ["Plains", "Island", "Tropical Island"] do
        s = game([entry(unquote(name)), entry("Bear Cub"), entry("Island")], [entry(land)])
        [id, cub, _, _] = s.zones.battlefield
        s = declare(s)
        mixed = %{id => {:player, :b}, cub => {:player, :b}}

        if land == "Plains" do
          assert s.pending_prompt.options.candidates == [cub]
          assert {:error, {:illegal_attack_target, ^id, {:player, :b}}} = attack(s, mixed)
          assert {:ok, out, _} = attack(s, Map.delete(mixed, id))
          refute out.objects[id].tapped?
        else
          assert {:ok, out, _} = attack(s, mixed)
          assert out.objects[id].tapped?
          assert out.combat.attackers == mixed
        end
      end
    end
  end

  test "each player and their planeswalker have the same eligibility, even with a mandatory attack" do
    for b <- [false, true], c <- [false, true], must <- [false, true] do
      s = game([entry("Sea Monster")], side(b), side(c))
      [id, bw, _, cw, _] = s.zones.battlefield
      s = if must, do: modify(s, id, {:rule, :must_attack}), else: s
      s = declare(s)
      options = Projection.for_player(s, :a).pending_prompt.options

      legal =
        for {target, true} <- [
              {{:player, :b}, b},
              {{:player, :c}, c},
              {{:object, bw}, b},
              {{:object, cw}, c}
            ],
            do: target

      assert Map.get(options.targets_by_attacker, id, []) == legal

      for target <- [{:player, :b}, {:player, :c}, {:object, bw}, {:object, cw}] do
        if target in legal do
          assert {:ok, out, _} = attack(s, %{id => target})

          assert out.combat.attacker_defenders[id] ==
                   if(target in [{:player, :b}, {:object, bw}], do: :b, else: :c)
        else
          assert {:error, {:illegal_attack_target, ^id, ^target}} = attack(s, %{id => target})
        end
      end

      if must and legal != [] do
        assert {:error, {:must_attack_requirement_violated, ^id}} = attack(s, %{})
      else
        assert {:ok, _, _} = attack(s, %{})
      end
    end
  end

  test "a later legal opponent is offered to the policy and removed on concession" do
    s = game([entry("Sea Monster"), entry("Bear Cub")], [entry("Plains")], [entry("Island")])
    [id, cub | _] = s.zones.battlefield
    s = declare(s)
    view = Projection.for_player(s, :a)
    {answer, _} = Heuristic.answer_prompt(view, view.pending_prompt, [], %{})
    assert answer == %{id => {:player, :c}, cub => {:player, :b}}
    assert {:ok, _, _} = attack(s, answer)
    assert {:awaiting_input, :a, updated, next, _} = checked_action(s, :c, :concede)
    assert updated.options.targets_by_attacker == %{cub => [{:player, :b}]}
    assert {:error, _} = attack(next, answer)
  end

  test "a change of control changes the defending player that qualifies" do
    s = game([entry("Sea Monster")], [entry("Island")], [])
    [id, land] = s.zones.battlefield
    s = s |> modify(land, {:layer2, {:set_controller, {:player, :c}}}) |> declare()
    assert {:error, _} = attack(s, %{id => {:player, :b}})
    assert {:ok, _, _} = attack(s, %{id => {:player, :c}})
  end

  test "loss of abilities lifts the restriction, and later land changes do not undo a declaration" do
    s = game([entry("Sea Monster")], [entry("Plains")])
    [id, land] = s.zones.battlefield
    unrestricted = s |> modify(id, {:layer6, :lose_all_abilities}) |> declare()
    assert {:ok, _, _} = attack(unrestricted, %{id => {:player, :b}})
    island = s |> modify(land, land_type("Island")) |> declare()
    assert {:ok, attacking, _} = attack(island, %{id => {:player, :b}})
    changed = modify(attacking, land, land_type("Plains"))
    assert {:ok, waiting, _} = checked_action(changed, :a, :pass_priority)
    assert {:awaiting_input, :b, block, _, _} = checked_action(waiting, :b, :pass_priority)
    assert block.options.attackers == [id]
  end

  property "tapping, subtype changes and library copies respect the current battlefield subtype" do
    check all(
            name <- member_of(@names),
            land <- member_of(["Plains", "Island", "Tropical Island", "Snow-Covered Island"]),
            tapped <- boolean(),
            change <- member_of([nil, "Island", "Swamp"]),
            max_runs: 36
          ) do
      s = game([entry(name), entry("Island")], [Map.put(entry(land), :tapped?, tapped)])
      [id, _, oid] = s.zones.battlefield
      s = if change, do: modify(s, oid, land_type(change)), else: s
      result = attack(declare(s), %{id => {:player, :b}})

      if (change || land) in ["Island", "Tropical Island", "Snow-Covered Island"] do
        assert {:ok, _, _} = result
      else
        assert {:error, {:illegal_attack_target, ^id, _}} = result
      end
    end
  end

  test "a Shark can block even with no Islands anywhere" do
    {s, [bear], [shark]} = combat([entry("Bear Cub")], [entry("Hammerhead Shark")])
    assert shark in s.pending_prompt.options.candidates
    assert {:ok, s, _} = checked_action(s, :b, {:respond, %{shark => bear}})
    assert MapSet.member?(s.combat.blocked_attackers, bear)
  end

  test "a face-up exiled Island with counters does not allow an attack" do
    other = Map.put(entry("Island"), :counters, %{"time" => 1})

    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        active_player_id: :a,
        step: :beginning_of_combat,
        players: %{a: %{battlefield: [entry("Hammerhead Shark")]}, b: %{exile: [other]}}
      })

    [shark] = s.zones.battlefield
    {:ok, s, _} = checked_action(s, :a, :pass_priority)
    {:awaiting_input, :a, prompt, s, _} = checked_action(s, :b, :pass_priority)
    refute shark in prompt.options.candidates

    assert {:error, {:illegal_attack_target, ^shark, _}} =
             checked_action(s, :a, {:respond, %{shark => {:player, :b}}})
  end

  test "walker and land control, overlapping restrictions and requirements" do
    for land_controller <- [:b, :c],
        walker_controller <- [:b, :c],
        exclude <- [:none, :player, :both],
        must <- [false, true],
        tapped <- [false, true] do
      s =
        game(
          [Map.put(entry("Hammerhead Shark"), :tapped?, tapped)],
          [
            Map.put(entry("Tropical Island"), :tapped?, true),
            Map.put(entry("Elspeth, Knight-Errant"), :counters, %{"loyalty" => 4})
          ],
          []
        )

      [shark, land, walker] = s.zones.battlefield

      s =
        s
        |> modify(land, {:layer2, {:set_controller, {:player, land_controller}}}, :a)
        |> modify(walker, {:layer2, {:set_controller, {:player, walker_controller}}}, :a)

      s = if must, do: modify(s, shark, {:rule, :must_attack}, :b), else: s

      s =
        case exclude do
          :none ->
            s

          :player ->
            modify(s, shark, {:rule, {:cant_attack_player, :controller}}, land_controller)

          :both ->
            modify(
              s,
              shark,
              {:rule, {:cant_attack_player_or_planeswalkers, :controller}},
              land_controller
            )
        end

      s = declare(s)
      opts = Projection.for_player(s, :a).pending_prompt.options
      targets = [{:player, :b}, {:player, :c}, {:object, walker}]

      allowed =
        Enum.filter(targets, fn
          {:player, who} -> not tapped and who == land_controller and exclude == :none
          {:object, _} -> not tapped and walker_controller == land_controller and exclude != :both
        end)

      assert Map.get(opts.targets_by_attacker, shark, []) == allowed

      assert {:ok, _, _} =
               checked_action(s, :a, {:respond, Policy.default_attacks(opts.candidates, opts)})

      for t <- [nil | targets] do
        ok? = if t, do: t in allowed, else: not must or allowed == []
        ans = if t, do: %{shark => t}, else: %{}
        result = checked_action(s, :a, {:respond, ans})
        assert match?({:ok, _, _}, result) == ok?

        if ok? and t != nil do
          {:ok, out, _} = result
          assert out.combat.attacker_defenders[shark] == land_controller
        end
      end
    end
  end

  defp side(island?) do
    [
      Map.put(entry("Elspeth, Knight-Errant"), :counters, %{"loyalty" => 4}),
      entry(if(island?, do: "Island", else: "Plains"))
    ]
  end

  defp game(own, b, c \\ nil) do
    sides = if c, do: [a: own, b: b, c: c], else: [a: own, b: b]

    players =
      Map.new(sides, fn {pid, board} ->
        {pid, %{battlefield: board, library: [entry("Island")]}}
      end)

    assert {:ok, state, _} =
             Engine.from_setup(%{
               turn_order: Keyword.keys(sides),
               active_player_id: :a,
               step: :beginning_of_combat,
               players: players
             })

    state
  end

  defp declare(s) do
    waiting =
      Enum.reduce(Enum.drop(s.turn_order, -1), s, fn pid, state ->
        assert {:ok, next, _} = checked_action(state, pid, :pass_priority)
        next
      end)

    assert {:awaiting_input, :a, %{kind: :declare_attackers}, ready, _} =
             checked_action(waiting, List.last(s.turn_order), :pass_priority)

    ready
  end

  defp attack(s, answer), do: checked_action(s, :a, {:respond, answer})
  defp land_type(subtype), do: {:layer4, {:type_change, %{subtypes: {:set, [subtype]}}}}

  defp modify(s, id, mod, source_controller \\ :a) do
    key = 100 + length(s.continuous_effects)

    effect = %ContinuousEffect{
      id: key,
      timestamp: key,
      controller_id: source_controller,
      affected_object_ids: MapSet.new([id]),
      duration: :until_end_of_turn,
      modifications: [mod]
    }

    %{s | continuous_effects: s.continuous_effects ++ [effect]}
  end
end
