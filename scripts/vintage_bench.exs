# Run with the same snapshot and scheduler count on both revisions.
# Keep this workload fixed so later cycles can compare the action hashes.
alias Preme.CardLoader
alias Preme.Playtest.Runner

{:ok, store} =
  case System.argv() do
    [] -> CardLoader.load_default()
    [snapshot] -> CardLoader.load_file(snapshot, Preme.Templates.load!("templates"))
    _ -> raise "usage: mix run scripts/vintage_bench.exs [snapshot.jsonl.gz]"
  end

deck = fn pairs ->
  Enum.flat_map(pairs, fn {name, count} ->
    card = Map.fetch!(store.by_name, name)
    true = card.supported?
    List.duplicate(card, count)
  end)
end

white =
  deck.([
    {"Plains", 23},
    {"Flayer Husk", 9},
    {"Stalwart Aven", 10},
    {"Glint-Sleeve Artisan", 9},
    {"Syndicate Messenger", 9}
  ])

red =
  deck.([
    {"Mountain", 23},
    {"Barbed Batterfist", 9},
    {"Lightning Bolt", 8},
    {"Hill Giant", 12},
    {"Skinwing", 8}
  ])

green =
  deck.([
    {"Forest", 24},
    {"Adaptive Snapjaw", 10},
    {"Grizzly Bears", 10},
    {"Elvish Mystic", 8},
    {"Accomplished Automaton", 8}
  ])

blue =
  deck.([
    {"Island", 24},
    {"Cloudfin Raptor", 12},
    {"Wind Drake", 12},
    {"Skinwing", 6},
    {"Necropouncer", 6}
  ])

duels = for run <- [:warm, 1, 2, 3], do: {run, 17, [white, red]}
games = duels ++ [{:three, 17, [white, red, green]}, {:four, 312, [blue, red, white, green]}]

IO.puts("run\tseed\toutcome\tsteps\tturns\tms\taction_sha256\tprocess_reductions")

results =
  for {label, seed, decks} <- games do
    input = Map.new(Enum.zip([:a, :b, :c, :d], decks))

    # Runner executes synchronously. Count work in this process only.
    {:reductions, start} = Process.info(self(), :reductions)

    result =
      Runner.play_game(%{store: store}, input,
        seed: seed,
        max_steps: 3600,
        max_turns: 80,
        check_invariants?: true
      )

    {:reductions, stop} = Process.info(self(), :reductions)
    :finished = result.status
    [] = result.findings
    0 = result.prompt_retries
    hash = :crypto.hash(:sha256, :erlang.term_to_binary(result.action_log)) |> Base.encode16()

    IO.puts(
      Enum.join(
        [
          label,
          seed,
          inspect(result.outcome),
          result.steps,
          result.turns,
          result.wall_ms,
          hash,
          stop - start
        ],
        "\t"
      )
    )

    {result.action_log, result.wall_ms}
  end

[{actions, _}, {actions, t1}, {actions, t2}, {actions, t3} | _] = results
IO.puts("Median duel duration in ms = #{Enum.at(Enum.sort([t1, t2, t3]), 1)}")
