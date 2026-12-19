defmodule Preme.TVHandTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Engine, Events, GameState, ManaPool, PaymentPlanner}

  test "Blightning damages a player or planeswalker and the appropriate player discards two" do
    for target <- [:player, :walker] do
      s =
        board(["Blightning"], ["Elspeth, Knight-Errant", "Hill Giant"], [
          "Island",
          "Forest",
          "Mountain"
        ])

      [walker, creature] = s.zones.battlefield
      ref = if target == :player, do: {:player, :b}, else: {:object, walker}

      {:awaiting_input, :a, prompt, choosing, _} =
        checked_action(s, :a, {:cast_spell, hd(s.zones[{:hand, :a}])})

      assert prompt.kind == :choose_targets
      refute {:object, creature} in prompt.options.legal_targets
      assert ref in prompt.options.legal_targets

      {:awaiting_input, :b, %{kind: :discard, options: %{count: 2}}, discarding, events} =
        play(choosing, :a, {:respond, [ref]})

      assert %Events.DealDamage{target: ^ref, amount: 3} =
               single_event!(events, Events.DealDamage)

      [x, y, z] = s.zones[{:hand, :b}]
      assert {:error, _} = checked_action(discarding, :b, {:respond, [x]})
      {:ok, out, _} = play(discarding, :b, {:respond, [x, z]})
      assert out.zones[{:hand, :b}] == [y]
      assert length(out.zones[{:graveyard, :b}]) == 2
      assert out.players.b.life == if(target == :player, do: 17, else: 20)
      assert out.objects[walker].counters["loyalty"] == if(target == :player, do: 4, else: 1)
    end
  end

  test "Castigate reveals every card but the caster can exile only an opposing nonland" do
    s = board(["Castigate"], [], ["Island", "Hill Giant", "Forest"])
    [land, giant, other] = s.zones[{:hand, :b}]

    {:awaiting_input, :a, %{kind: :choose_objects, options: opts}, choosing, events} =
      cast(s, [{:player, :b}])

    assert opts.candidates == [giant]
    assert opts.revealed_hand == [land, giant, other]
    shown = single_event!(events, Events.CardsShown)
    assert shown.entity_ids == Enum.map([land, giant, other], &s.objects[&1].entity_id)
    assert {:error, _} = checked_action(choosing, :a, {:respond, [land]})
    {:ok, out, events} = play(choosing, :a, {:respond, [giant]})
    assert out.zones[{:hand, :b}] == [land, other]
    assert [exiled] = out.zones.exile
    assert out.objects[exiled].entity_id == s.objects[giant].entity_id
    refute Enum.any?(events, &is_struct(&1, Events.DiscardCard))
  end

  test "Castigate resolves an all-land hand without offering an illegal choice" do
    s = board(["Castigate"], [], ["Island", "Forest"])
    {:ok, out, events} = cast(s, [{:player, :b}])
    assert out.zones[{:hand, :b}] == s.zones[{:hand, :b}]
    assert out.zones.exile == []
    single_event!(events, Events.CardsShown)
  end

  test "Dark Confidant reveals and moves the top card on its controller's upkeep without a draw" do
    for source <- ["Dark Confidant", "Dark Tutelage"],
        {library, life} <- [
          {["Hill Giant", "Island"], 16},
          {["Forest", "Hill Giant"], 20},
          {[], 20}
        ] do
      {:ok, s, _} =
        Engine.from_setup(%{
          turn_order: [:a, :b],
          active_player_id: :b,
          step: :end_step,
          players: %{
            a: %{battlefield: [entry(source)], library: entries(library)},
            b: %{}
          }
        })

      {:ok, waiting, _} = checked_action(s, :b, :pass_priority)
      {:ok, trigger, _} = checked_action(waiting, :a, :pass_priority)
      assert trigger.step == :upkeep
      assert [_] = trigger.zones.stack
      {:ok, out, events} = play(trigger, :a, :pass_priority)
      assert out.players.a.life == life
      assert out.zones[{:library, :a}] == Enum.drop(s.zones[{:library, :a}], 1)
      refute Enum.any?(events, &is_struct(&1, Events.DrawCard))

      if library == [] do
        assert out.zones[{:hand, :a}] == []
        refute Enum.any?(events, &is_struct(&1, Events.CardsShown))
      else
        [id] = out.zones[{:hand, :a}]
        assert out.objects[id].base.name == hd(library)
        assert single_event!(events, Events.CardsShown).entity_ids == [out.objects[id].entity_id]
      end
    end
  end

  test "removing one of two Oblivion Rings returns only its own card, under its owner's control" do
    s = board(["Oblivion Ring", "Oblivion Ring", "Disenchant"], ["Hill Giant", "Bear Cub"], [])
    [giant, cub] = s.zones.battlefield
    {:ok, first, _} = cast(s, [{:object, giant}])
    [ring] = first.zones.battlefield -- [cub]
    {:ok, both, _} = cast(first, [{:object, cub}])
    assert length(both.zones.exile) == 2
    {:ok, out, _} = cast(both, [{:object, ring}])
    assert [exiled] = out.zones.exile
    assert out.objects[exiled].entity_id == s.objects[cub].entity_id
    [returned] = out.zones.battlefield -- both.zones.battlefield
    assert out.objects[returned].controller_id == :b
    assert out.objects[returned].entity_id == s.objects[giant].entity_id
    refute returned == giant
  end

  test "if the Ring leaves before its enter trigger resolves the later exile persists" do
    s = board(["Oblivion Ring", "Disenchant"], ["Hill Giant", "Bear Cub"], [])
    [giant, _] = s.zones.battlefield
    {:awaiting_input, :a, %{kind: :choose_targets}, choosing, _} = cast(s, [])
    [ring] = choosing.zones.battlefield -- s.zones.battlefield
    {:ok, stacked, _} = checked_action(choosing, :a, {:respond, [{:object, giant}]})
    {:ok, out, _} = cast(stacked, [{:object, ring}])
    assert [exiled] = out.zones.exile
    assert out.objects[exiled].entity_id == s.objects[giant].entity_id
    refute ring in out.zones.battlefield
  end

  test "the other linked enter/leave pairs return the exact card on removal" do
    for {source, target} <- [
          {"Faceless Butcher", "Hill Giant"},
          {"Faceless Devourer", "Soltari Foot Soldier"},
          {"Fiend Hunter", "Hill Giant"},
          {"Journey to Nowhere", "Hill Giant"},
          {"Leonin Relic-Warder", "Ornithopter"},
          {"Petravark", "Island"},
          {"Slithery Stalker", "Bear Cub"}
        ] do
      removal = if source == "Journey to Nowhere", do: "Disenchant", else: "Unsummon"
      s = board([source, removal], [target], [])
      [victim] = s.zones.battlefield
      result = cast(s, [{:object, victim}])

      {:ok, mid, _} =
        case result do
          {:awaiting_input, :a, %{kind: :confirm_may}, choice, _} ->
            play(choice, :a, {:respond, true})

          other ->
            other
        end

      [exiled] = mid.zones.exile
      assert mid.objects[exiled].entity_id == s.objects[victim].entity_id
      [permanent] = mid.zones.battlefield
      {:ok, out, _} = cast(mid, [{:object, permanent}])
      assert out.zones.exile == []
      [returned] = out.zones.battlefield
      assert out.objects[returned].entity_id == s.objects[victim].entity_id
      assert out.objects[returned].controller_id == :b
    end
  end

  test "Aggressive Negotiations can exile a card with no friendly creature" do
    s = board(["Aggressive Negotiations"], [], ["Island", "Hill Giant"])
    [_, giant] = s.zones[{:hand, :b}]

    {:awaiting_input, :a, %{kind: :choose_targets, options: %{max_targets: 0}}, selecting, _} =
      cast(s, [{:player, :b}])

    {:awaiting_input, :a, %{kind: :choose_objects}, choosing, _} =
      play(selecting, :a, {:respond, []})

    {:ok, out, _} = play(choosing, :a, {:respond, [giant]})
    assert [exiled] = out.zones.exile
    assert out.objects[exiled].entity_id == s.objects[giant].entity_id
  end

  test "a token copy links its own enter and leave triggers" do
    s = board(["Heat Shimmer", "Unsummon"], ["Faceless Butcher", "Hill Giant"], [])
    [original, victim] = s.zones.battlefield
    {:awaiting_input, :a, %{kind: :choose_targets}, choosing, _} = cast(s, [{:object, original}])
    {:ok, mid, _} = play(choosing, :a, {:respond, [{:object, victim}]})
    [copy] = mid.zones.battlefield -- [original]
    assert [_] = mid.zones.exile
    {:ok, out, _} = cast(mid, [{:object, copy}])
    assert out.zones.exile == []
    [returned] = out.zones.battlefield -- [original]
    assert out.objects[returned].entity_id == s.objects[victim].entity_id
  end

  test "a saved discard choice predating the exile option still discards" do
    s = board(["Distress"], [], ["Island", "Hill Giant"])
    [_, giant] = s.zones[{:hand, :b}]
    {:awaiting_input, :a, prompt, choosing, _} = cast(s, [{:player, :b}])
    {m, f, meta} = prompt.continuation
    legacy = put_in(choosing.pending_prompt.continuation, {m, f, Map.delete(meta, :hand_action)})
    {:ok, restored} = GameState.from_binary(GameState.to_binary(legacy))
    {:ok, out, events} = play(restored, :a, {:respond, [giant]})
    single_event!(events, Events.DiscardCard)
    assert out.zones.exile == []
    assert [_] = out.zones[{:graveyard, :b}]
  end

  defp entries(names), do: Enum.map(names, &entry/1)

  defp board(spells, battlefield, hand) do
    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        active_player_id: :a,
        step: :precombat_main,
        players: %{
          a: %{hand: entries(spells)},
          b: %{
            battlefield:
              Enum.map(entries(battlefield), fn e ->
                if e.card_def.loyalty, do: Map.put(e, :counters, %{"loyalty" => 4}), else: e
              end),
            hand: entries(hand)
          }
        }
      })

    mana = Enum.reduce([:W, :R, :B, :U], ManaPool.new(), &ManaPool.add(&2, &1, 10))
    put_in(s.players.a.mana_pool, mana)
  end

  defp cast(s, targets), do: play(s, :a, {:cast_spell, hd(s.zones[{:hand, :a}])}, targets)

  defp play(s, pid, action, targets \\ []) do
    advance(checked_action(s, pid, action), targets, [], 0)
  end

  defp advance(result, targets, history, i) do
    assert i < 25

    case result do
      {:ok, %{zones: %{stack: []}} = s, events} ->
        {:ok, s, history ++ events}

      {:ok, s, events} ->
        advance(
          checked_action(s, s.priority_player_id, :pass_priority),
          targets,
          history ++ events,
          i + 1
        )

      {:awaiting_input, pid, %{kind: :order_graveyard_cards, options: %{cards: ids}}, s, events} ->
        advance(checked_action(s, pid, {:respond, ids}), targets, history ++ events, i + 1)

      {:awaiting_input, pid, %{kind: :pay_mana}, s, events} ->
        advance(PaymentPlanner.auto_pay(s, pid, []), targets, history ++ events, i + 1)

      {:awaiting_input, pid, %{kind: :choose_targets}, s, events} when targets != [] ->
        advance(checked_action(s, pid, {:respond, targets}), [], history ++ events, i + 1)

      {:awaiting_input, pid, p, s, events} ->
        {:awaiting_input, pid, p, s, history ++ events}

      error ->
        flunk(inspect(error, limit: 8))
    end
  end
end
