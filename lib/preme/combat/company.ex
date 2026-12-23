defmodule Preme.Combat.Company do
  @moduledoc """
  CR 506.5 solo-attack and solo-block ("can't attack alone" / "can't block
  alone") helpers shared by `Preme.Combat.AttackDeclaration`,
  `Preme.Combat.Blocks`, and `Preme.Combat.Offer`.

  Counts distinct declared creatures across the whole declaration map; a single
  creature assigned to block multiple attackers still counts as blocking alone.
  """

  @doc """
  Annotates prompt `options` with `:needs_company` listing every candidate ID
  present in `restricted`, omitting the key when none are restricted.
  """
  @spec options(map(), MapSet.t()) :: map()
  def options(options, restricted) do
    case Enum.filter(options.candidates, &(&1 in restricted)) do
      [] -> options
      ids -> Map.put(options, :needs_company, ids)
    end
  end

  @doc """
  Validates that `declaration` does not declare a creature in `restricted`
  alone (CR 506.5). Returns `{:error, {reason, id}}` when `declaration` has
  exactly one key belonging to `restricted`, and `:ok` otherwise.
  """
  @spec validate(map(), MapSet.t(), atom()) :: :ok | {:error, {atom(), integer()}}
  # Count distinct declared creatures across the whole declaration: a single
  # creature assigned to multiple attackers still has `map_size == 1`.
  def validate(declaration, restricted, reason) when map_size(declaration) == 1 do
    [id] = Map.keys(declaration)
    if id in restricted, do: {:error, {reason, id}}, else: :ok
  end

  def validate(_, _, _), do: :ok
end
