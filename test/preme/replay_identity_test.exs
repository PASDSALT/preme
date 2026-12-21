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
end
