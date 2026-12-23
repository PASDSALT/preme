defmodule Preme.Templates do
  @moduledoc """
  Public facade for the PREME YAML template library.

  Loads pure YAML templates from `templates/` (keeping card-text patterns out
  of `lib/`), normalizes raw `oracle_text` into 1-based line-numbered abilities
  (`Preme.Templates.Normalizer`), compiles every ability deterministically into
  validated `Preme.IR` fragments (`Preme.Templates.Matcher`), and fails loudly
  whenever any ability on a card or token is unmatched.

  Also exposes independent CR 100.2a deck-construction rule extraction
  (`extract_deck_rules/3`), template-library integrity checks (`check/2`), and
  *Foundations* corpus coverage reporting (`coverage/3`).

  ## Example

      lib = Preme.Templates.load!()
      {:ok, abilities} = Preme.Templates.compile(oracle_text, card_info, lib)
  """

  alias Preme.CardDefinition
  alias Preme.IR
  alias Preme.Templates.Checker
  alias Preme.Templates.Coverage
  alias Preme.Templates.Loader
  alias Preme.Templates.Loader.Library
  alias Preme.Templates.Matcher
  alias Preme.Templates.Normalizer

  @doc "Returns the default directory containing the YAML template library (`<root>/templates`)."
  @spec default_dir(Path.t()) :: Path.t()
  def default_dir(root \\ File.cwd!()), do: Path.join(root, "templates")

  @doc """
  Loads and pre-compiles the YAML template library from `dir` (defaults to
  `default_dir/0`). Returns `{:ok, library}` or `{:error, reason}`.
  """
  @spec load(Path.t()) :: {:ok, Library.t()} | {:error, term()}
  def load(dir \\ default_dir()), do: Loader.load(dir)

  @doc """
  Loads and pre-compiles the YAML template library from `dir` (defaults to
  `default_dir/0`), raising `RuntimeError` on failure.
  """
  @spec load!(Path.t()) :: Library.t()
  def load!(dir \\ default_dir()) do
    case load(dir) do
      {:ok, lib} -> lib
      {:error, reason} -> raise "Failed to load template library from #{dir}: #{inspect(reason)}"
    end
  end

  @doc """
  Returns version and content-digest metadata (`%{schema_version, library_version, digest}`)
  for a loaded `%Preme.Templates.Loader.Library{}`.
  """
  @spec version(Library.t()) :: map()
  def version(%Library{} = lib) do
    %{
      schema_version: lib.schema_version,
      library_version: lib.library_version,
      digest: lib.digest
    }
  end

  @doc """
  Normalizes and compiles a card or token's raw `oracle_text` against `library`.

  Returns `{:ok, compiled_abilities}` iff every normalized ability matches
  completely; otherwise halts on the first unmatched ability with
  `{:unsupported, {:unmatched_ability, line, normalized_text}}`.
  """
  @spec compile(String.t() | nil, CardDefinition.t() | map(), Library.t()) ::
          {:ok, [map()]} | {:unsupported, term()}
  def compile(oracle_text, card_info, %Library{} = library) do
    norm_abilities = Normalizer.normalize(oracle_text, card_info)
    types = Map.get(card_info, :types, [])
    spell_card? = :instant in types or :sorcery in types
    options = Matcher.card_options(norm_abilities, spell_card?)

    Enum.reduce_while(norm_abilities, {:ok, []}, fn ab, {:ok, acc} ->
      case Matcher.match_with_reason(library, ab, options) do
        {:ok, compiled, _meta} ->
          {:cont, {:ok, acc ++ [compiled]}}

        {:invalid_ability, reason} ->
          {:halt, {:unsupported, {:invalid_ability, ab.line, ab.text, reason}}}

        :nomatch ->
          {:halt, {:unsupported, {:unmatched_ability, ab.line, ab.text}}}
      end
    end)
  end

  @doc """
  CR 100.2a: Extracts every deck-construction copy-limit rule stated in `oracle_text`
  independently of whether the card's other ability lines compile.

  Returns `{rules, unreadable}`:
    * `rules` — the `{:any_number_in_deck, name}` / `{:max_in_deck, name, limit}` rules matched by
      the library's `:deck_rule` templates;
    * `unreadable` — 1-based `{line, normalized_text}` pairs for every line that states a
      deck-construction copy-limit rule (matching `@deck_rule_candidate_regex`) but matched no
      `:deck_rule` template, or matched more than one.

  A caller that receives a non-empty `unreadable` list must not read the card's copy limit as the
  default four copies, nor as unlimited: the card's own limit is unknown.

  The fast path returns `{[], []}` without normalizing when the text mentions no deck at all, so
  loading a whole Scryfall bulk file costs no extra normalization per card.
  """
  @spec extract_deck_rules(String.t() | nil, CardDefinition.t() | map(), Library.t()) ::
          {[IR.Op.deck_rule()], [{pos_integer(), String.t()}]}
  def extract_deck_rules(oracle_text, card_info, %Library{} = library)
      when is_binary(oracle_text) or is_nil(oracle_text) do
    cond do
      oracle_text in [nil, ""] ->
        {[], []}

      deck_free_text?(oracle_text, library) ->
        {[], []}

      true ->
        oracle_text
        |> Normalizer.normalize(card_info)
        |> collect_deck_rules(library)
    end
  end

  # Fast path: when every `:deck_rule` template speaks of a deck and the card's text never says
  # "deck", no line can state a copy limit.
  defp deck_free_text?(oracle_text, %Library{abilities: abilities}) do
    deck_templates_mention_deck? =
      Enum.all?(abilities, fn entry ->
        entry.kind != :deck_rule or String.contains?(String.downcase(entry.pattern), "deck")
      end)

    deck_templates_mention_deck? and not Regex.match?(~r/\bdeck\b/iu, oracle_text)
  end

  defp collect_deck_rules(norm_abilities, library) do
    {rules, unreadable} =
      Enum.reduce(norm_abilities, {[], []}, fn ab, {rules, unreadable} ->
        case deck_rule_result(ab, library) do
          {:rule, rule} -> {[rule | rules], unreadable}
          :unreadable -> {rules, [{ab.line, ab.text} | unreadable]}
          :ignore -> {rules, unreadable}
        end
      end)

    {Enum.reverse(rules), Enum.reverse(unreadable)}
  end

  # A line that states no readable copy limit is unreadable when it states one at all: a copy
  # limit no template covers, or two that both cover it.
  defp deck_rule_result(ab, library) do
    case Matcher.match_deck_rule(library, ab) do
      {:ok, %{rule: rule}, _meta} -> if deck_rule?(rule), do: {:rule, rule}, else: :unreadable
      :ambiguous -> :unreadable
      _ -> if deck_rule_candidate?(ab.text), do: :unreadable, else: :ignore
    end
  end

  defp deck_rule?({:any_number_in_deck, name}) when is_binary(name), do: true

  defp deck_rule?({:max_in_deck, name, limit}) when is_binary(name) and is_integer(limit),
    do: true

  defp deck_rule?(_), do: false

  # A deck-construction line that states a copy limit in some wording no `:deck_rule` template
  # covers yet. Companion restrictions ("Companion — Your starting deck contains ..."), draft
  # reveals ("Before you shuffle your deck ...") and "as you create your deck" text are not copy
  # limits and do not match.
  @deck_rule_candidate_regex ~r/(?:\b(?:a|your)\s+deck\s+(?:can|can't|cannot|may|must)\b|\b(?:can|can't|cannot|may)\s+have\b.*\bin\s+(?:a|your)\s+deck\b)/iu

  @doc false
  @spec deck_rule_candidate?(String.t()) :: boolean()
  def deck_rule_candidate?(text) when is_binary(text),
    do: Regex.match?(@deck_rule_candidate_regex, text)

  def deck_rule_candidate?(_), do: false

  @doc """
  Runs all template-library integrity, validation, and hygiene checks via
  `Preme.Templates.Checker.check_all/2` against `library` and the decoded
  *Foundations* `fdn.json` dataset.
  """
  @spec check(Library.t(), map()) :: :ok | {:error, [Checker.check_error()]}
  def check(%Library{} = library, fdn), do: Checker.check_all(library, fdn)

  @doc """
  Computes the *Foundations* coverage report for `library` against the decoded
  `fdn.json` dataset (delegates to `Preme.Templates.Coverage.report/3`).
  """
  @spec coverage(Library.t(), map(), keyword()) :: map()
  def coverage(%Library{} = library, fdn, opts \\ []), do: Coverage.report(library, fdn, opts)
end
