defmodule Preme.PaymentCapacityTest do
  @moduledoc """
  Pure-synthetic regression suite for payment-window inventory stability
  (`Preme.PaymentPlanner.Independence`), inert self-entry replacements,
  conservative constant-damage-tap completeness, structural battlefield
  invariance, payable departure/trigger counterexamples, and high-budget
  search parity.
  """
  use ExUnit.Case, async: true

  alias Preme.{
    CardDefinition,
    ContinuousEffect,
    Engine,
    Events,
    Layers,
    LegalActions,
    ManaCost,
    PaymentPlanner,
    Prompt,
    TargetSpec,
    Zones
  }

  alias Preme.PaymentPlanner.{Capacity, Helpers, Independence}
  alias Preme.Prompt.PaymentSpec

  # --- Pure synthetic card builders ---

  defp card(name, opts) do
    mc = Keyword.get(opts, :mana_cost, nil)
    mv = Keyword.get(opts, :mana_value, if(is_map(mc), do: ManaCost.mana_value(mc), else: 0))

    %CardDefinition{
      oracle_id: "cap-#{String.downcase(String.replace(name, ~r/[^a-zA-Z0-9]+/, "-"))}",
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

  defp temple_land(name \\ "Scry Temple") do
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
          kind: :triggered,
          event: :enters_battlefield,
          filter: :self,
          source_zones: [:battlefield],
          targets: [],
          effect: {:scry, :controller, 1},
          text: "When {SELF} enters, scry 1."
        },
        %{
          id: {:line, 3},
          line: 3,
          kind: :activated,
          mana_ability?: true,
          source_zones: [:battlefield],
          cost: [:tap],
          effect: {:add_mana_choice, [:B, :G], 1},
          text: "{T}: Add {B} or {G}."
        }
      ]
    )
  end

  defp shockland(name \\ "Shock Dual") do
    card(name,
      types: [:land],
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :replacement,
          event: :enters_battlefield,
          applies_to: :self,
          replace_with: {:optional, {:pay_life, 2}, [], [:tapped]},
          text: "As {SELF} enters, you may pay 2 life. If you don't, it enters tapped."
        },
        %{
          id: {:intrinsic_mana, "Forest"},
          line: 0,
          kind: :activated,
          mana_ability?: true,
          source_zones: [:battlefield],
          cost: [:tap],
          effect: {:add_mana, :G, 1},
          text: "{T}: Add {G}."
        },
        %{
          id: {:intrinsic_mana, "Mountain"},
          line: 0,
          kind: :activated,
          mana_ability?: true,
          source_zones: [:battlefield],
          cost: [:tap],
          effect: {:add_mana, :R, 1},
          text: "{T}: Add {R}."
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

  defp dies_trigger_creature do
    card("Dies Trigger Creature",
      types: [:creature],
      mana_cost: %{generic: 2},
      power: 1,
      toughness: 1,
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :triggered,
          event: :dies,
          filter: :self,
          source_zones: [:battlefield],
          effect: {:create_token, :controller, %{name: "Treasure", types: [:artifact]}},
          text: "When {SELF} dies, create a Treasure token."
        }
      ]
    )
  end

  defp life_gain_rock do
    card("Synthetic Talisman",
      types: [:artifact],
      mana_cost: %{generic: 3},
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          mana_ability?: true,
          source_zones: [:battlefield],
          cost: [:tap],
          effect: {:seq, [{:add_mana, :C, 1}, {:change_life, :gain, :controller, 1}]},
          text: "{T}: Add {C}. You gain 1 life."
        }
      ]
    )
  end

  defp spell(name, cost, opts \\ []) do
    card(
      name,
      Keyword.merge(
        [
          types: [:creature],
          mana_cost: cost,
          power: 3,
          toughness: 3,
          abilities: []
        ],
        opts
      )
    )
  end

  defp sorcery_spell(name, cost, extra_abilities \\ []) do
    card(name,
      types: [:sorcery],
      mana_cost: cost,
      abilities:
        [
          %{
            id: {:line, 1},
            line: 1,
            kind: :spell,
            effect: {:change_life, :gain, :controller, 1}
          }
        ] ++ extra_abilities
    )
  end

  defp bf_entry(%CardDefinition{} = cd, idx, prefix), do: %{label: {prefix, idx}, card_def: cd}

  defp bf_entry({%CardDefinition{} = cd, extra}, idx, prefix),
    do: Map.merge(%{label: {prefix, idx}, card_def: cd}, extra)

  defp setup_board(alice_bf, bob_bf, alice_hand, opts \\ []) do
    alice_life = Keyword.get(opts, :alice_life, 20)
    alice_exile = Keyword.get(opts, :alice_exile, [])

    {:ok, state, labels} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: :alice,
        step: :precombat_main,
        players: %{
          alice: %{
            name: "Alice",
            life: alice_life,
            battlefield:
              alice_bf
              |> Enum.with_index(1)
              |> Enum.map(fn {item, i} -> bf_entry(item, i, :a) end),
            hand:
              alice_hand
              |> Enum.with_index(1)
              |> Enum.map(fn {cd, i} -> %{label: {:h, i}, card_def: cd} end),
            exile:
              alice_exile
              |> Enum.with_index(1)
              |> Enum.map(fn {cd, i} -> %{label: {:e, i}, card_def: cd} end)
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

    {state, labels}
  end

  defp inspect_cast(state) do
    oid = hd(Zones.ids(state, {:hand, :alice}))
    cast = {:cast_spell, oid, %{using: :normal}}
    {actions, stats} = LegalActions.for_player_with_stats(state, :alice)

    {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, pay_state, _} =
      Engine.handle_action(state, :alice, cast)

    snap = Layers.evaluate_snapshot(pay_state)
    {:ok, spec} = PaymentSpec.from_state(pay_state, :alice, snapshot: snap)
    cat = PaymentPlanner.probe_sources(pay_state, :alice, snapshot: snap)

    d1_all =
      PaymentPlanner.solve_d1_payment(pay_state, :alice, spec, :all_sources, cat, :witness, [])

    stable? = Independence.stable_inventory?(pay_state, :alice, snap, cat.entries)
    cap = Capacity.upper(pay_state, :alice, spec, cat.entries)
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

    {f2k, _, r2k} =
      PaymentPlanner.feasibility_with_budget(pay_state, :alice,
        sources: :all_sources,
        mode: :witness,
        search_budget: 2_000,
        snapshot: snap
      )

    ap_auto = PaymentPlanner.auto_pay(pay_state, :alice, sources: :auto)
    ap_all = PaymentPlanner.auto_pay(pay_state, :alice, sources: :all_sources)

    %{
      cast: cast,
      in_legal?: cast in actions,
      in_unsure?: cast in stats.unsure_actions,
      unsure_count: stats.unsure_count,
      payment_attempts: stats.payment_attempts,
      d1_all: d1_all,
      stable?: stable?,
      cap: cap,
      shortage?: shortage?,
      f96: f96,
      r96: r96,
      f128: f128,
      r128: r128,
      f2k: f2k,
      steps_2k: 2_000 - r2k,
      ap_auto: ap_auto,
      ap_all: ap_all,
      pay_state: pay_state,
      cat: cat,
      spec: spec
    }
  end

  # ============================================================================
  # 1. Cases A–F full chain verification
  # ============================================================================

  describe "reproducers A through F" do
    test "Cases A, B, and C prove impossibility in 0 search steps with no spurious offers" do
      bg_pain = painland("BG Painland", [:B, :G])
      rw_pain = painland("RW Painland", [:R, :W])
      rg_pain = painland("RG Painland", [:R, :G])
      roc = spell("Five Mana WW", %{W: 2, generic: 3})
      hierarch = spell("Four Mana GW", %{G: 1, W: 1, generic: 2})

      {st_a, _} = setup_board([bg_pain, bg_pain, bg_pain], [], [roc])
      {st_b, _} = setup_board([bg_pain, bg_pain, bg_pain], [etb_tapped_land()], [roc])
      {st_c, _} = setup_board([rw_pain, rg_pain, shockland()], [], [hierarch])

      for {label, st, expected_total} <- [
            {"A", st_a, 3},
            {"B", st_b, 3},
            {"C", st_c, 3}
          ] do
        res = inspect_cast(st)
        assert res.in_legal? == false, "Case #{label} must not be offered"
        assert res.in_unsure? == false, "Case #{label} must not be unsure"
        assert res.unsure_count == 0
        assert res.d1_all == {:error, :cannot_pay}
        assert res.stable? == true
        assert %{total: ^expected_total} = res.cap
        assert res.shortage? == true
        assert res.f96 == {:error, :cannot_pay}
        assert res.r96 == 96
        assert res.f128 == {:error, :cannot_pay}
        assert res.r128 == 128
        assert res.f2k == {:error, :cannot_pay}
        assert res.steps_2k == 0
        assert res.ap_auto == {:error, :insufficient_mana}
        assert res.ap_all == {:error, :insufficient_mana}
      end
    end

    test "Cases D and E preserve all-sources-only successes and Case F preserves genuine uncertainty" do
      wb_pain = painland("WB Painland", [:W, :B])
      playable_wb = spell("Three Mana WB", %{W: 1, B: 1, generic: 1})

      {st_d, _} = setup_board([wb_pain, wb_pain, wb_pain], [etb_tapped_land()], [playable_wb])
      res_d = inspect_cast(st_d)
      assert res_d.in_legal? == true
      assert res_d.in_unsure? == false
      assert {:ok, plan_d, _} = res_d.d1_all
      assert length(plan_d.activations) == 3
      assert res_d.stable? == true
      assert res_d.shortage? == false
      assert res_d.f96 == :ok
      assert res_d.r96 == 96
      assert res_d.ap_auto == {:error, :insufficient_mana}
      assert {:ok, paid_d, _} = res_d.ap_all
      assert paid_d.players.alice.life == 18

      sac = sac_choice_land()
      wwuu = spell("Four Mana WWUU", %{W: 2, U: 2})
      {st_e, _} = setup_board([sac, sac], [etb_tapped_land()], [wwuu])
      res_e = inspect_cast(st_e)
      assert res_e.in_legal? == true
      assert res_e.in_unsure? == false
      assert res_e.d1_all == {:error, {:unsure, :set_aside_sources}}
      assert res_e.stable? == true
      assert res_e.cap == :unknown
      assert res_e.shortage? == false
      assert res_e.f96 == :ok
      assert res_e.r96 == 92
      assert res_e.ap_auto == {:error, :insufficient_mana}
      assert {:ok, _, _} = res_e.ap_all

      seven_wwuu = spell("Seven Mana WWUU", %{W: 2, U: 2, generic: 3})
      {st_f, _} = setup_board([sac, sac, sac, dies_trigger_creature()], [], [seven_wwuu])
      res_f = inspect_cast(st_f)
      assert res_f.in_legal? == true
      assert res_f.in_unsure? == true
      assert res_f.unsure_count == 1
      assert res_f.d1_all == {:error, {:unsure, :set_aside_sources}}
      assert res_f.stable? == false
      assert res_f.cap == :unknown
      assert res_f.shortage? == false
      assert res_f.f96 == {:error, {:unsure, :set_aside_sources}}
      assert res_f.r96 == 0
      assert res_f.f128 == {:error, {:unsure, :set_aside_sources}}
      assert res_f.r128 == 0
      assert res_f.f2k == {:error, :cannot_pay}
      assert res_f.ap_auto == {:error, :insufficient_mana}
      assert res_f.ap_all == {:error, {:unsure, :set_aside_sources}}
    end
  end

  # ============================================================================
  # 2. Structural invariance and self-entry replacement proof boundaries
  # ============================================================================

  describe "unrelated permanent invariance and self-entry replacement guard boundaries" do
    test "adding an unrelated permanent with a self-entry replacement on either battlefield leaves verdicts, bounds, and work invariant" do
      bg_pain = painland("BG Painland", [:B, :G])
      roc = spell("Five Mana WW", %{W: 2, generic: 3})

      convoke_spell =
        spell("Convoke Five", %{W: 2, generic: 3},
          abilities: [%{id: {:line, 1}, line: 1, kind: :keyword, keywords: [:convoke]}]
        )

      etb_counters =
        card("Counter Golem",
          types: [:artifact, :creature],
          mana_cost: %{generic: 2},
          power: 0,
          toughness: 0,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :replacement,
              event: :enters_battlefield,
              applies_to: :self,
              replace_with: [{:counters, "+1/+1", 2}]
            }
          ]
        )

      unrelated_permanents = [
        etb_tapped_land(),
        temple_land(),
        shockland(),
        etb_counters
      ]

      for test_spell <- [roc, convoke_spell] do
        {base_st, _} = setup_board([bg_pain, bg_pain, bg_pain], [], [test_spell])
        base = inspect_cast(base_st)

        for extra <- unrelated_permanents do
          # Added tapped on Alice's battlefield (adds no mana/convoke) or untapped on Bob's.
          {st_alice, _} =
            setup_board([bg_pain, bg_pain, bg_pain, {extra, %{tapped?: true}}], [], [test_spell])

          {st_bob, _} = setup_board([bg_pain, bg_pain, bg_pain], [extra], [test_spell])

          for st <- [st_alice, st_bob] do
            r = inspect_cast(st)
            assert r.in_legal? == base.in_legal?
            assert r.in_unsure? == base.in_unsure?
            assert r.d1_all == base.d1_all
            assert r.stable? == base.stable?
            assert r.cap == base.cap
            assert r.shortage? == base.shortage?
            assert r.f96 == base.f96
            assert r.r96 == base.r96
            assert r.f128 == base.f128
            assert r.r128 == base.r128
            assert r.ap_all == base.ap_all
          end
        end
      end
    end

    test "non-self ETB replacements, turn-face-up replacements, prevention abilities, hand self-ETB on discard, and token-entering mana effects still fail closed" do
      bg_pain = painland("BG Painland", [:B, :G])
      roc = spell("Five Mana WW", %{W: 2, generic: 3})

      global_etb =
        card("Global Tapped",
          types: [:enchantment],
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :replacement,
              pattern: {:enters, {:type, :land}},
              modification: [:tapped],
              source_zones: [:battlefield]
            }
          ]
        )

      face_up_self =
        card("Face-Up Counter",
          types: [:creature],
          power: 2,
          toughness: 2,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :replacement,
              event: :turned_face_up,
              applies_to: :self,
              replace_with: {:enters_with_counters, "+1/+1", 1}
            }
          ]
        )

      prevention_perm =
        card("Damage Shield",
          types: [:enchantment],
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :prevention,
              pattern: {:damage, %{source: :any, recipient: :any, combat: :any}},
              modification: :prevent,
              source_zones: [:battlefield]
            }
          ]
        )

      for blocker <- [global_etb, face_up_self, prevention_perm] do
        {st, _} = setup_board([bg_pain, bg_pain, bg_pain], [blocker], [roc])
        res = inspect_cast(st)
        assert res.stable? == false
        assert res.cap == :unknown
        assert res.d1_all == {:error, {:unsure, :set_aside_sources}}
      end

      # Self-entry replacement on a card in HAND when a discard mana ability exists (`on_battlefield?: false`).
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

      {st_hand, _} = setup_board([discard_source], [], [roc, etb_tapped_land()])
      res_hand = inspect_cast(st_hand)
      assert res_hand.stable? == false
      assert res_hand.cap == :unknown

      # Battlefield self-entry replacement when a mana ability can enter a token (`no_entry_effects?: false`).
      token_mana =
        card("Token Mana Rock",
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
                   {:create_token, :controller,
                    {:copy_of, {:objects_in, :battlefield, {:type, :land}}, %{}}, 1, %{}}
                 ]}
            }
          ]
        )

      {st_tok, _} = setup_board([token_mana], [etb_tapped_land()], [roc])
      res_tok = inspect_cast(st_tok)
      assert res_tok.stable? == false
      assert res_tok.cap == :unknown
    end
  end

  # ============================================================================
  # 3. Conservative constant damage taps (all six edge-case dimensions)
  # ============================================================================

  describe "conservative constant damage taps" do
    test "changing life: pending life cost, life-gated vault, Fateful Hour static, dynamic life P/T, and floating continuous effects preserve soundness" do
      tomb = tomb_land()
      swamp = basic_land("Swamp", :B)

      # 3a. Spell with {:pay_life, 2} additional cost keeps complete_damage_taps? false.
      life_cost_spell =
        sorcery_spell("Blood Tax", %{W: 2, generic: 3}, [
          %{id: {:line, 2}, line: 2, kind: :additional_cost, cost: [{:pay_life, 2}]}
        ])

      bg_pain = painland("BG Painland", [:B, :G])

      {st_lc, _} =
        setup_board([bg_pain, bg_pain, bg_pain], [etb_tapped_land()], [life_cost_spell])

      res_lc = inspect_cast(st_lc)

      # D1 stays unsure because spec.life_cost > 0, while Capacity.upper still proves mana shortage cleanly!
      assert res_lc.d1_all == {:error, {:unsure, :set_aside_sources}}
      assert res_lc.shortage? == true
      assert res_lc.f96 == {:error, :cannot_pay}

      # 3b. Life-gated mana source (Threshold Vault: life <= 18 -> Add {C}{C}{C}) unlocked by Tomb.
      vault =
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

      five = spell("Five Drop", %{generic: 5})
      {st_v, _} = setup_board([tomb, vault], [etb_tapped_land()], [five])
      res_v = inspect_cast(st_v)
      assert res_v.in_legal? == true
      assert res_v.in_unsure? == false
      assert res_v.f96 == :ok
      assert {:ok, paid_v, _} = res_v.ap_all
      assert paid_v.players.alice.life == 18

      # 3c. Fateful Hour static ability (condition: life <= 18 grants {T}: Add {B}{B}{B}) unlocked by Tomb!
      fateful =
        card("Fateful Shrine",
          types: [:enchantment],
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :static,
              condition: {:cmp, :lte, {:life_total, :controller}, 18},
              filter: {:and, [:permanent, {:type, :land}, {:controller, :you}]},
              source_zones: [:battlefield],
              modifications: [
                {:layer6,
                 {:grant_ability,
                  %{
                    id: {:granted, :fateful},
                    line: 1,
                    kind: :activated,
                    mana_ability?: true,
                    source_zones: [:battlefield],
                    cost: [:tap],
                    effect: {:add_mana, :B, 3}
                  }}}
              ]
            }
          ]
        )

      five_bbb = spell("Fateful Cast", %{B: 3, generic: 2})
      {st_fh, _} = setup_board([tomb, swamp, fateful], [etb_tapped_land()], [five_bbb])
      res_fh = inspect_cast(st_fh)
      assert res_fh.stable? == false
      assert res_fh.d1_all == {:error, {:unsure, :set_aside_sources}}
      assert res_fh.in_legal? == true
      assert res_fh.in_unsure? == false
      assert res_fh.f96 == :ok
      assert {:ok, paid_fh, _} = res_fh.ap_all
      assert paid_fh.players.alice.life == 18

      # 3d. Dynamic life P/T static ability (Death's Shadow style) blocks non-altering stability.
      shadow =
        card("Life Shadow",
          types: [:creature],
          power: 13,
          toughness: 13,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :static,
              filter: :self,
              source_zones: [:battlefield],
              modifications: [
                {:layer7c,
                 {:modify_pt_dynamic, {:neg, {:life_total, :controller}},
                  {:neg, {:life_total, :controller}}}}
              ]
            }
          ]
        )

      {st_sh, _} =
        setup_board([bg_pain, bg_pain, shadow], [], [spell("Big", %{W: 2, generic: 3})])

      res_sh = inspect_cast(st_sh)
      snap_sh = Layers.evaluate_snapshot(res_sh.pay_state)

      refute Independence.stable_inventory?(
               res_sh.pay_state,
               :alice,
               snap_sh,
               res_sh.cat.entries,
               altering?: false
             )

      assert res_sh.d1_all == {:error, {:unsure, :set_aside_sources}}

      # 3e. Floating continuous effect (e.g. Fateful Hour floating grant) blocks stability and finds payable cast!
      {st_ce, _} = setup_board([tomb, swamp], [etb_tapped_land()], [five_bbb])

      ce = %ContinuousEffect{
        id: 1,
        controller_id: :alice,
        timestamp: 1,
        duration: :until_end_of_turn,
        filter: {:and, [:permanent, {:type, :land}, {:controller, :you}]},
        condition: {:cmp, :lte, {:life_total, :controller}, 18},
        modifications: [
          {:layer6,
           {:grant_ability,
            %{
              id: {:granted, :ce_fateful},
              line: 1,
              kind: :activated,
              mana_ability?: true,
              source_zones: [:battlefield],
              cost: [:tap],
              effect: {:add_mana, :B, 3}
            }}}
        ]
      }

      st_ce = %{st_ce | continuous_effects: [ce]}
      res_ce = inspect_cast(st_ce)
      assert res_ce.stable? == false
      assert res_ce.d1_all == {:error, {:unsure, :set_aside_sources}}
      assert res_ce.in_legal? == true
      assert res_ce.f96 == :ok
      assert {:ok, _, _} = res_ce.ap_all

      # 3f. Life-gain tap (Pristine Talisman style) has damage_tap?: false and stays unsure in D1,
      # both with a single rock (isolating `all_d1_self_contained?`) and with two rocks.
      for rocks <- [[life_gain_rock()], [life_gain_rock(), life_gain_rock()]] do
        {st_lg, _} = setup_board(rocks, [], [spell("Big", %{W: 2, generic: 3})])
        res_lg = inspect_cast(st_lg)

        for {_, outs} <- res_lg.cat.outcomes_by_oid, o <- outs do
          assert o.life_tap? == true
          assert o.damage_tap? == false
        end

        assert res_lg.d1_all == {:error, {:unsure, :set_aside_sources}}
        assert res_lg.shortage? == true
        assert res_lg.f96 == {:error, :cannot_pay}
      end

      # 3g. Zero life with :cant_lose: allow_life_taps? is false, Search still finds payable painland cast!
      angel =
        card("Cant Lose Angel",
          types: [:creature],
          power: 4,
          toughness: 4,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :static,
              filter: {:player, :you},
              source_zones: [:battlefield],
              modifications: [{:rule, :cant_lose}]
            }
          ]
        )

      {st_zero, _} =
        setup_board([painland("WB Pain", [:W, :B]), angel], [], [spell("One W", %{W: 1})],
          alice_life: 0
        )

      res_zero = inspect_cast(st_zero)
      assert res_zero.d1_all == {:error, {:unsure, :set_aside_sources}}
      assert res_zero.in_legal? == true
      assert res_zero.f96 == :ok
      assert {:ok, _, _} = res_zero.ap_all
    end

    test "triggered effects, damage replacements, and lifelink prevent damage_tap? completeness while preserving payability" do
      bg_pain = painland("BG Painland", [:B, :G])
      roc = spell("Five Mana WW", %{W: 2, generic: 3})

      # Self-triggered painland (City of Brass style + damage tap) queues a trigger during probe.
      self_trig_pain =
        card("Triggered Pain",
          types: [:land],
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :triggered,
              event: :becomes_tapped,
              filter: :self,
              source_zones: [:battlefield],
              effect: {:deal_damage_from, :self, :controller, 1}
            },
            pain_ability([:W, :B], 1, 2)
          ]
        )

      {st_tp, _} = setup_board([self_trig_pain], [], [spell("One W", %{W: 1})])
      res_tp = inspect_cast(st_tp)

      for {_, outs} <- res_tp.cat.outcomes_by_oid, o <- outs do
        assert o.damage_tap? == false
      end

      assert res_tp.in_legal? == true
      assert res_tp.ap_auto == {:error, :insufficient_mana}
      assert {:ok, _, evs_tp} = res_tp.ap_all
      assert Enum.any?(evs_tp, &match?(%Events.TriggerQueued{}, &1))

      # External damage-triggered permanent blocks both damage_tap? and stable_inventory?.
      dmg_watcher =
        card("Damage Watcher",
          types: [:enchantment],
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :triggered,
              event: {:damage, {:either, :player}},
              filter: {:predicate, :any},
              source_zones: [:battlefield],
              effect: {:change_life, :gain, :controller, 1}
            }
          ]
        )

      {st_dw, _} = setup_board([bg_pain, bg_pain, bg_pain], [dmg_watcher], [roc])
      res_dw = inspect_cast(st_dw)
      assert res_dw.stable? == false
      assert res_dw.d1_all == {:error, {:unsure, :set_aside_sources}}

      dw_pain_outcomes =
        res_dw.cat.outcomes_by_oid
        |> Map.values()
        |> List.flatten()
        |> Enum.filter(&(&1.chosen_mana in [:B, :G]))

      assert dw_pain_outcomes != []
      assert Enum.all?(dw_pain_outcomes, &(&1.damage_tap? == false))

      # Damage doubler replacement changes observed life_delta != expected_damage AND blocks stability.
      doubler =
        card("Damage Doubler",
          types: [:enchantment],
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :replacement,
              pattern: {:damage, %{source: :any, recipient: :any, combat: :any}},
              modification: {:multiply_amount, 2},
              source_zones: [:battlefield]
            }
          ]
        )

      {st_dd, _} = setup_board([bg_pain], [doubler], [spell("One B", %{B: 1})])
      res_dd = inspect_cast(st_dd)
      pain_outcomes = Enum.flat_map(res_dd.cat.outcomes_by_oid, fn {_, os} -> os end)
      b_outcome = Enum.find(pain_outcomes, &(&1.chosen_mana == :B))
      assert b_outcome.damage_tap? == false
      assert res_dd.stable? == false
      assert {:ok, paid_dd, _} = res_dd.ap_all
      assert paid_dd.players.alice.life == 18

      # Lifelink on painland gives life_delta == 0 != expected_damage -> damage_tap?: false.
      lifelink_pain =
        card("Lifelink Pain",
          types: [:land],
          abilities: [
            %{id: {:line, 1}, line: 1, kind: :keyword, keywords: [:lifelink]},
            pain_ability([:B, :G], 1, 2)
          ]
        )

      {st_ll, _} = setup_board([lifelink_pain], [], [spell("One B", %{B: 1})])
      res_ll = inspect_cast(st_ll)

      for {_, outs} <- res_ll.cat.outcomes_by_oid, o <- outs do
        assert o.damage_tap? == false
      end

      assert {:ok, paid_ll, _} = res_ll.ap_all
      assert paid_ll.players.alice.life == 20
    end

    test "multiple modes, exclusions, restricted mana, and noncommuting activations" do
      # 3c-1. Multi-mode mutually exclusive painland ({C}, {R}/{W}+1dmg, {B}{B}+2dmg):
      # proves impossible {U}{U}{U} in 0 steps and pays {B}{B} in 0 steps.
      multi_pain =
        card("Triple Mode Pain",
          types: [:land],
          abilities: [
            c_tap(1),
            pain_ability([:R, :W], 1, 2),
            %{
              id: {:line, 3},
              line: 3,
              kind: :activated,
              mana_ability?: true,
              source_zones: [:battlefield],
              cost: [:tap],
              effect: {:seq, [{:add_mana, %{B: 2}, 1}, {:deal_damage, :controller, 2}]}
            }
          ]
        )

      {st_mm_no, _} =
        setup_board([multi_pain, multi_pain], [etb_tapped_land()], [spell("UUU", %{U: 3})])

      res_mm_no = inspect_cast(st_mm_no)
      assert res_mm_no.d1_all == {:error, :cannot_pay}
      assert res_mm_no.in_legal? == false
      assert res_mm_no.r96 == 96

      {st_mm_ok, _} = setup_board([multi_pain], [etb_tapped_land()], [spell("BB", %{B: 2})])
      res_mm_ok = inspect_cast(st_mm_ok)
      assert res_mm_ok.in_legal? == true
      assert {:ok, paid_mm, _} = res_mm_ok.ap_all
      assert paid_mm.players.alice.life == 18

      # 3c-2. Mixed direct painland + 1-for-1 filter on the same permanent keeps aside? true and pays via Search!
      mixed_filter_pain =
        card("Filter Pain",
          types: [:land],
          abilities: [
            pain_ability([:R, :G], 1, 1),
            %{
              id: {:line, 2},
              line: 2,
              kind: :activated,
              mana_ability?: true,
              source_zones: [:battlefield],
              cost: [{:mana, %{generic: 1}}, :tap],
              effect: {:add_mana, :W, 1}
            }
          ]
        )

      {st_mf, _} =
        setup_board([mixed_filter_pain, basic_land("Mountain", :R)], [etb_tapped_land()], [
          spell("One W", %{W: 1})
        ])

      res_mf = inspect_cast(st_mf)
      assert res_mf.d1_all == {:error, {:unsure, :set_aside_sources}}
      assert res_mf.in_legal? == true
      assert res_mf.f96 == :ok
      assert {:ok, _, _} = res_mf.ap_all

      # 3c-3. Multi-choice sequence in one ability has extra_choice?: true -> life_tap?: false, damage_tap?: false.
      two_choice_pain =
        card("Two Choice Pain",
          types: [:land],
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
                   {:add_mana_choice, [:W, :B], 1},
                   {:add_mana_choice, [:R, :G], 1},
                   {:deal_damage, :controller, 1}
                 ]}
            }
          ]
        )

      {st_tc, _} = setup_board([two_choice_pain], [], [spell("WR", %{W: 1, R: 1})])
      res_tc = inspect_cast(st_tc)

      for {_, outs} <- res_tc.cat.outcomes_by_oid, o <- outs do
        assert o.life_tap? == false
        assert o.damage_tap? == false
      end

      assert res_tc.d1_all == {:error, {:unsure, :set_aside_sources}}
      assert res_tc.f96 == :ok

      # 3d. Exclusions: self_tap_excluded on activating a {T}, {R} ability on the painland itself,
      # plus post_conflicts from sacrificing a land as an additional spell cost.
      self_excl_pain =
        card("Self Tap Pain",
          types: [:land],
          abilities: [
            pain_ability([:R, :W], 1, 1),
            %{
              id: {:line, 2},
              line: 2,
              kind: :activated,
              source_zones: [:battlefield],
              cost: [:tap, {:mana, %{R: 1}}],
              effect: {:change_life, :gain, :controller, 1}
            }
          ]
        )

      {st_ex, _} = setup_board([self_excl_pain], [etb_tapped_land()], [])

      [self_oid] =
        Zones.ids(st_ex, :battlefield)
        |> Enum.filter(&(st_ex.objects[&1].controller_id == :alice))

      refute {:activate_ability, self_oid, {:line, 2}} in LegalActions.for_player(st_ex, :alice)

      sac_land_spell =
        sorcery_spell("Land Sac", %{R: 1}, [
          %{
            id: {:line, 2},
            line: 2,
            kind: :additional_cost,
            cost: [{:sacrifice, {:type, :land}, 1}]
          }
        ])

      {st_pc, _} =
        setup_board([painland("RW Pain", [:R, :W])], [etb_tapped_land()], [sac_land_spell])

      res_pc = inspect_cast(st_pc)

      # Tapping the land for {R} before sacrificing it to the additional cost IS legal and payable!
      assert res_pc.in_legal? == true
      assert res_pc.f96 == :ok

      assert {:awaiting_input, :alice,
              %Prompt{kind: :pay_cost_objects, options: %{candidates: [land_oid]}}, sac_st, _} =
               res_pc.ap_all

      assert {:ok, paid_pc, _} = Engine.handle_action(sac_st, :alice, {:respond, [land_oid]})
      assert paid_pc.players.alice.life == 19

      # 3e. Restricted mana on a constant damage tap: payable for matching creature, proven impossible for sorcery!
      creature_pain =
        card("Creature Pain",
          types: [:land],
          abilities: [
            c_tap(1),
            %{
              id: {:line, 2},
              line: 2,
              kind: :activated,
              mana_ability?: true,
              source_zones: [:battlefield],
              cost: [:tap],
              effect:
                {:seq,
                 [
                   {:add_mana, :R, 1, %{only_for: {:type, :creature}}},
                   {:deal_damage, :controller, 1}
                 ]}
            }
          ]
        )

      {st_rc, _} =
        setup_board([creature_pain, creature_pain, creature_pain], [etb_tapped_land()], [
          spell("Red Creature", %{R: 3})
        ])

      res_rc = inspect_cast(st_rc)
      assert res_rc.in_legal? == true
      assert res_rc.in_unsure? == false
      assert res_rc.r96 == 96
      assert {:ok, paid_rc, _} = res_rc.ap_all
      assert paid_rc.players.alice.life == 17

      {st_rs, _} =
        setup_board([creature_pain, creature_pain, creature_pain], [etb_tapped_land()], [
          sorcery_spell("Red Sorcery", %{R: 3})
        ])

      res_rs = inspect_cast(st_rs)
      # Capacity.upper ignores spending restrictions (shortage? == false),
      # yet D1 completeness proves impossibility in 0 search steps!
      assert res_rs.shortage? == false
      assert res_rs.d1_all == {:error, :cannot_pay}
      assert res_rs.in_legal? == false
      assert res_rs.in_unsure? == false
      assert res_rs.r96 == 96
      assert res_rs.ap_all == {:error, :insufficient_mana}

      # Painland with on_spend_effect stays out of damage_tap?.
      tagged_pain =
        card("Tagged Pain",
          types: [:land],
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
                   {:add_mana, :R, 1,
                    %{
                      on_spend_effect: %{
                        filter: {:type, :sorcery},
                        modifications: [],
                        duration: :until_end_of_turn
                      }
                    }},
                   {:deal_damage, :controller, 1}
                 ]}
            }
          ]
        )

      {st_tp, _} = setup_board([tagged_pain], [], [sorcery_spell("Two Red", %{R: 2})])
      res_tp = inspect_cast(st_tp)

      for {_, outs} <- res_tp.cat.outcomes_by_oid, o <- outs do
        assert o.damage_tap? == false
      end

      assert res_tp.d1_all == {:error, {:unsure, :set_aside_sources}}

      # 3f. Noncommuting activations: tapping a painland increases tapped-land count for a second land!
      tapped_count_land =
        card("Tapped Count Land",
          types: [:land],
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :activated,
              mana_ability?: true,
              source_zones: [:battlefield],
              cost: [:tap],
              effect:
                {:add_mana, :G,
                 {:count,
                  {:objects_in, :battlefield, {:and, [:permanent, {:type, :land}, :tapped]}}}}
            }
          ]
        )

      {st_nc, _} =
        setup_board([painland("RW Pain", [:R, :W]), tapped_count_land], [etb_tapped_land()], [
          spell("RGG", %{R: 1, G: 2})
        ])

      res_nc = inspect_cast(st_nc)
      # Tapping RW Pain first makes 1 {R} + 1 tapped land; then Tapped Count Land taps itself
      # (2 tapped lands!) to add {G}{G} -> total {R}{G}{G}!
      assert res_nc.d1_all == {:error, {:unsure, :set_aside_sources}}
      assert res_nc.in_legal? == true
      assert res_nc.f96 == :ok
      assert {:ok, _, _} = res_nc.ap_all

      # 3g. max_payable_x keeps painlands outside exact bounds (no blanket life-tap permission).
      {st_x, _} =
        setup_board([painland("RW Pain", [:R, :W]), painland("BG Pain", [:B, :G])], [], [
          spell("One", %{R: 1})
        ])

      res_x = inspect_cast(st_x)

      assert {:ok, 0, %{exact?: false}} ==
               PaymentPlanner.max_payable_x(res_x.pay_state, :alice, %{X: 1})

      assert {:error, {:unsure, :set_aside_sources}} ==
               PaymentPlanner.max_payable_x(res_x.pay_state, :alice, %{X: 1, R: 1})

      assert {:ok, 2, %{exact?: true}} ==
               PaymentPlanner.max_payable_x(res_x.pay_state, :alice, %{X: 1}, sources: :auto)
    end

    test "choice_bounds uses the single Independence owner: closes with unrelated self-ETB land and stays unproven with floating continuous effects" do
      x_blaze = sorcery_spell("X Blaze", %{X: 1, R: 1})
      tomb = tomb_land()
      mountain = basic_land("Mountain", :R)

      # Adding Bob's ETB-tapped land preserves payment_bound closure in choice_bounds!
      {st, _} = setup_board([mountain, tomb], [etb_tapped_land()], [x_blaze])
      oid = hd(Zones.ids(st, {:hand, :alice}))

      {:awaiting_input, :alice, %Prompt{kind: :choose_x}, choose_st, _} =
        Engine.handle_action(st, :alice, {:cast_spell, oid, %{using: :normal}})

      assert {:ok, bounds} = LegalActions.choice_bounds(choose_st, :alice)
      assert bounds.reachable_values == [0, 1, 2]
      assert bounds.upper_bound == 2
      assert bounds.upper_bound_proof == :payment_bound
      assert bounds.unexamined_above? == false
      assert bounds.exact_max == 2

      # Adding a floating continuous effect conservatively leaves upper_bound unproven!
      ce = %ContinuousEffect{
        id: 1,
        controller_id: :alice,
        timestamp: 1,
        duration: :until_end_of_turn,
        filter: {:and, [:permanent, {:type, :land}, :tapped]},
        modifications: []
      }

      assert {:ok, ce_bounds} =
               LegalActions.choice_bounds(%{choose_st | continuous_effects: [ce]}, :alice)

      assert ce_bounds.upper_bound == nil
      assert ce_bounds.upper_bound_proof == :unproven
      assert ce_bounds.unexamined_above? == true
    end
  end

  # ============================================================================
  # 4. Payable counterexamples involving source departure and triggers
  # ============================================================================

  describe "payable counterexamples involving source departure and triggers" do
    test "CR 610.3 source departure returns an exiled mana source to pay alongside an ETB-tapped land" do
      sac_source =
        card("Exile Holder",
          types: [:artifact],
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

      exiled_double =
        card("Exiled Double Land",
          types: [:land],
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :activated,
              mana_ability?: true,
              source_zones: [:battlefield],
              cost: [:tap],
              effect: {:add_mana, :G, 2}
            }
          ]
        )

      {st, _} =
        setup_board([sac_source], [etb_tapped_land()], [spell("Three GG", %{G: 2, generic: 1})],
          alice_exile: [exiled_double]
        )

      [holder_oid] =
        Zones.ids(st, :battlefield) |> Enum.filter(&(st.objects[&1].controller_id == :alice))

      [exiled_oid] = Zones.ids(st, :exile)
      st = %{st | exile_links: [%{source_object_id: holder_oid, exiled_object_id: exiled_oid}]}

      res = inspect_cast(st)
      assert res.stable? == false
      assert res.in_legal? == true
      assert res.in_unsure? == false
      assert res.f96 == :ok
      assert {:ok, _, _} = res.ap_all
    end

    test "departing static ability suppressor restores land mana abilities alongside an ETB-tapped land" do
      suppressor =
        card("Mana Suppressor",
          types: [:enchantment],
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :static,
              filter: {:type, :land},
              source_zones: [:battlefield],
              modifications: [{:layer6, :lose_all_abilities}]
            },
            %{
              id: {:line, 2},
              line: 2,
              kind: :activated,
              mana_ability?: true,
              source_zones: [:battlefield],
              cost: [{:sacrifice, :self}],
              effect: {:add_mana, :C, 1}
            }
          ]
        )

      {st, _} =
        setup_board(
          [suppressor, basic_land("Forest", :G)],
          [etb_tapped_land()],
          [spell("Two G", %{G: 1, generic: 1})]
        )

      res = inspect_cast(st)
      assert res.stable? == false
      assert res.in_legal? == true
      assert res.in_unsure? == false
      assert res.f96 == :ok
      assert {:ok, _, _} = res.ap_all
    end

    test "token-creating mana ability feeds a sacrifice outlet alongside a self-ETB permanent" do
      token_maker =
        card("Copy Maker",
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
                   {:create_token, :controller,
                    {:copy_of, {:objects_in, :battlefield, {:type, :creature}}, %{}}, 1, %{}}
                 ]}
            }
          ]
        )

      altar =
        card("Sac Altar",
          types: [:artifact],
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :activated,
              mana_ability?: true,
              source_zones: [:battlefield],
              cost: [
                {:sacrifice, {:and, [:permanent, {:type, :creature}, {:controller, :you}]}, 1}
              ],
              effect: {:add_mana, :C, 2}
            }
          ]
        )

      etb_creature =
        card("ETB Bear",
          types: [:creature],
          power: 2,
          toughness: 2,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :replacement,
              event: :enters_battlefield,
              applies_to: :self,
              replace_with: [:tapped]
            }
          ]
        )

      {st, _} =
        setup_board(
          [token_maker, altar, etb_creature],
          [etb_tapped_land()],
          [spell("Five Drop", %{generic: 5})]
        )

      res = inspect_cast(st)
      assert res.stable? == false
      assert res.in_legal? == true
      assert res.f96 == :ok
      assert {:ok, _, _} = res.ap_all
    end

    test "triggered Ward optional payment is payable only when a life-gain tap restores life alongside an ETB-tapped land" do
      ward_target =
        card("Warded Beast",
          types: [:creature],
          power: 4,
          toughness: 4,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :keyword,
              keywords: [{:ward, [{:mana, %{generic: 2}}, {:pay_life, 2}]}]
            }
          ]
        )

      ping =
        card("Target Ping",
          types: [:sorcery],
          mana_cost: %{R: 1},
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :spell,
              targets: [%TargetSpec{id: :t1, filter: {:type, :creature}, count: 1}],
              effect: {:deal_damage, {:slot, :t1}, 1}
            }
          ]
        )

      {st, _} =
        setup_board(
          [basic_land("Mountain", :R), basic_land("Island", :U), life_gain_rock()],
          [ward_target, etb_tapped_land()],
          [ping],
          alice_life: 1
        )

      ping_oid = hd(Zones.ids(st, {:hand, :alice}))

      bob_creature_oid =
        Enum.find(Zones.ids(st, :battlefield), fn oid ->
          st.objects[oid].controller_id == :bob and :creature in st.objects[oid].base.types
        end)

      {:awaiting_input, :alice, %Prompt{kind: :choose_targets}, t_st, _} =
        Engine.handle_action(st, :alice, {:cast_spell, ping_oid, %{using: :normal}})

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, p_st, _} =
        Engine.handle_action(t_st, :alice, {:respond, [{:object, bob_creature_oid}]})

      {:ok, stack_st, _} = Engine.handle_action(p_st, :alice, {:respond, :auto_pay})
      {:ok, passed_st, _} = Engine.handle_action(stack_st, :alice, :pass_priority)

      {:awaiting_input, :alice, %Prompt{kind: :pay_optional_cost}, ward_st, _} =
        Engine.handle_action(passed_st, :bob, :pass_priority)

      assert {:error, _} = PaymentPlanner.auto_pay(ward_st, :alice, sources: :auto)
      assert :ok == PaymentPlanner.feasibility(ward_st, :alice, sources: :all_sources)
      assert {:ok, paid_ward, _} = PaymentPlanner.auto_pay(ward_st, :alice, sources: :all_sources)
      assert paid_ward.players.alice.life == 0
    end
  end

  # ============================================================================
  # 5. High-budget search parity grid on small synthetic boards
  # ============================================================================

  describe "parity against high-budget search on small synthetic boards" do
    test "never falsely rejects a payable cast and rejects all provably short painland/ETB boards in 0 steps" do
      bg_pain = painland("BG Painland", [:B, :G])
      rw_pain = painland("RW Painland", [:R, :W])
      wb_pain = painland("WB Painland", [:W, :B])
      forest = basic_land("Forest", :G)
      shock = shockland()
      etb = etb_tapped_land()
      sac = sac_choice_land()
      talisman = life_gain_rock()

      creature_pain =
        card("Creature Pain",
          types: [:land],
          abilities: [
            c_tap(1),
            %{
              id: {:line, 2},
              line: 2,
              kind: :activated,
              mana_ability?: true,
              source_zones: [:battlefield],
              cost: [:tap],
              effect:
                {:seq,
                 [
                   {:add_mana, :R, 1, %{only_for: {:type, :creature}}},
                   {:deal_damage, :controller, 1}
                 ]}
            }
          ]
        )

      boards = [
        {:stable, [bg_pain, bg_pain, bg_pain], []},
        {:stable, [bg_pain, bg_pain, bg_pain], [etb]},
        {:stable, [rw_pain, bg_pain, shock], []},
        {:stable, [rw_pain, bg_pain, shock], [etb]},
        {:stable, [wb_pain, wb_pain, forest], [etb]},
        {:stable, [creature_pain, creature_pain, bg_pain], [etb]},
        {:mixed, [talisman, bg_pain, shock], [etb]},
        {:mixed, [sac, bg_pain], [etb]}
      ]

      spells = [
        spell("Cost 1B", %{B: 1}),
        spell("Cost 2BG", %{B: 1, G: 1, generic: 1}),
        spell("Cost 2GW", %{G: 1, W: 1, generic: 2}),
        spell("Cost 3WW", %{W: 2, generic: 3}),
        spell("Cost RR Creature", %{R: 2}),
        sorcery_spell("Cost RR Sorcery", %{R: 2})
      ]

      for {kind, alice_bf, bob_bf} <- boards, test_spell <- spells do
        {st, _} = setup_board(alice_bf, bob_bf, [test_spell])
        oid = hd(Zones.ids(st, {:hand, :alice}))
        cast = {:cast_spell, oid, %{using: :normal}}
        {actions, stats} = LegalActions.for_player_with_stats(st, :alice)

        {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, pay_st, _} =
          Engine.handle_action(st, :alice, cast)

        {f96, _, r96} =
          PaymentPlanner.feasibility_with_budget(pay_st, :alice,
            sources: :all_sources,
            mode: :witness,
            search_budget: 96
          )

        {f128, _, _} =
          PaymentPlanner.feasibility_with_budget(pay_st, :alice,
            sources: :all_sources,
            mode: :optimal,
            search_budget: 128
          )

        {oracle, _, _} =
          PaymentPlanner.feasibility_with_budget(pay_st, :alice,
            sources: :all_sources,
            mode: :witness,
            search_budget: 10_000
          )

        case oracle do
          :ok ->
            assert cast in actions, "false rejection on #{test_spell.name}"
            refute f96 == {:error, :cannot_pay}
            refute f128 == {:error, :cannot_pay}

          {:error, :cannot_pay} ->
            refute f96 == :ok
            refute f128 == :ok

            if kind == :stable do
              refute cast in actions,
                     "spurious offer on stable impossible board for #{test_spell.name}"

              assert stats.unsure_count == 0
              assert f96 == {:error, :cannot_pay}
              assert r96 == 96
            end

          {:error, {:unsure, _}} ->
            assert cast in actions
        end
      end
    end
  end
end
