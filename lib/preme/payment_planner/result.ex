defmodule Preme.PaymentPlanner.Result do
  @moduledoc """
  Evidence across alternative payments or announcements. Only a witness
  short-circuits. A rejection carries the scope in which it was established.
  """

  @type t :: {:yes, term()} | {:no, term(), term()} | {:unknown, term()}

  @spec merge(t(), t()) :: t()
  def merge({:yes, _} = witness, _), do: witness
  def merge(_, {:yes, _} = witness), do: witness
  def merge({:unknown, _} = unknown, _), do: unknown
  def merge(_, result), do: result

  @type work :: %{required(:remaining) => non_neg_integer(), optional(atom()) => term()}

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
