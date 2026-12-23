defmodule Preme.TurnFaceUpCost do
  @moduledoc """
  Cost element forms permitted when turning a face-down permanent face up via
  morph, megamorph, or disguise (CR 116.2b, CR 702.37e, CR 702.168d).

  `Preme.IR.Validator` validates general spell cost syntax first via
  `validate_spell_cost_list/1` and then narrows turn-face-up ability costs
  using `check/1`. The `hand/1` and `leaving/1` guards are shared with
  `Preme.SpecialActions` (for prompting and reserving non-mana cost objects)
  and `Preme.Stack.CostDemands` (for joint feasibility checks).

  Supported cost forms:

    * `{:mana, mana_cost}` and `{:pay_life, amount}`
    * Hand object costs (`hand/1`): `:discard`, `:reveal_from_hand`
    * Zone-leaving object costs (`leaving/1`): `:sacrifice`, `:return_to_hand`,
      `:exile_from_graveyard`, `:exile_permanent`
  """

  @doc """
  Guard matching turn-face-up cost element kinds that select cards from the
  acting player's hand (`:discard` or `:reveal_from_hand`).
  """
  defguard hand(kind) when kind in [:discard, :reveal_from_hand]

  @doc """
  Guard matching turn-face-up cost element kinds that move objects out of the
  battlefield or graveyard (`:sacrifice`, `:return_to_hand`,
  `:exile_from_graveyard`, or `:exile_permanent`).
  """
  defguard leaving(kind)
           when kind in [:sacrifice, :return_to_hand, :exile_from_graveyard, :exile_permanent]

  @doc """
  Checks whether a single cost element tuple uses a tag and arity supported
  for turning a permanent face up.

  Assumes `Preme.IR.Validator.validate_spell_cost_list/1` has already validated
  the element's inner arguments (mana cost shape, object predicate, and counts).
  Returns `:ok` for supported cost forms or
  `{:error, {:unsupported_cost_element, element}}` otherwise.
  """
  @spec check(term()) :: :ok | {:error, {:unsupported_cost_element, term()}}
  def check({kind, _}) when kind in [:mana, :pay_life], do: :ok
  def check({kind, _, _}) when hand(kind) or leaving(kind), do: :ok
  def check(other), do: {:error, {:unsupported_cost_element, other}}
end
