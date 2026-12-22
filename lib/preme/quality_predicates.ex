defmodule Preme.QualityPredicates do
  @moduledoc """
  Shared predicate terms for hexproof, protection and rules text.
  Printed hexproof accepts a smaller vocabulary than keyword counters.
  """

  @colors Preme.ManaTypes.colors()
  @individual Enum.map(@colors, &{:color, &1})
  # Preserve the emitted term order. Each pair appears in atom order,
  # while the nested traversal follows WUBRG.
  @pairs for a <- @colors, b <- @colors, a < b, do: [a, b]
  @colored {:or, @individual}
  @multi {:or, for([a, b] <- @pairs, do: {:and, [{:color, a}, {:color, b}]})}
  @mono {:and, [@colored, {:not, @multi}]}
  @color_qualities Map.merge(Map.new(@colors, &{Atom.to_string(&1), {:color, &1}}), %{
                     "colorless" => {:not, @colored},
                     "colored" => @colored,
                     "monocolored" => @mono,
                     "multicolored" => @multi
                   })
  @printed Map.merge(@color_qualities, %{
             "instants" => {:type, :instant},
             "sorceries" => {:type, :sorcery},
             "artifacts" => {:type, :artifact},
             "enchantments" => {:type, :enchantment},
             "creatures" => {:type, :creature},
             "planeswalkers" => {:type, :planeswalker}
           })
  @common Map.merge(@printed, %{
            "lands" => {:type, :land},
            "battles" => {:type, :battle},
            "kindred" => {:type, :kindred}
          })

  def colored, do: @colored
  def multicolored, do: @multi
  def monocolored, do: @mono
  def color_pairs, do: @pairs
  def hexproof(:printed), do: @printed
  def hexproof(:counter), do: @common

  def protection do
    singles = Map.new(@common, fn {name, pred} -> {name, [pred]} end)

    spells =
      Map.new(@color_qualities, fn {name, pred} ->
        {name <> " spells", [{:and, [:spell, pred]}]}
      end)

    singles
    |> Map.merge(spells)
    |> Map.merge(%{"each color" => @individual, "all colors" => @individual})
  end
end
