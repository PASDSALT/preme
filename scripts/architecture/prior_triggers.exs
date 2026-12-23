defmodule PriorTriggers do
  @moduledoc """
  Feed the same IR to both collectors. Rewrite only the archived matcher
  literals, using the six rows in the frozen P3a registry in declaration
  order. The archived extraction, grouping and scheduling code stays intact.
  """
  def load(revision) do
    registry = read("62ccc6f", "definition")
    tags = Regex.scan(~r/^    (\w+): \{Damage,/m, registry, capture: :all_but_first)

    settings = [
      either: :any,
      combat: :any,
      combat: :player,
      combat: :creature,
      noncombat: :opponent,
      either: :self
    ]

    6 = length(tags)

    literals =
      Map.new(Enum.zip(tags, settings), fn {[tag], pair} ->
        {":" <> tag, inspect({:damage, pair})}
      end)

    for file <- ["damage_batch", "occurrences", "collection"] do
      src = read(revision, file)

      Regex.replace(~r/:\w+/, src, &Map.get(literals, &1, &1))
      |> String.replace("Preme.Triggers.DamageBatch", "Prior.DamageBatch")
      |> String.replace("Preme.Triggers.Occurrences", "Prior.Occurrences")
      |> String.replace("defmodule Preme.Triggers.Collection", "defmodule Prior.Collection")
      |> Code.compile_string()
    end
  end

  defp read(revision, file) do
    {src, 0} = System.cmd("git", ["show", "#{revision}:lib/preme/triggers/#{file}.ex"])
    src
  end
end
