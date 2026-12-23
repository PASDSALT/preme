defmodule Preme.Templates.Normalizer do
  @moduledoc """
  Splits and normalizes raw Scryfall `oracle_text` into 1-based line-numbered
  ability units for `Preme.Templates.Matcher`.

  ## Pipeline

    1. Split raw `oracle_text` on newlines, drop blank lines, and assign
       1-based line numbers *before* stripping reminder text so line numbers
       remain aligned with printed paragraphs even when an earlier line is
       reminder-only (such as basic land mana text or hybrid reminders).
    2. Group consecutive modal bullet lines (`• ...`) onto their preceding
       header line as a single `%NormalizedAbility{}` keeping the header's
       1-based line number.
    3. Strip parenthesized reminder text (CR 207.2), CR 207.2c ability words
       (`Preme.Templates.AbilityWords.strip_prefix/1`), and CR 207.2d flavor
       words (on top-level lines, Saga chapter lines, and non-anchor modal
       bullet lines — preserving CR 614.12c entry-choice labels), then drop
       lines that become empty.
    4. Normalize self-references across unquoted and `"..."` quoted spans:
       * Unquoted spans mask literal-name contexts (`"named <Name>"`,
         `"create <Name>, a(n)"`, `"name(s) is/are <Name>"`,
         `"meld [them] into <Name>"`, and declared token names extending the
         card's own name), rewrite the card's full name and CR 201.5c
         shortened legendary names to `{SELF}` (avoiding subtype-position
         collisions), rewrite `this <noun>` phrases built from generic object
         nouns plus the card's types/subtypes to `{SELF}`, and normalize
         legendary third-person pronouns to `it`/`its`/`itself`/`it's`.
       * Quoted spans rewrite the card's own full/shortened name to `{SELF}`
         when the preceding unquoted clause grants the ability to `{SELF}`
         (CR 201.5), or to `{GRANTOR}` when granting to another object
         (CR 201.5a).
  """

  alias Preme.Subtypes
  alias Preme.Templates.AbilityWords
  alias Preme.Templates.CreatureTypes

  use Preme.Templates.ClauseRecorder,
    prefixes: ["normalize", "strip_", "short_legend", "self_granting", "rewrite_", "split_quoted"]

  defmodule NormalizedAbility do
    @moduledoc "A single normalized Oracle ability paragraph retaining its 1-based line number."

    @typedoc """
    Normalized ability paragraph:

      * `:line` — 1-based index of the header line in raw non-empty `oracle_text`
      * `:raw` — original raw text (header and bullets joined by `\\n` for modal groups)
      * `:text` — normalized text (header and bullets joined by `\\n` for modal groups)
      * `:bullets` — list of normalized bullet lines, or `nil` for non-modal abilities
    """
    @type t :: %__MODULE__{
            line: pos_integer(),
            raw: String.t(),
            text: String.t(),
            bullets: [String.t()] | nil
          }

    @enforce_keys [:line, :raw, :text]
    defstruct [:line, :raw, :text, bullets: nil]
  end

  # Generic object-zone nouns and permanent animation/bestow base types that always
  # refer to `{SELF}` after `"this "` (CR 201.5).
  @generic_self_ref_nouns [
    "permanent",
    "spell",
    "card",
    "token",
    "emblem",
    "creature",
    "land",
    "artifact",
    "enchantment",
    "planeswalker",
    "Aura",
    "Equipment"
  ]

  # Fallback self-reference noun list when card types/subtypes are not supplied
  # (for example, quoted granted abilities or minimal info maps without type fields).
  @self_ref_nouns [
    "creature",
    "land",
    "artifact",
    "enchantment",
    "planeswalker",
    "permanent",
    "spell",
    "card",
    "token",
    "emblem",
    "Aura",
    "Equipment",
    "Vehicle",
    "Saga",
    "Siege",
    "Spacecraft",
    "Planet",
    "Class",
    "Case",
    "Room"
  ]

  @self_ref_regex Regex.compile!(
                    "\\bthis\\s+(?:" <> Enum.join(@self_ref_nouns, "|") <> ")\\b",
                    "i"
                  )

  # Closed rules-bearing spaced em-dash prefixes that must NEVER be stripped as
  # CR 207.2d flavor words.
  @rules_dash_prefixes [
    "boast",
    "companion",
    "exhaust",
    "forecast",
    "max speed",
    "power-up",
    "solved",
    "to solve",
    "∞"
  ]

  @rules_dash_prefix_set MapSet.new(@rules_dash_prefixes)

  @legend_titles MapSet.new([
                   "Dr.",
                   "Captain",
                   "Commander",
                   "Lieutenant",
                   "Ensign",
                   "Professor",
                   "Major",
                   "General",
                   "Admiral",
                   "Sergeant",
                   "Inspector"
                 ])

  @non_short_first_words MapSet.new([
                           "The",
                           "A",
                           "An",
                           "Dr.",
                           "Captain",
                           "Commander",
                           "Lieutenant",
                           "Ensign",
                           "Professor",
                           "Major",
                           "General",
                           "Admiral",
                           "Sergeant",
                           "Inspector",
                           "King",
                           "Queen",
                           "Lord",
                           "Lady",
                           "Grand",
                           "High",
                           "Elder",
                           "Master",
                           "Great",
                           "Dark",
                           "Iron",
                           "Soul",
                           "Space",
                           "Old",
                           "New",
                           "Young",
                           "Ancient",
                           "First",
                           "Last",
                           "Black",
                           "White",
                           "Blue",
                           "Red",
                           "Green",
                           "Gold",
                           "Silver",
                           "Shadow",
                           "Blood",
                           "Death",
                           "Flame",
                           "Storm",
                           "Frost",
                           "Sun",
                           "Moon",
                           "Star",
                           "Sky",
                           "Sea",
                           "Stone",
                           "Steel",
                           "Wild",
                           "Mad",
                           "Evil",
                           "Good",
                           "True",
                           "False"
                         ])

  @card_type_words MapSet.new([
                     "creature",
                     "land",
                     "artifact",
                     "enchantment",
                     "planeswalker",
                     "battle",
                     "instant",
                     "sorcery",
                     "kindred",
                     "tribal",
                     "card",
                     "spell",
                     "token",
                     "permanent"
                   ])

  # CR 201.1: A card's name is printed text, so a proper name may begin with any
  # uppercase letter, not only ASCII ones.
  @proper_word "[\\p{Lu}][\\p{L}0-9'’-]*"
  @proper_conn "(?:of|the|and|in|on|to|for|from|a|an|at|by)"
  @proper_name_span @proper_word <>
                      "(?:(?: (?:" <>
                      @proper_conn <>
                      " )*|, (?:(?:the|and) )?)" <> @proper_word <> ")*"

  @named_span_regex Regex.compile!("(?i:\\bnamed)\\s+(" <> @proper_name_span <> ")", "u")
  @create_named_token_regex Regex.compile!(
                              "(?i:\\bcreates?)\\s+(" <> @proper_name_span <> "),\\s+(?:a|an)\\b",
                              "u"
                            )
  @name_is_span_regex Regex.compile!(
                        "(?i:\\bnames?\\s+(?:is|are))\\s+(" <> @proper_name_span <> ")",
                        "u"
                      )
  @meld_into_span_regex Regex.compile!(
                          "(?i:\\bmeld(?:\\s+them)?\\s+into)\\s+(" <> @proper_name_span <> ")",
                          "u"
                        )

  @subtype_follow_re "\\s+(?:creatures?|planeswalkers?|cards?|spells?|permanents?|tokens?|lands?|artifacts?|enchantments?)\\b"
  @subtype_lead_re "\\b(?:a|an|each|all|target|other|another)\\s+(?:(?:white|blue|black|red|green|colorless)\\s+)?"

  @possessive_her_heads [
    "owner's",
    "owner’s",
    "owner",
    "controller's",
    "controller’s",
    "controller",
    "power",
    "toughness",
    "loyalty",
    "name",
    "other",
    "additional",
    "mana",
    "base",
    "morph",
    "sneak",
    "ability",
    "abilities",
    "color",
    "colors",
    "type",
    "types",
    "subtype",
    "subtypes",
    "supertype",
    "supertypes",
    "activated",
    "triggered",
    "static"
  ]

  @possessive_her_regex Regex.compile!(
                          "\\b(H|h)er\\b(?=\\s+(?:" <>
                            Enum.join(@possessive_her_heads, "|") <> ")\\b)",
                          "u"
                        )

  @doc """
  Returns closed normalization tables (`self_ref_nouns`, `self_ref_regex`,
  `rules_dash_prefixes`) for the compiler manifest.
  """
  @spec manifest_tables() :: map()
  def manifest_tables do
    %{
      self_ref_nouns: @self_ref_nouns,
      self_ref_regex: Regex.source(@self_ref_regex),
      rules_dash_prefixes: @rules_dash_prefixes
    }
  end

  @doc """
  Normalizes a decoded line-based card or token map (`"name"`, `"type_line"`,
  `"lines"`) into `%{name, spell_card?, abilities}` for template checker,
  coverage, and scenario-gate reports.
  """
  def record(rec) do
    name = Map.get(rec, "name") || ""
    type_line = Map.get(rec, "type_line") || ""
    supertypes = if String.contains?(type_line, "Legendary"), do: [:legendary], else: []
    text = Enum.join(Map.get(rec, "lines") || [], "\n")

    %{
      name: name,
      spell_card?: String.contains?(type_line, ["Instant", "Sorcery"]),
      abilities: normalize(text, %{name: name, supertypes: supertypes, type_line: type_line})
    }
  end

  @doc """
  Normalizes `oracle_text` for a card or token described by `info` (a
  `%Preme.CardDefinition{}` or a map with atom or string keys for `:name`,
  `:supertypes`, `:types`, `:subtypes`, and/or `:type_line`).

  Returns `[]` for `nil` or `""`.
  """
  @spec normalize(String.t() | nil, map()) :: [NormalizedAbility.t()]
  def normalize(nil, _info), do: []
  def normalize("", _info), do: []

  def normalize(oracle_text, info) when is_binary(oracle_text) and is_map(info) do
    raw_lines =
      oracle_text
      |> String.split(~r/\r?\n/, trim: false)
      |> Enum.reject(&(&1 == ""))
      |> Enum.with_index(1)

    groups = group_modal_bullets(raw_lines)
    ctx = build_norm_ctx(info)

    Enum.flat_map(groups, &normalize_group(&1, ctx))
  end

  defp build_norm_ctx(info) do
    name = Map.get(info, :name) || Map.get(info, "name") || ""
    supertypes = Map.get(info, :supertypes) || Map.get(info, "supertypes") || []
    type_line = Map.get(info, :type_line) || Map.get(info, "type_line")

    legendary? =
      :legendary in supertypes or "Legendary" in supertypes or type_line_legendary?(type_line)

    self_ref_rx = build_self_ref_regex(info, type_line)

    %{
      name: name,
      legendary?: legendary?,
      short_names: short_legend_names(name, legendary?),
      self_ref_regex: self_ref_rx
    }
  end

  defp type_line_legendary?(tl) when is_binary(tl) do
    tl |> String.split("—", parts: 2) |> hd() |> String.contains?("Legendary")
  end

  defp type_line_legendary?(_), do: false

  defp build_self_ref_regex(info, type_line) do
    has_types? = Map.has_key?(info, :types) or Map.has_key?(info, "types")
    has_subtypes? = Map.has_key?(info, :subtypes) or Map.has_key?(info, "subtypes")
    has_tl? = is_binary(type_line) and String.trim(type_line) != ""

    if has_types? or has_subtypes? or has_tl? do
      card_nouns = extract_card_type_and_subtype_nouns(info, type_line)
      nouns = (@generic_self_ref_nouns ++ card_nouns) |> Enum.uniq_by(&String.downcase/1)

      alt =
        nouns
        |> Enum.sort_by(&(-String.length(&1)))
        |> Enum.map_join("|", &Regex.escape/1)

      Regex.compile!("\\bthis\\s+(?:" <> alt <> ")\\b", "i")
    else
      @self_ref_regex
    end
  end

  defp extract_card_type_and_subtype_nouns(info, type_line) do
    raw_nouns =
      if has_explicit_type_fields?(info),
        do: explicit_type_and_subtype_nouns(info),
        else: parse_type_line_nouns(type_line)

    Enum.reject(
      raw_nouns,
      &(String.downcase(&1) in ["legendary", "basic", "snow", "world", "ongoing"])
    )
  end

  defp has_explicit_type_fields?(info) do
    Map.has_key?(info, :types) or Map.has_key?(info, "types") or
      Map.has_key?(info, :subtypes) or Map.has_key?(info, "subtypes")
  end

  defp explicit_type_and_subtype_nouns(info) do
    types = Map.get(info, :types) || Map.get(info, "types") || []
    subtypes = Map.get(info, :subtypes) || Map.get(info, "subtypes") || []

    type_strs =
      Enum.flat_map(types, fn
        t when is_atom(t) -> [Atom.to_string(t)]
        t when is_binary(t) and t != "" -> [t]
        _ -> []
      end)

    subtype_strs = Enum.filter(subtypes, &(is_binary(&1) and &1 != ""))
    type_strs ++ subtype_strs
  end

  defp parse_type_line_nouns(tl) when is_binary(tl) do
    case String.split(tl, "—", parts: 2) do
      [left, right] ->
        left_tokens = String.split(left, ~r/\s+/, trim: true)

        right_tokens =
          right
          |> String.split(~r/\s+/, trim: true)
          |> CreatureTypes.merge_multiword_tokens()

        left_tokens ++ right_tokens

      [left] ->
        String.split(left, ~r/\s+/, trim: true)
    end
  end

  defp parse_type_line_nouns(_), do: []

  defp normalize_group({line_no, raw_header, raw_bullets}, ctx) do
    stripped_header =
      raw_header
      |> strip_reminder()
      |> AbilityWords.strip_prefix()
      |> strip_flavor_word()

    if stripped_header == "" and raw_bullets == [] do
      []
    else
      norm_header = normalize_line_text(stripped_header, ctx)

      [
        build_normalized_ability(
          line_no,
          raw_header,
          stripped_header,
          norm_header,
          raw_bullets,
          ctx
        )
      ]
    end
  end

  defp build_normalized_ability(line_no, raw_header, _stripped_header, norm_header, [], _ctx) do
    %NormalizedAbility{
      line: line_no,
      raw: raw_header,
      text: norm_header,
      bullets: nil
    }
  end

  defp build_normalized_ability(line_no, raw_header, stripped_header, norm_header, bullets, ctx) do
    anchor_header? = anchor_choice_header?(stripped_header)

    norm_bullets =
      Enum.map(bullets, fn b ->
        b
        |> strip_reminder()
        |> strip_bullet_flavor_word(anchor_header?)
        |> normalize_line_text(ctx)
      end)

    %NormalizedAbility{
      line: line_no,
      raw: Enum.join([raw_header | bullets], "\n"),
      text: Enum.join([norm_header | norm_bullets], "\n"),
      bullets: norm_bullets
    }
  end

  @doc """
  Strips CR 207.2 parenthesized reminder text and collapses surrounding
  whitespace (including spaces before `,`, `.`, `;`, and `:`).
  """
  @spec strip_reminder(String.t()) :: String.t()
  def strip_reminder(text) when is_binary(text) do
    text
    |> then(&Regex.replace(~r/\([^)]*\)/, &1, ""))
    |> collapse_whitespace()
  end

  @doc """
  Strips a leading CR 207.2d flavor word (`<Flavor> — `) from a top-level ability
  line or after a Saga chapter header (`<Chapters> — <Flavor> — `), preserving
  rules-bearing spaced-dash prefixes, unspaced keyword costs, modal headers,
  die-roll rows, table rows, and villainous choices.
  """
  @spec strip_flavor_word(String.t()) :: String.t()
  def strip_flavor_word(text) when is_binary(text) do
    case Regex.run(~r/\A([IVX]+(?:,\s*[IVX]+)*) — (.+)\z/u, text) do
      [_, chapters, rest] ->
        chapters <> " — " <> strip_single_flavor_prefix(rest)

      nil ->
        strip_single_flavor_prefix(text)
    end
  end

  defp strip_bullet_flavor_word(bullet, true), do: bullet

  defp strip_bullet_flavor_word("• " <> rest, false) do
    "• " <> strip_single_flavor_prefix(rest)
  end

  defp strip_bullet_flavor_word(bullet, false), do: bullet

  # CR 614.12c preserves the labels of an entry choice in subsequent bullets.
  defp anchor_choice_header?(header) when is_binary(header) do
    Regex.match?(~r/\AAs .+ enters, choose .+? or .+?\./i, header)
  end

  defp strip_single_flavor_prefix(text) do
    case String.split(text, " — ", parts: 2) do
      [prefix, body] when prefix != "" and body != "" ->
        if flavor_word_prefix?(prefix), do: body, else: text

      _ ->
        text
    end
  end

  # Reject rules-bearing prefixes, loyalty/mana headers, Prototype, table/die-roll rows,
  # villainous choices, and any prefix with an odd number of quotes (meaning `" — "`
  # occurred inside quoted text rather than at the top level).
  defp flavor_word_prefix?(prefix) do
    down = String.downcase(prefix)

    not MapSet.member?(@rules_dash_prefix_set, down) and
      not String.starts_with?(prefix, "+") and
      not String.starts_with?(prefix, "{") and
      not String.starts_with?(prefix, "Prototype ") and
      not String.contains?(prefix, "|") and
      not Regex.match?(~r/\A[IVX]+(?:,\s*[IVX]+)*\z/, prefix) and
      not Regex.match?(~r/\A\d+(?:\s+or\s+\d+)?\z/i, prefix) and
      not Regex.match?(~r/faces a villainous choice\z/i, prefix) and
      rem(length(String.split(prefix, "\"")) - 1, 2) == 0
  end

  @doc """
  Returns the longest CR 201.5c shortened legendary name candidate when
  `legendary?` is `true`, or `nil` if none applies.
  """
  @spec short_legend_name(String.t(), boolean()) :: String.t() | nil
  def short_legend_name(name, legendary?) do
    List.first(short_legend_names(name, legendary?))
  end

  @doc """
  Computes all CR 201.5c shortened legendary name candidates (comma stems,
  `" of "`/`" and the "`/`" the "` stems, title-plus-surname forms, royal
  numeral stems, and filtered first-word stems), deduplicated and ordered
  longest-first by byte size when `legendary?` is `true` (or `[]` otherwise).
  """
  @spec short_legend_names(String.t(), boolean()) :: [String.t()]
  def short_legend_names(_name, false), do: []
  def short_legend_names("", true), do: []

  def short_legend_names(name, true) when is_binary(name) do
    comma_stem =
      if String.contains?(name, ",") do
        name |> String.split(",", parts: 2) |> hd() |> String.trim()
      else
        nil
      end

    primary = primary_legend_stem(name, comma_stem)
    titled = titled_legend_candidates(comma_stem || name)
    first_word = first_word_legend_candidate(name, comma_stem, primary, titled)

    ([primary] ++ titled ++ [first_word])
    |> Enum.reject(&(is_nil(&1) or &1 == "" or &1 == name))
    |> Enum.uniq()
    |> Enum.sort_by(&{-byte_size(&1), &1})
  end

  defp primary_legend_stem(_name, comma_stem) when is_binary(comma_stem) and comma_stem != "" do
    comma_stem
  end

  defp primary_legend_stem(name, _comma_stem) do
    cond do
      String.contains?(name, " of ") ->
        name |> String.split(" of ", parts: 2) |> hd() |> String.trim()

      String.contains?(name, " and the ") ->
        name |> String.split(" and the ", parts: 2) |> hd() |> String.trim()

      String.contains?(name, " the ") ->
        name |> String.split(" the ", parts: 2) |> hd() |> String.trim()

      true ->
        nil
    end
  end

  defp titled_legend_candidates(base) when is_binary(base) do
    tokens = String.split(base, ~r/\s+/, trim: true)

    title_last =
      case tokens do
        [title | rest] when length(rest) >= 2 ->
          if MapSet.member?(@legend_titles, title) do
            [title <> " " <> List.last(rest)]
          else
            []
          end

        _ ->
          []
      end

    royal_numeral =
      case Regex.run(
             ~r/\A(King|Queen|Lord|Lady)\s+([\p{Lu}][\p{L}'’-]+)\s+[IVXLCDM]+\z/u,
             base
           ) do
        [_, title, first] -> [title <> " " <> first]
        _ -> []
      end

    title_last ++ royal_numeral
  end

  defp first_word_legend_candidate(name, nil, nil, []) do
    case String.split(name, ~r/\s+/, trim: true) do
      [first | [_ | _]] ->
        if valid_first_word_legend_short?(first), do: first, else: nil

      _ ->
        nil
    end
  end

  defp first_word_legend_candidate(_name, _comma, _primary, _titled), do: nil

  defp valid_first_word_legend_short?(word) do
    not String.contains?(word, ".") and
      String.length(String.replace(word, ~r/[^\p{L}]/u, "")) >= 3 and
      not String.ends_with?(word, "'s") and
      not String.ends_with?(word, "’s") and
      not MapSet.member?(@non_short_first_words, word) and
      not MapSet.member?(@card_type_words, String.downcase(word)) and
      not Subtypes.non_planeswalker_permanent_subtype?(word)
  end

  # --- Helpers ---

  defp group_modal_bullets(indexed_lines) do
    indexed_lines
    |> Enum.reduce([], &append_modal_line/2)
    |> Enum.reverse()
  end

  defp append_modal_line({text, line_no}, acc) do
    if String.starts_with?(String.trim_leading(text), "•") do
      attach_bullet(acc, text, line_no)
    else
      [{line_no, text, []} | acc]
    end
  end

  defp attach_bullet([{h_line, h_raw, bullets} | rest], text, _line_no),
    do: [{h_line, h_raw, bullets ++ [text]} | rest]

  defp attach_bullet([], text, line_no), do: [{line_no, text, []}]

  defp normalize_line_text(text, ctx) do
    ctx = Map.put(ctx, :declared_literal_names, extract_declared_literal_names(text, ctx))

    text
    |> split_quoted_spans()
    |> Enum.map_reduce("", fn
      {:unquoted, span}, prev ->
        rewritten = rewrite_unquoted(span, ctx)
        next_prev = next_unquoted_lead_in(prev, rewritten)
        {rewritten, next_prev}

      {:quoted, span}, prev_unquoted ->
        token = if self_granting_lead_in?(prev_unquoted), do: "{SELF}", else: "{GRANTOR}"
        {rewrite_quoted_name(span, ctx, token), prev_unquoted}
    end)
    |> elem(0)
    |> Enum.join("")
    |> collapse_whitespace()
  end

  # Only retain a declared token name as a line-wide literal mask when it strictly
  # extends one of this card's own names (a "<Self> Twin" or "<Self>'s Journal"
  # token) and is not a substring of any self-name (so a shorter declared name
  # cannot mask a longer name of the same card or of another card).
  defp extract_declared_literal_names(text, ctx) do
    self_names = Enum.reject([ctx.name | ctx.short_names], &(&1 in [nil, ""]))

    @create_named_token_regex
    |> Regex.scan(text, capture: :all_but_first)
    |> List.flatten()
    |> Enum.uniq()
    |> Enum.filter(fn lit_name ->
      Enum.any?(self_names, fn sn ->
        lit_name != sn and String.contains?(lit_name, sn)
      end) and not Enum.any?(self_names, &String.contains?(&1, lit_name))
    end)
    |> Enum.sort_by(&(-String.length(&1)))
  end

  # Preserve the preceding lead-in across bare conjunctions (e.g. `{SELF} gains "A" and "B"`)
  # so every quoted ability in a coordinated grant sees the same granting subject.
  defp next_unquoted_lead_in(prev, rewritten) when prev != "" do
    if Regex.match?(
         ~r/\A\s*(?:,\s*and|,\s*or|,|\band|\bor)(?:\s+(?:gains?|has|have)(?:\s+[a-z][a-z,\s-]*\band)?)?\s*\z/i,
         rewritten
       ),
       do: prev,
       else: rewritten
  end

  defp next_unquoted_lead_in(_prev, rewritten), do: rewritten

  # CR 201.5 vs CR 201.5a: When a permanent grants a quoted ability to itself
  # ("{SELF} gains \"...\"", "{SELF} gains flying, first strike, and \"...\"",
  # "If {SELF} is a Scout, it becomes ... and gains \"...\""),
  # its own name inside the quote refers to `{SELF}`. When granting to another object
  # ("Equipped creature has \"...\"", "When {SELF} enters, creatures you control gain \"...\"",
  # "except it has haste and \"...\""), its own name inside the quote refers to `{GRANTOR}`.
  defp self_granting_lead_in?(prev_unquoted) when is_binary(prev_unquoted) do
    sentence =
      prev_unquoted
      |> String.split(~r/[.!]\s*/)
      |> List.last()
      |> Kernel.||("")
      |> String.split(~r/:\s*/)
      |> List.last()
      |> Kernel.||("")
      |> String.trim_leading()

    case Regex.run(
           ~r/\A(.*)\b(?:gains?|has|have)(?:\s+[a-z][a-z,\s-]*\band)?\s*\z/is,
           sentence
         ) do
      [_, prefix] ->
        clauses = Regex.split(~r/,\s*/, String.trim_trailing(prefix))
        last_clause = clauses |> List.last() |> Kernel.||("") |> String.trim()

        prev_clause =
          if length(clauses) >= 2, do: clauses |> Enum.at(-2) |> String.trim(), else: ""

        self_granting_clauses?(prev_clause, last_clause)

      nil ->
        false
    end
  end

  defp self_granting_clauses?(prev_clause, last_clause) do
    cond do
      Regex.match?(~r/\A(?:then\s+)?(?:you may have\s+)?\{SELF\}(?![A-Za-z0-9_'])/i, last_clause) ->
        not Regex.match?(~r/\b(?:except|token|copy|target|another|other)\b/i, last_clause) and
          not Regex.match?(
            ~r/\{SELF\}\s+and\s+(?:other\s+|all\s+)?(?:creatures?|permanents?|artifacts?|enchantments?|lands?|planeswalkers?)\b/i,
            last_clause
          )

      Regex.match?(~r/\Ait\b/i, last_clause) ->
        Regex.match?(
          ~r/\A(?:if|when|whenever|as long as)\s+\{SELF\}(?![A-Za-z0-9_'])/i,
          prev_clause
        ) and
          not Regex.match?(
            ~r/\b(?:except|token|copy|target|create|another|other)\b/i,
            prev_clause <> " " <> last_clause
          ) and
          not Regex.match?(
            ~r/\b(?:a|an|that|each|any)\s+(?:creature|permanent|artifact|enchantment|land|planeswalker|card|player|opponent)\b/i,
            prev_clause
          )

      true ->
        false
    end
  end

  defp rewrite_quoted_name(span, ctx, token) do
    {masked, restore_map} =
      mask_protected_name_spans(span, Map.get(ctx, :declared_literal_names, []))

    rewritten =
      [ctx.name | ctx.short_names]
      |> Enum.reduce(masked, fn n, acc -> replace_name_with(acc, n, token) end)

    unmask_protected_spans(rewritten, restore_map)
  end

  defp split_quoted_spans(text) do
    # Alternates unquoted and "..." quoted segments cleanly.
    Regex.split(~r/("[^"]*")/, text, include_captures: true)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(fn part ->
      if String.starts_with?(part, "\"") and String.ends_with?(part, "\"") and
           byte_size(part) >= 2 do
        {:quoted, part}
      else
        {:unquoted, part}
      end
    end)
  end

  defp rewrite_unquoted(span, ctx) do
    {masked, restore_map} =
      mask_protected_name_spans(span, Map.get(ctx, :declared_literal_names, []))

    rewritten =
      [ctx.name | ctx.short_names]
      |> Enum.reduce(masked, fn n, acc -> replace_self_name(acc, n) end)
      |> then(&Regex.replace(ctx.self_ref_regex, &1, "{SELF}"))
      |> normalize_legendary_pronouns(ctx.legendary?)

    unmask_protected_spans(rewritten, restore_map)
  end

  # CR 201.5 / CR 707.9b / CR 701.42 / CR 712: Masks literal-name contexts
  # ("named <Name>", "create <Name>, a(n)", "name(s) is/are <Name>",
  # "meld [them] into <Name>", and any distinct token name declared earlier in
  # the same ability) so neither self-name replacement nor pronoun rewriting
  # corrupts literal names into `{SELF}` or `{GRANTOR}`.
  defp mask_protected_name_spans(text, extra_names) do
    regexes = [
      @named_span_regex,
      @create_named_token_regex,
      @name_is_span_regex,
      @meld_into_span_regex
    ]

    {masked, map} =
      Enum.reduce(regexes, {text, %{}}, fn rx, {cur_text, cur_map} ->
        mask_with_regex(cur_text, rx, map_size(cur_map), cur_map)
      end)

    Enum.reduce(extra_names, {masked, map}, fn lit_name, {cur_text, cur_map} ->
      rx = Regex.compile!("(?<![\\p{L}0-9{])" <> Regex.escape(lit_name) <> "(?![\\p{L}0-9])", "u")
      mask_with_regex(cur_text, rx, map_size(cur_map), cur_map)
    end)
  end

  defp mask_with_regex(text, regex, start_idx, acc_map) do
    matches = Regex.scan(regex, text, return: :index)

    {rev_parts, cursor, _next_idx, next_map} =
      Enum.reduce(matches, {[], 0, start_idx, acc_map}, fn match_spans, {parts, cur, idx, map} ->
        {pos, len} =
          case match_spans do
            [_full, {c_pos, c_len} | _] when c_pos >= 0 -> {c_pos, c_len}
            [{f_pos, f_len} | _] -> {f_pos, f_len}
          end

        if pos < cur do
          {parts, cur, idx, map}
        else
          prefix = binary_part(text, cur, pos - cur)
          matched = binary_part(text, pos, len)
          placeholder = "__PREME_MASK_#{idx}__"
          {[placeholder, prefix | parts], pos + len, idx + 1, Map.put(map, placeholder, matched)}
        end
      end)

    tail = binary_part(text, cursor, byte_size(text) - cursor)
    {IO.iodata_to_binary(Enum.reverse([tail | rev_parts])), next_map}
  end

  defp unmask_protected_spans(text, map) when map_size(map) == 0, do: text

  defp unmask_protected_spans(text, map) do
    Enum.reduce(map, text, fn {placeholder, original}, acc ->
      String.replace(acc, placeholder, original)
    end)
  end

  defp normalize_legendary_pronouns(text, false), do: text

  defp normalize_legendary_pronouns(text, true) do
    text
    |> then(&Regex.replace(~r/\b(H|h)e(['’]s)\b/u, &1, fn _, c, s -> cap_it(c) <> s end))
    |> then(&Regex.replace(~r/\b(S|s)he(['’]s)\b/u, &1, fn _, c, s -> cap_it(c) <> s end))
    |> then(&Regex.replace(~r/\b(H|h)imself\b/u, &1, fn _, c -> cap_it(c) <> "self" end))
    |> then(&Regex.replace(~r/\b(H|h)erself\b/u, &1, fn _, c -> cap_it(c) <> "self" end))
    |> then(&Regex.replace(@possessive_her_regex, &1, fn _, c -> cap_it(c) <> "s" end))
    |> then(&Regex.replace(~r/\b(H|h)is\b/u, &1, fn _, c -> cap_it(c) <> "s" end))
    |> then(&Regex.replace(~r/\b(H|h)e\b/u, &1, fn _, c -> cap_it(c) end))
    |> then(&Regex.replace(~r/\b(S|s)he\b/u, &1, fn _, c -> cap_it(c) end))
    |> then(&Regex.replace(~r/\b(H|h)im\b/u, &1, fn _, c -> cap_it(c) end))
    |> then(&Regex.replace(~r/\b(H|h)er\b/u, &1, fn _, c -> cap_it(c) end))
  end

  defp cap_it(c) when c in ["H", "S"], do: "It"
  defp cap_it(_), do: "it"

  @doc """
  Normalizes fallback `"this <noun>"` self-references (such as `"this creature"`
  and `"this permanent"`) to `{SELF}` using the static `@self_ref_regex` noun
  list. Used when compiling quoted granted abilities without card-type metadata.
  """
  @spec normalize_self_nouns(String.t()) :: String.t()
  def normalize_self_nouns(text) when is_binary(text) do
    Regex.replace(@self_ref_regex, text, "{SELF}")
  end

  defp replace_self_name(text, card_name), do: replace_name_with(text, card_name, "{SELF}")

  defp replace_name_with(text, nil, _token), do: text
  defp replace_name_with(text, "", _token), do: text

  defp replace_name_with(text, card_name, token) do
    escaped = Regex.escape(card_name)

    # CR 201.5: Exclude "named <CardName>", "non-<Subtype>", "{<Symbol>}", and
    # subtype-position occurrences ("Target Assembly-Worker creature", "a Coward").
    base_rx =
      Regex.compile!(
        "(?<!named )(?<!non-)(?<![\\p{L}0-9{])" <>
          escaped <> "(?![\\p{L}0-9])(?!" <> @subtype_follow_re <> ")",
        "u"
      )

    if Subtypes.permanent_subtype?(card_name) do
      lead_rx = Regex.compile!("(?i:" <> @subtype_lead_re <> ")\\z", "u")
      replace_excluding_subtype_lead(text, base_rx, lead_rx, token)
    else
      Regex.replace(base_rx, text, token)
    end
  end

  defp replace_excluding_subtype_lead(text, base_rx, lead_rx, token) do
    matches = Regex.scan(base_rx, text, return: :index)

    {rev_parts, cursor} =
      Enum.reduce(matches, {[], 0}, fn [{pos, len} | _], {parts, cur} ->
        prefix = binary_part(text, cur, pos - cur)
        before = binary_part(text, 0, pos)
        matched = binary_part(text, pos, len)
        replacement = if Regex.match?(lead_rx, before), do: matched, else: token
        {[replacement, prefix | parts], pos + len}
      end)

    tail = binary_part(text, cursor, byte_size(text) - cursor)
    IO.iodata_to_binary(Enum.reverse([tail | rev_parts]))
  end

  defp collapse_whitespace(text) do
    text
    |> String.replace(~r/[ \t]+/, " ")
    |> String.replace(~r/\s+([,.;:])/, "\\1")
    |> String.trim()
  end
end
