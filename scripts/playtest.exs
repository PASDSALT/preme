alias Preme.Playtest.Coverage
alias Preme.Playtest.DeckBuilder
alias Preme.Playtest.Policy.GeminiDecision
alias Preme.Playtest.Policy.Heuristic
alias Preme.Playtest.Policy.LocalQwen
alias Preme.Playtest.Reproducer
alias Preme.Playtest.Runner

{opts, _, _} =
  OptionParser.parse(System.argv(),
    strict: [
      policy: :string,
      p1: :string,
      p2: :string,
      players: :integer,
      concede_prob: :float,
      concede_min_turn: :integer,
      qwen_model: :string,
      qwen_thinking: :integer,
      games: :integer,
      pool: :string,
      cluster: :string,
      seed: :integer,
      concurrency: :integer,
      max_turns: :integer,
      max_steps: :integer,
      temperature: :float,
      tpm: :integer,
      smart_pass: :boolean,
      live: :boolean,
      audit: :boolean,
      audit_backend: :string,
      swap: :boolean,
      transcript: :boolean,
      invariants: :boolean,
      out_dir: :string,
      verify: :string
    ]
  )

pool_name =
  if Keyword.get(opts, :pool, "foundations") == "vintage", do: :vintage, else: :foundations

IO.puts("Loading #{pool_name} card pool...")
t_load = System.monotonic_time(:millisecond)
{:ok, deck_ctx} = DeckBuilder.load_context(pool: pool_name)
load_ms = System.monotonic_time(:millisecond) - t_load
IO.puts("Loaded #{length(deck_ctx.playable_cards)} playable cards in #{load_ms} ms.")

case Keyword.get(opts, :verify) do
  path when is_binary(path) ->
    IO.puts("Replaying reproducer #{path} (zero API calls)...")

    case Reproducer.verify_bundle(path, deck_ctx.store) do
      {:reproduced, detail} ->
        IO.puts("REPRODUCED:\n#{inspect(detail, pretty: true, limit: 30)}")

      {:clean, steps} ->
        IO.puts("CLEAN after #{steps} steps (did not reproduce).")

      {:error, reason} ->
        IO.puts("ERROR: #{inspect(reason)}")
        System.halt(1)
    end

    System.halt(0)

  nil ->
    :ok
end

policy_name = Keyword.get(opts, :policy, "heuristic")
p1_name = Keyword.get(opts, :p1, policy_name)
p2_name = Keyword.get(opts, :p2, policy_name)
num_players = Keyword.get(opts, :players, 2)
concede_prob = Keyword.get(opts, :concede_prob, 0.0)
concede_min_turn = Keyword.get(opts, :concede_min_turn, 4)
turn_order = Enum.map(1..num_players, &String.to_atom("p#{&1}"))

seat_names =
  Map.new(turn_order, fn
    :p1 -> {:p1, p1_name}
    :p2 -> {:p2, p2_name}
    pid -> {pid, policy_name}
  end)

all_seat_models = Map.values(seat_names)
qwen_model = Keyword.get(opts, :qwen_model)
qwen_thinking = Keyword.get(opts, :qwen_thinking, 0)
num_games = Keyword.get(opts, :games, 5)
cluster_opt = Keyword.get(opts, :cluster, "balanced")
base_seed = Keyword.get(opts, :seed, 100)
concurrency = Keyword.get(opts, :concurrency, 1)
max_turns = Keyword.get(opts, :max_turns, 25)
max_steps = Keyword.get(opts, :max_steps, 800)
temperature = Keyword.get(opts, :temperature, 0.35)
tpm_limit = Keyword.get(opts, :tpm, 45_000)

uses_llm? =
  Enum.any?(
    all_seat_models,
    &(&1 in ["gemini", "gemini2", "gemini1", "jev", "jev-preview", "qwen"])
  )

smart_pass? = Keyword.get(opts, :smart_pass, uses_llm?)
live? = Keyword.get(opts, :live, concurrency == 1 and uses_llm?)
audit? = Keyword.get(opts, :audit, false)

audit_backend =
  Keyword.get(
    opts,
    :audit_backend,
    if(Enum.any?(all_seat_models, &(&1 in ["jev", "jev-preview"])), do: "jev", else: "gemini")
  )

swap? = Keyword.get(opts, :swap, false) and num_players == 2
transcript? = Keyword.get(opts, :transcript, false)
invariants? = Keyword.get(opts, :invariants, true)
out_dir = Keyword.get(opts, :out_dir)

# Compute provenance once per campaign, outside the game loop.
store_digest = if out_dir, do: Preme.CardStore.snapshot_digest(deck_ctx.store)

revision =
  if out_dir && System.find_executable("git") do
    case System.cmd("git", ["rev-parse", "HEAD"], cd: __DIR__, stderr_to_stdout: true) do
      {sha, 0} -> String.trim(sha)
      _ -> nil
    end
  end

cov_path = if out_dir, do: Path.join(out_dir, "coverage.json"), else: nil
jsonl_path = if out_dir, do: Path.join(out_dir, "games.jsonl"), else: nil
initial_cov = if cov_path, do: Coverage.load(cov_path), else: Coverage.empty()

if out_dir do
  File.mkdir_p!(out_dir)

  IO.puts(
    "Campaign dir: #{out_dir} (prior games=#{initial_cov.games}, cards_played=#{map_size(initial_cov.played)}/#{length(deck_ctx.playable_cards)})"
  )
end

pick_cluster = fn i ->
  case cluster_opt do
    "stress" ->
      clusters = DeckBuilder.clusters()
      Enum.at(clusters, rem(i, length(clusters)))

    "gauntlet" ->
      :gauntlet

    "balanced" ->
      :balanced

    other ->
      String.to_atom(other)
  end
end

gauntlet_decklists = %{
  layer_hell: [
    {3, "Tundra"},
    {3, "Underground Sea"},
    {3, "Tropical Island"},
    {3, "Savannah"},
    {2, "Bayou"},
    {2, "Hallowed Fountain"},
    {2, "Breeding Pool"},
    {2, "Dryad Arbor"},
    {2, "Restless Vinestalk"},
    {3, "Sol Ring"},
    {3, "Lotus Petal"},
    {3, "Birds of Paradise"},
    {3, "Humility"},
    {3, "Dress Down"},
    {3, "Clone"},
    {3, "Phantasmal Image"},
    {2, "Witness Protection"},
    {2, "Kenrith's Transformation"},
    {2, "Frogify"},
    {2, "Turn to Frog"},
    {3, "Control Magic"},
    {2, "Aura Finesse"},
    {2, "Brass Squire"},
    {2, "Swiftfoot Boots"}
  ],
  stack_storm_cascade: [
    {3, "Volcanic Island"},
    {3, "Tropical Island"},
    {3, "Underground Sea"},
    {2, "Tundra"},
    {2, "Taiga"},
    {2, "Steam Vents"},
    {2, "Watery Grave"},
    {1, "Cragcrown Pathway // Timbercrown Pathway"},
    {2, "Evolving Wilds"},
    {2, "Sol Ring"},
    {2, "Lotus Petal"},
    {2, "Lightning Bolt"},
    {2, "Counterspell"},
    {2, "Flusterstorm"},
    {2, "Brain Freeze"},
    {2, "Grapeshot"},
    {2, "Chatterstorm"},
    {2, "Bloodbraid Elf"},
    {2, "Shardless Agent"},
    {2, "Ardent Plea"},
    {2, "Bolt Bend"},
    {2, "Reroute"},
    {2, "Willbender"},
    {2, "Doublecast"},
    {2, "Delay"},
    {2, "Ancestral Vision"},
    {2, "Curator of Destinies"},
    {2, "Snapcaster Mage"},
    {2, "Sensei's Divining Top"}
  ],
  replacement_gy_exile: [
    {3, "Bayou"},
    {3, "Badlands"},
    {3, "Scrubland"},
    {3, "Underground Sea"},
    {2, "Volcanic Island"},
    {2, "Overgrown Tomb"},
    {2, "Blood Crypt"},
    {2, "Blackbloom Rogue // Blackbloom Bog"},
    {2, "Evolving Wilds"},
    {3, "Sol Ring"},
    {3, "Lotus Petal"},
    {2, "Dark Ritual"},
    {2, "Birds of Paradise"},
    {2, "Doubling Season"},
    {2, "Parallel Lives"},
    {2, "Furnace of Rath"},
    {2, "Recurring Nightmare"},
    {2, "Reanimate"},
    {2, "Crucible of Worlds"},
    {2, "Liliana, Dreadhorde General"},
    {2, "Anje Falkenrath"},
    {2, "Fiery Temper"},
    {2, "Alms of the Vein"},
    {2, "Delayed Blast Fireball"},
    {2, "Baral's Expertise"},
    {2, "Mindless Automaton"},
    {2, "Animating Faerie // Bring to Life"}
  ],
  exotic_mechanics: [
    {3, "Tropical Island"},
    {3, "Underground Sea"},
    {3, "Volcanic Island"},
    {2, "Bayou"},
    {2, "Tundra"},
    {2, "Taiga"},
    {2, "Breeding Pool"},
    {1, "Watery Grave"},
    {2, "Evolving Wilds"},
    {3, "Sol Ring"},
    {3, "Lotus Petal"},
    {2, "Birds of Paradise"},
    {2, "Vannifar, Evolved Enigma"},
    {2, "Conductive Machete"},
    {2, "Break Down the Door"},
    {2, "Cursed Windbreaker"},
    {2, "Living End"},
    {2, "Amphin Mutineer"},
    {2, "Briarblade Adept"},
    {2, "Combat Courier"},
    {2, "Ashnod's Harvester"},
    {2, "Ingenious Infiltrator"},
    {2, "Azra Smokeshaper"},
    {2, "Distortion Strike"},
    {2, "Consuming Vapors"},
    {2, "Aloe Alchemist"},
    {2, "Goblin Heelcutter"},
    {2, "Aethersphere Harvester"}
  ]
}

gauntlet_archetypes = [
  :layer_hell,
  :stack_storm_cascade,
  :replacement_gy_exile,
  :exotic_mechanics
]

# Pre-build coverage-weighted or gauntlet decks deterministically
{base_specs, _weights} =
  Enum.map_reduce(0..(num_games - 1), Coverage.weights_map(initial_cov), fn i, cov ->
    seed = base_seed + i
    cluster = pick_cluster.(i)
    rng0 = :rand.seed_s(:exsss, seed * 7919 + 17)

    {decks, meta, cov, _rng} =
      turn_order
      |> Enum.with_index()
      |> Enum.reduce({%{}, %{}, cov, rng0}, fn {pid, seat_idx}, {d_acc, m_acc, c_acc, r_acc} ->
        {deck, m, r_next} =
          cond do
            cluster == :gauntlet ->
              pairs = for a <- gauntlet_archetypes, b <- gauntlet_archetypes, a <= b, do: {a, b}

              arch =
                if num_players == 2 do
                  {a, b} = Enum.at(pairs, rem(i, length(pairs)))
                  if seat_idx == 0, do: a, else: b
                else
                  Enum.at(gauntlet_archetypes, rem(i + seat_idx, length(gauntlet_archetypes)))
                end

              DeckBuilder.build_deck_from_list(
                deck_ctx,
                Map.fetch!(gauntlet_decklists, arch),
                arch,
                r_acc
              )

            Map.has_key?(gauntlet_decklists, cluster) ->
              DeckBuilder.build_deck_from_list(
                deck_ctx,
                Map.fetch!(gauntlet_decklists, cluster),
                cluster,
                r_acc
              )

            true ->
              DeckBuilder.build_deck(deck_ctx, r_acc, coverage_counts: c_acc, cluster: cluster)
          end

        c_next = Enum.reduce(deck, c_acc, fn c, a -> Map.update(a, c.name, 1, &(&1 + 1)) end)
        {Map.put(d_acc, pid, deck), Map.put(m_acc, pid, m), c_next, r_next}
      end)

    {{seed, decks, meta}, cov}
  end)

game_specs =
  if swap? do
    swapped_seats = %{p1: seat_names.p2, p2: seat_names.p1}

    Enum.flat_map(base_specs, fn {seed, decks, meta} ->
      [
        {seed, decks, meta, seat_names, :normal},
        {seed, decks, meta, swapped_seats, :swapped}
      ]
    end)
  else
    Enum.map(base_specs, fn {seed, decks, meta} ->
      {seed, decks, meta, seat_names, :normal}
    end)
  end

build_policy = fn name, seed, deck_names, pacer_pid ->
  case name do
    n when n in ["gemini", "gemini2"] ->
      {GeminiDecision,
       GeminiDecision.new_ctx(
         model: "gemini-decision-2",
         seed: seed,
         temperature: temperature,
         tpm_limit: tpm_limit,
         pacer_pid: pacer_pid,
         card_store: deck_ctx.store,
         deck_card_names: deck_names
       )}

    "gemini1" ->
      {GeminiDecision,
       GeminiDecision.new_ctx(
         backend: :gemini,
         model: "gemini-decision-1",
         seed: seed,
         temperature: temperature,
         tpm_limit: tpm_limit,
         pacer_pid: pacer_pid,
         card_store: deck_ctx.store,
         deck_card_names: deck_names
       )}

    n when n in ["jev", "jev-preview"] ->
      {GeminiDecision,
       GeminiDecision.new_ctx(
         backend: :jev,
         model: if(n == "jev-preview", do: "jev-preview", else: "jev-latest"),
         seed: seed,
         temperature: temperature,
         tpm_limit: 0,
         pacer_pid: nil,
         card_store: deck_ctx.store,
         deck_card_names: deck_names
       )}

    "qwen" ->
      {LocalQwen,
       LocalQwen.new_ctx(
         model: qwen_model,
         thinking_budget: qwen_thinking,
         card_store: deck_ctx.store,
         deck_card_names: deck_names
       )}

    "heuristic" ->
      {Heuristic, %{card_store: deck_ctx.store}}

    other ->
      raise "Unknown policy #{other} (expected heuristic, gemini/gemini2, gemini1, jev, jev-preview, or qwen)"
  end
end

uses_gemini? =
  Enum.any?(all_seat_models, &(&1 in ["gemini", "gemini2", "gemini1"])) or
    (audit? and audit_backend == "gemini")

pacer_pid = if uses_gemini?, do: GeminiDecision.start_pacer(tpm_limit), else: nil

seats_banner = Enum.map_join(turn_order, " vs ", fn pid -> "#{pid}=#{seat_names[pid]}" end)

IO.puts(
  "Running #{length(game_specs)} game(s) (#{num_players}p) with #{seats_banner} swap=#{swap?} concurrency=#{concurrency} " <>
    "smart_pass=#{smart_pass?} concede_prob=#{concede_prob} live=#{live?} tpm=#{tpm_limit} audit=#{audit?}..."
)

t_all = System.monotonic_time(:millisecond)

{results, {final_cov, _verified_counts}} =
  game_specs
  |> Task.async_stream(
    fn {seed, decks, deck_meta, seats, leg} ->
      deck_names =
        decks
        |> Map.values()
        |> List.flatten()
        |> Enum.map(& &1.name)
        |> Enum.uniq()

      policies =
        turn_order
        |> Enum.with_index()
        |> Map.new(fn {pid, idx} ->
          {pid, build_policy.(Map.fetch!(seats, pid), seed + idx * 1000, deck_names, pacer_pid)}
        end)

      audit_ctx =
        if audit? do
          if audit_backend == "jev" do
            GeminiDecision.new_ctx(
              backend: :jev,
              model: "jev-latest",
              seed: seed + 9999,
              temperature: 0.0,
              tpm_limit: 0,
              pacer_pid: nil,
              card_store: deck_ctx.store
            )
          else
            GeminiDecision.new_ctx(
              backend: :gemini,
              seed: seed + 9999,
              temperature: 0.0,
              tpm_limit: tpm_limit,
              pacer_pid: pacer_pid,
              card_store: deck_ctx.store
            )
          end
        else
          nil
        end

      res =
        try do
          Runner.play_game(deck_ctx, decks,
            seed: seed,
            turn_order: turn_order,
            policies: policies,
            max_turns: max_turns,
            max_steps: max_steps,
            concede_prob: concede_prob,
            concede_min_turn: concede_min_turn,
            smart_pass?: smart_pass?,
            live_turns?: live?,
            check_invariants?: invariants?,
            audit_turns?: audit?,
            audit_ctx: audit_ctx,
            record_transcript?: transcript? or not is_nil(out_dir),
            deck_meta: deck_meta
          )
        rescue
          e ->
            stack = Exception.format_stacktrace(Enum.take(__STACKTRACE__, 8))

            %{
              seed: seed,
              turn_order: turn_order,
              status: :harness_error,
              outcome: {:harness_error, Exception.message(e)},
              turns: 0,
              steps: 0,
              auto_passes: 0,
              auto_pays: 0,
              policy_decisions: 0,
              prompt_retries: 0,
              unsure_legal_actions: 0,
              concessions_injected: 0,
              max_engine_call_ms: 0,
              slow_steps: [],
              cards_cast: [],
              prompt_kinds_seen: [],
              findings: [
                %{
                  kind: :harness_error,
                  step: 0,
                  turn: 0,
                  detail: Exception.message(e),
                  meta: %{stack: stack}
                }
              ],
              audit_flags: [],
              audit_stats: nil,
              transcript: [],
              action_log: [],
              policy_stats: %{},
              player_stats: %{},
              wall_ms: 0,
              deck_meta: deck_meta
            }
        end

      {decks, Map.merge(res, %{seats: seats, leg: leg})}
    end,
    max_concurrency: concurrency,
    ordered: false,
    timeout: :infinity
  )
  |> Enum.map_reduce({initial_cov, %{}}, fn {:ok, {decks, r}}, {cov_acc, ver_acc} ->
    colors_str =
      Enum.map_join(turn_order, " vs ", fn pid ->
        Enum.map_join(r.deck_meta[pid].colors, "/", &Atom.to_string/1)
      end)

    per_player_str =
      turn_order
      |> Enum.map_join(" | ", fn pid ->
        ps = Map.get(r.player_stats, pid, %{})
        label = Map.fetch!(r.seats, pid)
        calls = Map.get(ps, :api_calls, 0)

        if calls > 0 do
          "#{pid}(#{label}): calls=#{calls} in=#{ps.input_tokens} p50=#{ps.p50_latency_ms}ms fb=#{Map.get(ps, :fallbacks, 0)} err=#{Map.get(ps, :api_errors, 0)}"
        else
          "#{pid}(#{label})"
        end
      end)

    winner_model =
      case r.outcome do
        {:win, pid} -> Map.get(r.seats, pid, inspect(pid))
        _ -> "none"
      end

    leg_tag = if swap?, do: " (#{r.leg})", else: ""

    cluster_tag =
      if Map.get(r.deck_meta.p1, :cluster, :balanced) != :balanced,
        do: " {#{r.deck_meta.p1.cluster}}",
        else: ""

    concede_tag =
      if Map.get(r, :concessions_injected, 0) > 0,
        do: " conceded=#{r.concessions_injected}",
        else: ""

    slow_tag =
      if Map.get(r, :max_engine_call_ms, 0) >= 2_500,
        do: " max_eng=#{r.max_engine_call_ms}ms",
        else: ""

    IO.puts(
      "seed=#{r.seed}#{leg_tag}#{cluster_tag} [#{colors_str}] status=#{r.status} outcome=#{inspect(r.outcome)} winner=#{winner_model} " <>
        "turns=#{r.turns} steps=#{r.steps} decisions=#{r.policy_decisions} auto_pass=#{r.auto_passes} " <>
        "auto_pay=#{r.auto_pays} retries=#{r.prompt_retries} unsure=#{r.unsure_legal_actions}#{concede_tag}#{slow_tag} " <>
        "cards_played=#{length(r.cards_cast)} findings=#{length(r.findings)} audit_flags=#{length(r.audit_flags)} " <>
        "wall=#{r.wall_ms}ms | #{per_player_str}"
    )

    for pid <- turn_order do
      ps = Map.get(r.player_stats, pid, %{})

      if Map.get(ps, :last_error) != nil do
        IO.puts("  [#{pid} LAST HTTP ERR] #{inspect(ps.last_error)}")
      end
    end

    for f <- Enum.take(r.findings, 5) do
      IO.puts("  [FINDING] step=#{f.step} T#{f.turn} #{f.kind}: #{f.detail}")

      if stack = Map.get(f.meta, :stack) do
        IO.puts("    stack:\n    " <> String.replace(stack, "\n", "\n    "))
      end
    end

    for af <- Enum.take(r.audit_flags, 5) do
      IO.puts("  [AUDIT FLAG] T#{af.turn} scores=#{inspect(af.scores)} events=#{af.events_count}")
    end

    ver_next =
      if not is_nil(out_dir) and
           (r.findings != [] or r.audit_flags != [] or r.status == :crashed or
              Map.get(r, :max_engine_call_ms, 0) >= 5_000) do
        etf_path =
          Reproducer.save_bundle(out_dir, decks, r, %{
            preme_rev: revision,
            caller_rev: revision,
            discovery_source: :game_first,
            card_store_digest: store_digest,
            seats: r.seats,
            turn_order: turn_order,
            pool: pool_name,
            leg: r.leg,
            concede_prob: concede_prob,
            slow_steps: Map.get(r, :slow_steps, [])
          })

        primary_kind =
          case r.findings do
            [first | _] -> first.kind
            [] -> r.status
          end

        prior_verified = Map.get(ver_acc, primary_kind, 0)

        {verify_tag, ver_updated} =
          cond do
            (r.findings != [] or r.status == :crashed) and prior_verified < 3 ->
              tag =
                case Reproducer.verify_bundle(etf_path, deck_ctx.store) do
                  {:reproduced, _} -> "VERIFIED REPRODUCIBLE"
                  {:clean, _} -> "replay clean"
                  {:error, e} -> "verify error #{inspect(e)}"
                end

              {tag, Map.put(ver_acc, primary_kind, prior_verified + 1)}

            r.findings != [] or r.status == :crashed ->
              {"saved (kind already verified)", ver_acc}

            r.audit_flags != [] ->
              {"audit saved", ver_acc}

            true ->
              {"slow engine saved (max=#{r.max_engine_call_ms}ms)", ver_acc}
          end

        IO.puts("  [REPRODUCER] #{etf_path} (#{verify_tag})")
        ver_updated
      else
        ver_acc
      end

    next_cov = Coverage.record_game(cov_acc, decks, r)

    if cov_path do
      Coverage.save(next_cov, cov_path)
    end

    if jsonl_path do
      line =
        JSON.encode!(%{
          "seed" => r.seed,
          "players" => num_players,
          "leg" => Atom.to_string(r.leg),
          "pool" => Atom.to_string(pool_name),
          "cluster" => Atom.to_string(Map.get(r.deck_meta.p1, :cluster, :balanced)),
          "seats" => Map.new(r.seats, fn {pid, label} -> {Atom.to_string(pid), label} end),
          "winner" => winner_model,
          "status" => Atom.to_string(r.status),
          "outcome" => inspect(r.outcome),
          "turns" => r.turns,
          "steps" => r.steps,
          "decisions" => r.policy_decisions,
          "concessions_injected" => Map.get(r, :concessions_injected, 0),
          "unsure_legal_actions" => r.unsure_legal_actions,
          "max_engine_call_ms" => Map.get(r, :max_engine_call_ms, 0),
          "cards_played" => length(r.cards_cast),
          "findings" => length(r.findings),
          "audit_flags" => length(r.audit_flags),
          "wall_ms" => r.wall_ms
        })

      File.write!(jsonl_path, line <> "\n", [:append])
    end

    {Map.put(r, :winner_model, winner_model), {next_cov, ver_next}}
  end)

total_wall = System.monotonic_time(:millisecond) - t_all
all_cards = results |> Enum.flat_map(& &1.cards_cast) |> Enum.uniq() |> Enum.sort()
all_prompts = results |> Enum.flat_map(& &1.prompt_kinds_seen) |> Enum.uniq() |> Enum.sort()
all_findings = Enum.flat_map(results, & &1.findings)
by_status = Enum.frequencies_by(results, & &1.status)
by_winner = Enum.frequencies_by(results, & &1.winner_model)

all_decision_stats =
  results
  |> Enum.flat_map(&Map.values(&1.player_stats))
  |> Enum.filter(&(Map.get(&1, :policy) == GeminiDecision))

by_backend =
  all_decision_stats
  |> Enum.group_by(&Map.get(&1, :backend, :gemini))

IO.puts("\n=== AGGREGATE ===")

IO.puts(
  "Games: #{length(results)} | Wall: #{total_wall} ms | Statuses: #{inspect(by_status)} | Wins by model: #{inspect(by_winner)}"
)

IO.puts(
  "Unique cards played (batch): #{length(all_cards)} | Prompt kinds hit (#{length(all_prompts)}): #{inspect(all_prompts)}"
)

if out_dir do
  IO.puts(
    "Campaign cumulative: games=#{final_cov.games} decked=#{map_size(final_cov.decked)}/#{length(deck_ctx.playable_cards)} " <>
      "played=#{map_size(final_cov.played)}/#{length(deck_ctx.playable_cards)} prompts=#{map_size(final_cov.prompts)}/48"
  )
end

IO.puts(
  "Total invariant findings: #{length(all_findings)} (#{inspect(Enum.frequencies_by(all_findings, & &1.kind))})"
)

for {backend, entries} <- by_backend do
  calls = Enum.sum(Enum.map(entries, &Map.get(&1, :api_calls, 0)))
  toks = Enum.sum(Enum.map(entries, &Map.get(&1, :input_tokens, 0)))
  cost = Float.round(Enum.sum(Enum.map(entries, &Map.get(&1, :est_cost_usd, 0.0))), 6)
  IO.puts("Decision totals (#{backend}): calls=#{calls} input_tokens=#{toks} est_cost=$#{cost}")
end

audit_entries = results |> Enum.map(&Map.get(&1, :audit_stats)) |> Enum.reject(&is_nil/1)

if audit_entries != [] do
  a_calls = Enum.sum(Enum.map(audit_entries, &Map.get(&1, :api_calls, 0)))
  a_toks = Enum.sum(Enum.map(audit_entries, &Map.get(&1, :input_tokens, 0)))
  a_cost = Float.round(Enum.sum(Enum.map(audit_entries, &Map.get(&1, :est_cost_usd, 0.0))), 6)

  IO.puts(
    "Audit totals (#{audit_backend}): calls=#{a_calls} input_tokens=#{a_toks} est_cost=$#{a_cost}"
  )
end

if transcript? and results != [] do
  IO.puts("\n=== SAMPLE TRANSCRIPT (first 60 non-pass actions of game 1) ===")
  results |> hd() |> Map.get(:transcript, []) |> Enum.take(60) |> Enum.each(&IO.puts/1)
end
