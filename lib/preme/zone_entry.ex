defmodule Preme.ZoneEntry do
  @moduledoc """
  CR 400.3, 304.4, 307.4 and 800.4b. Decide one proposed move using
  the entering face's types. Both stages supply their own observation.
  """
  @type zone :: atom() | {atom(), term()}

  # CR 111.8. Repositioning is not a move to another zone.
  defguard departed_token(kind, from, to)
           when kind == :token and from != :battlefield and from != to

  @spec owner_zone(zone(), term()) :: zone()
  def owner_zone({kind, _}, owner) when kind in [:hand, :graveyard, :library], do: {kind, owner}
  def owner_zone(zone, _), do: zone

  @spec decision(zone(), zone(), Enumerable.t(), boolean()) :: :allow | :graveyard | :drop
  def decision(from, :battlefield, types, lost?) do
    cond do
      :instant in types or :sorcery in types -> if from == :stack, do: :graveyard, else: :drop
      lost? -> :drop
      true -> :allow
    end
  end

  def decision(_, :stack, _, true), do: :drop
  def decision(_, _, _, _), do: :allow
end
