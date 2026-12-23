defmodule Preme.PromptDispatchTest do
  use ExUnit.Case, async: true

  test "unreviewed prompts, actions and event names fail at dispatch" do
    assert_raise ArgumentError, fn ->
      Preme.Prompt.check_departure!(Preme.Effects.VM, :handle_unknown)
    end

    assert_raise KeyError, fn -> Preme.Projection.Descriptions.describe_may_action(:unknown) end
    assert_raise KeyError, fn -> Preme.Projection.Descriptions.normalize_event_kind(:unknown) end
  end

  # Nonstandard answer payloads use the kind-specific driver.
  @custom ~w(assign_combat_damage choose_card_name choose_creature_type choose_keep_per_type choose_new_targets choose_prevention_split divide_among_targets pay_mana remove_counters retarget_stack_object)a

  test "each declared prompt has a general choice shape or an explicit custom answer" do
    {:ok, types} = Code.Typespec.fetch_types(Preme.Prompt)

    {:type, {:kind, {:type, _, :union, variants}, []}} =
      Enum.find(types, fn {_, {name, _, _}} -> name == :kind end)

    kinds = MapSet.new(variants, fn {:atom, _, k} -> k end)
    path = "prompt/choices"

    shapes =
      heads(path, [:spec, :describe], fn
        {:in, _, [_, list]} when is_list(list) -> list
        {:spec, _, [kind, _]} when is_atom(kind) -> [kind]
        _ -> []
      end)

    {_, singles} =
      Macro.prewalk(ast(path), [], fn
        {:@, _, [{:one, _, [{:%{}, _, pairs}]}]} = node, _ -> {node, Keyword.keys(pairs)}
        node, acc -> {node, acc}
      end)

    partition(kinds, MapSet.union(shapes, MapSet.new(singles)), @custom, "prompt/choices.ex")
    assert MapSet.size(kinds) == 50

    policy = "playtest/policy/heuristic"

    answers =
      heads(policy, [:default_prompt_answer], fn
        {:kind, atom} when is_atom(atom) ->
          [atom]

        {:case, _, [{:kind, _, _}, [do: branches]]} ->
          for {:->, _, [[atom], _]} when is_atom(atom) <- branches, do: atom

        _ ->
          []
      end)

    # The runner handles pay_mana through its automatic payment driver.
    partition(kinds, answers, [:pay_mana], "#{policy}.ex default_prompt_answer")
  end

  defp partition(all, handled, exceptions, path) do
    explicit = MapSet.new(exceptions)

    assert MapSet.disjoint?(handled, explicit),
           "stale #{path} exceptions #{inspect(MapSet.intersection(handled, explicit))}"

    assert MapSet.union(handled, explicit) == all,
           "review #{path}: #{inspect(MapSet.symmetric_difference(all, MapSet.union(handled, explicit)))}"
  end

  defp ast(path), do: File.read!("lib/preme/#{path}.ex") |> Code.string_to_quoted!()

  defp heads(path, functions, extract) do
    {_, tags} =
      Macro.prewalk(ast(path), [], fn
        {kind, _, [head, body]} = node, acc when kind in [:def, :defp] ->
          call =
            case head do
              {:when, _, [call, _]} -> call
              _ -> head
            end

          name = elem(call, 0)

          if name in functions do
            {_, tags} =
              Macro.prewalk(
                if(name in [:describe, :default_prompt_answer], do: [head, body], else: head),
                acc,
                fn part, tags ->
                  {part, extract.(part) ++ tags}
                end
              )

            {node, tags}
          else
            {node, acc}
          end

        node, acc ->
          {node, acc}
      end)

    MapSet.new(tags)
  end
end
