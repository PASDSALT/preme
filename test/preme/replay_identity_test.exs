defmodule Preme.ReplayIdentityTest do
  use ExUnit.Case, async: true
  alias Preme.{CardDefinition, CardStore, Playtest.Reproducer}

  @moduletag :tmp_dir
  @action {:respond, 999, :no}

  setup %{tmp_dir: dir} do
    card = %CardDefinition{
      oracle_id: "basic",
      name: "Forest",
      layout: "normal",
      types: [:land],
      supported?: true
    }

    store = CardStore.new([card])
    deck = List.duplicate("Forest", 40)

    base = %{
      version: 2,
      seed: 17,
      turn_order: [:p1, :p2],
      deck_names: %{p1: deck, p2: deck},
      status: :step_limit,
      outcome: nil,
      findings: [],
      action_log: [],
      steps: 0
    }

    path = Path.join(dir, "example.etf")

    %{
      verify: fn changes ->
        File.write!(path, :erlang.term_to_binary(Map.merge(base, changes)))
        Reproducer.verify_bundle(path, store)
      end
    }
  end

  test "a legacy truncated crash and an unrelated illegal action cannot verify a finding", %{
    verify: verify
  } do
    failure = %{
      status: :crashed,
      findings: [%{kind: :engine_crash, step: 3, meta: %{player: :p1, action: :pass_priority}}]
    }

    assert {:clean, 0} = verify.(%{})
    assert {:error, {:incomplete, :crash}} = verify.(failure)

    assert {:error, {:diverged, 1, :ok, {:error, _}}} =
             verify.(Map.put(failure, :action_log, [{:p2, @action}]))
  end

  test "rejected retries remain at the same completed step", %{verify: verify} do
    assert {:error, {:diverged, 1, :ok, {:error, reason}}} =
             verify.(%{action_log: [{:p2, @action}]})

    attempt = {0, :p2, @action, {:error, reason}}
    assert {:clean, 0} = verify.(%{version: 3, attempts: [attempt, attempt]})

    assert {:error, {:incomplete, 2, 0}} =
             verify.(%{version: 3, attempts: [attempt, put_elem(attempt, 0, 1)]})

    assert {:error, {:diverged, 2, _, _}} =
             verify.(%{
               version: 3,
               attempts: [attempt, put_elem(attempt, 3, {:error, :unrelated})]
             })

    assert {:error, {:incomplete, :action_log}} =
             verify.(%{version: 3, attempts: [attempt], action_log: [{:p2, @action}]})
  end

  test "a finished replay must reach the same outcome with the recorded seats", %{tmp_dir: dir} do
    store = struct(CardStore)
    decks = %{p1: [], p2: []}

    result =
      Preme.Playtest.Runner.play_game(%{store: store}, decks,
        turn_order: [:p2, :p1],
        max_steps: 5
      )

    assert %{status: :finished, outcome: :draw, steps: steps} = result

    verify = fn game ->
      Reproducer.save_bundle(dir, decks, game) |> Reproducer.verify_bundle(store)
    end

    assert {:clean, ^steps} = verify.(result)
    assert {:error, {:diverged, :outcome, _, :draw}} = verify.(%{result | outcome: :p1})

    truncated = %{
      result
      | attempts: Enum.take(result.attempts, 1),
        action_log: Enum.take(result.action_log, 1),
        steps: 1
    }

    assert {:error, {:incomplete, :unfinished_game}} = verify.(truncated)
  end
end
