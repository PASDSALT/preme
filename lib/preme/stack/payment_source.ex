defmodule Preme.Stack.PaymentSource do
  @moduledoc """
  What must remain of an ability's source after mana abilities have run?
  A self cost in hand or graveyard requires the object to exist. A battlefield
  self cost also requires control. Otherwise last known information suffices.
  """
  @type requirement :: :last_known | :present | :controlled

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
