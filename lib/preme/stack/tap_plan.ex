defmodule Preme.Stack.TapPlan do
  @moduledoc """
  CR 602.2b and 702.122a. Counted taps and crew compete for the same
  untapped permanents. Each candidate may contribute to at most one cost.
  A plan lives for one check. It never caches the board across prompts.
  """
  alias Preme.CostSolver.Matching

  @type crew :: %{
          min_power: non_neg_integer(),
          candidates: [integer()],
          candidate_powers: %{integer() => integer()}
        }
  @type demand :: Matching.unit_demand()
  @opaque t :: %__MODULE__{
            taps: [demand()],
            powers: map(),
            minimum: non_neg_integer(),
            current: :crew | :tap | nil
          }
  defstruct taps: [], powers: %{}, minimum: 0, current: nil

  @spec crew([%{object_id: integer(), power: integer()}], non_neg_integer()) :: crew()
  def crew(candidates, minimum) do
    %{
      min_power: minimum,
      candidates: Enum.map(candidates, & &1.object_id),
      candidate_powers: Map.new(candidates, &{&1.object_id, &1.power})
    }
  end

  @doc "For availability we may omit nonpositive creatures. Preserve them in the offer."
  @spec check_crew(crew()) :: :ok | {:error, :unpayable_cost}
  def check_crew(%{candidate_powers: powers, min_power: minimum}) do
    available = Enum.sum_by(powers, fn {_, power} -> max(0, power) end)
    if available >= minimum, do: :ok, else: {:error, :unpayable_cost}
  end

  @doc "Check one submitted answer against its offer, counting even negative power."
  @spec valid_crew?(crew(), term()) :: boolean()
  def valid_crew?(%{candidates: candidates, candidate_powers: powers, min_power: minimum}, ids)
      when is_list(ids) do
    eligible = MapSet.new(candidates)

    not List.improper?(ids) and length(Enum.uniq(ids)) == length(ids) and
      Enum.all?(ids, &MapSet.member?(eligible, &1)) and
      Enum.sum_by(ids, &Map.fetch!(powers, &1)) >= minimum
  end

  def valid_crew?(_, _), do: false

  @doc "Combine the pending choice, if any, with the costs still to come."
  @spec new([demand()], crew() | nil, nil | demand() | map()) :: t() | :multiple
  def new(taps, crew, nil), do: build(taps, crew, nil)
  def new(taps, crew, {_, _} = first), do: build([first | taps], crew, :tap)
  def new(taps, nil, %{min_power: _} = first), do: build(taps, first, :crew)
  def new(_, %{}, %{}), do: :multiple

  defp build(taps, nil, current), do: %__MODULE__{taps: taps, current: current}

  defp build(taps, %{candidate_powers: powers, min_power: minimum}, current),
    do: %__MODULE__{taps: taps, powers: powers, minimum: minimum, current: current}

  @spec feasible?(t()) :: boolean()
  def feasible?(plan), do: match?({:ok, _, _}, solve(plan))

  @spec answer(t()) :: {:ok, [term()]} | :error
  def answer(plan) do
    case {plan.current, solve(plan)} do
      {:tap, {:ok, [first | _], _}} -> {:ok, first}
      {:crew, {:ok, _, crew}} -> {:ok, crew}
      _ -> :error
    end
  end

  defp solve(plan),
    do: Matching.find_tap_with_crew_assignment(plan.taps, plan.powers, plan.minimum)
end
