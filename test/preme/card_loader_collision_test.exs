defmodule Preme.CardLoaderCollisionTest do
  use ExUnit.Case, async: true

  alias Preme.{CardLoader, CardStore}

  @moduletag :tmp_dir
  test "the normal card keeps its identity when a token shares its name", %{tmp_dir: dir} do
    card = %{
      "name" => "Example Mechanism",
      "type_line" => "Artifact",
      "layout" => "normal",
      "oracle_id" => "example-card"
    }

    token = %{card | "layout" => "token", "oracle_id" => "example-token"}
    path = Path.join(dir, "cards.jsonl")

    for rows <- [[card, token], [token, card]] do
      File.write!(path, Enum.map(rows, &[JSON.encode!(&1), "\n"]))
      assert {:ok, store} = CardLoader.load_file(path)
      assert {:ok, result} = CardStore.fetch_by_name(store, card["name"])
      assert result.layout == "normal"
      assert result.oracle_id == "example-card"
    end
  end
end
