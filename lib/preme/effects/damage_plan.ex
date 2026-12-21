defmodule Preme.Effects.DamagePlan do
  @moduledoc """
  Ordered noncombat hits for one simultaneous batch. The caller resolves
  subjects and removes illegal targets before handing them to these rules.
  """
  @type target :: {:object, integer()} | {:player, term()}
  @type hit :: {integer() | nil, target(), pos_integer()}

  @doc "Preserve source order. Each source hits live players in turn order before objects."
  @spec uniform([integer() | nil], [target()], [term()], pos_integer()) :: [hit()]
  def uniform(sources, refs, player_order, amount) do
    players = for {:player, id} <- refs, into: MapSet.new(), do: id
    ordered = for id <- player_order, id in players, do: {:player, id}
    objects = for {:object, _} = ref <- refs, do: ref
    targets = ordered ++ objects
    for id <- sources, target <- targets, do: {id, target, amount}
  end

  @doc "CR 601.2d and 608.2b. Lost shares stay lost. Preserve target order."
  @spec divided(integer() | nil, [target()], map()) :: [hit()]
  def divided(source, refs, shares) do
    for target <- refs,
        amount = Map.get(shares, target),
        is_integer(amount) and amount > 0,
        do: {source, target, amount}
  end

  @doc "CR 701.14. Self-fight doubles one hit. Otherwise each creature deals its own power."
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
