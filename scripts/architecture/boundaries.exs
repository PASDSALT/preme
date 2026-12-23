defmodule Architecture.Boundaries do
  @moduledoc "Protect the independent rule suite and private representations at their consumers."
  @keys [:"$let_stack", :"$illegal_vars", :"$moved_objects"]
  @drivers ~w(lib/preme/playtest/ lib/preme/oracle/ lib/preme/templates/ lib/mix/)
  @internal ~w(lib/preme/game_state.ex lib/preme/stack.ex lib/preme/effects/vm.ex lib/preme/event_pipeline.ex)
  @view_layer ~w(
    lib/preme/projection.ex
    lib/preme/projection/view.ex
    lib/preme/projection/details.ex
    lib/preme/projection/events.ex
    lib/preme/projection/facts.ex
    lib/preme/prompt/choices.ex
  )
  @view_consumers ~w(
    lib/preme/projection
    lib/preme/prompt/choices.ex
    lib/preme/determinize.ex
    lib/preme/playtest/
    lib/preme/oracle/
    lib/mix/
  )
  @template_runtime_allowlist ~w(
    lib/preme/templates/manifest_gaps.ex
    lib/preme/templates/runtime_semantics.ex
  )
  @runtime_coordinators ~w(
    lib/preme/engine.ex
    lib/preme/stack.ex
    lib/preme/stack/
    lib/preme/combat.ex
    lib/preme/combat/
    lib/preme/effects/vm.ex
    lib/preme/effects/library_actions.ex
    lib/preme/event_pipeline.ex
    lib/preme/event_pipeline/
    lib/preme/replacements.ex
    lib/preme/triggers.ex
    lib/preme/triggers/
    lib/preme/turn.ex
    lib/preme/sba.ex
    lib/preme/legal_actions.ex
    lib/preme/payment_planner.ex
    lib/preme/payment_planner/
    lib/preme/special_actions.ex
    lib/preme/playtest/
  )

  def edges(graph, rules) do
    for {file, edges} <- graph,
        {target, kind} <- edges,
        reason = edge_violation(file, target, rules),
        reason != nil do
      "#{file} -> #{target} (#{kind}) #{reason}"
    end
  end

  defp edge_violation(file, target, rules) do
    cond do
      file == "lib/preme/oracle/checks.ex" and target == "lib/preme/object_info.ex" ->
        "oracle checks must inspect the projection independently"

      file in rules and target not in rules ->
        "crosses the rule or policy boundary"

      String.starts_with?(file, "lib/preme/playtest/policy/") and target in @internal ->
        "crosses the rule or policy boundary"

      target in @view_layer and not Enum.any?(@view_consumers, &String.starts_with?(file, &1)) ->
        "reverses the one-way view boundary"

      String.starts_with?(file, "lib/preme/templates/") and
        file not in @template_runtime_allowlist and
          Enum.any?(@runtime_coordinators, &String.starts_with?(target, &1)) ->
        "crosses the compiler-to-runtime boundary"

      true ->
        nil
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

  @record_consumers ~w(lib/preme/layers.ex lib/preme/projection/view.ex lib/preme/projection/events.ex)
  defp forbidden?({:., _, [{:__aliases__, _, name}, :records]}, path, _) do
    List.last(name) == :ObjectInfo and path not in @record_consumers
  end

  @record_owners ~w(lib/preme/object_info.ex lib/preme/lki.ex lib/preme/event_pipeline.ex lib/preme/game_state.ex lib/preme/oracle/checks.ex lib/preme/stack/undo_diff.ex lib/preme/stack/mana_rollback.ex)
  defp forbidden?({:., _, [_, :lki]}, _, owner) when owner in [:omniscient, :layer_input_fields],
    do: true

  # Layer input declarations and the omniscient output key are data, not reads.
  defp forbidden?(:lki, "lib/preme/layers.ex", :layer_input_fields), do: false
  defp forbidden?(:lki, "lib/preme/projection/view.ex", :omniscient), do: false
  defp forbidden?(:lki, path, _), do: path not in @record_owners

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
