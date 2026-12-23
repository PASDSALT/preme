defmodule Preme.IR do
  @moduledoc """
  Lossy, name-free mechanical feature projection for policy and ML consumers.

  This module strips card names, flavor/rules text, line numbers, and struct
  wrappers from compiled card abilities so downstream policy encoders observe
  only mechanical structure without leaking card identities.

  Unlike the executable IR subsystem—`Preme.IR.Op` (AST types),
  `Preme.IR.Validator` (structural validation), and `Preme.IR.Eval` (runtime
  expression evaluation)—values returned by `mechanical_abilities/1` are
  deliberately lossy and **must never be validated or executed** by the rules
  engine.
  """

  @doc """
  Projects compiled `abilities` into a deterministic, name-free mechanical
  representation suitable for policy features.

  Recursively transforms maps, structs, lists, tuples, and `MapSet` values:

    * Converts structs (such as `Preme.TargetSpec` and `Preme.ModeSpec`) to
      plain maps, preserving mechanical fields and IDs without executable
      struct tags.
    * Drops identity and presentation keys (`:name`, `:names`, `:text`,
      `:oracle_text`, `:description`, `:label`, `:line`, `:flavor_text`).
    * Redacts name-bearing tuples (`{:name, _}`, `{:set_name, _}`,
      `{:any_number_in_deck, _}`, and `{:max_in_deck, _, n}`) by replacing the
      name element with `:redacted`.
    * Normalizes 2- and 3-tuple `:add_mana` forms into the 4-tuple
      `{:add_mana, spec, n, %{}}` shape.

  The returned maps are lossy feature projections and cannot be passed back to
  `Preme.IR.Validator`, `Preme.IR.Eval`, or `Preme.Effects.VM`.
  """
  @spec mechanical_abilities([map()]) :: [map()]
  def mechanical_abilities(abilities) when is_list(abilities), do: clean(abilities)

  # Redact card-name literals embedded in predicates, layer-3 modifications,
  # and deck-construction copy-limit rules.
  defp clean({kind, _}) when kind in [:name, :set_name, :any_number_in_deck],
    do: {kind, :redacted}

  defp clean({:max_in_deck, _, n}), do: {:max_in_deck, :redacted, n}
  # Canonicalize shorthand `:add_mana` arities so identical mana production
  # hashes to the same feature tuple regardless of optional defaults.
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
