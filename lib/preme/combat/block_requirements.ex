defmodule Preme.Combat.BlockRequirements do
  @moduledoc """
  CR 509.1c blocking-requirement maximization and CR 702.111b menace
  minimum-blocker checks, called by `Preme.Combat.Blocks` and
  `Preme.Combat.Offer`.

  Given pairwise blocker eligibility and per-blocker capacities, `satisfied?/4`
  uses branch-and-bound search with blocker-signature symmetry breaking to
  decide whether any legal alternative blocking declaration could satisfy a
  strictly higher total weight of "must be blocked" requirements. Each required
  attacker needs one or two distinct blockers (`min_needed`), and extra
  blockers beyond `min_needed` earn no additional weight. When any candidate
  blocker cannot block alone (CR 506.5), callers include zero-weight attackers
  in `groups` so the search can verify whether a solo restricted blocker has a
  legal companion block.
  """

  @doc """
  Returns the minimum number of distinct blockers required to legally block an
  attacker with `keywords` (CR 702.111b): `2` when `:menace` is present, `1`
  otherwise.
  """
  @spec minimum(Enumerable.t()) :: 1 | 2
  def minimum(keywords), do: if(:menace in keywords, do: 2, else: 1)

  @doc """
  Returns `true` if `count` blockers is a legal count for an attacker with
  `keywords`: either `0` (unblocked) or at least `minimum(keywords)`.
  """
  @spec valid_count?(Enumerable.t(), non_neg_integer()) :: boolean()
  def valid_count?(keywords, count), do: count == 0 or count >= minimum(keywords)

  @typedoc """
  Per-attacker blocking requirement input:

    * `:aid` — attacking creature object ID.
    * `:weight` — number of "must be blocked" requirements on the attacker (`0`
      for non-required attackers included only as CR 506.5 company partners).
    * `:min_needed` — minimum distinct blockers required (`1` or `2` for menace).
    * `:eligible` — `MapSet` of blocker IDs legally able to block `:aid`.
    * `:max_one?` — optional flag indicating at most one creature may block `:aid`.
  """
  @type requirement :: %{
          optional(:max_one?) => boolean(),
          aid: integer(),
          weight: non_neg_integer(),
          min_needed: 1 | 2,
          eligible: MapSet.t(integer())
        }

  @typedoc "Remaining block capacity (`non_neg_integer() | :infinity`) per candidate blocker ID."
  @type capacities :: %{optional(integer()) => non_neg_integer() | :infinity}

  @typedoc "Number of blockers assigned to each attacker ID in the candidate declaration."
  @type counts :: %{optional(integer()) => non_neg_integer()}

  @doc """
  Returns `true` if the candidate declaration represented by `counts` obeys
  CR 509.1c — that is, no legal allocation obeying `capacities`, `min_needed`,
  `max_one?`, and `restricted` ("can't block alone") satisfies strictly more
  total requirement weight than `counts`.

  Assumes `counts` has already passed pair, capacity, menace, blocker-limit,
  and solo-block validation, and that every ID in each group's `:eligible` set
  has an entry in `capacities`. Groups with both `min_needed == 2` and
  `max_one?: true` are discarded as infeasible.
  """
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

  # Branch-and-bound DFS stopping at the first declaration strictly exceeding
  # the candidate score (`score < 0` in residual form). `ceiling` bounds the
  # remaining positive weight across all branches, including skipping `req`.
  defp beats?(_, caps, score, _, company) when score < 0, do: can_finish?(company, caps)
  defp beats?(_, _, score, ceiling, _) when score >= ceiling, do: false

  defp beats?([req | rest], caps, score, ceiling, company) do
    remaining = ceiling - req.weight
    eligible = for {id, cap} <- caps, cap != 0 and id in req.eligible, do: id

    # While a solo-block restriction is still active (`company != :free`) and
    # only one blocker is chosen here, skip symmetry breaking because otherwise
    # equivalent blockers can differ in `restricted` membership or eligibility
    # for zero-weight companion attackers.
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
    # A legal companion block either joins an attacker `id` already blocked
    # (unless capped at one blocker) or opens a legal block on another attacker
    # (which for menace may require `id` to spend a remaining block slot).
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
