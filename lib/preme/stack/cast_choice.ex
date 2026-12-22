defmodule Preme.Stack.CastChoice do
  @moduledoc """
  Decode answers against the plans or payable options saved at announcement
  (CR 601.2b). The callback handles cancellation before decoding.
  """

  @type plan :: %{required(:using) => atom(), optional(atom()) => term()}
  @type option :: %{
          required(:index) => non_neg_integer(),
          required(:id) => atom(),
          optional(atom()) => term()
        }

  @doc """
  Preserve the IDs of surviving plans while a question stays open. Retire
  missing positions permanently and append new plans. Each matching plan
  consumes one occurrence, even when two plans have identical costs.
  """
  @spec refresh([plan() | nil], [plan()]) :: [plan() | nil]
  def refresh(previous, current) do
    {slots, added} =
      Enum.map_reduce(previous, current, fn plan, remaining ->
        if plan in remaining,
          do: {plan, List.delete(remaining, plan)},
          else: {nil, remaining}
      end)

    slots ++ added
  end

  @doc "Plans use stable slots. A name alone must identify exactly one live plan."
  @spec plan([plan() | nil], term()) ::
          {:ok, plan()} | {:error, :invalid_cast_plan | :ambiguous_cast_plan}
  def plan(plans, index) when is_integer(index) and index >= 0 do
    case Enum.fetch(plans, index) do
      {:ok, %{} = plan} -> {:ok, plan}
      _ -> {:error, :invalid_cast_plan}
    end
  end

  def plan(plans, {using, index}) when is_atom(using) and is_integer(index) do
    case plan(plans, index) do
      {:ok, %{using: ^using}} = result -> result
      _ -> {:error, :invalid_cast_plan}
    end
  end

  def plan(plans, using) when is_atom(using) do
    case Enum.filter(plans, &match?(%{using: ^using}, &1)) do
      [plan] -> {:ok, plan}
      [] -> {:error, :invalid_cast_plan}
      _ -> {:error, :ambiguous_cast_plan}
    end
  end

  def plan(_, _), do: {:error, :invalid_cast_plan}

  @doc "Payability filtering leaves gaps in indices. Legacy atom answers select the first match."
  @spec additional([option()], term()) ::
          {:ok, option()} | {:error, :invalid_additional_cost_choice}
  def additional(options, answer) do
    chosen =
      cond do
        is_integer(answer) -> Enum.find(options, &(&1.index == answer))
        is_atom(answer) -> Enum.find(options, &(&1.id == answer))
        true -> nil
      end

    if chosen, do: {:ok, chosen}, else: {:error, :invalid_additional_cost_choice}
  end
end
