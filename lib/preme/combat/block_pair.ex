defmodule Preme.Combat.BlockPair do
  @moduledoc """
  Single-pair (`{blocker_id, attacker_id}`) CR 509.1b blocking legality checks,
  shared by `Preme.Combat.Blocks` for prompt options, compulsory-pair hints,
  offer construction, declaration validation, and mandatory-block search.

  Evaluates protection, keyword evasion (`Preme.Combat.Evasion`), continuous
  attacker- and blocker-side `Preme.RuleEffects` restrictions, and landwalk
  (CR 702.14c) without checking whole-declaration constraints such as menace,
  blocker caps, or CR 506.5 solo-block restrictions.
  """
  alias Preme.{Characteristics, CombatState, GameState, RuleEffects, Zones}
  alias Preme.Combat.Evasion
  alias Preme.Predicate.Facts

  @doc """
  Returns `true` if blocker `bid` can legally block attacker `aid` under
  pair-level blocking restrictions (`validate/5 == :ok`).
  """
  @spec legal?(integer(), integer(), map(), GameState.t(), RuleEffects.t()) :: boolean()
  def legal?(bid, aid, chars_map, state, rules) do
    validate(bid, aid, chars_map, state, rules) == :ok
  end

  @doc """
  Validates whether blocker `bid` can legally block attacker `aid` under
  pair-level CR 509.1b restrictions.

  Checks, in order:

    1. Protection (CR 702.16f) — `{:error, {:blocked_by_protection, bid, aid}}`.
    2. Keyword evasion via `Preme.Combat.Evasion.check/3` (flying/reach
       CR 702.9b / CR 702.17b, fear CR 702.36b, intimidate CR 702.13b, skulk
       CR 702.118b, shadow CR 702.28b with rule-effect overrides, horsemanship
       CR 702.31b) — `{:error, {reason, bid, aid}}`.
    3. Attacker-side continuous restrictions (`RuleEffects.can_block_attacker?/6`)
       — `{:error, {:cant_be_blocked_by, bid, aid}}`.
    4. Blocker-side continuous restrictions
       (`RuleEffects.blocker_can_block_attacker?/5`) —
       `{:error, {:blocker_restricted, bid, aid}}`.
    5. Landwalk (CR 702.14c) against lands controlled by the attacker's
       defending player — `{:error, {:blocked_by_landwalk, bid, aid}}`.
  """
  @spec validate(integer(), integer(), map(), GameState.t(), RuleEffects.t()) ::
          :ok | {:error, term()}
  def validate(bid, aid, chars_map, state, rules) do
    blocker_chars = Map.fetch!(chars_map, bid)
    attacker_chars = Map.fetch!(chars_map, aid)
    pair_facts = Facts.live(state, chars_map: chars_map, source_power: :unavailable)
    blocker_ctx = Facts.object_context(pair_facts, Map.fetch!(state.objects, bid))
    attacker_ctx = Facts.object_context(pair_facts, Map.fetch!(state.objects, aid))

    with :ok <- check_keyword_evasion(bid, aid, attacker_chars, blocker_chars, blocker_ctx, rules) do
      check_rule_and_landwalk_evasion(
        {bid, aid},
        {attacker_chars, blocker_chars},
        {attacker_ctx, blocker_ctx},
        chars_map,
        state,
        rules
      )
    end
  end

  defp check_keyword_evasion(bid, aid, attacker_chars, blocker_chars, blocker_ctx, rules) do
    if Characteristics.protected_from?(attacker_chars.keywords, blocker_chars, blocker_ctx, nil) do
      {:error, {:blocked_by_protection, bid, aid}}
    else
      shadow = %{
        ignore?: RuleEffects.can_block_shadow_ignore?(rules, bid),
        as_shadow?: RuleEffects.can_block_shadow_as_shadow?(rules, bid)
      }

      case Evasion.check(attacker_chars, blocker_chars, shadow) do
        :ok -> :ok
        reason -> {:error, {reason, bid, aid}}
      end
    end
  end

  defp check_rule_and_landwalk_evasion(
         {bid, aid},
         {attacker_chars, blocker_chars},
         {attacker_ctx, blocker_ctx},
         chars_map,
         state,
         rules
       ) do
    cond do
      not RuleEffects.can_block_attacker?(
        rules,
        aid,
        bid,
        blocker_chars,
        blocker_ctx,
        chars_map,
        state
      ) ->
        {:error, {:cant_be_blocked_by, bid, aid}}

      not RuleEffects.blocker_can_block_attacker?(
        rules,
        bid,
        aid,
        attacker_chars,
        attacker_ctx,
        chars_map,
        state
      ) ->
        {:error, {:blocker_restricted, bid, aid}}

      landwalk_unblockable?(aid, attacker_chars, blocker_chars, chars_map, state, rules) ->
        {:error, {:blocked_by_landwalk, bid, aid}}

      true ->
        :ok
    end
  end

  # CR 702.14c: A creature with landwalk can't be blocked as long as the defending player
  # controls at least one land matching that landwalk quality (unless ignored by a rule effect).
  defp landwalk_unblockable?(aid, attacker_chars, blocker_chars, chars_map, state, rules) do
    active_walks =
      Enum.filter(Characteristics.landwalk_keywords(), fn kw ->
        MapSet.member?(attacker_chars.keywords, kw) and
          not RuleEffects.landwalk_ignored?(rules, kw)
      end)

    if active_walks == [] do
      false
    else
      def_pid = defending_player_for_attacker(state.combat, aid, blocker_chars.controller_id)
      defending_controls_matching_land?(state, chars_map, def_pid, active_walks)
    end
  end

  defp defending_player_for_attacker(%CombatState{attacker_defenders: defs}, aid, fallback),
    do: Map.get(defs, aid, fallback)

  defp defending_player_for_attacker(_combat, _aid, fallback), do: fallback

  defp defending_controls_matching_land?(state, chars_map, def_pid, active_walks) do
    Enum.any?(Zones.ids(state, :battlefield), fn oid ->
      case Map.get(chars_map, oid) do
        %Characteristics{controller_id: ^def_pid} = land_chars ->
          Enum.any?(active_walks, &Characteristics.matches_landwalk?(land_chars, &1))

        _ ->
          false
      end
    end)
  end
end
