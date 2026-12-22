Code.require_file("structure.exs", __DIR__)
Code.require_file("metrics.exs", __DIR__)

defmodule Architecture.Health do
  alias Architecture.{Metrics, Structure}

  @surface ~w(engine projection prompt determinize card_store ir playtest/auto playtest/attempt playtest/session playtest/reproducer)
  @leaf_support ~w(lib/preme/events.ex lib/preme/templates/clause_recorder.ex)

  def report do
    graph = Structure.graph()
    cycles = Structure.cycles(graph)
    rules = Structure.rules()
    files = Map.new(graph, fn {file, _} -> {file, Metrics.source(File.read!(file))} end)
    surface = Map.take(files, Enum.map(@surface, &"lib/preme/#{&1}.ex"))
    leaf_support = Map.take(files, @leaf_support)
    isolated = Map.take(files, MapSet.to_list(rules) -- @leaf_support)

    history =
      Metrics.history(
        git(~w(log -50 --no-merges --format=@%H --no-renames --name-only -- lib)),
        graph
      )

    edges = graph |> Map.values() |> List.flatten() |> Enum.frequencies_by(&elem(&1, 1))
    largest = Enum.sort_by(files, fn {path, m} -> {-m.lines, path} end) |> Enum.take(10)
    dirty = if git(~w(status --porcelain -- lib)) == "", do: "", else: " (local edits)"
    shallow = git(~w(rev-parse --is-shallow-repository))

    IO.puts(
      """
      # PREME architecture observations

      Library tree `#{git(~w(rev-parse HEAD:lib))}`#{dirty}. Test environment, Elixir #{System.version()}, OTP #{System.otp_release()}.
      See [measurement notes](complexity.md) for scope and interpretation. No thresholds apply.

      | Source group | Files | Modules | Lines | Public signatures with specs |
      | --- | ---: | ---: | ---: | ---: |
      #{row("Library", files)}
      #{row("Standalone rules", isolated)}
      #{row("Shared leaf support", leaf_support)}
      #{row("Selected public APIs", surface)}

      The ten largest files contain #{sum(largest, :lines)} lines.
      Xref finds #{edges.compile} compile, #{edges.export} export and #{edges.runtime} runtime edges.
      Mutually dependent groups contain #{Enum.map_join(cycles, ", ", &length/1)} files.

      ## Largest files

      | File | Lines | Clauses | Branch forms | Outgoing edges | Commits |
      | --- | ---: | ---: | ---: | ---: | ---: |
      """
      |> String.trim_trailing()
    )

    for {file, m} <- largest do
      IO.puts(
        "| `#{file}` | #{m.lines} | #{m.clauses} | #{m.branches} | #{length(graph[file])} | #{Map.get(history.touches, file, 0)} |"
      )
    end

    IO.puts(
      """

      ## Recent changes

      #{length(history.commits)} non-merge commits touching lib, newest `#{hd(history.commits)}`, oldest `#{List.last(history.commits)}`.
      Shallow history = #{shallow}. Median current files touched per commit = #{median(history.widths)}. Maximum = #{Enum.max(history.widths)}.

      | Most changed files | Commits | Branch forms | Outgoing edges |
      | --- | ---: | ---: | ---: |
      """
      |> String.trim_trailing()
    )

    for {f, n} <- history.touches |> Enum.sort_by(fn {f, n} -> {-n, f} end) |> Enum.take(10) do
      IO.puts("| `#{f}` | #{n} | #{files[f].branches} | #{length(graph[f])} |")
    end

    IO.puts("\n### Repeated changes without a direct xref edge\n")
    if history.pairs == [], do: IO.puts("No pair changed together at least three times.")
    for {{a, b}, n} <- history.pairs, do: IO.puts("* #{n} commits touching `#{a}` and `#{b}`")
    IO.puts("\n## Mutually dependent files")

    for group <- cycles do
      IO.puts("\n### #{length(group)} files\n")
      for file <- group, do: IO.puts("* `#{file}`")
    end
  end

  defp median(values) do
    sorted = Enum.sort(values)
    n = length(sorted)
    (Enum.at(sorted, div(n - 1, 2)) + Enum.at(sorted, div(n, 2))) / 2
  end

  defp git(args) do
    {s, 0} = System.cmd("git", args)
    String.trim(s)
  end

  defp row(label, files),
    do:
      "| #{label} | #{map_size(files)} | #{sum(files, :modules)} | #{sum(files, :lines)} | #{sum(files, :specified)} / #{sum(files, :public)} |"

  defp sum(files, k), do: Enum.sum_by(files, fn {_, m} -> m[k] end)
end

Architecture.Health.report()
