defmodule Architecture.Boundaries do
  @moduledoc "Protect the independent rule suite and private representations at their consumers."
  @keys [:"$let_stack", :"$illegal_vars", :"$moved_objects"]
  @drivers ~w(lib/preme/playtest/ lib/preme/oracle/ lib/preme/templates/ lib/mix/)
  @internal ~w(lib/preme/game_state.ex lib/preme/stack.ex lib/preme/effects/vm.ex lib/preme/event_pipeline.ex)

  def edges(graph, rules) do
    for {file, edges} <- graph,
        {target, kind} <- edges,
        (file in rules and target not in rules) or
          (String.starts_with?(file, "lib/preme/playtest/policy/") and target in @internal) do
      "#{file} -> #{target} (#{kind}) crosses the rule or policy boundary"
    end
  end

  # Match the reserved atoms, including pattern keys, dot reads and Map.get.
  # Strings in diagnostics, examples and comments are not accesses.
  def source(path, ast) do
    {_, {_, errors}} =
      Macro.traverse(
        ast,
        {[], []},
        fn node, {stack, errors} ->
          case scope(node) do
            nil ->
              {owner, line} = List.first(stack, {nil, 1})

              if forbidden?(node, path, owner) do
                {node,
                 {stack, ["#{path}:#{line} #{owner} uses private #{inspect(node)}" | errors]}}
              else
                {node, {stack, errors}}
              end

            scope ->
              {node, {[scope | stack], errors}}
          end
        end,
        fn node, {stack, errors} ->
          {node, {if(scope(node), do: tl(stack), else: stack), errors}}
        end
      )

    Enum.uniq(errors)
  end

  defp scope({kind, meta, [head | _]}) when kind in [:def, :defp, :defmacro, :defmacrop, :@],
    do: {name(head), meta[:line]}

  defp scope(_), do: nil
  defp name({:when, _, [head | _]}), do: name(head)
  defp name({name, _, _}), do: name
  defp name(_), do: nil

  # The escaper must know all reserved spellings. The evaluator reads the
  # current legality and move history. Only ExecutionContext records moves.
  defp forbidden?(key, path, owner) when key in @keys do
    case {path, owner, key} do
      {"lib/preme/ir/variables.ex", :key, _} ->
        false

      {"lib/preme/effects/bindings.ex", :illegal, :"$illegal_vars"} ->
        false

      {"lib/preme/effects/bindings.ex", :stack, :"$let_stack"} ->
        false

      {"lib/preme/effects/execution_context.ex", :record_public_zone_moves, :"$moved_objects"} ->
        false

      {"lib/preme/ir/eval.ex", :follow_effect_zone_moves, :"$moved_objects"} ->
        false

      {"lib/preme/ir/eval.ex", :illegal_target_slot?, :"$illegal_vars"} ->
        false

      _ ->
        true
    end
  end

  # The Oracle needs an independent expectation for redaction and retargeting.
  defp forbidden?(:continuation, "lib/preme/oracle/checks.ex", owner),
    do:
      owner not in [
        :forbidden_keys,
        :raw_retarget_stack_data,
        :entering_battlefield_oids_from_prompt,
        :add_prompt_authorized_names
      ]

  defp forbidden?(:continuation, "lib/preme/oracle/plain_data_check.ex", :forbidden_keys),
    do: false

  defp forbidden?(:continuation, path, _), do: String.starts_with?(path, @drivers)
  defp forbidden?(_, _, _), do: false
end
