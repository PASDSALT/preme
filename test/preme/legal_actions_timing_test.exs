defmodule Preme.LegalActionsTimingTest do
  @moduledoc """
  Uncontended full-board performance regression test for `Engine.legal_actions/2`.

  Isolated in an `async: false` module so ExUnit runs it alone after all async
  test modules finish, avoiding CPU-contention spikes from parallel test workers.
  """
  use ExUnit.Case, async: false

  alias Preme.Engine
  alias Preme.Oracle.Setup
  alias Preme.TestCardStore

  setup_all do
    %{store: TestCardStore.default!()}
  end

  describe "Engine.legal_actions/2 — full-board performance" do
    test "computes legal actions quickly on a full board", %{store: store} do
      {:ok, state, _labels} =
        Setup.build(
          %{
            "setup" => %{
              "alice" => %{
                "battlefield" => [
                  %{"card" => "Plains", "count" => 3},
                  %{"card" => "Island", "count" => 3},
                  %{"card" => "Swamp", "count" => 3},
                  %{"card" => "Mountain", "count" => 3},
                  %{"card" => "Forest", "count" => 3},
                  "Tranquil Cove",
                  "Wind-Scarred Crag",
                  "Thornwood Falls",
                  "Llanowar Elves",
                  "Llanowar Elves",
                  "Bear Cub",
                  "Bear Cub",
                  "Solemn Simulacrum",
                  "Ajani, Caller of the Pride",
                  "Muldrotha, the Gravetide",
                  "Expedition Map",
                  "Serra Angel"
                ],
                "hand" => [
                  "Plains",
                  "Burst Lightning",
                  "Stab",
                  "Luminous Rebuke",
                  "Banishing Light",
                  "Divination",
                  "Day of Judgment"
                ],
                "graveyard" => [
                  "Think Twice",
                  "Bear Cub",
                  "Expedition Map",
                  "Banishing Light",
                  "Island"
                ]
              },
              "bob" => %{
                "battlefield" => [
                  %{"card" => "Forest", "count" => 5},
                  %{"card" => "Bear Cub", "count" => 4},
                  %{"card" => "Serra Angel", "tapped" => true},
                  "Tolarian Terror",
                  "Banishing Light"
                ],
                "hand" => ["Cancel", "Opt", "Stab"]
              }
            }
          },
          store
        )

      # Warm up once, then time 5 calls and take the fastest.
      actions = Engine.legal_actions(state, :alice)
      assert length(actions) > 20

      best_us =
        1..5
        |> Enum.map(fn _ -> elem(:timer.tc(fn -> Engine.legal_actions(state, :alice) end), 0) end)
        |> Enum.min()

      best_ms = best_us / 1_000
      assert best_ms < 250.0, "expected full-board legal_actions < 250ms, got #{best_ms}ms"
    end
  end
end
