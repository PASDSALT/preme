defmodule Preme.Test.ValidatorExamples do
  @moduledoc false
  import ExUnit.Assertions

  # Match executable fixtures against the validator's actual patterns and guards.
  # Expand grouped cost tags so each one needs its own payment.
  def cover!(name, examples) do
    tree = File.read!("lib/preme/ir/validator.ex") |> Code.string_to_quoted!()

    {_, clauses} =
      Macro.prewalk(tree, [], fn
        {visibility, _, [head, _]} = node, acc when visibility in [:def, :defp] ->
          {call, guard} =
            case head do
              {:when, _, [call, guard]} -> {call, guard}
              call -> {call, true}
            end

          case call do
            {^name, _, [{var, _, nil} | _]} when var in [:other, :pattern] -> {node, acc}
            {^name, _, args} -> {node, [{args, guard} | acc]}
            _ -> {node, acc}
          end

        node, acc ->
          {node, acc}
      end)

    refute clauses == []

    for {args, guard} <- clauses, tag <- tags(guard) do
      guard =
        if tag,
          do: quote(do: unquote(guard) and unquote(Macro.var(:kind, nil)) == unquote(tag)),
          else: guard

      pattern =
        Macro.prewalk(args, fn
          {v, _, nil} = var when is_atom(v) ->
            if Macro.prewalk(guard, false, fn n, found ->
                 {n, found or match?({^v, _, nil}, n)}
               end)
               |> elem(1), do: var, else: Macro.var(:_, nil)

          n ->
            n
        end)

      {matches, _} =
        Code.eval_quoted(
          quote do
            fn
              unquote(pattern) when unquote(guard) -> true
              _ -> false
            end
          end
        )

      assert Enum.any?(examples, matches),
             "Missing #{name} example for #{Macro.to_string(args)} when #{Macro.to_string(guard)}"
    end
  end

  defp tags({:and, _, [left, _]}), do: tags(left)
  defp tags({:in, _, [{:kind, _, nil}, values]}) when is_list(values), do: values
  defp tags(_), do: [nil]
end
