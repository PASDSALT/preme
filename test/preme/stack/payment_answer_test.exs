defmodule Preme.Stack.PaymentAnswerTest do
  use ExUnit.Case, async: true
  alias Preme.Stack.PaymentAnswer

  test "auto_policy accepts auto_pay forms and restricts boolean true to optional prompts" do
    inputs = [
      :auto_pay,
      {:auto_pay, :auto},
      {:auto_pay, :lands_only},
      {:auto_pay, :all_sources},
      true,
      false,
      :decline,
      :cancel,
      %{pay: %{}},
      nil
    ]

    for allow_boolean? <- [false, true], input <- inputs do
      expected =
        case {input, allow_boolean?} do
          {:auto_pay, _} -> {:ok, :auto}
          {{:auto_pay, :auto}, _} -> {:ok, :auto}
          {{:auto_pay, :lands_only}, _} -> {:ok, :lands_only}
          {true, true} -> {:ok, :auto}
          _ -> :error
        end

      assert PaymentAnswer.auto_policy(input, allow_boolean?) == expected
    end
  end

  test "auto_x_policy requires non-negative integer X and valid source policy" do
    for x <- [-1, 0, 1, 3, :bad] do
      expected_default = if is_integer(x) and x >= 0, do: {:ok, x, :auto}, else: :error
      assert PaymentAnswer.auto_x_policy({:auto_pay_x, x}) == expected_default

      for policy <- [:auto, :lands_only, :all_sources, nil] do
        expected =
          if is_integer(x) and x >= 0 and policy in [:auto, :lands_only],
            do: {:ok, x, policy},
            else: :error

        assert PaymentAnswer.auto_x_policy({:auto_pay_x, x, policy}) == expected
      end
    end

    assert PaymentAnswer.auto_x_policy(:auto_pay) == :error
  end
end
