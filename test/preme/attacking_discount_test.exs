defmodule Preme.AttackingDiscountTest do
  use ExUnit.Case, async: true

  test "legal_actions.ex supplies combat status when prioritizing Ephara's Dispersal targets" do
    scenario = %{
      "id" => "attacking-discount",
      "setup" => %{
        "turn" => %{"active" => "bob", "step" => "precombat_main"},
        "alice" => %{
          "battlefield" => [%{"island" => "Island"}],
          "hand" => [%{"spell" => "Ephara's Dispersal"}]
        },
        "bob" => %{"battlefield" => [%{"other" => "Bear Cub"}, %{"attacker" => "Bear Cub"}]}
      },
      "steps" => [
        %{"attack" => ["attacker"]},
        %{"pass" => "bob"},
        %{"cast" => %{"card" => "spell", "targets" => ["attacker"], "pay" => ["island"]}}
      ]
    }

    result =
      Preme.Oracle.Runner.run_scenario(scenario, "test.yaml", Preme.TestCardStore.default!())

    assert result.status == :pass, inspect(result)
  end
end
