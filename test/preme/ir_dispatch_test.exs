defmodule Preme.IRDispatchTest do
  use ExUnit.Case, async: true

  defp collect_ops(tuple, acc) when is_tuple(tuple) do
    acc =
      if tuple_size(tuple) > 0 and is_atom(elem(tuple, 0)),
        do: Map.put_new(acc, elem(tuple, 0), tuple),
        else: acc

    collect_ops(Tuple.to_list(tuple), acc)
  end

  defp collect_ops(map, acc) when is_map(map), do: collect_ops(Map.values(map), acc)
  defp collect_ops(list, acc) when is_list(list), do: Enum.reduce(list, acc, &collect_ops/2)
  defp collect_ops(_, acc), do: acc

  test "each validated action reaches VM execution" do
    store = Preme.TestCardStore.default!()

    examples =
      store.by_name
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.reduce(%{}, fn {_, card}, acc ->
        if card.supported?, do: collect_ops(card.abilities, acc), else: acc
      end)

    # Keyword expansion and legacy validator forms without a printed effect.
    examples =
      Map.merge(examples, %{
        become_renowned: {:become_renowned, :self},
        end_turn: :end_turn,
        myriad: {:myriad},
        sacrifice_by: {:sacrifice_by, :controller, :self},
        backup_resolve: {:backup_resolve, 1, :self},
        cascade: {:cascade, :controller},
        move_counter: {:move_counter, :self, :self, "+1/+1"},
        sacrifice_by_controller: {:sacrifice_by_controller, :self}
      })

    body = %{card_def: Map.fetch!(store.by_name, "Bear Cub")}
    board = %{battlefield: [body], hand: [body], library: [body, body, body], graveyard: [body]}

    {:ok, s, _} =
      Preme.Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: :alice,
        step: :precombat_main,
        seed: 9,
        players: %{alice: board, bob: board}
      })

    s = %{s | predefined_tokens: Preme.CardStore.predefined_tokens(store)}
    [id, other] = s.zones.battlefield

    ctx = %{
      controller_id: :alice,
      source_object_id: id,
      source_entity_id: s.objects[id].entity_id,
      targets: %{0 => [{:object, other}]},
      x_value: 1,
      choices: %{}
    }

    for tag <- tags(parse("ir/validator"), :do_validate_effect, 0) do
      op = Map.fetch!(examples, tag)

      case Preme.Effects.VM.run(s, op, ctx) do
        {:ok, _, _} -> :ok
        {:awaiting_input, _, _, _, _} -> :ok
        err -> flunk("VM failed for #{inspect(op)}: #{inspect(err, limit: 8)}")
      end
    end
  end

  # Extract only dispatch heads and their guards. A use of an op in a body
  # (or a catch-all handler) is not evidence that the evaluator accepts it.
  test "validated IR has a runtime dispatch clause" do
    validator = parse("ir/validator")
    eval = parse("ir/eval")

    for {check, runtime, function, file} <- [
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

  test "every validated action shape has an explicit OptionalAction legality decision" do
    store = Preme.TestCardStore.default!()

    examples =
      store.by_name
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.reduce(%{}, fn {_, card}, acc ->
        if card.supported?, do: collect_shapes(card.abilities, acc), else: acc
      end)
      |> Map.merge(%{
        {:backup_resolve, 3} => {:backup_resolve, 1, :self},
        {:become_renowned, 2} => {:become_renowned, :self},
        {:cascade, 2} => {:cascade, :self},
        {:end_turn, :atom} => :end_turn,
        {:mobilize, 2} => {:mobilize, 1},
        {:move_counter, 4} => {:move_counter, :self, {:slot, :t1}, "+1/+1"},
        {:myriad, 1} => {:myriad},
        {:sacrifice_by, 3} => {:sacrifice_by, :controller, :self},
        {:sacrifice_by_controller, 2} => {:sacrifice_by_controller, :self}
      })

    body = %{card_def: Map.fetch!(store.by_name, "Bear Cub")}
    board = %{battlefield: [body], hand: [body], library: [body, body, body], graveyard: [body]}

    {:ok, s, _} =
      Preme.Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: :alice,
        step: :precombat_main,
        seed: 9,
        players: %{alice: board, bob: board}
      })

    [id, other] = s.zones.battlefield

    ctx = %{
      controller_id: :alice,
      source_object_id: id,
      source_entity_id: s.objects[id].entity_id,
      targets: %{t1: [{:object, other}]},
      x_value: 1,
      choices: %{}
    }

    for key <- shapes(parse("ir/validator"), :do_validate_effect, 0) do
      op = Map.fetch!(examples, key)

      result =
        Preme.Effects.OptionalAction.may_option_legal?(
          s,
          :alice,
          op,
          {false, :controller},
          ctx,
          %{}
        )

      assert is_boolean(result),
             "expected boolean legality for #{inspect(key)}: #{inspect(result)}"
    end

    # An unclassified shape must raise rather than silently returning true.
    assert_raise ArgumentError, ~r/unclassified effect shape/, fn ->
      Preme.Effects.OptionalAction.may_option_legal?(
        s,
        :alice,
        {:future_unclassified_op, :controller},
        {false, :controller},
        ctx,
        %{}
      )
    end
  end

  defp collect_shapes(:end_turn, acc), do: Map.put_new(acc, {:end_turn, :atom}, :end_turn)

  defp collect_shapes(tuple, acc) when is_tuple(tuple) do
    acc =
      if tuple_size(tuple) >= 1 and is_atom(elem(tuple, 0)),
        do: Map.put_new(acc, {elem(tuple, 0), tuple_size(tuple)}, tuple),
        else: acc

    collect_shapes(Tuple.to_list(tuple), acc)
  end

  defp collect_shapes(map, acc) when is_map(map), do: collect_shapes(Map.values(map), acc)
  defp collect_shapes(list, acc) when is_list(list), do: Enum.reduce(list, acc, &collect_shapes/2)
  defp collect_shapes(_, acc), do: acc

  defp shapes(ast, function, index) do
    {_, attrs} =
      Macro.prewalk(ast, %{}, fn
        {:@, _, [{name, _, [values]}]} = node, acc when is_list(values) ->
          {node, Map.put(acc, name, values)}

        node, acc ->
          {node, acc}
      end)

    {_, found} =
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
              entries = extract_shapes(arg, guard, attrs)
              {node, MapSet.union(acc, MapSet.new(entries))}

            _ ->
              {node, acc}
          end

        node, acc ->
          {node, acc}
      end)

    found
  end

  defp extract_shapes({:=, _, [a, _]}, guard, attrs), do: extract_shapes(a, guard, attrs)
  defp extract_shapes(atom, _, _) when is_atom(atom), do: [{atom, :atom}]

  defp extract_shapes({:{}, _, [tag | rest]}, guard, attrs) do
    arity = 1 + length(rest)
    Enum.map(extract(tag, guard, attrs), &{&1, arity})
  end

  defp extract_shapes({tag, _}, guard, attrs),
    do: Enum.map(extract(tag, guard, attrs), &{&1, 2})

  defp extract_shapes(_, _, _), do: []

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
        {:==, _, [{^var, _, _}, value]} = node, acc when is_atom(value) ->
          {node, [value | acc]}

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
