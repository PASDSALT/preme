defmodule Preme.BatchFDriversTest do
  @moduledoc """
  Unit tests for Batch F (CORE.md §24.9):
    1. Every CR 702 keyword (printed or gained from continuous effects, Equipment/Auras,
       or CR 122.1b keyword counters) projects as a `projected_ability()` with
       `from_keyword?: true`, `granted?: boolean()` (`line: nil` when granted),
       full Oracle text (reminder text stripped), real CR 702 kind, exact
       `legal_actions/2`/prompt IDs, redundant deduplication (printed wins over gained),
       and full preservation of non-redundant instances, with bidirectional Check 5
       agreement against `:keywords`.
    2. Prompt messages name zero internal terms (no slot IDs like `(t1)`, no Elixir
       ranges `0..1`/`1..3`, no raw atoms/snake_case/arrow syntax), enforced by Check 5.
    3. Target slot `projected_target_spec().description` gives the complete card-style
       target phrase (count, article, `"target"`, singular/plural agreement, constraint).
    4. Adapter interchangeability (`StepExecutor`) normalizes self-OIDs and unlabeled
       attachment OIDs inside granted keyword abilities.
  """
  use ExUnit.Case, async: true

  alias Preme.Engine
  alias Preme.Oracle.Checks
  alias Preme.Oracle.PlainDataCheck
  alias Preme.Oracle.Runner
  alias Preme.Oracle.Setup
  alias Preme.Oracle.StepExecutor
  alias Preme.Projection
  alias Preme.Projection.Descriptions
  alias Preme.Projection.Details
  alias Preme.Prompt
  alias Preme.TargetSpec
  alias Preme.TestCardStore

  setup_all do
    {:ok, store: TestCardStore.default!()}
  end

  # --- Helpers ---

  defp build_state(setup_map, store) do
    {:ok, state, labels} = Setup.build(%{"setup" => setup_map}, store)
    {state, labels}
  end

  defp obj_id(state, labels, label) do
    eid = Map.fetch!(labels, label)
    Map.fetch!(Projection.omniscient(state).entity_to_object, eid)
  end

  defp find_projected_object(proj, oid) do
    player_objs =
      proj.players
      |> Map.values()
      |> Enum.flat_map(fn p ->
        hand = if is_list(p.hand), do: p.hand, else: []

        lib_top =
          if is_map(p.library) and Map.has_key?(p.library, :top), do: [p.library.top], else: []

        hand ++ p.graveyard ++ lib_top
      end)

    all =
      proj.battlefield ++
        proj.entering_battlefield ++
        proj.stack ++
        proj.exile ++
        proj.command ++
        player_objs

    Enum.find(all, &(&1.object_id == oid))
  end

  defp pass_both(state) do
    p1 = Projection.omniscient(state).priority_player_id
    {:ok, s1, e1} = Engine.handle_action(state, p1, :pass_priority)
    assert :ok = Checks.check_transition(state, s1, e1)
    p2 = Projection.omniscient(s1).priority_player_id
    {s1, Engine.handle_action(s1, p2, :pass_priority)}
  end

  defp advance_to_next_turn(state, target_turn) do
    omni = Projection.omniscient(state)

    if omni.turn_number >= target_turn and omni.step == :upkeep do
      state
    else
      state
      |> advance_one_turn_step(omni)
      |> advance_to_next_turn(target_turn)
    end
  end

  defp advance_one_turn_step(state, %{pending_prompt: %Prompt{} = pr}) do
    answer = default_prompt_answer(pr)
    {:ok, next, evs} = Engine.handle_action(state, pr.player_id, {:respond, pr.id, answer})
    assert :ok = Checks.check_transition(state, next, evs)
    next
  end

  defp advance_one_turn_step(state, %{priority_player_id: pid}) do
    {next, evs} =
      case Engine.handle_action(state, pid, :pass_priority) do
        {:ok, s, e} -> {s, e}
        {:awaiting_input, _, _, s, e} -> {s, e}
      end

    assert :ok = Checks.check_transition(state, next, evs)
    next
  end

  defp default_prompt_answer(%Prompt{kind: :declare_attackers}), do: %{}
  defp default_prompt_answer(%Prompt{kind: :declare_blockers}), do: %{}

  defp default_prompt_answer(%Prompt{kind: :cleanup_discard, options: opts}),
    do: Enum.take(opts.hand, opts.count)

  defp check_both_viewers_plain(state) do
    assert :ok = Checks.check_state_invariants(state)
    {Projection.for_player(state, :alice), Projection.for_player(state, :bob)}
  end

  # --- 1. Every Keyword Is One Projected Ability ---

  describe "1. Every keyword is one projected ability with full text and printed/gained provenance" do
    test "Crash Through on Monastery Swiftspear (and Foundations Elementalist Adept): Trample gained, then gone after cleanup; redundant Trample keeps printed",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "turn" => %{"step" => "precombat_main"},
            "alice" => %{
              "battlefield" => [
                %{"swiftspear" => "Monastery Swiftspear"},
                %{"adept" => "Elementalist Adept"},
                %{"trampler" => "Gnarlid Colony"},
                %{"m1" => "Mountain"}
              ],
              "hand" => [%{"crash" => "Crash Through"}]
            },
            "bob" => %{}
          },
          store
        )

      sw_oid = obj_id(state, labels, "swiftspear")
      adept_oid = obj_id(state, labels, "adept")
      trampler_oid = obj_id(state, labels, "trampler")

      # Before Crash Through: printed keywords only (`granted?: false`).
      {proj_a0, proj_b0} = check_both_viewers_plain(state)

      for proj <- [proj_a0, proj_b0] do
        sw = find_projected_object(proj, sw_oid)

        assert Enum.map(sw.abilities, &{&1.kind, &1.text, &1.from_keyword?, &1.granted?, &1.line}) ==
                 [
                   {:static, "Haste", true, false, 1},
                   {:triggered, "Prowess", true, false, 2}
                 ]

        refute :trample in sw.keywords
      end

      # Cast Crash Through (triggers Prowess on both Monastery Swiftspear & Elementalist Adept, then resolves).
      crash_oid = obj_id(state, labels, "crash")

      {:awaiting_input, :alice, %Prompt{id: pay_id, kind: :pay_mana}, st_pay, ev_pay} =
        Engine.handle_action(state, :alice, {:cast_spell, crash_oid})

      assert :ok = Checks.check_transition(state, st_pay, ev_pay)

      {:awaiting_input, :alice, %Prompt{id: ord_id, kind: :order_triggers} = ord_pr, st_ord,
       ev_ord} =
        Engine.handle_action(st_pay, :alice, {:respond, pay_id, :auto_pay})

      assert :ok = Checks.check_transition(st_pay, st_ord, ev_ord)

      {:ok, st_stacked, ev_stacked} =
        Engine.handle_action(st_ord, :alice, {:respond, ord_id, ord_pr.options.trigger_ids})

      assert :ok = Checks.check_transition(st_ord, st_stacked, ev_stacked)

      # Resolve both Prowess triggers, then resolve Crash Through.
      {s1, {:ok, st_r1, e1}} = pass_both(st_stacked)
      assert :ok = Checks.check_transition(s1, st_r1, e1)
      {s2, {:ok, st_r2, e2}} = pass_both(st_r1)
      assert :ok = Checks.check_transition(s2, st_r2, e2)
      {s3, {:ok, st_after, e3}} = pass_both(st_r2)
      assert :ok = Checks.check_transition(s3, st_after, e3)

      # After Crash Through resolves: both players see gained Trample on Swiftspear & Elementalist Adept.
      {proj_a1, proj_b1} = check_both_viewers_plain(st_after)

      for proj <- [proj_a1, proj_b1] do
        sw = find_projected_object(proj, sw_oid)
        assert :trample in sw.keywords

        assert Enum.map(sw.abilities, &{&1.kind, &1.text, &1.from_keyword?, &1.granted?, &1.line}) ==
                 [
                   {:static, "Haste", true, false, 1},
                   {:triggered, "Prowess", true, false, 2},
                   {:static, "Trample", true, true, nil}
                 ]

        adept = find_projected_object(proj, adept_oid)
        assert :trample in adept.keywords

        assert Enum.any?(
                 adept.abilities,
                 &(&1.kind == :static and &1.text == "Trample" and &1.from_keyword? and
                     &1.granted? and is_nil(&1.line))
               )

        # Unkicked Gnarlid Colony has Kicker and no printed Trample, so it gains one granted Trample.
        trampler = find_projected_object(proj, trampler_oid)
        trample_abs = Enum.filter(trampler.abilities, &(&1.text == "Trample"))
        assert [%{granted?: true, from_keyword?: true, line: nil}] = trample_abs
      end

      # Advance past cleanup into the next turn: Trample is gone from both :abilities and :keywords.
      st_next = advance_to_next_turn(st_after, Projection.omniscient(st_after).turn_number + 1)
      {proj_a2, proj_b2} = check_both_viewers_plain(st_next)

      for proj <- [proj_a2, proj_b2] do
        sw = find_projected_object(proj, sw_oid)
        refute :trample in sw.keywords
        refute Enum.any?(sw.abilities, &(&1.text == "Trample"))

        adept = find_projected_object(proj, adept_oid)
        refute :trample in adept.keywords
        refute Enum.any?(adept.abilities, &(&1.text == "Trample"))
      end
    end

    test "Crash Through on a creature with printed Trample keeps printed Trample (CR 702.19g)",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "turn" => %{"step" => "precombat_main"},
            "alice" => %{
              "battlefield" => [
                %{"animist" => "Ashroot Animist"},
                %{"m1" => "Mountain"}
              ],
              "hand" => [%{"crash" => "Crash Through"}]
            },
            "bob" => %{}
          },
          store
        )

      animist_oid = obj_id(state, labels, "animist")
      crash_oid = obj_id(state, labels, "crash")

      {:awaiting_input, :alice, %Prompt{id: pay_id}, st_pay, ev1} =
        Engine.handle_action(state, :alice, {:cast_spell, crash_oid})

      assert :ok = Checks.check_transition(state, st_pay, ev1)

      {:ok, st_cast, ev2} = Engine.handle_action(st_pay, :alice, {:respond, pay_id, :auto_pay})
      assert :ok = Checks.check_transition(st_pay, st_cast, ev2)

      {s1, {:ok, st_res, ev3}} = pass_both(st_cast)
      assert :ok = Checks.check_transition(s1, st_res, ev3)

      {proj_a, proj_b} = check_both_viewers_plain(st_res)

      for proj <- [proj_a, proj_b] do
        animist = find_projected_object(proj, animist_oid)
        tramples = Enum.filter(animist.abilities, &(&1.text == "Trample"))

        assert [
                 %{
                   id: {:line, 1},
                   line: 1,
                   kind: :static,
                   text: "Trample",
                   from_keyword?: true,
                   granted?: false
                 }
               ] = tramples
      end
    end

    test "Short Bow (and Foundations Swiftfoot Boots) attached and unattached: Equip and granted keywords",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "turn" => %{"step" => "precombat_main"},
            "alice" => %{
              "battlefield" => [
                %{"bow" => "Short Bow"},
                %{"boots" => "Swiftfoot Boots"},
                %{"bear1" => "Bear Cub"},
                %{"bear2" => "Bear Cub"},
                %{"p1" => "Plains"},
                %{"p2" => "Plains"},
                %{"p3" => "Plains"}
              ]
            },
            "bob" => %{}
          },
          store
        )

      bow_oid = obj_id(state, labels, "bow")
      boots_oid = obj_id(state, labels, "boots")
      bear1_oid = obj_id(state, labels, "bear1")
      bear2_oid = obj_id(state, labels, "bear2")

      # Unattached: Equip {1} is `from_keyword?: true, granted?: false, kind: :activated` with exact legal_actions ID.
      {proj_a0, proj_b0} = check_both_viewers_plain(state)
      actions = Engine.legal_actions(state, :alice)

      for {eq_oid, proj} <- [{bow_oid, proj_a0}, {bow_oid, proj_b0}, {boots_oid, proj_a0}] do
        eq = find_projected_object(proj, eq_oid)
        assert :equip in eq.keywords

        assert [
                 %{
                   id: equip_id,
                   kind: :activated,
                   text: "Equip {1}",
                   from_keyword?: true,
                   granted?: false,
                   line: 2
                 }
               ] = Enum.filter(eq.abilities, & &1.from_keyword?)

        assert {:activate_ability, eq_oid, equip_id} in actions
      end

      # Equip Short Bow to bear1.
      bow_equip_id =
        proj_a0
        |> find_projected_object(bow_oid)
        |> Map.fetch!(:abilities)
        |> Enum.find(& &1.from_keyword?)
        |> Map.fetch!(:id)

      {:awaiting_input, :alice, %Prompt{id: t1_id, kind: :choose_targets}, st_t1, ev_t1} =
        Engine.handle_action(state, :alice, {:activate_ability, bow_oid, bow_equip_id})

      assert :ok = Checks.check_transition(state, st_t1, ev_t1)

      {:awaiting_input, :alice, %Prompt{id: p1_id, kind: :pay_mana}, st_p1, ev_p1} =
        Engine.handle_action(st_t1, :alice, {:respond, t1_id, [{:object, bear1_oid}]})

      assert :ok = Checks.check_transition(st_t1, st_p1, ev_p1)

      {:ok, st_eq1, ev_eq1} = Engine.handle_action(st_p1, :alice, {:respond, p1_id, :auto_pay})
      assert :ok = Checks.check_transition(st_p1, st_eq1, ev_eq1)

      {s_eq1, {:ok, st_att, ev_att}} = pass_both(st_eq1)
      assert :ok = Checks.check_transition(s_eq1, st_att, ev_att)

      # Attached to bear1: bear1 has Reach and Vigilance (`from_keyword?: true, granted?: true, line: nil`).
      {proj_a1, proj_b1} = check_both_viewers_plain(st_att)

      for proj <- [proj_a1, proj_b1] do
        b1 = find_projected_object(proj, bear1_oid)
        assert :reach in b1.keywords
        assert :vigilance in b1.keywords

        assert Enum.map(b1.abilities, &{&1.kind, &1.text, &1.from_keyword?, &1.granted?, &1.line}) ==
                 [
                   {:static, "Reach", true, true, nil},
                   {:static, "Vigilance", true, true, nil}
                 ]

        b2 = find_projected_object(proj, bear2_oid)
        assert b2.keywords == []
        assert b2.abilities == []
      end

      # Re-equip Short Bow onto bear2 (unattaching from bear1) and equip Swiftfoot Boots onto bear1.
      {:awaiting_input, :alice, %Prompt{id: t2_id}, st_t2, _} =
        Engine.handle_action(st_att, :alice, {:activate_ability, bow_oid, bow_equip_id})

      {:awaiting_input, :alice, %Prompt{id: p2_id}, st_p2, _} =
        Engine.handle_action(st_t2, :alice, {:respond, t2_id, [{:object, bear2_oid}]})

      {:ok, st_eq2, _} = Engine.handle_action(st_p2, :alice, {:respond, p2_id, :auto_pay})
      {_, {:ok, st_moved, _}} = pass_both(st_eq2)

      boots_equip_id =
        proj_a0
        |> find_projected_object(boots_oid)
        |> Map.fetch!(:abilities)
        |> Enum.find(& &1.from_keyword?)
        |> Map.fetch!(:id)

      {:awaiting_input, :alice, %Prompt{id: t3_id}, st_t3, _} =
        Engine.handle_action(st_moved, :alice, {:activate_ability, boots_oid, boots_equip_id})

      {:awaiting_input, :alice, %Prompt{id: p3_id}, st_p3, _} =
        Engine.handle_action(st_t3, :alice, {:respond, t3_id, [{:object, bear1_oid}]})

      {:ok, st_eq3, _} = Engine.handle_action(st_p3, :alice, {:respond, p3_id, :auto_pay})
      {_, {:ok, st_final, _}} = pass_both(st_eq3)

      {proj_a2, proj_b2} = check_both_viewers_plain(st_final)

      for proj <- [proj_a2, proj_b2] do
        b1 = find_projected_object(proj, bear1_oid)
        refute :reach in b1.keywords
        refute :vigilance in b1.keywords
        assert :hexproof in b1.keywords
        assert :haste in b1.keywords

        assert Enum.map(b1.abilities, &{&1.kind, &1.text, &1.from_keyword?, &1.granted?, &1.line}) ==
                 [
                   {:static, "Hexproof", true, true, nil},
                   {:static, "Haste", true, true, nil}
                 ]

        b2 = find_projected_object(proj, bear2_oid)
        assert :reach in b2.keywords
        assert :vigilance in b2.keywords

        assert Enum.map(b2.abilities, &{&1.kind, &1.text, &1.from_keyword?, &1.granted?, &1.line}) ==
                 [
                   {:static, "Reach", true, true, nil},
                   {:static, "Vigilance", true, true, nil}
                 ]
      end
    end

    test "Think Twice in hand and graveyard (+ Sphinx of Forgotten Lore second Flashback), Pacifism, Burst Lightning, Claws Out",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "turn" => %{"step" => "beginning_of_combat"},
            "alice" => %{
              "battlefield" => [
                %{"sphinx" => "Sphinx of Forgotten Lore"},
                %{"pacifism" => %{"card" => "Pacifism", "attached_to" => "bear"}}
              ],
              "hand" => [
                %{"tt_hand" => "Think Twice"},
                %{"bolt" => "Burst Lightning"},
                %{"claws" => "Claws Out"}
              ],
              "graveyard" => [%{"tt_gy" => "Think Twice"}]
            },
            "bob" => %{
              "battlefield" => [%{"bear" => "Bear Cub"}]
            }
          },
          store
        )

      {proj_a, proj_b} = check_both_viewers_plain(state)

      # Think Twice in Alice's hand and in Alice's graveyard (visible to both players in graveyard).
      tt_hand = find_projected_object(proj_a, obj_id(state, labels, "tt_hand"))
      assert tt_hand.keywords == [:flashback]

      assert Enum.map(tt_hand.abilities, &{&1.kind, &1.text, &1.from_keyword?, &1.granted?}) == [
               {:spell, "Draw a card.", false, false},
               {:static, "Flashback {2}{U}", true, false}
             ]

      tt_gy_oid = obj_id(state, labels, "tt_gy")

      for proj <- [proj_a, proj_b] do
        tt_gy = find_projected_object(proj, tt_gy_oid)
        assert tt_gy.keywords == [:flashback]

        assert Enum.map(tt_gy.abilities, &{&1.kind, &1.text, &1.from_keyword?, &1.granted?}) == [
                 {:spell, "Draw a card.", false, false},
                 {:static, "Flashback {2}{U}", true, false}
               ]
      end

      # Pacifism (visible to both players): Enchant creature is `from_keyword?: true, kind: :static`.
      pac_oid = obj_id(state, labels, "pacifism")

      for proj <- [proj_a, proj_b] do
        pac = find_projected_object(proj, pac_oid)
        assert pac.keywords == [:enchant]

        assert Enum.map(pac.abilities, &{&1.kind, &1.text, &1.from_keyword?, &1.granted?}) == [
                 {:static, "Enchant creature", true, false},
                 {:static, Preme.TestText.line!(:enchanted_restriction), false, false}
               ]
      end

      # Burst Lightning (Kicker {4}) and Claws Out (Affinity for Cats) in hand.
      bolt = find_projected_object(proj_a, obj_id(state, labels, "bolt"))
      assert bolt.keywords == [:kicker]

      assert [%{kind: :static, text: "Kicker {4}", from_keyword?: true, granted?: false, line: 1}] =
               Enum.filter(bolt.abilities, & &1.from_keyword?)

      claws = find_projected_object(proj_a, obj_id(state, labels, "claws"))
      assert claws.keywords == [:affinity]

      assert [
               %{
                 kind: :static,
                 text: "Affinity for Cats",
                 from_keyword?: true,
                 granted?: false,
                 line: 1
               }
             ] = Enum.filter(claws.abilities, & &1.from_keyword?)

      # CR 702.34a / CR 113.2c: Attack with Sphinx of Forgotten Lore to grant Think Twice in graveyard
      # a second Flashback ({1}{U}). Both Flashback abilities project (one printed, one granted).
      assert Projection.omniscient(state).step == :beginning_of_combat
      sphinx_oid = obj_id(state, labels, "sphinx")

      {_, {:awaiting_input, :alice, %Prompt{id: atk_id, kind: :declare_attackers}, st_atk, _}} =
        pass_both(state)

      {:awaiting_input, :alice, %Prompt{id: trig_t_id, kind: :choose_targets}, st_tt, _} =
        Engine.handle_action(
          st_atk,
          :alice,
          {:respond, atk_id, %{sphinx_oid => {:player, :bob}}}
        )

      {:ok, st_stacked, _} =
        Engine.handle_action(st_tt, :alice, {:respond, trig_t_id, [{:object, tt_gy_oid}]})

      {s_res, {:ok, st_after, ev_res}} = pass_both(st_stacked)
      assert :ok = Checks.check_transition(s_res, st_after, ev_res)

      {proj_a2, proj_b2} = check_both_viewers_plain(st_after)

      for proj <- [proj_a2, proj_b2] do
        tt_gy = find_projected_object(proj, tt_gy_oid)
        assert tt_gy.keywords == [:flashback]

        fb_abs = Enum.filter(tt_gy.abilities, & &1.from_keyword?)

        assert Enum.map(fb_abs, &{&1.kind, &1.text, &1.granted?, &1.line}) == [
                 {:static, "Flashback {2}{U}", false, 2},
                 {:static, "Flashback {1}{U}", true, nil}
               ]
      end
    end

    test "Ward paid in mana (Tolarian Terror) and paid otherwise (Sire of Seven Deaths, Ovika), plus Crew (Cultivator's Caravan)",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "turn" => %{"step" => "precombat_main"},
            "alice" => %{
              "battlefield" => [
                %{"terror" => "Tolarian Terror"},
                %{"sire" => "Sire of Seven Deaths"},
                %{"ovika" => "Ovika, Enigma Goliath"},
                %{"caravan" => "Cultivator's Caravan"},
                %{"bear" => "Bear Cub"},
                %{"bear2" => "Bear Cub"}
              ]
            },
            "bob" => %{
              "battlefield" => [%{"i1" => "Island"}],
              "hand" => [%{"unsummon" => "Unsummon"}]
            }
          },
          store
        )

      terror_oid = obj_id(state, labels, "terror")
      sire_oid = obj_id(state, labels, "sire")
      ovika_oid = obj_id(state, labels, "ovika")
      caravan_oid = obj_id(state, labels, "caravan")

      {proj_a, proj_b} = check_both_viewers_plain(state)
      actions = Engine.legal_actions(state, :alice)

      for proj <- [proj_a, proj_b] do
        terror = find_projected_object(proj, terror_oid)
        assert terror.keywords == [{:ward, "{2}"}]

        assert [
                 %{
                   id: {:keyword_trigger, {:line, 2}, 0},
                   kind: :triggered,
                   text: "Ward {2}",
                   from_keyword?: true,
                   granted?: false,
                   line: 2
                 }
               ] = Enum.filter(terror.abilities, & &1.from_keyword?)

        sire = find_projected_object(proj, sire_oid)
        assert {:ward, "Pay 7 life"} in sire.keywords

        assert [
                 %{
                   id: {:keyword_trigger, {:line, 4}, 0},
                   kind: :triggered,
                   text: "Ward—Pay 7 life.",
                   from_keyword?: true,
                   granted?: false,
                   line: 4
                 }
               ] = Enum.filter(sire.abilities, &(&1.kind == :triggered))

        ovika = find_projected_object(proj, ovika_oid)
        assert {:ward, "{3}, Pay 3 life"} in ovika.keywords

        assert Enum.any?(
                 ovika.abilities,
                 &(&1.kind == :triggered and &1.text == "Ward—{3}, Pay 3 life." and
                     &1.from_keyword? and not &1.granted?)
               )

        caravan = find_projected_object(proj, caravan_oid)
        assert caravan.keywords == [{:crew, 3}]

        assert [
                 %{
                   id: crew_id,
                   kind: :activated,
                   text: "Crew 3",
                   from_keyword?: true,
                   granted?: false,
                   line: 2
                 }
               ] = Enum.filter(caravan.abilities, & &1.from_keyword?)

        assert {:activate_ability, caravan_oid, crew_id} in actions
      end
    end

    test "CR 122.1b keyword counters (fast path vs Layer 6 order, redundancy, and non-redundant exalted multiplicity)",
         %{store: store} do
      # Note: zero Foundations cards create keyword counters; set up via Engine.from_setup/1.
      # 1. Fast path (no continuous effects or static abilities) with out-of-order counter timestamps.
      {state_fast, labels_fast} =
        build_state(
          %{
            "turn" => %{"step" => "precombat_main"},
            "alice" => %{
              "battlefield" => [
                %{
                  "bear" => %{
                    "card" => "Bear Cub",
                    "counters" => %{
                      "flying" => 2,
                      "hexproof from black" => 1,
                      "trample" => 1,
                      "exalted" => 2
                    }
                  }
                }
              ]
            },
            "bob" => %{}
          },
          store
        )

      bear_oid = obj_id(state_fast, labels_fast, "bear")

      # Set counter_timestamps so trample (ts 1) was added before flying (ts 2) and hexproof from black (ts 3).
      st_ts =
        put_in(state_fast.objects[bear_oid].counter_timestamps, %{
          "trample" => 1,
          "flying" => 2,
          "hexproof from black" => 3,
          "exalted" => 4
        })

      {proj_fast_a, proj_fast_b} = check_both_viewers_plain(st_ts)

      for proj <- [proj_fast_a, proj_fast_b] do
        bear = find_projected_object(proj, bear_oid)

        assert Enum.map(
                 bear.abilities,
                 &{&1.kind, &1.text, &1.from_keyword?, &1.granted?, &1.line}
               ) ==
                 [
                   {:static, "Trample", true, true, nil},
                   {:static, "Flying", true, true, nil},
                   {:static, "Hexproof from black", true, true, nil},
                   {:triggered, "Exalted", true, true, nil},
                   {:triggered, "Exalted", true, true, nil}
                 ]
      end

      # 2. Same setup with a static ability on the board (forces full Layer 6 path):
      #    verify identical ability order & projections between fast path and Layer 6!
      {state_full, labels_full} =
        build_state(
          %{
            "turn" => %{"step" => "precombat_main"},
            "alice" => %{
              "battlefield" => [
                %{
                  "bear" => %{
                    "card" => "Bear Cub",
                    "counters" => %{
                      "flying" => 2,
                      "hexproof from black" => 1,
                      "trample" => 1,
                      "exalted" => 2
                    }
                  }
                },
                %{"boots" => "Swiftfoot Boots"}
              ]
            },
            "bob" => %{}
          },
          store
        )

      bear_full_oid = obj_id(state_full, labels_full, "bear")

      st_full_ts =
        put_in(state_full.objects[bear_full_oid].counter_timestamps, %{
          "trample" => 1,
          "flying" => 2,
          "hexproof from black" => 3,
          "exalted" => 4
        })

      {proj_full_a, _} = check_both_viewers_plain(st_full_ts)
      bear_full = find_projected_object(proj_full_a, bear_full_oid)
      bear_fast = find_projected_object(proj_fast_a, bear_oid)

      assert Enum.map(
               bear_full.abilities,
               &{&1.kind, &1.text, &1.from_keyword?, &1.granted?, &1.line}
             ) ==
               Enum.map(
                 bear_fast.abilities,
                 &{&1.kind, &1.text, &1.from_keyword?, &1.granted?, &1.line}
               )
    end

    test "granted multi-keyword :keyword ability propagates granted?: true and line: nil to every split entry",
         %{store: store} do
      {state, _} =
        build_state(
          %{"turn" => %{"step" => "precombat_main"}, "alice" => %{}, "bob" => %{}},
          store
        )

      %{chars: cm, rules: rules} = Preme.Characteristics.snapshot(state)

      granted_multi = %{
        id: {:granted_ability, {:floating, 1}, 0},
        line: 1,
        kind: :keyword,
        keywords: [:flying, :vigilance],
        granted?: true
      }

      projected =
        Details.project_abilities_for_viewer(
          state,
          cm,
          rules,
          [granted_multi],
          "Bear Cub",
          :alice
        )

      assert projected == [
               %{
                 id: {:keyword_entry, {:granted_ability, {:floating, 1}, 0}, 0},
                 line: nil,
                 kind: :static,
                 text: "Flying",
                 modes: [],
                 from_keyword?: true,
                 granted?: true
               },
               %{
                 id: {:keyword_entry, {:granted_ability, {:floating, 1}, 0}, 1},
                 line: nil,
                 kind: :static,
                 text: "Vigilance",
                 modes: [],
                 from_keyword?: true,
                 granted?: true
               }
             ]
    end

    test "CR 613.1f: Witness Protection removes abilities and later Crash Through survives",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "turn" => %{"step" => "precombat_main"},
            "alice" => %{
              "battlefield" => [
                %{"adept" => "Elementalist Adept"},
                %{"m1" => "Mountain"},
                %{"m2" => "Mountain"},
                %{"i1" => "Island"}
              ],
              "hand" => [
                %{"crash1" => "Crash Through"},
                %{"wp" => "Witness Protection"},
                %{"crash2" => "Crash Through"}
              ]
            },
            "bob" => %{}
          },
          store
        )

      adept_oid = obj_id(state, labels, "adept")

      # 1. Cast Crash Through #1 (earlier timestamp): Adept triggers Prowess, then gains Trample.
      {:awaiting_input, :alice, %Prompt{id: p1, kind: :pay_mana}, st_p1, ev1} =
        Engine.handle_action(state, :alice, {:cast_spell, obj_id(state, labels, "crash1")})

      assert :ok = Checks.check_transition(state, st_p1, ev1)

      {:ok, st_c1, ev2} = Engine.handle_action(st_p1, :alice, {:respond, p1, :auto_pay})
      assert :ok = Checks.check_transition(st_p1, st_c1, ev2)

      # Resolve Prowess trigger, then Crash Through #1.
      {s1, {:ok, st_r1, e1}} = pass_both(st_c1)
      assert :ok = Checks.check_transition(s1, st_r1, e1)
      {s2, {:ok, st_after_c1, e2}} = pass_both(st_r1)
      assert :ok = Checks.check_transition(s2, st_after_c1, e2)

      {pa1, pb1} = check_both_viewers_plain(st_after_c1)

      for proj <- [pa1, pb1] do
        adept = find_projected_object(proj, adept_oid)

        assert Enum.map(
                 adept.abilities,
                 &{&1.kind, &1.text, &1.from_keyword?, &1.granted?, &1.line}
               ) ==
                 [
                   {:static, "Flash", true, false, 1},
                   {:triggered, "Prowess", true, false, 2},
                   {:static, "Trample", true, true, nil}
                 ]

        assert MapSet.new(adept.keywords) == MapSet.new([:flash, :prowess, :trample])
      end

      # 2. Cast Witness Protection targeting Elementalist Adept (middle timestamp).
      #    Prowess triggers on cast and resolves first; then Witness Protection enters attached
      #    and removes all abilities (printed Flash/Prowess AND earlier-timestamp Trample).
      {:awaiting_input, :alice, %Prompt{id: t_wp, kind: :choose_targets}, st_twp, ev_twp} =
        Engine.handle_action(
          st_after_c1,
          :alice,
          {:cast_spell, obj_id(st_after_c1, labels, "wp")}
        )

      assert :ok = Checks.check_transition(st_after_c1, st_twp, ev_twp)

      {:awaiting_input, :alice, %Prompt{id: p_wp, kind: :pay_mana}, st_pwp, ev_pwp} =
        Engine.handle_action(st_twp, :alice, {:respond, t_wp, [{:object, adept_oid}]})

      assert :ok = Checks.check_transition(st_twp, st_pwp, ev_pwp)

      {:ok, st_wp_stack, ev_wps} =
        Engine.handle_action(st_pwp, :alice, {:respond, p_wp, :auto_pay})

      assert :ok = Checks.check_transition(st_pwp, st_wp_stack, ev_wps)

      {s3, {:ok, st_wp_r1, e3}} = pass_both(st_wp_stack)
      assert :ok = Checks.check_transition(s3, st_wp_r1, e3)
      {s4, {:ok, st_after_wp, e4}} = pass_both(st_wp_r1)
      assert :ok = Checks.check_transition(s4, st_after_wp, e4)

      {pa2, pb2} = check_both_viewers_plain(st_after_wp)

      for proj <- [pa2, pb2] do
        biz = find_projected_object(proj, adept_oid)
        assert biz.name == "Legitimate Businessperson"
        assert biz.keywords == []
        assert biz.abilities == []
      end

      # 3. Cast Crash Through #2 (later timestamp > Witness Protection):
      #    Prowess no longer triggers; Crash Through #2 resolves and grants Trample after
      #    Witness Protection's timestamp, so Trample survives while Flash/Prowess stay removed.
      {:awaiting_input, :alice, %Prompt{id: p2, kind: :pay_mana}, st_p2, ev_p2} =
        Engine.handle_action(
          st_after_wp,
          :alice,
          {:cast_spell, obj_id(st_after_wp, labels, "crash2")}
        )

      assert :ok = Checks.check_transition(st_after_wp, st_p2, ev_p2)

      {:ok, st_c2, ev_c2} = Engine.handle_action(st_p2, :alice, {:respond, p2, :auto_pay})
      assert :ok = Checks.check_transition(st_p2, st_c2, ev_c2)

      {s5, {:ok, st_after_c2, e5}} = pass_both(st_c2)
      assert :ok = Checks.check_transition(s5, st_after_c2, e5)

      {pa3, pb3} = check_both_viewers_plain(st_after_c2)

      for proj <- [pa3, pb3] do
        biz = find_projected_object(proj, adept_oid)
        assert biz.name == "Legitimate Businessperson"
        assert biz.keywords == [:trample]

        assert Enum.map(
                 biz.abilities,
                 &{&1.kind, &1.text, &1.from_keyword?, &1.granted?, &1.line}
               ) ==
                 [{:static, "Trample", true, true, nil}]
      end
    end

    test "CR 707.2 / 707.9a: Electroduplicate copies printed keywords and folds Haste exception",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "turn" => %{"step" => "precombat_main"},
            "alice" => %{
              "battlefield" => [
                %{"adept" => "Elementalist Adept"},
                %{"m1" => "Mountain"},
                %{"m2" => "Mountain"},
                %{"m3" => "Mountain"},
                %{"m4" => "Mountain"}
              ],
              "hand" => [
                %{"crash" => "Crash Through"},
                %{"dup" => "Electroduplicate"}
              ]
            },
            "bob" => %{}
          },
          store
        )

      adept_oid = obj_id(state, labels, "adept")

      # First grant Trample in Layer 6 via Crash Through so we also verify CR 707.2 does NOT copy Layer 6 grants.
      {:awaiting_input, :alice, %Prompt{id: p_crash}, st_pc, _} =
        Engine.handle_action(state, :alice, {:cast_spell, obj_id(state, labels, "crash")})

      {:ok, st_cs, _} = Engine.handle_action(st_pc, :alice, {:respond, p_crash, :auto_pay})
      {_, {:ok, st_c1, _}} = pass_both(st_cs)
      {_, {:ok, st_with_trample, _}} = pass_both(st_c1)

      # Cast Electroduplicate targeting Elementalist Adept.
      {:awaiting_input, :alice, %Prompt{id: t_dup, kind: :choose_targets}, st_td, ev_td} =
        Engine.handle_action(
          st_with_trample,
          :alice,
          {:cast_spell, obj_id(st_with_trample, labels, "dup")}
        )

      assert :ok = Checks.check_transition(st_with_trample, st_td, ev_td)

      {:awaiting_input, :alice, %Prompt{id: p_dup, kind: :pay_mana}, st_pd, ev_pd} =
        Engine.handle_action(st_td, :alice, {:respond, t_dup, [{:object, adept_oid}]})

      assert :ok = Checks.check_transition(st_td, st_pd, ev_pd)

      {:ok, st_ds, ev_ds} = Engine.handle_action(st_pd, :alice, {:respond, p_dup, :auto_pay})
      assert :ok = Checks.check_transition(st_pd, st_ds, ev_ds)

      # Resolve Prowess trigger on original Adept, then resolve Electroduplicate.
      {s1, {:ok, st_d1, e1}} = pass_both(st_ds)
      assert :ok = Checks.check_transition(s1, st_d1, e1)
      {s2, {:ok, st_after, e2}} = pass_both(st_d1)
      assert :ok = Checks.check_transition(s2, st_after, e2)

      {pa, pb} = check_both_viewers_plain(st_after)

      for proj <- [pa, pb] do
        # Original still has printed Flash/Prowess plus Layer 6 granted Trample.
        orig = find_projected_object(proj, adept_oid)
        assert MapSet.new(orig.keywords) == MapSet.new([:flash, :prowess, :trample])

        # Token copy has printed Flash (line 1) & Prowess (line 2), copy-exception Haste (line 1)
        # and end-step sacrifice trigger (line 1) — all `granted?: false` per CR 707.2 / CR 707.9a —
        # and does NOT copy Layer 6 Trample.
        copy =
          Enum.find(
            proj.battlefield,
            &(&1.name == "Elementalist Adept" and &1.object_id != adept_oid)
          )

        assert copy != nil
        assert MapSet.new(copy.keywords) == MapSet.new([:flash, :prowess, :haste])
        refute :trample in copy.keywords

        assert Enum.map(
                 copy.abilities,
                 &{&1.kind, &1.text, &1.from_keyword?, &1.granted?, &1.line}
               ) ==
                 [
                   {:static, "Flash", true, false, 1},
                   {:triggered, "Prowess", true, false, 2},
                   {:static, "Haste", true, false, 1},
                   {:triggered, "At the beginning of the end step, sacrifice Elementalist Adept.",
                    false, false, 1}
                 ]
      end
    end

    test "F4: Affinity fallback text and {:tap_object, :grantor} missing-label error",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "turn" => %{"step" => "precombat_main"},
            "alice" => %{
              "battlefield" => [
                %{"bear" => "Bear Cub"},
                %{"pole" => %{"card" => "Fishing Pole", "attached_to" => "bear"}}
              ]
            },
            "bob" => %{}
          },
          store
        )

      %{chars: cm, rules: rules} = Preme.Characteristics.snapshot(state)

      for {pred, expected_text} <- [
            {{:and, [:permanent, {:subtype, "Cat"}, {:controller, :you}]}, "Affinity for Cats"},
            {{:and, [:permanent, {:subtype, "Gate"}, {:controller, :you}]}, "Affinity for Gates"},
            {{:and, [:permanent, {:type, :artifact}, {:controller, :you}]},
             "Affinity for artifacts"}
          ] do
        ab_no_text = %{
          id: {:line, 1},
          line: 1,
          kind: :cost_reduction,
          affinity?: true,
          amount: {:count, {:objects_in, :battlefield, pred}}
        }

        projected =
          Details.project_ability_for_viewer(state, cm, rules, ab_no_text, "Claws Out", :alice)

        assert projected == %{
                 id: {:line, 1},
                 line: 1,
                 kind: :static,
                 text: expected_text,
                 modes: [],
                 from_keyword?: true,
                 granted?: false
               }

        assert :ok =
                 PlainDataCheck.check_projection(
                   %{battlefield: [%{keywords: [:affinity], abilities: [projected]}]},
                   :alice
                 )
      end

      # {:tap_object, :grantor} fails loudly without :grantor_label instead of guessing a word.
      assert {:error, {:missing_grantor_label, {:tap_object, :grantor}}} =
               Descriptions.format_cost_element({:tap_object, :grantor}, %{})

      assert {:error, {:missing_grantor_label, {:tap_object, :grantor}}} =
               Descriptions.format_cost_element({:tap_object, :grantor}, %{grantor_label: nil})

      assert {:error, {:missing_grantor_label, {:tap_object, :grantor}}} =
               Descriptions.format_cost_element({:tap_object, :grantor}, %{grantor_label: ""})

      assert_raise ArgumentError, fn ->
        Descriptions.describe_cost_element({:tap_object, :grantor}, %{})
      end

      assert {:ok, "Tap Fishing Pole"} =
               Descriptions.format_cost_element({:tap_object, :grantor}, %{
                 grantor_label: "Fishing Pole"
               })

      # Real-game Fishing Pole attached to Bear Cub supplies grantor_label cleanly.
      {proj_a, proj_b} = check_both_viewers_plain(state)
      bear_oid = obj_id(state, labels, "bear")

      for proj <- [proj_a, proj_b] do
        bear = find_projected_object(proj, bear_oid)

        assert Enum.any?(
                 bear.abilities,
                 &(&1.text == "{1}, {T}, Tap Fishing Pole: Put a bait counter on Fishing Pole." and
                     &1.granted? and is_nil(&1.line))
               )
      end
    end
  end

  # --- 2. Prompt Messages Name Nothing Internal ---

  describe "2. Prompt messages name nothing internal and Check 5 enforces hygiene" do
    test "Unsummon's :choose_targets prompt message has no internal (t1) slot id", %{store: store} do
      {state, labels} =
        build_state(
          %{
            "turn" => %{"step" => "precombat_main"},
            "alice" => %{
              "battlefield" => [%{"bear" => "Bear Cub"}]
            },
            "bob" => %{
              "battlefield" => [%{"i1" => "Island"}],
              "hand" => [%{"unsummon" => "Unsummon"}]
            }
          },
          store
        )

      {:ok, st_bob, _} = Engine.handle_action(state, :alice, :pass_priority)
      unsummon_oid = obj_id(st_bob, labels, "unsummon")

      {:awaiting_input, :bob, %Prompt{kind: :choose_targets}, st_t, ev_t} =
        Engine.handle_action(st_bob, :bob, {:cast_spell, unsummon_oid})

      assert :ok = Checks.check_transition(st_bob, st_t, ev_t)
      proj_bob = Projection.for_player(st_t, :bob)
      assert proj_bob.pending_prompt.message == "bob: Choose target for Unsummon."
      assert proj_bob.pending_prompt.options.spec.description == "target creature"
    end

    test "search_library (non-empty and empty library) and order_triggers messages use words, not Elixir syntax",
         %{store: store} do
      # Evolving Wilds search with 1 card in library and with empty library (0 cards).
      {state, labels} =
        build_state(
          %{
            "turn" => %{"step" => "precombat_main"},
            "alice" => %{
              "battlefield" => [%{"ew" => "Evolving Wilds"}],
              "library" => [%{"p1" => "Plains"}],
              "filler" => 0
            },
            "bob" => %{}
          },
          store
        )

      ew_oid = obj_id(state, labels, "ew")

      {:ok, st_act, ev1} =
        Engine.handle_action(state, :alice, {:activate_ability, ew_oid, {:line, 1}})

      assert :ok = Checks.check_transition(state, st_act, ev1)

      {s1, {:awaiting_input, :alice, %Prompt{kind: :search_library}, st_search, ev2}} =
        pass_both(st_act)

      assert :ok = Checks.check_transition(s1, st_search, ev2)
      msg = Projection.for_player(st_search, :alice).pending_prompt.message
      assert msg == "alice: Search your library (choose up to 1 card)."

      # Empty library -> "0 cards" (never "0..0" or "up to 0 cards").
      {state_empty, labels_empty} =
        build_state(
          %{
            "turn" => %{"step" => "precombat_main"},
            "alice" => %{
              "battlefield" => [%{"ew" => "Evolving Wilds"}],
              "library" => [],
              "filler" => 0
            },
            "bob" => %{}
          },
          store
        )

      ew_empty_oid = obj_id(state_empty, labels_empty, "ew")

      {:ok, st_e1, _} =
        Engine.handle_action(state_empty, :alice, {:activate_ability, ew_empty_oid, {:line, 1}})

      {_, {:awaiting_input, :alice, %Prompt{kind: :search_library}, st_e2, _}} = pass_both(st_e1)
      assert :ok = Checks.check_state_invariants(st_e2)

      assert Projection.for_player(st_e2, :alice).pending_prompt.message ==
               "alice: Search your library (choose 0 cards)."

      # Order triggers message uses "bottom to top", not "bottom -> top".
      {state_ord, labels_ord} =
        build_state(
          %{
            "turn" => %{"step" => "precombat_main"},
            "alice" => %{
              "battlefield" => [
                %{"sw1" => "Monastery Swiftspear"},
                %{"sw2" => "Monastery Swiftspear"},
                %{"m1" => "Mountain"}
              ],
              "hand" => [%{"crash" => "Crash Through"}]
            },
            "bob" => %{}
          },
          store
        )

      {:awaiting_input, :alice, %Prompt{id: pay_id}, st_pay, _} =
        Engine.handle_action(
          state_ord,
          :alice,
          {:cast_spell, obj_id(state_ord, labels_ord, "crash")}
        )

      {:awaiting_input, :alice, %Prompt{kind: :order_triggers}, st_ord, _} =
        Engine.handle_action(st_pay, :alice, {:respond, pay_id, :auto_pay})

      assert :ok = Checks.check_state_invariants(st_ord)
      ord_msg = Projection.for_player(st_ord, :alice).pending_prompt.message
      assert ord_msg =~ "bottom to top"
      refute ord_msg =~ "->"
    end

    test "Check 5 catches internal terms in prompt messages, allows snake_case player names, and enforces keyword/ability agreement" do
      base_proj = %{
        players: %{player_1: %{name: "player_1"}},
        battlefield: [],
        pending_prompt: %{
          player_id: :player_1,
          kind: :choose_targets,
          message: "player_1: Choose target for Unsummon.",
          options: %{
            slot_id: :t1,
            spec: %{
              id: :t1,
              description: "target creature",
              min: 1,
              max: 1,
              constraint: nil,
              divide: nil
            }
          }
        }
      }

      assert :ok = PlainDataCheck.check_projection(base_proj, :player_1)

      # Catches (t1), (enchant), Elixir ranges, raw atoms, snake_case in body, arrow syntax,
      # Elixir module names (Elixir.Foo), and map inspect syntax (%{...}).
      for bad_msg <- [
            "player_1: Choose target for Unsummon (t1).",
            "player_1: Choose target for Pacifism (enchant).",
            "player_1: Search your library (choose 0..1 card(s)).",
            "player_1: Choose 1..3 card(s) to return.",
            "player_1: Choose action :return.",
            "player_1: Choose choose_targets.",
            "player_1: Order triggers (bottom -> top).",
            "player_1: Choose target for Elixir.Preme.State.",
            "player_1: Pay %{generic: 2}.",
            "player_1: Pay %{W: 1}."
          ] do
        bad = put_in(base_proj.pending_prompt.message, bad_msg)
        assert {:fail, _} = PlainDataCheck.check_projection(bad, :player_1)
      end

      # F2: Legitimate card names ending in "Elixir" followed by a sentence period pass Check 5.
      for good_msg <- [
            "player_1: Choose target for Cosmos Elixir.",
            "player_1: Choose target for Thousand-Year Elixir.",
            "player_1: Pay {2}."
          ] do
        good = put_in(base_proj.pending_prompt.message, good_msg)
        assert :ok = PlainDataCheck.check_projection(good, :player_1)
      end

      # Keyword / ability agreement checks.
      valid_obj = %{
        keywords: [:flying, :trample],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :static,
            text: "Flying",
            modes: [],
            from_keyword?: true,
            granted?: false
          },
          %{
            id: {:granted_keyword, {:floating, 1}, 0},
            line: nil,
            kind: :static,
            text: "Trample",
            modes: [],
            from_keyword?: true,
            granted?: true
          }
        ]
      }

      assert :ok = PlainDataCheck.check_projection(%{battlefield: [valid_obj]}, :alice)

      # F3(a): Keyword ability kind must match its CR 702 kind.
      for {kw, text, good_kind, bad_kind} <- [
            {{:ward, "{2}"}, "Ward {2}", :triggered, :static},
            {{:ward, "Pay 7 life"}, "Ward—Pay 7 life.", :triggered, :static},
            {:equip, "Equip {1}", :activated, :static},
            {{:crew, 3}, "Crew 3", :activated, :static},
            {:prowess, "Prowess", :triggered, :static},
            {:exalted, "Exalted", :triggered, :static},
            {:flying, "Flying", :static, :triggered}
          ] do
        good_kw_obj = %{
          keywords: [kw],
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: good_kind,
              text: text,
              modes: [],
              from_keyword?: true,
              granted?: false
            }
          ]
        }

        bad_kw_obj = %{
          keywords: [kw],
          abilities: [%{hd(good_kw_obj.abilities) | kind: bad_kind}]
        }

        assert :ok = PlainDataCheck.check_projection(%{battlefield: [good_kw_obj]}, :alice)
        assert {:fail, _} = PlainDataCheck.check_projection(%{battlefield: [bad_kw_obj]}, :alice)
      end

      # F3(b): Ward em-dash form is rejected for pure-mana costs and accepted for non-mana / compound costs;
      # space form accepts only strict CR 107.4 pure-mana symbols (no "{T}", "{not_mana}", "{W/W}", or trailing "\n").
      for {ward_val, bad_ward_text} <- [
            {"{2}", "Ward—{2}."},
            {"{1}{U}", "Ward—{1}{U}."},
            {"{W/U}", "Ward—{W/U}."},
            {"Pay 7 life", "Ward Pay 7 life"},
            {"{T}", "Ward {T}"},
            {"{not_mana}", "Ward {not_mana}"},
            {"{W/W}", "Ward {W/W}"},
            {"{2}\n", "Ward {2}\n"}
          ] do
        bad_ward_obj = %{
          keywords: [{:ward, ward_val}],
          abilities: [
            %{
              id: {:keyword_trigger, {:line, 1}, 0},
              line: 1,
              kind: :triggered,
              text: bad_ward_text,
              modes: [],
              from_keyword?: true,
              granted?: false
            }
          ]
        }

        assert {:fail, _} =
                 PlainDataCheck.check_projection(%{battlefield: [bad_ward_obj]}, :alice)
      end

      for {ward_val, good_ward_text} <- [
            {"{2}", "Ward {2}"},
            {"{W/U}", "Ward {W/U}"},
            {"Pay 7 life", "Ward—Pay 7 life."},
            {"{3}, Pay 3 life", "Ward—{3}, Pay 3 life."},
            {"{T}", "Ward—{T}."}
          ] do
        good_ward_obj = %{
          keywords: [{:ward, ward_val}],
          abilities: [
            %{
              id: {:keyword_trigger, {:line, 1}, 0},
              line: 1,
              kind: :triggered,
              text: good_ward_text,
              modes: [],
              from_keyword?: true,
              granted?: false
            }
          ]
        }

        assert :ok = PlainDataCheck.check_projection(%{battlefield: [good_ward_obj]}, :alice)
      end

      # Descriptions.format_keywords uses space form only for strict CR 107.4 mana strings.
      assert Descriptions.format_keywords([{:ward, "{2}"}]) == "Ward {2}"
      assert Descriptions.format_keywords([{:ward, "{W/U}"}]) == "Ward {W/U}"
      assert Descriptions.format_keywords([{:ward, "{T}"}]) == "Ward—{T}."
      assert Descriptions.format_keywords([{:ward, "{not_mana}"}]) == "Ward—{not_mana}."
      assert Descriptions.format_keywords([{:ward, "{2}\n"}]) == "Ward—{2}\n."

      # Missing projected ability for a keyword in :keywords -> fail.
      missing_ab = %{valid_obj | abilities: [hd(valid_obj.abilities)]}
      assert {:fail, _} = PlainDataCheck.check_projection(%{battlefield: [missing_ab]}, :alice)

      # Extra from_keyword?: true ability not in :keywords -> fail.
      missing_kw = %{valid_obj | keywords: [:flying]}
      assert {:fail, _} = PlainDataCheck.check_projection(%{battlefield: [missing_kw]}, :alice)

      # Duplicate redundant static keyword -> fail.
      dup_redundant = %{valid_obj | abilities: [hd(valid_obj.abilities) | valid_obj.abilities]}
      assert {:fail, _} = PlainDataCheck.check_projection(%{battlefield: [dup_redundant]}, :alice)

      # Granted ability with non-nil line -> fail.
      bad_granted_line = %{
        valid_obj
        | abilities: [
            hd(valid_obj.abilities),
            %{Enum.at(valid_obj.abilities, 1) | line: 1}
          ]
      }

      assert {:fail, _} =
               PlainDataCheck.check_projection(%{battlefield: [bad_granted_line]}, :alice)
    end
  end

  # --- 3. Target Slot Phrases ---

  describe "3. Target slot :description gives the complete card-style phrase" do
    test "Sterling Supplier (and Foundations Ashroot Animist), Run Away Together, divided slots (Chandra & Biogenic Upgrade), and Divine Resilience",
         %{store: store} do
      # 1. Sterling Supplier ("another target creature you control").
      {st_ss, l_ss} =
        build_state(
          %{
            "turn" => %{"step" => "precombat_main"},
            "alice" => %{
              "battlefield" => [
                %{"bear" => "Bear Cub"},
                %{"p1" => "Plains"},
                %{"p2" => "Plains"},
                %{"p3" => "Plains"},
                %{"p4" => "Plains"},
                %{"p5" => "Plains"}
              ],
              "hand" => [%{"supplier" => "Sterling Supplier"}]
            },
            "bob" => %{}
          },
          store
        )

      {:awaiting_input, :alice, %Prompt{id: pay_ss}, st_ss1, _} =
        Engine.handle_action(st_ss, :alice, {:cast_spell, obj_id(st_ss, l_ss, "supplier")})

      {:ok, st_ss2, _} = Engine.handle_action(st_ss1, :alice, {:respond, pay_ss, :auto_pay})

      {_, {:awaiting_input, :alice, %Prompt{kind: :choose_targets}, st_ss_t, _}} =
        pass_both(st_ss2)

      assert :ok = Checks.check_state_invariants(st_ss_t)

      ss_prompt = Projection.for_player(st_ss_t, :alice).pending_prompt
      assert ss_prompt.message == "alice: Choose target for Sterling Supplier's trigger."
      assert ss_prompt.options.spec.description == "another target creature you control"

      # 1b. Foundations Ashroot Animist attack trigger ("another target creature you control").
      {st_aa, l_aa} =
        build_state(
          %{
            "turn" => %{"step" => "precombat_main"},
            "alice" => %{
              "battlefield" => [%{"animist" => "Ashroot Animist"}, %{"bear" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          store
        )

      {_, {:ok, st_aa_boc, _}} = pass_both(st_aa)
      {_, {:awaiting_input, :alice, %Prompt{id: aa_atk}, st_aa1, _}} = pass_both(st_aa_boc)

      {:awaiting_input, :alice, %Prompt{kind: :choose_targets}, st_aa_t, _} =
        Engine.handle_action(
          st_aa1,
          :alice,
          {:respond, aa_atk, %{obj_id(st_aa1, l_aa, "animist") => {:player, :bob}}}
        )

      assert :ok = Checks.check_state_invariants(st_aa_t)

      assert Projection.for_player(st_aa_t, :alice).pending_prompt.options.spec.description ==
               "another target creature you control"

      # 2. Run Away Together ("two target creatures controlled by different players").
      {st_rat, l_rat} =
        build_state(
          %{
            "turn" => %{"step" => "precombat_main"},
            "alice" => %{
              "battlefield" => [%{"bear" => "Bear Cub"}, %{"i1" => "Island"}, %{"i2" => "Island"}],
              "hand" => [%{"rat" => "Run Away Together"}]
            },
            "bob" => %{"battlefield" => [%{"lions" => "Savannah Lions"}]}
          },
          store
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_targets}, st_rat_t, _} =
        Engine.handle_action(st_rat, :alice, {:cast_spell, obj_id(st_rat, l_rat, "rat")})

      assert :ok = Checks.check_state_invariants(st_rat_t)
      rat_prompt = Projection.for_player(st_rat_t, :alice).pending_prompt
      assert rat_prompt.message == "alice: Choose target for Run Away Together."

      assert rat_prompt.options.spec.description ==
               "two target creatures controlled by different players"

      # 3. Divided slots: Chandra, Flameshaper & Biogenic Upgrade.
      {st_div, l_div} =
        build_state(
          %{
            "turn" => %{"step" => "precombat_main"},
            "alice" => %{
              "battlefield" => [
                %{"chandra" => "Chandra, Flameshaper"},
                %{"cub1" => "Bear Cub"},
                %{"cub2" => "Bear Cub"},
                %{"f1" => "Forest"},
                %{"f2" => "Forest"},
                %{"f3" => "Forest"},
                %{"f4" => "Forest"},
                %{"f5" => "Forest"},
                %{"f6" => "Forest"}
              ],
              "hand" => [%{"upg" => "Biogenic Upgrade"}]
            },
            "bob" => %{"battlefield" => [%{"lions" => "Savannah Lions"}]}
          },
          store
        )

      chandra_oid = obj_id(st_div, l_div, "chandra")
      ch_proj = Projection.for_player(st_div, :alice)

      ch_minus4_id =
        ch_proj
        |> find_projected_object(chandra_oid)
        |> Map.fetch!(:abilities)
        |> Enum.find(&(&1.line == 3))
        |> Map.fetch!(:id)

      {:awaiting_input, :alice, %Prompt{kind: :choose_targets}, st_ch_t, _} =
        Engine.handle_action(st_div, :alice, {:activate_ability, chandra_oid, ch_minus4_id})

      assert :ok = Checks.check_state_invariants(st_ch_t)
      ch_spec = Projection.for_player(st_ch_t, :alice).pending_prompt.options.spec
      assert ch_spec.description == "any number of target creatures and/or planeswalkers"
      assert ch_spec.divide == 8

      {:awaiting_input, :alice, %Prompt{kind: :choose_targets}, st_upg_t, _} =
        Engine.handle_action(st_div, :alice, {:cast_spell, obj_id(st_div, l_div, "upg")})

      assert :ok = Checks.check_state_invariants(st_upg_t)
      upg_spec = Projection.for_player(st_upg_t, :alice).pending_prompt.options.spec
      assert upg_spec.description == "one, two, or three target creatures"
      assert upg_spec.divide == 3

      # 4. Divine Resilience (kicked vs unkicked cast-time target count).
      {st_dr, l_dr} =
        build_state(
          %{
            "turn" => %{"step" => "precombat_main"},
            "alice" => %{
              "battlefield" => [
                %{"cub" => "Bear Cub"},
                %{"p1" => "Plains"},
                %{"p2" => "Plains"},
                %{"p3" => "Plains"},
                %{"p4" => "Plains"}
              ],
              "hand" => [%{"dr" => "Divine Resilience"}]
            },
            "bob" => %{}
          },
          store
        )

      {:awaiting_input, :alice, %Prompt{id: kick_id, kind: :choose_kicker}, st_dr_k, _} =
        Engine.handle_action(st_dr, :alice, {:cast_spell, obj_id(st_dr, l_dr, "dr")})

      {:awaiting_input, :alice, %Prompt{kind: :choose_targets}, st_dr_unkicked, _} =
        Engine.handle_action(st_dr_k, :alice, {:respond, kick_id, false})

      assert Projection.for_player(st_dr_unkicked, :alice).pending_prompt.options.spec.description ==
               "target creature you control"

      {:awaiting_input, :alice, %Prompt{kind: :choose_targets}, st_dr_kicked, _} =
        Engine.handle_action(st_dr_k, :alice, {:respond, kick_id, true})

      assert Projection.for_player(st_dr_kicked, :alice).pending_prompt.options.spec.description ==
               "any number of target creatures you control"
    end

    test "format_target_spec handles :other, {:not_in_slot, _}, :any_target, and non-divided ranges cleanly" do
      # Non-divided {:range, 1, :infinity} says "one or more", not "any number of".
      non_div_range = %TargetSpec{
        id: :t1,
        filter: {:and, [:permanent, {:type, :creature}]},
        count: {:range, 1, :infinity},
        divide: nil
      }

      assert Descriptions.describe_target_spec(non_div_range, {1, 5}).description ==
               "one or more target creatures"

      # :other preserved on ranges and zero counts.
      other_range = %TargetSpec{
        id: :t1,
        filter: {:and, [:other, :permanent, {:type, :creature}]},
        count: {:range, 1, 3}
      }

      assert Descriptions.describe_target_spec(other_range, {1, 3}).description ==
               "one, two, or three other target creatures"

      # {:not_in_slot, :t1} on non-:any_target filter never doubles "another" after "target".
      not_in_slot_creature = %TargetSpec{
        id: :t2,
        filter: {:and, [:permanent, {:type, :creature}, {:not_in_slot, :t1}]},
        count: 1
      }

      assert Descriptions.describe_target_spec(not_in_slot_creature, {1, 1}).description ==
               "another target creature"

      # Multi-target :any_target never doubles "target".
      two_any = %TargetSpec{id: :t1, filter: :any_target, count: {:up_to, 2}}

      assert Descriptions.describe_target_spec(two_any, {0, 2}).description ==
               "up to two targets"

      # Drakuseth's t2 (:any_target + {:not_in_slot, :t1}, up to 2).
      drak_t2 = %TargetSpec{
        id: :t2,
        filter: {:and, [:any_target, {:not_in_slot, :t1}]},
        count: {:up_to, 2}
      }

      assert Descriptions.describe_target_spec(drak_t2, {0, 2}).description ==
               "up to two other targets"

      # Compound :or noun + color disjunction uses "that's" when singular and "that are" when plural.
      compound_color_filter =
        {:and,
         [
           :permanent,
           {:or, [{:type, :creature}, {:type, :planeswalker}]},
           {:or, [{:color, :black}, {:color, :red}]}
         ]}

      singular_compound_color = %TargetSpec{id: :t1, filter: compound_color_filter, count: 1}

      assert Descriptions.describe_target_spec(singular_compound_color, {1, 1}).description ==
               "target creature or planeswalker that's black or red"

      plural_compound_color = %TargetSpec{
        id: :t1,
        filter: compound_color_filter,
        count: {:up_to, 2}
      }

      assert Descriptions.describe_target_spec(plural_compound_color, {0, 2}).description ==
               "up to two target creatures and/or planeswalkers that are black or red"
    end

    test "F1: \"you don't control\" compiles to {:not, {:controller, :you}} (CR 102.2–102.3)",
         %{store: store} do
      # Real-game prompt for Bite Down:
      # t1 = "target creature you control", t2 = "target creature or planeswalker you don't control".
      {state, labels} =
        build_state(
          %{
            "turn" => %{"step" => "precombat_main"},
            "alice" => %{
              "battlefield" => [%{"bear" => "Bear Cub"}, %{"f1" => "Forest"}, %{"f2" => "Forest"}],
              "hand" => [%{"bite" => "Bite Down"}]
            },
            "bob" => %{"battlefield" => [%{"lions" => "Savannah Lions"}]}
          },
          store
        )

      bear_oid = obj_id(state, labels, "bear")

      {:awaiting_input, :alice, %Prompt{id: t1_id, kind: :choose_targets}, st_t1, ev1} =
        Engine.handle_action(state, :alice, {:cast_spell, obj_id(state, labels, "bite")})

      assert :ok = Checks.check_transition(state, st_t1, ev1)

      assert Projection.for_player(st_t1, :alice).pending_prompt.options.spec.description ==
               "target creature you control"

      {:awaiting_input, :alice, %Prompt{kind: :choose_targets}, st_t2, ev2} =
        Engine.handle_action(st_t1, :alice, {:respond, t1_id, [{:object, bear_oid}]})

      assert :ok = Checks.check_transition(st_t1, st_t2, ev2)

      assert Projection.for_player(st_t2, :alice).pending_prompt.options.spec.description ==
               "target creature or planeswalker you don't control"

      # Verify all four Foundations cards ("you don't control") compile to {:not, {:controller, :you}}
      # and never normalize to {:controller, :opponent} ("an opponent controls").
      for {name, expected_desc} <- [
            {"Affectionate Indrik", "target creature you don't control"},
            {"Bite Down", "target creature or planeswalker you don't control"},
            {"Bushwhack", "target creature you don't control"},
            {"Primal Might", "up to one target creature you don't control"}
          ] do
        {:ok, card} = Preme.CardStore.fetch_by_name(store, name)

        specs =
          card.abilities
          |> Enum.flat_map(fn ab ->
            List.wrap(Map.get(ab, :targets, [])) ++
              Enum.flat_map(List.wrap(Map.get(ab, :modes, [])), &List.wrap(&1.targets))
          end)

        assert Enum.any?(specs, fn %TargetSpec{filter: f} = ts ->
                 {min_c, max_c} = TargetSpec.count_bounds(ts)

                 String.contains?(inspect(f), "{:not, {:controller, :you}}") and
                   not String.contains?(inspect(f), "{:controller, :opponent}") and
                   Descriptions.describe_target_spec(ts, {min_c, max_c}).description ==
                     expected_desc
               end),
               "Expected #{name} to compile \"you don't control\" to {:not, {:controller, :you}} and describe #{inspect(expected_desc)}"
      end
    end
  end

  # --- 4. Adapter Interchangeability with Self-Granted Static Keywords ---

  describe "4. StepExecutor interchangeability with self-granted static keywords" do
    test "two unlabeled identical Foundations permanents with an active self-granted static keyword remain interchangeable",
         %{store: store} do
      # Dreadwing Scavenger has "Threshold — As long as there are seven or more cards in your
      # graveyard, this creature gets +1/+1 and has deathtouch."
      scenario = %{
        "id" => "batch_f_interchangeable_self_granted_keyword",
        "setup" => %{
          "alice" => %{
            "battlefield" => [
              "Dreadwing Scavenger",
              "Dreadwing Scavenger"
            ],
            "graveyard" => [
              "Plains",
              "Plains",
              "Plains",
              "Plains",
              "Plains",
              "Plains",
              "Plains"
            ]
          },
          "bob" => %{
            "battlefield" => ["Swamp", "Swamp", "Swamp"],
            "hand" => [%{"tribute" => "Tribute to Hunger"}]
          }
        },
        "steps" => [
          %{"pass" => "alice"},
          %{"cast" => %{"card" => "tribute", "targets" => ["alice"]}},
          %{"pass_until" => "stack_empty"},
          %{
            "expect" => %{
              "alice" => %{
                "battlefield" => %{"count" => 1},
                "graveyard" => %{"count" => 8}
              }
            }
          }
        ]
      }

      # With 7 cards in graveyard, both unlabeled Dreadwing Scavengers gain Deathtouch via their
      # own self-granting static ability (`{:granted_keyword, {:static, oid, ...}, ...}`).
      # Because both are unlabeled and identical, StepExecutor auto-answers Alice's sacrifice choice
      # without requiring an explicit `choices.sacrifice` entry.
      assert %{status: :pass} = Runner.run_scenario(scenario, "batch_f_test.yaml", store)
    end

    test "two unlabeled identical creatures each carrying two identical unlabeled Equipment in opposite Layer 6 order remain interchangeable",
         %{store: store} do
      # Attach b2 (higher OID) before b1 (lower OID) onto c1, and b3 (lower OID) before b4
      # (higher OID) onto c2, so c1's Layer 6 ability order opposes its attachment OID order
      # while c2's matches it. Both creatures and all four boots are then treated as unlabeled
      # when StepExecutor runs Alice's sacrifice prompt for Tribute to Hunger.
      {state, labels} =
        build_state(
          %{
            "turn" => %{"step" => "precombat_main"},
            "alice" => %{
              "battlefield" => [
                %{"c1" => "Bear Cub"},
                %{"c2" => "Bear Cub"},
                %{"b1" => "Swiftfoot Boots"},
                %{"b2" => "Swiftfoot Boots"},
                %{"b3" => "Swiftfoot Boots"},
                %{"b4" => "Swiftfoot Boots"},
                "Plains",
                "Plains",
                "Plains",
                "Plains"
              ]
            },
            "bob" => %{
              "battlefield" => ["Swamp", "Swamp", "Swamp"],
              "hand" => [%{"tribute" => "Tribute to Hunger"}]
            }
          },
          store
        )

      c1_oid = obj_id(state, labels, "c1")
      c2_oid = obj_id(state, labels, "c2")
      b1_oid = obj_id(state, labels, "b1")
      b2_oid = obj_id(state, labels, "b2")
      b3_oid = obj_id(state, labels, "b3")
      b4_oid = obj_id(state, labels, "b4")

      assert b1_oid < b2_oid
      assert b3_oid < b4_oid

      st_equipped =
        state
        |> equip_to(b2_oid, c1_oid)
        |> equip_to(b1_oid, c1_oid)
        |> equip_to(b3_oid, c2_oid)
        |> equip_to(b4_oid, c2_oid)

      # Only `tribute` stays labeled; both creatures and all four Swiftfoot Boots are unlabeled.
      unlabeled_bf_labels = Map.take(labels, ["tribute"])

      steps = [
        %{"pass" => "alice"},
        %{"cast" => %{"card" => "tribute", "targets" => ["alice"]}},
        %{"pass_until" => "stack_empty"},
        %{
          "expect" => %{
            "alice" => %{
              "battlefield" => %{"count" => 9},
              "graveyard" => %{"count" => 1}
            }
          }
        }
      ]

      assert :ok =
               StepExecutor.run_steps(st_equipped, steps, unlabeled_bf_labels, card_store: store)
    end
  end

  defp equip_to(state, eq_oid, creature_oid) do
    equip_id =
      state
      |> Projection.for_player(:alice)
      |> find_projected_object(eq_oid)
      |> Map.fetch!(:abilities)
      |> Enum.find(& &1.from_keyword?)
      |> Map.fetch!(:id)

    {:awaiting_input, :alice, %Prompt{id: t_id, kind: :choose_targets}, st_t, _} =
      Engine.handle_action(state, :alice, {:activate_ability, eq_oid, equip_id})

    {:awaiting_input, :alice, %Prompt{id: p_id, kind: :pay_mana}, st_p, _} =
      Engine.handle_action(st_t, :alice, {:respond, t_id, [{:object, creature_oid}]})

    {:ok, st_eq, _} = Engine.handle_action(st_p, :alice, {:respond, p_id, :auto_pay})
    {_, {:ok, st_done, _}} = pass_both(st_eq)
    st_done
  end
end
