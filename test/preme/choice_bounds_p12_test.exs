defmodule Preme.ChoiceBoundsP12Test do
  @moduledoc """
  Synthetic regression suite for P12 (`Preme.LegalActions.choice_bounds/3`):

    1. Exact-mana-value non-monotonic targeting (`[2, 14]`, `[14]` only, genuinely
       forced singletons, and exhausted finite prompts), separating empty partial
       searches from proven impossibility and ensuring a failed next value (`13`)
       never closes a range.
    2. Input validation and documented failure reasons (actor, prompt, prompt_id,
       prompt kind, bounds, source policy, options, and work budget).
    3. Per-value verdicts, bounded work, separated proof predicates
       (`highest_witnessed` vs `exact_max` vs `proven_unique?` vs
       `proven_impossible?`), sound range closure (`:prompt_bound`,
       `:payment_bound`, `:unproven`), and uncertainty preservation on unsupported
       or dynamic cases.
    4. Floating mana, multi-mana sources, external and MV-gated discounts,
       optional/unsure sources, restricted sources, `:all_sources` vs `:auto` vs
       `:lands_only` source policies, `:choose_squad`, activated/mana abilities,
       `:suspend` and `:turn_face_up` special actions, wider finite fixture parity
       against direct engine steps, zero side effects, plain-data / hidden-card
       invariance, and default-window performance.
  """
  use ExUnit.Case, async: true

  alias Preme.{
    CardDefinition,
    Engine,
    GameState,
    LegalActions,
    ManaCost,
    ManaPool,
    PaymentPlanner,
    Projection,
    Prompt,
    TargetSpec
  }

  alias Preme.Effects.VM

  # --- Synthetic card and setup helpers ---

  defp card(name, opts) do
    mc = Keyword.get(opts, :mana_cost, %{})
    mv = Keyword.get(opts, :mana_value, if(is_map(mc), do: ManaCost.mana_value(mc), else: 0))

    %CardDefinition{
      oracle_id: "p12-#{String.downcase(String.replace(name, ~r/[^a-zA-Z0-9]+/, "-"))}",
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

  defp basic_land(name, subtype),
    do: card(name, supertypes: [:basic], types: [:land], subtypes: [subtype])

  defp double_rock do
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

  defp synthetic_tomb do
    card("Synthetic Tomb",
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
          text: "{T}: Add {C}{C}. Synthetic Tomb deals 2 damage to you."
        }
      ]
    )
  end

  defp dual_painland do
    card("Red Painland",
      types: [:land],
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          mana_ability?: true,
          source_zones: [:battlefield],
          cost: [:tap],
          effect: {:add_mana, :C, 1},
          text: "{T}: Add {C}."
        },
        %{
          id: {:line, 2},
          line: 2,
          kind: :activated,
          mana_ability?: true,
          source_zones: [:battlefield],
          cost: [:tap],
          effect: {:seq, [{:add_mana, :R, 1}, {:deal_damage, :controller, 1}]},
          text: "{T}: Add {R}. Red Painland deals 1 damage to you."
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

  defp discounter(name, filter, amount) do
    card(name,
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
            {:rule, {:cost_reduction, %{filter: filter, amount: amount}}}
          ]
        }
      ]
    )
  end

  defp exact_mv_blast do
    card("Exact MV Blast",
      types: [:sorcery],
      mana_cost: %{X: 1},
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :spell,
          targets: [
            %TargetSpec{
              id: :t1,
              filter: {:and, [:permanent, {:type, :creature}, {:mana_value_eq, :x}]},
              count: 1
            }
          ],
          effect: {:destroy, {:slot, :t1}}
        }
      ]
    )
  end

  defp x_gain_spell(extra_abilities \\ []) do
    card("X Gain",
      types: [:sorcery],
      mana_cost: %{X: 1},
      abilities:
        [
          %{id: {:line, 1}, line: 1, kind: :spell, effect: {:change_life, :gain, :controller, 1}}
        ] ++ extra_abilities
    )
  end

  defp x_blaze_spell(mana_cost \\ %{X: 1, R: 1}, opts \\ []) do
    card(
      Keyword.get(opts, :name, "X Blaze"),
      Keyword.merge(
        [
          types: [:sorcery],
          mana_cost: mana_cost,
          colors: [:red],
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :spell,
              effect: {:change_life, :gain, :controller, 1}
            }
          ]
        ],
        opts
      )
    )
  end

  defp convoke_x_spell do
    card("Convoke X Surge",
      types: [:sorcery],
      mana_cost: %{X: 1, G: 1},
      colors: [:green],
      abilities: [
        %{id: {:line, 1}, line: 1, kind: :keyword, keywords: [:convoke]},
        %{id: {:line, 2}, line: 2, kind: :spell, effect: {:change_life, :gain, :controller, 1}}
      ]
    )
  end

  defp creature_with_mv(name, mv, opts \\ []) do
    card(
      name,
      Keyword.merge(
        [
          types: [:creature],
          mana_cost: if(mv > 0, do: %{generic: mv}, else: %{}),
          mana_value: mv,
          power: 2,
          toughness: 2
        ],
        opts
      )
    )
  end

  defp squad_creature(opts \\ []) do
    mana_cost = Keyword.get(opts, :mana_cost, %{generic: 1, R: 1})
    squad_cost = Keyword.get(opts, :squad_cost, %{generic: 1})
    subtypes = Keyword.get(opts, :subtypes, [])

    card(Keyword.get(opts, :name, "Synthetic Squad"),
      types: [:creature],
      subtypes: subtypes,
      mana_cost: mana_cost,
      colors: Keyword.get(opts, :colors, [:red]),
      power: 2,
      toughness: 2,
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :triggered,
          event: :enters_battlefield,
          filter: :self,
          entry_copy_cost: {:squad, squad_cost},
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
        },
        seed: 42
      })

    {state, labels}
  end

  defp entry(label, card_def, extra \\ %{}),
    do: Map.merge(%{label: label, card_def: card_def}, extra)

  defp oid_for(state, labels, label),
    do: Projection.omniscient(state).entity_to_object[labels[label]]

  defp add_pool(state, pid, type, amount) do
    update_in(state.players[pid].mana_pool, &ManaPool.add(&1, type, amount))
  end

  defp plain_data?(%_{}), do: false

  defp plain_data?(map) when is_map(map),
    do: Enum.all?(map, fn {k, v} -> plain_data?(k) and plain_data?(v) end)

  defp plain_data?(list) when is_list(list), do: Enum.all?(list, &plain_data?/1)

  defp plain_data?(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.all?(&plain_data?/1)

  defp plain_data?(v) when is_atom(v) or is_integer(v) or is_float(v) or is_binary(v), do: true
  defp plain_data?(_), do: false

  # ============================================================================
  # 1. Exact-mana-value targeting: 2 & 14, 14-only, forced singletons, exhausted
  # ============================================================================

  describe "exact-mana-value target predicates and range closure" do
    test "legal values 2 and 14: window through 12 and unreachable 13 cannot prove 2 is unique (floating mana and battlefield lands)" do
      mv2 = creature_with_mv("Two Drop", 2)
      mv14 = creature_with_mv("Fourteen Drop", 14)
      mountain = basic_land("Mountain", "Mountain")

      scenarios = [
        {:floating,
         fn ->
           {st, labels} =
             setup_game(
               [hand: [entry(:blast, exact_mv_blast())]],
               battlefield: [entry(:c2, mv2), entry(:c14, mv14)]
             )

           {add_pool(st, :alice, :R, 14), labels}
         end},
        {:lands,
         fn ->
           setup_game(
             [
               hand: [entry(:blast, exact_mv_blast())],
               battlefield: List.duplicate(%{card_def: mountain}, 14)
             ],
             battlefield: [entry(:c2, mv2), entry(:c14, mv14)]
           )
         end}
      ]

      for {_kind, builder} <- scenarios do
        {st, labels} = builder.()
        blast_oid = oid_for(st, labels, :blast)

        {:awaiting_input, :alice, %Prompt{kind: :choose_x}, choose_st, _} =
          Engine.handle_action(st, :alice, {:cast_spell, blast_oid, %{using: :normal}})

        # Default window 0..12 finds only 2, but upper_bound is 14 > 12 so 2 is NOT unique.
        assert {:ok, b12} = LegalActions.choice_bounds(choose_st, :alice)
        assert b12.kind == :choose_x
        assert b12.stage == :commit
        assert b12.sources == :all_sources
        assert b12.examined_min == 0
        assert b12.examined_max == 12
        assert b12.reachable_values == [2]
        assert b12.unknown_values == []
        assert b12.highest_witnessed == 2
        assert b12.exact_max? == false
        assert b12.exact_max == nil
        assert b12.proven_unique? == false
        assert b12.unique_value == nil
        assert b12.proven_impossible? == false
        assert b12.unexamined_above? == true
        assert b12.complete? == false
        assert b12.upper_bound == 14
        assert b12.upper_bound_proof == :payment_bound

        # Probing through 13 witnesses 13 as :unreachable, yet STILL cannot prove 2 is unique.
        assert {:ok, b13} = LegalActions.choice_bounds(choose_st, :alice, max: 13)
        assert b13.verdicts[13] == :unreachable
        assert b13.reachable_values == [2]
        assert b13.unexamined_above? == true
        assert b13.proven_unique? == false
        assert b13.exact_max? == false
        assert b13.exact_max == nil

        # Widening to 14 finds both 2 and 14 and closes the range soundly at 14.
        assert {:ok, b14} = LegalActions.choice_bounds(choose_st, :alice, max: 14)
        assert b14.reachable_values == [2, 14]
        assert b14.verdicts[13] == :unreachable
        assert b14.verdicts[14] == :reachable
        assert b14.unexamined_above? == false
        assert b14.complete? == true
        assert b14.highest_witnessed == 14
        assert b14.exact_max? == true
        assert b14.exact_max == 14
        assert b14.proven_unique? == false
        assert b14.unique_value == nil
        assert b14.proven_impossible? == false
      end
    end

    test "just 14: distinguishes empty partial search (14 mana, window 0..12) from proven impossibility (4 mana) and forced singleton (window 0..14)" do
      mv14 = creature_with_mv("Fourteen Drop", 14)
      mountain = basic_land("Mountain", "Mountain")

      # 1a. 14 floating mana, default window 0..12 -> empty partial search (NOT impossible!)
      {st_pool14, l_pool14} =
        setup_game(
          [hand: [entry(:blast, exact_mv_blast())]],
          battlefield: [entry(:c14, mv14)]
        )

      st_pool14 = add_pool(st_pool14, :alice, :R, 14)

      {:awaiting_input, :alice, %Prompt{kind: :choose_x}, choose_pool14, _} =
        Engine.handle_action(
          st_pool14,
          :alice,
          {:cast_spell, oid_for(st_pool14, l_pool14, :blast), %{using: :normal}}
        )

      assert {:ok, empty_partial} = LegalActions.choice_bounds(choose_pool14, :alice)
      assert empty_partial.reachable_values == []
      assert empty_partial.unknown_values == []
      assert empty_partial.unreachable_values == Enum.to_list(0..12)
      assert empty_partial.highest_witnessed == nil
      assert empty_partial.exact_max? == false
      assert empty_partial.exact_max == nil
      assert empty_partial.proven_unique? == false
      assert empty_partial.unexamined_above? == true
      assert empty_partial.complete? == false
      assert empty_partial.proven_impossible? == false
      assert empty_partial.upper_bound == 14
      assert empty_partial.upper_bound_proof == :payment_bound

      # 1b. Same with 14 battlefield Mountains (none of 0..12 reaches :pay_mana) -> empty partial search!
      {st_lands14, l_lands14} =
        setup_game(
          [
            hand: [entry(:blast, exact_mv_blast())],
            battlefield: List.duplicate(%{card_def: mountain}, 14)
          ],
          battlefield: [entry(:c14, mv14)]
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_x}, choose_lands14, _} =
        Engine.handle_action(
          st_lands14,
          :alice,
          {:cast_spell, oid_for(st_lands14, l_lands14, :blast), %{using: :normal}}
        )

      assert {:ok, empty_partial_lands} = LegalActions.choice_bounds(choose_lands14, :alice)
      assert empty_partial_lands.reachable_values == []
      assert empty_partial_lands.unexamined_above? == true
      assert empty_partial_lands.proven_impossible? == false
      assert empty_partial_lands.upper_bound == 14

      # 2. Widening 14-mana case to 0..14 -> genuinely forced singleton 14!
      assert {:ok, forced14} = LegalActions.choice_bounds(choose_lands14, :alice, max: 14)
      assert forced14.reachable_values == [14]
      assert forced14.unexamined_above? == false
      assert forced14.complete? == true
      assert forced14.highest_witnessed == 14
      assert forced14.exact_max? == true
      assert forced14.exact_max == 14
      assert forced14.proven_unique? == true
      assert forced14.unique_value == 14
      assert forced14.proven_impossible? == false

      # 3. Only 4 mana (both pool-only and 4 Mountains) with only MV 14 creature -> PROVEN IMPOSSIBLE!
      for {st4, l4} <- [
            (
              {s, l} =
                setup_game(
                  [hand: [entry(:blast, exact_mv_blast())]],
                  battlefield: [entry(:c14, mv14)]
                )

              {add_pool(s, :alice, :R, 4), l}
            ),
            setup_game(
              [
                hand: [entry(:blast, exact_mv_blast())],
                battlefield: List.duplicate(%{card_def: mountain}, 4)
              ],
              battlefield: [entry(:c14, mv14)]
            )
          ] do
        {:awaiting_input, :alice, %Prompt{kind: :choose_x}, choose4, _} =
          Engine.handle_action(
            st4,
            :alice,
            {:cast_spell, oid_for(st4, l4, :blast), %{using: :normal}}
          )

        assert {:ok, impossible} = LegalActions.choice_bounds(choose4, :alice)
        assert impossible.reachable_values == []
        assert impossible.unknown_values == []
        assert impossible.upper_bound == 4
        assert impossible.upper_bound_proof == :payment_bound
        assert impossible.unexamined_above? == false
        assert impossible.complete? == true
        assert impossible.proven_impossible? == true
        assert impossible.proven_unique? == false
        assert impossible.exact_max? == false
      end
    end

    test "genuinely forced singletons: capped by payment capacity (targets 2 & 14 with 4 mana) and by explicit prompt bound (CR 107.3b max: 0)" do
      mv2 = creature_with_mv("Two Drop", 2)
      mv14 = creature_with_mv("Fourteen Drop", 14)
      mountain = basic_land("Mountain", "Mountain")

      # 1. Targets 2 & 14 with only 4 Mountains -> payment_bound = 4 <= 12 closes range, forcing 2!
      {st, labels} =
        setup_game(
          [
            hand: [entry(:blast, exact_mv_blast())],
            battlefield: List.duplicate(%{card_def: mountain}, 4)
          ],
          battlefield: [entry(:c2, mv2), entry(:c14, mv14)]
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_x}, choose_st, _} =
        Engine.handle_action(
          st,
          :alice,
          {:cast_spell, oid_for(st, labels, :blast), %{using: :normal}}
        )

      assert {:ok, forced2} = LegalActions.choice_bounds(choose_st, :alice)
      assert forced2.reachable_values == [2]
      assert forced2.upper_bound == 4
      assert forced2.upper_bound_proof == :payment_bound
      assert forced2.unexamined_above? == false
      assert forced2.complete? == true
      assert forced2.exact_max? == true
      assert forced2.exact_max == 2
      assert forced2.proven_unique? == true
      assert forced2.unique_value == 2
      assert forced2.proven_impossible? == false

      # 2. Explicit finite prompt bound max: 0 (CR 107.3b: casting without paying mana cost)
      free_enabler =
        card("Free Caster",
          types: [:enchantment],
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :static,
              filter: {:player, :you},
              modifications: [
                {:rule, {:alt_cost_permission, %{from: :hand, kind: :without_paying}}}
              ]
            }
          ]
        )

      {free_st, free_labels} =
        setup_game(
          hand: [entry(:xgain, x_gain_spell())],
          battlefield: [entry(:enabler, free_enabler), entry(:m, mountain)]
        )

      xgain_oid = oid_for(free_st, free_labels, :xgain)

      {:awaiting_input, :alice, %Prompt{kind: :choose_x, options: %{max: 0}}, free_choose, _} =
        Engine.handle_action(
          free_st,
          :alice,
          {:cast_spell, xgain_oid, %{using: :without_paying}}
        )

      assert {:ok, forced0} = LegalActions.choice_bounds(free_choose, :alice)
      assert forced0.prompt_min == 0
      assert forced0.prompt_max == 0
      assert forced0.window_max == 0
      assert forced0.examined_min == 0
      assert forced0.examined_max == 0
      assert forced0.reachable_values == [0]
      assert forced0.upper_bound == 0
      assert forced0.upper_bound_proof == :prompt_bound
      assert forced0.unexamined_above? == false
      assert forced0.complete? == true
      assert forced0.proven_unique? == true
      assert forced0.unique_value == 0
      assert forced0.exact_max? == true
      assert forced0.exact_max == 0
    end

    test "exhausted finite prompt: finite max with no legal values and empty finite range (min > max)" do
      mv2 = creature_with_mv("Two Drop", 2)

      {st, labels} =
        setup_game(
          [hand: [entry(:blast, exact_mv_blast())]],
          battlefield: [entry(:c2, mv2)]
        )

      st = add_pool(st, :alice, :R, 10)

      {:awaiting_input, :alice, %Prompt{kind: :choose_x} = prompt, choose_st, _} =
        Engine.handle_action(
          st,
          :alice,
          {:cast_spell, oid_for(st, labels, :blast), %{using: :normal}}
        )

      # 1. Finite prompt bounded at max: 1 when only MV 2 creature exists -> proven impossible!
      {mod, fun, ctx} = prompt.continuation

      bounded_prompt = %{
        prompt
        | options: Map.put(prompt.options, :max, 1),
          continuation: {mod, fun, Map.put(ctx, :max, 1)}
      }

      bounded_st = %{choose_st | pending_prompt: bounded_prompt}

      assert {:ok, exhausted} = LegalActions.choice_bounds(bounded_st, :alice)
      assert exhausted.prompt_min == 0
      assert exhausted.prompt_max == 1
      assert exhausted.examined_min == 0
      assert exhausted.examined_max == 1
      assert exhausted.reachable_values == []
      assert exhausted.unreachable_values == [0, 1]
      assert exhausted.unknown_values == []
      assert exhausted.upper_bound == 1
      assert exhausted.upper_bound_proof == :prompt_bound
      assert exhausted.unexamined_above? == false
      assert exhausted.complete? == true
      assert exhausted.proven_impossible? == true
      assert exhausted.proven_unique? == false
      assert exhausted.exact_max? == false

      # 2. Empty finite prompt range (prompt_min: 2, prompt_max: 1) -> zero work, proven impossible!
      empty_range_prompt = %{
        prompt
        | options: Map.merge(prompt.options, %{min: 2, max: 1}),
          continuation: {mod, fun, Map.put(ctx, :max, 1)}
      }

      empty_range_st = %{choose_st | pending_prompt: empty_range_prompt}

      assert {:ok, empty_res} = LegalActions.choice_bounds(empty_range_st, :alice)
      assert empty_res.prompt_min == 2
      assert empty_res.prompt_max == 1
      assert empty_res.window_max == nil
      assert empty_res.examined_min == nil
      assert empty_res.examined_max == nil
      assert empty_res.verdicts == %{}
      assert empty_res.reachable_values == []
      assert empty_res.upper_bound == 1
      assert empty_res.upper_bound_proof == :prompt_bound
      assert empty_res.unexamined_below? == false
      assert empty_res.unexamined_above? == false
      assert empty_res.complete? == true
      assert empty_res.proven_impossible? == true
      assert empty_res.work_used == 0
    end
  end

  # ============================================================================
  # 2. Input validation & failure reasons
  # ============================================================================

  describe "validation of actor, active prompt, bounds, options, and budget" do
    test "rejects finished games, invalid actors, missing/foreign/unsupported prompts, and invalid options or bounds" do
      {st, labels} =
        setup_game(
          hand: [entry(:x, x_blaze_spell()), entry(:sq, squad_creature())],
          battlefield: [entry(:m, basic_land("Mountain", "Mountain"))]
        )

      # No pending prompt
      assert {:error, :no_pending_prompt} == LegalActions.choice_bounds(st, :alice)

      # Finished game
      assert {:error, :game_finished} ==
               LegalActions.choice_bounds(%{st | status: :finished}, :alice)

      # Unknown player & lost player
      assert {:error, {:unknown_player, :nobody}} == LegalActions.choice_bounds(st, :nobody)

      assert {:error, :player_lost} ==
               LegalActions.choice_bounds(put_in(st.players.alice.lost?, true), :alice)

      # Unsupported prompt kind (:pay_mana)
      {:awaiting_input, :alice, %Prompt{kind: :choose_x} = x_prompt, choose_st, _} =
        Engine.handle_action(
          st,
          :alice,
          {:cast_spell, oid_for(st, labels, :x), %{using: :normal}}
        )

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, pay_st, _} =
        Engine.handle_action(choose_st, :alice, {:respond, 0})

      assert {:error, :unsupported_prompt_kind} == LegalActions.choice_bounds(pay_st, :alice)

      # Unsupported prompt kind (:pay_optional_cost)
      {:awaiting_input, :alice, %Prompt{kind: :pay_optional_cost}, opt_st, _} =
        VM.run(
          st,
          {:may_pay_cost, :controller, [{:mana, %{X: 1}}],
           %{if_paid: {:change_life, :gain, :controller, 1}, if_not_paid: nil}},
          %{controller_id: :alice, source_object_id: nil}
        )

      assert {:error, :unsupported_prompt_kind} == LegalActions.choice_bounds(opt_st, :alice)

      # Wrong prompt player
      assert {:error, :wrong_prompt_player} == LegalActions.choice_bounds(choose_st, :bob)

      # prompt_id validation
      assert {:error, :prompt_id_mismatch} ==
               LegalActions.choice_bounds(choose_st, :alice, prompt_id: x_prompt.id + 99)

      assert {:error, :invalid_prompt_id} ==
               LegalActions.choice_bounds(choose_st, :alice, prompt_id: 0)

      assert {:ok, matched} =
               LegalActions.choice_bounds(choose_st, :alice, prompt_id: x_prompt.id)

      assert matched.prompt_id == x_prompt.id

      # Options validation
      assert {:error, :invalid_options} == LegalActions.choice_bounds(choose_st, :alice, :bad)

      assert {:error, {:unknown_option, :menu_limit}} ==
               LegalActions.choice_bounds(choose_st, :alice, menu_limit: 12)

      # Bounds validation
      assert {:error, :invalid_bounds} == LegalActions.choice_bounds(choose_st, :alice, min: -1)
      assert {:error, :invalid_bounds} == LegalActions.choice_bounds(choose_st, :alice, max: -1)

      assert {:error, :invalid_bounds} ==
               LegalActions.choice_bounds(choose_st, :alice, min: 5, max: 3)

      assert {:error, :invalid_bounds} ==
               LegalActions.choice_bounds(choose_st, :alice, min: "0")

      assert {:error, :invalid_bounds} ==
               LegalActions.choice_bounds(choose_st, :alice, max: :infinity)

      # Source policy & budget validation
      assert {:error, :invalid_source_policy} ==
               LegalActions.choice_bounds(choose_st, :alice, sources: :manual)

      assert {:error, :invalid_budget} ==
               LegalActions.choice_bounds(choose_st, :alice, budget: 0)

      assert {:error, :invalid_budget} ==
               LegalActions.choice_bounds(choose_st, :alice, budget: -4)

      assert {:error, :invalid_budget} ==
               LegalActions.choice_bounds(choose_st, :alice, budget: :infinite)
    end
  end

  # ============================================================================
  # 3. Bounded work, sub-windows, dynamic/unsupported uncertainty preservation
  # ============================================================================

  describe "bounded work, partial sub-windows, and uncertainty preservation" do
    test "sub-window min > prompt_min can prove exact_max while keeping proven_unique? false" do
      mv2 = creature_with_mv("Two Drop", 2)
      mv14 = creature_with_mv("Fourteen Drop", 14)

      {st, labels} =
        setup_game(
          [hand: [entry(:blast, exact_mv_blast())]],
          battlefield: [entry(:c2, mv2), entry(:c14, mv14)]
        )

      st = add_pool(st, :alice, :R, 14)

      {:awaiting_input, :alice, %Prompt{kind: :choose_x}, choose_st, _} =
        Engine.handle_action(
          st,
          :alice,
          {:cast_spell, oid_for(st, labels, :blast), %{using: :normal}}
        )

      assert {:ok, sub} = LegalActions.choice_bounds(choose_st, :alice, min: 5, max: 14)
      assert sub.examined_min == 5
      assert sub.examined_max == 14
      assert sub.reachable_values == [14]
      assert sub.unexamined_below? == true
      assert sub.unexamined_above? == false
      assert sub.exact_max? == true
      assert sub.exact_max == 14
      assert sub.complete? == false
      assert sub.proven_unique? == false
      assert sub.unique_value == nil
    end

    test "tight budget stops early, bounds work strictly, and never claims exact_max or uniqueness" do
      {st, labels} = setup_game(hand: [entry(:x, x_gain_spell())])
      st = add_pool(st, :alice, :R, 10)

      {:awaiting_input, :alice, %Prompt{kind: :choose_x}, choose_st, _} =
        Engine.handle_action(
          st,
          :alice,
          {:cast_spell, oid_for(st, labels, :x), %{using: :normal}}
        )

      assert {:ok, b} = LegalActions.choice_bounds(choose_st, :alice, budget: 3)
      assert b.budget_exhausted? == true
      assert b.work_used <= 3
      assert b.examined_max < 10
      assert b.unexamined_above? == true
      assert b.exact_max? == false
      assert b.exact_max == nil
      assert b.proven_unique? == false
      assert b.proven_impossible? == false
      assert b.complete? == false
    end

    test "dynamic-X self-reduction, non-mana X, and unknown continuations preserve uncertainty" do
      mountain = basic_land("Mountain", "Mountain")

      # 1. Dynamic self-reduction referencing :x
      dynamic_spell =
        x_gain_spell([
          %{
            id: {:line, 2},
            line: 2,
            kind: :cost_reduction,
            amount: :x
          }
        ])

      {dyn_st, dyn_labels} =
        setup_game(
          hand: [entry(:dyn, dynamic_spell)],
          battlefield: [entry(:m, mountain)]
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_x}, dyn_choose, _} =
        Engine.handle_action(
          dyn_st,
          :alice,
          {:cast_spell, oid_for(dyn_st, dyn_labels, :dyn), %{using: :normal}}
        )

      assert {:ok, dyn_bounds} = LegalActions.choice_bounds(dyn_choose, :alice)
      assert dyn_bounds.upper_bound == nil
      assert dyn_bounds.upper_bound_proof == :unproven
      assert dyn_bounds.unexamined_above? == true
      assert dyn_bounds.exact_max? == false
      assert dyn_bounds.complete? == false

      # 2. {X}{X}{R} multiplier proves tighter upper bound: 5 mana -> max X = 2
      xx_spell = x_blaze_spell(%{X: 2, R: 1}, name: "Double X Blaze")

      {xx_st, xx_labels} =
        setup_game(
          hand: [entry(:xx, xx_spell)],
          battlefield: List.duplicate(%{card_def: mountain}, 5)
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_x}, xx_choose, _} =
        Engine.handle_action(
          xx_st,
          :alice,
          {:cast_spell, oid_for(xx_st, xx_labels, :xx), %{using: :normal}}
        )

      assert {:ok, xx_bounds} = LegalActions.choice_bounds(xx_choose, :alice)
      assert xx_bounds.reachable_values == [0, 1, 2]
      assert xx_bounds.upper_bound == 2
      assert xx_bounds.upper_bound_proof == :payment_bound
      assert xx_bounds.unexamined_above? == false
      assert xx_bounds.exact_max? == true
      assert xx_bounds.exact_max == 2

      # 3. Non-mana X (x_mult == 0 in mana_cost) preserves uncertainty
      {plain_st, plain_labels} = setup_game(hand: [entry(:x, x_gain_spell())])

      {:awaiting_input, :alice, %Prompt{kind: :choose_x} = raw_p, plain_choose, _} =
        Engine.handle_action(
          plain_st,
          :alice,
          {:cast_spell, oid_for(plain_st, plain_labels, :x), %{using: :normal}}
        )

      {mod, fun, ctx} = raw_p.continuation
      zero_x_ctx = put_in(ctx.cast_ctx.base_cost, %{generic: 0})
      zero_x_st = put_in(plain_choose.pending_prompt.continuation, {mod, fun, zero_x_ctx})

      assert {:ok, zero_x_bounds} = LegalActions.choice_bounds(zero_x_st, :alice, max: 3)
      assert zero_x_bounds.reachable_values == [0, 1, 2, 3]
      assert zero_x_bounds.upper_bound == nil
      assert zero_x_bounds.upper_bound_proof == :unproven
      assert zero_x_bounds.unexamined_above? == true
      assert zero_x_bounds.exact_max? == false

      # 4. Unknown continuation preserves uncertainty
      unknown_cont_prompt = %{
        raw_p
        | continuation: {__MODULE__, :synthetic_accept_any_x, %{}}
      }

      unknown_cont_st = %{plain_choose | pending_prompt: unknown_cont_prompt}

      assert {:ok, unk_bounds} = LegalActions.choice_bounds(unknown_cont_st, :alice, max: 2)
      assert unk_bounds.reachable_values == [0, 1, 2]
      assert unk_bounds.upper_bound == nil
      assert unk_bounds.upper_bound_proof == :unproven
      assert unk_bounds.unexamined_above? == true
      assert unk_bounds.exact_max? == false
    end
  end

  @doc false
  def synthetic_accept_any_x(state, _prompt, _answer, _ctx) do
    {:ok, %{state | pending_prompt: nil}, []}
  end

  # ============================================================================
  # 4. Floating mana, multi-mana, discounts, optional/restricted, policies, squad
  # ============================================================================

  describe "mana mechanics, source policies, and squad" do
    test "floating mana (exact vs truncated vs restricted), multi-mana, external discount, and MV-gated discount" do
      mountain = basic_land("Mountain", "Mountain")

      # 1. Floating mana truncated at default window (20 floating {R}) vs exact (4 floating {R})
      {base_st, base_labels} = setup_game(hand: [entry(:x, x_gain_spell())])
      oid = oid_for(base_st, base_labels, :x)

      {:awaiting_input, :alice, %Prompt{kind: :choose_x}, big_choose, _} =
        Engine.handle_action(
          add_pool(base_st, :alice, :R, 20),
          :alice,
          {:cast_spell, oid, %{using: :normal}}
        )

      assert {:ok, big} = LegalActions.choice_bounds(big_choose, :alice)
      assert big.reachable_values == Enum.to_list(0..12)
      assert big.highest_witnessed == 12
      assert big.upper_bound == 20
      assert big.upper_bound_proof == :payment_bound
      assert big.unexamined_above? == true
      assert big.exact_max? == false
      assert big.exact_max == nil

      {:awaiting_input, :alice, %Prompt{kind: :choose_x}, small_choose, _} =
        Engine.handle_action(
          add_pool(base_st, :alice, :R, 4),
          :alice,
          {:cast_spell, oid, %{using: :normal}}
        )

      assert {:ok, small} = LegalActions.choice_bounds(small_choose, :alice)
      assert small.reachable_values == [0, 1, 2, 3, 4]
      assert small.upper_bound == 4
      assert small.unexamined_above? == false
      assert small.exact_max? == true
      assert small.exact_max == 4

      # 2. Restricted floating mana (1 {R} + 3 Angel-only {W}) on non-Angel X Blaze ({X}{R})
      {restr_st, restr_labels} = setup_game(hand: [entry(:x, x_blaze_spell())])

      restr_st =
        update_in(restr_st.players.alice.mana_pool, fn p ->
          p |> ManaPool.add(:R, 1) |> ManaPool.add_restricted(:W, {:subtype, "Angel"}, 3)
        end)

      {:awaiting_input, :alice, %Prompt{kind: :choose_x}, restr_choose, _} =
        Engine.handle_action(
          restr_st,
          :alice,
          {:cast_spell, oid_for(restr_st, restr_labels, :x), %{using: :normal}}
        )

      assert {:ok, restr} = LegalActions.choice_bounds(restr_choose, :alice)
      assert restr.reachable_values == [0]
      # Upper bound over total pool (4 - 1 = 3 <= 12) still closes the range cleanly!
      assert restr.upper_bound == 3
      assert restr.upper_bound_proof == :payment_bound
      assert restr.unexamined_above? == false
      assert restr.complete? == true
      assert restr.exact_max? == true
      assert restr.exact_max == 0
      assert restr.proven_unique? == true
      assert restr.unique_value == 0

      # 3. Multi-mana (Double Rock) + Mountain + Sorcery Discounter(1) -> X = 3 verified and closed!
      {multi_st, multi_labels} =
        setup_game(
          hand: [entry(:x, x_blaze_spell())],
          battlefield: [
            entry(:rock, double_rock()),
            entry(:m, mountain),
            entry(:disc, discounter("Sorcery Discounter", {:type, :sorcery}, 1))
          ]
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_x}, multi_choose, _} =
        Engine.handle_action(
          multi_st,
          :alice,
          {:cast_spell, oid_for(multi_st, multi_labels, :x), %{using: :normal}}
        )

      assert {:ok, multi} = LegalActions.choice_bounds(multi_choose, :alice)
      assert multi.reachable_values == [0, 1, 2, 3]
      assert multi.unknown_values == []
      assert multi.upper_bound == 3
      assert multi.upper_bound_proof == :payment_bound
      assert multi.unexamined_above? == false
      assert multi.complete? == true
      assert multi.exact_max? == true
      assert multi.exact_max == 3

      # 4. MV-gated external discount ("Spells with MV >= 10 cost {4} less"):
      # With only 10 Mountains and targets at MV 2 & 14, X = 14 IS payable ({14} - {4} = {10})!
      # Default window 0..12 MUST NOT falsely close at 10!
      mv_disc = discounter("Big Spell Discounter", {:mana_value_cmp, :gte, 10}, 4)

      {mv_st, mv_labels} =
        setup_game(
          [
            hand: [entry(:blast, exact_mv_blast())],
            battlefield: [entry(:disc, mv_disc) | List.duplicate(%{card_def: mountain}, 10)]
          ],
          battlefield: [
            entry(:c2, creature_with_mv("Two Drop", 2)),
            entry(:c14, creature_with_mv("Fourteen Drop", 14))
          ]
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_x}, mv_choose, _} =
        Engine.handle_action(
          mv_st,
          :alice,
          {:cast_spell, oid_for(mv_st, mv_labels, :blast), %{using: :normal}}
        )

      assert {:ok, mv12} = LegalActions.choice_bounds(mv_choose, :alice)
      assert mv12.reachable_values == [2]
      assert mv12.upper_bound == 14
      assert mv12.upper_bound_proof == :payment_bound
      assert mv12.unexamined_above? == true
      assert mv12.proven_unique? == false
      assert mv12.exact_max? == false

      assert {:ok, mv14} = LegalActions.choice_bounds(mv_choose, :alice, max: 14)
      assert mv14.reachable_values == [2, 14]
      assert mv14.unexamined_above? == false
      assert mv14.exact_max? == true
      assert mv14.exact_max == 14
    end

    test "optional/unsure sources (Optional Well) and restricted sources (Angel Fountain)" do
      mountain = basic_land("Mountain", "Mountain")

      # 1. Optional Well alone on X Gain ({X}) -> 0 reachable, 1..12 unknown, unproven upper bound
      {well_st, well_labels} =
        setup_game(
          hand: [entry(:x, x_gain_spell())],
          battlefield: [entry(:well, optional_well())]
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_x}, well_choose, _} =
        Engine.handle_action(
          well_st,
          :alice,
          {:cast_spell, oid_for(well_st, well_labels, :x), %{using: :normal}}
        )

      for policy <- [:all_sources, :auto, :lands_only] do
        assert {:ok, wb} = LegalActions.choice_bounds(well_choose, :alice, sources: policy)
        assert wb.reachable_values == [0]
        assert wb.verdicts[0] == :reachable
        assert wb.verdicts[1] == {:unknown, :set_aside_sources}
        assert wb.verdicts[5] == {:unknown, :set_aside_sources}
        assert wb.unknown_values == Enum.to_list(1..12)
        assert wb.unknown_reasons == [:set_aside_sources]
        assert wb.upper_bound == nil
        assert wb.upper_bound_proof == :unproven
        assert wb.unexamined_above? == true
        assert wb.highest_witnessed == 0
        assert wb.exact_max? == false
        assert wb.exact_max == nil
        assert wb.proven_unique? == false
        assert wb.proven_impossible? == false
      end

      # 2. Double Rock + Optional Well -> 0, 1, 2 reachable, 3..12 unknown, exact_max?: false
      {mix_st, mix_labels} =
        setup_game(
          hand: [entry(:x, x_gain_spell())],
          battlefield: [entry(:rock, double_rock()), entry(:well, optional_well())]
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_x}, mix_choose, _} =
        Engine.handle_action(
          mix_st,
          :alice,
          {:cast_spell, oid_for(mix_st, mix_labels, :x), %{using: :normal}}
        )

      assert {:ok, mb} = LegalActions.choice_bounds(mix_choose, :alice)
      assert mb.reachable_values == [0, 1, 2]
      assert mb.unknown_values == Enum.to_list(3..12)
      assert mb.highest_witnessed == 2
      assert mb.exact_max? == false
      assert mb.unexamined_above? == true

      # 3. Angel Fountain (restricted to Angel spells) on non-Angel X Blaze vs Angel X creature
      angel_x =
        card("X Angel",
          types: [:creature],
          subtypes: ["Angel"],
          mana_cost: %{X: 1, R: 1},
          colors: [:red],
          power: 2,
          toughness: 2
        )

      {ang_st, ang_labels} =
        setup_game(
          hand: [entry(:blaze, x_blaze_spell()), entry(:angel, angel_x)],
          battlefield: [entry(:m, mountain), entry(:fountain, angel_fountain())]
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_x}, blaze_choose, _} =
        Engine.handle_action(
          ang_st,
          :alice,
          {:cast_spell, oid_for(ang_st, ang_labels, :blaze), %{using: :normal}}
        )

      assert {:ok, blaze_b} = LegalActions.choice_bounds(blaze_choose, :alice)
      assert blaze_b.reachable_values == [0]
      assert blaze_b.verdicts[1] == :unreachable
      assert blaze_b.unexamined_above? == false
      assert blaze_b.exact_max? == true
      assert blaze_b.exact_max == 0
      assert blaze_b.proven_unique? == true
      assert blaze_b.unique_value == 0

      {:awaiting_input, :alice, %Prompt{kind: :choose_x}, angel_choose, _} =
        Engine.handle_action(
          ang_st,
          :alice,
          {:cast_spell, oid_for(ang_st, ang_labels, :angel), %{using: :normal}}
        )

      assert {:ok, angel_b} = LegalActions.choice_bounds(angel_choose, :alice)
      assert angel_b.reachable_values == [0, 1]
      assert angel_b.unexamined_above? == false
      assert angel_b.exact_max? == true
      assert angel_b.exact_max == 1
    end

    test "both source policies (:all_sources vs :auto and :lands_only) on Synthetic Tomb, dual painland, Double Rock, and convoke" do
      mountain = basic_land("Mountain", "Mountain")
      forest = basic_land("Forest", "Forest")
      bear = creature_with_mv("Bear", 2)

      # 1. Mountain + Synthetic Tomb on X Blaze ({X}{R})
      {tomb_st, tomb_labels} =
        setup_game(
          hand: [entry(:x, x_blaze_spell())],
          battlefield: [entry(:m, mountain), entry(:tomb, synthetic_tomb())]
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_x}, tomb_choose, _} =
        Engine.handle_action(
          tomb_st,
          :alice,
          {:cast_spell, oid_for(tomb_st, tomb_labels, :x), %{using: :normal}}
        )

      assert {:ok, tomb_all} =
               LegalActions.choice_bounds(tomb_choose, :alice, sources: :all_sources)

      assert tomb_all.sources == :all_sources
      assert tomb_all.reachable_values == [0, 1, 2]
      assert tomb_all.unexamined_above? == false
      assert tomb_all.exact_max? == true
      assert tomb_all.exact_max == 2

      assert {:ok, tomb_auto} = LegalActions.choice_bounds(tomb_choose, :alice, sources: :auto)
      assert tomb_auto.sources == :auto
      assert tomb_auto.reachable_values == [0]
      assert tomb_auto.verdicts[1] == :unreachable
      assert tomb_auto.unexamined_above? == false
      assert tomb_auto.exact_max? == true
      assert tomb_auto.exact_max == 0
      assert tomb_auto.proven_unique? == true
      assert tomb_auto.unique_value == 0

      # 2. Dual-ability painland alone on X Blaze ({X}{R}):
      # :all_sources -> proven_unique 0 (pays 1 damage for {R}); :auto -> proven_impossible!
      {pain_st, pain_labels} =
        setup_game(
          hand: [entry(:x, x_blaze_spell())],
          battlefield: [entry(:pain, dual_painland())]
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_x}, pain_choose, _} =
        Engine.handle_action(
          pain_st,
          :alice,
          {:cast_spell, oid_for(pain_st, pain_labels, :x), %{using: :normal}}
        )

      assert {:ok, pain_all} =
               LegalActions.choice_bounds(pain_choose, :alice, sources: :all_sources)

      assert pain_all.reachable_values == [0]
      assert pain_all.proven_unique? == true
      assert pain_all.unique_value == 0

      assert {:ok, pain_auto} = LegalActions.choice_bounds(pain_choose, :alice, sources: :auto)
      assert pain_auto.reachable_values == []
      assert pain_auto.unexamined_above? == false
      assert pain_auto.proven_impossible? == true

      # 3. Double Rock + Mountain: :auto allows [0, 1, 2], :lands_only allows [0]
      {rock_st, rock_labels} =
        setup_game(
          hand: [entry(:x, x_blaze_spell())],
          battlefield: [entry(:m, mountain), entry(:rock, double_rock())]
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_x}, rock_choose, _} =
        Engine.handle_action(
          rock_st,
          :alice,
          {:cast_spell, oid_for(rock_st, rock_labels, :x), %{using: :normal}}
        )

      assert {:ok, rock_auto} = LegalActions.choice_bounds(rock_choose, :alice, sources: :auto)
      assert rock_auto.reachable_values == [0, 1, 2]
      assert rock_auto.exact_max == 2

      assert {:ok, rock_lands} =
               LegalActions.choice_bounds(rock_choose, :alice, sources: :lands_only)

      assert rock_lands.reachable_values == [0]
      assert rock_lands.exact_max == 0
      assert rock_lands.proven_unique? == true

      # 4. Convoke X spell ({X}{G}) with 1 Forest + 14 untapped creatures:
      # :all_sources stays OPEN on default 0..12 (convoke reaches 14!), :auto closes at [0]!
      {conv_st, conv_labels} =
        setup_game(
          hand: [entry(:conv, convoke_x_spell())],
          battlefield: [entry(:f, forest) | List.duplicate(%{card_def: bear}, 14)]
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_x}, conv_choose, _} =
        Engine.handle_action(
          conv_st,
          :alice,
          {:cast_spell, oid_for(conv_st, conv_labels, :conv), %{using: :normal}}
        )

      assert {:ok, conv_all} =
               LegalActions.choice_bounds(conv_choose, :alice, sources: :all_sources)

      assert conv_all.reachable_values == Enum.to_list(0..12)
      assert conv_all.unexamined_above? == true
      assert conv_all.exact_max? == false

      assert {:ok, conv_auto} = LegalActions.choice_bounds(conv_choose, :alice, sources: :auto)
      assert conv_auto.reachable_values == [0]
      assert conv_auto.unexamined_above? == false
      assert conv_auto.exact_max == 0
      assert conv_auto.proven_unique? == true
    end

    test "choose_squad covers multi-mana, discounts, restricted, Optional Well, source policies, truncation, and squad+X" do
      mountain = basic_land("Mountain", "Mountain")

      # 1. Double Rock + Mountain -> Squad [0, 1], closed exact max 1
      {st_multi, l_multi} =
        setup_game(
          hand: [entry(:sq, squad_creature())],
          battlefield: [entry(:rock, double_rock()), entry(:m, mountain)]
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_squad}, sq_multi, _} =
        Engine.handle_action(
          st_multi,
          :alice,
          {:cast_spell, oid_for(st_multi, l_multi, :sq), %{using: :normal}}
        )

      assert {:ok, b_multi} = LegalActions.choice_bounds(sq_multi, :alice)
      assert b_multi.kind == :choose_squad
      assert b_multi.examined_min == 0
      assert b_multi.examined_max == 8
      assert b_multi.reachable_values == [0, 1]
      assert b_multi.upper_bound == 1
      assert b_multi.upper_bound_proof == :payment_bound
      assert b_multi.unexamined_above? == false
      assert b_multi.exact_max? == true
      assert b_multi.exact_max == 1

      # 2. Creature discount + Double Rock + Mountain -> Squad [0, 1, 2], closed exact max 2
      {st_disc, l_disc} =
        setup_game(
          hand: [entry(:sq, squad_creature())],
          battlefield: [
            entry(:rock, double_rock()),
            entry(:m, mountain),
            entry(:disc, discounter("Creature Discounter", {:type, :creature}, 1))
          ]
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_squad}, sq_disc, _} =
        Engine.handle_action(
          st_disc,
          :alice,
          {:cast_spell, oid_for(st_disc, l_disc, :sq), %{using: :normal}}
        )

      assert {:ok, b_disc} = LegalActions.choice_bounds(sq_disc, :alice)
      assert b_disc.reachable_values == [0, 1, 2]
      assert b_disc.unexamined_above? == false
      assert b_disc.exact_max? == true
      assert b_disc.exact_max == 2

      # 3. Restricted Angel Fountain + 2 Mountains -> Squad [0] proven unique
      {st_restr, l_restr} =
        setup_game(
          hand: [entry(:sq, squad_creature())],
          battlefield: [
            entry(:m1, mountain),
            entry(:m2, mountain),
            entry(:fountain, angel_fountain())
          ]
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_squad}, sq_restr, _} =
        Engine.handle_action(
          st_restr,
          :alice,
          {:cast_spell, oid_for(st_restr, l_restr, :sq), %{using: :normal}}
        )

      assert {:ok, b_restr} = LegalActions.choice_bounds(sq_restr, :alice)
      assert b_restr.reachable_values == [0]
      assert b_restr.verdicts[1] == :unreachable
      assert b_restr.unexamined_above? == false
      assert b_restr.proven_unique? == true
      assert b_restr.unique_value == 0

      # 4. Optional Well + 2 Mountains -> Squad 0 reachable, 1..8 unknown, unproven upper bound
      {st_well, l_well} =
        setup_game(
          hand: [entry(:sq, squad_creature())],
          battlefield: [
            entry(:m1, mountain),
            entry(:m2, mountain),
            entry(:well, optional_well())
          ]
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_squad}, sq_well, _} =
        Engine.handle_action(
          st_well,
          :alice,
          {:cast_spell, oid_for(st_well, l_well, :sq), %{using: :normal}}
        )

      assert {:ok, b_well} = LegalActions.choice_bounds(sq_well, :alice)
      assert b_well.reachable_values == [0]
      assert b_well.unknown_values == Enum.to_list(1..8)
      assert b_well.upper_bound_proof == :unproven
      assert b_well.unexamined_above? == true
      assert b_well.proven_unique? == false

      # 5. Synthetic Tomb + 2 Mountains: :all_sources -> [0, 1, 2], :auto -> [0] (proven unique)
      {st_tomb, l_tomb} =
        setup_game(
          hand: [entry(:sq, squad_creature())],
          battlefield: [
            entry(:m1, mountain),
            entry(:m2, mountain),
            entry(:tomb, synthetic_tomb())
          ]
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_squad}, sq_tomb, _} =
        Engine.handle_action(
          st_tomb,
          :alice,
          {:cast_spell, oid_for(st_tomb, l_tomb, :sq), %{using: :normal}}
        )

      assert {:ok, sq_all} = LegalActions.choice_bounds(sq_tomb, :alice, sources: :all_sources)
      assert sq_all.reachable_values == [0, 1, 2]
      assert sq_all.exact_max == 2
      assert sq_all.unexamined_above? == false

      assert {:ok, sq_auto} = LegalActions.choice_bounds(sq_tomb, :alice, sources: :auto)
      assert sq_auto.reachable_values == [0]
      assert sq_auto.proven_unique? == true
      assert sq_auto.unique_value == 0

      # 6. Large mana (12 Mountains) truncated on default 0..8 squad window
      {st_big, l_big} =
        setup_game(
          hand: [entry(:sq, squad_creature())],
          battlefield: List.duplicate(%{card_def: mountain}, 12)
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_squad}, sq_big, _} =
        Engine.handle_action(
          st_big,
          :alice,
          {:cast_spell, oid_for(st_big, l_big, :sq), %{using: :normal}}
        )

      assert {:ok, b_big} = LegalActions.choice_bounds(sq_big, :alice)
      assert b_big.reachable_values == Enum.to_list(0..8)
      assert b_big.upper_bound == 10
      assert b_big.unexamined_above? == true
      assert b_big.exact_max? == false

      # 7. Combined Squad + X creature ({X}{R}, squad {1}) with 4 Mountains -> Squad [0..3], then X
      sq_x = squad_creature(name: "Squad X Creature", mana_cost: %{X: 1, R: 1})

      {st_sqx, l_sqx} =
        setup_game(
          hand: [entry(:sqx, sq_x)],
          battlefield: List.duplicate(%{card_def: mountain}, 4)
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_squad}, sqx_squad, _} =
        Engine.handle_action(
          st_sqx,
          :alice,
          {:cast_spell, oid_for(st_sqx, l_sqx, :sqx), %{using: :normal}}
        )

      assert {:ok, b_sqx_squad} = LegalActions.choice_bounds(sqx_squad, :alice)
      assert b_sqx_squad.reachable_values == [0, 1, 2, 3]
      assert b_sqx_squad.exact_max == 3
      assert b_sqx_squad.unexamined_above? == false

      {:awaiting_input, :alice, %Prompt{kind: :choose_x}, sqx_x, _} =
        Engine.handle_action(sqx_squad, :alice, {:respond, 2})

      assert {:ok, b_sqx_x} = LegalActions.choice_bounds(sqx_x, :alice)
      assert b_sqx_x.reachable_values == [0, 1]
      assert b_sqx_x.exact_max == 1
      assert b_sqx_x.unexamined_above? == false
    end

    test "non-spell choose_x prompts: activated ability, nested mana ability, suspend, and turn_face_up" do
      mountain = basic_land("Mountain", "Mountain")

      # 1. Activated ability :choose_x
      x_artifact =
        card("X Machine",
          types: [:artifact],
          mana_cost: %{generic: 2},
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :activated,
              source_zones: [:battlefield],
              cost: [{:mana, %{X: 1, R: 1}}],
              effect: {:change_life, :gain, :controller, 1}
            }
          ]
        )

      {act_st, act_labels} =
        setup_game(
          battlefield: [
            entry(:mach, x_artifact),
            entry(:rock, double_rock()),
            entry(:m, mountain)
          ]
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_x}, act_choose, _} =
        Engine.handle_action(
          act_st,
          :alice,
          {:activate_ability, oid_for(act_st, act_labels, :mach), {:line, 1}}
        )

      assert {:ok, act_b} = LegalActions.choice_bounds(act_choose, :alice)
      assert act_b.reachable_values == [0, 1, 2]
      assert act_b.upper_bound == 2
      assert act_b.unexamined_above? == false
      assert act_b.exact_max == 2

      # 2. Nested mana ability :choose_x inside an enclosing :pay_mana prompt!
      x_filter =
        card("X Prism",
          types: [:artifact],
          mana_cost: %{generic: 1},
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :activated,
              mana_ability?: true,
              source_zones: [:battlefield],
              cost: [{:mana, %{X: 1}}, :tap],
              effect: {:add_mana, :R, :x}
            }
          ]
        )

      big_red =
        card("Big Red",
          types: [:sorcery],
          mana_cost: %{R: 10},
          colors: [:red],
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :spell,
              effect: {:change_life, :gain, :controller, 1}
            }
          ]
        )

      {mana_st, mana_labels} =
        setup_game(
          hand: [entry(:big, big_red)],
          battlefield: [
            entry(:prism, x_filter),
            entry(:rock, double_rock())
          ]
        )

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, outer_pay, _} =
        Engine.handle_action(
          mana_st,
          :alice,
          {:cast_spell, oid_for(mana_st, mana_labels, :big), %{using: :normal}}
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_x}, nested_x, _} =
        Engine.handle_action(
          outer_pay,
          :alice,
          {:activate_mana_ability, oid_for(outer_pay, mana_labels, :prism), {:line, 1}}
        )

      # Even though Big Red ({R}*10) is unpayable in the outer prompt, completing the
      # nested mana ability cleanly for X = 0, 1, 2 returns to the outer :pay_mana prompt!
      assert {:ok, nested_b} = LegalActions.choice_bounds(nested_x, :alice)
      assert nested_b.reachable_values == [0, 1, 2]
      assert nested_b.upper_bound == 2
      assert nested_b.unexamined_above? == false
      assert nested_b.exact_max == 2

      # 3. Suspend special action :choose_x (prompt_min == 1)
      suspend_x =
        card("Suspend X",
          types: [:sorcery],
          mana_cost: %{generic: 5},
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :suspend,
              count: :x_nonzero,
              cost: %{X: 1, R: 1}
            },
            %{
              id: {:line, 2},
              line: 2,
              kind: :spell,
              effect: {:change_life, :gain, :controller, 1}
            }
          ]
        )

      {susp_st, susp_labels} =
        setup_game(
          hand: [entry(:susp, suspend_x)],
          battlefield: [entry(:rock, double_rock()), entry(:m, mountain)]
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_x, options: %{min: 1}}, susp_choose, _} =
        Engine.handle_action(
          susp_st,
          :alice,
          {:special_action, oid_for(susp_st, susp_labels, :susp), :suspend, %{}}
        )

      # min: 0 is below prompt_min: 1 -> :invalid_bounds
      assert {:error, :invalid_bounds} ==
               LegalActions.choice_bounds(susp_choose, :alice, min: 0)

      assert {:ok, susp_b} = LegalActions.choice_bounds(susp_choose, :alice)
      assert susp_b.prompt_min == 1
      assert susp_b.examined_min == 1
      assert susp_b.examined_max == 13
      assert susp_b.reachable_values == [1, 2]
      assert susp_b.upper_bound == 2
      assert susp_b.unexamined_above? == false
      assert susp_b.exact_max == 2

      # 4. Turn face up special action :choose_x (morph {X}{R})
      morph_x =
        card("Morph X",
          types: [:creature],
          mana_cost: %{generic: 2, R: 1},
          colors: [:red],
          power: 3,
          toughness: 3,
          abilities: [
            %{id: {:line, 1}, line: 1, kind: :morph, cost: [{:mana, %{X: 1, R: 1}}]}
          ]
        )

      {morph_st, morph_labels} =
        setup_game(
          battlefield: [
            entry(:m_card, morph_x, %{face_down?: true}),
            entry(:rock, double_rock()),
            entry(:m, mountain)
          ]
        )

      m_oid = oid_for(morph_st, morph_labels, :m_card)

      morph_st =
        update_in(morph_st.objects[m_oid], fn obj ->
          %{obj | face_down?: true, meta: %{obj.meta | face_down_kind: :morph}}
        end)

      {:awaiting_input, :alice, %Prompt{kind: :choose_x}, morph_choose, _} =
        Engine.handle_action(
          morph_st,
          :alice,
          {:special_action, m_oid, :turn_face_up, %{using: :morph}}
        )

      assert {:ok, morph_b} = LegalActions.choice_bounds(morph_choose, :alice)
      assert morph_b.reachable_values == [0, 1, 2]
      assert morph_b.upper_bound == 2
      assert morph_b.unexamined_above? == false
      assert morph_b.exact_max == 2
    end

    test "adversarial mana shapes: two-brid costs, sacrifice/signet/filter sources, repeatable life-to-mana, and life-unblocked lands" do
      mountain = basic_land("Mountain", "Mountain")

      # 1. Two-brid {2/R}{X} with 2 Mountains -> {2/R} costs 1 {R}, so X = 1 IS payable!
      twobrid_x = x_blaze_spell(%{:X => 1, {:hybrid_2, :R} => 1}, name: "Two-Brid X")

      {tb_st, tb_labels} =
        setup_game(
          hand: [entry(:tb, twobrid_x)],
          battlefield: [entry(:m1, mountain), entry(:m2, mountain)]
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_x}, tb_choose, _} =
        Engine.handle_action(
          tb_st,
          :alice,
          {:cast_spell, oid_for(tb_st, tb_labels, :tb), %{using: :normal}}
        )

      assert {:ok, tb_b} = LegalActions.choice_bounds(tb_choose, :alice)
      assert tb_b.reachable_values == [0, 1]
      assert tb_b.upper_bound == 1
      assert tb_b.unexamined_above? == false
      assert tb_b.exact_max == 1

      # 2a. Non-tap self-sacrifice source (Spawn: Sacrifice ~: Add {C}) closes cleanly under :all_sources and :auto
      spawn =
        card("Synthetic Spawn",
          types: [:creature],
          power: 0,
          toughness: 1,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :activated,
              mana_ability?: true,
              source_zones: [:battlefield],
              cost: [{:sacrifice, :self}],
              effect: {:add_mana, :C, 1}
            }
          ]
        )

      {sp_st, sp_labels} =
        setup_game(
          hand: [entry(:x, x_blaze_spell())],
          battlefield: [entry(:m, mountain), entry(:sp, spawn)]
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_x}, sp_choose, _} =
        Engine.handle_action(
          sp_st,
          :alice,
          {:cast_spell, oid_for(sp_st, sp_labels, :x), %{using: :normal}}
        )

      assert {:ok, sp_all} = LegalActions.choice_bounds(sp_choose, :alice, sources: :all_sources)
      assert sp_all.reachable_values == [0, 1]
      assert sp_all.unexamined_above? == false
      assert sp_all.exact_max == 1

      assert {:ok, sp_auto} = LegalActions.choice_bounds(sp_choose, :alice, sources: :auto)
      assert sp_auto.reachable_values == [0]
      assert sp_auto.unexamined_above? == false
      assert sp_auto.proven_unique? == true
      assert sp_auto.unique_value == 0

      # 2b. Tap + self-sacrifice (Treasure: {T}, Sacrifice ~: Add {R}):
      # Capacity.upper currently returns :unknown for combined [:tap, {:sacrifice, :self}],
      # so :all_sources honestly preserves uncertainty while :auto closes cleanly at [0].
      treasure =
        card("Synthetic Treasure",
          types: [:artifact],
          subtypes: ["Treasure"],
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :activated,
              mana_ability?: true,
              source_zones: [:battlefield],
              cost: [:tap, {:sacrifice, :self}],
              effect: {:add_mana, :R, 1}
            }
          ]
        )

      {tr_st, tr_labels} =
        setup_game(
          hand: [entry(:x, x_blaze_spell())],
          battlefield: [entry(:m, mountain), entry(:tr, treasure)]
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_x}, tr_choose, _} =
        Engine.handle_action(
          tr_st,
          :alice,
          {:cast_spell, oid_for(tr_st, tr_labels, :x), %{using: :normal}}
        )

      assert {:ok, tr_all} = LegalActions.choice_bounds(tr_choose, :alice, sources: :all_sources)
      assert tr_all.reachable_values == [0, 1]
      assert tr_all.highest_witnessed == 1
      assert tr_all.upper_bound_proof == :unproven
      assert tr_all.unexamined_above? == true
      assert tr_all.exact_max? == false

      assert {:ok, tr_auto} = LegalActions.choice_bounds(tr_choose, :alice, sources: :auto)
      assert tr_auto.reachable_values == [0]
      assert tr_auto.unexamined_above? == false
      assert tr_auto.proven_unique? == true
      assert tr_auto.unique_value == 0

      # 3. Signet ({1}, {T}: Add {R}{G}, net +1) + Mountain -> X = 1 reachable & closed
      signet =
        card("Synthetic Signet",
          types: [:artifact],
          mana_cost: %{generic: 2},
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :activated,
              mana_ability?: true,
              source_zones: [:battlefield],
              cost: [{:mana, %{generic: 1}}, :tap],
              effect: {:add_mana, %{R: 1, G: 1}, 1}
            }
          ]
        )

      {sig_st, sig_labels} =
        setup_game(
          hand: [entry(:x, x_blaze_spell())],
          battlefield: [entry(:m, mountain), entry(:sig, signet)]
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_x}, sig_choose, _} =
        Engine.handle_action(
          sig_st,
          :alice,
          {:cast_spell, oid_for(sig_st, sig_labels, :x), %{using: :normal}}
        )

      assert {:ok, sig_all} =
               LegalActions.choice_bounds(sig_choose, :alice, sources: :all_sources)

      assert sig_all.reachable_values == [0, 1]
      assert sig_all.unexamined_above? == false
      assert sig_all.exact_max == 1

      # 4. Filter ({1}, {T}: Add {W}, net 0) + Mountain on {X}{W}:
      # :all_sources -> [0] proven unique; :auto -> proven impossible!
      filter_rock =
        card("Synthetic Filter",
          types: [:artifact],
          mana_cost: %{generic: 1},
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :activated,
              mana_ability?: true,
              source_zones: [:battlefield],
              cost: [{:mana, %{generic: 1}}, :tap],
              effect: {:add_mana, :W, 1}
            }
          ]
        )

      x_white = x_blaze_spell(%{X: 1, W: 1}, name: "X Ray", colors: [:white])

      {fil_st, fil_labels} =
        setup_game(
          hand: [entry(:x, x_white)],
          battlefield: [entry(:m, mountain), entry(:fil, filter_rock)]
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_x}, fil_choose, _} =
        Engine.handle_action(
          fil_st,
          :alice,
          {:cast_spell, oid_for(fil_st, fil_labels, :x), %{using: :normal}}
        )

      assert {:ok, fil_all} =
               LegalActions.choice_bounds(fil_choose, :alice, sources: :all_sources)

      assert fil_all.reachable_values == [0]
      assert fil_all.unexamined_above? == false
      assert fil_all.proven_unique? == true
      assert fil_all.unique_value == 0

      assert {:ok, fil_auto} = LegalActions.choice_bounds(fil_choose, :alice, sources: :auto)
      assert fil_auto.reachable_values == []
      assert fil_auto.unexamined_above? == false
      assert fil_auto.proven_impossible? == true

      # 5. Repeatable non-tap life-to-mana source ("Pay 1 life: Add {B}") MUST stay open under :all_sources!
      life_engine =
        card("Life Siphon",
          types: [:enchantment],
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :activated,
              mana_ability?: true,
              source_zones: [:battlefield],
              cost: [{:pay_life, 1}],
              effect: {:add_mana, :B, 1}
            }
          ]
        )

      {life_st, life_labels} =
        setup_game(
          hand: [entry(:x, x_gain_spell())],
          battlefield: [entry(:siphon, life_engine)]
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_x}, life_choose, _} =
        Engine.handle_action(
          life_st,
          :alice,
          {:cast_spell, oid_for(life_st, life_labels, :x), %{using: :normal}}
        )

      assert {:ok, life_all} =
               LegalActions.choice_bounds(life_choose, :alice, max: 4, sources: :all_sources)

      assert life_all.upper_bound == nil
      assert life_all.upper_bound_proof == :unproven
      assert life_all.unexamined_above? == true
      assert life_all.exact_max? == false

      assert {:ok, life_auto} =
               LegalActions.choice_bounds(life_choose, :alice, max: 4, sources: :auto)

      assert life_auto.reachable_values == [0]
      assert life_auto.unexamined_above? == false
      assert life_auto.proven_unique? == true
      assert life_auto.unique_value == 0

      # 6. Conditionally blocked land (unblocked when Synthetic Tomb lowers life to <= 18) MUST stay open!
      low_life_land =
        card("Threshold Vault",
          types: [:land],
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :activated,
              mana_ability?: true,
              source_zones: [:battlefield],
              cost: [:tap],
              activation_condition: {:cmp, :lte, {:life_total, :controller}, 18},
              effect: {:add_mana, :C, 3}
            }
          ]
        )

      {thr_st, thr_labels} =
        setup_game(
          hand: [entry(:x, x_gain_spell())],
          battlefield: [entry(:tomb, synthetic_tomb()), entry(:vault, low_life_land)]
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_x}, thr_choose, _} =
        Engine.handle_action(
          thr_st,
          :alice,
          {:cast_spell, oid_for(thr_st, thr_labels, :x), %{using: :normal}}
        )

      assert {:ok, thr_all} =
               LegalActions.choice_bounds(thr_choose, :alice, max: 5, sources: :all_sources)

      assert 5 in thr_all.reachable_values
      assert thr_all.upper_bound == nil
      assert thr_all.upper_bound_proof == :unproven
      assert thr_all.unexamined_above? == true
      assert thr_all.exact_max? == false
    end
  end

  # ============================================================================
  # 5. Wider finite fixture parity, zero side effects, privacy, and performance
  # ============================================================================

  describe "wider parity against direct engine steps, privacy, immutability, and performance" do
    test "matches direct Engine.handle_action + LegalActions.reachability and PaymentPlanner.auto_pay across wider 0..22 fixtures" do
      mountain = basic_land("Mountain", "Mountain")

      # Fixture A: Non-monotonic targets at 2, 7, 14, 19 with 18 mana (so 19 is unpayable!)
      {st_a, labels_a} =
        setup_game(
          [
            hand: [entry(:blast, exact_mv_blast())],
            battlefield: [
              entry(:r1, double_rock()),
              entry(:r2, double_rock()),
              entry(:disc, discounter("Sorcery Discounter", {:type, :sorcery}, 2))
              | List.duplicate(%{card_def: mountain}, 12)
            ]
          ],
          battlefield: [
            entry(:c2, creature_with_mv("Two", 2)),
            entry(:c7, creature_with_mv("Seven", 7)),
            entry(:c14, creature_with_mv("Fourteen", 14)),
            entry(:c19, creature_with_mv("Nineteen", 19))
          ]
        )

      {:awaiting_input, :alice, %Prompt{id: pid_a, kind: :choose_x}, choose_a, _} =
        Engine.handle_action(
          st_a,
          :alice,
          {:cast_spell, oid_for(st_a, labels_a, :blast), %{using: :normal}}
        )

      assert {:ok, bounds_a} = LegalActions.choice_bounds(choose_a, :alice, max: 22)
      assert bounds_a.reachable_values == [2, 7, 14]
      assert bounds_a.unexamined_above? == false
      assert bounds_a.exact_max == 14

      for n <- 0..22 do
        direct =
          choose_a
          |> Engine.handle_action(:alice, {:respond, pid_a, n})
          |> LegalActions.reachability(:alice, :commit)

        assert bounds_a.verdicts[n] == direct, "mismatch at X=#{n}"
      end

      # Fixture B: Squad across 0..20 with both :all_sources and :auto on Synthetic Tomb + Mountains
      {st_b, labels_b} =
        setup_game(
          hand: [entry(:sq, squad_creature())],
          battlefield: [
            entry(:t1, synthetic_tomb()),
            entry(:t2, synthetic_tomb())
            | List.duplicate(%{card_def: mountain}, 10)
          ]
        )

      {:awaiting_input, :alice, %Prompt{id: pid_b, kind: :choose_squad}, choose_b, _} =
        Engine.handle_action(
          st_b,
          :alice,
          {:cast_spell, oid_for(st_b, labels_b, :sq), %{using: :normal}}
        )

      for policy <- [:all_sources, :auto] do
        assert {:ok, b} = LegalActions.choice_bounds(choose_b, :alice, max: 20, sources: policy)
        expected_max = if policy == :all_sources, do: 12, else: 8
        assert b.reachable_values == Enum.to_list(0..expected_max)
        assert b.exact_max? == true
        assert b.exact_max == expected_max
        assert b.unexamined_above? == false

        for n <- 0..20 do
          step = Engine.handle_action(choose_b, :alice, {:respond, pid_b, n})

          actual_ok? =
            case step do
              {:ok, _, _} ->
                true

              {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, pay_st, _} ->
                match?({:ok, _, _}, PaymentPlanner.auto_pay(pay_st, :alice, sources: policy))

              _ ->
                false
            end

          assert b.verdicts[n] == :reachable == actual_ok?,
                 "execution parity mismatch at squad=#{n} under #{policy}"
        end
      end
    end

    test "pure, plain-data result with zero side effects and strict hidden-card swap invariance" do
      mountain = basic_land("Mountain", "Mountain")
      mv2 = creature_with_mv("Two Drop", 2)
      mv14 = creature_with_mv("Fourteen Drop", 14)

      secret_discounter = discounter("Hidden Discounter", {:type, :sorcery}, 5)
      secret_well = optional_well()
      secret_filler = creature_with_mv("Secret Bear", 3)

      {st1, labels1} =
        setup_game(
          [
            hand: [entry(:blast, exact_mv_blast())],
            battlefield: List.duplicate(%{card_def: mountain}, 14),
            library: [entry(:al1, secret_filler), entry(:al2, mv14)]
          ],
          hand: [entry(:bh1, secret_filler)],
          battlefield: [
            entry(:c2, mv2),
            entry(:c14, mv14),
            entry(:bmorph, secret_filler, %{face_down?: true})
          ],
          library: [entry(:bl1, secret_filler), entry(:bl2, mv2)],
          exile: [entry(:bexile, secret_filler, %{face_down?: true})]
        )

      {st2, labels2} =
        setup_game(
          [
            hand: [entry(:blast, exact_mv_blast())],
            battlefield: List.duplicate(%{card_def: mountain}, 14),
            library: [entry(:al1, secret_well), entry(:al2, secret_discounter)]
          ],
          hand: [entry(:bh1, secret_discounter)],
          battlefield: [
            entry(:c2, mv2),
            entry(:c14, mv14),
            entry(:bmorph, secret_discounter, %{face_down?: true})
          ],
          library: [entry(:bl1, secret_well), entry(:bl2, secret_discounter)],
          exile: [entry(:bexile, secret_well, %{face_down?: true})]
        )

      st1 =
        st1
        |> update_in([Access.key(:objects), oid_for(st1, labels1, :bmorph)], fn obj ->
          %{obj | face_down?: true, meta: %{obj.meta | face_down_kind: :morph}}
        end)
        |> update_in([Access.key(:objects), oid_for(st1, labels1, :bexile)], fn obj ->
          %{obj | face_down?: true, meta: %{obj.meta | face_down_kind: :foretold}}
        end)

      st2 =
        st2
        |> update_in([Access.key(:objects), oid_for(st2, labels2, :bmorph)], fn obj ->
          %{obj | face_down?: true, meta: %{obj.meta | face_down_kind: :morph}}
        end)
        |> update_in([Access.key(:objects), oid_for(st2, labels2, :bexile)], fn obj ->
          %{obj | face_down?: true, meta: %{obj.meta | face_down_kind: :foretold}}
        end)

      {:awaiting_input, :alice, %Prompt{id: p1, kind: :choose_x}, choose1, _} =
        Engine.handle_action(
          st1,
          :alice,
          {:cast_spell, oid_for(st1, labels1, :blast), %{using: :normal}}
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_x}, choose2, _} =
        Engine.handle_action(
          st2,
          :alice,
          {:cast_spell, oid_for(st2, labels2, :blast), %{using: :normal}}
        )

      before_binary = GameState.to_binary(choose1)
      assert {:ok, res1} = LegalActions.choice_bounds(choose1, :alice)
      assert {:ok, res2} = LegalActions.choice_bounds(choose2, :alice)

      # Zero side effects on state and identical subsequent transition
      assert GameState.to_binary(choose1) == before_binary

      assert Engine.handle_action(choose1, :alice, {:respond, p1, 2}) ==
               Engine.handle_action(
                 elem(GameState.from_binary(before_binary), 1),
                 :alice,
                 {:respond, p1, 2}
               )

      # Strictly plain data — no GameState, Prompt, GameObject, MapSet, or hidden card names
      assert plain_data?(res1)
      rendered = inspect(res1)
      refute rendered =~ "Hidden Discounter"
      refute rendered =~ "Secret Bear"
      refute rendered =~ "Optional Well"
      refute rendered =~ "Exact MV Blast"

      # Hidden-card swap invariance: byte-identical results!
      assert res1 == res2

      # Also verify bob's hidden face-down morph (MV 0 per CR 708.2a) is reachable at X = 0
      # identically regardless of its hidden underlying face-up card!
      assert res1.verdicts[0] == :reachable
      assert res1.reachable_values == [0, 2]
    end

    test "default-window performance stays fast and bounded for X (0..12) and squad (0..8)" do
      mountain = basic_land("Mountain", "Mountain")

      {x_st, x_labels} =
        setup_game(
          hand: [entry(:x, x_blaze_spell())],
          battlefield: [
            entry(:rock, double_rock()),
            entry(:disc, discounter("Sorcery Discounter", {:type, :sorcery}, 1))
            | List.duplicate(%{card_def: mountain}, 6)
          ]
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_x}, x_choose, _} =
        Engine.handle_action(
          x_st,
          :alice,
          {:cast_spell, oid_for(x_st, x_labels, :x), %{using: :normal}}
        )

      {x_us, {:ok, x_res}} = :timer.tc(fn -> LegalActions.choice_bounds(x_choose, :alice) end)
      assert x_res.reachable_values == Enum.to_list(0..8)
      assert x_res.exact_max == 8
      assert x_res.work_used <= 64
      assert x_us < 1_000_000

      {sq_st, sq_labels} =
        setup_game(
          hand: [entry(:sq, squad_creature())],
          battlefield: [entry(:rock, double_rock()) | List.duplicate(%{card_def: mountain}, 6)]
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_squad}, sq_choose, _} =
        Engine.handle_action(
          sq_st,
          :alice,
          {:cast_spell, oid_for(sq_st, sq_labels, :sq), %{using: :normal}}
        )

      {sq_us, {:ok, sq_res}} = :timer.tc(fn -> LegalActions.choice_bounds(sq_choose, :alice) end)
      assert sq_res.reachable_values == Enum.to_list(0..6)
      assert sq_res.exact_max == 6
      assert sq_res.work_used <= 64
      assert sq_us < 1_000_000
    end
  end
end
