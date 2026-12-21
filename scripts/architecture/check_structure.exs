Code.require_file("structure.exs", __DIR__)
Code.require_file("boundaries.exs", __DIR__)
alias Architecture.{Boundaries, Structure}
graph = Structure.graph()
rules = Structure.rules()

errors =
  Boundaries.edges(graph, rules) ++
    Enum.flat_map(Map.keys(graph), fn path ->
      Boundaries.source(path, Code.string_to_quoted!(File.read!(path), file: path))
    end)

if errors != [] do
  IO.puts(:stderr, Enum.join(Enum.sort(errors), "\n"))
  System.halt(1)
end

IO.puts(
  "Checked #{MapSet.size(rules)} isolated rules and private representation access across #{map_size(graph)} files"
)
