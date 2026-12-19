defmodule Preme.PaymentPlannerPolicyTest do
  @moduledoc """
  Unit tests for PaymentPlanner policy-optimality fixes (Findings A–E),
  engine-level Elves auto-pay tests, and StreamData property tests comparing
  `Preme.PaymentPlanner.D1Solver` against an independent exhaustive reference
  built directly from docs/CORE.md §23.3.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Preme.Engine
  alias Preme.ManaCost
  alias Preme.ManaPool
  alias Preme.Oracle.Setup
  alias Preme.PaymentPlanner
  alias Preme.PaymentPlanner.D1Solver
  alias Preme.TestCardStore

  @mana_types [:W, :U, :B, :R, :G, :C]
  @colors [:W, :U, :B, :R, :G]

  @default_spend_ctx %{kind: :spell, chars: %{types: [:creature], subtypes: ["Elf"]}}

  setup_all do
    {:ok, store: TestCardStore.default!()}
  end

  # --- Outcome & Source Builders for D1Solver Unit Tests ---

  defp pool_from(units) do
    Enum.reduce(units, ManaPool.new(), fn
      {type, restr, tag}, acc ->
        add_unit_to_pool(acc, type, restr, tag, false)

      {type, restr, tag, snow?}, acc ->
        add_unit_to_pool(acc, type, restr, tag, snow?)
    end)
  end

  defp add_unit_to_pool(acc, type, restr, tag, snow?) do
    on_spend = if is_nil(tag), do: nil, else: %{kind: :copy}

    ManaPool.add_special(acc, type, 1,
      restriction: restr,
      tag: tag,
      on_spend_effect: on_spend,
      snow_source?: snow?
    )
  end

  defp make_outcome(oid, ab_id, units, opts \\ []) do
    mana_added = pool_from(units)
    chosen = Keyword.get(opts, :chosen_mana)
    hybrid = Keyword.get(opts, :hybrid_choice)
    mana_cost = Keyword.get(opts, :mana_cost)
    filter_ctx = Keyword.get(opts, :filter_spend_context)
    land? = Keyword.get(opts, :land?, false)
    creature? = Keyword.get(opts, :creature?, false)
    leaves? = Keyword.get(opts, :leaves_self?, false)
    counters? = Keyword.get(opts, :removes_self_counters?, false)

    %{
      oid: oid,
      ab_id: ab_id,
      land?: land?,
      creature?: creature?,
      chosen_mana: chosen,
      hybrid_choice: hybrid,
      mana_cost: mana_cost,
      filter_spend_context: filter_ctx,
      mana_added: mana_added,
      total_yield: length(units),
      object_costs: [],
      taps_self?: not leaves?,
      leaves_self?: leaves?,
      removes_self_counters?: counters?,
      alters_battlefield?: leaves?,
      d1_self_only?: true,
      auto_eligible?: not leaves? and not counters? and is_nil(mana_cost),
      lands_only_eligible?: land? and not leaves? and not counters? and is_nil(mana_cost)
    }
  end

  defp single_src(oid, land?, creature?, outcomes) do
    %{
      kind: :single,
      oid: oid,
      land?: land?,
      creature?: creature?,
      outcomes: outcomes
    }
  end

  defp bundle_src(oid, land?, creature?, outcome) do
    %{
      kind: :bundle,
      oid: oid,
      land?: land?,
      creature?: creature?,
      outcome: outcome
    }
  end

  defp bundle_choice_src(oid, land?, creature?, outcomes) do
    %{
      kind: :bundle_choice,
      oid: oid,
      land?: land?,
      creature?: creature?,
      outcomes: outcomes
    }
  end

  defp filter_src(oid, land?, creature?, filter_ctx, outcomes) do
    %{
      kind: :filter,
      oid: oid,
      land?: land?,
      creature?: creature?,
      filter_spend_context: filter_ctx,
      outcomes: outcomes
    }
  end

  defp activated_oids(plan) do
    plan.activations |> Enum.map(&elem(&1, 0)) |> Enum.sort()
  end

  # --- Findings A to E Unit Tests ---

  describe "Finding A: once-per-activation bundle charge" do
    test "Elves board: {2}{G} taps Forest + Archdruid (leaves Llanowar Elves untapped, 0 floating); {1}{G} taps Archdruid alone" do
      forest =
        single_src(1, true, false, [
          make_outcome(1, :tap_g, [{:G, nil, nil}], land?: true)
        ])

      llanowar =
        single_src(2, false, true, [
          make_outcome(2, :tap_g, [{:G, nil, nil}], creature?: true)
        ])

      archdruid =
        bundle_src(
          3,
          false,
          true,
          make_outcome(3, :tap_gg, [{:G, nil, nil}, {:G, nil, nil}], creature?: true)
        )

      sources = [forest, llanowar, archdruid]

      assert {:ok, plan_2g} =
               D1Solver.solve(
                 ManaPool.new(),
                 sources,
                 %{generic: 2, G: 1},
                 @default_spend_ctx,
                 false
               )

      assert activated_oids(plan_2g) == [1, 3]
      assert plan_2g.allocation == %{G: 3}

      assert {:ok, plan_1g} =
               D1Solver.solve(
                 ManaPool.new(),
                 sources,
                 %{generic: 1, G: 1},
                 @default_spend_ctx,
                 false
               )

      assert activated_oids(plan_1g) == [3]
      assert plan_1g.allocation == %{G: 2}
    end

    test "Sol Ring + two Plains paying {3} taps Plains 1 + Sol Ring (leaves Plains 2 untapped, 0 floating)" do
      plains_1 =
        single_src(1, true, false, [make_outcome(1, :tap_w, [{:W, nil, nil}], land?: true)])

      plains_2 =
        single_src(2, true, false, [make_outcome(2, :tap_w, [{:W, nil, nil}], land?: true)])

      sol_ring =
        bundle_src(
          3,
          false,
          false,
          make_outcome(3, :tap_cc, [{:C, nil, nil}, {:C, nil, nil}])
        )

      assert {:ok, plan} =
               D1Solver.solve(
                 ManaPool.new(),
                 [plains_1, plains_2, sol_ring],
                 %{generic: 3},
                 @default_spend_ctx,
                 false
               )

      assert activated_oids(plan) == [1, 3]
      assert plan.allocation == %{W: 1, C: 2}
    end

    test ":bundle_choice any-combination source charged once per activation beats tapping an extra creature" do
      forest =
        single_src(1, true, false, [make_outcome(1, :tap_g, [{:G, nil, nil}], land?: true)])

      rock =
        bundle_choice_src(2, false, false, [
          make_outcome(2, :combo, [{:W, nil, nil}, {:W, nil, nil}], chosen_mana: [:W, :W]),
          make_outcome(2, :combo, [{:W, nil, nil}, {:G, nil, nil}], chosen_mana: [:W, :G]),
          make_outcome(2, :combo, [{:G, nil, nil}, {:G, nil, nil}], chosen_mana: [:G, :G])
        ])

      dork =
        single_src(3, false, true, [make_outcome(3, :tap_g, [{:G, nil, nil}], creature?: true)])

      assert {:ok, plan} =
               D1Solver.solve(
                 ManaPool.new(),
                 [forest, rock, dork],
                 %{generic: 2, G: 1},
                 @default_spend_ctx,
                 false
               )

      assert activated_oids(plan) == [1, 2]
    end

    test "past 64 active-bundle cap (7 fixed bundles), fallback still pays and feasibility stays exact" do
      bundles =
        for oid <- 1..7 do
          bundle_src(
            oid,
            false,
            false,
            make_outcome(oid, :tap_cc, [{:C, nil, nil}, {:C, nil, nil}])
          )
        end

      assert D1Solver.feasible?(
               ManaPool.new(),
               bundles,
               %{generic: 14},
               @default_spend_ctx,
               false
             )

      assert {:ok, plan} =
               D1Solver.solve(ManaPool.new(), bundles, %{generic: 14}, @default_spend_ctx, false)

      assert activated_oids(plan) == [1, 2, 3, 4, 5, 6, 7]
      assert plan.allocation == %{C: 14}
    end
  end

  describe "Finding B: {2/X} branches compared by full policy cost" do
    test "{2/R} chooses tapping two Forests over sacrificing a Treasure" do
      forest_1 =
        single_src(1, true, false, [make_outcome(1, :tap_g, [{:G, nil, nil}], land?: true)])

      forest_2 =
        single_src(2, true, false, [make_outcome(2, :tap_g, [{:G, nil, nil}], land?: true)])

      treasure =
        single_src(3, false, false, [
          make_outcome(3, :sac_r, [{:R, nil, nil}], leaves_self?: true)
        ])

      assert {:ok, plan} =
               D1Solver.solve(
                 ManaPool.new(),
                 [forest_1, forest_2, treasure],
                 %{{:hybrid_2, :R} => 1},
                 @default_spend_ctx,
                 false
               )

      assert activated_oids(plan) == [1, 2]
      assert plan.allocation == %{G: 2}
    end

    test "{2/W} chooses Sol Ring (artifact) over tapping a creature for {W}" do
      sol_ring =
        bundle_src(
          1,
          false,
          false,
          make_outcome(1, :tap_cc, [{:C, nil, nil}, {:C, nil, nil}])
        )

      bird =
        single_src(2, false, true, [make_outcome(2, :tap_w, [{:W, nil, nil}], creature?: true)])

      assert {:ok, plan} =
               D1Solver.solve(
                 ManaPool.new(),
                 [sol_ring, bird],
                 %{{:hybrid_2, :W} => 1},
                 @default_spend_ctx,
                 false
               )

      assert activated_oids(plan) == [1]
      assert plan.allocation == %{C: 2}
    end
  end

  describe "Finding C: solve_combinations_ranked/5 sorts globally across {2/X} branches" do
    test "ranks 2 Forests < Sol Ring < Treasure across {2/R} branches" do
      forest_1 =
        single_src(1, true, false, [make_outcome(1, :tap_g, [{:G, nil, nil}], land?: true)])

      forest_2 =
        single_src(2, true, false, [make_outcome(2, :tap_g, [{:G, nil, nil}], land?: true)])

      sol_ring =
        bundle_src(
          3,
          false,
          false,
          make_outcome(3, :tap_cc, [{:C, nil, nil}, {:C, nil, nil}])
        )

      treasure =
        single_src(4, false, false, [
          make_outcome(4, :sac_r, [{:R, nil, nil}], leaves_self?: true)
        ])

      sources = [forest_1, forest_2, sol_ring, treasure]

      ranked =
        D1Solver.solve_combinations_ranked(
          ManaPool.new(),
          [sources],
          %{{:hybrid_2, :R} => 1},
          @default_spend_ctx,
          false
        )

      ranked_oids = Enum.map(ranked, &activated_oids/1)
      # Cheapest must be [1, 2] (two lands), then [3] (artifact), with [4] (sacrifice) last.
      assert Enum.at(ranked_oids, 0) == [1, 2]
      assert Enum.at(ranked_oids, 1) == [3]
      assert Enum.find_index(ranked_oids, &(&1 == [4])) > 1
    end
  end

  describe "Finding D: o_idx and g_idx never override ascending OID tie-break" do
    test "equal single-mana lands with reversed outcome lists still choose lower OID" do
      land_1 =
        single_src(1, true, false, [
          make_outcome(1, :a, [{:W, nil, nil}], land?: true, chosen_mana: :W),
          make_outcome(1, :a, [{:U, nil, nil}], land?: true, chosen_mana: :U),
          make_outcome(1, :a, [{:G, nil, nil}], land?: true, chosen_mana: :G)
        ])

      land_2 =
        single_src(2, true, false, [
          make_outcome(2, :a, [{:G, nil, nil}], land?: true, chosen_mana: :G),
          make_outcome(2, :a, [{:W, nil, nil}], land?: true, chosen_mana: :W),
          make_outcome(2, :a, [{:U, nil, nil}], land?: true, chosen_mana: :U)
        ])

      assert {:ok, plan} =
               D1Solver.solve(
                 ManaPool.new(),
                 [land_1, land_2],
                 %{G: 1},
                 @default_spend_ctx,
                 false
               )

      assert activated_oids(plan) == [1]
    end

    test "equal 1-for-1 filters with reversed outcome lists still choose lower OID" do
      f_ctx = %{kind: :ability, chars: %{types: [:artifact], subtypes: []}}

      filter_1 =
        filter_src(1, false, false, f_ctx, [
          make_outcome(1, :f, [{:W, nil, nil}], mana_cost: %{generic: 1}, chosen_mana: :W),
          make_outcome(1, :f, [{:U, nil, nil}], mana_cost: %{generic: 1}, chosen_mana: :U),
          make_outcome(1, :f, [{:G, nil, nil}], mana_cost: %{generic: 1}, chosen_mana: :G)
        ])

      filter_2 =
        filter_src(2, false, false, f_ctx, [
          make_outcome(2, :f, [{:G, nil, nil}], mana_cost: %{generic: 1}, chosen_mana: :G),
          make_outcome(2, :f, [{:W, nil, nil}], mana_cost: %{generic: 1}, chosen_mana: :W),
          make_outcome(2, :f, [{:U, nil, nil}], mana_cost: %{generic: 1}, chosen_mana: :U)
        ])

      assert {:ok, plan} =
               D1Solver.solve(
                 ManaPool.add(ManaPool.new(), :C, 1),
                 [filter_1, filter_2],
                 %{G: 1},
                 @default_spend_ctx,
                 false
               )

      assert activated_oids(plan) == [1]
    end

    test "equal multi-group fixed bundles still choose lower OID regardless of group index" do
      b_1 =
        bundle_src(
          1,
          true,
          false,
          make_outcome(1, :b, [{:W, nil, nil}, {:U, nil, nil}, {:G, nil, nil}], land?: true)
        )

      b_2 =
        bundle_src(
          2,
          true,
          false,
          make_outcome(2, :b, [{:G, nil, nil}, {:W, nil, nil}, {:U, nil, nil}], land?: true)
        )

      assert {:ok, plan} =
               D1Solver.solve(ManaPool.new(), [b_1, b_2], %{G: 1}, @default_spend_ctx, false)

      assert activated_oids(plan) == [1]
    end
  end

  test "D43 the first ranked solution uses floating mana even with a cheaper unit in a bundle" do
    initial = pool_from([{:G, nil, nil}])

    for n <- [1, 7] do
      sources =
        for id <- 1..n do
          bundle_src(
            id,
            true,
            false,
            make_outcome(id, :mana, List.duplicate({:C, nil, nil}, 2), land?: true)
          )
        end

      cost = %{generic: 2}

      assert {:ok, %{allocation: %{G: 1, C: 1}}} =
               D1Solver.solve(initial, sources, cost, @default_spend_ctx, false)

      assert [%{allocation: %{G: 1, C: 1}} | _] =
               D1Solver.solve_combinations_ranked(
                 initial,
                 [sources],
                 cost,
                 @default_spend_ctx,
                 false
               )
    end
  end

  describe "floating mana never decides which permanents are used (SCENARIOS.md, `cast`)" do
    defp solved(pool, sources, cost) do
      assert {:ok, plan} = D1Solver.solve(pool, sources, cost, @default_spend_ctx, false)

      assert [^plan | _] =
               D1Solver.solve_combinations_ranked(
                 pool,
                 [sources],
                 cost,
                 @default_spend_ctx,
                 false
               )

      {activated_oids(plan), plan.allocation}
    end

    defp plains(oid, opts \\ []) do
      outcome = make_outcome(oid, :tap, [{:W, nil, nil}], [land?: true] ++ opts)
      single_src(oid, true, false, [outcome])
    end

    defp prism(oid) do
      ctx = %{kind: :ability, chars: %{types: [:artifact], subtypes: []}}

      outcomes =
        for color <- @colors do
          make_outcome(oid, :f, [{color, nil, nil}],
            mana_cost: %{generic: 1},
            chosen_mana: color
          )
        end

      filter_src(oid, false, false, ctx, outcomes)
    end

    # Enough two-mana lands to pass the cap of the exact enumeration.
    defp colorless_lands(oids) do
      for oid <- oids do
        units = [{:C, nil, nil}, {:C, nil, nil}]
        bundle_src(oid, true, false, make_outcome(oid, :tap, units, land?: true))
      end
    end

    test "a filter is not used to spend it" do
      for rest <- [[], colorless_lands(3..10)] do
        assert {[1], %{W: 1}} =
                 solved(pool_from([{:G, nil, nil}]), [plains(1), prism(2) | rest], %{W: 1})
      end

      # The filter is still used where nothing cheaper pays.
      assert {[2], %{W: 1}} = solved(pool_from([{:G, nil, nil}]), [prism(2)], %{W: 1})
    end

    test "neither a sacrifice nor a counter nor a creature is spent so that it can be" do
      pool = pool_from([{:G, nil, nil}])
      two = for oid <- 1..2, do: plains(oid)
      cost = %{generic: 2, W: 1}

      assert {[1, 2], %{G: 1, W: 2}} = solved(pool, two, cost)

      dear = [
        bundle_src(
          3,
          true,
          false,
          make_outcome(3, :sac, List.duplicate({:W, nil, nil}, 3), leaves_self?: true)
        ),
        bundle_src(
          4,
          true,
          false,
          make_outcome(4, :pop, List.duplicate({:W, nil, nil}, 2), removes_self_counters?: true)
        ),
        single_src(5, false, true, [make_outcome(5, :elf, [{:W, nil, nil}], creature?: true)])
      ]

      assert {[1, 2], %{G: 1, W: 2}} = solved(pool, two ++ dear, cost)

      # {R} has no use here, so the land that makes both colors pays alone.
      both = make_outcome(6, :tap, [{:W, nil, nil}, {:U, nil, nil}], land?: true)

      assert {[6], %{W: 1, U: 1}} =
               solved(
                 pool_from([{:R, nil, nil}]),
                 [bundle_src(6, true, false, both), prism(7), plains(8)],
                 %{W: 1, U: 1}
               )
    end

    test "a {2/W} symbol paid with {W} takes nothing from it" do
      cost = %{{:hybrid_2, :W} => 1}

      for rest <- [[], colorless_lands(3..10)] do
        assert {[1], %{W: 1}} = solved(pool_from([{:G, nil, nil}]), [plains(1) | rest], cost)
      end

      # Two floating mana pay {2} and leave the land untapped.
      two = pool_from([{:G, nil, nil}, {:R, nil, nil}])
      assert {[], %{G: 1, R: 1}} = solved(two, [plains(1)], cost)
    end

    test "with the same permanents it is spent before newly made mana" do
      assert {[1], %{G: 1, C: 1}} =
               solved(pool_from([{:G, nil, nil}]), colorless_lands([1]), %{generic: 2})

      red = make_outcome(1, :tap, [{:R, nil, nil}, {:R, nil, nil}], land?: true)

      assert {[1], %{G: 1, R: 1}} =
               solved(
                 pool_from([{:G, nil, nil, true}]),
                 [bundle_src(1, true, false, red)],
                 %{R: 1, generic: 1}
               )

      white = make_outcome(1, :tap, [{:W, nil, nil}, {:W, nil, nil}], land?: true)

      assert {[1], %{G: 2, W: 1}} =
               solved(
                 pool_from([{:G, nil, nil}, {:G, nil, nil}]),
                 [bundle_src(1, true, false, white)],
                 %{{:hybrid_2, :W} => 2}
               )
    end

    test "an empty pool leaves the choice between {c} and {2} to the value of the mana" do
      elf = %{spell: {:subtype, "Elf"}}
      units = [{:W, nil, nil}, {:C, elf, nil}, {:C, elf, nil}]
      land = bundle_src(1, true, false, make_outcome(1, :tap, units, land?: true))

      assert {[1], %{C: 2}} = solved(ManaPool.new(), [land], %{{:hybrid_2, :W} => 1})
    end
  end

  describe "past the exact cap the search stops soon after the first plan" do
    defp any_one_color(oid, yield) do
      outcomes =
        for type <- @colors do
          make_outcome(oid, :mana, List.duplicate({type, nil, nil}, yield), chosen_mana: type)
        end

      bundle_choice_src(oid, false, false, outcomes)
    end

    # Counts the combinations the solver asks for.
    defp counted(combos) do
      counter = :counters.new(1, [])
      {counter, Stream.each(combos, fn _ -> :counters.add(counter, 1, 1) end)}
    end

    defp position(combos, pool, cost) do
      Enum.find_index(
        combos,
        &D1Solver.feasible_any?(pool, [&1], cost, @default_spend_ctx, false)
      )
    end

    test "six different sources of one color each, on both of its paths" do
      sources = for oid <- 1..6, do: any_one_color(oid, oid + 1)
      pool = ManaPool.new()

      for cost <- [Map.new(@colors, &{&1, 1}), %{:W => 2, {:hybrid_2, :U} => 2, :generic => 3}] do
        {_, combos} =
          D1Solver.expand_bundle_choices(sources, cost, @default_spend_ctx, false)

        first = position(combos, pool, cost)

        for solver <- [:solve_combinations, :solve_combinations_ranked] do
          {counter, stream} = counted(combos)
          result = apply(D1Solver, solver, [pool, stream, cost, @default_spend_ctx, false])

          plan =
            case result do
              {:ok, plan} -> plan
              [plan | _] -> plan
            end

          assert {:ok, _} =
                   verify_and_score_plan(plan, pool, sources, cost, @default_spend_ctx, false)

          assert :counters.get(counter, 1) <= first + 66
        end
      end
    end

    test "a plan that only a late combination allows is still found" do
      # Only the last outcome of the first source makes {G}, which nothing else does.
      lands =
        for oid <- 2..4 do
          outcomes =
            for type <- [:W, :U, :B, :R] do
              make_outcome(oid, :mana, List.duplicate({type, nil, nil}, oid), chosen_mana: type)
            end

          bundle_choice_src(oid, true, false, outcomes)
        end

      sources = [any_one_color(1, 2) | lands]
      cost = %{W: 1, U: 1, B: 1, G: 1}

      {_, combos} = D1Solver.expand_bundle_choices(sources, cost, @default_spend_ctx, false)
      assert position(combos, ManaPool.new(), cost) > 64

      assert {:ok, plan} =
               D1Solver.solve_combinations(
                 ManaPool.new(),
                 combos,
                 cost,
                 @default_spend_ctx,
                 false
               )

      assert {1, :mana, :G} in plan.activations

      assert D1Solver.solve_combinations(
               ManaPool.new(),
               combos,
               %{W: 1, U: 1, B: 1, G: 1, R: 1},
               @default_spend_ctx,
               false
             ) == :infeasible
    end
  end

  test "D44 a tight five-color demand directs large interchangeable bundle products" do
    sources =
      for id <- 1..20 do
        outcomes =
          for type <- @colors do
            make_outcome(id, :mana, List.duplicate({type, nil, nil}, 3), chosen_mana: type)
          end

        bundle_choice_src(id, false, false, outcomes)
      end

    cost = Map.new(@colors, &{&1, 12})
    assert D1Solver.feasible?(ManaPool.new(), sources, cost, @default_spend_ctx, false)
  end

  describe "Finding E: :bundle_choice pruning preserves ascending OID tie-break" do
    test "two equal :bundle_choice permanents with different outcome orders always pick lower OID" do
      bc_1 =
        bundle_choice_src(1, false, false, [
          make_outcome(1, :c, [{:W, nil, nil}, {:W, nil, nil}], chosen_mana: :W),
          make_outcome(1, :c, [{:U, nil, nil}, {:U, nil, nil}], chosen_mana: :U),
          make_outcome(1, :c, [{:B, nil, nil}, {:B, nil, nil}], chosen_mana: :B),
          make_outcome(1, :c, [{:R, nil, nil}, {:R, nil, nil}], chosen_mana: :R),
          make_outcome(1, :c, [{:G, nil, nil}, {:G, nil, nil}], chosen_mana: :G)
        ])

      bc_2 =
        bundle_choice_src(2, false, false, [
          make_outcome(2, :c, [{:G, nil, nil}, {:G, nil, nil}], chosen_mana: :G),
          make_outcome(2, :c, [{:R, nil, nil}, {:R, nil, nil}], chosen_mana: :R),
          make_outcome(2, :c, [{:B, nil, nil}, {:B, nil, nil}], chosen_mana: :B),
          make_outcome(2, :c, [{:U, nil, nil}, {:U, nil, nil}], chosen_mana: :U),
          make_outcome(2, :c, [{:W, nil, nil}, {:W, nil, nil}], chosen_mana: :W)
        ])

      for cost <- [%{G: 1}, %{G: 2}, %{generic: 2}] do
        assert {:ok, plan} =
                 D1Solver.solve(ManaPool.new(), [bc_1, bc_2], cost, @default_spend_ctx, false)

        assert activated_oids(plan) == [1]
      end
    end
  end

  # --- Engine-Level Elves Board Tests ---

  describe "Engine-level Elves board :auto_pay" do
    defp build_elves_state(store, hand_card_label, hand_card_name) do
      setup_map = %{
        "alice" => %{
          "battlefield" => [
            %{"forest" => "Forest"},
            %{"llanowar" => "Llanowar Elves"},
            %{"archdruid" => "Elvish Archdruid"}
          ],
          "hand" => [%{hand_card_label => hand_card_name}]
        },
        "bob" => %{}
      }

      {:ok, state, labels} = Setup.build(%{"setup" => setup_map}, store, nil)
      {state, labels}
    end

    defp oid_for(state, labels, label) do
      eid = Map.fetch!(labels, label)

      Enum.find_value(state.objects, fn
        {oid, %{entity_id: ^eid}} -> oid
        _ -> nil
      end)
    end

    test "casting Imperious Perfect ({2}{G}) with :auto_pay taps Forest + Archdruid, leaves Llanowar Elves untapped and 0 floating",
         %{store: store} do
      {state, labels} = build_elves_state(store, "perfect", "Imperious Perfect")
      forest_oid = oid_for(state, labels, "forest")
      llanowar_oid = oid_for(state, labels, "llanowar")
      archdruid_oid = oid_for(state, labels, "archdruid")
      perfect_oid = oid_for(state, labels, "perfect")

      assert {:awaiting_input, :alice, %{kind: :pay_mana}, pay_state, _} =
               Engine.handle_action(state, :alice, {:cast_spell, perfect_oid, %{using: :normal}})

      assert {:ok, after_cast, _events} =
               Engine.handle_action(pay_state, :alice, {:respond, :auto_pay})

      assert after_cast.objects[forest_oid].tapped? == true
      assert after_cast.objects[archdruid_oid].tapped? == true
      assert after_cast.objects[llanowar_oid].tapped? == false
      assert ManaPool.total(after_cast.players[:alice].mana_pool) == 0
    end

    test "casting Bear Cub ({1}{G}) with :auto_pay taps Archdruid alone, leaves Forest and Llanowar Elves untapped and 0 floating",
         %{store: store} do
      {state, labels} = build_elves_state(store, "cub", "Bear Cub")
      forest_oid = oid_for(state, labels, "forest")
      llanowar_oid = oid_for(state, labels, "llanowar")
      archdruid_oid = oid_for(state, labels, "archdruid")
      cub_oid = oid_for(state, labels, "cub")

      assert {:awaiting_input, :alice, %{kind: :pay_mana}, pay_state, _} =
               Engine.handle_action(state, :alice, {:cast_spell, cub_oid, %{using: :normal}})

      assert {:ok, after_cast, _events} =
               Engine.handle_action(pay_state, :alice, {:respond, :auto_pay})

      assert after_cast.objects[archdruid_oid].tapped? == true
      assert after_cast.objects[forest_oid].tapped? == false
      assert after_cast.objects[llanowar_oid].tapped? == false
      assert ManaPool.total(after_cast.players[:alice].mana_pool) == 0
    end
  end

  describe "Review findings regression tests" do
    test "Finding 2: max_payable_x/4 uses minimum payable mana count (1) for {2/c} symbols under CR 107.4e",
         %{store: store} do
      {:ok, base_state, _labels} =
        Setup.build(%{"setup" => %{"alice" => %{}, "bob" => %{}}}, store, nil)

      state_3w = update_in(base_state.players[:alice].mana_pool, &ManaPool.add(&1, :W, 3))

      assert {:ok, 2, %{exact?: true}} ==
               PaymentPlanner.max_payable_x(
                 state_3w,
                 :alice,
                 %{{:hybrid_2, :W} => 1, :X => 1},
                 sources: :all_sources
               )

      state_4w = update_in(base_state.players[:alice].mana_pool, &ManaPool.add(&1, :W, 4))

      assert {:ok, 2, %{exact?: true}} ==
               PaymentPlanner.max_payable_x(
                 state_4w,
                 :alice,
                 %{{:hybrid_2, :W} => 2, :X => 1},
                 sources: :all_sources
               )
    end

    test "Finding 3: try_remaining_optimal_plans/6 falls back across fixed-bundle states when length(combos) == 1",
         %{store: store} do
      setup_map = %{
        "alice" => %{
          "battlefield" => [
            %{"f1" => "Forest"},
            %{"f2" => "Forest"},
            %{"llanowar" => "Llanowar Elves"},
            %{"archdruid" => "Elvish Archdruid"}
          ],
          "hand" => [%{"cub" => "Bear Cub"}]
        },
        "bob" => %{}
      }

      {:ok, state, labels} = Setup.build(%{"setup" => setup_map}, store, nil)
      f1_oid = oid_for(state, labels, "f1")
      archdruid_oid = oid_for(state, labels, "archdruid")
      cub_oid = oid_for(state, labels, "cub")

      assert {:awaiting_input, :alice, %{kind: :pay_mana}, pay_state, _} =
               Engine.handle_action(state, :alice, {:cast_spell, cub_oid, %{using: :normal}})

      # Probe while f1 is untapped so the cheapest plan ([f1, f2]) is tried first;
      # then tap f1 so verification rejects [f1, f2] and try_remaining_optimal_plans/6
      # must walk solve_combinations_ranked/5 (with length(combos) == 1) to [archdruid].
      stale_probes = PaymentPlanner.probe_sources(pay_state, :alice)
      tapped_pay_state = put_in(pay_state.objects[f1_oid].tapped?, true)

      assert {:ok, plan} =
               PaymentPlanner.plan(tapped_pay_state, :alice,
                 sources: :auto,
                 probes: stale_probes,
                 probes_ready?: true
               )

      assert activated_oids(plan) == [archdruid_oid]
    end

    test "Finding 4: single-mana and filter deduplication emit strictly one minimum-cost edge per {dest, type}" do
      elf_restr = %{spell: {:subtype, "Elf"}}

      # Cheaper restricted outcome listed AFTER more expensive unrestricted outcome:
      # without strict deduplication, a parallel edge stays first and solve_witness BFS picks it.
      single =
        single_src(1, true, false, [
          make_outcome(1, :unres_g, [{:G, nil, nil}], land?: true, chosen_mana: :G),
          make_outcome(1, :restr_g, [{:G, elf_restr, nil}], land?: true, chosen_mana: :G)
        ])

      assert {:ok, single_witness} =
               D1Solver.solve_witness(
                 ManaPool.new(),
                 [single],
                 %{G: 1},
                 @default_spend_ctx,
                 false
               )

      assert single_witness.activations == [{1, :restr_g, :G}]

      f_ctx = %{kind: :ability, chars: %{types: [:artifact], subtypes: []}}

      filter =
        filter_src(2, false, false, f_ctx, [
          make_outcome(2, :unres_f, [{:G, nil, nil}], mana_cost: %{generic: 1}, chosen_mana: :G),
          make_outcome(2, :restr_f, [{:G, elf_restr, nil}],
            mana_cost: %{generic: 1},
            chosen_mana: :G
          )
        ])

      assert {:ok, filter_witness} =
               D1Solver.solve_witness(
                 ManaPool.add(ManaPool.new(), :C, 1),
                 [filter],
                 %{G: 1},
                 @default_spend_ctx,
                 false
               )

      assert filter_witness.activations == [{2, :restr_f, :G}]
    end
  end

  # --- StreamData Property Test vs Independent Exhaustive Reference ---

  describe "Property test: D1Solver matches independent exhaustive §23.3 reference" do
    @restrictions [
      nil,
      %{spell: {:type, :creature}},
      %{spell: {:subtype, "Elf"}},
      %{ability_source: {:type, :artifact}}
    ]

    @spend_contexts [
      %{kind: :spell, chars: %{types: [:creature], subtypes: ["Elf"]}},
      %{kind: :spell, chars: %{types: [:creature], subtypes: ["Human"]}},
      %{kind: :spell, chars: %{types: [:instant], subtypes: []}},
      %{kind: :ability, chars: %{types: [:artifact], subtypes: []}}
    ]

    @filter_contexts [
      %{kind: :ability, chars: %{types: [:artifact], subtypes: []}},
      %{kind: :ability, chars: %{types: [:creature], subtypes: []}}
    ]

    defp unit_gen(oid) do
      gen all(
            type <- member_of(@mana_types),
            restr <- frequency([{3, constant(nil)}, {1, member_of(@restrictions)}]),
            tag <- frequency([{6, constant(nil)}, {1, constant({:tag, oid})}]),
            snow? <- frequency([{2, constant(false)}, {1, constant(true)}])
          ) do
        {type, restr, tag, snow?}
      end
    end

    defp pool_gen do
      gen all(
            n <- integer(0..3),
            units <-
              list_of(
                tuple({
                  member_of(@mana_types),
                  frequency([{3, constant(nil)}, {1, member_of(@restrictions)}]),
                  constant(nil),
                  frequency([{2, constant(false)}, {1, constant(true)}])
                }),
                length: n
              )
          ) do
        pool_from(units)
      end
    end

    defp perm_flags_gen do
      member_of([
        {true, false},
        {false, false},
        {false, true},
        {true, true}
      ])
    end

    defp outcome_flags_gen do
      frequency([
        {6, {false, false}},
        {1, {false, true}},
        {1, {true, false}}
      ])
    end

    defp single_source_gen(oid) do
      gen all(
            {land?, creature?} <- perm_flags_gen(),
            n_out <- integer(1..3),
            raw_outs <-
              list_of(tuple({unit_gen(oid), outcome_flags_gen()}), length: n_out)
          ) do
        outcomes =
          raw_outs
          |> Enum.with_index()
          |> Enum.map(fn {{unit, {leaves?, counters?}}, idx} ->
            make_outcome(oid, {:s, idx}, [unit],
              land?: land?,
              creature?: creature?,
              chosen_mana: elem(unit, 0),
              leaves_self?: leaves?,
              removes_self_counters?: counters?
            )
          end)

        single_src(oid, land?, creature?, outcomes)
      end
    end

    defp bundle_source_gen(oid) do
      gen all(
            {land?, creature?} <- perm_flags_gen(),
            yield <- integer(2..3),
            units <- list_of(unit_gen(oid), length: yield),
            {leaves?, counters?} <- outcome_flags_gen()
          ) do
        outcome =
          make_outcome(oid, :b, units,
            land?: land?,
            creature?: creature?,
            leaves_self?: leaves?,
            removes_self_counters?: counters?
          )

        bundle_src(oid, land?, creature?, outcome)
      end
    end

    defp bundle_choice_source_gen(oid) do
      gen all(
            {land?, creature?} <- perm_flags_gen(),
            n_out <- integer(2..3),
            yields <- list_of(integer(1..2), length: n_out),
            # Guarantee at least one yield >= 2 as required for :bundle_choice
            yields = [2 | tl(yields)],
            outs <-
              fixed_list(
                Enum.with_index(yields)
                |> Enum.map(fn {y, idx} ->
                  gen all(
                        units <- list_of(unit_gen(oid), length: y),
                        {leaves?, counters?} <- outcome_flags_gen()
                      ) do
                    make_outcome(oid, {:bc, idx}, units,
                      land?: land?,
                      creature?: creature?,
                      chosen_mana: Enum.map(units, &elem(&1, 0)),
                      leaves_self?: leaves?,
                      removes_self_counters?: counters?
                    )
                  end
                end)
              )
          ) do
        bundle_choice_src(oid, land?, creature?, outs)
      end
    end

    defp filter_source_gen(oid) do
      gen all(
            {land?, creature?} <- perm_flags_gen(),
            f_ctx <- member_of(@filter_contexts),
            in_cost <-
              frequency([
                {3, constant(%{generic: 1})},
                {1, constant(%{S: 1})},
                {1, map(member_of(@mana_types), &%{&1 => 1})},
                {1,
                 gen all(
                       a <- member_of(@colors),
                       b <- member_of(List.delete(@colors, a))
                     ) do
                   {:ok, hk} = ManaCost.canonicalize_key({:hybrid, a, b})
                   %{hk => 1}
                 end}
              ]),
            n_out <- integer(1..3),
            {leaves?, counters?} <- outcome_flags_gen(),
            out_units <- list_of(unit_gen(oid), length: n_out)
          ) do
        outcomes =
          out_units
          |> Enum.with_index()
          |> Enum.map(fn {unit, idx} ->
            make_outcome(oid, :f, [unit],
              land?: land?,
              creature?: creature?,
              mana_cost: in_cost,
              filter_spend_context: f_ctx,
              chosen_mana: {idx, elem(unit, 0)},
              leaves_self?: leaves?,
              removes_self_counters?: counters?
            )
          end)

        filter_src(oid, land?, creature?, f_ctx, outcomes)
      end
    end

    defp cost_gen do
      symbol_gen =
        frequency([
          {4, constant(:generic)},
          {2, constant(:S)},
          {4, member_of(@mana_types)},
          {2,
           gen all(
                 a <- member_of(@colors),
                 b <- member_of(List.delete(@colors, a))
               ) do
             {:ok, hk} = ManaCost.canonicalize_key({:hybrid, a, b})
             hk
           end},
          {2, map(member_of(@colors), &{:hybrid_2, &1})}
        ])

      gen all(
            n <- integer(0..3),
            syms <- list_of(symbol_gen, length: n)
          ) do
        Enum.reduce(syms, %{}, fn sym, acc -> Map.update(acc, sym, 1, &(&1 + 1)) end)
      end
    end

    defp board_gen do
      gen all(
            pool <- pool_gen(),
            # Keep bundle/bundle_choice count <= 2 (so N_exact <= 4*4 = 16 <= 64)
            # and filter count <= 2, total sources <= 4 for fast exact exhaustive search.
            raw_kinds <-
              list_of(member_of([:single, :bundle, :bundle_choice, :filter]),
                min_length: 0,
                max_length: 4
              ),
            kinds = cap_source_kinds(raw_kinds, 2, 2),
            sources <-
              fixed_list(
                kinds
                |> Enum.with_index(1)
                |> Enum.map(fn
                  {:single, oid} -> single_source_gen(oid)
                  {:bundle, oid} -> bundle_source_gen(oid)
                  {:bundle_choice, oid} -> bundle_choice_source_gen(oid)
                  {:filter, oid} -> filter_source_gen(oid)
                end)
              ),
            cost <- cost_gen(),
            spend_ctx <- member_of(@spend_contexts),
            any_type? <- frequency([{4, constant(false)}, {1, constant(true)}])
          ) do
        {pool, sources, cost, spend_ctx, any_type?}
      end
    end

    defp cap_source_kinds(kinds, max_bundles, max_filters) do
      {kept, _, _} =
        Enum.reduce(kinds, {[], 0, 0}, fn
          kind, {acc, b, f} when kind in [:bundle, :bundle_choice] ->
            if b < max_bundles, do: {[kind | acc], b + 1, f}, else: {[:single | acc], b, f}

          :filter, {acc, b, f} ->
            if f < max_filters, do: {[:filter | acc], b, f + 1}, else: {[:single | acc], b, f}

          :single, {acc, b, f} ->
            {[:single | acc], b, f}
        end)

      Enum.reverse(kept)
    end

    property "D1Solver.solve/5 and feasible?/5 match independent exhaustive §23.3 search" do
      check all(
              {pool, sources, cost, spend_ctx, any_type?} <- board_gen(),
              max_runs: 250
            ) do
        ref_res = exhaustive_reference(pool, sources, cost, spend_ctx, any_type?)
        feasible = D1Solver.feasible?(pool, sources, cost, spend_ctx, any_type?)
        solve_res = D1Solver.solve(pool, sources, cost, spend_ctx, any_type?)

        case ref_res do
          :infeasible ->
            assert feasible == false
            assert solve_res == :infeasible

          {:ok, ref_min_cost} ->
            assert feasible == true
            assert {:ok, plan} = solve_res

            assert {:ok, solver_cost} =
                     verify_and_score_plan(plan, pool, sources, cost, spend_ctx, any_type?)

            assert solver_cost == ref_min_cost
        end
      end
    end

    property "D1Solver.solve_combinations_ranked/5 orders all feasible plans by non-decreasing §23.3 policy cost" do
      check all(
              {pool, sources, cost, spend_ctx, any_type?} <- board_gen(),
              max_runs: 100
            ) do
        combos =
          case D1Solver.expand_bundle_choices(sources, cost, spend_ctx, any_type?) do
            {:ok, expanded} -> expanded
            {:partial, stream} -> stream
          end

        feasible = D1Solver.feasible?(pool, sources, cost, spend_ctx, any_type?)
        ranked = D1Solver.solve_combinations_ranked(pool, combos, cost, spend_ctx, any_type?)

        assert ranked == [] == not feasible

        scores =
          Enum.map(ranked, fn plan ->
            assert {:ok, score} =
                     verify_and_score_plan(plan, pool, sources, cost, spend_ctx, any_type?)

            score
          end)

        assert scores == Enum.sort(scores)

        if ranked != [] do
          assert {:ok, opt_plan} = D1Solver.solve(pool, sources, cost, spend_ctx, any_type?)

          assert {:ok, opt_score} =
                   verify_and_score_plan(opt_plan, pool, sources, cost, spend_ctx, any_type?)

          assert hd(scores) == opt_score
        end
      end
    end

    defp fallback_board_gen do
      gen all(
            pool <- pool_gen(),
            n_bundles <- integer(7..8),
            bundles <-
              fixed_list(for oid <- 1..n_bundles, do: bundle_source_gen(oid)),
            extra_kinds <-
              list_of(member_of([:single, :filter]), min_length: 0, max_length: 2),
            extras <-
              fixed_list(
                extra_kinds
                |> Enum.with_index(n_bundles + 1)
                |> Enum.map(fn
                  {:single, oid} -> single_source_gen(oid)
                  {:filter, oid} -> filter_source_gen(oid)
                end)
              ),
            cost <- cost_gen(),
            spend_ctx <- member_of(@spend_contexts),
            any_type? <- frequency([{4, constant(false)}, {1, constant(true)}])
          ) do
        {pool, bundles ++ extras, cost, spend_ctx, any_type?}
      end
    end

    property "D69: past-cap {:fallback, combos} stays feasible-exact, valid, and ranked consistently across {2/X}, snow, restrictions, and filters" do
      check all(
              {pool, sources, cost, spend_ctx, any_type?} <- fallback_board_gen(),
              max_runs: 100
            ) do
        combos =
          case D1Solver.expand_bundle_choices(sources, cost, spend_ctx, any_type?) do
            {:ok, expanded} -> expanded
            {:partial, stream} -> stream
          end

        feasible = D1Solver.feasible?(pool, sources, cost, spend_ctx, any_type?)
        solve_res = D1Solver.solve(pool, sources, cost, spend_ctx, any_type?)
        ranked = D1Solver.solve_combinations_ranked(pool, combos, cost, spend_ctx, any_type?)

        assert feasible == (solve_res != :infeasible)
        assert ranked == [] == not feasible

        scores =
          Enum.map(ranked, fn plan ->
            assert {:ok, score} =
                     verify_and_score_plan(plan, pool, sources, cost, spend_ctx, any_type?)

            score
          end)

        assert scores == Enum.sort(scores)

        if ranked != [] do
          assert {:ok, opt_plan} = solve_res

          assert {:ok, opt_score} =
                   verify_and_score_plan(opt_plan, pool, sources, cost, spend_ctx, any_type?)

          assert hd(scores) == opt_score
        end
      end
    end
  end

  describe "D69: past-cap {:fallback, combos} policy ranking and unsaturated-bundle refinement" do
    test "reported case (7 land {W}{W} bundles + 1 artifact {C}{C} bundle paying {W}{C}{C}) picks optimal [1, 8] with exact verified score" do
      lands =
        for oid <- 1..7 do
          bundle_src(
            oid,
            true,
            false,
            make_outcome(oid, :tap_ww, [{:W, nil, nil}, {:W, nil, nil}], land?: true)
          )
        end

      artifact =
        bundle_src(
          8,
          false,
          false,
          make_outcome(8, :tap_cc, [{:C, nil, nil}, {:C, nil, nil}])
        )

      sources = lands ++ [artifact]

      assert {:ok, plan} =
               D1Solver.solve(ManaPool.new(), sources, %{W: 1, C: 2}, @default_spend_ctx, false)

      assert activated_oids(plan) == [1, 8]
      assert plan.allocation == %{W: 1, C: 2}

      assert {:ok, {0, 0, 0, 0, 1, 1, 2, 2, 4, 7, 0, 0, 302}} =
               verify_and_score_plan(
                 plan,
                 ManaPool.new(),
                 sources,
                 %{W: 1, C: 2},
                 @default_spend_ctx,
                 false
               )
    end

    test "unsaturated activated bundle past cap drops redundant single permanent across artifact and land tiers" do
      arts7 =
        for oid <- 1..7 do
          bundle_src(
            oid,
            false,
            false,
            make_outcome(oid, :tap_cc, [{:C, nil, nil}, {:C, nil, nil}])
          )
        end

      single_art = single_src(8, false, false, [make_outcome(8, :tap_c, [{:C, nil, nil}])])

      assert {:ok, plan_c2} =
               D1Solver.solve(
                 ManaPool.new(),
                 arts7 ++ [single_art],
                 %{C: 2},
                 @default_spend_ctx,
                 false
               )

      assert activated_oids(plan_c2) == [1]
      assert plan_c2.allocation == %{C: 2}

      single_land =
        single_src(8, true, false, [make_outcome(8, :tap_w, [{:W, nil, nil}], land?: true)])

      assert {:ok, plan_g2} =
               D1Solver.solve(
                 ManaPool.new(),
                 arts7 ++ [single_land],
                 %{generic: 2},
                 @default_spend_ctx,
                 false
               )

      assert activated_oids(plan_g2) == [1]
      assert plan_g2.allocation == %{C: 2}

      lands7 =
        for oid <- 1..7 do
          bundle_src(
            oid,
            true,
            false,
            make_outcome(oid, :tap_ww, [{:W, nil, nil}, {:W, nil, nil}], land?: true)
          )
        end

      assert {:ok, plan_w2} =
               D1Solver.solve(
                 ManaPool.new(),
                 lands7 ++ [single_land],
                 %{W: 2},
                 @default_spend_ctx,
                 false
               )

      assert activated_oids(plan_w2) == [1]
      assert plan_w2.allocation == %{W: 2}
    end

    test "past-cap fallback ranks {2/X} branches and :bundle_choice combinations by true once-per-activation policy cost" do
      lands7 =
        for oid <- 1..7 do
          bundle_src(
            oid,
            true,
            false,
            make_outcome(oid, :tap_cc, [{:C, nil, nil}, {:C, nil, nil}], land?: true)
          )
        end

      art_rr =
        bundle_src(
          8,
          false,
          false,
          make_outcome(8, :tap_rr, [{:R, nil, nil}, {:R, nil, nil}])
        )

      treasure =
        single_src(9, false, false, [
          make_outcome(9, :sac_r, [{:R, nil, nil}], leaves_self?: true)
        ])

      sources_2r = lands7 ++ [art_rr, treasure]

      assert {:ok, plan_2r} =
               D1Solver.solve(
                 ManaPool.new(),
                 sources_2r,
                 %{{:hybrid_2, :R} => 1},
                 @default_spend_ctx,
                 false
               )

      assert activated_oids(plan_2r) == [1]
      assert plan_2r.allocation == %{C: 2}

      ranked_2r =
        D1Solver.solve_combinations_ranked(
          ManaPool.new(),
          [sources_2r],
          %{{:hybrid_2, :R} => 1},
          @default_spend_ctx,
          false
        )

      ranked_oids = Enum.map(ranked_2r, &activated_oids/1)
      assert Enum.at(ranked_oids, 0) == [1]
      assert Enum.at(ranked_oids, 1) == [8]

      # 6 fixed bundles + 1 :bundle_choice with 3 outcomes => 2^6 * 4 = 256 > 64 => {:fallback, combos}.
      lands6 = Enum.take(lands7, 6)

      choice_art =
        bundle_choice_src(7, false, false, [
          make_outcome(7, :c, [{:W, nil, nil}, {:W, nil, nil}], chosen_mana: [:W, :W]),
          make_outcome(7, :c, [{:R, nil, nil}, {:R, nil, nil}], chosen_mana: [:R, :R]),
          make_outcome(7, :c, [{:G, nil, nil}, {:G, nil, nil}], chosen_mana: [:G, :G])
        ])

      dork_w =
        single_src(8, false, true, [make_outcome(8, :tap_w, [{:W, nil, nil}], creature?: true)])

      sources_bc = lands6 ++ [choice_art, dork_w]

      assert {:ok, plan_bc} =
               D1Solver.solve(
                 ManaPool.new(),
                 sources_bc,
                 %{W: 1, C: 2},
                 @default_spend_ctx,
                 false
               )

      assert activated_oids(plan_bc) == [1, 7]
      assert {7, :c, [:W, :W]} in plan_bc.activations
    end

    test "past-cap fallback handles restricted pool, snow {S}, and 1-for-1 filter accurately; exact-at-cap (6 bundles) stays exact" do
      elf_restr = %{spell: {:subtype, "Elf"}}
      f_ctx = %{kind: :ability, chars: %{types: [:artifact], subtypes: []}}

      pool =
        pool_from([
          {:G, elf_restr, nil, false},
          {:G, nil, nil, false},
          {:R, nil, nil, true},
          {:R, nil, nil, false}
        ])

      snow_bundles =
        for oid <- 1..7 do
          bundle_src(
            oid,
            true,
            false,
            make_outcome(oid, :tap_cc, [{:C, nil, nil, true}, {:C, nil, nil, true}], land?: true)
          )
        end

      filter =
        filter_src(8, false, false, f_ctx, [
          make_outcome(8, :f, [{:U, nil, nil, false}], mana_cost: %{generic: 1}, chosen_mana: :U)
        ])

      sources = snow_bundles ++ [filter]
      cost = %{U: 1, S: 1, generic: 2}

      assert {:ok, plan} = D1Solver.solve(pool, sources, cost, @default_spend_ctx, false)

      assert {:ok, _score} =
               verify_and_score_plan(plan, pool, sources, cost, @default_spend_ctx, false)

      # All 4 initial pool units are usable (restricted Elf {G} goes to outer generic,
      # unrestricted {G} or non-snow {R} feeds filter, snow {R} pays {S}) -> 0 bundle taps!
      assert activated_oids(plan) == [8]

      # Close case: 6 fixed bundles (2^6 = 64 <= 64, stays in :exact) matches exhaustive reference.
      lands6 =
        for oid <- 1..6 do
          bundle_src(
            oid,
            true,
            false,
            make_outcome(oid, :tap_ww, [{:W, nil, nil}, {:W, nil, nil}], land?: true)
          )
        end

      assert {:ok, plan6} =
               D1Solver.solve(ManaPool.new(), lands6, %{W: 3}, @default_spend_ctx, false)

      assert activated_oids(plan6) == [1, 2]
      assert plan6.allocation == %{W: 3}
    end
  end

  # --- Independent Exhaustive Reference (written directly from docs/CORE.md §23.3) ---

  defp exhaustive_reference(pool, sources, cost, spend_ctx, any_type?) do
    branches = ManaCost.expand_hybrid_costs(cost)

    if Enum.any?(branches, &(ManaCost.mana_value(&1) == 0)) do
      {:ok, zero_policy_tuple()}
    else
      run_exhaustive_search(pool, sources, branches, spend_ctx, any_type?)
    end
  end

  defp run_exhaustive_search(pool, sources, branches, spend_ctx, any_type?) do
    sorted_sources = Enum.sort_by(sources, & &1.oid)

    rctx = %{
      pool_units: expand_pool_units(pool, :initial),
      branches: branches,
      min_demand: branches |> Enum.map(&ManaCost.mana_value/1) |> Enum.min(),
      spend_ctx: spend_ctx,
      any_type?: any_type?,
      oid_ranks: sorted_sources |> Enum.with_index() |> Map.new(fn {s, i} -> {s.oid, i} end),
      flex_by_oid: Map.new(sorted_sources, &{&1.oid, source_flex(&1)})
    }

    per_source_choices =
      Enum.map(sorted_sources, fn src ->
        [:inactive | Enum.map(source_outcomes(src), &{:active, src, &1})]
      end)

    per_source_choices
    |> ref_cartesian()
    |> Enum.reduce(:infeasible, fn assignment, best ->
      active = for {:active, src, out} <- assignment, do: {src, out}
      evaluate_assignment(active, rctx, best)
    end)
  end

  defp evaluate_assignment(active, rctx, best) do
    {filters, directs} = Enum.split_with(active, fn {src, _} -> src.kind == :filter end)

    direct_units =
      Enum.flat_map(directs, fn {_src, out} ->
        expand_pool_units(out.mana_added, ManaPool.tags(out.mana_added) != [])
      end)

    total_available = length(rctx.pool_units) + length(direct_units)
    base_tuple = activation_prefix_tuple(active, rctx.oid_ranks, rctx.flex_by_oid)

    if total_available < rctx.min_demand do
      best
    else
      eval_filter_orders(filters, rctx.pool_units ++ direct_units, base_tuple, rctx, best)
    end
  end

  defp eval_filter_orders(filters, init_avail, base_tuple, rctx, best) do
    Enum.reduce(permutations(filters), best, fn f_order, acc ->
      run_filter_order(f_order, init_avail, 0, 0, base_tuple, rctx, acc)
    end)
  end

  # The generated cases spend fewer than 100 total units, each worth at
  # most 103. Carry the origin alongside the tag and recover the number
  # of newly made units independently of the solver's edge weights.
  @made_charge 100_000
  # Only units of the final payment are counted. What a filter makes
  # has the origin of what was spent on it.
  defp from_pool?(origin), do: origin in [:initial, :tagged_initial]
  defp tagged?(origin), do: origin in [true, :tagged_initial]

  defp filter_output(out, input) do
    tag = ManaPool.tags(out.mana_added) != []

    origin =
      case {from_pool?(input), tag} do
        {true, true} -> :tagged_initial
        {true, false} -> :initial
        {false, _} -> tag
      end

    expand_pool_units(out.mana_added, origin)
  end

  defp spend(t, r, s, origin) do
    ref_unit_spend_cost(t, r, s) + if(from_pool?(origin), do: 0, else: @made_charge)
  end

  # The permanents come first. Newly made mana counts only against mana from the pool.
  defp build_full_tuple(prefix, pool_units, tags, spent) do
    made = if pool_units == [], do: 0, else: div(spent, @made_charge)
    List.to_tuple(Tuple.to_list(prefix) ++ [made, tags, rem(spent, @made_charge)])
  end

  defp run_filter_order([], avail, tag_count, spent_cost, base_tuple, rctx, best) do
    Enum.reduce(rctx.branches, best, fn branch, acc ->
      case min_outer_spend(avail, branch, rctx.spend_ctx, rctx.any_type?) do
        {:ok, outer_cost} ->
          cand =
            build_full_tuple(base_tuple, rctx.pool_units, tag_count, spent_cost + outer_cost)

          pick_min_tuple(acc, cand)

        :infeasible ->
          acc
      end
    end)
  end

  defp run_filter_order(
         [{f_src, f_out} | rest],
         avail,
         tag_count,
         spent_cost,
         base_tuple,
         rctx,
         best
       ) do
    distinct_picks =
      avail
      |> Enum.with_index()
      |> Enum.uniq_by(&elem(&1, 0))
      |> Enum.filter(fn {{t, r, snow?, _tag?}, _idx} ->
        ref_accepts_input?(f_out.mana_cost, t, snow?) and
          ref_usable?(t, r, f_src.filter_spend_context)
      end)

    Enum.reduce(distinct_picks, best, fn {{in_t, in_r, in_s, in_tag?}, idx}, acc ->
      next_avail = List.delete_at(avail, idx) ++ filter_output(f_out, in_tag?)
      next_tags = tag_count + if(tagged?(in_tag?), do: 1, else: 0)
      next_spent = spent_cost + ref_unit_spend_cost(in_t, in_r, in_s)
      run_filter_order(rest, next_avail, next_tags, next_spent, base_tuple, rctx, acc)
    end)
  end

  defp min_outer_spend(avail, branch, spend_ctx, true) do
    demand = ManaCost.mana_value(branch)
    snow_need = Map.get(branch, :S, 0)
    rem_need = demand - snow_need

    usable =
      avail
      |> Enum.filter(fn {t, r, _s, _tag?} -> ref_usable?(t, r, spend_ctx) end)
      |> Enum.map(fn {t, r, s, origin} -> {s, spend(t, r, s, origin)} end)

    {snow_costs, nonsnow_costs} =
      usable
      |> Enum.split_with(&elem(&1, 0))
      |> then(fn {s, ns} ->
        {s |> Enum.map(&elem(&1, 1)) |> Enum.sort(), ns |> Enum.map(&elem(&1, 1)) |> Enum.sort()}
      end)

    if length(snow_costs) < snow_need do
      :infeasible
    else
      {paid_snow, rem_snow} = Enum.split(snow_costs, snow_need)
      leftovers = Enum.sort(rem_snow ++ nonsnow_costs)

      if length(leftovers) < rem_need do
        :infeasible
      else
        {:ok, Enum.sum(paid_snow) + (leftovers |> Enum.take(rem_need) |> Enum.sum())}
      end
    end
  end

  defp min_outer_spend(avail, branch, spend_ctx, false) do
    usable = Enum.filter(avail, fn {t, r, _s, _tag?} -> ref_usable?(t, r, spend_ctx) end)

    by_type =
      usable
      |> Enum.group_by(&elem(&1, 0), fn {t, r, s, origin} -> {s, spend(t, r, s, origin)} end)

    snow_need = Map.get(branch, :S, 0)
    gen_need = Map.get(branch, :generic, 0)
    min_typed_plus_snow_and_gen(@mana_types, branch, by_type, snow_need, gen_need)
  end

  # Exact min-cost outer spend with typed demands, {S}, and generic:
  # For each mana type mt, if we allocate k_snow of the snow units to typed demand mt (leaving
  # the rest for {S}/generic), since snow units have strictly higher spend cost than otherwise
  # identical non-snow units, we try all feasible snow counts used for typed demand mt.
  defp min_typed_plus_snow_and_gen(types, branch, by_type, snow_need, gen_need) do
    pay_typed_splits(types, branch, by_type, 0, [], [])
    |> Enum.reduce(:infeasible, fn split, best ->
      score_typed_split(split, snow_need, gen_need, best)
    end)
  end

  defp score_typed_split({typed_cost, snow_left, nonsnow_left}, snow_need, gen_need, best) do
    if length(snow_left) < snow_need do
      best
    else
      {paid_snow, rem_snow} = Enum.split(Enum.sort(snow_left), snow_need)
      leftovers = Enum.sort(rem_snow ++ nonsnow_left)
      score_generic_remainder(typed_cost + Enum.sum(paid_snow), leftovers, gen_need, best)
    end
  end

  defp score_generic_remainder(base_cost, leftovers, gen_need, best) do
    if length(leftovers) < gen_need do
      best
    else
      total = base_cost + (leftovers |> Enum.take(gen_need) |> Enum.sum())
      pick_min_tuple(best, total)
    end
  end

  defp pay_typed_splits([], _branch, _by_type, cost_acc, s_left, ns_left) do
    [{cost_acc, s_left, ns_left}]
  end

  defp pay_typed_splits([mt | rest], branch, by_type, cost_acc, s_left, ns_left) do
    need = Map.get(branch, mt, 0)
    units = Map.get(by_type, mt, [])

    if length(units) < need do
      []
    else
      {snow_u, nonsnow_u} =
        units
        |> Enum.split_with(&elem(&1, 0))
        |> then(fn {s, ns} ->
          {s |> Enum.map(&elem(&1, 1)) |> Enum.sort(),
           ns |> Enum.map(&elem(&1, 1)) |> Enum.sort()}
        end)

      min_s = max(0, need - length(nonsnow_u))
      max_s = min(need, length(snow_u))

      Enum.flat_map(min_s..max_s, fn k_s ->
        k_ns = need - k_s
        {paid_s, rem_s} = Enum.split(snow_u, k_s)
        {paid_ns, rem_ns} = Enum.split(nonsnow_u, k_ns)

        pay_typed_splits(
          rest,
          branch,
          by_type,
          cost_acc + Enum.sum(paid_s) + Enum.sum(paid_ns),
          rem_s ++ s_left,
          rem_ns ++ ns_left
        )
      end)
    end
  end

  # --- Independent Plan Verifier & Policy-Cost Scorer ---

  defp verify_and_score_plan(plan, pool, sources, cost, spend_ctx, any_type?) do
    sorted_sources = Enum.sort_by(sources, & &1.oid)
    oid_ranks = sorted_sources |> Enum.with_index() |> Map.new(fn {s, i} -> {s.oid, i} end)
    flex_by_oid = Map.new(sorted_sources, &{&1.oid, source_flex(&1)})
    by_oid = Map.new(sorted_sources, &{&1.oid, &1})

    steps = Enum.zip(plan.activations, plan.step_details)

    init_sim = %{
      units: expand_pool_units(pool, :initial),
      seen: MapSet.new(),
      activated: [],
      tags: 0,
      spent: 0
    }

    with {:ok, sim} <- simulate_steps(steps, by_oid, init_sim),
         {:ok, outer_spent_cost} <-
           verify_outer_payment(plan, sim.units, cost, spend_ctx, any_type?) do
      base_tuple = activation_prefix_tuple(sim.activated, oid_ranks, flex_by_oid)
      spent = sim.spent + outer_spent_cost
      full_tuple = build_full_tuple(base_tuple, init_sim.units, sim.tags, spent)
      {:ok, full_tuple}
    end
  end

  defp simulate_steps([], _by_oid, sim), do: {:ok, sim}

  defp simulate_steps([step | rest], by_oid, sim) do
    case apply_sim_step(step, by_oid, sim) do
      {:ok, next_sim} -> simulate_steps(rest, by_oid, next_sim)
      {:error, _} = err -> err
    end
  end

  defp apply_sim_step({{oid, ab_id, chosen_mana}, detail}, by_oid, sim) do
    if MapSet.member?(sim.seen, oid) do
      {:error, {:duplicate_activation, oid}}
    else
      src = Map.fetch!(by_oid, oid)
      next_sim = %{sim | seen: MapSet.put(sim.seen, oid)}
      execute_source_step(src, ab_id, chosen_mana, detail, next_sim)
    end
  end

  defp execute_source_step(%{kind: :filter} = src, ab_id, chosen_mana, detail, sim) do
    with %{inner_pay: inner_pay} <- detail,
         [{key, 1}] <- Map.to_list(inner_pay),
         {in_t, in_r, in_s} <- unpack_unit_key(key),
         {:ok, out} <-
           match_filter_outcome_ref(
             src,
             ab_id,
             chosen_mana,
             Map.get(detail, :hybrid_choice),
             in_t,
             in_s
           ),
         true <- ref_usable?(in_t, in_r, src.filter_spend_context),
         {:ok, consumed_tag?, rest_units} <- consume_one_unit(sim.units, in_t, in_r, in_s) do
      added = filter_output(out, consumed_tag?)

      {:ok,
       %{
         sim
         | units: rest_units ++ added,
           activated: [{src, out} | sim.activated],
           tags: sim.tags + if(tagged?(consumed_tag?), do: 1, else: 0),
           spent: sim.spent + ref_unit_spend_cost(in_t, in_r, in_s)
       }}
    else
      _ -> {:error, {:invalid_filter_step, src.oid}}
    end
  end

  defp execute_source_step(src, ab_id, chosen_mana, detail, sim) do
    case match_direct_outcome(src, ab_id, chosen_mana, Map.get(detail, :hybrid_choice)) do
      {:ok, out} ->
        added = expand_pool_units(out.mana_added, ManaPool.tags(out.mana_added) != [])
        {:ok, %{sim | units: sim.units ++ added, activated: [{src, out} | sim.activated]}}

      :error ->
        {:error, {:outcome_not_found, src.oid, ab_id, chosen_mana}}
    end
  end

  defp match_direct_outcome(src, ab_id, chosen_mana, hybrid_choice) do
    src
    |> source_outcomes()
    |> Enum.find(fn o ->
      o.ab_id == ab_id and o.chosen_mana == chosen_mana and o.hybrid_choice == hybrid_choice
    end)
    |> case do
      nil -> :error
      out -> {:ok, out}
    end
  end

  defp match_filter_outcome_ref(src, ab_id, chosen_mana, hybrid_choice, in_t, in_s) do
    src.outcomes
    |> Enum.find(fn o ->
      o.ab_id == ab_id and o.chosen_mana == chosen_mana and o.hybrid_choice == hybrid_choice and
        ref_accepts_input?(o.mana_cost, in_t, in_s)
    end)
    |> case do
      nil -> :error
      out -> {:ok, out}
    end
  end

  defp unpack_unit_key({t, r, s}), do: {t, r, s}
  defp unpack_unit_key({t, r}), do: {t, r, false}

  defp consume_one_unit(units, type, restr, snow?) do
    Enum.find_value([:initial, false, :tagged_initial, true], :error, fn origin ->
      case Enum.find_index(units, &(&1 == {type, restr, snow?, origin})) do
        nil -> nil
        i -> {:ok, origin, List.delete_at(units, i)}
      end
    end)
  end

  defp verify_outer_payment(plan, sim_units, cost, spend_ctx, any_type?) do
    unit_alloc = plan.unit_allocation

    {alloc_from_units, snow_by_type} =
      Enum.reduce(unit_alloc, {%{}, %{}}, fn {key, count}, {a_acc, s_acc} ->
        {t, _r, s} = unpack_unit_key(key)
        next_a = Map.update(a_acc, t, count, &(&1 + count))
        next_s = if s, do: Map.update(s_acc, t, count, &(&1 + count)), else: s_acc
        {next_a, next_s}
      end)

    with true <- alloc_from_units == plan.allocation,
         {:ok, outer_cost} <-
           consume_outer_units(Map.to_list(unit_alloc), sim_units, spend_ctx, 0),
         true <- allocation_pays_cost?(plan.allocation, snow_by_type, cost, any_type?) do
      {:ok, outer_cost}
    else
      _ -> {:error, :outer_payment_invalid}
    end
  end

  defp consume_outer_units([], _sim_units, _spend_ctx, acc), do: {:ok, acc}

  defp consume_outer_units([{key, count} | rest], sim_units, spend_ctx, acc) do
    {t, r, s} = unpack_unit_key(key)

    with true <- ref_usable?(t, r, spend_ctx),
         {:ok, origin, rem_units} <- consume_one_unit(sim_units, t, r, s) do
      next = if count == 1, do: rest, else: [{key, count - 1} | rest]
      consume_outer_units(next, rem_units, spend_ctx, acc + spend(t, r, s, origin))
    else
      _ -> :error
    end
  end

  defp allocation_pays_cost?(alloc, snow_by_type, cost, true) do
    total = alloc |> Map.values() |> Enum.sum()
    total_snow = snow_by_type |> Map.values() |> Enum.sum()

    Enum.any?(ManaCost.expand_hybrid_costs(cost), fn branch ->
      ManaCost.mana_value(branch) == total and total_snow >= Map.get(branch, :S, 0)
    end)
  end

  defp allocation_pays_cost?(alloc, snow_by_type, cost, false) do
    Enum.any?(ManaCost.expand_hybrid_costs(cost), fn branch ->
      typed_ok? =
        Enum.all?(@mana_types, fn mt ->
          Map.get(alloc, mt, 0) >= Map.get(branch, mt, 0)
        end)

      snow_avail_for_s =
        Enum.reduce(@mana_types, 0, fn mt, acc ->
          excess = max(Map.get(alloc, mt, 0) - Map.get(branch, mt, 0), 0)
          acc + min(Map.get(snow_by_type, mt, 0), excess)
        end)

      total_alloc = alloc |> Map.values() |> Enum.sum()

      typed_ok? and total_alloc == ManaCost.mana_value(branch) and
        snow_avail_for_s >= Map.get(branch, :S, 0)
    end)
  end

  # --- Shared Pure Helpers for Reference ---

  defp zero_policy_tuple do
    {0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0}
  end

  defp activation_prefix_tuple(activated, oid_ranks, flex_by_oid) do
    Enum.reduce(activated, {0, 0, 0, 0, 0, 0, 0, 0, 0, 0}, fn {src, out}, acc ->
      add_activation_to_prefix(acc, src, out, oid_ranks, flex_by_oid)
    end)
  end

  defp add_activation_to_prefix(
         {sac, ctr, flt, cre, art, lnd, unres, flx, yld, oid_sum},
         src,
         out,
         oid_ranks,
         flex_by_oid
       ) do
    {d_sac, d_ctr} = outcome_tier_delta(out)
    {d_flt, d_cre, d_art, d_lnd} = perm_tier_delta(src)
    d_unres = outcome_unres_delta(out)

    {
      sac + d_sac,
      ctr + d_ctr,
      flt + d_flt,
      cre + d_cre,
      art + d_art,
      lnd + d_lnd,
      unres + d_unres,
      flx + Map.fetch!(flex_by_oid, src.oid),
      yld + out.total_yield,
      oid_sum + Map.fetch!(oid_ranks, src.oid)
    }
  end

  defp outcome_tier_delta(%{leaves_self?: true}), do: {1, 0}
  defp outcome_tier_delta(%{removes_self_counters?: true}), do: {0, 1}
  defp outcome_tier_delta(_out), do: {0, 0}

  defp perm_tier_delta(%{kind: :filter}), do: {1, 0, 0, 0}
  defp perm_tier_delta(%{creature?: true}), do: {0, 1, 0, 0}
  defp perm_tier_delta(%{land?: true}), do: {0, 0, 0, 1}
  defp perm_tier_delta(_src), do: {0, 0, 1, 0}

  defp outcome_unres_delta(out) do
    groups = ManaPool.restriction_counts(out.mana_added)

    if groups != [] and Enum.all?(groups, fn {{_, r}, _} -> not is_nil(r) end) do
      0
    else
      1
    end
  end

  defp source_outcomes(%{kind: :bundle, outcome: o}), do: [o]
  defp source_outcomes(%{outcomes: outs}), do: outs

  defp source_flex(src) do
    src
    |> source_outcomes()
    |> Enum.flat_map(fn o ->
      o.mana_added |> ManaPool.restriction_counts() |> Enum.map(fn {{t, _}, _} -> t end)
    end)
    |> Enum.uniq()
    |> length()
  end

  defp expand_pool_units(pool, tagged?) do
    for {{t, r, s}, count} <- ManaPool.unit_class_counts(pool), _ <- 1..count do
      {t, r, s, tagged?}
    end
  end

  defp ref_unit_spend_cost(:C, nil, false), do: 100
  defp ref_unit_spend_cost(:C, nil, true), do: 101
  defp ref_unit_spend_cost(_t, nil, false), do: 102
  defp ref_unit_spend_cost(_t, nil, true), do: 103
  defp ref_unit_spend_cost(:C, _r, false), do: 10
  defp ref_unit_spend_cost(:C, _r, true), do: 11
  defp ref_unit_spend_cost(_t, _r, false), do: 12
  defp ref_unit_spend_cost(_t, _r, true), do: 13

  defp ref_usable?(_t, nil, _ctx), do: true
  defp ref_usable?(_t, restr, ctx), do: ManaPool.restriction_allows?(restr, ctx)

  defp ref_accepts_input?(%{S: n}, _t, snow?) when is_integer(n) and n > 0, do: snow?
  defp ref_accepts_input?(%{generic: n}, _t, _snow?) when is_integer(n) and n > 0, do: true

  defp ref_accepts_input?(mc, t, _snow?) when is_map(mc) do
    Map.get(mc, t, 0) > 0 or
      Enum.any?(mc, fn
        {{:hybrid, a, b}, n} when is_integer(n) and n > 0 -> t == a or t == b
        _ -> false
      end)
  end

  defp ref_accepts_input?(_, _, _), do: false

  defp pick_min_tuple(:infeasible, cand), do: {:ok, cand}
  defp pick_min_tuple({:ok, cur}, cand) when cand < cur, do: {:ok, cand}
  defp pick_min_tuple({:ok, cur}, _cand), do: {:ok, cur}

  defp ref_cartesian([]), do: [[]]

  defp ref_cartesian([head | tail]) do
    rest = ref_cartesian(tail)
    for item <- head, combo <- rest, do: [item | combo]
  end

  defp permutations([]), do: [[]]

  defp permutations(list) do
    for elem <- list, rest <- permutations(list -- [elem]), do: [elem | rest]
  end
end
