defmodule Preme.PaymentStabilityTest do
  @moduledoc """
  Pure-synthetic regression suite for remaining payment-window stability
  families in `Preme.PaymentPlanner.Independence`:

    * Inert `:cast_spell` triggers on `:battlefield` (opponent and controller
      prowess, prowess + lifelink) when no probed mana ability can cast a spell;
    * Resolved, locked, unconditional, time-based constant Layer 7c P/T
      floating continuous effects (live and departed targets, including twin
      sibling offers in hand);
    * Payable twins, set-aside permission (`:auto` vs `:all_sources`),
      alternate sources, and power-dependent / life-threshold mana;
    * Adverse interactions that MUST defeat the proof (dynamic selectors,
      scaled or conditional Layer 7c, non-Layer-7c / mixed floating effects,
      control-change durations, unclaimed next-spell filters, non-battlefield
      locked objects, triggered mana and payment-window triggers, compound
      triggers, spell-casting mana abilities, hand triggers on discard, and
      high-budget search parity).
  """
  use ExUnit.Case, async: true

  alias Preme.{
    CardDefinition,
    ContinuousEffect,
    Engine,
    Layers,
    LegalActions,
    ManaCost,
    PaymentPlanner,
    Prompt,
    Zones
  }

  alias Preme.PaymentPlanner.{Capacity, Helpers, Independence}
  alias Preme.Prompt.PaymentSpec

  # --- Pure synthetic builders ---

  defp card(name, opts) do
    mc = Keyword.get(opts, :mana_cost, nil)
    mv = Keyword.get(opts, :mana_value, if(is_map(mc), do: ManaCost.mana_value(mc), else: 0))

    %CardDefinition{
      oracle_id: "stab-#{String.downcase(String.replace(name, ~r/[^a-zA-Z0-9]+/, "-"))}",
      name: name,
      layout: "normal",
      mana_cost: mc,
      mana_value: mv,
      colors: Keyword.get(opts, :colors, []),
      supertypes: Keyword.get(opts, :supertypes, []),
      types: Keyword.get(opts, :types, [:land]),
      subtypes: Keyword.get(opts, :subtypes, []),
      power: Keyword.get(opts, :power, nil),
      toughness: Keyword.get(opts, :toughness, nil),
      abilities: Keyword.get(opts, :abilities, []),
      faces: [],
      supported?: true
    }
  end

  defp c_tap(line) do
    %{
      id: {:line, line},
      line: line,
      kind: :activated,
      mana_ability?: true,
      source_zones: [:battlefield],
      cost: [:tap],
      effect: {:add_mana, :C, 1},
      text: "{T}: Add {C}."
    }
  end

  defp pain_ability(colors, dmg, line) do
    %{
      id: {:line, line},
      line: line,
      kind: :activated,
      mana_ability?: true,
      source_zones: [:battlefield],
      cost: [:tap],
      effect: {:seq, [{:add_mana_choice, colors, 1}, {:deal_damage, :controller, dmg}]},
      text: "{T}: Add #{Enum.join(colors, " or ")}. {SELF} deals #{dmg} damage to you."
    }
  end

  defp painland(name, colors, dmg \\ 1) do
    card(name, types: [:land], abilities: [c_tap(1), pain_ability(colors, dmg, 2)])
  end

  defp tomb_land(name \\ "Synthetic Tomb", dmg \\ 2) do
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
          effect: {:seq, [{:add_mana, %{C: 2}, 1}, {:deal_damage, :controller, dmg}]},
          text: "{T}: Add {C}{C}. {SELF} deals #{dmg} damage to you."
        }
      ]
    )
  end

  defp basic_land(name, color) do
    card(name,
      supertypes: [:basic],
      types: [:land],
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          mana_ability?: true,
          source_zones: [:battlefield],
          cost: [:tap],
          effect: {:add_mana, color, 1},
          text: "{T}: Add {#{color}}."
        }
      ]
    )
  end

  defp etb_tapped_land(name \\ "Tapped Tri-Land") do
    card(name,
      types: [:land],
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :replacement,
          event: :enters_battlefield,
          applies_to: :self,
          replace_with: [:tapped],
          text: "{SELF} enters tapped."
        },
        %{
          id: {:line, 2},
          line: 2,
          kind: :activated,
          mana_ability?: true,
          source_zones: [:battlefield],
          cost: [:tap],
          effect: {:add_mana_choice, [:U, :R, :W], 1},
          text: "{T}: Add {U}, {R}, or {W}."
        }
      ]
    )
  end

  defp sac_choice_land do
    card("Sacrifice Choice Land",
      types: [:land],
      abilities: [
        c_tap(1),
        %{
          id: {:line, 2},
          line: 2,
          kind: :activated,
          mana_ability?: true,
          source_zones: [:battlefield],
          cost: [:tap, {:sacrifice, :self}],
          effect: {:add_mana_choice, [:W, :U, :B, :R, :G], 2},
          text: "{T}, Sacrifice {SELF}: Add two mana of any one color."
        }
      ]
    )
  end

  defp warchief_static do
    card("Goblin Cost Reducer",
      types: [:creature],
      subtypes: ["Goblin"],
      mana_cost: %{generic: 1, R: 2},
      power: 2,
      toughness: 2,
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :static,
          filter: {:player, :you},
          source_zones: [:battlefield],
          modifications: [
            rule: {:cost_reduction, %{filter: {:subtype, "Goblin"}, mana: %{generic: 1}}}
          ]
        },
        %{
          id: {:line, 2},
          line: 2,
          kind: :static,
          filter: {:and, [:permanent, {:subtype, "Goblin"}, {:controller, :you}]},
          source_zones: [:battlefield],
          modifications: [layer6: {:grant_keyword, :haste}]
        }
      ]
    )
  end

  defp prowess_creature(name \\ "Prowess Creature") do
    card(name,
      types: [:creature],
      mana_cost: %{R: 1},
      power: 1,
      toughness: 2,
      abilities: [
        %{id: {:line, 1}, line: 1, kind: :keyword, keywords: [:haste]},
        %{id: {:line, 2}, line: 2, kind: :keyword, keywords: [:prowess]}
      ]
    )
  end

  defp prowess_lifelink_creature(name \\ "Prowess Lifelink Creature") do
    card(name,
      types: [:creature],
      mana_cost: %{generic: 1, W: 1},
      power: 2,
      toughness: 2,
      abilities: [
        %{id: {:line, 1}, line: 1, kind: :keyword, keywords: [:prowess]},
        %{
          id: {:line, 2},
          line: 2,
          kind: :triggered,
          event: :cast_spell,
          caster: :you,
          filter: {:predicate, :noncreature_spell},
          source_zones: [:battlefield],
          targets: [],
          effect:
            {:register_effect, :continuous,
             %{
               target: :self,
               modifications: [layer6: {:grant_keyword, :lifelink}],
               duration: :until_end_of_turn
             }}
        }
      ]
    )
  end

  defp vanilla_creature(name, p, t) do
    card(name,
      types: [:creature],
      mana_cost: %{generic: 2},
      power: p,
      toughness: t,
      abilities: []
    )
  end

  defp tapping_1_1 do
    card("Tapping Mana Dork",
      types: [:creature],
      mana_cost: %{G: 1},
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
          effect: {:add_mana, :G, 1}
        }
      ]
    )
  end

  defp ferocious_dork do
    card("Ferocious Mana Dork",
      types: [:creature],
      mana_cost: %{generic: 1, G: 1},
      power: 0,
      toughness: 2,
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          mana_ability?: true,
          source_zones: [:battlefield],
          cost: [:tap],
          activation_condition:
            {:exists,
             {:objects_in, :battlefield,
              {:and,
               [:permanent, {:type, :creature}, {:controller, :you}, {:stat_cmp, :power, :gte, 4}]}}},
          effect: {:add_mana, %{G: 2}, 1}
        }
      ]
    )
  end

  defp power_yield_dork(p, t) do
    card("Power Yield Dork",
      types: [:creature],
      mana_cost: %{generic: 2, G: 1},
      power: p,
      toughness: t,
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          mana_ability?: true,
          source_zones: [:battlefield],
          cost: [:tap],
          effect: {:add_mana, :G, {:object_stat, :power, :self}}
        }
      ]
    )
  end

  defp threshold_vault do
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
  end

  defp spell(name, cost, opts \\ []) do
    card(
      name,
      Keyword.merge(
        [types: [:creature], mana_cost: cost, power: 3, toughness: 3, abilities: []],
        opts
      )
    )
  end

  defp sorcery_spell(name, cost) do
    card(name,
      types: [:sorcery],
      mana_cost: cost,
      abilities: [
        %{id: {:line, 1}, line: 1, kind: :spell, effect: {:change_life, :gain, :controller, 1}}
      ]
    )
  end

  defp bile_blight_ce(oids) do
    %ContinuousEffect{
      id: 1,
      controller_id: :alice,
      timestamp: 1,
      duration: :until_end_of_turn,
      filter:
        {:or,
         [
           same_object: {:slot, :t1},
           and: [:permanent, {:type, :creature}, {:same_name_as, {:slot, :t1}}]
         ]},
      affected_object_ids: MapSet.new(oids),
      modifications: [{:layer7c, {:modify_pt, {-3, -3}}}]
    }
  end

  defp bf_entry(%CardDefinition{} = cd, idx, prefix), do: %{label: {prefix, idx}, card_def: cd}

  defp bf_entry({%CardDefinition{} = cd, extra}, idx, prefix),
    do: Map.merge(%{label: {prefix, idx}, card_def: cd}, extra)

  defp setup_board(alice_bf, bob_bf, alice_hand, opts \\ []) do
    {:ok, state, labels} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: :alice,
        step: :precombat_main,
        players: %{
          alice: %{
            name: "Alice",
            life: Keyword.get(opts, :alice_life, 20),
            battlefield:
              alice_bf
              |> Enum.with_index(1)
              |> Enum.map(fn {item, i} -> bf_entry(item, i, :a) end),
            hand:
              alice_hand
              |> Enum.with_index(1)
              |> Enum.map(fn {cd, i} -> %{label: {:h, i}, card_def: cd} end)
          },
          bob: %{
            name: "Bob",
            life: 20,
            battlefield:
              bob_bf
              |> Enum.with_index(1)
              |> Enum.map(fn {item, i} -> bf_entry(item, i, :b) end)
          }
        },
        seed: 1701
      })

    ces =
      case Keyword.get(opts, :continuous_effects, []) do
        fun when is_function(fun, 1) -> fun.(labels)
        list when is_list(list) -> list
      end

    {%{state | continuous_effects: ces}, labels}
  end

  defp inspect_cast_oid(state, oid) do
    cast = {:cast_spell, oid, %{using: :normal}}
    {actions, stats} = LegalActions.for_player_with_stats(state, :alice)

    {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, pay_state, _} =
      Engine.handle_action(state, :alice, cast)

    snap = Layers.evaluate_snapshot(pay_state)
    {:ok, spec} = PaymentSpec.from_state(pay_state, :alice, snapshot: snap)
    cat = PaymentPlanner.probe_sources(pay_state, :alice, snapshot: snap)

    d1_all =
      PaymentPlanner.solve_d1_payment(pay_state, :alice, spec, :all_sources, cat, :witness, [])

    stable_alt? = Independence.stable_inventory?(pay_state, :alice, snap, cat.entries)

    stable_non_alt? =
      Independence.stable_inventory?(pay_state, :alice, snap, cat.entries, altering?: false)

    cap = Capacity.upper(pay_state, :alice, spec, cat.entries)
    supply_ub = PaymentPlanner.mana_supply_upper_bound(pay_state, :alice, spec, :all_sources, cat)
    shortage? = Helpers.shortage?(pay_state, :alice, spec, cat.entries, nil)

    {f96, _, r96} =
      PaymentPlanner.feasibility_with_budget(pay_state, :alice,
        sources: :all_sources,
        mode: :witness,
        search_budget: 96,
        snapshot: snap
      )

    {f128, _, r128} =
      PaymentPlanner.feasibility_with_budget(pay_state, :alice,
        sources: :all_sources,
        mode: :optimal,
        search_budget: 128,
        snapshot: snap
      )

    {f5k, _, r5k} =
      PaymentPlanner.feasibility_with_budget(pay_state, :alice,
        sources: :all_sources,
        mode: :witness,
        search_budget: 5_000,
        snapshot: snap
      )

    ap_auto = PaymentPlanner.auto_pay(pay_state, :alice, sources: :auto)
    ap_all = PaymentPlanner.auto_pay(pay_state, :alice, sources: :all_sources)

    %{
      cast: cast,
      in_legal?: cast in actions,
      in_unsure?: cast in stats.unsure_actions,
      unsure_count: stats.unsure_count,
      d1_all: d1_all,
      stable_alt?: stable_alt?,
      stable_non_alt?: stable_non_alt?,
      cap: cap,
      supply_ub: supply_ub,
      shortage?: shortage?,
      f96: f96,
      r96: r96,
      f128: f128,
      r128: r128,
      f5k: f5k,
      steps_5k: 5_000 - r5k,
      ap_auto: ap_auto,
      ap_all: ap_all,
      pay_state: pay_state,
      cat: cat,
      spec: spec
    }
  end

  defp inspect_cast(state), do: inspect_cast_oid(state, hd(Zones.ids(state, {:hand, :alice})))

  defp watcher(event) do
    card("Observer #{inspect(event)}",
      types: [:artifact],
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :triggered,
          event: event,
          filter:
            if(event == :activates_nonmana_ability, do: :any, else: {:predicate, {:type, :land}}),
          source_zones: [:battlefield],
          effect: {:deal_damage, :controller, 1}
        }
      ]
    )
  end

  test "nonmana activation and combat damage observers leave both sibling hybrid offers decidable" do
    pain = painland("Pain", [:R, :G])
    activation = watcher(:activates_nonmana_ability)
    combat = watcher({:damage, {:combat, :any}})
    symbols = %{{:hybrid, :R, :G} => 2}

    for observers <- [[activation], [combat], [activation, combat]],
        {cost, payable} <- [{Map.put(symbols, :generic, 2), false}, {symbols, true}] do
      hand = List.duplicate(spell("Hybrid", cost), 2)
      {state, _} = setup_board([pain, pain], observers, hand)
      {actions, stats} = LegalActions.for_player_with_stats(state, :alice)
      assert stats.unsure_actions == []

      for oid <- Zones.ids(state, {:hand, :alice}) do
        cast = {:cast_spell, oid, %{using: :normal}}
        assert cast in actions == payable
        {:awaiting_input, :alice, prompt, next, _} = Engine.handle_action(state, :alice, cast)
        alternatives = Enum.uniq(prompt.options.alternatives)
        assert length(alternatives) == 3

        for alt <- alternatives do
          {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, pay, _} =
            Engine.handle_action(next, :alice, {:respond, prompt.id, alt})

          {answer, _, remaining} =
            PaymentPlanner.feasibility_with_budget(pay, :alice,
              sources: :all_sources,
              mode: :witness,
              search_budget: 96
            )

          assert remaining == 96

          if payable,
            do: assert(answer == :ok),
            else: assert(answer == {:error, :cannot_pay})
        end
      end
    end
  end

  test "a real nonmana activation needs priority and a damage tap emits only noncombat hits" do
    nonmana = %{c_tap(1) | mana_ability?: false, effect: {:change_life, :gain, :controller, 1}}
    source = card("Ability source", abilities: [nonmana])
    {state, ids} = setup_board([source, tomb_land()], [], [spell("Plain", %{generic: 3})])
    oid = ids[{:a, 1}]
    action = {:activate_ability, oid, {:line, 1}}
    {:ok, _, events} = Engine.handle_action(state, :alice, action)

    assert Enum.any?(events, fn event ->
             Preme.Triggers.Spells.extract_subjects(:activates_nonmana_ability, event, state) !=
               []
           end)

    {:awaiting_input, :alice, _, pay, _} =
      Engine.handle_action(state, :alice, {:cast_spell, ids[{:h, 1}], %{using: :normal}})

    assert {:error, :prompt_pending} = Engine.handle_action(pay, :alice, action)

    assert {:error, :not_a_mana_ability} =
             Engine.handle_action(pay, :alice, {:activate_mana_ability, oid, {:line, 1}})

    {:awaiting_input, :alice, _, _, events} =
      Engine.handle_action(pay, :alice, {:activate_mana_ability, ids[{:a, 2}], {:line, 1}})

    hit = Enum.find(events, &match?(%Preme.Events.DealDamage{}, &1))
    assert %{combat?: false} = hit

    matches = fn status, event ->
      Preme.Triggers.Damage.extract_subjects({:damage, {status, :player}}, event, %{})
    end

    assert matches.(:combat, hit) == []
    assert matches.(:noncombat, hit) != []
    assert matches.(:either, hit) != []
    assert matches.(:combat, %{hit | combat?: true}) != []
  end

  test "only exact inert events qualify and only for the closed effect set" do
    pain = painland("Pain", [:R, :G])
    inert = [:activates_nonmana_ability, {:damage, {:combat, :player}}]

    live = [
      :activates_mana_ability,
      :becomes_tapped,
      {:damage, :any},
      {:damage, {:either, :any}},
      {:damage, {:noncombat, :any}},
      {:any_of, [{:damage, {:combat, :any}}, :becomes_tapped]}
    ]

    for event <- inert ++ live do
      {state, _} = setup_board([pain], [watcher(event)], [])
      snap = Layers.evaluate_snapshot(state)
      entries = %{source: %{ability: pain_ability([:R, :G], 1, 2)}}

      for altering <- [true, false] do
        stable = fn entries ->
          Independence.stable_inventory?(state, :alice, snap, entries, altering?: altering)
        end

        assert stable.(entries) == event in inert

        extra =
          {:cast_from_objects, :controller, {:objects_in, :your_hand, :card},
           %{without_paying_mana_cost?: true}}

        entries =
          Map.new(entries, fn {key, e} ->
            {key, put_in(e.ability.effect, {:seq, [e.ability.effect, extra]})}
          end)

        refute stable.(entries)
      end
    end
  end

  # ============================================================================
  # 1. Target remaining families + two surviving sibling offers
  # ============================================================================

  describe "reproducers for remaining payment-stability families" do
    test "opponent and controller prowess and prowess+lifelink prove unpayable painland casts in 0 steps" do
      bg_pain = painland("BG Painland", [:B, :G])
      roc = spell("Five Mana WW", %{W: 2, generic: 3})

      boards = [
        {"opp prowess", [bg_pain, bg_pain, bg_pain], [etb_tapped_land(), prowess_creature()]},
        {"opp prowess+lifelink", [bg_pain, bg_pain, bg_pain],
         [etb_tapped_land(), prowess_lifelink_creature()]},
        {"own prowess", [bg_pain, bg_pain, bg_pain, {prowess_creature(), %{tapped?: true}}],
         [etb_tapped_land()]},
        {"own prowess+lifelink",
         [bg_pain, bg_pain, bg_pain, {prowess_lifelink_creature(), %{tapped?: true}}],
         [etb_tapped_land()]}
      ]

      for {label, alice_bf, bob_bf} <- boards do
        {st, _} = setup_board(alice_bf, bob_bf, [roc])
        res = inspect_cast(st)
        assert res.in_legal? == false, "#{label}: must not be offered"
        assert res.in_unsure? == false, "#{label}: must not be unsure"
        assert res.unsure_count == 0
        assert res.d1_all == {:error, :cannot_pay}
        assert res.stable_alt? == true
        assert res.stable_non_alt? == true
        assert %{total: 3} = res.cap
        assert res.supply_ub == {:ok, 3}
        assert res.shortage? == true
        assert res.f96 == {:error, :cannot_pay}
        assert res.r96 == 96
        assert res.f128 == {:error, :cannot_pay}
        assert res.r128 == 128
        assert res.f5k == {:error, :cannot_pay}
        assert res.steps_5k == 0
        assert res.ap_auto == {:error, :insufficient_mana}
        assert res.ap_all == {:error, :insufficient_mana}
      end
    end

    test "resolved until-end-of-turn layer7c P/T modifier (live and departed targets) removes both primary and surviving sibling offers in 0 steps" do
      bg_pain = painland("BG Painland", [:B, :G])
      roc = spell("Five Mana WW", %{W: 2, generic: 3})

      # Live surviving target (4/4 reduced to 1/1) + static cost-reducer + two sibling copies.
      {st_live, _} =
        setup_board(
          [bg_pain, bg_pain, bg_pain],
          [etb_tapped_land(), warchief_static(), vanilla_creature("Surviving Beast", 4, 4)],
          [roc, roc],
          continuous_effects: fn labels -> [bile_blight_ce([labels[{:b, 3}]])] end
        )

      # Departed/killed target (object ID no longer in state.objects) + static cost-reducer + two sibling copies.
      {st_dead, _} =
        setup_board(
          [bg_pain, bg_pain, bg_pain],
          [etb_tapped_land(), warchief_static()],
          [roc, roc],
          continuous_effects: [bile_blight_ce([9999])]
        )

      for {label, st} <- [{"live target", st_live}, {"departed target", st_dead}] do
        hand_oids = Zones.ids(st, {:hand, :alice})
        assert length(hand_oids) == 2

        for oid <- hand_oids do
          res = inspect_cast_oid(st, oid)
          assert res.in_legal? == false, "#{label}: copy #{oid} must not be offered"
          assert res.in_unsure? == false, "#{label}: copy #{oid} must not be unsure"
          assert res.unsure_count == 0
          assert res.d1_all == {:error, :cannot_pay}
          assert res.stable_alt? == false
          assert res.stable_non_alt? == true
          assert res.supply_ub == {:ok, 3}
          assert res.f96 == {:error, :cannot_pay}
          assert res.r96 == 96
          assert res.f128 == {:error, :cannot_pay}
          assert res.r128 == 128
          assert res.f5k == {:error, :cannot_pay}
          assert res.steps_5k == 0
          assert res.ap_auto == {:error, :insufficient_mana}
          assert res.ap_all == {:error, :insufficient_mana}
        end
      end

      # Without static blocker, both altering?: true and altering?: false prove stability & Capacity.upper.
      {st_pure, _} =
        setup_board(
          [bg_pain, bg_pain, bg_pain],
          [etb_tapped_land(), vanilla_creature("Surviving Beast", 4, 4)],
          [roc],
          continuous_effects: fn labels -> [bile_blight_ce([labels[{:b, 2}]])] end
        )

      res_pure = inspect_cast(st_pure)
      assert res_pure.stable_alt? == true
      assert res_pure.stable_non_alt? == true
      assert %{total: 3} = res_pure.cap
      assert res_pure.shortage? == true
      assert res_pure.d1_all == {:error, :cannot_pay}
      assert res_pure.r96 == 96
    end
  end

  # ============================================================================
  # 2. Payable twins, set-aside permission, alternate sources, power & life mana
  # ============================================================================

  describe "payable twins, set-aside permission, and alternate sources" do
    test "payable painland twins and sibling copies preserve legal offers and enforce auto vs all_sources permission" do
      wb_pain = painland("WB Painland", [:W, :B])
      playable_wb = spell("Three Mana WB", %{W: 1, B: 1, generic: 1})

      {st_pr, _} =
        setup_board(
          [wb_pain, wb_pain, wb_pain],
          [etb_tapped_land(), prowess_creature()],
          [playable_wb]
        )

      {st_pl, _} =
        setup_board(
          [wb_pain, wb_pain, wb_pain],
          [etb_tapped_land(), prowess_lifelink_creature()],
          [playable_wb]
        )

      {st_ce, _} =
        setup_board(
          [wb_pain, wb_pain, wb_pain],
          [etb_tapped_land(), warchief_static(), vanilla_creature("Surviving Beast", 4, 4)],
          [playable_wb, playable_wb],
          continuous_effects: fn labels -> [bile_blight_ce([labels[{:b, 3}]])] end
        )

      for st <- [st_pr, st_pl, st_ce] do
        for oid <- Zones.ids(st, {:hand, :alice}) do
          res = inspect_cast_oid(st, oid)
          assert res.in_legal? == true
          assert res.in_unsure? == false
          assert {:ok, plan, _} = res.d1_all
          assert length(plan.activations) == 3
          assert res.f96 == :ok
          assert res.r96 == 96
          assert res.ap_auto == {:error, :insufficient_mana}
          assert {:ok, paid, _} = res.ap_all
          assert paid.players.alice.life == 18
        end
      end
    end

    test "alternate sacrifice sources, power-dependent mana, and life-threshold vaults remain payable" do
      # Alternate sacrifice-choice lands alongside prowess+lifelink + resolved layer7c.
      {st_sac, _} =
        setup_board(
          [sac_choice_land(), sac_choice_land()],
          [
            etb_tapped_land(),
            prowess_lifelink_creature(),
            vanilla_creature("Surviving Beast", 4, 4)
          ],
          [spell("WWUU", %{W: 2, U: 2})],
          continuous_effects: fn labels -> [bile_blight_ce([labels[{:b, 3}]])] end
        )

      res_sac = inspect_cast(st_sac)
      assert res_sac.in_legal? == true
      assert res_sac.in_unsure? == false
      assert res_sac.stable_alt? == true
      assert res_sac.f96 == :ok
      assert res_sac.ap_auto == {:error, :insufficient_mana}
      assert {:ok, _, _} = res_sac.ap_all

      # Ferocious power-dependent mana: 7/7 reduced by -3/-3 to 4/4 still enables {G}{G}.
      {st_fer_ok, _} =
        setup_board(
          [ferocious_dork(), vanilla_creature("Big Beast", 7, 7)],
          [prowess_lifelink_creature()],
          [spell("GG", %{G: 2})],
          continuous_effects: fn labels -> [bile_blight_ce([labels[{:a, 2}]])] end
        )

      res_fer_ok = inspect_cast(st_fer_ok)
      assert res_fer_ok.in_legal? == true
      assert res_fer_ok.in_unsure? == false
      assert res_fer_ok.f96 == :ok
      assert {:ok, _, _} = res_fer_ok.ap_all

      # Power-yield mana dork: 5/5 reduced by -3/-3 produces {G}{G} (payable for {G}{G}, unpayable for {G}{G}{G}).
      {st_py_ok, _} =
        setup_board(
          [power_yield_dork(5, 5)],
          [prowess_lifelink_creature()],
          [spell("GG", %{G: 2})],
          continuous_effects: fn labels -> [bile_blight_ce([labels[{:a, 1}]])] end
        )

      res_py_ok = inspect_cast(st_py_ok)
      assert res_py_ok.in_legal? == true
      assert res_py_ok.in_unsure? == false
      assert res_py_ok.cap == :unknown
      assert res_py_ok.f96 == :ok
      assert {:ok, _, _} = res_py_ok.ap_all

      {st_py_no, _} =
        setup_board(
          [power_yield_dork(5, 5)],
          [prowess_lifelink_creature()],
          [spell("GGG", %{G: 3})],
          continuous_effects: fn labels -> [bile_blight_ce([labels[{:a, 1}]])] end
        )

      res_py_no = inspect_cast(st_py_no)
      assert res_py_no.in_legal? == false
      assert res_py_no.cap == :unknown
      assert res_py_no.supply_ub == :unknown
      assert res_py_no.f96 == {:error, :cannot_pay}

      # Life-threshold Vault unlocked by Tomb alongside prowess+lifelink + resolved layer7c.
      {st_vault, _} =
        setup_board(
          [tomb_land(), threshold_vault()],
          [
            etb_tapped_land(),
            prowess_lifelink_creature(),
            vanilla_creature("Surviving Beast", 4, 4)
          ],
          [spell("Five Drop", %{generic: 5})],
          continuous_effects: fn labels -> [bile_blight_ce([labels[{:b, 3}]])] end
        )

      res_vault = inspect_cast(st_vault)
      assert res_vault.in_legal? == true
      assert res_vault.in_unsure? == false
      assert res_vault.d1_all == {:error, {:unsure, :set_aside_sources}}
      assert res_vault.f96 == :ok
      assert res_vault.ap_auto == {:error, :insufficient_mana}
      assert {:ok, paid_v, _} = res_vault.ap_all
      assert paid_v.players.alice.life == 18
    end

    test "choice_bounds closes with prowess, prowess+lifelink, and resolved locked layer7c while staying unproven for dynamic floating effects" do
      x_blaze = sorcery_spell("X Blaze", %{X: 1, R: 1})
      tomb = tomb_land()
      mountain = basic_land("Mountain", :R)

      for {label, bob_bf, ces_fn} <- [
            {"prowess", [prowess_creature()], fn _ -> [] end},
            {"prowess+lifelink", [prowess_lifelink_creature()], fn _ -> [] end},
            {"resolved layer7c", [vanilla_creature("Surviving Beast", 4, 4)],
             fn labels -> [bile_blight_ce([labels[{:b, 1}]])] end}
          ] do
        {st, _} =
          setup_board([mountain, tomb], bob_bf, [x_blaze], continuous_effects: ces_fn)

        oid = hd(Zones.ids(st, {:hand, :alice}))

        {:awaiting_input, :alice, %Prompt{kind: :choose_x}, choose_st, _} =
          Engine.handle_action(st, :alice, {:cast_spell, oid, %{using: :normal}})

        assert {:ok, bounds} = LegalActions.choice_bounds(choose_st, :alice),
               "#{label}: choice_bounds must succeed"

        assert bounds.reachable_values == [0, 1, 2]
        assert bounds.upper_bound == 2
        assert bounds.upper_bound_proof == :payment_bound
        assert bounds.unexamined_above? == false
      end

      # Dynamic-selector floating layer7c stays unproven in choice_bounds.
      {st_dyn, _} = setup_board([mountain, tomb], [], [x_blaze])
      oid = hd(Zones.ids(st_dyn, {:hand, :alice}))

      {:awaiting_input, :alice, %Prompt{kind: :choose_x}, choose_dyn, _} =
        Engine.handle_action(st_dyn, :alice, {:cast_spell, oid, %{using: :normal}})

      dyn_ce = %ContinuousEffect{
        id: 1,
        controller_id: :alice,
        timestamp: 1,
        duration: :until_end_of_turn,
        filter: {:and, [:permanent, {:type, :creature}, :tapped]},
        affected_object_ids: nil,
        modifications: [{:layer7c, {:modify_pt, {3, 3}}}]
      }

      assert {:ok, dyn_bounds} =
               LegalActions.choice_bounds(%{choose_dyn | continuous_effects: [dyn_ce]}, :alice)

      assert dyn_bounds.upper_bound == nil
      assert dyn_bounds.upper_bound_proof == :unproven
      assert dyn_bounds.unexamined_above? == true
    end
  end

  # ============================================================================
  # 3. Adverse interactions that MUST defeat the proof (and catch overbroad rules)
  # ============================================================================

  describe "adverse interactions that defeat floating continuous-effect proofs" do
    test "dynamic selector, scaled layer7c, life-threshold conditional layer7c, and conditional layer6 unlock power/life mana and stay payable" do
      # 3a. Dynamic selector (`affected_object_ids: nil`, `filter: :tapped`):
      # tapping 1/1 pumps itself to 4/4 via dynamic :tapped filter, unlocking Ferocious {G}{G}
      # to pay {G}{G}{G}!
      {st_dyn_pay, _} =
        setup_board(
          [tapping_1_1(), ferocious_dork()],
          [],
          [spell("GGG", %{G: 3})],
          continuous_effects: [
            %ContinuousEffect{
              id: 1,
              controller_id: :alice,
              timestamp: 1,
              duration: :until_end_of_turn,
              filter: {:and, [:permanent, {:type, :creature}, :tapped]},
              affected_object_ids: nil,
              modifications: [{:layer7c, {:modify_pt, {3, 3}}}]
            }
          ]
        )

      res_dyn_pay = inspect_cast(st_dyn_pay)
      assert res_dyn_pay.stable_alt? == false
      assert res_dyn_pay.stable_non_alt? == false
      assert res_dyn_pay.d1_all == {:error, {:unsure, :set_aside_sources}}
      assert res_dyn_pay.in_legal? == true
      assert res_dyn_pay.in_unsure? == false
      assert res_dyn_pay.f96 == :ok
      assert {:ok, _, _} = res_dyn_pay.ap_all

      # 3b. Dynamic scaled locked layer7c (`:modify_pt_scaled` counting `:tapped` permanents):
      # tapping 2 painlands first pumps Power Yield Dork (1/1 -> 3/3) so it produces {G}{G}{G},
      # making `{2}{G}{G}{G}` PAYABLE (order-dependent: tapping the dork first fails!).
      bg_pain = painland("BG Painland", [:B, :G])

      {st_scaled, _} =
        setup_board(
          [bg_pain, bg_pain, power_yield_dork(1, 1)],
          [],
          [spell("Two GGG", %{G: 3, generic: 2})],
          continuous_effects: fn labels ->
            [
              %ContinuousEffect{
                id: 1,
                controller_id: :alice,
                timestamp: 1,
                duration: :until_end_of_turn,
                affected_object_ids: MapSet.new([labels[{:a, 3}]]),
                modifications: [
                  {:layer7c,
                   {:modify_pt_scaled, {1, 1}, {:count, {:objects_in, :battlefield, :tapped}}}}
                ]
              }
            ]
          end
        )

      res_scaled = inspect_cast(st_scaled)
      assert res_scaled.stable_alt? == false
      assert res_scaled.stable_non_alt? == false
      assert res_scaled.d1_all == {:error, {:unsure, :set_aside_sources}}
      assert res_scaled.in_legal? == true
      assert res_scaled.in_unsure? == false
      assert res_scaled.f96 == :ok
      assert {:ok, _, _} = res_scaled.ap_all

      # 3c. Conditional life-threshold locked layer7c (`life <= 18 -> +3/+3`):
      # tapping Synthetic Tomb drops life to 18 -> Power Yield Dork (1/1 -> 4/4) produces {G}{G}{G}{G}
      # AND Small Bear (1/1 -> 4/4) unlocks Ferocious {G}{G} -> both are PAYABLE!
      {st_cond_py, _} =
        setup_board(
          [tomb_land(), power_yield_dork(1, 1)],
          [],
          [spell("Two GGGG", %{G: 4, generic: 2})],
          continuous_effects: fn labels ->
            [
              %ContinuousEffect{
                id: 1,
                controller_id: :alice,
                timestamp: 1,
                duration: :until_end_of_turn,
                condition: {:cmp, :lte, {:life_total, :controller}, 18},
                affected_object_ids: MapSet.new([labels[{:a, 2}]]),
                modifications: [{:layer7c, {:modify_pt, {3, 3}}}]
              }
            ]
          end
        )

      res_cond_py = inspect_cast(st_cond_py)
      assert res_cond_py.stable_alt? == false
      assert res_cond_py.stable_non_alt? == false
      assert res_cond_py.d1_all == {:error, {:unsure, :set_aside_sources}}
      assert res_cond_py.in_legal? == true
      assert res_cond_py.in_unsure? == false
      assert res_cond_py.f96 == :ok
      assert res_cond_py.ap_auto == {:error, :insufficient_mana}
      assert {:ok, paid_py, _} = res_cond_py.ap_all
      assert paid_py.players.alice.life == 18

      {st_cond_fer, _} =
        setup_board(
          [tomb_land(), vanilla_creature("Small Bear", 1, 1), ferocious_dork()],
          [],
          [spell("Two GG", %{G: 2, generic: 2})],
          continuous_effects: fn labels ->
            [
              %ContinuousEffect{
                id: 1,
                controller_id: :alice,
                timestamp: 1,
                duration: :until_end_of_turn,
                condition: {:cmp, :lte, {:life_total, :controller}, 18},
                affected_object_ids: MapSet.new([labels[{:a, 2}]]),
                modifications: [{:layer7c, {:modify_pt, {3, 3}}}]
              }
            ]
          end
        )

      res_cond_fer = inspect_cast(st_cond_fer)
      assert res_cond_fer.stable_alt? == false
      assert res_cond_fer.stable_non_alt? == false
      assert res_cond_fer.d1_all == {:error, {:unsure, :set_aside_sources}}
      assert res_cond_fer.in_legal? == true
      assert res_cond_fer.in_unsure? == false
      assert res_cond_fer.f96 == :ok
      assert res_cond_fer.ap_auto == {:error, :insufficient_mana}
      assert {:ok, paid_fer, _} = res_cond_fer.ap_all
      assert paid_fer.players.alice.life == 18

      # 3d. Conditional locked floating layer6 mana grant (`life <= 18 -> grant {T}: Add {G}{G}{G}`):
      # an overbroad rule accepting non-layer7c floating effects or skipping `condition: nil`
      # would mark the board stable and FALSELY REJECT `{2}{G}{G}{G}` in D1!
      {st_l6, _} =
        setup_board(
          [tomb_land(), vanilla_creature("Small Bear", 1, 1)],
          [],
          [spell("Two GGG", %{G: 3, generic: 2})],
          continuous_effects: fn labels ->
            [
              %ContinuousEffect{
                id: 1,
                controller_id: :alice,
                timestamp: 1,
                duration: :until_end_of_turn,
                condition: {:cmp, :lte, {:life_total, :controller}, 18},
                affected_object_ids: MapSet.new([labels[{:a, 2}]]),
                modifications: [
                  {:layer6,
                   {:grant_ability,
                    %{
                      id: {:granted, :ce_mana},
                      line: 1,
                      kind: :activated,
                      mana_ability?: true,
                      source_zones: [:battlefield],
                      cost: [:tap],
                      effect: {:add_mana, :G, 3}
                    }}}
                ]
              }
            ]
          end
        )

      res_l6 = inspect_cast(st_l6)
      assert res_l6.stable_alt? == false
      assert res_l6.stable_non_alt? == false
      assert res_l6.d1_all == {:error, {:unsure, :set_aside_sources}}
      assert res_l6.in_legal? == true
      assert res_l6.in_unsure? == false
      assert res_l6.f96 == :ok
      assert res_l6.ap_auto == {:error, :insufficient_mana}
      assert {:ok, paid_l6, _} = res_l6.ap_all
      assert paid_l6.players.alice.life == 18
    end

    test "non-layer7c, mixed, empty, control-change, unclaimed-next-spell, and non-battlefield locked continuous effects all fail closed" do
      bg_pain = painland("BG Painland", [:B, :G])
      roc = spell("Five Mana WW", %{W: 2, generic: 3})

      cases = [
        {"dynamic filter nil affected_object_ids",
         fn _ ->
           %ContinuousEffect{
             id: 1,
             controller_id: :alice,
             timestamp: 1,
             duration: :until_end_of_turn,
             filter: {:type, :creature},
             affected_object_ids: nil,
             modifications: [{:layer7c, {:modify_pt, {-3, -3}}}]
           }
         end},
        {"layer6 lifelink grant on painland",
         fn labels ->
           %ContinuousEffect{
             id: 1,
             controller_id: :alice,
             timestamp: 1,
             duration: :until_end_of_turn,
             affected_object_ids: MapSet.new([labels[{:a, 1}]]),
             modifications: [{:layer6, {:grant_keyword, :lifelink}}]
           }
         end},
        {"mixed layer7c + layer6",
         fn labels ->
           %ContinuousEffect{
             id: 1,
             controller_id: :alice,
             timestamp: 1,
             duration: :until_end_of_turn,
             affected_object_ids: MapSet.new([labels[{:b, 1}]]),
             modifications: [
               {:layer7c, {:modify_pt, {-3, -3}}},
               {:layer6, {:grant_keyword, :lifelink}}
             ]
           }
         end},
        {"empty modifications",
         fn labels ->
           %ContinuousEffect{
             id: 1,
             controller_id: :alice,
             timestamp: 1,
             duration: :until_end_of_turn,
             affected_object_ids: MapSet.new([labels[{:b, 1}]]),
             modifications: []
           }
         end},
        {"until_control_changes duration",
         fn labels ->
           %ContinuousEffect{
             id: 1,
             controller_id: :alice,
             timestamp: 1,
             duration: {:until_control_changes, :alice},
             affected_object_ids: MapSet.new([labels[{:b, 1}]]),
             modifications: [{:layer7c, {:modify_pt, {-3, -3}}}]
           }
         end},
        {"unclaimed_next_spell_filter",
         fn labels ->
           %ContinuousEffect{
             id: 1,
             controller_id: :alice,
             timestamp: 1,
             duration: :until_end_of_turn,
             unclaimed_next_spell_filter: {:type, :sorcery},
             affected_object_ids: MapSet.new([labels[{:b, 1}]]),
             modifications: [{:layer7c, {:modify_pt, {-3, -3}}}]
           }
         end},
        {"non-battlefield live object in affected_object_ids (other hand card)",
         fn labels ->
           %ContinuousEffect{
             id: 1,
             controller_id: :alice,
             timestamp: 1,
             duration: :until_end_of_turn,
             affected_object_ids: MapSet.new([labels[{:h, 2}]]),
             modifications: [{:layer7c, {:modify_pt, {-3, -3}}}]
           }
         end},
        {"scaled modify_pt_scaled expression",
         fn labels ->
           %ContinuousEffect{
             id: 1,
             controller_id: :alice,
             timestamp: 1,
             duration: :until_end_of_turn,
             affected_object_ids: MapSet.new([labels[{:b, 1}]]),
             modifications: [{:layer7c, {:modify_pt_scaled, {1, 1}, {:life_total, :controller}}}]
           }
         end}
      ]

      for {label, ce_fn} <- cases do
        {st, _} =
          setup_board(
            [bg_pain, bg_pain, bg_pain],
            [vanilla_creature("Surviving Beast", 4, 4)],
            [roc, vanilla_creature("Hand Bystander", 2, 2)],
            continuous_effects: fn labels -> [ce_fn.(labels)] end
          )

        res = inspect_cast(st)
        assert res.stable_alt? == false, "#{label}: altering?: true must fail closed"
        assert res.stable_non_alt? == false, "#{label}: altering?: false must fail closed"
        assert res.cap == :unknown, "#{label}: Capacity.upper must be :unknown"
        assert res.supply_ub == :unknown, "#{label}: supply_ub must be :unknown"
        assert res.d1_all == {:error, {:unsure, :set_aside_sources}}
      end
    end
  end

  describe "adverse interactions that defeat triggered-ability and static proofs" do
    test "triggered mana, payment-window triggers, compound triggers, hand cast triggers on discard, and spell-casting mana abilities all fail closed" do
      bg_pain = painland("BG Painland", [:B, :G])
      roc = spell("Five Mana WW", %{W: 2, generic: 3})

      tap_mana_trig =
        card("Tap Mana Watcher",
          types: [:enchantment],
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :triggered,
              event: :becomes_tapped,
              filter: {:predicate, {:type, :land}},
              source_zones: [:battlefield],
              effect: {:add_mana, :G, 1}
            }
          ]
        )

      sac_mana_trig =
        card("Sacrifice Mana Watcher",
          types: [:creature],
          power: 1,
          toughness: 3,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :triggered,
              event: :sacrificed,
              filter: {:predicate, :permanent},
              source_zones: [:battlefield],
              effect: {:add_mana, :R, 1}
            }
          ]
        )

      life_lost_trig =
        card("Life Lost Watcher",
          types: [:enchantment],
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :triggered,
              event: :life_lost,
              filter: :any,
              source_zones: [:battlefield],
              effect: {:add_mana, :B, 1}
            }
          ]
        )

      compound_trig =
        card("Compound Cast/Tap Watcher",
          types: [:enchantment],
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :triggered,
              event: {:any_of, [:cast_spell, :becomes_tapped]},
              filter: {:predicate, :any},
              source_zones: [:battlefield],
              effect: {:change_life, :gain, :controller, 1}
            }
          ]
        )

      state_trig =
        card("State Trigger Watcher",
          types: [:enchantment],
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :triggered,
              event: :state_trigger,
              filter: :self,
              condition: {:cmp, :lte, {:life_total, :controller}, 18},
              source_zones: [:battlefield],
              effect: {:add_mana, :C, 2}
            }
          ]
        )

      for {label, blocker} <- [
            {"becomes_tapped mana trigger", tap_mana_trig},
            {"sacrificed mana trigger", sac_mana_trig},
            {"life_lost mana trigger", life_lost_trig},
            {"compound cast_spell/becomes_tapped", compound_trig},
            {"state_trigger", state_trig}
          ] do
        {st, _} = setup_board([bg_pain, bg_pain, bg_pain], [blocker], [roc])
        res = inspect_cast(st)
        assert res.stable_alt? == false, "#{label}: must fail closed"
        assert res.stable_non_alt? == false, "#{label}: must fail closed"
        assert res.cap == :unknown
        assert res.supply_ub == :unknown
        assert res.d1_all == {:error, {:unsure, :set_aside_sources}}
      end

      # `:cast_spell` trigger on a card in HAND when a discard mana ability exists (`on_battlefield?: false`).
      discard_source =
        card("Discard Source",
          types: [:artifact],
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :activated,
              mana_ability?: true,
              source_zones: [:battlefield],
              cost: [{:discard, :card, 1}],
              effect: {:add_mana, :B, 1}
            }
          ]
        )

      {st_hand, _} = setup_board([discard_source], [], [roc, prowess_creature()])
      res_hand = inspect_cast(st_hand)
      assert res_hand.stable_alt? == false
      assert res_hand.cap == :unknown

      # `:cast_spell` trigger on battlefield when a probed mana ability can cast a spell (`no_entry_effects?: false`).
      cast_mana_rock =
        card("Spell-Casting Mana Rock",
          types: [:artifact],
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :activated,
              mana_ability?: true,
              source_zones: [:battlefield],
              cost: [:tap],
              effect:
                {:seq,
                 [
                   {:add_mana, :C, 1},
                   {:cast_from_objects, :controller, {:objects_in, :your_hand, :card},
                    %{without_paying_mana_cost?: true}}
                 ]}
            }
          ]
        )

      {st_cast_rock, _} =
        setup_board([cast_mana_rock, bg_pain, bg_pain], [prowess_creature()], [roc])

      res_cast_rock = inspect_cast(st_cast_rock)
      assert res_cast_rock.stable_alt? == false
      assert res_cast_rock.stable_non_alt? == false
      assert res_cast_rock.cap == :unknown

      # Conditional static layer7c ability fails closed for non-altering D1 completeness
      # and probed supply bounds (while Capacity.upper still over-approximates activation conditions).
      cond_static_pt =
        card("Conditional Static Pump",
          types: [:enchantment],
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :static,
              condition: {:cmp, :lte, {:life_total, :controller}, 18},
              filter: {:and, [:permanent, {:type, :creature}, {:controller, :you}]},
              source_zones: [:battlefield],
              modifications: [{:layer7c, {:modify_pt, {3, 3}}}]
            }
          ]
        )

      {st_cs, _} = setup_board([bg_pain, bg_pain, cond_static_pt], [], [roc])
      res_cs = inspect_cast(st_cs)
      assert res_cs.stable_non_alt? == false
      assert res_cs.supply_ub == :unknown
      assert res_cs.d1_all == {:error, {:unsure, :set_aside_sources}}
    end
  end

  # ============================================================================
  # 4. High-budget search parity grid across target and adverse families
  # ============================================================================

  describe "high-budget all-sources witness parity" do
    test "legal 96, execution 128, and high-budget 5k witnesses never disagree on payable casts and reject target impossible families in 0 steps" do
      bg_pain = painland("BG Painland", [:B, :G])
      wb_pain = painland("WB Painland", [:W, :B])
      sac = sac_choice_land()
      etb = etb_tapped_land()
      pr = prowess_creature()
      pl = prowess_lifelink_creature()
      wc = warchief_static()
      beast4 = vanilla_creature("Surviving Beast", 4, 4)
      beast7 = vanilla_creature("Big Beast", 7, 7)

      scenarios = [
        # Impossible target families (must reject in 0 steps!)
        {:impossible_0, [bg_pain, bg_pain, bg_pain], [etb, pr],
         [spell("WW3", %{W: 2, generic: 3})], []},
        {:impossible_0, [bg_pain, bg_pain, bg_pain], [etb, pl],
         [spell("WW3", %{W: 2, generic: 3})], []},
        {:impossible_0, [bg_pain, bg_pain, bg_pain], [etb, wc, beast4],
         [spell("WW3", %{W: 2, generic: 3})], fn l -> [bile_blight_ce([l[{:b, 3}]])] end},
        {:impossible_0, [bg_pain, bg_pain, bg_pain], [etb, pr, pl, wc, beast4],
         [spell("WW3", %{W: 2, generic: 3})], fn l -> [bile_blight_ce([l[{:b, 5}]])] end},
        # Payable twins & alternate sources (must succeed!)
        {:payable, [wb_pain, wb_pain, wb_pain], [etb, pr],
         [spell("WB1", %{W: 1, B: 1, generic: 1})], []},
        {:payable, [wb_pain, wb_pain, wb_pain], [etb, pl],
         [spell("WB1", %{W: 1, B: 1, generic: 1})], []},
        {:payable, [wb_pain, wb_pain, wb_pain], [etb, wc, beast4],
         [spell("WB1", %{W: 1, B: 1, generic: 1})], fn l -> [bile_blight_ce([l[{:b, 3}]])] end},
        {:payable, [sac, sac], [etb, pl, beast4], [spell("WWUU", %{W: 2, U: 2})],
         fn l -> [bile_blight_ce([l[{:b, 3}]])] end},
        {:payable, [ferocious_dork(), beast7], [pl], [spell("GG", %{G: 2})],
         fn l -> [bile_blight_ce([l[{:a, 2}]])] end},
        {:payable, [tomb_land(), threshold_vault()], [pl, beast4], [spell("Five", %{generic: 5})],
         fn l -> [bile_blight_ce([l[{:b, 2}]])] end},
        # Adverse payable (must defeat stability and succeed via Search!)
        {:payable, [tomb_land(), power_yield_dork(1, 1)], [],
         [spell("Two GGGG", %{G: 4, generic: 2})],
         fn l ->
           [
             %ContinuousEffect{
               id: 1,
               controller_id: :alice,
               timestamp: 1,
               duration: :until_end_of_turn,
               condition: {:cmp, :lte, {:life_total, :controller}, 18},
               affected_object_ids: MapSet.new([l[{:a, 2}]]),
               modifications: [{:layer7c, {:modify_pt, {3, 3}}}]
             }
           ]
         end},
        {:payable, [tomb_land(), vanilla_creature("Bear", 1, 1), ferocious_dork()], [],
         [spell("Two GG", %{G: 2, generic: 2})],
         fn l ->
           [
             %ContinuousEffect{
               id: 1,
               controller_id: :alice,
               timestamp: 1,
               duration: :until_end_of_turn,
               condition: {:cmp, :lte, {:life_total, :controller}, 18},
               affected_object_ids: MapSet.new([l[{:a, 2}]]),
               modifications: [{:layer7c, {:modify_pt, {3, 3}}}]
             }
           ]
         end}
      ]

      for {expected, alice_bf, bob_bf, hand, ces} <- scenarios do
        {st, _} = setup_board(alice_bf, bob_bf, hand, continuous_effects: ces)
        res = inspect_cast(st)

        case expected do
          :payable ->
            assert res.f5k == :ok
            assert res.f96 == :ok
            assert res.f128 == :ok
            assert res.in_legal? == true
            assert res.in_unsure? == false
            assert {:ok, _, _} = res.ap_all

          :impossible_0 ->
            assert res.f5k == {:error, :cannot_pay}
            assert res.steps_5k == 0
            assert res.f96 == {:error, :cannot_pay}
            assert res.r96 == 96
            assert res.f128 == {:error, :cannot_pay}
            assert res.r128 == 128
            assert res.in_legal? == false
            assert res.in_unsure? == false
            assert res.ap_all == {:error, :insufficient_mana}
        end
      end
    end
  end
end
