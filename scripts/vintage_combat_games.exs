# Run with mix run scripts/vintage_combat_games.exs [--history] [snapshot.jsonl.gz].
# These deliberately repetitive decks stress combat and activation choices.
alias Preme.{CardLoader, CardStore, Engine, Events, PaymentPlanner, Playtest.Runner}

{history?, snapshots} =
  case System.argv() do
    ["--history" | paths] -> {true, paths}
    paths -> {false, paths}
  end

{:ok, store} =
  case snapshots do
    [] -> CardLoader.load_default()
    [path] -> CardLoader.load_file(path, Preme.Templates.load!("templates"))
  end

deck = fn land, spells ->
  Enum.flat_map([{land, 24} | Enum.map(spells, &{&1, 12})], fn {name, n} ->
    c = Map.fetch!(store.by_name, name)
    true = c.supported?
    List.duplicate(c, n)
  end)
end

{decks, names} =
  if history? do
    {%{
       counters: deck.("Forest", ["Bloom Hulk", "Skarrgan Pit-Skulk", "Courage in Crisis"]),
       removal: deck.("Swamp", ["You Are Already Dead", "Typhoid Rats", "Lurking Deadeye"]),
       damage: deck.("Forest", ["Ravenous Daggertooth", "Ripjaw Raptor", "Bear Cub"]),
       historic: deck.("Swamp", ["Cabal Paladin", "Ornithopter", "Bronze Sable"]),
       revolt: deck.("Forest", ["Greenwheel Liberator", "Silkweaver Elite", "Lotus Petal"]),
       control: deck.("Mountain", ["Shock", "Hill Giant", "Goblin Piker"])
     }, [:counters, :removal, :damage, :historic, :revolt]}
  else
    decks = %{
      skulk: deck.("Swamp", ["Vampire Cutthroat", "Farbog Revenant", "Rancid Rats"]),
      evasion: deck.("Forest", ["Treetop Scout", "Argothian Sprite", "Silhana Ledgewalker"]),
      power: deck.("Forest", ["Wandering Wolf", "Skarrgan Pit-Skulk", "Bear Cub"]),
      company: deck.("Mountain", ["Mogg Flunkies", "Ember Beast", "Jackal Familiar"]),
      early: deck.("Mountain", ["Goblin Firestarter", "Fire Bowman", "Hill Giant"]),
      control: deck.("Island", ["Ornithopter", "Wind Drake", "Hill Giant"])
    }

    {decks, [:skulk, :evasion, :power, :company, :early]}
  end

unpack = fn
  {:ok, s, events} -> {s, events}
  {:awaiting_input, _, _, s, events} -> {s, events}
end

four =
  if history?,
    do: [:revolt, :damage, :counters, :control],
    else: [:early, :company, :evasion, :power]

pairs = for n <- names, ds <- [[n, :control], [:control, n]], do: ds

results =
  for seats <- pairs ++ [Enum.take(names, 3), four],
      seed <- [17, 312] do
    inputs = Map.new(Enum.zip([:a, :b, :c, :d], Enum.map(seats, &decks[&1])))

    r =
      Runner.play_game(%{store: store}, inputs,
        seed: seed,
        max_steps: 4000,
        max_turns: 90,
        check_invariants?: true
      )

    spec = %{
      turn_order: Enum.sort(Map.keys(inputs)),
      decks: inputs,
      seed: seed,
      player_names: Map.new(inputs, fn {p, _} -> {p, String.upcase(to_string(p))} end),
      predefined_tokens: CardStore.predefined_tokens(store)
    }

    {out, hits} =
      Enum.reduce(r.action_log, {elem(unpack.(Engine.new_game(spec)), 0), []}, fn {p, action},
                                                                                  {s, hits} ->
        result =
          case action do
            :auto_pay_mana ->
              PaymentPlanner.auto_pay(s, p, sources: :auto)

            x when x in [:auto_pay_all_sources, :auto_pay_optional] ->
              PaymentPlanner.auto_pay(s, p, sources: :all_sources)

            _ ->
              Engine.handle_action(s, p, action, card_store: store)
          end

        {next, events} = unpack.(result)

        choices =
          if match?(%{kind: :proliferate}, s.pending_prompt),
            do: [{"choose", "proliferate"}],
            else: []

        new =
          Enum.flat_map(events, fn
            %Events.TriggerQueued{source_name: name} when is_binary(name) ->
              [{"trigger", name}]

            %Events.CastSpell{object_id: id} ->
              for %{base: base} <- [next.objects[id]], do: {"cast", base.name}

            %Events.MoveZone{to: :battlefield, new_object_id: id} ->
              for %{base: base, counters: counters} <- [next.objects[id]],
                  map_size(counters) > 0,
                  do: {"enters with counters", base.name}

            %Events.DeclareAttackers{attackers: a} ->
              for id <- Map.keys(a), do: {"attack", s.objects[id].base.name}

            %Events.DeclareBlockers{blockers: b} ->
              for id <- Map.keys(b), do: {"block", s.objects[id].base.name}

            %Events.ActivateAbility{source_object_id: id} ->
              [{"activate", s.objects[id].base.name}]

            _ ->
              []
          end)

        {next, choices ++ new ++ hits}
      end)

    counts = Enum.frequencies_by(hits, fn {action, name} -> action <> " " <> name end)

    IO.puts(
      JSON.encode!(%{
        status: r.status,
        end_state: inspect(out.status),
        seed: seed,
        seats: seats,
        steps: r.steps,
        retries: r.prompt_retries,
        findings: inspect(r.findings),
        hits: counts
      })
    )

    r.status == :finished and out.status == :finished and r.prompt_retries == 0 and
      r.findings == []
  end

unless Enum.all?(results),
  do: Mix.raise("Check unfinished games, retries and invariant findings above")
