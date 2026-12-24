defmodule Preme.SliceT03MayNamedObjectTest do
  @moduledoc """
  Slice t03: an optional action on an object the text itself names picks nothing, and `may`
  answers it (`SCENARIOS.md` 2026-12-10; CR 118.12, 603.5, 608.2c–d, 701.21a, 800.4a, 800.4f).

  The oracle run through `Preme.Oracle.Runner` is the acceptance test (docs/CORE.md §37);
  these are the fresh unit tests for `Preme.Predicate.names_single_object?/1`,
  `Preme.Effects.VM`'s named-object optional costs (`:confirm_may` +
  `handle_optional_named_cost/4`), named `:choose_and_move` / `:choose_and_sacrifice`,
  the guard/tag parity clauses, departure handling, and strict wrong-key refusal in both
  directions.
  """

  use ExUnit.Case, async: true

  alias Preme.CardStore
  alias Preme.Effects.EachPlayer
  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.Oracle.Runner
  alias Preme.Oracle.Setup
  alias Preme.Oracle.TokenIndex
  alias Preme.Predicate
  alias Preme.Projection.Descriptions
  alias Preme.Prompt
  alias Preme.TestCardStore

  setup_all do
    store = TestCardStore.default!()
    {:ok, token_index} = TokenIndex.load_default()
    %{store: store, token_index: token_index}
  end

  # --- Helpers ---------------------------------------------------------------

  defp build_state(setup_map, store, token_index) do
    {:ok, state, labels} = Setup.build(%{"setup" => setup_map}, store, token_index)
    {state, labels}
  end

  defp live_oid(state, labels, label) do
    eid = Map.fetch!(labels, label)

    Enum.find_value(state.objects, fn {oid, obj} ->
      if obj.entity_id == eid, do: oid
    end)
  end

  defp three_player_state do
    {:ok, state, _labels} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob, :carol],
        players: %{
          alice: %{name: "Alice", life: 20},
          bob: %{name: "Bob", life: 20},
          carol: %{name: "Carol", life: 20}
        },
        active_player_id: :alice,
        step: :precombat_main,
        seed: 37
      })

    state
  end

  defp put_perm(state, store, name, owner, controller, opts \\ []) do
    {:ok, card_def} = CardStore.fetch_by_name(store, name)
    {oid, state} = GameState.allocate_object_id(state)
    {eid, state} = GameState.allocate_entity_id(state)
    {ts, state} = GameState.allocate_timestamp(state)
    zone = Keyword.get(opts, :zone, :battlefield)

    obj = %GameObject{
      object_id: oid,
      entity_id: eid,
      kind: :card,
      definition_id: card_def.oracle_id,
      owner_id: owner,
      controller_id: controller,
      zone: zone,
      base: card_def,
      timestamp: ts,
      attached_to: Keyword.get(opts, :attached_to),
      controlled_since_turn_start: if(zone == :battlefield, do: controller)
    }

    zones = Map.update!(state.zones, zone, &(&1 ++ [oid]))
    objects = Map.put(state.objects, oid, obj)
    {oid, %{state | zones: zones, objects: objects}}
  end

  # An object that changes zone is re-created under a fresh object id (LKI, CR 613.10 /
  # CR 400.3 bookkeeping), so after a move the old oid is gone from `state.objects`.
  # These helpers follow an object across moves by its entity id instead.
  defp eid_of(state, oid) do
    Map.fetch!(state.objects, oid).entity_id
  end

  defp zone_of(state, oid) do
    case Map.fetch(state.objects, oid) do
      {:ok, %GameObject{zone: zone}} -> zone
      :error -> :gone
    end
  end

  defp zone_of_entity(state, eid) do
    case Enum.find(state.objects, fn {_oid, obj} -> obj.entity_id == eid end) do
      {_oid, %GameObject{zone: zone}} -> zone
      nil -> :gone
    end
  end

  # ============================================================================
  # 1. Predicate.names_single_object?/1 — structural, text-driven classification
  # ============================================================================

  describe "Predicate.names_single_object?/1" do
    test "matches :self, :attached, {:same_object, _}, conjunctions containing one, and singleton :or" do
      assert Predicate.names_single_object?(:self)
      assert Predicate.names_single_object?(:attached)
      assert Predicate.names_single_object?({:same_object, 42})
      assert Predicate.names_single_object?({:and, [:permanent, {:type, :creature}, :attached]})
      assert Predicate.names_single_object?({:and, [:self, {:type, :creature}]})
      assert Predicate.names_single_object?({:or, [:self]})
    end

    test "rejects every category / filter predicate, multi-branch :or, and improper lists" do
      refute Predicate.names_single_object?(:permanent)
      refute Predicate.names_single_object?(:other)
      refute Predicate.names_single_object?(:card)
      refute Predicate.names_single_object?({:type, :creature})
      refute Predicate.names_single_object?({:and, [:permanent, {:type, :creature}]})
      refute Predicate.names_single_object?({:not, :self})
      refute Predicate.names_single_object?({:or, [:self, :attached]})
      refute Predicate.names_single_object?({:or, []})
      refute Predicate.names_single_object?({:attached_to_slot, :t1})
      refute Predicate.names_single_object?({:name, "Test Card"})
      refute Predicate.names_single_object?({:source_matches, :self})
      refute Predicate.names_single_object?({:and, [:self | :bad]})
      refute Predicate.names_single_object?(:nonsense)
      refute Predicate.names_single_object?(nil)
    end
  end

  # ============================================================================
  # 2. Named-object optional sacrifice (:may_pay_cost + {:sacrifice, :self, 1})
  # ============================================================================

  describe "named-object optional sacrifice (CR 118.12, 603.5, 608.2d)" do
    test "may: true sacrifices the named object and runs if_paid; may: false declines", %{
      store: store,
      token_index: ti
    } do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"cub" => "Bear Cub"},
                %{"other" => "Savannah Lions"}
              ]
            },
            "bob" => %{}
          },
          store,
          ti
        )

      cub_oid = live_oid(state, labels, "cub")
      lions_oid = live_oid(state, labels, "other")

      effect =
        {:may_pay_cost, :controller, [{:sacrifice, :self, 1}],
         %{if_paid: {:destroy, {:slot, :t1}}, if_not_paid: nil}}

      ctx = %{
        controller_id: :alice,
        source_object_id: cub_oid,
        targets: %{t1: [{:object, lions_oid}]}
      }

      # The engine asks the yes/no question the rules give — never a one-object pick.
      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may} = pr, state1, []} =
               VM.run(state, effect, ctx)

      assert pr.options.action == :sacrifice
      assert pr.options.object_id == cub_oid
      # D13 / CR 708.2: the message names no object identity ("it", not the card's name).
      assert pr.message =~ "sacrifice it"
      refute pr.message =~ "Bear Cub"

      {VM, :handle_optional_named_cost, meta} = pr.continuation

      # may: true — CR 118.12: the sacrifice is paid and `if_paid` executes.
      assert {:ok, state_true, events_true} =
               VM.handle_optional_named_cost(state1, pr, true, meta)

      assert Enum.any?(
               events_true,
               &match?(%Events.MoveZone{object_id: ^cub_oid, reason: :sacrifice}, &1)
             )

      assert zone_of_entity(state_true, labels["cub"]) == {:graveyard, :alice}
      assert zone_of_entity(state_true, labels["other"]) == {:graveyard, :alice}
      assert state_true.pending_prompt == nil

      # may: false — the named object stays and `if_paid` is skipped (CR 608.2c).
      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may} = pr2, state2, []} =
               VM.run(state, effect, ctx)

      {VM, :handle_optional_named_cost, meta2} = pr2.continuation

      assert {:ok, state_false, events_false} =
               VM.handle_optional_named_cost(state2, pr2, false, meta2)

      assert zone_of(state_false, cub_oid) == :battlefield
      assert zone_of(state_false, lions_oid) == :battlefield
      refute Enum.any?(events_false, &match?(%Events.MoveZone{reason: :sacrifice}, &1))
      assert state_false.pending_prompt == nil
    end

    test "an impossible named sacrifice offers only no: OptionalActionDeclined, no prompt", %{
      store: store,
      token_index: ti
    } do
      {state, labels} =
        build_state(
          %{
            "alice" => %{"battlefield" => [%{"cub" => "Bear Cub"}]},
            "bob" => %{}
          },
          store,
          ti
        )

      cub_oid = live_oid(state, labels, "cub")

      effect =
        {:may_pay_cost, :controller, [{:sacrifice, :self, 1}],
         %{if_paid: {:draw_cards, :controller, 1}, if_not_paid: nil}}

      # The named object left the battlefield before resolution (CR 608.2d, CR 701.21a).
      gone_ctx = %{controller_id: :alice, source_object_id: 999_999}

      assert {:ok, _state,
              [%Events.OptionalActionDeclined{player_id: :alice, action: :sacrifice}]} =
               VM.run(state, effect, gone_ctx)

      # Control changed: the object is no longer controlled by the payer.
      stolen = put_in(state.objects[cub_oid].controller_id, :bob)

      assert {:ok, _state,
              [%Events.OptionalActionDeclined{player_id: :alice, action: :sacrifice}]} =
               VM.run(stolen, effect, ctx_for(cub_oid))
    end

    test "true after the action became illegal is :illegal_may_choice; other answers :invalid_may_choice",
         %{store: store, token_index: ti} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{"battlefield" => [%{"cub" => "Bear Cub"}]},
            "bob" => %{}
          },
          store,
          ti
        )

      cub_oid = live_oid(state, labels, "cub")

      effect =
        {:may_pay_cost, :controller, [{:sacrifice, :self, 1}], %{if_paid: nil, if_not_paid: nil}}

      ctx = ctx_for(cub_oid)

      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may} = pr, _state1, []} =
               VM.run(state, effect, ctx)

      {VM, :handle_optional_named_cost, meta} = pr.continuation

      # The object left the battlefield between the prompt and the answer.
      gone =
        state
        |> update_in([Access.key(:zones), :battlefield], &List.delete(&1, cub_oid))
        |> then(&put_in(&1.objects[cub_oid].zone, {:graveyard, :alice}))

      assert {:error, :illegal_may_choice} = VM.handle_optional_named_cost(gone, pr, true, meta)

      # Only `true` / `false` are answers to a `may` question.
      assert {:error, :invalid_may_choice} =
               VM.handle_optional_named_cost(state, pr, [cub_oid], meta)

      assert {:error, :invalid_may_choice} = VM.handle_optional_named_cost(state, pr, [], meta)

      assert {:error, :invalid_may_choice} =
               VM.handle_optional_named_cost(state, pr, :decline, meta)
    end
  end

  defp ctx_for(src_oid) do
    %{controller_id: :alice, source_object_id: src_oid}
  end

  # ============================================================================
  # 3. Object-picking optional sacrifice is still answered by `sacrifice`
  # ============================================================================

  describe "object-picking optional sacrifice (text-driven, not candidate-count-driven)" do
    test "a filter predicate keeps :sacrifice_objects even with exactly one candidate", %{
      store: store,
      token_index: ti
    } do
      {state, labels} =
        build_state(
          %{
            "alice" => %{"battlefield" => [%{"cub" => "Bear Cub"}]},
            "bob" => %{}
          },
          store,
          ti
        )

      cub_oid = live_oid(state, labels, "cub")

      # "you may sacrifice a creature" — the player picks among objects; `sacrifice` answers.
      effect =
        {:may_pay_cost, :controller, [{:sacrifice, {:and, [:permanent, {:type, :creature}]}, 1}],
         %{if_paid: {:draw_cards, :controller, 1}, if_not_paid: nil}}

      ctx = %{controller_id: :alice, source_object_id: 999_999}

      assert {:awaiting_input, :alice, %Prompt{kind: :sacrifice_objects} = pr, state1, []} =
               VM.run(state, effect, ctx)

      assert pr.options.optional? == true
      assert pr.options.candidates == [cub_oid]
      assert pr.options.count == 1

      {VM, :handle_optional_sacrifice_cost, meta} = pr.continuation

      # `sacrifice: []` declines (CR 118.12a).
      assert {:ok, state_decline, events_decline} =
               VM.handle_optional_sacrifice_cost(state1, pr, [], meta)

      assert zone_of(state_decline, cub_oid) == :battlefield
      refute Enum.any?(events_decline, &match?(%Events.MoveZone{reason: :sacrifice}, &1))

      # `sacrifice: [cub]` pays and runs `if_paid`.
      assert {:awaiting_input, :alice, %Prompt{kind: :sacrifice_objects} = pr2, state2, []} =
               VM.run(state, effect, ctx)

      {VM, :handle_optional_sacrifice_cost, meta2} = pr2.continuation

      assert {:ok, state_pay, _events} =
               VM.handle_optional_sacrifice_cost(state2, pr2, [cub_oid], meta2)

      assert zone_of_entity(state_pay, labels["cub"]) == {:graveyard, :alice}
    end
  end

  # ============================================================================
  # 4. Named-object optional discard
  # ============================================================================

  describe "named-object optional discard" do
    test "may answers a named discard; a filter discard keeps the :discard key", %{
      store: store,
      token_index: ti
    } do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"cub" => "Bear Cub"}],
              "hand" => [%{"bolt" => "Burst Lightning"}]
            },
            "bob" => %{}
          },
          store,
          ti
        )

      bolt_oid = live_oid(state, labels, "bolt")

      named =
        {:may_pay_cost, :controller, [{:discard, :self, 1}],
         %{if_paid: {:draw_cards, :controller, 1}, if_not_paid: nil}}

      named_ctx = %{controller_id: :alice, source_object_id: bolt_oid}

      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may} = pr, state1, []} =
               VM.run(state, named, named_ctx)

      assert pr.options.action == :discard
      assert pr.options.object_id == bolt_oid
      assert pr.message =~ "discard it"

      {VM, :handle_optional_named_cost, meta} = pr.continuation

      assert {:ok, state_true, _events} = VM.handle_optional_named_cost(state1, pr, true, meta)
      assert zone_of_entity(state_true, labels["bolt"]) == {:graveyard, :alice}

      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may} = pr2, state2, []} =
               VM.run(state, named, named_ctx)

      {VM, :handle_optional_named_cost, meta2} = pr2.continuation

      assert {:ok, state_false, _events} =
               VM.handle_optional_named_cost(state2, pr2, false, meta2)

      assert zone_of(state_false, bolt_oid) == {:hand, :alice}

      # A filter predicate ("discard a card") keeps the `:discard` key.
      filter_effect =
        {:may_pay_cost, :controller, [{:discard, :card, 1}],
         %{if_paid: {:draw_cards, :controller, 1}, if_not_paid: nil}}

      assert {:awaiting_input, :alice, %Prompt{kind: :discard} = dpr, _state3, []} =
               VM.run(state, filter_effect, %{controller_id: :alice, source_object_id: 999_999})

      assert dpr.options.optional? == true
      assert dpr.options.hand == [bolt_oid]
    end
  end

  # ============================================================================
  # 5. Named `:choose_and_sacrifice` and `:choose_and_move` inside `:may`
  # ============================================================================

  describe "named :choose_and_sacrifice and :choose_and_move inside :may" do
    test "named :choose_and_sacrifice asks only :confirm_may (tag :sacrifice), never a pick", %{
      store: store,
      token_index: ti
    } do
      {state, labels} =
        build_state(
          %{
            "alice" => %{"battlefield" => [%{"cub" => "Bear Cub"}]},
            "bob" => %{}
          },
          store,
          ti
        )

      cub_oid = live_oid(state, labels, "cub")
      ctx = ctx_for(cub_oid)

      effect = {:may, :controller, {:choose_and_sacrifice, :controller, :self, 1}}

      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may} = pr, state1, []} =
               VM.run(state, effect, ctx)

      assert pr.options.action == :sacrifice

      assert Descriptions.describe_may_action(pr.options.action) == "sacrifice permanent"

      {EachPlayer, :handle_answer, meta} = pr.continuation

      assert {:ok, state_true, _events} = EachPlayer.handle_answer(state1, pr, true, meta)
      assert zone_of_entity(state_true, labels["cub"]) == {:graveyard, :alice}

      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may} = pr2, state2, []} =
               VM.run(state, effect, ctx)

      {EachPlayer, :handle_answer, meta2} = pr2.continuation

      assert {:ok, state_false, _events} = EachPlayer.handle_answer(state2, pr2, false, meta2)
      assert zone_of(state_false, cub_oid) == :battlefield
    end

    test "named :choose_and_move inside :may asks only :confirm_may (tag :move_zone)", %{
      store: store,
      token_index: ti
    } do
      {state, labels} =
        build_state(
          %{
            "alice" => %{"battlefield" => [%{"cub" => "Bear Cub"}]},
            "bob" => %{}
          },
          store,
          ti
        )

      cub_oid = live_oid(state, labels, "cub")
      ctx = ctx_for(cub_oid)

      effect =
        {:may, :controller,
         {:choose_and_move, :controller, :battlefield, :self, :hand,
          %{min: 1, max: 1, prompt_reason: :return}}}

      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may} = pr, state1, []} =
               VM.run(state, effect, ctx)

      assert pr.options.action == :move_zone

      {EachPlayer, :handle_answer, meta} = pr.continuation

      # May: true — the object moves with no second pick prompt (min forced to 1).
      assert {:ok, state_true, _events} = EachPlayer.handle_answer(state1, pr, true, meta)
      assert zone_of_entity(state_true, labels["cub"]) == {:hand, :alice}

      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may} = pr2, state2, []} =
               VM.run(state, effect, ctx)

      {EachPlayer, :handle_answer, meta2} = pr2.continuation

      assert {:ok, state_false, _events} = EachPlayer.handle_answer(state2, pr2, false, meta2)
      assert zone_of(state_false, cub_oid) == :battlefield
    end

    test "bare optional named :choose_and_move (min: 0) asks :confirm_may, or declines", %{
      store: store,
      token_index: ti
    } do
      {state, labels} =
        build_state(
          %{
            "alice" => %{"battlefield" => [%{"cub" => "Bear Cub"}]},
            "bob" => %{}
          },
          store,
          ti
        )

      cub_oid = live_oid(state, labels, "cub")
      ctx = ctx_for(cub_oid)

      effect =
        {:choose_and_move, :controller, :battlefield, :self, :hand,
         %{min: 0, max: 1, prompt_reason: :return}}

      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may} = pr, state1, []} =
               VM.run(state, effect, ctx)

      assert pr.options.action == :move_zone
      assert pr.options.object_id == cub_oid
      assert pr.message =~ "return it"

      {EachPlayer, :handle_answer, meta} = pr.continuation

      assert {:ok, state_true, _events} = EachPlayer.handle_answer(state1, pr, true, meta)
      assert zone_of_entity(state_true, labels["cub"]) == {:hand, :alice}

      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may} = pr2, state2, []} =
               VM.run(state, effect, ctx)

      {EachPlayer, :handle_answer, meta2} = pr2.continuation

      assert {:ok, state_false, events_false} =
               EachPlayer.handle_answer(state2, pr2, false, meta2)

      assert zone_of(state_false, cub_oid) == :battlefield
      assert events_false == []

      # The named object is absent: declining is the only legal answer (CR 608.2d).
      absent = %{controller_id: :alice, source_object_id: 999_999}

      assert {:ok, _state,
              [%Events.OptionalActionDeclined{player_id: :alice, action: :move_zone}]} =
               VM.run(state, effect, absent)

      # A non-boolean answer is refused.
      assert {:error, :invalid_may_choice} = EachPlayer.handle_answer(state, pr, [], meta)
    end
  end

  # ============================================================================
  # 6. Guard / tag parity (review findings 2 and 3)
  # ============================================================================

  describe "effective_may_guard/1 and may_action_tag/1 parity" do
    test "effective_may_guard guards only a named :choose_and_move (finding 2)" do
      assert {:guarded, desc} =
               VM.effective_may_guard(
                 {:choose_and_move, :controller, :battlefield, :self, :hand, %{min: 1}}
               )

      assert desc =~ "may_option_legal?"

      assert VM.effective_may_guard(
               {:choose_and_move, :controller, :battlefield, :card, :hand, %{min: 1}}
             ) == :unguarded

      assert VM.effective_may_guard(
               {:choose_and_move, :controller, :battlefield,
                {:and, [:permanent, {:type, :creature}]}, :hand, %{}}
             ) == :unguarded
    end

    test "may_action_tag maps named ops to their concrete action (finding 3)" do
      assert VM.may_action_tag({:choose_and_move, :controller, :battlefield, :self, :hand, %{}}) ==
               :move_zone

      assert VM.may_action_tag({:choose_and_move, :controller, :battlefield, :card, :hand, %{}}) ==
               :choose_and_move

      assert VM.may_action_tag({:choose_and_sacrifice, :controller, :self, 1}) == :sacrifice
      assert VM.may_action_tag({:choose_and_sacrifice, :controller, :attached, 1}) == :sacrifice

      assert VM.may_action_tag(
               {:choose_and_sacrifice, :controller, {:and, [:permanent, {:type, :creature}]}, 1}
             ) == :choose_and_sacrifice
    end
  end

  # ============================================================================
  # 7. Departure handling (D17, CR 800.4a, CR 800.4f — review finding 1)
  # ============================================================================

  describe "departure handling" do
    test "a prompted player who concedes mid-prompt is unpaid; a non-payer-bound if_not_paid still runs (CR 800.4f)",
         %{store: store} do
      state = three_player_state()
      {cub_oid, state} = put_perm(state, store, "Bear Cub", :alice, :alice)
      {bob_cub_oid, state} = put_perm(state, store, "Bear Cub", :bob, :bob)

      effect =
        {:may_pay_cost, :controller, [{:sacrifice, :self, 1}],
         %{if_paid: nil, if_not_paid: {:destroy, {:slot, :t1}}}}

      ctx = %{
        controller_id: :alice,
        source_object_id: cub_oid,
        targets: %{t1: [{:object, bob_cub_oid}]}
      }

      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may}, paused, []} =
               VM.run(state, effect, ctx)

      # Alice concedes while holding the prompt (CR 104.3a): her cost is not paid
      # (CR 800.4f), and the non-payer-bound `if_not_paid` branch still executes.
      assert {:ok, final, events} = Engine.handle_action(paused, :alice, :concede)

      assert final.status == :in_progress
      assert zone_of_entity(final, eid_of(state, bob_cub_oid)) == {:graveyard, :bob}
      assert zone_of_entity(final, eid_of(state, cub_oid)) == :gone
      assert Enum.any?(events, &match?(%Events.PlayerConceded{player_id: :alice}, &1))
    end

    test "the shared do_handle_player_departed clause records the prompted player as unpaid", %{
      store: store
    } do
      state = three_player_state()
      {cub_oid, state} = put_perm(state, store, "Bear Cub", :alice, :alice)
      {bob_cub_oid, state} = put_perm(state, store, "Bear Cub", :bob, :bob)

      effect =
        {:may_pay_cost, :controller, [{:sacrifice, :self, 1}],
         %{if_paid: nil, if_not_paid: {:destroy, {:slot, :t1}}}}

      ctx = %{
        controller_id: :alice,
        source_object_id: cub_oid,
        targets: %{t1: [{:object, bob_cub_oid}]}
      }

      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may} = pr, paused, []} =
               VM.run(state, effect, ctx)

      # Mark Alice lost (as CR 800.4a departure does) and resume her prompt directly.
      lost = put_in(paused.players[:alice].lost?, true)
      {VM, :handle_optional_named_cost, meta} = pr.continuation

      assert {:ok, final, _events} =
               VM.handle_player_departed(lost, pr, :handle_optional_named_cost, meta, [])

      assert zone_of_entity(final, eid_of(state, bob_cub_oid)) == {:graveyard, :bob}
    end

    test "another player departing can take the named object out of the game (CR 800.4a)", %{
      store: store
    } do
      state = three_player_state()
      # Bob's creature, stolen by Alice: the named object is owned by the departing player.
      {stolen_oid, state} = put_perm(state, store, "Bear Cub", :bob, :alice)

      effect =
        {:may_pay_cost, :controller, [{:sacrifice, :self, 1}], %{if_paid: nil, if_not_paid: nil}}

      ctx = %{controller_id: :alice, source_object_id: stolen_oid}

      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may}, paused, []} =
               VM.run(state, effect, ctx)

      # Bob concedes: the stolen creature (owned by Bob) leaves the game immediately.
      assert {:ok, final, events} = Engine.handle_action(paused, :bob, :concede)

      assert final.status == :in_progress

      assert Enum.any?(
               events,
               &match?(%Events.OptionalActionDeclined{player_id: :alice, action: :sacrifice}, &1)
             )

      assert zone_of_entity(final, eid_of(state, stolen_oid)) == :gone
      assert final.pending_prompt == nil
    end

    test "a named move whose object changed controller before the answer is :illegal_may_choice",
         %{store: store, token_index: ti} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{"battlefield" => [%{"cub" => "Bear Cub"}]},
            "bob" => %{}
          },
          store,
          ti
        )

      cub_oid = live_oid(state, labels, "cub")

      effect =
        {:choose_and_move, :controller, :battlefield, :self, :hand,
         %{min: 0, max: 1, prompt_reason: :return}}

      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may} = pr, _state1, []} =
               VM.run(state, effect, ctx_for(cub_oid))

      {EachPlayer, :handle_answer, meta} = pr.continuation

      # Control changed between the prompt and the answer (CR 701.21a / CR 800.4a): the
      # object is no longer a candidate of Alice's move, so "yes" is illegal (CR 608.2d).
      stolen = put_in(state.objects[cub_oid].controller_id, :bob)

      assert {:error, :illegal_may_choice} = EachPlayer.handle_answer(stolen, pr, true, meta)
    end

    test "a queued payer who concedes is unpaid; a non-payer-bound if_not_paid still runs", %{
      store: store
    } do
      state = three_player_state()
      {acard_oid, state} = put_perm(state, store, "Dispel", :alice, :alice, zone: {:hand, :alice})
      {_bcard_oid, state} = put_perm(state, store, "Dispel", :bob, :bob, zone: {:hand, :bob})
      {ccub_oid, state} = put_perm(state, store, "Bear Cub", :carol, :carol)
      {ccard_oid, state} = put_perm(state, store, "Dispel", :carol, :carol, zone: {:hand, :carol})
      {_acub_oid, state} = put_perm(state, store, "Bear Cub", :alice, :alice)

      # Every player may discard a card; the `if_not_paid` branch is not payer-bound.
      effect =
        {:may_pay_cost, :each_player, [{:discard, :card, 1}],
         %{if_paid: nil, if_not_paid: {:destroy, {:slot, :t1}}, bind_players?: false}}

      ctx = %{
        controller_id: :alice,
        source_object_id: 999_999,
        targets: %{t1: [{:object, ccub_oid}]}
      }

      assert {:awaiting_input, :alice, %Prompt{kind: :discard}, paused, []} =
               VM.run(state, effect, ctx)

      # Bob concedes while Alice holds the prompt (CR 104.3a).
      lost_bob = put_in(paused.players[:bob].lost?, true)

      # Alice pays; the frame reaches Bob, who has left the game: CR 800.4f records him as
      # unpaid, and Carol is prompted next.
      assert {:awaiting_input, :carol, %Prompt{kind: :discard}, paused2, []} =
               Engine.handle_action(lost_bob, :alice, {:respond, [acard_oid]})

      # Carol pays; at settlement the departed queued payer counts as unpaid, so the
      # non-payer-bound `if_not_paid` executes and destroys Carol's creature.
      assert {:ok, final, _events} =
               Engine.handle_action(paused2, :carol, {:respond, [ccard_oid]})

      assert zone_of_entity(final, eid_of(state, ccub_oid)) == {:graveyard, :carol}
    end

    test "another player departing keeps a named-cost prompt with the pruned branch accumulator",
         %{
           store: store
         } do
      state = three_player_state()
      {cub_oid, state} = put_perm(state, store, "Bear Cub", :alice, :alice)

      effect =
        {:may_pay_cost, :controller, [{:sacrifice, :self, 1}], %{if_paid: nil, if_not_paid: nil}}

      ctx = ctx_for(cub_oid)

      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may}, paused, []} =
               VM.run(state, effect, ctx)

      # Carol is a queued payer of the effect and departs: her departure prunes her from
      # the branch and records her as unpaid (CR 800.4f / D17), and the kept prompt carries
      # the pruned accumulator.
      {VM, :handle_optional_named_cost, meta} = paused.pending_prompt.continuation

      meta_with_queued = %{meta | branch_acc: %{meta.branch_acc | more_pids: [:carol]}}

      prompt = %{
        paused.pending_prompt
        | continuation: {VM, :handle_optional_named_cost, meta_with_queued}
      }

      carol_lost = put_in(paused.players[:carol].lost?, true)

      assert {:awaiting_input, :alice, updated, _state, []} =
               VM.handle_other_player_departed(
                 carol_lost,
                 prompt,
                 :handle_optional_named_cost,
                 {:carol, meta_with_queued},
                 []
               )

      {VM, :handle_optional_named_cost, meta2} = updated.continuation
      assert meta2.branch_acc.more_pids == []
      assert :carol in meta2.branch_acc.unpaid_pids
    end

    test "another player departing keeps a named-move prompt with pruned remaining players", %{
      store: store
    } do
      state = three_player_state()
      {cub_oid, state} = put_perm(state, store, "Bear Cub", :alice, :alice)

      effect =
        {:choose_and_move, :controller, :battlefield, :self, :hand,
         %{min: 0, max: 1, prompt_reason: :return}}

      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may}, paused, []} =
               VM.run(state, effect, ctx_for(cub_oid))

      {EachPlayer, :handle_answer, meta} = paused.pending_prompt.continuation
      meta_with_queued = %{meta | waiting: [{:carol, nil}]}

      prompt = %{
        paused.pending_prompt
        | continuation: {EachPlayer, :handle_answer, meta_with_queued}
      }

      carol_lost = put_in(paused.players[:carol].lost?, true)

      assert {:awaiting_input, :alice, updated, _state, []} =
               EachPlayer.handle_other_player_departed(
                 carol_lost,
                 prompt,
                 :handle_answer,
                 {:carol, meta_with_queued},
                 []
               )

      {EachPlayer, :handle_answer, meta2} = updated.continuation
      assert meta2.waiting == []
    end

    test "another player conceding auto-declines a :may option whose named object leaves the game",
         %{
           store: store
         } do
      state = three_player_state()
      {cub_oid, state} = put_perm(state, store, "Bear Cub", :bob, :alice)

      {aura_oid, state} =
        put_perm(state, store, "Mortal Obstinacy", :alice, :alice, attached_to: cub_oid)

      # "You may return the enchanted creature to its owner's hand": the enchanted creature
      # is owned by Bob and controlled by Alice; the Aura is Alice's source.
      effect =
        {:may, :controller,
         {:choose_and_move, :controller, :battlefield, :attached, :hand, %{min: 1, max: 1}}}

      ctx = %{controller_id: :alice, source_object_id: aura_oid}

      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may}, paused, []} =
               VM.run(state, effect, ctx)

      # Bob concedes: the creature he owns leaves the game immediately (CR 800.4a), so
      # Alice's pending option became illegal — auto-decline (CR 608.2d) and clear the prompt.
      assert {:ok, final, events} = Engine.handle_action(paused, :bob, :concede)

      assert Enum.any?(
               events,
               &match?(%Events.OptionalActionDeclined{player_id: :alice, action: :move_zone}, &1)
             )

      assert final.pending_prompt == nil
      assert zone_of_entity(final, eid_of(state, cub_oid)) == :gone
    end
  end

  # ============================================================================
  # 7b. Third-round review fixes: single decision under :may, guard parity (CR 608.2d)
  # ============================================================================

  describe ":may supplies the single optional decision (CR 608.2d)" do
    test "a named :choose_and_move with :may_player subject under :may asks :confirm_may once", %{
      store: store,
      token_index: ti
    } do
      {state, labels} =
        build_state(
          %{
            "alice" => %{"battlefield" => [%{"cub" => "Bear Cub"}]},
            "bob" => %{}
          },
          store,
          ti
        )

      cub_oid = live_oid(state, labels, "cub")

      # `:min` omitted (defaults to 0) and subject `:may_player`: the `:may` wrapper is the
      # one decision — accepting must move the object with no second `may` prompt.
      effect =
        {:may, :controller,
         {:choose_and_move, :may_player, :battlefield, :self, :hand,
          %{max: 1, prompt_reason: :return}}}

      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may} = pr, state1, []} =
               VM.run(state, effect, ctx_for(cub_oid))

      {EachPlayer, :handle_answer, meta} = pr.continuation

      assert {:ok, state_true, _events} = EachPlayer.handle_answer(state1, pr, true, meta)
      assert state_true.pending_prompt == nil
      assert zone_of_entity(state_true, labels["cub"]) == {:hand, :alice}
    end

    test "a named :choose_and_move inside :seq under :may asks :confirm_may once", %{
      store: store,
      token_index: ti
    } do
      {state, labels} =
        build_state(
          %{
            "alice" => %{"battlefield" => [%{"cub" => "Bear Cub"}]},
            "bob" => %{}
          },
          store,
          ti
        )

      cub_oid = live_oid(state, labels, "cub")

      effect =
        {:may, :controller,
         {:seq,
          [
            {:choose_and_move, :controller, :battlefield, :self, :hand,
             %{max: 1, prompt_reason: :return}},
            {:draw_cards, :controller, 1}
          ]}}

      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may} = pr, state1, []} =
               VM.run(state, effect, ctx_for(cub_oid))

      {EachPlayer, :handle_answer, meta} = pr.continuation

      assert {:ok, state_true, _events} = EachPlayer.handle_answer(state1, pr, true, meta)
      assert state_true.pending_prompt == nil
      assert zone_of_entity(state_true, labels["cub"]) == {:hand, :alice}
    end

    test "the :may guard refuses a named move with max: 0 instead of offering it", %{
      store: store,
      token_index: ti
    } do
      {state, labels} =
        build_state(
          %{
            "alice" => %{"battlefield" => [%{"cub" => "Bear Cub"}]},
            "bob" => %{}
          },
          store,
          ti
        )

      cub_oid = live_oid(state, labels, "cub")

      # IR the Validator would reject (`max: 0`): the runtime guard must still treat the
      # option as illegal — no prompt, auto-decline only (CR 608.2d), matching
      # `gather_choose_and_move_choices/6`'s `eff_max == 0` skip.
      effect =
        {:may, :controller,
         {:choose_and_move, :controller, :battlefield, :self, :hand, %{min: 1, max: 0}}}

      assert {:ok, _state,
              [%Events.OptionalActionDeclined{player_id: :alice, action: :move_zone}]} =
               VM.run(state, effect, ctx_for(cub_oid))
    end

    test "a :let-wrapped named :choose_and_move producer under :may asks :confirm_may once", %{
      store: store,
      token_index: ti
    } do
      {state, labels} =
        build_state(
          %{
            "alice" => %{"battlefield" => [%{"cub" => "Bear Cub"}]},
            "bob" => %{}
          },
          store,
          ti
        )

      cub_oid = live_oid(state, labels, "cub")

      effect =
        {:may, :controller,
         {:let, :moved,
          {:choose_and_move, :controller, :battlefield, :self, :hand,
           %{max: 1, prompt_reason: :return}}, {:change_life, :gain, :controller, 2}}}

      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may} = pr, state1, []} =
               VM.run(state, effect, ctx_for(cub_oid))

      {EachPlayer, :handle_answer, meta} = pr.continuation

      # Accepting the single :may prompt must move the named object and run the :let body
      # directly — never emit a second :confirm_may (CR 608.2d).
      assert {:ok, state_true, _events} = EachPlayer.handle_answer(state1, pr, true, meta)
      assert state_true.pending_prompt == nil
      assert zone_of_entity(state_true, labels["cub"]) == {:hand, :alice}
      assert state_true.players[:alice].life == 22
    end

    test "a :let body with an optional named :choose_and_move under :may keeps its own :confirm_may",
         %{store: store, token_index: ti} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{"battlefield" => [%{"cub" => "Bear Cub"}]},
            "bob" => %{}
          },
          store,
          ti
        )

      cub_oid = live_oid(state, labels, "cub")

      # Outer :may guards the :let producer (gain life); the :let body is an intentionally
      # optional (default min: 0) named :choose_and_move that must still prompt after the
      # outer :may is accepted.
      effect =
        {:may, :controller,
         {:let, :unused, {:change_life, :gain, :controller, 1},
          {:choose_and_move, :controller, :battlefield, :self, :hand,
           %{max: 1, prompt_reason: :return}}}}

      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may} = pr1, state1, []} =
               VM.run(state, effect, ctx_for(cub_oid))

      {EachPlayer, :handle_answer, meta1} = pr1.continuation

      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may} = pr2, state2, _events1} =
               EachPlayer.handle_answer(state1, pr1, true, meta1)

      assert state2.players[:alice].life == 21
      assert {EachPlayer, :handle_answer, meta2} = pr2.continuation

      assert {:ok, state_declined, _events2} =
               EachPlayer.handle_answer(state2, pr2, false, meta2)

      assert state_declined.pending_prompt == nil
      assert zone_of_entity(state_declined, labels["cub"]) == :battlefield
    end

    test "a multi-player :may with :controller-subject named :choose_and_move asks :confirm_may once",
         %{store: store, token_index: ti} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{"battlefield" => [%{"cub" => "Bear Cub"}]},
            "bob" => %{}
          },
          store,
          ti
        )

      cub_oid = live_oid(state, labels, "cub")

      # `bind_may_players/4` rebinds `:controller` to the consenting `:may` player when the
      # inner op does not explicitly reference `:each_player` or `:may_player`; min must be
      # raised to 1 so Alice is not prompted a second time after answering `true`.
      effect =
        {:may, :each_player,
         {:choose_and_move, :controller, :battlefield, :self, :hand,
          %{max: 1, prompt_reason: :return}}}

      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may} = pr, state1, []} =
               VM.run(state, effect, ctx_for(cub_oid))

      {EachPlayer, :handle_answer, meta} = pr.continuation

      # Bob does not control the Bear Cub so Bob auto-declines; Alice's `true` moves it
      # directly with no second `:confirm_may`.
      assert {:ok, state_true, events} = EachPlayer.handle_answer(state1, pr, true, meta)
      assert state_true.pending_prompt == nil
      assert zone_of_entity(state_true, labels["cub"]) == {:hand, :alice}

      assert Enum.any?(
               events,
               &match?(%Events.OptionalActionDeclined{player_id: :bob, action: :move_zone}, &1)
             )
    end

    test "forcing min on a named :choose_and_move under :may never lowers min >= 2 to 1", %{
      store: store,
      token_index: ti
    } do
      {state, labels} =
        build_state(
          %{
            "alice" => %{"battlefield" => [%{"cub" => "Bear Cub"}]},
            "bob" => %{}
          },
          store,
          ti
        )

      cub_oid = live_oid(state, labels, "cub")

      # Direct same-subject clause AND generic clause (`:may_player` / `:let` / `:seq`):
      # a single named object can never satisfy `min: 2`, so CR 608.2d must auto-decline.
      for inner_subj <- [:controller, :may_player] do
        effect =
          {:may, :controller,
           {:choose_and_move, inner_subj, :battlefield, :self, :hand, %{min: 2, max: 2}}}

        assert {:ok, _state,
                [%Events.OptionalActionDeclined{player_id: :alice, action: :move_zone}]} =
                 VM.run(state, effect, ctx_for(cub_oid))
      end
    end

    test "single-player :may instructing another player checks that player's candidates", %{
      store: store,
      token_index: ti
    } do
      {state, labels} =
        build_state(
          %{
            "alice" => %{"battlefield" => [%{"alice_cub" => "Bear Cub"}]},
            "bob" => %{"battlefield" => [%{"bob_cub" => "Bear Cub"}]}
          },
          store,
          ti
        )

      alice_cub = live_oid(state, labels, "alice_cub")
      bob_cub = live_oid(state, labels, "bob_cub")

      # Alice decides whether target player Bob moves `:self` (which Bob controls):
      # must check Bob's candidates (legal -> prompt Alice, and `true` returns Bob's cub).
      legal_effect =
        {:may, :controller,
         {:choose_and_move, {:slot, :t1}, :battlefield, :self, :hand,
          %{min: 1, max: 1, prompt_reason: :return}}}

      legal_ctx = %{
        controller_id: :alice,
        source_object_id: bob_cub,
        targets: %{t1: [{:player, :bob}]}
      }

      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may} = pr, state1, []} =
               VM.run(state, legal_effect, legal_ctx)

      {EachPlayer, :handle_answer, meta} = pr.continuation
      assert {:ok, state_true, _events} = EachPlayer.handle_answer(state1, pr, true, meta)
      assert zone_of_entity(state_true, labels["bob_cub"]) == {:hand, :bob}

      # Alice decides whether target player Bob moves `:self` (which Alice controls, not Bob):
      # must check Bob's candidates (empty -> auto-decline, never offer an impossible choice).
      impossible_ctx = %{
        controller_id: :alice,
        source_object_id: alice_cub,
        targets: %{t1: [{:player, :bob}]}
      }

      assert {:ok, _state,
              [%Events.OptionalActionDeclined{player_id: :alice, action: :move_zone}]} =
               VM.run(state, legal_effect, impossible_ctx)

      # Sibling paths: `:choose_and_sacrifice` and `:sacrifice_by` under `:may` resolve the
      # instructed player (`{:slot, :t1}`) rather than the deciding player (`:alice`).
      for {sac_op, expected_action} <- [
            {{:choose_and_sacrifice, {:slot, :t1}, :self, 1}, :sacrifice},
            {{:sacrifice_by, {:slot, :t1}, :self}, :sacrifice_by}
          ] do
        sac_effect = {:may, :controller, sac_op}

        assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may}, _paused, []} =
                 VM.run(state, sac_effect, legal_ctx)

        assert {:ok, _state,
                [%Events.OptionalActionDeclined{player_id: :alice, action: ^expected_action}]} =
                 VM.run(state, sac_effect, impossible_ctx)
      end
    end
  end

  # ============================================================================
  # 8. Serialization round-trip while paused (D16: serializable state)
  # ============================================================================

  describe "binary serialization while paused" do
    test "term_to_binary/binary_to_term round-trips at handle_optional_named_cost", %{
      store: store,
      token_index: ti
    } do
      {state, labels} =
        build_state(
          %{
            "alice" => %{"battlefield" => [%{"cub" => "Bear Cub"}]},
            "bob" => %{}
          },
          store,
          ti
        )

      cub_oid = live_oid(state, labels, "cub")

      effect =
        {:may_pay_cost, :controller, [{:sacrifice, :self, 1}], %{if_paid: nil, if_not_paid: nil}}

      ctx = ctx_for(cub_oid)

      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may}, paused, []} =
               VM.run(state, effect, ctx)

      restored = :erlang.binary_to_term(:erlang.term_to_binary(paused), [:safe])

      assert restored == paused
      assert restored.objects[cub_oid].zone == :battlefield

      # The deserialized prompt carries the expected continuation, and resuming it through
      # the engine pays the sacrifice and clears the prompt (D16: serializable state).
      assert %Prompt{
               kind: :confirm_may,
               player_id: :alice,
               continuation: {VM, :handle_optional_named_cost, _meta}
             } = restored.pending_prompt

      assert {:ok, resumed, _events} = Engine.handle_action(restored, :alice, {:respond, true})
      assert resumed.pending_prompt == nil
      assert zone_of_entity(resumed, labels["cub"]) == {:graveyard, :alice}
    end

    test "term_to_binary/binary_to_term round-trips at handle_optional_named_move", %{
      store: store,
      token_index: ti
    } do
      {state, labels} =
        build_state(
          %{
            "alice" => %{"battlefield" => [%{"cub" => "Bear Cub"}]},
            "bob" => %{}
          },
          store,
          ti
        )

      cub_oid = live_oid(state, labels, "cub")

      effect =
        {:choose_and_move, :controller, :battlefield, :self, :hand,
         %{min: 0, max: 1, prompt_reason: :return}}

      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may}, paused, []} =
               VM.run(state, effect, ctx_for(cub_oid))

      restored = :erlang.binary_to_term(:erlang.term_to_binary(paused), [:safe])

      assert restored == paused
      assert restored.objects[cub_oid].zone == :battlefield

      # Resume the deserialized prompt through the engine: the move completes and the
      # prompt clears (D16: serializable state).
      assert %Prompt{
               kind: :confirm_may,
               player_id: :alice,
               continuation: {EachPlayer, :handle_answer, %{question: EachPlayer.ChooseAndMove}}
             } = restored.pending_prompt

      assert {:ok, resumed, _events} =
               Engine.handle_action(restored, :alice, {:respond, true})

      assert resumed.pending_prompt == nil
      assert zone_of_entity(resumed, labels["cub"]) == {:hand, :alice}
    end
  end

  # ============================================================================
  # 9. Adapter-level strictness: wrong keys refused in both directions
  # ============================================================================

  describe "oracle adapter strictness (SCENARIOS.md: may vs. sacrifice)" do
    test "a named-object sacrifice refuses `sacrifice` as unused and `may` as unanswered", %{
      store: store,
      token_index: ti
    } do
      scenario = mortal_obstinacy_scenario()

      # Baseline: `may: false` / `may: true` answer the :confirm_may prompts.
      res = Runner.run_scenario(scenario, "t03.yaml", store, ti)
      assert res.status == :pass, "expected pass, got #{res.status}: #{res.reason}"

      # `sacrifice: []` on a named-object sacrifice: the `may` question goes unanswered.
      refused = replace_first_answer(scenario, "may", "sacrifice", [])
      res2 = Runner.run_scenario(refused, "t03.yaml", store, ti)
      assert res2.status == :fail
      assert res2.reason =~ "unanswered question: may"

      # `sacrifice: []` paired with `may: false`: `sacrifice` is an unused answer.
      both = add_to_first_answer(scenario, "may", "sacrifice", [])
      res3 = Runner.run_scenario(both, "t03.yaml", store, ti)
      assert res3.status == :fail
      assert res3.reason =~ "unused"
    end

    test "an object-picking sacrifice refuses `may` as unused and as unanswered", %{
      store: store,
      token_index: ti
    } do
      scenario =
        oracle_scenario("redcap-gutter-dweller.yaml", "upkeep-decline-sacrifice-does-nothing")

      res = Runner.run_scenario(scenario, "t03.yaml", store, ti)
      assert res.status == :pass, "expected pass, got #{res.status}: #{res.reason}"

      # `may: false` on an object-picking sacrifice: the `sacrifice` question goes unanswered.
      refused = replace_first_answer(scenario, "sacrifice", "may", false)
      res2 = Runner.run_scenario(refused, "t03.yaml", store, ti)
      assert res2.status == :fail
      assert res2.reason =~ "unanswered question: sacrifice"

      # `may: false` paired with `sacrifice: []`: `may` is an unused answer.
      both = add_to_first_answer(scenario, "sacrifice", "may", false)
      res3 = Runner.run_scenario(both, "t03.yaml", store, ti)
      assert res3.status == :fail
      assert res3.reason =~ "unused"
    end
  end

  # --- Held-file scenario helpers ---------------------------------------------

  # Inlined verbatim from data/pass/t03/held/mortal-obstinacy.yaml (scenario
  # "decide-sacrifice-on-resolution-decline-then-accept"). `/data/` is gitignored (D7), so
  # the test must not read files outside the committed tree.
  defp mortal_obstinacy_scenario do
    %{
      "id" => "decide-sacrifice-on-resolution-decline-then-accept",
      "setup" => %{
        "alice" => %{
          "battlefield" => [
            %{"cub" => "Bear Cub"},
            %{"obstinacy" => %{"card" => "Mortal Obstinacy", "attached_to" => "cub"}}
          ]
        },
        "bob" => %{"battlefield" => [%{"anthem" => "Anthem of Champions"}]}
      },
      "steps" => [
        %{"attack" => ["cub"]},
        %{
          "pass_until" => "combat_damage",
          "choices" => %{
            "alice" => %{
              "trigger_targets" => [%{"trigger" => "obstinacy", "targets" => ["anthem"]}]
            }
          }
        },
        %{
          "expect" => %{
            "bob" => %{"life" => 17},
            "obstinacy" => %{"zone" => "battlefield", "attached_to" => "cub"},
            "cub" => %{"power" => 3, "toughness" => 3},
            "stack" => [%{"trigger" => "obstinacy"}]
          }
        },
        %{"pass_until" => "stack_empty", "choices" => %{"alice" => %{"may" => false}}},
        %{
          "expect" => %{
            "obstinacy" => %{"zone" => "battlefield", "attached_to" => "cub"},
            "anthem" => %{"zone" => "battlefield"},
            "cub" => %{"power" => 3, "toughness" => 3}
          }
        },
        %{"pass_until" => "precombat_main"},
        %{"pass_until" => "precombat_main"},
        %{"attack" => ["cub"]},
        %{
          "pass_until" => "combat_damage",
          "choices" => %{
            "alice" => %{
              "trigger_targets" => [%{"trigger" => "obstinacy", "targets" => ["anthem"]}]
            }
          }
        },
        %{"pass_until" => "stack_empty", "choices" => %{"alice" => %{"may" => true}}},
        %{
          "expect" => %{
            "bob" => %{"life" => 14},
            "obstinacy" => %{"zone" => "graveyard"},
            "anthem" => %{"zone" => "graveyard"},
            "cub" => %{"power" => 2, "toughness" => 2}
          }
        }
      ]
    }
  end

  defp oracle_scenario(file, id) do
    path = Path.join(["oracle", "scenarios", "cards", file])
    load_scenario(path, file, id)
  end

  defp load_scenario(path, file, id) do
    {:ok, yaml} = YamlElixir.read_from_file(path)

    Enum.find(yaml["scenarios"], &(&1["id"] == id)) ||
      raise("scenario #{id} not found in #{file}")
  end

  # Replace the first answer under `from_key` in the scenario's choices with
  # `to_key` => `value` (the original key is removed, so the question `to_key`
  # should answer goes unanswered).
  defp replace_first_answer(scenario, from_key, to_key, value) do
    transform_first_answer(scenario, from_key, fn choices ->
      choices
      |> Map.delete(from_key)
      |> Map.put(to_key, value)
    end)
  end

  # Add `to_key` => `value` beside the first answer under `from_key` in the
  # scenario's choices, so the wrong key stays in the pool as an unused answer.
  defp add_to_first_answer(scenario, from_key, to_key, value) do
    transform_first_answer(scenario, from_key, fn choices -> Map.put(choices, to_key, value) end)
  end

  defp transform_first_answer(scenario, from_key, fun) do
    {steps, _seen?} =
      Enum.map_reduce(scenario["steps"], false, fn step, seen? ->
        if seen? or not has_answer?(step, from_key) do
          {step, seen?}
        else
          {update_step_answer(step, from_key, fun), true}
        end
      end)

    Map.put(scenario, "steps", steps)
  end

  defp has_answer?(step, from_key) do
    Enum.any?(Map.values(step["choices"] || %{}), &Map.has_key?(&1, from_key))
  end

  defp update_step_answer(step, from_key, fun) do
    updates =
      for {pid, choices} <- step["choices"] || [], Map.has_key?(choices, from_key), into: %{} do
        {pid, fun.(choices)}
      end

    put_in(step, ["choices"], Map.merge(step["choices"] || %{}, updates))
  end
end
