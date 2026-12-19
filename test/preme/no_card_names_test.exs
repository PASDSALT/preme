defmodule Preme.NoCardNamesTest do
  @moduledoc "D18: lib/ holds no card names, in comments either. Names of one word are not checked."
  use ExUnit.Case, async: true

  alias Preme.TestCardStore

  # Words that the rules or the predefined tokens use, and that some card is also called.
  @allowed ["Manifest Dread", "Powerstone Shard"]

  test "no card name of two or more words appears in lib/" do
    names =
      for name <- TestCardStore.default!().valid_card_names,
          name not in @allowed,
          tokens = tokens(name),
          length(tokens) > 1,
          into: %{},
          do: {tokens, name}

    longest = names |> Map.keys() |> Enum.map(&length/1) |> Enum.max()

    found =
      for file <- Path.wildcard("lib/**/*.ex"),
          {line, number} <- file |> File.stream!() |> Stream.with_index(1),
          name <- names_in(tokens(line), names, longest),
          do: "#{file}:#{number} #{name}"

    assert found == []
  end

  defp names_in([], _names, _longest), do: []

  defp names_in([_ | rest] = tokens, names, longest) do
    here = for n <- 2..longest, name = names[Enum.take(tokens, n)], do: name
    Enum.uniq(here) ++ names_in(rest, names, longest)
  end

  defp tokens(text) do
    ~r/[\p{L}0-9'’-]+/u
    |> Regex.scan(text)
    |> Enum.map(fn [word] ->
      word |> String.replace("’", "'") |> String.replace_suffix("'s", "")
    end)
  end
end
