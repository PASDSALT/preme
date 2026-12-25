defmodule Preme.Templates.PermanentNouns do
  @moduledoc """
  Single canonical owner of repeated singular permanent noun meanings for the
  PREME template compiler (`Preme.Templates.Slots` and
  `Preme.Templates.AmountGrammar`).

  Each noun maps to the list of type or negation conjuncts appended to
  `:permanent`:

    * `"permanent"` maps to `[]` (unrestricted permanent — zero extra conjuncts),
    * typed permanent nouns map to `[{:type, atom}]`,
    * compound permanent nouns map to their canonical single-conjunct list
      (disjunction or negation).

  Returning `{:ok, []}` for unrestricted `"permanent"` and `:error` for a
  missing or invalid noun prevents conflating an unrestricted permanent with
  an unknown word (no `nil` sentinel).

  Position-specific wording restrictions, articles, source exclusion (`:other`),
  controller scope, token restrictions, choice scope, and trigger wrappers
  belong to each calling slot rather than this module.
  """

  @core_nouns %{
    "artifact" => [{:type, :artifact}],
    "creature" => [{:type, :creature}],
    "enchantment" => [{:type, :enchantment}],
    "land" => [{:type, :land}],
    "planeswalker" => [{:type, :planeswalker}],
    "permanent" => []
  }

  @compound_nouns %{
    "nonland permanent" => [{:not, {:type, :land}}],
    "artifact or creature" => [{:or, [{:type, :artifact}, {:type, :creature}]}],
    "artifact or enchantment" => [{:or, [{:type, :artifact}, {:type, :enchantment}]}]
  }

  @all_nouns Map.merge(@core_nouns, @compound_nouns)
  @core_noun_names @core_nouns |> Map.keys() |> Enum.sort()

  @doc "Returns the six core singular permanent nouns mapped to their extra conjunct lists."
  @spec core_nouns() :: %{String.t() => [term()]}
  def core_nouns, do: @core_nouns

  @doc "Returns the repeated compound singular permanent nouns mapped to their extra conjunct lists."
  @spec compound_nouns() :: %{String.t() => [term()]}
  def compound_nouns, do: @compound_nouns

  @doc "Returns all canonical singular permanent nouns (core and compound)."
  @spec all_nouns() :: %{String.t() => [term()]}
  def all_nouns, do: @all_nouns

  @doc "Returns the sorted list of the six core singular permanent noun strings."
  @spec core_noun_names() :: [String.t()]
  def core_noun_names, do: @core_noun_names

  @doc """
  Fetches the extra conjunct list for any known permanent noun.

  Returns `{:ok, []}` for unrestricted `"permanent"`, `{:ok, [pred]}` for typed
  or compound nouns, and `:error` for missing or invalid nouns.
  """
  @spec fetch(String.t()) :: {:ok, [term()]} | :error
  def fetch(noun) when is_binary(noun), do: Map.fetch(@all_nouns, noun)
  def fetch(_), do: :error

  @doc "Fetches the extra conjunct list for `noun`, raising `KeyError` if unknown."
  @spec fetch!(String.t()) :: [term()]
  def fetch!(noun) when is_binary(noun), do: Map.fetch!(@all_nouns, noun)

  @doc "Fetches the extra conjunct list for one of the six core permanent nouns."
  @spec fetch_core(String.t()) :: {:ok, [term()]} | :error
  def fetch_core(noun) when is_binary(noun), do: Map.fetch(@core_nouns, noun)
  def fetch_core(_), do: :error

  @doc "Fetches the extra conjunct list for a core permanent noun, raising `KeyError` if unknown."
  @spec fetch_core!(String.t()) :: [term()]
  def fetch_core!(noun) when is_binary(noun), do: Map.fetch!(@core_nouns, noun)

  @doc """
  Fetches the extra conjunct list for `noun` only if `noun` is explicitly listed
  in `allowed_nouns`.

  Returns `{:ok, []}` for unrestricted `"permanent"` when allowed, `{:ok, [pred]}`
  for allowed typed/compound nouns, and `:error` for restricted, missing, or
  invalid nouns.
  """
  @spec fetch_allowed(String.t(), [String.t()]) :: {:ok, [term()]} | :error
  def fetch_allowed(noun, allowed_nouns) when is_binary(noun) and is_list(allowed_nouns) do
    if noun in allowed_nouns, do: Map.fetch(@all_nouns, noun), else: :error
  end

  def fetch_allowed(_, _), do: :error

  @doc """
  Builds a deterministic regex alternation for `nouns`, verifying that every
  entry is defined in `Preme.Templates.PermanentNouns` (longest first).
  """
  @spec regex_alternation([String.t()]) :: String.t()
  def regex_alternation(nouns) when is_list(nouns) and nouns != [] do
    Enum.each(nouns, &fetch!/1)

    nouns
    |> Enum.uniq()
    |> Enum.sort_by(&{-String.length(&1), &1})
    |> Enum.map_join("|", &Regex.escape/1)
  end

  @doc "Builds the deterministic regex alternation for all six core permanent nouns."
  @spec core_regex_alternation() :: String.t()
  def core_regex_alternation, do: regex_alternation(@core_noun_names)
end
