defmodule Preme.VintageEntryXTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  import Preme.Test.CopyCost, only: [act: 2, passes: 1, reply: 2]
  alias Preme.{CardLoader, Engine, ManaPool, Templates}

  setup_all do
    %{lib: Templates.load!()}
  end

  defp creature(lib, text) do
    raw = %{
      "oracle_id" => "entry-x-" <> text,
      "name" => "Entry Probe",
      "type_line" => "Creature — Shapeshifter",
      "layout" => "normal",
      "mana_cost" => "{X}{G}",
      "power" => "1",
      "toughness" => "1",
      "oracle_text" => text
    }

    card = CardLoader.parse_card(raw, lib)
    assert card.supported?
    %{card_def: card}
  end

  defp cast(spell, other, x) do
    assert {:ok, s, _} =
             Engine.from_setup(%{
               step: :precombat_main,
               turn_order: [:a, :b],
               players: %{a: %{hand: [spell], battlefield: [other]}, b: %{}}
             })

    [source] = s.zones.battlefield
    [id] = s.zones[{:hand, :a}]
    ready = put_in(s.players.a.mana_pool, ManaPool.add(ManaPool.new(), :G, x + 1))

    entering =
      ready |> act({:cast_spell, id}) |> reply(x) |> reply(%{pay: %{G: x + 1}}) |> passes()

    {entering, source}
  end

  test "CR 107.3m a copied entry replacement reads X from the spell that became this permanent",
       c do
    copy =
      creature(
        c.lib,
        Preme.TestText.line!(:copy_entry)
      )

    model = creature(c.lib, Preme.TestText.line!(:x_counters))
    {choice, original} = cast(copy, model, 5)
    assert %{kind: :choose_objects} = choice.pending_prompt
    done = reply(choice, [original])
    assert [new] = done.zones.battlefield -- [original]
    assert done.objects[new].counters == %{"+1/+1" => 5}
    assert done.objects[original].counters == %{}
    declined = reply(choice, [])
    assert [other] = declined.zones.battlefield -- [original]
    assert declined.objects[other].counters == %{}
  end

  test "with X zero, only Riot offers a choice even when counters would double", c do
    {choice, season} = cast(creature(c.lib, "Ravenous\nRiot"), entry("Doubling Season"), 0)
    assert %{kind: :confirm_may} = choice.pending_prompt

    for {answer, counters} <- [{true, %{"+1/+1" => 2}}, {false, %{}}] do
      done = reply(choice, answer)
      assert [id] = done.zones.battlefield -- [season]
      assert done.objects[id].counters == counters
      assert done.pending_prompt == nil
      assert done.zones.stack == []
    end
  end

  test "two simultaneous Squad tokens have no X and cannot devour the same creature", c do
    spell = creature(c.lib, "Ravenous\nSquad {1}\nDevour 2")

    assert {:ok, s, _} =
             Engine.from_setup(%{
               step: :precombat_main,
               turn_order: [:a, :b],
               players: %{
                 a: %{hand: [spell], battlefield: [entry("Bear Cub"), entry("Memnite")]},
                 b: %{}
               }
             })

    [id] = s.zones[{:hand, :a}]
    [cub, memnite] = s.zones.battlefield

    parent =
      put_in(s.players.a.mana_pool, ManaPool.add(ManaPool.new(), :G, 3))
      |> act({:cast_spell, id})
      |> reply(2)
      |> reply(0)
      |> reply(%{pay: %{G: 3}})
      |> passes()
      |> reply([])

    assert [source] = parent.zones.battlefield -- [cub, memnite]
    assert parent.objects[source].counters == %{}
    first = passes(parent)
    assert %{kind: :choose_objects, options: %{candidates: initial}} = first.pending_prompt
    assert Enum.sort(initial) == Enum.sort([cub, memnite, source])
    second = reply(first, [cub])
    assert %{kind: :choose_objects, options: %{candidates: remaining}} = second.pending_prompt
    assert Enum.sort(remaining) == Enum.sort([memnite, source])
    assert {:error, _} = checked_action(second, :a, {:respond, [cub]})
    order = reply(second, [memnite, source])
    assert %{kind: :order_graveyard_cards, options: %{cards: cards}} = order.pending_prompt
    done = reply(order, cards)
    assert length(done.zones[{:graveyard, :a}]) == 3
    assert done.zones.stack == []
    tokens = Enum.map(done.zones.battlefield, &done.objects[&1])
    assert Enum.all?(tokens, &(&1.kind == :token))
    assert Enum.sort(Enum.map(tokens, & &1.counters)) == [%{"+1/+1" => 2}, %{"+1/+1" => 4}]
  end
end
