defmodule Preme.Combat.Offer do
  @moduledoc """
  Serializable public constraint set and completion queries for combat declarations
  (CR 508.1, CR 509.1).

  Built by `Preme.Prompt.Choices.describe/3` for `:declare_attackers` and
  `:declare_blockers` prompts so external drivers can inspect per-creature choices without
  enumerating all global declarations up front. `legal_next_assignments/3` and
  `repair_partial_plan/2` are also re-exported on `Preme.Combat`.

  ## Conventions

    * Attack offers (`mode: :attack`) map each candidate attacker to its legal tagged
      targets (`{:player, pid}` or `{:object, planeswalker_id}`) alongside required
      attackers and `cant_attack_alone` restrictions.
    * Block offers (`mode: :block`) map each candidate blocker to its legal attackers,
      per-blocker block caps, per-attacker minimum/maximum blocker counts, mandatory block
      weights, and `cant_block_alone` restrictions.
    * Multi-block assignments are canonical non-empty lists in ascending attacker-ID order.
    * In partial prefixes passed to `legal_next_assignments/3`, `:skip` represents a
      creature explicitly left out; final submitted or repaired plans omit skipped keys.
  """

  alias Preme.Combat.{Attacks, AttackDeclaration, Blocks, BlockRequirements, Company}

  @doc """
  Builds a serializable combat-assignment offer for `pid` from `state` and layer
  `snapshot`.

  Supports `:declare_attackers` (producing `mode: :attack` via `Preme.Combat.Attacks`) and
  `:declare_blockers` (producing `mode: :block` via `Preme.Combat.Blocks`).
  """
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

  @doc """
  Returns every per-candidate choice for `id` that extends `partial` into at least one
  complete, rule-legal declaration under offer `o`.

  `partial` maps previously chosen candidate IDs to legal per-candidate choices (using
  `:skip` for explicitly unassigned creatures and attacker-ordered lists for blockers).
  Returns `[]` if `id` is not an unassigned candidate or if `partial` contains an invalid
  assignment.
  """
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

  @doc """
  Searches for a complete, rule-legal declaration under offer `o`, trying each candidate's
  value from `plan` first whenever that value is a legal choice for the candidate.

  Returns a submission-ready assignment map (with `:skip` entries omitted), or `nil` if no
  legal completion exists.
  """
  def repair_partial_plan(o, plan), do: complete(o, o.candidates, %{}, plan)

  defp valid_prefix?(o, plan),
    do: Enum.all?(plan, fn {k, v} -> k in o.candidates and v in choices(o, k) end)

  defp normalize(plan), do: Map.reject(plan, fn {_, v} -> v == :skip end)
  defp put(plan, _, :skip), do: plan
  defp put(plan, id, v), do: Map.put(plan, id, v)

  # Backtracking checks full declaration legality at leaves; preferred values are ordered
  # first so repair_partial_plan/2 stays as close as possible to the caller's plan.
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

  # In Erlang term order, integers sort before :infinity, so min/2 caps unlimited blockers
  # at length(targets). subsets/2 preserves targets' ascending attacker-ID order.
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
