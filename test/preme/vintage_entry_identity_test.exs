defmodule Preme.VintageEntryIdentityTest do
  use ExUnit.Case, async: true
  import Preme.Test.CopyCost, only: [act: 2, reply: 2, passes: 1]
  import Preme.Test.Vintage, only: [entry: 1]
  alias Preme.{CardLoader, Characteristics, Engine, ManaPool, Templates}

  # Both cards put the keyword on line 1. Its position alone cannot link
  # a copied ability to a payment for a different ability (CR 607.5, 707.7).
  defp bird(lib, name, text) do
    raw = %{
      "name" => name,
      "oracle_id" => "identity-" <> text,
      "layout" => "normal",
      "type_line" => "Creature — Bird",
      "mana_cost" => "{G}",
      "power" => "3",
      "toughness" => "5",
      "oracle_text" => text
    }

    card = CardLoader.parse_card(raw, lib)
    assert card.supported?, inspect(card.unsupported_reason)
    %{card_def: card}
  end

  defp paid_entry(keyword) do
    lib = Templates.load!()

    spell =
      bird(
        lib,
        "Mimic",
        "Offspring {R}\n#{Preme.TestText.line!(:copy_entry)}"
      )

    model = bird(lib, "Model", keyword)

    assert {:ok, s, _} =
             Engine.from_setup(%{
               step: :precombat_main,
               turn_order: [:a, :b],
               players: %{a: %{hand: [spell], battlefield: [model]}, b: %{}}
             })

    [id] = s.zones[{:hand, :a}]
    [target] = s.zones.battlefield
    pool = ManaPool.new() |> ManaPool.add(:G, 1) |> ManaPool.add(:R, 1)

    entry =
      put_in(s.players.a.mana_pool, pool)
      |> act({:cast_spell, id})
      |> reply(:offspring)
      |> reply(%{pay: %{G: 1, R: 1}})
      |> passes()

    assert %{kind: :choose_objects} = entry.pending_prompt
    {entry, target}
  end

  for keyword <- ["Squad {1}", "Offspring {R}"] do
    test "entering as a copy cannot transfer payment to the model's #{keyword}" do
      {entry, target} = paid_entry(unquote(keyword))
      out = reply(entry, [target])
      assert [copy] = out.zones.battlefield -- [target]
      assert Characteristics.get!(out, copy).name == "Model"
      assert out.zones.stack == []
      assert is_nil(out.pending_prompt)
    end
  end

  test "declining to copy preserves the payment for the original Offspring" do
    {entry, target} = paid_entry("Squad {1}")
    original = reply(entry, [])
    assert [_] = original.zones.stack
    assert [parent] = original.zones.battlefield -- [target]
    assert Characteristics.get!(original, parent).name == "Mimic"
    # The child also copies the optional entry replacement.
    child = passes(original)
    assert %{kind: :choose_objects} = child.pending_prompt
    done = reply(child, [])
    assert [token] = done.zones.battlefield -- [parent, target]
    assert %{name: "Mimic", power: 1, toughness: 1} = Characteristics.get!(done, token)
    assert done.zones.stack == []
  end

  defp cast_squad(text, helpers) do
    spell = bird(Templates.load!(), "Courier", "Squad {1}\n" <> text)

    assert {:ok, s, _} =
             Engine.from_setup(%{
               step: :precombat_main,
               turn_order: [:a, :b],
               players: %{a: %{hand: [spell], battlefield: helpers}, b: %{}}
             })

    [id] = s.zones[{:hand, :a}]
    pool = ManaPool.new() |> ManaPool.add(:G, 1) |> ManaPool.add(:C, 2)
    put_in(s.players.a.mana_pool, pool) |> act({:cast_spell, id})
  end

  test "a copied spell carries Squad payments and fresh token copies do not" do
    pick = cast_squad("Casualty 1", [entry("Bear Cub")])
    [bear] = pick.zones.battlefield
    top = pick |> reply(:casualty) |> reply(2) |> reply(%{pay: %{G: 1, C: 2}}) |> reply([bear])
    assert [_, original] = top.zones.stack
    copied = passes(top)
    assert [copy, ^original] = copied.zones.stack
    assert copied.objects[copy].kind == :copy
    first = copied |> passes() |> passes()
    assert [^original] = first.zones.stack
    assert length(first.zones.battlefield) == 3
    assert Enum.all?(first.zones.battlefield, &(first.objects[&1].kind == :token))
    done = first |> passes() |> passes()
    assert done.zones.stack == []
    assert length(done.zones.battlefield) == 6
    assert Enum.count(done.zones.battlefield, &(done.objects[&1].kind == :token)) == 5
  end

  test "simultaneous Squad tokens see one another enter" do
    pick =
      cast_squad(
        Preme.TestText.line!(:entry_damage),
        []
      )

    both = pick |> reply(2) |> reply(%{pay: %{G: 1, C: 2}}) |> passes() |> passes()
    assert %{kind: :order_triggers, options: %{triggers: triggers}} = both.pending_prompt
    assert length(triggers) == 4

    assert Enum.sort(Map.values(Enum.frequencies_by(triggers, & &1.source_object_id))) == [
             1,
             1,
             2
           ]

    top = reply(both, Enum.map(triggers, & &1.id))
    done = Enum.reduce(1..4, top, fn _, s -> passes(s) end)
    assert done.zones.stack == []
    assert done.players.b.life == 16
  end
end
