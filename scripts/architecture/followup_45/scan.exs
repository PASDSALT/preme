# Scan explicit compiled templates. This does not simulate games or expand
# keywords into runtime abilities. Each match needs a separate reproduction.
defmodule Preme.Review.Scan45 do
  def walk(x) when is_tuple(x), do: [x | walk(Tuple.to_list(x))]
  def walk(x) when is_list(x), do: Enum.flat_map(x, &walk/1)
  def walk(x) when is_map(x), do: [x | walk(Map.values(x))]
  def walk(_), do: []

  def labels(%{kind: :activated, cost: cost, effect: effect} = a) do
    ops = walk(effect)

    if Preme.Characteristics.mana_ability?(a) do
      cond do
        :tap in cost and Enum.any?(ops, &match?({:untap, _}, &1)) ->
          [:untap]

        Enum.any?(cost, &match?({:remove_counters, _, _, _}, &1)) and
            Enum.any?(ops, &match?({:modify_counters, :add, _, _, _}, &1)) ->
          [:counter]

        true ->
          []
      end
    else
      []
    end
  end

  def labels(%{event: :dies, trigger_condition: c}) when not is_nil(c), do: [:death]
  def labels(%{event: :last_time_counter_removed}), do: [:last]

  def labels({:any_of, events}) when is_list(events),
    do: if(:dies in events and :leaves_battlefield in events, do: [:overlap], else: [])

  def labels({:may, :each_opponent, op}),
    do:
      if(Enum.any?(walk(op), &match?({:sacrifice_by, :controller, _}, &1)), do: [:may], else: [])

  def labels({kind, name, _, _})
      when kind in [:let, :let_int, :let_objects] and
             name in [nil, :__tracked__, :"$let_stack", :"$illegal_vars", :"$moved_objects"],
      do: [:names]

  def labels(_), do: []
end

alias Preme.Review.Scan45, as: Scan
lib = Preme.Templates.load!()
{:ok, pool} = Preme.CardPool.load(:vintage)
{:ok, ids} = Preme.CardPool.foundations_oracle_ids()

hits =
  for raw <- pool.cards,
      row = Preme.Templates.PoolCoverage.analyze_card(raw, lib, ids, true),
      row.compiles? do
    tags =
      row.abilities
      |> Enum.flat_map(&Scan.walk(&1.compiled))
      |> Enum.flat_map(&Scan.labels/1)
      |> Enum.uniq()

    if tags != [], do: IO.inspect({row.name, tags})
    tags
  end

IO.inspect({length(hits), Enum.frequencies(List.flatten(hits))})
