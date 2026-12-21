defmodule Architecture.Metrics do
  @moduledoc "Descriptive measurements only. Each file is inspected without loading the application."

  def source(text) do
    ast = Code.string_to_quoted!(text)
    initial = %{modules: 0, defs: MapSet.new(), specs: MapSet.new(), clauses: 0, branches: 0}
    {_, {_, facts}} = Macro.traverse(ast, {[], initial}, &enter/2, &leave/2)

    %{
      lines: length(:binary.matches(text, "\n")),
      modules: facts.modules,
      public: MapSet.size(facts.defs),
      specified: MapSet.intersection(facts.defs, facts.specs) |> MapSet.size(),
      clauses: facts.clauses,
      branches: facts.branches
    }
  end

  defp enter({:defmodule, _, [name, _]} = node, {scope, facts}) do
    {node, {[Macro.to_string(name) | scope], %{facts | modules: facts.modules + 1}}}
  end

  defp enter({kind, _, [head | _]} = node, {scope, facts})
       when kind in [:def, :defp, :defdelegate] do
    facts = if kind == :defp, do: facts, else: add(facts, :defs, scope, head)
    {node, {scope, %{facts | clauses: facts.clauses + 1}}}
  end

  defp enter({:@, _, [{:spec, _, [spec]}]} = node, {scope, facts}),
    do: {node, {scope, add(facts, :specs, scope, spec)}}

  defp enter({kind, _, args} = node, {scope, facts})
       when kind in [:if, :unless, :case, :cond, :with, :receive, :try] and is_list(args),
       do: {node, {scope, %{facts | branches: facts.branches + 1}}}

  defp enter(node, state), do: {node, state}
  defp leave({:defmodule, _, _} = node, {[_ | scope], facts}), do: {node, {scope, facts}}
  defp leave(node, state), do: {node, state}

  defp add(facts, key, scope, {kind, _, [head | _]}) when kind in [:when, :"::"],
    do: add(facts, key, scope, head)

  defp add(facts, key, scope, {name, _, args})
       when is_atom(name) and (is_list(args) or is_nil(args)),
       do: Map.update!(facts, key, &MapSet.put(&1, {scope, name, length(args || [])}))

  defp add(facts, _, _, _), do: facts

  def history(log, graph) do
    commits =
      for chunk <- String.split(log, "@", trim: true) do
        [rev | paths] = String.split(chunk, "\n", trim: true)
        {rev, Enum.filter(paths, &Map.has_key?(graph, &1)) |> Enum.uniq() |> Enum.sort()}
      end

    touches = commits |> Enum.flat_map(&elem(&1, 1)) |> Enum.frequencies()

    pairs =
      for {_, files} <- commits,
          a <- files,
          b <- files,
          a < b,
          not linked?(graph, a, b),
          not linked?(graph, b, a),
          do: {a, b}

    repeated =
      Enum.frequencies(pairs)
      |> Enum.filter(fn {_, count} -> count >= 3 end)
      |> Enum.sort_by(fn {pair, n} -> {-n, pair} end)

    %{
      touches: touches,
      pairs: repeated,
      commits: Enum.map(commits, &elem(&1, 0)),
      widths: Enum.map(commits, fn {_, paths} -> length(paths) end)
    }
  end

  defp linked?(graph, a, b), do: List.keymember?(graph[a], b, 0)
end
