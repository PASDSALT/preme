defmodule Preme.DecisionApiP9Test do
  @moduledoc """
  Synthetic regression suite for the P9 decision API:

    1. Mana accounting (`Projection.Facts.supply/1`, `Projection.mana_summary/2`,
       legacy `StateFormatter.count_untapped_mana_sources/2`, `PaymentPlanner`,
       and `LegalActions.reachability/3`) across pool-only, tapped,
       summoning-sick, multi-mana, restricted, external-discount, alternate-face,
       unsure, X, optional-cost, and squad scenarios.
    2. Action identity and privacy in `StateFormatter.describe_legal_action/2`
       across real engine offers (normal, alternate, fused, cast-as, permission
       sources, cast methods, face-up methods, foretold exile, and hidden-card
       swaps).
    3. Forced and repeatable `:choose_modes` semantics in `Prompt.Choices` and
       `Playtest.Policy.Heuristic`, submitted end to end to `Engine.handle_action/3`.
  """
  use ExUnit.Case, async: true

  alias Preme.{
    CardDefinition,
    Effects.VM,
    Engine,
    LegalActions,
    ManaCost,
    ManaPool,
    ModeSpec,
    PaymentPlanner,
    Projection,
    Prompt,
    TargetSpec
  }

  alias Preme.Playtest.Policy.Heuristic
  alias Preme.Playtest.StateFormatter

  # --- Synthetic card and setup helpers ---

  defp card(name, opts) do
    mc = Keyword.get(opts, :mana_cost, %{})
    mv = Keyword.get(opts, :mana_value, if(is_map(mc), do: ManaCost.mana_value(mc), else: 0))

    %CardDefinition{
      oracle_id: "p9-#{name}",
      name: name,
      layout: Keyword.get(opts, :layout, "normal"),
      mana_cost: mc,
      mana_value: mv,
      colors: Keyword.get(opts, :colors, []),
      supertypes: Keyword.get(opts, :supertypes, []),
      types: Keyword.get(opts, :types, [:creature]),
      subtypes: Keyword.get(opts, :subtypes, []),
      power: Keyword.get(opts, :power, nil),
      toughness: Keyword.get(opts, :toughness, nil),
      loyalty: Keyword.get(opts, :loyalty, nil),
      station_pt: nil,
      abilities: Keyword.get(opts, :abilities, []),
      faces: Keyword.get(opts, :faces, []),
      supported?: true
    }
  end

  defp basic_land(name, subtype) do
    card(name, supertypes: [:basic], types: [:land], subtypes: [subtype])
  end

  defp double_colorless_rock do
    card("Double Rock",
      types: [:artifact],
      mana_cost: %{generic: 1},
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          mana_ability?: true,
          source_zones: [:battlefield],
          cost: [:tap],
          effect: {:add_mana, :C, 2},
          text: "{T}: Add {C}{C}."
        }
      ]
    )
  end

  defp mana_dork do
    card("Green Dork",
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

  defp angel_only_source do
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

  defp may_mana_land do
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

  defp sorcery_discount_creature(amount) do
    card("Sorcery Discounter",
      types: [:creature],
      mana_cost: %{U: 1, R: 1},
      colors: [:blue, :red],
      power: 2,
      toughness: 2,
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :static,
          filter: {:player, :you},
          modifications: [
            {:rule, {:cost_reduction, %{filter: {:type, :sorcery}, amount: amount}}}
          ]
        }
      ]
    )
  end

  defp simple_sorcery(name, mana_cost, colors \\ [:red]) do
    card(name,
      types: [:sorcery],
      mana_cost: mana_cost,
      colors: colors,
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :spell,
          effect: {:change_life, :gain, :controller, 1}
        }
      ]
    )
  end

  defp simple_creature(name, mana_cost, opts) do
    card(
      name,
      Keyword.merge([types: [:creature], mana_cost: mana_cost, power: 2, toughness: 2], opts)
    )
  end

  defp fuse_split_card do
    half1 =
      card("Growth Half",
        types: [:sorcery],
        mana_cost: %{generic: 3, G: 1},
        colors: [:green],
        abilities: [
          %{id: {:line, 1}, line: 1, kind: :spell, effect: {:change_life, :gain, :controller, 3}},
          %{id: {:line, 2}, line: 2, kind: :keyword, keywords: [:fuse]}
        ]
      )

    half2 =
      card("Light Half",
        types: [:sorcery],
        mana_cost: %{W: 1},
        colors: [:white],
        abilities: [
          %{id: {:line, 3}, line: 3, kind: :spell, effect: {:change_life, :gain, :controller, 1}}
        ]
      )

    card("Growth Half // Light Half",
      layout: "split",
      types: [:sorcery],
      mana_cost: %{generic: 3, G: 1},
      colors: [:green, :white],
      abilities: half1.abilities ++ half2.abilities,
      faces: [half1, half2]
    )
  end

  defp adventure_card do
    front =
      card("Giant Explorer",
        types: [:creature],
        mana_cost: %{generic: 2, R: 1},
        colors: [:red],
        power: 4,
        toughness: 3
      )

    back =
      card("Quick Spark",
        types: [:instant],
        subtypes: ["Adventure"],
        mana_cost: %{R: 1},
        colors: [:red],
        abilities: [
          %{id: {:line, 1}, line: 1, kind: :spell, effect: {:change_life, :gain, :controller, 1}}
        ]
      )

    card("Giant Explorer // Quick Spark",
      layout: "adventure",
      types: [:creature],
      mana_cost: %{generic: 2, R: 1},
      colors: [:red],
      power: 4,
      toughness: 3,
      faces: [front, back]
    )
  end

  defp mdfc_spell_land do
    front =
      card("Verdant Study",
        types: [:sorcery],
        mana_cost: %{generic: 2, G: 1},
        colors: [:green],
        abilities: [
          %{id: {:line, 1}, line: 1, kind: :spell, effect: {:change_life, :gain, :controller, 1}}
        ]
      )

    back =
      card("Verdant Glade",
        types: [:land],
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

    card("Verdant Study // Verdant Glade",
      layout: "modal_dfc",
      types: [:sorcery],
      mana_cost: %{generic: 2, G: 1},
      colors: [:green],
      abilities: front.abilities,
      faces: [front, back]
    )
  end

  defp squad_creature do
    card("Synthetic Squad",
      types: [:creature],
      mana_cost: %{generic: 1, R: 1},
      colors: [:red],
      power: 2,
      toughness: 2,
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :triggered,
          event: :enters_battlefield,
          filter: :self,
          entry_copy_cost: {:squad, %{generic: 1}},
          effect: {:create_token, :self_copy, :controller, 1}
        }
      ]
    )
  end

  defp setup_game(alice_opts, bob_opts \\ []) do
    {:ok, state, labels} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: :alice,
        step: :precombat_main,
        players: %{
          alice: Map.merge(%{name: "Alice", life: 20}, Map.new(alice_opts)),
          bob: Map.merge(%{name: "Bob", life: 20}, Map.new(bob_opts))
        }
      })

    {state, labels}
  end

  defp entry(label, card_def, extra \\ %{}),
    do: Map.merge(%{label: label, card_def: card_def}, extra)

  defp oid_for(state, labels, label),
    do: Projection.omniscient(state).entity_to_object[labels[label]]

  defp pass_both(state) do
    {:ok, s1, _} = Engine.handle_action(state, state.priority_player_id, :pass_priority)
    {:ok, s2, _} = Engine.handle_action(s1, s1.priority_player_id, :pass_priority)
    s2
  end

  # ============================================================================
  # 1. Mana: projection facts vs legacy formatter vs engine-verified feasibility
  # ============================================================================

  describe "Mana summary and payment feasibility" do
    test "pool-only: Facts.supply excludes pool, legacy formatter includes it, mana_summary counts pool once" do
      for pool_amount <- [0, 1, 3] do
        spell = simple_sorcery("Three Flame", %{R: 3})
        {state, labels} = setup_game(hand: [entry(:spell, spell)])

        state =
          if pool_amount > 0 do
            update_in(state.players.alice.mana_pool, &ManaPool.add(&1, :R, pool_amount))
          else
            state
          end

        proj = Projection.for_player(state, :alice)

        # Projection.Facts.supply/1 counts battlefield sources only (never floating mana).
        assert proj.players.alice.mana_supply.untapped_sources == 0

        assert proj.players.alice.mana_pool ==
                 if(pool_amount > 0, do: %{R: pool_amount}, else: %{})

        # Legacy StateFormatter.count_untapped_mana_sources/2 ALREADY adds floating mana
        # and is preserved for existing callers.
        assert StateFormatter.count_untapped_mana_sources(proj, :alice) == pool_amount

        # Projection.mana_summary/2 separates floating mana and untapped sources and counts
        # floating mana once (never 2 * pool_amount).
        summary = Projection.mana_summary(proj, :alice)
        assert summary.floating == if(pool_amount > 0, do: %{R: pool_amount}, else: %{})
        assert summary.floating_total == pool_amount
        assert summary.untapped_sources == 0
        assert summary.untapped_lands == 0
        assert summary.total_lands == 0
        assert summary.floating_plus_untapped_sources == pool_amount
        assert summary.estimate_only? == true

        # Partial projection map without `:mana_supply` also counts floating mana once.
        minimal = %{
          battlefield: [],
          players: %{alice: %{mana_pool: if(pool_amount > 0, do: %{R: pool_amount}, else: %{})}}
        }

        assert Projection.mana_summary(minimal, :alice) == summary

        # Engine-verified payment feasibility agrees with actual pool contents.
        spell_oid = oid_for(state, labels, :spell)

        {:awaiting_input, :alice, %{kind: :pay_mana}, pay_state, _} =
          Engine.handle_action(state, :alice, {:cast_spell, spell_oid, %{using: :normal}})

        if pool_amount == 3 do
          assert :ok == PaymentPlanner.feasibility(pay_state, :alice)
          assert {:ok, _plan} = PaymentPlanner.plan(pay_state, :alice)
        else
          assert {:error, :cannot_pay} == PaymentPlanner.feasibility(pay_state, :alice)
        end
      end

      # Mixed floating mana + untapped battlefield source counts floating mana once;
      # unknown player IDs return all zeros safely.
      {mixed_state, _} = setup_game(battlefield: [entry(:m, basic_land("Mountain", "Mountain"))])
      mixed_state = update_in(mixed_state.players.alice.mana_pool, &ManaPool.add(&1, :R, 2))
      mixed_proj = Projection.for_player(mixed_state, :alice)
      mixed_summary = Projection.mana_summary(mixed_proj, :alice)
      assert mixed_summary.floating == %{R: 2}
      assert mixed_summary.floating_total == 2
      assert mixed_summary.untapped_sources == 1
      assert mixed_summary.floating_plus_untapped_sources == 3
      assert StateFormatter.count_untapped_mana_sources(mixed_proj, :alice) == 3

      empty_summary = Projection.mana_summary(mixed_proj, :unknown_player)
      assert empty_summary.floating == %{}
      assert empty_summary.floating_total == 0
      assert empty_summary.untapped_sources == 0
      assert empty_summary.floating_plus_untapped_sources == 0
    end

    test "tapped and summoning-sick sources are excluded by mana_summary and PaymentPlanner" do
      mountain = basic_land("Mountain", "Mountain")
      dork = mana_dork()
      spell = simple_sorcery("Spark", %{G: 1}, [:green])

      {state, labels} =
        setup_game(
          hand: [entry(:spell, spell)],
          battlefield: [
            entry(:m, mountain, %{tapped?: true}),
            entry(:rock, double_colorless_rock(), %{tapped?: true}),
            entry(:dork, dork)
          ]
        )

      dork_oid = oid_for(state, labels, :dork)
      # Mark the mana creature summoning sick (entered this turn, no haste).
      state = put_in(state.objects[dork_oid].controlled_since_turn_start, nil)
      proj = Projection.for_player(state, :alice)

      summary = Projection.mana_summary(proj, :alice)
      assert summary.total_lands == 1
      assert summary.untapped_lands == 0
      assert summary.untapped_sources == 0
      assert summary.floating_total == 0
      assert summary.floating_plus_untapped_sources == 0

      # Legacy formatter ignores summoning sickness (documented quirk, preserved).
      assert StateFormatter.count_untapped_mana_sources(proj, :alice) == 1

      spell_oid = oid_for(state, labels, :spell)
      refute {:cast_spell, spell_oid, %{using: :normal}} in Engine.legal_actions(state, :alice)

      {:awaiting_input, :alice, %{kind: :pay_mana}, pay_state, _} =
        Engine.handle_action(state, :alice, {:cast_spell, spell_oid, %{using: :normal}})

      assert {:error, :cannot_pay} == PaymentPlanner.feasibility(pay_state, :alice)
    end

    test "multi-mana source yields more mana than source count; planner verifies payability" do
      spell = simple_sorcery("Three Cost", %{generic: 2, R: 1})

      {state, labels} =
        setup_game(
          hand: [entry(:spell, spell)],
          battlefield: [
            entry(:rock, double_colorless_rock()),
            entry(:m, basic_land("Mountain", "Mountain"))
          ]
        )

      proj = Projection.for_player(state, :alice)
      summary = Projection.mana_summary(proj, :alice)

      # Only 2 untapped sources, even though they produce 3 mana ({C}{C} + {R}).
      assert summary.untapped_sources == 2
      assert summary.sources_by_mana[:C] == 1
      assert summary.sources_by_mana[:R] == 1
      assert summary.floating_plus_untapped_sources == 2
      assert summary.estimate_only? == true

      spell_oid = oid_for(state, labels, :spell)
      assert {:cast_spell, spell_oid, %{using: :normal}} in Engine.legal_actions(state, :alice)

      {:awaiting_input, :alice, %{kind: :pay_mana}, pay_state, _} =
        Engine.handle_action(state, :alice, {:cast_spell, spell_oid, %{using: :normal}})

      assert :ok == PaymentPlanner.feasibility(pay_state, :alice, sources: :auto)
      assert {:ok, plan} = PaymentPlanner.plan(pay_state, :alice, sources: :auto)
      assert length(plan.activations) == 2
      assert {:ok, paid, _} = PaymentPlanner.auto_pay(pay_state, :alice, sources: :auto)
      assert length(paid.zones.stack) == 1
    end

    test "restricted mana counts as a source in projection but planner enforces CR 106.6" do
      non_angel = simple_creature("Forest Cub", %{generic: 1, G: 1}, colors: [:green])

      angel =
        simple_creature("Winged Guard", %{generic: 1, W: 1},
          colors: [:white],
          subtypes: ["Angel"]
        )

      {state, labels} =
        setup_game(
          hand: [entry(:cub, non_angel), entry(:angel, angel)],
          battlefield: [
            entry(:fountain, angel_only_source()),
            entry(:forest, basic_land("Forest", "Forest"))
          ]
        )

      proj = Projection.for_player(state, :alice)
      summary = Projection.mana_summary(proj, :alice)
      assert summary.untapped_sources == 2
      assert summary.sources_by_mana[:W] == 1
      assert summary.sources_by_mana[:G] == 1
      assert summary.floating_plus_untapped_sources == 2

      cub_oid = oid_for(state, labels, :cub)
      angel_oid = oid_for(state, labels, :angel)
      legal = Engine.legal_actions(state, :alice)

      refute {:cast_spell, cub_oid, %{using: :normal}} in legal
      assert {:cast_spell, angel_oid, %{using: :normal}} in legal

      {:awaiting_input, :alice, %{kind: :pay_mana}, pay_cub, _} =
        Engine.handle_action(state, :alice, {:cast_spell, cub_oid, %{using: :normal}})

      assert {:error, :cannot_pay} == PaymentPlanner.feasibility(pay_cub, :alice)

      {:awaiting_input, :alice, %{kind: :pay_mana}, pay_angel, _} =
        Engine.handle_action(state, :alice, {:cast_spell, angel_oid, %{using: :normal}})

      assert :ok == PaymentPlanner.feasibility(pay_angel, :alice)

      # Restricted floating mana also appears in floating_total while PaymentPlanner enforces it.
      {pool_state, pool_labels} = setup_game(hand: [entry(:cub, non_angel), entry(:angel, angel)])

      pool_state =
        update_in(pool_state.players.alice.mana_pool, fn p ->
          p
          |> ManaPool.add_restricted(:W, {:subtype, "Angel"}, 1)
          |> ManaPool.add(:G, 1)
        end)

      pool_summary = Projection.mana_summary(Projection.for_player(pool_state, :alice), :alice)
      assert pool_summary.floating == %{W: 1, G: 1}
      assert pool_summary.floating_total == 2
      assert pool_summary.untapped_sources == 0

      pool_cub = oid_for(pool_state, pool_labels, :cub)
      pool_angel = oid_for(pool_state, pool_labels, :angel)

      refute {:cast_spell, pool_cub, %{using: :normal}} in Engine.legal_actions(
               pool_state,
               :alice
             )

      assert {:cast_spell, pool_angel, %{using: :normal}} in Engine.legal_actions(
               pool_state,
               :alice
             )
    end

    test "external cost discount makes spell payable below printed mana value" do
      spell = simple_sorcery("Discounted Flame", %{generic: 1, R: 1})

      {state, labels} =
        setup_game(
          hand: [entry(:spell, spell)],
          battlefield: [
            entry(:disc, sorcery_discount_creature(1)),
            entry(:m, basic_land("Mountain", "Mountain"))
          ]
        )

      proj = Projection.for_player(state, :alice)
      summary = Projection.mana_summary(proj, :alice)
      assert summary.untapped_sources == 1
      assert summary.floating_plus_untapped_sources == 1

      spell_oid = oid_for(state, labels, :spell)
      assert {:cast_spell, spell_oid, %{using: :normal}} in Engine.legal_actions(state, :alice)

      {:awaiting_input, :alice, %{kind: :pay_mana}, pay_state, _} =
        Engine.handle_action(state, :alice, {:cast_spell, spell_oid, %{using: :normal}})

      assert :ok == PaymentPlanner.feasibility(pay_state, :alice)
      assert {:ok, _paid, _} = PaymentPlanner.auto_pay(pay_state, :alice, sources: :auto)
    end

    test "alternate face is payable with 1 mana even when combined split mana value is 5" do
      split = fuse_split_card()

      {state, labels} =
        setup_game(
          hand: [entry(:split, split)],
          battlefield: [entry(:p, basic_land("Plains", "Plains"))]
        )

      proj = Projection.for_player(state, :alice)
      [hand_split] = proj.players.alice.hand
      assert hand_split.mana_value == 5

      summary = Projection.mana_summary(proj, :alice)
      assert summary.untapped_sources == 1
      assert summary.sources_by_mana[:W] == 1

      split_oid = oid_for(state, labels, :split)
      legal = Engine.legal_actions(state, :alice)

      refute {:cast_spell, split_oid, %{using: :normal}} in legal
      assert {:cast_spell, split_oid, %{using: :normal, face: 2}} in legal
      refute {:cast_spell, split_oid, %{using: :normal, face: [1, 2]}} in legal

      {:awaiting_input, :alice, %{kind: :pay_mana}, pay_state, _} =
        Engine.handle_action(state, :alice, {:cast_spell, split_oid, %{using: :normal, face: 2}})

      assert :ok == PaymentPlanner.feasibility(pay_state, :alice)
      assert {:ok, _paid, _} = PaymentPlanner.auto_pay(pay_state, :alice, sources: :auto)
    end

    test "unknown payment results are preserved by legal_actions_with_stats, feasibility/3, and reachability/3" do
      spell = simple_sorcery("Big Spell", %{generic: 3, R: 1})

      {state, labels} =
        setup_game(
          hand: [entry(:spell, spell)],
          battlefield: [
            entry(:well, may_mana_land()),
            entry(:m, basic_land("Mountain", "Mountain"))
          ]
        )

      spell_oid = oid_for(state, labels, :spell)
      cast = {:cast_spell, spell_oid, %{using: :normal}}
      {actions, stats} = Engine.legal_actions_with_stats(state, :alice)

      # LegalActions fails open and marks the action unsure rather than hiding or confirming it.
      assert cast in actions
      assert cast in stats.unsure_actions

      # reachability/3 preserves {:unknown, _}; legacy can_reach?/3 stays true.
      cast_res = Engine.handle_action(state, :alice, cast)

      assert {:unknown, :set_aside_sources} ==
               LegalActions.reachability(cast_res, :alice, :commit)

      assert LegalActions.can_reach?(cast_res, :alice, :commit) == true

      # At :pay_mana, feasibility/3 preserves {:unsure, _}, plan/3 and auto_pay/3 fail closed,
      # while legacy can_pay?/3 stays fail-open true.
      {:awaiting_input, :alice, %{kind: :pay_mana}, pay_state, _} = cast_res
      assert {:unsure, :set_aside_sources} == PaymentPlanner.feasibility(pay_state, :alice)
      assert {:error, {:unsure, :set_aside_sources}} == PaymentPlanner.plan(pay_state, :alice)

      assert {:error, {:unsure, :set_aside_sources}} ==
               PaymentPlanner.auto_pay(pay_state, :alice, sources: :all_sources)

      assert PaymentPlanner.can_pay?(pay_state, :alice) == true
    end

    test "X spells before and during payment: pool-only exact max, battlefield gap, and reachability/3 with multi-mana + discount" do
      x_spell = simple_sorcery("X Blaze", %{X: 1, R: 1})

      # 1. Pool-only :choose_x: max_payable_x/4 is exact even before payment opens.
      {pool_st, pool_labels} = setup_game(hand: [entry(:x, x_spell)])

      pool_st =
        update_in(pool_st.players.alice.mana_pool, fn p ->
          p |> ManaPool.add(:R, 1) |> ManaPool.add(:C, 2)
        end)

      pool_oid = oid_for(pool_st, pool_labels, :x)

      {:awaiting_input, :alice, %{kind: :choose_x, allow_mana_abilities?: false}, pool_choose, _} =
        Engine.handle_action(pool_st, :alice, {:cast_spell, pool_oid, %{using: :normal}})

      assert {:ok, 2, %{exact?: true}} ==
               PaymentPlanner.max_payable_x(pool_choose, :alice, %{X: 1, R: 1})

      # 2. Battlefield multi-mana + external discount: source count is 2, yet X = 3 is payable
      # ({C}{C} from Double Rock + {R} from Mountain + {1} discount = 4 total cost -> X = 3).
      {bf_st, bf_labels} =
        setup_game(
          hand: [entry(:x, x_spell)],
          battlefield: [
            entry(:rock, double_colorless_rock()),
            entry(:m, basic_land("Mountain", "Mountain")),
            entry(:disc, sorcery_discount_creature(1))
          ]
        )

      bf_oid = oid_for(bf_st, bf_labels, :x)

      {:awaiting_input, :alice, %{kind: :choose_x, allow_mana_abilities?: false}, bf_choose, _} =
        Engine.handle_action(bf_st, :alice, {:cast_spell, bf_oid, %{using: :normal}})

      assert Projection.mana_summary(Projection.for_player(bf_choose, :alice), :alice).untapped_sources ==
               2

      # Known engine boundary: outside a payment window (allow_mana_abilities?: false),
      # max_payable_x/4 cannot probe battlefield sources and preserves {:unsure, :set_aside_sources}.
      assert {:error, {:unsure, :set_aside_sources}} ==
               PaymentPlanner.max_payable_x(bf_choose, :alice, %{X: 1, R: 1})

      # Drivers holding GameState verify candidate X via real transition + LegalActions.reachability/3.
      assert :reachable ==
               bf_choose
               |> Engine.handle_action(:alice, {:respond, 3})
               |> LegalActions.reachability(:alice, :commit)

      assert :unreachable ==
               bf_choose
               |> Engine.handle_action(:alice, {:respond, 4})
               |> LegalActions.reachability(:alice, :commit)

      # During payment (:pay_mana), PaymentPlanner verifies and auto-pays X = 3 cleanly.
      {:awaiting_input, :alice, %{kind: :pay_mana, allow_mana_abilities?: true}, pay_st, _} =
        Engine.handle_action(bf_choose, :alice, {:respond, 3})

      assert :ok == PaymentPlanner.feasibility(pay_st, :alice, sources: :auto)
      assert {:ok, paid, _} = PaymentPlanner.auto_pay(pay_st, :alice, sources: :auto)
      assert length(paid.zones.stack) == 1
    end

    test "optional payments (fixed mana, restricted, unsure, non-mana life, and has_x?: true) before and during payment" do
      # 1. Fixed mana optional payment with multi-mana source (payable) vs restricted source (unpayable)
      {ok_st, _} = setup_game(battlefield: [entry(:rock, double_colorless_rock())])

      {:awaiting_input, :alice, %{kind: :pay_optional_cost, allow_mana_abilities?: true}, pay_opt,
       _} =
        VM.run(
          ok_st,
          {:may_pay_cost, :controller, [{:mana, %{generic: 2}}],
           %{if_paid: {:change_life, :gain, :controller, 3}, if_not_paid: nil}},
          %{controller_id: :alice, source_object_id: nil}
        )

      assert :ok == PaymentPlanner.feasibility(pay_opt, :alice, sources: :auto)
      assert {:ok, done, _} = Engine.handle_action(pay_opt, :alice, {:respond, :auto_pay})
      assert done.players.alice.life == 23

      # Restricted Angel-only source cannot pay optional cost ({kind: :optional_cost}).
      {restr_st, _} = setup_game(battlefield: [entry(:fountain, angel_only_source())])

      {:awaiting_input, :alice, %{kind: :pay_optional_cost, allow_mana_abilities?: true},
       restr_opt, _} =
        VM.run(
          restr_st,
          {:may_pay_cost, :controller, [{:mana, %{generic: 1}}],
           %{if_paid: {:change_life, :gain, :controller, 3}, if_not_paid: nil}},
          %{controller_id: :alice, source_object_id: nil}
        )

      assert {:error, :cannot_pay} == PaymentPlanner.feasibility(restr_opt, :alice)
      assert {:ok, declined, _} = Engine.handle_action(restr_opt, :alice, {:respond, false})
      assert declined.players.alice.life == 20

      # Unsure source preserves {:unsure, :set_aside_sources} instead of falsely declining.
      {unsure_st, _} = setup_game(battlefield: [entry(:well, may_mana_land())])

      {:awaiting_input, :alice, %{kind: :pay_optional_cost}, unsure_opt, _} =
        VM.run(
          unsure_st,
          {:may_pay_cost, :controller, [{:mana, %{generic: 1}}],
           %{if_paid: {:change_life, :gain, :controller, 3}, if_not_paid: nil}},
          %{controller_id: :alice, source_object_id: nil}
        )

      assert {:unsure, :set_aside_sources} == PaymentPlanner.feasibility(unsure_opt, :alice)

      # 2. Non-mana optional cost (pay 2 life): feasibility/3 checks life cost accurately.
      {life_st, _} = setup_game([])

      {:awaiting_input, :alice, %{kind: :pay_optional_cost, allow_mana_abilities?: false},
       life_ok, _} =
        VM.run(
          life_st,
          {:may_pay_cost, :controller, [{:pay_life, 2}],
           %{if_paid: {:change_life, :gain, :controller, 5}, if_not_paid: nil}},
          %{controller_id: :alice, source_object_id: nil}
        )

      assert :ok == PaymentPlanner.feasibility(life_ok, :alice)

      low_life = put_in(life_ok.players.alice.life, 1)
      assert {:error, :insufficient_life} == PaymentPlanner.feasibility(low_life, :alice)

      # 3. has_x?: true optional payment: allow_mana_abilities?: true is already open, so
      # max_payable_x/4 probes live multi-mana sources and feasibility/3 verifies x_value.
      {x_opt_st, _} =
        setup_game(
          battlefield: [
            entry(:rock, double_colorless_rock()),
            entry(:p, basic_land("Plains", "Plains"))
          ]
        )

      {:awaiting_input, :alice,
       %{kind: :pay_optional_cost, allow_mana_abilities?: true, options: %{has_x?: true} = opts},
       pay_x_opt, _} =
        VM.run(
          x_opt_st,
          {:may_pay_cost, :controller, [{:mana, %{X: 1}}],
           %{if_paid: {:change_life, :gain, :controller, :x}, if_not_paid: nil}},
          %{controller_id: :alice, source_object_id: nil}
        )

      # Projection shows 2 untapped sources, while live planner proves exact max X = 3.
      assert Projection.mana_summary(Projection.for_player(pay_x_opt, :alice), :alice).untapped_sources ==
               2

      assert {:ok, 3, %{exact?: true}} ==
               PaymentPlanner.max_payable_x(pay_x_opt, :alice, opts.mana_cost,
                 sources: :all_sources
               )

      assert :ok == PaymentPlanner.feasibility(pay_x_opt, :alice, x_value: 3, sources: :auto)
      assert {:error, :cannot_pay} == PaymentPlanner.feasibility(pay_x_opt, :alice, x_value: 4)

      assert {:ok, after_x_opt, _} =
               Engine.handle_action(pay_x_opt, :alice, {:respond, {:auto_pay_x, 3, :auto}})

      assert after_x_opt.players.alice.life == 23
    end

    test "squad before and during payment: multi-mana allows Squad 1 above source count; restricted rejects it" do
      # Synthetic Squad costs {1}{R} + Squad {1}. With Double Rock ({C}{C}) + Mountain ({R}),
      # untapped_sources == 2 == base_mana_value, yet 3 mana pays Squad 1!
      {multi_st, multi_labels} =
        setup_game(
          hand: [entry(:sq, squad_creature())],
          battlefield: [
            entry(:rock, double_colorless_rock()),
            entry(:m, basic_land("Mountain", "Mountain"))
          ]
        )

      sq_oid = oid_for(multi_st, multi_labels, :sq)

      {:awaiting_input, :alice, %{kind: :choose_squad, allow_mana_abilities?: false},
       choose_squad, _} =
        Engine.handle_action(multi_st, :alice, {:cast_spell, sq_oid, %{using: :normal}})

      summary = Projection.mana_summary(Projection.for_player(choose_squad, :alice), :alice)
      assert summary.untapped_sources == 2

      # Before payment: verify candidate counts via Engine.handle_action + LegalActions.reachability/3.
      assert :reachable ==
               choose_squad
               |> Engine.handle_action(:alice, {:respond, 0})
               |> LegalActions.reachability(:alice, :commit)

      assert :reachable ==
               choose_squad
               |> Engine.handle_action(:alice, {:respond, 1})
               |> LegalActions.reachability(:alice, :commit)

      assert :unreachable ==
               choose_squad
               |> Engine.handle_action(:alice, {:respond, 2})
               |> LegalActions.reachability(:alice, :commit)

      # During payment (:pay_mana): PaymentPlanner verifies and auto-pays Squad 1 cleanly.
      {:awaiting_input, :alice, %{kind: :pay_mana, options: %{cost: %{generic: 2, R: 1}}},
       pay_squad, _} =
        Engine.handle_action(choose_squad, :alice, {:respond, 1})

      assert :ok == PaymentPlanner.feasibility(pay_squad, :alice, sources: :auto)
      assert {:ok, cast_state, _} = PaymentPlanner.auto_pay(pay_squad, :alice, sources: :auto)
      assert length(cast_state.zones.stack) == 1

      # With Angel-only source + 2 Mountains, untapped_sources == 3, yet Squad 1 is UNREACHABLE
      # because the squad creature is not an Angel.
      {restr_st, restr_labels} =
        setup_game(
          hand: [entry(:sq, squad_creature())],
          battlefield: [
            entry(:fountain, angel_only_source()),
            entry(:m1, basic_land("Mountain", "Mountain")),
            entry(:m2, basic_land("Mountain", "Mountain"))
          ]
        )

      r_oid = oid_for(restr_st, restr_labels, :sq)

      {:awaiting_input, :alice, %{kind: :choose_squad}, r_choose, _} =
        Engine.handle_action(restr_st, :alice, {:cast_spell, r_oid, %{using: :normal}})

      assert Projection.mana_summary(Projection.for_player(r_choose, :alice), :alice).untapped_sources ==
               3

      assert :reachable ==
               r_choose
               |> Engine.handle_action(:alice, {:respond, 0})
               |> LegalActions.reachability(:alice, :commit)

      assert :unreachable ==
               r_choose
               |> Engine.handle_action(:alice, {:respond, 1})
               |> LegalActions.reachability(:alice, :commit)
    end
  end

  # ============================================================================
  # 2. Action identity and privacy in StateFormatter.describe_legal_action/2
  # ============================================================================

  describe "StateFormatter.describe_legal_action/2 action identity and privacy" do
    test "distinguishes normal, alternate, and fused faces for Split, Adventure, and MDFC offers" do
      {state, labels} =
        setup_game(
          hand: [
            entry(:split, fuse_split_card()),
            entry(:adv, adventure_card()),
            entry(:mdfc, mdfc_spell_land())
          ],
          battlefield: [
            entry(:p, basic_land("Plains", "Plains")),
            entry(:f1, basic_land("Forest", "Forest")),
            entry(:f2, basic_land("Forest", "Forest")),
            entry(:f3, basic_land("Forest", "Forest")),
            entry(:f4, basic_land("Forest", "Forest")),
            entry(:m1, basic_land("Mountain", "Mountain")),
            entry(:m2, basic_land("Mountain", "Mountain")),
            entry(:m3, basic_land("Mountain", "Mountain"))
          ]
        )

      proj = Projection.for_player(state, :alice)
      legal = Engine.legal_actions(state, :alice)

      split_oid = oid_for(state, labels, :split)
      adv_oid = oid_for(state, labels, :adv)
      mdfc_oid = oid_for(state, labels, :mdfc)

      split_f1 = {:cast_spell, split_oid, %{using: :normal}}
      split_f2 = {:cast_spell, split_oid, %{using: :normal, face: 2}}
      split_fused = {:cast_spell, split_oid, %{using: :normal, face: [1, 2]}}

      assert split_f1 in legal
      assert split_f2 in legal
      assert split_fused in legal

      d_f1 = StateFormatter.describe_legal_action(split_f1, proj)
      d_f2 = StateFormatter.describe_legal_action(split_f2, proj)
      d_fused = StateFormatter.describe_legal_action(split_fused, proj)

      assert length(Enum.uniq([d_f1, d_f2, d_fused])) == 3
      assert d_f1 =~ "face 1: Growth Half"
      refute d_f1 =~ "{3}{W}{G}"
      assert d_f2 =~ "face 2: Light Half"
      refute d_f2 =~ "{3}{W}{G}"
      assert d_fused =~ "fused"
      assert d_fused =~ "{3}{W}{G}"

      adv_f1 = {:cast_spell, adv_oid, %{using: :normal}}
      adv_f2 = {:cast_spell, adv_oid, %{using: :normal, face: 2}}
      assert adv_f1 in legal
      assert adv_f2 in legal

      d_adv1 = StateFormatter.describe_legal_action(adv_f1, proj)
      d_adv2 = StateFormatter.describe_legal_action(adv_f2, proj)
      assert d_adv1 != d_adv2
      assert d_adv1 =~ "{2}{R}"
      assert d_adv2 =~ "face 2"
      refute d_adv2 =~ "{2}{R}"

      mdfc_cast = {:cast_spell, mdfc_oid, %{using: :normal}}
      mdfc_land = {:play_land, mdfc_oid, %{face: 2}}
      assert mdfc_cast in legal
      assert mdfc_land in legal

      d_mc = StateFormatter.describe_legal_action(mdfc_cast, proj)
      d_ml = StateFormatter.describe_legal_action(mdfc_land, proj)
      assert d_mc != d_ml
      assert d_ml =~ "Play land (face 2):"
      refute d_ml =~ "%{face: 2}"

      # Original action terms remain authoritative identity and execute cleanly.
      for action <- [split_f1, split_f2, split_fused, adv_f1, adv_f2, mdfc_cast, mdfc_land] do
        res = Engine.handle_action(state, :alice, action)
        assert match?({:ok, _, _}, res) or match?({:awaiting_input, _, _, _, _}, res)
      end

      # Under Bob's or spectator's projection, Alice's hidden hand offers remain distinct
      # by face while exposing zero private card names.
      for viewer <- [:bob, :spectator] do
        other_proj = Projection.for_player(state, viewer)
        o_f1 = StateFormatter.describe_legal_action(split_f1, other_proj)
        o_f2 = StateFormatter.describe_legal_action(split_f2, other_proj)
        o_fused = StateFormatter.describe_legal_action(split_fused, other_proj)
        assert length(Enum.uniq([o_f1, o_f2, o_fused])) == 3

        for desc <- [o_f1, o_f2, o_fused] do
          refute desc =~ "Growth Half"
          refute desc =~ "Light Half"
        end
      end
    end

    test "distinguishes cast-as choices, permission sources, and casting methods/costs" do
      per_type_perm =
        card("Graveyard Conduit",
          types: [:creature],
          mana_cost: %{generic: 2},
          power: 3,
          toughness: 3,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :static,
              filter: {:player, :you},
              modifications: [
                {:rule,
                 {:play_permission,
                  %{
                    from: :your_graveyard,
                    filter: :permanent_card,
                    allow_lands?: true,
                    per_permanent_type_per_turn?: true
                  }}}
              ]
            }
          ]
        )

      plain_perm =
        card("Creature Recaller",
          types: [:creature],
          mana_cost: %{generic: 2},
          power: 2,
          toughness: 2,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :static,
              filter: {:player, :you},
              modifications: [
                {:rule,
                 {:play_permission,
                  %{
                    from: :your_graveyard,
                    filter: {:type, :creature},
                    allow_lands?: false
                  }}}
              ]
            }
          ]
        )

      artifact_creature =
        card("Clockwork Scout",
          types: [:artifact, :creature],
          mana_cost: %{generic: 2},
          power: 2,
          toughness: 2
        )

      morph_and_dash =
        card("Shifting Runner",
          types: [:creature],
          mana_cost: %{generic: 1, R: 1},
          colors: [:red],
          power: 2,
          toughness: 2,
          abilities: [
            %{id: {:line, 1}, line: 1, kind: :morph, cost: [{:mana, %{generic: 2, R: 1}}]},
            %{id: {:line, 2}, line: 2, kind: :dash, cost: %{R: 1}}
          ]
        )

      flashback_spell =
        card("Graveyard Flash",
          types: [:sorcery],
          mana_cost: %{generic: 2, R: 1},
          colors: [:red],
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :spell,
              effect: {:change_life, :gain, :controller, 1}
            },
            %{id: {:line, 2}, line: 2, kind: :flashback, cost: [{:mana, %{R: 1}}]}
          ]
        )

      {state, labels} =
        setup_game(
          hand: [entry(:runner, morph_and_dash)],
          graveyard: [
            entry(:scout, artifact_creature),
            entry(:fb, flashback_spell),
            entry(:gy_mdfc, mdfc_spell_land())
          ],
          battlefield: [
            entry(:p1, per_type_perm),
            entry(:p2, plain_perm),
            entry(:m1, basic_land("Mountain", "Mountain")),
            entry(:m2, basic_land("Mountain", "Mountain")),
            entry(:m3, basic_land("Mountain", "Mountain"))
          ]
        )

      proj = Projection.for_player(state, :alice)
      legal = Engine.legal_actions(state, :alice)

      p1_oid = oid_for(state, labels, :p1)
      p2_oid = oid_for(state, labels, :p2)
      scout_oid = oid_for(state, labels, :scout)
      runner_oid = oid_for(state, labels, :runner)
      fb_oid = oid_for(state, labels, :fb)
      gy_mdfc_oid = oid_for(state, labels, :gy_mdfc)

      as_artifact = {:cast_spell, scout_oid, %{using: :normal, with: p1_oid, as: :artifact}}
      as_creature = {:cast_spell, scout_oid, %{using: :normal, with: p1_oid, as: :creature}}
      via_p2 = {:cast_spell, scout_oid, %{using: :normal, with: p2_oid}}
      cast_fb = {:cast_spell, fb_oid, %{using: :flashback}}
      play_gy_mdfc = {:play_land, gy_mdfc_oid, %{face: 2, with: p1_oid}}

      assert as_artifact in legal
      assert as_creature in legal
      assert via_p2 in legal
      assert cast_fb in legal
      assert play_gy_mdfc in legal

      descs_gy =
        Enum.map(
          [as_artifact, as_creature, via_p2],
          &StateFormatter.describe_legal_action(&1, proj)
        )

      assert length(Enum.uniq(descs_gy)) == 3
      assert Enum.at(descs_gy, 0) =~ "as artifact"
      assert Enum.at(descs_gy, 0) =~ "Graveyard Conduit [##{p1_oid}]"
      assert Enum.at(descs_gy, 1) =~ "as creature"
      assert Enum.at(descs_gy, 2) =~ "Creature Recaller [##{p2_oid}]"

      d_fb = StateFormatter.describe_legal_action(cast_fb, proj)
      assert d_fb =~ "via flashback"
      refute d_fb =~ "{2}{R}"

      d_gy_mdfc = StateFormatter.describe_legal_action(play_gy_mdfc, proj)
      assert d_gy_mdfc =~ "Play land (face 2) with Graveyard Conduit [##{p1_oid}]"

      cast_normal = {:cast_spell, runner_oid, %{using: :normal}}
      cast_morph = {:cast_spell, runner_oid, %{using: :morph}}
      cast_dash = {:cast_spell, runner_oid, %{using: :dash}}

      assert cast_normal in legal
      assert cast_morph in legal
      assert cast_dash in legal

      d_norm = StateFormatter.describe_legal_action(cast_normal, proj)
      d_morph = StateFormatter.describe_legal_action(cast_morph, proj)
      d_dash = StateFormatter.describe_legal_action(cast_dash, proj)

      assert length(Enum.uniq([d_norm, d_morph, d_dash])) == 3
      assert d_norm =~ "{1}{R}"
      assert d_morph =~ "via morph"
      assert d_morph =~ "{3}"
      refute d_morph =~ "{1}{R}"
      assert d_dash =~ "via dash"
      refute d_dash =~ "{1}{R}"

      for action <- [
            as_artifact,
            as_creature,
            via_p2,
            cast_fb,
            play_gy_mdfc,
            cast_normal,
            cast_morph,
            cast_dash
          ] do
        res = Engine.handle_action(state, :alice, action)
        assert match?({:ok, _, _}, res) or match?({:awaiting_input, _, _, _, _}, res)
      end
    end

    test "distinguishes turn_face_up methods, keeps private face names hidden from other viewers, and is invariant to hidden-card swaps" do
      secret_morph =
        card("Secret Morph Alpha",
          types: [:creature],
          mana_cost: %{generic: 1, R: 1},
          colors: [:red],
          power: 3,
          toughness: 2,
          abilities: [
            %{id: {:line, 1}, line: 1, kind: :morph, cost: [{:mana, %{generic: 2, R: 1}}]}
          ]
        )

      secret_disguise =
        card("Secret Disguise Beta",
          types: [:creature],
          mana_cost: %{generic: 2, W: 1},
          colors: [:white],
          power: 4,
          toughness: 4,
          abilities: [
            %{id: {:line, 1}, line: 1, kind: :disguise, cost: [{:mana, %{W: 1}}]}
          ]
        )

      secret_megamorph =
        card("Secret Megamorph Delta",
          types: [:creature],
          mana_cost: %{generic: 1, G: 1},
          colors: [:green],
          power: 2,
          toughness: 2,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :morph,
              cost: [{:mana, %{G: 1}}],
              megamorph?: true
            }
          ]
        )

      secret_foretell =
        card("Secret Foretell Gamma",
          types: [:sorcery],
          mana_cost: %{generic: 3, U: 1},
          colors: [:blue],
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :spell,
              effect: {:change_life, :gain, :controller, 2}
            },
            %{id: {:line, 2}, line: 2, kind: :foretell, cost: [{:mana, %{U: 1}}]}
          ]
        )

      opp_hidden_a = simple_creature("Opponent Hidden One", %{G: 1}, colors: [:green])
      opp_hidden_b = simple_creature("Opponent Hidden Two", %{B: 2}, colors: [:black])

      {state, labels} =
        setup_game(
          [
            battlefield: [
              entry(:manifested_morph, secret_morph),
              entry(:disg, secret_disguise),
              entry(:mega, secret_megamorph),
              entry(:m1, basic_land("Mountain", "Mountain")),
              entry(:m2, basic_land("Mountain", "Mountain")),
              entry(:m3, basic_land("Mountain", "Mountain")),
              entry(:p1, basic_land("Plains", "Plains")),
              entry(:f1, basic_land("Forest", "Forest")),
              entry(:i1, basic_land("Island", "Island"))
            ],
            exile: [entry(:foretold, secret_foretell)]
          ],
          hand: [entry(:bob_hand, opp_hidden_a)],
          library: [entry(:bob_lib, opp_hidden_a)],
          battlefield: [entry(:bob_fd, opp_hidden_a)]
        )

      mm_oid = oid_for(state, labels, :manifested_morph)
      disg_oid = oid_for(state, labels, :disg)
      mega_oid = oid_for(state, labels, :mega)
      ft_oid = oid_for(state, labels, :foretold)
      bob_fd_oid = oid_for(state, labels, :bob_fd)
      bob_hand_oid = oid_for(state, labels, :bob_hand)
      bob_lib_oid = oid_for(state, labels, :bob_lib)

      # Configure manifested Morph (offers BOTH :mana_cost and :morph), Disguise, Megamorph,
      # Foretold exile, and Bob's face-down permanent.
      state =
        state
        |> update_in([Access.key(:objects), mm_oid], fn o ->
          %{o | face_down?: true, meta: %{o.meta | face_down_kind: :manifest}}
        end)
        |> update_in([Access.key(:objects), disg_oid], fn o ->
          %{o | face_down?: true, meta: %{o.meta | face_down_kind: :disguise}}
        end)
        |> update_in([Access.key(:objects), mega_oid], fn o ->
          %{o | face_down?: true, meta: %{o.meta | face_down_kind: :megamorph}}
        end)
        |> update_in([Access.key(:objects), ft_oid], fn o ->
          %{
            o
            | face_down?: true,
              meta: %{
                o.meta
                | face_down_kind: :foretold,
                  foretold_turn: 0,
                  foretold_cost: %{U: 1}
              }
          }
        end)
        |> update_in([Access.key(:objects), bob_fd_oid], fn o ->
          %{o | face_down?: true, meta: %{o.meta | face_down_kind: :morph}}
        end)

      legal = Engine.legal_actions(state, :alice)
      flip_mana = {:special_action, mm_oid, :turn_face_up, %{using: :mana_cost}}
      flip_morph = {:special_action, mm_oid, :turn_face_up, %{using: :morph}}
      flip_disg = {:special_action, disg_oid, :turn_face_up, %{using: :disguise}}
      flip_mega = {:special_action, mega_oid, :turn_face_up, %{using: :megamorph}}
      cast_foretell = {:cast_spell, ft_oid, %{using: :foretell}}

      assert flip_mana in legal
      assert flip_morph in legal
      assert flip_disg in legal
      assert flip_mega in legal
      assert cast_foretell in legal

      alice_proj = Projection.for_player(state, :alice)
      bob_proj = Projection.for_player(state, :bob)
      spec_proj = Projection.for_player(state, :spectator)

      # Acting player (controller) distinguishes methods and sees their own face-up identity.
      a_mana = StateFormatter.describe_legal_action(flip_mana, alice_proj)
      a_morph = StateFormatter.describe_legal_action(flip_morph, alice_proj)
      a_disg = StateFormatter.describe_legal_action(flip_disg, alice_proj)
      a_mega = StateFormatter.describe_legal_action(flip_mega, alice_proj)
      a_ft = StateFormatter.describe_legal_action(cast_foretell, alice_proj)

      assert a_mana != a_morph
      assert a_mana =~ "via mana_cost"
      assert a_mana =~ "Secret Morph Alpha"
      assert a_mana =~ "{1}{R}"
      assert a_morph =~ "via morph"
      assert a_morph =~ "Secret Morph Alpha"
      refute a_morph =~ "{1}{R}"
      assert a_disg =~ "via disguise"
      assert a_disg =~ "Secret Disguise Beta"
      assert a_mega =~ "via megamorph"
      assert a_mega =~ "Secret Megamorph Delta"
      assert a_ft =~ "via foretell"
      assert a_ft =~ "Secret Foretell Gamma"

      # Other viewers (opponent and spectator) MUST NEVER see private face-up names or costs.
      for other_proj <- [bob_proj, spec_proj] do
        o_mana = StateFormatter.describe_legal_action(flip_mana, other_proj)
        o_morph = StateFormatter.describe_legal_action(flip_morph, other_proj)
        o_disg = StateFormatter.describe_legal_action(flip_disg, other_proj)
        o_mega = StateFormatter.describe_legal_action(flip_mega, other_proj)
        o_ft = StateFormatter.describe_legal_action(cast_foretell, other_proj)

        assert o_mana != o_morph
        assert o_mana =~ "via mana_cost"
        assert o_morph =~ "via morph"
        assert o_disg =~ "via disguise"
        assert o_mega =~ "via megamorph"
        assert o_ft =~ "via foretell"

        for desc <- [o_mana, o_morph, o_disg, o_mega, o_ft] do
          refute desc =~ "Secret Morph Alpha"
          refute desc =~ "Secret Disguise Beta"
          refute desc =~ "Secret Megamorph Delta"
          refute desc =~ "Secret Foretell Gamma"
          refute desc =~ "{1}{R}"
        end
      end

      # Swapping Bob's hidden hand, library, and face-down permanent cannot change Alice's
      # projection or any description of Alice's legal actions.
      swapped_bob =
        state
        |> put_in([Access.key(:objects), bob_hand_oid, Access.key(:base)], opp_hidden_b)
        |> put_in([Access.key(:objects), bob_lib_oid, Access.key(:base)], opp_hidden_b)
        |> put_in([Access.key(:objects), bob_fd_oid, Access.key(:base)], opp_hidden_b)

      swapped_alice_proj = Projection.for_player(swapped_bob, :alice)
      assert swapped_alice_proj == alice_proj

      for action <- legal do
        assert StateFormatter.describe_legal_action(action, swapped_alice_proj) ==
                 StateFormatter.describe_legal_action(action, alice_proj)
      end

      # Swapping Alice's private face-down permanents and foretold card cannot change Bob's or
      # Spectator's descriptions.
      alt_secret =
        card("Totally Different Secret",
          types: [:creature],
          mana_cost: %{B: 4},
          colors: [:black],
          power: 5,
          toughness: 5
        )

      swapped_alice =
        state
        |> put_in([Access.key(:objects), mm_oid, Access.key(:base)], alt_secret)
        |> put_in([Access.key(:objects), mega_oid, Access.key(:base)], alt_secret)
        |> put_in([Access.key(:objects), ft_oid, Access.key(:base)], alt_secret)

      for viewer <- [:bob, :spectator] do
        before_proj = Projection.for_player(state, viewer)
        after_proj = Projection.for_player(swapped_alice, viewer)
        assert after_proj == before_proj

        for action <- [flip_mana, flip_morph, flip_disg, flip_mega, cast_foretell] do
          assert StateFormatter.describe_legal_action(action, after_proj) ==
                   StateFormatter.describe_legal_action(action, before_proj)
        end
      end

      # Original action terms execute cleanly through Engine.handle_action/3.
      for action <- [flip_mana, flip_morph, flip_disg, flip_mega, cast_foretell] do
        res = Engine.handle_action(state, :alice, action)
        assert match?({:ok, _, _}, res) or match?({:awaiting_input, _, _, _, _}, res)
      end
    end
  end

  # ============================================================================
  # 3. Forced and repeatable modes (Prompt.Choices + Heuristic + Engine)
  # ============================================================================

  describe "Forced and repeatable :choose_modes" do
    defp modal_spell(name, mode_count, allow_repeat?, modes) do
      card(name,
        types: [:sorcery],
        mana_cost: %{},
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :spell,
            mode_count: mode_count,
            allow_repeat_modes?: allow_repeat?,
            modes: modes
          }
        ]
      )
    end

    defp gain_life_mode(id, amount) do
      %ModeSpec{
        id: id,
        label: "You gain #{amount} life.",
        targets: [],
        effect: {:change_life, :gain, :controller, amount}
      }
    end

    defp ping_opponent_mode(id, amount) do
      %ModeSpec{
        id: id,
        label: "Each opponent loses #{amount} life.",
        targets: [],
        effect: {:change_life, :lose, :each_opponent, amount}
      }
    end

    defp target_artifact_mode(id) do
      %ModeSpec{
        id: id,
        label: "Destroy target artifact.",
        targets: [%TargetSpec{id: :t1, filter: {:and, [:permanent, {:type, :artifact}]}}],
        effect: {:destroy, {:slot, :t1}}
      }
    end

    test "one legal repeatable mode picked three times is forced and accepted by Engine.handle_action" do
      # Only mode 1 is legal (no artifacts on battlefield for modes 2 & 3), choose 3 with repeat.
      spell =
        modal_spell("Triple Repeater", 3, true, [
          gain_life_mode(1, 1),
          target_artifact_mode(2),
          target_artifact_mode(3)
        ])

      {state, labels} = setup_game(hand: [entry(:spell, spell)])
      oid = oid_for(state, labels, :spell)

      {:awaiting_input, :alice, %Prompt{kind: :choose_modes} = prompt, choose_st, _} =
        Engine.handle_action(state, :alice, {:cast_spell, oid, %{using: :normal}})

      assert prompt.options.allow_repeat? == true
      assert prompt.options.legal_modes == [1]
      assert prompt.options.min == 3
      assert prompt.options.max == 3

      view = Projection.for_player(choose_st, :alice)
      described = Projection.describe_prompt(choose_st, :alice)

      assert Prompt.Choices.trivial_answer(prompt) == {:ok, [1, 1, 1]}
      assert Prompt.Choices.trivial_answer(view.pending_prompt) == {:ok, [1, 1, 1]}
      assert described.trivial_answer == {:ok, [1, 1, 1]}

      # Taking only [1] (the old Heuristic bug) is rejected by the engine.
      assert {:error, :invalid_modes} == Engine.handle_action(choose_st, :alice, {:respond, [1]})

      # Fixed Heuristic returns [1, 1, 1] and Engine transitions cleanly through resolution.
      {answer, _} = Heuristic.default_prompt_answer(view, view.pending_prompt, %{})
      assert answer == [1, 1, 1]

      assert {:ok, on_stack, _} = Engine.handle_action(choose_st, :alice, {:respond, answer})
      resolved = pass_both(on_stack)
      assert resolved.players.alice.life == 23
    end

    test "two legal repeatable modes picked twice is a real choice (not forced) and all legal answers transition cleanly" do
      spell =
        modal_spell("Double Choice", 2, true, [
          gain_life_mode(1, 1),
          ping_opponent_mode(2, 2)
        ])

      {state, labels} = setup_game(hand: [entry(:spell, spell)])
      oid = oid_for(state, labels, :spell)

      {:awaiting_input, :alice, %Prompt{kind: :choose_modes} = prompt, choose_st, _} =
        Engine.handle_action(state, :alice, {:cast_spell, oid, %{using: :normal}})

      view = Projection.for_player(choose_st, :alice)
      described = Projection.describe_prompt(choose_st, :alice)

      # With repetition legal and 2 legal modes, [1, 1], [1, 2], and [2, 2] are distinct legal choices.
      assert Prompt.Choices.trivial_answer(prompt) == :none
      assert Prompt.Choices.trivial_answer(view.pending_prompt) == :none
      assert described.trivial_answer == :none

      {heur_ans, _} = Heuristic.default_prompt_answer(view, view.pending_prompt, %{})
      assert heur_ans == [1, 2]

      # Submit Heuristic answer plus repeated alternatives and assert distinct resulting transitions.
      for {chosen, expected_alice, expected_bob} <- [
            {heur_ans, 21, 18},
            {[1, 1], 22, 20},
            {[2, 2], 20, 16}
          ] do
        assert {:ok, on_stack, _} = Engine.handle_action(choose_st, :alice, {:respond, chosen})
        resolved = pass_both(on_stack)
        assert resolved.players.alice.life == expected_alice
        assert resolved.players.bob.life == expected_bob
      end
    end

    test "two legal repeatable modes picked three times pads Heuristic answer to min count" do
      spell =
        modal_spell("Triple Two-Mode", 3, true, [
          gain_life_mode(1, 1),
          ping_opponent_mode(2, 2),
          target_artifact_mode(3)
        ])

      {state, labels} = setup_game(hand: [entry(:spell, spell)])
      oid = oid_for(state, labels, :spell)

      {:awaiting_input, :alice, %Prompt{kind: :choose_modes} = prompt, choose_st, _} =
        Engine.handle_action(state, :alice, {:cast_spell, oid, %{using: :normal}})

      view = Projection.for_player(choose_st, :alice)
      assert Prompt.Choices.trivial_answer(prompt) == :none
      assert Prompt.Choices.trivial_answer(view.pending_prompt) == :none

      {answer, _} = Heuristic.default_prompt_answer(view, view.pending_prompt, %{})
      assert answer == [1, 1, 2]

      assert {:ok, on_stack, _} = Engine.handle_action(choose_st, :alice, {:respond, answer})
      resolved = pass_both(on_stack)
      assert resolved.players.alice.life == 22
      assert resolved.players.bob.life == 18
    end

    test "non-repeatable modes distinguish forced vs real choice and reject repeated mode picks" do
      # Forced non-repeatable: 2 legal modes, choose 2.
      forced_spell =
        modal_spell("Forced Pair", 2, false, [
          gain_life_mode(1, 1),
          ping_opponent_mode(2, 2),
          target_artifact_mode(3)
        ])

      {st1, labels1} = setup_game(hand: [entry(:spell, forced_spell)])
      oid1 = oid_for(st1, labels1, :spell)

      {:awaiting_input, :alice, %Prompt{kind: :choose_modes} = p1, choose1, _} =
        Engine.handle_action(st1, :alice, {:cast_spell, oid1, %{using: :normal}})

      view1 = Projection.for_player(choose1, :alice)
      assert Prompt.Choices.trivial_answer(p1) == {:ok, [1, 2]}
      assert Prompt.Choices.trivial_answer(view1.pending_prompt) == {:ok, [1, 2]}
      assert Projection.describe_prompt(choose1, :alice).trivial_answer == {:ok, [1, 2]}

      {ans1, _} = Heuristic.default_prompt_answer(view1, view1.pending_prompt, %{})
      assert ans1 == [1, 2]
      assert {:error, :invalid_modes} == Engine.handle_action(choose1, :alice, {:respond, [1, 1]})
      assert {:ok, stack1, _} = Engine.handle_action(choose1, :alice, {:respond, ans1})
      resolved1 = pass_both(stack1)
      assert resolved1.players.alice.life == 21
      assert resolved1.players.bob.life == 18

      # Real non-repeatable choice: 3 legal modes, choose 2.
      choice_spell =
        modal_spell("Choice Two of Three", 2, false, [
          gain_life_mode(1, 1),
          ping_opponent_mode(2, 2),
          gain_life_mode(3, 3)
        ])

      {st2, labels2} = setup_game(hand: [entry(:spell, choice_spell)])
      oid2 = oid_for(st2, labels2, :spell)

      {:awaiting_input, :alice, %Prompt{kind: :choose_modes} = p2, choose2, _} =
        Engine.handle_action(st2, :alice, {:cast_spell, oid2, %{using: :normal}})

      view2 = Projection.for_player(choose2, :alice)
      assert Prompt.Choices.trivial_answer(p2) == :none
      assert Prompt.Choices.trivial_answer(view2.pending_prompt) == :none
      assert Projection.describe_prompt(choose2, :alice).trivial_answer == :none

      {ans2, _} = Heuristic.default_prompt_answer(view2, view2.pending_prompt, %{})
      assert ans2 == [1, 2]
      assert {:error, :invalid_modes} == Engine.handle_action(choose2, :alice, {:respond, [1, 1]})
      assert {:ok, stack2, _} = Engine.handle_action(choose2, :alice, {:respond, ans2})
      resolved2 = pass_both(stack2)
      assert resolved2.players.alice.life == 21
      assert resolved2.players.bob.life == 18
    end
  end
end
