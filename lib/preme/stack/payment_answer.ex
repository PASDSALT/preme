defmodule Preme.Stack.PaymentAnswer do
  @moduledoc """
  Shared auto-payment reply grammar and source policy across spell casts,
  activated/mana abilities, special actions and optional effect payments.
  Optional effect prompts additionally accept boolean `true` as `:auto`.
  """

  @type policy :: :auto | :lands_only

  @spec auto_policy(term(), boolean()) :: {:ok, policy()} | :error
  def auto_policy(answer, allow_boolean? \\ false)
  def auto_policy(:auto_pay, _allow_boolean?), do: {:ok, :auto}

  def auto_policy({:auto_pay, policy}, _allow_boolean?) when policy in [:auto, :lands_only],
    do: {:ok, policy}

  def auto_policy(true, true), do: {:ok, :auto}
  def auto_policy(_answer, _allow_boolean?), do: :error

  @spec auto_x_policy(term()) :: {:ok, non_neg_integer(), policy()} | :error
  def auto_x_policy({:auto_pay_x, x}) when is_integer(x) and x >= 0, do: {:ok, x, :auto}

  def auto_x_policy({:auto_pay_x, x, policy})
      when is_integer(x) and x >= 0 and policy in [:auto, :lands_only],
      do: {:ok, x, policy}

  def auto_x_policy(_answer), do: :error
end
