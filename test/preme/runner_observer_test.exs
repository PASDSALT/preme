defmodule Preme.RunnerObserverTest do
  use ExUnit.Case, async: true
  alias Preme.{CardDefinition, CardStore, Projection}
  alias Preme.Playtest.{Attempt, Runner, Policy.Heuristic}
  @behaviour Preme.Playtest.Policy

  @impl true
  def observe_events(viewer, events, ctx) do
    send(ctx.parent, {viewer, :batch, events})
    :ok
  end

  @impl true
  def choose_action(view, legal, events, ctx) do
    send(ctx.parent, {view.viewer_id, :recent, events})
    Heuristic.choose_action(view, legal, events, ctx)
  end

  @impl true
  def answer_prompt(view, prompt, events, ctx) do
    send(ctx.parent, {view.viewer_id, :recent, events})

    if ctx[:cancel] && prompt.kind == :pay_mana && prompt.cancellable? do
      {:cancel, ctx}
    else
      Heuristic.answer_prompt(view, prompt, events, ctx)
    end
  end

  defp collect(viewer, seen \\ []) do
    receive do
      {^viewer, :batch, batch} ->
        collect(viewer, seen ++ batch)

      {^viewer, :recent, recent} ->
        assert recent == Enum.take(seen, -12)
        collect(viewer, seen)
    after
      0 -> seen
    end
  end

  test "each policy receives the full filtered stream without changes to decisions" do
    land = %CardDefinition{
      oracle_id: "test-land",
      name: "Lake",
      layout: "normal",
      types: [:land],
      supertypes: [:basic],
      subtypes: ["Island"],
      supported?: true
    }

    unit = %CardDefinition{
      oracle_id: "test-unit",
      name: "Wing",
      layout: "normal",
      types: [:creature],
      mana_cost: %{generic: 1},
      mana_value: 1,
      power: 4,
      toughness: 1,
      supported?: true
    }

    store = CardStore.new([land, unit])
    cards = List.duplicate(land, 9) ++ List.duplicate(unit, 11)
    decks = %{a: cards, b: cards}
    expected = Runner.play_game(%{store: store}, decks)

    game =
      Runner.play_game(%{store: store}, decks,
        policy_mod: __MODULE__,
        policy_ctx: %{parent: self()}
      )

    assert game.status == :finished
    assert game.attempts == expected.attempts
    assert Enum.any?(game.attempts, &(&1.source != :policy))
    check_replay(game, store, decks)

    cancelled =
      Runner.play_game(%{store: store}, decks,
        auto_pay?: false,
        policy_mod: __MODULE__,
        policy_ctx: %{parent: self(), cancel: true},
        max_steps: 100
      )

    assert Enum.any?(cancelled.attempts, &match?({:cancelled, _}, &1.outcome))
    check_replay(cancelled, store, decks)
  end

  defp check_replay(game, store, decks) do
    {:awaiting_input, _, _, initial, _} = Attempt.new_game(store, decks, [:a, :b], 1)

    {batches, _} =
      Enum.map_reduce(game.action_log, initial, fn {pid, action}, before ->
        {:ok, next, events} = Attempt.run(before, pid, action, card_store: store)

        {Map.new([:a, :b], fn viewer ->
           {viewer, Projection.filter_events(events, before, next, viewer)}
         end), next}
      end)

    for viewer <- [:a, :b] do
      seen = collect(viewer)
      assert length(seen) > 12
      assert seen == Enum.flat_map(batches, &Map.fetch!(&1, viewer))
      if game.status == :finished, do: assert(Enum.any?(seen, &(&1.type == :player_lost)))
    end
  end
end
