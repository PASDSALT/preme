defmodule Preme.Combat.Blocks do
  @moduledoc """
  CR 509.1 blocker-declaration option builder, atomic validator, and constraint
  exporter, called by `Preme.Combat` (for prompt creation, departure refresh,
  and reply validation) and `Preme.Combat.Offer`.

  Prompt `options/3` surfaces live candidates, attackers, and lightweight pair
  hints, while `validate/4` enforces the complete whole-declaration contract:
  per-blocker capacity and pair evasion (`Preme.Combat.BlockPair`), CR 506.5
  solo-block bans (`Preme.Combat.Company`), single-blocker caps, CR 702.111b
  menace minimums, and CR 509.1c blocking-requirement maximization
  (`Preme.Combat.BlockRequirements`).
  """
  alias Preme.{CombatState, GameState, RuleEffects, Zones}
  alias Preme.Combat.{BlockPair, BlockRequirements, Company, Combatant}
  @typep snapshot :: %{chars: map(), rules: RuleEffects.t()}

  @doc """
  Builds the `:declare_blockers` prompt options map for defending player
  `def_pid` from a live `Characteristics.snapshot/1`.

  Always includes `:candidates` (sorted untapped legal blockers controlled by
  `def_pid`) and `:attackers` (sorted live attackers defending `def_pid`).
  Conditionally adds:

    * `:eligible_blockers` — per-attacker legal blocker lists for attackers
      with `:skulk` or `rules.cant_be_blocked_by` restrictions.
    * `:needs_company` — candidates restricted by `cant_block_alone`
      (`Preme.Combat.Company.options/2`).
    * `:compulsory_pair` — when `:needs_company` is present and exactly one
      required attacker has no single-blocker cap and at least two eligible
      blockers, a legal two-blocker assignment `%{x => [aid], y => [aid]}`.
  """
  @spec options(GameState.t(), term(), snapshot()) :: map()
  def options(state, def_pid, %{chars: chars, rules: rules}) do
    candidates = legal_blockers(state, def_pid, chars, rules)
    attackers = live_attackers(state, def_pid, chars)

    restricted =
      for aid <- attackers,
          :skulk in chars[aid].keywords or Map.has_key?(rules.cant_be_blocked_by, aid),
          into: %{} do
        {aid, Enum.filter(candidates, &BlockPair.legal?(&1, aid, chars, state, rules))}
      end

    options = %{candidates: candidates, attackers: attackers}

    options =
      if restricted == %{}, do: options, else: Map.put(options, :eligible_blockers, restricted)

    options
    |> Company.options(rules.special_rules.cant_block_alone)
    |> with_compulsory_pair(chars, state, rules)
  end

  # When `:needs_company` is present and there is a single mandatory attacker
  # without a one-blocker cap, suggest a legal two-blocker pair so simple
  # drivers that decline a solo block can still satisfy the demand. Multiple
  # simultaneous demands require the full constraint offer.
  defp with_compulsory_pair(%{needs_company: _} = opts, chars, state, rules) do
    with [aid] <- Enum.filter(opts.attackers, &(RuleEffects.must_be_blocked_count(rules, &1) > 0)),
         false <- exceeds_blocker_limit?(rules, aid, 2),
         [x, y] <- eligible_pair(opts.candidates, aid, chars, state, rules) do
      Map.put(opts, :compulsory_pair, %{x => [aid], y => [aid]})
    else
      _ -> opts
    end
  end

  defp with_compulsory_pair(opts, _, _, _), do: opts

  defp eligible_pair(candidates, aid, chars, state, rules) do
    candidates
    |> Stream.filter(&BlockPair.legal?(&1, aid, chars, state, rules))
    |> Enum.take(2)
  end

  defp live_attackers(state, def_pid, chars_map) do
    combat = state.combat || CombatState.new()

    combat.attacker_defenders
    |> Enum.filter(fn {aid, pid} ->
      pid == def_pid and Combatant.live?(state, chars_map, aid)
    end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.sort()
  end

  defp legal_blockers(state, def_pid, chars_map, rules) do
    state
    |> Zones.ids(:battlefield)
    |> Enum.filter(fn oid ->
      obj = Map.fetch!(state.objects, oid)
      chars = Map.fetch!(chars_map, oid)

      chars.controller_id == def_pid and
        :creature in chars.types and
        not obj.tapped? and
        RuleEffects.can_block?(rules, oid)
    end)
    |> Enum.sort()
  end

  @doc """
  Validates defending player `def_pid`'s blocker declaration `answer`
  (`%{blocker_id => attacker_id | [attacker_id]}`) atomically against CR 509.1.

  Normalizes single-integer targets to one-element lists and checks, in order:

    1. Blocker eligibility, non-empty deduplicated target shape within
       `RuleEffects.max_blocks/2`, live attacker membership, and pairwise
       legality via `Preme.Combat.BlockPair.validate/5` (`:illegal_blocker`,
       `:illegal_block_assignment`, `:illegal_blocked_attacker`, or pair
       evasion/restriction error tuples).
    2. CR 506.5 solo-block restrictions (`{:error, {:cant_block_alone, id}}`).
    3. Per-attacker single-blocker limits (`{:error, {:too_many_blockers, id}}`).
    4. CR 702.111b menace minimums (`{:error, {:menace_requires_two_blockers, aid}}`).
    5. CR 509.1c blocking-requirement maximization via
       `Preme.Combat.BlockRequirements.satisfied?/4`
       (`{:error, :must_be_blocked_requirement_unmet}`).

  Returns `{:ok, normalized}` on success.
  """
  @spec validate(GameState.t(), term(), snapshot(), map()) :: {:ok, map()} | {:error, term()}
  def validate(state, def_pid, %{chars: chars_map, rules: rules}, answer) do
    candidates = MapSet.new(legal_blockers(state, def_pid, chars_map, rules))
    valid_attackers = MapSet.new(live_attackers(state, def_pid, chars_map))

    with {:ok, normalized} <-
           validate_each_blocker(answer, candidates, valid_attackers, chars_map, state, rules),
         :ok <-
           Company.validate(normalized, rules.special_rules.cant_block_alone, :cant_block_alone),
         counts_by_attacker = count_blockers_by_attacker(normalized),
         :ok <- validate_blocker_limits(counts_by_attacker, rules),
         :ok <- validate_menace_requirements(counts_by_attacker, chars_map) do
      check_must_be_blocked_requirements(
        normalized,
        counts_by_attacker,
        candidates,
        valid_attackers,
        chars_map,
        state,
        rules
      )
    end
  end

  defp validate_each_blocker(answer, candidates, valid_attackers, chars_map, state, rules) do
    Enum.reduce_while(answer, {:ok, %{}}, fn {bid, target_spec}, {:ok, acc} ->
      case validate_single_blocker(
             bid,
             target_spec,
             candidates,
             valid_attackers,
             chars_map,
             state,
             rules
           ) do
        {:ok, aids} -> {:cont, {:ok, Map.put(acc, bid, aids)}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp validate_single_blocker(
         bid,
         target_spec,
         candidates,
         valid_attackers,
         chars_map,
         state,
         rules
       ) do
    aids = normalize_blocker_targets(target_spec)
    max_cap = RuleEffects.max_blocks(rules, bid)

    cond do
      not MapSet.member?(candidates, bid) ->
        {:error, {:illegal_blocker, bid}}

      invalid_blocker_assignment_shape?(aids, max_cap) ->
        {:error, {:illegal_block_assignment, bid, target_spec}}

      not Enum.all?(aids, &MapSet.member?(valid_attackers, &1)) ->
        {:error, {:illegal_blocked_attacker, bid, aids}}

      true ->
        validate_blocker_evasion_all(bid, aids, chars_map, state, rules)
    end
  end

  defp invalid_blocker_assignment_shape?(:invalid, _max_cap), do: true
  defp invalid_blocker_assignment_shape?([], _max_cap), do: true

  defp invalid_blocker_assignment_shape?(aids, max_cap) do
    length(Enum.uniq(aids)) != length(aids) or
      (max_cap != :infinity and length(aids) > max_cap)
  end

  defp validate_blocker_evasion_all(bid, aids, chars_map, state, rules) do
    Enum.reduce_while(aids, {:ok, aids}, fn aid, acc ->
      case BlockPair.validate(bid, aid, chars_map, state, rules) do
        :ok -> {:cont, acc}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp normalize_blocker_targets(list) when is_list(list) do
    if List.improper?(list), do: :invalid, else: list
  end

  defp normalize_blocker_targets(single) when is_integer(single), do: [single]
  defp normalize_blocker_targets(_other), do: :invalid

  defp count_blockers_by_attacker(normalized) do
    Enum.reduce(normalized, %{}, fn {_bid, aids}, acc ->
      Enum.reduce(aids, acc, fn aid, inner -> Map.update(inner, aid, 1, &(&1 + 1)) end)
    end)
  end

  # CR 509.1b: Enforce "can't be blocked by more than one creature" across the
  # whole declaration.
  defp validate_blocker_limits(counts, rules) do
    case Enum.find(counts, fn {id, count} -> exceeds_blocker_limit?(rules, id, count) end) do
      nil -> :ok
      {id, _} -> {:error, {:too_many_blockers, id}}
    end
  end

  defp exceeds_blocker_limit?(rules, id, count),
    do: count > 1 and RuleEffects.max_one_blocker?(rules, id)

  # CR 702.111b: Menace attacker cannot be blocked by exactly one creature.
  defp validate_menace_requirements(counts_by_attacker, chars_map) do
    menace_violation =
      Enum.find(counts_by_attacker, fn {aid, count} ->
        attacker_chars = Map.fetch!(chars_map, aid)
        not BlockRequirements.valid_count?(attacker_chars.keywords, count)
      end)

    case menace_violation do
      nil -> :ok
      {aid, 1} -> {:error, {:menace_requires_two_blockers, aid}}
    end
  end

  # CR 509.1c: Maximize the total number of obeyed blocking requirements
  # without violating restrictions. When any candidate cannot block alone, pass
  # all live attackers (including zero-weight ones) as potential companions.
  defp check_must_be_blocked_requirements(
         normalized,
         counts_by_attacker,
         candidates,
         valid_attackers,
         chars_map,
         state,
         rules
       ) do
    req_attackers =
      Enum.filter(valid_attackers, &(RuleEffects.must_be_blocked_count(rules, &1) > 0))

    if req_attackers == [] do
      {:ok, normalized}
    else
      caps = Map.new(candidates, &{&1, RuleEffects.max_blocks(rules, &1)})
      restricted = MapSet.intersection(candidates, rules.special_rules.cant_block_alone)
      attackers = if MapSet.size(restricted) == 0, do: req_attackers, else: valid_attackers

      groups = groups(attackers, candidates, chars_map, state, rules)

      if BlockRequirements.satisfied?(groups, caps, counts_by_attacker, restricted),
        do: {:ok, normalized},
        else: {:error, :must_be_blocked_requirement_unmet}
    end
  end

  # Builds the serializable `:block` constraint set consumed by
  # `Preme.Combat.Offer.new/4` for incremental legal-completion queries and
  # partial-plan repair.
  @doc false
  def offer(state, pid, %{chars: chars, rules: rules}) do
    candidates = legal_blockers(state, pid, chars, rules)
    attackers = live_attackers(state, pid, chars)
    groups = groups(attackers, candidates, chars, state, rules)

    %{
      mode: :block,
      candidates: candidates,
      attackers: attackers,
      legal_attackers_by_blocker:
        Map.new(candidates, fn b -> {b, for(g <- groups, b in g.eligible, do: g.aid)} end),
      min_blockers_by_attacker: Map.new(groups, &{&1.aid, &1.min_needed}),
      max_blocks_by_blocker: Map.new(candidates, &{&1, RuleEffects.max_blocks(rules, &1)}),
      max_one: for(g <- groups, g.max_one?, do: g.aid),
      required_blocks: for(g <- groups, g.weight > 0, do: Map.take(g, [:aid, :weight])),
      cant_block_alone: Enum.filter(candidates, &(&1 in rules.special_rules.cant_block_alone))
    }
  end

  defp groups(attackers, candidates, chars_map, state, rules) do
    for aid <- attackers do
      eligible =
        for bid <- candidates,
            BlockPair.legal?(bid, aid, chars_map, state, rules),
            into: MapSet.new(),
            do: bid

      %{
        aid: aid,
        eligible: eligible,
        min_needed: BlockRequirements.minimum(chars_map[aid].keywords),
        max_one?: RuleEffects.max_one_blocker?(rules, aid),
        weight: RuleEffects.must_be_blocked_count(rules, aid)
      }
    end
  end
end
