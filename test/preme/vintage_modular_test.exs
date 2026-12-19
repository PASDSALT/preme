defmodule Preme.VintageModularTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Preme.Test.Vintage
  alias Preme.{Characteristics, Engine, ManaPool, PaymentPlanner, Templates}

  # Printed values, independent of the template parser. Include the five
  # Modular 1 cards from Classics to exercise both halves of the keyword.
  @printed [
    {"Arcbound Mouser", 1},
    {"Arcbound Ravager", 1},
    {"Arcbound Slith", 1},
    {"Arcbound Stinger", 1},
    {"Arcbound Worker", 1},
    {"Arcbound Hybrid", 2},
    {"Arcbound Prototype", 2},
    {"Arcbound Shikari", 2},
    {"Arcbound Whelp", 2},
    {"Scrapyard Recombiner", 2},
    {"Arcbound Bruiser", 3},
    {"Arcbound Condor", 3},
    {"Arcbound Lancer", 4}
  ]

  test "Modular 6 compiles on its own while unrelated text still needs its own rule" do
    library = Templates.load!()
    info = %{name: "Arcbound Overseer", types: [:artifact, :creature]}

    assert {:ok, [%{kind: :keyword, keywords: [modular: 6]}]} =
             Templates.compile("Modular 6", info, library)

    for text <- [
          "Modular 0",
          "Modular X",
          "Modular 2 extra",
          "Other artifact creatures you control have modular 2."
        ] do
      assert {:unsupported, {:unmatched_ability, 1, _}} = Templates.compile(text, info, library)
    end
  end

  for {name, n} <- @printed do
    test "#{name} enters with #{n} and can transfer those counters across controllers" do
      state = game([unquote(name), "Shatter"], [], ["Ornithopter", "Sol Ring", "Bear Cub"])
      [flyer, ring, bear] = state.zones.battlefield
      entered = cast(state) |> resolve()
      assert [source] = entered.zones.battlefield -- state.zones.battlefield
      assert counters(entered, source) == unquote(n)
      assert Characteristics.get!(entered, source).toughness == unquote(n)

      choosing = entered |> cast(source) |> resolve()

      assert %{
               kind: :choose_targets,
               player_id: :a,
               options: %{legal_targets: [{:object, ^flyer}]}
             } = choosing.pending_prompt

      for illegal <- [ring, bear, source] do
        assert {:error, _} = checked_action(choosing, :a, {:respond, [{:object, illegal}]})
      end

      deciding = choosing |> target(flyer) |> resolve()
      assert deciding.pending_prompt.kind == :confirm_may
      assert counters(respond(deciding, false), flyer) == 0
      assert counters(respond(deciding, true), flyer) == unquote(n)
    end
  end

  property "the recipient adds the last +1/+1 count, ignoring printed values and other counters" do
    check all(
            {name, _} <- member_of(@printed),
            last <- integer(1..7),
            existing <- integer(0..4),
            charge <- integer(1..3),
            max_runs: 35
          ) do
      source = Map.put(entry(name), :counters, %{"+1/+1" => last, "charge" => charge})
      recipient = with_counters("Ornithopter", existing)
      s = game(["Shatter"], [source, recipient], [])
      [id, to] = s.zones.battlefield
      out = s |> cast(id) |> resolve() |> target(to) |> resolve() |> respond(true)
      assert out.objects[to].counters == %{"+1/+1" => last + existing}
    end
  end

  test "simultaneous deaths use separate last counts in either trigger order" do
    s =
      game(
        ["Day of Judgment"],
        [with_counters("Arcbound Lancer", 3), with_counters("Arcbound Hybrid", 5)],
        ["Darksteel Myr", "Darksteel Sentinel"]
      )

    [lancer, hybrid, myr, sentinel] = s.zones.battlefield
    ordering = s |> cast() |> resolve()
    assert %{kind: :order_graveyard_cards, options: %{cards: cards}} = ordering.pending_prompt
    ordering = respond(ordering, cards)
    assert %{kind: :order_triggers, options: %{triggers: triggers}} = ordering.pending_prompt
    amounts = %{lancer => 3, hybrid => 5}
    assert Enum.sort(Enum.map(triggers, & &1.source_object_id)) == Enum.sort([lancer, hybrid])
    # Each source independently chooses either survivor and may decline.
    # Compare both the intermediate and final counts against a simple sum.
    for [bottom, top] = order <- [triggers, Enum.reverse(triggers)],
        lower <- [myr, sentinel],
        upper <- [myr, sentinel],
        accept_top <- [true, false],
        accept_bottom <- [true, false] do
      stacked = ordering |> respond(Enum.map(order, & &1.id)) |> target(lower) |> target(upper)
      assert length(stacked.zones.stack) == 2
      first = stacked |> resolve() |> respond(accept_top)
      final = first |> resolve() |> respond(accept_bottom)

      for id <- [myr, sentinel] do
        x = if accept_top and id == upper, do: amounts[top.source_object_id], else: 0
        y = if accept_bottom and id == lower, do: amounts[bottom.source_object_id], else: 0
        assert counters(first, id) == x
        assert counters(final, id) == x + y
      end
    end
  end

  test "Shikari boosts other artifact creatures, then their new count transfers" do
    s =
      game(
        ["Arcbound Shikari", "Shatter"],
        [with_counters("Arcbound Hybrid", 2), entry("Bear Cub")],
        ["Ornithopter"]
      )

    [hybrid, bear, flyer] = s.zones.battlefield
    boosted = s |> cast() |> resolve() |> resolve()
    [shikari] = boosted.zones.battlefield -- s.zones.battlefield
    assert counters(boosted, shikari) == 2
    assert counters(boosted, hybrid) == 3
    assert counters(boosted, bear) == 0
    assert counters(boosted, flyer) == 0
    out = boosted |> cast(hybrid) |> resolve() |> target(shikari) |> resolve() |> respond(true)
    assert counters(out, shikari) == 5
  end

  test "a removed target cannot be replaced with another legal artifact creature" do
    s =
      game(["Shatter", "Unsummon"], [with_counters("Arcbound Bruiser", 3)], [
        "Ornithopter",
        "Darksteel Myr"
      ])

    [src, chosen, other] = s.zones.battlefield
    stacked = s |> cast(src) |> resolve() |> target(chosen)
    bounced = stacked |> cast(chosen) |> resolve()
    refute chosen in bounced.zones.battlefield
    final = resolve(bounced)
    assert final.pending_prompt == nil
    assert final.zones.stack == []
    assert counters(final, other) == 0
  end

  test "removing abilities before death prevents the transfer even though counters remain" do
    s = game(["Turn to Frog", "Murder"], [with_counters("Arcbound Lancer", 4)], ["Ornithopter"])
    [id, to] = s.zones.battlefield
    frog = s |> cast(id) |> resolve()
    assert counters(frog, id) == 4
    out = frog |> cast(id) |> resolve()
    assert out.zones.battlefield == [to]
    assert out.pending_prompt == nil
    assert out.zones.stack == []
  end

  test "CR 704.8 uses the count before simultaneous lethal toughness and counter cancellation" do
    s = game(["Scar", "Scar"], [with_counters("Arcbound Hybrid", 2)], ["Ornithopter"])
    [id, to] = s.zones.battlefield
    first = s |> cast(id) |> resolve()
    assert first.objects[id].counters == %{"+1/+1" => 1}
    out = first |> cast(id) |> resolve() |> target(to) |> resolve() |> respond(true)
    assert counters(out, to) == 1
  end

  test "the last controller of a stolen Bruiser chooses even if its owner controls the recipient" do
    s =
      game(["Act of Treason", "Shatter"], [], [
        with_counters("Arcbound Bruiser", 3),
        "Ornithopter"
      ])

    [src, to] = s.zones.battlefield
    stolen = s |> cast(src) |> resolve()
    assert Characteristics.get!(stolen, src).controller_id == :a
    pick = stolen |> cast(src) |> resolve()
    assert %{kind: :choose_targets, player_id: :a} = pick.pending_prompt
    may = pick |> target(to) |> resolve()
    assert %{kind: :confirm_may, player_id: :a} = may.pending_prompt
    assert {:error, _} = checked_action(may, :b, {:respond, true})
    assert counters(respond(may, true), to) == 3
  end

  test "nonactive player chooses when their Bruiser dies" do
    s = game(["Shatter"], [entry("Ornithopter")], [with_counters("Arcbound Bruiser", 3)])
    [to, src] = s.zones.battlefield
    pick = s |> cast(src) |> resolve()
    assert %{kind: :choose_targets, player_id: :b} = pick.pending_prompt
    may = pick |> target(to) |> resolve()
    assert %{kind: :confirm_may, player_id: :b} = may.pending_prompt
    assert {:error, _} = checked_action(may, :a, {:respond, true})
    assert counters(respond(may, true), to) == 3
  end

  test "bounced Lancer has no transfer" do
    s = game(["Unsummon"], [with_counters("Arcbound Lancer", 3)], ["Ornithopter"])
    [src, to] = s.zones.battlefield
    bounced = s |> cast(src) |> resolve()
    assert bounced.pending_prompt == nil
    assert bounced.zones.stack == []
    assert counters(bounced, to) == 0
  end

  defp with_counters(name, 0), do: entry(name)
  defp with_counters(name, n), do: Map.put(entry(name), :counters, %{"+1/+1" => n})
  defp counters(s, id), do: Map.get(s.objects[id].counters, "+1/+1", 0)

  defp game(hand, own, opposing) do
    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        active_player_id: :a,
        step: :precombat_main,
        players: %{
          a: %{hand: Enum.map(hand, &entry/1), battlefield: own},
          b: %{
            battlefield:
              Enum.map(opposing, fn
                name when is_binary(name) -> entry(name)
                permanent -> permanent
              end)
          }
        }
      })

    pool = Enum.reduce([:W, :R, :B, :U, :C], ManaPool.new(), &ManaPool.add(&2, &1, 8))
    put_in(state.players.a.mana_pool, pool)
  end

  defp cast(s, id \\ nil) do
    casting = act(s, {:cast_spell, hd(s.zones[{:hand, :a}])})

    casting =
      case casting.pending_prompt do
        %{kind: :choose_hybrid, options: %{alternatives: [choice | _]}} ->
          respond(casting, choice)

        _ ->
          casting
      end

    paying = if id, do: target(casting, id), else: casting
    assert %{kind: :pay_mana} = paying.pending_prompt
    unpack(PaymentPlanner.auto_pay(paying, :a, []))
  end

  defp target(s, id), do: respond(s, [{:object, id}])
  defp respond(s, answer), do: act(s, {:respond, answer})
  defp resolve(s), do: s |> act(:pass_priority) |> act(:pass_priority)

  defp act(s, action) do
    pid = if s.pending_prompt, do: s.pending_prompt.player_id, else: s.priority_player_id
    unpack(checked_action(s, pid, action))
  end

  defp unpack({:ok, next, _}), do: next
  defp unpack({:awaiting_input, _, _, next, _}), do: next
  defp unpack(other), do: flunk(inspect(other, limit: 5))
end
