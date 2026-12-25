defmodule Preme.Templates.CardPredicates do
  @moduledoc """
  Single canonical owner of repeated card-zone predicate meanings for the PREME
  template compiler (`Preme.Templates.Slots`).

  Each phrase maps canonically to its flat conjunct list (`conjuncts/1`):

    * the nine CR 205.2a card types (`artifact`, `battle`, `creature`,
      `enchantment`, `instant`, `kindred`, `land`, `planeswalker`, `sorcery`)
      map to `[{:type, atom}]`,
    * compound conjunctions (`"basic land"`, `"artifact creature"`) map to
      their ordered multi-element conjunct list,
    * disjunctions, negations, and qualities (`"instant or sorcery"`,
      `"creature or land"`, `"artifact or creature"`,
      `"artifact or enchantment"`, `"nonland"`, `"noncreature"`, `"colorless"`)
      map to a single-element list,
    * `"permanent"` maps to `[:permanent_card]` (CR 110.4a permanent card in a
      card zone, already implying `:card`).

  `fetch/1` and `fetch!/1` project any phrase to a single predicate AST (unwrapping
  single-element lists and wrapping multi-element lists in `{:and, list}`), while
  `conjuncts/1` and `conjuncts!/1` expose the flat conjunct list so callers that
  splice conjuncts directly under `:card` (such as discard costs and
  `:cycling_type`) preserve flat conjunctions without duplicating predicate
  definitions.

  ## Contrast with battlefield permanents and discard-cost permanent enumeration

    * On the battlefield (CR 110.1), `Preme.Templates.PermanentNouns` maps
      unrestricted `"permanent"` to `[]` (any permanent on the battlefield,
      with zero card-type conjuncts).
    * In hand, library, and graveyard card zones (CR 110.4a), `"permanent"`
      denotes a card with at least one permanent card type:
      `[:artifact, :battle, :creature, :enchantment, :land, :planeswalker]`.
      Hand/library slots (`:look_reveal_card_filter`, `:choose_hand_card`,
      `:choose_hand_cards_plural`) emit `:permanent_card`, whereas discard costs
      enumerate `permanent_card_types_predicate/0` (explicit six-type `:or`
      including `:battle`) under `:card`. Both encodings live here so that
      distinction stays explicit and preserved.

  Position-specific wording restrictions, articles, `:card` wrapping, `:other`
  self-exclusion, color prefixes, quantities, random tags, subtype fallbacks,
  zone wrappers, and capitalization rules belong to each calling slot in
  `Preme.Templates.Slots`.
  """

  @colored_pred Preme.QualityPredicates.colored()

  # CR 205.2a: All nine card types accepted by card-type filters.
  @card_types %{
    "artifact" => :artifact,
    "battle" => :battle,
    "creature" => :creature,
    "enchantment" => :enchantment,
    "instant" => :instant,
    "kindred" => :kindred,
    "land" => :land,
    "planeswalker" => :planeswalker,
    "sorcery" => :sorcery
  }

  # CR 110.4a: The six permanent card types in canonical order (including :battle).
  @permanent_card_types [:artifact, :battle, :creature, :enchantment, :land, :planeswalker]
  @permanent_card_types_pred {:or, Enum.map(@permanent_card_types, &{:type, &1})}

  @type_conjuncts Map.new(@card_types, fn {k, atom} -> {k, [{:type, atom}]} end)

  @compound_conjuncts %{
    "basic land" => [{:supertype, :basic}, {:type, :land}],
    "artifact creature" => [{:type, :artifact}, {:type, :creature}],
    "creature or land" => [{:or, [{:type, :creature}, {:type, :land}]}],
    "instant or sorcery" => [{:or, [{:type, :instant}, {:type, :sorcery}]}],
    "artifact or creature" => [{:or, [{:type, :artifact}, {:type, :creature}]}],
    "artifact or enchantment" => [{:or, [{:type, :artifact}, {:type, :enchantment}]}],
    "nonland" => [{:not, {:type, :land}}],
    "noncreature" => [{:not, {:type, :creature}}],
    "colorless" => [{:not, @colored_pred}],
    "permanent" => [:permanent_card]
  }

  @all_conjuncts Map.merge(@type_conjuncts, @compound_conjuncts)

  @all_predicates Map.new(@all_conjuncts, fn
                    {k, [single]} -> {k, single}
                    {k, many} -> {k, {:and, many}}
                  end)

  @doc "Returns the nine CR 205.2a card type names mapped to their type atoms."
  @spec card_types() :: %{String.t() => atom()}
  def card_types, do: @card_types

  @doc "Returns the six CR 110.4a permanent card type atoms in canonical order (including `:battle`)."
  @spec permanent_card_types() :: [atom()]
  def permanent_card_types, do: @permanent_card_types

  @doc """
  Returns the explicit six-type disjunction covering all CR 110.4a permanent
  card types (including `:battle`), used where callers enumerate permanent card
  types under `:card` (such as discard costs) rather than emitting
  `:permanent_card`.
  """
  @spec permanent_card_types_predicate() :: term()
  def permanent_card_types_predicate, do: @permanent_card_types_pred

  @doc "Returns all canonical card predicate phrases mapped to their single predicate ASTs."
  @spec all_predicates() :: %{String.t() => term()}
  def all_predicates, do: @all_predicates

  @doc "Returns all canonical card predicate phrases mapped to their flat conjunct lists."
  @spec all_conjuncts() :: %{String.t() => [term()]}
  def all_conjuncts, do: @all_conjuncts

  @doc "Fetches the single predicate AST for `phrase`."
  @spec fetch(String.t()) :: {:ok, term()} | :error
  def fetch(phrase) when is_binary(phrase), do: Map.fetch(@all_predicates, phrase)
  def fetch(_), do: :error

  @doc "Fetches the single predicate AST for `phrase`, raising `KeyError` if unknown."
  @spec fetch!(String.t()) :: term()
  def fetch!(phrase) when is_binary(phrase), do: Map.fetch!(@all_predicates, phrase)

  @doc "Fetches the flat conjunct list for `phrase`."
  @spec conjuncts(String.t()) :: {:ok, [term()]} | :error
  def conjuncts(phrase) when is_binary(phrase), do: Map.fetch(@all_conjuncts, phrase)
  def conjuncts(_), do: :error

  @doc "Fetches the flat conjunct list for `phrase`, raising `KeyError` if unknown."
  @spec conjuncts!(String.t()) :: [term()]
  def conjuncts!(phrase) when is_binary(phrase), do: Map.fetch!(@all_conjuncts, phrase)

  @doc """
  Fetches the single predicate AST for `phrase` only if `phrase` is listed in
  `allowed_phrases`.
  """
  @spec fetch_allowed(String.t(), [String.t()]) :: {:ok, term()} | :error
  def fetch_allowed(phrase, allowed_phrases)
      when is_binary(phrase) and is_list(allowed_phrases) do
    if phrase in allowed_phrases, do: Map.fetch(@all_predicates, phrase), else: :error
  end

  def fetch_allowed(_, _), do: :error

  @doc """
  Fetches the flat conjunct list for `phrase` only if `phrase` is listed in
  `allowed_phrases`.
  """
  @spec conjuncts_allowed(String.t(), [String.t()]) :: {:ok, [term()]} | :error
  def conjuncts_allowed(phrase, allowed_phrases)
      when is_binary(phrase) and is_list(allowed_phrases) do
    if phrase in allowed_phrases, do: Map.fetch(@all_conjuncts, phrase), else: :error
  end

  def conjuncts_allowed(_, _), do: :error

  @doc """
  Builds a deterministic regex alternation for `phrases`, verifying at call
  time that every entry is defined in `Preme.Templates.CardPredicates`
  (longest first).
  """
  @spec regex_alternation([String.t()]) :: String.t()
  def regex_alternation(phrases) when is_list(phrases) and phrases != [] do
    Enum.each(phrases, &conjuncts!/1)

    phrases
    |> Enum.uniq()
    |> Enum.sort_by(&{-String.length(&1), &1})
    |> Enum.map_join("|", &Regex.escape/1)
  end
end
