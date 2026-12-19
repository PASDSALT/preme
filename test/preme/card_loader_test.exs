defmodule Preme.CardLoaderTest do
  use ExUnit.Case, async: true

  alias Preme.CardLoader
  alias Preme.CardStore
  alias Preme.Oracle.Preflight
  alias Preme.TestCardStore

  setup_all do
    store = TestCardStore.default!()
    {:ok, store: store}
  end

  test "loads Scryfall snapshot without crashing and avoids token name collisions", %{
    store: store
  } do
    # Ajani's Pridemate and Llanowar Elves have later layout: "token" records in Scryfall.
    assert {:ok, pridemate} = CardStore.fetch_by_name(store, "Ajani's Pridemate")
    assert pridemate.layout == "normal"
    assert pridemate.supported? == true

    assert {:ok, elves} = CardStore.fetch_by_name(store, "Llanowar Elves")
    assert elves.layout == "normal"
    assert elves.supported? == true

    # CR 111.10 predefined tokens indexed structurally from Scryfall token records
    assert {:ok, treasure} = CardStore.fetch_predefined_token(store, :treasure)
    assert treasure.name == "Treasure Token"
    assert treasure.types == [:artifact]
    assert treasure.subtypes == ["Treasure"]
    assert treasure.supported? == true

    assert {:ok, food} = CardStore.fetch_predefined_token(store, :food)
    assert food.name == "Food Token"
    assert food.types == [:artifact]
    assert food.subtypes == ["Food"]
    assert food.supported? == true
  end

  test "marks zero-rules-text normal cards supported and keeps subtypes as strings", %{
    store: store
  } do
    assert {:ok, cub} = CardStore.fetch_by_name(store, "Bear Cub")
    assert cub.supported? == true
    assert cub.types == [:creature]
    assert cub.subtypes == ["Bear"]
    assert Enum.all?(cub.subtypes, &is_binary/1)
    assert cub.colors == [:green]
    assert cub.mana_cost == %{generic: 1, G: 1}
    assert cub.mana_value == 2
    assert cub.power == 2
    assert cub.toughness == 2

    assert {:ok, plains} = CardStore.fetch_by_name(store, "Plains")
    assert plains.supported? == true
    assert plains.supertypes == [:basic]
    assert plains.types == [:land]
    assert plains.subtypes == ["Plains"]
    assert plains.mana_cost == nil
    assert plains.mana_value == 0
    assert plains.stripped_text == ""

    assert {:ok, filler} = Preflight.find_basic_land(store, "Plains")
    assert filler.name == "Plains"
    assert filler.supertypes == [:basic]
  end

  test "handles dynamic P/T and unsupported mana symbols without raising" do
    star_card =
      CardLoader.parse_card(%{
        "oracle_id" => "test-star",
        "name" => "Star Creature",
        "layout" => "normal",
        "mana_cost" => "{2}{U}",
        "type_line" => "Creature — Drake",
        "oracle_text" => "Flying",
        "power" => "*",
        "toughness" => "4",
        "colors" => ["U"]
      })

    assert star_card.power == {:dynamic, "*"}
    assert star_card.toughness == 4
    assert star_card.supported? == false

    phyrexian_card =
      CardLoader.parse_card(%{
        "oracle_id" => "test-phy",
        "name" => "Phyrexian Test",
        "layout" => "normal",
        "mana_cost" => "{B/P}",
        "type_line" => "Instant",
        "oracle_text" => "",
        "colors" => ["B"]
      })

    assert phyrexian_card.supported? == false
    assert match?({:unsupported_mana_symbol, "B/P"}, phyrexian_card.unsupported_reason)
  end

  test "an explicit name set, even empty, takes precedence over the card store" do
    names = MapSet.new(["Example"])
    store = %{valid_card_names: names}

    assert CardStore.valid_names_from_options(valid_card_names: MapSet.new(), card_store: store) ==
             MapSet.new()

    assert CardStore.valid_names_from_options(valid_card_names: [], card_store: store) == names
    assert CardStore.valid_names_from_options(card_store: store) == names
    assert is_nil(CardStore.valid_names_from_options(card_store: %{}))
    assert is_nil(CardStore.valid_names_from_options([]))
  end
end
