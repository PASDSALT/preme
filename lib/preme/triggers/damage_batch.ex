defmodule Preme.Triggers.DamageBatch do
  @moduledoc """
  Additional occurrences for one simultaneous damage batch (CR 120.4b,
  120.9, 510.2, 603.2c, 700.1). Recipient-specific triggers still see
  the individual hits in Collection.
  """

  @type hit ::
          {source_id :: integer() | nil, target :: {:object, integer()} | {:player, term()},
           combat? :: boolean(), amount :: integer()}
  @type occurrence ::
          %{damage_received_by: integer(), amount: pos_integer()}
          | %{damage_batch: true, combat?: boolean(), source_id: integer(), amount: pos_integer()}

  @doc "Emit object totals in object order, then source totals in first-hit order, separating combat damage."
  @spec occurrences([hit()]) :: [occurrence()]
  def occurrences(hits) do
    positive = for {_, _, _, n} = hit <- hits, is_integer(n) and n > 0, do: hit
    received(positive) ++ dealt(positive)
  end

  defp received(hits) do
    totals =
      for {_, {:object, id}, _, amount} <- hits, reduce: %{} do
        sums -> Map.update(sums, id, amount, &(&1 + amount))
      end

    for {id, amount} <- Enum.sort(totals), do: %{damage_received_by: id, amount: amount}
  end

  defp dealt(hits) do
    {order, sums} =
      for {src, _, combat?, amount} <- hits, is_integer(src), reduce: {[], %{}} do
        {order, sums} ->
          key = {src, combat?}

          case Map.fetch(sums, key) do
            {:ok, n} -> {order, Map.put(sums, key, n + amount)}
            :error -> {[key | order], Map.put(sums, key, amount)}
          end
      end

    for {src, combat?} = key <- Enum.reverse(order) do
      %{damage_batch: true, combat?: combat?, source_id: src, amount: Map.fetch!(sums, key)}
    end
  end
end
