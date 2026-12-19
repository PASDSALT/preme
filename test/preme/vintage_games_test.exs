defmodule Preme.VintageGamesTest do
  @moduledoc false
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{CardStore, Characteristics, Engine, Events, PaymentPlanner, TestCardStore}
  alias Preme.Playtest.Runner

  @riders "Norwood Riders"
  @shark "Hammerhead Shark"

  # Repeated-card stress decks. Oracle covers deck construction legality.
  for seed <- [17, 312], seat <- [:a, :b] do
    @tag timeout: 180_000
    test "Riders games and alternative declarations, seed #{seed}, seat #{seat}" do
      seed = unquote(seed)
      seat = unquote(seat)
      store = TestCardStore.default!()
      riders = deck(store, @riders)
      bears = deck(store, "Bear Cub")
      decks = Map.put(%{a: bears, b: bears}, seat, riders)
      result = Runner.play_game(%{store: store}, decks, seed: seed, check_invariants?: true)
      assert result.status == :finished
      assert result.findings == []
      counts = replay(store, decks, seed, result.action_log)

      if System.get_env("VINTAGE_REPORT") do
        IO.puts("seed=#{seed} seat=#{seat} steps=#{result.steps} #{inspect(counts)}")
      end

      assert counts.attacks > 0
      assert counts.probes > 0
    end
  end

  for seat <- [:a, :b] do
    @tag timeout: 180_000
    test "Modular transfer and decline branches, Prototype in seat #{seat}" do
      seat = unquote(seat)
      store = TestCardStore.default!()

      white =
        stress_deck(store, [{"Plains", 24}, {"Arcbound Prototype", 24}, {"Arcbound Worker", 12}])

      red =
        stress_deck(store, [
          {"Mountain", 24},
          {"Lightning Bolt", 12},
          {"Shatter", 8},
          {"Arcbound Hybrid", 16}
        ])

      decks = Map.put(%{a: red, b: red}, seat, white)
      seed = 17
      result = Runner.play_game(%{store: store}, decks, seed: seed, check_invariants?: true)
      assert result.status == :finished
      assert result.findings == []
      assert result.prompt_retries == 0
      assert "Arcbound Prototype" in result.cards_cast
      assert "Arcbound Hybrid" in result.cards_cast
      counts = replay(store, decks, seed, result.action_log)

      if System.get_env("VINTAGE_REPORT") do
        IO.puts("Modular seed=#{seed} seat=#{seat} steps=#{result.steps} #{inspect(counts)}")
      end

      assert counts.transfers > 0
    end
  end

  for seat <- [:a, :b], island? <- [true, false] do
    @tag timeout: 180_000
    test "Shark declaration replay in seat #{seat}, Island present #{island?}" do
      seat = unquote(seat)
      island? = unquote(island?)
      store = TestCardStore.default!()
      sharks = stress_deck(store, [{"Island", 25}, {@shark, 35}])

      land = unquote(if island?, do: "Island", else: "Glacial Fortress")
      defenders = stress_deck(store, [{land, 25}, {"Wind Drake", 35}])

      decks = Map.put(%{a: defenders, b: defenders}, seat, sharks)
      result = Runner.play_game(%{store: store}, decks, seed: 17, check_invariants?: true)
      assert result.status == :finished
      assert result.findings == []
      assert result.prompt_retries == 0
      assert @shark in result.cards_cast
      counts = replay(store, decks, 17, result.action_log)

      if System.get_env("VINTAGE_REPORT") do
        IO.puts("Shark seat=#{seat} island=#{island?} steps=#{result.steps} #{inspect(counts)}")
      end

      assert counts.shark_probes > 0
      assert counts.shark_attacks > 0 == island?
    end
  end

  for seat <- [:a, :b], effect <- ["Rest in Peace", "Leyline of the Void"] do
    @tag timeout: 180_000
    test "#{effect} redirects opposing cards in seat #{seat}" do
      seat = unquote(seat)
      effect = unquote(effect)
      store = TestCardStore.default!()
      land = if effect == "Rest in Peace", do: "Plains", else: "Swamp"
      mine = stress_deck(store, [{land, 25}, {effect, 8}, {"Memnite", 27}])
      red = stress_deck(store, [{"Mountain", 24}, {"Lightning Bolt", 26}, {"Hill Giant", 10}])
      decks = Map.put(%{a: red, b: red}, seat, mine)
      result = Runner.play_game(%{store: store}, decks, seed: 17, check_invariants?: true)
      assert result.status == :finished
      assert result.findings == []
      assert result.prompt_retries == 0
      assert effect in result.cards_cast
      counts = replay(store, decks, 17, result.action_log)

      if System.get_env("VINTAGE_REPORT") do
        IO.puts("#{effect} seat=#{seat} steps=#{result.steps} #{inspect(counts)}")
      end

      assert counts.exiled > 0
    end
  end

  for seat <- [:a, :b] do
    @tag timeout: 180_000
    test "Afterlife and Fabricate token creation in seat #{seat}" do
      seat = unquote(seat)
      store = TestCardStore.default!()

      white =
        stress_deck(store, [
          {"Plains", 24},
          {"Ministrant of Obligation", 24},
          {"Glint-Sleeve Artisan", 12}
        ])

      black = stress_deck(store, [{"Swamp", 24}, {"Doom Blade", 20}, {"Murder", 16}])
      decks = Map.put(%{a: black, b: black}, seat, white)
      result = Runner.play_game(%{store: store}, decks, seed: 17, check_invariants?: true)
      assert result.status == :finished
      assert result.findings == []
      assert result.prompt_retries == 0
      counts = replay(store, decks, 17, result.action_log)
      assert counts.ministrants > 0
      assert counts.artisans > 0

      assert counts.tokens == %{
               {seat, "Spirit Token"} => 2 * counts.ministrants,
               {seat, "Servo Token"} => counts.artisans
             }
    end
  end

  for seat <- [:a, :b] do
    @tag timeout: 180_000
    test "Mouth resolves and Feed is cast from the graveyard in seat #{seat}" do
      seat = unquote(seat)
      store = TestCardStore.default!()
      green = stress_deck(store, [{"Forest", 26}, {"Mouth // Feed", 34}])
      red = stress_deck(store, [{"Mountain", 26}, {"Hill Giant", 34}])
      decks = Map.put(%{a: red, b: red}, seat, green)
      result = Runner.play_game(%{store: store}, decks, seed: 17, check_invariants?: true)
      assert result.status == :finished
      assert result.findings == []
      assert result.prompt_retries == 0
      counts = replay(store, decks, 17, result.action_log)
      assert Map.get(counts.tokens, {seat, "Hippo Token"}, 0) > 0
      assert counts.feeds > 0
      assert counts.feeds == counts.feeds_exiled
    end
  end

  for seat <- [:a, :b] do
    @tag timeout: 180_000
    test "Equipment attaches on creation before later equip actions in seat #{seat}" do
      seat = unquote(seat)
      store = TestCardStore.default!()

      gear =
        stress_deck(store, [{"Mountain", 24}, {"Flayer Husk", 18}, {"Barbed Batterfist", 18}])

      red = stress_deck(store, [{"Mountain", 26}, {"Hill Giant", 34}])
      decks = Map.put(%{a: red, b: red}, seat, gear)
      result = Runner.play_game(%{store: store}, decks, seed: 17, check_invariants?: true)
      assert result.status == :finished
      assert result.findings == []
      assert result.prompt_retries == 0
      counts = replay(store, decks, 17, result.action_log)

      for {name, token} <- [
            {"Flayer Husk", "Phyrexian Germ Token"},
            {"Barbed Batterfist", "Rebel Token"}
          ] do
        created = Map.fetch!(counts.tokens, {seat, token})
        assert created > 0
        assert Map.fetch!(counts.attached, {name, token}) == created
      end
    end

    @tag timeout: 180_000
    test "Evolve and Renown on attacking flyers in seat #{seat}" do
      seat = unquote(seat)
      store = TestCardStore.default!()

      flyers =
        stress_deck(store, [
          {"Island", 11},
          {"Plains", 13},
          {"Cloudfin Raptor", 16},
          {"Stalwart Aven", 20}
        ])

      red = stress_deck(store, [{"Mountain", 26}, {"Hill Giant", 34}])
      decks = Map.put(%{a: red, b: red}, seat, flyers)
      result = Runner.play_game(%{store: store}, decks, seed: 17, check_invariants?: true)
      assert result.status == :finished
      assert result.findings == []
      assert result.prompt_retries == 0
      counts = replay(store, decks, 17, result.action_log)
      assert counts.evolves > 0
      assert counts.aven_counters > 0
      assert counts.aven_counters == MapSet.size(counts.renowned)
    end
  end

  @tag timeout: 180_000
  test "Myriad copies enter combat and leave by ID in a four-player game" do
    store = TestCardStore.default!()

    decks = %{
      a:
        stress_deck(store, [
          {"Island", 24},
          {"Cloudfin Raptor", 12},
          {"Wind Drake", 12},
          {"Skinwing", 6},
          {"Necropouncer", 6}
        ]),
      b:
        stress_deck(store, [
          {"Mountain", 23},
          {"Barbed Batterfist", 9},
          {"Lightning Bolt", 8},
          {"Hill Giant", 12},
          {"Skinwing", 8}
        ]),
      c:
        stress_deck(store, [
          {"Plains", 24},
          {"Wyrm's Crossing Patrol", 12},
          {"Flayer Husk", 8},
          {"Herald of the Host", 8},
          {"Stalwart Aven", 8}
        ]),
      d:
        stress_deck(store, [
          {"Forest", 24},
          {"Adaptive Snapjaw", 10},
          {"Grizzly Bears", 10},
          {"Elvish Mystic", 8},
          {"Accomplished Automaton", 8}
        ])
    }

    result =
      Runner.play_game(%{store: store}, decks,
        seed: 312,
        max_steps: 3600,
        max_turns: 80,
        check_invariants?: true
      )

    assert result.status == :finished
    assert result.findings == []
    assert result.prompt_retries == 0
    counts = replay(store, decks, 312, result.action_log, &observe_myriad/3)
    assert counts.myriad != []
    assert Enum.sort(counts.myriad) == Enum.sort(counts.tracked)
    assert Enum.sort(counts.myriad) == Enum.sort(counts.exits)
    assert counts.copy_damage > 0
    assert counts.copy_exiles > 0
  end

  for {seat, seed} <- [a: 17, b: 10] do
    @tag timeout: 180_000
    test "Mentor and Mobilize both resolve for the flyers in seat #{seat}" do
      seat = unquote(seat)
      seed = unquote(seed)
      store = TestCardStore.default!()

      white =
        stress_deck(store, [
          {"Plains", 25},
          {"Light of the Legion", 13},
          {"Dragonback Lancer", 14},
          {"Parhelion Patrol", 8}
        ])

      red = stress_deck(store, [{"Mountain", 26}, {"Hill Giant", 34}])
      decks = Map.put(%{a: red, b: red}, seat, white)
      result = Runner.play_game(%{store: store}, decks, seed: seed, check_invariants?: true)
      assert result.status == :finished
      assert result.findings == []
      assert result.prompt_retries == 0
      counts = replay(store, decks, seed, result.action_log, &observe_flyers/3)
      assert counts.mentored > 0
      assert counts.warriors != []
      assert Enum.sort(counts.warriors) == Enum.sort(counts.tracked)
      assert counts.sacrificed != []
      assert counts.sacrificed -- counts.tracked == []
    end
  end

  for seat <- [:a, :b] do
    @tag timeout: 180_000
    test "Dredge recurs in seat #{seat} and mills the chosen amounts" do
      seat = unquote(seat)
      store = TestCardStore.default!()

      black =
        stress_deck(store, [
          {"Swamp", 24},
          {"Darkblast", 15},
          {"Stinkweed Imp", 11},
          {"Golgari Thug", 10}
        ])

      green = stress_deck(store, [{"Forest", 24}, {"Llanowar Elves", 16}, {"Bear Cub", 20}])
      decks = Map.put(%{a: green, b: green}, seat, black)
      result = Runner.play_game(%{store: store}, decks, seed: 17, check_invariants?: true)
      assert result.status == :finished
      assert result.findings == []
      assert result.prompt_retries == 0
      amounts = for {^seat, {:respond, _, {:dredge, _, n}}} <- result.action_log, do: n
      assert length(amounts) > 1
      counts = replay(store, decks, 17, result.action_log, &observe_dredge/3)
      assert counts.returns == length(amounts)
      assert counts.milled == Enum.sum(amounts)
    end
  end

  for seat <- [:a, :b] do
    @tag timeout: 180_000
    test "Retrace spends the land selected for each graveyard cast in seat #{seat}" do
      seat = unquote(seat)
      store = TestCardStore.default!()
      red = stress_deck(store, [{"Mountain", 40}, {"Flame Jab", 16}, {"Throes of Chaos", 4}])
      green = stress_deck(store, [{"Forest", 24}, {"Llanowar Elves", 16}, {"Bear Cub", 20}])
      decks = Map.put(%{a: green, b: green}, seat, red)
      result = Runner.play_game(%{store: store}, decks, seed: 17, check_invariants?: true)
      assert result.status == :finished
      assert result.findings == []
      assert result.prompt_retries == 0
      sources = for {^seat, {:cast_spell, oid, %{using: :retrace}}} <- result.action_log, do: oid
      assert length(sources) > 1
      counts = replay(store, decks, 17, result.action_log, &observe_retrace/3)
      assert Enum.reverse(counts.retraced) == sources
      assert length(counts.discards) == length(sources)

      for {prompt_id, land} <- counts.discards do
        assert {seat, {:respond, prompt_id, [land]}} in result.action_log
      end
    end
  end

  for seed <- [17, 312], seat <- [:a, :b] do
    @tag timeout: 180_000
    test "Jump-start pays once and exiles the same spell in seat #{seat}, seed #{seed}" do
      seat = unquote(seat)
      seed = unquote(seed)
      store = TestCardStore.default!()

      blue =
        stress_deck(store, [
          {"Island", 24},
          {"Radical Idea", 12},
          {"Quasiduplicate", 8},
          {"Wind Drake", 16}
        ])

      green = stress_deck(store, [{"Forest", 24}, {"Llanowar Elves", 16}, {"Bear Cub", 20}])
      decks = Map.put(%{a: green, b: green}, seat, blue)
      result = Runner.play_game(%{store: store}, decks, seed: seed, check_invariants?: true)
      assert result.status == :finished
      assert result.findings == []
      assert result.prompt_retries == 0

      sources =
        for {^seat, {:cast_spell, oid, %{using: :jump_start}}} <- result.action_log, do: oid

      assert sources != []
      counts = replay(store, decks, seed, result.action_log, &observe_jump_start/3)
      assert Enum.reverse(Enum.map(counts.jumps, &elem(&1, 0))) == sources
      spells = Enum.sort(Enum.map(counts.jumps, &elem(&1, 1)))
      assert Enum.sort(counts.jump_exits) == spells
      assert Enum.sort(Enum.map(counts.discards, &elem(&1, 0))) == spells

      for {_, prompt_id, card} <- counts.discards do
        assert {seat, {:respond, prompt_id, [card]}} in result.action_log
      end
    end
  end

  for seat <- [:a, :b] do
    @tag timeout: 180_000
    test "Fading and Vanishing reach sacrifice with the red deck in seat #{seat}" do
      store = TestCardStore.default!()

      red =
        stress_deck(store, [
          {"Mountain", 24},
          {"Rejuvenation Chamber", 10},
          {"Lavacore Elemental", 15},
          {"Hill Giant", 11}
        ])

      black = stress_deck(store, [{"Swamp", 25}, {"Waning Wurm", 16}, {"Phyrexian Prowler", 19}])
      decks = Map.put(%{a: black, b: black}, unquote(seat), red)

      result =
        Runner.play_game(%{store: store}, decks,
          seed: 17,
          max_steps: 1800,
          max_turns: 60,
          check_invariants?: true
        )

      assert result.status == :finished
      assert result.findings == []
      assert result.prompt_retries == 0
      counts = replay(store, decks, 17, result.action_log, &observe_expiry/3)
      assert "Phyrexian Prowler" in counts.expired
      assert "Lavacore Elemental" in counts.expired
      assert "Waning Wurm" in counts.expired
    end
  end

  for seat <- [:a, :b] do
    @tag timeout: 180_000
    test "Graft moves counters to both players' creatures from seat #{seat}" do
      store = TestCardStore.default!()

      green =
        stress_deck(store, [
          {"Forest", 16},
          {"Llanowar Reborn", 8},
          {"Simic Initiate", 9},
          {"Aquastrand Spider", 7},
          {"Bear Cub", 12},
          {"Llanowar Elves", 8}
        ])

      red =
        stress_deck(store, [
          {"Mountain", 24},
          {"Lavacore Elemental", 8},
          {"Flame Jab", 12},
          {"Hill Giant", 16}
        ])

      decks = Map.put(%{a: red, b: red}, unquote(seat), green)
      result = Runner.play_game(%{store: store}, decks, seed: 17, check_invariants?: true)
      assert result.status == :finished
      assert result.findings == []
      assert result.prompt_retries == 0
      counts = replay(store, decks, 17, result.action_log, &observe_graft/3)
      assert Enum.sort(Enum.uniq(counts.graft_recipients)) == [:a, :b]
      assert counts.moves == length(counts.graft_recipients)
    end
  end

  for seat <- [:a, :b] do
    @tag timeout: 180_000
    test "both players can take either Riot outcome with red in seat #{seat}" do
      store = TestCardStore.default!()

      red =
        stress_deck(store, [
          {"Mountain", 24},
          {"Ghor-Clan Wrecker", 18},
          {"Arcbound Slasher", 9},
          {"Hill Giant", 9}
        ])

      green =
        stress_deck(store, [
          {"Forest", 24},
          {"Llanowar Elves", 10},
          {"Rampaging Rendhorn", 12},
          {"Wrecking Beast", 6},
          {"Bear Cub", 8}
        ])

      decks = Map.put(%{a: green, b: green}, unquote(seat), red)
      result = Runner.play_game(%{store: store}, decks, seed: 17, check_invariants?: true)
      assert result.status == :finished
      assert result.findings == []
      assert result.prompt_retries == 0
      counts = replay(store, decks, 17, result.action_log)
      assert Enum.sort(Enum.uniq(counts.riot)) == [:a, :b]
    end
  end

  for seat <- [:a, :b] do
    @tag timeout: 180_000
    test "Battle cry and a second blocker on a Rampage attacker in seat #{seat}" do
      store = TestCardStore.default!()

      red =
        stress_deck(store, [
          {"Mountain", 24},
          {"Goblin Wardriver", 12},
          {"Horrible Hordes", 12},
          {"Balduvian War-Makers", 12}
        ])

      green = stress_deck(store, [{"Forest", 24}, {"Llanowar Elves", 16}, {"Bear Cub", 20}])
      decks = Map.put(%{a: green, b: green}, unquote(seat), red)
      result = Runner.play_game(%{store: store}, decks, seed: 17, check_invariants?: true)
      assert result.status == :finished
      assert result.findings == []
      assert result.prompt_retries == 0
      counts = replay(store, decks, 17, result.action_log, &observe_combat_bonus/3)
      assert counts.cries > 0
      assert counts.rampages > 0
      assert counts.double_blocks > 0
    end
  end

  for seat <- [:a, :b] do
    @tag timeout: 180_000
    test "Umbra armor protects the opposing creature in seat #{seat} games" do
      store = TestCardStore.default!()

      green =
        stress_deck(store, [
          {"Forest", 24},
          {"Llanowar Elves", 8},
          {"Bear Cub", 12},
          {"Spider Umbra", 10},
          {"Boar Umbra", 6}
        ])

      black = stress_deck(store, [{"Swamp", 24}, {"Typhoid Rats", 36}])
      decks = Map.put(%{a: black, b: black}, unquote(seat), green)
      result = Runner.play_game(%{store: store}, decks, seed: 312, check_invariants?: true)
      assert result.status == :finished
      assert result.findings == []
      assert result.prompt_retries == 0
      counts = replay(store, decks, 312, result.action_log, &observe_armor/4)
      assert counts.armor_saves > 0
    end
  end

  for {seat, seed} <- [a: 312, b: 42] do
    @tag timeout: 180_000
    test "defensive spells and combat damage prevention, white in seat #{seat}" do
      store = TestCardStore.default!()

      white =
        stress_deck(store, [
          {"Plains", 24},
          {"Eager Cadet", 12},
          {"Holy Day", 8},
          {"Just Fate", 8},
          {"Loxodon Partisan", 8}
        ])

      red =
        stress_deck(store, [
          {"Mountain", 24},
          {"Goblin Wardriver", 10},
          {"Horrible Hordes", 10},
          {"Scorching Winds", 8},
          {"Lightning Bolt", 8}
        ])

      decks = Map.put(%{a: red, b: red}, unquote(seat), white)

      result =
        Runner.play_game(%{store: store}, decks, seed: unquote(seed), check_invariants?: true)

      assert result.status == :finished
      assert result.findings == []
      assert result.prompt_retries == 0
      counts = replay(store, decks, unquote(seed), result.action_log, &observe_combat_instants/4)
      assert counts.defensive_casts > 0
      assert counts.protected_combats > 0
    end
  end

  for {seat, seed} <- [a: 17, b: 42] do
    @tag timeout: 180_000
    test "Enlist pays with a nonattacker and grants its power, white in seat #{seat}" do
      store = TestCardStore.default!()

      white =
        stress_deck(store, [
          {"Plains", 24},
          {"Wall of Spears", 12},
          {"Benalish Faithbonder", 10},
          {"Coalition Skyknight", 8},
          {"Argivian Cavalier", 6}
        ])

      red =
        stress_deck(store, [
          {"Mountain", 24},
          {"Goblin Wardriver", 10},
          {"Horrible Hordes", 10},
          {"Scorching Winds", 8},
          {"Lightning Bolt", 8}
        ])

      decks = Map.put(%{a: red, b: red}, unquote(seat), white)

      result =
        Runner.play_game(%{store: store}, decks, seed: unquote(seed), check_invariants?: true)

      assert result.status == :finished
      assert result.findings == []
      assert result.prompt_retries == 0
      counts = replay(store, decks, unquote(seed), result.action_log, &observe_enlist/4)
      assert counts.enlist_payments > 0
      assert counts.enlist_bonuses == counts.enlist_payments
    end
  end

  for seat <- [:a, :b] do
    @tag timeout: 180_000
    test "paid Conspire and Casualty each create one resolving copy, black in seat #{seat}" do
      store = TestCardStore.default!()

      black =
        stress_deck(store, [
          {"Swamp", 26},
          {"Walking Corpse", 14},
          {"Scathe Zombies", 8},
          {"Join the Maestros", 12}
        ])

      red =
        stress_deck(store, [
          {"Mountain", 24},
          {"Raging Goblin", 12},
          {"Goblin Wardriver", 10},
          {"Burn Trail", 14}
        ])

      decks = Map.put(%{a: red, b: red}, unquote(seat), black)
      result = Runner.play_game(%{store: store}, decks, seed: 17, check_invariants?: true)
      assert result.status == :finished
      assert result.findings == []
      assert result.prompt_retries == 0
      counts = replay(store, decks, 17, result.action_log, &observe_spell_copies/4)

      assert Enum.uniq(Enum.sort(Enum.map(counts.paid_spells, &elem(&1, 0)))) == [
               "Burn Trail",
               "Join the Maestros"
             ]

      assert Enum.sort(counts.paid_spells) ==
               Enum.sort(Enum.map(counts.spell_copies, &elem(&1, 0)))

      assert Enum.sort(counts.resolved_copies) ==
               Enum.sort(Enum.map(counts.spell_copies, &elem(&1, 1)))
    end
  end

  defp observe_spell_copies(events, _before, out, counts) do
    paid =
      for %Events.CastSpell{object_id: id} <- events,
          spell = out.objects[id],
          spell != nil,
          spell.stack_data.additional_cost_choices in [[:conspire], [:casualty]],
          do: {spell.base.name, id}

    copies =
      for %Events.CreateSpellCopy{object: copy} <- events,
          do: {{copy.base.name, copy.stack_data.copied_from_object_id}, copy.object_id}

    all_copies = copies ++ counts.spell_copies

    resolved =
      for %Events.ResolveSpell{object_id: id} <- events,
          List.keymember?(all_copies, id, 1),
          do: id

    %{
      counts
      | paid_spells: paid ++ counts.paid_spells,
        spell_copies: all_copies,
        resolved_copies: resolved ++ counts.resolved_copies
    }
  end

  for {seat, seed} <- [a: 17, b: 17, c: 312] do
    @tag timeout: 180_000
    test "Squad and Offspring payments match the resolving token triggers, white in seat #{seat}" do
      store = TestCardStore.default!()

      white =
        stress_deck(store, [
          {"Plains", 30},
          {"Imperial Hullbreachers", 16},
          {"Ultramarines Honour Guard", 14}
        ])

      red =
        stress_deck(store, [
          {"Mountain", 28},
          {"Agate Instigator", 16},
          {"Coruscation Mage", 8},
          {"Lightning Bolt", 8}
        ])

      decks = entry_decks(store, unquote(seat), red, white)

      result =
        Runner.play_game(%{store: store}, decks, seed: unquote(seed), check_invariants?: true)

      assert result.status == :finished
      assert result.findings == []
      assert result.prompt_retries == 0
      counts = replay(store, decks, unquote(seed), result.action_log, &observe_entry_copies/4)
      assert Enum.sort(counts.entry_payments) == Enum.sort(counts.entry_tokens)

      assert Enum.any?(counts.entry_tokens, fn {name, _, _, _} ->
               name in ["Imperial Hullbreachers", "Ultramarines Honour Guard"]
             end)

      if map_size(decks) == 3, do: assert(Enum.any?(counts.entry_tokens, &(elem(&1, 3) >= 2)))

      assert Enum.any?(counts.entry_tokens, fn {name, _, _, _} ->
               name in ["Agate Instigator", "Coruscation Mage"]
             end)
    end
  end

  defp entry_decks(store, :c, red, white) do
    green =
      stress_deck(store, [
        {"Forest", 24},
        {"Llanowar Elves", 8},
        {"Runeclaw Bear", 8},
        {"Bear Cub", 12},
        {"Fog", 8}
      ])

    %{a: red, b: green, c: white}
  end

  defp entry_decks(_, seat, red, white), do: Map.put(%{a: red, b: red}, seat, white)

  defp observe_entry_copies(events, before, _after, counts) do
    payments =
      for %Events.MoveZone{from: :stack, to: :battlefield, object_id: old, new_object_id: id} <-
            events,
          {ability, count} <- Map.get(before.objects[old].stack_data, :entry_copy_payments, %{}),
          do: {before.objects[old].base.name, id, ability, count}

    tokens =
      for %Events.CreateToken{token_def: token, amount: amount, object_ids: ids} <- events do
        assert length(ids) == amount

        assert [%Events.ResolveAbility{object_id: ab, fizzled?: false}] =
                 Enum.filter(events, &is_struct(&1, Events.ResolveAbility))

        trigger = before.objects[ab].stack_data

        if token.name in ["Agate Instigator", "Coruscation Mage"] do
          assert {token.power, token.toughness} == {1, 1}
        end

        {token.name, trigger.source_object_id, trigger.ability_id, amount}
      end

    # Replacements split the simultaneous batch into one event per token.
    # Sum only within this resolution, keeping separate triggers distinct.
    batches =
      for {{name, source, ability}, items} <- Enum.group_by(tokens, &Tuple.delete_at(&1, 3)) do
        {name, source, ability, Enum.sum_by(items, &elem(&1, 3))}
      end

    %{
      counts
      | entry_payments: payments ++ counts.entry_payments,
        entry_tokens: batches ++ counts.entry_tokens
    }
  end

  # Every spell in these decks enters with counters from its payment.
  # Observe allocations independently of both stack data and entry metadata.
  for seat <- [:a, :b] do
    @tag timeout: 180_000
    test "spent colors match entry counters with Sunburst in seat #{seat}" do
      store = TestCardStore.default!()

      artifacts =
        stress_deck(store, [
          {"Plains", 8},
          {"Island", 8},
          {"Swamp", 6},
          {"Mountain", 6},
          {"Suntouched Myr", 12},
          {"Skyreach Manta", 12},
          {"Pentad Prism", 8}
        ])

      green =
        stress_deck(store, [
          {"Forest", 14},
          {"Island", 6},
          {"Mountain", 4},
          {"Wastes", 4},
          {"Tajuru Stalwart", 12},
          {"Woodland Wanderer", 12},
          {"Springmantle Cleric", 8}
        ])

      decks = Map.put(%{a: green, b: green}, unquote(seat), artifacts)
      result = Runner.play_game(%{store: store}, decks, seed: 17, check_invariants?: true)
      assert result.status == :finished
      assert result.findings == []
      assert result.prompt_retries == 0
      counts = replay(store, decks, 17, result.action_log, &observe_color_entry/3)
      assert Enum.sort(counts.color_casts) == Enum.sort(counts.color_entries)
      assert Map.keys(counts.color_payments) |> Enum.sort() == Enum.sort(counts.color_casts)
      assert "Pentad Prism" in counts.color_names
      assert "Skyreach Manta" in counts.color_names
      assert "Springmantle Cleric" in counts.color_names
      assert Enum.any?(counts.color_payments, fn {_, mana} -> Map.get(mana, :C, 0) > 0 end)
    end
  end

  defp observe_color_entry(%Events.CastSpell{object_id: id}, _, counts),
    do: %{counts | color_casts: [id | counts.color_casts]}

  defp observe_color_entry(%Events.SpendMana{spent_on: id, allocation: mana}, _, counts) do
    refute Map.has_key?(counts.color_payments, id)
    %{counts | color_payments: Map.put(counts.color_payments, id, mana)}
  end

  defp observe_color_entry(
         %Events.MoveZone{from: :stack, to: :battlefield, object_id: id} = ev,
         before,
         counts
       ) do
    name = before.objects[id].base.name
    kind = if name == "Pentad Prism", do: "charge", else: "+1/+1"
    mana = Map.fetch!(counts.color_payments, id)
    n = Enum.count(mana, fn {type, amount} -> type != :C and amount > 0 end)
    expected = if n == 0, do: %{}, else: %{kind => n}
    assert (ev.enters_with_counters || %{}) == expected

    %{
      counts
      | color_entries: [id | counts.color_entries],
        color_names: [name | counts.color_names]
    }
  end

  defp observe_color_entry(_, _, counts), do: counts

  for seat <- [:a, :b] do
    @tag timeout: 180_000
    test "Ravenous and Devour match the costs and sacrifices with green in seat #{seat}" do
      store = TestCardStore.default!()

      green =
        stress_deck(store, [
          {"Forest", 31},
          {"Aberrant", 10},
          {"Tervigon", 10},
          {"Bear Cub", 9}
        ])

      red =
        stress_deck(store, [
          {"Mountain", 26},
          {"Memnite", 12},
          {"Thunder-Thrash Elder", 12},
          {"Predator Dragon", 10}
        ])

      decks = Map.put(%{a: red, b: red}, unquote(seat), green)
      result = Runner.play_game(%{store: store}, decks, seed: 17, check_invariants?: true)
      assert result.status == :finished
      assert result.findings == []
      assert result.prompt_retries == 0
      counts = replay(store, decks, 17, result.action_log, &observe_sizes/4)

      assert Enum.sort(counts.size_casts) ==
               Enum.sort(Enum.map(counts.size_entries, &Tuple.delete_at(&1, 2)))

      assert Enum.any?(counts.size_entries, fn {name, _, n} ->
               name in ["Aberrant", "Tervigon"] and n > 0
             end)

      assert Enum.any?(counts.size_entries, fn {name, _, n} ->
               name == "Thunder-Thrash Elder" and n == 3
             end)

      assert Enum.any?(counts.size_entries, fn {name, _, n} ->
               name == "Predator Dragon" and n == 2
             end)
    end
  end

  @size_spells ["Aberrant", "Tervigon", "Thunder-Thrash Elder", "Predator Dragon"]
  defp observe_sizes(events, before, next, counts) do
    sacrifices = for %Events.MoveZone{reason: :sacrifice, object_id: id} <- events, do: id
    assert Enum.uniq(sacrifices) == sacrifices

    casts =
      for %Events.CastSpell{object_id: id} <- events,
          name = next.objects[id].base.name,
          name in @size_spells,
          do: {name, id}

    entries =
      for %Events.MoveZone{from: :stack, to: :battlefield, object_id: old} = ev <- events,
          spell = before.objects[old],
          spell.base.name in @size_spells do
        n =
          case spell.base.name do
            "Predator Dragon" -> 2 * length(sacrifices)
            "Thunder-Thrash Elder" -> 3 * length(sacrifices)
            _ -> spell.stack_data.x_value
          end

        expected = if n == 0, do: %{}, else: %{"+1/+1" => n}
        assert (ev.enters_with_counters || %{}) == expected
        {spell.base.name, old, n}
      end

    %{
      counts
      | size_casts: casts ++ counts.size_casts,
        size_entries: entries ++ counts.size_entries
    }
  end

  defp stress_deck(store, entries) do
    Enum.flat_map(entries, fn {name, count} ->
      List.duplicate(Map.fetch!(store.by_name, name), count)
    end)
  end

  # Branch from the original prompt without altering the policy replay.
  defp probe(
         %{
           pending_prompt: %{
             kind: :declare_blockers,
             player_id: pid,
             options: %{candidates: [x, y | _], attackers: [a | _]}
           }
         } = s,
         counts
       ) do
    if s.objects[a].base.name == @riders do
      view = Preme.Projection.omniscient(s)
      assert view.objects[a].max_one_blocker?
      refute view.objects[x].max_one_blocker?

      assert {:error, {:too_many_blockers, ^a}} =
               checked_action(s, pid, {:respond, %{x => a, y => a}})

      assert {:ok, _, events} = checked_action(s, pid, {:respond, %{x => a}})
      assert single_event!(events, Events.DeclareBlockers).blockers == %{x => [a]}
      %{counts | probes: counts.probes + 1}
    else
      counts
    end
  end

  defp probe(
         %{pending_prompt: %{kind: :declare_attackers, player_id: pid, options: opts}} = s,
         counts
       ) do
    # These two-player decks have Islands or Glacial Fortresses and no control changes.
    [{:player, opponent}] = opts.valid_targets
    board = Enum.map(s.zones.battlefield, &s.objects[&1])
    island? = Enum.any?(board, &(&1.controller_id == opponent and &1.base.name == "Island"))

    ready =
      Enum.filter(
        board,
        &(&1.controller_id == pid and &1.base.name == @shark and
            not &1.tapped? and &1.controlled_since_turn_start == pid)
      )

    for shark <- ready do
      id = shark.object_id
      assert id in opts.candidates == island?
      result = checked_action(s, pid, {:respond, %{id => {:player, opponent}}})

      if island? do
        assert {:ok, _, _} = result
      else
        assert {:error, {:illegal_attack_target, ^id, _}} = result
      end
    end

    %{counts | shark_probes: counts.shark_probes + length(ready)}
  end

  defp probe(
         %{
           pending_prompt: %{
             kind: :confirm_may,
             player_id: pid,
             options: %{action: :move_counter}
           }
         } = s,
         counts
       ) do
    view = Preme.Projection.for_player(s, pid)
    assert %{counter_move: %{from: from, to: to, kind: "+1/+1"}} = view.pending_prompt.options
    {_, declined} = unpack(checked_action(s, pid, {:respond, false}))

    refute Enum.any?(
             declined,
             &(is_struct(&1, Events.RemoveCounter) or is_struct(&1, Events.AddCounter))
           )

    {_, accepted} = unpack(checked_action(s, pid, {:respond, true}))
    assert %{object_id: ^from, amount: 1} = single_event!(accepted, Events.RemoveCounter)

    assert %{object_id: ^to, amount: 1, by_player_id: ^pid} =
             single_event!(accepted, Events.AddCounter)

    %{counts | moves: counts.moves + 1}
  end

  # The policy always takes the counter. Fork at the actual prompt so
  # the same battlefield also exercises the haste choice.
  defp probe(
         %{
           pending_prompt: %{
             kind: :confirm_may,
             player_id: pid,
             options: %{source_name: name, action: action}
           }
         } = s,
         counts
       )
       when is_binary(action) and
              name in [
                "Arcbound Slasher",
                "Ghor-Clan Wrecker",
                "Rampaging Rendhorn",
                "Wrecking Beast"
              ] do
    assert action =~ "haste"
    base = if name == "Arcbound Slasher", do: 4, else: 0

    for take <- [true, false] do
      {out, events} = unpack(checked_action(s, pid, {:respond, take}))
      assert %{new_object_id: id} = single_event!(events, Events.MoveZone)
      assert id in out.zones.battlefield
      assert out.objects[id].base.name == name
      assert Map.get(out.objects[id].counters, "+1/+1", 0) == base + if(take, do: 1, else: 0)
      assert :haste in Characteristics.get!(out, id).keywords == not take
    end

    %{counts | riot: [pid | counts.riot]}
  end

  defp probe(%{pending_prompt: %{kind: :confirm_may, player_id: pid}} = s, counts) do
    {_, accepted} = unpack(checked_action(s, pid, {:respond, true}))
    {_, declined} = unpack(checked_action(s, pid, {:respond, false}))

    assert %Events.AddCounter{kind: "+1/+1", amount: n} =
             single_event!(accepted, Events.AddCounter)

    assert n > 0
    refute Enum.any?(declined, &is_struct(&1, Events.AddCounter))
    %{counts | transfers: counts.transfers + 1}
  end

  defp probe(_, counts), do: counts

  defp deck(store, creature) do
    stress_deck(store, [{"Forest", 28}, {creature, 32}])
  end

  defp replay(store, decks, seed, actions, observer \\ &observe/3) do
    spec = %{
      turn_order: Enum.sort(Map.keys(decks)),
      decks: decks,
      seed: seed,
      player_names: Map.new(decks, fn {pid, _} -> {pid, String.upcase(to_string(pid))} end),
      predefined_tokens: CardStore.predefined_tokens(store)
    }

    {initial, _} = unpack(Engine.new_game(spec))

    initial_counts = %{
      retraced: [],
      jumps: [],
      jump_exits: [],
      graft_recipients: [],
      riot: [],
      cries: 0,
      rampages: 0,
      double_blocks: 0,
      armor_saves: 0,
      attacked: [],
      defensive_casts: 0,
      protected_combats: 0,
      entry_payments: [],
      entry_tokens: [],
      size_casts: [],
      size_entries: [],
      color_casts: [],
      color_payments: %{},
      color_entries: [],
      color_names: [],
      paid_spells: [],
      spell_copies: [],
      resolved_copies: [],
      enlist_payments: 0,
      enlist_bonuses: 0,
      moves: 0,
      expired: [],
      discards: [],
      returns: 0,
      milled: 0,
      mentored: 0,
      warriors: [],
      sacrificed: [],
      myriad: [],
      tracked: [],
      exits: [],
      copy_damage: 0,
      copy_exiles: 0,
      attacks: 0,
      blocked: 0,
      probes: 0,
      transfers: 0,
      shark_probes: 0,
      exiled: 0,
      ministrants: 0,
      artisans: 0,
      feeds: 0,
      feeds_exiled: 0,
      evolves: 0,
      aven_counters: 0,
      renowned: MapSet.new(),
      tokens: %{},
      attached: %{},
      shark_attacks: 0
    }

    {final, counts} =
      Enum.reduce(actions, {initial, initial_counts}, fn {pid, action}, {state, counts} ->
        # The alternate Shark, Riders and Modular actions assume two seats.
        counts = if map_size(decks) == 2, do: probe(state, counts), else: counts

        result =
          case action do
            :auto_pay_mana ->
              PaymentPlanner.auto_pay(state, pid, sources: :auto)

            a when a in [:auto_pay_all_sources, :auto_pay_optional] ->
              PaymentPlanner.auto_pay(state, pid, sources: :all_sources)

            _ ->
              Engine.handle_action(state, pid, action, card_store: store)
          end

        {out, events} = unpack(result)
        counts = count_initial_attachments(events, state, counts)

        counts =
          if is_function(observer, 4),
            do: observer.(events, state, out, counts),
            else: Enum.reduce(events, counts, &observer.(&1, state, &2))

        {out, counts}
      end)

    :finished = final.status
    counts
  end

  defp unpack({:ok, s, events}), do: {s, events}
  defp unpack({:awaiting_input, _, _, s, events}), do: {s, events}

  # Match IDs within one resolution so later equip activations cannot
  # make up for an attachment that never happened on entry.
  defp count_initial_attachments(events, state, counts) do
    for %Events.CreateToken{object_ids: ids, token_def: token} <- events,
        %Events.AttachPermanent{object_id: gear, target_id: host} <- events,
        host in ids,
        reduce: counts do
      acc ->
        key = {state.objects[gear].base.name, token.name}
        %{acc | attached: Map.update(acc.attached, key, 1, &(&1 + 1))}
    end
  end

  # Compare each replacement against the attachment before the action
  # and the surviving host after the entire batch.
  defp observe_armor(events, before, after_state, counts) do
    for %Events.ClearDamage{object_id: host} <- events, not is_nil(host), reduce: counts do
      acc ->
        assert [aura] =
                 for(
                   %Events.DestroyPermanent{object_id: id} <- events,
                   before.objects[id].attached_to == host,
                   do: id
                 )

        assert :umbra_armor in Characteristics.get!(before, aura).keywords
        assert before.objects[aura].controller_id != before.objects[host].controller_id
        refute Map.has_key?(after_state.objects, aura)
        assert %{zone: :battlefield, damage_marked: 0} = after_state.objects[host]
        %{acc | armor_saves: acc.armor_saves + 1}
    end
  end

  defp observe_enlist(events, before, after_state, counts) do
    payments =
      for %Events.DeclareAttackers{attackers: attackers, enlisted: paid} <- events,
          {{source, _}, helper} <- paid do
        assert Map.has_key?(attackers, source)
        refute Map.has_key?(attackers, helper)
        refute before.objects[helper].tapped?
        assert after_state.objects[helper].tapped?
        assert Enum.any?(events, &match?(%Events.TapPermanent{object_id: ^helper}, &1))
        helper
      end

    assert Enum.uniq(payments) == payments

    bonuses =
      for %Events.RegisterContinuousEffect{effect: effect} <- events,
          effect.source_name in [
            "Benalish Faithbonder",
            "Coalition Skyknight",
            "Argivian Cavalier"
          ] do
        [top | _] = before.zones.stack
        trigger = before.objects[top].stack_data
        source = trigger.source_object_id
        power = Characteristics.get!(before, trigger.triggering_object_id).power
        assert power > 0
        assert effect.affected_object_ids == MapSet.new([source])

        assert Characteristics.get!(after_state, source).power ==
                 Characteristics.get!(before, source).power + power

        source
      end

    %{
      counts
      | enlist_payments: counts.enlist_payments + length(payments),
        enlist_bonuses: counts.enlist_bonuses + length(bonuses)
    }
  end

  defp observe_combat_instants(events, before, after_state, counts) do
    counts =
      Enum.reduce(events, counts, fn
        %Events.DeclareAttackers{attackers: declared}, acc ->
          %{acc | attacked: for({_, {:player, pid}} <- declared, do: pid)}

        %Events.CastSpell{object_id: id, player_id: pid}, acc ->
          if after_state.objects[id].base.name in ["Just Fate", "Scorching Winds"] do
            assert before.step == :declare_attackers
            assert pid in acc.attacked
            %{acc | defensive_casts: acc.defensive_casts + 1}
          else
            acc
          end

        _, acc ->
          acc
      end)

    # Only count a prevention effect if an attacker reached the damage step.
    if before.step == :declare_blockers and after_state.step == :combat_damage and
         map_size(before.combat.attackers) > 0 and
         Enum.any?(before.replacement_effects, &(&1.source_name == "Holy Day")) do
      refute Enum.any?(events, &match?(%Events.DealDamage{combat?: true}, &1))
      %{counts | protected_combats: counts.protected_combats + 1}
    else
      counts
    end
  end

  defp observe_combat_bonus(%Events.RegisterContinuousEffect{effect: e}, s, counts) do
    case e.modifications do
      [{:layer7c, {:modify_pt, {1, 0}}}] ->
        expected = Map.keys(s.combat.attackers) -- [e.source_object_id]
        assert expected != []
        assert e.affected_object_ids == MapSet.new(expected)
        %{counts | cries: counts.cries + 1}

      [{:layer7c, {:modify_pt, {n, n}}}] ->
        assert e.affected_object_ids == MapSet.new([e.source_object_id])
        assert n == length(Map.fetch!(s.combat.blocked_by, e.source_object_id)) - 1
        %{counts | rampages: counts.rampages + 1}
    end
  end

  # The policy uses one blocker. Replay an alternative declaration at
  # the same prompt so a positive Rampage bonus is actually exercised.
  defp observe_combat_bonus(
         %Events.DeclareBlockers{},
         %{
           pending_prompt: %{
             player_id: pid,
             kind: :declare_blockers,
             options: %{candidates: [x, y | _], attackers: attackers}
           }
         } = s,
         counts
       ) do
    for id <- attackers,
        s.objects[id].base.name in ["Horrible Hordes", "Balduvian War-Makers"],
        reduce: counts do
      acc ->
        assert {:ok, stack, _} = checked_action(s, pid, {:respond, %{x => id, y => id}})
        assert [trigger] = stack.zones.stack
        assert stack.objects[trigger].stack_data.text == "Rampage 1"
        assert {:ok, next, _} = checked_action(stack, stack.priority_player_id, :pass_priority)
        assert {:ok, done, _} = checked_action(next, next.priority_player_id, :pass_priority)
        before = Characteristics.get!(s, id)
        after_bonus = Characteristics.get!(done, id)
        assert after_bonus.power == before.power + 1
        assert after_bonus.toughness == before.toughness + 1
        %{acc | double_blocks: acc.double_blocks + 1}
    end
  end

  defp observe_combat_bonus(_, _, counts), do: counts

  defp observe_graft(
         %Events.AddCounter{object_id: to, kind: "+1/+1", amount: 1},
         %{pending_prompt: %{options: %{action: :move_counter}}} = s,
         counts
       ) do
    %{counts | graft_recipients: [s.objects[to].controller_id | counts.graft_recipients]}
  end

  defp observe_graft(_, _, counts), do: counts

  defp observe_expiry(%Events.MoveZone{object_id: id, reason: :sacrifice}, s, counts) do
    source = Map.fetch!(s.objects, id)
    assert s.step == :upkeep
    assert source.controller_id == s.active_player_id
    assert source.counters == %{}
    %{counts | expired: [source.base.name | counts.expired]}
  end

  defp observe_expiry(_, _, counts), do: counts

  # Instants can resolve in reverse order. Link costs and exits by stack ID.
  defp observe_jump_start(
         %Events.MoveZone{
           from: {:graveyard, _},
           to: :stack,
           object_id: source,
           new_object_id: spell
         },
         _,
         counts
       ) do
    %{counts | jumps: [{source, spell} | counts.jumps]}
  end

  defp observe_jump_start(%Events.DiscardCard{reason: :cost, object_id: cost}, s, counts) do
    assert %{id: prompt, kind: :pay_cost_objects, options: %{spell_id: spell}} = s.pending_prompt
    assert s.objects[spell].stack_data.cast_method == :jump_start
    %{counts | discards: [{spell, prompt, cost} | counts.discards]}
  end

  defp observe_jump_start(%Events.MoveZone{from: :stack, to: dest, object_id: spell}, s, counts) do
    if s.objects[spell].stack_data[:cast_method] == :jump_start do
      assert dest == :exile
      %{counts | jump_exits: [spell | counts.jump_exits]}
    else
      counts
    end
  end

  defp observe_jump_start(_, _, counts), do: counts

  defp observe_retrace(
         %Events.MoveZone{object_id: id, from: {:graveyard, _}, to: :stack},
         _,
         counts
       ),
       do: %{counts | retraced: [id | counts.retraced]}

  defp observe_retrace(%Events.DiscardCard{reason: :cost, object_id: land}, s, counts) do
    assert %{id: prompt, kind: :pay_cost_objects, options: %{spell_id: spell}} = s.pending_prompt
    assert s.objects[spell].stack_data.cast_method == :retrace
    assert s.objects[land].base.name == "Mountain"
    %{counts | discards: [{prompt, land} | counts.discards]}
  end

  defp observe_retrace(_, _, counts), do: counts

  defp observe_dredge(
         %Events.MoveZone{reason: :mill, from: {:library, pid}, to: {:graveyard, pid}},
         _,
         counts
       ),
       do: %{counts | milled: counts.milled + 1}

  defp observe_dredge(
         %Events.MoveZone{reason: :dredge, from: {:graveyard, pid}, to: {:hand, pid}},
         _,
         counts
       ),
       do: %{counts | returns: counts.returns + 1}

  defp observe_dredge(_, _, counts), do: counts

  # Light of the Legion can also add counters on death. Require an
  # attacking recipient and the Mentor ability on top of the stack.
  defp observe_flyers(%Events.AddCounter{object_id: id, kind: "+1/+1", amount: 1}, s, counts) do
    top = List.first(s.zones.stack)

    if top && s.objects[top].stack_data[:text] == "Mentor" do
      assert Map.has_key?(s.combat.attackers, id)
      refute id in counts.warriors
      %{counts | mentored: counts.mentored + 1}
    else
      counts
    end
  end

  defp observe_flyers(
         %Events.CreateToken{
           token_def: %{name: "Warrior Token"},
           object_ids: ids,
           enters_attacking: {{:player, _}, _}
         },
         _,
         counts
       ),
       do: %{counts | warriors: ids ++ counts.warriors}

  defp observe_flyers(
         %Events.CreateDelayedTrigger{
           delayed_trigger: %{event: {:step_begins, :end_step}, tracked_object_ids: ids}
         },
         _,
         counts
       ),
       do: %{counts | tracked: ids ++ counts.tracked}

  defp observe_flyers(%Events.MoveZone{reason: :sacrifice, object_id: id}, _, counts),
    do: %{counts | sacrificed: [id | counts.sacrificed]}

  defp observe_flyers(_, _, counts), do: counts

  defp observe_myriad(
         %Events.CreateToken{enters_attacking: {{_, _}, _}, object_ids: ids},
         _,
         counts
       ),
       do: %{counts | myriad: ids ++ counts.myriad}

  defp observe_myriad(
         %Events.CreateDelayedTrigger{
           delayed_trigger: %{event: {:step_begins, :end_of_combat}, tracked_object_ids: ids}
         },
         _,
         counts
       ),
       do: %{counts | tracked: ids ++ counts.tracked}

  defp observe_myriad(%Events.DealDamage{combat?: true, source_id: id, amount: amount}, _, counts) do
    if id in counts.myriad, do: %{counts | copy_damage: counts.copy_damage + amount}, else: counts
  end

  defp observe_myriad(%Events.MoveZone{from: :battlefield, to: to, object_id: id}, _, counts)
       when to == :exile or elem(to, 0) == :graveyard do
    if id in counts.myriad do
      %{
        counts
        | exits: [id | counts.exits],
          copy_exiles: counts.copy_exiles + if(to == :exile, do: 1, else: 0)
      }
    else
      counts
    end
  end

  defp observe_myriad(_, _, counts), do: counts

  defp observe(%Events.DeclareAttackers{attackers: attacks}, s, counts) do
    n = Enum.count(attacks, fn {id, _} -> s.objects[id].base.name == @riders end)
    sharks = Enum.count(attacks, fn {id, _} -> s.objects[id].base.name == @shark end)
    %{counts | attacks: counts.attacks + n, shark_attacks: counts.shark_attacks + sharks}
  end

  defp observe(%Events.DeclareBlockers{blockers: blocks}, s, counts) do
    ids = for {_, targets} <- blocks, id <- targets, s.objects[id].base.name == @riders, do: id
    if Enum.uniq(ids) != ids, do: raise("two declared blockers for one Riders")
    %{counts | blocked: counts.blocked + length(ids)}
  end

  defp observe(%Events.MoveZone{from: {:graveyard, _}, to: :stack, object_id: id}, s, counts) do
    if s.objects[id].base.name == "Mouth // Feed" do
      %{counts | feeds: counts.feeds + 1}
    else
      counts
    end
  end

  defp observe(%Events.MoveZone{to: :exile, from: from, object_id: id}, s, counts)
       when from in [:stack, :battlefield] do
    case s.objects[id] do
      %{base: %{name: "Mouth // Feed"}, active_face: 2} when from == :stack ->
        %{counts | feeds_exiled: counts.feeds_exiled + 1}

      # Exclude Rest in Peace's initial sweep.
      %{base: %{name: name}} when name in ["Hill Giant", "Lightning Bolt"] ->
        %{counts | exiled: counts.exiled + 1}

      _ ->
        counts
    end
  end

  defp observe(%Events.TriggerStacked{source_name: "Ministrant of Obligation"}, _, counts),
    do: %{counts | ministrants: counts.ministrants + 1}

  defp observe(%Events.TriggerStacked{source_name: "Glint-Sleeve Artisan"}, _, counts),
    do: %{counts | artisans: counts.artisans + 1}

  defp observe(%Events.BecomeRenowned{object_id: id}, s, counts) do
    assert s.objects[id].base.name == "Stalwart Aven"
    refute MapSet.member?(counts.renowned, id)
    %{counts | renowned: MapSet.put(counts.renowned, id)}
  end

  defp observe(%Events.AddCounter{object_id: id, kind: "+1/+1", amount: 1}, s, counts) do
    case s.objects[id] do
      %{base: %{name: "Cloudfin Raptor"}} -> %{counts | evolves: counts.evolves + 1}
      %{base: %{name: "Stalwart Aven"}} -> %{counts | aven_counters: counts.aven_counters + 1}
      _ -> counts
    end
  end

  defp observe(%Events.CreateToken{token_def: token, controller_id: pid, amount: n}, _, counts) do
    %{counts | tokens: Map.update(counts.tokens, {pid, token.name}, n, &(&1 + n))}
  end

  defp observe(_, _, counts), do: counts
end
