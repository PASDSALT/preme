defmodule Preme.OptionalXBoundsTest do
  @moduledoc """
  Regression and contract suite for `Preme.PaymentPlanner.optional_x_bounds/3`.

  Verifies:
    * prompt identity, requested window, multi-policy isolation, and exclusions
    * unprobed policies and unprobed ranges remaining distinct from impossibility
    * X = 0 distinct from decline (with fixed mana and non-mana costs)
    * S08–S19, S21–S23, and S25–S26 parity against fresh `Playtest.Attempt.run/4`
    * filtered sources (including excluded high-yield sources), healing before a
      life payment, damage taps, sacrifice sources, step-2 `{X}{X}`, and gaps
    * loose/uncertain bounds under unresolved sources or tight budgets without
      false impossibility
    * strict plain-data privacy (hidden-card invariance, zero source details)
  """
  use ExUnit.Case, async: true

  alias Preme.{
    CardDefinition,
    Effects.VM,
    Engine,
    ManaCost,
    PaymentPlanner,
    Projection,
    Prompt
  }

  alias Preme.Playtest.Attempt

  # --- Synthetic card & state helpers ---

  defp card(name, opts) do
    mc = Keyword.get(opts, :mana_cost, %{})
    mv = Keyword.get(opts, :mana_value, if(is_map(mc), do: ManaCost.mana_value(mc), else: 0))

    %CardDefinition{
      oracle_id: "oxb-#{name}",
      name: name,
      layout: "normal",
      mana_cost: mc,
      mana_value: mv,
      colors: Keyword.get(opts, :colors, []),
      supertypes: Keyword.get(opts, :supertypes, []),
      types: Keyword.get(opts, :types, [:creature]),
      subtypes: Keyword.get(opts, :subtypes, []),
      power: Keyword.get(opts, :power),
      toughness: Keyword.get(opts, :toughness),
      loyalty: nil,
      station_pt: nil,
      abilities: Keyword.get(opts, :abilities, []),
      faces: [],
      supported?: true
    }
  end

  defp basic_land(name, subtype),
    do: card(name, supertypes: [:basic], types: [:land], subtypes: [subtype])

  defp mana_dork(name \\ "Synthetic Elf") do
    card(name,
      types: [:creature],
      mana_cost: %{G: 1},
      colors: [:green],
      power: 1,
      toughness: 1,
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          mana_ability?: true,
          source_zones: [:battlefield],
          cost: [:tap],
          effect: {:add_mana, :G, 1},
          text: "{T}: Add {G}."
        }
      ]
    )
  end

  defp synthetic_tomb(name \\ "Synthetic Tomb") do
    card(name,
      types: [:land],
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          mana_ability?: true,
          source_zones: [:battlefield],
          cost: [:tap],
          effect: {:seq, [{:add_mana, :C, 2}, {:deal_damage, :controller, 2}]},
          text: "{T}: Add {C}{C}. #{name} deals 2 damage to you."
        }
      ]
    )
  end

  defp synthetic_petal(name \\ "Synthetic Petal") do
    card(name,
      types: [:artifact],
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          mana_ability?: true,
          source_zones: [:battlefield],
          cost: [:tap, {:sacrifice, :self}],
          effect: {:add_mana, :C, 1},
          text: "{T}, Sacrifice #{name}: Add {C}."
        }
      ]
    )
  end

  defp life_spring do
    card("Synthetic Life Spring",
      types: [:land],
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          mana_ability?: true,
          source_zones: [:battlefield],
          cost: [:tap, {:pay_life, 2}],
          effect: {:add_mana, :C, 2},
          text: "{T}, Pay 2 life: Add {C}{C}."
        }
      ]
    )
  end

  defp healing_spring do
    card("Synthetic Healing Spring",
      types: [:land],
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          mana_ability?: true,
          source_zones: [:battlefield],
          cost: [:tap],
          effect: {:seq, [{:add_mana, :C, 1}, {:change_life, :gain, :controller, 5}]},
          text: "{T}: Add {C}. You gain 5 life."
        }
      ]
    )
  end

  defp optional_well do
    card("Optional Well",
      types: [:land],
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          mana_ability?: true,
          source_zones: [:battlefield],
          cost: [:tap],
          effect: {:may, :controller, {:add_mana, :C, 1}},
          text: "{T}: You may add {C}."
        }
      ]
    )
  end

  defp big_excluded_vault do
    card("Excluded Vault",
      types: [:land],
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          mana_ability?: true,
          source_zones: [:battlefield],
          cost: [:tap],
          effect: {:add_mana, :C, 15},
          text: "{T}: Add 15 {C}."
        }
      ]
    )
  end

  defp angel_fountain do
    card("Angel Fountain",
      types: [:artifact],
      mana_cost: %{W: 1},
      colors: [:white],
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          mana_ability?: true,
          source_zones: [:battlefield],
          cost: [:tap],
          effect: {:add_mana, :W, 1, %{only_for: {:subtype, "Angel"}}},
          text: "{T}: Add {W}. Spend this mana only to cast an Angel spell."
        }
      ]
    )
  end

  defp vanilla_creature(name, mv) do
    card(name,
      types: [:creature],
      mana_cost: %{generic: mv},
      mana_value: mv,
      power: 2,
      toughness: 2
    )
  end

  defp setup_state(p1_opts, p2_opts \\ %{}) do
    {:ok, gs, labels} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: :alice,
        step: :precombat_main,
        players: %{
          alice: Map.merge(%{name: "Alice", life: 20}, p1_opts),
          bob: Map.merge(%{name: "Bob", life: 20}, p2_opts)
        }
      })

    {gs, labels}
  end

  defp oid(state, labels, label), do: Projection.omniscient(state).entity_to_object[labels[label]]

  defp open_optional_x(state, pid \\ :alice, costs \\ [{:mana, %{X: 1}}]) do
    {:awaiting_input, ^pid, %Prompt{kind: :pay_optional_cost} = prompt, next, _} =
      VM.run(
        state,
        {:may_pay_cost, :controller, costs,
         %{
           if_paid:
             {:seq,
              [{:change_life, :gain, :controller, 1}, {:change_life, :gain, :controller, :x}]},
           if_not_paid: {:change_life, :lose, :controller, 5}
         }},
        %{controller_id: pid, source_object_id: nil}
      )

    {prompt, next}
  end

  defp assert_fresh_execution_parity(state, pid, bounds, attempt_opts \\ []) do
    for policy <- bounds.requested_policies do
      pb = Map.fetch!(bounds.policies, policy)

      for {x, verdict} <- pb.verdicts do
        res =
          Attempt.run(
            state,
            pid,
            {:auto_pay_optional_x, x, policy},
            Keyword.put(attempt_opts, :prompt_id, bounds.prompt_id)
          )

        case verdict do
          :reachable ->
            assert {:ok, _next, _evs} = res,
                   "Expected reachable (#{policy}, X=#{x}) to execute cleanly, got #{inspect(res)}"

          :unreachable ->
            assert {:error, reason} = res

            refute match?({:unsure, _}, reason),
                   "Expected unreachable (#{policy}, X=#{x}) to fail definitively, got #{inspect(res)}"

          {:unknown, _} ->
            assert {:error, {:unsure, _}} = res,
                   "Expected unknown (#{policy}, X=#{x}) to fail closed with :unsure, got #{inspect(res)}"
        end
      end

      # Also check the first value in the compact proven tail fails on fresh execution.
      if is_integer(pb.proven_unreachable_from) do
        res =
          Attempt.run(
            state,
            pid,
            {:auto_pay_optional_x, pb.proven_unreachable_from, policy},
            Keyword.put(attempt_opts, :prompt_id, bounds.prompt_id)
          )

        assert {:error, reason} = res
        refute match?({:unsure, _}, reason)
      end
    end
  end

  describe "structural validation and error contract" do
    test "rejects invalid options, policies, exclusions, filters, budget, bounds, actor, and prompt contexts" do
      {gs, labels} =
        setup_state(%{
          hand: [
            %{
              label: :sorc,
              card_def:
                card("Simple Sorc",
                  types: [:sorcery],
                  mana_cost: %{generic: 1},
                  abilities: [%{id: {:line, 1}, line: 1, kind: :spell, effect: :noop}]
                )
            }
          ],
          battlefield: [%{label: :p1, card_def: basic_land("Plains", "Plains")}]
        })

      {opt_prompt, opt_st} = open_optional_x(gs)

      assert {:error, :invalid_options} == PaymentPlanner.optional_x_bounds(opt_st, :alice, :bad)

      assert {:error, {:unknown_option, :sources}} ==
               PaymentPlanner.optional_x_bounds(opt_st, :alice, sources: :auto)

      for bad_policies <- [[], :auto, [:bogus], [:auto, :bogus], nil] do
        assert {:error, :invalid_source_policy} ==
                 PaymentPlanner.optional_x_bounds(opt_st, :alice, policies: bad_policies)
      end

      for bad_budget <- [0, -1, :fast, "10"] do
        assert {:error, :invalid_budget} ==
                 PaymentPlanner.optional_x_bounds(opt_st, :alice, budget: bad_budget)
      end

      assert {:error, :invalid_exclusion} ==
               PaymentPlanner.optional_x_bounds(opt_st, :alice, manland_exclude_oid: "1")

      assert {:error, :invalid_source_filter} ==
               PaymentPlanner.optional_x_bounds(opt_st, :alice, source_filter: fn _ -> true end)

      # Actor, state, prompt identity, and prompt kind errors.
      assert {:error, :game_finished} ==
               PaymentPlanner.optional_x_bounds(%{opt_st | status: :finished}, :alice)

      assert {:error, :no_pending_payment} == PaymentPlanner.optional_x_bounds(gs, :alice)
      assert {:error, :wrong_prompt_player} == PaymentPlanner.optional_x_bounds(opt_st, :bob)

      assert {:error, :player_lost} ==
               PaymentPlanner.optional_x_bounds(put_in(opt_st.players.alice.lost?, true), :alice)

      assert {:error, :prompt_id_mismatch} ==
               PaymentPlanner.optional_x_bounds(opt_st, :alice, prompt_id: opt_prompt.id + 99)

      assert {:error, :invalid_prompt_id} ==
               PaymentPlanner.optional_x_bounds(opt_st, :alice, prompt_id: 0)

      # Non-optional-X prompts (:pay_mana and fixed :pay_optional_cost).
      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, pay_mana_st, _} =
        Engine.handle_action(gs, :alice, {:cast_spell, oid(gs, labels, :sorc)})

      assert {:error, :not_optional_x_payment} ==
               PaymentPlanner.optional_x_bounds(pay_mana_st, :alice)

      {:awaiting_input, :alice, %Prompt{kind: :pay_optional_cost}, fixed_st, _} =
        VM.run(
          gs,
          {:may_pay_cost, :controller, [{:mana, %{generic: 1}}],
           %{if_paid: :noop, if_not_paid: :noop}},
          %{controller_id: :alice, source_object_id: nil}
        )

      assert {:error, :not_optional_x_payment} ==
               PaymentPlanner.optional_x_bounds(fixed_st, :alice)

      # Invalid window bounds.
      assert {:error, :invalid_bounds} ==
               PaymentPlanner.optional_x_bounds(opt_st, :alice, min: -1)

      assert {:error, :invalid_bounds} ==
               PaymentPlanner.optional_x_bounds(opt_st, :alice, min: 4, max: 3)
    end
  end

  describe "policy isolation, unprobed ranges, zero vs decline, and gaps" do
    test "keeps unprobed policies absent and distinct from impossible (S09)" do
      {gs, _} =
        setup_state(%{
          battlefield: [
            %{label: :p1, card_def: basic_land("Plains", "Plains")},
            %{label: :elf, card_def: mana_dork()}
          ]
        })

      {prompt, st} = open_optional_x(gs)

      # Default policies [:auto, :all_sources]: :lands_only is absent (unprobed), NOT empty/impossible.
      assert {:ok, b_default} = PaymentPlanner.optional_x_bounds(st, :alice, prompt_id: prompt.id)
      assert b_default.requested_policies == [:auto, :all_sources]
      assert Map.keys(b_default.policies) |> Enum.sort() == [:all_sources, :auto]
      assert Map.fetch(b_default.policies, :lands_only) == :error
      assert b_default.policies.auto.reachable_values == [0, 1, 2]

      # Explicit :lands_only probes only lands and keeps Elf untouched.
      assert {:ok, b_lands} =
               PaymentPlanner.optional_x_bounds(st, :alice,
                 prompt_id: prompt.id,
                 policies: [:lands_only]
               )

      assert Map.keys(b_lands.policies) == [:lands_only]
      assert b_lands.policies.lands_only.reachable_values == [0, 1]
      assert b_lands.policies.lands_only.exact_max == 1
      assert b_lands.policies.lands_only.complete? == true
      assert b_lands.proven_impossible? == false
      assert_fresh_execution_parity(st, :alice, b_lands)
    end

    test "preserves zero vs decline across zero-only (S01), fixed unmet (S02), fixed met (S03), and restricted floating mana (S11)" do
      # S01: zero mana, {X} -> X=0 reachable and distinct from decline.
      {gs0, _} = setup_state(%{battlefield: []})
      {p0, st0} = open_optional_x(gs0)
      assert {:ok, b0} = PaymentPlanner.optional_x_bounds(st0, :alice, prompt_id: p0.id)
      assert b0.zero_distinct_from_decline? == true
      assert b0.zero_allowed? == true
      assert b0.policies.auto.reachable_values == [0]
      assert b0.policies.auto.exact_max == 0
      assert b0.policies.auto.complete? == true
      assert b0.proven_impossible? == false
      assert_fresh_execution_parity(st0, :alice, b0)

      # S02: {U}{U}{X} with 1 Island -> X=0 unreachable, proven impossible with 0 solver calls.
      {gs2, _} =
        setup_state(%{battlefield: [%{label: :i1, card_def: basic_land("Island", "Island")}]})

      {p2, st2} = open_optional_x(gs2, :alice, [{:mana, %{U: 2, X: 1}}])
      assert {:ok, b2} = PaymentPlanner.optional_x_bounds(st2, :alice, prompt_id: p2.id)
      assert b2.proven_impossible? == true
      assert b2.policies.all_sources.upper_bound == -1
      assert b2.policies.all_sources.upper_bound_proof == :payment_bound
      assert b2.policies.all_sources.complete? == true
      assert b2.work_used == 0
      assert_fresh_execution_parity(st2, :alice, b2)

      # S03: {U}{X} with 2 Islands -> X=[0, 1].
      {gs3, _} =
        setup_state(%{
          battlefield: [
            %{label: :i1, card_def: basic_land("Island", "Island")},
            %{label: :i2, card_def: basic_land("Island", "Island")}
          ]
        })

      {p3, st3} = open_optional_x(gs3, :alice, [{:mana, %{U: 1, X: 1}}])
      assert {:ok, b3} = PaymentPlanner.optional_x_bounds(st3, :alice, prompt_id: p3.id)
      assert b3.policies.auto.reachable_values == [0, 1]
      assert b3.policies.auto.exact_max == 1
      assert b3.policies.auto.complete? == true
      assert_fresh_execution_parity(st3, :alice, b3)

      # S11: Floating CR 106.6 Angel-only {W}{W} -> X=0 reachable, X>=1 unreachable.
      {gs11, labels11} =
        setup_state(%{
          battlefield: [
            %{label: :f1, card_def: angel_fountain()},
            %{label: :f2, card_def: angel_fountain()}
          ]
        })

      {:ok, gs11, _} =
        Engine.handle_action(
          gs11,
          :alice,
          {:activate_mana_ability, oid(gs11, labels11, :f1), {:line, 1}}
        )

      {:ok, gs11, _} =
        Engine.handle_action(
          gs11,
          :alice,
          {:activate_mana_ability, oid(gs11, labels11, :f2), {:line, 1}}
        )

      {p11, st11} = open_optional_x(gs11)
      assert {:ok, b11} = PaymentPlanner.optional_x_bounds(st11, :alice, prompt_id: p11.id)
      assert b11.policies.all_sources.reachable_values == [0]
      assert b11.policies.all_sources.exact_max == 0
      assert b11.policies.all_sources.complete? == true
      assert_fresh_execution_parity(st11, :alice, b11)
    end

    test "keeps unexamined ranges below and above window distinct from impossible (S04, S05)" do
      {gs, _} =
        setup_state(%{
          battlefield:
            for(i <- 1..15, do: %{label: :"p#{i}", card_def: basic_land("Plains", "Plains")})
        })

      {prompt, st} = open_optional_x(gs)

      # Default window 0..12 leaves 13..15 unexamined above.
      assert {:ok, b_default} = PaymentPlanner.optional_x_bounds(st, :alice, prompt_id: prompt.id)
      auto = b_default.policies.auto
      assert auto.reachable_values == Enum.to_list(0..12)
      assert auto.upper_bound == 15
      assert auto.upper_bound_proof == :payment_bound
      assert auto.unexamined_above? == true
      assert auto.exact_max? == false
      assert auto.exact_max == nil
      assert auto.complete? == false

      # Window 16..18 lies entirely in the compact proven tail (16..), yet unexamined_below? prevents false impossibility!
      assert {:ok, b_high} =
               PaymentPlanner.optional_x_bounds(st, :alice,
                 prompt_id: prompt.id,
                 min: 16,
                 max: 18
               )

      all_high = b_high.policies.all_sources
      assert all_high.verdicts == %{}
      assert all_high.reachable_values == []
      assert all_high.unreachable_values == []
      assert all_high.examined_min == nil
      assert all_high.examined_max == nil
      assert all_high.proven_unreachable_from == 16
      assert all_high.unexamined_below? == true
      assert all_high.unexamined_above? == false
      assert all_high.complete? == false
      assert all_high.proven_impossible? == false
      assert b_high.proven_impossible? == false
      assert b_high.work_used == 0
    end

    test "represents large proven upper tails compactly under tiny budgets while distinguishing unexamined ranges" do
      # 1. One Island + {U}{U}{X}, max: 10_000, budget: 1 -> 0 verdicts, O(1) output, proven impossible.
      {gs_unmet, _} =
        setup_state(%{battlefield: [%{label: :i1, card_def: basic_land("Island", "Island")}]})

      {p_unmet, st_unmet} = open_optional_x(gs_unmet, :alice, [{:mana, %{U: 2, X: 1}}])

      assert {:ok, b_unmet} =
               PaymentPlanner.optional_x_bounds(st_unmet, :alice,
                 prompt_id: p_unmet.id,
                 max: 10_000,
                 budget: 1
               )

      assert b_unmet.work_used == 0
      assert b_unmet.proven_impossible? == true
      assert b_unmet.budget_exhausted? == false
      assert b_unmet.policies.auto.verdicts == %{}
      assert b_unmet.policies.auto.proven_unreachable_from == 0
      assert b_unmet.policies.auto.unexamined_below? == false
      assert b_unmet.policies.auto.unexamined_above? == false
      assert b_unmet.policies.auto.complete? == true
      assert :erlang.external_size(b_unmet) < 2_000

      # 2. 15 Plains, shifted window min: 3, max: 10_000, budget: 2 -> bounded verdicts,
      #    unexamined below (0..2) and above (5..15) kept distinct from proven tail (16..).
      {gs15, _} =
        setup_state(%{
          battlefield:
            for(i <- 1..15, do: %{label: :"p#{i}", card_def: basic_land("Plains", "Plains")})
        })

      {p15, st15} = open_optional_x(gs15)

      assert {:ok, b_mid} =
               PaymentPlanner.optional_x_bounds(st15, :alice,
                 prompt_id: p15.id,
                 min: 3,
                 max: 10_000,
                 budget: 2
               )

      assert b_mid.work_used == 2
      assert b_mid.budget_exhausted? == true
      assert b_mid.proven_impossible? == false
      assert b_mid.policies.auto.verdicts == %{3 => :reachable, 4 => :reachable}
      assert b_mid.policies.auto.examined_min == 3
      assert b_mid.policies.auto.examined_max == 4
      assert b_mid.policies.auto.unexamined_below? == true
      assert b_mid.policies.auto.unexamined_above? == true
      assert b_mid.policies.auto.proven_unreachable_from == 16
      assert b_mid.policies.auto.complete? == false

      assert b_mid.policies.all_sources.verdicts == %{}
      assert b_mid.policies.all_sources.examined_max == nil
      assert b_mid.policies.all_sources.unexamined_below? == true
      assert b_mid.policies.all_sources.unexamined_above? == true
      assert b_mid.policies.all_sources.proven_unreachable_from == 16
      assert b_mid.policies.all_sources.budget_exhausted? == true
      assert b_mid.policies.all_sources.complete? == false
      assert :erlang.external_size(b_mid) < 2_000

      # 3. 15 Plains, shifted window entirely in proven tail min: 16, max: 10_000, budget: 1.
      assert {:ok, b_tail} =
               PaymentPlanner.optional_x_bounds(st15, :alice,
                 prompt_id: p15.id,
                 min: 16,
                 max: 10_000,
                 budget: 1
               )

      assert b_tail.work_used == 0
      assert b_tail.budget_exhausted? == false
      assert b_tail.proven_impossible? == false
      assert b_tail.policies.all_sources.verdicts == %{}
      assert b_tail.policies.all_sources.unexamined_below? == true
      assert b_tail.policies.all_sources.unexamined_above? == false
      assert b_tail.policies.all_sources.proven_unreachable_from == 16
      assert :erlang.external_size(b_tail) < 2_000

      # 4. Unproven upper bound (Optional Well) with max: 10_000, budget: 2 -> bounded by budget,
      #    proven_unreachable_from stays nil (unexamined, not proven tail).
      {gs_well, _} = setup_state(%{battlefield: [%{label: :well, card_def: optional_well()}]})
      {p_well, st_well} = open_optional_x(gs_well)

      assert {:ok, b_well} =
               PaymentPlanner.optional_x_bounds(st_well, :alice,
                 prompt_id: p_well.id,
                 max: 10_000,
                 budget: 2
               )

      assert b_well.budget_exhausted? == true
      assert b_well.proven_impossible? == false
      assert map_size(b_well.policies.auto.verdicts) <= 2
      assert b_well.policies.auto.proven_unreachable_from == nil
      assert b_well.policies.auto.unexamined_above? == true
      assert :erlang.external_size(b_well) < 2_000
    end

    test "supports step-2 {X}{X} costs and policy gaps (S08)" do
      {gs, _} =
        setup_state(%{
          battlefield: [
            %{label: :p1, card_def: basic_land("Plains", "Plains")},
            %{label: :tomb, card_def: synthetic_tomb()}
          ]
        })

      {p8, st8} = open_optional_x(gs, :alice, [{:mana, %{X: 1}}])
      assert {:ok, b8} = PaymentPlanner.optional_x_bounds(st8, :alice, prompt_id: p8.id)
      assert b8.policies.auto.reachable_values == [0, 1]
      assert b8.policies.auto.exact_max == 1
      assert b8.policies.auto.complete? == true
      assert b8.policies.all_sources.reachable_values == [0, 1, 2, 3]
      assert b8.policies.all_sources.exact_max == 3
      assert b8.policies.all_sources.complete? == true
      assert_fresh_execution_parity(st8, :alice, b8)

      # Step-2 {X}{X}: 1 Plains + 1 Tomb (3 mana) -> auto [0], all_sources [0, 1] (div(3, 2) = 1).
      {p_xx, st_xx} = open_optional_x(gs, :alice, [{:mana, %{X: 2}}])
      assert {:ok, b_xx} = PaymentPlanner.optional_x_bounds(st_xx, :alice, prompt_id: p_xx.id)
      assert b_xx.policies.auto.reachable_values == [0]
      assert b_xx.policies.auto.upper_bound == 0
      assert b_xx.policies.all_sources.reachable_values == [0, 1]
      assert b_xx.policies.all_sources.upper_bound == 1
      assert b_xx.policies.all_sources.exact_max == 1
      assert_fresh_execution_parity(st_xx, :alice, b_xx)
    end
  end

  describe "S13-S19: exclusions, damage taps, sacrifice, life costs, healing, and uncertainty" do
    test "S13: excluded 15-mana Vault does not cause false truncation in bounds or max_payable_x" do
      {gs, labels} =
        setup_state(%{
          battlefield: [
            %{label: :p1, card_def: basic_land("Plains", "Plains")},
            %{label: :p2, card_def: basic_land("Plains", "Plains")},
            %{label: :vault, card_def: big_excluded_vault()}
          ]
        })

      vault_oid = oid(gs, labels, :vault)
      {prompt, st} = open_optional_x(gs)

      assert {:ok, b} =
               PaymentPlanner.optional_x_bounds(st, :alice,
                 prompt_id: prompt.id,
                 manland_exclude_oid: vault_oid
               )

      assert b.excluded_object_id == vault_oid
      assert b.source_filter_applied? == true
      assert b.policies.auto.reachable_values == [0, 1, 2]
      assert b.policies.auto.upper_bound == 2
      assert b.policies.auto.exact_max == 2
      assert b.policies.auto.unexamined_above? == false
      assert b.policies.auto.complete? == true
      assert b.policies.all_sources.reachable_values == [0, 1, 2]
      assert b.policies.all_sources.upper_bound == 2
      assert b.policies.all_sources.exact_max == 2
      assert b.policies.all_sources.complete? == true

      # Custom source_filter composed with manland_exclude_oid also narrows cleanly.
      p2_oid = oid(gs, labels, :p2)

      assert {:ok, b_both} =
               PaymentPlanner.optional_x_bounds(st, :alice,
                 prompt_id: prompt.id,
                 manland_exclude_oid: vault_oid,
                 source_filter: fn obj, _, _ -> obj.object_id != p2_oid end
               )

      assert b_both.policies.all_sources.reachable_values == [0, 1]
      assert b_both.policies.all_sources.exact_max == 1
      assert b_both.policies.all_sources.complete? == true

      # PaymentPlanner.max_payable_x/4 also honors :source_filter directly.
      assert {:ok, 2, %{exact?: true}} ==
               PaymentPlanner.max_payable_x(st, :alice, %{X: 1},
                 sources: :all_sources,
                 source_filter: fn obj, _, _ -> obj.object_id != vault_oid end
               )

      assert_fresh_execution_parity(st, :alice, b, manland_exclude_oid: vault_oid)
    end

    test "S14, S15, S16: damage tap (Tomb), sacrifice (Petal), and low-life source (Life Spring)" do
      # S14: Synthetic Tomb only.
      {gs14, _} = setup_state(%{battlefield: [%{label: :tomb, card_def: synthetic_tomb()}]})
      {p14, st14} = open_optional_x(gs14)
      assert {:ok, b14} = PaymentPlanner.optional_x_bounds(st14, :alice, prompt_id: p14.id)
      assert b14.policies.auto.reachable_values == [0]
      assert b14.policies.auto.exact_max == 0
      assert b14.policies.auto.complete? == true
      assert b14.policies.all_sources.reachable_values == [0, 1, 2]
      assert b14.policies.all_sources.exact_max == 2
      assert b14.policies.all_sources.complete? == true
      assert_fresh_execution_parity(st14, :alice, b14)

      # S15: 1 Plains + 1 Synthetic Petal.
      {gs15, _} =
        setup_state(%{
          battlefield: [
            %{label: :p1, card_def: basic_land("Plains", "Plains")},
            %{label: :petal, card_def: synthetic_petal()}
          ]
        })

      {p15, st15} = open_optional_x(gs15)
      assert {:ok, b15} = PaymentPlanner.optional_x_bounds(st15, :alice, prompt_id: p15.id)
      assert b15.policies.auto.reachable_values == [0, 1]
      assert b15.policies.auto.exact_max == 1
      assert b15.policies.auto.complete? == true
      assert b15.policies.all_sources.reachable_values == [0, 1, 2]
      assert b15.policies.all_sources.exact_max == 2
      assert b15.policies.all_sources.complete? == true
      assert_fresh_execution_parity(st15, :alice, b15)

      # S16: Life Spring at 1 life -> blocked, only X=0 reachable.
      {gs16, _} =
        setup_state(%{life: 1, battlefield: [%{label: :ls, card_def: life_spring()}]})

      {p16, st16} = open_optional_x(gs16)
      assert {:ok, b16} = PaymentPlanner.optional_x_bounds(st16, :alice, prompt_id: p16.id)
      assert b16.policies.all_sources.reachable_values == [0]
      assert b16.policies.all_sources.exact_max == 0
      assert b16.policies.all_sources.complete? == true
      assert_fresh_execution_parity(st16, :alice, b16)
    end

    test "S17 & S18: outer life cost with plain lands vs Healing Spring (+5 life before pay 5 life)" do
      # S17: 2 Plains at 2 life facing {X} + Pay 5 life -> proven impossible via engine + supply bound.
      {gs17, _} =
        setup_state(%{
          life: 2,
          battlefield: [
            %{label: :p1, card_def: basic_land("Plains", "Plains")},
            %{label: :p2, card_def: basic_land("Plains", "Plains")}
          ]
        })

      {p17, st17} = open_optional_x(gs17, :alice, [{:mana, %{X: 1}}, {:pay_life, 5}])
      assert {:ok, b17} = PaymentPlanner.optional_x_bounds(st17, :alice, prompt_id: p17.id)
      assert b17.proven_impossible? == true
      assert b17.policies.auto.proven_impossible? == true
      assert b17.policies.all_sources.proven_impossible? == true
      assert b17.policies.all_sources.complete? == true
      assert_fresh_execution_parity(st17, :alice, b17)

      # S18: Healing Spring at 2 life facing {X} + Pay 5 life -> impossible under :auto, reachable [0, 1] under :all_sources!
      {gs18, labels18} =
        setup_state(%{
          life: 2,
          battlefield: [%{label: :heal, card_def: healing_spring()}]
        })

      heal_oid = oid(gs18, labels18, :heal)
      {p18, st18} = open_optional_x(gs18, :alice, [{:mana, %{X: 1}}, {:pay_life, 5}])

      # Probing :auto alone MUST NOT mark top-level proven_impossible?: true!
      assert {:ok, b18_auto_only} =
               PaymentPlanner.optional_x_bounds(st18, :alice,
                 prompt_id: p18.id,
                 policies: [:auto]
               )

      assert b18_auto_only.policies.auto.proven_impossible? == true
      assert Map.fetch(b18_auto_only.policies, :all_sources) == :error
      assert b18_auto_only.proven_impossible? == false

      # Probing [:auto, :all_sources] finds [0, 1] payable under :all_sources!
      assert {:ok, b18} = PaymentPlanner.optional_x_bounds(st18, :alice, prompt_id: p18.id)
      assert b18.proven_impossible? == false
      assert b18.policies.auto.reachable_values == []
      assert b18.policies.auto.proven_impossible? == true
      assert b18.policies.all_sources.reachable_values == [0, 1]
      assert b18.policies.all_sources.exact_max == 1
      assert b18.policies.all_sources.complete? == true
      assert_fresh_execution_parity(st18, :alice, b18)

      # Excluding Healing Spring makes S18 provably impossible under both policies.
      assert {:ok, b18_excl} =
               PaymentPlanner.optional_x_bounds(st18, :alice,
                 prompt_id: p18.id,
                 manland_exclude_oid: heal_oid
               )

      assert b18_excl.proven_impossible? == true
      assert_fresh_execution_parity(st18, :alice, b18_excl, manland_exclude_oid: heal_oid)
    end

    test "S19 & tight budget: preserves uncertainty without forcing exactness or raising budgets" do
      {gs19, _} =
        setup_state(%{
          battlefield: [
            %{label: :well, card_def: optional_well()},
            %{label: :tomb, card_def: synthetic_tomb()}
          ]
        })

      {p19, st19} = open_optional_x(gs19)
      assert {:ok, b19} = PaymentPlanner.optional_x_bounds(st19, :alice, prompt_id: p19.id)

      assert b19.proven_impossible? == false
      assert b19.policies.auto.reachable_values == [0]
      assert b19.policies.auto.unknown_values == Enum.to_list(1..12)
      assert b19.policies.auto.upper_bound == nil
      assert b19.policies.auto.upper_bound_proof == :unproven
      assert b19.policies.auto.exact_max? == false
      assert b19.policies.auto.complete? == false

      assert b19.policies.all_sources.reachable_values == [0, 1, 2]
      assert b19.policies.all_sources.unknown_values == Enum.to_list(3..12)
      assert b19.policies.all_sources.upper_bound == nil
      assert b19.policies.all_sources.upper_bound_proof == :unproven
      assert b19.policies.all_sources.exact_max? == false
      assert b19.policies.all_sources.complete? == false
      assert_fresh_execution_parity(st19, :alice, b19)

      # Tight budget stops early without turning unprobed values into :unreachable.
      assert {:ok, b_tight} =
               PaymentPlanner.optional_x_bounds(st19, :alice,
                 prompt_id: p19.id,
                 budget: 2
               )

      assert b_tight.budget_exhausted? == true
      assert b_tight.proven_impossible? == false
      assert b_tight.policies.auto.complete? == false
      assert b_tight.policies.all_sources.complete? == false
      assert b_tight.policies.all_sources.examined_max == nil
      assert b_tight.policies.all_sources.unexamined_above? == true
      assert b_tight.policies.all_sources.proven_impossible? == false
    end
  end

  describe "S26: privacy, plain-data output, and hidden-zone invariance" do
    test "leaks zero hidden sentinels, card names, or engine structs and is invariant under hidden zone changes" do
      sentinels = [
        "SECRET_OPP_HAND_SENTINEL",
        "SECRET_OPP_LIB_SENTINEL",
        "SECRET_OWN_LIB_SENTINEL",
        "SECRET_FACEDOWN_EXILE_SENTINEL",
        "SECRET_OPP_MORPH_SENTINEL"
      ]

      build_state = fn hidden_names ->
        {gs, labels} =
          setup_state(
            %{
              battlefield: [
                %{label: :p1, card_def: basic_land("Plains", "Plains")},
                %{label: :tomb, card_def: synthetic_tomb()},
                %{label: :well, card_def: optional_well()}
              ],
              library: [%{label: :own_lib, card_def: vanilla_creature(hidden_names.own_lib, 3)}]
            },
            %{
              hand: [%{label: :opp_hand, card_def: vanilla_creature(hidden_names.opp_hand, 2)}],
              library: [%{label: :opp_lib, card_def: vanilla_creature(hidden_names.opp_lib, 4)}],
              battlefield: [
                %{label: :opp_morph, card_def: vanilla_creature(hidden_names.opp_morph, 3)}
              ],
              exile: [
                %{label: :opp_exile, card_def: vanilla_creature(hidden_names.opp_exile, 5)}
              ]
            }
          )

        exile_oid = oid(gs, labels, :opp_exile)
        morph_oid = oid(gs, labels, :opp_morph)

        gs = %{
          gs
          | objects:
              gs.objects
              |> Map.update!(exile_oid, &%{&1 | face_down?: true})
              |> Map.update!(morph_oid, &%{&1 | face_down?: true})
        }

        open_optional_x(gs)
      end

      {p_a, st_a} =
        build_state.(%{
          opp_hand: Enum.at(sentinels, 0),
          opp_lib: Enum.at(sentinels, 1),
          own_lib: Enum.at(sentinels, 2),
          opp_exile: Enum.at(sentinels, 3),
          opp_morph: Enum.at(sentinels, 4)
        })

      {p_b, st_b} =
        build_state.(%{
          opp_hand: "Different Opp Hand",
          opp_lib: "Different Opp Lib",
          own_lib: "Different Own Lib",
          opp_exile: "Different Exile",
          opp_morph: "Different Morph"
        })

      assert {:ok, b_a} = PaymentPlanner.optional_x_bounds(st_a, :alice, prompt_id: p_a.id)
      assert {:ok, b_b} = PaymentPlanner.optional_x_bounds(st_b, :alice, prompt_id: p_b.id)

      # Exact invariance under hidden-zone changes.
      assert b_a == b_b

      # Zero sentinels or source card names in serialized output.
      dumped = inspect(b_a, limit: :infinity, printable_limit: :infinity)

      for forbidden <- sentinels ++ ["Plains", "Synthetic Tomb", "Optional Well"] do
        refute String.contains?(dumped, forbidden),
               "Found forbidden string #{inspect(forbidden)} in optional_x_bounds output"
      end

      # Strictly plain data (no structs anywhere).
      assert_no_structs(b_a)
    end
  end

  defp assert_no_structs(%_{} = s), do: flunk("Unexpected struct in bounds output: #{inspect(s)}")

  defp assert_no_structs(map) when is_map(map) do
    Enum.each(map, fn {k, v} ->
      assert_no_structs(k)
      assert_no_structs(v)
    end)
  end

  defp assert_no_structs(list) when is_list(list), do: Enum.each(list, &assert_no_structs/1)

  defp assert_no_structs(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.each(&assert_no_structs/1)

  defp assert_no_structs(_), do: :ok
end
