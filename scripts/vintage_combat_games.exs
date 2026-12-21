# Run with mix run scripts/vintage_combat_games.exs [snapshot.jsonl.gz].
# These deliberately repetitive decks stress combat and activation choices.
alias Preme.{CardLoader, CardStore, Engine, Events, PaymentPlanner, Playtest.Runner}

{:ok, store} =
  case System.argv() do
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

decks = %{
  skulk: deck.("Swamp", ["Vampire Cutthroat", "Farbog Revenant", "Rancid Rats"]),
  evasion: deck.("Forest", ["Treetop Scout", "Argothian Sprite", "Silhana Ledgewalker"]),
  power: deck.("Forest", ["Wandering Wolf", "Skarrgan Pit-Skulk", "Bear Cub"]),
  company: deck.("Mountain", ["Mogg Flunkies", "Ember Beast", "Jackal Familiar"]),
  early: deck.("Mountain", ["Goblin Firestarter", "Fire Bowman", "Hill Giant"]),
  control: deck.("Island", ["Ornithopter", "Wind Drake", "Hill Giant"])
}

unpack = fn
  {:ok, s, _} -> s
  {:awaiting_input, _, _, s, _} -> s
end

names = [:skulk, :evasion, :power, :company, :early]
pairs = for n <- names, ds <- [[n, :control], [:control, n]], do: ds

results =
  for seats <- pairs ++ [Enum.take(names, 3), [:early, :company, :evasion, :power]],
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
      Enum.reduce(r.action_log, {unpack.(Engine.new_game(spec)), []}, fn {p, action}, {s, hits} ->
        result =
          case action do
            :auto_pay_mana ->
              PaymentPlanner.auto_pay(s, p, sources: :auto)

            x when x in [:auto_pay_all_sources, :auto_pay_optional] ->
              PaymentPlanner.auto_pay(s, p, sources: :all_sources)

            _ ->
              Engine.handle_action(s, p, action, card_store: store)
          end

        events = elem(result, tuple_size(result) - 1)

        new =
          Enum.flat_map(events, fn
            %Events.DeclareAttackers{attackers: a} ->
              for id <- Map.keys(a), do: {"attack", s.objects[id].base.name}

            %Events.DeclareBlockers{blockers: b} ->
              for id <- Map.keys(b), do: {"block", s.objects[id].base.name}

            %Events.ActivateAbility{source_object_id: id} ->
              [{"activate", s.objects[id].base.name}]

            _ ->
              []
          end)

        {unpack.(result), new ++ hits}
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
