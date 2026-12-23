defmodule Preme.IRDispatchTest do
  use ExUnit.Case, async: true

  # Extract only dispatch heads and their guards. A use of an op in a body
  # (or a catch-all handler) is not evidence that the evaluator accepts it.
  test "validated IR has a runtime dispatch clause" do
    validator = parse("ir/validator")
    eval = parse("ir/eval")
    vm = parse("effects/vm")

    for {check, runtime, function, file} <- [
          {:do_validate_effect, vm, :step, "effects/vm"},
          {:validate_cond_expr, eval, :eval_bool_checked, "ir/eval"},
          {:validate_value_expr, eval, :eval_int_checked, "ir/eval"},
          {:validate_subject_expr, eval, :do_resolve_refs, "ir/eval"}
        ] do
      accepted = tags(validator, check, 0)
      implemented = tags(runtime, function, 1)
      missing = MapSet.difference(accepted, implemented)
      assert MapSet.size(accepted) > 10, "no usable #{check} inventory in ir/validator.ex"

      assert MapSet.size(missing) == 0,
             "add #{inspect(MapSet.to_list(missing))} to #{file}.ex #{function} (checked #{MapSet.size(accepted)})"
    end
  end

  defp parse(file), do: File.read!("lib/preme/#{file}.ex") |> Code.string_to_quoted!()

  defp tags(ast, function, index) do
    {_, attrs} =
      Macro.prewalk(ast, %{}, fn
        {:@, _, [{name, _, [values]}]} = node, acc when is_list(values) ->
          {node, Map.put(acc, name, values)}

        node, acc ->
          {node, acc}
      end)

    {_, tags} =
      Macro.prewalk(ast, MapSet.new(), fn
        {defn, _, [head, _]} = node, acc when defn in [:def, :defp] ->
          {call, guard} =
            case head do
              {:when, _, [call, guard]} -> {call, guard}
              _ -> {head, nil}
            end

          case call do
            {^function, _, args} ->
              arg = Enum.at(args, index)
              values = extract(arg, guard, attrs)
              {node, MapSet.union(acc, MapSet.new(values))}

            _ ->
              {node, acc}
          end

        node, acc ->
          {node, acc}
      end)

    tags
  end

  defp extract([{:|, _, [first, _]}], guard, attrs), do: extract(first, guard, attrs)

  defp extract({:=, _, [a, b]}, guard, attrs),
    do: extract(a, guard, attrs) ++ extract(b, guard, attrs)

  defp extract({:{}, _, [tag | _]}, guard, attrs), do: extract(tag, guard, attrs)
  defp extract({tag, _}, guard, attrs), do: extract(tag, guard, attrs)
  defp extract(tag, _, _) when is_atom(tag), do: [tag]

  defp extract({var, _, nil}, guard, attrs) do
    {_, tags} =
      Macro.prewalk(guard, [], fn
        {:in, _, [{^var, _, _}, values]} = node, acc when is_list(values) ->
          {node, values ++ acc}

        {:in, _, [{^var, _, _}, {:@, _, [{name, _, _}]}]} = node, acc ->
          {node, Map.fetch!(attrs, name) ++ acc}

        {:is_boolean, _, [{^var, _, _}]} = node, acc ->
          {node, [true, false | acc]}

        {:is_integer, _, [{^var, _, _}]} = node, acc ->
          {node, [:integer_literal | acc]}

        node, acc ->
          {node, acc}
      end)

    tags
  end

  defp extract(_, _, _), do: []
end
