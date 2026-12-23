defmodule Preme.LibraryDestinationTest do
  use ExUnit.Case, async: true
  alias Preme.IR.Validator

  test "unknown library destinations and shuffle sources fail validation" do
    search = %{max: 1, destination: :hand}
    pick = Map.put(search, :rest_destination, :graveyard)

    for {valid, invalid} <- [
          {{:search_library, :controller, :any, search},
           {:search_library, :controller, :any, %{search | destination: :unknown}}},
          {{:look_top_and_pick, :controller, 2, :any, pick},
           {:look_top_and_pick, :controller, 2, :any, %{pick | destination: :unknown}}},
          {{:shuffle_zone_into_library, :controller, :your_hand},
           {:shuffle_zone_into_library, :controller, :unknown}}
        ] do
      assert :ok = Validator.validate_effect(valid)
      assert {:error, _} = Validator.validate_effect(invalid)
    end
  end
end
