defmodule Preme.VintageSunburstReviewTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  import Preme.Test.CopyCost, only: [act: 2, passes: 1, reply: 2]
  alias Preme.{CardLoader, Characteristics, Engine, Events, ManaPool, Templates}

  @plus "+1/+1"
  @probe "Artifact Creature — Construct"
  @two %{W: 3, B: 3}
  @copy (Preme.TestText.line!(:artifact_copy) |> String.slice(0, 77)) <> "."

  setup_all do
    %{lib: Templates.load!()}
  end

  defp specimen(c, type, text) do
    raw = %{
      "name" => "Specimen",
      "oracle_id" => "specimen-" <> type <> text,
      "layout" => "normal",
      "mana_cost" => "{6}",
      "type_line" => type,
      "oracle_text" => text
    }

    raw =
      if String.contains?(type, "Creature"),
        do: Map.merge(raw, %{"power" => "2", "toughness" => "3"}),
        else: raw

    card = CardLoader.parse_card(raw, c.lib)
    assert card.supported?, inspect({type, text, card.unsupported_reason})
    %{card_def: card}
  end

  defp game(a, b \\ %{}) do
    assert {:ok, s, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b],
               step: :precombat_main,
               players: %{a: a, b: b}
             })

    s
  end

  defp start(s, paid) do
    [spell] = s.zones[{:hand, :a}]

    pool =
      Enum.reduce(paid, ManaPool.new(), fn {type, n}, pool -> ManaPool.add(pool, type, n) end)

    put_in(s.players.a.mana_pool, pool) |> act({:cast_spell, spell})
  end

  defp cast(s, paid), do: s |> start(paid) |> reply(%{pay: paid})

  defp check_entry(before_s, out, expected) do
    assert is_nil(out.pending_prompt)
    assert [id] = out.zones.battlefield -- before_s.zones.battlefield
    assert out.objects[id].counters == expected
    id
  end

  defp amount(_, 0), do: %{}
  defp amount(kind, n), do: %{kind => n}

  # Keep mana value and amount paid fixed. Vary only the number of distinct colors.
  @payments [
    %{C: 6},
    %{U: 6},
    %{B: 3, G: 1, C: 2},
    %{G: 2, R: 2, U: 2},
    %{W: 2, R: 1, U: 1, G: 1, C: 1},
    %{W: 1, U: 1, B: 1, R: 1, G: 1, C: 1}
  ]

  test "CR 702.44a each counter kind enters already modified, including zero", c do
    for {type, kind} <- [{"Artifact", "charge"}, {@probe, @plus}, {"Creature — Elf", @plus}],
        {payment, n} <- Enum.with_index(@payments),
        {ours, theirs, count} <- [
          {[], [], n},
          {[entry("Doubling Season")], [], n * 2},
          {[], [entry("Vorinclex, Monstrous Raider")], div(n, 2)}
        ] do
      spell = specimen(c, type, "Sunburst")
      twin = Map.put(spell, :counters, %{"charge" => 7})
      s = game(%{hand: [spell], battlefield: [twin | ours]}, %{battlefield: theirs})
      [old | _] = s.zones.battlefield
      stack = cast(s, payment)
      [oid] = stack.zones.stack
      assert stack.objects[oid].counters == %{}
      first = act(stack, :pass_priority)
      assert {:ok, out, events} = checked_action(first, :b, :pass_priority)
      expected = amount(kind, count)
      id = check_entry(s, out, expected)

      assert %{
               object_id: ^oid,
               new_object_id: ^id,
               to: :battlefield,
               enters_with_counters: placed
             } =
               single_event!(events, Events.MoveZone)

      assert (placed || %{}) == expected

      refute Enum.any?(
               events,
               &(is_struct(&1, Events.AddCounter) or is_struct(&1, Events.TriggerQueued))
             )

      assert out.zones.stack == []
      assert out.objects[old].counters == twin.counters
      if kind == @plus, do: assert(Characteristics.get!(out, id).power == 2 + count)
    end
  end

  test "CR 702.44d the doubler can apply between two Sunbursts or after both", c do
    for {type, kind} <- [{"Artifact", "charge"}, {@probe, @plus}] do
      spell = specimen(c, type, "Sunburst\nSunburst")
      s = game(%{hand: [spell], battlefield: [entry("Doubling Season")]})
      pending = s |> cast(@two) |> passes()

      assert %{
               kind: :choose_replacement,
               player_id: :a,
               id: prompt,
               options: %{candidates: [_, _] = choices}
             } =
               pending.pending_prompt

      assert Enum.sort(Enum.map(choices, & &1.source_name)) == ["Doubling Season", "Specimen"]
      assert {:error, _} = checked_action(pending, :b, {:respond, prompt, hd(choices).id})
      assert {:error, _} = checked_action(pending, :a, {:respond, prompt + 1, hd(choices).id})

      for choice <- choices do
        n = if choice.source_name == "Doubling Season", do: 6, else: 8
        out = reply(pending, choice.id)
        check_entry(s, out, amount(kind, n))
        assert out.zones.stack == []
      end
    end
  end

  test "CR 702.44b with no colors only Riot asks a question", c do
    s =
      game(%{
        hand: [specimen(c, @probe, "Sunburst\nRiot")],
        battlefield: [entry("Doubling Season")]
      })

    ask = s |> cast(%{C: 6}) |> passes()
    assert %{kind: :confirm_may, player_id: :a} = ask.pending_prompt

    for take <- [true, false] do
      out = reply(ask, take)
      id = check_entry(s, out, if(take, do: %{@plus => 2}, else: %{}))
      assert :haste in Characteristics.get!(out, id).keywords == not take
    end
  end

  test "CR 616.1c and 707.5 apply the copy first and use the new characteristics", c do
    for model <- [specimen(c, @probe, "Sunburst"), entry("Bear Cub")],
        text <- [@copy, @copy <> "\nSunburst"] do
      s = game(%{hand: [specimen(c, "Artifact", text)]}, %{battlefield: [model]})
      [target] = s.zones.battlefield
      ask = s |> cast(@two) |> passes()
      assert %{kind: :choose_objects} = ask.pending_prompt
      out = reply(ask, [target])
      expected = if model.card_def.name == "Bear Cub", do: %{}, else: %{@plus => 2}
      id = check_entry(s, out, expected)
      assert :creature in Characteristics.get!(out, id).types
      assert out.objects[target].counters == %{}
      check_entry(s, reply(ask, []), if(text == @copy, do: %{}, else: %{"charge" => 2}))
    end
  end

  test "CR 702.44a ignores a type change even when the artifact enters as a creature", c do
    spell = specimen(c, "Artifact", "Sunburst")

    animation = %{
      id: {:line, 2},
      line: 2,
      kind: :static,
      filter: :self,
      source_zones: [:battlefield],
      modifications: [
        {:layer4, {:type_change, %{card_types: {:add, [:creature]}, subtypes: :keep}}},
        {:layer7b, {:set_base_pt, {4, 4}}}
      ]
    }

    animated = update_in(spell.card_def.abilities, &(&1 ++ [animation]))
    s = game(%{hand: [animated]})
    out = s |> cast(@two) |> passes()
    id = check_entry(s, out, %{"charge" => 2})
    chars = Characteristics.get!(out, id)
    assert :creature in chars.types
    assert chars.power == 4
  end

  test "CR 707.10 the Casualty copy has no mana payment", c do
    spell = specimen(c, @probe, "Sunburst\nCasualty 1")
    s = game(%{hand: [spell], battlefield: [entry("Bear Cub")]})
    [bear] = s.zones.battlefield
    stack = s |> start(@two) |> reply(:casualty) |> reply(%{pay: @two}) |> reply([bear])
    copied = passes(stack)
    assert [copy, original] = copied.zones.stack
    assert copied.objects[copy].kind == :copy
    token = passes(copied)
    assert [^original] = token.zones.stack
    id = check_entry(copied, token, %{})
    assert token.objects[id].kind == :token
    done = passes(token)
    check_entry(token, done, %{@plus => 2})
    assert done.objects[id].counters == %{}
  end

  test "reanimation has no Sunburst even when mana was spent on the sorcery", c do
    s =
      game(%{hand: [entry("Rise of the Dark Realms")]}, %{
        graveyard: [specimen(c, @probe, "Sunburst")]
      })

    out = s |> cast(%{B: 2, W: 7}) |> passes()
    id = check_entry(s, out, %{})
    assert out.objects[id].owner_id == :b
    assert out.objects[id].controller_id == :a
  end
end
