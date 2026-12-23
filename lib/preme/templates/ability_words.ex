defmodule Preme.Templates.AbilityWords do
  @moduledoc """
  Closed CR 207.2c ability-word table (2026-11-06 Comprehensive Rules).

  Ability words have no rules meaning (CR 207.2c). Called by
  `Preme.Templates.Normalizer` during line normalization to strip a leading
  `<AbilityWord> — ` prefix strictly when `<AbilityWord>` appears in CR 207.2c,
  leaving modal headers such as `"Choose one —"` untouched.
  """

  use Preme.Templates.ClauseRecorder, functions: [:strip_prefix]

  # Exact CR 207.2c list from data/rules/MagicCompRules.txt (effective 2026-11-06).
  @ability_words [
    "adamant",
    "addendum",
    "alliance",
    "battalion",
    "battlefront",
    "bloodrush",
    "celebration",
    "channel",
    "chroma",
    "cohort",
    "constellation",
    "converge",
    "council's dilemma",
    "council’s dilemma",
    "coven",
    "delirium",
    "descend 4",
    "descend 8",
    "disappear",
    "domain",
    "eerie",
    "eminence",
    "enrage",
    "fateful hour",
    "fathomless descent",
    "federation",
    "ferocious",
    "flurry",
    "formidable",
    "grandeur",
    "hellbent",
    "heroic",
    "imprint",
    "infusion",
    "inspired",
    "join forces",
    "kinship",
    "landfall",
    "lieutenant",
    "magecraft",
    "metalcraft",
    "morbid",
    "opus",
    "pack tactics",
    "paradox",
    "parley",
    "radiance",
    "raid",
    "rally",
    "renew",
    "repartee",
    "revolt",
    "rulebreaker",
    "secret council",
    "seek out",
    "spell mastery",
    "strange new worlds",
    "strive",
    "survival",
    "sweep",
    "tempting offer",
    "threshold",
    "undergrowth",
    "valiant",
    "vivid",
    "void",
    "will of the council"
  ]

  @prefix_regex (
                  alt =
                    @ability_words
                    |> Enum.sort_by(&(-String.length(&1)))
                    |> Enum.map_join("|", &Regex.escape/1)

                  Regex.compile!("\\A(?i:" <> alt <> ") — ")
                )

  @doc """
  Returns the sorted CR 207.2c ability-word list and compiled prefix regex
  source for the compiler manifest.
  """
  @spec manifest_tables() :: map()
  def manifest_tables do
    %{
      ability_words: Enum.sort(@ability_words),
      prefix_regex: Regex.source(@prefix_regex)
    }
  end

  @doc """
  Strips a leading CR 207.2c `<AbilityWord> — ` prefix (case-insensitive) from
  `text`, returning `text` unchanged when no recognized ability word leads it.
  """
  @spec strip_prefix(String.t()) :: String.t()
  def strip_prefix(text) when is_binary(text) do
    Regex.replace(@prefix_regex, text, "")
  end
end
