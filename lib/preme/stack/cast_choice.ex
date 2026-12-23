defmodule Preme.Stack.CastChoice do
  @moduledoc """
  Decodes player selections against the cast plans or payable additional-cost
  options recorded at spell announcement (CR 601.2b), and keeps positional
  cast-plan slot indices stable when an open prompt is refreshed after board
  changes.

  Used by `Preme.Stack`. Callers handle `:cancel` answers before delegating
  decoding here.
  """

  @typedoc "A cast-plan map identified at minimum by its `:using` casting method atom."
  @type plan :: %{required(:using) => atom(), optional(atom()) => term()}

  @typedoc "A payable additional-cost choice map carrying its original `:index` and symbolic `:id`."
  @type option :: %{
          required(:index) => non_neg_integer(),
          required(:id) => atom(),
          optional(atom()) => term()
        }

  @doc """
  Refreshes an open cast-plan slot list while preserving the index of every
  surviving plan.

  Plans from `previous` that are no longer present in `current` are replaced
  with `nil` placeholders so their indices are permanently retired rather than
  reassigned to different plans; newly appearing plans in `current` are
  appended at the end. Each match consumes one occurrence via `List.delete/2`,
  even when two plans have identical contents.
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

  @doc """
  Decodes a cast-plan answer against `plans` (which may contain `nil` retired
  slots).

  Accepted answer shapes:

    * `index` (non-negative integer): selects the live plan at slot `index`.
    * `{using, index}`: selects slot `index` only when live and matching `:using`.
    * `using` (atom): selects the unique live plan with `:using == using`,
      returning `{:error, :ambiguous_cast_plan}` when multiple live plans match.

  Returns `{:ok, plan}`, `{:error, :ambiguous_cast_plan}`, or
  `{:error, :invalid_cast_plan}`.
  """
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

  @doc """
  Decodes an additional-cost choice against payability-filtered `options`.

  Because unpayable options are filtered out while retaining original `:index`
  values, indices may have gaps. An integer matches by `:index`; an atom
  selects the first option matching `:id`. Returns `{:ok, option}` or
  `{:error, :invalid_additional_cost_choice}`.
  """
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
