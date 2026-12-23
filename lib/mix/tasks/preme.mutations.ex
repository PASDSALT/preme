defmodule Mix.Tasks.Preme.Mutations do
  @shortdoc "Validate Vintage mutation plans or run one against its ExUnit witnesses"
  @moduledoc """
  Validates JSON mutation plans under `scripts/vintage_*.json` or executes a
  trusted plan in isolated Elixir VMs against its ExUnit witness suite.

  ## Usage

      mix preme.mutations --check-plans
      MIX_ENV=test mix preme.mutations OUT [--plan scripts/vintage_blocker_faults.json]

  ## Modes and options

    * `--check-plans` — verifies every `scripts/vintage_*.json` plan for schema
      validity, unique labels, at least one matching test file for `plan.test`,
      exactly one match per `"find"` fragment in its target source file, and
      non-identical replacements. Cannot be combined with `OUT` or `--plan`.
    * `OUT` — output directory for mutated `.exs` sources, witness `.txt`
      markers, and combined `.log` files. Runs an unmodified `"baseline"`
      witness before testing each edit in a fresh `elixir` VM under a
      180-second `timeout`.
    * `--plan FILE` — JSON mutation plan to execute (default
      `scripts/vintage_blocker_faults.json`). Individual edit entries may
      override the plan-level `"source"` path.

  ## Detection rules and exit behavior

  Only completed ExUnit suites (`COMPLETE` marker and no `ERROR` marker) that
  exit with code `2` and record an `ExUnit.AssertionError` (`ASSERTION ...`)
  count as detections; crashes, timeouts (exit `124`), skipped tests, and empty
  suites do not. Raises non-zero on invalid options, running outside
  `MIX_ENV=test`, plan validation errors, a non-passing baseline, or any edit
  not classified as `"detected ..."`.
  """
  use Mix.Task

  @impl true
  def run(args) do
    case OptionParser.parse!(args, strict: [plan: :string, check_plans: :boolean]) do
      {[check_plans: true], []} ->
        check_plans()

      {opts, [out]} ->
        if opts[:check_plans], do: Mix.raise("--check-plans takes no output directory or --plan")
        unless Mix.env() == :test, do: Mix.raise("Run with MIX_ENV=test")
        Mix.Task.run("compile")
        execute(out, read_plan(opts[:plan] || "scripts/vintage_blocker_faults.json"))

      _ ->
        Mix.raise("Expected --check-plans or OUT [--plan FILE]")
    end
  end

  # Preserve insertion order in each replacement object so reports can be
  # compared line by line. A normal map would reorder the labels.
  @doc false
  def read_plan(path) do
    {pairs, nil, ""} =
      :json.decode(File.read!(path), nil, %{
        object_start: fn _ -> [] end,
        object_push: fn key, value, acc -> [{key, value} | acc] end,
        object_finish: fn items, acc -> {Enum.reverse(items), acc} end
      })

    plan = Map.new(pairs)
    default_source = Map.fetch!(plan, "source")

    edits =
      Enum.flat_map(Map.fetch!(plan, "edits"), fn edit ->
        %{"find" => old, "replace" => replacements} = fields = Map.new(edit)
        source = File.read!(Map.get(fields, "source", default_source))

        unless is_binary(old) and old != "" and is_list(replacements) and replacements != [],
          do: Mix.raise("Expected a nonempty source fragment and named replacements")

        Enum.map(replacements, fn {label, new} ->
          unless is_binary(new) and label != "baseline" and
                   Regex.match?(~r/\A[a-z0-9_]+\z/, label),
                 do: Mix.raise("Invalid mutation #{inspect(label)}")

          {label, old, new, source}
        end)
      end)

    if edits == [], do: Mix.raise("Empty mutation plan")

    if length(Enum.uniq_by(edits, &elem(&1, 0))) != length(edits),
      do: Mix.raise("Duplicate mutation label")

    %{
      test: Map.fetch!(plan, "test"),
      edits: edits
    }
  end

  defp check_plans do
    paths = Path.wildcard("scripts/vintage_*.json")
    if paths == [], do: Mix.raise("No Vintage plans found")

    count =
      Enum.reduce(paths, 0, fn path, n ->
        plan = read_plan(path)

        unless Enum.any?(Path.wildcard(plan.test), &File.regular?/1),
          do: Mix.raise("#{path}: no tests match #{plan.test}")

        for {label, old, new, source} <- plan.edits do
          hits = length(:binary.matches(source, old))
          if hits != 1, do: Mix.raise("#{path}: #{label} matches #{hits} times")
          if old == new, do: Mix.raise("#{path}: #{label} makes no change")
        end

        n + length(plan.edits)
      end)

    IO.puts("Verified #{count} edits and test paths across #{length(paths)} plans.")
  end

  defp execute(out, plan) do
    File.mkdir_p!(out)
    baseline = witness(out, plan.test, "baseline", [])

    if baseline != "passed",
      do: Mix.raise("Invalid baseline #{baseline}, see #{out}/baseline.log")

    failures =
      for {label, old, new, source} <- plan.edits, reduce: [] do
        failed ->
          result =
            if length(:binary.matches(source, old)) == 1 do
              path = Path.join(out, label <> ".exs")

              File.write!(path, [
                "Code.put_compiler_option(:ignore_module_conflict, true)\n",
                String.replace(source, old, new)
              ])

              witness(out, plan.test, label, ["-r", path])
            else
              "stale"
            end

          IO.puts("#{label} #{result}")
          if String.starts_with?(result, "detected "), do: failed, else: [label | failed]
      end

    if failures != [], do: Mix.raise("Review #{inspect(Enum.reverse(failures))}")
  end

  defp witness(out, test, label, extra) do
    prefix = Path.join(out, label)
    report = prefix <> ".txt"
    File.write!(report, "")

    args =
      ["180", "elixir", "-pa", Path.join(Mix.Project.build_path(), "lib/*/ebin")] ++
        extra ++ ["-r", "test/test_helper.exs", "-r", test, "scripts/vintage_witness.exs"]

    {_, code} =
      System.cmd("timeout", args,
        env: [{"ERL_FLAGS", "+S 3"}, {"WITNESS_FILE", report}],
        stderr_to_stdout: true,
        into: File.stream!(prefix <> ".log")
      )

    classify(code, File.read!(report) |> String.split("\n"))
  end

  # Exposed for unit tests; requires a COMPLETE witness with no ERRORs and an
  # assertion failure (exit 2) for a mutant to count as detected.
  @doc false
  def classify(code, lines) do
    assertion = Enum.find(lines, &String.starts_with?(&1, "ASSERTION "))

    cond do
      code == 124 -> "timeout"
      "COMPLETE" not in lines or "ERROR" in lines -> "error"
      code == 2 and assertion != nil -> "detected " <> assertion
      code == 0 and assertion == nil -> "passed"
      true -> "error"
    end
  end
end
