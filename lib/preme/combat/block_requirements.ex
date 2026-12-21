defmodule Preme.Combat.BlockRequirements do
  @moduledoc """
  CR 509.1c. Can a different allocation satisfy more blocking requirements?
  The caller supplies feasible requirements, pairwise eligibility and blocker
  capacities after applying restrictions. Each attacker needs one or two
  distinct blockers. Extra blockers earn no additional weight.
  """
  @type requirement :: %{
          aid: integer(),
          weight: pos_integer(),
          min_needed: 1 | 2,
          eligible: MapSet.t(integer())
        }
  @type capacities :: %{optional(integer()) => non_neg_integer() | :infinity}

  @spec satisfied?([requirement()], capacities(), %{optional(integer()) => non_neg_integer()}) ::
          boolean()
  def satisfied?(requirements, capacities, counts) do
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
        ceiling
      )
  end

  # Stop at the first better declaration. The remaining total bounds
  # every branch, including those that skip the current attacker.
  defp beats?(_, _, score, _) when score < 0, do: true
  defp beats?(_, _, score, ceiling) when score >= ceiling, do: false

  defp beats?([req | rest], caps, score, ceiling) do
    remaining = ceiling - req.weight
    eligible = for {id, cap} <- caps, cap != 0 and id in req.eligible, do: id
    choices = distinct_blocker_choices(eligible, req.min_needed, rest, caps)

    Enum.any?(choices, fn chosen ->
      beats?(rest, decrement_blocker_caps(caps, chosen), score - req.weight, remaining)
    end) or beats?(rest, caps, score, remaining)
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
