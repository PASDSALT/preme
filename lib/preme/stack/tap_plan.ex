defmodule Preme.Stack.TapPlan do
  @moduledoc """
  Plans simultaneous tap-cost assignments combining counted permanent taps
  (`:tap_objects`) and crew power-threshold taps (`:tap_creatures_total_power`)
  within a single payment (CR 602.2b, CR 702.122a).

  Because counted taps and crew compete for the same untapped permanents and
  each candidate may satisfy at most one cost element,
  `Preme.CostSolver.Matching.find_tap_with_crew_assignment/3` solves them
  jointly. A plan is ephemeral for one check or witness lookup and never caches
  board state across prompts. Used by `Preme.Stack.ActivationCost`,
  `Preme.Stack.CostDemands`, `Preme.Stack.CostFeasibility`,
  `Preme.Stack.CostAssignment`, `Preme.Stack.ObjectCostPrompt`, and
  `Preme.Stack`.
  """
  alias Preme.CostSolver.Matching

  @typedoc """
  A crew cost offer holding the required `:min_power`, eligible creature IDs
  (`:candidates`), and each candidate's effective integer power
  (`:candidate_powers`).
  """
  @type crew :: %{
          min_power: non_neg_integer(),
          candidates: [integer()],
          candidate_powers: %{integer() => integer()}
        }

  @typedoc "A single counted tap demand `{count, candidate_ids}`."
  @type demand :: Matching.unit_demand()

  @typedoc "Combined tap-and-crew solver plan for one check or prompt answer."
  @opaque t :: %__MODULE__{
            taps: [demand()],
            powers: map(),
            minimum: non_neg_integer(),
            current: :crew | :tap | nil
          }
  defstruct taps: [], powers: %{}, minimum: 0, current: nil

  @doc """
  Builds a `crew()` offer map from candidate maps (`%{object_id: oid, power: p}`)
  and the required `minimum` total power.
  """
  @spec crew([%{object_id: integer(), power: integer()}], non_neg_integer()) :: crew()
  def crew(candidates, minimum) do
    %{
      min_power: minimum,
      candidates: Enum.map(candidates, & &1.object_id),
      candidate_powers: Map.new(candidates, &{&1.object_id, &1.power})
    }
  end

  @doc """
  Checks whether the offered crew candidates can reach `min_power`
  (CR 702.122a).

  Non-positive creature powers are ignored for availability because those
  creatures can simply be omitted from a selection, while remaining in the
  offer so players may still choose them if total power is met. Returns `:ok`
  or `{:error, :unpayable_cost}`.
  """
  @spec check_crew(crew()) :: :ok | {:error, :unpayable_cost}
  def check_crew(%{candidate_powers: powers, min_power: minimum}) do
    available = Enum.sum_by(powers, fn {_, power} -> max(0, power) end)
    if available >= minimum, do: :ok, else: {:error, :unpayable_cost}
  end

  @doc """
  Validates a player-submitted creature ID list against `crew`.

  Verifies that `ids` is a proper list of distinct eligible candidate IDs whose
  summed powers (counting negative powers as well) are at least `min_power`.
  """
  @spec valid_crew?(crew(), term()) :: boolean()
  def valid_crew?(%{candidates: candidates, candidate_powers: powers, min_power: minimum}, ids)
      when is_list(ids) do
    eligible = MapSet.new(candidates)

    not List.improper?(ids) and length(Enum.uniq(ids)) == length(ids) and
      Enum.all?(ids, &MapSet.member?(eligible, &1)) and
      Enum.sum_by(ids, &Map.fetch!(powers, &1)) >= minimum
  end

  def valid_crew?(_, _), do: false

  @doc """
  Combines remaining counted `taps`, an optional remaining `crew` demand, and
  an optional already-frozen `current` pending offer (`{count, candidates}` for
  a counted tap prompt, or a `crew()` map for a crew prompt).

  Returns an opaque `t()` plan, or `:multiple` when both `crew` and `current`
  are crew demands (only one crew demand per payment is supported).
  """
  @spec new([demand()], crew() | nil, nil | demand() | map()) :: t() | :multiple
  def new(taps, crew, nil), do: build(taps, crew, nil)
  def new(taps, crew, {_, _} = first), do: build([first | taps], crew, :tap)
  def new(taps, nil, %{min_power: _} = first), do: build(taps, first, :crew)
  def new(_, %{}, %{}), do: :multiple

  defp build(taps, nil, current), do: %__MODULE__{taps: taps, current: current}

  defp build(taps, %{candidate_powers: powers, min_power: minimum}, current),
    do: %__MODULE__{taps: taps, powers: powers, minimum: minimum, current: current}

  @doc """
  Returns `true` if `plan` admits a disjoint assignment satisfying all counted
  taps and any crew power requirement.
  """
  @spec feasible?(t()) :: boolean()
  def feasible?(plan), do: match?({:ok, _, _}, solve(plan))

  @doc """
  Solves `plan` and returns `{:ok, object_ids}` for whichever prompt demand was
  passed as `current` (`:tap` or `:crew`), or `:error` if unsatisfiable or no
  current prompt demand is set.
  """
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
