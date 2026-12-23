defmodule Preme.ManaTypes do
  @moduledoc """
  Canonical card-color and mana-type tables shared across cost, pool, layer, and
  predicate modules (CR 105.1, CR 106.1b).

  Card colors are ordered in canonical WUBRG order (`:white`, `:blue`, `:black`,
  `:red`, `:green`). Concrete mana types append colorless (`:C`) after the five
  colored symbols (`:W`, `:U`, `:B`, `:R`, `:G`). Generic (`:generic`), snow
  (`:S`), and variable (`:X`) are mana-cost requirements rather than mana types
  and therefore do not appear in `types/0`.
  """

  @pairs [W: :white, U: :blue, B: :black, R: :red, G: :green]
  @colors Keyword.values(@pairs)
  @symbols Keyword.keys(@pairs)
  @types @symbols ++ [:C]
  @by_symbol Map.new(@pairs)

  @doc "Returns the five card colors in canonical WUBRG order (CR 105.1)."
  def colors, do: @colors

  @doc "Returns the five colored mana symbols in canonical WUBRG order (CR 106.1a)."
  def colored_symbols, do: @symbols

  @doc "Returns all six concrete mana types in canonical demand order (`:W` through `:G`, then `:C`; CR 106.1b)."
  def types, do: @types

  @doc "Returns a map from each colored mana symbol (`:W`..`:G`) to its card color atom (`:white`..`:green`)."
  def by_symbol, do: @by_symbol

  @doc "Returns the zero-based canonical sort index (`0..5`) for concrete mana type `symbol`."
  for {symbol, index} <- Enum.with_index(@types) do
    def rank(unquote(symbol)), do: unquote(index)
  end

  @doc """
  Returns `true` if cost-reduction map `delta` contains a positive reduction for
  any concrete mana type (`:W`, `:U`, `:B`, `:R`, `:G`, or `:C`), indicating
  that colored/colorless spillover rules apply (CR 118.7b–d).
  """
  def typed_reduction?(delta), do: Enum.any?(@types, &(Map.get(delta, &1, 0) > 0))
end
