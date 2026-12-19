defmodule Preme.VintageLandEntryTest do
  use ExUnit.Case, async: true

  alias Preme.{Engine, Events, Projection, TestCardStore}
  alias Preme.Playtest.Policy.Heuristic
  import Preme.Test.Vintage, only: [checked_action: 4]

  # Cards with an additional "enters untapped" trigger all offer surveil as mode 2.
  @modal [
    "Federation Outpost",
    "Ni'Var Science Academy",
    "Q Continuum",
    "Quark's Bar",
    "The Unicomplex"
  ]
  @families [
    {:at_least_two,
     @modal ++
       [
         "Deathcap Glade",
         "Deserted Beach",
         "Dreamroot Cascade",
         "Haunted Ridge",
         "Overgrown Farmland",
         "Rockfall Vale",
         "Shattered Sanctum",
         "Shipwreck Marsh",
         "Stormcarved Coast",
         "Sundown Pass"
       ]},
    {:at_most_two,
     [
       "Blackcleave Cliffs",
       "Blooming Marsh",
       "Botanical Sanctum",
       "Concealed Courtyard",
       "Copperline Gorge",
       "Darkslick Shores",
       "Inspiring Vantage",
       "Razorverge Thicket",
       "Seachrome Coast",
       "Spirebluff Canal"
     ]},
    {:two_basics,
     [
       "Canopy Vista",
       "Cinder Glade",
       "Eclipsed Steppe",
       "Prairie Stream",
       "Radiant Summit",
       "Scorched Geyser",
       "Smoldering Marsh",
       "Sodden Verdure",
       "Sunken Hollow",
       "Vernal Fen"
     ]},
    {:one_basic, ["Abandoned Air Temple", "Agna Qel'a"]},
    {:two_opponents,
     [
       "Bountiful Promenade",
       "Luxury Suite",
       "Morphic Pool",
       "Rejuvenating Springs",
       "Sea of Clouds",
       "Spectator Seating",
       "Spire Garden",
       "Training Center",
       "Undergrowth Stadium",
       "Vault of Champions"
     ]},
    {:eight_opposing_lands,
     [
       "Turbulent Crater",
       "Turbulent Fen",
       "Turbulent Moor",
       "Turbulent Shore",
       "Turbulent Springs",
       "Turbulent Steppe",
       "Turbulent Wetlands",
       "Turbulent Wilderness"
     ]},
    {{:island_or, "Plains"}, ["Cori Mountain Monastery", "Glacial Fortress"]},
    {{:island_or, "Swamp"}, ["Drowned Catacomb", "Kishla Village"]},
    {{:island_or, "Mountain"}, ["Sulfur Falls"]},
    {{:island_or, "Forest"}, ["Hinterland Harbor"]},
    {:island, ["Castle Vantress"]}
  ]

  for {family, names} <- @families, name <- names do
    test "#{name} checks the battlefield before entry" do
      for {ours, opponents, ready} <- boards(unquote(Macro.escape(family))) do
        check_entry(unquote(name), ours, opponents, ready)
      end
    end
  end

  # Each row gives our permanents, one board per opponent and expected mana availability.
  defp boards(:at_least_two),
    do: [
      {["Island", "Bear Cub"], [["Plains"]], false},
      {["Wastes", "Tundra"], [[]], true},
      {["Island", "Island", "Forest"], [[]], true}
    ]

  defp boards(:at_most_two),
    do: [
      {[], [[]], true},
      {["Wastes", "Tundra", "Bear Cub"], [["Island"]], true},
      {["Island", "Tundra", "Forest"], [[]], false}
    ]

  defp boards(:two_basics),
    do: [
      {["Island", "Tundra"], [["Plains"]], false},
      {["Wastes", "Snow-Covered Island"], [[]], true},
      {["Forest", "Forest", "Forest"], [[]], true}
    ]

  defp boards(:one_basic), do: [{["Tundra"], [["Island"]], false}, {["Wastes"], [[]], true}]

  defp boards(:two_opponents),
    do: [{[], [lands(3)], false}, {[], [[], []], true}, {[], [[], [], []], true}]

  defp boards(:eight_opposing_lands),
    do: [
      {lands(8), [lands(7) ++ ["Bear Cub"]], false},
      {[], [lands(8)], true},
      {[], [lands(3), lands(4)], false},
      {[], [lands(4), lands(4)], true},
      {[], [lands(5), lands(4)], true}
    ]

  defp boards(:island), do: [{["Wastes"], [["Island"]], false}, {["Tundra"], [[]], true}]

  defp boards({:island_or, other}),
    do: [
      {["Wastes"], [["Island", other]], false},
      {["Island"], [[]], true},
      {[other], [[]], true}
    ]

  defp lands(n), do: List.duplicate("Island", n)

  defp setup_land(name, ours, opponents) do
    cards = TestCardStore.default!().by_name
    assert cards[name].supported?
    entry = fn n -> %{card_def: Map.fetch!(cards, n)} end
    order = Enum.take([:a, :b, :c, :d], 1 + length(opponents))

    players =
      Map.new(Enum.zip(order, [ours | opponents]), fn {pid, names} ->
        {pid,
         %{battlefield: Enum.map(names, entry), library: [entry.("Forest"), entry.("Island")]}}
      end)

    players = Map.update!(players, :a, &Map.put(&1, :hand, [entry.(name), entry.("Island")]))

    {:ok, s, _} =
      Engine.from_setup(%{
        active_player_id: :a,
        turn_order: order,
        step: :precombat_main,
        players: players
      })

    s
  end

  defp check_entry(name, ours, opponents, ready) do
    s = setup_land(name, ours, opponents)
    [land, spare] = s.zones[{:hand, :a}]
    {out, events} = resolve(s, :a, {:play_land, land})

    assert [%Events.PlayLand{object_id: ^land, new_object_id: oid}] =
             Enum.filter(events, &is_struct(&1, Events.PlayLand))

    assert [%Events.MoveZone{object_id: ^land, new_object_id: ^oid, to: :battlefield}] =
             Enum.filter(events, &is_struct(&1, Events.MoveZone))

    assert oid != land
    assert s.objects[land].entity_id == out.objects[oid].entity_id
    assert out.objects[oid].tapped? == not ready, inspect({name, ours, opponents})
    assert out.players.a.lands_played_this_turn == 1
    assert {:error, _} = Engine.handle_action(out, :a, {:play_land, spare})

    assert Enum.count(events, &is_struct(&1, Events.SurveilCompleted)) ==
             if(ready and name in @modal, do: 1, else: 0)

    actions =
      for {:activate_mana_ability, ^oid, _} = action <- Engine.legal_actions(out, :a), do: action

    assert Enum.any?(actions) == ready
    {out, oid, actions}
  end

  test "Castle Vantress can tap once after an untapped entry and cannot tap on a failed check" do
    {s, oid, [action]} = check_entry("Castle Vantress", ["Tundra"], [[]], true)
    {:ok, after_tap, events} = Engine.handle_action(s, :a, action)
    assert after_tap.objects[oid].tapped?
    assert Enum.any?(events, &is_struct(&1, Events.AddMana))
    assert {:error, _} = Engine.handle_action(after_tap, :a, action)
    {other, id, []} = check_entry("Castle Vantress", [], [[]], false)
    assert {:error, _} = Engine.handle_action(other, :a, {:activate_mana_ability, id, {:line, 2}})
  end

  test "an opponent who has left the game no longer counts" do
    s = setup_land("Sea of Clouds", [], [[], []])
    {:ok, duel, _} = Engine.handle_action(s, :c, :concede)
    [land | _] = duel.zones[{:hand, :a}]
    {out, _} = resolve(duel, :a, {:play_land, land})
    [id] = out.zones.battlefield
    assert out.objects[id].tapped?
  end

  test "Turbulent Fen counts all opposing lands across every split through eight per opponent" do
    for left <- 0..8, right <- 0..8 do
      check_entry("Turbulent Fen", ["Island"], [lands(left), lands(right)], left + right >= 8)
    end
  end

  test "the singular subtype check also works for Equipment, including an opposing copy" do
    {:ok, library} = Preme.Templates.load(Preme.Templates.default_dir())
    text = Preme.TestText.line!(:equipment_land)
    info = %{name: "Probe", types: [:land], supertypes: []}
    assert {:ok, [ability]} = Preme.Templates.compile(text, info, library)

    for {ours, tapped} <- [{["Island", "Darksteel Ingot"], true}, {["Bonesplitter"], false}] do
      s = setup_land("Castle Vantress", ours, [["Bonesplitter"]])
      [land | _] = s.zones[{:hand, :a}]
      probe = put_in(s.objects[land].base.abilities, [ability])
      {out, events} = resolve(probe, :a, {:play_land, land})

      assert [%Events.PlayLand{new_object_id: oid}] =
               Enum.filter(events, &is_struct(&1, Events.PlayLand))

      assert out.objects[oid].tapped? == tapped
    end
  end

  test "simultaneous arrivals do not count in either order, earlier arrivals do" do
    # The second card in hand is an Island. Make it decisive in each case.
    for {name, ours, theirs, recipient, tapped} <- [
          {"Rockfall Vale", lands(1), [], :a, true},
          {"Seachrome Coast", lands(2), [], :a, false},
          {"Smoldering Marsh", lands(1), [], :a, true},
          {"Abandoned Air Temple", [], [], :a, true},
          {"Drowned Catacomb", [], [], :a, true},
          {"Glacial Fortress", [], [], :a, true},
          {"Castle Vantress", [], [], :a, true},
          {"Turbulent Fen", [], lands(7), :b, true}
        ] do
      state = setup_land(name, ours, [theirs])
      [land, island] = state.zones[{:hand, :a}]

      enter = %Events.MoveZone{
        object_id: land,
        to: :battlefield,
        controller_id: :a,
        reason: :effect
      }

      other = %Events.MoveZone{
        object_id: island,
        to: :battlefield,
        controller_id: recipient,
        reason: :effect
      }

      for batch <- [[other, enter], [enter, other]] do
        assert entered_tapped?(state, batch, land) == tapped, name
      end

      {earlier, _} = Preme.EventPipeline.apply_event(state, other)
      assert entered_tapped?(earlier, [enter], land) == not tapped, name
    end
  end

  test "the entering controller's lands determine readiness even when another player owns the card" do
    for {ours, theirs, tapped} <- [{lands(2), [], true}, {[], lands(2), false}] do
      state = setup_land("Rockfall Vale", ours, [theirs])
      [land | _] = state.zones[{:hand, :a}]

      event = %Events.MoveZone{
        object_id: land,
        to: :battlefield,
        controller_id: :b,
        reason: :effect
      }

      assert entered_tapped?(state, [event], land) == tapped
    end
  end

  defp entered_tapped?(state, batch, land) do
    {out, events} = Preme.EventPipeline.apply_all(state, batch)
    assert [id] = for(%Events.MoveZone{object_id: ^land, new_object_id: id} <- events, do: id)
    out.objects[id].tapped?
  end

  defp resolve(s, pid, action, history \\ [], step \\ 0) do
    assert step < 12

    {next, events, prompt} =
      case checked_action(s, pid, action, step) do
        {:ok, next, events} -> {next, events, nil}
        {:awaiting_input, :a, p, next, events} -> {next, events, p.kind}
        err -> flunk(inspect({action, err}, limit: 8))
      end

    continue(next, prompt, history ++ events, step + 1)
  end

  defp continue(%{zones: %{stack: []}} = state, nil, events, _), do: {state, events}

  defp continue(s, nil, events, i),
    do: resolve(s, s.priority_player_id, :pass_priority, events, i)

  defp continue(s, :choose_modes, events, i), do: resolve(s, :a, {:respond, [2]}, events, i)

  defp continue(s, :surveil, events, i) do
    proj = Projection.for_player(s, :a)
    {answer, _} = Heuristic.default_prompt_answer(proj, proj.pending_prompt, %{})
    resolve(s, :a, {:respond, answer}, events, i)
  end
end
