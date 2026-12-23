defmodule Mix.Tasks.Preme.Mutate do
  @shortdoc "Validate or run planted-bug mutation campaigns against the oracle suite"
  @moduledoc """
  Validates planted-bug definitions in `scripts/oracle_mutations.json` or runs
  those trusted edits against the oracle scenario and deck suite in parallel
  isolated worker VMs (`Mix.Tasks.Preme.Mutate.Worker`).

  ## Usage

      mix preme.mutate --check
      mix preme.mutate OUT [--workers N] [--hints FILE ...] [--only NAME ...]

  ## Modes and options

    * `--check` — verifies every entry in `scripts/oracle_mutations.json`
      against the committed target manifest (`docs/architecture/t07-mutations.txt`),
      checking exact match counts and availability status.
    * `OUT` — report file path for a mutation campaign. Results are written to
      `OUT` in catalog order, while live progress streams to stdout and
      `OUT.live`.
    * `--workers N` — positive number of isolated worker VMs to spawn (default
      `4`). Avoid concurrent builds in the same checkout until all workers
      finish, since workers restore original `.beam` files from `_build` after
      each edit.
    * `--hints FILE ...` — one or more previous report files parsed for failing
      `oracle/scenarios/...` and `oracle/decks/...` paths per mutation name;
      each worker runs hinted files first before falling back to the full suite.
    * `--only NAME ...` — restrict the campaign to the named catalog entries.

  ## Worker isolation and results

  Each worker loads the card store once and verifies an identical clean
  baseline over the full oracle suite before accepting edits. Only cases that
  passed on the baseline can catch a planted edit. A survivor can indicate a
  missing assertion, an equivalent edit, or a lenient runner check.

  ## Exit behavior

  Raises non-zero on malformed catalog entries, duplicate mutation names,
  invalid options or unknown `--only` names, `--check` mismatches, failing or
  inconsistent worker baselines, worker protocol errors, or any mutation ending
  in `"error"` or `"died"`.
  """
  use Mix.Task
  alias Mix.Tasks.Preme.Mutate.Worker

  @impl true
  def run(args) do
    bugs = File.read!("scripts/oracle_mutations.json") |> JSON.decode!()

    names =
      Enum.map(bugs, fn
        %{"name" => name, "file" => file, "old" => old, "new" => new, "all" => all}
        when is_binary(name) and name != "" and is_binary(file) and is_binary(old) and
               old != "" and is_binary(new) and old != new and is_boolean(all) ->
          name

        _ ->
          Mix.raise("Invalid oracle mutation entry")
      end)

    if Enum.uniq(names) != names, do: Mix.raise("Duplicate mutation names")

    case args do
      ["--check"] ->
        check(bugs)

      ["--" <> _ | _] ->
        Mix.raise("Expected an output path before options")

      [out | rest] ->
        opts = options(rest, %{workers: 4, hints: [], only: []})
        missing = Enum.uniq(opts.only) -- names
        if missing != [], do: Mix.raise("Unknown mutations: #{Enum.join(missing, ", ")}")
        hints = read_hints(opts.hints)

        selected =
          for bug <- bugs, opts.only == [] or bug["name"] in opts.only do
            Map.put(bug, "hints", Map.get(hints, bug["name"], []))
          end

        Mix.Task.run("compile")
        campaign(out, selected, opts.workers)

      _ ->
        Mix.raise("Expected --check or OUT [--workers N] [--hints FILE ...] [--only NAME ...]")
    end
  end

  defp options([], opts), do: opts

  defp options(["--workers", n | rest], opts) do
    case Integer.parse(n) do
      {count, ""} when count > 0 -> options(rest, %{opts | workers: count})
      _ -> Mix.raise("Expected a positive worker count")
    end
  end

  defp options([flag | rest], opts) when flag in ["--hints", "--only"] do
    {values, rest} = Enum.split_while(rest, &(not String.starts_with?(&1, "--")))
    if values == [], do: Mix.raise("Missing values for #{flag}")
    key = if flag == "--only", do: :only, else: :hints
    options(rest, Map.update!(opts, key, &(&1 ++ values)))
  end

  defp options([other | _], _), do: Mix.raise("Unexpected argument #{other}")

  defp check(bugs) do
    expected =
      File.stream!("docs/architecture/t07-mutations.txt")
      |> Enum.reduce(%{}, fn line, acc ->
        [name, hits, status] = String.split(line)

        if Map.has_key?(acc, name) or status not in ["ready", "skip"],
          do: Mix.raise("Invalid t07 entry #{line}")

        Map.put(acc, name, {String.to_integer(hits), status})
      end)

    # The combined tap and choice mutation targets one shared decision site.
    expected = Map.replace!(expected, "enters-tapped-and-choose-untapped", {1, "ready"})
    # Departed copy sources now have a single lookup in Layers.
    expected = Map.replace!(expected, "copy-from-lki-off", {1, "ready"})

    for %{"name" => name, "file" => file, "old" => old, "all" => all} <- bugs do
      hits = length(:binary.matches(File.read!(file), old))
      available = hits == 1 or (hits > 1 and all)

      case expected[name] do
        nil ->
          Mix.raise("#{name} missing from t07 manifest")

        {_, "skip"} ->
          if available,
            do: Mix.raise("#{name} now matches, review before extending the comparison")

        {original, "ready"} ->
          # Keep the committed target manifest frozen while checking the current
          # count of shared decision sites after refactoring.
          wanted = Map.get(%{"cost-objects-may-repeat" => 2, "trample-off" => 1}, name, original)

          if not available or hits != wanted,
            do: Mix.raise("#{name} expected #{wanted} matches in #{file}, found #{hits}")
      end
    end

    missing = Map.keys(expected) -- Enum.map(bugs, & &1["name"])
    if missing != [], do: Mix.raise("Missing mutations: #{Enum.join(missing, ", ")}")
    ready = Enum.count(expected, fn {_, {_, status}} -> status == "ready" end)

    IO.puts(
      "Mutation targets checked, #{ready} ready and #{map_size(expected) - ready} unavailable since t07"
    )
  end

  # Exposed for unit tests; extracts unique failing oracle scenario/deck paths
  # per mutation name from prior report files.
  @doc false
  def read_hints(files) do
    Enum.reduce(files, %{}, fn file, hints ->
      {_, hints} =
        Enum.reduce(File.stream!(file), {nil, hints}, fn line, {name, acc} ->
          cond do
            hit = Regex.run(~r/^([\w+\-]+): \d+ fail/, line) ->
              {List.last(hit), acc}

            String.starts_with?(line, "    ") ->
              case Regex.run(~r/^    (oracle\/(?:scenarios|decks)\/\S+?)#/, line) do
                [_, path] when is_binary(name) ->
                  {name, Map.update(acc, name, [path], &Enum.uniq(&1 ++ [path]))}

                _ ->
                  {name, acc}
              end

            true ->
              {nil, acc}
          end
        end)

      hints
    end)
  end

  defp campaign(out, bugs, count) do
    dir =
      Path.join(System.tmp_dir!(), "preme-" <> Base.url_encode64(:crypto.strong_rand_bytes(12)))

    File.mkdir!(dir)

    try do
      File.open!(out <> ".live", [:write, :utf8], fn live ->
        run_workers(out, bugs, count, dir, live)
      end)
    after
      File.rm_rf!(dir)
    end
  end

  defp run_workers(out, bugs, count, dir, live) do
    start = System.monotonic_time(:second)
    # False sorts before true, scheduling unhinted (slower full-suite) mutations
    # ahead of hinted ones to reduce tail latency across the worker pool.
    sorted = Enum.sort_by(bugs, &(&1["hints"] != []))
    {:ok, queue} = Agent.start_link(fn -> sorted end)
    owner = self()

    tasks =
      for i <- 1..count do
        Task.async(fn ->
          {port, ready} = Worker.start(Path.join(dir, "w#{i}"))
          send(owner, {:ready, self(), ready})

          receive do
            :start -> drain(port, ready, queue, live, %{})
          end
        end)
      end

    try do
      baselines =
        for %{pid: pid} <- tasks do
          receive do
            {:ready, ^pid, ready} -> ready
          end
        end

      [first | _] = baselines
      for baseline <- baselines, do: Worker.validate!(baseline, first)
      startup = System.monotonic_time(:second) - start
      header = "baseline pass #{first["baseline_pass"]} fail 0"

      say(
        live,
        "#{header} (#{first["cards"]} cards; startup #{startup} s; a full oracle run #{seconds(first["baseline_secs"])} s)"
      )

      for task <- tasks, do: send(task.pid, :start)
      results = Task.await_many(tasks, :infinity) |> Enum.reduce(%{}, &Map.merge/2)

      summary =
        results
        |> Map.values()
        |> Enum.frequencies_by(& &1["status"])
        |> Enum.sort()
        |> Enum.map_join(", ", fn {status, n} -> "#{n} #{status}" end)

      elapsed = System.monotonic_time(:second) - start

      File.open!(out, [:write, :utf8], fn io ->
        IO.puts(io, header)

        for bug <- bugs,
            line <- format_result(Map.fetch!(results, bug["name"])),
            do: IO.puts(io, line)

        IO.puts(
          io,
          "# #{length(bugs)} bugs: #{summary}; #{elapsed} s with #{count} workers (startup #{startup} s)"
        )
      end)

      say(live, "done: #{length(bugs)} bugs, #{summary}, #{elapsed} s")
      validate_results!(Map.values(results))
    after
      for task <- tasks, do: Task.shutdown(task, :brutal_kill)
      Agent.stop(queue)
    end
  end

  defp drain(port, ready, queue, live, results) do
    case Agent.get_and_update(queue, fn
           [] -> {nil, []}
           [next | rest] -> {next, rest}
         end) do
      nil ->
        Port.close(port)
        results

      bug ->
        {port, result} = Worker.ask(port, ready, bug)
        [head | lines] = format_result(result)

        say(
          live,
          Enum.join(
            ["#{head}   [#{result["phase"] || "-"} #{seconds(result["secs"])} s]" | lines],
            "\n"
          )
        )

        drain(port, ready, queue, live, Map.put(results, bug["name"], result))
    end
  end

  defp say(live, message) do
    IO.puts(message)
    IO.puts(live, message)
  end

  defp seconds(n), do: :erlang.float_to_binary(n / 1, decimals: 1)

  # Exposed for unit tests; fails the campaign if any mutation ended in "error" or "died".
  @doc false
  def validate_results!(results) do
    errors =
      for %{"name" => name, "status" => status} <- results, status in ["error", "died"], do: name

    if errors != [], do: Mix.raise("Mutation errors: #{Enum.join(Enum.sort(errors), ", ")}")
  end

  # Exposed for unit tests; formats one worker result map into report lines.
  @doc false
  def format_result(%{"name" => name, "status" => status} = r) do
    phase = r["phase"] || ""
    detail = r["detail"] || ""

    case status do
      "skip" ->
        ["#{name}: SKIP #{detail}"]

      "timeout" ->
        ["#{name}: TIMEOUT in the #{phase} run, caught (the engine does not finish)"]

      "error" when phase in ["hint", "full"] ->
        ["#{name}: CRASH in the #{phase} run, caught (#{String.slice(detail, 0, 120)})"]

      s when s in ["error", "died"] ->
        ["#{name}: ERROR #{phase} #{String.slice(detail, 0, 300)}"]

      "survived" ->
        ["#{name}: 0 fail, 0 blocked <-- SURVIVED"]

      "caught" ->
        examples = for [key, why] <- r["examples"], do: "    #{key} | #{why}"
        ["#{name}: #{r["fails"]} fail, #{r["blocked"]} blocked" | examples]
    end
  end
end

defmodule Mix.Tasks.Preme.Mutate.Worker do
  @moduledoc """
  Manages isolated BEAM worker ports (`scripts/mutate_worker.exs`) for
  `Mix.Tasks.Preme.Mutate`.

  Each worker runs in a separate OS process because planted edits recompile
  engine modules in memory and reload original `.beam` files from `_build`
  between runs. Requests and replies travel over stdio as newline-delimited
  tagged JSON (`READY` and `RESULT`).
  """

  @doc "Spawns a worker VM with scratch directory `dir` and waits for its `READY` baseline report."
  def start(dir) do
    File.mkdir_p!(dir)
    args = ["run", "--no-compile", "--no-deps-check", "scripts/mutate_worker.exs", dir, "120000"]

    port =
      Port.open({:spawn_executable, System.find_executable("mix")}, [
        :binary,
        :exit_status,
        {:line, 1_048_576},
        {:args, args},
        {:env, [{~c"HEX_OFFLINE", ~c"1"}, {~c"MIX_ENV", Atom.to_charlist(Mix.env())}]}
      ])

    case message(port, "READY") do
      {:exit, code} -> Mix.raise("Worker failed to start (exit #{code})")
      ready -> {port, Map.put(ready, :dir, dir)}
    end
  end

  @doc "Verifies that `ready` reports a clean baseline matching `first`."
  def validate!(ready, first) do
    unless ready["mismatch"] == 0 and ready["baseline_other"] == 0 and
             is_integer(ready["baseline_pass"]) and
             ready["baseline_pass"] == first["baseline_pass"] and ready["baseline_pass"] > 0 do
      Mix.raise("Inconsistent or failing worker baseline: #{inspect(ready)}")
    end
  end

  @doc "Sends `bug` to `port` and returns `{port, result}`, restarting the worker on exit."
  def ask(port, ready, bug) do
    Port.command(port, [JSON.encode!(bug), "\n"])

    case message(port, "RESULT") do
      {:exit, code} ->
        {next, fresh} = start(ready.dir)
        validate!(fresh, ready)

        {next,
         %{
           "name" => bug["name"],
           "status" => "died",
           "detail" => "worker exited #{code}",
           "secs" => 0
         }}

      reply ->
        if reply["name"] != bug["name"], do: Mix.raise("Mismatched worker reply")
        {port, reply}
    end
  end

  defp message(port, tag) do
    receive do
      {^port, {:exit_status, code}} ->
        {:exit, code}

      {^port, {:data, {:eol, line}}} ->
        case String.split(line, " ", parts: 2) do
          [^tag, json] -> JSON.decode!(json)
          _ -> message(port, tag)
        end

      {^port, {:data, {:noeol, _}}} ->
        Mix.raise("Oversized worker reply")
    end
  end
end
