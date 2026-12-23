defmodule Preme.Division do
  @moduledoc """
  Validation and resolution filtering for divided target amounts (CR 601.2d,
  CR 608.2b).

  Divided shares are stored keyed by the original tagged target reference
  (`{:player, id}` or `{:object, object_id}`). At resolution time, callers
  determine which recipients remain legal first and pass those to `remaining/2`
  so an illegal or absent target's share is dropped rather than redistributed.
  """

  @typedoc "Tagged reference to a player or game object receiving a divided share."
  @type target :: {:player, term()} | {:object, integer()}

  @doc """
  Validates a player's division map against `chosen_targets` and `total`
  (CR 601.2d).

  `answer` must be a plain (non-struct) map whose keys match `chosen_targets`
  exactly, with every share a positive integer and all shares summing to `total`.

  Returns `{:ok, answer}` on success, or one of:
    * `{:error, :invalid_division}` — invalid arguments or non-map/struct answer
    * `{:error, :division_targets_mismatch}` — answer keys do not match `chosen_targets`
    * `{:error, :division_share_must_be_positive}` — at least one share is not a positive integer
    * `{:error, {:division_sum_mismatch, expected: total, got: sum}}` — shares do not sum to `total`
  """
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

  @doc """
  Returns `{target, amount}` pairs for every target in `targets` that has a
  positive integer share in `shares`, preserving the order of `targets`
  (CR 608.2b).

  Targets omitted from `targets` or missing a positive share are skipped without
  redistributing their amounts to remaining recipients.
  """
  @spec remaining([target()], map()) :: [{target(), pos_integer()}]
  def remaining(targets, shares) do
    for target <- targets,
        amount = Map.get(shares, target),
        is_integer(amount) and amount > 0,
        do: {target, amount}
  end
end
