defmodule Preme.IR do
  @moduledoc "Name-free features for policy code. Never execute this lossy representation."

  @spec mechanical_abilities([map()]) :: [map()]
  def mechanical_abilities(abilities) when is_list(abilities), do: clean(abilities)

  defp clean({kind, _}) when kind in [:name, :set_name, :any_number_in_deck],
    do: {kind, :redacted}

  defp clean({:max_in_deck, _, n}), do: {:max_in_deck, :redacted, n}
  defp clean({:add_mana, spec}), do: clean({:add_mana, spec, 1, %{}})
  defp clean({:add_mana, spec, n}), do: clean({:add_mana, spec, n, %{}})

  defp clean(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> clean() |> List.to_tuple()

  defp clean(list) when is_list(list), do: Enum.map(list, &clean/1)
  defp clean(%MapSet{} = set), do: MapSet.new(set, &clean/1)

  defp clean(%_{} = struct), do: clean(Map.from_struct(struct))

  defp clean(map) when is_map(map) do
    map
    |> Map.drop([:name, :names, :text, :oracle_text, :description, :label, :line, :flavor_text])
    |> Map.new(fn {k, v} -> {clean(k), clean(v)} end)
  end

  defp clean(other), do: other
end
