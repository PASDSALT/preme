defmodule Preme.Effects.DamagePlan do
  @moduledoc """
  Pure ordering and calculation of simultaneous noncombat damage hits for
  `Preme.Effects.NoncombatDamage` (CR 120.3, CR 601.2d, CR 608.2b, CR 701.14).

  Callers resolve subjects and filter out illegal or undamageable targets before passing them
  to these helpers.
  """

  @typedoc "Resolved damage recipient: a battlefield object or a player."
  @type target :: {:object, integer()} | {:player, term()}

  @typedoc "Single noncombat damage hit `{source_object_id | nil, target, positive_amount}`."
  @type hit :: {integer() | nil, target(), pos_integer()}

  @doc """
  Builds uniform noncombat damage hits for each source in `sources`.

  Preserves source order; each source hits live players in `player_order` before object
  targets (which preserve their input order).
  """
  @spec uniform([integer() | nil], [target()], [term()], pos_integer()) :: [hit()]
  def uniform(sources, refs, player_order, amount) do
    players = for {:player, id} <- refs, into: MapSet.new(), do: id
    ordered = for id <- player_order, id in players, do: {:player, id}
    objects = for {:object, _} = ref <- refs, do: ref
    targets = ordered ++ objects
    for id <- sources, target <- targets, do: {id, target, amount}
  end

  @doc """
  Applies pre-chosen damage division `shares` to the surviving targets in `refs`
  (CR 601.2d, CR 608.2b).

  Shares allocated to targets no longer present in `refs` stay lost, and target order is
  preserved.
  """
  @spec divided(integer() | nil, [target()], map()) :: [hit()]
  def divided(source, refs, shares) do
    for {target, amount} <- Preme.Division.remaining(refs, shares),
        do: {source, target, amount}
  end

  @doc """
  Computes fight damage hits between two `{object_id, power}` pairs (CR 701.14).

  A creature fighting itself deals double its power in a single hit (CR 701.14c); otherwise
  each creature with positive power deals that much damage to the other.
  """
  @spec fight({integer(), integer() | nil}, {integer(), integer() | nil}) :: [hit()]
  def fight({id, power}, {id, _}) do
    if is_integer(power) and power > 0, do: [{id, {:object, id}, power * 2}], else: []
  end

  def fight({a, pa}, {b, pb}) do
    for {source, target, power} <- [{a, b, pa}, {b, a, pb}],
        is_integer(power) and power > 0,
        do: {source, {:object, target}, power}
  end
end
