defmodule Preme.Templates.WordFilter do
  @moduledoc """
  Rules out the templates that cannot match a text, before their regexes run.

  A library has hundreds of patterns, and almost none of them match a given line. A pattern's
  literal words ("destroy", "instead") must all be in any text it matches. So the text is split
  into words once, and a pattern with a word that is not among them is skipped. What is left is
  tried as before: the filter never decides that a pattern matches.

  Words are runs of ASCII letters, in lower case.
  """

  @type words :: MapSet.t(String.t())

  @doc "The words of `text`."
  @spec words(String.t()) :: words()
  def words(text) when is_binary(text) do
    text
    |> String.downcase(:ascii)
    |> then(&Regex.split(~r/[^a-z]+/, &1, trim: true))
    |> MapSet.new()
  end

  @doc """
  The words every match of a pattern must contain, longest first.

  `parts` is the pattern in order, each part `{:literal, text}` or `:slot`. A word that touches a
  slot is left out, since the slot's text could extend it ("{n:number}th"). So is one that ends
  the pattern, unless `anchor_end?` says that the match ends there too.
  """
  @spec required_words([{:literal, String.t()} | :slot], boolean()) :: [String.t()]
  def required_words(parts, anchor_end?) when is_list(parts) do
    last = length(parts) - 1

    parts
    |> Enum.with_index()
    |> Enum.flat_map(fn
      {{:literal, text}, idx} -> bounded_words(text, idx == 0, idx == last and anchor_end?)
      {:slot, _idx} -> []
    end)
    |> Enum.uniq()
    |> Enum.sort_by(&(-byte_size(&1)))
  end

  defp bounded_words(text, start_bounded?, end_bounded?) do
    text = String.downcase(text, :ascii)
    size = byte_size(text)

    for [{start, len}] <- Regex.scan(~r/[a-z]+/, text, return: :index),
        start > 0 or start_bounded?,
        start + len < size or end_bounded?,
        do: binary_part(text, start, len)
  end

  @doc "False if a pattern from `Slots.compile_pattern/4` cannot match a text with these words."
  @spec may_match?(map(), words()) :: boolean()
  def may_match?(%{required_words: required}, words),
    do: Enum.all?(required, &MapSet.member?(words, &1))

  def may_match?(_compiled, _words), do: true

  @doc """
  The entries (clauses, abilities or prefixes) of which some pattern may match `text`, or the
  start of it, in their own order.
  """
  @spec candidates([map()], String.t()) :: [map()]
  def candidates(entries, text) when is_list(entries) and is_binary(text) do
    words = words(text)
    Enum.filter(entries, &entry_may_match?(&1, words))
  end

  defp entry_may_match?(%{compiled: compiled} = entry, words) do
    may_match?(compiled, words) or
      no_dot_may_match?(Map.get(entry, :compiled_no_dot), words) or
      Enum.any?(Map.get(entry, :compiled_alts, []), &may_match?(&1, words))
  end

  defp no_dot_may_match?(nil, _words), do: false
  defp no_dot_may_match?(compiled, words), do: may_match?(compiled, words)
end
