defmodule Preme.VintageGraveyardTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  import Preme.Test.Vintage

  alias Preme.{
    CardLoader,
    Characteristics,
    ContinuousEffect,
    Engine,
    Events,
    ManaPool,
    PaymentPlanner,
    Templates
  }

  @rest "Rest in Peace"
  @leyline "Leyline of the Void"

  setup_all do
    {:ok, library: Templates.load!()}
  end

  test "an opening Leyline can start on the battlefield or stay in hand" do
    s = game(%{hand: [entry(@leyline), entry(@rest)]}, %{})
    [id, _] = s.zones[{:hand, :a}]

    {prompt, _} =
      unpack(
        Preme.Turn.begin_game(%{s | status: :pregame, step: :pregame, priority_player_id: nil})
      )

    assert %{kind: :opening_hand, player_id: :a, options: %{candidates: [^id]}} =
             prompt.pending_prompt

    {accepted, _} = act(prompt, {:respond, [id]})
    {declined, _} = act(prompt, {:respond, []})
    assert names(accepted, :battlefield) == [@leyline]
    assert names(accepted, {:hand, :a}) == [@rest]
    assert names(declined, :battlefield) == []
    assert names(declined, {:hand, :a}) == [@leyline, @rest]
  end

  test "the self redirect slot rejects a different destination and recipient" do
    for text <- ["return it to its owner's hand", "exile another card"] do
      assert {:error, _} = Templates.Slots.parse_value(:self_graveyard_redirect, text, %{})
    end
  end

  test "Rest in Peace initially clears both graveyards, then exiles itself but not Disenchant" do
    s =
      game(%{hand: [entry(@rest), entry("Disenchant")], graveyard: [entry("Plains")]}, %{
        graveyard: [entry("Swamp")]
      })

    {entered, _} = cast(s)
    {cleared, _} = resolve(entered)
    assert cleared.zones[{:graveyard, :a}] == []
    assert cleared.zones[{:graveyard, :b}] == []
    assert names(cleared, :exile) == ["Plains", "Swamp"]
    [rest] = cleared.zones.battlefield
    {out, _} = cast(cleared, {:object, rest})
    assert names(out, :exile) == ["Plains", @rest, "Swamp"]
    assert names(out, {:graveyard, :a}) == ["Disenchant"]
  end

  test "cards and tokens take different paths under Leyline, independent of who controls them" do
    # Check the move event. A token ceases to exist after either destination.
    for effect <- [@rest, @leyline],
        kind <- [:card, :token],
        owner <- [:a, :b],
        controller <- [:a, :b] do
      target = Map.put(entry("Bear Cub"), :kind, kind)
      own = if owner == :a, do: [target], else: []
      other = if owner == :b, do: [target], else: []

      s =
        game(%{hand: [entry("Murder")], battlefield: [entry(effect) | own]}, %{battlefield: other})

      [_, victim] = s.zones.battlefield
      s = control(s, victim, controller)
      assert Characteristics.get!(s, victim).controller_id == controller
      {out, events} = cast(s, {:object, victim})

      expected =
        if effect == @rest or (kind == :card and owner == :b),
          do: :exile,
          else: {:graveyard, owner}

      assert for(%Events.MoveZone{object_id: ^victim, to: to} <- events, do: to) == [expected]

      if kind == :token do
        refute Enum.any?(out.objects, fn {_, o} -> o.entity_id == s.objects[victim].entity_id end)
      end
    end
  end

  test "a stolen Leyline applies to opponents of its current controller" do
    s =
      game(
        %{hand: [entry("Day of Judgment")], battlefield: [entry(@leyline), entry("Bear Cub")]},
        %{battlefield: [entry("Hill Giant")]}
      )

    [leyline | _] = s.zones.battlefield
    {out, _} = s |> control(leyline, :b) |> cast()
    assert names(out, :exile) == ["Bear Cub", "Day of Judgment"]
    assert names(out, {:graveyard, :b}) == ["Hill Giant"]
  end

  property "mill redirects exactly the top five for an opposing library and preserves the remainder" do
    check all(
            effect <- member_of([@rest, @leyline]),
            pid <- member_of([:a, :b]),
            n <- integer(1..8),
            max_runs: 24
          ) do
      library = List.duplicate(entry("Island"), n)

      s =
        game(%{hand: [entry("Tome Scour")], battlefield: [entry(effect)], library: library}, %{
          library: library
        })

      ids = entities(s, {:library, pid})
      {out, _} = cast(s, {:player, pid})
      assert entities(out, {:library, pid}) == Enum.drop(ids, 5)
      dest = if effect == @rest or pid == :b, do: :exile, else: {:graveyard, pid}
      moved = Enum.filter(entities(out, dest), &(&1 in ids))
      assert Enum.sort(moved) == Enum.sort(Enum.take(ids, 5))
    end
  end

  test "Leyline redirects an opposing discard and leaves the resolving spell alone" do
    s =
      game(%{hand: [entry("Mind Rot")], battlefield: [entry(@leyline)]}, %{
        hand: [entry("Plains"), entry("Swamp"), entry("Forest")]
      })

    [a, b, c] = s.zones[{:hand, :b}]
    {pending, _} = cast(s, {:player, :b})
    assert pending.pending_prompt.kind == :discard
    {out, _} = act(pending, {:respond, [a, b]})
    assert out.zones[{:hand, :b}] == [c]
    assert names(out, :exile) == ["Plains", "Swamp"]
    assert names(out, {:graveyard, :a}) == ["Mind Rot"]
  end

  test "the affected owner can choose either exile or the Colossus's own shuffle" do
    s =
      game(%{hand: [entry("Tome Scour")], battlefield: [entry(@leyline)]}, %{
        library: [entry("Darksteel Colossus")]
      })

    {choice, _} = cast(s, {:player, :b})

    assert %{kind: :choose_replacement, player_id: :b, options: %{candidates: candidates}} =
             choice.pending_prompt

    assert Enum.sort(Enum.map(candidates, & &1.source_name)) == ["Darksteel Colossus", @leyline]

    for option <- candidates do
      {out, events} = act(choice, {:respond, option.id})
      assert out.zones[{:graveyard, :b}] == []

      if option.source_name == @leyline do
        assert names(out, :exile) == ["Darksteel Colossus"]
        refute Enum.any?(events, &is_struct(&1, Events.ShuffleLibrary))
      else
        assert names(out, {:library, :b}) == ["Darksteel Colossus"]
        reveal = single_event!(events, Events.CardsShown)
        assert reveal.reason == :reveal
        assert reveal.from_library?
        assert reveal.entity_ids == entities(s, {:library, :b})
        assert reveal.viewers == [:a, :b]
        assert %{player_id: :b} = single_event!(events, Events.ShuffleLibrary)
      end
    end
  end

  test "an isolated back face exiles only itself on a simultaneous zone change", %{library: lib} do
    face = isolated_drifter(lib)

    s =
      game(
        %{hand: [entry("Day of Judgment")], battlefield: [%{card_def: face}, entry("Bear Cub")]},
        %{}
      )

    {out, _} = cast(s)
    assert names(out, :exile) == ["Hook-Haunt Drifter"]
    assert names(out, {:graveyard, :a}) == ["Bear Cub", "Day of Judgment"]
  end

  test "a countered spell with the back face's text exiles itself from the stack", %{library: lib} do
    s = game(%{hand: [%{card_def: isolated_drifter(lib)}, entry("Counterspell")]}, %{})
    stacked = put_on_stack(s, nil)
    [id] = stacked.zones.stack
    {out, _} = cast(stacked, {:object, id})
    assert names(out, :exile) == ["Hook-Haunt Drifter"]
    assert names(out, {:graveyard, :a}) == ["Counterspell"]
    assert out.zones.stack == []
  end

  test "a library card already visible to its owner keeps its prompt reference" do
    s =
      game(%{hand: [entry("Tome Scour")], battlefield: [entry(@leyline)]}, %{
        library: [entry("Progenitus")],
        battlefield: [entry("Elven Chorus")]
      })

    [id] = s.zones[{:library, :b}]
    {pending, _} = cast(s, {:player, :b})

    assert %{kind: :choose_replacement, options: opts} =
             Preme.Projection.for_player(pending, :b).pending_prompt

    assert opts.event.object_id == id

    assert Enum.any?(
             opts.candidates,
             &(&1.source_name == "Progenitus" and &1.source_object_id == id)
           )
  end

  test "only the owner can identify the card being milled when deciding which one to exile" do
    for [first, second] <- [
          ["Progenitus", "Blightsteel Colossus"],
          ["Blightsteel Colossus", "Progenitus"]
        ] do
      s =
        game(%{hand: [entry("Tome Scour")], battlefield: [entry(@leyline)]}, %{
          library: Enum.map([first, second], &entry/1)
        })

      {pending, _} = cast(s, {:player, :b})

      final =
        Enum.reduce([first, second], pending, fn name, state ->
          for viewer <- [:a, :spectator] do
            assert %{waiting_for: :b, kind: :choose_replacement, source: nil} =
                     Preme.Projection.for_player(state, viewer).pending_prompt
          end

          owner = Preme.Projection.for_player(state, :b)
          assert %{kind: :choose_replacement, options: opts} = owner.pending_prompt

          assert Enum.sort(Enum.map(opts.candidates, & &1.source_name)) ==
                   Enum.sort([name, @leyline])

          assert opts.event.object_id == nil
          card = Enum.find(opts.candidates, &(&1.source_name == name))
          assert card.source_object_id == nil
          assert card.text =~ name

          selected =
            if name == "Progenitus",
              do: Enum.find(opts.candidates, &(&1.source_name == @leyline)),
              else: card

          {next, _} = act(state, {:respond, selected.id})
          next
        end)

      assert names(final, :exile) == ["Progenitus"]
      assert names(final, {:library, :b}) == ["Blightsteel Colossus"]
    end
  end

  test "the controller of stolen Progenitus chooses whether to shuffle it into its owner's library" do
    s =
      game(
        %{
          hand: [entry("Day of Judgment")],
          battlefield: [entry(@rest)],
          library: [entry("Forest")]
        },
        %{battlefield: [entry("Progenitus")]}
      )

    [_, victim] = s.zones.battlefield
    {p, _} = s |> control(victim, :a) |> cast()

    assert %{kind: :choose_replacement, player_id: :a, options: %{candidates: cs}} =
             p.pending_prompt

    assert {:error, _} = Engine.handle_action(p, :a, {:respond, :stale})
    assert {:error, _} = Engine.handle_action(p, :b, {:respond, hd(cs).id})

    for opt <- cs do
      {out, events} = act(p, {:respond, opt.id})
      assert names(out, {:library, :a}) == ["Forest"]

      if opt.source_name == @rest do
        assert names(out, :exile) == ["Day of Judgment", "Progenitus"]
        refute Enum.any?(events, &is_struct(&1, Events.ShuffleLibrary))
      else
        assert names(out, {:library, :b}) == ["Progenitus"]
        assert names(out, :exile) == ["Day of Judgment"]
        assert %{player_id: :b} = single_event!(events, Events.ShuffleLibrary)
      end
    end
  end

  test "two replacement decisions can independently select opposite outcomes and leave sixth card" do
    s =
      game(%{hand: [entry("Tome Scour")], battlefield: [entry(@leyline)]}, %{
        library:
          Enum.map(
            ["Darksteel Colossus", "Island", "Blightsteel Colossus", "Swamp", "Forest", "Plains"],
            &entry/1
          )
      })

    {p, _} = cast(s, {:player, :b})

    assert %{kind: :choose_replacement, player_id: :b, options: %{candidates: cs}} =
             p.pending_prompt

    first = Enum.find(cs, &(&1.source_name == "Darksteel Colossus"))
    assert first
    {p2, events} = act(p, {:respond, first.id})

    assert %{kind: :choose_replacement, player_id: :b, options: %{candidates: cs2}} =
             p2.pending_prompt

    assert {:error, _} = Engine.handle_action(p2, :b, {:respond, first.id})
    second = Enum.find(cs2, &(&1.source_name == @leyline))
    {out, events2} = act(p2, {:respond, second.id})
    assert names(out, {:library, :b}) == ["Darksteel Colossus", "Plains"]
    assert names(out, :exile) == ["Blightsteel Colossus", "Forest", "Island", "Swamp"]
    single_event!(events ++ events2, Events.ShuffleLibrary)
    single_event!(events ++ events2, Events.CardsShown)
  end

  test "turn to frog disables Colossus redirect and indestructibility" do
    s =
      game(%{hand: [entry("Turn to Frog"), entry("Murder")]}, %{
        battlefield: [entry("Darksteel Colossus")]
      })

    [victim] = s.zones.battlefield
    {frog, _} = cast(s, {:object, victim})
    {out, _} = cast(frog, {:object, victim})
    assert names(out, {:graveyard, :b}) == ["Darksteel Colossus"]
  end

  test "bounce ignores graveyard replacements" do
    s =
      game(%{hand: [entry("Unsummon")], battlefield: [entry(@rest)]}, %{
        battlefield: [entry("Darksteel Colossus")]
      })

    [_, victim] = s.zones.battlefield
    {out, _} = cast(s, {:object, victim})
    assert names(out, {:hand, :b}) == ["Darksteel Colossus"]
    assert names(out, :exile) == ["Unsummon"]
  end

  test "Rest in Peace and Leyline have no effect while in the library" do
    s =
      game(%{hand: [entry("Tome Scour")]}, %{
        library: Enum.map([@rest, @leyline, "Island"], &entry/1)
      })

    {out, _} = cast(s, {:player, :b})
    assert names(out, {:graveyard, :b}) == ["Island", @leyline, @rest]
  end

  test "milling two self-redirecting cards reveals and shuffles each one" do
    s =
      game(%{hand: [entry("Tome Scour")]}, %{
        library: Enum.map(["Progenitus", "Island", "Darksteel Colossus"], &entry/1)
      })

    {out, events} = cast(s, {:player, :b})
    assert names(out, {:graveyard, :b}) == ["Island"]
    assert names(out, {:library, :b}) == ["Darksteel Colossus", "Progenitus"]
    assert 2 == Enum.count(events, &is_struct(&1, Events.ShuffleLibrary))
    assert 2 == Enum.count(events, &is_struct(&1, Events.CardsShown))
  end

  test "only a Modular creature that actually dies transfers counters, under its last controller" do
    for effect <- [@rest, @leyline], controller <- [:a, :b] do
      hybrid = Map.put(entry("Arcbound Hybrid"), :counters, %{"+1/+1" => 2})
      lancer = Map.put(entry("Arcbound Lancer"), :counters, %{"+1/+1" => 4})

      s =
        game(
          %{hand: [entry("Day of Judgment")], battlefield: [entry(effect), hybrid]},
          %{battlefield: [lancer, entry("Darksteel Myr")]}
        )

      [_, own, _, myr] = s.zones.battlefield
      {out, _} = s |> control(own, controller) |> cast()
      assert names(out, {:graveyard, :b}) == []

      if effect == @rest do
        assert names(out, :exile) == ["Arcbound Hybrid", "Arcbound Lancer", "Day of Judgment"]
        assert out.zones.stack == []
        assert out.pending_prompt == nil
      else
        assert names(out, :exile) == ["Arcbound Lancer"]
        assert names(out, {:graveyard, :a}) == ["Arcbound Hybrid", "Day of Judgment"]
        assert %{kind: :choose_targets, player_id: ^controller} = out.pending_prompt
        {stacked, _} = act(out, {:respond, [{:object, myr}]})
        {decision, _} = resolve(stacked)
        assert %{kind: :confirm_may, player_id: ^controller} = decision.pending_prompt
        {final, _} = act(decision, {:respond, true})
        assert final.objects[myr].counters == %{"+1/+1" => 2}
        assert final.zones.stack == []
        assert final.pending_prompt == nil
      end
    end
  end

  defp isolated_drifter(lib) do
    # Exercise the printed back face without enabling transform or disturb.
    face =
      CardLoader.parse_card(
        %{
          "name" => "Hook-Haunt Drifter",
          "oracle_id" => "isolated-drifter",
          # Synthetic cost lets us exercise the printed line on the stack.
          "mana_cost" => "{1}{U}",
          "layout" => "normal",
          "type_line" => "Creature — Spirit",
          "power" => "1",
          "toughness" => "2",
          "oracle_text" => "Flying\n#{Preme.TestText.line!(:drifter_redirect)}"
        },
        lib
      )

    assert face.supported?

    face
  end

  defp names(s, z), do: Enum.sort(Enum.map(s.zones[z], &s.objects[&1].base.name))
  defp entities(s, z), do: Enum.map(s.zones[z], &s.objects[&1].entity_id)

  defp game(a, b) do
    assert {:ok, s, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b],
               active_player_id: :a,
               step: :precombat_main,
               players: %{a: a, b: b}
             })

    mana = Enum.reduce([:W, :U, :B, :C], ManaPool.new(), &ManaPool.add(&2, &1, 8))
    put_in(s.players.a.mana_pool, mana)
  end

  defp control(s, id, pid) do
    effect = %ContinuousEffect{
      id: 100,
      timestamp: 100,
      controller_id: pid,
      duration: :until_end_of_turn,
      affected_object_ids: MapSet.new([id]),
      modifications: [{:layer2, {:set_controller, {:player, pid}}}]
    }

    %{s | continuous_effects: [effect]}
  end

  defp cast(s, target \\ nil) do
    s |> put_on_stack(target) |> resolve()
  end

  defp put_on_stack(s, target) do
    {select, _} = act(s, {:cast_spell, hd(s.zones[{:hand, :a}])})
    {pay, _} = if target, do: act(select, {:respond, [target]}), else: {select, []}
    assert %{kind: :pay_mana} = pay.pending_prompt
    {stacked, _} = unpack(PaymentPlanner.auto_pay(pay, :a, []))
    stacked
  end

  defp resolve(s) do
    {passed, _} = act(s, :pass_priority)
    act(passed, :pass_priority)
  end

  defp act(s, action) do
    pid = if s.pending_prompt, do: s.pending_prompt.player_id, else: s.priority_player_id
    unpack(checked_action(s, pid, action))
  end

  defp unpack({:ok, s, events}), do: {s, events}

  defp unpack(
         {:awaiting_input, pid, %{kind: :order_graveyard_cards, options: %{cards: ids}}, s,
          events}
       ) do
    {out, more} = unpack(checked_action(s, pid, {:respond, ids}))
    {out, events ++ more}
  end

  defp unpack({:awaiting_input, _, _, s, events}), do: {s, events}
  defp unpack(other), do: flunk(inspect(other, limit: 5))
end
