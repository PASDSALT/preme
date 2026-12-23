defmodule Preme.Stack.PaymentAnswer do
  @moduledoc """
  Shared parser for auto-payment prompt answers across spell casting
  (`Preme.Stack`), activated and mana abilities, special actions
  (`Preme.SpecialActions`), optional effect payments (`Preme.Effects.VM`), and
  replacement payments (`Preme.Replacements`).

  Optional payment prompts may pass `allow_boolean? = true` to `auto_policy/2`
  so boolean `true` is accepted as `:auto`.
  """

  @typedoc """
  Auto-payment mana-source policy: `:auto` allows any eligible mana ability,
  while `:lands_only` restricts auto-payment to land mana abilities.
  """
  @type policy :: :auto | :lands_only

  @doc """
  Parses an auto-payment answer into `{:ok, policy}` or `:error`.

  Accepts `:auto_pay` (as `:auto`), `{:auto_pay, policy}` for a valid
  `t:policy/0`, and `true` (as `:auto`) when `allow_boolean?` is `true`.
  """
  @spec auto_policy(term(), boolean()) :: {:ok, policy()} | :error
  def auto_policy(answer, allow_boolean? \\ false)
  def auto_policy(:auto_pay, _allow_boolean?), do: {:ok, :auto}

  def auto_policy({:auto_pay, policy}, _allow_boolean?) when policy in [:auto, :lands_only],
    do: {:ok, policy}

  def auto_policy(true, true), do: {:ok, :auto}
  def auto_policy(_answer, _allow_boolean?), do: :error

  @doc """
  Parses an X-cost auto-payment answer into `{:ok, x, policy}` or `:error`.

  Accepts `{:auto_pay_x, x}` (as `:auto`) and `{:auto_pay_x, x, policy}` for a
  non-negative integer `x` and valid `t:policy/0`.
  """
  @spec auto_x_policy(term()) :: {:ok, non_neg_integer(), policy()} | :error
  def auto_x_policy({:auto_pay_x, x}) when is_integer(x) and x >= 0, do: {:ok, x, :auto}

  def auto_x_policy({:auto_pay_x, x, policy})
      when is_integer(x) and x >= 0 and policy in [:auto, :lands_only],
      do: {:ok, x, policy}

  def auto_x_policy(_answer), do: :error
end
