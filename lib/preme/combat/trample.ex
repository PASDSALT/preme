defmodule Preme.Combat.Trample do
  @moduledoc """
  Lethal combat damage calculation for trample and deathtouch (CR 702.19b, CR 702.2c).

  Called by `Preme.Combat.DamageAssignment` when deciding whether a blocked trampler has a
  non-trivial damage-division choice and when validating excess damage assigned to the
  defending player or planeswalker.

  Invariants:

    * Already-marked damage and positive assignments from co-attackers reduce remaining
      lethal damage before evaluating the next attacker's deathtouch.
    * Only a positive damage assignment from a source with deathtouch counts as lethal
      (CR 702.2c); zero damage from a deathtouch source does not satisfy lethal damage.
    * Damage prevention, replacement effects, and indestructible are ignored when
      computing lethal damage (CR 702.19b).
  """

  @typedoc """
  A combat damage assignment `{amount, deathtouch?}` made to a blocker by another source.
  """
  @type hit :: {non_neg_integer(), boolean()}

  @doc """
  Computes the minimum additional combat damage required to reach lethal damage on a
  blocking creature.

  Starts from `max(0, toughness - marked)` (or `0` when `toughness` is `nil`), subtracts
  every co-attacker assignment in `hits` (short-circuiting to `0` on any positive hit from
  a deathtouch source), and caps any positive remainder at `1` when `deathtouch?` is
  `true`.
  """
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
