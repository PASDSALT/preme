defmodule Preme.AnnouncementRefreshTest do
  use ExUnit.Case, async: true
  alias Preme.{CardDefinition, Engine, Projection, Zones}

  defp card(name, attrs) do
    struct!(
      CardDefinition,
      [oracle_id: name, name: name, layout: "normal", supported?: true] ++ attrs
    )
  end

  defp announcement(abilities, kind \\ :spell) do
    spell =
      card("Choice",
        types: if(kind == :spell, do: [:sorcery], else: [:artifact]),
        mana_cost: %{generic: 0},
        mana_value: 0,
        abilities: abilities
      )

    zone = if kind == :spell, do: :hand, else: :battlefield

    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob, :carol],
        active_player_id: :alice,
        step: :precombat_main,
        seed: 17,
        players: %{
          alice: %{zone => [%{card_def: spell}]},
          bob: %{},
          carol: %{
            battlefield: [%{card_def: card("Target", types: [:creature], power: 2, toughness: 2)}]
          }
        }
      })

    action =
      case kind do
        :spell ->
          {:cast_spell, hd(Zones.ids(s, {:hand, :alice}))}

        :activated ->
          source = Enum.find(Zones.ids(s, :battlefield), &(s.objects[&1].controller_id == :alice))
          {:activate_ability, source, {:line, 1}}
      end

    {:awaiting_input, :alice, _, next, _} = Engine.handle_action(s, :alice, action)
    next
  end

  defp modal(count, kind) do
    target = %Preme.TargetSpec{id: :t1, filter: {:and, [:permanent, {:type, :creature}]}}

    modes = [
      %Preme.ModeSpec{
        id: 1,
        label: "Destroy",
        targets: [target],
        effect: {:destroy, {:slot, :t1}}
      },
      %Preme.ModeSpec{id: 2, label: "Gain", effect: {:change_life, :gain, :controller, 1}}
    ]

    announcement(
      [
        %{
          kind: kind,
          cost: [],
          source_zones: [:battlefield],
          id: {:line, 1},
          line: 1,
          targets: [],
          modes: modes,
          mode_count: count,
          effect: nil
        }
      ],
      kind
    )
  end

  test "losing a required mode cancels once and preserves the departure" do
    pending = modal(2, :spell)
    assert %{kind: :choose_modes} = Projection.describe_prompt(pending, :alice)
    [stack_id] = Zones.ids(pending, :stack)
    entity = pending.objects[stack_id].entity_id
    assert {:ok, restored, events} = Engine.handle_action(pending, :carol, :concede)
    assert restored.players.carol.lost?
    assert Zones.ids(restored, :stack) == []
    assert [hand_id] = Zones.ids(restored, {:hand, :alice})
    assert restored.objects[hand_id].entity_id == entity
    refute restored.pending_prompt

    assert [%{player_id: :alice, entity_id: ^entity}] =
             Enum.filter(events, &is_struct(&1, Preme.Events.ActionCancelled))
  end

  for kind <- [:spell, :activated] do
    test "a departure refreshes #{kind} modes with the same question ID" do
      state = modal(1, unquote(kind))

      %{id: id, kind: :choose_modes, choice_spec: {:subset, %{candidates: before}}} =
        Projection.describe_prompt(state, :alice)

      assert Enum.map(before, & &1.value) == [1, 2]
      assert {:awaiting_input, :alice, _, live, _} = Engine.handle_action(state, :carol, :concede)

      assert %{id: ^id, choice_spec: {:subset, %{candidates: [%{value: 2}]}}} =
               Projection.describe_prompt(live, :alice)

      assert {:error, :invalid_modes} = Engine.handle_action(live, :alice, {:respond, id, 1})
      assert {:ok, _, _} = Engine.handle_action(live, :alice, {:respond, id, 2})
    end
  end

  test "plan positions and sparse cost indices survive departure before or after a plan locks" do
    alt = %{kind: :alternative_cost, id: {:line, 1}, line: 1, cost: [{:pay_life, 1}]}

    extra = %{
      kind: :additional_cost,
      id: {:line, 2},
      line: 2,
      choice: [
        %{id: :first, cost: [{:pay_life, 2}]},
        %{id: :impossible, cost: [{:sacrifice, {:type, :artifact}, 1}]},
        %{id: :last, cost: [{:pay_life, 3}]}
      ]
    }

    spell = %{
      kind: :spell,
      id: {:line, 3},
      line: 3,
      targets: [],
      effect: {:change_life, :gain, :controller, 1}
    }

    state = announcement([alt, extra, spell])

    %{id: id, kind: :choose_cast_plan, choice_spec: {:one_of, plans}} =
      Projection.describe_prompt(state, :alice)

    assert Enum.map(plans, & &1.value) == [0, 1]

    for stage <- [:plan, :cost], plan <- plans do
      before = refresh_at(state, id, stage == :plan)

      assert {:awaiting_input, :alice, _, cost, _} =
               Engine.handle_action(before, :alice, {:respond, id, plan.value})

      %{id: cost_id, kind: :choose_additional_cost} = Projection.describe_prompt(cost, :alice)
      live = refresh_at(cost, cost_id, stage == :cost)
      %{choice_spec: {:one_of, options}} = Projection.describe_prompt(live, :alice)
      assert Enum.map(options, & &1.value) == [0, 2]

      assert {:error, :invalid_additional_cost_choice} =
               Engine.handle_action(live, :alice, {:respond, cost_id, 1})

      for option <- options do
        assert {:ok, paid, _} =
                 Engine.handle_action(live, :alice, {:respond, cost_id, option.value})

        assert paid.players.alice.life == 20 - plan.value - if(option.value == 0, do: 2, else: 3)
      end
    end
  end

  defp refresh_at(state, _, false), do: state

  defp refresh_at(state, id, true) do
    assert {:awaiting_input, :alice, %{id: ^id}, live, _} =
             Engine.handle_action(state, :carol, :concede)

    assert Projection.describe_prompt(state, :alice) == Projection.describe_prompt(live, :alice)
    live
  end

  test "a conditional alternative disappears when the only qualifying player leaves" do
    alt = %{
      kind: :alternative_cost,
      id: {:line, 1},
      line: 1,
      cost: [{:pay_life, 1}],
      condition:
        {:any_player_satisfies, :any_player, {:controls_count_cmp, {:type, :creature}, :gte, 1}}
    }

    spell = %{
      kind: :spell,
      id: {:line, 2},
      line: 2,
      targets: [],
      effect: {:change_life, :gain, :controller, 1}
    }

    other = %{alt | id: {:line, 3}, line: 3, cost: [{:pay_life, 4}]} |> Map.delete(:condition)
    state = announcement([alt, other, spell])
    %{id: id, choice_spec: {:one_of, plans}} = Projection.describe_prompt(state, :alice)
    assert Enum.map(plans, & &1.value) == [0, 1, 2]
    assert {:awaiting_input, :alice, _, live, _} = Engine.handle_action(state, :carol, :concede)

    # The second alternative cannot inherit a cheaper plan's stale answer.
    for stale <- [1, {:alternative, 1}] do
      assert {:error, :invalid_cast_plan} =
               Engine.handle_action(live, :alice, {:respond, id, stale})
    end

    assert %{id: ^id, choice_spec: {:one_of, [%{value: 0}, %{value: 2}]}} =
             Projection.describe_prompt(live, :alice)

    for valid <- [2, {:alternative, 2}, :alternative] do
      assert {:ok, paid, _} = Engine.handle_action(live, :alice, {:respond, id, valid})
      assert paid.players.alice.life == 16
    end

    state = announcement([alt, spell])

    assert %{id: id, kind: :choose_cast_plan, choice_spec: {:one_of, [%{value: 0}, %{value: 1}]}} =
             Projection.describe_prompt(state, :alice)

    assert {:awaiting_input, :alice, _, live, _} = Engine.handle_action(state, :carol, :concede)

    assert %{id: ^id, choice_spec: {:one_of, [%{value: 0}]}} =
             Projection.describe_prompt(live, :alice)

    for stale <- [1, :alternative, {:alternative, 1}] do
      assert {:error, :invalid_cast_plan} =
               Engine.handle_action(live, :alice, {:respond, id, stale})
    end

    assert {:ok, paid, _} = Engine.handle_action(live, :alice, {:respond, id, 0})
    assert paid.players.alice.life == 20
  end

  test "refreshing a nested spell payment stops at its own commit instead of paying the outer prompt" do
    outer_rig =
      card("OuterRig",
        types: [:artifact],
        mana_cost: %{},
        mana_value: 0,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            source_zones: [:battlefield],
            cost: [{:mana, %{generic: 3}}, :tap],
            targets: [],
            effect: {:add_mana, :C, 1}
          }
        ]
      )

    caster_rig =
      card("CasterRig",
        types: [:artifact],
        mana_cost: %{},
        mana_value: 0,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            source_zones: [:battlefield],
            cost: [:tap],
            targets: [],
            effect:
              {:seq,
               [
                 {:cast_from_objects, :controller, {:objects_in, :your_hand, :card},
                  %{from_zone: :hand, without_paying?: true, max_casts: 1}},
                 {:add_mana, :C, 1}
               ]}
          }
        ]
      )

    taxed =
      card("Taxed",
        types: [:sorcery],
        mana_cost: %{generic: 2},
        mana_value: 2,
        abilities: [
          %{id: {:line, 1}, line: 1, kind: :additional_cost, cost: [{:mana, %{generic: 1}}]},
          %{
            id: {:line, 2},
            line: 2,
            kind: :spell,
            targets: [],
            effect: {:change_life, :gain, :controller, 1}
          }
        ]
      )

    {:ok, state, labels} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob, :carol],
        active_player_id: :alice,
        step: :precombat_main,
        seed: 17,
        players: %{
          alice: %{
            battlefield: [
              %{card_def: outer_rig, label: "outer"},
              %{card_def: caster_rig, label: "caster"}
            ],
            hand: [%{card_def: taxed}]
          },
          bob: %{},
          carol: %{}
        }
      })

    alice = %{
      state.players.alice
      | mana_pool: Preme.ManaPool.add(state.players.alice.mana_pool, :C, 1)
    }

    start_state = %{state | players: %{state.players | alice: alice}}

    oid = fn label ->
      eid = Map.fetch!(labels, label)
      Enum.find_value(start_state.objects, fn {id, o} -> if o.entity_id == eid, do: id end)
    end

    outer_oid = oid.("outer")
    caster_oid = oid.("caster")

    {:awaiting_input, :alice, _outer_p, state, _} =
      Engine.handle_action(start_state, :alice, {:activate_mana_ability, outer_oid, {:line, 1}})

    {:awaiting_input, :alice, cast_choice, state, _} =
      Engine.handle_action(state, :alice, {:activate_mana_ability, caster_oid, {:line, 1}})

    [taxed_oid] = cast_choice.options.cards

    {:awaiting_input, :alice, taxed_p, state, _} =
      Engine.handle_action(state, :alice, {:respond, {:cast, taxed_oid}})

    # Alice has {C: 1}, enough to commit Taxed, though outer_rig needs {3}.
    # Carol conceding must keep Taxed's payment open rather than failing on outer_rig.
    assert {:awaiting_input, :alice, %{id: id, kind: :pay_mana}, live, _} =
             Engine.handle_action(state, :carol, :concede)

    assert id == taxed_p.id

    # Auto-paying Taxed commits Taxed before outer_rig refreshes and cancels on resume.
    assert {:ok, done, events} = Engine.handle_action(live, :alice, {:respond, :auto_pay})
    assert done.players.carol.lost?
    assert Enum.any?(events, &match?(%Preme.Events.CastSpell{}, &1))

    assert Enum.any?(
             events,
             &match?(
               %Preme.Events.ActionCancelled{action: {:mana_ability, ^outer_oid, {:line, 1}}},
               &1
             )
           )

    # Full Playtest.Session run from priority tracks nested frames and attributes cancellation to OuterRig
    session = Preme.Playtest.Session.new()

    {{:ok, s1, _}, _, session} =
      Preme.Playtest.Session.run(
        session,
        start_state,
        :alice,
        {:activate_mana_ability, outer_oid, {:line, 1}}
      )

    {{:ok, s2, _}, _, session} =
      Preme.Playtest.Session.run(
        session,
        s1,
        :alice,
        {:activate_mana_ability, caster_oid, {:line, 1}}
      )

    [t_oid] = s2.pending_prompt.options.cards

    {{:ok, s3, _}, _, session} =
      Preme.Playtest.Session.run(
        session,
        s2,
        :alice,
        {:respond, s2.pending_prompt.id, {:cast, t_oid}}
      )

    {{:ok, s4, _}, _, session} = Preme.Playtest.Session.run(session, s3, :carol, :concede)

    {{:ok, _, _}, rec, session} =
      Preme.Playtest.Session.run(session, s4, :alice, {:respond, s4.pending_prompt.id, :auto_pay})

    assert {:cancelled, %{root_attempt: 1, rolled_back_attempts: [1, 2, 3, 5]}} = rec.outcome
    assert MapSet.member?(session.cancelled, {:activate_mana_ability, outer_oid, {:line, 1}})
    refute MapSet.member?(session.cancelled, {:respond, s4.pending_prompt.id, :auto_pay})
  end

  describe "Playtest.Session nested mana rollback attribution (recording handoff)" do
    @describetag :tmp_dir

    defp rig_caster_fixture(rig_counters, line2_effect \\ {:add_mana, :C, 1}) do
      counter = {:remove_counters, :self, "+1/+1", 1}

      ability = fn line, cost, eff ->
        %{
          id: {:line, line},
          line: line,
          kind: :activated,
          source_zones: [:battlefield],
          cost: cost,
          targets: [],
          effect: eff
        }
      end

      rig =
        card("Rig",
          oracle_id: "rig",
          types: [:artifact],
          mana_cost: %{},
          mana_value: 0,
          abilities: [
            ability.(1, [{:mana, %{generic: 1}}, counter], {:add_mana, :C, 1}),
            ability.(2, [counter], line2_effect)
          ]
        )

      cast =
        {:cast_from_objects, :controller, {:objects_in, :your_hand, :card},
         %{from_zone: :hand, without_paying?: true, max_casts: 1}}

      free = ability.(1, [counter], {:seq, [cast, {:add_mana, :C, 1}]})

      caster = %{rig | name: "Caster", oracle_id: "caster", abilities: [free]}

      tax =
        card("Tax",
          oracle_id: "tax",
          types: [:sorcery],
          mana_cost: %{generic: 2},
          mana_value: 2,
          abilities: [
            %{id: {:line, 1}, line: 1, kind: :additional_cost, cost: [{:mana, %{generic: 1}}]},
            %{
              id: {:line, 2},
              line: 2,
              kind: :spell,
              targets: [],
              effect: {:change_life, :gain, :controller, 1}
            }
          ]
        )

      store = Preme.CardStore.new([rig, tax, caster])

      {:ok, state, _} =
        Engine.from_setup(%{
          turn_order: [:a, :b, :c],
          players: %{
            a: %{
              hand: [%{card_def: tax}],
              battlefield: [
                %{card_def: caster, counters: %{"+1/+1" => 1}},
                %{card_def: rig, counters: %{"+1/+1" => rig_counters}}
              ]
            },
            b: %{},
            c: %{}
          },
          seed: 7
        })

      %{"caster" => caster_oid, "rig" => rig_oid} =
        Map.new(state.zones[:battlefield], fn id -> {state.objects[id].definition_id, id} end)

      {state, store, rig_oid, caster_oid}
    end

    defp run_actions(state, store, actions, session \\ Preme.Playtest.Session.new()) do
      Enum.reduce(actions, {state, session, [], []}, fn {pid, raw_action}, {g, s, recs, roots} ->
        action =
          case raw_action do
            :cast -> {:respond, g.pending_prompt.id, {:cast, hd(g.pending_prompt.options.cards)}}
            :pay -> {:respond, g.pending_prompt.id, :auto_pay}
            :done -> {:respond, g.pending_prompt.id, :done}
            :cancel -> {:respond, g.pending_prompt.id, :cancel}
            other -> other
          end

        {{:ok, next, _evs}, rec, next_s} =
          Preme.Playtest.Session.run(s, g, pid, action,
            card_store: store,
            source: :policy,
            decision_ref: s.index + 1
          )

        {next, next_s, recs ++ [rec], roots ++ [Enum.map(next_s.frames, & &1.root)]}
      end)
    end

    test "six-action fixture attributes root 1, exact children [1, 2, 3, 4, 6], sink, and v4 bundle",
         %{tmp_dir: dir} do
      {state, store, rig_oid, caster_oid} = rig_caster_fixture(1)

      {:ok, sink_pid} = Agent.start_link(fn -> [] end)

      session =
        Preme.Playtest.Session.new(on_attempt: fn rec -> Agent.update(sink_pid, &[rec | &1]) end)

      actions = [
        {:a, {:activate_mana_ability, rig_oid, {:line, 1}}},
        {:a, {:activate_mana_ability, caster_oid, {:line, 1}}},
        {:a, :cast},
        {:a, {:activate_mana_ability, rig_oid, {:line, 2}}},
        {:c, :concede},
        {:a, :pay}
      ]

      {final, session, recs, frame_roots} = run_actions(state, store, actions, session)

      assert frame_roots == [[1], [2, 1], [3, 2, 1], [3, 2, 1], [3, 2, 1], []]
      assert final.players.c.lost?
      assert final.zones[:stack] == []
      assert length(final.zones[{:hand, :a}]) == 1
      assert final.objects[rig_oid].counters["+1/+1"] == 1
      assert final.objects[caster_oid].counters["+1/+1"] == 1

      assert {:cancelled, %{root_attempt: 1, rolled_back_attempts: [1, 2, 3, 4, 6]}} =
               session.last.outcome

      assert session.cancelled == MapSet.new([{:activate_mana_ability, rig_oid, {:line, 1}}])

      # Synchronous sink received paired :started + final records matching attempt 6
      sink_records = sink_pid |> Agent.get(&Enum.reverse/1)
      assert length(sink_records) == 12
      assert List.last(sink_records) == session.last

      # Persisted v4 bundle preserves exact rollback metadata and replays identically
      result = %{
        seed: 7,
        turn_order: [:a, :b, :c],
        status: :step_limit,
        outcome: nil,
        steps: session.step,
        turns: final.turn_number,
        findings: [],
        audit_flags: %{},
        transcript: [],
        attempts: recs,
        action_log: Enum.map(recs, &{&1.player_id, &1.action})
      }

      path = Preme.Playtest.Reproducer.save_bundle(dir, %{a: [], b: [], c: []}, result)
      bundle = path |> File.read!() |> :erlang.binary_to_term([:safe])
      assert bundle.version == 4

      {_, replayed_session, replayed_recs, _} =
        Enum.reduce(bundle.attempts, {state, Preme.Playtest.Session.new(), [], []}, fn exp,
                                                                                       {g, s, acc,
                                                                                        _} ->
          {{:ok, next, _}, rec, next_s} =
            Preme.Playtest.Session.run(s, g, exp.player_id, exp.action,
              card_store: store,
              source: exp.source,
              decision_ref: exp.decision_ref
            )

          keys = [
            :attempt_index,
            :step_before,
            :step_after,
            :prompt_id,
            :prompt_kind,
            :recovery_of,
            :outcome
          ]

          assert Map.take(rec, keys) == Map.take(exp, keys)
          {next, next_s, acc ++ [rec], []}
        end)

      assert List.last(replayed_recs).outcome ==
               {:cancelled, %{root_attempt: 1, rolled_back_attempts: [1, 2, 3, 4, 6]}}

      assert replayed_session.cancelled ==
               MapSet.new([{:activate_mana_ability, rig_oid, {:line, 1}}])
    end

    test "cancelling Tax before activating any mana rolls back only the cast" do
      {state, store, rig, caster} = rig_caster_fixture(1)

      {_, session, _, _} =
        run_actions(state, store, [
          {:a, {:activate_mana_ability, rig, {:line, 1}}},
          {:a, {:activate_mana_ability, caster, {:line, 1}}},
          {:a, :cast},
          {:a, :cancel}
        ])

      assert {:cancelled, %{root_attempt: 3, rolled_back_attempts: [3]}} = session.last.outcome
    end

    test "cancelling inner Tax directly attributes root 3 and keeps Caster and Rig open" do
      {state, store, rig_oid, caster_oid} = rig_caster_fixture(1)

      {_s5, session, _recs, _} =
        run_actions(state, store, [
          {:a, {:activate_mana_ability, rig_oid, {:line, 1}}},
          {:a, {:activate_mana_ability, caster_oid, {:line, 1}}},
          {:a, :cast},
          {:a, {:activate_mana_ability, rig_oid, {:line, 2}}},
          {:a, :cancel}
        ])

      assert {:cancelled, %{root_attempt: 3, rolled_back_attempts: [3, 4]}} =
               session.last.outcome

      assert Enum.map(session.frames, & &1.root) == [2, 1]
      refute MapSet.member?(session.cancelled, {:activate_mana_ability, rig_oid, {:line, 1}})
      refute MapSet.member?(session.cancelled, {:activate_mana_ability, caster_oid, {:line, 1}})
    end

    test "declining Caster (:done) while enclosing Rig cancels attributes root 1" do
      # Start with Rig needing {3} mana and Alice having {C: 0} (after Caster +1 -> {C: 1}, unpayable after C concedes).
      rig =
        card("BigRig",
          oracle_id: "big_rig",
          types: [:artifact],
          mana_cost: %{},
          mana_value: 0,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :activated,
              source_zones: [:battlefield],
              cost: [{:mana, %{generic: 3}}],
              targets: [],
              effect: {:add_mana, :C, 1}
            }
          ]
        )

      cast =
        {:cast_from_objects, :controller, {:objects_in, :your_hand, :card},
         %{from_zone: :hand, without_paying?: true, max_casts: 1}}

      caster =
        card("CasterDone",
          oracle_id: "caster_done",
          types: [:artifact],
          mana_cost: %{},
          mana_value: 0,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :activated,
              source_zones: [:battlefield],
              cost: [:tap],
              targets: [],
              effect: {:seq, [cast, {:add_mana, :C, 1}]}
            }
          ]
        )

      spell =
        card("Opt",
          oracle_id: "opt",
          types: [:sorcery],
          mana_cost: %{generic: 0},
          mana_value: 0,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :spell,
              targets: [],
              effect: {:change_life, :gain, :controller, 1}
            }
          ]
        )

      s_store = Preme.CardStore.new([rig, caster, spell])

      {:ok, s0, _} =
        Engine.from_setup(%{
          turn_order: [:a, :b, :c],
          players: %{
            a: %{hand: [%{card_def: spell}], battlefield: [%{card_def: rig}, %{card_def: caster}]},
            b: %{},
            c: %{}
          },
          seed: 7
        })

      %{"big_rig" => big_oid, "caster_done" => cd_oid} =
        Map.new(s0.zones[:battlefield], fn id -> {s0.objects[id].definition_id, id} end)

      {_s, session, _recs, _} =
        run_actions(s0, s_store, [
          {:a, {:activate_mana_ability, big_oid, {:line, 1}}},
          {:a, {:activate_mana_ability, cd_oid, {:line, 1}}},
          {:c, :concede},
          {:a, :done}
        ])

      assert {:cancelled, %{root_attempt: 1, rolled_back_attempts: [1, 2, 4]}} =
               session.last.outcome

      assert session.cancelled == MapSet.new([{:activate_mana_ability, big_oid, {:line, 1}}])
    end

    test "successful nested payment closes completed frames before later cancel or commit" do
      # With 2 counters on Rig, Tax + Caster commit cleanly back to Rig line 1 prompt 1!
      {state, store, rig_oid, caster_oid} = rig_caster_fixture(2)

      {after_nested, session, _recs, roots} =
        run_actions(state, store, [
          {:a, {:activate_mana_ability, rig_oid, {:line, 1}}},
          {:a, {:activate_mana_ability, caster_oid, {:line, 1}}},
          {:a, :cast},
          {:a, {:activate_mana_ability, rig_oid, {:line, 2}}},
          {:a, :pay}
        ])

      # Attempt 5 closed BOTH Tax (frame 3) and Caster (frame 2) cleanly back to Rig (frame 1).
      assert roots == [[1], [2, 1], [3, 2, 1], [3, 2, 1], [1]]
      assert after_nested.pending_prompt.kind == :pay_mana

      # Branch A: cancelling Rig now rolls back Rig + Caster + Tax + Rig line 2 ([1, 2, 3, 4, 5])
      {_, cancel_session, _, _} = run_actions(after_nested, store, [{:a, :cancel}], session)

      assert {:cancelled, %{root_attempt: 1, rolled_back_attempts: [1, 2, 3, 4, 5]}} =
               cancel_session.last.outcome

      # Branch B: paying Rig cleanly clears all frames and cancelled state so later cancels are isolated
      {at_priority, paid_session, _, _} = run_actions(after_nested, store, [{:a, :pay}], session)
      assert at_priority.pending_prompt == nil
      assert paid_session.frames == []
      assert paid_session.cancelled == MapSet.new()
    end

    test "irreversible mana ability inside nested spell cast marks enclosing Caster non-reversible" do
      # Rig line 2 scries 1 (keeping the top card in place so library/RNG stay unchanged!) + adds {C}.
      # Without propagating cast_ctx.non_reversible? in after_cast_costs, Caster would be misclassified reversible.
      scry_and_mana = {:seq, [{:scry, :controller, 1}, {:add_mana, :C, 1}]}
      {state, store, rig_oid, caster_oid} = rig_caster_fixture(1, scry_and_mana)

      lib_card =
        card("Plains", oracle_id: "plains", types: [:land], mana_cost: %{}, mana_value: 0)

      {oid, state} = Preme.GameState.allocate_object_id(state)
      {eid, state} = Preme.GameState.allocate_entity_id(state)
      {ts, state} = Preme.GameState.allocate_timestamp(state)

      lib_obj = %Preme.GameObject{
        object_id: oid,
        entity_id: eid,
        definition_id: "plains",
        owner_id: :a,
        controller_id: :a,
        zone: {:library, :a},
        base: lib_card,
        timestamp: ts
      }

      state =
        state
        |> put_in([Access.key(:objects), oid], lib_obj)
        |> put_in([Access.key(:zones), {:library, :a}], [oid])

      {s4, session, _recs, _} =
        run_actions(state, store, [
          {:a, {:activate_mana_ability, rig_oid, {:line, 1}}},
          {:a, {:activate_mana_ability, caster_oid, {:line, 1}}},
          {:a, :cast},
          {:a, {:activate_mana_ability, rig_oid, {:line, 2}}}
        ])

      assert s4.pending_prompt.kind == :scry
      scry_answer = {:respond, s4.pending_prompt.id, %{top: [oid], bottom: []}}

      {final, session, _recs, _} =
        run_actions(
          s4,
          store,
          [
            {:a, scry_answer},
            {:c, :concede},
            {:a, :pay}
          ],
          session
        )

      # Rig line 1 cancels, but Caster (and Tax + Rig line 2) MUST be retained because
      # Rig line 2 performed an irreversible scry during Tax's payment!
      assert {:cancelled, %{root_attempt: 1, rolled_back_attempts: [1]}} = session.last.outcome
      assert length(final.zones[:stack]) == 1
      assert final.zones[{:hand, :a}] == []
      assert final.objects[rig_oid].counters == %{}
    end

    test "cancelling inner Tax propagates kept non-reversible mana ability into enclosing Caster (CR 734.1)" do
      scry_and_mana = {:seq, [{:scry, :controller, 1}, {:add_mana, :C, 1}]}
      {state, store, rig_oid, caster_oid} = rig_caster_fixture(1, scry_and_mana)

      lib_card =
        card("Plains", oracle_id: "plains", types: [:land], mana_cost: %{}, mana_value: 0)

      {oid, state} = Preme.GameState.allocate_object_id(state)
      {eid, state} = Preme.GameState.allocate_entity_id(state)
      {ts, state} = Preme.GameState.allocate_timestamp(state)

      lib_obj = %Preme.GameObject{
        object_id: oid,
        entity_id: eid,
        definition_id: "plains",
        owner_id: :a,
        controller_id: :a,
        zone: {:library, :a},
        base: lib_card,
        timestamp: ts
      }

      state =
        state
        |> put_in([Access.key(:objects), oid], lib_obj)
        |> put_in([Access.key(:zones), {:library, :a}], [oid])

      # Activate Rig line 1 -> Caster -> cast Tax -> Rig line 2 (scry 1) -> answer scry
      {s4, session, _recs, _} =
        run_actions(state, store, [
          {:a, {:activate_mana_ability, rig_oid, {:line, 1}}},
          {:a, {:activate_mana_ability, caster_oid, {:line, 1}}},
          {:a, :cast},
          {:a, {:activate_mana_ability, rig_oid, {:line, 2}}}
        ])

      assert s4.pending_prompt.kind == :scry
      scry_answer = {:respond, s4.pending_prompt.id, %{top: [oid], bottom: []}}

      # Cancel Tax directly (retaining irreversible Rig line 2!), decline Caster (:done),
      # then cancel outer Rig line 1:
      # - Rig line 2 (irreversible scry) MUST remain retained (0 counters, {C: 1})
      # - Caster (whose prefix + suffix are both reversible and independent of Rig line 2)
      #   MUST be rolled back cleanly as a whole (restoring Caster's +1/+1 counter and undoing its {C: 1})!
      {final, session, _recs, _} =
        run_actions(
          s4,
          store,
          [
            {:a, scry_answer},
            {:a, :cancel},
            {:a, :done},
            {:a, :cancel}
          ],
          session
        )

      assert final.pending_prompt == nil
      assert final.objects[rig_oid].counters == %{}
      assert final.objects[caster_oid].counters == %{"+1/+1" => 1}
      assert final.players.a.mana_pool.mana[:C] == 1

      assert {:cancelled, %{root_attempt: 1, rolled_back_attempts: rolled_back}} =
               session.last.outcome

      assert 1 in rolled_back
      assert 2 in rolled_back
      refute 4 in rolled_back
      refute 5 in rolled_back
    end

    test "Session.undo records reversed child mana ability inside a retained parent mana ability" do
      optional =
        {:may_pay_cost, :controller, [{:mana, %{generic: 1}}],
         %{if_paid: {:add_mana, :G, 2}, if_not_paid: nil}}

      rig =
        card("Rig",
          oracle_id: "rig_child",
          types: [:artifact],
          mana_cost: %{},
          mana_value: 0,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :activated,
              source_zones: [:battlefield],
              cost: [:tap],
              targets: [],
              effect: {:seq, [optional, optional, {:add_mana, :C, 1}]}
            }
          ]
        )

      forest =
        card("Forest",
          oracle_id: "forest_child",
          types: [:land],
          subtypes: ["Forest"],
          mana_cost: %{},
          mana_value: 0
        )

      mountain =
        card("Mountain",
          oracle_id: "mountain_child",
          types: [:land],
          subtypes: ["Mountain"],
          mana_cost: %{},
          mana_value: 0
        )

      dragon =
        card("Dragon",
          oracle_id: "dragon_child",
          types: [:creature],
          mana_cost: %{R: 2, generic: 4},
          mana_value: 6,
          power: 5,
          toughness: 5
        )

      store = Preme.CardStore.new([rig, forest, mountain, dragon])

      {:ok, state, labels} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob],
          active_player_id: :alice,
          step: :precombat_main,
          seed: 7,
          players: %{
            alice: %{
              battlefield: [
                %{card_def: rig, label: "rig"},
                %{card_def: forest, label: "one"},
                %{card_def: mountain, label: "two"}
              ],
              hand: [%{card_def: dragon, label: "spell"}]
            },
            bob: %{}
          }
        })

      oid = fn label ->
        eid = Map.fetch!(labels, label)
        Enum.find_value(state.objects, fn {id, o} -> if o.entity_id == eid, do: id end)
      end

      rig_oid = oid.("rig")
      one_oid = oid.("one")
      two_oid = oid.("two")
      spell_oid = oid.("spell")

      {final, session, _recs, _} =
        run_actions(state, store, [
          {:alice, {:cast_spell, spell_oid}},
          {:alice, {:activate_mana_ability, rig_oid, {:line, 1}}},
          {:alice, {:activate_mana_ability, one_oid, {:intrinsic_mana, "Forest"}}},
          {:alice, {:respond, false}},
          {:alice, {:activate_mana_ability, two_oid, {:intrinsic_mana, "Mountain"}}},
          {:alice, {:respond, %{pay: %{R: 1}}}},
          {:alice, {:respond, {:cancel, keep: [rig_oid]}}}
        ])

      refute final.objects[one_oid].tapped?
      assert final.objects[two_oid].tapped?
      assert final.objects[rig_oid].tapped?

      # Attempt 3 (Forest) was a child inside retained Rig (Attempt 2), and MUST be recorded as rolled back!
      assert {:cancelled, %{root_attempt: 1, rolled_back_attempts: rolled_back}} =
               session.last.outcome

      assert 1 in rolled_back
      assert 3 in rolled_back
      refute 2 in rolled_back
      refute 5 in rolled_back
    end
  end
end
