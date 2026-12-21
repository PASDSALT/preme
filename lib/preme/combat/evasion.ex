defmodule Preme.Combat.Evasion do
  @moduledoc """
  Keyword restrictions for one attacker and one blocker. Evaluate current
  characteristics after protection and before continuous blocking rules.
  """
  @spec check(map(), map(), %{ignore?: boolean(), as_shadow?: boolean()}) :: :ok | atom()
  def check(attacker_chars, blocker_chars, shadow) do
    cond do
      flying_unblockable?(attacker_chars, blocker_chars) ->
        :cannot_block_flying

      fear_unblockable?(attacker_chars, blocker_chars) ->
        :cannot_block_fear

      intimidate_unblockable?(attacker_chars, blocker_chars) ->
        :cannot_block_intimidate

      # CR 702.118b: compare current powers at declaration, including ties.
      skulk_unblockable?(attacker_chars, blocker_chars) ->
        :cannot_block_skulk

      shadow_mismatch?(attacker_chars, blocker_chars, shadow) ->
        :cannot_block_shadow

      horsemanship_unblockable?(attacker_chars, blocker_chars) ->
        :cannot_block_horsemanship

      true ->
        :ok
    end
  end

  defp skulk_unblockable?(attacker_chars, blocker_chars),
    do: :skulk in attacker_chars.keywords and blocker_chars.power > attacker_chars.power

  defp flying_unblockable?(attacker_chars, blocker_chars) do
    MapSet.member?(attacker_chars.keywords, :flying) and
      not MapSet.member?(blocker_chars.keywords, :flying) and
      not MapSet.member?(blocker_chars.keywords, :reach)
  end

  # CR 702.31b: One-way evasion — an attacker with horsemanship can only be blocked by a
  # creature with horsemanship; a creature with horsemanship can block any creature.
  defp horsemanship_unblockable?(attacker_chars, blocker_chars) do
    MapSet.member?(attacker_chars.keywords, :horsemanship) and
      not MapSet.member?(blocker_chars.keywords, :horsemanship)
  end

  defp fear_unblockable?(attacker_chars, blocker_chars) do
    MapSet.member?(attacker_chars.keywords, :fear) and
      :artifact not in blocker_chars.types and
      :black not in blocker_chars.colors
  end

  # CR 702.13b / CR 105.4: A creature with intimidate can't be blocked except by artifact
  # creatures and/or creatures that share a color with it (colorless shares no color).
  defp intimidate_unblockable?(attacker_chars, blocker_chars) do
    MapSet.member?(attacker_chars.keywords, :intimidate) and
      :artifact not in blocker_chars.types and
      not Enum.any?(attacker_chars.colors, &(&1 in blocker_chars.colors))
  end

  # CR 702.28b / CR 609.4: A creature with shadow can block or be blocked only by
  # creatures with shadow, modified by "as though it had shadow" or "as though they
  # didn't have shadow" exceptions.
  defp shadow_mismatch?(attacker_chars, blocker_chars, shadow) do
    attacker_shadow? =
      MapSet.member?(attacker_chars.keywords, :shadow) and
        not shadow.ignore?

    blocker_shadow? =
      MapSet.member?(blocker_chars.keywords, :shadow) or
        (attacker_shadow? and shadow.as_shadow?)

    attacker_shadow? != blocker_shadow?
  end
end
