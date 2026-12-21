defmodule Preme.Combat.Blocks do
  @moduledoc """
  CR 509.1. Rebuild the defending player's live candidates and attackers
  for a prompt, a refresh or a reply. Pair eligibility is a hint until the
  whole declaration has passed restrictions and the requirement search.
  """
  alias Preme.{CombatState, GameState, RuleEffects, Zones}
  alias Preme.Combat.{BlockPair, BlockRequirements, Company, Combatant}
  @typep snapshot :: %{chars: map(), rules: RuleEffects.t()}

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

  # A driver declining a solo block may still owe a compulsory block.
  # Offer a legal pair for a single demand. Multiple demands still need
  # the whole-declaration check.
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

  # CR 509.1b counts creatures assigned to each attacker across the whole declaration.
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
        MapSet.member?(attacker_chars.keywords, :menace) and count == 1
      end)

    case menace_violation do
      nil -> :ok
      {aid, 1} -> {:error, {:menace_requires_two_blockers, aid}}
    end
  end

  # CR 509.1c: Declaration of blockers must maximize the total number of obeyed
  # blocking requirements without violating any restrictions (including menace).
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
        min_needed: if(:menace in chars_map[aid].keywords, do: 2, else: 1),
        max_one?: RuleEffects.max_one_blocker?(rules, aid),
        weight: RuleEffects.must_be_blocked_count(rules, aid)
      }
    end
  end
end
