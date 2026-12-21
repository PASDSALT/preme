defmodule Preme.VintagePrivateSearchTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  import Preme.Test.CopyCost, only: [act: 2, reply: 2]
  alias Preme.{Engine, Events, ManaPool, PaymentPlanner, Projection}

  @library ["Island", "Bear Cub", "Lightning Bolt", "Plains", "Hill Giant"]
  defp setup_search(hand, field \\ [], library \\ @library) do
    assert {:ok, s, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b],
               step: :precombat_main,
               players: %{
                 a: %{
                   hand: Enum.map(hand, &entry/1),
                   battlefield: field,
                   library: Enum.map(library, &entry/1)
                 },
                 b: %{library: List.duplicate(entry("Forest"), 6)}
               }
             })

    put_in(s.players.a.mana_pool, ManaPool.add(ManaPool.new(), :B, 10))
  end

  defp cast(s) do
    [id | _] = s.zones[{:hand, :a}]
    act(s, {:cast_spell, id})
  end

  defp pay(%{pending_prompt: %{kind: :pay_mana}} = s) do
    case PaymentPlanner.auto_pay(s, :a, []) do
      {:ok, out, _} -> out
      {:awaiting_input, :a, _, out, _} -> out
    end
  end

  defp pay(s), do: s

  defp search(s) do
    assert [_] = s.zones.stack
    first = act(s, :pass_priority)

    assert {:awaiting_input, :a, %{kind: :search_library}, ask, events} =
             checked_action(first, :b, :pass_priority)

    lib = s.zones[{:library, :a}]
    n = min(length(lib), 1)
    assert %{min: ^n, max: ^n, candidates: ^lib, library: ^lib} = ask.pending_prompt.options
    refute Enum.any?(events, &is_struct(&1, Events.ShuffleLibrary))

    if lib != [] do
      assert %{viewers: [:a], reason: :search, entity_ids: ids} =
               single_event!(events, Events.CardsShown)

      assert ids == Enum.map(lib, &s.objects[&1].entity_id)
    end

    ask
  end

  defp take_card(ask, id) do
    lib = ask.zones[{:library, :a}]
    assert {:ok, out, events} = checked_action(ask, :a, {:respond, [id]})
    assert %{player_id: :a} = single_event!(events, Events.ShuffleLibrary)
    refute Enum.any?(events, &is_struct(&1, Events.CardsShown))

    assert [
             %Events.MoveZone{
               reason: :search,
               object_id: ^id,
               to: {:hand, :a},
               new_object_id: new
             },
             %Events.ShuffleLibrary{}
           ] =
             Enum.filter(events, fn e ->
               is_struct(e, Events.ShuffleLibrary) or match?(%Events.MoveZone{reason: :search}, e)
             end)

    assert new != id and new in out.zones[{:hand, :a}]
    assert out.objects[new].entity_id == ask.objects[id].entity_id
    assert Enum.sort(out.zones[{:library, :a}]) == Enum.sort(lib -- [id])
    assert out.zones[{:library, :b}] == ask.zones[{:library, :b}]
    assert out.zones.stack == []
    out
  end

  defp order_cost(s, count) do
    assert %{kind: :order_graveyard_cards, options: %{cards: ids}} = s.pending_prompt
    assert length(ids) == count
    reply(s, ids)
  end

  defp choose(s) do
    ask = search(s)
    take_card(ask, List.last(ask.pending_prompt.options.candidates))
  end

  for name <- ["Demonic Tutor", "Diabolic Tutor", "Razaketh's Rite", "Grim Tutor"] do
    test "#{name} requires one card of any type without revealing it" do
      name = unquote(name)
      ask = setup_search([name]) |> cast() |> pay() |> search()
      assert ask.players.a.life == 20
      ids = ask.zones[{:library, :a}]
      [one, two | _] = ids
      foreign = hd(ask.zones[{:library, :b}])

      for invalid <- [[], [one, two], [one, one], [foreign]] do
        assert {:error, :invalid_search_choice} = checked_action(ask, :a, {:respond, invalid})
      end

      for id <- ids do
        out = take_card(ask, id)
        assert out.players.a.life == if(name == "Grim Tutor", do: 17, else: 20)
        assert [_] = out.zones[{:hand, :a}]
      end
    end
  end

  test "only the searching player sees candidates" do
    ask = setup_search(["Demonic Tutor"]) |> cast() |> pay() |> search()
    opts = Projection.for_player(ask, :a).pending_prompt.options
    assert Enum.map(opts.library, & &1.name) == @library

    for viewer <- [:b, :spectator] do
      prompt = Projection.for_player(ask, viewer).pending_prompt
      assert %{waiting_for: :a, kind: :search_library} = prompt
      refute Map.has_key?(prompt, :options)
    end
  end

  test "different choices are indistinguishable to opponents and spectators" do
    ask = setup_search(["Demonic Tutor"]) |> cast() |> pay() |> search()
    states = Enum.map(ask.pending_prompt.options.candidates, &take_card(ask, &1))

    for viewer <- [:b, :spectator] do
      views = Enum.map(states, &Projection.for_player(&1, viewer))
      assert length(Enum.uniq(views)) == 1
    end

    assert length(Enum.uniq_by(states, &Projection.for_player(&1, :a))) == length(@library)
  end

  test "a singleton must move and its now-empty library still shuffles" do
    ask = setup_search(["Demonic Tutor"], [], ["Island"]) |> cast() |> pay() |> search()
    assert {:error, :invalid_search_choice} = checked_action(ask, :a, {:respond, []})
    [id] = ask.zones[{:library, :a}]
    assert take_card(ask, id).zones[{:library, :a}] == []
  end

  test "empty search still shuffles and applies Grim Tutor life loss" do
    ask = setup_search(["Grim Tutor"], [], []) |> cast() |> pay() |> search()
    assert {:ok, out, events} = checked_action(ask, :a, {:respond, []})
    assert %{player_id: :a} = single_event!(events, Events.ShuffleLibrary)
    assert out.players.a.life == 17
    assert out.zones[{:hand, :a}] == []
  end

  test "Demonic Collusion can buy back by discarding two cards" do
    s = setup_search(["Demonic Collusion", "Plains", "Forest"])
    [id | cost] = s.zones[{:hand, :a}]
    offer = cast(s)
    assert %{kind: :choose_buyback} = offer.pending_prompt
    paid = offer |> reply(true) |> pay() |> reply(cost)
    done = paid |> order_cost(2) |> choose()
    assert length(done.zones[{:hand, :a}]) == 2

    assert Enum.any?(
             done.zones[{:hand, :a}],
             &(done.objects[&1].entity_id == s.objects[id].entity_id)
           )
  end

  test "Diabolic Intent sacrifices before searching" do
    s = setup_search(["Diabolic Intent"], [entry("Bear Cub")])
    [cub] = s.zones.battlefield
    stack = s |> cast() |> pay() |> reply([cub])
    assert stack.zones.battlefield == []
    assert [_] = choose(stack).zones[{:hand, :a}]
  end

  for {name, line} <- [{"Planar Portal", 1}, {"Ring of Three Wishes", 2}] do
    test "#{name} pays before searching" do
      name = unquote(name)

      source =
        if name == "Planar Portal",
          do: entry(name),
          else: Map.put(entry(name), :counters, %{"wish" => 3})

      s = setup_search([], [source])
      [id] = s.zones.battlefield
      stack = s |> act({:activate_ability, id, {:line, unquote(line)}}) |> pay()
      assert stack.objects[id].tapped?
      if name == "Ring of Three Wishes", do: assert(stack.objects[id].counters["wish"] == 2)
      assert [_] = choose(stack).zones[{:hand, :a}]
    end
  end

  test "Razaketh pays life and sacrifices another creature" do
    s = setup_search([], [entry("Razaketh, the Foulblooded"), entry("Bear Cub")])
    [id, cub] = s.zones.battlefield
    ask = act(s, {:activate_ability, id, {:line, 2}})
    assert %{kind: :pay_cost_objects} = ask.pending_prompt
    assert {:error, _} = checked_action(ask, :a, {:respond, [id]})
    stack = reply(ask, [cub])
    assert stack.players.a.life == 18
    assert stack.zones.battlefield == [id]
    assert [_] = choose(stack).zones[{:hand, :a}]
  end

  test "Tamiyo's Journal consumes three Clues" do
    s = setup_search([], [entry("Tamiyo's Journal") | List.duplicate(entry("Candy Trail"), 3)])
    [id | clues] = s.zones.battlefield
    stack = s |> act({:activate_ability, id, {:line, 2}}) |> reply(clues) |> order_cost(3)
    assert stack.zones.battlefield == [id]
    assert stack.objects[id].tapped?
    assert [_] = choose(stack).zones[{:hand, :a}]
  end

  test "Profane Tutor resolves after both suspend counters expire" do
    s = setup_search(["Profane Tutor"])
    [id] = s.zones[{:hand, :a}]
    suspended = s |> act({:special_action, id, :suspend}) |> reply(%{pay: %{B: 2}})
    assert [exiled] = suspended.zones.exile
    assert suspended.objects[exiled].counters["time"] == 2

    offer =
      Enum.reduce_while(1..100, suspended, fn _, state ->
        case state.pending_prompt do
          nil -> {:cont, act(state, :pass_priority)}
          %{kind: :declare_attackers} -> {:cont, reply(state, %{})}
          _ -> {:halt, state}
        end
      end)

    assert %{kind: :choose_cast_from_exile, options: %{cards: [^exiled]}} = offer.pending_prompt
    done = offer |> reply({:cast, exiled}) |> choose()
    assert length(done.zones[{:hand, :a}]) == length(offer.zones[{:hand, :a}]) + 1
  end
end
