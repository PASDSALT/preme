defmodule Preme.ZoneEntry do
  @moduledoc """
  Pure normalization and legality decisions for a proposed zone transition
  (CR 111.8, CR 304.4, CR 307.4, CR 400.3, CR 800.4b).

  Shared by Stage 1 replacement planning (`Preme.Replacements`) and Stage 2
  execution (`Preme.EventPipeline`, both directly and via
  `Preme.EventPipeline.Entry`), with each stage supplying its own observation
  of the entering face's card types and controller loss status.
  """

  @typedoc "Shared zone atom or per-player `{kind, player_id}` zone key."
  @type zone :: atom() | {atom(), term()}

  @doc """
  Guard matching a token that has already left `:battlefield` and would move to
  a different zone (CR 111.8).

  Repositioning within the same zone (`from == to`) is not a zone change and
  does not match.
  """
  # CR 111.8: A token that has left the battlefield can't move to another zone.
  defguard departed_token(kind, from, to)
           when kind == :token and from != :battlefield and from != to

  @doc """
  Redirects per-player destination zones (`:hand`, `:graveyard`, `:library`) to
  `owner`'s corresponding zone, leaving shared zones unchanged (CR 400.3).
  """
  @spec owner_zone(zone(), term()) :: zone()
  def owner_zone({kind, _}, owner) when kind in [:hand, :graveyard, :library], do: {kind, owner}
  def owner_zone(zone, _), do: zone

  @doc """
  Decides the outcome of a proposed move from `from` to `to` given the entering
  face's card `types` and whether the prospective controller has lost (`lost?`).

  Returns:

    * `:graveyard` - an instant or sorcery moving from `:stack` onto
      `:battlefield` is redirected to its owner's graveyard (CR 304.4, CR 307.4)
    * `:drop` - an instant or sorcery attempting to enter `:battlefield` from
      any non-stack zone remains where it is, or an object attempting to enter
      `:battlefield` or `:stack` under a lost controller is suppressed
      (CR 800.4b)
    * `:allow` - the move proceeds to `to`
  """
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
