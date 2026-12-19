defmodule Preme.PlaytestTest do
  use ExUnit.Case, async: true

  alias Preme.CardStore
  alias Preme.Deck.Pool
  alias Preme.Events
  alias Preme.GameState
  alias Preme.Playtest.Coverage
  alias Preme.Playtest.DeckBuilder
  alias Preme.Playtest.Invariants
  alias Preme.Playtest.Policy.Heuristic
  alias Preme.Playtest.Reproducer
  alias Preme.Playtest.Runner
  alias Preme.Playtest.StateFormatter
  alias Preme.Projection
  alias Preme.TestCardStore

  setup_all do
    store = TestCardStore.default!()

    basics =
      for {color, name} <- [
            white: "Plains",
            blue: "Island",
            black: "Swamp",
            red: "Mountain",
            green: "Forest"
          ],
          into: %{} do
        {:ok, defn} = CardStore.fetch_by_name(store, name)
        {color, defn}
      end

    playable =
      store.by_name
      |> Map.values()
      |> Enum.filter(&Pool.playable_card?/1)
      |> Enum.sort_by(& &1.name)

    deck_ctx = %{
      store: store,
      pool_name: :vintage,
      playable_cards: playable,
      basics: basics
    }

    {:ok, deck_ctx: deck_ctx}
  end

  test "DeckBuilder builds 60-card coverage-weighted decks with nonbasic lands and explicit lists",
       %{deck_ctx: deck_ctx} do
    rng = :rand.seed_s(:exsss, 12_345)
    {deck, meta, rng} = DeckBuilder.build_deck(deck_ctx, rng, cluster: :wild_mechanics)
    assert length(deck) == 60
    assert meta.lands >= 20
    assert meta.nonbasic_lands >= 1

    {list_deck, list_meta, _rng} =
      DeckBuilder.build_deck_from_list(deck_ctx, [{36, "Bear Cub"}, {24, "Forest"}], :custom, rng)

    assert length(list_deck) == 60
    assert list_meta.cluster == :custom
  end

  test "Runner plays 2-player and 3-player departure games cleanly and replays via Reproducer", %{
    deck_ctx: deck_ctx
  } do
    rng = :rand.seed_s(:exsss, 4242)
    {d1, m1, rng} = DeckBuilder.build_deck(deck_ctx, rng, cluster: :balanced)
    {d2, m2, rng} = DeckBuilder.build_deck(deck_ctx, rng, cluster: :balanced)
    {d3, m3, _rng} = DeckBuilder.build_deck(deck_ctx, rng, cluster: :balanced)

    res2 =
      Runner.play_game(deck_ctx, %{p1: d1, p2: d2},
        seed: 77,
        policy_mod: Heuristic,
        max_turns: 8,
        max_steps: 250,
        deck_meta: %{p1: m1, p2: m2}
      )

    assert res2.status in [:finished, :turn_limit, :step_limit]
    assert res2.findings == []
    assert res2.steps > 0

    res3 =
      Runner.play_game(deck_ctx, %{p1: d1, p2: d2, p3: d3},
        seed: 88,
        turn_order: [:p1, :p2, :p3],
        policy_mod: Heuristic,
        concede_prob: 0.08,
        concede_min_turn: 4,
        max_turns: 8,
        max_steps: 300,
        deck_meta: %{p1: m1, p2: m2, p3: m3}
      )

    assert res3.status in [:finished, :turn_limit, :step_limit]
    assert res3.findings == []

    tmp_dir =
      Path.join(System.tmp_dir!(), "preme_playtest_test_#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp_dir)

    on_exit(fn -> File.rm_rf(tmp_dir) end)

    cov = Coverage.record_game(Coverage.empty(), %{p1: d1, p2: d2}, res2)
    cov_path = Path.join(tmp_dir, "coverage.json")
    Coverage.save(cov, cov_path)
    loaded_cov = Coverage.load(cov_path)
    assert loaded_cov.games == 1

    etf_path =
      Reproducer.save_bundle(tmp_dir, %{p1: d1, p2: d2}, res2, %{
        turn_order: [:p1, :p2],
        pool: :vintage
      })

    assert {:clean, steps} = Reproducer.verify_bundle(etf_path, deck_ctx.store)
    assert steps == length(res2.action_log)
  end

  test "Invariants flags duplicate MoveZone events and StateFormatter formats player and spectator views",
       %{deck_ctx: deck_ctx} do
    {:ok, forest} = CardStore.fetch_by_name(deck_ctx.store, "Forest")
    deck = List.duplicate(forest, 40)

    {:awaiting_input, _, _, %GameState{} = state, _} =
      Preme.Engine.new_game(%{
        turn_order: [:p1, :p2],
        decks: %{p1: deck, p2: deck},
        seed: 1,
        player_names: %{p1: "P1", p2: "P2"},
        predefined_tokens: CardStore.predefined_tokens(deck_ctx.store)
      })

    assert is_binary(StateFormatter.format_view(Projection.for_player(state, :p1), []))
    assert is_binary(StateFormatter.format_view(Projection.for_player(state, :spectator), []))

    dup_ev = %Events.MoveZone{
      object_id: 1,
      from: :stack,
      to: :exile,
      controller_id: :p1,
      owner_id: :p1,
      reason: :effect,
      new_object_id: 999
    }

    findings =
      Invariants.check_transition(%GameState{state | turn_number: 1}, state, [dup_ev, dup_ev], 1)

    assert Enum.any?(findings, &(&1.kind == :duplicate_move_zone_event))
  end
end
