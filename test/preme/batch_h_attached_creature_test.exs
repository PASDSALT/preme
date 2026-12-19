defmodule Preme.BatchHAttachedCreatureTest do
  @moduledoc """
  Batch H (TEMPLATES.md §19.5) real-game and unit tests for `:enchanted_object`
  (CR 303.4m) and `:equipped_creature` (CR 301.5f) resolution under CR 303.4c,
  CR 400.7j, CR 608.2h, and CR 800.4a.
  """
  use ExUnit.Case, async: true

  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.IR.Eval
  alias Preme.LKI
  alias Preme.Oracle.Checks
  alias Preme.Oracle.Setup
  alias Preme.Oracle.TokenIndex
  alias Preme.Projection
  alias Preme.Prompt
  alias Preme.Templates
  alias Preme.TestCardStore

  setup_all do
    store = TestCardStore.default!()
    {:ok, tidx} = TokenIndex.load_default()
    %{store: store, tidx: tidx}
  end

  defp build_state(setup_map, store, tidx) do
    {:ok, state, labels} = Setup.build(%{"setup" => setup_map}, store, tidx)
    {state, labels}
  end

  defp obj_id(state, labels, label) do
    eid = Map.fetch!(labels, label)
    Projection.omniscient(state).entity_to_object |> Map.fetch!(eid)
  end

  defp pass_both(state) do
    p1 = Projection.omniscient(state).priority_player_id
    {:ok, st1, ev1} = Engine.handle_action(state, p1, :pass_priority)
    assert :ok = Checks.check_transition(state, st1, ev1)
    p2 = Projection.omniscient(st1).priority_player_id
    {:ok, st2, ev2} = Engine.handle_action(st1, p2, :pass_priority)
    assert :ok = Checks.check_transition(st1, st2, ev2)
    st2
  end

  defp tap_lands(state, player_id, count) do
    omni = Projection.omniscient(state)

    lands =
      omni.battlefield
      |> Enum.map(&Map.fetch!(omni.objects, &1))
      |> Enum.filter(fn o ->
        o.controller_id == player_id and :land in o.types and not o.tapped?
      end)
      |> Enum.take(count)

    Enum.reduce(lands, state, fn land, st ->
      [%{id: ab_id} | _] = land.abilities

      {:ok, st2, _} =
        Engine.handle_action(st, player_id, {:activate_mana_ability, land.object_id, ab_id})

      st2
    end)
  end

  defp cast_aura_onto(state, player_id, aura_oid, target_oid, land_count) do
    st_mana = tap_lands(state, player_id, land_count)

    {:awaiting_input, ^player_id, %Prompt{id: t_id, kind: :choose_targets}, st_t, _} =
      Engine.handle_action(st_mana, player_id, {:cast_spell, aura_oid})

    {:awaiting_input, ^player_id, %Prompt{id: p_id, kind: :pay_mana}, st_p, _} =
      Engine.handle_action(st_t, player_id, {:respond, t_id, [{:object, target_oid}]})

    {:ok, st_stack, _} =
      Engine.handle_action(st_p, player_id, {:respond, p_id, :auto_pay})

    st_stack
  end

  describe "real-game Foundations test (Starlight Snare + High Fae Trickster + Imprisoned in the Moon)" do
    test "Starlight Snare's ETB trigger still taps the enchanted permanent after Imprisoned in the Moon makes it a noncreature land",
         %{store: store, tidx: tidx} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"card" => "Island", "count" => 3}],
              "hand" => [%{"snare" => "Starlight Snare"}]
            },
            "bob" => %{
              "battlefield" => [
                %{"cub" => "Bear Cub"},
                %{"trickster" => "High Fae Trickster"},
                %{"card" => "Island", "count" => 3}
              ],
              "hand" => [%{"moon" => "Imprisoned in the Moon"}]
            }
          },
          store,
          tidx
        )

      snare_oid = obj_id(state, labels, "snare")
      cub_oid = obj_id(state, labels, "cub")

      # Alice casts Starlight Snare targeting Bob's Bear Cub and resolves it.
      st_cast = cast_aura_onto(state, :alice, snare_oid, cub_oid, 3)
      st_etb = pass_both(st_cast)

      omni_etb = Projection.omniscient(st_etb)
      snare_bf_oid = obj_id(st_etb, labels, "snare")
      assert omni_etb.objects[snare_bf_oid].zone == :battlefield
      assert omni_etb.objects[snare_bf_oid].attached_to == cub_oid
      assert omni_etb.objects[cub_oid].tapped? == false
      assert length(omni_etb.stack) == 1

      # Alice passes priority with Starlight Snare's ETB trigger on the stack.
      {:ok, st_bob_prio, _} = Engine.handle_action(st_etb, :alice, :pass_priority)
      assert Projection.omniscient(st_bob_prio).priority_player_id == :bob

      # Bob flashes Imprisoned in the Moon (via High Fae Trickster) onto Bear Cub.
      moon_oid = obj_id(st_bob_prio, labels, "moon")
      st_moon_cast = cast_aura_onto(st_bob_prio, :bob, moon_oid, cub_oid, 3)

      # Resolve Imprisoned in the Moon: Bear Cub becomes a noncreature colorless land,
      # and SBA CR 704.5m puts Starlight Snare into Alice's graveyard (leaving LKI).
      st_after_moon = pass_both(st_moon_cast)
      omni_after_moon = Projection.omniscient(st_after_moon)

      snare_gy_oid = obj_id(st_after_moon, labels, "snare")
      assert omni_after_moon.objects[snare_gy_oid].zone_key == {:graveyard, :alice}
      assert omni_after_moon.objects[cub_oid].types == [:land]
      refute :creature in omni_after_moon.objects[cub_oid].types
      assert omni_after_moon.objects[cub_oid].tapped? == false
      assert length(omni_after_moon.stack) == 1

      # Now resolve Starlight Snare's ETB trigger ("tap enchanted creature").
      # CR 303.4m + CR 608.2h: resolves to cub_oid via LKI and taps the noncreature land.
      st_final = pass_both(st_after_moon)
      omni_final = Projection.omniscient(st_final)
      assert omni_final.stack == []
      assert omni_final.objects[cub_oid].types == [:land]
      assert omni_final.objects[cub_oid].tapped? == true
    end
  end

  describe "Eval.resolve_refs/4 (:enchanted_object vs :equipped_creature)" do
    test "live Aura on noncreature resolves :enchanted_object but not :equipped_creature",
         %{store: store, tidx: tidx} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"island" => "Island"},
                %{"moon" => %{"card" => "Imprisoned in the Moon", "attached_to" => "island"}}
              ]
            },
            "bob" => %{}
          },
          store,
          tidx
        )

      island_oid = obj_id(state, labels, "island")
      moon_oid = obj_id(state, labels, "moon")

      assert Eval.resolve_refs(state, :enchanted_object, %{source_object_id: moon_oid}) == [
               {:object, island_oid}
             ]

      assert Eval.resolve_refs(state, :equipped_creature, %{source_object_id: moon_oid}) == []
    end

    test "departed attachment uses LKI for :enchanted_object but checks creature type for :equipped_creature",
         %{store: store, tidx: tidx} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{"battlefield" => [%{"island" => "Island"}]},
            "bob" => %{}
          },
          store,
          tidx
        )

      island_oid = obj_id(state, labels, "island")
      dead_source_oid = 9999

      lki = %LKI{
        object_id: dead_source_oid,
        owner_id: :alice,
        controller_id: :alice,
        timestamp: 1,
        characteristics: %Preme.Characteristics{name: "Attachment", controller_id: :alice},
        attached_to: island_oid,
        zone: :battlefield
      }

      state_with_lki = %{state | lki: Map.put(state.lki, dead_source_oid, lki)}

      assert Eval.resolve_refs(state_with_lki, :enchanted_object, %{
               source_object_id: dead_source_oid
             }) == [{:object, island_oid}]

      assert Eval.resolve_refs(state_with_lki, :equipped_creature, %{
               source_object_id: dead_source_oid
             }) == []
    end

    test "live unattached Equipment on battlefield resolves to [] (CR 608.2h)",
         %{store: store, tidx: tidx} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"gear" => "Adventuring Gear"},
                %{"cub" => "Bear Cub"}
              ]
            },
            "bob" => %{}
          },
          store,
          tidx
        )

      gear_oid = obj_id(state, labels, "gear")
      cub_oid = obj_id(state, labels, "cub")

      # Even if stale LKI existed, live on-battlefield unattached Equipment reads live attached_to (nil).
      stale_lki = %{LKI.capture(state, gear_oid) | attached_to: cub_oid}
      st = %{state | lki: Map.put(state.lki, gear_oid, stale_lki)}

      assert Eval.resolve_refs(st, :equipped_creature, %{source_object_id: gear_oid}) == []
      assert Eval.resolve_refs(st, :enchanted_object, %{source_object_id: gear_oid}) == []
    end

    test "departed host stays in resolve_refs for LKI while live-only resolvers drop it",
         %{store: store, tidx: tidx} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"cub" => "Bear Cub"},
                %{"snare" => %{"card" => "Starlight Snare", "attached_to" => "cub"}}
              ]
            },
            "bob" => %{"battlefield" => [%{"lions" => "Savannah Lions"}]}
          },
          store,
          tidx
        )

      cub_oid = obj_id(state, labels, "cub")
      snare_oid = obj_id(state, labels, "snare")
      lions_oid = obj_id(state, labels, "lions")

      # Snapshot cub into LKI and remove it from live objects while snare's LKI remembers it.
      cub_lki = LKI.capture(state, cub_oid)
      snare_lki = LKI.capture(state, snare_oid)

      st = %{
        state
        | objects: state.objects |> Map.delete(cub_oid) |> Map.delete(snare_oid),
          zones:
            Map.update!(state.zones, :battlefield, fn ids ->
              ids -- [cub_oid, snare_oid]
            end),
          lki: state.lki |> Map.put(cub_oid, cub_lki) |> Map.put(snare_oid, snare_lki)
      }

      ctx = %{source_object_id: snare_oid, controller_id: :alice}

      # Both :enchanted_object and :equipped_creature preserve the departed creature host in
      # resolve_refs/4 while live-only resolvers drop it.
      assert Eval.resolve_refs(st, :enchanted_object, ctx) == [{:object, cub_oid}]
      assert Eval.resolve_refs(st, :equipped_creature, ctx) == [{:object, cub_oid}]
      assert Eval.resolve_live_refs(st, :enchanted_object, ctx) == []
      assert Eval.resolve_live_refs(st, :equipped_creature, ctx) == []
      assert Eval.resolve_objects(st, :enchanted_object, ctx) == []
      assert Eval.resolve_objects(st, :equipped_creature, ctx) == []

      # CR 400.7j: same-effect zone moves tracked in env[:"$moved_objects"] are followed by resolve_objects/4.
      assert Eval.resolve_objects(st, :enchanted_object, ctx, %{
               "$moved_objects": %{cub_oid => lions_oid}
             }) ==
               [lions_oid]

      assert Eval.resolve_objects(st, :equipped_creature, ctx, %{
               "$moved_objects": %{cub_oid => lions_oid}
             }) ==
               [lions_oid]

      # CR 608.2h LKI callers: controller_of, owner_of, object_stat, deal_damage_from, copy_of.
      assert Eval.resolve_players(st, {:controller_of, :enchanted_object}, ctx) == [:alice]
      assert Eval.resolve_players(st, {:owner_of, :enchanted_object}, ctx) == [:alice]
      assert Eval.resolve_players(st, {:controller_of, :equipped_creature}, ctx) == [:alice]
      assert Eval.resolve_players(st, {:owner_of, :equipped_creature}, ctx) == [:alice]

      assert Eval.eval_int_checked(st, {:object_stat, :power, :enchanted_object}, ctx) == {:ok, 2}

      assert Eval.eval_int_checked(st, {:object_stat, :power, :equipped_creature}, ctx) ==
               {:ok, 2}

      {:ok, st_dmg, evs_dmg} =
        VM.run(
          st,
          {:deal_damage_from, :enchanted_object, {:player_list, [:bob]}, 2},
          ctx,
          nil
        )

      assert st_dmg.players[:bob].life == 18

      assert Enum.any?(
               evs_dmg,
               &match?(%Preme.Events.DealDamage{source_id: ^cub_oid, amount: 2}, &1)
             )

      {:ok, _st_copy, evs_copy} =
        VM.run(
          st,
          {:create_token, :controller, {:copy_of, :enchanted_object, %{}}, 1},
          ctx,
          nil
        )

      assert Enum.any?(evs_copy, &match?(%Preme.Events.CreateToken{object_ids: [_]}, &1))
    end

    test "Aura on player resolves :enchanted_object while active, never :equipped_creature",
         %{store: store, tidx: tidx} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"cub" => "Bear Cub"},
                %{"snare" => %{"card" => "Starlight Snare", "attached_to" => "cub"}}
              ]
            },
            "bob" => %{}
          },
          store,
          tidx
        )

      snare_oid = obj_id(state, labels, "snare")
      snare_obj = Map.fetch!(state.objects, snare_oid)

      st_attached_player = %{
        state
        | objects: Map.put(state.objects, snare_oid, %{snare_obj | attached_to: {:player, :bob}})
      }

      assert Eval.resolve_refs(st_attached_player, :enchanted_object, %{
               source_object_id: snare_oid
             }) == [{:player, :bob}]

      assert Eval.resolve_refs(st_attached_player, :equipped_creature, %{
               source_object_id: snare_oid
             }) == []

      bob_lost = %{Map.fetch!(st_attached_player.players, :bob) | lost?: true}

      st_bob_lost = %{
        st_attached_player
        | players: Map.put(st_attached_player.players, :bob, bob_lost)
      }

      assert Eval.resolve_refs(st_bob_lost, :enchanted_object, %{source_object_id: snare_oid}) ==
               []
    end

    test "Aura on live graveyard object resolves :enchanted_object, never :equipped_creature",
         %{store: store, tidx: tidx} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"cub" => "Bear Cub"},
                %{"snare" => %{"card" => "Starlight Snare", "attached_to" => "cub"}}
              ],
              "graveyard" => [%{"lions" => "Savannah Lions"}]
            },
            "bob" => %{}
          },
          store,
          tidx
        )

      snare_oid = obj_id(state, labels, "snare")
      lions_gy_oid = obj_id(state, labels, "lions")
      snare_obj = Map.fetch!(state.objects, snare_oid)

      st_gy_attach = %{
        state
        | objects: Map.put(state.objects, snare_oid, %{snare_obj | attached_to: lions_gy_oid})
      }

      assert Eval.resolve_refs(st_gy_attach, :enchanted_object, %{source_object_id: snare_oid}) ==
               [{:object, lions_gy_oid}]

      assert Eval.resolve_refs(st_gy_attach, :equipped_creature, %{source_object_id: snare_oid}) ==
               []
    end

    test "templates split :enchanted_object vs :equipped_creature and drop Aura creature filter when event allows noncreatures" do
      lib = Templates.load!()

      assert {:ok, [%{effect: {:tap, :enchanted_object}}]} =
               Templates.compile(
                 Preme.TestText.line!(:aura_tap),
                 %{name: "Test Aura", supertypes: [], types: [:enchantment]},
                 lib
               )

      assert {:ok, [%{effect: {:register_effect, :continuous, %{target: :equipped_creature}}}]} =
               Templates.compile(
                 Preme.TestText.line!(:landfall_equipped) |> String.slice(11, 83),
                 %{name: "Test Gear", supertypes: [], types: [:artifact]},
                 lib
               )

      assert {:ok, [%{event: :dies, filter: {:predicate, :attached}}]} =
               Templates.compile(
                 "When enchanted creature dies, return this Aura to its owner's hand.",
                 %{name: "Test Aura", supertypes: [], types: [:enchantment]},
                 lib
               )

      assert {:ok, [%{event: :becomes_untapped, filter: {:predicate, :attached}}]} =
               Templates.compile(
                 "Whenever enchanted creature becomes untapped, draw a card.",
                 %{name: "Test Aura", supertypes: [], types: [:enchantment]},
                 lib
               )

      assert {:ok,
              [
                %{
                  event: :becomes_untapped,
                  filter: {:predicate, {:and, [:attached, {:type, :creature}]}}
                }
              ]} =
               Templates.compile(
                 "Whenever equipped creature becomes untapped, draw a card.",
                 %{name: "Test Equip", supertypes: [], types: [:artifact]},
                 lib
               )

      assert {:ok,
              [
                %{
                  event: :attacks,
                  filter: {:predicate, {:and, [:attached, {:type, :creature}]}}
                }
              ]} =
               Templates.compile(
                 "Whenever enchanted creature attacks, draw a card.",
                 %{name: "Test Aura", supertypes: [], types: [:enchantment]},
                 lib
               )

      assert {:ok,
              [
                %{
                  kind: :static,
                  filter: {:and, [:attached, :permanent, {:type, :creature}]}
                }
              ]} =
               Templates.compile(
                 "Equipped creature has hexproof and haste.",
                 %{name: "Test Boots", supertypes: [], types: [:artifact]},
                 lib
               )

      assert {:ok,
              [
                %{
                  kind: :static,
                  filter: {:and, [:attached, :permanent]}
                }
              ]} =
               Templates.compile(
                 "Enchanted creature has double strike.",
                 %{name: "Test Aura", supertypes: [], types: [:enchantment]},
                 lib
               )
    end

    test "CR 301.5f vs CR 303.4m: Equipped creature static does not apply to a noncreature host, while Enchanted creature static does",
         %{store: store, tidx: tidx} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"island" => "Island"},
                %{"boots" => %{"card" => "Swiftfoot Boots", "attached_to" => "island"}},
                %{"blessing" => %{"card" => "Twinblade Blessing", "attached_to" => "island"}}
              ]
            },
            "bob" => %{}
          },
          store,
          tidx
        )

      island_oid = obj_id(state, labels, "island")
      chars = Preme.Characteristics.get!(state, island_oid)

      # CR 301.5f: Swiftfoot Boots ("Equipped creature has hexproof and haste") does not apply
      # because Island is not a creature.
      refute MapSet.member?(chars.keywords, :hexproof)
      refute MapSet.member?(chars.keywords, :haste)

      # CR 303.4m: Twinblade Blessing ("Enchanted creature has double strike") still applies to
      # whatever permanent it is attached to before SBA 704.5m removes it.
      assert MapSet.member?(chars.keywords, :double_strike)
    end
  end
end
