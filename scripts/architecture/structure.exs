defmodule Architecture.Structure do
  @moduledoc "Read the compiled file graph in the caller's Mix environment."

  def rules do
    {files, _} = Code.eval_file("rule_files.exs", __DIR__)
    MapSet.new(files)
  end

  def graph do
    {text, 0} = System.cmd("mix", ~w(xref graph --no-compile --format plain))
    graph = parse(text)
    missing = Path.wildcard("lib/**/*.ex") -- Map.keys(graph)

    if missing != [],
      do: raise("Incomplete xref graph, compile first. Missing #{inspect(missing)}")

    graph
  end

  def parse(text) do
    {_, graph} =
      text
      |> String.split("\n", trim: true)
      |> Enum.reduce({nil, %{}}, fn line, {src, g} ->
        case String.split(line) do
          ["lib/" <> _ = path] ->
            {path, Map.put_new(g, path, [])}

          [prefix, "lib/" <> _ = target | label]
          when prefix in ["|--", "`--"] and not is_nil(src) ->
            kind =
              case label do
                [] -> :runtime
                ["(export)"] -> :export
                ["(compile)"] -> :compile
              end

            {src, Map.update!(g, src, &[{target, kind} | &1])}

          _ ->
            raise "Unexpected xref line #{inspect(line)}"
        end
      end)

    graph
  end

  def cycles(graph) do
    g = :digraph.new()

    try do
      for file <- Map.keys(graph), do: :digraph.add_vertex(g, file)

      for {file, edges} <- graph, {target, _} <- edges do
        edge = :digraph.add_edge(g, file, target)
        if match?({:error, _}, edge), do: raise("Unknown xref target #{target}")
      end

      :digraph_utils.cyclic_strong_components(g)
      |> Enum.map(&Enum.sort/1)
      |> Enum.sort_by(&{-length(&1), &1})
    after
      :digraph.delete(g)
    end
  end
end
