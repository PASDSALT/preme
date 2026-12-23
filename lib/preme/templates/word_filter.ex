defmodule Preme.Templates.WordFilter do
  @moduledoc """
  Fast literal-word prefilter that rules out template patterns unable to match
  a normalized text before running their regexes.

  Every literal word in a pattern (such as `"destroy"` or `"instead"`) must
  appear in any text the pattern matches. `Preme.Templates.Slots.compile_pattern/4`
  precomputes each pattern's required words at load time via `required_words/2`,
  and `Preme.Templates.Matcher` splits candidate text into words once via
  `words/1` / `candidates/2` to skip impossible entries. The filter is strictly
  sound (it may allow false positives that the regex then rejects, but never
  discards a real match).

  Words are contiguous runs of lowercased ASCII letters (`[a-z]+`).
  """

  @typedoc "Set of lowercased ASCII letter runs extracted from a text."
  @type words :: MapSet.t(String.t())

  @doc "Extracts the `MapSet` of lowercased ASCII letter runs (`[a-z]+`) from `text`."
  @spec words(String.t()) :: words()
  def words(text) when is_binary(text) do
    text
    |> String.downcase(:ascii)
    |> then(&Regex.split(~r/[^a-z]+/, &1, trim: true))
    |> MapSet.new()
  end

  @doc """
  Computes the deduplicated list of lowercased ASCII words (ordered longest
  first by byte size) that any start-anchored match of `parts` must contain.

  `parts` is the parsed pattern sequence of `{:literal, text}` and `:slot`
  elements. Any word touching a `:slot` boundary is omitted because slot text
  could extend it (such as `"{n:number}th"`), and a word at the end of the
  final literal is omitted unless `anchor_end?` is `true`.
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

  @doc """
  Returns `false` if a compiled pattern map carries `:required_words` with any
  word absent from `words`, and `true` otherwise (including when
  `:required_words` is omitted).
  """
  @spec may_match?(map(), words()) :: boolean()
  def may_match?(%{required_words: required}, words),
    do: Enum.all?(required, &MapSet.member?(words, &1))

  def may_match?(_compiled, _words), do: true

  @doc """
  Filters template `entries` (clauses, abilities, or prefixes) to those whose
  `:compiled`, `:compiled_no_dot`, or `:compiled_alts` patterns may match
  `text`, preserving the original entry order.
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
