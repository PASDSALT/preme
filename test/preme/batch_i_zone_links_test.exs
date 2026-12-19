defmodule Preme.BatchIZoneLinksTest do
  @moduledoc """
  Batch I (CORE.md §24.11) real-game and unit tests for per-viewer zone-change
  object links (`previous_object_id` and `new_object_id` on `:move_zone`),
  `stack_object_id` on `:resolve_ability` and `:counter_stack_object`, hidden
  information redaction, ceased tokens and spell copies, and Check 3 (L2b + L5)
  negative checks.
  """
  use ExUnit.Case, async: true

  alias Preme.CardStore
  alias Preme.Characteristics
  alias Preme.Engine
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.Oracle.Checks
  alias Preme.Oracle.Setup
  alias Preme.Oracle.TokenIndex
  alias Preme.Projection
  alias Preme.Prompt
  alias Preme.TestCardStore
  alias Preme.Turn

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

  defp act!(state, pid, action) do
    res = Engine.handle_action(state, pid, action)

    case res do
      {:ok, next_state, evs} ->
        assert :ok == Checks.check_transition(state, next_state, evs)
        {:ok, next_state, evs}

      {:awaiting_input, next_pid, prompt, next_state, evs} ->
        assert :ok == Checks.check_transition(state, next_state, evs)
        {:awaiting_input, next_pid, prompt, next_state, evs}
    end
  end

  defp pass_both!(state) do
    p1 = Projection.omniscient(state).priority_player_id
    {:ok, st1, _ev1} = act!(state, p1, :pass_priority)
    p2 = Projection.omniscient(st1).priority_player_id
    {st1, act!(st1, p2, :pass_priority)}
  end

  defp cast_targeted_spell!(state, pid, spell_oid, target_ref, opts \\ []) do
    {:awaiting_input, ^pid, pr1, st1, evs1} = act!(state, pid, {:cast_spell, spell_oid})

    {pr2, st2} =
      case pr1 do
        %Prompt{id: k_id, kind: :choose_kicker} ->
          kicked = Keyword.get(opts, :kicked, false)
          {:awaiting_input, ^pid, next_pr, next_st, _} = act!(st1, pid, {:respond, k_id, kicked})
          {next_pr, next_st}

        other ->
          {other, st1}
      end

    %Prompt{id: t_id, kind: :choose_targets} = pr2

    {:awaiting_input, ^pid, %Prompt{id: p_id, kind: :pay_mana}, st3, _} =
      act!(st2, pid, {:respond, t_id, [target_ref]})

    {:ok, st4, evs4} = act!(st3, pid, {:respond, p_id, :auto_pay})
    {st1, evs1, st4, evs4}
  end

  defp move_zones(raw_evs, before_state, after_state, viewer) do
    raw_evs
    |> Projection.filter_events(before_state, after_state, viewer)
    |> Enum.filter(&(&1.type == :move_zone))
  end

  defp filter_all(raw_evs, before_state, after_state) do
    Map.new([:alice, :bob, :spectator], fn viewer ->
      {viewer, Projection.filter_events(raw_evs, before_state, after_state, viewer)}
    end)
  end

  defp contains_int?(term, target) when is_integer(term), do: term == target

  defp contains_int?(term, target) when is_map(term),
    do: Enum.any?(Map.values(term), &contains_int?(&1, target))

  defp contains_int?(term, target) when is_list(term),
    do: Enum.any?(term, &contains_int?(&1, target))

  defp contains_int?(term, target) when is_tuple(term),
    do: term |> Tuple.to_list() |> Enum.any?(&contains_int?(&1, target))

  defp contains_int?(_term, _target), do: false

  # --- 1. Creature dying to damage & creature destroyed by destroy effect ---

  describe "1. Creature dying to damage and destroy effect" do
    test "creature dying to Burst Lightning damage links battlefield -> graveyard for both players",
         %{store: store} do
      {st0, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"m1" => "Mountain"}],
              "hand" => [%{"burst" => "Burst Lightning"}]
            },
            "bob" => %{
              "battlefield" => [%{"bears" => "Grizzly Bears"}]
            }
          },
          store
        )

      bears_bf_oid = obj_id(st0, labels, "bears")
      burst_oid = obj_id(st0, labels, "burst")

      {_st_stack_init, _e1, st_cast, _e4} =
        cast_targeted_spell!(st0, :alice, burst_oid, {:object, bears_bf_oid})

      {st_before_res, {:ok, st_after_res, res_evs}} = pass_both!(st_cast)
      bears_gy_oid = obj_id(st_after_res, labels, "bears")
      refute bears_gy_oid == bears_bf_oid

      for viewer <- [:alice, :bob, :spectator] do
        moves = move_zones(res_evs, st_before_res, st_after_res, viewer)

        bears_moves =
          Enum.filter(moves, &(&1.card && &1.card.name == "Grizzly Bears"))

        assert [move] = bears_moves
        assert move.from == :battlefield
        assert move.to == {:graveyard, :bob}
        assert move.previous_object_id == bears_bf_oid
        assert move.new_object_id == bears_gy_oid
        assert move.card == %{object_id: bears_gy_oid, name: "Grizzly Bears"}
      end
    end

    test "creature destroyed by Hero's Downfall links battlefield -> graveyard without double-counting",
         %{store: store} do
      {st0, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"s1" => "Swamp"}, %{"s2" => "Swamp"}, %{"s3" => "Swamp"}],
              "hand" => [%{"downfall" => "Hero's Downfall"}]
            },
            "bob" => %{
              "battlefield" => [%{"bears" => "Grizzly Bears"}]
            }
          },
          store
        )

      bears_bf_oid = obj_id(st0, labels, "bears")
      downfall_oid = obj_id(st0, labels, "downfall")

      {_s1, _e1, st_cast, _e4} =
        cast_targeted_spell!(st0, :alice, downfall_oid, {:object, bears_bf_oid})

      {st_before_res, {:ok, st_after_res, res_evs}} = pass_both!(st_cast)
      bears_gy_oid = obj_id(st_after_res, labels, "bears")

      for viewer <- [:alice, :bob, :spectator] do
        filtered = Projection.filter_events(res_evs, st_before_res, st_after_res, viewer)

        bears_moves =
          Enum.filter(filtered, &(&1.type == :move_zone and &1.card.name == "Grizzly Bears"))

        assert [move] = bears_moves
        assert move.from == :battlefield
        assert move.to == {:graveyard, :bob}
        assert move.previous_object_id == bears_bf_oid
        assert move.new_object_id == bears_gy_oid

        # Semantic :destroy_permanent remains an annotation (never a second :move_zone).
        assert Enum.any?(
                 filtered,
                 &(&1.type == :destroy_permanent and &1.card.object_id == bears_gy_oid)
               )
      end
    end
  end

  # --- 2. Two creatures with the same name, one dying ---

  describe "2. Two creatures with the same name, one dying" do
    test "link names the exact Grizzly Bears that died and not the survivor", %{store: store} do
      {st0, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"m1" => "Mountain"}],
              "hand" => [%{"burst" => "Burst Lightning"}]
            },
            "bob" => %{
              "battlefield" => [%{"bears_a" => "Grizzly Bears"}, %{"bears_b" => "Grizzly Bears"}]
            }
          },
          store
        )

      bears_a_oid = obj_id(st0, labels, "bears_a")
      bears_b_oid = obj_id(st0, labels, "bears_b")
      burst_oid = obj_id(st0, labels, "burst")

      {_s1, _e1, st_cast, _e4} =
        cast_targeted_spell!(st0, :alice, burst_oid, {:object, bears_b_oid})

      {st_before_res, {:ok, st_after_res, res_evs}} = pass_both!(st_cast)
      bears_b_gy_oid = obj_id(st_after_res, labels, "bears_b")
      assert obj_id(st_after_res, labels, "bears_a") == bears_a_oid

      for viewer <- [:alice, :bob, :spectator] do
        [move] =
          res_evs
          |> move_zones(st_before_res, st_after_res, viewer)
          |> Enum.filter(&(&1.card.name == "Grizzly Bears"))

        assert move.previous_object_id == bears_b_oid
        refute move.previous_object_id == bears_a_oid
        assert move.new_object_id == bears_b_gy_oid
      end
    end
  end

  # --- 3. Creature spell cast from hand and resolving (hand -> stack -> battlefield) ---

  describe "3. Creature spell cast from hand and resolving" do
    test "caster sees hand -> stack -> battlefield; opponent sees nil -> stack -> battlefield",
         %{store: store} do
      {st0, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"f1" => "Forest"}, %{"f2" => "Forest"}],
              "hand" => [%{"bears" => "Grizzly Bears"}]
            },
            "bob" => %{}
          },
          store
        )

      hand_oid = obj_id(st0, labels, "bears")

      {:awaiting_input, :alice, %Prompt{id: pay_id, kind: :pay_mana}, st_stack, cast_move_evs} =
        act!(st0, :alice, {:cast_spell, hand_oid})

      stack_oid = obj_id(st_stack, labels, "bears")

      # Cast step (CR 601.2a): hand -> stack
      [alice_cast_mv] = move_zones(cast_move_evs, st0, st_stack, :alice)
      assert alice_cast_mv.from == {:hand, :alice}
      assert alice_cast_mv.to == :stack
      assert alice_cast_mv.previous_object_id == hand_oid
      assert alice_cast_mv.new_object_id == stack_oid
      assert alice_cast_mv.card == %{object_id: stack_oid, name: "Grizzly Bears"}

      for viewer <- [:bob, :spectator] do
        [mv] = move_zones(cast_move_evs, st0, st_stack, viewer)
        assert mv.from == {:hand, :alice}
        assert mv.to == :stack
        assert mv.previous_object_id == nil
        assert mv.new_object_id == stack_oid
        assert mv.card == %{object_id: stack_oid, name: "Grizzly Bears"}
      end

      {:ok, st_paid, paid_evs} = act!(st_stack, :alice, {:respond, pay_id, :auto_pay})
      # CR 601.2i :cast_spell emits no second :move_zone
      assert move_zones(paid_evs, st_stack, st_paid, :alice) == []

      # Resolution step: stack -> battlefield
      {st_before_res, {:ok, st_bf, res_evs}} = pass_both!(st_paid)
      bf_oid = obj_id(st_bf, labels, "bears")

      for viewer <- [:alice, :bob, :spectator] do
        [res_mv] = move_zones(res_evs, st_before_res, st_bf, viewer)
        assert res_mv.from == :stack
        assert res_mv.to == :battlefield
        assert res_mv.previous_object_id == stack_oid
        assert res_mv.new_object_id == bf_oid
        assert res_mv.card == %{object_id: bf_oid, name: "Grizzly Bears"}
      end
    end
  end

  # --- 4. Spell countered ---

  describe "4. Spell countered" do
    test "Essence Scatter countering Grizzly Bears links stack -> graveyard and sets stack_object_id",
         %{store: store} do
      {st0, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"f1" => "Forest"}, %{"f2" => "Forest"}],
              "hand" => [%{"bears" => "Grizzly Bears"}]
            },
            "bob" => %{
              "battlefield" => [%{"i1" => "Island"}, %{"i2" => "Island"}],
              "hand" => [%{"scatter" => "Essence Scatter"}]
            }
          },
          store
        )

      {:awaiting_input, :alice, %Prompt{id: p1, kind: :pay_mana}, st1, _} =
        act!(st0, :alice, {:cast_spell, obj_id(st0, labels, "bears")})

      {:ok, st2, _} = act!(st1, :alice, {:respond, p1, :auto_pay})
      bears_stack_oid = obj_id(st2, labels, "bears")

      {:ok, st3, _} = act!(st2, :alice, :pass_priority)

      {_s4, _e4, st_counter_cast, _e5} =
        cast_targeted_spell!(
          st3,
          :bob,
          obj_id(st3, labels, "scatter"),
          {:object, bears_stack_oid}
        )

      {st_before_res, {:ok, st_after_res, res_evs}} = pass_both!(st_counter_cast)
      bears_gy_oid = obj_id(st_after_res, labels, "bears")

      for viewer <- [:alice, :bob, :spectator] do
        filtered = Projection.filter_events(res_evs, st_before_res, st_after_res, viewer)

        [bears_mv] =
          Enum.filter(filtered, &(&1.type == :move_zone and &1.card.name == "Grizzly Bears"))

        assert bears_mv.from == :stack
        assert bears_mv.to == {:graveyard, :alice}
        assert bears_mv.previous_object_id == bears_stack_oid
        assert bears_mv.new_object_id == bears_gy_oid
        assert bears_mv.reason == :countered

        [counter_ev] = Enum.filter(filtered, &(&1.type == :counter_stack_object))
        assert counter_ev.stack_object_id == bears_stack_oid
        assert counter_ev.card == %{object_id: bears_stack_oid, name: "Grizzly Bears"}
      end
    end
  end

  # --- 5. Permanent returned to its owner's hand ---

  describe "5. Permanent returned to its owner's hand" do
    test "Unsummon gives owner both IDs and gives opponent/spectator previous_object_id only",
         %{store: store} do
      {st0, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"i1" => "Island"}],
              "hand" => [%{"unsummon" => "Unsummon"}]
            },
            "bob" => %{
              "battlefield" => [%{"bears" => "Grizzly Bears"}]
            }
          },
          store
        )

      bears_bf_oid = obj_id(st0, labels, "bears")

      {_s1, _e1, st_cast, _e4} =
        cast_targeted_spell!(
          st0,
          :alice,
          obj_id(st0, labels, "unsummon"),
          {:object, bears_bf_oid}
        )

      {st_before_res, {:ok, st_after_res, res_evs}} = pass_both!(st_cast)
      bears_hand_oid = obj_id(st_after_res, labels, "bears")

      [bob_mv] =
        res_evs
        |> move_zones(st_before_res, st_after_res, :bob)
        |> Enum.filter(&(&1.card.name == "Grizzly Bears"))

      assert bob_mv.from == :battlefield
      assert bob_mv.to == {:hand, :bob}
      assert bob_mv.previous_object_id == bears_bf_oid
      assert bob_mv.new_object_id == bears_hand_oid
      assert bob_mv.card == %{object_id: bears_hand_oid, name: "Grizzly Bears"}

      for viewer <- [:alice, :spectator] do
        [mv] =
          res_evs
          |> move_zones(st_before_res, st_after_res, viewer)
          |> Enum.filter(&(&1.card.name == "Grizzly Bears"))

        assert mv.from == :battlefield
        assert mv.to == {:hand, :bob}
        assert mv.previous_object_id == bears_bf_oid
        assert mv.new_object_id == nil
        assert mv.card == %{object_id: bears_bf_oid, name: "Grizzly Bears"}
      end
    end
  end

  # --- 6. Land played, card discarded, card drawn (including CR 400.6, Pilfer, Vizier) ---

  describe "6. Land played, card discarded, and card drawn" do
    test "playing a land gives actor hand -> battlefield and opponent nil -> battlefield",
         %{store: store} do
      {st0, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{"hand" => [%{"f1" => "Forest"}]},
            "bob" => %{}
          },
          store
        )

      hand_oid = obj_id(st0, labels, "f1")
      {:ok, st1, evs} = act!(st0, :alice, {:play_land, hand_oid})
      bf_oid = obj_id(st1, labels, "f1")

      [alice_mv] = move_zones(evs, st0, st1, :alice)
      assert alice_mv.from == {:hand, :alice}
      assert alice_mv.to == :battlefield
      assert alice_mv.previous_object_id == hand_oid
      assert alice_mv.new_object_id == bf_oid

      for viewer <- [:bob, :spectator] do
        [mv] = move_zones(evs, st0, st1, viewer)
        assert mv.from == {:hand, :alice}
        assert mv.to == :battlefield
        assert mv.previous_object_id == nil
        assert mv.new_object_id == bf_oid
      end
    end

    test "CR 400.6 entering-battlefield land (Uncharted Haven) gives both viewers entering_oid -> bf_oid",
         %{store: store} do
      {st0, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{"hand" => [%{"haven" => "Uncharted Haven"}]},
            "bob" => %{}
          },
          store
        )

      haven_oid = obj_id(st0, labels, "haven")

      {:awaiting_input, :alice, %Prompt{id: c_id, kind: :choose_color}, st_prompt, _evs1} =
        act!(st0, :alice, {:play_land, haven_oid})

      {:ok, st_after, enter_evs} = act!(st_prompt, :alice, {:respond, c_id, :blue})
      bf_oid = obj_id(st_after, labels, "haven")

      for viewer <- [:alice, :bob, :spectator] do
        [mv] = move_zones(enter_evs, st_prompt, st_after, viewer)
        assert mv.from == {:hand, :alice}
        assert mv.to == :battlefield
        assert mv.previous_object_id == haven_oid
        assert mv.new_object_id == bf_oid
      end
    end

    test "discarding via Burglar Rat gives discarder hand -> graveyard and opponent nil -> graveyard",
         %{store: store} do
      {st0, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"s1" => "Swamp"}, %{"s2" => "Swamp"}],
              "hand" => [%{"rat" => "Burglar Rat"}]
            },
            "bob" => %{
              "hand" => [%{"bears" => "Grizzly Bears"}, %{"m1" => "Mountain"}]
            }
          },
          store
        )

      bob_bears_hand = obj_id(st0, labels, "bears")

      {:awaiting_input, :alice, %Prompt{id: pay_id, kind: :pay_mana}, st1, _} =
        act!(st0, :alice, {:cast_spell, obj_id(st0, labels, "rat")})

      {:ok, st2, _} = act!(st1, :alice, {:respond, pay_id, :auto_pay})
      # Resolve Burglar Rat -> ETB trigger goes on stack
      {_s3, {:ok, st_etb, _}} = pass_both!(st2)
      # Resolve ETB trigger -> Bob prompted to discard
      {_s4, {:awaiting_input, :bob, %Prompt{id: disc_id, kind: :discard}, st_disc, _}} =
        pass_both!(st_etb)

      {:ok, st_after, disc_evs} = act!(st_disc, :bob, {:respond, disc_id, [bob_bears_hand]})
      bob_bears_gy = obj_id(st_after, labels, "bears")

      [bob_mv] = move_zones(disc_evs, st_disc, st_after, :bob)
      assert bob_mv.from == {:hand, :bob}
      assert bob_mv.to == {:graveyard, :bob}
      assert bob_mv.previous_object_id == bob_bears_hand
      assert bob_mv.new_object_id == bob_bears_gy

      for viewer <- [:alice, :spectator] do
        [mv] = move_zones(disc_evs, st_disc, st_after, viewer)
        assert mv.from == {:hand, :bob}
        assert mv.to == {:graveyard, :bob}
        assert mv.previous_object_id == nil
        assert mv.new_object_id == bob_bears_gy
      end
    end

    test "Pilfer revealed-hand discard gives both chooser and owner hand -> graveyard, spectator nil -> graveyard",
         %{store: store} do
      {st0, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"s1" => "Swamp"}, %{"s2" => "Swamp"}],
              "hand" => [%{"pilfer" => "Pilfer"}]
            },
            "bob" => %{
              "hand" => [%{"bears" => "Grizzly Bears"}, %{"m1" => "Mountain"}]
            }
          },
          store
        )

      bob_bears_hand = obj_id(st0, labels, "bears")

      {_s1, _e1, st_cast, _e4} =
        cast_targeted_spell!(st0, :alice, obj_id(st0, labels, "pilfer"), {:player, :bob})

      {_s2, {:awaiting_input, :alice, %Prompt{id: pick_id, kind: :choose_objects}, st_pick, _}} =
        pass_both!(st_cast)

      {:ok, st_after, pick_evs} = act!(st_pick, :alice, {:respond, pick_id, [bob_bears_hand]})
      bob_bears_gy = obj_id(st_after, labels, "bears")

      # Both Alice (saw bob_bears_hand in her prompt) and Bob (hand owner) see both IDs.
      for viewer <- [:alice, :bob] do
        [mv] =
          pick_evs
          |> move_zones(st_pick, st_after, viewer)
          |> Enum.filter(&(&1.card.name == "Grizzly Bears"))

        assert mv.from == {:hand, :bob}
        assert mv.to == {:graveyard, :bob}
        assert mv.previous_object_id == bob_bears_hand
        assert mv.new_object_id == bob_bears_gy
      end

      [spec_mv] =
        pick_evs
        |> move_zones(st_pick, st_after, :spectator)
        |> Enum.filter(&(&1.card.name == "Grizzly Bears"))

      assert spec_mv.previous_object_id == nil
      assert spec_mv.new_object_id == bob_bears_gy
    end

    test "drawing a card (Opt) hides library source from everyone and hand destination from opponent",
         %{store: store} do
      {st0, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"i1" => "Island"}],
              "hand" => [%{"opt" => "Opt"}],
              "library" => [%{"top_bear" => "Grizzly Bears"}, %{"second" => "Forest"}]
            },
            "bob" => %{}
          },
          store
        )

      top_oid = obj_id(st0, labels, "top_bear")

      {:awaiting_input, :alice, %Prompt{id: p1, kind: :pay_mana}, st1, _} =
        act!(st0, :alice, {:cast_spell, obj_id(st0, labels, "opt")})

      {:ok, st2, _} = act!(st1, :alice, {:respond, p1, :auto_pay})

      {_s3, {:awaiting_input, :alice, %Prompt{id: scry_id, kind: :scry}, st_scry, _}} =
        pass_both!(st2)

      # Keep top_bear on top -> ScryCompleted invalidates library tracking, then Alice draws it.
      {:ok, st_after, draw_evs} =
        act!(st_scry, :alice, {:respond, scry_id, %{top: [top_oid], bottom: []}})

      drawn_hand_oid = obj_id(st_after, labels, "top_bear")

      [alice_draw_mv] =
        draw_evs
        |> move_zones(st_scry, st_after, :alice)
        |> Enum.filter(&(&1.reason == :draw))

      assert alice_draw_mv.from == {:library, :alice}
      assert alice_draw_mv.to == {:hand, :alice}
      assert alice_draw_mv.previous_object_id == nil
      assert alice_draw_mv.new_object_id == drawn_hand_oid
      assert alice_draw_mv.card == %{object_id: drawn_hand_oid, name: "Grizzly Bears"}

      for viewer <- [:bob, :spectator] do
        [mv] =
          draw_evs
          |> move_zones(st_scry, st_after, viewer)
          |> Enum.filter(&(&1.reason == :draw))

        assert mv.from == {:library, :alice}
        assert mv.to == {:hand, :alice}
        assert mv.previous_object_id == nil
        assert mv.new_object_id == nil
        assert mv.card == nil
      end
    end

    test "drawing from a Vizier of the Menagerie visible library top links top -> hand for controller only",
         %{store: store} do
      {st0, labels} =
        build_state(
          %{
            "turn" => %{"step" => "upkeep", "active" => "alice"},
            "alice" => %{
              "battlefield" => [%{"viz" => "Vizier of the Menagerie"}],
              "library" => [%{"top_bear" => "Grizzly Bears"}, %{"second" => "Forest"}]
            },
            "bob" => %{}
          },
          store
        )

      top_oid = obj_id(st0, labels, "top_bear")
      {st_before_draw, {:ok, st_after_draw, draw_evs}} = pass_both!(st0)
      hand_oid = obj_id(st_after_draw, labels, "top_bear")

      [alice_mv] =
        draw_evs
        |> move_zones(st_before_draw, st_after_draw, :alice)
        |> Enum.filter(&(&1.reason == :draw))

      assert alice_mv.previous_object_id == top_oid
      assert alice_mv.new_object_id == hand_oid
      assert alice_mv.card == %{object_id: hand_oid, name: "Grizzly Bears"}

      for viewer <- [:bob, :spectator] do
        [mv] =
          draw_evs
          |> move_zones(st_before_draw, st_after_draw, viewer)
          |> Enum.filter(&(&1.reason == :draw))

        assert mv.previous_object_id == nil
        assert mv.new_object_id == nil
        assert mv.card == nil
      end
    end
  end

  # --- 7. Card milled, card put on top of library, and Progenitus reveal-and-shuffle ---

  describe "7. Card milled and card put on top of a library" do
    test "Crow of Dark Tidings mill gives nil -> graveyard for both players (and top -> graveyard with Vizier)",
         %{store: store} do
      {st0, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"s1" => "Swamp"},
                %{"s2" => "Swamp"},
                %{"s3" => "Swamp"},
                %{"viz" => "Vizier of the Menagerie"}
              ],
              "hand" => [%{"crow" => "Crow of Dark Tidings"}],
              "library" => [%{"m1" => "Grizzly Bears"}, %{"m2" => "Forest"}, %{"m3" => "Plains"}]
            },
            "bob" => %{}
          },
          store
        )

      m1_lib_oid = obj_id(st0, labels, "m1")

      {:awaiting_input, :alice, %Prompt{id: p1, kind: :pay_mana}, st1, _} =
        act!(st0, :alice, {:cast_spell, obj_id(st0, labels, "crow")})

      {:ok, st2, _} = act!(st1, :alice, {:respond, p1, :auto_pay})
      # Resolve Crow -> ETB mill 2 trigger goes on stack
      {_s3, {:ok, st_etb, _}} = pass_both!(st2)
      # Resolve mill 2 trigger. CR 404.3: the two milled cards entered Alice's graveyard at
      # the same time, so the batch pauses for her arrangement before the trigger resolution
      # finishes.
      # D16: the mill's events ride the transition where the moves happened, i.e. the pause.
      {st_before_mill,
       {:awaiting_input, :alice, %Prompt{kind: :order_graveyard_cards} = order_pr, st_order,
        mill_evs}} = pass_both!(st_etb)

      {:ok, st_after_mill, _} =
        Engine.handle_action(st_order, :alice, {:respond, order_pr.id, order_pr.options.cards})

      m1_gy_oid = obj_id(st_after_mill, labels, "m1")
      m2_gy_oid = obj_id(st_after_mill, labels, "m2")

      # Alice saw m1 (top card via Vizier), did NOT see m2 (second card).
      alice_mills = move_zones(mill_evs, st_before_mill, st_after_mill, :alice)
      [alice_m1] = Enum.filter(alice_mills, &(&1.card.name == "Grizzly Bears"))
      [alice_m2] = Enum.filter(alice_mills, &(&1.card.name == "Forest"))

      assert alice_m1.from == {:library, :alice}
      assert alice_m1.to == {:graveyard, :alice}
      assert alice_m1.previous_object_id == m1_lib_oid
      assert alice_m1.new_object_id == m1_gy_oid

      assert alice_m2.from == {:library, :alice}
      assert alice_m2.to == {:graveyard, :alice}
      assert alice_m2.previous_object_id == nil
      assert alice_m2.new_object_id == m2_gy_oid

      # Bob and spectator never saw Alice's library top -> both milled cards have prev: nil.
      for viewer <- [:bob, :spectator] do
        mills = move_zones(mill_evs, st_before_mill, st_after_mill, viewer)
        [v_m1] = Enum.filter(mills, &(&1.card.name == "Grizzly Bears"))
        [v_m2] = Enum.filter(mills, &(&1.card.name == "Forest"))

        assert v_m1.previous_object_id == nil
        assert v_m1.new_object_id == m1_gy_oid
        assert v_m2.previous_object_id == nil
        assert v_m2.new_object_id == m2_gy_oid
      end
    end

    test "Uncharted Voyage putting a creature on top of library gives bf_oid -> nil for all viewers",
         %{store: store} do
      {st0, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"i1" => "Island"},
                %{"i2" => "Island"},
                %{"i3" => "Island"},
                %{"i4" => "Island"}
              ],
              "hand" => [%{"voyage" => "Uncharted Voyage"}]
            },
            "bob" => %{
              "battlefield" => [
                %{"bears" => "Grizzly Bears"},
                %{"viz" => "Vizier of the Menagerie"}
              ]
            }
          },
          store
        )

      bears_bf_oid = obj_id(st0, labels, "bears")

      {_s1, _e1, st_cast, _e4} =
        cast_targeted_spell!(
          st0,
          :alice,
          obj_id(st0, labels, "voyage"),
          {:object, bears_bf_oid}
        )

      {_s2, {:awaiting_input, :bob, %Prompt{id: opt_id, kind: :choose_option}, st_opt, _}} =
        pass_both!(st_cast)

      # Bob chooses top of library; Alice then pauses on Surveil 1.
      {:awaiting_input, :alice, %Prompt{kind: :surveil}, st_after_tuck, tuck_evs} =
        act!(st_opt, :bob, {:respond, opt_id, :top})

      # Even with Vizier of the Menagerie on Bob's battlefield, library destination yields new: nil.
      for viewer <- [:alice, :bob, :spectator] do
        [mv] =
          tuck_evs
          |> move_zones(st_opt, st_after_tuck, viewer)
          |> Enum.filter(&(&1.card.name == "Grizzly Bears"))

        assert mv.from == :battlefield
        assert mv.to == {:library, :bob}
        assert mv.position == :top
        assert mv.previous_object_id == bears_bf_oid
        assert mv.new_object_id == nil
        assert mv.card == %{object_id: bears_bf_oid, name: "Grizzly Bears"}
      end
    end

    test "ShuffleLibrary invalidates Vizier of the Menagerie top-of-library tracking before a subsequent mill or draw",
         %{store: store} do
      # A. Shuffle-then-mill in a single transition with Vizier on Alice's battlefield
      {st0, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"viz" => "Vizier of the Menagerie"}],
              "library" => [%{"top_bear" => "Grizzly Bears"}],
              "filler" => 0
            },
            "bob" => %{}
          },
          store
        )

      top_oid = obj_id(st0, labels, "top_bear")
      assert Projection.for_player(st0, :alice).players.alice.library.top.object_id == top_oid

      {st1, shuf_evs} = EventPipeline.apply_event(st0, %Events.ShuffleLibrary{player_id: :alice})

      {st2, mill_evs} =
        EventPipeline.apply_event(st1, %Events.MoveZone{
          object_id: top_oid,
          from: {:library, :alice},
          to: {:graveyard, :alice},
          reason: :mill
        })

      all_evs = shuf_evs ++ mill_evs
      assert :ok == Checks.check_transition(st0, st2, all_evs)

      gy_oid = obj_id(st2, labels, "top_bear")

      for viewer <- [:alice, :bob, :spectator] do
        [mv] = move_zones(all_evs, st0, st2, viewer)
        assert mv.from == {:library, :alice}
        assert mv.to == {:graveyard, :alice}
        assert mv.previous_object_id == nil
        assert mv.new_object_id == gy_oid
        assert mv.card == %{object_id: gy_oid, name: "Grizzly Bears"}
      end

      # B. Real-game Finale of Revelation (X = 10): shuffles graveyard into library then draws
      # the formerly Vizier-visible top card in the same transition -> previous_object_id is nil.
      {sf0, flabels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" =>
                [%{"viz" => "Vizier of the Menagerie"}] ++
                  Enum.map(1..12, fn i -> %{"i#{i}" => "Island"} end),
              "hand" => [%{"finale" => "Finale of Revelation"}],
              "graveyard" => [%{"gy_card" => "Forest"}],
              "library" =>
                [%{"top_bear" => "Grizzly Bears"}] ++
                  Enum.map(1..8, fn i -> %{"p#{i}" => "Plains"} end),
              "filler" => 0
            },
            "bob" => %{}
          },
          store
        )

      finale_top_oid = obj_id(sf0, flabels, "top_bear")

      assert Projection.for_player(sf0, :alice).players.alice.library.top.object_id ==
               finale_top_oid

      {:awaiting_input, :alice, %Prompt{id: x_id, kind: :choose_x}, sf1, _} =
        act!(sf0, :alice, {:cast_spell, obj_id(sf0, flabels, "finale")})

      {:awaiting_input, :alice, %Prompt{id: pay_id, kind: :pay_mana}, sf2, _} =
        act!(sf1, :alice, {:respond, x_id, 10})

      {:ok, sf3, _} = act!(sf2, :alice, {:respond, pay_id, :auto_pay})

      {sf_before, {:awaiting_input, :alice, %Prompt{kind: :choose_objects}, sf_after, finale_evs}} =
        pass_both!(sf3)

      drawn_bear_hand_oid = obj_id(sf_after, flabels, "top_bear")

      [alice_draw_mv] =
        finale_evs
        |> move_zones(sf_before, sf_after, :alice)
        |> Enum.filter(&(&1.reason == :draw and &1.new_object_id == drawn_bear_hand_oid))

      assert alice_draw_mv.from == {:library, :alice}
      assert alice_draw_mv.to == {:hand, :alice}
      assert alice_draw_mv.previous_object_id == nil
      assert alice_draw_mv.new_object_id == drawn_bear_hand_oid
    end

    test "Progenitus discard reveal-and-shuffle never exposes library OID in any event even with Vizier",
         %{store: store} do
      {st0, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"s1" => "Swamp"}, %{"s2" => "Swamp"}],
              "hand" => [%{"rat" => "Burglar Rat"}]
            },
            "bob" => %{
              "battlefield" => [%{"viz" => "Vizier of the Menagerie"}],
              "hand" => [%{"prog" => "Progenitus"}],
              "library" => [],
              "filler" => 0
            }
          },
          store
        )

      prog_hand_oid = obj_id(st0, labels, "prog")

      {:awaiting_input, :alice, %Prompt{id: p1, kind: :pay_mana}, st1, _} =
        act!(st0, :alice, {:cast_spell, obj_id(st0, labels, "rat")})

      {:ok, st2, _} = act!(st1, :alice, {:respond, p1, :auto_pay})
      {_s3, {:ok, st_etb, _}} = pass_both!(st2)
      # With only 1 card in hand, discard prompt may auto-discard or prompt; handle either.
      {st_before_disc, res} = pass_both!(st_etb)

      {st_disc_base, st_after, disc_evs} =
        case res do
          {:awaiting_input, :bob, %Prompt{id: disc_id, kind: :discard}, st_disc, _} ->
            {:ok, st_done, evs} = act!(st_disc, :bob, {:respond, disc_id, [prog_hand_oid]})
            {st_disc, st_done, evs}

          {:ok, st_done, evs} ->
            {st_before_disc, st_done, evs}
        end

      prog_lib_oid = obj_id(st_after, labels, "prog")
      refute prog_lib_oid == prog_hand_oid

      assert Projection.for_player(st_after, :bob).players.bob.library.top.object_id ==
               prog_lib_oid

      bob_filtered = Projection.filter_events(disc_evs, st_disc_base, st_after, :bob)
      refute contains_int?(bob_filtered, prog_lib_oid)

      [bob_shown] = Enum.filter(bob_filtered, &(&1.type == :cards_shown))
      assert bob_shown.cards == [%{object_id: prog_hand_oid, name: "Progenitus"}]

      [bob_disc] = Enum.filter(bob_filtered, &(&1.type == :discard_card))
      assert bob_disc.card == %{object_id: prog_hand_oid, name: "Progenitus"}

      [bob_mv] =
        Enum.filter(bob_filtered, &(&1.type == :move_zone and &1.to == {:library, :bob}))

      assert bob_mv.from == {:hand, :bob}
      assert bob_mv.previous_object_id == prog_hand_oid
      assert bob_mv.new_object_id == nil
      assert bob_mv.card == %{object_id: prog_hand_oid, name: "Progenitus"}

      for viewer <- [:alice, :spectator] do
        filtered = Projection.filter_events(disc_evs, st_disc_base, st_after, viewer)
        refute contains_int?(filtered, prog_lib_oid)

        [shown] = Enum.filter(filtered, &(&1.type == :cards_shown))
        assert shown.cards == [%{object_id: nil, name: "Progenitus"}]

        [disc] = Enum.filter(filtered, &(&1.type == :discard_card))
        assert disc.card == %{object_id: nil, name: "Progenitus"}

        [mv] = Enum.filter(filtered, &(&1.type == :move_zone and &1.to == {:library, :bob}))
        assert mv.from == {:hand, :bob}
        assert mv.previous_object_id == nil
        assert mv.new_object_id == nil
        assert mv.card == %{object_id: nil, name: "Progenitus"}
      end

      # Checks must also reject leaking the post-shuffle library OID in pre-shuffle :cards_shown.
      tampered_bob_shown =
        Enum.map(bob_filtered, fn
          %{type: :cards_shown} = ev ->
            %{ev | cards: [%{object_id: prog_lib_oid, name: "Progenitus"}]}

          ev ->
            ev
        end)

      assert {:fail, msg} =
               Checks.check_filtered_events_no_leak(
                 st_disc_base,
                 st_after,
                 disc_evs,
                 tampered_bob_shown,
                 :bob
               )

      assert msg =~ "event leak (L2)"
    end
  end

  # --- 8. Creature card returned from graveyard to battlefield ---

  describe "8. Creature card returned from graveyard to battlefield" do
    test "Zombify links graveyard -> battlefield for both players", %{store: store} do
      {st0, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"s1" => "Swamp"},
                %{"s2" => "Swamp"},
                %{"s3" => "Swamp"},
                %{"s4" => "Swamp"}
              ],
              "hand" => [%{"zombify" => "Zombify"}],
              "graveyard" => [%{"bears" => "Grizzly Bears"}]
            },
            "bob" => %{}
          },
          store
        )

      bears_gy_oid = obj_id(st0, labels, "bears")

      {_s1, _e1, st_cast, _e4} =
        cast_targeted_spell!(
          st0,
          :alice,
          obj_id(st0, labels, "zombify"),
          {:object, bears_gy_oid}
        )

      {st_before_res, {:ok, st_after_res, res_evs}} = pass_both!(st_cast)
      bears_bf_oid = obj_id(st_after_res, labels, "bears")

      for viewer <- [:alice, :bob, :spectator] do
        [mv] =
          res_evs
          |> move_zones(st_before_res, st_after_res, viewer)
          |> Enum.filter(&(&1.card.name == "Grizzly Bears"))

        assert mv.from == {:graveyard, :alice}
        assert mv.to == :battlefield
        assert mv.previous_object_id == bears_gy_oid
        assert mv.new_object_id == bears_bf_oid
      end
    end
  end

  # --- 9. Card exiled from the battlefield ---

  describe "9. Card exiled from the battlefield" do
    test "Banishing Light exiling and returning Bob's creature links battlefield -> exile and exile -> battlefield for both players",
         %{store: store} do
      {st0, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"p1" => "Plains"}, %{"p2" => "Plains"}, %{"p3" => "Plains"}],
              "hand" => [%{"light" => "Banishing Light"}]
            },
            "bob" => %{
              "battlefield" => [
                %{"bears" => "Grizzly Bears"},
                %{"bp1" => "Plains"},
                %{"bp2" => "Plains"}
              ],
              "hand" => [%{"disenchant" => "Disenchant"}]
            }
          },
          store
        )

      bears_bf_oid = obj_id(st0, labels, "bears")

      {:awaiting_input, :alice, %Prompt{id: p1, kind: :pay_mana}, st1, _} =
        act!(st0, :alice, {:cast_spell, obj_id(st0, labels, "light")})

      {:ok, st2, _} = act!(st1, :alice, {:respond, p1, :auto_pay})

      # Resolve Banishing Light -> ETB trigger asks Alice to target opponent nonland permanent
      {_s3, {:awaiting_input, :alice, %Prompt{id: t_id, kind: :choose_targets}, st_trig, _}} =
        pass_both!(st2)

      {:ok, st_stacked, _} = act!(st_trig, :alice, {:respond, t_id, [{:object, bears_bf_oid}]})
      trig_stack_oid = hd(Projection.omniscient(st_stacked).stack)

      # Resolve ETB trigger -> exiles bears and resolves stack ability
      {st_before_exile, {:ok, st_exiled, exile_evs}} = pass_both!(st_stacked)
      bears_exile_oid = obj_id(st_exiled, labels, "bears")
      light_bf_oid = obj_id(st_exiled, labels, "light")

      for viewer <- [:alice, :bob, :spectator] do
        filtered = Projection.filter_events(exile_evs, st_before_exile, st_exiled, viewer)

        [mv] =
          Enum.filter(filtered, &(&1.type == :move_zone and &1.card.name == "Grizzly Bears"))

        assert mv.from == :battlefield
        assert mv.to == :exile
        assert mv.previous_object_id == bears_bf_oid
        assert mv.new_object_id == bears_exile_oid

        [res_ab] = Enum.filter(filtered, &(&1.type == :resolve_ability))
        assert res_ab.stack_object_id == trig_stack_oid
      end

      # Bob destroys Banishing Light with Disenchant -> Grizzly Bears returns immediately
      # from :exile -> :battlefield (CR 610.3), linking bears_exile_oid -> bears_return_bf_oid.
      {:ok, st_bob_prio, _} = act!(st_exiled, :alice, :pass_priority)

      {_s4, _e4, st_dis_cast, _e5} =
        cast_targeted_spell!(
          st_bob_prio,
          :bob,
          obj_id(st_bob_prio, labels, "disenchant"),
          {:object, light_bf_oid}
        )

      {st_before_ret, {:ok, st_returned, ret_evs}} = pass_both!(st_dis_cast)
      bears_return_bf_oid = obj_id(st_returned, labels, "bears")
      light_gy_oid = obj_id(st_returned, labels, "light")

      for viewer <- [:alice, :bob, :spectator] do
        filtered = Projection.filter_events(ret_evs, st_before_ret, st_returned, viewer)

        [ret_mv] =
          Enum.filter(filtered, &(&1.type == :move_zone and &1.card.name == "Grizzly Bears"))

        assert ret_mv.from == :exile
        assert ret_mv.to == :battlefield
        assert ret_mv.previous_object_id == bears_exile_oid
        assert ret_mv.new_object_id == bears_return_bf_oid
        assert ret_mv.card == %{object_id: bears_return_bf_oid, name: "Grizzly Bears"}

        [light_mv] =
          Enum.filter(filtered, &(&1.type == :move_zone and &1.card.name == "Banishing Light"))

        assert light_mv.from == :battlefield
        assert light_mv.to == {:graveyard, :alice}
        assert light_mv.previous_object_id == light_bf_oid
        assert light_mv.new_object_id == light_gy_oid
      end
    end
  end

  # --- 10. Token dying and token bounced (CR 111.7, 704.5d) ---

  describe "10. Token dying and leaving the battlefield" do
    test "token dying to damage gives previous_object_id and nil new_object_id (no ghost ID)",
         %{store: store, tidx: tidx} do
      {st0, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"m1" => "Mountain"}],
              "hand" => [%{"burst" => "Burst Lightning"}]
            },
            "bob" => %{
              "battlefield" => [
                %{"cat" => %{"token_of" => "Cat Collector", "token_name" => "Cat"}}
              ]
            }
          },
          store,
          tidx
        )

      token_bf_oid = obj_id(st0, labels, "cat")

      {_s1, _e1, st_cast, _e4} =
        cast_targeted_spell!(
          st0,
          :alice,
          obj_id(st0, labels, "burst"),
          {:object, token_bf_oid}
        )

      {st_before_res, {:ok, st_after_res, res_evs}} = pass_both!(st_cast)
      # Token ceased to exist in SBA 704.5d
      refute Map.has_key?(Projection.omniscient(st_after_res).entity_to_object, labels["cat"])

      for viewer <- [:alice, :bob, :spectator] do
        filtered = Projection.filter_events(res_evs, st_before_res, st_after_res, viewer)

        [mv] = Enum.filter(filtered, &(&1.type == :move_zone and &1.card.name == "Cat Token"))
        assert mv.from == :battlefield
        assert mv.to == {:graveyard, :bob}
        assert mv.previous_object_id == token_bf_oid
        assert mv.new_object_id == nil
        assert mv.card == %{object_id: token_bf_oid, name: "Cat Token"}

        [dest_ev] = Enum.filter(filtered, &(&1.type == :destroy_permanent))
        assert dest_ev.card == %{object_id: token_bf_oid, name: "Cat Token"}
      end
    end

    test "token bounced to hand gives previous_object_id and nil new_object_id for both players",
         %{store: store, tidx: tidx} do
      {st0, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"i1" => "Island"}],
              "hand" => [%{"unsummon" => "Unsummon"}]
            },
            "bob" => %{
              "battlefield" => [
                %{"cat" => %{"token_of" => "Cat Collector", "token_name" => "Cat"}}
              ]
            }
          },
          store,
          tidx
        )

      token_bf_oid = obj_id(st0, labels, "cat")

      {_s1, _e1, st_cast, _e4} =
        cast_targeted_spell!(
          st0,
          :alice,
          obj_id(st0, labels, "unsummon"),
          {:object, token_bf_oid}
        )

      {st_before_res, {:ok, st_after_res, res_evs}} = pass_both!(st_cast)

      for viewer <- [:alice, :bob, :spectator] do
        [mv] =
          res_evs
          |> move_zones(st_before_res, st_after_res, viewer)
          |> Enum.filter(&(&1.card.name == "Cat Token"))

        assert mv.from == :battlefield
        assert mv.to == {:hand, :bob}
        assert mv.previous_object_id == token_bf_oid
        assert mv.new_object_id == nil
        assert mv.card == %{object_id: token_bf_oid, name: "Cat Token"}
      end
    end
  end

  # --- 11. Spell copy resolving and spell copy countered (CR 707.10a) ---

  describe "11. Spell copy resolving or leaving the stack" do
    test "Teach by Example copy of Burst Lightning resolving emits :move_zone with new_object_id: nil",
         %{store: store} do
      {st0, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"m1" => "Mountain"},
                %{"m2" => "Mountain"},
                %{"m3" => "Mountain"}
              ],
              "hand" => [%{"teach" => "Teach by Example"}, %{"burst" => "Burst Lightning"}]
            },
            "bob" => %{}
          },
          store
        )

      # Cast and resolve Teach by Example
      {:awaiting_input, :alice, %Prompt{id: h_id, kind: :choose_hybrid}, st_h, _} =
        act!(st0, :alice, {:cast_spell, obj_id(st0, labels, "teach")})

      {:awaiting_input, :alice, %Prompt{id: tp_id, kind: :pay_mana}, st_tp, _} =
        act!(st_h, :alice, {:respond, h_id, %{R: 2}})

      {:ok, st_teach, _} = act!(st_tp, :alice, {:respond, tp_id, :auto_pay})
      {_s1, {:ok, st_after_teach, _}} = pass_both!(st_teach)

      # Cast Burst Lightning targeting Bob -> Teach by Example delayed trigger goes on stack
      {_s2, _e2, st_burst, _e3} =
        cast_targeted_spell!(
          st_after_teach,
          :alice,
          obj_id(st_after_teach, labels, "burst"),
          {:player, :bob}
        )

      # Resolve delayed trigger -> :choose_new_targets prompt for copy
      {_s3, {:awaiting_input, :alice, %Prompt{id: nt_id, kind: :choose_new_targets}, st_nt, _}} =
        pass_both!(st_burst)

      {:ok, st_copy_on_stack, _} = act!(st_nt, :alice, {:respond, nt_id, :keep})
      copy_oid = hd(Projection.omniscient(st_copy_on_stack).stack)

      # Resolve the spell copy -> moves stack -> graveyard and ceases in SBA 704.5e
      {st_before_res, {:ok, st_after_copy, copy_evs}} = pass_both!(st_copy_on_stack)

      for viewer <- [:alice, :bob, :spectator] do
        filtered = Projection.filter_events(copy_evs, st_before_res, st_after_copy, viewer)

        [mv] = Enum.filter(filtered, &(&1.type == :move_zone))
        assert mv.from == :stack
        assert mv.to == {:graveyard, :alice}
        assert mv.previous_object_id == copy_oid
        assert mv.new_object_id == nil
        assert mv.card == %{object_id: copy_oid, name: "Burst Lightning"}

        [res_ev] = Enum.filter(filtered, &(&1.type == :resolve_spell))
        assert res_ev.card == %{object_id: copy_oid, name: "Burst Lightning"}
      end
    end

    test "Negate countering a spell copy emits :counter_stack_object with stack_object_id and no :move_zone for the copy",
         %{store: store} do
      {st0, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"m1" => "Mountain"},
                %{"m2" => "Mountain"},
                %{"m3" => "Mountain"}
              ],
              "hand" => [%{"teach" => "Teach by Example"}, %{"burst" => "Burst Lightning"}]
            },
            "bob" => %{
              "battlefield" => [%{"i1" => "Island"}, %{"i2" => "Island"}],
              "hand" => [%{"negate" => "Negate"}]
            }
          },
          store
        )

      {:awaiting_input, :alice, %Prompt{id: h_id, kind: :choose_hybrid}, st_h, _} =
        act!(st0, :alice, {:cast_spell, obj_id(st0, labels, "teach")})

      {:awaiting_input, :alice, %Prompt{id: tp_id, kind: :pay_mana}, st_tp, _} =
        act!(st_h, :alice, {:respond, h_id, %{R: 2}})

      {:ok, st_teach, _} = act!(st_tp, :alice, {:respond, tp_id, :auto_pay})
      {_s1, {:ok, st_after_teach, _}} = pass_both!(st_teach)

      {_s2, _e2, st_burst, _e3} =
        cast_targeted_spell!(
          st_after_teach,
          :alice,
          obj_id(st_after_teach, labels, "burst"),
          {:player, :bob}
        )

      {_s3, {:awaiting_input, :alice, %Prompt{id: nt_id, kind: :choose_new_targets}, st_nt, _}} =
        pass_both!(st_burst)

      {:ok, st_copy, _} = act!(st_nt, :alice, {:respond, nt_id, :keep})
      copy_oid = hd(Projection.omniscient(st_copy).stack)

      # Alice passes; Bob casts Negate targeting the spell copy.
      {:ok, st_bob_prio, _} = act!(st_copy, :alice, :pass_priority)

      {_s4, _e4, st_negate, _e5} =
        cast_targeted_spell!(
          st_bob_prio,
          :bob,
          obj_id(st_bob_prio, labels, "negate"),
          {:object, copy_oid}
        )

      {st_before_counter, {:ok, st_after_counter, counter_evs}} = pass_both!(st_negate)

      for viewer <- [:alice, :bob, :spectator] do
        filtered =
          Projection.filter_events(counter_evs, st_before_counter, st_after_counter, viewer)

        # No :move_zone has previous_object_id == copy_oid (copy ceased directly from :stack).
        refute Enum.any?(
                 filtered,
                 &(&1.type == :move_zone and &1.previous_object_id == copy_oid)
               )

        [counter_ev] = Enum.filter(filtered, &(&1.type == :counter_stack_object))
        assert counter_ev.stack_object_id == copy_oid
        assert counter_ev.card == %{object_id: copy_oid, name: "Burst Lightning"}
      end
    end
  end

  # --- 12. Check 3 (L2b + L5 + stack_object_id) negative tests ---

  describe "12. Check 3 (L2b, L5, and stack_object_id) negative checks" do
    test "L2b rejects swapped prev/new IDs, hidden prev/new IDs, ghost ceased IDs, and non-MoveZone new_object_id",
         %{store: store, tidx: tidx} do
      # A. Swapped previous_object_id / new_object_id on visible-to-visible battlefield -> graveyard
      {st0, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"m1" => "Mountain"}],
              "hand" => [%{"burst" => "Burst Lightning"}]
            },
            "bob" => %{"battlefield" => [%{"bears" => "Grizzly Bears"}]}
          },
          store
        )

      bears_bf = obj_id(st0, labels, "bears")

      {_s1, _e1, st_cast, _e4} =
        cast_targeted_spell!(st0, :alice, obj_id(st0, labels, "burst"), {:object, bears_bf})

      {st_before, {:ok, st_after, res_evs}} = pass_both!(st_cast)
      good = Projection.filter_events(res_evs, st_before, st_after, :alice)

      assert :ok ==
               Checks.check_filtered_events_no_leak(st_before, st_after, res_evs, good, :alice)

      # Swap prev and new on bears :move_zone -> fails L2b
      swapped =
        Enum.map(good, fn
          %{type: :move_zone, previous_object_id: ^bears_bf, new_object_id: gy} = ev ->
            %{ev | previous_object_id: gy, new_object_id: bears_bf}

          ev ->
            ev
        end)

      assert {:fail, msg_swap} =
               Checks.check_filtered_events_no_leak(st_before, st_after, res_evs, swapped, :alice)

      assert msg_swap =~ "event leak (L2b)"

      # Missing :previous_object_id -> fails L5
      missing_prev =
        Enum.map(good, fn
          %{type: :move_zone, previous_object_id: ^bears_bf} = ev ->
            Map.delete(ev, :previous_object_id)

          ev ->
            ev
        end)

      assert {:fail, msg_miss} =
               Checks.check_filtered_events_no_leak(
                 st_before,
                 st_after,
                 res_evs,
                 missing_prev,
                 :alice
               )

      assert msg_miss =~ "event link check (L5)"

      # Nil previous_object_id on visible-to-visible move -> fails L5
      nil_prev =
        Enum.map(good, fn
          %{type: :move_zone, previous_object_id: ^bears_bf} = ev ->
            %{ev | previous_object_id: nil}

          ev ->
            ev
        end)

      assert {:fail, msg_nil} =
               Checks.check_filtered_events_no_leak(
                 st_before,
                 st_after,
                 res_evs,
                 nil_prev,
                 :alice
               )

      assert msg_nil =~ "event link check (L5)"

      # Non-MoveZone event carrying :new_object_id -> fails L2b
      stray_new =
        Enum.map(good, fn
          %{type: :destroy_permanent} = ev -> Map.put(ev, :new_object_id, bears_bf)
          ev -> ev
        end)

      assert {:fail, msg_stray} =
               Checks.check_filtered_events_no_leak(
                 st_before,
                 st_after,
                 res_evs,
                 stray_new,
                 :alice
               )

      assert msg_stray =~ "event leak (L2b)"

      # B. Ghost ceased token new_object_id -> fails L2b
      {st_t0, t_labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"m1" => "Mountain"}],
              "hand" => [%{"burst" => "Burst Lightning"}]
            },
            "bob" => %{
              "battlefield" => [
                %{"cat" => %{"token_of" => "Cat Collector", "token_name" => "Cat"}}
              ]
            }
          },
          store,
          tidx
        )

      token_oid = obj_id(st_t0, t_labels, "cat")

      {_st1, _te1, st_tcast, _te4} =
        cast_targeted_spell!(
          st_t0,
          :alice,
          obj_id(st_t0, t_labels, "burst"),
          {:object, token_oid}
        )

      {st_tbefore, {:ok, st_tafter, t_evs}} = pass_both!(st_tcast)

      ghost_oid =
        Enum.find_value(t_evs, fn
          %Preme.Events.MoveZone{object_id: ^token_oid, new_object_id: noid} -> noid
          _ -> nil
        end)

      assert is_integer(ghost_oid)
      good_t = Projection.filter_events(t_evs, st_tbefore, st_tafter, :bob)

      tampered_ghost =
        Enum.map(good_t, fn
          %{type: :move_zone, previous_object_id: ^token_oid} = ev ->
            %{ev | new_object_id: ghost_oid}

          ev ->
            ev
        end)

      assert {:fail, msg_ghost} =
               Checks.check_filtered_events_no_leak(
                 st_tbefore,
                 st_tafter,
                 t_evs,
                 tampered_ghost,
                 :bob
               )

      assert msg_ghost =~ "event leak (L2b)"
    end

    test "L2b rejects hidden previous_object_id on opponent cast and hidden new_object_id on bounce",
         %{store: store} do
      # Opponent cast from hand: Bob cannot see Alice's hand OID
      {st0, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"f1" => "Forest"}, %{"f2" => "Forest"}],
              "hand" => [%{"bears" => "Grizzly Bears"}]
            },
            "bob" => %{}
          },
          store
        )

      hand_oid = obj_id(st0, labels, "bears")

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, st1, cast_evs} =
        act!(st0, :alice, {:cast_spell, hand_oid})

      bob_good = Projection.filter_events(cast_evs, st0, st1, :bob)

      bob_bad_prev =
        Enum.map(bob_good, fn
          %{type: :move_zone} = ev -> %{ev | previous_object_id: hand_oid}
          ev -> ev
        end)

      assert {:fail, msg_prev} =
               Checks.check_filtered_events_no_leak(st0, st1, cast_evs, bob_bad_prev, :bob)

      assert msg_prev =~ "event leak (L2b)"

      # Bounce to Bob's hand: Alice cannot see Bob's hand OID
      {sb0, blabels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"i1" => "Island"}],
              "hand" => [%{"unsummon" => "Unsummon"}]
            },
            "bob" => %{"battlefield" => [%{"bears" => "Grizzly Bears"}]}
          },
          store
        )

      bf_oid = obj_id(sb0, blabels, "bears")

      {_s1, _e1, sb_cast, _e4} =
        cast_targeted_spell!(sb0, :alice, obj_id(sb0, blabels, "unsummon"), {:object, bf_oid})

      {sb_before, {:ok, sb_after, bounce_evs}} = pass_both!(sb_cast)
      bob_hand_oid = obj_id(sb_after, blabels, "bears")
      alice_good = Projection.filter_events(bounce_evs, sb_before, sb_after, :alice)

      alice_bad_new =
        Enum.map(alice_good, fn
          %{type: :move_zone, previous_object_id: ^bf_oid} = ev ->
            %{ev | new_object_id: bob_hand_oid}

          ev ->
            ev
        end)

      assert {:fail, msg_new} =
               Checks.check_filtered_events_no_leak(
                 sb_before,
                 sb_after,
                 bounce_evs,
                 alice_bad_new,
                 :alice
               )

      assert msg_new =~ "event leak (L2b)"
    end

    test "Check 4 rejects missing or wrong stack_object_id on :resolve_ability and :counter_stack_object",
         %{store: store} do
      {st0, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"f1" => "Forest"}, %{"f2" => "Forest"}],
              "hand" => [%{"bears" => "Grizzly Bears"}]
            },
            "bob" => %{
              "battlefield" => [%{"i1" => "Island"}, %{"i2" => "Island"}],
              "hand" => [%{"scatter" => "Essence Scatter"}]
            }
          },
          store
        )

      {:awaiting_input, :alice, %Prompt{id: p1, kind: :pay_mana}, st1, _} =
        act!(st0, :alice, {:cast_spell, obj_id(st0, labels, "bears")})

      {:ok, st2, _} = act!(st1, :alice, {:respond, p1, :auto_pay})
      bears_stack_oid = obj_id(st2, labels, "bears")
      {:ok, st3, _} = act!(st2, :alice, :pass_priority)

      {_s4, _e4, st_cast, _e5} =
        cast_targeted_spell!(
          st3,
          :bob,
          obj_id(st3, labels, "scatter"),
          {:object, bears_stack_oid}
        )

      {st_before, {:ok, st_after, res_evs}} = pass_both!(st_cast)
      good = filter_all(res_evs, st_before, st_after)[:alice]

      bad_counter =
        Enum.map(good, fn
          %{type: :counter_stack_object} = ev -> Map.delete(ev, :stack_object_id)
          ev -> ev
        end)

      assert {:fail, msg_c} =
               Checks.check_filtered_events_no_leak(
                 st_before,
                 st_after,
                 res_evs,
                 bad_counter,
                 :alice
               )

      assert msg_c =~ "stack_object_id check (4)"

      # Also verify Check 4 rejects missing stack_object_id on :resolve_ability
      {sb0, blabels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"p1" => "Plains"}, %{"p2" => "Plains"}, %{"p3" => "Plains"}],
              "hand" => [%{"light" => "Banishing Light"}]
            },
            "bob" => %{"battlefield" => [%{"bears" => "Grizzly Bears"}]}
          },
          store
        )

      bears_oid = obj_id(sb0, blabels, "bears")

      {:awaiting_input, :alice, %Prompt{id: lp, kind: :pay_mana}, sb1, _} =
        act!(sb0, :alice, {:cast_spell, obj_id(sb0, blabels, "light")})

      {:ok, sb2, _} = act!(sb1, :alice, {:respond, lp, :auto_pay})

      {_sb3, {:awaiting_input, :alice, %Prompt{id: lt, kind: :choose_targets}, sb_trig, _}} =
        pass_both!(sb2)

      {:ok, sb_stacked, _} = act!(sb_trig, :alice, {:respond, lt, [{:object, bears_oid}]})
      {sb_before, {:ok, sb_after, ab_evs}} = pass_both!(sb_stacked)
      ab_good = Projection.filter_events(ab_evs, sb_before, sb_after, :bob)

      bad_resolve =
        Enum.map(ab_good, fn
          %{type: :resolve_ability} = ev -> Map.delete(ev, :stack_object_id)
          ev -> ev
        end)

      assert {:fail, msg_r} =
               Checks.check_filtered_events_no_leak(
                 sb_before,
                 sb_after,
                 ab_evs,
                 bad_resolve,
                 :bob
               )

      assert msg_r =~ "stack_object_id check (4)"
    end

    test "Check 4 and L2 reject ResolveAbility and CounterStackObject whose raw object_id is absent from prev_allowed_oids",
         %{store: store} do
      {st0, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{},
            "bob" => %{
              "hand" => [%{"secret" => "Grizzly Bears"}]
            }
          },
          store
        )

      unauth_oid = obj_id(st0, labels, "secret")

      raw_resolve = [
        %Events.ResolveAbility{
          object_id: unauth_oid,
          player_id: :bob,
          ability_id: :ab1,
          line: 1,
          fizzled?: false
        }
      ]

      # Projection.filter_events must not treat ResolveAbility as an object-creation event:
      # Alice must not see Bob's hidden OID in card.object_id or stack_object_id.
      [alice_res_ev] = Projection.filter_events(raw_resolve, st0, st0, :alice)
      assert alice_res_ev.stack_object_id == nil
      refute contains_int?(alice_res_ev, unauth_oid)

      # Check 4 must fail loudly (not accept nil == nil) when raw stack object_id is absent from prev_allowed_oids.
      assert {:fail, msg_res_nil} =
               Checks.check_filtered_events_no_leak(st0, st0, raw_resolve, [alice_res_ev], :alice)

      assert msg_res_nil =~ "stack_object_id check (4)"

      # And L2 must reject card.object_id carrying unauth_oid on :resolve_ability.
      tampered_resolve = [
        %{alice_res_ev | card: %{object_id: unauth_oid, name: "Grizzly Bears"}}
      ]

      assert {:fail, msg_res_l2} =
               Checks.check_filtered_events_no_leak(
                 st0,
                 st0,
                 raw_resolve,
                 tampered_resolve,
                 :alice
               )

      assert msg_res_l2 =~ "event leak (L2)"

      # Same Check 4 guard on :counter_stack_object when raw object_id is not in prev_allowed_oids.
      raw_counter = [%Events.CounterStackObject{object_id: unauth_oid}]
      [alice_cnt_ev] = Projection.filter_events(raw_counter, st0, st0, :alice)
      assert alice_cnt_ev.stack_object_id == nil

      assert {:fail, msg_cnt_nil} =
               Checks.check_filtered_events_no_leak(st0, st0, raw_counter, [alice_cnt_ev], :alice)

      assert msg_cnt_nil =~ "stack_object_id check (4)"
    end

    test "F6: L5 rejects wrong-but-authorized previous_object_id and Check 4 rejects wrong-but-authorized stack_object_id",
         %{store: store} do
      # A. Two Grizzly Bears on battlefield: substituting bears_b for bears_a passes L2b
      #    (bears_b is in prev_allowed_oids) and MUST fail L5.
      {st0, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"m1" => "Mountain"}],
              "hand" => [%{"burst" => "Burst Lightning"}]
            },
            "bob" => %{
              "battlefield" => [
                %{"bears_a" => "Grizzly Bears"},
                %{"bears_b" => "Grizzly Bears"}
              ]
            }
          },
          store
        )

      bears_a = obj_id(st0, labels, "bears_a")
      bears_b = obj_id(st0, labels, "bears_b")

      {_s1, _e1, st_cast, _e4} =
        cast_targeted_spell!(st0, :alice, obj_id(st0, labels, "burst"), {:object, bears_a})

      {st_before, {:ok, st_after, res_evs}} = pass_both!(st_cast)
      good = Projection.filter_events(res_evs, st_before, st_after, :alice)

      wrong_auth_prev =
        Enum.map(good, fn
          %{type: :move_zone, previous_object_id: ^bears_a} = ev ->
            %{ev | previous_object_id: bears_b}

          ev ->
            ev
        end)

      assert {:fail, msg_l5} =
               Checks.check_filtered_events_no_leak(
                 st_before,
                 st_after,
                 res_evs,
                 wrong_auth_prev,
                 :alice
               )

      assert msg_l5 =~ "event link check (L5)"

      # B. Wrong-but-authorized stack_object_id on :counter_stack_object (substitute scatter_oid
      #    for bears_stack_oid; both are in prev_allowed_oids) -> fails Check 4.
      {sc0, slabels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"f1" => "Forest"}, %{"f2" => "Forest"}],
              "hand" => [%{"bears" => "Grizzly Bears"}]
            },
            "bob" => %{
              "battlefield" => [%{"i1" => "Island"}, %{"i2" => "Island"}],
              "hand" => [%{"scatter" => "Essence Scatter"}]
            }
          },
          store
        )

      {:awaiting_input, :alice, %Prompt{id: p1, kind: :pay_mana}, sc1, _} =
        act!(sc0, :alice, {:cast_spell, obj_id(sc0, slabels, "bears")})

      {:ok, sc2, _} = act!(sc1, :alice, {:respond, p1, :auto_pay})
      bears_stack_oid = obj_id(sc2, slabels, "bears")
      {:ok, sc3, _} = act!(sc2, :alice, :pass_priority)

      {_s4, _e4, sc_cast, _e5} =
        cast_targeted_spell!(
          sc3,
          :bob,
          obj_id(sc3, slabels, "scatter"),
          {:object, bears_stack_oid}
        )

      scatter_stack_oid = obj_id(sc_cast, slabels, "scatter")
      assert scatter_stack_oid != bears_stack_oid
      {sc_before, {:ok, sc_after, cnt_evs}} = pass_both!(sc_cast)
      cnt_good = Projection.filter_events(cnt_evs, sc_before, sc_after, :alice)

      wrong_auth_counter =
        Enum.map(cnt_good, fn
          %{type: :counter_stack_object} = ev -> %{ev | stack_object_id: scatter_stack_oid}
          ev -> ev
        end)

      assert {:fail, msg_cnt_wrong} =
               Checks.check_filtered_events_no_leak(
                 sc_before,
                 sc_after,
                 cnt_evs,
                 wrong_auth_counter,
                 :alice
               )

      assert msg_cnt_wrong =~ "stack_object_id check (4)"

      # C. Wrong-but-authorized stack_object_id on :resolve_ability (substitute bears_oid from
      #    battlefield, which is in prev_allowed_oids) -> fails Check 4.
      {sb0, blabels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"p1" => "Plains"}, %{"p2" => "Plains"}, %{"p3" => "Plains"}],
              "hand" => [%{"light" => "Banishing Light"}]
            },
            "bob" => %{"battlefield" => [%{"bears" => "Grizzly Bears"}]}
          },
          store
        )

      bears_oid = obj_id(sb0, blabels, "bears")

      {:awaiting_input, :alice, %Prompt{id: lp, kind: :pay_mana}, sb1, _} =
        act!(sb0, :alice, {:cast_spell, obj_id(sb0, blabels, "light")})

      {:ok, sb2, _} = act!(sb1, :alice, {:respond, lp, :auto_pay})

      {_sb3, {:awaiting_input, :alice, %Prompt{id: lt, kind: :choose_targets}, sb_trig, _}} =
        pass_both!(sb2)

      {:ok, sb_stacked, _} = act!(sb_trig, :alice, {:respond, lt, [{:object, bears_oid}]})
      {sb_before, {:ok, sb_after, ab_evs}} = pass_both!(sb_stacked)
      ab_good = Projection.filter_events(ab_evs, sb_before, sb_after, :bob)

      wrong_auth_resolve =
        Enum.map(ab_good, fn
          %{type: :resolve_ability} = ev -> %{ev | stack_object_id: bears_oid}
          ev -> ev
        end)

      assert {:fail, msg_res_wrong} =
               Checks.check_filtered_events_no_leak(
                 sb_before,
                 sb_after,
                 ab_evs,
                 wrong_auth_resolve,
                 :bob
               )

      assert msg_res_wrong =~ "stack_object_id check (4)"
    end
  end

  # --- 13. Batch I Audit Fixes (F1–F4 and F6) ---

  describe "13. Batch I audit fixes (F1–F4 and F6)" do
    test "F1: Check 3 does not admit hidden OIDs from unredacted prompt metadata fields", %{
      store: store
    } do
      {st0, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{},
            "bob" => %{"hand" => [%{"secret" => "Serra Angel"}]}
          },
          store
        )

      secret_oid = obj_id(st0, labels, "secret")
      noop_cont = {__MODULE__, :noop, %{}}

      prompt_cases = [
        %Prompt{
          id: 1,
          player_id: :alice,
          kind: :order_triggers,
          message: "Order triggers.",
          options: %{triggers: [%{index: 0, source_object_id: secret_oid, line: 1}]},
          continuation: noop_cont
        },
        %Prompt{
          id: 2,
          player_id: :alice,
          kind: :choose_replacement,
          message: "Choose replacement.",
          options: %{
            candidates: [%{index: 0, source_object_id: secret_oid}],
            event: %{kind: :move_zone, object_id: secret_oid}
          },
          continuation: noop_cont
        },
        %Prompt{
          id: 3,
          player_id: :alice,
          kind: :choose_targets,
          message: "Choose targets.",
          options: %{
            source_object_id: secret_oid,
            from_object_id: secret_oid,
            legal_targets: [],
            min_targets: 0,
            max_targets: 0
          },
          continuation: noop_cont
        },
        %Prompt{
          id: 4,
          player_id: :alice,
          kind: :choose_cast_plan,
          message: "Choose plan.",
          options: %{plans: [%{index: 0, permission_source: %{object_id: secret_oid}}]},
          continuation: noop_cont
        },
        %Prompt{
          id: 5,
          player_id: :alice,
          kind: :choose_play_permission,
          message: "Choose permission.",
          options: %{permissions: [%{index: 0, source_object_id: secret_oid}]},
          continuation: noop_cont
        }
      ]

      for prompt <- prompt_cases do
        before_st = %{st0 | pending_prompt: prompt}

        {after_st, evs} =
          EventPipeline.apply_event(before_st, %Events.MoveZone{
            object_id: secret_oid,
            to: {:graveyard, :bob},
            controller_id: :bob,
            reason: :discard
          })

        after_st = %{after_st | pending_prompt: nil}
        gy_oid = obj_id(after_st, labels, "secret")

        # Clean projection emits previous_object_id: nil; Check 3 L5 must agree (previously failed).
        clean = Projection.filter_events(evs, before_st, after_st, :alice)
        [mz] = Enum.filter(clean, &(&1.type == :move_zone))
        assert mz.previous_object_id == nil
        assert mz.new_object_id == gy_oid

        assert :ok ==
                 Checks.check_filtered_events_no_leak(before_st, after_st, evs, clean, :alice)

        # Leaking secret_oid via previous_object_id must fail L2b (previously silently passed!).
        leaked_prev =
          Enum.map(clean, fn
            %{type: :move_zone} = ev -> %{ev | previous_object_id: secret_oid}
            ev -> ev
          end)

        assert {:fail, msg_prev} =
                 Checks.check_filtered_events_no_leak(
                   before_st,
                   after_st,
                   evs,
                   leaked_prev,
                   :alice
                 )

        assert msg_prev =~ "event leak (L2b)"

        # Leaking secret_oid via card.object_id must fail L2 (previously silently passed!).
        leaked_card =
          Enum.map(clean, fn
            %{type: :move_zone} = ev ->
              %{ev | card: %{object_id: secret_oid, name: "Serra Angel"}}

            ev ->
              ev
          end)

        assert {:fail, msg_card} =
                 Checks.check_filtered_events_no_leak(
                   before_st,
                   after_st,
                   evs,
                   leaked_card,
                   :alice
                 )

        assert msg_card =~ "event leak (L2)"
      end
    end

    test "F2: Check 1 and Check 3 reject library OIDs revealed only by stack ability or frozen under CR 401.5",
         %{store: store} do
      # Part A: Activated ability from a library sets visible_to == turn_order on the library card
      # (CR 701.20a), but Projection.for_player never exposes that library card's object_id.
      {st0, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{"library" => [%{"lib_card" => "Serra Angel"}]},
            "bob" => %{}
          },
          store
        )

      lib_oid = obj_id(st0, labels, "lib_card")
      lib_eid = Map.fetch!(labels, "lib_card")

      {st1, _put_evs} =
        EventPipeline.apply_event(st0, %Events.PutAbilityOnStack{
          player_id: :alice,
          source_object_id: lib_oid,
          source_entity_id: lib_eid,
          ability_id: {:line, 1},
          line: 1,
          stack_data: %{
            kind: :ability,
            source_object_id: lib_oid,
            source_entity_id: lib_eid,
            source_zone: {:library, :alice},
            source_revealed?: true,
            source_name: "Serra Angel",
            controller_id: :alice,
            targets: %{},
            target_specs: []
          }
        })

      omni1 = Projection.omniscient(st1)
      rules1 = Characteristics.rule_effects(st1)
      assert omni1.objects[lib_oid].visible_to == [:alice, :bob]

      for viewer <- [:alice, :bob, :spectator] do
        proj = Projection.for_player(st1, viewer)
        refute Map.has_key?(proj.players.alice.library, :top)
        assert hd(proj.stack).stack_info.source.object_id == nil
        assert hd(proj.stack).stack_info.source.name == "Serra Angel"
        assert :ok == Checks.check_viewer_projection(omni1, proj, viewer, rules1)

        # Check 1 must reject leaking lib_oid in stack_info.source.object_id (previously passed!).
        leaked_proj =
          update_in(proj, [:stack, Access.at(0), :stack_info, :source, :object_id], fn _ ->
            lib_oid
          end)

        assert {:fail, msg_c1} =
                 Checks.check_viewer_projection(omni1, leaked_proj, viewer, rules1)

        assert msg_c1 =~ "non-live or hidden object_id"
      end

      # Move lib_oid out of library: Projection.Events emits previous_object_id: nil.
      {st2, move_evs} =
        EventPipeline.apply_event(st1, %Events.MoveZone{
          object_id: lib_oid,
          to: {:graveyard, :alice},
          controller_id: :alice,
          reason: :mill
        })

      gy_oid = obj_id(st2, labels, "lib_card")

      for viewer <- [:alice, :bob, :spectator] do
        clean = Projection.filter_events(move_evs, st1, st2, viewer)
        [mz] = Enum.filter(clean, &(&1.type == :move_zone))
        assert mz.previous_object_id == nil
        assert mz.new_object_id == gy_oid
        assert :ok == Checks.check_filtered_events_no_leak(st1, st2, move_evs, clean, viewer)

        # Leaking lib_oid as previous_object_id must fail L2b (previously silently passed!).
        leaked_prev =
          Enum.map(clean, fn
            %{type: :move_zone} = ev -> %{ev | previous_object_id: lib_oid}
            ev -> ev
          end)

        assert {:fail, msg_l2b} =
                 Checks.check_filtered_events_no_leak(st1, st2, move_evs, leaked_prev, viewer)

        assert msg_l2b =~ "event leak (L2b)"
      end

      # Part B (CR 401.5): Casting the top card with Vizier of the Menagerie freezes the library
      # top; the newly exposed second card must NOT be admitted by Check 1 or Check 3.
      {sv0, vlabels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"vizier" => "Vizier of the Menagerie"},
                %{"f1" => "Forest"},
                %{"f2" => "Forest"}
              ],
              "library" => [
                %{"top_bear" => "Grizzly Bears"},
                %{"second_angel" => "Serra Angel"}
              ]
            },
            "bob" => %{}
          },
          store
        )

      vizier_oid = obj_id(sv0, vlabels, "vizier")
      top_bear_oid = obj_id(sv0, vlabels, "top_bear")
      second_oid = obj_id(sv0, vlabels, "second_angel")

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, sv_frozen, _cast_evs} =
        act!(sv0, :alice, {:cast_spell, top_bear_oid, %{using: :normal, with: vizier_oid}})

      omni_f = Projection.omniscient(sv_frozen)
      rules_f = Characteristics.rule_effects(sv_frozen)
      proj_f = Projection.for_player(sv_frozen, :alice)
      refute Map.has_key?(proj_f.players.alice.library, :top)
      assert :ok == Checks.check_viewer_projection(omni_f, proj_f, :alice, rules_f)

      # Check 1 must reject library.top exposing the frozen second card.
      leaked_top =
        put_in(proj_f, [:players, :alice, :library, :top], %{
          object_id: second_oid,
          name: "Serra Angel"
        })

      assert {:fail, msg_frozen_top} =
               Checks.check_viewer_projection(omni_f, leaked_top, :alice, rules_f)

      assert msg_frozen_top =~ "CR 401.2 library.top leak"

      # Check 3 must reject previous_object_id exposing the frozen second card if moved.
      {sv_after_mill, mill_evs} =
        EventPipeline.apply_event(sv_frozen, %Events.MoveZone{
          object_id: second_oid,
          to: {:graveyard, :alice},
          controller_id: :alice,
          reason: :mill
        })

      clean_mill = Projection.filter_events(mill_evs, sv_frozen, sv_after_mill, :alice)
      [mz_f] = Enum.filter(clean_mill, &(&1.type == :move_zone))
      assert mz_f.previous_object_id == nil

      assert :ok ==
               Checks.check_filtered_events_no_leak(
                 sv_frozen,
                 sv_after_mill,
                 mill_evs,
                 clean_mill,
                 :alice
               )

      leaked_mill =
        Enum.map(clean_mill, fn
          %{type: :move_zone} = ev -> %{ev | previous_object_id: second_oid}
          ev -> ev
        end)

      assert {:fail, msg_frozen_l2b} =
               Checks.check_filtered_events_no_leak(
                 sv_frozen,
                 sv_after_mill,
                 mill_evs,
                 leaked_mill,
                 :alice
               )

      assert msg_frozen_l2b =~ "event leak (L2b)"
    end

    test "F3 & F6: 3-player CR 800.4a departure during zero-prompt cast emits no ghost stack OID and exiles stolen permanents",
         %{store: store} do
      {:ok, omni_def} = CardStore.fetch_by_name(store, "Omniscience")
      {:ok, bears_def} = CardStore.fetch_by_name(store, "Grizzly Bears")
      {:ok, forest_def} = CardStore.fetch_by_name(store, "Forest")

      {:ok, st0, labels} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :charlie],
          active_player_id: :alice,
          step: :precombat_main,
          seed: 707,
          players: %{
            alice: %{
              name: "Alice",
              life: 0,
              battlefield: [%{label: :omni, card_def: omni_def}],
              hand: [%{label: :bears, card_def: bears_def}]
            },
            bob: %{
              name: "Bob",
              life: 20,
              battlefield: [
                %{label: :stolen, card_def: bears_def},
                %{label: :bob_land, card_def: forest_def}
              ]
            },
            charlie: %{
              name: "Charlie",
              life: 20,
              battlefield: [%{label: :charlie_land, card_def: forest_def}]
            }
          }
        })

      # Alice controls Bob's Grizzly Bears (e.g., put onto battlefield under Alice's control),
      # so CR 800.4a exiles it when Alice leaves the game.
      stolen_bf_oid = obj_id(st0, labels, :stolen)
      stolen_obj = Map.fetch!(st0.objects, stolen_bf_oid)

      st0 = %{
        st0
        | objects: Map.put(st0.objects, stolen_bf_oid, %{stolen_obj | controller_id: :alice})
      }

      bears_hand_oid = obj_id(st0, labels, :bears)
      omni_oid = obj_id(st0, labels, :omni)

      # Zero-prompt cast via Omniscience: CR 601.2a MoveZone + CR 601.2i CastSpell, followed in
      # the SAME transition by SBA 704.5a PlayerLost(:alice) + CR 800.4a CeaseToExist(stack_oid).
      {:ok, st1, raw_evs} =
        act!(st0, :alice, {:cast_spell, bears_hand_oid, %{using: :without_paying}})

      assert st1.status == :in_progress
      assert st1.players[:alice].lost? == true

      stack_oid =
        Enum.find_value(raw_evs, fn
          %Events.MoveZone{object_id: ^bears_hand_oid, to: :stack, new_object_id: noid} -> noid
          _ -> nil
        end)

      assert is_integer(stack_oid)
      assert Enum.any?(raw_evs, &match?(%Events.CastSpell{object_id: ^stack_oid}, &1))
      assert Enum.any?(raw_evs, &match?(%Events.PlayerLost{player_id: :alice}, &1))
      assert Enum.any?(raw_evs, &match?(%Events.CeaseToExist{object_id: ^stack_oid}, &1))

      exiled_stolen_oid = obj_id(st1, labels, :stolen)
      assert Projection.omniscient(st1).objects[exiled_stolen_oid].zone_key == :exile

      # Every remaining player (:bob, :charlie), :spectator, and :alice must see:
      # - zero ghost stack_oid on :move_zone or :cast_spell
      # - exact link stolen_bf_oid -> exiled_stolen_oid on the CR 800.4a exile :move_zone
      # - departing player's own permanent (omni_oid) gone from after_proj without a :move_zone
      for viewer <- [:alice, :bob, :charlie, :spectator] do
        filtered = Projection.filter_events(raw_evs, st0, st1, viewer)
        assert :ok == Checks.check_filtered_events_no_leak(st0, st1, raw_evs, filtered, viewer)

        [cast_mz] = Enum.filter(filtered, &(&1.type == :move_zone and &1.to == :stack))
        assert cast_mz.new_object_id == nil

        if viewer == :alice do
          assert cast_mz.previous_object_id == bears_hand_oid
          assert cast_mz.card == %{object_id: bears_hand_oid, name: "Grizzly Bears"}
        else
          assert cast_mz.previous_object_id == nil
          assert cast_mz.card == %{object_id: nil, name: "Grizzly Bears"}
        end

        [cast_ev] = Enum.filter(filtered, &(&1.type == :cast_spell))
        assert cast_ev.card == %{object_id: nil, name: "Grizzly Bears"}
        refute contains_int?(filtered, stack_oid)

        [exile_mz] = Enum.filter(filtered, &(&1.type == :move_zone and &1.to == :exile))
        assert exile_mz.from == :battlefield
        assert exile_mz.previous_object_id == stolen_bf_oid
        assert exile_mz.new_object_id == exiled_stolen_oid
        assert exile_mz.card == %{object_id: exiled_stolen_oid, name: "Grizzly Bears"}

        refute Enum.any?(
                 filtered,
                 &(&1.type == :move_zone and &1.previous_object_id == omni_oid)
               )

        after_proj = Projection.for_player(st1, viewer)
        refute Enum.any?(after_proj.battlefield, &(&1.object_id == omni_oid))
        refute Enum.any?(after_proj.stack, &(&1.object_id == stack_oid))

        # Check 3 L2 must reject a ghost stack_oid emitted on :cast_spell (previously passed!).
        tampered_cast =
          Enum.map(filtered, fn
            %{type: :cast_spell} = ev ->
              %{ev | card: %{object_id: stack_oid, name: "Grizzly Bears"}}

            ev ->
              ev
          end)

        assert {:fail, msg_ghost_cast} =
                 Checks.check_filtered_events_no_leak(st0, st1, raw_evs, tampered_cast, viewer)

        assert msg_ghost_cast =~ "event leak (L2)"
      end
    end

    test "F3: DrawCard does not add a hidden library destination OID to transient_before_oids", %{
      store: store
    } do
      {st0, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{"library" => [%{"top" => "Serra Angel"}]},
            "bob" => %{}
          },
          store
        )

      top_oid = obj_id(st0, labels, "top")
      top_eid = Map.fetch!(labels, "top")

      # Simulate a redirected draw whose MoveZone landed in {:library, :alice} (hidden dest),
      # followed by DrawCard carrying that library OID, followed by a second MoveZone out.
      {st1, [mz1]} =
        EventPipeline.apply_event(st0, %Events.MoveZone{
          object_id: top_oid,
          to: {:library, :alice},
          controller_id: :alice,
          reason: :draw
        })

      lib_mid_oid = mz1.new_object_id

      {st2, [mz2]} =
        EventPipeline.apply_event(st1, %Events.MoveZone{
          object_id: lib_mid_oid,
          to: {:graveyard, :alice},
          controller_id: :alice,
          reason: :mill
        })

      raw_evs = [
        mz1,
        %Events.DrawCard{
          player_id: :alice,
          object_id: top_oid,
          new_object_id: lib_mid_oid,
          entity_id: top_eid,
          failed?: false
        },
        mz2
      ]

      clean = Projection.filter_events(raw_evs, st0, st2, :alice)
      [_f_mz1, f_mz2] = Enum.filter(clean, &(&1.type == :move_zone))
      assert f_mz2.previous_object_id == nil
      assert :ok == Checks.check_filtered_events_no_leak(st0, st2, raw_evs, clean, :alice)

      # Leaking lib_mid_oid as previous_object_id on the second move must fail L2b
      # (previously DrawCard blindly admitted new_object_id to transient_before_oids!).
      tampered =
        Enum.map(clean, fn
          %{type: :move_zone, to: {:graveyard, :alice}} = ev ->
            %{ev | previous_object_id: lib_mid_oid}

          ev ->
            ev
        end)

      assert {:fail, msg} =
               Checks.check_filtered_events_no_leak(st0, st2, raw_evs, tampered, :alice)

      assert msg =~ "event leak (L2b)"
    end

    test "F4: Check 3 L4 rejects hidden source name leaked on :move_zone exiling a stack ability (CR 725.1b)",
         %{store: store} do
      {st0, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{"hand" => [%{"secret" => "Serra Angel"}]},
            "bob" => %{}
          },
          store
        )

      secret_oid = obj_id(st0, labels, "secret")
      secret_eid = Map.fetch!(labels, "secret")

      # Place an unrevealed hidden-source triggered ability on :stack.
      {st1, [put_ev]} =
        EventPipeline.apply_event(st0, %Events.TriggerStacked{
          trigger_id: 1,
          controller_id: :alice,
          source_object_id: secret_oid,
          source_entity_id: secret_eid,
          source_zone: {:hand, :alice},
          source_name: "Serra Angel",
          ability_id: {:line, 1},
          line: 1,
          stack_data: %{
            kind: :trigger,
            source_object_id: secret_oid,
            source_entity_id: secret_eid,
            source_zone: {:hand, :alice},
            source_revealed?: false,
            source_name: "Serra Angel",
            controller_id: :alice,
            targets: %{},
            target_specs: []
          }
        })

      ab_oid = put_ev.stack_object_id

      # CR 725.1b: End the turn (as Time Stop does), exiling every object on :stack via MoveZone.
      {:ok, st2, end_evs} = Turn.end_turn_now(st1)

      assert Enum.any?(
               end_evs,
               &match?(%Events.MoveZone{object_id: ^ab_oid, from: :stack, to: :exile}, &1)
             )

      # Owner (:alice) may see her own hand card's name.
      alice_filtered = Projection.filter_events(end_evs, st1, st2, :alice)

      assert :ok ==
               Checks.check_filtered_events_no_leak(st1, st2, end_evs, alice_filtered, :alice)

      [alice_mz] = Enum.filter(alice_filtered, &(&1.type == :move_zone and &1.from == :stack))
      assert alice_mz.previous_object_id == ab_oid
      assert alice_mz.card == %{object_id: ab_oid, name: "Serra Angel"}

      # Opponent (:bob) and :spectator must NOT see "Serra Angel"; leaking it must fail L4!
      for viewer <- [:bob, :spectator] do
        clean = Projection.filter_events(end_evs, st1, st2, viewer)
        assert :ok == Checks.check_filtered_events_no_leak(st1, st2, end_evs, clean, viewer)

        [mz] = Enum.filter(clean, &(&1.type == :move_zone and &1.from == :stack))
        assert mz.previous_object_id == ab_oid
        assert mz.new_object_id == nil
        assert mz.card == nil

        leaked_name =
          Enum.map(clean, fn
            %{type: :move_zone, from: :stack} = ev ->
              %{ev | card: %{object_id: ab_oid, name: "Serra Angel"}}

            ev ->
              ev
          end)

        assert {:fail, msg_l4} =
                 Checks.check_filtered_events_no_leak(st1, st2, end_evs, leaked_name, viewer)

        assert msg_l4 =~ "event leak (L4)"
      end
    end

    test "F6: single-transition multi-hop moves chain cleanly through transient_before_oids", %{
      store: store
    } do
      # A. Real-game multi-hop: Wildwood Scourge cast with X = 0 resolves (:stack -> :battlefield)
      #    and immediately dies to SBA 704.5f (:battlefield -> {:graveyard, :alice}) in ONE transition.
      {st0, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"f1" => "Forest"}],
              "hand" => [%{"hydra" => "Wildwood Scourge"}]
            },
            "bob" => %{}
          },
          store
        )

      {:awaiting_input, :alice, %Prompt{id: x_id, kind: :choose_x}, st1, _} =
        act!(st0, :alice, {:cast_spell, obj_id(st0, labels, "hydra")})

      {:awaiting_input, :alice, %Prompt{id: p_id, kind: :pay_mana}, st2, _} =
        act!(st1, :alice, {:respond, x_id, 0})

      {:ok, st3, _} = act!(st2, :alice, {:respond, p_id, :auto_pay})
      stack_oid = obj_id(st3, labels, "hydra")

      {st_before, {:ok, st_after, res_evs}} = pass_both!(st3)
      gy_oid = obj_id(st_after, labels, "hydra")

      bf_oid =
        Enum.find_value(res_evs, fn
          %Events.MoveZone{from: :stack, to: :battlefield, new_object_id: noid} -> noid
          _ -> nil
        end)

      assert is_integer(bf_oid)
      assert bf_oid != stack_oid and bf_oid != gy_oid

      for viewer <- [:alice, :bob, :spectator] do
        [hop1, hop2] = move_zones(res_evs, st_before, st_after, viewer)
        assert hop1.from == :stack
        assert hop1.to == :battlefield
        assert hop1.previous_object_id == stack_oid
        assert hop1.new_object_id == bf_oid

        assert hop2.from == :battlefield
        assert hop2.to == {:graveyard, :alice}
        assert hop2.previous_object_id == bf_oid
        assert hop2.new_object_id == gy_oid
      end

      # B. Flicker multi-hop (battlefield -> exile -> battlefield) in one transition.
      {sf0, flabels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{"battlefield" => [%{"bears" => "Grizzly Bears"}]},
            "bob" => %{}
          },
          store
        )

      bf1 = obj_id(sf0, flabels, "bears")

      {sf1, [ev_exile]} =
        EventPipeline.apply_event(sf0, %Events.MoveZone{
          object_id: bf1,
          to: :exile,
          controller_id: :alice,
          reason: :effect
        })

      exile_oid = ev_exile.new_object_id

      {sf2, [ev_return]} =
        EventPipeline.apply_event(sf1, %Events.MoveZone{
          object_id: exile_oid,
          to: :battlefield,
          controller_id: :alice,
          reason: :effect
        })

      bf2 = ev_return.new_object_id
      flicker_evs = [ev_exile, ev_return]
      assert :ok == Checks.check_transition(sf0, sf2, flicker_evs)

      for viewer <- [:alice, :bob, :spectator] do
        [h1, h2] = move_zones(flicker_evs, sf0, sf2, viewer)
        assert h1.from == :battlefield
        assert h1.to == :exile
        assert h1.previous_object_id == bf1
        assert h1.new_object_id == exile_oid

        assert h2.from == :exile
        assert h2.to == :battlefield
        assert h2.previous_object_id == exile_oid
        assert h2.new_object_id == bf2
      end
    end

    test "F6: token leaving battlefield before a mid-resolution prompt survives Transition 1 and ceases in Transition 2 (SBA 704.5d)",
         %{store: store, tidx: tidx} do
      # Devout Decree exiles a red Goblin token AND THEN pauses for Scry 1 before SBA 704.5d runs.
      {st0, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"p1" => "Plains"}, %{"p2" => "Plains"}],
              "hand" => [%{"decree" => "Devout Decree"}],
              "library" => [%{"top" => "Forest"}]
            },
            "bob" => %{
              "battlefield" => [
                %{"goblin" => %{"token_of" => "Goblin Surprise", "token_name" => "Goblin"}}
              ]
            }
          },
          store,
          tidx
        )

      token_oid = obj_id(st0, labels, "goblin")

      {_s1, _e1, st_cast, _e4} =
        cast_targeted_spell!(st0, :alice, obj_id(st0, labels, "decree"), {:object, token_oid})

      # Transition 1: Devout Decree exiles token and pauses at :scry BEFORE SBA 704.5d runs.
      {st_before_res,
       {:awaiting_input, :alice, %Prompt{id: scry_id, kind: :scry} = scry_pr, st_scry, evs_t1}} =
        pass_both!(st_cast)

      exiled_temp_oid = obj_id(st_scry, labels, "goblin")
      assert Projection.omniscient(st_scry).objects[exiled_temp_oid].zone_key == :exile
      refute Enum.any?(evs_t1, &match?(%Events.CeaseToExist{object_id: ^exiled_temp_oid}, &1))

      for viewer <- [:alice, :bob, :spectator] do
        [mz] = move_zones(evs_t1, st_before_res, st_scry, viewer)
        assert mz.from == :battlefield
        assert mz.to == :exile
        assert mz.previous_object_id == token_oid
        assert mz.new_object_id == exiled_temp_oid
        assert mz.card == %{object_id: exiled_temp_oid, name: "Goblin Token"}

        proj1 = Projection.for_player(st_scry, viewer)
        assert Enum.any?(proj1.exile, &(&1.object_id == exiled_temp_oid))
      end

      # Transition 2: Answering :scry finishes Devout Decree; SBA 704.5d now ceases exiled_temp_oid.
      [scry_card] = scry_pr.options.cards

      {:ok, st_done, evs_t2} =
        act!(st_scry, :alice, {:respond, scry_id, %{top: [scry_card], bottom: []}})

      assert Enum.any?(evs_t2, &match?(%Events.CeaseToExist{object_id: ^exiled_temp_oid}, &1))
      refute Map.has_key?(Projection.omniscient(st_done).entity_to_object, labels["goblin"])

      for viewer <- [:alice, :bob, :spectator] do
        # No :move_zone is emitted for exiled_temp_oid in Transition 2; driver reconciles from after_proj.
        refute Enum.any?(
                 move_zones(evs_t2, st_scry, st_done, viewer),
                 &(&1.previous_object_id == exiled_temp_oid)
               )

        proj2 = Projection.for_player(st_done, viewer)
        refute Enum.any?(proj2.exile, &(&1.object_id == exiled_temp_oid))
      end
    end

    test "Review #1: non-live LKI OIDs in after_state.pending_prompt do not enter after_public_oids in Projection.Events",
         %{store: store} do
      {st0, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{"battlefield" => [%{"bears" => "Grizzly Bears"}]},
            "bob" => %{}
          },
          store
        )

      # Kill Grizzly Bears in an earlier transition so dead_oid exists only in LKI.
      dead_oid = obj_id(st0, labels, "bears")

      {st_before, _} =
        EventPipeline.apply_event(st0, %Events.MoveZone{
          object_id: dead_oid,
          to: {:graveyard, :alice},
          controller_id: :alice,
          reason: :destroy
        })

      refute Map.has_key?(st_before.objects, dead_oid)
      assert Map.has_key?(st_before.lki, dead_oid)

      # After-state pauses on :choose_new_targets whose slot.current retains dead_oid.
      cnt_prompt = %Prompt{
        id: 77,
        player_id: :alice,
        kind: :choose_new_targets,
        message: "Choose new targets.",
        options: %{
          slots: [
            %{
              slot_id: :t1,
              current: [{:object, dead_oid}],
              legal_targets: []
            }
          ]
        },
        continuation: {__MODULE__, :noop, %{}}
      }

      st_after = %{st_before | pending_prompt: cnt_prompt}

      # An event during the transition references dead_oid as a target; since dead_oid is
      # non-live in both before_state and after_state, Projection.Events must NOT admit it
      # into after_public_oids and must agree with Checks.check_events_no_leak.
      {st_after, [trig_ev]} =
        EventPipeline.apply_event(st_after, %Events.TriggerStacked{
          trigger_id: 99,
          controller_id: :alice,
          source_object_id: nil,
          source_entity_id: nil,
          source_zone: :battlefield,
          source_name: "Grizzly Bears",
          ability_id: {:line, 1},
          line: 1,
          stack_data: %{
            kind: :trigger,
            source_zone: :battlefield,
            source_name: "Grizzly Bears",
            controller_id: :alice,
            targets: %{t1: [{:object, dead_oid}]},
            target_specs: []
          }
        })

      filtered = Projection.filter_events([trig_ev], st_before, st_after, :alice)
      [ts_ev] = Enum.filter(filtered, &(&1.type == :trigger_stacked))
      assert [%{kind: :object, object_id: nil}] = ts_ev.targets
      assert :ok == Checks.check_events_no_leak(st_before, st_after, [trig_ev])
    end

    test "Review #2: ActivateAbility without PutAbilityOnStack and unmoved PlayLand do not admit OIDs",
         %{store: store} do
      {st0, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{"library" => [%{"lib_land" => "Forest"}]},
            "bob" => %{"hand" => [%{"secret" => "Serra Angel"}]}
          },
          store
        )

      secret_oid = obj_id(st0, labels, "secret")
      lib_oid = obj_id(st0, labels, "lib_land")
      lib_eid = Map.fetch!(labels, "lib_land")

      # A. ActivateAbility without a preceding PutAbilityOnStack must not mint/admit secret_oid.
      raw_act = [
        %Events.ActivateAbility{
          player_id: :bob,
          source_object_id: secret_oid,
          source_entity_id: Map.fetch!(labels, "secret"),
          ability_id: {:line, 1},
          line: 1,
          stack_object_id: secret_oid
        }
      ]

      [act_ev] = Projection.filter_events(raw_act, st0, st0, :alice)
      assert act_ev.stack_object_id == nil
      refute contains_int?(act_ev, secret_oid)

      leaked_act = [%{act_ev | stack_object_id: secret_oid}]

      assert {:fail, msg_act} =
               Checks.check_filtered_events_no_leak(st0, st0, raw_act, leaked_act, :alice)

      assert msg_act =~ "event leak (L2)"

      # B. Fallback PlayLand (move: nil) carrying a hidden library OID must not admit it to
      #    transient_before_oids for a subsequent MoveZone.
      {st1, [mz_after]} =
        EventPipeline.apply_event(st0, %Events.MoveZone{
          object_id: lib_oid,
          to: {:graveyard, :alice},
          controller_id: :alice,
          reason: :mill
        })

      raw_play = [
        %Events.PlayLand{
          player_id: :alice,
          object_id: lib_oid,
          new_object_id: lib_oid,
          entity_id: lib_eid,
          move: nil
        },
        mz_after
      ]

      clean_play = Projection.filter_events(raw_play, st0, st1, :alice)
      [f_mz] = Enum.filter(clean_play, &(&1.type == :move_zone))
      assert f_mz.previous_object_id == nil
      assert :ok == Checks.check_filtered_events_no_leak(st0, st1, raw_play, clean_play, :alice)

      leaked_play =
        Enum.map(clean_play, fn
          %{type: :move_zone} = ev -> %{ev | previous_object_id: lib_oid}
          ev -> ev
        end)

      assert {:fail, msg_play} =
               Checks.check_filtered_events_no_leak(st0, st1, raw_play, leaked_play, :alice)

      assert msg_play =~ "event leak (L2b)"
    end

    test "Review #3: same-zone library MoveZone prunes library OID/EID per CR 701.20d before subsequent moves",
         %{store: store} do
      # Vizier of the Menagerie lets Alice see top_oid in before_state.
      {st0, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"vizier" => "Vizier of the Menagerie"}],
              "library" => [
                %{"top_bear" => "Grizzly Bears"},
                %{"other" => "Forest"}
              ]
            },
            "bob" => %{}
          },
          store
        )

      top_oid = obj_id(st0, labels, "top_bear")

      # Hop 1: same-zone reposition top -> bottom of library (CR 701.20d; keeps new_object_id == top_oid).
      {st1, [tuck_ev]} =
        EventPipeline.apply_event(st0, %Events.MoveZone{
          object_id: top_oid,
          to: {:library, :alice},
          position: :bottom,
          controller_id: :alice,
          reason: :effect
        })

      assert tuck_ev.from == {:library, :alice}
      assert tuck_ev.to == {:library, :alice}
      assert tuck_ev.new_object_id == top_oid

      # Hop 2 (same transition): that card later moves out of the library to graveyard.
      {st2, [mill_ev]} =
        EventPipeline.apply_event(st1, %Events.MoveZone{
          object_id: top_oid,
          to: {:graveyard, :alice},
          controller_id: :alice,
          reason: :mill
        })

      gy_oid = mill_ev.new_object_id
      raw_evs = [tuck_ev, mill_ev]

      assert :ok == Checks.check_transition(st0, st2, raw_evs)

      alice_filtered = Projection.filter_events(raw_evs, st0, st2, :alice)
      [f_tuck, f_mill] = Enum.filter(alice_filtered, &(&1.type == :move_zone))
      assert f_tuck.previous_object_id == top_oid
      assert f_tuck.new_object_id == nil
      assert f_mill.previous_object_id == nil
      assert f_mill.new_object_id == gy_oid

      # Leaking top_oid as previous_object_id on Hop 2 after library repositioning must fail L2b.
      tampered = [f_tuck, %{f_mill | previous_object_id: top_oid}]

      assert {:fail, msg_repos} =
               Checks.check_filtered_events_no_leak(st0, st2, raw_evs, tampered, :alice)

      assert msg_repos =~ "event leak (L2b)"
    end

    test "Review #4: ResolveAbility and CounterStackObject use visible_prev_oid for both card.object_id and stack_object_id",
         %{store: store} do
      {st0, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"f1" => "Forest"}],
              "hand" => [%{"bears" => "Grizzly Bears"}]
            },
            "bob" => %{}
          },
          store
        )

      hand_oid = obj_id(st0, labels, "bears")

      # Move bears to battlefield so after_oid is in after_public_oids, NOT in prev_allowed_oids.
      {st1, _} =
        EventPipeline.apply_event(st0, %Events.MoveZone{
          object_id: hand_oid,
          to: :battlefield,
          controller_id: :alice,
          reason: :effect
        })

      after_oid = obj_id(st1, labels, "bears")

      raw_res = [
        %Events.ResolveAbility{
          object_id: after_oid,
          player_id: :alice,
          ability_id: {:line, 1},
          line: 1,
          fizzled?: false
        }
      ]

      [f_res] = Projection.filter_events(raw_res, st0, st1, :bob)
      assert f_res.stack_object_id == nil
      assert f_res.card.object_id == nil

      raw_cnt = [%Events.CounterStackObject{object_id: after_oid}]
      [f_cnt] = Projection.filter_events(raw_cnt, st0, st1, :bob)
      assert f_cnt.stack_object_id == nil
      assert f_cnt.card.object_id == nil
    end

    test "Review #5: Check 4 rejects :activate_ability missing the :stack_object_id key even for mana abilities",
         %{store: store} do
      {st0, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{"battlefield" => [%{"f1" => "Forest"}]},
            "bob" => %{}
          },
          store
        )

      forest_oid = obj_id(st0, labels, "f1")

      raw_evs = [
        %Events.ActivateAbility{
          player_id: :alice,
          source_object_id: forest_oid,
          source_entity_id: Map.fetch!(labels, "f1"),
          ability_id: {:intrinsic_mana, "Forest"},
          line: 1,
          stack_object_id: nil
        }
      ]

      [good] = Projection.filter_events(raw_evs, st0, st0, :alice)
      assert Map.has_key?(good, :stack_object_id) and good.stack_object_id == nil
      assert :ok == Checks.check_filtered_events_no_leak(st0, st0, raw_evs, [good], :alice)

      missing_key = [Map.delete(good, :stack_object_id)]

      assert {:fail, msg_missing} =
               Checks.check_filtered_events_no_leak(st0, st0, raw_evs, missing_key, :alice)

      assert msg_missing =~ "stack_object_id check (4)"
      assert msg_missing =~ "got missing"
    end
  end
end
