defmodule Preme.PaymentWorkTest do
  use ExUnit.Case, async: false
  alias Preme.LegalActions
  alias Preme.Oracle.Setup
  alias Preme.TestCardStore

  setup_all do
    %{store: TestCardStore.default!()}
  end

  defp check(store, sources, hand, bears, expected, limit, grave \\ []) do
    setup = %{
      "alice" => %{"battlefield" => sources, "hand" => hand, "graveyard" => grave},
      "bob" => %{"battlefield" => List.duplicate("Bear Cub", bears)}
    }

    {:ok, state, _} = Setup.build(%{"setup" => setup}, store)
    LegalActions.for_player_with_stats(state, :alice)
    {:reductions, before} = Process.info(self(), :reductions)
    {actions, stats} = LegalActions.for_player_with_stats(state, :alice)
    {:reductions, after_count} = Process.info(self(), :reductions)
    spells = for {:cast_spell, id, _} <- actions, do: state.objects[id].base.name
    assert stats.unsure_count == 0
    assert Enum.sort(spells) == Enum.sort(expected)
    assert after_count - before < limit
    stats
  end

  test "life and damage from taps allow flow witnesses", %{store: store} do
    lands =
      Stream.cycle(["Battlefield Forge", "Shivan Reef", "Yavimaya Coast", "Llanowar Wastes"])
      |> Enum.take(10)

    hand = [
      "Serra Angel",
      "Shock",
      "Vindicate",
      "Lightning Helix",
      "Opt",
      "Bite Down",
      "Disembowel"
    ]

    check(store, lands, hand, 5, hand -- ["Bite Down"], 10_000_000)
  end

  test "conditional production and counter costs share bounded search", %{store: store} do
    sources = [
      "Circle of Elders",
      %{"card" => "Channeler Initiate", "counters" => %{"-1/-1" => 3}},
      "Centaur Courser",
      "Llanowar Elves",
      "Elvish Archdruid",
      "Forest",
      "Forest"
    ]

    check(
      store,
      sources,
      ["Darksteel Colossus", "Serra Angel", "Hill Giant"],
      4,
      ["Hill Giant"],
      10_000_000
    )
  end

  test "sacrifices have a finite supply", %{store: store} do
    sources = ["Phyrexian Altar" | List.duplicate("Bear Cub", 8)]
    check(store, sources, ["Darksteel Colossus"], 0, [], 5_000_000)
    check(store, sources, ["Serra Angel"], 0, ["Serra Angel"], 10_000_000)
  end

  test "a fixed shortage covers divided targets", %{store: store} do
    stats =
      check(store, ["Pristine Talisman", "Wild Cantor"], ["Arc Lightning"], 6, [], 3_000_000)

    assert stats.payment_attempts == 1

    check(
      store,
      ["Mountain", "Pristine Talisman", "Wild Cantor"],
      ["Arc Lightning"],
      6,
      ["Arc Lightning"],
      3_000_000
    )
  end

  test "two abilities competing for the same sacrifices cannot double supply", %{store: store} do
    sources = List.duplicate("Phyrexian Altar", 2) ++ List.duplicate("Bear Cub", 8)
    check(store, sources, ["Darksteel Colossus"], 0, [], 3_000_000)
  end

  test "a creature sacrificed to another source cannot sacrifice itself too", %{store: store} do
    sources = [
      "Circle of Elders",
      "Krosan Beast",
      "Blood Pet",
      "Blood Pet",
      "Phyrexian Altar",
      "Forest",
      "Forest"
    ]

    hand = ["Gravedigger", "Darksteel Colossus", "Arc Lightning"]

    check(
      store,
      sources,
      hand,
      5,
      ["Gravedigger", "Arc Lightning"],
      5_500_000,
      List.duplicate("Bear Cub", 6)
    )

    for {n, expected} <- [{5, []}, {6, ["Darksteel Colossus"]}] do
      check(
        store,
        ["Phyrexian Altar" | List.duplicate("Blood Pet", n) ++ List.duplicate("Swamp", 5)],
        ["Darksteel Colossus"],
        0,
        expected,
        10_000_000
      )
    end
  end

  test "a tap with both an input payment and a discard competes for the same hand", %{
    store: store
  } do
    sources = ["Skirge Familiar", "Bog Witch" | List.duplicate("Swamp", 4)]

    hand = [
      "Serra Angel",
      "Darksteel Colossus",
      "Vindicate",
      "Bitter Triumph",
      "Village Rites",
      "Arc Lightning",
      "Shock"
    ]

    check(
      store,
      sources,
      hand,
      5,
      ["Darksteel Colossus", "Bitter Triumph", "Village Rites"],
      5_500_000
    )

    check(
      store,
      Enum.reverse(sources),
      tl(hand),
      5,
      ["Bitter Triumph", "Village Rites"],
      5_500_000
    )

    check(
      store,
      ["Bog Witch", "Swamp"],
      ["Shock", "Divination", "Mind Stone"],
      1,
      ["Mind Stone"],
      4_000_000
    )
  end
end
