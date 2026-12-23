defmodule Preme.PromptDispatchTest do
  use ExUnit.Case, async: true
  alias Preme.Effects.{VM, LibraryActions}

  # Single decisions have no remaining player loop to advance when the chooser leaves.
  @resume ~w(handle_choose_attach_host handle_choose_cast_from_exile handle_choose_color_for_protection handle_choose_exile_and_plot handle_choose_objects_to_play handle_choose_opponent_for_control handle_explore_may_graveyard handle_myriad handle_new_targets handle_proliferate handle_retarget_stack_object)a

  # These answers concern the active player's cards, mana or a fixed payment.
  @keep ~w(handle_choose_exile_and_plot handle_choose_mana handle_explore_may_graveyard handle_may_pay_branch handle_may_pay_cost handle_owner_library_position handle_scry)a
  @keep_library ~w(handle_discard handle_search_library handle_separate_piles handle_surveil)a

  test "effect prompts decide both kinds of departure" do
    for {mod, path, count, owner, other} <- [
          {VM, "effects/vm", 30, @resume, @keep},
          {LibraryActions, "effects/library_actions", 9, [], @keep_library}
        ] do
      handlers =
        for {fun, 4} <- mod.__info__(:functions),
            String.starts_with?(Atom.to_string(fun), "handle_"),
            into: MapSet.new(),
            do: fun

      asked = heads(path, [:handle_player_departed], &handler/1)

      remaining =
        heads(path, [:handle_other_player_departed, :refresh_after_departure], &handler/1)

      asked =
        if mod == VM,
          do: MapSet.union(asked, heads("effects/departure", [:skip], &handler/1)),
          else: asked

      partition(
        handlers,
        asked,
        owner,
        "#{path}.ex and effects/departure.ex for the departing chooser"
      )

      partition(handlers, remaining, other, "#{path}.ex for another player's departure")
      assert MapSet.size(handlers) == count
    end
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

  defp handler(atom) when is_atom(atom) do
    if String.starts_with?(Atom.to_string(atom), "handle_") and
         atom not in [:handle_player_departed, :handle_other_player_departed],
       do: [atom],
       else: []
  end

  defp handler(_), do: []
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
