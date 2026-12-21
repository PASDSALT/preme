defmodule Preme.VintageHistoricSecondTest do
  use ExUnit.Case, async: true

  alias Preme.{CardStore, Characteristics, Engine, ManaPool, Zones}

  setup_all do
    cards = Preme.TestCardStore.default!()
    %{cards: cards}
  end

  defp game(cards, ours, theirs, mana \\ %{}) do
    entries = fn zones ->
      Map.new(zones, fn {zone, names} ->
        {zone,
         Enum.map(names, fn name ->
           {:ok, definition} = CardStore.fetch_by_name(cards, name)
           %{card_def: definition}
         end)}
      end)
    end

    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        players: %{a: entries.(ours), b: entries.(theirs)}
      })

    put_in(state.players.a.mana_pool, ManaPool.from_map(mana))
  end

  defp cast(state, payment \\ %{}) do
    [id] = Zones.ids(state, {:hand, :a})

    case Engine.handle_action(state, :a, {:cast_spell, id}) do
      {:awaiting_input, :a, %{kind: :pay_mana}, next, _} ->
        Engine.handle_action(next, :a, {:respond, %{pay: payment}})

      result ->
        result
    end
  end

  defp resolve(state) do
    {:ok, state, _} = Engine.handle_action(state, :a, :pass_priority)

    case Engine.handle_action(state, :b, :pass_priority) do
      {:awaiting_input, :a, %{kind: :order_graveyard_cards, options: %{cards: ids}}, next, _} ->
        Engine.handle_action(next, :a, {:respond, ids})

      result ->
        result
    end
  end

  test "casting a nonartifact legend pumps only the caster's Disciple before it enters", %{
    cards: cards
  } do
    board = [battlefield: ["Serra Disciple"]]
    state = game(cards, [hand: ["Isamaru, Hound of Konda"]] ++ board, board, %{W: 1})
    [%{object_id: ours}] = Characteristics.battlefield_for(state, :a)
    [%{object_id: theirs}] = Characteristics.battlefield_for(state, :b)
    {:ok, state, _} = cast(state, %{W: 1})
    assert length(Zones.ids(state, :stack)) == 2
    assert Characteristics.get!(state, ours).power == 1
    {:ok, state, _} = resolve(state)
    assert [_] = Zones.ids(state, :stack)
    assert %{power: 2, toughness: 2} = Characteristics.get!(state, ours)
    assert %{power: 1, toughness: 1} = Characteristics.get!(state, theirs)
  end

  test "Excavator can mill its own controller on an artifact cast", %{cards: cards} do
    state =
      game(
        cards,
        [
          battlefield: ["Diligent Excavator"],
          hand: ["Ornithopter"],
          library: ["Island", "Island", "Island"]
        ],
        library: ["Forest"]
      )

    {:awaiting_input, :a, %{kind: :choose_targets}, state, _} = cast(state)
    {:ok, state, _} = Engine.handle_action(state, :a, {:respond, [{:player, :a}]})
    assert [] == Zones.ids(state, {:graveyard, :a})
    {:ok, state, _} = resolve(state)
    assert length(Zones.ids(state, {:graveyard, :a})) == 2
    assert [_] = Zones.ids(state, {:library, :a})
    assert [_] = Zones.ids(state, {:library, :b})
    assert [_] = Zones.ids(state, :stack)
  end

  test "Teshar returns a three-drop and excludes larger, noncreature and opposing cards", %{
    cards: cards
  } do
    state =
      game(
        cards,
        [
          battlefield: ["Teshar, Ancestor's Apostle"],
          hand: ["Ornithopter"],
          graveyard: ["Trained Armodon", "Hill Giant", "Forest"]
        ],
        graveyard: ["Bear Cub"]
      )

    [target | rest] = Zones.ids(state, {:graveyard, :a})
    {:awaiting_input, :a, %{kind: :choose_targets, options: opts}, state, _} = cast(state)
    assert opts.legal_targets == [{:object, target}]
    {:ok, state, _} = Engine.handle_action(state, :a, {:respond, [{:object, target}]})
    {:ok, state, _} = resolve(state)
    assert Zones.ids(state, {:graveyard, :a}) == rest

    assert Enum.any?(
             Zones.ids(state, :battlefield),
             &(Characteristics.get!(state, &1).name == "Trained Armodon")
           )

    assert [_] = Zones.ids(state, :stack)
  end

  test "Phantom in the graveyard returns only if its controller spends black mana", %{
    cards: cards
  } do
    state = game(cards, [graveyard: ["Lingering Phantom"], hand: ["Ornithopter"]], [], %{B: 1})
    {:ok, state, _} = cast(state)
    assert length(Zones.ids(state, :stack)) == 2
    {:awaiting_input, :a, %{kind: :pay_optional_cost}, state, _} = resolve(state)
    {:ok, declined, _} = Engine.handle_action(state, :a, {:respond, :decline})
    assert [_] = Zones.ids(declined, {:graveyard, :a})
    assert [] == Zones.ids(declined, {:hand, :a})
    assert ManaPool.total(declined.players.a.mana_pool) == 1
    {:ok, paid, _} = Engine.handle_action(state, :a, {:respond, %{pay: %{B: 1}}})
    assert [] == Zones.ids(paid, {:graveyard, :a})
    assert [_] = Zones.ids(paid, {:hand, :a})
    assert ManaPool.empty?(paid.players.a.mana_pool)
    assert [_] = Zones.ids(paid, :stack)
  end
end
