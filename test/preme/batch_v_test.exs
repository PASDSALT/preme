defmodule Preme.BatchVTest do
  use ExUnit.Case, async: true

  alias Preme.CardStore
  alias Preme.Characteristics
  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.Events
  alias Preme.IR.Eval
  alias Preme.LegalActions
  alias Preme.Oracle.Runner
  alias Preme.Oracle.Setup
  alias Preme.Oracle.TokenIndex
  alias Preme.Prompt
  alias Preme.Templates
  alias Preme.Templates.Matcher
  alias Preme.Templates.Normalizer.NormalizedAbility
  alias Preme.TestCardStore

  setup_all do
    {:ok, library} = Templates.load()
    store = TestCardStore.default!()
    {:ok, token_index} = TokenIndex.load_default()
    %{library: library, store: store, token_index: token_index}
  end

  defp build_state(setup_map, store, token_index) do
    {:ok, state, labels} = Setup.build(%{"setup" => setup_map}, store, token_index)
    {state, labels}
  end

  defp live_oid(state, labels, label) do
    eid = Map.fetch!(labels, label)

    state.objects
    |> Enum.find_value(fn {oid, obj} -> if obj.entity_id == eid, do: oid end)
  end

  describe "CR 113.6e / CR 601.3d: conditional flash on a spell" do
    test "Characteristics.source_zones/2 returns [:stack] for self-flash static abilities only" do
      self_flash = %{
        kind: :static,
        filter: :self,
        modifications: [{:layer6, {:grant_keyword, :flash}}],
        condition:
          {:exists,
           {:objects_in, :battlefield,
            {:and, [:permanent, {:subtype, "Spirit"}, {:controller, :you}]}}},
        source_zones: [:battlefield]
      }

      self_shadow = %{
        kind: :static,
        filter: :self,
        modifications: [{:layer6, {:grant_keyword, :shadow}}],
        condition: {:cmp, :eq, {:count, {:objects_in, :your_hand, :card}}, 0},
        source_zones: [:battlefield]
      }

      other_flash = %{
        kind: :static,
        filter: {:and, [:card, {:type, :creature}, {:owner, :you}]},
        modifications: [{:layer6, {:grant_keyword, :flash}}],
        source_zones: [:battlefield]
      }

      aura_flash = %{
        kind: :static,
        filter: {:and, [:attached, {:type, :creature}]},
        modifications: [{:layer6, {:grant_keyword, :flash}}],
        source_zones: [:battlefield]
      }

      emblem_flash = %{
        kind: :static,
        filter: :self,
        modifications: [{:layer6, {:grant_keyword, :flash}}],
        source_zones: [:command]
      }

      assert Characteristics.self_flash_granting_static?(self_flash)
      assert Characteristics.source_zones(self_flash) == [:stack]

      refute Characteristics.self_flash_granting_static?(self_shadow)
      assert Characteristics.source_zones(self_shadow) == [:battlefield]

      refute Characteristics.self_flash_granting_static?(other_flash)
      assert Characteristics.source_zones(other_flash) == [:battlefield]

      refute Characteristics.self_flash_granting_static?(aura_flash)
      assert Characteristics.source_zones(aura_flash) == [:battlefield]

      assert Characteristics.source_zones(emblem_flash) == [:command]
    end

    test "Supernatural Rescue and Crashing Tide compile with source_zones: [:stack] on line 1", %{
      store: store
    } do
      for name <- ["Supernatural Rescue", "Crashing Tide"] do
        {:ok, defn} = CardStore.fetch_by_name(store, name)
        assert defn.supported?
        line1 = Enum.find(defn.abilities, &(&1.line == 1))
        assert line1.kind == :static
        assert line1.filter == :self
        assert line1.modifications == [{:layer6, {:grant_keyword, :flash}}]
        assert line1.source_zones == [:stack]
      end

      # Non-flash static using the same template keeps [:battlefield].
      {:ok, cutthroat} = CardStore.fetch_by_name(store, "Cutthroat il-Dal")
      assert cutthroat.supported?
      line1 = Enum.find(cutthroat.abilities, &(&1.line == 1))
      assert line1.source_zones == [:battlefield]
    end

    test "Crashing Tide (Sorcery) lacks flash in hand, casts on opponent's turn with a Merfolk, and has flash on stack",
         %{store: store, token_index: token_index} do
      {state, labels} =
        build_state(
          %{
            "turn" => %{"active" => "bob", "step" => "precombat_main"},
            "alice" => %{
              "battlefield" => [
                %{"merfolk" => "Brineborn Cutthroat"},
                %{"card" => "Island", "count" => 3}
              ],
              "hand" => [%{"tide" => "Crashing Tide"}]
            },
            "bob" => %{
              "battlefield" => [%{"cub" => "Bear Cub"}]
            }
          },
          store,
          token_index
        )

      tide_oid = live_oid(state, labels, "tide")
      cub_oid = live_oid(state, labels, "cub")

      # CR 113.6e: Lacks flash in hand.
      {:ok, hand_chars} = Characteristics.get(state, tide_oid)
      refute MapSet.member?(hand_chars.keywords, :flash)

      # Pass priority to Alice on Bob's turn; LegalActions admits casting Crashing Tide.
      {:ok, st_alice, _} = Engine.handle_action(state, :bob, :pass_priority)
      legal = LegalActions.for_player(st_alice, :alice)
      assert Enum.any?(legal, &match?({:cast_spell, ^tide_oid, _}, &1))

      # Cast Crashing Tide targeting Bob's Bear Cub.
      {:awaiting_input, :alice, %Prompt{kind: :choose_targets}, st_t, _} =
        Engine.handle_action(st_alice, :alice, {:cast_spell, tide_oid})

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, st_p, _} =
        Engine.handle_action(st_t, :alice, {:respond, [{:object, cub_oid}]})

      {:ok, st_stack, _} = Engine.handle_action(st_p, :alice, {:respond, :auto_pay})

      # CR 113.6e: Has flash on the stack while Alice controls a Merfolk.
      stack_tide_oid = live_oid(st_stack, labels, "tide")
      {:ok, stack_chars} = Characteristics.get(st_stack, stack_tide_oid)
      assert MapSet.member?(stack_chars.keywords, :flash)
    end

    test "Crashing Tide is refused on opponent's turn without a Merfolk and absent from LegalActions",
         %{store: store, token_index: token_index} do
      {state, labels} =
        build_state(
          %{
            "turn" => %{"active" => "bob", "step" => "precombat_main"},
            "alice" => %{
              "battlefield" => [%{"card" => "Island", "count" => 3}],
              "hand" => [%{"tide" => "Crashing Tide"}]
            },
            "bob" => %{
              "battlefield" => [
                %{"merfolk" => "Brineborn Cutthroat"},
                %{"cub" => "Bear Cub"}
              ]
            }
          },
          store,
          token_index
        )

      tide_oid = live_oid(state, labels, "tide")
      {:ok, st_alice, _} = Engine.handle_action(state, :bob, :pass_priority)

      legal = LegalActions.for_player(st_alice, :alice)
      refute Enum.any?(legal, &match?({:cast_spell, ^tide_oid, _}, &1))

      assert {:error, :sorcery_timing_not_active_player} =
               Engine.handle_action(st_alice, :alice, {:cast_spell, tide_oid})
    end

    test "SpecialActions suspend timing respects CR 601.3d self conditional flash", %{
      store: store,
      token_index: token_index
    } do
      {state, labels} =
        build_state(
          %{
            "turn" => %{"active" => "bob", "step" => "precombat_main"},
            "alice" => %{
              "battlefield" => [
                %{"sailor" => "Spectral Sailor"},
                %{"card" => "Plains", "count" => 3}
              ],
              "hand" => [%{"card" => "Riftmarked Knight"}]
            },
            "bob" => %{}
          },
          store,
          token_index
        )

      knight_oid =
        state.objects
        |> Enum.find_value(fn {oid, obj} ->
          if obj.zone == {:hand, :alice}, do: oid
        end)

      # Inject a self conditional-flash static ability onto Riftmarked Knight's base definition.
      flash_ab = %{
        id: {:line, 99},
        line: 99,
        kind: :static,
        filter: :self,
        modifications: [{:layer6, {:grant_keyword, :flash}}],
        condition:
          {:exists,
           {:objects_in, :battlefield,
            {:and, [:permanent, {:subtype, "Spirit"}, {:controller, :you}]}}},
        source_zones: [:stack]
      }

      knight_obj = Map.fetch!(state.objects, knight_oid)
      updated_base = %{knight_obj.base | abilities: [flash_ab | knight_obj.base.abilities]}
      state = put_in(state.objects[knight_oid], %{knight_obj | base: updated_base})

      {:ok, st_alice, _} = Engine.handle_action(state, :bob, :pass_priority)

      # With Spectral Sailor on the battlefield, Alice may suspend at instant speed.
      assert Enum.any?(
               LegalActions.for_player(st_alice, :alice),
               &match?({:special_action, ^knight_oid, :suspend, _}, &1)
             )

      # Without Spectral Sailor, suspend is refused on Bob's turn.
      sailor_oid = live_oid(st_alice, labels, "sailor")
      st_no_spirit = %{st_alice | objects: Map.delete(st_alice.objects, sailor_oid)}

      st_no_spirit =
        put_in(
          st_no_spirit.zones[:battlefield],
          Enum.reject(st_no_spirit.zones[:battlefield], &(&1 == sailor_oid))
        )

      refute Enum.any?(
               LegalActions.for_player(st_no_spirit, :alice),
               &match?({:special_action, ^knight_oid, :suspend, _}, &1)
             )
    end
  end

  describe "CR 107.1b / CR 608.2d: optional counter placement on live :self with X <= 0" do
    test "prompts :confirm_may when :self is live on battlefield even if count <= 0, and puts 0 counters on accept",
         %{store: store, token_index: token_index} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"cub" => %{"card" => "Bear Cub", "counters" => %{"+1/+1" => 2}}}
              ]
            },
            "bob" => %{}
          },
          store,
          token_index
        )

      cub_oid = live_oid(state, labels, "cub")

      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may}, st_prompt, []} =
               VM.run(state, {:may, :controller, {:modify_counters, :add, :self, "+1/+1", -2}}, %{
                 controller_id: :alice,
                 source_object_id: cub_oid
               })

      assert {:ok, st_after, []} = Engine.handle_action(st_prompt, :alice, {:respond, true})
      assert Map.fetch!(st_after.objects, cub_oid).counters == %{"+1/+1" => 2}
    end

    test "still skips :confirm_may when :self has left the battlefield even if count <= 0", %{
      store: store,
      token_index: token_index
    } do
      {state, _labels} = build_state(%{"alice" => %{}, "bob" => %{}}, store, token_index)

      assert {:ok, ^state,
              [%Events.OptionalActionDeclined{player_id: :alice, action: :modify_counters}]} =
               VM.run(state, {:may, :controller, {:modify_counters, :add, :self, "+1/+1", 0}}, %{
                 controller_id: :alice,
                 source_object_id: 999_999
               })
    end
  end

  describe "SCENARIOS.md one-legal-answer rule: empty-candidate combat prompt during pass" do
    test "auto-answers :declare_blockers with %{} during pass when defender has no legal blockers",
         %{store: store, token_index: token_index} do
      scenario = %{
        "id" => "pass-through-empty-declare-blockers",
        "setup" => %{
          "alice" => %{"battlefield" => [%{"cub" => "Bear Cub"}]},
          "bob" => %{}
        },
        "steps" => [
          %{"attack" => ["cub"]},
          %{"pass" => "alice"},
          %{"pass" => "bob"},
          %{"expect" => %{"priority" => "alice", "stack" => []}},
          %{"pass_until" => "combat_damage"},
          %{"expect" => %{"bob" => %{"life" => 18}}}
        ]
      }

      res = Runner.run_scenario(scenario, "inline.yaml", store, token_index)
      assert res.status == :pass, "unexpected failure: #{inspect(res)}"
    end

    test "still fails on pass into :declare_blockers when defender has legal blockers", %{
      store: store,
      token_index: token_index
    } do
      scenario = %{
        "id" => "pass-into-nonempty-declare-blockers-fails",
        "setup" => %{
          "alice" => %{"battlefield" => [%{"cub" => "Bear Cub"}]},
          "bob" => %{"battlefield" => [%{"bob_cub" => "Bear Cub"}]}
        },
        "steps" => [
          %{"attack" => ["cub"]},
          %{"pass" => "alice"},
          %{"pass" => "bob"}
        ]
      }

      res = Runner.run_scenario(scenario, "inline.yaml", store, token_index)
      assert res.status == :fail
      assert res.reason =~ "unanswered prompt :declare_blockers"
    end
  end

  describe "Review fixes: compound self-flash, EOT must-be-blocked, and :or illegal target pruning" do
    test "compound self-flash static abilities split :flash onto :stack and keep other mods on :battlefield",
         %{library: library} do
      mixed_pt_flash = %{
        kind: :static,
        filter: :self,
        modifications: [{:layer7c, {:modify_pt, {1, 1}}}, {:layer6, {:grant_keyword, :flash}}],
        source_zones: [:battlefield]
      }

      refute Characteristics.pure_self_flash_static?(mixed_pt_flash)
      assert Characteristics.self_flash_granting_static?(mixed_pt_flash)
      assert Characteristics.source_zones(mixed_pt_flash) == [:battlefield]

      for {text, expected_bf_mod} <- [
            {"{SELF} gets +1/+1 and has flash as long as you control a Spirit.",
             {:layer7c, {:modify_pt, {1, 1}}}},
            {"{SELF} has flash and flying as long as you control a Spirit.",
             {:layer6, {:grant_keyword, :flying}}}
          ] do
        ab = %NormalizedAbility{line: 1, raw: text, text: text}
        assert {:ok, compiled, _meta} = Matcher.match(library, ab)
        assert compiled.kind == :static_group

        assert [
                 %{
                   kind: :static,
                   filter: :self,
                   modifications: [{:layer6, {:grant_keyword, :flash}}],
                   source_zones: [:stack]
                 },
                 %{
                   kind: :static,
                   filter: :self,
                   modifications: [^expected_bf_mod],
                   source_zones: [:battlefield]
                 }
               ] = compiled.statics
      end
    end

    test "boost_pt_object_and_must_be_blocked_eot matches 'until end of turn' only, not 'until the end of your next turn'",
         %{library: library} do
      eot_text =
        Preme.TestText.line!(:forced_block)

      eot_ab = %NormalizedAbility{line: 1, raw: eot_text, text: eot_text}

      assert {:ok, compiled, meta} = Matcher.match(library, eot_ab, spell_card?: true)
      assert "boost_pt_object_and_must_be_blocked_eot" in meta.template_ids

      assert {:register_effect, :continuous,
              %{
                duration: :until_end_of_turn,
                modifications: [{:layer7c, {:modify_pt, {3, 3}}}, {:rule, :must_be_blocked}]
              }} = compiled.effect

      next_turn_text =
        "Target creature gets +3/+3 until the end of your next turn and must be blocked this turn if able."

      next_turn_ab = %NormalizedAbility{line: 1, raw: next_turn_text, text: next_turn_text}
      assert :nomatch = Matcher.match(library, next_turn_ab, spell_card?: true)
    end

    test "CR 608.2b: illegal target slot in :or drops only that branch so return_self_and_target still returns {SELF}",
         %{library: library, store: store, token_index: token_index} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"hound" => "Bear Cub"},
                %{"ally" => "Savannah Lions"}
              ]
            },
            "bob" => %{}
          },
          store,
          token_index
        )

      hound_oid = live_oid(state, labels, "hound")
      ally_oid = live_oid(state, labels, "ally")

      ctx = %{
        controller_id: :alice,
        source_object_id: hound_oid,
        targets: %{t1: []},
        illegal_targets: %{t1: [{:object, ally_oid}]}
      }

      or_subj = {:objects_in, :battlefield, {:or, [:self, {:same_object, {:slot, :t1}}]}}
      assert Eval.resolve_objects(state, or_subj, ctx) == [hound_oid]
      refute Eval.illegal_target_subject?(or_subj, ctx)

      # :and and :not referencing an illegal slot still yield empty / illegal.
      and_subj = {:objects_in, :battlefield, {:and, [:permanent, {:same_object, {:slot, :t1}}]}}
      not_subj = {:objects_in, :battlefield, {:not, {:same_object, {:slot, :t1}}}}
      assert Eval.resolve_objects(state, and_subj, ctx) == []
      assert Eval.resolve_objects(state, not_subj, ctx) == []
      assert Eval.illegal_target_subject?(and_subj, ctx)
      assert Eval.illegal_target_subject?(not_subj, ctx)

      # Compiled clause returns {SELF} to its owner's hand while leaving the illegal target on the battlefield.
      text = "Return {SELF} and target creature to their owner's hand."
      ab = %NormalizedAbility{line: 1, raw: text, text: text}
      assert {:ok, compiled, _meta} = Matcher.match(library, ab, spell_card?: true)

      assert {:ok, st_after, _evs} = VM.run(state, compiled.effect, ctx)

      assert Map.fetch!(st_after.objects, live_oid(st_after, labels, "hound")).zone ==
               {:hand, :alice}

      assert Map.fetch!(st_after.objects, live_oid(st_after, labels, "ally")).zone == :battlefield
    end
  end
end
