defmodule Preme.IR.Validation do
  @moduledoc """
  Shared validation combinators imported by `Preme.IR.Validator` and
  `Preme.IR.TriggerReferences`.
  """

  @doc """
  Applies validator `fun` to each element of `items` in order, returning `:ok`
  if every element returns `:ok` or halting immediately on the first
  `{:error, reason}` tuple.
  """
  def validate_list(items, fun) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case fun.(item) do
        :ok -> {:cont, :ok}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end
end
