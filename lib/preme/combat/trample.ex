defmodule Preme.Combat.Trample do
  @moduledoc """
  CR 702.19b and 702.2c. Count damage already marked and damage assigned
  by other sources before considering the next source's deathtouch.
  Only a positive assignment from a deathtouch source is lethal.
  """

  @type hit :: {non_neg_integer(), boolean()}

  @spec required(integer() | nil, non_neg_integer(), [hit()], boolean()) :: non_neg_integer()
  def required(toughness, marked, hits, deathtouch?) do
    initial = if is_integer(toughness), do: max(0, toughness - marked), else: 0

    remaining =
      Enum.reduce(hits, initial, fn
        {amount, true}, _ when amount > 0 -> 0
        {amount, _}, left -> max(0, left - amount)
      end)

    if deathtouch?, do: min(1, remaining), else: remaining
  end
end
