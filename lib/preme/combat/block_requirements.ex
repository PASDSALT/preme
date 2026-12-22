defmodule Preme.Combat.BlockRequirements do
  @moduledoc """
  CR 509.1c. Can a different allocation satisfy more blocking requirements?
  The caller supplies pairwise eligibility and capacities. When a blocker
  cannot block alone, include zero-weight attackers as potential partners.
  Each attacker needs one or two
  distinct blockers. Extra blockers earn no additional weight.
  """
  @doc "CR 702.111b. If blocked, how many distinct blockers are required?"
  @spec minimum(Enumerable.t()) :: 1 | 2
  def minimum(keywords), do: if(:menace in keywords, do: 2, else: 1)

  @spec valid_count?(Enumerable.t(), non_neg_integer()) :: boolean()
  def valid_count?(keywords, count), do: count == 0 or count >= minimum(keywords)

  @type requirement :: %{
          optional(:max_one?) => boolean(),
          aid: integer(),
          weight: non_neg_integer(),
          min_needed: 1 | 2,
          eligible: MapSet.t(integer())
        }
  @type capacities :: %{optional(integer()) => non_neg_integer() | :infinity}

  @type counts :: %{optional(integer()) => non_neg_integer()}
  @spec satisfied?([requirement()], capacities(), counts(), MapSet.t(integer())) :: boolean()
  @spec satisfied?([requirement()], capacities(), counts()) :: boolean()
  def satisfied?(groups, capacities, counts, restricted \\ MapSet.new()) do
    feasible = Enum.reject(groups, &(&1.min_needed == 2 and Map.get(&1, :max_one?, false)))
    requirements = Enum.filter(feasible, &(&1.weight > 0))
    company = if MapSet.size(restricted) == 0, do: :free, else: {:initial, restricted, feasible}

    score =
      for r <- requirements, Map.get(counts, r.aid, 0) >= r.min_needed, reduce: 0 do
        total -> total + r.weight
      end

    ceiling = Enum.sum_by(requirements, & &1.weight)

    score == ceiling or
      not beats?(
        Enum.sort_by(requirements, &{-&1.weight, MapSet.size(&1.eligible), &1.aid}),
        capacities,
        score,
        ceiling,
        company
      )
  end

  # Stop at the first better declaration. The remaining total bounds
  # every branch, including those that skip the current attacker.
  defp beats?(_, caps, score, _, company) when score < 0, do: can_finish?(company, caps)
  defp beats?(_, _, score, ceiling, _) when score >= ceiling, do: false

  defp beats?([req | rest], caps, score, ceiling, company) do
    remaining = ceiling - req.weight
    eligible = for {id, cap} <- caps, cap != 0 and id in req.eligible, do: id

    # Until a second blocker joins, even otherwise equivalent blockers
    # can differ in their ability to join a non-required block.
    choices =
      if company != :free and req.min_needed == 1,
        do: Enum.map(eligible, &[&1]),
        else: distinct_blocker_choices(eligible, req.min_needed, rest, caps)

    Enum.any?(choices, fn chosen ->
      next = include_blockers(company, chosen, req.aid)
      beats?(rest, decrement_blocker_caps(caps, chosen), score - req.weight, remaining, next)
    end) or beats?(rest, caps, score, remaining, company)
  end

  defp include_blockers({:initial, restricted, groups}, [id], aid) do
    if id in restricted, do: {:alone, id, [aid], groups}, else: :free
  end

  defp include_blockers({:alone, id, blocked, groups}, [id], aid),
    do: {:alone, id, [aid | blocked], groups}

  defp include_blockers(_, _, _), do: :free

  defp can_finish?(:free, _), do: true

  defp can_finish?({:alone, id, blocked, groups}, caps) do
    # A legal extension either joins an existing block or opens another.
    # Menace may require the original blocker to spend a remaining slot.
    Enum.any?(groups, fn group ->
      others = Enum.count(group.eligible, &(&1 != id and caps[&1] != 0))

      cond do
        others == 0 -> false
        group.aid in blocked -> not Map.get(group, :max_one?, false)
        others >= group.min_needed -> true
        true -> id in group.eligible and caps[id] != 0
      end
    end)
  end

  defp decrement_blocker_caps(avail_caps, chosen) do
    Enum.reduce(chosen, avail_caps, fn bid, acc ->
      Map.update!(acc, bid, &decrement_cap/1)
    end)
  end

  defp decrement_cap(:infinity), do: :infinity
  defp decrement_cap(c), do: c - 1

  defp distinct_blocker_choices(elig_list, 1, rest, avail_caps) do
    elig_list
    |> Enum.uniq_by(&blocker_signature(&1, rest, avail_caps))
    |> Enum.map(&[&1])
  end

  defp distinct_blocker_choices(elig_list, 2, rest, avail_caps) do
    # Group blockers by signature; keep at most 2 per signature (enough to form any pair).
    grouped =
      elig_list
      |> Enum.group_by(&blocker_signature(&1, rest, avail_caps))
      |> Enum.flat_map(fn {_sig, bids} -> Enum.take(bids, 2) end)

    for {b1, i} <- Enum.with_index(grouped),
        {b2, j} <- Enum.with_index(grouped),
        i < j do
      sig1 = blocker_signature(b1, rest, avail_caps)
      sig2 = blocker_signature(b2, rest, avail_caps)
      key = if sig1 <= sig2, do: {sig1, sig2}, else: {sig2, sig1}
      {key, [b1, b2]}
    end
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  defp blocker_signature(bid, rest, avail_caps) do
    {Map.get(avail_caps, bid), Enum.map(rest, &MapSet.member?(&1.eligible, bid))}
  end
end
