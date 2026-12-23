defmodule Preme.GameStartTest do
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.CardStore
  alias Preme.ContinuousEffect
  alias Preme.Deck.Pool
  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.Projection
  alias Preme.Prompt
  alias Preme.TargetSpec
  alias Preme.TestCardStore
  alias Preme.Zones

  setup_all do
    store = TestCardStore.default!()
    {:ok, plains} = CardStore.fetch_by_name(store, "Plains")
    {:ok, forest} = CardStore.fetch_by_name(store, "Forest")
    {:ok, island} = CardStore.fetch_by_name(store, "Island")
    {:ok, bear} = CardStore.fetch_by_name(store, "Bear Cub")
    {:ok, axe} = CardStore.fetch_by_name(store, "Leyline Axe")

    {:ok, store: store, plains: plains, forest: forest, island: island, bear: bear, axe: axe}
  end

  defp deck_of(card_def, count), do: List.duplicate(card_def, count)

  defp assert_round_trip(state) do
    bin = GameState.to_binary(state)
    assert {:ok, restored} = GameState.from_binary(bin)
    assert restored == state
  end

  describe "Engine.new_game/1 validation" do
    test "rejects invalid turn_order, decks, seed, chooser, player_names, and predefined_tokens",
         %{plains: plains, store: store} do
      d20 = deck_of(plains, 20)
      base = %{turn_order: [:alice, :bob], decks: %{alice: d20, bob: d20}, seed: 42}

      assert {:error, :invalid_new_game_spec} = Engine.new_game(:not_a_map)
      assert {:error, :invalid_turn_order} = Engine.new_game(%{base | turn_order: [:alice]})

      assert {:error, :invalid_turn_order} =
               Engine.new_game(%{base | turn_order: [:alice | :bob]})

      assert {:error, :duplicate_player_id} =
               Engine.new_game(%{base | turn_order: [:alice, :alice]})

      assert {:error, :invalid_turn_order} = Engine.new_game(%{base | turn_order: [nil, :bob]})

      assert {:error, :invalid_turn_order} =
               Engine.new_game(%{base | turn_order: [:spectator, :bob]})

      assert {:error, :invalid_turn_order} = Engine.new_game(%{base | turn_order: [true, :bob]})
      assert {:error, :invalid_turn_order} = Engine.new_game(%{base | turn_order: [false, :bob]})
      assert {:error, :invalid_turn_order} = Engine.new_game(%{base | turn_order: ["", :bob]})

      assert {:error, {:missing_deck, [:bob]}} =
               Engine.new_game(%{base | decks: %{alice: d20}})

      assert {:error, {:unknown_deck_player, [:carol]}} =
               Engine.new_game(%{base | decks: %{alice: d20, bob: d20, carol: d20}})

      assert {:error, {:invalid_deck, :alice}} =
               Engine.new_game(%{base | decks: %{alice: [plains | plains], bob: d20}})

      unsupported = %{plains | supported?: false}
      token_def = Map.fetch!(CardStore.predefined_tokens(store), :treasure)

      emblem_def = %CardDefinition{
        oracle_id: "e1",
        name: "Test Emblem",
        layout: "emblem",
        supported?: true
      }

      conspiracy_def = %{plains | types: [:conspiracy]}
      attraction_def = %{plains | types: [:artifact], subtypes: ["Attraction"]}
      contraption_def = %{plains | types: [:artifact], subtypes: ["Contraption"]}

      for bad_card <- [
            unsupported,
            token_def,
            emblem_def,
            conspiracy_def,
            attraction_def,
            contraption_def
          ] do
        assert {:error, {:invalid_deck_card, :alice, ^bad_card}} =
                 Engine.new_game(%{base | decks: %{alice: [bad_card], bob: d20}})
      end

      assert {:error, :invalid_seed} = Engine.new_game(%{base | seed: "not_a_seed"})

      assert {:error, {:invalid_chooser, :carol}} =
               Engine.new_game(Map.put(base, :chooser, :carol))

      assert {:error, :invalid_player_names} =
               Engine.new_game(Map.put(base, :player_names, %{carol: "Carol"}))

      assert {:error, :invalid_player_names} =
               Engine.new_game(Map.put(base, :player_names, %{alice: ""}))

      assert {:error, :invalid_predefined_tokens} =
               Engine.new_game(Map.put(base, :predefined_tokens, %{"treasure" => token_def}))

      assert {:error, :invalid_predefined_tokens} =
               Engine.new_game(Map.put(base, :predefined_tokens, %{treasure: :bad}))
    end

    test "begin_game/1 rejects a new_game state with a pending prompt, and in-game actions are rejected",
         %{plains: plains} do
      d20 = deck_of(plains, 20)

      assert {:awaiting_input, :alice, %Prompt{kind: :choose_starting_player}, state, []} =
               Engine.new_game(%{
                 turn_order: [:alice, :bob],
                 decks: %{alice: d20, bob: d20},
                 seed: 1,
                 chooser: :alice
               })

      assert {:error, :prompt_pending} = Engine.begin_game(state)
      assert {:error, :game_not_in_progress} = Engine.handle_action(state, :alice, :pass_priority)

      assert {:error, :wrong_prompt_player} =
               Engine.handle_action(state, :bob, {:respond, :alice})

      assert {:error, :invalid_starting_player} =
               Engine.handle_action(state, :alice, {:respond, :carol})
    end
  end

  describe "chooser without explicit override & determinism" do
    test "omitted chooser picks deterministically from PRNG and varies across seeds", %{
      plains: plains,
      forest: forest
    } do
      decks = %{alice: deck_of(plains, 20), bob: deck_of(forest, 20)}

      {:awaiting_input, c1, %Prompt{kind: :choose_starting_player}, s1, []} =
        Engine.new_game(%{turn_order: [:alice, :bob], decks: decks, seed: 7})

      {:awaiting_input, c2, %Prompt{kind: :choose_starting_player}, s2, []} =
        Engine.new_game(%{turn_order: [:alice, :bob], decks: decks, seed: 7})

      assert c1 == c2
      assert c1 in [:alice, :bob]
      assert s1 == s2

      choosers =
        for seed <- 0..30, uniq: true do
          {:awaiting_input, c, _, _, _} =
            Engine.new_game(%{turn_order: [:alice, :bob], decks: decks, seed: seed})

          c
        end

      assert MapSet.new(choosers) == MapSet.new([:alice, :bob])

      # Same seed + same answers -> identical post-mulligan game state.
      {:awaiting_input, p1a, %Prompt{kind: :mulligan_decision}, s1, _} =
        Engine.handle_action(s1, c1, {:respond, :bob})

      {:awaiting_input, p1b, %Prompt{kind: :mulligan_decision}, s2, _} =
        Engine.handle_action(s2, c2, {:respond, :bob})

      assert p1a == :bob and p1b == :bob
      assert s1 == s2
    end
  end

  describe "per-viewer projection & serialization across all pregame prompts" do
    test "Projection.for_player/2 redacts hands, libraries, and entity_ids for opponents and :spectator",
         %{plains: plains, forest: forest, axe: axe} do
      alice_deck = [axe | deck_of(plains, 6)]
      bob_deck = deck_of(forest, 10)

      # 1. :choose_starting_player
      {:awaiting_input, :alice, %Prompt{kind: :choose_starting_player}, s0, []} =
        Engine.new_game(%{
          turn_order: [:alice, :bob],
          decks: %{alice: alice_deck, bob: bob_deck},
          seed: 11,
          chooser: :alice
        })

      assert_round_trip(s0)

      v_alice0 = Projection.for_player(s0, :alice)
      v_bob0 = Projection.for_player(s0, :bob)
      v_spec0 = Projection.for_player(s0, :spectator)

      assert v_alice0.status == :pregame
      assert v_alice0.active_player_id == nil
      assert v_alice0.players[:alice].library == %{count: 7}
      assert v_alice0.players[:bob].library == %{count: 10}
      assert v_alice0.pending_prompt.kind == :choose_starting_player
      assert v_alice0.pending_prompt.options == %{players: [:alice, :bob]}

      assert v_bob0.pending_prompt == %{
               waiting_for: :alice,
               kind: :choose_starting_player,
               source: nil
             }

      assert v_spec0.pending_prompt == %{
               waiting_for: :alice,
               kind: :choose_starting_player,
               source: nil
             }

      assert v_spec0.players[:alice].hand == %{count: 0}
      assert v_spec0.players[:alice].library == %{count: 7}

      # 2. :mulligan_decision
      {:awaiting_input, :alice, %Prompt{kind: :mulligan_decision}, s1, evs1} =
        Engine.handle_action(s0, :alice, {:respond, :alice})

      assert_round_trip(s1)
      refute Enum.any?(evs1, &match?(%Events.CardsShown{}, &1))

      assert Enum.any?(
               evs1,
               &match?(%Events.StartingPlayerChosen{starting_player_id: :alice}, &1)
             )

      v_alice1 = Projection.for_player(s1, :alice)
      v_bob1 = Projection.for_player(s1, :bob)
      v_spec1 = Projection.for_player(s1, :spectator)

      assert length(v_alice1.players[:alice].hand) == 7
      assert v_alice1.players[:bob].hand == %{count: 7}
      assert v_alice1.players[:bob].library == %{count: 3}
      assert v_alice1.pending_prompt.kind == :mulligan_decision
      assert v_alice1.pending_prompt.options.hand_size == 7
      assert v_alice1.pending_prompt.options.bottom_count_if_mulligan == 1
      assert length(v_alice1.pending_prompt.options.hand) == 7
      assert Enum.all?(v_alice1.pending_prompt.options.hand, &(not Map.has_key?(&1, :entity_id)))

      assert v_bob1.pending_prompt == %{
               waiting_for: :alice,
               kind: :mulligan_decision,
               source: nil
             }

      assert v_bob1.players[:alice].hand == %{count: 7}
      assert length(v_bob1.players[:bob].hand) == 7

      assert v_spec1.pending_prompt == %{
               waiting_for: :alice,
               kind: :mulligan_decision,
               source: nil
             }

      assert v_spec1.players[:alice].hand == %{count: 7}
      assert v_spec1.players[:bob].hand == %{count: 7}

      # Invalid mulligan decision rejected without mutating state
      assert {:error, :invalid_mulligan_decision} =
               Engine.handle_action(s1, :alice, {:respond, :pass})

      # 3. :mulligan_bottom
      {:awaiting_input, :bob, %Prompt{kind: :mulligan_decision}, s2, _} =
        Engine.handle_action(s1, :alice, {:respond, :mulligan})

      {:awaiting_input, :alice, %Prompt{kind: :mulligan_bottom} = bot_pr, s3, evs3} =
        Engine.handle_action(s2, :bob, {:respond, :keep})

      assert_round_trip(s3)
      refute Enum.any?(evs3, &match?(%Events.CardsShown{}, &1))

      v_alice3 = Projection.for_player(s3, :alice)
      v_bob3 = Projection.for_player(s3, :bob)
      v_spec3 = Projection.for_player(s3, :spectator)

      assert v_alice3.pending_prompt.kind == :mulligan_bottom
      assert v_alice3.pending_prompt.options.count == 1
      assert v_alice3.pending_prompt.options.order == :top_to_bottom
      assert length(v_alice3.pending_prompt.options.hand) == 7
      assert Enum.all?(v_alice3.pending_prompt.options.hand, &(not Map.has_key?(&1, :entity_id)))
      assert v_bob3.pending_prompt == %{waiting_for: :alice, kind: :mulligan_bottom, source: nil}
      assert v_spec3.pending_prompt == %{waiting_for: :alice, kind: :mulligan_bottom, source: nil}

      # Invalid bottom answers rejected
      [first_oid | _] = bot_pr.options.hand

      assert {:error, :invalid_mulligan_bottom} =
               Engine.handle_action(s3, :alice, {:respond, :bad})

      assert {:error, :invalid_mulligan_bottom} =
               Engine.handle_action(s3, :alice, {:respond, [first_oid | first_oid]})

      # Pick a Plains (not Leyline Axe) to bottom so Leyline Axe stays in opening hand
      plains_card = Enum.find(v_alice3.pending_prompt.options.hand, &(&1.name == "Plains"))

      {:awaiting_input, :alice, %Prompt{kind: :mulligan_decision}, s4, evs4} =
        Engine.handle_action(s3, :alice, {:respond, [plains_card.object_id]})

      refute Enum.any?(evs4, &match?(%Events.CardsShown{}, &1))

      # 4. :opening_hand (CR 103.6: public prompt for every live player in turn order)
      {:awaiting_input, :alice, %Prompt{kind: :opening_hand, visibility: :public}, s5, _} =
        Engine.handle_action(s4, :alice, {:respond, :keep})

      assert_round_trip(s5)

      v_alice5 = Projection.for_player(s5, :alice)
      v_bob5 = Projection.for_player(s5, :bob)
      v_spec5 = Projection.for_player(s5, :spectator)

      assert v_alice5.pending_prompt.kind == :opening_hand
      assert length(v_alice5.pending_prompt.options.candidates) == 1

      assert Enum.all?(
               v_alice5.pending_prompt.options.candidates,
               &(not Map.has_key?(&1, :entity_id))
             )

      # CR 103.6 / CR 402.3 / D13: :opening_hand is :public for every live player; opponents
      # and spectators see only %{waiting_for, kind, source: nil} with no options or hand contents.
      assert v_bob5.pending_prompt == %{waiting_for: :alice, kind: :opening_hand, source: nil}
      assert v_spec5.pending_prompt == %{waiting_for: :alice, kind: :opening_hand, source: nil}

      # After Alice declines, Bob also receives :opening_hand (with candidates: []).
      {:awaiting_input, :bob, %Prompt{kind: :opening_hand, visibility: :public} = pb, s6, _} =
        Engine.handle_action(s5, :alice, {:respond, []})

      assert pb.options.candidates == []

      assert Projection.for_player(s6, :alice).pending_prompt == %{
               waiting_for: :bob,
               kind: :opening_hand,
               source: nil
             }

      assert Projection.for_player(s6, :spectator).pending_prompt == %{
               waiting_for: :bob,
               kind: :opening_hand,
               source: nil
             }

      assert {:error, :invalid_opening_hand_choice} =
               Engine.handle_action(s6, :bob, {:respond, [hd(pb.options.hand)]})

      {:ok, s7, _} = Engine.handle_action(s6, :bob, {:respond, []})
      assert Projection.for_player(s7, :alice).status == :in_progress
    end

    test "F2: :opening_hand leaks nothing to opponent or spectator when a player holds and declines an opening-hand card",
         %{plains: plains, forest: forest, axe: axe} do
      bob_deck = deck_of(forest, 10)
      alice_with_axe = [axe | deck_of(plains, 6)]
      alice_no_axe = deck_of(plains, 7)

      run_to_opening_hand = fn alice_deck ->
        {:awaiting_input, :alice, _, s, []} =
          Engine.new_game(%{
            turn_order: [:alice, :bob],
            decks: %{alice: alice_deck, bob: bob_deck},
            seed: 19,
            chooser: :alice
          })

        {:awaiting_input, :alice, %Prompt{kind: :mulligan_decision}, s, _} =
          Engine.handle_action(s, :alice, {:respond, :alice})

        {:awaiting_input, :bob, %Prompt{kind: :mulligan_decision}, s, _} =
          Engine.handle_action(s, :alice, {:respond, :keep})

        {:awaiting_input, :alice, %Prompt{kind: :opening_hand} = pa, s_alice_oh, _} =
          Engine.handle_action(s, :bob, {:respond, :keep})

        v_bob_during_a = Projection.for_player(s_alice_oh, :bob)
        v_spec_during_a = Projection.for_player(s_alice_oh, :spectator)

        {:awaiting_input, :bob, %Prompt{kind: :opening_hand} = pb, s_bob_oh, _} =
          Engine.handle_action(s_alice_oh, :alice, {:respond, []})

        v_bob_during_b = Projection.for_player(s_bob_oh, :bob)
        v_spec_during_b = Projection.for_player(s_bob_oh, :spectator)

        {:ok, s_t1, _} = Engine.handle_action(s_bob_oh, :bob, {:respond, []})
        v_bob_t1 = Projection.for_player(s_t1, :bob)
        v_spec_t1 = Projection.for_player(s_t1, :spectator)

        %{
          alice_candidates: length(pa.options.candidates),
          bob_prompt_id: pb.id,
          v_bob_during_a: v_bob_during_a,
          v_spec_during_a: v_spec_during_a,
          v_bob_during_b: v_bob_during_b,
          v_spec_during_b: v_spec_during_b,
          v_bob_t1: v_bob_t1,
          v_spec_t1: v_spec_t1
        }
      end

      with_axe = run_to_opening_hand.(alice_with_axe)
      without_axe = run_to_opening_hand.(alice_no_axe)

      assert with_axe.alice_candidates == 1
      assert without_axe.alice_candidates == 0

      # Bob's and spectator's views and prompt IDs are identical in both games!
      assert with_axe.bob_prompt_id == without_axe.bob_prompt_id
      assert with_axe.v_bob_during_a == without_axe.v_bob_during_a
      assert with_axe.v_spec_during_a == without_axe.v_spec_during_a
      assert with_axe.v_bob_during_b == without_axe.v_bob_during_b
      assert with_axe.v_spec_during_b == without_axe.v_spec_during_b
      assert with_axe.v_bob_t1 == without_axe.v_bob_t1
      assert with_axe.v_spec_t1 == without_axe.v_spec_t1
    end
  end

  describe "3-player game start (D17, CR 103.1, CR 103.5c, CR 103.8c, CR 800.4a)" do
    test "rotates turn_order cyclically, grants CR 103.5c free first mulligan, and does not skip Turn 1 draw",
         %{plains: plains, forest: forest, island: island} do
      decks = %{
        alice: deck_of(plains, 20),
        bob: deck_of(forest, 20),
        carol: deck_of(island, 20)
      }

      {:awaiting_input, :alice, %Prompt{kind: :choose_starting_player}, s, []} =
        Engine.new_game(%{
          turn_order: [:alice, :bob, :carol],
          decks: decks,
          seed: 5,
          chooser: :alice
        })

      # Alice picks Bob -> cyclic turn order becomes [:bob, :carol, :alice]
      {:awaiting_input, :bob, %Prompt{kind: :mulligan_decision} = bob_pr, s, _} =
        Engine.handle_action(s, :alice, {:respond, :bob})

      assert Projection.for_player(s, :bob).turn_order == [:bob, :carol, :alice]
      # CR 103.5c: 1st mulligan in 3-player bottoms 0 cards
      assert bob_pr.options.bottom_count_if_mulligan == 0

      # Round 1: Bob mulligans (free!), Carol keeps, Alice keeps
      {:awaiting_input, :carol, %Prompt{kind: :mulligan_decision}, s, _} =
        Engine.handle_action(s, :bob, {:respond, :mulligan})

      {:awaiting_input, :alice, %Prompt{kind: :mulligan_decision}, s, _} =
        Engine.handle_action(s, :carol, {:respond, :keep})

      # No :mulligan_bottom for Bob after his free 1st mulligan; goes straight to round 2 declaration
      {:awaiting_input, :bob, %Prompt{kind: :mulligan_decision} = bob_r2, s, _} =
        Engine.handle_action(s, :alice, {:respond, :keep})

      assert bob_r2.options.mulligans_taken == 1
      assert bob_r2.options.hand_size == 7
      assert bob_r2.options.bottom_count_if_mulligan == 1

      # Round 2: Bob mulligans again -> now bottoms 1 card (down to 6)
      {:awaiting_input, :bob, %Prompt{kind: :mulligan_bottom} = bot_pr, s, _} =
        Engine.handle_action(s, :bob, {:respond, :mulligan})

      assert bot_pr.options.count == 1
      [oid1 | _] = bot_pr.options.hand

      {:awaiting_input, :bob, %Prompt{kind: :mulligan_decision} = bob_r3, s, _} =
        Engine.handle_action(s, :bob, {:respond, [oid1]})

      assert bob_r3.options.hand_size == 6
      assert bob_r3.options.bottom_count_if_mulligan == 2

      # Bob keeps 6 -> CR 103.6 :opening_hand prompts in turn order [:bob, :carol, :alice]
      {:awaiting_input, :bob, %Prompt{kind: :opening_hand, options: %{candidates: []}}, s, _} =
        Engine.handle_action(s, :bob, {:respond, :keep})

      {:awaiting_input, :carol, %Prompt{kind: :opening_hand, options: %{candidates: []}}, s, _} =
        Engine.handle_action(s, :bob, {:respond, []})

      {:awaiting_input, :alice, %Prompt{kind: :opening_hand, options: %{candidates: []}}, s, _} =
        Engine.handle_action(s, :carol, {:respond, []})

      {:ok, s, _} = Engine.handle_action(s, :alice, {:respond, []})
      v = Projection.for_player(s, :bob)
      assert v.status == :in_progress
      assert v.turn_number == 1
      assert v.active_player_id == :bob
      assert v.priority_player_id == :bob
      assert v.phase == :beginning and v.step == :upkeep
      assert length(v.players[:bob].hand) == 6

      # CR 103.8c: All 3 players pass upkeep -> enters Bob's Turn 1 draw step (NOT skipped!)
      {:ok, s, _} = Engine.handle_action(s, :bob, :pass_priority)
      {:ok, s, _} = Engine.handle_action(s, :carol, :pass_priority)
      {:ok, s, _} = Engine.handle_action(s, :alice, :pass_priority)

      v_draw = Projection.for_player(s, :bob)
      assert v_draw.phase == :beginning and v_draw.step == :draw
      assert v_draw.active_player_id == :bob
      assert length(v_draw.players[:bob].hand) == 7
    end

    test "concession during pregame prompts preserves handle_action contract in 3-player and finishes in 2-player",
         %{plains: plains, forest: forest, island: island} do
      decks3 = %{
        alice: deck_of(plains, 20),
        bob: deck_of(forest, 20),
        carol: deck_of(island, 20)
      }

      # 3-player: non-chooser Carol concedes during :choose_starting_player -> returns {:awaiting_input, ...}
      {:awaiting_input, :alice, %Prompt{kind: :choose_starting_player}, s0, []} =
        Engine.new_game(%{
          turn_order: [:alice, :bob, :carol],
          decks: decks3,
          seed: 9,
          chooser: :alice
        })

      assert {:awaiting_input, :alice, %Prompt{kind: :choose_starting_player} = updated, s1, _} =
               Engine.handle_action(s0, :carol, :concede)

      assert updated.options.players == [:alice, :bob]

      assert {:error, :invalid_starting_player} =
               Engine.handle_action(s1, :alice, {:respond, :carol})

      # 3-player: chooser Alice concedes during :choose_starting_player -> CR 800.4h passes choice
      # deterministically to the next live player in turn order (:bob), without touching RNG.
      assert {:awaiting_input, :bob, %Prompt{kind: :choose_starting_player} = next_pr, s2, _} =
               Engine.handle_action(s0, :alice, :concede)

      assert next_pr.options.players == [:bob, :carol]
      assert s2.rng == s0.rng

      # 3-player: non-prompted Carol concedes during :mulligan_decision -> returns {:awaiting_input, ...}
      {:awaiting_input, :alice, %Prompt{kind: :mulligan_decision}, sm0, _} =
        Engine.handle_action(s0, :alice, {:respond, :alice})

      assert {:awaiting_input, :alice, %Prompt{kind: :mulligan_decision}, sm1, _} =
               Engine.handle_action(sm0, :carol, :concede)

      # Alice keeps, Bob keeps -> Carol is skipped, then :opening_hand for Alice and Bob, then Turn 1
      {:awaiting_input, :bob, %Prompt{kind: :mulligan_decision}, sm2, _} =
        Engine.handle_action(sm1, :alice, {:respond, :keep})

      {:awaiting_input, :alice, %Prompt{kind: :opening_hand}, sm3a, _} =
        Engine.handle_action(sm2, :bob, {:respond, :keep})

      {:awaiting_input, :bob, %Prompt{kind: :opening_hand}, sm3b, _} =
        Engine.handle_action(sm3a, :alice, {:respond, []})

      {:ok, sm3, _} = Engine.handle_action(sm3b, :bob, {:respond, []})
      assert Projection.for_player(sm3, :alice).status == :in_progress

      # 3-player: prompted player concedes during :mulligan_decision -> advances to next player
      assert {:awaiting_input, :bob, %Prompt{kind: :mulligan_decision}, _sm_next, _} =
               Engine.handle_action(sm0, :alice, :concede)

      # 3-player: concession during :mulligan_bottom (both non-prompted and prompted)
      {:awaiting_input, :bob, %Prompt{kind: :mulligan_decision}, mb, _} =
        Engine.handle_action(sm0, :alice, {:respond, :mulligan})

      {:awaiting_input, :carol, %Prompt{kind: :mulligan_decision}, mb, _} =
        Engine.handle_action(mb, :bob, {:respond, :mulligan})

      # Round 1 is free (CR 103.5c); take a 2nd mulligan so Alice & Bob reach :mulligan_bottom
      {:awaiting_input, :alice, %Prompt{kind: :mulligan_decision}, mb, _} =
        Engine.handle_action(mb, :carol, {:respond, :keep})

      {:awaiting_input, :bob, %Prompt{kind: :mulligan_decision}, mb, _} =
        Engine.handle_action(mb, :alice, {:respond, :mulligan})

      {:awaiting_input, :alice, %Prompt{kind: :mulligan_bottom}, mb, _} =
        Engine.handle_action(mb, :bob, {:respond, :mulligan})

      # Non-prompted Bob concedes while Alice is choosing bottom -> returns {:awaiting_input, :alice, ...}
      assert {:awaiting_input, :alice, %Prompt{kind: :mulligan_bottom}, _mb2, _} =
               Engine.handle_action(mb, :bob, :concede)

      # Prompted Alice concedes while choosing bottom -> advances directly to Bob's :mulligan_bottom
      assert {:awaiting_input, :bob, %Prompt{kind: :mulligan_bottom}, _mb3, _} =
               Engine.handle_action(mb, :alice, :concede)

      # 2-player: conceding during :choose_starting_player ends game immediately
      {:awaiting_input, :alice, _, s2p, []} =
        Engine.new_game(%{
          turn_order: [:alice, :bob],
          decks: %{alice: deck_of(plains, 20), bob: deck_of(forest, 20)},
          seed: 1,
          chooser: :alice
        })

      {:ok, ended, _} = Engine.handle_action(s2p, :alice, :concede)
      v_end = Projection.for_player(ended, :bob)
      assert v_end.status == :finished
      assert v_end.outcome == {:win, :bob}
    end
  end

  describe "small decks (< 7 cards, CR 121.4 / 704.5b)" do
    test "5-card deck loses on Turn 1 upkeep SBA and 0-card deck skips mulligan decision", %{
      plains: plains,
      forest: forest
    } do
      # 5-card deck vs 20-card deck
      {:awaiting_input, :alice, _, s, []} =
        Engine.new_game(%{
          turn_order: [:alice, :bob],
          decks: %{alice: deck_of(plains, 5), bob: deck_of(forest, 20)},
          seed: 3,
          chooser: :alice
        })

      {:awaiting_input, :alice, %Prompt{kind: :mulligan_decision} = p1, s, _} =
        Engine.handle_action(s, :alice, {:respond, :alice})

      assert p1.options.hand_size == 5

      {:awaiting_input, :bob, %Prompt{kind: :mulligan_decision}, s, _} =
        Engine.handle_action(s, :alice, {:respond, :keep})

      {:awaiting_input, :alice, %Prompt{kind: :opening_hand}, s, _} =
        Engine.handle_action(s, :bob, {:respond, :keep})

      {:awaiting_input, :bob, %Prompt{kind: :opening_hand}, s, _} =
        Engine.handle_action(s, :alice, {:respond, []})

      {:ok, s, _} = Engine.handle_action(s, :bob, {:respond, []})
      v = Projection.for_player(s, :bob)
      assert v.status == :finished
      assert v.outcome == {:win, :bob}
      assert v.phase == :beginning and v.step == :upkeep

      # 0-card deck vs 20-card deck: Alice is skipped from mulligan_decision (0 cards in hand)
      {:awaiting_input, :alice, _, s0, []} =
        Engine.new_game(%{
          turn_order: [:alice, :bob],
          decks: %{alice: [], bob: deck_of(forest, 20)},
          seed: 3,
          chooser: :alice
        })

      {:awaiting_input, :bob, %Prompt{kind: :mulligan_decision}, s0, _} =
        Engine.handle_action(s0, :alice, {:respond, :alice})

      {:awaiting_input, :alice, %Prompt{kind: :opening_hand, options: %{candidates: []}}, s0, _} =
        Engine.handle_action(s0, :bob, {:respond, :keep})

      {:awaiting_input, :bob, %Prompt{kind: :opening_hand, options: %{candidates: []}}, s0, _} =
        Engine.handle_action(s0, :alice, {:respond, []})

      {:ok, s0, _} = Engine.handle_action(s0, :bob, {:respond, []})
      v0 = Projection.for_player(s0, :bob)
      assert v0.status == :finished
      assert v0.outcome == {:win, :bob}

      # Both 0-card decks -> neither prompted for mulligan -> :opening_hand -> simultaneous loss -> :draw
      {:awaiting_input, :alice, _, sboth, []} =
        Engine.new_game(%{
          turn_order: [:alice, :bob],
          decks: %{alice: [], bob: []},
          seed: 3,
          chooser: :alice
        })

      {:awaiting_input, :alice, %Prompt{kind: :opening_hand, options: %{candidates: []}}, sboth,
       _} =
        Engine.handle_action(sboth, :alice, {:respond, :alice})

      {:awaiting_input, :bob, %Prompt{kind: :opening_hand, options: %{candidates: []}}, sboth, _} =
        Engine.handle_action(sboth, :alice, {:respond, []})

      {:ok, sboth, _} = Engine.handle_action(sboth, :bob, {:respond, []})
      vboth = Projection.for_player(sboth, :spectator)
      assert vboth.status == :finished
      assert vboth.outcome == :draw
    end
  end

  describe "Batch A audit regression tests (F1, F4, F5)" do
    test "F1: non-prompted player conceding during :opening_hand returns {:awaiting_input, ...} and prunes remaining_players",
         %{plains: plains, forest: forest, island: island} do
      decks3 = %{
        alice: deck_of(plains, 20),
        bob: deck_of(forest, 20),
        carol: deck_of(island, 20)
      }

      {:awaiting_input, :alice, %Prompt{kind: :choose_starting_player}, s, []} =
        Engine.new_game(%{
          turn_order: [:alice, :bob, :carol],
          decks: decks3,
          seed: 12,
          chooser: :alice
        })

      {:awaiting_input, :alice, %Prompt{kind: :mulligan_decision}, s, _} =
        Engine.handle_action(s, :alice, {:respond, :alice})

      {:awaiting_input, :bob, %Prompt{kind: :mulligan_decision}, s, _} =
        Engine.handle_action(s, :alice, {:respond, :keep})

      {:awaiting_input, :carol, %Prompt{kind: :mulligan_decision}, s, _} =
        Engine.handle_action(s, :bob, {:respond, :keep})

      {:awaiting_input, :alice, %Prompt{kind: :opening_hand} = pa, s_oh, _} =
        Engine.handle_action(s, :carol, {:respond, :keep})

      # Carol concedes while Alice holds :opening_hand -> MUST return {:awaiting_input, :alice, ...}
      assert {:awaiting_input, :alice, %Prompt{kind: :opening_hand} = updated, s_after, _} =
               Engine.handle_action(s_oh, :carol, :concede)

      assert updated.id == pa.id
      assert s_after.pending_prompt == updated
      assert s_after.priority_player_id == nil

      assert {Preme.Turn, :handle_opening_hand, %{remaining_players: [:bob]}} =
               updated.continuation

      # Alice answers -> Bob gets :opening_hand -> Carol is skipped -> Turn 1 starts cleanly
      assert {:awaiting_input, :bob, %Prompt{kind: :opening_hand}, s_bob, _} =
               Engine.handle_action(s_after, :alice, {:respond, []})

      assert {:ok, s_t1, _} = Engine.handle_action(s_bob, :bob, {:respond, []})
      assert Projection.for_player(s_t1, :alice).status == :in_progress
    end

    test "F4: CR 800.4h chooser departure wraps cyclically and skips previously lost players", %{
      plains: plains,
      forest: forest,
      island: island
    } do
      decks3 = %{
        alice: deck_of(plains, 20),
        bob: deck_of(forest, 20),
        carol: deck_of(island, 20)
      }

      # Chooser is last in turn_order (:carol) -> wraps cyclically to :alice
      {:awaiting_input, :carol, %Prompt{kind: :choose_starting_player}, s3, []} =
        Engine.new_game(%{
          turn_order: [:alice, :bob, :carol],
          decks: decks3,
          seed: 77,
          chooser: :carol
        })

      assert {:awaiting_input, :alice, %Prompt{kind: :choose_starting_player} = p_alice, s3_next,
              _} =
               Engine.handle_action(s3, :carol, :concede)

      assert p_alice.options.players == [:alice, :bob]
      assert s3_next.rng == s3.rng

      # 4-player: :bob concedes first, then chooser :alice concedes -> skips :bob and chooses :carol
      decks4 = Map.put(decks3, :dave, deck_of(plains, 20))

      {:awaiting_input, :alice, %Prompt{kind: :choose_starting_player}, s4, []} =
        Engine.new_game(%{
          turn_order: [:alice, :bob, :carol, :dave],
          decks: decks4,
          seed: 77,
          chooser: :alice
        })

      assert {:awaiting_input, :alice, %Prompt{kind: :choose_starting_player}, s4_mid, _} =
               Engine.handle_action(s4, :bob, :concede)

      assert {:awaiting_input, :carol, %Prompt{kind: :choose_starting_player} = p_carol, _s4_end,
              _} =
               Engine.handle_action(s4_mid, :alice, :concede)

      assert p_carol.options.players == [:carol, :dave]
    end

    test "F5: Engine.new_game/1 rejects structs as maps and Deck.Pool rejects typeless or improper-list CardDefinitions",
         %{plains: plains} do
      d20 = deck_of(plains, 20)
      base = %{turn_order: [:alice, :bob], decks: %{alice: d20, bob: d20}, seed: 42}

      # Structs passed where plain maps are expected must return {:error, ...}, never raise Protocol.UndefinedError
      assert {:error, :invalid_new_game_spec} = Engine.new_game(plains)
      assert {:error, :invalid_new_game_spec} = Engine.new_game(MapSet.new())
      assert {:error, :invalid_decks} = Engine.new_game(%{base | decks: plains})
      assert {:error, :invalid_decks} = Engine.new_game(%{base | decks: MapSet.new()})

      assert {:error, :invalid_player_names} =
               Engine.new_game(Map.put(base, :player_names, plains))

      assert {:error, :invalid_player_names} =
               Engine.new_game(Map.put(base, :player_names, MapSet.new()))

      assert {:error, :invalid_predefined_tokens} =
               Engine.new_game(Map.put(base, :predefined_tokens, plains))

      assert {:error, :invalid_predefined_tokens} =
               Engine.new_game(Map.put(base, :predefined_tokens, MapSet.new()))

      # CR 108.2a / 205.2a: CardDefinition with empty types, bogus type, or improper list fields
      typeless = %{plains | types: []}
      bogus_type = %{plains | types: [:not_a_card_type]}
      improper_types = %{plains | types: [:land | :tail]}
      improper_subtypes = %{plains | subtypes: ["Plains" | :tail]}
      improper_supertypes = %{plains | supertypes: [:basic | :tail]}
      improper_abilities = %{plains | abilities: [%{} | :tail]}

      for bad_card <- [
            typeless,
            bogus_type,
            improper_types,
            improper_subtypes,
            improper_supertypes,
            improper_abilities
          ] do
        refute Pool.eligible_card?(bad_card)

        assert {:error, {:invalid_deck_card, :alice, ^bad_card}} =
                 Engine.new_game(%{base | decks: %{alice: [bad_card], bob: d20}})
      end
    end
  end

  describe "Batch A review fix regression tests (Findings 1 & 3)" do
    defp color_choice_creature do
      %CardDefinition{
        oracle_id: "rev-color-cre",
        name: "Color Choice Creature",
        layout: "normal",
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
            replace_with: [{:choose, :color}],
            condition: nil
          }
        ],
        supported?: true
      }
    end

    defp add_layer2_control(state, oid, controller_id) do
      {eid, state} = GameState.allocate_effect_id(state)
      {ts, state} = GameState.allocate_timestamp(state)

      ce = %ContinuousEffect{
        id: eid,
        source_object_id: oid,
        controller_id: controller_id,
        duration: :permanent,
        affected_object_ids: MapSet.new([oid]),
        modifications: [{:layer2, {:set_controller, {:player, controller_id}}}],
        timestamp: ts
      }

      %{state | continuous_effects: state.continuous_effects ++ [ce]}
    end

    test "Review Finding 1: surviving prompt and surviving priority are preserved across CR 610.3 exile-return ETB pause",
         %{bear: bear} do
      etb_cre = color_choice_creature()

      {:ok, state, labels} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :carol],
          active_player_id: :alice,
          step: :precombat_main,
          seed: 5,
          players: %{
            alice: %{
              name: "Alice",
              life: 20,
              battlefield: [%{card_def: bear, label: "a_bear"}]
            },
            bob: %{
              name: "Bob",
              life: 20,
              battlefield: [%{card_def: bear, label: "b_exiler"}]
            },
            carol: %{
              name: "Carol",
              life: 20,
              exile: [%{card_def: etb_cre, label: "c_exiled"}]
            }
          }
        })

      view = Projection.omniscient(state)
      exiler_oid = view.entity_to_object[labels["b_exiler"]]
      exiled_oid = view.entity_to_object[labels["c_exiled"]]
      a_bear_oid = view.entity_to_object[labels["a_bear"]]

      state = %{
        state
        | exile_links: [%{source_object_id: exiler_oid, exiled_object_id: exiled_oid}]
      }

      # 1a: Alice holds priority; Bob concedes -> CR 610.3 returns Carol's creature and pauses
      # for Carol's :choose_color -> after Carol answers, Alice regains priority (never nil!).
      assert {:awaiting_input, :carol, %Prompt{kind: :choose_color}, paused_prio, _} =
               Engine.handle_action(state, :bob, :concede)

      assert {:ok, after_prio, _} = Engine.handle_action(paused_prio, :carol, {:respond, :red})
      assert after_prio.status == :in_progress
      assert after_prio.pending_prompt == nil
      assert after_prio.priority_player_id == :alice

      # 1b: Alice holds a surviving prompt (:sacrifice_objects); Bob concedes -> pauses for
      # Carol's :choose_color -> after Carol answers, Alice's prompt is restored and answerable!
      op = {:choose_and_sacrifice, :controller, {:type, :creature}, 1}

      assert {:awaiting_input, :alice, %Prompt{kind: :sacrifice_objects}, st_prompted, _} =
               VM.run(
                 state,
                 op,
                 %{controller_id: :alice},
                 {Preme.Turn, :grant_priority_with_sba, :alice}
               )

      assert {:awaiting_input, :carol, %Prompt{kind: :choose_color}, paused_prompt, _} =
               Engine.handle_action(st_prompted, :bob, :concede)

      assert {:awaiting_input, :alice, %Prompt{kind: :sacrifice_objects} = restored_pr,
              st_restored, _} =
               Engine.handle_action(paused_prompt, :carol, {:respond, :blue})

      assert restored_pr.options.candidates == [a_bear_oid]
      assert st_restored.pending_prompt == restored_pr

      assert {:ok, st_done, _} =
               Engine.handle_action(st_restored, :alice, {:respond, [a_bear_oid]})

      assert st_done.priority_player_id == :alice
      assert st_done.pending_prompt == nil

      # 1c: In a 4-player game, surviving prompt owner (Alice) ALSO concedes during Carol's
      # intermediate pause -> game continues (Carol & Dave live); once Carol answers, Alice's
      # prompt is resumed as departed rather than restored to dead Alice!
      {:ok, st4, labels4} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :carol, :dave],
          active_player_id: :alice,
          step: :precombat_main,
          seed: 5,
          players: %{
            alice: %{
              name: "Alice",
              life: 20,
              battlefield: [%{card_def: bear, label: "a4_bear"}]
            },
            bob: %{
              name: "Bob",
              life: 20,
              battlefield: [%{card_def: bear, label: "b4_exiler"}]
            },
            carol: %{
              name: "Carol",
              life: 20,
              exile: [%{card_def: etb_cre, label: "c4_exiled"}]
            },
            dave: %{name: "Dave", life: 20}
          }
        })

      v4 = Projection.omniscient(st4)

      st4 = %{
        st4
        | exile_links: [
            %{
              source_object_id: v4.entity_to_object[labels4["b4_exiler"]],
              exiled_object_id: v4.entity_to_object[labels4["c4_exiled"]]
            }
          ]
      }

      assert {:awaiting_input, :alice, %Prompt{kind: :sacrifice_objects}, st4_prompted, _} =
               VM.run(
                 st4,
                 op,
                 %{controller_id: :alice},
                 {Preme.Turn, :grant_priority_with_sba, :alice}
               )

      assert {:awaiting_input, :carol, %Prompt{kind: :choose_color}, st4_pause, _} =
               Engine.handle_action(st4_prompted, :bob, :concede)

      assert {:awaiting_input, :carol, %Prompt{kind: :choose_color}, st4_both, _} =
               Engine.handle_action(st4_pause, :alice, :concede)

      assert {:ok, st4_resumed, _} = Engine.handle_action(st4_both, :carol, {:respond, :green})
      assert st4_resumed.status == :in_progress
      assert st4_resumed.pending_prompt == nil
      assert st4_resumed.priority_player_id == :carol
    end

    test "Review Finding 3: VM refreshes :retarget_stack_object, :sacrifice_objects, :choose_keep_per_type, and :choose_and_move when another player concedes",
         %{bear: bear, axe: axe} do
      # 3a: :handle_retarget_stack_object advances cleanly when target spell's owner concedes
      {:ok, state, labels} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :carol],
          active_player_id: :alice,
          step: :precombat_main,
          seed: 9,
          players: %{
            alice: %{
              name: "Alice",
              life: 20,
              battlefield: [%{card_def: bear, label: "a_bear"}],
              graveyard: [%{card_def: bear, label: "a_gy_bear"}]
            },
            bob: %{
              name: "Bob",
              life: 20,
              battlefield: [
                %{card_def: bear, label: "b_bear"},
                %{card_def: axe, label: "b_axe"}
              ]
            },
            carol: %{
              name: "Carol",
              life: 20,
              battlefield: [%{card_def: bear, label: "c_bear"}]
            }
          }
        })

      view = Projection.omniscient(state)
      a_bear = view.entity_to_object[labels["a_bear"]]
      b_bear = view.entity_to_object[labels["b_bear"]]
      b_axe = view.entity_to_object[labels["b_axe"]]
      c_bear = view.entity_to_object[labels["c_bear"]]

      # Place a targeted spell owned by Bob on the stack targeting Carol's creature
      {spell_oid, st_stack} = GameState.allocate_object_id(state)
      {spell_eid, st_stack} = GameState.allocate_entity_id(st_stack)
      {spell_ts, st_stack} = GameState.allocate_timestamp(st_stack)

      target_spec = %TargetSpec{
        id: :t1,
        filter: {:type, :creature},
        count: 1
      }

      spell_def = %CardDefinition{
        oracle_id: "rev-spell",
        name: "Test Target Spell",
        layout: "normal",
        types: [:instant],
        supported?: true
      }

      spell_obj = %GameObject{
        object_id: spell_oid,
        entity_id: spell_eid,
        kind: :card,
        definition_id: spell_def.oracle_id,
        owner_id: :bob,
        controller_id: :bob,
        zone: :stack,
        base: spell_def,
        timestamp: spell_ts,
        stack_data: %{
          target_specs: [target_spec],
          targets: %{t1: [{:object, c_bear}]}
        }
      }

      st_stack = %{
        st_stack
        | objects: Map.put(st_stack.objects, spell_oid, spell_obj),
          zones: Map.update!(st_stack.zones, :stack, &[spell_oid | &1])
      }

      assert {:awaiting_input, :alice, %Prompt{kind: :retarget_stack_object}, st_retarget, _} =
               VM.run(
                 st_stack,
                 {:retarget, {:slot, :t1}, :change_all},
                 %{controller_id: :alice, targets: %{t1: [{:object, spell_oid}]}},
                 {Preme.Turn, :grant_priority_with_sba, :alice}
               )

      # Bob concedes -> spell_oid ceases to exist on stack -> VM advances cleanly (no deadlock!)
      assert {:ok, st_retarget_done, _} = Engine.handle_action(st_retarget, :bob, :concede)
      assert st_retarget_done.pending_prompt == nil
      assert st_retarget_done.priority_player_id == :alice

      # 3b: :handle_sacrifice_objects prunes departed player's owned permanent controlled by Alice
      st_ctrl = add_layer2_control(state, b_bear, :alice)

      assert {:awaiting_input, :alice, %Prompt{kind: :sacrifice_objects} = p_sac, st_sac, _} =
               VM.run(
                 st_ctrl,
                 {:choose_and_sacrifice, :controller, {:type, :creature}, 1},
                 %{controller_id: :alice},
                 {Preme.Turn, :grant_priority_with_sba, :alice}
               )

      assert Enum.sort(p_sac.options.candidates) == Enum.sort([a_bear, b_bear])

      assert {:awaiting_input, :alice, %Prompt{kind: :sacrifice_objects} = p_sac_refreshed,
              st_sac_after, _} =
               Engine.handle_action(st_sac, :bob, :concede)

      assert p_sac_refreshed.options.candidates == [a_bear]

      assert {:error, :invalid_sacrifice_choice} =
               Engine.handle_action(st_sac_after, :alice, {:respond, [b_bear]})

      assert {:ok, st_sac_done, _} =
               Engine.handle_action(st_sac_after, :alice, {:respond, [a_bear]})

      assert st_sac_done.pending_prompt == nil

      # 3c: :handle_choose_keep_per_type prunes departed player's owned artifact controlled by Alice
      st_keep_base = add_layer2_control(state, b_axe, :alice)

      assert {:awaiting_input, :alice, %Prompt{kind: :choose_keep_per_type} = p_keep, st_keep, _} =
               VM.run(
                 st_keep_base,
                 {:choose_keep_per_type_and_sacrifice, :controller},
                 %{controller_id: :alice},
                 {Preme.Turn, :grant_priority_with_sba, :alice}
               )

      assert :artifact in p_keep.options.types
      assert :creature in p_keep.options.types

      assert {:awaiting_input, :alice, %Prompt{kind: :choose_keep_per_type} = p_keep_refreshed,
              st_keep_after, _} =
               Engine.handle_action(st_keep, :bob, :concede)

      assert p_keep_refreshed.options.types == [:creature]
      assert Map.keys(p_keep_refreshed.options.candidates_by_type) == [:creature]

      assert {:ok, st_keep_done, _} =
               Engine.handle_action(st_keep_after, :alice, {:respond, %{creature: a_bear}})

      assert st_keep_done.pending_prompt == nil

      # 3d: :handle_choose_and_move prunes departed player from remaining_pids and refreshes candidates
      assert {:awaiting_input, :alice, %Prompt{kind: :choose_objects} = p_move, st_move, _} =
               VM.run(
                 state,
                 {:choose_and_move, :each_player, :your_graveyard, {:type, :creature}, :hand,
                  %{min: 1, max: 1, prompt_reason: :return}},
                 %{controller_id: :alice},
                 {Preme.Turn, :grant_priority_with_sba, :alice}
               )

      assert {:awaiting_input, :alice, %Prompt{kind: :choose_objects} = p_move_refreshed,
              st_move_after, _} =
               Engine.handle_action(st_move, :bob, :concede)

      {VM, :handle_choose_and_move, move_meta} = p_move_refreshed.continuation
      refute :bob in move_meta.remaining_pids
      assert p_move_refreshed.options.candidates == p_move.options.candidates

      assert {:ok, st_move_done, _} =
               Engine.handle_action(
                 st_move_after,
                 :alice,
                 {:respond, p_move_refreshed.options.candidates}
               )

      assert Zones.count(st_move_done, {:hand, :alice}) == 1
    end
  end
end
