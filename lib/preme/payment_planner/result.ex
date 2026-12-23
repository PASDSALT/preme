defmodule Preme.PaymentPlanner.Result do
  @moduledoc """
  Three-valued evidence lattice and budgeted backtracking combinator for
  `Preme.PaymentPlanner.Search`.

  Search branches return `{:yes, witness}`, `{:no, reason, scope}`, or
  `{:unknown, reason}`. Only a witness short-circuits; an exhausted budget or
  unsupported branch yields `{:unknown, _}` so the planner never turns a search
  cutoff into a false proof of impossibility.
  """

  @typedoc """
  Outcome of a payment search branch:

    * `{:yes, witness}` — a verified payment witness was found.
    * `{:no, reason, scope}` — every explored alternative in `scope` failed.
    * `{:unknown, reason}` — exploration hit a cutoff or unsupported prompt.
  """
  @type t :: {:yes, term()} | {:no, term(), term()} | {:unknown, term()}

  @doc """
  Combines evidence from two alternative branches.

  Follows the join order `:no < :unknown < :yes`: any `{:yes, _}` witness wins,
  otherwise any `{:unknown, _}` preserves uncertainty over `{:no, _, _}`
  (keeping the first unknown reason), and two `:no` outcomes keep the second.
  """
  @spec merge(t(), t()) :: t()
  def merge({:yes, _} = witness, _), do: witness
  def merge(_, {:yes, _} = witness), do: witness
  def merge({:unknown, _} = unknown, _), do: unknown
  def merge(_, result), do: result

  @typedoc """
  Mutable-by-threading search work budget passed through `alternatives/3`.

  `:remaining` counts how many branch attempts remain before halting with
  `{:unknown, :set_aside_sources}`.
  """
  @type work :: %{required(:remaining) => non_neg_integer(), optional(atom()) => term()}

  @doc """
  Evaluates `choices` lazily with `try_one.(choice, work)`, stopping on the
  first `{:yes, _}` witness or when `work.remaining` reaches `0`.

  Returns `{{:no, :cannot_pay, :alternatives}, work}` when `choices` is empty,
  or `{{:unknown, :set_aside_sources}, work}` if choices remain after the work
  budget is exhausted.
  """
  @spec alternatives(Enumerable.t(), work(), (term(), work() -> {t(), work()})) :: {t(), work()}
  def alternatives(choices, work, try_one) do
    Enum.reduce_while(choices, {{:no, :cannot_pay, :alternatives}, work}, fn
      _, {_, %{remaining: n} = w} when n <= 0 ->
        {:halt, {{:unknown, :set_aside_sources}, w}}

      choice, {prev, w} ->
        {answer, next} = try_one.(choice, %{w | remaining: w.remaining - 1})

        case merge(prev, answer) do
          {:yes, _} = yes -> {:halt, {yes, next}}
          other -> {:cont, {other, next}}
        end
    end)
  end
end
