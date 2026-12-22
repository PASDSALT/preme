defmodule Preme.TurnFaceUpCost do
  @moduledoc """
  Cost forms payable when turning a permanent face up. The IR validator
  checks spell cost syntax first. This narrower list also controls which
  object payments the special action can offer and reserve.
  """
  defguard hand(kind) when kind in [:discard, :reveal_from_hand]

  defguard leaving(kind)
           when kind in [:sacrifice, :return_to_hand, :exile_from_graveyard, :exile_permanent]

  @spec check(term()) :: :ok | {:error, {:unsupported_cost_element, term()}}
  def check({kind, _}) when kind in [:mana, :pay_life], do: :ok
  def check({kind, _, _}) when hand(kind) or leaving(kind), do: :ok
  def check(other), do: {:error, {:unsupported_cost_element, other}}
end
