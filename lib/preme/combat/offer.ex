defmodule Preme.Combat.Offer do
  @moduledoc """
  A serializable public constraint set. Enumerate completions only on
  demand. Multi-block assignments are sets represented in attacker order.
  """
  alias Preme.Combat.{Attacks, AttackDeclaration, Blocks, BlockRequirements, Company}

  def new(state, :declare_attackers, pid, snapshot) do
    opts = Attacks.prepare(state, pid, snapshot.chars, snapshot.rules).options

    Map.merge(opts, %{
      mode: :attack,
      legal_targets_by_attacker: opts.targets_by_attacker,
      cant_attack_alone: Map.get(opts, :needs_company, []),
      must_attack_same_target?: false
    })
  end

  def new(state, :declare_blockers, pid, snapshot), do: Blocks.offer(state, pid, snapshot)

  def legal_next_assignments(o, partial, id) do
    if id in o.candidates and not Map.has_key?(partial, id) and valid_prefix?(o, partial) do
      remaining = Enum.reject(o.candidates, &(&1 == id or Map.has_key?(partial, &1)))

      Enum.filter(choices(o, id), fn choice ->
        complete(o, remaining, put(normalize(partial), id, choice), %{}) != nil
      end)
    else
      []
    end
  end

  def repair_partial_plan(o, plan), do: complete(o, o.candidates, %{}, plan)

  defp valid_prefix?(o, plan),
    do: Enum.all?(plan, fn {k, v} -> k in o.candidates and v in choices(o, k) end)

  defp normalize(plan), do: Map.reject(plan, fn {_, v} -> v == :skip end)
  defp put(plan, _, :skip), do: plan
  defp put(plan, id, v), do: Map.put(plan, id, v)
  defp complete(o, [], plan, _), do: if(valid?(o, plan), do: plan)

  defp complete(o, [id | rest], plan, preferred) do
    values = choices(o, id)
    first = preferred[id]
    ordered = if first in values, do: [first | List.delete(values, first)], else: values
    Enum.find_value(ordered, fn v -> complete(o, rest, put(plan, id, v), preferred) end)
  end

  defp choices(%{mode: :attack} = o, id) do
    targets = o.legal_targets_by_attacker[id]
    if id in o.required_attackers, do: targets, else: [:skip | targets]
  end

  defp choices(o, id) do
    targets = o.legal_attackers_by_blocker[id]

    [
      :skip
      | Enum.reject(
          subsets(targets, min(length(targets), o.max_blocks_by_blocker[id])),
          &(&1 == [])
        )
    ]
  end

  defp subsets([], _), do: [[]]
  defp subsets(_, 0), do: [[]]
  defp subsets([x | xs], n), do: subsets(xs, n) ++ Enum.map(subsets(xs, n - 1), &[x | &1])

  defp valid?(%{mode: :attack} = o, plan) do
    :ok ==
      AttackDeclaration.validate(
        %{
          options: o,
          allowed: o.legal_targets_by_attacker,
          restricted: MapSet.new(o.cant_attack_alone)
        },
        plan
      )
  end

  defp valid?(o, plan) do
    counts = plan |> Map.values() |> List.flatten() |> Enum.frequencies()
    restricted = MapSet.new(o.cant_block_alone)

    Company.validate(plan, restricted, :cant_block_alone) == :ok and
      Enum.all?(counts, fn {a, n} ->
        n >= o.min_blockers_by_attacker[a] and (n == 1 or a not in o.max_one)
      end) and
      requirements?(o, counts, restricted)
  end

  defp requirements?(%{required_blocks: []}, _, _), do: true

  defp requirements?(o, counts, restricted) do
    weights = Map.new(o.required_blocks, &{&1.aid, &1.weight})

    groups =
      for a <- o.attackers do
        %{
          aid: a,
          weight: Map.get(weights, a, 0),
          min_needed: o.min_blockers_by_attacker[a],
          max_one?: a in o.max_one,
          eligible: MapSet.new(for {b, as} <- o.legal_attackers_by_blocker, a in as, do: b)
        }
      end

    BlockRequirements.satisfied?(groups, o.max_blocks_by_blocker, counts, restricted)
  end
end
