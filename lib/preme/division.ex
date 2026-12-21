defmodule Preme.Division do
  @moduledoc """
  CR 601.2d and 608.2b. Keep shares keyed to the original tagged targets.
  Resolve recipient eligibility first. Never redistribute an absent share.
  """
  @type target :: {:player, term()} | {:object, integer()}
  @doc "CR 601.2d. Every chosen target receives a positive integer share of the announced total."
  @spec validate([target()], pos_integer(), term()) :: {:ok, map()} | {:error, term()}
  def validate(chosen_targets, total, answer)
      when is_list(chosen_targets) and is_integer(total) and total > 0 and is_map(answer) and
             not is_struct(answer) do
    validate_division_map(chosen_targets, total, answer)
  end

  def validate(_chosen_targets, _total, _answer), do: {:error, :invalid_division}

  defp validate_division_map(chosen_targets, total, answer) do
    expected_keys = MapSet.new(chosen_targets)
    actual_keys = MapSet.new(Map.keys(answer))
    values = Map.values(answer)

    cond do
      actual_keys != expected_keys ->
        {:error, :division_targets_mismatch}

      not Enum.all?(values, &positive_share?/1) ->
        {:error, :division_share_must_be_positive}

      Enum.sum(values) != total ->
        {:error, {:division_sum_mismatch, expected: total, got: Enum.sum(values)}}

      true ->
        {:ok, answer}
    end
  end

  defp positive_share?(share), do: is_integer(share) and share >= 1

  @spec remaining([target()], map()) :: [{target(), pos_integer()}]
  def remaining(targets, shares) do
    for target <- targets,
        amount = Map.get(shares, target),
        is_integer(amount) and amount > 0,
        do: {target, amount}
  end
end
