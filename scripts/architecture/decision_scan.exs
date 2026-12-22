# Source leads for human review. Equal syntax does not imply equal semantics.
defmodule Architecture.DecisionScan do
  def run(paths) do
    clauses = Enum.flat_map(paths, &read/1)
    IO.puts("# #{length(paths)} files, #{length(clauses)} explicit function clauses")
    report(clauses, "definition", & &1.code)
    report(clauses, "name", & &1.name)
  end

  defp read(path) do
    ast = path |> File.read!() |> Code.string_to_quoted!(file: path)

    {_, rows} =
      Macro.prewalk(ast, [], fn
        {kind, meta, [head, body]} = node, acc
        when kind in [:def, :defp, :defmacro, :defmacrop] ->
          {call, guards} =
            case head do
              {:when, _, [call | guards]} -> {call, guards}
              call -> {call, []}
            end

          case call do
            {name, _, args} when is_atom(name) and (is_list(args) or is_nil(args)) ->
              # Keep argument patterns, guards, variable names and clause bodies.
              code = Macro.to_string({:function, [], [args || [], guards, body]})

              row = %{
                path: path,
                line: meta[:line],
                name: name,
                arity: length(args || []),
                code: code
              }

              {node, [row | acc]}

            _ ->
              {node, acc}
          end

        node, acc ->
          {node, acc}
      end)

    rows
  end

  defp report(rows, label, key) do
    rows
    |> Enum.group_by(key)
    |> Enum.filter(fn {_, group} -> length(Enum.uniq_by(group, & &1.path)) > 1 end)
    |> Enum.sort_by(fn {key, _} -> {-byte_size(to_string(key)), key} end)
    |> Enum.each(fn {key, group} ->
      size = if label == "definition", do: byte_size(key), else: key

      locations =
        group |> Enum.sort_by(&{&1.path, &1.line}) |> Enum.uniq_by(&{&1.path, &1.name, &1.arity})

      IO.puts(
        "#{label}\t#{size}\t" <>
          Enum.map_join(locations, " ", fn row ->
            "#{row.path}:#{row.line}:#{row.name}/#{row.arity}"
          end)
      )
    end)
  end
end

Architecture.DecisionScan.run(Path.wildcard("lib/**/*.ex"))
