defmodule Preme.ManaTypes do
  @moduledoc """
  Card colors in WUBRG order and mana types in canonical demand order.
  Colorless is a mana type. Generic and snow are cost requirements.
  """
  @pairs [W: :white, U: :blue, B: :black, R: :red, G: :green]
  @colors Keyword.values(@pairs)
  @symbols Keyword.keys(@pairs)
  @types @symbols ++ [:C]
  @by_symbol Map.new(@pairs)

  def colors, do: @colors
  def colored_symbols, do: @symbols
  def types, do: @types
  def by_symbol, do: @by_symbol

  for {symbol, index} <- Enum.with_index(@types) do
    def rank(unquote(symbol)), do: unquote(index)
  end

  def typed_reduction?(delta), do: Enum.any?(@types, &(Map.get(delta, &1, 0) > 0))
end
