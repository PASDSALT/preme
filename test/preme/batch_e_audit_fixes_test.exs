defmodule Preme.BatchEAuditFixesTest do
  @moduledoc """
  Regression tests for all 8 findings (F1–F8) from the Batch E audit:
    - F1: CR 401.2 / 400.6 — entering-battlefield visibility never exposes
      `players[pid].library.top` when a card enters from index 0 of a library.
    - F2: CR 400.6 — all entering-battlefield objects appear in `for_player/2`
      (`entering_battlefield`), as `:choose_replacement` `source` when affected,
      and agree across `visible_to/2`, `for_player/2`, `filter_events/4`, and
      `Checks`; redirected/prevented land plays or moves make nothing public.
    - F3: CR 113.3 / 702 — one projected ability per ability with its real CR
      kind (Ward/Prowess triggered, Crew activated, Flying/Vigilance static),
      zero duplicates, multi-keyword lines split per keyword, Ward text includes
      its cost on permanent and on stack, and granted Flashback has text.
    - F4: Live & visible projected IDs, LKI names without dead OIDs on `:dies`
      triggers / replacement candidates, and zero hidden-source name/OID/power/
      choices leaks in prompt messages, options, or target descriptions.
    - F5: Check 5 strictness (`:modes` everywhere, non-propagating `:candidates`,
      `:kicker_cost`, `:action`, all `Elixir.*` module atoms, placeholders in
      `legal_actions/2`, and Check 5 running on `legal_actions/2` on prompt states).
    - F6: `Projection.Descriptions` grammar, semantics, non-dropping predicates/
      costs, and exhaustive test over every supported Foundations card.
    - F7: Real-game `Engine.handle_action/3` tests for `:retarget_stack_object`
      (Bolt Bend), `:choose_new_targets` (Teach by Example), `:order_triggers`
      (simultaneous `:dies` triggers), and `PlainDataCheck.check_legal_actions/2`.
    - F8: CR 305.6 intrinsic basic-land mana abilities present in every zone
      (hand, graveyard, exile, battlefield) while functioning only on battlefield
      per CR 113.6.
  """
  use ExUnit.Case, async: true

  alias Preme.Characteristics
  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.Events
  alias Preme.Oracle.Checks
  alias Preme.Oracle.PlainDataCheck
  alias Preme.Oracle.Setup
  alias Preme.Oracle.TokenIndex
  alias Preme.PendingTrigger
  alias Preme.Projection
  alias Preme.Projection.Descriptions
  alias Preme.Projection.Details
  alias Preme.Prompt
  alias Preme.TargetSpec
  alias Preme.TestCardStore
  alias Preme.Triggers

  setup_all do
    store = TestCardStore.default!()
    {:ok, tidx} = TokenIndex.load_default()
    %{store: store, tidx: tidx}
  end

  defp build_state(setup_map, store, tidx \\ nil) do
    {:ok, state, labels} = Setup.build(%{"setup" => setup_map}, store, tidx)
    {state, labels}
  end

  defp obj_id(state, labels, label) do
    eid = Map.fetch!(labels, label)
    Projection.omniscient(state).entity_to_object |> Map.fetch!(eid)
  end

  defp find_ability_id(state, oid, line) do
    {:ok, chars} = Characteristics.get(state, oid)

    case Enum.find(chars.abilities, fn ab ->
           Map.get(ab, :line) == line and Map.get(ab, :kind) in [:activated, :triggered]
         end) do
      nil -> flunk("no activated/triggered ability at line #{line} on #{inspect(chars.name)}")
      ab -> ab.id
    end
  end

  defp find_projected_object(proj, oid) do
    zones =
      proj.battlefield ++
        proj.entering_battlefield ++
        proj.stack ++
        proj.exile ++
        proj.command ++
        Enum.flat_map(Map.values(proj.players), fn p ->
          hand = if is_list(p.hand), do: p.hand, else: []
          hand ++ p.graveyard
        end)

    Enum.find(zones, &(&1.object_id == oid))
  end

  defp pass_both(state) do
    p1 = Projection.omniscient(state).priority_player_id
    {:ok, st1, ev1} = Engine.handle_action(state, p1, :pass_priority)
    assert :ok = Checks.check_transition(state, st1, ev1)
    p2 = Projection.omniscient(st1).priority_player_id
    {st1, Engine.handle_action(st1, p2, :pass_priority)}
  end

  # --- F1 & F2: CR 400.6 and CR 401.2 ---

  describe "F1 & F2: CR 400.6 entering-battlefield visibility & CR 401.2 library privacy" do
    test "F1: Loot picking top-of-library Adaptive Automaton does NOT expose players.alice.library.top",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"loot" => "Loot, Exuberant Explorer"},
                %{"f1" => "Forest"},
                %{"f2" => "Forest"},
                %{"f3" => "Forest"},
                %{"f4" => "Forest"},
                %{"f5" => "Forest"},
                %{"f6" => "Forest"}
              ],
              "library" => [
                %{"automaton" => "Adaptive Automaton"},
                %{"bear" => "Bear Cub"},
                %{"lions" => "Savannah Lions"},
                %{"p1" => "Plains"},
                %{"p2" => "Plains"},
                %{"p3" => "Plains"}
              ]
            },
            "bob" => %{}
          },
          store
        )

      loot_oid = obj_id(state, labels, "loot")
      auto_oid = obj_id(state, labels, "automaton")
      loot_ab_id = find_ability_id(state, loot_oid, 2)

      assert {:awaiting_input, :alice, %Prompt{id: pay_id, kind: :pay_mana}, st_pay, ev_pay} =
               Engine.handle_action(state, :alice, {:activate_ability, loot_oid, loot_ab_id})

      assert :ok = Checks.check_transition(state, st_pay, ev_pay)

      assert {:ok, st_on_stack, ev_stack} =
               Engine.handle_action(st_pay, :alice, {:respond, pay_id, :auto_pay})

      assert :ok = Checks.check_transition(st_pay, st_on_stack, ev_stack)

      {st_pass1,
       {:awaiting_input, :alice, %Prompt{id: pick_id, kind: :choose_objects}, st_pick, ev_pick}} =
        pass_both(st_on_stack)

      assert :ok = Checks.check_transition(st_pass1, st_pick, ev_pick)

      # Pick Adaptive Automaton (sitting at index 0 of Alice's library) -> pauses at :choose_creature_type.
      assert {:awaiting_input, :alice, %Prompt{kind: :choose_creature_type}, st_choose, ev_choose} =
               Engine.handle_action(st_pick, :alice, {:respond, pick_id, [auto_oid]})

      assert :ok = Checks.check_transition(st_pick, st_choose, ev_choose)

      # CR 401.2: library.top MUST NOT be exposed to ANY viewer (position in library stays hidden).
      for viewer <- [:alice, :bob, :spectator] do
        proj = Projection.for_player(st_choose, viewer)
        refute Map.has_key?(proj.players.alice.library, :top)
        assert Map.keys(proj.players.alice.library) == [:count]

        # CR 400.6: Adaptive Automaton IS shown in `entering_battlefield` and `pending_prompt.source`.
        assert [%{object_id: ^auto_oid, name: "Adaptive Automaton"}] = proj.entering_battlefield

        assert %{object_id: ^auto_oid, name: "Adaptive Automaton", hidden?: false} =
                 proj.pending_prompt.source
      end

      assert Projection.visible_to(st_choose, auto_oid) == [:alice, :bob]
    end

    test "F2a: Genesis Wave with opposing counter replacements exposes entering card on :choose_replacement across all surfaces",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"f1" => "Forest"},
                %{"f2" => "Forest"},
                %{"f3" => "Forest"},
                %{"f4" => "Forest"},
                %{"f5" => "Forest"},
                %{"f6" => "Forest"},
                %{"double" => "Doubling Season"}
              ],
              "hand" => [%{"wave" => "Genesis Wave"}],
              "library" => [
                %{"p1" => "Plains"},
                %{"initiate" => "Simic Initiate"},
                %{"p2" => "Plains"}
              ]
            },
            "bob" => %{
              "battlefield" => [%{"halve" => "Vorinclex, Monstrous Raider"}]
            }
          },
          store
        )

      wave_oid = obj_id(state, labels, "wave")
      entrant_oid = obj_id(state, labels, "initiate")

      assert {:awaiting_input, :alice, %Prompt{id: x_id, kind: :choose_x}, st_x, ev_x} =
               Engine.handle_action(state, :alice, {:cast_spell, wave_oid})

      assert :ok = Checks.check_transition(state, st_x, ev_x)

      assert {:awaiting_input, :alice, %Prompt{id: pay_id, kind: :pay_mana}, st_pay, ev_pay} =
               Engine.handle_action(st_x, :alice, {:respond, x_id, 3})

      assert :ok = Checks.check_transition(st_x, st_pay, ev_pay)

      assert {:ok, st_stack, ev_stack} =
               Engine.handle_action(st_pay, :alice, {:respond, pay_id, :auto_pay})

      assert :ok = Checks.check_transition(st_pay, st_stack, ev_stack)

      {st_pass1,
       {:awaiting_input, :alice, %Prompt{id: pick_id, kind: :choose_objects}, st_pick, ev_pick}} =
        pass_both(st_stack)

      assert :ok = Checks.check_transition(st_pass1, st_pick, ev_pick)

      # The second card enters with one counter. Doubling and halving it do not commute.
      assert {:awaiting_input, :alice, %Prompt{kind: :choose_replacement}, st_repl, ev_repl} =
               Engine.handle_action(st_pick, :alice, {:respond, pick_id, [entrant_oid]})

      assert :ok = Checks.check_transition(st_pick, st_repl, ev_repl)
      assert Projection.visible_to(st_repl, entrant_oid) == [:alice, :bob]

      for viewer <- [:alice, :bob, :spectator] do
        proj = Projection.for_player(st_repl, viewer)
        refute Map.has_key?(proj.players.alice.library, :top)
        assert [%{object_id: ^entrant_oid, name: "Simic Initiate"}] = proj.entering_battlefield

        assert %{object_id: ^entrant_oid, name: "Simic Initiate", hidden?: false} =
                 proj.pending_prompt.source

        # filter_events agrees with visible_to and Checks.
        filtered = Projection.filter_events(ev_repl, st_pick, st_repl, viewer)
        assert :ok = PlainDataCheck.check_filtered_events(filtered, viewer)
      end
    end

    test "F2b: simultaneous multi-card entry shows ALL entering objects in entering_battlefield for every viewer",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"f1" => "Forest"},
                %{"f2" => "Forest"},
                %{"f3" => "Forest"},
                %{"f4" => "Forest"},
                %{"f5" => "Forest"}
              ],
              "hand" => [%{"wave" => "Genesis Wave"}],
              "library" => [
                %{"haven" => "Uncharted Haven"},
                %{"courtyard" => "Secluded Courtyard"}
              ]
            },
            "bob" => %{}
          },
          store
        )

      wave_oid = obj_id(state, labels, "wave")
      haven_oid = obj_id(state, labels, "haven")
      courtyard_oid = obj_id(state, labels, "courtyard")

      {:awaiting_input, :alice, %Prompt{id: x_id}, st_x, _} =
        Engine.handle_action(state, :alice, {:cast_spell, wave_oid})

      {:awaiting_input, :alice, %Prompt{id: pay_id}, st_pay, _} =
        Engine.handle_action(st_x, :alice, {:respond, x_id, 2})

      {:ok, st_stack, _} = Engine.handle_action(st_pay, :alice, {:respond, pay_id, :auto_pay})

      {_st_p1, {:awaiting_input, :alice, %Prompt{id: pick_id}, st_pick, _}} = pass_both(st_stack)

      assert {:awaiting_input, :alice, %Prompt{kind: :choose_color}, st_choose, ev_choose} =
               Engine.handle_action(
                 st_pick,
                 :alice,
                 {:respond, pick_id, [haven_oid, courtyard_oid]}
               )

      assert :ok = Checks.check_transition(st_pick, st_choose, ev_choose)

      # Both entering objects are visible to every player and :spectator in one uniform list shape.
      for viewer <- [:alice, :bob, :spectator] do
        proj = Projection.for_player(st_choose, viewer)
        entering_ids = Enum.map(proj.entering_battlefield, & &1.object_id) |> Enum.sort()
        assert entering_ids == Enum.sort([haven_oid, courtyard_oid])
        refute Map.has_key?(proj.players.alice.library, :top)
      end
    end

    test "F2c: redirected or prevented PlayLand makes nothing public under CR 400.6",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{"hand" => [%{"haven" => "Uncharted Haven"}]},
            "bob" => %{}
          },
          store
        )

      haven_oid = obj_id(state, labels, "haven")

      redirected_play = %Events.PlayLand{
        player_id: :alice,
        object_id: haven_oid,
        move: %Events.MoveZone{object_id: haven_oid, to: :exile}
      }

      redirected_prompt = %Prompt{
        id: 1,
        player_id: :alice,
        kind: :choose_replacement,
        message: "Choose replacement",
        options: %{candidates: [], event: %{kind: :zone_move}},
        continuation:
          {Preme.EventPipeline, :handle_replacement_choice,
           %{
             plan: %{
               size: 1,
               order: [0],
               pending: 0,
               items: %{
                 0 => %{
                   idx: 0,
                   subs: [%{event: redirected_play}],
                   done: [],
                   lower: :none,
                   finished?: false
                 }
               }
             }
           }}
      }

      st_redir = %{state | pending_prompt: redirected_prompt}

      assert Details.entering_battlefield_oids(st_redir) == MapSet.new()
      assert Projection.visible_to(st_redir, haven_oid) == [:alice]
      proj_bob = Projection.for_player(st_redir, :bob)
      assert proj_bob.entering_battlefield == []
      assert proj_bob.pending_prompt.source == nil
    end
  end

  # --- F3: Projected Abilities ---

  describe "F3: projected abilities have real CR 702 kinds, no duplicates, Ward costs, and granted Flashback text" do
    test "Sire of Seven Deaths, Ovika, Tolarian Terror, Cultivator's Caravan, Elementalist Adept, Drake Hatcher, and Koma",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"sire" => "Sire of Seven Deaths"},
                %{"ovika" => "Ovika, Enigma Goliath"},
                %{"terror" => "Tolarian Terror"},
                %{"caravan" => "Cultivator's Caravan"},
                %{"adept" => "Elementalist Adept"},
                %{"hatcher" => "Drake Hatcher"},
                %{"koma" => "Koma, World-Eater"}
              ]
            },
            "bob" => %{
              "battlefield" => [%{"m1" => "Mountain"}, %{"m2" => "Mountain"}],
              "hand" => [%{"shock1" => "Shock"}, %{"shock2" => "Shock"}]
            }
          },
          store
        )

      proj = Projection.for_player(state, :alice)
      assert :ok = Checks.check_state_invariants(state)

      # 1. Sire of Seven Deaths: 7 abilities (6 static split from lines 1-3 + 1 triggered Ward—Pay 7 life.).
      sire = find_projected_object(proj, obj_id(state, labels, "sire"))
      assert length(sire.abilities) == 7

      assert Enum.map(sire.abilities, &{&1.kind, &1.text, &1.from_keyword?}) == [
               {:static, "Reach", true},
               {:static, "First strike", true},
               {:static, "Vigilance", true},
               {:static, "Menace", true},
               {:static, "Trample", true},
               {:static, "Lifelink", true},
               {:triggered, "Ward—Pay 7 life.", true}
             ]

      assert List.last(sire.abilities).id == {:keyword_trigger, {:line, 4}, 0}

      # 2. Cultivator's Caravan: 2 abilities (mana + activated Crew 3), matching legal_actions ID.
      caravan_oid = obj_id(state, labels, "caravan")
      caravan = find_projected_object(proj, caravan_oid)
      assert length(caravan.abilities) == 2

      assert [
               %{id: {:line, 1}, kind: :mana, from_keyword?: false},
               %{
                 id: {:keyword_trigger, {:line, 2}, 0},
                 line: 2,
                 kind: :activated,
                 text: "Crew 3",
                 from_keyword?: true
               }
             ] = caravan.abilities

      actions = Engine.legal_actions(state, :alice)
      assert {:activate_ability, caravan_oid, {:keyword_trigger, {:line, 2}, 0}} in actions

      # 3. Elementalist Adept: Flash (:static) + Prowess (:triggered), zero static duplicate.
      adept = find_projected_object(proj, obj_id(state, labels, "adept"))

      assert [
               %{id: {:line, 1}, kind: :static, text: "Flash", from_keyword?: true},
               %{
                 id: {:keyword_trigger, {:line, 2}, 0},
                 kind: :triggered,
                 text: "Prowess",
                 from_keyword?: true
               }
             ] = adept.abilities

      # 4. Drake Hatcher: mixed line 1 ("Vigilance, prowess") splits into :static Vigilance + :triggered Prowess.
      hatcher = find_projected_object(proj, obj_id(state, labels, "hatcher"))
      line1_hatcher = Enum.filter(hatcher.abilities, &(&1.line == 1))

      assert [
               %{id: {:line, 1, 0}, kind: :static, text: "Vigilance", from_keyword?: true},
               %{
                 id: {:keyword_trigger, {:line, 1}, 1},
                 kind: :triggered,
                 text: "Prowess",
                 from_keyword?: true
               }
             ] = line1_hatcher

      # 5. Koma, World-Eater: mixed line 2 ("Trample, ward {4}") splits into :static Trample + :triggered Ward {4}.
      koma = find_projected_object(proj, obj_id(state, labels, "koma"))
      line2_koma = Enum.filter(koma.abilities, &(&1.line == 2))

      assert [
               %{id: {:line, 2, 0}, kind: :static, text: "Trample", from_keyword?: true},
               %{
                 id: {:keyword_trigger, {:line, 2}, 1},
                 kind: :triggered,
                 text: "Ward {4}",
                 from_keyword?: true
               }
             ] = line2_koma

      # 6. Ovika & Tolarian Terror: Ward text includes cost on permanent AND on stack when triggered!
      ovika_oid = obj_id(state, labels, "ovika")
      terror_oid = obj_id(state, labels, "terror")
      ovika = find_projected_object(proj, ovika_oid)
      terror = find_projected_object(proj, terror_oid)

      assert Enum.any?(
               ovika.abilities,
               &(&1.kind == :triggered and &1.text == "Ward—{3}, Pay 3 life." and
                   &1.from_keyword? == true)
             )

      assert Enum.any?(
               terror.abilities,
               &(&1.kind == :triggered and &1.text == "Ward {2}" and &1.from_keyword? == true)
             )

      # Pass priority to Bob so Bob casts Shock targeting Ovika -> Ward trigger carries full text.
      {:ok, st_bob, _} = Engine.handle_action(state, :alice, :pass_priority)
      shock1_oid = obj_id(st_bob, labels, "shock1")

      {:awaiting_input, :bob, %Prompt{id: t1_id}, st_t1, _} =
        Engine.handle_action(st_bob, :bob, {:cast_spell, shock1_oid})

      {:awaiting_input, :bob, %Prompt{id: p1_id}, st_p1, _} =
        Engine.handle_action(st_t1, :bob, {:respond, t1_id, [{:object, ovika_oid}]})

      {:ok, st_ward_ovika, ev_wo} =
        Engine.handle_action(st_p1, :bob, {:respond, p1_id, :auto_pay})

      assert :ok = Checks.check_transition(st_p1, st_ward_ovika, ev_wo)
      stack_ovika = Projection.for_player(st_ward_ovika, :bob).stack
      ward_ovika_entry = Enum.find(stack_ovika, &(&1.kind == :ability))
      assert ward_ovika_entry.stack_info.rules_text == "Ward—{3}, Pay 3 life."

      # Bob holds priority after casting Shock (CR 117.3c) and casts Shock #2 targeting
      # Tolarian Terror -> Ward trigger on stack carries "Ward {2}".
      shock2_oid = obj_id(st_ward_ovika, labels, "shock2")

      {:awaiting_input, :bob, %Prompt{id: t2_id}, st_t2, _} =
        Engine.handle_action(st_ward_ovika, :bob, {:cast_spell, shock2_oid})

      {:awaiting_input, :bob, %Prompt{id: p2_id}, st_p2, _} =
        Engine.handle_action(st_t2, :bob, {:respond, t2_id, [{:object, terror_oid}]})

      {:ok, st_ward_terror, ev_wt} =
        Engine.handle_action(st_p2, :bob, {:respond, p2_id, :auto_pay})

      assert :ok = Checks.check_transition(st_p2, st_ward_terror, ev_wt)
      top_terror_ward = hd(Projection.for_player(st_ward_terror, :bob).stack)
      assert top_terror_ward.stack_info.rules_text == "Ward {2}"
    end

    test "Sphinx of Forgotten Lore granted Flashback projects non-nil Flashback text",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"sphinx" => "Sphinx of Forgotten Lore"}],
              "graveyard" => [%{"bolt" => "Burst Lightning"}]
            },
            "bob" => %{}
          },
          store
        )

      sphinx_oid = obj_id(state, labels, "sphinx")
      bolt_oid = obj_id(state, labels, "bolt")

      # Advance precombat_main -> beginning_of_combat -> declare_attackers.
      {_st_p0, {:ok, st_boc, _}} = pass_both(state)

      {_st_p1,
       {:awaiting_input, :alice, %Prompt{id: atk_id, kind: :declare_attackers}, st_atk, _}} =
        pass_both(st_boc)

      assert {:awaiting_input, :alice, %Prompt{id: trig_t_id, kind: :choose_targets}, st_trig_t,
              ev_atk} =
               Engine.handle_action(
                 st_atk,
                 :alice,
                 {:respond, atk_id, %{sphinx_oid => {:player, :bob}}}
               )

      assert :ok = Checks.check_transition(st_atk, st_trig_t, ev_atk)

      assert {:ok, st_stacked, ev_stacked} =
               Engine.handle_action(
                 st_trig_t,
                 :alice,
                 {:respond, trig_t_id, [{:object, bolt_oid}]}
               )

      assert :ok = Checks.check_transition(st_trig_t, st_stacked, ev_stacked)

      {st_p2, {:ok, st_resolved, ev_res}} = pass_both(st_stacked)
      assert :ok = Checks.check_transition(st_p2, st_resolved, ev_res)

      proj = Projection.for_player(st_resolved, :alice)
      bolt = find_projected_object(proj, bolt_oid)

      assert Enum.any?(
               bolt.abilities,
               &(&1.kind == :static and &1.text == "Flashback {R}" and &1.from_keyword? == true and
                   &1.granted? == true and is_nil(&1.line))
             )
    end
  end

  # --- F4 & F7: Live/Visible Projected IDs, Hidden Sources, and Real-Game Prompts ---

  describe "F4 & F7: dead OIDs omitted (LKI named), hidden sources redacted, and real-game prompts" do
    test "F4a & F7: real-game :order_triggers and :choose_targets for :dies triggers omit dead OID and keep LKI name",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"myr1" => "Perilous Myr"},
                %{"myr2" => "Perilous Myr"},
                %{"m1" => "Mountain"},
                %{"m2" => "Mountain"}
              ],
              "hand" => [%{"pyro" => "Pyroclasm"}]
            },
            "bob" => %{}
          },
          store
        )

      pyro_oid = obj_id(state, labels, "pyro")
      myr1_old_oid = obj_id(state, labels, "myr1")
      myr2_old_oid = obj_id(state, labels, "myr2")

      {:awaiting_input, :alice, %Prompt{id: pay_id}, st_pay, _} =
        Engine.handle_action(state, :alice, {:cast_spell, pyro_oid})

      {:ok, st_stack, _} = Engine.handle_action(st_pay, :alice, {:respond, pay_id, :auto_pay})

      # Resolving Pyroclasm kills both Perilous Myrs. CR 404.3: they entered their owner's
      # graveyard at the same time, so Alice arranges them before the dies-triggers are ordered.
      {st_p1,
       {:awaiting_input, :alice, %Prompt{kind: :order_graveyard_cards} = order_pr, st_order,
        ev_ord}} = pass_both(st_stack)

      assert :ok = Checks.check_transition(st_p1, st_order, ev_ord)

      {:awaiting_input, :alice, %Prompt{id: ord_id, kind: :order_triggers}, st_ord, ev_trig} =
        Engine.handle_action(st_order, :alice, {:respond, order_pr.id, order_pr.options.cards})

      assert :ok = Checks.check_transition(st_order, st_ord, ev_trig)

      proj_ord = Projection.for_player(st_ord, :alice)
      triggers = proj_ord.pending_prompt.options.triggers
      assert length(triggers) == 2

      for t <- triggers do
        # Dead battlefield OIDs MUST NOT be emitted; LKI name is kept.
        assert t.source_object_id == nil
        assert t.source_name == "Perilous Myr"
        refute t.source_object_id in [myr1_old_oid, myr2_old_oid]
      end

      # Order triggers -> pauses at :choose_targets for first Perilous Myr's dies trigger.
      tids = Enum.map(triggers, & &1.id)

      assert {:awaiting_input, :alice, %Prompt{kind: :choose_targets}, st_ct, ev_ct} =
               Engine.handle_action(st_ord, :alice, {:respond, ord_id, tids})

      assert :ok = Checks.check_transition(st_ord, st_ct, ev_ct)
      proj_ct = Projection.for_player(st_ct, :alice)
      assert proj_ct.pending_prompt.source.object_id == nil
      assert proj_ct.pending_prompt.source.name == "Perilous Myr"
      assert proj_ct.pending_prompt.options.source_object_id == nil
      assert proj_ct.pending_prompt.options.source_name == "Perilous Myr"
      assert proj_ct.pending_prompt.message =~ "Perilous Myr"
    end

    test "F4b: dead-source replacement candidate emits source_object_id: nil while preserving LKI name",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"bear" => "Bear Cub"}],
              "hand" => [%{"shock" => "Shock"}]
            },
            "bob" => %{}
          },
          store
        )

      bear_oid = obj_id(state, labels, "bear")
      bear_obj = Map.fetch!(state.objects, bear_oid)
      {:ok, bear_chars} = Characteristics.get(state, bear_oid)

      # Simulate Bear Cub having left the battlefield into LKI.
      dead_state = %{
        state
        | objects: Map.delete(state.objects, bear_oid),
          zones: %{state.zones | battlefield: List.delete(state.zones.battlefield, bear_oid)},
          lki:
            Map.put(state.lki, bear_oid, %{
              object_id: bear_oid,
              entity_id: bear_obj.entity_id,
              zone: :battlefield,
              owner_id: :alice,
              kind: :card,
              characteristics: bear_chars
            })
      }

      %{chars: cm, rules: rules} = Characteristics.snapshot(dead_state)

      rendered =
        Details.render_replacement_candidate(
          dead_state,
          cm,
          rules,
          %{
            id: {:static, bear_oid, {:line, 1}},
            kind: :replacement,
            source_object_id: bear_oid,
            source_name: "Bear Cub",
            line: 1,
            text: "If {SELF} would ..."
          },
          :alice
        )

      assert rendered.source_object_id == nil
      assert rendered.source_name == "Bear Cub"
      assert rendered.text == "If Bear Cub would ..."
    end

    test "F4c: hidden-source trigger never leaks name, OID, power, or choices into message, options, or spec.description",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{"battlefield" => [%{"bear" => "Bear Cub"}]},
            "bob" => %{"hand" => [%{"secret" => "Adaptive Automaton"}]}
          },
          store
        )

      bear_oid = obj_id(state, labels, "bear")
      secret_oid = obj_id(state, labels, "secret")
      secret_obj = %{state.objects[secret_oid] | choices: %{creature_type: "Goblin"}}
      state = %{state | objects: Map.put(state.objects, secret_oid, secret_obj)}

      # Give the hidden source a distinctive recorded power so the fallback
      # would expose it if the viewer visibility check were bypassed.
      chars = %{Characteristics.get!(state, secret_oid) | power: 7}
      state = put_in(state.lki[secret_oid], Preme.LKI.from_object(secret_obj, chars))

      spec = %TargetSpec{
        id: :t1,
        filter:
          {:and,
           [
             :permanent,
             {:subtype, {:chosen, :creature_type}},
             {:mana_value_cmp, :lte, {:source_stat, :power}}
           ]}
      }

      hidden_trig = %PendingTrigger{
        id: 1,
        controller_id: :alice,
        source_object_id: secret_oid,
        source_entity_id: secret_obj.entity_id,
        source_zone: {:hand, :bob},
        source_name: "Adaptive Automaton",
        ability_id: {:line, 1},
        line: 1,
        text: "Target {SELF} ability.",
        event: nil,
        effect: :noop,
        targets: [spec]
      }

      prompt = %Prompt{
        id: 1,
        player_id: :alice,
        kind: :choose_targets,
        message: "Alice: Choose target for {SELF}'s trigger.",
        options: %{
          source_kind: :triggered_ability,
          trigger_id: 1,
          source_object_id: secret_oid,
          source_entity_id: secret_obj.entity_id,
          source_name: "Adaptive Automaton",
          line: 1,
          slot_id: :t1,
          spec: spec,
          min_targets: 1,
          max_targets: 1,
          legal_targets: [{:object, bear_oid}]
        },
        continuation: {Triggers, :handle_trigger_choose_targets, %{trigger: hidden_trig}}
      }

      proj = Projection.for_player(%{state | pending_prompt: prompt}, :alice)
      assert :ok = PlainDataCheck.check_projection(proj, :alice)
      pr = proj.pending_prompt

      assert pr.source.hidden? == true
      assert pr.source.object_id == nil
      assert pr.source.name == nil
      refute pr.message =~ "Adaptive Automaton"
      assert pr.message =~ "this card"
      assert pr.options.source_object_id == nil
      assert pr.options.source_name == nil
      refute pr.options.spec.description =~ "Goblin"
      refute pr.options.spec.description =~ "7"
      assert pr.options.spec.description =~ "chosen type"
      assert pr.options.spec.description =~ "this creature's power"
    end

    test "Fiendish Panda's death trigger shows its final power in the target prompt", %{
      store: store
    } do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"panda" => %{"card" => "Fiendish Panda", "counters" => %{"+1/+1" => 3}}},
                %{"card" => "Swamp", "count" => 3}
              ],
              "hand" => [%{"murder" => "Murder"}],
              "graveyard" => [%{"bear" => "Bear Cub"}, %{"other" => "Hill Giant"}]
            },
            "bob" => %{}
          },
          store
        )

      panda = obj_id(state, labels, "panda")
      murder = obj_id(state, labels, "murder")

      {:awaiting_input, :alice, target, choosing, _} =
        Engine.handle_action(state, :alice, {:cast_spell, murder})

      {:awaiting_input, :alice, cost, paying, _} =
        Engine.handle_action(choosing, :alice, {:respond, target.id, [{:object, panda}]})

      {:ok, stacked, _} = Engine.handle_action(paying, :alice, {:respond, cost.id, :auto_pay})

      {_, {:awaiting_input, :alice, %Prompt{kind: :choose_targets}, waiting, _}} =
        pass_both(stacked)

      prompt = Projection.for_player(waiting, :alice).pending_prompt
      assert prompt.options.spec.description =~ "mana value 6 or less"
    end

    test "F7: real-game :retarget_stack_object via Bolt Bend driven through Engine.handle_action/3",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"bear" => "Bear Cub"},
                %{"m1" => "Mountain"},
                %{"m2" => "Mountain"},
                %{"m3" => "Mountain"},
                %{"m4" => "Mountain"},
                %{"m5" => "Mountain"}
              ],
              "hand" => [%{"shock" => "Shock"}, %{"bend" => "Bolt Bend"}]
            },
            "bob" => %{}
          },
          store
        )

      shock_oid = obj_id(state, labels, "shock")
      bend_oid = obj_id(state, labels, "bend")

      {:awaiting_input, :alice, %Prompt{id: t1_id}, st_t1, _} =
        Engine.handle_action(state, :alice, {:cast_spell, shock_oid})

      {:awaiting_input, :alice, %Prompt{id: p1_id}, st_p1, _} =
        Engine.handle_action(st_t1, :alice, {:respond, t1_id, [{:player, :bob}]})

      {:ok, st_shock, _} = Engine.handle_action(st_p1, :alice, {:respond, p1_id, :auto_pay})
      [shock_stack_oid] = Projection.omniscient(st_shock).stack

      # Respond with Bolt Bend targeting Shock on stack.
      {:awaiting_input, :alice, %Prompt{id: bt_id}, st_bt, _} =
        Engine.handle_action(st_shock, :alice, {:cast_spell, bend_oid})

      {:awaiting_input, :alice, %Prompt{id: bp_id}, st_bp, _} =
        Engine.handle_action(st_bt, :alice, {:respond, bt_id, [{:object, shock_stack_oid}]})

      {:ok, st_bend, _} = Engine.handle_action(st_bp, :alice, {:respond, bp_id, :auto_pay})

      {st_p1,
       {:awaiting_input, :alice, %Prompt{kind: :retarget_stack_object}, st_retarg, ev_retarg}} =
        pass_both(st_bend)

      assert :ok = Checks.check_transition(st_p1, st_retarg, ev_retarg)

      proj = Projection.for_player(st_retarg, :alice)
      [slot] = proj.pending_prompt.options.slots
      assert slot.slot_id == :t1

      assert slot.spec == %{
               id: :t1,
               description: "any target",
               min: 1,
               max: 1,
               constraint: nil,
               divide: nil
             }

      assert is_list(slot.legal_targets)
      assert is_list(slot.other_legal_targets)
    end

    test "F7: real-game :choose_new_targets via Teach by Example + Shock driven through Engine.handle_action/3",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"bear" => "Bear Cub"},
                %{"m1" => "Mountain"},
                %{"m2" => "Mountain"},
                %{"m3" => "Mountain"}
              ],
              "hand" => [%{"teach" => "Teach by Example"}, %{"shock" => "Shock"}]
            },
            "bob" => %{}
          },
          store
        )

      teach_oid = obj_id(state, labels, "teach")
      shock_oid = obj_id(state, labels, "shock")

      # Cast and resolve Teach by Example.
      {:awaiting_input, :alice, %Prompt{id: h_id, kind: :choose_hybrid}, st_h, _} =
        Engine.handle_action(state, :alice, {:cast_spell, teach_oid})

      {:awaiting_input, :alice, %Prompt{id: tp_id, kind: :pay_mana}, st_tp, _} =
        Engine.handle_action(st_h, :alice, {:respond, h_id, %{R: 2}})

      {:ok, st_teach_stack, _} =
        Engine.handle_action(st_tp, :alice, {:respond, tp_id, :auto_pay})

      {_st_p1, {:ok, st_after_teach, _}} = pass_both(st_teach_stack)

      # Cast Shock -> delayed trigger from Teach by Example stacks -> resolving it prompts :choose_new_targets!
      {:awaiting_input, :alice, %Prompt{id: st_id}, st_t, _} =
        Engine.handle_action(st_after_teach, :alice, {:cast_spell, shock_oid})

      {:awaiting_input, :alice, %Prompt{id: sp_id}, st_p, _} =
        Engine.handle_action(st_t, :alice, {:respond, st_id, [{:player, :bob}]})

      {:ok, st_shock_stack, _} = Engine.handle_action(st_p, :alice, {:respond, sp_id, :auto_pay})

      {st_p2, {:awaiting_input, :alice, %Prompt{kind: :choose_new_targets}, st_cnt, ev_cnt}} =
        pass_both(st_shock_stack)

      assert :ok = Checks.check_transition(st_p2, st_cnt, ev_cnt)

      proj = Projection.for_player(st_cnt, :alice)
      [slot] = proj.pending_prompt.options.slots
      assert slot.slot_id == :t1

      assert slot.spec == %{
               id: :t1,
               description: "any target",
               min: 1,
               max: 1,
               constraint: nil,
               divide: nil
             }
    end
  end

  # --- F5: Check 5 Strictness ---

  describe "F5: PlainDataCheck catches every gap and checks legal_actions/2" do
    test "rejects malformed :modes outside abilities, nested replacement tuples under :candidates, compiled :kicker_cost, :action, and non-Preme module atoms" do
      # (a) :modes in stack_info, :choose_modes, and :order_triggers
      bad_mode = %{id: 1, label: "Draw a card", targets: []}

      assert {:fail, _} =
               PlainDataCheck.check_projection(
                 %{stack: [%{stack_info: %{modes: [bad_mode]}}]},
                 :alice
               )

      assert {:fail, _} =
               PlainDataCheck.check_projection(
                 %{pending_prompt: %{options: %{modes: [bad_mode]}}},
                 :alice
               )

      assert {:fail, _} =
               PlainDataCheck.check_projection(
                 %{pending_prompt: %{options: %{triggers: [%{id: 1, modes: [bad_mode]}]}}},
                 :alice
               )

      # (b) replacement tuple nested inside a child of :candidates (not immediate candidate :id)
      assert :ok =
               PlainDataCheck.check_projection(
                 %{pending_prompt: %{options: %{candidates: [%{id: {:rule, :legend_rule}}]}}},
                 :alice
               )

      assert {:fail, _} =
               PlainDataCheck.check_projection(
                 %{
                   pending_prompt: %{
                     options: %{
                       candidates: [%{object_id: 1, object: %{nested: %{id: {:rule, :bad}}}}]
                     }
                   }
                 },
                 :alice
               )

      # (c) compiled :kicker_cost list and raw :action key
      assert {:fail, _} =
               PlainDataCheck.check_projection(
                 %{pending_prompt: %{options: %{kicker_cost: [{:mana, %{generic: 2}}]}}},
                 :alice
               )

      assert {:fail, _} =
               PlainDataCheck.check_projection(
                 %{pending_prompt: %{options: %{action: :draw_cards}}},
                 :alice
               )

      # (d) module atoms: Preme itself and non-Preme Elixir modules
      assert {:fail, _} = PlainDataCheck.check_projection(%{x: Preme}, :alice)
      assert {:fail, _} = PlainDataCheck.check_projection(%{x: Enum}, :alice)
      assert {:fail, _} = PlainDataCheck.check_projection(%{x: MapSet}, :alice)
    end

    test "PlainDataCheck.check_legal_actions/2 validates valid actions and rejects placeholders, modules, structs, and bad tuples" do
      valid = [
        :pass_priority,
        :concede,
        {:play_land, 1},
        {:play_land, 2, %{with: 3}},
        {:cast_spell, 4, %{using: :normal}},
        {:activate_ability, 5, {:line, 1}},
        {:activate_mana_ability, 6, {:intrinsic_mana, "Forest"}},
        {:respond_prompt, 7, :choose_targets}
      ]

      assert :ok = PlainDataCheck.check_legal_actions(valid, :alice)

      # Placeholder check is ON for legal_actions/2 opts.
      assert {:fail, msg1} =
               PlainDataCheck.check_legal_actions(
                 [{:cast_spell, 4, %{using: :normal, label: "{SELF}"}}],
                 :alice
               )

      assert msg1 =~ "{SELF}"

      assert {:fail, msg2} =
               PlainDataCheck.check_legal_actions(
                 [{:play_land, 2, %{note: "{GRANTOR}"}}],
                 :alice
               )

      assert msg2 =~ "{GRANTOR}"

      # Non-Preme module atom, struct, forbidden key, bad tuple, improper list
      assert {:fail, _} =
               PlainDataCheck.check_legal_actions([{:respond_prompt, 1, Enum}], :alice)

      assert {:fail, _} =
               PlainDataCheck.check_legal_actions([{:cast_spell, 4, %{effect: :noop}}], :alice)

      assert {:fail, _} = PlainDataCheck.check_legal_actions([{:unknown_action, 1}], :alice)
      assert {:fail, _} = PlainDataCheck.check_legal_actions([:concede | :bad_tail], :alice)
    end
  end

  # --- F6: Descriptions & Exhaustive Foundations Coverage ---

  describe "F6: Descriptions grammar, semantics, and exhaustive Foundations coverage" do
    test "fixes every audited grammar, semantic, and dropped-predicate example" do
      # (a) Pluralizing head noun before trailing clauses + subtype promotion
      assert Descriptions.describe_cost_element(
               {:remove_counters_among, {:and, [{:type, :creature}, {:controller, :you}]}, :any,
                6}
             ) == "Remove 6 counters from among creatures you control"

      assert Descriptions.describe_cost_element(
               {:tap_objects, {:and, [{:subtype, "Elf"}, {:controller, :you}]}, 3}
             ) == "Tap 3 Elves you control"

      assert Descriptions.describe_cost_element(
               {:sacrifice, {:and, [{:type, :creature}, {:controller, :you}]}, 2}
             ) == "Sacrifice 2 creatures you control"

      # (b) :same_zone does not duplicate "in a graveyard"
      same_gy_spec = %TargetSpec{
        id: :t1,
        filter: {:and, [:card, {:in_zone, :graveyard}]},
        count: {:up_to, 2},
        constraint: :same_zone
      }

      assert Descriptions.describe_target_spec(same_gy_spec, {0, 2}).description ==
               "up to two target cards in the same graveyard"

      # (c) Hexproof from subtype pluralizes
      assert Descriptions.describe_hexproof_quality({:subtype, "Goblin"}) == "Goblins"
      assert Descriptions.describe_hexproof_quality({:subtype, "Elf"}) == "Elves"

      # (d) Ward em-dash formatting for compound vs pure-mana strings
      assert Descriptions.format_keywords([{:ward, "{3}, Pay 3 life"}]) ==
               "Ward—{3}, Pay 3 life."

      assert Descriptions.format_keywords([{:ward, "{2}"}]) == "Ward {2}"
      assert Descriptions.format_keywords([{:ward, "{1}{U}"}]) == "Ward {1}{U}"

      # (e) Previously dropped conjunction nodes
      assert Descriptions.describe_predicate({:and, [:player, {:not_in_slot, :t1}]}) ==
               "another player"

      assert Descriptions.describe_predicate({:and, [:opponent, {:not_in_slot, :t1}]}) ==
               "another opponent"

      assert Descriptions.describe_predicate(
               {:and, [:permanent, {:type, :creature}, {:not, {:owner, :you}}]}
             ) == "creature you don't own"

      assert Descriptions.describe_predicate({:and, [:permanent, :attached]}, %{
               self_label: "Aura"
             }) ==
               "permanent attached to Aura"

      assert Descriptions.describe_predicate({:and, [:permanent, {:same_name_as, :self}]}, %{
               self_label: "Bear Cub"
             }) == "permanent with the same name as Bear Cub"

      assert Descriptions.describe_predicate({:and, [:permanent, {:unchosen, :creature_type}]}) ==
               "permanent of the unchosen creature type"

      # Unknown nodes fail loudly instead of being silently dropped
      assert {:error, {:unsupported_predicate, :totally_unknown_node}} =
               Descriptions.format_predicate({:and, [:permanent, :totally_unknown_node]})

      assert {:error, {:unsupported_cost_element, {:unknown_cost, 1}}} =
               Descriptions.format_cost_element({:unknown_cost, 1})

      # Optional action tags for C1 may-clauses
      assert Descriptions.describe_may_action(:deal_damage_from) == "deal damage"
      assert Descriptions.describe_may_action(:discard_cards) == "discard cards"

      # C1 monocolored / colorless / non-multicolored / colored predicates (WUBRG pair order)
      colored_pred = {:or, Enum.map([:white, :blue, :black, :red, :green], &{:color, &1})}

      multicolored_wubrg =
        {:or,
         [
           {:and, [{:color, :white}, {:color, :blue}]},
           {:and, [{:color, :white}, {:color, :black}]},
           {:and, [{:color, :white}, {:color, :red}]},
           {:and, [{:color, :white}, {:color, :green}]},
           {:and, [{:color, :blue}, {:color, :black}]},
           {:and, [{:color, :blue}, {:color, :red}]},
           {:and, [{:color, :blue}, {:color, :green}]},
           {:and, [{:color, :black}, {:color, :red}]},
           {:and, [{:color, :black}, {:color, :green}]},
           {:and, [{:color, :red}, {:color, :green}]}
         ]}

      monocolored_pred = {:and, [colored_pred, {:not, multicolored_wubrg}]}
      colorless_pred = {:not, colored_pred}

      assert Descriptions.describe_target_spec(
               %TargetSpec{
                 id: :t1,
                 filter: {:and, [:permanent, {:type, :creature}, monocolored_pred]},
                 count: 1
               },
               {1, 1}
             ).description == "target monocolored creature"

      assert Descriptions.describe_target_spec(
               %TargetSpec{
                 id: :t1,
                 filter: {:and, [:permanent, monocolored_pred]},
                 count: 1
               },
               {1, 1}
             ).description == "target monocolored permanent"

      assert Descriptions.describe_target_spec(
               %TargetSpec{
                 id: :t1,
                 filter: {:and, [:permanent, {:type, :creature}, colorless_pred]},
                 count: 1
               },
               {1, 1}
             ).description == "target colorless creature"

      assert Descriptions.describe_target_spec(
               %TargetSpec{
                 id: :t1,
                 filter: {:and, [:spell, colorless_pred]},
                 count: 1
               },
               {1, 1}
             ).description == "target colorless spell"

      assert Descriptions.describe_predicate(monocolored_pred) == "monocolored"
      assert Descriptions.describe_predicate(colorless_pred) == "colorless"
      assert Descriptions.describe_predicate({:not, multicolored_wubrg}) == "non-multicolored"
      assert Descriptions.describe_predicate(multicolored_wubrg) == "multicolored"
      assert Descriptions.describe_predicate(colored_pred) == "colored"
    end

    test "every supported Foundations card's target specs, costs, and filters describe cleanly in words",
         %{store: store} do
      supported_cards =
        store.by_oracle_id
        |> Map.values()
        |> Enum.filter(& &1.supported?)

      assert length(supported_cards) > 500

      failures =
        Enum.flat_map(supported_cards, fn card ->
          check_card_descriptions(card)
        end)

      assert failures == [],
             "Found #{length(failures)} description failures across supported cards:\n" <>
               Enum.map_join(Enum.take(failures, 20), "\n", &inspect/1)

      # Batch F: for every supported Foundations card (`data/derived/fdn.json`) with a
      # target slot, verify the slot's complete phrase appears in the card's reminder-
      # stripped Oracle text (case-insensitively), allowing only the audited rule-defined
      # or semantically normalized exceptions.
      fdn_ids =
        File.read!(Path.expand("../../data/derived/fdn.json", __DIR__))
        |> JSON.decode!()
        |> Map.fetch!("cards")
        |> MapSet.new(& &1["oracle_id"])

      fdn_cards =
        supported_cards
        |> Enum.filter(&MapSet.member?(fdn_ids, &1.oracle_id))
        |> Enum.sort_by(& &1.name)

      assert length(fdn_cards) == 517

      oracle_mismatches =
        Enum.flat_map(fdn_cards, &check_fdn_target_phrases_against_oracle/1)

      assert oracle_mismatches == [],
             "Found #{length(oracle_mismatches)} unexpected target phrase mismatches vs Foundations Oracle text:\n" <>
               Enum.map_join(Enum.take(oracle_mismatches, 20), "\n", &inspect/1)
    end
  end

  # --- F8: CR 305.6 Intrinsic Basic-Land Mana Abilities in Every Zone ---

  describe "F8: CR 305.6 intrinsic basic-land mana abilities in every zone (CR 113.6 activation)" do
    test "basic lands project intrinsic mana ability in hand, graveyard, exile, and battlefield, but activate only on battlefield",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"bf_forest" => "Forest"}],
              "hand" => [%{"hand_forest" => "Forest"}],
              "graveyard" => [%{"gy_island" => "Island"}],
              "exile" => [%{"ex_mountain" => "Mountain"}]
            },
            "bob" => %{}
          },
          store
        )

      proj = Projection.for_player(state, :alice)
      assert :ok = Checks.check_state_invariants(state)

      for {label, subtype, sym} <- [
            {"bf_forest", "Forest", "G"},
            {"hand_forest", "Forest", "G"},
            {"gy_island", "Island", "U"},
            {"ex_mountain", "Mountain", "R"}
          ] do
        oid = obj_id(state, labels, label)
        land = find_projected_object(proj, oid)

        assert land.abilities == [
                 %{
                   id: {:intrinsic_mana, subtype},
                   line: 1,
                   kind: :mana,
                   text: "{T}: Add {#{sym}}.",
                   modes: [],
                   from_keyword?: false,
                   granted?: false
                 }
               ]
      end

      # CR 113.6: only the battlefield Forest is activatable.
      actions = Engine.legal_actions(state, :alice)
      bf_oid = obj_id(state, labels, "bf_forest")
      hand_oid = obj_id(state, labels, "hand_forest")
      gy_oid = obj_id(state, labels, "gy_island")
      ex_oid = obj_id(state, labels, "ex_mountain")

      assert {:activate_mana_ability, bf_oid, {:intrinsic_mana, "Forest"}} in actions
      refute {:activate_mana_ability, hand_oid, {:intrinsic_mana, "Forest"}} in actions
      refute {:activate_mana_ability, gy_oid, {:intrinsic_mana, "Island"}} in actions
      refute {:activate_mana_ability, ex_oid, {:intrinsic_mana, "Mountain"}} in actions

      assert {:error, _} =
               Engine.handle_action(
                 state,
                 :alice,
                 {:activate_mana_ability, hand_oid, {:intrinsic_mana, "Forest"}}
               )
    end
  end

  # --- Review Findings (1–6) Regression Tests ---

  describe "Review findings (1–6): descriptions, order_triggers LKI, Check 1 & Check 5 hardening" do
    test "Finding 1: Descriptions.describe_may_action(:exile_until) describes the real IR op tag" do
      assert Descriptions.describe_may_action(:exile_until) == "exile until this leaves"
    end

    test "Finding 2: ordering triggers shows departed public sources",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"myr1" => "Perilous Myr"},
                %{"myr2" => "Perilous Myr"},
                %{"m1" => "Mountain"},
                %{"m2" => "Mountain"}
              ],
              "hand" => [%{"pyro" => "Pyroclasm"}]
            },
            "bob" => %{}
          },
          store
        )

      pyro_oid = obj_id(state, labels, "pyro")

      {:awaiting_input, :alice, %Prompt{id: pay_id}, st_pay, _} =
        Engine.handle_action(state, :alice, {:cast_spell, pyro_oid})

      {:ok, st_stack, _} = Engine.handle_action(st_pay, :alice, {:respond, pay_id, :auto_pay})

      # CR 404.3: the two Myrs enter their owner's graveyard at the same time.
      {_st_p1,
       {:awaiting_input, :alice, %Prompt{kind: :order_graveyard_cards} = order_pr, st_order, _evs}} =
        pass_both(st_stack)

      {:awaiting_input, :alice, %Prompt{kind: :order_triggers}, st_ord, _} =
        Engine.handle_action(st_order, :alice, {:respond, order_pr.id, order_pr.options.cards})

      proj = Projection.for_player(st_ord, :alice)
      assert length(proj.pending_prompt.options.triggers) == 2
      assert :ok = PlainDataCheck.check_projection(proj, :alice)

      for proj_t <- proj.pending_prompt.options.triggers do
        assert proj_t.source_object_id == nil
        assert proj_t.source_name == "Perilous Myr"
        assert proj_t.text =~ "Perilous Myr"
        refute Map.has_key?(proj_t, :source_zone)
      end
    end

    test "Finding 3: Checks rejects missing, non-list, malformed, and duplicate :entering_battlefield entries",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{"hand" => [%{"haven" => "Uncharted Haven"}]},
            "bob" => %{}
          },
          store
        )

      haven_oid = obj_id(state, labels, "haven")

      {:awaiting_input, :alice, %Prompt{kind: :choose_color}, st_enter, _} =
        Engine.handle_action(state, :alice, {:play_land, haven_oid})

      omni = Projection.omniscient(st_enter)
      proj = Projection.for_player(st_enter, :bob)
      [entry] = proj.entering_battlefield

      assert {:fail, _} =
               Checks.check_viewer_projection(omni, Map.delete(proj, :entering_battlefield), :bob)

      assert {:fail, _} =
               Checks.check_viewer_projection(
                 omni,
                 %{proj | entering_battlefield: :not_a_list},
                 :bob
               )

      assert {:fail, _} =
               Checks.check_viewer_projection(
                 omni,
                 %{proj | entering_battlefield: [%{object_id: nil}]},
                 :bob
               )

      assert {:fail, _} =
               Checks.check_viewer_projection(
                 omni,
                 %{proj | entering_battlefield: [entry, entry]},
                 :bob
               )
    end

    test "Finding 5: PlainDataCheck rejects replacement tuples in filtered event :candidates and nil ability_id in legal_actions" do
      assert {:fail, _} =
               PlainDataCheck.check_filtered_events(
                 [%{type: :replacements_ordered, candidates: [%{id: {:rule, :bad}}]}],
                 :alice
               )

      assert {:fail, _} =
               PlainDataCheck.check_legal_actions([{:activate_ability, 1, nil}], :alice)

      assert {:fail, _} =
               PlainDataCheck.check_legal_actions([{:activate_mana_ability, 1, nil}], :alice)
    end

    test "Finding 6: Checks rejects library.top CR 401.2 leaks and dead OIDs in acting-player prompt options",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"loot" => "Loot, Exuberant Explorer"},
                %{"f1" => "Forest"},
                %{"f2" => "Forest"},
                %{"f3" => "Forest"},
                %{"f4" => "Forest"},
                %{"f5" => "Forest"},
                %{"f6" => "Forest"}
              ],
              "library" => [
                %{"automaton" => "Adaptive Automaton"},
                %{"p1" => "Plains"}
              ]
            },
            "bob" => %{}
          },
          store
        )

      loot_oid = obj_id(state, labels, "loot")
      auto_oid = obj_id(state, labels, "automaton")
      loot_ab_id = find_ability_id(state, loot_oid, 2)

      {:awaiting_input, :alice, %Prompt{id: pay_id}, st_pay, _} =
        Engine.handle_action(state, :alice, {:activate_ability, loot_oid, loot_ab_id})

      {:ok, st_stack, _} = Engine.handle_action(st_pay, :alice, {:respond, pay_id, :auto_pay})
      {_st_p1, {:awaiting_input, :alice, %Prompt{id: pick_id}, st_pick, _}} = pass_both(st_stack)

      {:awaiting_input, :alice, %Prompt{kind: :choose_creature_type}, st_choose, _} =
        Engine.handle_action(st_pick, :alice, {:respond, pick_id, [auto_oid]})

      omni = Projection.omniscient(st_choose)
      rules = Characteristics.rule_effects(st_choose)
      proj_bob = Projection.for_player(st_choose, :bob)
      [auto_proj] = proj_bob.entering_battlefield

      # (a) Injecting library.top for the CR 400.6 entering card MUST fail Check 1.
      leaked_top =
        put_in(proj_bob, [:players, :alice, :library, :top], auto_proj)

      assert {:fail, msg_top} = Checks.check_viewer_projection(omni, leaked_top, :bob, rules)
      assert msg_top =~ "library.top"

      # (b) Injecting a dead OID into acting-player prompt options MUST fail Check 1.
      proj_alice = Projection.for_player(st_choose, :alice)
      dead_oid = 999_999

      leaked_src_opt =
        put_in(proj_alice, [:pending_prompt, :options, :source_object_id], dead_oid)

      assert {:fail, msg_opt} =
               Checks.check_viewer_projection(omni, leaked_src_opt, :alice, rules)

      assert msg_opt =~ "999999"

      # Also verify :order_triggers and :choose_replacement dead option OIDs fail Check 1.
      order_omni = %{omni | pending_prompt: %{player_id: :alice, kind: :order_triggers}}

      leaked_order = %{
        proj_alice
        | entering_battlefield: [],
          pending_prompt: %{
            id: 1,
            player_id: :alice,
            kind: :order_triggers,
            message: "Order",
            options: %{triggers: [%{id: 1, source_object_id: dead_oid, modes: []}]},
            allow_mana_abilities?: false,
            cancellable?: false,
            source: nil
          }
      }

      assert {:fail, msg_ord} =
               Checks.check_viewer_projection(order_omni, leaked_order, :alice, rules)

      assert msg_ord =~ "999999"

      repl_omni = %{omni | pending_prompt: %{player_id: :alice, kind: :choose_replacement}}

      leaked_repl_cand = %{
        proj_alice
        | entering_battlefield: [],
          pending_prompt: %{
            id: 1,
            player_id: :alice,
            kind: :choose_replacement,
            message: "Choose",
            options: %{
              candidates: [%{id: {:rule, :x}, source_object_id: dead_oid}],
              event: %{kind: :damage, source_id: nil}
            },
            allow_mana_abilities?: false,
            cancellable?: false,
            source: nil
          }
      }

      assert {:fail, msg_rc} =
               Checks.check_viewer_projection(repl_omni, leaked_repl_cand, :alice, rules)

      assert msg_rc =~ "999999"

      leaked_repl_ev =
        put_in(leaked_repl_cand, [:pending_prompt, :options], %{
          candidates: [%{id: {:rule, :x}, source_object_id: nil}],
          event: %{kind: :damage, source_id: dead_oid}
        })

      assert {:fail, msg_re} =
               Checks.check_viewer_projection(repl_omni, leaked_repl_ev, :alice, rules)

      assert msg_re =~ "999999"
    end
  end

  # --- Exhaustive Card Description Walker (F6) ---

  defp check_card_descriptions(card) do
    ctx = %{self_label: card.name, grantor_label: card.name}

    extracted =
      walk_abilities_for_descriptions(card.abilities, %{
        specs: [],
        costs: [],
        filters: [],
        may_tags: []
      })

    check_extracted_specs(card.name, extracted.specs, ctx) ++
      check_extracted_costs(card.name, extracted.costs, ctx) ++
      check_extracted_filters(card.name, extracted.filters, ctx) ++
      check_extracted_may_tags(card.name, extracted.may_tags)
  end

  defp check_fdn_target_phrases_against_oracle(card) do
    stripped_down = String.downcase(card.stripped_text)

    card
    |> extract_card_target_slots()
    |> Enum.flat_map(&check_one_fdn_target_slot(card, stripped_down, &1))
  end

  defp check_one_fdn_target_slot(card, stripped_down, {slot_origin, ts}) do
    branches =
      case ts.count do
        {:if_kicked, _, _} -> [false, true]
        _ -> [false]
      end

    Enum.flat_map(
      branches,
      &check_one_fdn_target_branch(card, stripped_down, slot_origin, ts, &1)
    )
  end

  defp check_one_fdn_target_branch(card, stripped_down, slot_origin, ts, kicked?) do
    ctx = %{self_label: card.name, grantor_label: card.name, kicked?: kicked?}
    bounds = sample_choose_bounds(ts, kicked?)

    choose_errors =
      case Descriptions.format_target_spec(ts, bounds, ctx) do
        {:ok, %{description: desc} = projected} ->
          phrase_err =
            if target_phrase_matches_oracle?(card.name, stripped_down, slot_origin, ts, desc),
              do: [],
              else: [{card.name, slot_origin, ts.id, desc, card.stripped_text}]

          check5_err =
            case PlainDataCheck.check_projection(
                   %{pending_prompt: %{kind: :choose_targets, options: %{spec: projected}}},
                   :alice
                 ) do
              :ok -> []
              {:fail, msg} -> [{card.name, slot_origin, ts.id, :check5_choose, msg}]
            end

          phrase_err ++ check5_err

        other ->
          [{card.name, slot_origin, ts.id, other}]
      end

    retarget_errors = check_one_fdn_retarget_branch(card, slot_origin, ts, kicked?, ctx)
    choose_errors ++ retarget_errors
  end

  defp check_one_fdn_retarget_branch(card, slot_origin, ts, kicked?, ctx) do
    retarget_ctx = Map.put(ctx, :retarget?, true)

    ts
    |> sample_retarget_counts(kicked?)
    |> Enum.flat_map(&check_one_fdn_retarget_count(card, slot_origin, ts, &1, retarget_ctx))
  end

  defp check_one_fdn_retarget_count(card, slot_origin, ts, count, retarget_ctx) do
    case Descriptions.format_target_spec(ts, {count, count}, retarget_ctx) do
      {:ok, %{divide: nil} = projected} ->
        verify_retarget_projection_check5(card, slot_origin, ts, count, projected)

      other ->
        [{card.name, slot_origin, ts.id, {:retarget_format, count}, other}]
    end
  end

  defp verify_retarget_projection_check5(card, slot_origin, ts, count, projected) do
    current = Enum.map(1..count, &{:object, &1})

    slot = %{
      slot_id: ts.id,
      spec: projected,
      current: current,
      legal_targets: current,
      kept_division: if(is_integer(ts.divide), do: List.duplicate(1, count), else: nil)
    }

    case PlainDataCheck.check_projection(
           %{pending_prompt: %{kind: :choose_new_targets, options: %{slots: [slot]}}},
           :alice
         ) do
      :ok -> []
      {:fail, msg} -> [{card.name, slot_origin, ts.id, {:check5_retarget, count}, msg}]
    end
  end

  defp sample_choose_bounds(ts, kicked?) do
    resolved = TargetSpec.resolve_for_kicker(ts, kicked?)
    {raw_min, raw_max} = TargetSpec.count_bounds(resolved)
    min_c = if is_integer(resolved.divide), do: max(raw_min, 1), else: raw_min

    max_c =
      case {raw_max, resolved.divide} do
        {:infinity, d} when is_integer(d) -> d
        {:infinity, _} -> max(min_c, 3)
        {m, d} when is_integer(d) -> min(m, d)
        {m, _} -> m
      end

    {min_c, max(min_c, max_c)}
  end

  defp sample_retarget_counts(ts, kicked?) do
    {min_c, max_c} = sample_choose_bounds(ts, kicked?)
    low = max(min_c, 1)
    high = min(max_c, 3)

    if low <= high do
      Enum.to_list(low..high)
    else
      []
    end
  end

  defp extract_card_target_slots(card) do
    Enum.flat_map(card.abilities, fn ab ->
      case ab do
        %{kind: :enchant, filter: filter} ->
          [{:enchant, %TargetSpec{id: :enchant, filter: filter, count: 1}}]

        %{kind: :activated, equip?: true} ->
          ab |> collect_target_specs_in_term() |> Enum.map(&{:equip, &1})

        other ->
          other |> collect_target_specs_in_term() |> Enum.map(&{:normal, &1})
      end
    end)
  end

  defp collect_target_specs_in_term(%TargetSpec{} = ts), do: [ts]

  defp collect_target_specs_in_term(map) when is_map(map) do
    vals =
      if is_struct(map), do: map |> Map.from_struct() |> Map.values(), else: Map.values(map)

    Enum.flat_map(vals, &collect_target_specs_in_term/1)
  end

  defp collect_target_specs_in_term(list) when is_list(list),
    do: Enum.flat_map(list, &collect_target_specs_in_term/1)

  defp collect_target_specs_in_term(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.flat_map(&collect_target_specs_in_term/1)

  defp collect_target_specs_in_term(_), do: []

  defp target_phrase_matches_oracle?(card_name, stripped_down, slot_origin, ts, desc) do
    desc_down = String.downcase(desc)

    cond do
      String.contains?(stripped_down, desc_down) ->
        true

      # CR 303.4a / CR 702.5a: Aura enchant slot targets the quality named in "Enchant [quality]".
      slot_origin == :enchant and String.starts_with?(desc_down, "target ") ->
        quality = String.replace_prefix(desc_down, "target ", "")
        String.contains?(stripped_down, "enchant #{quality}")

      # CR 702.6a: Equip target ("target creature you control") is defined by rule, not stripped text.
      slot_origin == :equip and desc_down == "target creature you control" ->
        true

      # Audited semantic normalizations in PREME's closed TargetSpec predicate grammar:
      # 1) Verb-governed graveyard preposition ("in your/a/the same graveyard" vs "from your/a/a single graveyard")
      #    plus self-name shortening ("Alesha's power" / "this creature's power").
      # 2) Cross-slot anaphoric {:attached_to_slot, _} -> "attached to that permanent" vs "attached to that creature".
      true ->
        normalized_oracle_exception?(card_name, stripped_down, ts, desc_down)
    end
  end

  defp normalized_oracle_exception?(card_name, stripped_down, _ts, desc_down) do
    short_name = card_name |> String.split(",") |> hd() |> String.downcase()
    full_name = String.downcase(card_name)

    candidates = [
      String.replace(desc_down, "in your graveyard", "from your graveyard"),
      String.replace(desc_down, "in a graveyard", "from a graveyard"),
      String.replace(desc_down, "in the same graveyard", "from a single graveyard"),
      String.replace(desc_down, "attached to that permanent", "attached to that creature"),
      desc_down
      |> String.replace("in your graveyard", "from your graveyard")
      |> String.replace("#{full_name}'s power", "#{short_name}'s power"),
      desc_down
      |> String.replace("in your graveyard", "from your graveyard")
      |> String.replace("#{full_name}'s power", "this creature's power")
    ]

    Enum.any?(candidates, &String.contains?(stripped_down, &1))
  end

  defp check_extracted_may_tags(card_name, may_tags) do
    Enum.flat_map(may_tags, fn tag ->
      desc = Descriptions.describe_may_action(tag)

      if desc != "" and desc != "perform optional action" do
        []
      else
        [{card_name, :may_action, tag, "fell back to generic description #{inspect(desc)}"}]
      end
    end)
  end

  defp check_extracted_specs(card_name, specs, ctx) do
    Enum.flat_map(specs, &check_one_extracted_spec(card_name, &1, ctx))
  end

  defp check_one_extracted_spec(card_name, ts, ctx) do
    bounds = sample_choose_bounds(ts, false)

    case Descriptions.format_target_spec(ts, bounds, ctx) do
      {:ok, %{description: desc} = projected} when is_binary(desc) and desc != "" ->
        check_grammar_sanity(card_name, :target_spec, ts, desc) ++
          verify_choose_spec_check5(card_name, ts, projected)

      other ->
        [{card_name, :target_spec, ts, other}]
    end
  end

  defp verify_choose_spec_check5(card_name, ts, projected) do
    case PlainDataCheck.check_projection(
           %{pending_prompt: %{kind: :choose_targets, options: %{spec: projected}}},
           :alice
         ) do
      :ok -> []
      {:fail, msg} -> [{card_name, :target_spec_check5, ts, msg}]
    end
  end

  defp check_extracted_costs(card_name, costs, ctx) do
    Enum.flat_map(costs, fn elem ->
      case Descriptions.format_cost_element(elem, ctx) do
        {:ok, desc} when is_binary(desc) and desc != "" ->
          check_grammar_sanity(card_name, :cost, elem, desc)

        other ->
          [{card_name, :cost, elem, other}]
      end
    end)
  end

  defp check_extracted_filters(card_name, filters, ctx) do
    Enum.flat_map(filters, &check_one_filter(card_name, &1, ctx))
  end

  defp check_one_filter(card_name, pred, ctx) do
    with {:ok, sing} <- Descriptions.format_predicate(pred, ctx, plural?: false),
         {:ok, plur} <- Descriptions.format_predicate(pred, ctx, plural?: true),
         true <- non_empty_str?(sing) and non_empty_str?(plur) do
      check_grammar_sanity(card_name, :filter, pred, sing) ++
        check_grammar_sanity(card_name, :filter_plural, pred, plur)
    else
      other -> [{card_name, :filter, pred, other}]
    end
  end

  defp non_empty_str?(s), do: is_binary(s) and s != ""

  defp check_grammar_sanity(card_name, kind, node, text) do
    bad_patterns = [
      "you controls",
      "in a graveyard in the same graveyard",
      "that isn't target",
      "target you control",
      "an other ",
      " target,",
      " white blue target",
      "white, blue, black, red, or green"
    ]

    case Enum.find(bad_patterns, &String.contains?(text, &1)) do
      nil -> []
      pat -> [{card_name, kind, node, "matched bad pattern #{inspect(pat)} in #{inspect(text)}"}]
    end
  end

  defp walk_abilities_for_descriptions(term, acc) when is_map(term) do
    acc =
      case term do
        %TargetSpec{} = ts ->
          %{acc | specs: [ts | acc.specs]}

        %{kind: :keyword, keywords: kws} when is_list(kws) ->
          ward_costs =
            Enum.flat_map(kws, fn
              {:ward, costs} when is_list(costs) -> costs
              _ -> []
            end)

          %{acc | costs: ward_costs ++ acc.costs}

        %{cost: costs} when is_list(costs) ->
          %{acc | costs: costs ++ acc.costs}

        %{choices: choices} when is_list(choices) ->
          choice_costs =
            Enum.flat_map(choices, fn
              %{cost: cs} when is_list(cs) -> cs
              _ -> []
            end)

          %{acc | costs: choice_costs ++ acc.costs}

        _ ->
          acc
      end

    acc = extract_map_filter(term, acc)

    values =
      if is_struct(term), do: term |> Map.from_struct() |> Map.values(), else: Map.values(term)

    Enum.reduce(values, acc, &walk_abilities_for_descriptions/2)
  end

  defp walk_abilities_for_descriptions(term, acc) when is_list(term) do
    Enum.reduce(term, acc, &walk_abilities_for_descriptions/2)
  end

  defp walk_abilities_for_descriptions(term, acc) when is_tuple(term) do
    acc = extract_tuple_node(term, acc)
    term |> Tuple.to_list() |> Enum.reduce(acc, &walk_abilities_for_descriptions/2)
  end

  defp walk_abilities_for_descriptions(_other, acc), do: acc

  defp extract_tuple_node({:choose_and_sacrifice, _, pred, _}, acc),
    do: %{acc | filters: [pred | acc.filters]}

  defp extract_tuple_node({:choose_and_move, _, _, pred, _, _}, acc),
    do: %{acc | filters: [pred | acc.filters]}

  defp extract_tuple_node({:choose_and_untap, _, pred, _}, acc),
    do: %{acc | filters: [pred | acc.filters]}

  defp extract_tuple_node({:look_top_and_pick, _, _, pred, _}, acc),
    do: %{acc | filters: [pred | acc.filters]}

  defp extract_tuple_node({:search_library, _, pred, _}, acc),
    do: %{acc | filters: [pred | acc.filters]}

  defp extract_tuple_node({:reveal_until_and_move, _, pred, _}, acc),
    do: %{acc | filters: [pred | acc.filters]}

  defp extract_tuple_node({:reveal_hand_and_choose_discard, _, _, pred}, acc),
    do: %{acc | filters: [pred | acc.filters]}

  defp extract_tuple_node({:may_pay_cost, _, costs, _}, acc) when is_list(costs),
    do: %{acc | costs: costs ++ acc.costs}

  defp extract_tuple_node({:counter_unless_pays, _, costs, _}, acc) when is_list(costs),
    do: %{acc | costs: costs ++ acc.costs}

  defp extract_tuple_node({:may, _, inner}, acc),
    do: %{acc | may_tags: [extract_may_tag(inner) | acc.may_tags]}

  defp extract_tuple_node(_term, acc), do: acc

  defp extract_may_tag(inner), do: VM.may_action_tag(inner)

  defp extract_map_filter(%{filter: {:predicate, pred}}, acc) do
    %{acc | filters: [pred | acc.filters]}
  end

  defp extract_map_filter(%{kind: kind, filter: pred}, acc)
       when kind in [:static, :enchant, :cast_permission, :cost_reduction, :additional_cost] and
              not is_nil(pred) do
    if match?({:player, _}, pred), do: acc, else: %{acc | filters: [pred | acc.filters]}
  end

  defp extract_map_filter(_term, acc), do: acc
end
