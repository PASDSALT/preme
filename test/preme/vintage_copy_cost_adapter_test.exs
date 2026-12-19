defmodule Preme.VintageCopyCostAdapterTest do
  use ExUnit.Case, async: true

  alias Preme.Oracle.Runner
  alias Preme.TestCardStore

  test "activate.tap and Conspire choices use separate answers in one turn" do
    scenario = %{
      "id" => "distinct-tap-payments",
      "setup" => %{
        "alice" => %{
          "battlefield" => [
            %{"snap" => "Bramblesnap"},
            %{"white" => "Eager Cadet"},
            %{"green" => "Bear Cub"},
            "Forest"
          ],
          "hand" => [%{"pump" => "Barkshell Blessing"}]
        }
      },
      "steps" => [
        %{"activate" => %{"card" => "snap", "line" => 2, "tap" => ["snap"]}},
        %{"pass_until" => "stack_empty"},
        %{"expect" => %{"snap" => %{"tapped" => true, "power" => 2}}},
        %{
          "cast" => %{"card" => "pump", "targets" => ["snap"]},
          "choices" => %{"alice" => %{"option" => "conspire", "choose" => ["white", "green"]}}
        },
        %{
          "pass_until" => "stack_empty",
          "choices" => %{"alice" => %{"new_targets" => ["green"]}}
        },
        %{
          "expect" => %{
            "snap" => %{"power" => 4},
            "white" => %{"tapped" => true, "power" => 1},
            "green" => %{"tapped" => true, "power" => 4}
          }
        }
      ]
    }

    assert %{status: :pass} = Runner.run_scenario(scenario, "test.yaml", TestCardStore.default!())
  end
end
