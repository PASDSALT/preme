defmodule Preme.BatchEDriversTest do
  @moduledoc """
  Unit tests for Batch E driver-facing fixes (CORE.md §24.8):
    1. Public visibility of entering-battlefield objects during Stage 1
       replacement choices (CR 305.1, 116.2a, 400.6, 614.12a): Uncharted Haven
       and Secluded Courtyard played from hand, plus Genesis Wave / Loot,
       Exuberant Explorer putting an "as enters" card onto the battlefield
       from a library.
    2. Plain-data driver contract across `Projection.for_player/2`,
       `Projection.filter_events/4`, `Engine.legal_actions/2`, and projected
       prompts: every ability kind (activated, triggered, static, mana, spell,
       modal, keyword, basic-land CR 305.6 intrinsic mana), plain keywords
       (including Ward and CR 122.1b Hexproof from), divided target prompts
       (Biogenic Upgrade, Chandra, Flameshaper), other sanitized prompt kinds,
       and `Preme.Oracle.PlainDataCheck` (Check 5).
    3. `:lands_only` payment policy (`{:auto_pay, :lands_only}` and
       `{:auto_pay_x, _, :lands_only}`) via Llanowar Elves, animated Soulstone
       Sanctuary, Cultivator's Caravan, and Wildborn Preserver.
  """
  use ExUnit.Case, async: true

  alias Preme.Characteristics
  alias Preme.ContinuousEffect
  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.ManaCost
  alias Preme.ModeSpec
  alias Preme.Oracle.Checks
  alias Preme.Oracle.PlainDataCheck
  alias Preme.Oracle.Setup
  alias Preme.Oracle.TokenIndex
  alias Preme.PendingTrigger
  alias Preme.Projection
  alias Preme.Projection.Descriptions
  alias Preme.Prompt
  alias Preme.Stack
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

    Enum.find_value(chars.abilities, fn ab ->
      if Map.get(ab, :line) == line, do: ab.id, else: nil
    end)
  end

  defp find_projected_object(proj, oid) do
    Enum.find(
      proj.battlefield ++ proj.stack ++ proj.exile ++ proj.command,
      &(&1.object_id == oid)
    ) ||
      Enum.find_value(Map.values(proj.players), fn p ->
        hand = if is_list(p.hand), do: p.hand, else: []
        Enum.find(hand ++ p.graveyard, &(&1.object_id == oid))
      end)
  end

  # --- 1. Entering-Battlefield Visibility (CR 400.6, 305.1, 116.2a, 614.12a) ---

  describe "1. Land played from hand is public while entering (CR 305.1, 400.6, 614.12a)" do
    test "Uncharted Haven played from hand is visible to both players and spectator at prompt and after",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "hand" => [%{"haven" => "Uncharted Haven"}, %{"secret" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          store
        )

      haven_oid = obj_id(state, labels, "haven")
      secret_oid = obj_id(state, labels, "secret")

      # Before playing, both hand cards are hidden to Bob.
      assert Projection.visible_to(state, haven_oid) == [:alice]
      assert Projection.visible_to(state, secret_oid) == [:alice]

      # Play Uncharted Haven -> pauses at :choose_color while card is still in hand.
      assert {:awaiting_input, :alice, %Prompt{id: pid, kind: :choose_color}, st_prompt,
              pause_evs} =
               Engine.handle_action(state, :alice, {:play_land, haven_oid})

      assert pause_evs == []
      assert :ok = Checks.check_transition(state, st_prompt, pause_evs)

      # CR 400.6 / CR 305.1: Uncharted Haven is visible to every player; Bear Cub stays hidden.
      assert Projection.visible_to(st_prompt, haven_oid) == [:alice, :bob]
      assert Projection.visible_to(st_prompt, secret_oid) == [:alice]

      proj_alice = Projection.for_player(st_prompt, :alice)
      proj_bob = Projection.for_player(st_prompt, :bob)
      proj_spec = Projection.for_player(st_prompt, :spectator)

      expected_source = %{
        object_id: haven_oid,
        name: "Uncharted Haven",
        zone: :hand,
        zone_key: {:hand, :alice},
        owner_id: :alice,
        hidden?: false
      }

      assert proj_alice.pending_prompt.source == expected_source

      assert proj_bob.pending_prompt == %{
               waiting_for: :alice,
               kind: :choose_color,
               source: expected_source
             }

      assert proj_spec.pending_prompt == %{
               waiting_for: :alice,
               kind: :choose_color,
               source: expected_source
             }

      # Rest of Alice's hand stays redacted for Bob and spectator.
      assert proj_bob.players[:alice].hand == %{count: 2}
      assert proj_spec.players[:alice].hand == %{count: 2}

      # Answer the color choice -> Uncharted Haven enters tapped onto the battlefield.
      assert {:ok, st_after, enter_evs} =
               Engine.handle_action(st_prompt, :alice, {:respond, pid, :blue})

      assert :ok = Checks.check_transition(st_prompt, st_after, enter_evs)
      refute Enum.any?(enter_evs, &match?(%Events.CardsShown{}, &1))

      new_haven_oid = obj_id(st_after, labels, "haven")
      assert new_haven_oid != haven_oid

      for viewer <- [:alice, :bob, :spectator] do
        proj_after = Projection.for_player(st_after, viewer)
        assert proj_after.pending_prompt == nil
        haven_bf = find_projected_object(proj_after, new_haven_oid)
        assert haven_bf.name == "Uncharted Haven"
        assert haven_bf.tapped? == true

        fevs = Projection.filter_events(enter_evs, st_prompt, st_after, viewer)

        assert Enum.any?(fevs, fn
                 %{
                   type: :move_zone,
                   to: :battlefield,
                   card: %{object_id: ^new_haven_oid, name: "Uncharted Haven"}
                 } ->
                   true

                 _ ->
                   false
               end)

        assert Enum.any?(fevs, fn
                 %{
                   type: :play_land,
                   player_id: :alice,
                   card: %{object_id: ^new_haven_oid, name: "Uncharted Haven"}
                 } ->
                   true

                 _ ->
                   false
               end)
      end
    end

    test "Secluded Courtyard played from hand is visible to both players and spectator at prompt and after",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "hand" => [%{"courtyard" => "Secluded Courtyard"}, %{"other" => "Savannah Lions"}]
            },
            "bob" => %{}
          },
          store
        )

      cy_oid = obj_id(state, labels, "courtyard")
      other_oid = obj_id(state, labels, "other")

      assert {:awaiting_input, :alice, %Prompt{id: pid, kind: :choose_creature_type}, st_prompt,
              pause_evs} =
               Engine.handle_action(state, :alice, {:play_land, cy_oid})

      assert pause_evs == []
      assert :ok = Checks.check_transition(state, st_prompt, pause_evs)

      assert Projection.visible_to(st_prompt, cy_oid) == [:alice, :bob]
      assert Projection.visible_to(st_prompt, other_oid) == [:alice]

      expected_source = %{
        object_id: cy_oid,
        name: "Secluded Courtyard",
        zone: :hand,
        zone_key: {:hand, :alice},
        owner_id: :alice,
        hidden?: false
      }

      for viewer <- [:bob, :spectator] do
        proj = Projection.for_player(st_prompt, viewer)

        assert proj.pending_prompt == %{
                 waiting_for: :alice,
                 kind: :choose_creature_type,
                 source: expected_source
               }

        assert proj.players[:alice].hand == %{count: 2}
      end

      assert {:ok, st_after, enter_evs} =
               Engine.handle_action(st_prompt, :alice, {:respond, pid, "Elf"})

      assert :ok = Checks.check_transition(st_prompt, st_after, enter_evs)
      new_cy_oid = obj_id(st_after, labels, "courtyard")

      for viewer <- [:alice, :bob, :spectator] do
        proj_after = Projection.for_player(st_after, viewer)
        cy_bf = find_projected_object(proj_after, new_cy_oid)
        assert cy_bf.name == "Secluded Courtyard"
        assert cy_bf.tapped? == false

        fevs = Projection.filter_events(enter_evs, st_prompt, st_after, viewer)

        assert Enum.any?(fevs, fn
                 %{
                   type: :play_land,
                   player_id: :alice,
                   card: %{object_id: ^new_cy_oid, name: "Secluded Courtyard"}
                 } ->
                   true

                 _ ->
                   false
               end)
      end
    end

    test "CR 400.6 effect-driven hidden-zone battlefield entry (Genesis Wave putting Uncharted Haven from library)",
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
                %{"f4" => "Forest"}
              ],
              "hand" => [%{"wave" => "Genesis Wave"}],
              "library" => [%{"haven" => "Uncharted Haven"}, %{"cub" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          store
        )

      wave_oid = obj_id(state, labels, "wave")
      haven_lib_oid = obj_id(state, labels, "haven")

      # Cast Genesis Wave for X = 1 ({1}{G}{G}{G}).
      assert {:awaiting_input, :alice, %Prompt{id: x_pid, kind: :choose_x}, st_x, ev1} =
               Engine.handle_action(state, :alice, {:cast_spell, wave_oid})

      assert :ok = Checks.check_transition(state, st_x, ev1)

      assert {:awaiting_input, :alice, %Prompt{id: pay_pid, kind: :pay_mana}, st_pay, ev2} =
               Engine.handle_action(st_x, :alice, {:respond, x_pid, 1})

      assert :ok = Checks.check_transition(st_x, st_pay, ev2)

      assert {:ok, st_cast, ev3} =
               Engine.handle_action(st_pay, :alice, {:respond, pay_pid, :auto_pay})

      assert :ok = Checks.check_transition(st_pay, st_cast, ev3)

      # Resolve Genesis Wave: Alice passes, Bob passes -> pauses for choose_objects
      # (choose permanents to put onto battlefield).
      assert {:ok, st_p1, ev4} = Engine.handle_action(st_cast, :alice, :pass_priority)
      assert :ok = Checks.check_transition(st_cast, st_p1, ev4)

      assert {:awaiting_input, :alice, %Prompt{id: pick_pid, kind: :choose_objects}, st_pick, ev5} =
               Engine.handle_action(st_p1, :bob, :pass_priority)

      assert :ok = Checks.check_transition(st_p1, st_pick, ev5)

      # Put Uncharted Haven from library onto battlefield -> pauses at :choose_color while still in library.
      assert {:awaiting_input, :alice, %Prompt{id: col_pid, kind: :choose_color}, st_col, ev6} =
               Engine.handle_action(st_pick, :alice, {:respond, pick_pid, [haven_lib_oid]})

      assert :ok = Checks.check_transition(st_pick, st_col, ev6)
      assert Projection.visible_to(st_col, haven_lib_oid) == [:alice, :bob]

      expected_source = %{
        object_id: haven_lib_oid,
        name: "Uncharted Haven",
        zone: :library,
        zone_key: {:library, :alice},
        owner_id: :alice,
        hidden?: false
      }

      for viewer <- [:bob, :spectator] do
        proj = Projection.for_player(st_col, viewer)

        assert proj.pending_prompt == %{
                 waiting_for: :alice,
                 kind: :choose_color,
                 source: expected_source
               }
      end

      assert {:ok, st_done, ev7} =
               Engine.handle_action(st_col, :alice, {:respond, col_pid, :green})

      assert :ok = Checks.check_transition(st_col, st_done, ev7)
      new_haven_oid = obj_id(st_done, labels, "haven")

      assert find_projected_object(Projection.for_player(st_done, :bob), new_haven_oid).tapped? ==
               true
    end
  end

  # --- 2. Plain Data for a Driver (Abilities, Keywords, Target Prompts & Check 5) ---

  describe "2. Projected abilities and keywords as plain data" do
    test "every ability kind (activated, triggered, static, mana, spell, modal, keyword, CR 305.6 intrinsic basic land) projects to plain data",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"plains" => "Plains"},
                %{"island" => "Island"},
                %{"swamp" => "Swamp"},
                %{"mountain" => "Mountain"},
                %{"forest" => "Forest"},
                %{"dragon" => "Shivan Dragon"},
                %{"pridemate" => "Ajani's Pridemate"},
                %{"elves" => "Llanowar Elves"},
                %{"angel" => "Serra Angel"},
                %{"swiftspear" => "Monastery Swiftspear"},
                %{"sire" => "Sire of Seven Deaths"},
                %{"caravan" => "Cultivator's Caravan"},
                %{"boots" => "Swiftfoot Boots"},
                %{"stomper" => "Apothecary Stomper"},
                %{"banner" => "Heraldic Banner"}
              ],
              "hand" => [%{"abrade" => "Abrade"}, %{"bolt" => "Burst Lightning"}]
            },
            "bob" => %{}
          },
          store
        )

      proj = Projection.for_player(state, :alice)
      assert :ok = PlainDataCheck.check_projection(proj, :alice)
      assert :ok = PlainDataCheck.check_projection(Projection.for_player(state, :bob), :bob)

      # CR 305.6 intrinsic basic land mana abilities have rules text and no source/effect internals.
      for {label, subtype, mana_sym} <- [
            {"plains", "Plains", "W"},
            {"island", "Island", "U"},
            {"swamp", "Swamp", "B"},
            {"mountain", "Mountain", "R"},
            {"forest", "Forest", "G"}
          ] do
        oid = obj_id(state, labels, label)
        land = find_projected_object(proj, oid)

        assert land.abilities == [
                 %{
                   id: {:intrinsic_mana, subtype},
                   line: 1,
                   kind: :mana,
                   text: "{T}: Add {#{mana_sym}}.",
                   modes: [],
                   from_keyword?: false,
                   granted?: false
                 }
               ]
      end

      # Activated ability (Shivan Dragon line 2) + keyword ability (line 1 Flying).
      dragon = find_projected_object(proj, obj_id(state, labels, "dragon"))

      assert Enum.any?(
               dragon.abilities,
               &(&1.kind == :static and &1.from_keyword? == true and &1.text == "Flying")
             )

      assert Enum.any?(
               dragon.abilities,
               &(&1.kind == :activated and &1.from_keyword? == false and
                   String.contains?(&1.text, "Shivan Dragon"))
             )

      # Triggered ability (Ajani's Pridemate).
      pridemate = find_projected_object(proj, obj_id(state, labels, "pridemate"))

      assert [%{kind: :triggered, from_keyword?: false, modes: [], text: pm_text}] =
               pridemate.abilities

      assert pm_text =~ "Ajani's Pridemate"

      # Mana ability (Llanowar Elves).
      elves = find_projected_object(proj, obj_id(state, labels, "elves"))

      assert [
               %{
                 id: {:line, 1},
                 line: 1,
                 kind: :mana,
                 text: "{T}: Add {G}.",
                 modes: [],
                 from_keyword?: false
               }
             ] = elves.abilities

      # Static ability + mana ability (Heraldic Banner).
      banner = find_projected_object(proj, obj_id(state, labels, "banner"))
      assert Enum.any?(banner.abilities, &(&1.kind == :static and &1.from_keyword? == false))
      assert Enum.any?(banner.abilities, &(&1.kind == :mana and &1.from_keyword? == false))

      # Keyword-only abilities (Serra Angel: two keyword lines; Sire of Seven Deaths: comma-separated keyword lines).
      angel = find_projected_object(proj, obj_id(state, labels, "angel"))

      assert [
               %{
                 id: {:line, 1},
                 line: 1,
                 kind: :static,
                 from_keyword?: true,
                 modes: [],
                 text: "Flying"
               },
               %{
                 id: {:line, 2},
                 line: 2,
                 kind: :static,
                 from_keyword?: true,
                 modes: [],
                 text: "Vigilance"
               }
             ] = angel.abilities

      # Keyword-synthesized trigger (Monastery Swiftspear: Prowess).
      swiftspear = find_projected_object(proj, obj_id(state, labels, "swiftspear"))
      assert Enum.all?(swiftspear.abilities, &(&1.from_keyword? == true))
      assert Enum.any?(swiftspear.abilities, &(&1.kind == :triggered and &1.text == "Prowess"))

      # Ward parameterized keyword projects to plain {:ward, String.t()} (no compiled cost list).
      sire = find_projected_object(proj, obj_id(state, labels, "sire"))
      assert {:ward, "Pay 7 life"} in sire.keywords
      assert Enum.all?(sire.abilities, &(&1.from_keyword? == true))

      # Vehicle Crew: keyword {:crew, 3} + synthesized activated ability with from_keyword?: true.
      caravan = find_projected_object(proj, obj_id(state, labels, "caravan"))
      assert {:crew, 3} in caravan.keywords
      assert Enum.any?(caravan.abilities, &(&1.kind == :mana and &1.from_keyword? == false))

      assert Enum.any?(
               caravan.abilities,
               &(&1.kind == :activated and &1.from_keyword? == true and &1.text == "Crew 3")
             )

      # Equip {1} is a CR 702.6a keyword ability with from_keyword?: true and full text.
      boots = find_projected_object(proj, obj_id(state, labels, "boots"))

      assert Enum.any?(
               boots.abilities,
               &(&1.kind == :activated and &1.from_keyword? == true and &1.granted? == false and
                   &1.text == "Equip {1}")
             )

      # Modal triggered ability (Apothecary Stomper) and modal spell ability (Abrade).
      stomper = find_projected_object(proj, obj_id(state, labels, "stomper"))
      [stomper_trig] = Enum.filter(stomper.abilities, &(&1.kind == :triggered))
      assert length(stomper_trig.modes) == 2
      assert Enum.all?(stomper_trig.modes, &(Enum.sort(Map.keys(&1)) == [:id, :label]))
      refute Enum.any?(stomper_trig.modes, &String.contains?(&1.label, "{SELF}"))

      abrade = find_projected_object(proj, obj_id(state, labels, "abrade"))
      [abrade_spell] = Enum.filter(abrade.abilities, &(&1.kind == :spell))
      assert length(abrade_spell.modes) == 2
      assert Enum.all?(abrade_spell.modes, &(Enum.sort(Map.keys(&1)) == [:id, :label]))

      # Spell ability (Burst Lightning).
      bolt = find_projected_object(proj, obj_id(state, labels, "bolt"))
      assert Enum.any?(bolt.abilities, &(&1.kind == :spell and &1.from_keyword? == false))

      # Omniscient projection (`include_internal?: true`) keeps compiled terms.
      omni = Projection.omniscient(state)
      omni_forest = Map.fetch!(omni.objects, obj_id(state, labels, "forest"))
      assert [%{source: :intrinsic, effect: {:add_mana, :G, 1}}] = omni_forest.abilities
    end

    test "CR 122.1b hexproof-from keyword counters project to plain {:hexproof_from, String.t()}",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{
                  "cub" => %{
                    "card" => "Bear Cub",
                    "counters" => %{
                      "hexproof from black" => 1,
                      "hexproof from colorless" => 1,
                      "hexproof from Goblins" => 1
                    }
                  }
                }
              ]
            },
            "bob" => %{}
          },
          store
        )

      proj = Projection.for_player(state, :alice)
      assert :ok = PlainDataCheck.check_projection(proj, :alice)

      cub = find_projected_object(proj, obj_id(state, labels, "cub"))
      assert {:hexproof_from, "black"} in cub.keywords
      assert {:hexproof_from, "colorless"} in cub.keywords
      assert {:hexproof_from, "Goblins"} in cub.keywords
    end

    test "target prompts with divided slots (Chandra, Flameshaper & Biogenic Upgrade) and other prompts are plain data",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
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
              "hand" => [%{"upgrade" => "Biogenic Upgrade"}]
            },
            "bob" => %{
              "battlefield" => [%{"lions" => "Savannah Lions"}]
            }
          },
          store
        )

      # 1. Chandra, Flameshaper's -4 divided-damage loyalty ability (divide 8 damage).
      chandra_oid = obj_id(state, labels, "chandra")
      minus_four_id = find_ability_id(state, chandra_oid, 3)

      assert {:awaiting_input, :alice, %Prompt{kind: :choose_targets}, st_chandra, ev_ch} =
               Engine.handle_action(
                 state,
                 :alice,
                 {:activate_ability, chandra_oid, minus_four_id}
               )

      assert :ok = Checks.check_transition(state, st_chandra, ev_ch)
      ch_opts = Projection.for_player(st_chandra, :alice).pending_prompt.options

      assert %{
               id: :t1,
               description: ch_desc,
               min: 0,
               max: 4,
               constraint: nil,
               divide: 8
             } = ch_opts.spec

      assert is_binary(ch_desc) and ch_desc =~ "creature"
      refute is_struct(ch_opts.spec)
      assert ch_opts.min_targets == 0
      assert ch_opts.max_targets == 4

      # 2. Biogenic Upgrade (divide 3 +1/+1 counters among one, two, or three target creatures).
      upgrade_oid = obj_id(state, labels, "upgrade")

      assert {:awaiting_input, :alice, %Prompt{kind: :choose_targets}, st_upg, ev_upg} =
               Engine.handle_action(state, :alice, {:cast_spell, upgrade_oid})

      assert :ok = Checks.check_transition(state, st_upg, ev_upg)
      upg_opts = Projection.for_player(st_upg, :alice).pending_prompt.options

      assert %{
               id: :t1,
               description: "one, two, or three target creatures",
               min: 1,
               max: 3,
               constraint: nil,
               divide: 3
             } = upg_opts.spec

      refute is_struct(upg_opts.spec)
    end

    test "other prompts (:choose_modes, :choose_additional_cost, :search_library, :pay_optional_cost) emit plain data",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"m1" => "Mountain"},
                %{"m2" => "Mountain"},
                %{"s1" => "Swamp"},
                %{"cub" => "Bear Cub"},
                %{"ew" => "Evolving Wilds"}
              ],
              "hand" => [
                %{"abrade" => "Abrade"},
                %{"eaten" => "Eaten Alive"},
                %{"stab" => "Stab"}
              ],
              "library" => [%{"f1" => "Forest"}]
            },
            "bob" => %{
              "battlefield" => [%{"sire" => "Sire of Seven Deaths"}]
            }
          },
          store
        )

      # :choose_modes (Abrade) -> plain mode list (zero %ModeSpec{}).
      assert {:awaiting_input, :alice, %Prompt{kind: :choose_modes}, st_m, ev_m} =
               Engine.handle_action(state, :alice, {:cast_spell, obj_id(state, labels, "abrade")})

      assert :ok = Checks.check_transition(state, st_m, ev_m)
      m_opts = Projection.for_player(st_m, :alice).pending_prompt.options
      assert length(m_opts.modes) == 2

      assert Enum.all?(
               m_opts.modes,
               &(not is_struct(&1) and Enum.sort(Map.keys(&1)) == [:id, :label])
             )

      # :choose_additional_cost (Eaten Alive) -> plain label strings, no compiled :cost.
      assert {:awaiting_input, :alice, %Prompt{kind: :choose_additional_cost}, st_ac, ev_ac} =
               Engine.handle_action(state, :alice, {:cast_spell, obj_id(state, labels, "eaten")})

      assert :ok = Checks.check_transition(state, st_ac, ev_ac)
      ac_opts = Projection.for_player(st_ac, :alice).pending_prompt.options
      assert Enum.all?(ac_opts.choices, &(is_binary(&1.label) and not Map.has_key?(&1, :cost)))

      # :search_library (Evolving Wilds) -> plain description string, no compiled :filter.
      ew_oid = obj_id(state, labels, "ew")
      ew_ab = find_ability_id(state, ew_oid, 1)

      assert {:ok, st_ew1, _} =
               Engine.handle_action(state, :alice, {:activate_ability, ew_oid, ew_ab})

      assert {:ok, st_ew2, _} = Engine.handle_action(st_ew1, :alice, :pass_priority)

      assert {:awaiting_input, :alice, %Prompt{kind: :search_library}, st_search, ev_s} =
               Engine.handle_action(st_ew2, :bob, :pass_priority)

      assert :ok = Checks.check_transition(st_ew2, st_search, ev_s)
      s_opts = Projection.for_player(st_search, :alice).pending_prompt.options
      assert is_binary(s_opts.description) and s_opts.description =~ "basic"
      refute Map.has_key?(s_opts, :filter)

      # :pay_optional_cost (Ward—Pay 7 life on Sire of Seven Deaths) -> plain cost_text, no compiled :cost.
      stab_oid = obj_id(state, labels, "stab")
      sire_oid = obj_id(state, labels, "sire")

      assert {:awaiting_input, :alice, %Prompt{id: t_pid, kind: :choose_targets}, st_t, _} =
               Engine.handle_action(state, :alice, {:cast_spell, stab_oid})

      assert {:awaiting_input, :alice, %Prompt{id: p_pid, kind: :pay_mana}, st_p, _} =
               Engine.handle_action(st_t, :alice, {:respond, t_pid, [{:object, sire_oid}]})

      assert {:ok, st_cast, _} = Engine.handle_action(st_p, :alice, {:respond, p_pid, :auto_pay})
      assert {:ok, st_w1, _} = Engine.handle_action(st_cast, :alice, :pass_priority)

      assert {:awaiting_input, :alice, %Prompt{kind: :pay_optional_cost}, st_ward, ev_w} =
               Engine.handle_action(st_w1, :bob, :pass_priority)

      assert :ok = Checks.check_transition(st_w1, st_ward, ev_w)
      w_opts = Projection.for_player(st_ward, :alice).pending_prompt.options
      assert w_opts.cost_text == "Pay 7 life"
      refute Map.has_key?(w_opts, :cost)
    end

    test "Check 5 (PlainDataCheck) rejects structs, compiled keys, compiled tuples, and bad schemas",
         %{store: store} do
      {state, _labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{"battlefield" => [%{"f" => "Forest"}]},
            "bob" => %{}
          },
          store
        )

      good_proj = Projection.for_player(state, :alice)
      assert :ok = PlainDataCheck.check_projection(good_proj, :alice)

      # Struct leak (%TargetSpec{} / %ModeSpec{})
      bad_struct =
        put_in(good_proj, [:pending_prompt], %{spec: %TargetSpec{id: :t1, filter: :any}})

      assert {:fail, msg1} = PlainDataCheck.check_projection(bad_struct, :alice)
      assert msg1 =~ "plain-data check (5)"

      bad_mode =
        put_in(good_proj, [:pending_prompt], %{
          modes: [%ModeSpec{id: 1, label: "x", effect: :noop}]
        })

      assert {:fail, msg2} = PlainDataCheck.check_projection(bad_mode, :alice)
      assert msg2 =~ "ModeSpec"

      # Compiled ability key leak
      [forest] = good_proj.battlefield

      bad_ab = %{
        good_proj
        | battlefield: [
            %{forest | abilities: [Map.put(hd(forest.abilities), :effect, {:add_mana, :G, 1})]}
          ]
      }

      assert {:fail, msg3} = PlainDataCheck.check_projection(bad_ab, :alice)
      assert msg3 =~ "projected ability keys"

      # Compiled keyword leak
      bad_kw = %{
        good_proj
        | battlefield: [%{forest | keywords: [{:ward, [{:mana, %{generic: 2}}]}]}]
      }

      assert {:fail, msg4} = PlainDataCheck.check_projection(bad_kw, :alice)
      assert msg4 =~ "keyword"

      # Compiled tuple leak in filtered events
      assert {:fail, msg5} =
               PlainDataCheck.check_filtered_events(
                 [%{type: :test, payload: {:add_mana, :G, 1}}],
                 :alice
               )

      assert msg5 =~ "plain-data check (5)"
    end
  end

  # --- 3. `:lands_only` Payment Policy Unit Tests ---

  describe "3. :lands_only payment policy" do
    test "where only a non-land mana source (Llanowar Elves) can pay, :lands_only refuses while :auto pays",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"elves" => "Llanowar Elves"}],
              "hand" => [%{"growth" => "Giant Growth"}]
            },
            "bob" => %{}
          },
          store
        )

      elves_oid = obj_id(state, labels, "elves")
      growth_oid = obj_id(state, labels, "growth")

      # Cast Giant Growth targeting Llanowar Elves -> reaches :pay_mana for {G}.
      assert {:awaiting_input, :alice, %Prompt{id: t_pid, kind: :choose_targets}, st_t, _} =
               Engine.handle_action(state, :alice, {:cast_spell, growth_oid})

      assert {:awaiting_input, :alice, %Prompt{id: pay_pid, kind: :pay_mana}, st_pay, _} =
               Engine.handle_action(st_t, :alice, {:respond, t_pid, [{:object, elves_oid}]})

      # {:auto_pay, :lands_only} must NOT use Llanowar Elves.
      assert {:error, :insufficient_mana} =
               Engine.handle_action(st_pay, :alice, {:respond, pay_pid, {:auto_pay, :lands_only}})

      assert find_projected_object(Projection.for_player(st_pay, :alice), elves_oid).tapped? ==
               false

      # Control: :auto_pay succeeds by tapping Llanowar Elves.
      assert {:ok, st_paid, _} =
               Engine.handle_action(st_pay, :alice, {:respond, pay_pid, :auto_pay})

      assert find_projected_object(Projection.for_player(st_paid, :alice), elves_oid).tapped? ==
               true
    end

    test "where only a non-land mana source can pay X on Wildborn Preserver, {:auto_pay_x, 1, :lands_only} refuses while :auto pays",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"preserver" => "Wildborn Preserver"},
                %{"elves" => "Llanowar Elves"},
                %{"f1" => "Forest"},
                %{"f2" => "Forest"}
              ],
              "hand" => [%{"cub" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          store
        )

      elves_oid = obj_id(state, labels, "elves")
      cub_oid = obj_id(state, labels, "cub")

      # Cast Bear Cub paying with the two Forests, leaving ONLY Llanowar Elves untapped.
      assert {:awaiting_input, :alice, %Prompt{id: pay_pid, kind: :pay_mana}, st_pay, _} =
               Engine.handle_action(state, :alice, {:cast_spell, cub_oid})

      assert {:ok, st_cast, _} =
               Engine.handle_action(st_pay, :alice, {:respond, pay_pid, {:auto_pay, :lands_only}})

      assert {:ok, st_p1, _} = Engine.handle_action(st_cast, :alice, :pass_priority)
      assert {:ok, st_res, _} = Engine.handle_action(st_p1, :bob, :pass_priority)

      # Wildborn Preserver's trigger is on stack; resolve it -> :pay_optional_cost with has_x?: true.
      assert {:ok, st_t1, _} = Engine.handle_action(st_res, :alice, :pass_priority)

      assert {:awaiting_input, :alice,
              %Prompt{id: opt_pid, kind: :pay_optional_cost, options: %{has_x?: true}}, st_opt, _} =
               Engine.handle_action(st_t1, :bob, :pass_priority)

      # {:auto_pay_x, 1, :lands_only} must NOT use Llanowar Elves.
      assert {:error, :insufficient_mana} =
               Engine.handle_action(
                 st_opt,
                 :alice,
                 {:respond, opt_pid, {:auto_pay_x, 1, :lands_only}}
               )

      # Control: {:auto_pay_x, 1, :auto} succeeds by tapping Llanowar Elves.
      assert {:ok, st_xpaid, _} =
               Engine.handle_action(st_opt, :alice, {:respond, opt_pid, {:auto_pay_x, 1, :auto}})

      assert find_projected_object(Projection.for_player(st_xpaid, :alice), elves_oid).tapped? ==
               true
    end

    test "when lands suffice and :auto prefers Cultivator's Caravan over animated Soulstone Sanctuary, :lands_only uses only the land",
         %{store: store} do
      # Soulstone Sanctuary starts on battlefield non-summoning-sick; animate it into a 3/3 land creature
      # (@tier_creature = 10^12, lands_only_eligible?: true) while uncrewed Cultivator's Caravan is a
      # non-creature mana artifact (@tier_artifact = 10^9, lands_only_eligible?: false).
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"sanctuary" => "Soulstone Sanctuary"},
                %{"caravan" => "Cultivator's Caravan"},
                %{"preserver" => "Wildborn Preserver"},
                %{"p1" => "Plains"},
                %{"p2" => "Plains"},
                %{"p3" => "Plains"},
                %{"p4" => "Plains"},
                %{"f1" => "Forest"},
                %{"f2" => "Forest"}
              ],
              "hand" => [%{"gear" => "Adventuring Gear"}, %{"cub" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          store
        )

      sanc_oid = obj_id(state, labels, "sanctuary")
      caravan_oid = obj_id(state, labels, "caravan")
      gear_oid = obj_id(state, labels, "gear")
      cub_oid = obj_id(state, labels, "cub")

      # Animate Soulstone Sanctuary ({4}: becomes 3/3 creature, still a land) using the 4 Plains.
      anim_ab = find_ability_id(state, sanc_oid, 2)

      assert {:awaiting_input, :alice, %Prompt{id: anim_pay_pid, kind: :pay_mana}, st_anim_pay, _} =
               Engine.handle_action(state, :alice, {:activate_ability, sanc_oid, anim_ab})

      # Tap the 4 Plains manually so Soulstone Sanctuary, Cultivator's Caravan, and the 2 Forests remain untapped.
      st_pooled =
        Enum.reduce(["p1", "p2", "p3", "p4"], st_anim_pay, fn lbl, acc ->
          loid = obj_id(acc, labels, lbl)

          {:awaiting_input, :alice, _, next_st, _} =
            Engine.handle_action(
              acc,
              :alice,
              {:activate_mana_ability, loid, {:intrinsic_mana, "Plains"}}
            )

          next_st
        end)

      assert {:ok, st_anim_stack, _} =
               Engine.handle_action(st_pooled, :alice, {:respond, anim_pay_pid, %{pay: %{W: 4}}})

      assert {:ok, st_a1, _} = Engine.handle_action(st_anim_stack, :alice, :pass_priority)
      assert {:ok, st_animated, _} = Engine.handle_action(st_a1, :bob, :pass_priority)

      # Verify Soulstone Sanctuary is now BOTH :land and :creature and untapped.
      sanc_proj = find_projected_object(Projection.for_player(st_animated, :alice), sanc_oid)
      assert :land in sanc_proj.types and :creature in sanc_proj.types
      assert sanc_proj.tapped? == false

      # Tap the 2 Forests for Bear Cub first so ONLY Soulstone Sanctuary and Cultivator's Caravan are untapped.
      # Part A: Test {:auto_pay, :lands_only} vs :auto_pay on Adventuring Gear ({1}) after tapping both Forests.
      st_only_two =
        Enum.reduce(["f1", "f2"], st_animated, fn lbl, acc ->
          loid = obj_id(acc, labels, lbl)

          {:ok, next_st, _} =
            Engine.handle_action(
              acc,
              :alice,
              {:activate_mana_ability, loid, {:intrinsic_mana, "Forest"}}
            )

          next_st
        end)

      # Spend {G}{G} on Bear Cub so mana pool is empty and ONLY Soulstone Sanctuary
      # and Cultivator's Caravan remain untapped.
      assert {:awaiting_input, :alice, %Prompt{id: cub_pay_pid, kind: :pay_mana}, st_cub_pay, _} =
               Engine.handle_action(st_only_two, :alice, {:cast_spell, cub_oid})

      assert {:ok, st_cub_stack, _} =
               Engine.handle_action(st_cub_pay, :alice, {:respond, cub_pay_pid, %{pay: %{G: 2}}})

      # Resolve Bear Cub -> triggers Wildborn Preserver -> reach :pay_optional_cost (has_x?: true).
      assert {:ok, st_c1, _} = Engine.handle_action(st_cub_stack, :alice, :pass_priority)
      assert {:ok, st_c2, _} = Engine.handle_action(st_c1, :bob, :pass_priority)
      assert {:ok, st_c3, _} = Engine.handle_action(st_c2, :alice, :pass_priority)

      assert {:awaiting_input, :alice,
              %Prompt{id: opt_pid, kind: :pay_optional_cost, options: %{has_x?: true}}, st_opt, _} =
               Engine.handle_action(st_c3, :bob, :pass_priority)

      # 1. Under {:auto_pay_x, 1, :auto}, planner prefers Cultivator's Caravan (10^9)
      # over animated Soulstone Sanctuary (10^12).
      assert {:ok, st_x_auto, _} =
               Engine.handle_action(st_opt, :alice, {:respond, opt_pid, {:auto_pay_x, 1, :auto}})

      assert find_projected_object(Projection.for_player(st_x_auto, :alice), caravan_oid).tapped? ==
               true

      assert find_projected_object(Projection.for_player(st_x_auto, :alice), sanc_oid).tapped? ==
               false

      # 2. Under {:auto_pay_x, 1, :lands_only}, planner MUST pay from Soulstone Sanctuary
      # and leave Cultivator's Caravan untapped.
      assert {:ok, st_x_lands, _} =
               Engine.handle_action(
                 st_opt,
                 :alice,
                 {:respond, opt_pid, {:auto_pay_x, 1, :lands_only}}
               )

      assert find_projected_object(Projection.for_player(st_x_lands, :alice), sanc_oid).tapped? ==
               true

      assert find_projected_object(Projection.for_player(st_x_lands, :alice), caravan_oid).tapped? ==
               false

      # 3. Decline Preserver's trigger and test {:auto_pay, :lands_only} vs :auto_pay on Adventuring Gear ({1})!
      assert {:ok, st_after_preserver, _} =
               Engine.handle_action(st_opt, :alice, {:respond, opt_pid, false})

      assert {:awaiting_input, :alice, %Prompt{id: gear_pay_pid, kind: :pay_mana}, st_gear_pay, _} =
               Engine.handle_action(st_after_preserver, :alice, {:cast_spell, gear_oid})

      # Under :auto_pay, planner prefers Cultivator's Caravan (10^9) over animated Soulstone Sanctuary (10^12).
      assert {:ok, st_gear_auto, _} =
               Engine.handle_action(st_gear_pay, :alice, {:respond, gear_pay_pid, :auto_pay})

      assert find_projected_object(Projection.for_player(st_gear_auto, :alice), caravan_oid).tapped? ==
               true

      assert find_projected_object(Projection.for_player(st_gear_auto, :alice), sanc_oid).tapped? ==
               false

      # Under {:auto_pay, :lands_only}, planner MUST pay from Soulstone Sanctuary
      # and leave Cultivator's Caravan untapped.
      assert {:ok, st_gear_lands, _} =
               Engine.handle_action(
                 st_gear_pay,
                 :alice,
                 {:respond, gear_pay_pid, {:auto_pay, :lands_only}}
               )

      assert find_projected_object(Projection.for_player(st_gear_lands, :alice), sanc_oid).tapped? ==
               true

      assert find_projected_object(Projection.for_player(st_gear_lands, :alice), caravan_oid).tapped? ==
               false
    end
  end

  # --- 4. Review Findings Regression Tests ---

  describe "4. Review findings" do
    test "Finding 1: Check 5 rejects replacement/ability/keyword tuples outside permitted fields" do
      # Outside :candidates[*].id, :ability_id, and :keywords, internal tuples must fail Check 5.
      for bad_tuple <- [
            {:rule, :cant_attack},
            {:floating, 42},
            {:static, 1, {:line, 1}},
            {:ward, "{2}"}
          ] do
        assert {:fail, msg} =
                 PlainDataCheck.check_projection(%{pending_prompt: %{extra: bad_tuple}}, :alice)

        assert msg =~ "plain-data check (5)"

        assert {:fail, ev_msg} =
                 PlainDataCheck.check_filtered_events(
                   [%{type: :test, payload: bad_tuple}],
                   :alice
                 )

        assert ev_msg =~ "plain-data check (5)"
      end

      # Inside their permitted fields, valid plain tuples still pass.
      assert :ok =
               PlainDataCheck.check_projection(
                 %{
                   battlefield: [%{keywords: [{:ward, "{2}"}]}],
                   pending_prompt: %{
                     options: %{
                       ability_id: {:line, 1},
                       candidates: [%{id: {:rule, :cant_attack}, label: "Rule"}]
                     }
                   }
                 },
                 :alice
               )
    end

    test "Finding 2: ManaCost.format/1 round-trips all 10 CR 107.4 hybrid symbols" do
      cr107_hybrids = [
        "{W/U}",
        "{W/B}",
        "{U/B}",
        "{U/R}",
        "{B/R}",
        "{B/G}",
        "{R/G}",
        "{R/W}",
        "{G/W}",
        "{G/U}"
      ]

      for sym <- cr107_hybrids do
        assert {:ok, parsed} = ManaCost.parse(sym)
        assert ManaCost.format(parsed) == sym
      end

      assert {:ok, multi} = ManaCost.parse("{G/U}{W/U}{G/W}{R/W}")
      assert ManaCost.format(multi) == "{W/U}{R/W}{G/W}{G/U}"
    end

    test "Finding 3: target_description_ctx respects hidden sources, Layer 3 renames, and retargeted stack objects",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"bear" => "Bear Cub"}, %{"elves" => "Llanowar Elves"}],
              "hand" => [%{"growth" => "Giant Growth"}]
            },
            "bob" => %{
              "hand" => [%{"secret" => "Burst Lightning"}]
            }
          },
          store
        )

      bear_oid = obj_id(state, labels, "bear")
      secret_oid = obj_id(state, labels, "secret")
      growth_oid = obj_id(state, labels, "growth")

      not_self_spec = %TargetSpec{
        id: :t1,
        filter: {:and, [:permanent, {:type, :creature}, {:not, :self}]}
      }

      # 3a. Hidden-source trigger :choose_targets (matching Triggers.choose_trigger_targets shape)
      # must NOT leak secret card name, OID, power, or choices into message, options, or spec.description.
      hidden_trig = %PendingTrigger{
        id: 1,
        controller_id: :alice,
        source_object_id: secret_oid,
        source_entity_id: state.objects[secret_oid].entity_id,
        source_zone: {:hand, :bob},
        source_name: "Burst Lightning",
        ability_id: {:line, 1},
        line: 1,
        text: "Target creature other than {SELF}.",
        event: nil,
        effect: :noop,
        targets: [not_self_spec]
      }

      hidden_prompt = %Prompt{
        id: 1,
        player_id: :alice,
        kind: :choose_targets,
        message: "Alice: Choose target for {SELF}'s trigger.",
        options: %{
          source_kind: :triggered_ability,
          trigger_id: 1,
          source_object_id: secret_oid,
          source_entity_id: state.objects[secret_oid].entity_id,
          source_name: "Burst Lightning",
          line: 1,
          slot_id: :t1,
          spec: not_self_spec,
          min_targets: 1,
          max_targets: 1,
          slot_index: 0,
          total_slots: 1,
          legal_targets: [{:object, bear_oid}]
        },
        continuation: {Triggers, :handle_trigger_choose_targets, %{trigger: hidden_trig}}
      }

      proj_hidden = Projection.for_player(%{state | pending_prompt: hidden_prompt}, :alice)
      assert :ok = PlainDataCheck.check_projection(proj_hidden, :alice)
      refute proj_hidden.pending_prompt.message =~ "Burst Lightning"
      assert proj_hidden.pending_prompt.message =~ "this card"
      assert proj_hidden.pending_prompt.options.source_object_id == nil
      assert proj_hidden.pending_prompt.options.source_name == nil
      refute proj_hidden.pending_prompt.options.spec.description =~ "Burst Lightning"
      assert proj_hidden.pending_prompt.options.spec.description =~ "this card"

      # 3b. Layer-3 renamed permanent preserves effective name instead of reverting to stale act_ctx.source_name.
      rename_eff = %ContinuousEffect{
        id: 99,
        controller_id: :alice,
        source_object_id: bear_oid,
        timestamp: 99,
        duration: :permanent,
        affected_object_ids: MapSet.new([bear_oid]),
        modifications: [{:layer3, {:set_name, "Renamed Bear"}}]
      }

      renamed_state = %{state | continuous_effects: [rename_eff]}

      act_prompt = %Prompt{
        id: 2,
        player_id: :alice,
        kind: :choose_targets,
        message: "Choose target",
        options: %{
          spec: not_self_spec,
          source_object_id: bear_oid,
          min_targets: 1,
          max_targets: 1,
          legal_targets: []
        },
        continuation:
          {Stack, :handle_activate_choose_targets,
           %{act_ctx: %{source_oid: bear_oid, source_name: "Bear Cub", x_value: nil}}}
      }

      proj_renamed = Projection.for_player(%{renamed_state | pending_prompt: act_prompt}, :alice)
      assert proj_renamed.pending_prompt.options.spec.description =~ "Renamed Bear"
      refute proj_renamed.pending_prompt.options.spec.description =~ "Bear Cub"

      # 3c. :retarget_stack_object resolves self_label from the retargeted stack object
      # (and hides hidden ability sources).
      stack_spell_oid = 900
      stack_ability_oid = 901

      %GameObject{} = bear_obj = state.objects[bear_oid]

      stack_spell = %GameObject{
        bear_obj
        | object_id: stack_spell_oid,
          zone: :stack,
          stack_data: %{kind: :spell, source_object_id: stack_spell_oid, x_value: nil}
      }

      hidden_stack_ability = %GameObject{
        object_id: stack_ability_oid,
        entity_id: nil,
        definition_id: nil,
        owner_id: :bob,
        controller_id: :bob,
        zone: :stack,
        kind: :ability,
        timestamp: 901,
        base: nil,
        stack_data: %{
          kind: :triggered_ability,
          source_object_id: secret_oid,
          source_entity_id: state.objects[secret_oid].entity_id,
          source_name: "Burst Lightning",
          x_value: nil
        }
      }

      retarget_base_state = %{
        state
        | objects:
            state.objects
            |> Map.put(stack_spell_oid, stack_spell)
            |> Map.put(stack_ability_oid, hidden_stack_ability),
          zones: %{state.zones | stack: [stack_spell_oid, stack_ability_oid]}
      }

      retarget_spell_prompt = %Prompt{
        id: 3,
        player_id: :alice,
        kind: :retarget_stack_object,
        message: "Choose new targets",
        options: %{
          source_object_id: growth_oid,
          slots: [
            %{
              slot_id: :t1,
              current: [{:object, bear_oid}],
              spec: not_self_spec,
              legal_targets: [{:object, bear_oid}],
              other_legal_targets: []
            }
          ]
        },
        continuation: {VM, :handle_retarget_stack_object, %{target_stack_oid: stack_spell_oid}}
      }

      proj_retarget_spell =
        Projection.for_player(
          %{retarget_base_state | pending_prompt: retarget_spell_prompt},
          :alice
        )

      [spell_slot] = proj_retarget_spell.pending_prompt.options.slots
      assert spell_slot.spec.description =~ "Bear Cub"
      refute spell_slot.spec.description =~ "Giant Growth"

      retarget_hidden_prompt = %{
        retarget_spell_prompt
        | id: 4,
          continuation:
            {VM, :handle_retarget_stack_object, %{target_stack_oid: stack_ability_oid}}
      }

      proj_retarget_hidden =
        Projection.for_player(
          %{retarget_base_state | pending_prompt: retarget_hidden_prompt},
          :alice
        )

      [hidden_slot] = proj_retarget_hidden.pending_prompt.options.slots
      refute hidden_slot.spec.description =~ "Burst Lightning"
      refute hidden_slot.spec.description =~ "Giant Growth"
      assert hidden_slot.spec.description =~ "this card"
    end

    test "Finding 4: check_modes_for_hidden_names looks up raw mode_labels by :id",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{"battlefield" => [%{"bear" => "Bear Cub"}]},
            "bob" => %{"hand" => [%{"secret" => "Burst Lightning"}]}
          },
          store
        )

      secret_oid = obj_id(state, labels, "secret")
      ab_oid = 950

      stack_ab = %GameObject{
        object_id: ab_oid,
        entity_id: nil,
        definition_id: nil,
        owner_id: :bob,
        controller_id: :bob,
        zone: :stack,
        kind: :ability,
        timestamp: 950,
        base: nil,
        stack_data: %{
          kind: :triggered_ability,
          source_object_id: secret_oid,
          source_entity_id: state.objects[secret_oid].entity_id,
          source_name: "Burst Lightning",
          ability_id: {:line, 1},
          line: 1,
          text: "Choose one",
          chosen_modes: [1],
          mode_labels: %{1 => "Burst Lightning reference in raw template"}
        }
      }

      st = %{
        state
        | objects: Map.put(state.objects, ab_oid, stack_ab),
          zones: %{state.zones | stack: [ab_oid]}
      }

      omni = Projection.omniscient(st)
      proj = Projection.for_player(st, :alice)

      # Raw mode_labels[1] already mentions "Burst Lightning" once, so rendering it once is NOT a leak.
      assert :ok = Checks.check_viewer_projection(omni, proj, :alice)

      # Injecting an extra "Burst Lightning" mention beyond raw mode_labels[1] MUST fail Check 1.
      [entry] = proj.stack

      leaked = %{
        proj
        | stack: [
            %{
              entry
              | stack_info: %{
                  entry.stack_info
                  | modes: [%{id: 1, label: "Burst Lightning and Burst Lightning"}]
                }
            }
          ]
      }

      assert {:fail, msg} = Checks.check_viewer_projection(omni, leaked, :alice)
      assert msg =~ "modes[*].label"
      assert msg =~ "Burst Lightning"
    end

    test "Finding 5: Check 5 rejects raw {SELF}/{GRANTOR} placeholders inside projected keywords" do
      assert {:fail, msg1} =
               PlainDataCheck.check_projection(
                 %{battlefield: [%{keywords: [{:ward, "Sacrifice {SELF}"}]}]},
                 :alice
               )

      assert msg1 =~ "{SELF}"

      assert {:fail, msg2} =
               PlainDataCheck.check_projection(
                 %{battlefield: [%{keywords: [{:hexproof_from, "{GRANTOR}"}]}]},
                 :alice
               )

      assert msg2 =~ "{GRANTOR}"
    end

    test "Finding 6: Descriptions formats {:controller, {:slot, _}} and Preme.Events.* kinds" do
      assert Descriptions.describe_predicate(
               {:and, [:permanent, {:type, :creature}, {:controller, {:slot, :t1}}]}
             ) == "creature that player controls"

      assert Descriptions.normalize_event_kind(Events.DealDamage) == :deal_damage
      assert Descriptions.normalize_event_kind(Events.MoveZone) == :move_zone
      assert Descriptions.normalize_event_kind(Events.DrawCard) == :draw_card
      assert Descriptions.normalize_event_kind(:damage) == :damage
      assert_raise KeyError, fn -> Descriptions.normalize_event_kind(Elixir.SomeUnknownModule) end
    end
  end
end
