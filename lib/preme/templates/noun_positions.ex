defmodule Preme.Templates.NounPositions do
  @moduledoc """
  Single canonical owner of accepted wording, derived boundary regexes, and
  position parsers for the six-position hand and permanent noun family:

    * Hand noun positions:
      - `:choose_hand_card` (singular hand-to-battlefield choice)
      - `:choose_hand_cards_plural` (plural hand-to-battlefield choice)
      - `:hand_reveal_card` (as-enters reveal-from-hand subtype choice)
    * Permanent noun positions:
      - `:choose_own_permanent` (return-to-hand controlled permanent choice)
      - `:copy_permanent_filter` (enter-as-copy replacement filter)
      - `:permanent_trigger_filter` (battlefield permanent trigger filter)

  ## Ownership boundary

    * `Preme.Templates.PermanentNouns` and `Preme.Templates.CardPredicates` own
      shared noun and predicate meanings.
    * `Preme.Templates.NounPositions` owns each position's accepted surface
      wording, modifiers, determiners, local constraints, and IR shape — once.
      Both `regex_fragment/2` (non-capturing boundary fragment used by
      `Preme.Templates.Slots.compile_pattern/4`) and `parse/3` /
      `parse_with_trace/3` derive from the same position definition so a
      maintainer never teaches a slot regex and a slot parser independently.
    * The enclosing template (`Preme.Templates.Slots.compile_pattern/4` and
      `Preme.Templates.Matcher`) retains literal delimiters, neighboring
      captures, anchoring (`anchor_end?`), consumed suffixes, and competition
      between templates.
  """

  alias Preme.Subtypes
  alias Preme.Templates.CardPredicates
  alias Preme.Templates.CreatureTypes
  alias Preme.Templates.PermanentNouns

  use Preme.Templates.ClauseRecorder,
    prefixes: ["parse_", "build_", "rule_pattern", "modifier_noun_"],
    functions: [
      :positions,
      :position?,
      :spec_for_position,
      :regex_fragment,
      :parse,
      :parse_with_trace
    ]

  @positions [
    :choose_hand_card,
    :choose_hand_cards_plural,
    :hand_reveal_card,
    :choose_own_permanent,
    :copy_permanent_filter,
    :permanent_trigger_filter
  ]

  @card_color_map Map.new(Preme.ManaTypes.colors(), &{Atom.to_string(&1), &1})
  @color_frag "white|blue|black|red|green"
  @subtype_token_frag "Time Lord|[A-Z][A-Za-z'’-]*"
  @basic_land_type_frag "Plains|Island|Swamp|Mountain|Forest"

  # ---------------------------------------------------------------------------
  # Group A: Declarative modifier + noun positions
  # ---------------------------------------------------------------------------
  # Each position declares its accepted wording once. Both `regex_fragment/2`
  # and `parse/3` derive determiners, modifiers, allowed nouns, subtype-permanent
  # support, suffix, and casing directly from this map.

  @modifier_noun_specs %{
    choose_own_permanent: %{
      noun_source: :permanent_nouns,
      allowed_nouns: ~w(land creature permanent artifact enchantment),
      determiners: ~w(a an another),
      simple_modifiers: %{
        "nonland" => [{:not, {:type, :land}}],
        "basic" => [{:supertype, :basic}],
        "nonbasic" => [{:not, {:supertype, :basic}}],
        "legendary" => [{:supertype, :legendary}],
        "tapped" => [:tapped],
        "untapped" => [{:not, :tapped}]
      },
      allow_color?: true,
      allow_noncolor?: true,
      allow_color_or?: true,
      forbid_same_color_or?: true,
      allow_subtype_permanent?: false,
      suffix: "",
      case_insensitive?: true,
      error_tag: :invalid_choose_own_permanent
    },
    choose_hand_card: %{
      noun_source: :card_predicates,
      allowed_nouns: ~w(land creature artifact enchantment planeswalker permanent),
      determiners: ~w(a an),
      simple_modifiers: %{
        "basic" => [{:supertype, :basic}],
        "legendary" => [{:supertype, :legendary}],
        "artifact" => [{:type, :artifact}]
      },
      allow_color?: true,
      allow_noncolor?: true,
      allow_color_or?: true,
      forbid_same_color_or?: false,
      allow_subtype_permanent?: true,
      suffix: " card",
      case_insensitive?: true,
      error_tag: :invalid_choose_hand_card
    },
    choose_hand_cards_plural: %{
      noun_source: :card_predicates,
      allowed_nouns: ~w(land creature artifact enchantment planeswalker permanent),
      determiners: [],
      simple_modifiers: %{
        "basic" => [{:supertype, :basic}],
        "legendary" => [{:supertype, :legendary}],
        "artifact" => [{:type, :artifact}]
      },
      allow_color?: true,
      allow_noncolor?: true,
      allow_color_or?: false,
      forbid_same_color_or?: false,
      allow_subtype_permanent?: false,
      suffix: " cards",
      case_insensitive?: true,
      error_tag: :invalid_choose_hand_cards_plural
    }
  }

  # ---------------------------------------------------------------------------
  # Group B: Rule-based + closed-literal positions
  # ---------------------------------------------------------------------------

  # 1. `:permanent_trigger_filter` — accepts all six core permanent nouns under
  # "<det> [nontoken] [non-Sub] <noun> you control", three closed literal forms,
  # and creature/subtype-specialized rules. Bare "another creature" and "a creature"
  # remain excluded so dedicated prefixes in `templates/prefixes.yaml` own them
  # without double-matching. Trigger filters wrap predicates in `{:predicate, ...}`.
  @permanent_trigger_nouns PermanentNouns.core_noun_names()
  @permanent_trigger_noun_frag PermanentNouns.regex_alternation(@permanent_trigger_nouns)
  @permanent_trigger_literal_map %{
    "{SELF} or another creature you control" =>
      {:predicate,
       {:or,
        [
          :self,
          {:and,
           [:other, :permanent] ++ PermanentNouns.fetch!("creature") ++ [{:controller, :you}]}
        ]}},
    "a creature an opponent controls" =>
      {:predicate,
       {:and, [:permanent] ++ PermanentNouns.fetch!("creature") ++ [{:controller, :opponent}]}},
    "another nontoken creature" =>
      {:predicate, {:and, [:other, :permanent, :nontoken] ++ PermanentNouns.fetch!("creature")}}
  }
  @permanent_trigger_rules [
    :self_or_subtype,
    :nontoken_subtype,
    :colored_creature,
    :power_creature,
    :keyword_creature,
    :general_permanent,
    :subtype
  ]
  @permanent_trigger_regex_order [
    :self_or_subtype,
    :nontoken_subtype,
    :power_creature,
    :keyword_creature,
    :colored_creature,
    :general_permanent,
    :closed_literals,
    :subtype
  ]

  # 2. `:copy_permanent_filter` — copy-on-entry replacement filters (CR 707.5).
  # Source exclusion belongs to `Replacements` (excluding `entering_oid`), so
  # `:other` never appears here and predicates are unwrapped.
  @copy_permanent_filter_map Map.new(
                               [
                                 {"any", "creature", :battlefield},
                                 {"a", "creature", :you},
                                 {"a", "creature", :opponent},
                                 {"an", "artifact or creature", :you},
                                 {"any", "artifact or creature", :battlefield},
                                 {"any", "artifact", :battlefield},
                                 {"any", "enchantment", :battlefield},
                                 {"an", "enchantment", :you},
                                 {"any", "artifact or enchantment", :battlefield},
                                 {"any", "land", :battlefield},
                                 {"any", "nonland permanent", :battlefield}
                               ],
                               fn {det, noun, scope} ->
                                 {suffix, ctrl_parts} =
                                   case scope do
                                     :battlefield ->
                                       {" on the battlefield", []}

                                     :you ->
                                       {" you control", [{:controller, :you}]}

                                     :opponent ->
                                       {" an opponent controls", [{:controller, :opponent}]}
                                   end

                                 {det <> " " <> noun <> suffix,
                                  {:and,
                                   [:permanent] ++ PermanentNouns.fetch!(noun) ++ ctrl_parts}}
                               end
                             )
  @copy_permanent_rules [
    :power_creature_gte,
    :subtype_creature_bf,
    :subtype_bf
  ]
  @copy_permanent_regex_order [
    :power_creature_gte,
    :closed_literals,
    :subtype_creature_bf,
    :subtype_bf
  ]

  # 3. `:hand_reveal_card` — as-enters reveal-from-hand subtype filter.
  @hand_reveal_rules [
    :basic_land_or,
    :subtype
  ]

  @rules_by_position %{
    permanent_trigger_filter: @permanent_trigger_rules,
    copy_permanent_filter: @copy_permanent_rules,
    hand_reveal_card: @hand_reveal_rules
  }

  # ---------------------------------------------------------------------------
  # Public introspection and manifest accessors
  # ---------------------------------------------------------------------------

  @doc "Returns the closed list of noun slot positions owned by `NounPositions`."
  @spec positions() :: [atom()]
  def positions, do: @positions

  @doc "Returns `true` iff `pos` is a noun slot position owned by `NounPositions`."
  @spec position?(atom()) :: boolean()
  def position?(pos), do: pos in @positions

  @doc "Returns the declarative modifier-noun spec map for `pos`, or `nil` for rule-based positions."
  @spec spec_for_position(atom()) :: map() | nil
  def spec_for_position(pos), do: Map.get(@modifier_noun_specs, pos)

  @doc "Returns the closed literal map for `:permanent_trigger_filter`."
  @spec permanent_trigger_literals() :: %{String.t() => term()}
  def permanent_trigger_literals, do: @permanent_trigger_literal_map

  @doc "Returns the closed literal map for `:copy_permanent_filter`."
  @spec copy_permanent_literals() :: %{String.t() => term()}
  def copy_permanent_literals, do: @copy_permanent_filter_map

  @doc "Returns the allowed noun list for `:choose_own_permanent`."
  @spec choose_own_permanent_nouns() :: [String.t()]
  def choose_own_permanent_nouns, do: @modifier_noun_specs.choose_own_permanent.allowed_nouns

  @doc "Returns the allowed noun list for `:choose_hand_card` and `:choose_hand_cards_plural`."
  @spec choose_hand_card_nouns() :: [String.t()]
  def choose_hand_card_nouns, do: @modifier_noun_specs.choose_hand_card.allowed_nouns

  @doc "Returns closed tables and position definitions for `Preme.Templates.Manifest`."
  @spec manifest_tables() :: map()
  def manifest_tables do
    %{
      positions: @positions,
      modifier_noun_specs: @modifier_noun_specs,
      rules_by_position: @rules_by_position,
      permanent_trigger_filter: @permanent_trigger_literal_map,
      copy_permanent_filter: @copy_permanent_filter_map,
      choose_own_permanent_nouns: choose_own_permanent_nouns(),
      choose_hand_card_nouns: choose_hand_card_nouns()
    }
  end

  # ---------------------------------------------------------------------------
  # Derived non-capturing slot regex fragments
  # ---------------------------------------------------------------------------

  @doc """
  Builds the non-capturing slot regex fragment for `pos` directly from its
  single position definition.

  `ctx` supplies `:keyword_frag` for `:permanent_trigger_filter` (derived by
  `Preme.Templates.Slots` from the active keyword vocabulary).
  """
  @spec regex_fragment(atom(), map()) :: String.t()
  def regex_fragment(pos, ctx \\ %{})

  def regex_fragment(pos, _ctx) when is_map_key(@modifier_noun_specs, pos) do
    modifier_noun_regex_fragment(Map.fetch!(@modifier_noun_specs, pos))
  end

  def regex_fragment(:permanent_trigger_filter, ctx) do
    alts =
      Enum.map(@permanent_trigger_regex_order, fn
        :closed_literals -> closed_regex_alternation(@permanent_trigger_literal_map)
        rule_id -> rule_pattern(:permanent_trigger_filter, rule_id, ctx, false)
      end)

    "(?:" <> Enum.join(alts, "|") <> ")"
  end

  def regex_fragment(:copy_permanent_filter, ctx) do
    alts =
      Enum.map(@copy_permanent_regex_order, fn
        :closed_literals -> closed_regex_alternation(@copy_permanent_filter_map)
        rule_id -> rule_pattern(:copy_permanent_filter, rule_id, ctx, false)
      end)

    "(?:" <> Enum.join(alts, "|") <> ")"
  end

  def regex_fragment(:hand_reveal_card, ctx) do
    alts = Enum.map(@hand_reveal_rules, &rule_pattern(:hand_reveal_card, &1, ctx, false))
    "(?:" <> Enum.join(alts, "|") <> ")"
  end

  # ---------------------------------------------------------------------------
  # Position parsers and traced parsers
  # ---------------------------------------------------------------------------

  @doc """
  Parses `raw` for noun position `pos` using the same position definition that
  generates `regex_fragment/2`.
  """
  @spec parse(atom(), String.t(), map()) :: {:ok, term()} | {:error, term()}
  def parse(pos, raw, ctx \\ %{})

  def parse(pos, raw, _ctx) when is_map_key(@modifier_noun_specs, pos) and is_binary(raw) do
    spec = Map.fetch!(@modifier_noun_specs, pos)
    parse_modifier_noun(spec, String.trim(raw), raw)
  end

  def parse(:permanent_trigger_filter, raw, ctx) when is_binary(raw) do
    parse_permanent_trigger_filter(String.trim(raw), raw, ctx)
  end

  def parse(:copy_permanent_filter, raw, ctx) when is_binary(raw) do
    parse_copy_permanent_filter(String.trim(raw), raw, ctx)
  end

  def parse(:hand_reveal_card, raw, ctx) when is_binary(raw) do
    parse_hand_reveal_card(String.trim(raw), raw, ctx)
  end

  @doc """
  Traced counterpart of `parse/3` preserving exact `nested_ids` provenance
  (for example, `"keyword:flying"` from `:permanent_trigger_filter`).
  """
  @spec parse_with_trace(atom(), String.t(), map()) ::
          {:ok, term(),
           %{subject_ids: [String.t()], nested_ids: [String.t()], breakdowns: [map()]}}
          | {:error, term()}
  def parse_with_trace(pos, raw, ctx \\ %{})

  def parse_with_trace(:permanent_trigger_filter, raw, ctx) when is_binary(raw) do
    case parse(:permanent_trigger_filter, raw, ctx) do
      {:ok, {:predicate, {:and, parts}} = val} ->
        kw_ids = for {:keyword, atom} <- parts, is_atom(atom), do: "keyword:#{atom}"
        {:ok, val, %{subject_ids: [], nested_ids: Enum.uniq(kw_ids), breakdowns: []}}

      {:ok, val} ->
        {:ok, val, empty_trace()}

      {:error, _} = err ->
        err
    end
  end

  def parse_with_trace(pos, raw, ctx) when is_binary(raw) do
    case parse(pos, raw, ctx) do
      {:ok, val} -> {:ok, val, empty_trace()}
      {:error, _} = err -> err
    end
  end

  defp empty_trace, do: %{subject_ids: [], nested_ids: [], breakdowns: []}

  # ---------------------------------------------------------------------------
  # Group A implementation: declarative modifier + noun regex & parser
  # ---------------------------------------------------------------------------

  defp modifier_noun_regex_fragment(spec) do
    det_frag =
      case spec.determiners do
        [] -> ""
        dets -> "(?:" <> Enum.join(dets, "|") <> ") "
      end

    mod_alts =
      []
      |> maybe_append(
        spec.allow_color_or?,
        "(?:" <> @color_frag <> ") or (?:" <> @color_frag <> ")"
      )
      |> maybe_append(spec.allow_noncolor?, "non(?:" <> @color_frag <> ")")
      |> maybe_append(spec.allow_color?, "(?:" <> @color_frag <> ")")
      |> Kernel.++(
        spec.simple_modifiers
        |> Map.keys()
        |> Enum.sort_by(&{-String.length(&1), &1})
        |> Enum.map(&Regex.escape/1)
      )

    mod_frag =
      case mod_alts do
        [] -> ""
        alts -> "(?:(?:" <> Enum.join(alts, "|") <> ") )?"
      end

    noun_frag = allowed_noun_regex(spec)
    suffix_frag = Regex.escape(spec.suffix)

    core =
      if spec.allow_subtype_permanent? do
        det_frag <>
          "(?:" <>
          mod_frag <>
          "(?:" <> noun_frag <> ")|(?:" <> @subtype_token_frag <> ") permanent)" <> suffix_frag
      else
        det_frag <> mod_frag <> "(?:" <> noun_frag <> ")" <> suffix_frag
      end

    if spec.case_insensitive? do
      "(?i:" <> core <> ")"
    else
      "(?:" <> core <> ")"
    end
  end

  defp allowed_noun_regex(%{noun_source: :permanent_nouns, allowed_nouns: nouns}),
    do: PermanentNouns.regex_alternation(nouns)

  defp allowed_noun_regex(%{noun_source: :card_predicates, allowed_nouns: nouns}),
    do: CardPredicates.regex_alternation(nouns)

  defp parse_modifier_noun(spec, trimmed, raw) do
    case try_parse_subtype_permanent(spec, trimmed, raw) do
      {:matched, res} -> res
      :nomatch -> parse_general_modifier_noun(spec, trimmed, raw)
    end
  end

  defp try_parse_subtype_permanent(%{allow_subtype_permanent?: false}, _trimmed, _raw),
    do: :nomatch

  defp try_parse_subtype_permanent(spec, trimmed, raw) do
    det_part = "(?:" <> Enum.join(spec.determiners, "|") <> ")\\s+"
    suffix_part = Regex.escape(spec.suffix)

    rx =
      compiled_regex(
        "\\A" <>
          det_part <> "(" <> @subtype_token_frag <> ")\\s+permanent" <> suffix_part <> "\\z",
        "u"
      )

    case Regex.run(rx, trimmed) do
      [_, st] ->
        if CreatureTypes.member?(st) do
          {:matched, {:ok, {:and, CardPredicates.conjuncts!("permanent") ++ [{:subtype, st}]}}}
        else
          {:matched, {:error, {spec.error_tag, raw}}}
        end

      nil ->
        :nomatch
    end
  end

  defp parse_general_modifier_noun(spec, trimmed, raw) do
    rx = modifier_noun_parser_regex(spec)

    case Regex.run(rx, trimmed) do
      [_, det, mod_str, noun] when spec.determiners != [] ->
        build_modifier_noun_ir(spec, det, mod_str, noun, raw)

      [_, mod_str, noun] when spec.determiners == [] ->
        build_modifier_noun_ir(spec, "", mod_str, noun, raw)

      _ ->
        {:error, {spec.error_tag, raw}}
    end
  end

  defp modifier_noun_parser_regex(spec) do
    opts = if spec.case_insensitive?, do: "iu", else: "u"
    suffix_part = Regex.escape(spec.suffix)

    source =
      case spec.determiners do
        [] ->
          "\\A(?:(.+?)\\s+)?([a-z]+)" <> suffix_part <> "\\z"

        dets ->
          "\\A(" <> Enum.join(dets, "|") <> ")\\s+(?:(.+?)\\s+)?([a-z]+)" <> suffix_part <> "\\z"
      end

    compiled_regex(source, opts)
  end

  defp build_modifier_noun_ir(spec, det, mod_str, noun, raw) do
    {det, mod_str, noun} =
      if spec.case_insensitive? do
        {String.downcase(det), String.downcase(mod_str), String.downcase(noun)}
      else
        {det, mod_str, noun}
      end

    with {:ok, noun_parts} <- fetch_allowed_noun_parts(spec, noun),
         {:ok, mod_parts} <- parse_modifier(mod_str, spec) do
      {:ok, assemble_modifier_noun_ir(spec.noun_source, det, mod_parts, noun_parts)}
    else
      :error -> {:error, {spec.error_tag, raw}}
    end
  end

  defp fetch_allowed_noun_parts(%{noun_source: :permanent_nouns, allowed_nouns: allowed}, noun) do
    PermanentNouns.fetch_allowed(noun, allowed)
  end

  defp fetch_allowed_noun_parts(
         %{noun_source: :card_predicates, allowed_nouns: allowed},
         "permanent"
       ) do
    if "permanent" in allowed, do: {:ok, CardPredicates.conjuncts!("permanent")}, else: :error
  end

  defp fetch_allowed_noun_parts(%{noun_source: :card_predicates, allowed_nouns: allowed}, noun) do
    with {:ok, conjuncts} <- CardPredicates.conjuncts_allowed(noun, allowed) do
      {:ok, [:card | conjuncts]}
    end
  end

  defp assemble_modifier_noun_ir(:permanent_nouns, det, mod_parts, noun_parts) do
    other_parts = if det == "another", do: [:other], else: []
    combine_pred_parts([:permanent] ++ other_parts ++ mod_parts ++ noun_parts)
  end

  defp assemble_modifier_noun_ir(:card_predicates, _det, mod_parts, noun_parts) do
    combine_pred_parts(noun_parts ++ mod_parts)
  end

  defp parse_modifier("", _spec), do: {:ok, []}

  defp parse_modifier(mod_str, spec) do
    case Map.fetch(spec.simple_modifiers, mod_str) do
      {:ok, parts} ->
        {:ok, parts}

      :error ->
        parse_color_modifier(mod_str, spec)
    end
  end

  defp parse_color_modifier(mod_str, spec) do
    cond do
      spec.allow_color? and Map.has_key?(@card_color_map, mod_str) ->
        {:ok, [{:color, Map.fetch!(@card_color_map, mod_str)}]}

      spec.allow_noncolor? and String.starts_with?(mod_str, "non") and
          Map.has_key?(@card_color_map, String.trim_leading(mod_str, "non")) ->
        c = Map.fetch!(@card_color_map, String.trim_leading(mod_str, "non"))
        {:ok, [{:not, {:color, c}}]}

      spec.allow_color_or? ->
        parse_color_or_modifier(mod_str, spec.forbid_same_color_or?)

      true ->
        :error
    end
  end

  defp parse_color_or_modifier(mod_str, forbid_same?) do
    case String.split(mod_str, " or ") do
      [c1, c2] ->
        with {:ok, a1} <- Map.fetch(@card_color_map, c1),
             {:ok, a2} <- Map.fetch(@card_color_map, c2),
             true <- not forbid_same? or a1 != a2 do
          {:ok, [{:or, [{:color, a1}, {:color, a2}]}]}
        else
          _ -> :error
        end

      _ ->
        :error
    end
  end

  # ---------------------------------------------------------------------------
  # Group B shared rule patterns (`capture? = false` for regex, `true` for parser)
  # ---------------------------------------------------------------------------

  defp cap(frag, true), do: "(" <> frag <> ")"
  defp cap(frag, false), do: "(?:" <> frag <> ")"

  defp rule_pattern(:permanent_trigger_filter, :self_or_subtype, _ctx, c) do
    "\\{SELF\\} or another (?:" <>
      cap("nontoken", c) <> " )?" <> cap(@subtype_token_frag, c) <> " you control"
  end

  defp rule_pattern(:permanent_trigger_filter, :nontoken_subtype, _ctx, c) do
    cap("another|an|a", c) <> " nontoken " <> cap(@subtype_token_frag, c) <> " you control"
  end

  defp rule_pattern(:permanent_trigger_filter, :colored_creature, _ctx, c) do
    "a " <> cap(@color_frag, c) <> " creature you control"
  end

  defp rule_pattern(:permanent_trigger_filter, :power_creature, _ctx, c) do
    cap("another|a", c) <>
      " creature you control with power " <>
      cap("0|[1-9][0-9]*", c) <> " or " <> cap("greater|less", c)
  end

  defp rule_pattern(:permanent_trigger_filter, :keyword_creature, ctx, c) do
    # Template boundaries (`c == false`) use the finite keyword alternation so
    # surrounding literals stay strictly delimited; direct parsing (`c == true`)
    # keeps its dictionary-independent ASCII-letter/space capture before
    # trim/downcase lookup.
    kw_frag = if c, do: "[A-Za-z ]+", else: effective_keyword_frag(ctx)
    cap("another|a", c) <> " creature you control with " <> cap(kw_frag, c)
  end

  defp rule_pattern(:permanent_trigger_filter, :general_permanent, _ctx, c) do
    cap("another|an|a", c) <>
      " (?:" <>
      cap("nontoken", c) <>
      "(?:, (?=non-)| ))?(?:non-" <>
      cap(@subtype_token_frag, c) <>
      " )?" <> cap(@permanent_trigger_noun_frag, c) <> " you control"
  end

  defp rule_pattern(:permanent_trigger_filter, :subtype, _ctx, c) do
    cap("another|an|a", c) <> " " <> cap(@subtype_token_frag, c) <> " you control"
  end

  defp rule_pattern(:copy_permanent_filter, :power_creature_gte, _ctx, c) do
    "a creature you control with power " <> cap("[a-z]+|[1-9][0-9]*", c) <> " or greater"
  end

  defp rule_pattern(:copy_permanent_filter, :subtype_creature_bf, _ctx, c) do
    "any " <> cap(@subtype_token_frag, c) <> " creature on the battlefield"
  end

  defp rule_pattern(:copy_permanent_filter, :subtype_bf, _ctx, c) do
    "any " <> cap(@subtype_token_frag, c) <> " on the battlefield"
  end

  defp rule_pattern(:hand_reveal_card, :basic_land_or, _ctx, c) do
    "(?:a|an) " <> cap(@basic_land_type_frag, c) <> " or " <> cap(@basic_land_type_frag, c)
  end

  defp rule_pattern(:hand_reveal_card, :subtype, _ctx, c) do
    "(?:a|an) " <> cap(@subtype_token_frag, c)
  end

  defp effective_keyword_frag(%{keyword_frag: frag}) when is_binary(frag) and frag != "",
    do: frag

  defp effective_keyword_frag(%{keyword_lookup: lookup})
       when is_map(lookup) and map_size(lookup) > 0 do
    "(?i:" <>
      (lookup
       |> Map.keys()
       |> Enum.sort_by(&{-String.length(&1), &1})
       |> Enum.map_join("|", &Regex.escape/1)) <> ")"
  end

  defp effective_keyword_frag(_ctx), do: "[A-Za-z ]+"

  # ---------------------------------------------------------------------------
  # Group B parsers & IR builders
  # ---------------------------------------------------------------------------

  defp parse_permanent_trigger_filter(trimmed, raw, ctx) do
    case Map.fetch(@permanent_trigger_literal_map, trimmed) do
      {:ok, val} ->
        {:ok, val}

      :error ->
        Enum.find_value(
          @permanent_trigger_rules,
          {:error, {:invalid_permanent_trigger_filter, raw}},
          &match_and_build_rule(:permanent_trigger_filter, &1, trimmed, raw, ctx)
        )
    end
  end

  defp parse_copy_permanent_filter(trimmed, raw, ctx) do
    case Map.fetch(@copy_permanent_filter_map, trimmed) do
      {:ok, pred} ->
        {:ok, pred}

      :error ->
        Enum.find_value(
          @copy_permanent_rules,
          {:error, {:invalid_copy_permanent_filter, raw}},
          &match_and_build_rule(:copy_permanent_filter, &1, trimmed, raw, ctx)
        )
    end
  end

  defp parse_hand_reveal_card(trimmed, raw, ctx) do
    Enum.find_value(
      @hand_reveal_rules,
      {:error, {:invalid_hand_reveal_card, raw}},
      &match_and_build_rule(:hand_reveal_card, &1, trimmed, raw, ctx)
    )
  end

  defp match_and_build_rule(pos, rule_id, trimmed, raw, ctx) do
    source = "\\A" <> rule_pattern(pos, rule_id, ctx, true) <> "\\z"
    rx = compiled_regex(source, "u")

    case Regex.run(rx, trimmed) do
      nil -> nil
      [_full | captures] -> build_rule_ir(pos, rule_id, captures, raw, ctx)
    end
  end

  defp build_rule_ir(:permanent_trigger_filter, :self_or_subtype, [nontok, sub], raw, _ctx) do
    if Subtypes.permanent_subtype?(sub) do
      parts =
        [:other, :permanent] ++
          nontoken_prefix(nontok) ++ [{:subtype, sub}, {:controller, :you}]

      {:ok, {:predicate, {:or, [:self, {:and, parts}]}}}
    else
      {:error, {:invalid_permanent_subtype, sub, raw}}
    end
  end

  defp build_rule_ir(:permanent_trigger_filter, :nontoken_subtype, [det, sub], raw, _ctx) do
    if Subtypes.permanent_subtype?(sub) do
      parts =
        det_other_prefix(det) ++ [:permanent, :nontoken, {:subtype, sub}, {:controller, :you}]

      {:ok, {:predicate, {:and, parts}}}
    else
      {:error, {:invalid_permanent_subtype, sub, raw}}
    end
  end

  defp build_rule_ir(:permanent_trigger_filter, :colored_creature, [color_str], _raw, _ctx) do
    color = Map.fetch!(@card_color_map, color_str)

    {:ok,
     {:predicate,
      {:and,
       [:permanent] ++ PermanentNouns.fetch!("creature") ++ [{:color, color}, {:controller, :you}]}}}
  end

  defp build_rule_ir(:permanent_trigger_filter, :power_creature, [det, n_str, dir], _raw, _ctx) do
    n = String.to_integer(n_str)
    cmp = if dir == "greater", do: :gte, else: :lte

    parts =
      det_other_prefix(det) ++
        [:permanent] ++
        PermanentNouns.fetch!("creature") ++ [{:controller, :you}, {:stat_cmp, :power, cmp, n}]

    {:ok, {:predicate, {:and, parts}}}
  end

  defp build_rule_ir(:permanent_trigger_filter, :keyword_creature, [det, kw_str], raw, ctx) do
    kw_lookup = Map.get(ctx, :keyword_lookup, %{})

    case Map.fetch(kw_lookup, String.downcase(String.trim(kw_str))) do
      {:ok, kw} ->
        parts =
          det_other_prefix(det) ++
            [:permanent] ++
            PermanentNouns.fetch!("creature") ++ [{:controller, :you}, {:keyword, kw}]

        {:ok, {:predicate, {:and, parts}}}

      :error ->
        {:error, {:invalid_permanent_trigger_filter, raw}}
    end
  end

  defp build_rule_ir(
         :permanent_trigger_filter,
         :general_permanent,
         [det, nontok, non_sub, noun],
         raw,
         _ctx
       ) do
    with {:ok, noun_preds} <- PermanentNouns.fetch_allowed(noun, @permanent_trigger_nouns) do
      # CR 205.3m: "non-[type]" must name an existing creature type.
      if non_sub == "" or CreatureTypes.member?(non_sub),
        do: {:ok, {:predicate, build_permanent_trigger_pred(det, nontok, non_sub, noun_preds)}},
        else: {:error, {:invalid_subtype, non_sub, raw}}
    else
      :error -> nil
    end
  end

  defp build_rule_ir(:permanent_trigger_filter, :subtype, [det, sub], raw, _ctx) do
    # CR 205.3g–m: Must be a closed permanent subtype (excludes planeswalker fallback & spell types).
    if Subtypes.permanent_subtype?(sub) do
      parts = det_other_prefix(det) ++ [:permanent, {:subtype, sub}, {:controller, :you}]
      {:ok, {:predicate, {:and, parts}}}
    else
      {:error, {:invalid_permanent_subtype, sub, raw}}
    end
  end

  defp build_rule_ir(:copy_permanent_filter, :power_creature_gte, [n_raw], _raw, ctx) do
    parse_pos_num = Map.get(ctx, :parse_pos_number, &default_parse_pos_number/1)

    with {:ok, n} <- parse_pos_num.(n_raw) do
      {:ok,
       {:and,
        [:permanent] ++
          PermanentNouns.fetch!("creature") ++
          [{:controller, :you}, {:stat_cmp, :power, :gte, n}]}}
    end
  end

  defp build_rule_ir(:copy_permanent_filter, :subtype_creature_bf, [st], raw, _ctx) do
    if CreatureTypes.member?(st) do
      {:ok, {:and, [:permanent] ++ PermanentNouns.fetch!("creature") ++ [{:subtype, st}]}}
    else
      {:error, {:invalid_copy_permanent_filter, raw}}
    end
  end

  defp build_rule_ir(:copy_permanent_filter, :subtype_bf, [st], raw, _ctx) do
    if Subtypes.permanent_subtype?(st) do
      {:ok, {:and, [:permanent, {:subtype, st}]}}
    else
      {:error, {:invalid_copy_permanent_filter, raw}}
    end
  end

  defp build_rule_ir(:hand_reveal_card, :basic_land_or, [st1, st2], raw, _ctx) do
    if st1 != st2 do
      {:ok, {:or, [{:subtype, st1}, {:subtype, st2}]}}
    else
      {:error, {:duplicate_subtype_in_hand_reveal_card, raw}}
    end
  end

  defp build_rule_ir(:hand_reveal_card, :subtype, [st], raw, _ctx) do
    if Subtypes.permanent_subtype?(st) do
      {:ok, {:subtype, st}}
    else
      {:error, {:invalid_hand_reveal_card, raw}}
    end
  end

  # ---------------------------------------------------------------------------
  # Local helpers
  # ---------------------------------------------------------------------------

  defp build_permanent_trigger_pred(det, nontok, non_sub, noun_preds) do
    parts =
      [:permanent] ++
        det_other_prefix(det) ++
        nontoken_prefix(nontok) ++
        if(non_sub == "", do: [], else: [{:not, {:subtype, non_sub}}]) ++
        noun_preds ++ [{:controller, :you}]

    {:and, parts}
  end

  defp det_other_prefix("another"), do: [:other]
  defp det_other_prefix(_det), do: []

  defp nontoken_prefix("nontoken"), do: [:nontoken]
  defp nontoken_prefix(_), do: []

  defp combine_pred_parts([single]), do: single
  defp combine_pred_parts(parts), do: {:and, parts}

  defp closed_regex_alternation(map) when is_map(map) do
    map
    |> Map.keys()
    |> Enum.sort_by(&{-String.length(&1), &1})
    |> Enum.map_join("|", &Regex.escape/1)
  end

  defp maybe_append(list, true, item), do: list ++ [item]
  defp maybe_append(list, false, _item), do: list

  defp default_parse_pos_number(raw) do
    trimmed = String.trim(raw)

    if Regex.match?(~r/\A[1-9][0-9]*\z/, trimmed) do
      {:ok, String.to_integer(trimmed)}
    else
      {:error, {:invalid_pos_number, raw}}
    end
  end

  defp compiled_regex(source, opts) do
    key = {__MODULE__, :rx, opts, source}

    case :persistent_term.get(key, nil) do
      nil ->
        rx = Regex.compile!(source, opts)
        :persistent_term.put(key, rx)
        rx

      rx ->
        rx
    end
  end
end
