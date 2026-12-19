defmodule Preme.TVChoicesTest do
  use ExUnit.Case, async: true

  import Preme.Test.Vintage, only: [checked_action: 3, entry: 1, single_event!: 2]
  alias Preme.{Characteristics, Engine, Events, GameState, ManaPool, PaymentPlanner, Projection}
  alias Preme.Effects.VM
  alias Preme.Playtest.Policy.Heuristic

  @jace "Jace, the Mind Sculptor"
  @decree "Decree of Justice"

  test "Cataclysm retains exactly the union of legal selections on small mixed boards" do
    # Independent type table. Enumerate every subset, then every valid assignment.
    cards = [
      {"Ornithopter", [:artifact, :creature]},
      {"Bear Cub", [:creature]},
      {"Glorious Anthem", [:enchantment]},
      {"Plains", [:land]},
      {walker(3), []}
    ]

    boards = Enum.reduce(cards, [[]], fn card, acc -> acc ++ Enum.map(acc, &[card | &1]) end)

    for board <- boards do
      state = setup_game(%{hand: ["Cataclysm"], battlefield: Enum.map(board, &elem(&1, 0))}, %{})

      pairs =
        for {id, {_, types}} <- Enum.zip(state.zones.battlefield, board),
            type <- types,
            do: {type, id}

      legal = Enum.group_by(pairs, &elem(&1, 0), &elem(&1, 1))
      {pending, _} = advance(state, cast(state))
      check_keep_assignments(pending, legal)
    end
  end

  defp check_keep_assignments(state, legal) when map_size(legal) == 0 do
    assert state.zones.battlefield == []
  end

  defp check_keep_assignments(state, legal) do
    assert %{kind: :choose_keep_per_type} = state.pending_prompt
    assert state.pending_prompt.options.candidates_by_type == legal

    answers =
      Enum.reduce(legal, [%{}], fn {type, ids}, acc ->
        for id <- ids, choice <- acc, do: Map.put(choice, type, id)
      end)

    for answer <- answers do
      {out, _} = advance(state, {:respond, answer})
      assert MapSet.new(out.zones.battlefield) == MapSet.new(Map.values(answer))
    end
  end

  test "a legacy keep prompt retains the all-types rule for the following player" do
    state = setup_game(%{battlefield: ["Plains"]}, %{battlefield: [walker(3)]})
    [land, planeswalker] = state.zones.battlefield

    assert {:awaiting_input, :a, prompt, pending, _} =
             VM.run(
               state,
               {:choose_keep_per_type_and_sacrifice, :each_player},
               %{controller_id: :a},
               {Preme.Turn, :grant_priority_with_sba, :a}
             )

    {m, f, meta} = prompt.continuation

    legacy =
      put_in(
        pending.pending_prompt.continuation,
        {m, f, Map.drop(meta, [:allowed_types, :previous_choices])}
      )

    {:ok, restored} = GameState.from_binary(GameState.to_binary(legacy))
    {:awaiting_input, :b, second, _, _} = checked_action(restored, :a, {:respond, %{land: land}})
    assert second.options.candidates_by_type == %{planeswalker: [planeswalker]}
  end

  test "Cataclysm gathers both decisions before sacrificing, and excludes planeswalkers" do
    state =
      setup_game(
        %{
          hand: ["Cataclysm"],
          battlefield: ["Ornithopter", "Bear Cub", "Glorious Anthem", "Plains"]
        },
        %{battlefield: [walker(3), "Island", "Swamp"]}
      )

    [thopter, cub, anthem, land, walker, island, swamp] = state.zones.battlefield
    {a, _} = advance(state, cast(state))
    assert %{kind: :choose_keep_per_type, player_id: :a} = a.pending_prompt
    assert :land in a.pending_prompt.options.types
    keep = %{artifact: thopter, creature: thopter, enchantment: anthem, land: land}
    assert {:error, _} = checked_action(a, :a, {:respond, %{keep | artifact: cub}})
    {b, _} = advance(a, {:respond, keep})
    assert b.zones.battlefield == state.zones.battlefield
    assert Projection.for_player(b, :b).pending_prompt.options.previous_choices == %{a: keep}
    assert %{player_id: :b, options: %{types: [:land]}} = b.pending_prompt
    assert {:error, _} = checked_action(b, :b, {:respond, %{land: island, planeswalker: walker}})
    {done, events} = advance(b, {:respond, %{land: island}})
    assert done.zones.battlefield == [thopter, anthem, land, island]

    assert for(%Events.MoveZone{reason: :sacrifice, object_id: oid} <- events, do: oid) ==
             [cub, walker, swamp]
  end

  test "Tithe checks the targeted opponent's land count and reveals just the chosen Plains" do
    for {lands, limit} <- [{[], 1}, {["Forest"], 1}, {["Forest", "Island"], 2}] do
      state =
        setup_game(
          %{hand: ["Tithe"], battlefield: ["Plains"], library: ["Tundra", "Forest", "Plains"]},
          %{battlefield: lands}
        )

      [dual, forest, basic] = state.zones[{:library, :a}]
      {target, _} = advance(state, cast(state))
      assert {:error, _} = checked_action(target, :a, {:respond, [{:player, :a}]})
      {search, _} = advance(target, {:respond, [{:player, :b}]})

      assert %{
               kind: :search_library,
               options: %{min: 0, max: ^limit, candidates: [^dual, ^basic]}
             } =
               search.pending_prompt

      assert {:error, _} = checked_action(search, :a, {:respond, [forest]})

      if limit == 1,
        do: assert({:error, _} = checked_action(search, :a, {:respond, [dual, basic]}))

      chosen = Enum.take([dual, basic], limit)
      {done, events} = advance(search, {:respond, chosen})
      assert entities(done, {:hand, :a}) == Enum.map(chosen, &state.objects[&1].entity_id)

      assert %Events.CardsShown{viewers: [:a, :b], entity_ids: shown} =
               single_event!(events, Events.CardsShown)

      assert shown == entities(done, {:hand, :a})
      assert %Events.ShuffleLibrary{player_id: :a} = single_event!(events, Events.ShuffleLibrary)
      {empty, _} = advance(search, {:respond, []})
      assert empty.zones[{:hand, :a}] == []
    end
  end

  test "Decree of Justice pays double X plus four to cast, making X flying Angels" do
    state = setup_game(%{hand: [@decree]}, %{})
    {choose, _} = advance(state, cast(state))
    assert choose.pending_prompt.kind == :choose_x
    {done, _} = advance(choose, {:respond, 2})
    assert done.players.a.mana_pool.mana[:W] == 0
    assert_tokens(done, 2, "Angel", 4, [:flying])
  end

  test "Decree of Justice cycles for three, pays or declines X before drawing, with no extra trigger" do
    state = setup_game(%{hand: [@decree]}, %{})
    {pay, _} = advance(state, {:activate_ability, hd(state.zones[{:hand, :a}]), {:line, 2}})
    assert %{kind: :pay_optional_cost, options: %{has_x?: true}} = pay.pending_prompt
    assert pay.players.a.mana_pool.mana[:W] == 5
    assert pay.zones[{:hand, :a}] == []
    assert {:error, _} = checked_action(pay, :a, {:respond, {:pay_x, 6}})

    for {answer, n} <- [
          {:decline, 0},
          {{:pay_x, 0}, 0},
          {{:pay_x, 3}, 3},
          {{:auto_pay_x, 2, :auto}, 2},
          {false, 0},
          {{:pay_x, 2, %{W: 2}}, 2}
        ] do
      assert {:ok, before_draw, _} = checked_action(pay, :a, {:respond, answer})
      assert length(before_draw.zones.stack) == 1
      assert before_draw.players.a.mana_pool.mana[:W] == 5 - n
      assert before_draw.zones[{:hand, :a}] == []
      assert_tokens(before_draw, n, "Soldier", 1, [])
      {done, _} = advance(before_draw, :pass_priority)
      assert entities(done, {:hand, :a}) == Enum.take(entities(state, {:library, :a}), 1)
    end
  end

  test "Jace +2 looks privately at the target's top card and may put it on the bottom" do
    state = setup_game(%{battlefield: [walker(3)]}, %{library: ["Island", "Plains", "Forest"]})
    [first, second, third] = state.zones[{:library, :b}]
    {target, _} = advance(state, loyalty(state, 1))
    {choice, events} = advance(target, {:respond, [{:player, :b}]})

    assert %{player_id: :a, kind: :choose_objects, options: %{candidates: [^first]}} =
             choice.pending_prompt

    assert %{viewers: [:a], entity_ids: [id]} = single_event!(events, Events.CardsShown)
    assert id == state.objects[first].entity_id

    assert [%{name: "Island", object_id: ^first}] =
             Projection.for_player(choice, :a).pending_prompt.options.cards

    for viewer <- [:b, :spectator] do
      other = Projection.for_player(choice, viewer).pending_prompt
      assert other.waiting_for == :a
      refute Map.has_key?(other, :options)
    end

    assert {:error, _} = checked_action(choice, :a, {:respond, [second]})

    for {selection, order} <- [{[first], [first, second, third]}, {[], [second, third, first]}] do
      {done, _} = advance(choice, {:respond, selection})
      assert done.zones[{:library, :b}] == order
      assert done.objects[hd(done.zones.battlefield)].counters == %{"loyalty" => 5}
    end
  end

  test "Jace 0 puts any two cards back top first, without revealing either" do
    state =
      setup_game(
        %{
          battlefield: [walker(3)],
          hand: ["Swamp"],
          library: ["Island", "Plains", "Forest", "Mountain"]
        },
        %{}
      )

    {choice, draws} = advance(state, loyalty(state, 2))
    assert length(for %Events.DrawCard{} <- draws, do: true) == 3
    [old, first, second, third] = choice.zones[{:hand, :a}]
    assert {:error, _} = checked_action(choice, :a, {:respond, [second, second]})
    assert {:error, _} = checked_action(choice, :a, {:respond, [old]})
    {done, events} = advance(choice, {:respond, [second, old]})
    assert done.zones[{:hand, :a}] == [first, third]

    assert entities(done, {:library, :a}) == [
             choice.objects[second].entity_id,
             choice.objects[old].entity_id | entities(choice, {:library, :a})
           ]

    refute Enum.any?(events, &is_struct(&1, Events.CardsShown))

    for viewer <- [:b, :spectator] do
      redacted = Projection.filter_events(events, choice, done, viewer)
      assert [nil, nil] == for(%{type: :move_zone, card: card} <- redacted, do: card)
    end
  end

  for {name, source, destination} <- [
        {"Brainstorm", :hand, {:graveyard, :a}},
        {"Brainstone", :battlefield, {:graveyard, :a}},
        {"Riverwise Augur", :hand, :battlefield}
      ] do
    test "#{name} draws three before returning two cards top first" do
      {state, action, source_id} = draw_setup(unquote(source), unquote(name))
      {choice, draws} = advance(state, action)
      assert %{kind: :choose_objects, options: %{min: 2, max: 2}} = choice.pending_prompt
      assert length(for %Events.DrawCard{} <- draws, do: true) == 3
      [old, first, second, third] = choice.zones[{:hand, :a}]
      {done, _} = advance(choice, {:respond, [third, old]})
      assert done.zones[{:hand, :a}] == [first, second]

      assert entities(done, {:library, :a}) == [
               choice.objects[third].entity_id,
               choice.objects[old].entity_id | entities(choice, {:library, :a})
             ]

      assert state.objects[source_id].entity_id in entities(
               done,
               unquote(Macro.escape(destination))
             )
    end
  end

  test "Rise of the Hobgoblins creates red and white Goblin Soldiers for X on entry" do
    state = setup_game(%{hand: ["Rise of the Hobgoblins"]}, %{})
    {hybrid, _} = advance(state, cast(state))
    assert hybrid.pending_prompt.kind == :choose_hybrid
    {pay, _} = advance(hybrid, {:respond, %{W: 2}})
    assert %{kind: :pay_optional_cost, options: %{has_x?: true}} = pay.pending_prompt
    [enchantment] = pay.zones.battlefield
    {declined, _} = advance(pay, {:respond, :decline})
    assert declined.zones.battlefield == [enchantment]

    {done, _} = advance(pay, {:respond, {:pay_x, 3}})
    assert done.players.a.mana_pool.mana[:W] == 3
    tokens = done.zones.battlefield -- [enchantment]
    assert length(tokens) == 3

    for id <- tokens do
      assert done.objects[id].kind == :token
      assert {:ok, chars} = Characteristics.get(done, id)
      assert Enum.sort(chars.subtypes) == ["Goblin", "Soldier"]
      assert Enum.sort(chars.colors) == [:red, :white]
      assert chars.power == 1 and chars.toughness == 1
    end
  end

  test "Jace -1 returns a targeted creature to hand" do
    state = setup_game(%{battlefield: [walker(3)]}, %{battlefield: ["Bear Cub"]})
    [walker, cub] = state.zones.battlefield
    {target, _} = advance(state, loyalty(state, 3))
    {done, _} = advance(target, {:respond, [{:object, cub}]})
    assert entities(done, {:hand, :b}) == [state.objects[cub].entity_id]
    assert done.objects[walker].counters == %{"loyalty" => 2}
  end

  test "Jace -12 exiles the old library before shuffling the hand, including an empty hand" do
    for hand <- [[], ["Island", "Swamp"]] do
      state = setup_game(%{battlefield: [walker(12)]}, %{hand: hand})
      {target, _} = advance(state, loyalty(state, 4))
      {done, events} = advance(target, {:respond, [{:player, :b}]})
      assert entities(done, :exile) == entities(state, {:library, :b})
      assert done.zones[{:hand, :b}] == []
      assert Enum.sort(entities(done, {:library, :b})) == Enum.sort(entities(state, {:hand, :b}))
      assert %Events.ShuffleLibrary{player_id: :b} = single_event!(events, Events.ShuffleLibrary)
      assert done.zones.battlefield == []
    end
  end

  defp draw_setup(source, name) do
    board =
      case source do
        :hand -> %{hand: [name, "Swamp"]}
        :battlefield -> %{battlefield: [name], hand: ["Swamp"]}
      end

    state = setup_game(Map.put(board, :library, ["Island", "Plains", "Forest", "Mountain"]), %{})
    state = put_in(state.players.a.mana_pool, ManaPool.add(ManaPool.new(), :U, 4))

    case source do
      :hand ->
        {state, cast(state), hd(state.zones[{:hand, :a}])}

      :battlefield ->
        id = hd(state.zones.battlefield)
        {state, {:activate_ability, id, {:line, 1}}, id}
    end
  end

  defp assert_tokens(state, count, subtype, stat, keywords) do
    assert length(state.zones.battlefield) == count

    for id <- state.zones.battlefield do
      assert state.objects[id].kind == :token
      assert {:ok, chars} = Characteristics.get(state, id)
      assert chars.subtypes == [subtype]
      assert chars.colors == [:white]
      assert chars.power == stat and chars.toughness == stat
      assert chars.keywords == MapSet.new(keywords)
    end
  end

  defp walker(n), do: Map.put(entry(@jace), :counters, %{"loyalty" => n})
  defp entities(state, zone), do: Enum.map(state.zones[zone], &state.objects[&1].entity_id)
  defp cast(state), do: {:cast_spell, hd(state.zones[{:hand, :a}])}
  defp loyalty(state, line), do: {:activate_ability, hd(state.zones.battlefield), {:line, line}}

  defp setup_game(a, b) do
    players =
      for {pid, board} <- [a: a, b: b], into: %{} do
        zones = Map.put_new(board, :library, ["Island", "Forest", "Plains"])

        {pid,
         Map.new(zones, fn {zone, cards} ->
           {zone,
            Enum.map(cards, fn
              name when is_binary(name) -> entry(name)
              obj -> obj
            end)}
         end)}
      end

    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        active_player_id: :a,
        step: :precombat_main,
        players: players
      })

    put_in(state.players.a.mana_pool, ManaPool.add(ManaPool.new(), :W, 8))
  end

  defp advance(state, action) do
    pid =
      if state.pending_prompt, do: state.pending_prompt.player_id, else: state.priority_player_id

    drive(checked_action(state, pid, action), [])
  end

  defp drive({:ok, %{zones: %{stack: []}} = state, events}, prior), do: {state, prior ++ events}

  defp drive({:ok, state, events}, prior),
    do: drive(checked_action(state, state.priority_player_id, :pass_priority), prior ++ events)

  defp drive({:awaiting_input, pid, %{kind: :pay_mana}, state, events}, prior),
    do: drive(PaymentPlanner.auto_pay(state, pid, []), prior ++ events)

  defp drive(
         {:awaiting_input, pid, %{kind: :order_graveyard_cards, options: %{cards: ids}}, state,
          events},
         prior
       ),
       do: drive(checked_action(state, pid, {:respond, ids}), prior ++ events)

  defp drive({:awaiting_input, pid, _, state, events}, prior) do
    # The playtest and TV fallback must be able to answer every projected choice.
    view = Projection.for_player(state, pid)

    {answer, _} =
      Heuristic.default_prompt_answer(view, view.pending_prompt, %{})

    refute match?({:error, _}, checked_action(state, pid, {:respond, answer}))
    {state, prior ++ events}
  end
end
