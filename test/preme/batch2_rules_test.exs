defmodule Preme.Batch2RulesTest do
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.CardStore
  alias Preme.Characteristics
  alias Preme.Engine
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.IR.Eval
  alias Preme.Oracle.Expectations
  alias Preme.Oracle.Preflight
  alias Preme.Oracle.StepExecutor
  alias Preme.Projection
  alias Preme.Prompt
  alias Preme.Templates

  setup_all do
    {:ok, lib: Templates.load!()}
  end

  defp creature_def(name, opts, lib) do
    text = Keyword.get(opts, :text, "")
    {:ok, abilities} = Templates.compile(text, %{name: name, supertypes: []}, lib)

    %CardDefinition{
      oracle_id: "test-#{name}",
      name: name,
      layout: "normal",
      mana_cost: Keyword.get(opts, :mana_cost, %{generic: 1}),
      mana_value: Keyword.get(opts, :mana_value, 1),
      types: [:creature],
      subtypes: [Keyword.get(opts, :subtype, "Test")],
      colors: Keyword.get(opts, :colors, []),
      power: Keyword.get(opts, :power, 2),
      toughness: Keyword.get(opts, :toughness, 2),
      oracle_text: text,
      abilities: abilities,
      supported?: true
    }
  end

  defp basic_land_def(subtype) do
    %CardDefinition{
      oracle_id: "test-#{subtype}",
      name: subtype,
      layout: "normal",
      supertypes: [:basic],
      types: [:land],
      subtypes: [subtype],
      supported?: true
    }
  end

  defp guildgate_def(name, pair_text, lib) do
    text = "This land enters tapped.\n#{pair_text}"
    {:ok, abilities} = Templates.compile(text, %{name: name, supertypes: []}, lib)

    %CardDefinition{
      oracle_id: "test-#{name}",
      name: name,
      layout: "normal",
      types: [:land],
      subtypes: ["Gate"],
      oracle_text: text,
      abilities: abilities,
      supported?: true
    }
  end

  defp setup_game(alice_spec, bob_spec \\ %{}, step \\ :precombat_main) do
    {:ok, state, labels} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: :alice,
        step: step,
        seed: 7,
        players: %{
          alice: Map.put(alice_spec, :name, "alice"),
          bob: Map.put(bob_spec, :name, "bob")
        }
      })

    {state, labels}
  end

  defp oid_for(state, labels, lbl) do
    Projection.omniscient(state).entity_to_object[labels[lbl]]
  end

  defp pass_both(state) do
    view = Projection.omniscient(state)
    {:ok, s1, _} = Engine.handle_action(state, view.priority_player_id, :pass_priority)
    v1 = Projection.omniscient(s1)
    Engine.handle_action(s1, v1.priority_player_id, :pass_priority)
  end

  test "CR 510.4 / 702.7b: 0-power first striker at step start does not deal regular damage even if pumped later",
       %{lib: lib} do
    fs_zero = creature_def("ZeroFS", [power: 0, toughness: 2, text: "First strike"], lib)

    {state, labels} =
      setup_game(%{battlefield: [%{card_def: fs_zero, label: "z"}]}, %{}, :beginning_of_combat)

    z_oid = oid_for(state, labels, "z")

    {:awaiting_input, :alice, %Prompt{kind: :declare_attackers}, s1, _} = pass_both(state)
    {:ok, s2, _} = Engine.handle_action(s1, :alice, {:respond, %{z_oid => {:player, :bob}}})
    {:awaiting_input, :bob, %Prompt{kind: :declare_blockers}, s3, _} = pass_both(s2)
    {:ok, s4, _} = Engine.handle_action(s3, :bob, {:respond, %{}})

    # First-strike combat damage step begins: ZeroFS is snapshotted in had_first_strike_at_start
    {:ok, s5, _} = pass_both(s4)
    assert Projection.omniscient(s5).combat_damage_step == :first_strike
    assert Projection.omniscient(s5).players[:bob].life == 20

    # Pump ZeroFS with +1/+1 counters before the regular step
    s5_pumped = put_in(s5.objects[z_oid].counters, %{"+1/+1" => 3})
    assert Characteristics.get!(s5_pumped, z_oid).power == 3

    # Advance to regular combat damage step: ZeroFS had first strike at start and lacks double strike -> deals 0!
    {:ok, s6, _} = pass_both(s5_pumped)
    assert Projection.omniscient(s6).combat_damage_step == :regular
    assert Projection.omniscient(s6).players[:bob].life == 20
  end

  test "CR 702.111b menace rejects 1 blocker and accepts 2 blockers", %{lib: lib} do
    menace = creature_def("Menacer", [power: 3, toughness: 3, text: "Menace"], lib)
    b1 = creature_def("B1", [power: 1, toughness: 1], lib)
    b2 = creature_def("B2", [power: 1, toughness: 1], lib)

    {state, labels} =
      setup_game(
        %{battlefield: [%{card_def: menace, label: "m"}]},
        %{battlefield: [%{card_def: b1, label: "b1"}, %{card_def: b2, label: "b2"}]},
        :beginning_of_combat
      )

    m_oid = oid_for(state, labels, "m")
    b1_oid = oid_for(state, labels, "b1")
    b2_oid = oid_for(state, labels, "b2")

    {:awaiting_input, :alice, %Prompt{kind: :declare_attackers}, s1, _} = pass_both(state)
    {:ok, s2, _} = Engine.handle_action(s1, :alice, {:respond, %{m_oid => {:player, :bob}}})
    {:awaiting_input, :bob, %Prompt{kind: :declare_blockers}, s3, _} = pass_both(s2)

    assert {:error, {:menace_requires_two_blockers, ^m_oid}} =
             Engine.handle_action(s3, :bob, {:respond, %{b1_oid => [m_oid]}})

    assert {:ok, _s4, _} =
             Engine.handle_action(s3, :bob, {:respond, %{b1_oid => [m_oid], b2_oid => [m_oid]}})
  end

  test "CR 702.2c + CR 702.19b: deathtouch trampler needs only 1 damage per blocker to trample excess",
       %{lib: lib} do
    dt_trample =
      creature_def("DTTrampler", [power: 4, toughness: 4, text: "Deathtouch, trample"], lib)

    wall = creature_def("BigWall", [power: 0, toughness: 5], lib)

    {state, labels} =
      setup_game(
        %{battlefield: [%{card_def: dt_trample, label: "a"}]},
        %{battlefield: [%{card_def: wall, label: "w"}]},
        :beginning_of_combat
      )

    a_oid = oid_for(state, labels, "a")
    w_oid = oid_for(state, labels, "w")

    {:awaiting_input, :alice, %Prompt{kind: :declare_attackers}, s1, _} = pass_both(state)
    {:ok, s2, _} = Engine.handle_action(s1, :alice, {:respond, %{a_oid => {:player, :bob}}})
    {:awaiting_input, :bob, %Prompt{kind: :declare_blockers}, s3, _} = pass_both(s2)
    {:ok, s4, _} = Engine.handle_action(s3, :bob, {:respond, %{w_oid => [a_oid]}})
    {:awaiting_input, :alice, %Prompt{kind: :assign_combat_damage}, s5, _} = pass_both(s4)

    # 0 to blocker and 4 to player is illegal
    assert {:error, {:trample_less_than_lethal, ^w_oid}} =
             Engine.handle_action(
               s5,
               :alice,
               {:respond, %{a_oid => %{w_oid => 0, {:player, :bob} => 4}}}
             )

    # 1 to blocker and 3 to player is legal with deathtouch, and destroys BigWall via CR 704.5h!
    assert {:ok, s6, _} =
             Engine.handle_action(
               s5,
               :alice,
               {:respond, %{a_oid => %{w_oid => 1, {:player, :bob} => 3}}}
             )

    view = Projection.omniscient(s6)
    assert view.players[:bob].life == 17
    assert view.objects[oid_for(s6, labels, "w")].zone == :graveyard
  end

  test "CR 704.5h / CR 702.12b: indestructible survives deathtouch damage and clears damaged_by_deathtouch? flag",
       %{lib: lib} do
    dt = creature_def("Adder", [power: 1, toughness: 1, text: "Deathtouch"], lib)
    ind = creature_def("Titan", [power: 4, toughness: 4, text: "Indestructible"], lib)

    {state, labels} =
      setup_game(%{battlefield: [%{card_def: dt, label: "dt"}, %{card_def: ind, label: "ind"}]})

    dt_oid = oid_for(state, labels, "dt")
    ind_oid = oid_for(state, labels, "ind")

    {damaged, _} =
      EventPipeline.apply_event(state, %Events.DealDamage{
        source_id: dt_oid,
        target: {:object, ind_oid},
        amount: 1
      })

    assert damaged.objects[ind_oid].damaged_by_deathtouch? == true

    # Run SBAs: Titan survives and its damaged_by_deathtouch? flag is cleared
    {:ok, after_sba, _} = Preme.Turn.grant_priority_with_sba(damaged, :alice, [])
    assert after_sba.objects[ind_oid].zone == :battlefield
    assert after_sba.objects[ind_oid].damaged_by_deathtouch? == false

    # DestroyPermanent event on indestructible creature is also a no-op
    {after_destroy, evs} =
      EventPipeline.apply_event(after_sba, %Events.DestroyPermanent{object_id: ind_oid})

    assert evs == []
    assert after_destroy.objects[ind_oid].zone == :battlefield

    # Indestructible still dies to 0 toughness (CR 704.5f)
    zero_t = put_in(after_destroy.objects[ind_oid].counters, %{"-1/-1" => 4})
    {:ok, after_zero, _} = Preme.Turn.grant_priority_with_sba(zero_t, :alice, [])

    assert Projection.omniscient(after_zero).objects[oid_for(after_zero, labels, "ind")].zone ==
             :graveyard
  end

  test "CR 602.5a / CR 702.10c: creature with haste can tap for mana the turn it enters", %{
    lib: lib
  } do
    hasty_dork =
      creature_def("HastyElf", [power: 1, toughness: 1, text: "Haste\n{T}: Add {G}."], lib)

    {state, labels} =
      setup_game(%{battlefield: [%{card_def: hasty_dork, label: "e", sick?: true}]})

    e_oid = oid_for(state, labels, "e")

    assert {:ok, s1, _} =
             Engine.handle_action(state, :alice, {:activate_ability, e_oid, {:line, 2}})

    assert Projection.omniscient(s1).players[:alice].mana_pool == %{G: 1}
  end

  test "CR 601.2g + :choose_mana: guildgate activated during :pay_mana suspends and restores :pay_mana, and :cancel rolls back",
       %{lib: lib} do
    gate = guildgate_def("TestGate", "{T}: Add {W} or {U}.", lib)
    bird = creature_def("Bird", [mana_cost: %{W: 1}, mana_value: 1, colors: [:white]], lib)

    {state, labels} =
      setup_game(%{
        battlefield: [%{card_def: gate, label: "g"}],
        hand: [%{card_def: bird, label: "b"}]
      })

    g_oid = oid_for(state, labels, "g")
    b_oid = oid_for(state, labels, "b")

    {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, s1, _} =
      Engine.handle_action(state, :alice, {:cast_spell, b_oid})

    {:awaiting_input, :alice, %Prompt{kind: :choose_mana, options: %{allowed: [:W, :U]}}, s2, _} =
      Engine.handle_action(s1, :alice, {:activate_ability, g_oid, {:line, 2}})

    # Illegal mana choice leaves :choose_mana pending
    assert {:error, {:illegal_mana_choice, :C}} = Engine.handle_action(s2, :alice, {:respond, :C})

    # Choosing :W returns to the enclosing :pay_mana prompt with {W: 1} in pool
    {:awaiting_input, :alice, %Prompt{kind: :pay_mana, options: %{pool: %{W: 1}}}, s3, _} =
      Engine.handle_action(s2, :alice, {:respond, :W})

    # Cancelling :pay_mana rolls back both the cast and the Guildgate tap uniformly
    {:ok, rolled_back, [%Events.ActionCancelled{}]} =
      Engine.handle_action(s3, :alice, {:respond, :cancel})

    assert rolled_back == state

    # Completing payment casts Bird cleanly
    {:ok, cast_state, _} = Engine.handle_action(s3, :alice, {:respond, %{pay: %{W: 1}}})
    assert length(Projection.omniscient(cast_state).stack) == 1
  end

  test "CR 601.2h (PIE finding #12): non-mana activated ability re-validates :tap cost after :pay_mana",
       %{lib: lib} do
    # Artifact with both "{T}: Add {C}{C}." (line 1) and "{2}, {T}, Sacrifice this artifact: You gain 17 life." (line 2)
    text = "{T}: Add {C}{C}.\n{2}, {T}, Sacrifice this artifact: You gain 17 life."
    {:ok, abilities} = Templates.compile(text, %{name: "DualArtifact", supertypes: []}, lib)

    art = %CardDefinition{
      oracle_id: "test-dual",
      name: "DualArtifact",
      layout: "normal",
      types: [:artifact],
      oracle_text: text,
      abilities: abilities,
      supported?: true
    }

    {state, labels} = setup_game(%{battlefield: [%{card_def: art, label: "a"}]})
    a_oid = oid_for(state, labels, "a")

    # Start activating line 2 ({2}, {T}, Sacrifice): pauses for :pay_mana
    {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, s1, _} =
      Engine.handle_action(state, :alice, {:activate_ability, a_oid, {:line, 2}})

    # During :pay_mana, tap the artifact itself for {C}{C} via line 1!
    {:awaiting_input, :alice, %Prompt{kind: :pay_mana, options: %{pool: %{C: 2}}}, s2, _} =
      Engine.handle_action(s1, :alice, {:activate_ability, a_oid, {:line, 1}})

    # Now trying to pay {2} MUST fail because the artifact is already tapped and cannot pay {T}!
    assert {:error, :already_tapped} =
             Engine.handle_action(s2, :alice, {:respond, %{pay: %{C: 2}}})

    # Cancelling restores the artifact untapped on battlefield with empty stack
    {:ok, rolled_back, [%Events.ActionCancelled{}]} =
      Engine.handle_action(s2, :alice, {:respond, :cancel})

    assert rolled_back == state
  end

  test "CR 605.3c: mana ability with mana cost cannot be activated to pay its own cost", %{
    lib: lib
  } do
    text = "{1}: Add one mana of any color."
    {:ok, abilities} = Templates.compile(text, %{name: "Filter", supertypes: []}, lib)

    filter = %CardDefinition{
      oracle_id: "test-filter",
      name: "Filter",
      layout: "normal",
      types: [:artifact],
      oracle_text: text,
      abilities: abilities,
      supported?: true
    }

    plains = basic_land_def("Plains")

    {state, labels} =
      setup_game(%{
        battlefield: [%{card_def: filter, label: "f"}, %{card_def: plains, label: "p"}]
      })

    f_oid = oid_for(state, labels, "f")

    {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, s1, _} =
      Engine.handle_action(state, :alice, {:activate_ability, f_oid, {:line, 1}})

    assert {:error, :cannot_activate_mana_ability_for_own_cost} =
             Engine.handle_action(s1, :alice, {:activate_ability, f_oid, {:line, 1}})
  end

  test "D16 contract: cancelling nested :choose_mana or inner :pay_mana returns {:awaiting_input, outer_pid, outer, ...}",
       %{lib: lib} do
    gate = guildgate_def("TestGate", "{T}: Add {W} or {U}.", lib)
    bird = creature_def("Bird", [mana_cost: %{W: 1}, mana_value: 1, colors: [:white]], lib)

    filter_text = "{1}: Add one mana of any color."
    {:ok, f_abs} = Templates.compile(filter_text, %{name: "Filter", supertypes: []}, lib)

    filter = %CardDefinition{
      oracle_id: "test-filter2",
      name: "Filter",
      layout: "normal",
      types: [:artifact],
      oracle_text: filter_text,
      abilities: f_abs,
      supported?: true
    }

    {state, labels} =
      setup_game(%{
        battlefield: [%{card_def: gate, label: "g"}, %{card_def: filter, label: "f"}],
        hand: [%{card_def: bird, label: "b"}]
      })

    g_oid = oid_for(state, labels, "g")
    f_oid = oid_for(state, labels, "f")
    b_oid = oid_for(state, labels, "b")

    # Outer :pay_mana for Bird
    {:awaiting_input, :alice, %Prompt{kind: :pay_mana} = outer_p, s1, _} =
      Engine.handle_action(state, :alice, {:cast_spell, b_oid})

    # Nested :choose_mana for Guildgate -> :cancel restores outer :pay_mana via {:awaiting_input, ...}
    {:awaiting_input, :alice, %Prompt{kind: :choose_mana}, s2, _} =
      Engine.handle_action(s1, :alice, {:activate_ability, g_oid, {:line, 2}})

    assert {:awaiting_input, :alice, ^outer_p, ^s1, [%Events.ActionCancelled{}]} =
             Engine.handle_action(s2, :alice, {:respond, :cancel})

    # Nested inner :pay_mana for Filter -> :cancel restores outer :pay_mana via {:awaiting_input, ...}
    {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, s3, _} =
      Engine.handle_action(s1, :alice, {:activate_ability, f_oid, {:line, 1}})

    assert {:awaiting_input, :alice, ^outer_p, ^s1, [%Events.ActionCancelled{}]} =
             Engine.handle_action(s3, :alice, {:respond, :cancel})
  end

  test "CR 119.9 / CR 702.15e: lifelink aggregates per source across simultaneous recipients, separate per source",
       %{lib: lib} do
    ll1 = creature_def("LL1", [power: 4, toughness: 4, text: "Lifelink"], lib)
    ll2 = creature_def("LL2", [power: 2, toughness: 2, text: "Lifelink"], lib)
    b1 = creature_def("B1", [power: 1, toughness: 3], lib)
    b2 = creature_def("B2", [power: 1, toughness: 3], lib)

    {state, labels} =
      setup_game(
        %{battlefield: [%{card_def: ll1, label: "ll1"}, %{card_def: ll2, label: "ll2"}]},
        %{battlefield: [%{card_def: b1, label: "b1"}, %{card_def: b2, label: "b2"}]}
      )

    ll1_oid = oid_for(state, labels, "ll1")
    ll2_oid = oid_for(state, labels, "ll2")
    b1_oid = oid_for(state, labels, "b1")
    b2_oid = oid_for(state, labels, "b2")

    # LL1 deals 2 to B1 and 2 to B2 simultaneously; LL2 deals 2 to Bob simultaneously.
    # Expect exactly 2 lifelink LifeChange events: one for LL1 (+4) and one for LL2 (+2).
    {next_state, emitted} =
      EventPipeline.apply_all(state, [
        %Events.DealDamage{
          source_id: ll1_oid,
          target: {:object, b1_oid},
          amount: 2,
          combat?: true
        },
        %Events.DealDamage{
          source_id: ll1_oid,
          target: {:object, b2_oid},
          amount: 2,
          combat?: true
        },
        %Events.DealDamage{source_id: ll2_oid, target: {:player, :bob}, amount: 2, combat?: true}
      ])

    lifelink_evs =
      Enum.filter(emitted, &match?(%Events.LifeChange{reason: :lifelink}, &1))

    assert [
             %Events.LifeChange{player_id: :alice, delta: 4, source_id: ^ll1_oid},
             %Events.LifeChange{player_id: :alice, delta: 2, source_id: ^ll2_oid}
           ] = lifelink_evs

    assert Projection.omniscient(next_state).players[:alice].life == 26
  end

  test "Preme.IR.Eval covers arithmetic, boolean, and all subject expressions via Characteristics/LKI",
       %{lib: lib} do
    bear = creature_def("Bear", [power: 2, toughness: 2], lib)
    {state, labels} = setup_game(%{battlefield: [%{card_def: bear, label: "b"}]})
    b_oid = oid_for(state, labels, "b")
    ctx = %{source_object_id: b_oid, controller_id: :alice, x_value: 3}

    # ValueExpr arithmetic
    assert Eval.eval_int(state, {:add, {:mul, :x, 2}, {:neg, 1}}, ctx) == 5
    assert Eval.eval_int(state, {:sub, {:max, 4, 7}, {:min, 2, 9}}, ctx) == 5

    # CondExpr boolean logic
    assert Eval.eval_bool(state, {:and, [{:cmp, :eq, :x, 3}, {:cmp, :gt, 5, 2}]}, ctx) == true
    assert Eval.eval_bool(state, {:or, [{:cmp, :lt, 5, 2}, {:not, false}]}, ctx) == true
    assert Eval.eval_bool(state, {:cmp, :neq, 2, 2}, ctx) == false
    assert Eval.eval_bool(state, {:cmp, :lte, 3, 3}, ctx) == true
    assert Eval.eval_bool(state, {:cmp, :gte, 4, 3}, ctx) == true

    # SubjectExpr forms
    assert Eval.resolve_objects(state, :self, ctx) == [b_oid]
    assert Eval.resolve_players(state, :controller, ctx) == [:alice]
    assert Eval.resolve_players(state, :owner, ctx) == [:alice]
    assert Eval.resolve_players(state, :active_player, ctx) == [:alice]
    assert Eval.resolve_players(state, :each_player, ctx) == [:alice, :bob]
    assert Eval.resolve_players(state, :each_opponent, ctx) == [:bob]
    assert Eval.resolve_players(state, {:controller_of, :self}, ctx) == [:alice]
    assert Eval.resolve_players(state, {:owner_of, :self}, ctx) == [:alice]

    # LKI fallback once object leaves battlefield
    {after_move, _} =
      EventPipeline.apply_event(state, %Events.MoveZone{
        object_id: b_oid,
        to: {:graveyard, :alice},
        controller_id: :alice,
        reason: :destroy
      })

    assert Eval.resolve_players(after_move, {:controller_of, :self}, ctx) == [:alice]
    assert Eval.resolve_players(after_move, {:owner_of, :self}, ctx) == [:alice]
  end

  test "Adapter strictness: unused activate.mana/cast.pay, duplicate legendary bf+hand, and unknown subtypes keys",
       %{lib: lib} do
    # Unused activate.mana on non-choice mana ability (Forest) must fail
    forest = basic_land_def("Forest")
    zero_spell = creature_def("Zero", [mana_cost: %{}, mana_value: 0], lib)

    {state, labels} =
      setup_game(%{
        battlefield: [%{card_def: forest, label: "f"}],
        hand: [%{card_def: zero_spell, label: "z"}]
      })

    assert {:fail, msg1} =
             StepExecutor.run_steps(
               state,
               [%{"activate" => %{"card" => "f", "line" => 1, "mana" => "G"}}],
               labels
             )

    assert msg1 =~ "unused answer"

    # Unused non-empty cast.pay on 0-cost spell must fail (empty pay: [] is allowed for 0-cost spells)
    assert {:fail, msg2} =
             StepExecutor.run_steps(
               state,
               [%{"cast" => %{"card" => "z", "pay" => ["f"]}}],
               labels
             )

    assert msg2 =~ "unused answer"

    # Unknown subtypes map key must fail in Expectations
    assert {:fail, msg3} =
             Expectations.check(
               state,
               %{"f" => %{"subtypes" => %{"bogus" => ["Forest"]}}},
               labels,
               %{}
             )

    assert msg3 =~ "unknown key"

    # Preflight allows duplicate legendaries (CR 704.5j supported in Batch 6)
    # and still blocks unknown subtypes expect keys.
    legend = %CardDefinition{
      oracle_id: "test-leg",
      name: "Legend One",
      layout: "normal",
      supertypes: [:legendary],
      types: [:creature],
      subtypes: ["God"],
      power: 4,
      toughness: 4,
      supported?: true
    }

    plains = basic_land_def("Plains")
    store = CardStore.new([legend, plains])

    dup_scenario = %{
      "setup" => %{
        "alice" => %{
          "battlefield" => ["Legend One"],
          "hand" => ["Legend One"]
        }
      },
      "steps" => []
    }

    assert :ok = Preflight.check(dup_scenario, store)

    bad_sub_scenario = %{
      "setup" => %{"alice" => %{"battlefield" => [%{"l" => "Legend One"}]}},
      "steps" => [%{"expect" => %{"l" => %{"subtypes" => %{"extra" => ["God"]}}}}]
    }

    assert {:blocked, msg5} = Preflight.check(bad_sub_scenario, store)
    assert msg5 =~ "unsupported subtypes expect key"
  end
end
