defmodule Preme.CardPredicatesTest do
  use ExUnit.Case, async: true

  alias Preme.Templates.CardPredicates
  alias Preme.Templates.PermanentNouns
  alias Preme.Templates.Slots

  test "defines all nine CR 205.2a card types and six CR 110.4a permanent card types including battle" do
    assert CardPredicates.card_types() == %{
             "artifact" => :artifact,
             "battle" => :battle,
             "creature" => :creature,
             "enchantment" => :enchantment,
             "instant" => :instant,
             "kindred" => :kindred,
             "land" => :land,
             "planeswalker" => :planeswalker,
             "sorcery" => :sorcery
           }

    assert CardPredicates.permanent_card_types() == [
             :artifact,
             :battle,
             :creature,
             :enchantment,
             :land,
             :planeswalker
           ]

    assert CardPredicates.permanent_card_types_predicate() ==
             {:or,
              [
                {:type, :artifact},
                {:type, :battle},
                {:type, :creature},
                {:type, :enchantment},
                {:type, :land},
                {:type, :planeswalker}
              ]}
  end

  test "projects flat conjunct lists vs single predicate ASTs without conflating unknown phrases" do
    assert {:ok, [{:supertype, :basic}, {:type, :land}]} = CardPredicates.conjuncts("basic land")

    assert {:ok, {:and, [{:supertype, :basic}, {:type, :land}]}} =
             CardPredicates.fetch("basic land")

    assert {:ok, [{:type, :artifact}, {:type, :creature}]} =
             CardPredicates.conjuncts("artifact creature")

    assert {:ok, {:and, [{:type, :artifact}, {:type, :creature}]}} =
             CardPredicates.fetch("artifact creature")

    assert {:ok, [{:or, [{:type, :instant}, {:type, :sorcery}]}]} =
             CardPredicates.conjuncts("instant or sorcery")

    assert {:ok, {:or, [{:type, :instant}, {:type, :sorcery}]}} =
             CardPredicates.fetch("instant or sorcery")

    assert {:ok, [:permanent_card]} = CardPredicates.conjuncts("permanent")
    assert {:ok, :permanent_card} = CardPredicates.fetch("permanent")

    # Contrast: battlefield PermanentNouns "permanent" has zero extra conjuncts,
    # whereas card-zone CardPredicates "permanent" denotes :permanent_card and
    # permanent_card_types_predicate/0 enumerates all six permanent types including :battle.
    assert {:ok, []} = PermanentNouns.fetch("permanent")
    assert CardPredicates.fetch!("permanent") == :permanent_card
    assert {:type, :battle} in elem(CardPredicates.permanent_card_types_predicate(), 1)

    for bad <- ["", "spell", "token", "basic Plains", "Creature", nil] do
      assert :error == CardPredicates.fetch(bad)
      assert :error == CardPredicates.conjuncts(bad)
    end

    assert_raise KeyError, fn -> CardPredicates.fetch!("spell") end
    assert_raise KeyError, fn -> CardPredicates.conjuncts!("spell") end
  end

  test "fetch_allowed/2 and conjuncts_allowed/2 enforce explicit per-position restrictions" do
    allowed = ~w(land creature artifact enchantment planeswalker permanent)
    assert {:ok, :permanent_card} = CardPredicates.fetch_allowed("permanent", allowed)
    assert {:ok, [:permanent_card]} = CardPredicates.conjuncts_allowed("permanent", allowed)
    assert {:ok, [{:type, :creature}]} = CardPredicates.conjuncts_allowed("creature", allowed)
    assert :error == CardPredicates.fetch_allowed("battle", allowed)
    assert :error == CardPredicates.conjuncts_allowed("battle", allowed)
    assert :error == CardPredicates.conjuncts_allowed("instant", allowed)
    assert :error == CardPredicates.conjuncts_allowed(nil, allowed)
  end

  test "regex_alternation/1 validates entries and sorts deterministically longest-first" do
    assert CardPredicates.regex_alternation(
             ~w(land creature artifact enchantment planeswalker permanent)
           ) ==
             "planeswalker|enchantment|permanent|artifact|creature|land"

    assert_raise KeyError, fn ->
      CardPredicates.regex_alternation(["creature", "spell"])
    end
  end

  test "Slots manifest tables expose CardPredicates definitions directly" do
    tables = Slots.manifest_tables()
    assert tables.card_predicates == CardPredicates.all_predicates()
    assert tables.permanent_card_types == CardPredicates.permanent_card_types()
    assert tables.discard_card_filter_types == CardPredicates.card_types()

    assert Map.keys(tables.gy_unearth_filter) |> Enum.sort() ==
             ["artifact", "artifact creature", "creature", "nonland"]

    assert Map.keys(tables.gy_encore_filter) |> Enum.sort() == ["artifact creature", "creature"]
  end
end
