defmodule Preme.Stack.PaymentSource do
  @moduledoc """
  Classifies what must remain true of an activated ability's source object
  after the CR 601.2g mana-ability window before paying remaining costs.

  Called by `Preme.Stack.ActivationCost` and `Preme.PaymentConstraints`:

    * `:controlled` — the source must still be on the battlefield under the
      activating player's control (self tap, sacrifice, exile, bounce, counter,
      or loyalty costs).
    * `:present` — the source must still exist in its zone (hand/graveyard self
      costs such as discarding, revealing from hand, or exiling from graveyard).
    * `:last_known` — no live source object is required; last-known information
      suffices (CR 113.7a).
  """

  @typedoc "Strictest source-liveness requirement across an ability's cost elements."
  @type requirement :: :last_known | :present | :controlled

  @doc """
  Returns the strictest `t:requirement/0` needed across `costs`
  (`:controlled` > `:present` > `:last_known`).
  """
  @spec requirement([term()]) :: requirement()
  def requirement(costs) do
    Enum.reduce_while(costs, :last_known, fn cost, prior ->
      case needs(cost) do
        :controlled -> {:halt, :controlled}
        :present -> {:cont, :present}
        :last_known -> {:cont, prior}
      end
    end)
  end

  defp needs(:tap), do: :controlled
  defp needs({kind, :self}) when kind in [:sacrifice, :exile, :return_to_hand], do: :controlled
  defp needs({kind, :self, _, _}) when kind in [:remove_counters, :add_counters], do: :controlled
  defp needs({:loyalty, _}), do: :controlled
  defp needs({:exile_from_graveyard, :self}), do: :present
  defp needs({:discard, :self}), do: :present
  defp needs(:reveal_self_from_hand), do: :present
  defp needs(_), do: :last_known
end
