defmodule Preme.Templates.Matcher do
  @moduledoc """
  Deterministic, whole-ability-or-nothing matcher compiling normalized card-text
  abilities (`%Preme.Templates.Normalizer.NormalizedAbility{}`) against a loaded
  `%Preme.Templates.Loader.Library{}`.

  ## Matching stages

  `all_matches/3` collects every validated candidate across five stages:

    1. **Keyword line (`:keyword`)** — single or comma-/semicolon-separated plain
       keywords (`keywords.yaml`) plus parameterized keywords (`protection from`,
       `hexproof from`, `ward`, `bushido`, `soulshift`, `bloodthirst`, `toxic`,
       and `backup`).
    2. **Whole-ability templates (`:ability`)** — full-text matches against
       `abilities.yaml` (`:station_striation` templates require
       `station_card?: true` per CR 722.1 / CR 702.184a), falling back to
       multi-sentence `:static_group` composition over static templates when no
       single whole-ability template matches.
    3a. **Composed abilities (`:composed`)** — non-modal `prefixes.yaml` header
        (stripping trailing activation or trigger restrictions) plus one or more
        `clauses.yaml` entries.
    3b. **Bare spell clauses (`:spell`)** — one or more `clauses.yaml` entries
        without a prefix when `spell_card?: true` (instant or sorcery cards).
    4. **Modal spells and abilities (`:modal`, CR 700.2)** — bulleted abilities
       (`bullets != nil`) combining a modal spell, triggered, or activated
       header with per-bullet clause sequences compiled into `%Preme.ModeSpec{}`
       entries.

  Clause sequences support sentence chaining, `" and "` / `", then "` compound
  continuations with inherited subject tracking, atomic `"you may "` and
  `"If {SELF} was kicked, "` wrappers, optional-cost `"You may <cost>. If you do,
  <sentence>."` wrappers (CR 118.12), `"Then "` continuations, sentence-initial
  trailing `" if <cond>."` conditions, and post-move inspection sentences.

  ## Target extraction, anaphora, and validation

  Target specifications (`{:target_spec, ...}` and `{:player_controlled_mass, ...}`)
  are extracted from parsed slot bindings in left-to-right pattern/clause order
  before IR instantiation, assigning sequential slot IDs (`:t1`..`:t4`) and
  attaching `%Preme.TargetSpec{}` entries to the compiled ability. Contextual
  `:other_contextual` exclusions and anaphoric pronouns (`"it"`, `"that creature"`,
  `"that player"`, `"its controller"`, etc.) are resolved against preceding
  targets, prior ops, and trigger/cost context; divided specs are lowered onto
  `%Preme.TargetSpec{divide: ...}` (CR 601.2d); blueprints are instantiated via
  `Preme.Templates.Instantiator`; and every candidate is checked with
  `Preme.IR.Validator`.

  `match/3` returns the deterministic first valid match (or `:nomatch`), while
  `all_matches/3` enumerates every valid match across stages so
  `Preme.Templates.Checker` can verify zero ambiguity. Separate entry points
  compile deck-construction copy limits (`match_deck_rule/2`, CR 100.2a),
  delayed triggered bodies (`match_delayed_body/4`, CR 603.7), reflexive
  triggered bodies (`match_reflexive_body/2`, CR 603.12), and tooling ambiguity
  diagnostics (`diagnose_ambiguities/3`).
  """

  alias Preme.IR.Validator
  alias Preme.ModeSpec
  alias Preme.Predicate
  alias Preme.Subtypes
  alias Preme.TargetSpec
  alias Preme.Templates.Builtins
  alias Preme.Templates.CreatureTypes
  alias Preme.Templates.Instantiator
  alias Preme.Templates.Loader.Library
  alias Preme.Templates.Normalizer
  alias Preme.Templates.Normalizer.NormalizedAbility
  alias Preme.Templates.Slots
  alias Preme.Templates.SubjectGrammar
  alias Preme.Templates.WordFilter

  use Preme.Templates.ClauseRecorder,
    prefixes: ["match_", "parse_", "strip_", "resolve_"],
    functions: [
      :split_keyword_tokens,
      :ward_clause?,
      :clause_allowed_in_mode?,
      :and_continuation_mode,
      :maybe_rebind_inherited,
      :lower_divided_specs,
      :do_lower_divided,
      :finish_sentence_rest,
      :finish_next_sentence,
      :wrap_post_move_body,
      :append_post_move_trailing,
      :extract_prefix_restrictions,
      :op_subject_is_controller?
    ]

  @hexproof_from_qualities Preme.QualityPredicates.hexproof(:printed)

  @post_move_card_types %{
    "artifact" => :artifact,
    "creature" => :creature,
    "enchantment" => :enchantment,
    "instant" => :instant,
    "land" => :land,
    "planeswalker" => :planeswalker,
    "sorcery" => :sorcery
  }

  @typedoc """
  Provenance and coverage metadata returned alongside a compiled ability:

    * `:stage` — matcher stage that produced the compiled ability
    * `:template_ids` — primary template, wrapper, and restriction tags matched
    * `:subject_template_ids` — subject and subject-grammar part/combinator IDs matched
    * `:nested_template_ids` — template IDs matched inside recursive inner slots
      (quoted/granted/token abilities and delayed or reflexive bodies)
    * `:subject_breakdowns` — per-slot subject-grammar decomposition traces
    * `:line_template_ids` — map from 1-based line number (including modal bullet
      lines) to deduplicated normalized template IDs used on that line
  """
  @type match_meta :: %{
          required(:stage) => :keyword | :ability | :composed | :spell | :modal,
          required(:template_ids) => [String.t()],
          optional(:subject_template_ids) => [String.t()],
          optional(:nested_template_ids) => [String.t()],
          optional(:subject_breakdowns) => [map()],
          optional(:line_template_ids) => %{optional(pos_integer()) => [String.t()]}
        }

  @doc """
  Returns the closed table of built-in non-YAML matcher tags emitted in
  `match_meta.template_ids` (shared with `Preme.Templates.MeaningDump`).
  """
  @spec builtin_template_tags() :: %{
          optional(String.t()) => %{pattern: String.t(), description: String.t()}
        }
  def builtin_template_tags, do: Builtins.builtin_template_tags()

  @doc """
  Strips matcher wrapper decorations (`"may:"`, `"if_kicked:"`, `"modal:"`
  prefixes and `":if"` suffixes) from a template ID.
  """
  @spec normalize_template_id(String.t()) :: String.t()
  def normalize_template_id(id) when is_binary(id) do
    id
    |> drop_wrapper_prefixes()
    |> drop_wrapper_suffixes()
  end

  @doc """
  Returns all normalized template IDs used by a `match_meta()` or
  `PoolCoverage.ability_result()` across `template_ids`, `subject_template_ids`,
  and `nested_template_ids`, deduplicated in encounter order.
  """
  @spec all_used_template_ids(map()) :: [String.t()]
  def all_used_template_ids(%{} = meta_or_ab) do
    (Map.get(meta_or_ab, :template_ids, []) ++
       Map.get(meta_or_ab, :subject_template_ids, []) ++
       Map.get(meta_or_ab, :nested_template_ids, []))
    |> normalize_id_list()
  end

  @doc """
  Returns the normalized template IDs used on the specified card-text `lines`
  from a `t:match_meta/0` map, falling back to `all_used_template_ids/1` only
  when `:line_template_ids` is absent.
  """
  @spec used_template_ids_for_lines(map(), [pos_integer()]) :: [String.t()]
  def used_template_ids_for_lines(%{} = meta, lines) when is_list(lines) do
    case Map.get(meta, :line_template_ids) do
      %{} = by_line ->
        lines
        |> Enum.flat_map(&Map.get(by_line, &1, []))
        |> Enum.uniq()

      _ ->
        all_used_template_ids(meta)
    end
  end

  defp normalize_id_list(ids) do
    ids
    |> Enum.map(&normalize_template_id/1)
    |> Enum.uniq()
  end

  defp drop_wrapper_prefixes("may:" <> rest), do: drop_wrapper_prefixes(rest)
  defp drop_wrapper_prefixes("if_kicked:" <> rest), do: drop_wrapper_prefixes(rest)
  defp drop_wrapper_prefixes("modal:" <> rest), do: drop_wrapper_prefixes(rest)
  defp drop_wrapper_prefixes(id), do: id

  defp drop_wrapper_suffixes(id) do
    if String.ends_with?(id, ":if") do
      id |> binary_part(0, byte_size(id) - 3) |> drop_wrapper_suffixes()
    else
      id
    end
  end

  @doc """
  Returns the `"keyword:*"` template IDs handled in Stage 1 parameterized
  keyword matching (such as `"keyword:ward"`, `"keyword:hexproof_from"`,
  `"keyword:protection_from_everything"`).
  """
  @spec parameterized_keyword_ids() :: [String.t()]
  def parameterized_keyword_ids do
    Builtins.builtin_template_tags()
    |> Map.keys()
    |> Enum.filter(&String.starts_with?(&1, "keyword:"))
    |> Enum.sort()
  end

  @doc """
  Returns the closed matcher tables (`:slot_ids`, `:hexproof_from_qualities`,
  `:object_yielding_trigger_events`, and `:post_move_card_types`) for the
  compiler manifest.
  """
  @spec manifest_tables() :: map()
  def manifest_tables do
    %{
      slot_ids: TargetSpec.slot_ids(),
      hexproof_from_qualities: @hexproof_from_qualities,
      object_yielding_trigger_events:
        Preme.IR.TriggerReferences.base_events()
        |> Enum.filter(&Preme.IR.TriggerReferences.trigger_event_refs(&1).allow_object?)
        |> Enum.sort(),
      post_move_card_types: @post_move_card_types
    }
  end

  @doc """
  CR 100.2a: Matches a single normalized ability line exclusively against the
  library's `:deck_rule` templates (deck-construction copy limits, which have
  empty runtime `source_zones` and are consumed only during deck validation).

  Returns `{:ok, compiled, meta}` for exactly one match, `:nomatch` for none,
  and `:ambiguous` when more than one `:deck_rule` template matches the line.
  """
  @spec match_deck_rule(Library.t(), NormalizedAbility.t()) ::
          {:ok, map(), match_meta()} | :nomatch | :ambiguous
  def match_deck_rule(%Library{} = library, %NormalizedAbility{} = ab) do
    deck_rules = Enum.filter(library.abilities, &(&1.kind == :deck_rule))
    match_ctx = build_match_ctx(ability_kind: :ability)

    case match_single_whole_ability(
           deck_rules,
           ab.text,
           ab.line,
           slot_ctx(library),
           match_ctx,
           false
         ) do
      [] -> :nomatch
      [{compiled, meta}] -> {:ok, compiled, meta}
      many when length(many) > 1 -> :ambiguous
    end
  end

  @doc """
  Matches a single `%NormalizedAbility{}` against `library`, returning the
  deterministic first valid `{:ok, compiled_ability, match_meta}` from
  `all_matches/3`, or `:nomatch`.

  ## Options

    * `:spell_card?` — `true` for instant or sorcery cards, enabling Stage 3b
      bare spell-clause matching and modal spell headers while disallowing
      self-excluding `:other` references (default `false`).
    * `:allow_grantor?` — `true` when compiling a quoted or granted ability
      that may reference `:grantor` (default `false`).
    * `:forbid_self_other?` — `true` to reject `:other` self-exclusion
      references in contexts without a distinct `{SELF}` permanent (default
      `false`).
    * `:station_card?` — `true` when the enclosing card has the `"Station"`
      keyword ability, enabling `:station_striation` templates per CR 722.1 /
      CR 702.184a (default `false`).
  """
  @spec match(Library.t(), NormalizedAbility.t(), keyword()) ::
          {:ok, map(), match_meta()} | :nomatch
  def match(%Library{} = library, %NormalizedAbility{} = ab, opts \\ []) do
    case all_matches(library, ab, opts) do
      [{compiled, meta} | _] -> {:ok, compiled, meta}
      [] -> :nomatch
    end
  end

  @doc "Like match/3, returning the first validator rejection if every candidate fails."
  def match_with_reason(library, ab, opts) do
    # Nested parsers share a process-dictionary slot for the first rejection.
    # Restore the previous value on exit, including exceptions and nested calls.
    key = {__MODULE__, :validation}
    previous = Process.put(key, :collecting)

    try do
      case {match(library, ab, opts), Process.get(key)} do
        {:nomatch, {:error, reason}} -> {:invalid_ability, reason}
        {result, _} -> result
      end
    after
      if previous == nil, do: Process.delete(key), else: Process.put(key, previous)
    end
  end

  defp validate_candidate(ability, opts \\ []) do
    result = Validator.validate_ability(ability, opts)
    key = {__MODULE__, :validation}

    if match?({:error, _}, result) and Process.get(key) == :collecting,
      do: Process.put(key, result)

    result
  end

  @doc """
  Computes whole-card matcher options (`[spell_card?: ..., station_card?: ...]`)
  once per card before matching its individual normalized abilities.
  """
  def card_options(abilities, spell_card?) do
    [spell_card?: spell_card?, station_card?: station_card?(abilities)]
  end

  @doc """
  CR 722.1 / CR 702.184a: Returns `true` iff any normalized ability on the card
  is `"Station"`. Used to gate `:station_striation` templates so die-roll tables
  (`"20+ | ..."`) never match as station striations.
  """
  @spec station_card?([NormalizedAbility.t()]) :: boolean()
  def station_card?(norm_abilities) when is_list(norm_abilities) do
    Enum.any?(norm_abilities, fn
      %NormalizedAbility{text: "Station"} -> true
      _ -> false
    end)
  end

  @doc """
  Exhaustively enumerates every valid match for `ab` across all matcher stages:
  Stage 1 (keywords), Stage 2 (whole abilities or multi-sentence static groups),
  Stage 3a (composed prefix + clauses), Stage 3b (bare spell clauses when
  `spell_card?: true`), and Stage 4 (modal spells and abilities).

  Accepts the same options as `match/3` (`:spell_card?`, `:allow_grantor?`,
  `:forbid_self_other?`, `:station_card?`).
  """
  @spec all_matches(Library.t(), NormalizedAbility.t(), keyword()) :: [{map(), match_meta()}]
  def all_matches(%Library{} = library, %NormalizedAbility{} = ab, opts \\ []) do
    spell_card? = Keyword.get(opts, :spell_card?, false)
    allow_grantor? = Keyword.get(opts, :allow_grantor?, false)
    forbid_self_other? = Keyword.get(opts, :forbid_self_other?, false)
    station_card? = Keyword.get(opts, :station_card?, false)

    keyword_matches(library, ab) ++
      whole_ability_matches(
        library,
        ab,
        spell_card?,
        allow_grantor?,
        forbid_self_other?,
        station_card?
      ) ++
      composed_matches(library, ab, spell_card?, allow_grantor?, forbid_self_other?) ++
      if(spell_card?, do: spell_clause_matches(library, ab, forbid_self_other?), else: []) ++
      modal_matches(library, ab, spell_card?, forbid_self_other?)
  end

  @doc """
  Derives inner-body scan extractors (`quoted?`, `reflexive`, `delayed`) directly
  from the templates present in `library` (never a hardcoded phrase list), so new
  proposed reflexive, delayed, or quoted patterns are automatically covered by
  tool-side ambiguity diagnostics.
  """
  @spec inner_body_extractors(Library.t()) :: %{
          quoted?: boolean(),
          reflexive: [{String.t(), Regex.t()}],
          delayed: [{String.t(), Regex.t()}]
        }
  def inner_body_extractors(%Library{} = library) do
    entries = library.abilities ++ library.clauses ++ library.prefixes

    quoted? =
      Enum.any?(entries, fn entry ->
        Enum.any?(Map.get(entry, :slots, []), fn {_name, type} ->
          type in [:quoted_ability, :granted_ability, :token_ability]
        end)
      end)

    reflexive = derive_slot_body_extractors(entries, :reflexive_body)
    delayed = derive_slot_body_extractors(entries, :delayed_body)

    %{quoted?: quoted?, reflexive: reflexive, delayed: delayed}
  end

  @doc """
  Diagnostic ambiguity checker for tooling (`Preme.Templates.Checker` and
  `Preme.Templates.DryRun`).

  Without altering `match/3` or `all_matches/3`, surfaces every ambiguity on `ab`:

    * multiple top-level matches (`{:ambiguous_match, template_id_lists}`);
    * slot-level ambiguities (`{:ambiguous_subject, ...}`,
      `{:ambiguous_quoted_ability, ...}`, `{:ambiguous_granted_ability, ...}`,
      `{:ambiguous_token_ability, ...}`, `{:ambiguous_delayed_body, ...}`,
      `{:ambiguous_reflexive_body, ...}`) that normal matching folds into `:nomatch`;
    * multiple matches or slot ambiguities on any modal bullet (even when another
      bullet is unmatched);
    * every occurrence of an inner quoted, reflexive, or delayed body derived
      from `library` (via `Regex.scan`, recursing up to depth 2 for quoted spans).

  ## Options

    * `:spell_card?` — forwarded to `all_matches/3` and slot diagnostics (default `false`)
    * `:allow_grantor?` — forwarded to `all_matches/3` (default `false`)
    * `:forbid_self_other?` — forwarded to `all_matches/3` and modal bullet
      diagnostics (default `false`)
    * `:extractors` — precomputed result of `inner_body_extractors/1`
    * `:depth` — current quoted-ability recursion depth (default `0`, capped at `2`)
  """
  @spec diagnose_ambiguities(Library.t(), NormalizedAbility.t(), keyword()) :: [term()]
  def diagnose_ambiguities(%Library{} = library, %NormalizedAbility{} = ab, opts \\ []) do
    spell_card? = Keyword.get(opts, :spell_card?, false)
    allow_grantor? = Keyword.get(opts, :allow_grantor?, false)
    forbid_self_other? = Keyword.get(opts, :forbid_self_other?, false)
    extractors = Keyword.get_lazy(opts, :extractors, fn -> inner_body_extractors(library) end)
    depth = Keyword.get(opts, :depth, 0)

    top_ambs =
      case all_matches(library, ab,
             spell_card?: spell_card?,
             allow_grantor?: allow_grantor?,
             forbid_self_other?: forbid_self_other?
           ) do
        many when length(many) > 1 ->
          [{:ambiguous_match, Enum.map(many, fn {_c, meta} -> meta.template_ids end)}]

        _ ->
          []
      end

    slot_ambs = diagnose_slot_ambiguities(library, ab, spell_card?, forbid_self_other?)
    inner_ambs = diagnose_inner_bodies(library, ab, extractors, depth)

    Enum.uniq(top_ambs ++ slot_ambs ++ inner_ambs)
  end

  @doc """
  CR 603.7: Compiles the body of a delayed triggered ability (for example,
  `"copy that spell. You may choose new targets for the copy."`) as a clause
  sequence in its own target scope (slot IDs restart at `:t1`), so its targets
  belong to the delayed trigger and are chosen when it is put on the stack
  (CR 603.3d), never when the creating spell or ability is announced.

  Defaults `trigger_event` to `:cast_spell` and `trigger_filter` to `:any`.
  When `trigger_event == :dies`, rejects multi-sentence bodies so trailing
  unconditional sentences are never absorbed into the delayed trigger.

  Returns `{:ok, %{targets: specs, effect: effect, text: text}}` for exactly
  one valid match, `{:error, {:unsupported_delayed_body, text}}` for none, or
  `{:error, {:ambiguous_delayed_body, text, count}}` for multiple matches.
  """
  @spec match_delayed_body(Library.t(), String.t(), term(), term()) ::
          {:ok, map()} | {:error, term()}
  def match_delayed_body(
        %Library{} = library,
        text,
        trigger_event \\ :cast_spell,
        trigger_filter \\ :any
      )
      when is_binary(text) do
    case match_delayed_body_with_trace(library, text, trigger_event, trigger_filter) do
      {:ok, body, _trace} -> {:ok, body}
      {:error, _} = err -> err
    end
  end

  # Traced counterpart called by `Preme.Templates.Slots` when parsing `:delayed_body`
  # slots; enforces a single-sentence guard on `:dies` triggers so trailing sentences
  # outside the delayed trigger are not mis-scoped inside it.
  @doc false
  @spec match_delayed_body_with_trace(Library.t(), String.t(), term(), term()) ::
          {:ok, map(),
           %{subject_ids: [String.t()], nested_ids: [String.t()], breakdowns: [map()]}}
          | {:error, term()}
  def match_delayed_body_with_trace(
        %Library{} = library,
        text,
        trigger_event \\ :cast_spell,
        trigger_filter \\ :any
      )
      when is_binary(text) do
    if trigger_event == :dies and not single_sentence_delayed_body?(text) do
      {:error, {:unsupported_delayed_body, text}}
    else
      do_match_delayed_body_with_trace(library, text, trigger_event, trigger_filter)
    end
  end

  defp single_sentence_delayed_body?(text) do
    match?({_first, ""}, split_first_sentence(text))
  end

  defp do_match_delayed_body_with_trace(library, text, trigger_event, trigger_filter) do
    matches =
      triggered_body_matches(library, text, trigger_event, trigger_filter, fn effect,
                                                                              specs,
                                                                              raw_ids ->
        ab = %{
          kind: :triggered,
          event: trigger_event,
          filter: trigger_filter,
          targets: specs,
          effect: effect,
          source_zones: [:battlefield]
        }

        if validate_candidate(ab) == :ok,
          do: [{%{targets: specs, effect: effect, text: text}, raw_ids}],
          else: []
      end)

    case matches do
      [{one, raw_ids}] ->
        triggered_body_result(one, raw_ids)

      [] ->
        {:error, {:unsupported_delayed_body, text}}

      many ->
        {:error, {:ambiguous_delayed_body, text, length(many)}}
    end
  end

  @doc """
  CR 603.12: Compiles the body of a reflexive triggered ability (for example,
  `"put X +1/+1 counters on {SELF}."`) as a clause sequence in its own target
  scope (slot IDs restart at `:t1`), validated via
  `Preme.IR.Validator.validate_reflexive_body/2` so `:x` value references remain
  legal.

  Returns `{:ok, %{targets: specs, effect: effect, text: text}}` for exactly
  one valid match, `{:error, {:unsupported_reflexive_body, text}}` for none, or
  `{:error, {:ambiguous_reflexive_body, text, count}}` for multiple matches.
  """
  @spec match_reflexive_body(Library.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def match_reflexive_body(%Library{} = library, text) when is_binary(text) do
    case match_reflexive_body_with_trace(library, text) do
      {:ok, body, _trace} -> {:ok, body}
      {:error, _} = err -> err
    end
  end

  # Traced counterpart called by `Preme.Templates.Slots` when parsing `:reflexive_body`
  # slots.
  @doc false
  @spec match_reflexive_body_with_trace(Library.t(), String.t()) ::
          {:ok, map(),
           %{subject_ids: [String.t()], nested_ids: [String.t()], breakdowns: [map()]}}
          | {:error, term()}
  def match_reflexive_body_with_trace(%Library{} = library, text) when is_binary(text) do
    matches =
      triggered_body_matches(library, text, :reflexive, nil, fn effect, specs, raw_ids ->
        if Validator.validate_reflexive_body(effect, specs) == :ok do
          [{%{targets: specs, effect: effect, text: text}, raw_ids}]
        else
          []
        end
      end)

    case matches do
      [{one, raw_ids}] ->
        triggered_body_result(one, raw_ids)

      [] ->
        {:error, {:unsupported_reflexive_body, text}}

      many ->
        {:error, {:ambiguous_reflexive_body, text, length(many)}}
    end
  end

  defp triggered_body_matches(library, text, trigger_event, trigger_filter, validate) do
    m_ctx =
      build_match_ctx(
        ability_kind: :triggered,
        trigger_event: trigger_event,
        trigger_filter: trigger_filter,
        spell_card?: false,
        forbid_self_other?: true,
        subject_parts: library.subject_parts
      )

    text
    |> match_clause_sequence(library, :start, 0, m_ctx)
    |> Enum.flat_map(fn {ops, specs, raw_ids} ->
      {effect, specs} = lower_divided_specs(combine_ops(ops), specs)

      validate.(effect, specs, raw_ids)
    end)
    |> Enum.uniq()
  end

  defp triggered_body_result(one, raw_ids) do
    {tids, sub_ids, nested_ids, breakdowns} = split_trace_ids(raw_ids)

    {:ok, one,
     %{
       subject_ids: sub_ids,
       nested_ids: Enum.uniq(tids ++ nested_ids),
       breakdowns: breakdowns
     }}
  end

  # --- Stage 1: keyword line (plain and parameterized keywords) ---

  defp keyword_matches(%Library{keywords: kw_map}, %NormalizedAbility{
         line: line,
         text: text,
         bullets: nil
       }) do
    if text == "" or String.contains?(text, "\n") do
      []
    else
      text
      |> split_keyword_tokens()
      |> parse_keyword_tokens(kw_map)
      |> build_keyword_ability_matches(line)
    end
  end

  defp keyword_matches(_library, _ab), do: []

  defp parse_keyword_tokens(parts, kw_map) do
    Enum.reduce_while(parts, {:ok, [], []}, fn raw_kw, {:ok, acc_kws, acc_ids} ->
      case parse_keyword_token(raw_kw, kw_map) do
        {:ok, kw, tid} -> {:cont, {:ok, acc_kws ++ [kw], acc_ids ++ [tid]}}
        {:ok_many, kws, tid} -> {:cont, {:ok, acc_kws ++ kws, acc_ids ++ [tid]}}
        :nomatch -> {:halt, :nomatch}
      end
    end)
  end

  defp build_keyword_ability_matches({:ok, [_ | _] = kws, tids}, line) do
    compiled = %{id: {:line, line}, line: line, kind: :keyword, keywords: kws}

    if validate_candidate(compiled) == :ok do
      [
        {compiled,
         %{
           stage: :keyword,
           template_ids: tids,
           subject_template_ids: [],
           nested_template_ids: [],
           line_template_ids: %{line => normalize_id_list(tids)}
         }}
      ]
    else
      []
    end
  end

  defp build_keyword_ability_matches(_other, _line), do: []

  # Splits a keyword line on ", " or "; " while keeping compound "ward—<cost1>, <cost2>."
  # tokens intact (e.g. "Flying, ward—{3}, Pay 3 life." -> ["Flying", "ward—{3}, Pay 3 life."]),
  # requiring explicit ", " or "; " separators around every ward clause.
  defp split_keyword_tokens(text) do
    case Regex.split(~r/(ward—[^.\n]+\.)/iu, text, include_captures: true, trim: true) do
      [single] -> split_single_keyword_segment(single)
      segments -> split_multi_ward_segments(segments, text)
    end
  end

  defp split_single_keyword_segment(single) do
    if ward_clause?(String.trim(single)) do
      [String.trim(single)]
    else
      split_plain_keyword_tokens(single)
    end
  end

  defp split_multi_ward_segments(segments, text) do
    if valid_ward_separators?(segments) do
      last_idx = length(segments) - 1

      segments
      |> Enum.with_index()
      |> Enum.flat_map(fn {seg, idx} -> split_ward_neighbor_segment(seg, idx, last_idx) end)
    else
      # Preserve unsplit malformed text so parse_keyword_token rejects it.
      [text]
    end
  end

  defp valid_ward_separators?(segments) do
    segments
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.all?(fn [a, b] -> ward_pair_valid?(a, b) end)
  end

  defp ward_pair_valid?(a, b) do
    case {ward_clause?(a), ward_clause?(b)} do
      {false, true} -> String.ends_with?(a, ", ") or String.ends_with?(a, "; ")
      {true, false} -> String.starts_with?(b, ", ") or String.starts_with?(b, "; ")
      _ -> false
    end
  end

  defp ward_clause?(str), do: Regex.match?(~r/\Award—[^.\n]+\.\z/iu, str)

  defp split_ward_neighbor_segment(seg, idx, last_idx) do
    if ward_clause?(seg) do
      [seg]
    else
      split_non_ward_segment(seg, idx > 0, idx < last_idx)
    end
  end

  defp split_non_ward_segment(sep, true, true) when sep in [", ", "; "], do: []

  defp split_non_ward_segment(seg, true, true) do
    seg
    |> strip_leading_kw_sep()
    |> strip_trailing_kw_sep()
    |> split_or_empty_token()
  end

  defp split_non_ward_segment(seg, false, true) do
    seg |> strip_trailing_kw_sep() |> split_or_empty_token()
  end

  defp split_non_ward_segment(seg, true, false) do
    seg |> strip_leading_kw_sep() |> split_or_empty_token()
  end

  defp split_non_ward_segment(seg, false, false),
    do: split_plain_keyword_tokens(seg)

  defp strip_leading_kw_sep(", " <> rest), do: rest
  defp strip_leading_kw_sep("; " <> rest), do: rest
  defp strip_leading_kw_sep(seg), do: seg

  defp strip_trailing_kw_sep(seg) do
    cond do
      String.ends_with?(seg, ", ") -> String.replace_suffix(seg, ", ", "")
      String.ends_with?(seg, "; ") -> String.replace_suffix(seg, "; ", "")
      true -> seg
    end
  end

  defp split_or_empty_token(""), do: [""]
  defp split_or_empty_token(rest), do: split_plain_keyword_tokens(rest)

  # CR 702.16g: Keep compound protection clauses (", from ..." / ", and from ...") intact.
  defp split_plain_keyword_tokens(str) do
    Regex.split(~r/(?:; |, (?!from |and from ))/i, str, trim: false)
  end

  defp parse_keyword_token(raw_kw, kw_map) do
    trimmed = String.trim(raw_kw)
    norm = String.downcase(trimmed)

    case Map.fetch(kw_map, norm) do
      {:ok, %{atom: atom}} -> {:ok, atom, "keyword:#{atom}"}
      :error -> parse_parameterized_keyword_token(trimmed, norm)
    end
  end

  defp parse_parameterized_keyword_token(_trimmed, "protection from everything") do
    {:ok, {:protection, :everything}, "keyword:protection_from_everything"}
  end

  defp parse_parameterized_keyword_token(trimmed, _norm) do
    parsers = [
      &parse_protection_from_keyword/1,
      &parse_hexproof_from_keyword/1,
      &parse_ward_mana_keyword/1,
      &parse_ward_cost_list_keyword/1,
      &parse_bushido_keyword/1,
      &parse_soulshift_keyword/1,
      &parse_bloodthirst_keyword/1,
      &parse_bloodthirst_x_keyword/1,
      &parse_toxic_keyword/1,
      &parse_backup_keyword/1
    ]

    Enum.find_value(parsers, :nomatch, & &1.(trimmed))
  end

  defp parse_protection_from_keyword(trimmed) do
    with [_, qual_raw] <- Regex.run(~r/\Aprotection from (.+)\z/i, trimmed),
         {:ok, preds} <- Slots.parse_value(:protection_quality_list, qual_raw, %{}) do
      {:ok_many, Enum.map(preds, &{:protection, &1}), "keyword:protection_from"}
    else
      _ -> nil
    end
  end

  defp parse_hexproof_from_keyword(trimmed) do
    with [_, q] <- Regex.run(~r/\Ahexproof from ([a-z]+)\z/i, trimmed),
         {:ok, pred} <- Map.fetch(@hexproof_from_qualities, String.downcase(q)) do
      {:ok, {:hexproof_from, pred}, "keyword:hexproof_from"}
    else
      _ -> nil
    end
  end

  defp parse_ward_mana_keyword(trimmed) do
    with [_, cost_str] <-
           Regex.run(~r/\Award (\{[0-9WUBRGC\/]+\}(?:\{[0-9WUBRGC\/]+\})*)\z/i, trimmed),
         {:ok, mc} <- Slots.parse_value(:mana_cost, cost_str, %{}) do
      {:ok, {:ward, [{:mana, mc}]}, "keyword:ward"}
    else
      _ -> nil
    end
  end

  defp parse_ward_cost_list_keyword(trimmed) do
    with [_, cost_str] <- Regex.run(~r/\Award—(.+)\.\z/iu, trimmed),
         {:ok, costs} <- Slots.parse_value(:ward_cost_list, cost_str, %{}) do
      {:ok, {:ward, costs}, "keyword:ward"}
    else
      _ -> nil
    end
  end

  defp parse_bushido_keyword(trimmed) do
    case Regex.run(~r/\Abushido ([1-9][0-9]*)\z/i, trimmed) do
      [_, n_str] -> {:ok, {:bushido, String.to_integer(n_str)}, "keyword:bushido"}
      _ -> nil
    end
  end

  defp parse_soulshift_keyword(trimmed) do
    case Regex.run(~r/\Asoulshift (0|[1-9][0-9]*)\z/i, trimmed) do
      [_, n_str] -> {:ok, {:soulshift, String.to_integer(n_str)}, "keyword:soulshift"}
      _ -> nil
    end
  end

  defp parse_bloodthirst_keyword(trimmed) do
    case Regex.run(~r/\Abloodthirst ([1-9][0-9]*)\z/i, trimmed) do
      [_, n_str] -> {:ok, {:bloodthirst, String.to_integer(n_str)}, "keyword:bloodthirst"}
      _ -> nil
    end
  end

  defp parse_bloodthirst_x_keyword(trimmed) do
    if Regex.match?(~r/\Abloodthirst X\z/i, trimmed) do
      {:ok, :bloodthirst_x, "keyword:bloodthirst_x"}
    end
  end

  defp parse_toxic_keyword(trimmed) do
    case Regex.run(~r/\Atoxic ([1-9][0-9]*)\z/i, trimmed) do
      [_, n_str] -> {:ok, {:toxic, String.to_integer(n_str)}, "keyword:toxic"}
      _ -> nil
    end
  end

  defp parse_backup_keyword(trimmed) do
    case Regex.run(~r/\Abackup ([1-9][0-9]*)\z/i, trimmed) do
      [_, n_str] -> {:ok, {:backup, String.to_integer(n_str)}, "keyword:backup"}
      _ -> nil
    end
  end

  # --- Stage 2: whole-ability templates and multi-sentence static groups ---

  defp whole_ability_matches(
         %Library{} = library,
         %NormalizedAbility{
           line: line,
           text: text,
           bullets: nil
         },
         spell_card?,
         allow_grantor?,
         forbid_self_other?,
         station_card?
       ) do
    slot_ctx = slot_ctx(library)

    match_ctx =
      build_match_ctx(
        ability_kind: :ability,
        spell_card?: spell_card?,
        forbid_self_other?: forbid_self_other?,
        station_card?: station_card?,
        subject_parts: library.subject_parts
      )

    full_matches =
      match_single_whole_ability(
        library.abilities,
        text,
        line,
        slot_ctx,
        match_ctx,
        allow_grantor?
      )

    # Multi-sentence `:static_group` composition runs only when no single
    # whole-ability template matched the entire paragraph.
    if full_matches != [] do
      full_matches
    else
      match_static_group(
        library.abilities,
        text,
        line,
        slot_ctx,
        match_ctx,
        allow_grantor?
      )
    end
  end

  defp whole_ability_matches(
         _library,
         _ab,
         _spell_card?,
         _allow_grantor?,
         _forbid_self_other?,
         _station_card?
       ),
       do: []

  defp match_single_whole_ability(
         abilities,
         text,
         line,
         slot_ctx,
         match_ctx,
         allow_grantor?
       ) do
    abilities
    |> WordFilter.candidates(text)
    |> Enum.flat_map(
      &try_whole_ability_template(&1, text, line, slot_ctx, match_ctx, allow_grantor?)
    )
  end

  # CR 722.1 / CR 702.184a: Gate `:station_striation` templates to cards carrying
  # `"Station"` so die-roll tables do not match as station striations.
  defp try_whole_ability_template(
         %{kind: :station_striation},
         _text,
         _line,
         _slot_ctx,
         %{station_card?: false},
         _allow_grantor?
       ),
       do: []

  defp try_whole_ability_template(tmpl, text, line, slot_ctx, default_ctx, allow_grantor?) do
    with {:ok, raw_bindings, trace_tags} <- match_compiled_full(tmpl.compiled, text, slot_ctx),
         {:ok, bindings, specs, _next_idx, resolved_info} <-
           extract_target_slots(tmpl.slots, raw_bindings, 0, default_ctx),
         {:ok, ir} <- Instantiator.instantiate(tmpl.ir, bindings),
         compiled =
           ir
           |> Map.merge(%{id: {:line, line}, line: line, text: text})
           |> stamp_static_group_children(line)
           |> maybe_put_targets(specs),
         false <-
           Map.get(default_ctx, :forbid_self_other?, false) and
             ir_contains_other_atom?(compiled),
         :ok <- validate_candidate(compiled, allow_grantor?: allow_grantor?) do
      trace_tags = apply_resolved_subject_trace(trace_tags, resolved_info)
      {_, sub_ids, nested_ids, breakdowns} = split_trace_ids(trace_tags)

      [
        {compiled,
         %{
           stage: :ability,
           template_ids: [tmpl.id],
           subject_template_ids: sub_ids,
           nested_template_ids: nested_ids,
           subject_breakdowns: breakdowns,
           line_template_ids: %{line => normalize_id_list([tmpl.id | sub_ids ++ nested_ids])}
         }}
      ]
    else
      _ -> []
    end
  end

  defp match_static_group(
         abilities,
         text,
         line,
         slot_ctx,
         match_ctx,
         allow_grantor?
       ) do
    with true <- String.contains?(text, ". "),
         sentences when length(sentences) >= 2 <- Regex.split(~r/(?<=\.)\s+/, text),
         static_abilities = Enum.filter(abilities, &(&1.kind == :static)),
         per_sentence =
           match_static_sentences(
             static_abilities,
             sentences,
             line,
             slot_ctx,
             match_ctx,
             allow_grantor?
           ),
         false <- Enum.any?(per_sentence, &(&1 == [])) do
      per_sentence
      |> cartesian_product()
      |> Enum.flat_map(&build_static_group_match(&1, line, text, allow_grantor?))
    else
      _ -> []
    end
  end

  defp match_static_sentences(
         static_abilities,
         sentences,
         line,
         slot_ctx,
         match_ctx,
         allow_grantor?
       ) do
    Enum.map(sentences, fn sent ->
      static_abilities
      |> match_single_whole_ability(
        sent,
        line,
        slot_ctx,
        match_ctx,
        allow_grantor?
      )
      |> Enum.filter(fn {c, _m} -> c.kind == :static end)
    end)
  end

  defp build_static_group_match(combo, line, text, allow_grantor?) do
    stamped =
      combo
      |> Enum.flat_map(fn
        {%{kind: :static_group, statics: subs}, _meta} -> subs
        {static_ab, _meta} -> [static_ab]
      end)
      |> Enum.with_index(1)
      |> Enum.map(fn {static_ab, sub_idx} ->
        Map.merge(static_ab, %{id: {:line, line, sub_idx}, line: line})
      end)

    tids = Enum.flat_map(combo, fn {_ab, meta} -> meta.template_ids end)

    sub_ids =
      combo
      |> Enum.flat_map(fn {_ab, meta} -> Map.get(meta, :subject_template_ids, []) end)
      |> Enum.uniq()

    nested_ids =
      combo
      |> Enum.flat_map(fn {_ab, meta} -> Map.get(meta, :nested_template_ids, []) end)
      |> Enum.uniq()

    breakdowns =
      Enum.flat_map(combo, fn {_ab, meta} -> Map.get(meta, :subject_breakdowns, []) end)

    compiled = %{
      id: {:line, line},
      line: line,
      kind: :static_group,
      text: text,
      statics: stamped
    }

    if validate_candidate(compiled, allow_grantor?: allow_grantor?) == :ok do
      [
        {compiled,
         %{
           stage: :ability,
           template_ids: tids,
           subject_template_ids: sub_ids,
           nested_template_ids: nested_ids,
           subject_breakdowns: breakdowns,
           line_template_ids: %{line => normalize_id_list(tids ++ sub_ids ++ nested_ids)}
         }}
      ]
    else
      []
    end
  end

  # --- Stage 3a: composed prefix and clause sequences ---

  defp composed_matches(
         %Library{} = library,
         %NormalizedAbility{line: line, text: text, bullets: nil},
         spell_card?,
         allow_grantor?,
         forbid_self_other?
       ) do
    slot_ctx = slot_ctx(library)

    library.prefixes
    |> WordFilter.candidates(text)
    |> Enum.reject(&Map.has_key?(&1.envelope, :mode_count))
    |> Enum.flat_map(
      &match_composed_prefix(
        &1,
        library,
        slot_ctx,
        line,
        text,
        spell_card?,
        allow_grantor?,
        forbid_self_other?
      )
    )
  end

  defp composed_matches(_library, _ab, _spell_card?, _allow_grantor?, _forbid_self_other?), do: []

  defp match_composed_prefix(
         prefix,
         library,
         slot_ctx,
         line,
         text,
         spell_card?,
         allow_grantor?,
         forbid_self_other?
       ) do
    with {:ok, p_bindings, rest, p_trace} when rest != "" <-
           match_compiled_prefix(prefix.compiled, text, slot_ctx),
         {:ok, env} <- Instantiator.instantiate(prefix.envelope, p_bindings) do
      # CR 602.5b / CR 602.2 / CR 603.2: Trailing activation or trigger restrictions
      {body_rest, restrictions} = extract_prefix_restrictions(env.kind, rest)

      m_ctx =
        build_match_ctx(
          env: env,
          prefix_pattern: prefix.pattern,
          spell_card?: spell_card?,
          forbid_self_other?: forbid_self_other?,
          subject_parts: library.subject_parts
        )

      body_rest
      |> match_clause_sequence(library, :start, 0, m_ctx)
      |> Enum.flat_map(
        &build_composed_match(
          &1,
          env,
          prefix.id,
          p_trace,
          restrictions,
          line,
          text,
          allow_grantor?
        )
      )
    else
      _ -> []
    end
  end

  defp extract_prefix_restrictions(:activated, rest) do
    {body_rest, timing, mpt, mpo, act_cond} = strip_activation_restrictions(rest)

    {body_rest,
     %{
       timing: timing,
       max_per_turn: mpt,
       max_per_object: mpo,
       max_triggers_per_turn: nil,
       activation_condition: act_cond
     }}
  end

  defp extract_prefix_restrictions(:triggered, rest) do
    {body_rest, mtpt} = strip_trigger_restrictions(rest)

    {body_rest,
     %{
       timing: nil,
       max_per_turn: nil,
       max_per_object: nil,
       max_triggers_per_turn: mtpt,
       activation_condition: nil
     }}
  end

  defp extract_prefix_restrictions(_kind, rest) do
    {rest,
     %{
       timing: nil,
       max_per_turn: nil,
       max_per_object: nil,
       max_triggers_per_turn: nil,
       activation_condition: nil
     }}
  end

  defp trigger_condition_mentions_self_only?(env) do
    conds = [Map.get(env, :condition), Map.get(env, :trigger_condition)] |> Enum.reject(&is_nil/1)

    conds != [] and
      Enum.any?(conds, &op_references_subject?(&1, :self)) and
      not Enum.any?(conds, &op_references_subject?(&1, :triggering_object))
  end

  defp build_composed_match(
         {ops, specs, raw_clause_ids},
         env,
         prefix_id,
         prefix_trace,
         restrictions,
         line,
         text,
         allow_grantor?
       ) do
    {effect, specs} = lower_divided_specs(combine_ops(ops), specs)

    compiled =
      env
      |> Map.merge(%{id: {:line, line}, line: line, text: text, targets: specs, effect: effect})
      |> apply_composed_restrictions(restrictions)

    if validate_candidate(compiled, allow_grantor?: allow_grantor?) == :ok do
      extra = restriction_template_ids(restrictions)

      {clause_ids, sub_ids, nested_ids, breakdowns} =
        split_trace_ids(prefix_trace ++ raw_clause_ids)

      tids = [prefix_id | clause_ids] ++ extra

      [
        {compiled,
         %{
           stage: :composed,
           template_ids: tids,
           subject_template_ids: sub_ids,
           nested_template_ids: nested_ids,
           subject_breakdowns: breakdowns,
           line_template_ids: %{line => normalize_id_list(tids ++ sub_ids ++ nested_ids)}
         }}
      ]
    else
      []
    end
  end

  defp apply_composed_restrictions(compiled, restrictions) do
    Enum.reduce(restrictions, compiled, fn
      {_k, nil}, acc ->
        acc

      {:activation_condition, new_cond}, acc ->
        case Map.get(acc, :activation_condition) do
          nil -> Map.put(acc, :activation_condition, new_cond)
          existing -> Map.put(acc, :activation_condition, {:and, [existing, new_cond]})
        end

      {k, v}, acc ->
        Map.put(acc, k, v)
    end)
  end

  defp restriction_template_ids(restrictions) do
    mpt_tag =
      case restrictions.max_per_turn do
        nil -> nil
        1 -> "once_per_turn"
        _ -> "max_per_turn"
      end

    [
      {restrictions.timing == :sorcery, "sorcery_only"},
      {not is_nil(mpt_tag), mpt_tag},
      {not is_nil(restrictions.max_per_object), "once"},
      {not is_nil(restrictions.max_triggers_per_turn), "triggers_once_per_turn"},
      {not is_nil(restrictions.activation_condition), "activation_condition"}
    ]
    |> Enum.filter(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  # --- Stage 3b: bare spell clauses (instant and sorcery cards only) ---

  defp spell_clause_matches(
         %Library{} = library,
         %NormalizedAbility{
           line: line,
           text: text,
           bullets: nil
         },
         forbid_self_other?
       ) do
    m_ctx =
      build_match_ctx(
        ability_kind: :spell,
        spell_card?: true,
        forbid_self_other?: forbid_self_other?,
        subject_parts: library.subject_parts
      )

    text
    |> match_clause_sequence(library, :start, 0, m_ctx)
    |> Enum.flat_map(fn {ops, specs, raw_clause_ids} ->
      {effect, specs} = lower_divided_specs(combine_ops(ops), specs)

      compiled = %{
        id: {:line, line},
        line: line,
        kind: :spell,
        text: text,
        targets: specs,
        effect: effect
      }

      if validate_candidate(compiled) == :ok do
        {clause_ids, sub_ids, nested_ids, breakdowns} = split_trace_ids(raw_clause_ids)

        [
          {compiled,
           %{
             stage: :spell,
             template_ids: clause_ids,
             subject_template_ids: sub_ids,
             nested_template_ids: nested_ids,
             subject_breakdowns: breakdowns,
             line_template_ids: %{line => normalize_id_list(clause_ids ++ sub_ids ++ nested_ids)}
           }}
        ]
      else
        []
      end
    end)
  end

  defp spell_clause_matches(_library, _ab, _forbid_self_other?), do: []

  # --- Stage 4: modal spells and abilities (CR 700.2, `bullets != nil`) ---

  defp modal_matches(
         %Library{} = library,
         %NormalizedAbility{line: line, text: text, bullets: [_ | _] = bullets},
         spell_card?,
         forbid_self_other?
       ) do
    [header | _] = String.split(text, "\n", parts: 2)
    header = String.trim(header)
    slot_ctx = slot_ctx(library)
    bullet_texts = Enum.map(bullets, &strip_bullet_marker/1)

    headers =
      match_spell_modal_headers(header, spell_card?, slot_ctx) ++
        match_ability_modal_headers(library.prefixes, header, slot_ctx)

    Enum.flat_map(
      headers,
      &build_modal_header_matches(
        &1,
        bullet_texts,
        library,
        line,
        text,
        spell_card?,
        forbid_self_other?
      )
    )
  end

  defp modal_matches(_library, _ab, _spell_card?, _forbid_self_other?), do: []

  defp strip_bullet_marker(bullet) do
    bullet
    |> String.trim()
    |> String.replace_prefix("• ", "")
    |> String.replace_prefix("•", "")
    |> String.trim()
  end

  defp match_spell_modal_headers(_header, false, _slot_ctx), do: []

  defp match_spell_modal_headers(header, true, slot_ctx) do
    cond do
      match = Regex.run(~r/\AChoose (one|two|three|four|five) —\z/, header) ->
        [_, count_word] = match
        {:ok, n} = Slots.parse_value(:mode_count, count_word, slot_ctx)
        [{%{kind: :spell}, n, "modal_spell", []}]

      match =
          Regex.run(
            ~r/\AChoose (up to )?(one|two|three|four|five)\. You may choose the same mode more than once\.(?: —)?\z/,
            header
          ) ->
        [_, up_to_str, count_word] = match
        {:ok, n} = Slots.parse_value(:mode_count, count_word, slot_ctx)
        mc = if up_to_str != "", do: {:up_to, n}, else: n
        [{%{kind: :spell, allow_repeat_modes?: true}, mc, "modal_spell_repeat", []}]

      true ->
        []
    end
  end

  defp match_ability_modal_headers(prefixes, header, slot_ctx) do
    prefixes
    |> Enum.filter(&modal_prefix?/1)
    |> WordFilter.candidates(header)
    |> Enum.flat_map(&match_ability_modal_prefix(&1, header, slot_ctx))
  end

  defp match_ability_modal_prefix(prefix, header, slot_ctx) do
    with {:ok, p_bindings, rest, p_trace} <-
           match_compiled_prefix(prefix.compiled, header, slot_ctx),
         {:ok, env} <- Instantiator.instantiate(prefix.envelope, p_bindings),
         {:ok, mode_count, unique?, repeat?} <- parse_modal_rest(env, rest, slot_ctx) do
      env =
        env
        |> maybe_mark_unique_modes(unique?)
        |> maybe_mark_repeat_modes(repeat?)

      [{env, mode_count, "modal:" <> prefix.id, p_trace}]
    else
      _ -> []
    end
  end

  defp modal_prefix?(%{kind: :triggered}), do: true
  defp modal_prefix?(%{kind: :activated, envelope: %{mode_count: _}}), do: true
  defp modal_prefix?(_), do: false

  defp parse_modal_rest(%{kind: :activated, mode_count: n}, "", _slot_ctx),
    do: {:ok, n, false, false}

  defp parse_modal_rest(%{kind: :activated}, _, _), do: :nomatch

  defp parse_modal_rest(%{kind: :triggered}, rest, slot_ctx) do
    cond do
      match =
          Regex.run(
            ~r/\Achoose (one|two|three|four|five)( that hasn't been chosen)? —\z/i,
            rest
          ) ->
        [_, count_word | unique_part] = match

        with {:ok, n} <- Slots.parse_value(:mode_count, count_word, slot_ctx) do
          {:ok, n, match?([s] when s != "", unique_part), false}
        end

      match =
          Regex.run(
            ~r/\Achoose (up to )?(one|two|three|four|five)\. You may choose the same mode more than once\.(?: —)?\z/i,
            rest
          ) ->
        [_, up_to_str, count_word] = match
        parse_trigger_repeat_mode_count(up_to_str, count_word, slot_ctx)

      true ->
        :nomatch
    end
  end

  defp parse_trigger_repeat_mode_count(up_to_str, count_word, slot_ctx) do
    with {:ok, n} <- Slots.parse_value(:mode_count, count_word, slot_ctx) do
      mc = if up_to_str != "", do: {:up_to, n}, else: n
      {:ok, mc, false, true}
    end
  end

  defp maybe_mark_unique_modes(env, true), do: Map.put(env, :unique_modes_per_object?, true)
  defp maybe_mark_unique_modes(env, false), do: env

  defp maybe_mark_repeat_modes(env, true), do: Map.put(env, :allow_repeat_modes?, true)
  defp maybe_mark_repeat_modes(env, false), do: env

  defp build_modal_header_matches(
         {env, mode_count, header_id, p_trace},
         bullet_texts,
         library,
         line,
         text,
         spell_card?,
         forbid_self_other?
       ) do
    bullet_ctx =
      build_match_ctx(
        env: env,
        spell_card?: spell_card? or env.kind == :spell,
        forbid_self_other?: forbid_self_other?,
        subject_parts: library.subject_parts
      )

    per_bullet =
      Enum.map(bullet_texts, &match_clause_sequence(&1, library, :start, 0, bullet_ctx))

    if Enum.any?(per_bullet, &(&1 == [])) do
      []
    else
      per_bullet
      |> cartesian_product()
      |> Enum.flat_map(
        &build_modal_combo_match(
          &1,
          bullet_texts,
          env,
          mode_count,
          header_id,
          p_trace,
          line,
          text
        )
      )
    end
  end

  defp build_modal_combo_match(
         combo,
         bullet_texts,
         env,
         mode_count,
         header_id,
         p_trace,
         line,
         text
       ) do
    mode_specs =
      combo
      |> Enum.zip(bullet_texts)
      |> Enum.with_index(1)
      |> Enum.map(fn {{{b_ops, b_specs, _b_ids}, b_text}, idx} ->
        {b_effect, b_specs} = lower_divided_specs(combine_ops(b_ops), b_specs)
        %ModeSpec{id: idx, label: b_text, targets: b_specs, effect: b_effect}
      end)

    raw_clause_ids = p_trace ++ Enum.flat_map(combo, fn {_ops, _specs, ids} -> ids end)

    compiled =
      env
      |> Map.delete(:targets)
      |> Map.delete(:effect)
      |> Map.merge(%{
        id: {:line, line},
        line: line,
        text: text,
        modes: mode_specs,
        mode_count: mode_count,
        allow_repeat_modes?: Map.get(env, :allow_repeat_modes?, false)
      })

    # Activated abilities retain empty announcement fields until the selected mode
    # supplies targets and an effect (CR 602.2b).
    compiled =
      if env.kind == :activated,
        do: Map.merge(compiled, %{targets: [], effect: nil}),
        else: compiled

    if validate_candidate(compiled) == :ok do
      {clause_ids, sub_ids, nested_ids, breakdowns} = split_trace_ids(raw_clause_ids)
      {p_own, p_sub, p_nest, _} = split_trace_ids(p_trace)
      header_line_ids = normalize_id_list([header_id | p_own ++ p_sub ++ p_nest])

      bullet_line_map =
        combo
        |> Enum.with_index(1)
        |> Map.new(fn {{_b_ops, _b_specs, b_ids}, idx} ->
          {b_own, b_sub, b_nest, _} = split_trace_ids(b_ids)
          {line + idx, normalize_id_list(b_own ++ b_sub ++ b_nest)}
        end)

      line_template_ids = Map.put(bullet_line_map, line, header_line_ids)

      [
        {compiled,
         %{
           stage: :modal,
           template_ids: [header_id | clause_ids],
           subject_template_ids: sub_ids,
           nested_template_ids: nested_ids,
           subject_breakdowns: breakdowns,
           line_template_ids: line_template_ids
         }}
      ]
    else
      []
    end
  end

  defp match_clause_sequence("", _library, _prev_mode, _next_slot_idx, _m_ctx), do: []

  defp match_clause_sequence(text, %Library{} = library, prev_mode, next_slot_idx, m_ctx) do
    match_clauses_for_mode(text, library, prev_mode, next_slot_idx, m_ctx) ++
      match_may_clause_prefix(text, library, prev_mode, next_slot_idx, m_ctx) ++
      match_if_kicked_clause_prefix(text, library, prev_mode, next_slot_idx, m_ctx) ++
      match_then_sentence_prefix(text, library, prev_mode, next_slot_idx, m_ctx) ++
      match_may_cost_clause_prefix(text, library, prev_mode, next_slot_idx, m_ctx)
  end

  defp match_may_clause_prefix(_text, _library, :after_and_non_controller, _idx, _m_ctx), do: []

  defp match_may_clause_prefix(_text, _library, {:after_and_singular_player, _}, _idx, _m_ctx),
    do: []

  defp match_may_clause_prefix(text, library, _prev_mode, next_slot_idx, m_ctx) do
    case strip_you_may_prefix(text) do
      {:ok, after_may} -> match_single_atomic_may(after_may, library, next_slot_idx, m_ctx)
      :nomatch -> []
    end
  end

  defp match_if_kicked_clause_prefix(text, library, prev_mode, next_slot_idx, m_ctx)
       when prev_mode in [:start, :sentence] do
    case strip_if_kicked_prefix(text) do
      {:ok, after_kicked} ->
        match_single_atomic_if_kicked(after_kicked, library, next_slot_idx, m_ctx)

      :nomatch ->
        []
    end
  end

  defp match_if_kicked_clause_prefix(_text, _library, _prev_mode, _idx, _m_ctx), do: []

  defp match_then_sentence_prefix("Then " <> after_then, library, :sentence, next_slot_idx, m_ctx) do
    if String.starts_with?(after_then, "if ") or String.starts_with?(after_then, "you may ") do
      []
    else
      match_clause_sequence(after_then, library, :after_then, next_slot_idx, m_ctx)
    end
  end

  defp match_then_sentence_prefix(_text, _library, _prev_mode, _idx, _m_ctx), do: []

  defp match_may_cost_clause_prefix(text, library, prev_mode, next_slot_idx, m_ctx)
       when prev_mode in [:start, :sentence] do
    match_may_cost_if_you_do(text, library, next_slot_idx, m_ctx)
  end

  defp match_may_cost_clause_prefix(_text, _library, _prev_mode, _idx, _m_ctx), do: []

  defp match_clauses_for_mode(text, library, prev_mode, next_slot_idx, m_ctx) do
    library.clauses
    |> WordFilter.candidates(text)
    |> Enum.flat_map(fn clause ->
      if clause_allowed_in_mode?(clause, prev_mode) do
        match_single_clause_paths(clause, text, library, prev_mode, next_slot_idx, m_ctx)
      else
        []
      end
    end)
  end

  # CR 118.12 / CR 608.2c: Sentence-level "You may <cost>. If you do, <sentence>."
  # wrapper compiled in the outer target scope across pay-mana, discard-card, and
  # sacrifice-permanent optional costs. Rejects additional sentences after
  # "If you do, <sentence>." so multi-sentence conditional bodies (or "If you don't" /
  # "Otherwise" branches) fail loudly rather than compiling trailing sentences
  # unconditionally outside `:may_pay_cost`.
  defp match_may_cost_if_you_do(text, %Library{} = library, next_slot_idx, m_ctx) do
    with {:ok, costs, tag, after_if_you_do} <- parse_may_cost_header(text, m_ctx),
         {first_sentence, ""} <- split_first_sentence(after_if_you_do) do
      body_ctx =
        if cost_introduces_object?(costs),
          do: Map.put(m_ctx, :introduced_object?, true),
          else: m_ctx

      first_sentence
      |> match_clause_sequence(library, :start, next_slot_idx, body_ctx)
      |> Enum.flat_map(&wrap_may_cost_body(&1, costs, tag, m_ctx))
    else
      _ -> []
    end
  end

  defp parse_may_cost_header(text, m_ctx \\ build_match_ctx(ability_kind: :spell)) do
    parsers = [
      &parse_may_pay_mana_header/1,
      &parse_may_pay_energy_header/1,
      &parse_may_discard_random_header/1,
      &parse_may_discard_header/1,
      &parse_may_sacrifice_header(&1, m_ctx)
    ]

    Enum.find_value(parsers, :nomatch, & &1.(text))
  end

  defp parse_may_pay_mana_header(text) do
    with [_, cost_str, after_if_you_do] <-
           Regex.run(~r/\A[Yy]ou may pay ((?:\{[0-9WUBRGC\/]+\})+)\. If you do, (.+)\z/s, text),
         {:ok, mana_cost} <- Slots.parse_value(:mana_cost, cost_str, %{}) do
      {:ok, [{:mana, mana_cost}], "may_pay_mana", after_if_you_do}
    else
      _ -> nil
    end
  end

  defp parse_may_pay_energy_header(text) do
    with [_, amt_str, after_if_you_do] <-
           Regex.run(~r/\A[Yy]ou may pay ([^.\n]+)\. If you do, (.+)\z/s, text),
         {:ok, amount} <- Slots.parse_value(:energy_amount, amt_str, %{}) do
      {:ok, [{:pay_energy, amount}], "may_pay_energy", after_if_you_do}
    else
      _ -> nil
    end
  end

  defp parse_may_discard_random_header(text) do
    with [_, after_if_you_do] <-
           Regex.run(
             ~r/\A[Yy]ou may discard (?:a|one|1) card at random\. If you do, (.+)\z/s,
             text
           ) do
      {:ok, [{:discard_random, :card, 1}], "may_discard_random", after_if_you_do}
    end
  end

  defp parse_may_discard_header(text) do
    with [_, after_if_you_do] <-
           Regex.run(~r/\A[Yy]ou may discard (?:a|one|1) card\. If you do, (.+)\z/s, text) do
      {:ok, [{:discard, :card, 1}], "may_discard", after_if_you_do}
    end
  end

  defp parse_may_sacrifice_header(text, m_ctx) do
    with [_, filter_str, after_if_you_do] <-
           Regex.run(~r/\A[Yy]ou may sacrifice ([^.\n]+)\. If you do, (.+)\z/s, text),
         {:ok, pred} <- resolve_may_sacrifice_pred(String.trim(filter_str), m_ctx) do
      {:ok, [{:sacrifice, pred, 1}], "may_sacrifice", after_if_you_do}
    else
      _ -> nil
    end
  end

  defp resolve_may_sacrifice_pred("{SELF}", _m_ctx), do: {:ok, :self}

  defp resolve_may_sacrifice_pred(filter_str, m_ctx) do
    if String.downcase(filter_str) == "it" do
      case resolve_anaphora(:it, m_ctx, []) do
        {:ok, :self} -> {:ok, :self}
        _ -> :error
      end
    else
      Slots.parse_value(:sac_permanent_filter, filter_str, %{})
    end
  end

  defp wrap_may_cost_body({body_ops, body_specs, body_ids}, costs, tag, m_ctx) do
    wrapped =
      {:may_pay_cost, :controller, costs, %{if_paid: combine_ops(body_ops), if_not_paid: nil}}

    if Validator.validate_effect(wrapped, valid_slot_set(m_ctx, body_specs)) == :ok do
      [{[wrapped], body_specs, [tag | body_ids]}]
    else
      []
    end
  end

  defp split_first_sentence(text) do
    do_split_first_sentence(text, false, [])
  end

  defp do_split_first_sentence("", _in_q?, acc) do
    {acc |> Enum.reverse() |> IO.iodata_to_binary(), ""}
  end

  defp do_split_first_sentence(". " <> rest, false, acc) do
    sentence = [?. | acc] |> Enum.reverse() |> IO.iodata_to_binary()
    {sentence, String.trim_leading(rest, " ")}
  end

  # American-English sentence boundary ending in a quoted ability/emblem (`." <Next>`).
  defp do_split_first_sentence(".\" " <> rest, true, acc) do
    sentence = [?", ?. | acc] |> Enum.reverse() |> IO.iodata_to_binary()
    {sentence, String.trim_leading(rest, " ")}
  end

  defp do_split_first_sentence("\"" <> rest, in_q?, acc) do
    do_split_first_sentence(rest, not in_q?, [?" | acc])
  end

  defp do_split_first_sentence(<<ch::utf8, rest::binary>>, in_q?, acc) do
    do_split_first_sentence(rest, in_q?, [<<ch::utf8>> | acc])
  end

  # CR 702.33a: Sentence-level "If {SELF} was kicked, <atomic clause>." wrapper
  # (distinct from "... instead." replacement clauses).
  defp match_single_atomic_if_kicked(text, %Library{} = library, next_slot_idx, m_ctx) do
    slot_ctx = slot_ctx(library)

    library.clauses
    |> WordFilter.candidates(text)
    |> Enum.flat_map(
      &try_atomic_if_kicked_clause(&1, text, library, slot_ctx, next_slot_idx, m_ctx)
    )
  end

  defp try_atomic_if_kicked_clause(clause, text, library, slot_ctx, next_slot_idx, m_ctx) do
    with :any <- Map.get(clause, :continuation_mode, :any),
         [] <- Map.get(clause, :targets, []),
         {:ok, raw_bindings, rest, trace_tags} <-
           match_clause_compiled_prefix(clause, text, slot_ctx),
         {:ok, c_bindings, [], next_idx, resolved_info} <-
           extract_target_slots(clause.slots, raw_bindings, next_slot_idx, m_ctx),
         {:ok, inner_op} <- Instantiator.instantiate(clause.ir, c_bindings),
         wrapped = {:if, {:paid_cost?, :kicker}, inner_op, nil},
         :ok <- Validator.validate_effect(wrapped, valid_slot_set(m_ctx, [])) do
      next_ctx = advance_match_ctx(m_ctx, [], wrapped)
      trace_tags = apply_resolved_subject_trace(trace_tags, resolved_info)

      finish_sentence_rest(
        wrapped,
        [],
        ["if_kicked:" <> clause.id | trace_tags],
        rest,
        library,
        next_idx,
        next_ctx
      )
    else
      _ -> []
    end
  end

  # CR 603.5 / CR 608.2d: "you may <single atomic clause>." wraps ONLY that
  # atomic clause in {:may, :controller, op}, never mandatory ", then " / " and " follow-ups.
  defp match_single_atomic_may(text, %Library{} = library, next_slot_idx, m_ctx) do
    slot_ctx = slot_ctx(library)

    library.clauses
    |> WordFilter.candidates(text)
    |> Enum.flat_map(&try_atomic_may_clause(&1, text, library, slot_ctx, next_slot_idx, m_ctx))
  end

  defp try_atomic_may_clause(clause, text, library, slot_ctx, next_slot_idx, m_ctx) do
    with :any <- Map.get(clause, :continuation_mode, :any),
         [] <- Map.get(clause, :targets, []),
         false <- has_explicit_may_clause?(library, clause.id),
         {:ok, raw_bindings, rest, trace_tags} <-
           match_clause_compiled_prefix(clause, text, slot_ctx),
         {:ok, c_bindings, specs, next_idx, resolved_info} <-
           extract_target_slots(clause.slots, raw_bindings, next_slot_idx, m_ctx),
         {:ok, inner_op} <- Instantiator.instantiate(clause.ir, c_bindings),
         wrapped = wrap_atomic_may(inner_op),
         :ok <- Validator.validate_effect(wrapped, valid_slot_set(m_ctx, specs)) do
      next_ctx = advance_match_ctx(m_ctx, specs, wrapped)
      trace_tags = apply_resolved_subject_trace(trace_tags, resolved_info)

      finish_sentence_rest(
        wrapped,
        specs,
        ["may:" <> clause.id | trace_tags],
        rest,
        library,
        next_idx,
        next_ctx
      )
    else
      _ -> []
    end
  end

  # Suppresses the generic `"You may "` wrapper when an explicit `"may_<id>"`
  # clause exists in `library.clauses`, avoiding duplicate matches.
  defp has_explicit_may_clause?(%Library{clauses: clauses}, clause_id) do
    may_id = "may_" <> clause_id
    Enum.any?(clauses, &(&1.id == may_id))
  end

  # CR 118.12a: "You may [do something] unless [a player pays cost]" means
  # "[That player] may pay [cost]. If they don't, you may [do something]."
  # Explicitly set `bind_players?: false` so VM never rebinds `:controller` to the payer
  # and still runs `if_not_paid` under CR 800.4f if the payer departs.
  defp wrap_atomic_may({:counter_unless_pays, payer, costs, target}) do
    {:may_pay_cost, payer, costs,
     %{
       if_paid: nil,
       if_not_paid: {:may, :controller, {:counter_stack_object, target}},
       bind_players?: false
     }}
  end

  defp wrap_atomic_may({:may_pay_cost, payer, costs, %{if_paid: nil, if_not_paid: do_op} = opts})
       when not is_nil(do_op) do
    {:may_pay_cost, payer, costs,
     opts
     |> Map.put(:if_not_paid, {:may, :controller, do_op})
     |> Map.put(:bind_players?, false)}
  end

  defp wrap_atomic_may(inner_op), do: {:may, :controller, inner_op}

  defp match_single_clause_paths(
         clause,
         text,
         %Library{} = library,
         prev_mode,
         next_slot_idx,
         m_ctx
       ) do
    slot_ctx = clause_slot_ctx(library, clause)

    match_period_clause(clause, text, library, slot_ctx, prev_mode, next_slot_idx, m_ctx) ++
      match_compound_clause(clause, text, library, slot_ctx, prev_mode, next_slot_idx, m_ctx)
  end

  defp clause_slot_ctx(library, %{ir: {:create_delayed_trigger, %{event: :dies} = spec}}) do
    base = library |> slot_ctx() |> Map.put(:delayed_trigger_event, :dies)

    if Map.has_key?(spec, :filter),
      do: Map.put(base, :delayed_trigger_filter, {:predicate, {:type, :creature}}),
      else: Map.put(base, :delayed_trigger_filter, :from_prior_target)
  end

  defp clause_slot_ctx(library, %{ir: {:create_delayed_trigger, %{event: event}}}) do
    library |> slot_ctx() |> Map.put(:delayed_trigger_event, event)
  end

  defp clause_slot_ctx(library, _clause), do: slot_ctx(library)

  defp match_period_clause(clause, text, library, slot_ctx, prev_mode, next_slot_idx, m_ctx) do
    with {:ok, raw_bindings, rest, trace_tags} <-
           match_clause_compiled_prefix(clause, text, slot_ctx),
         {:ok, op, specs, next_idx, _c_bindings, resolved_info} <-
           instantiate_clause(clause, raw_bindings, prev_mode, next_slot_idx, m_ctx) do
      next_ctx = advance_match_ctx(m_ctx, specs, op)
      trace_tags = apply_resolved_subject_trace(trace_tags, resolved_info)
      finish_sentence_rest(op, specs, [clause.id | trace_tags], rest, library, next_idx, next_ctx)
    else
      _ -> []
    end
  end

  defp match_clause_compiled_prefix(clause, text, slot_ctx) do
    [clause.compiled | Map.get(clause, :compiled_alts, [])]
    |> Enum.find_value(:nomatch, fn comp ->
      case match_compiled_prefix(comp, text, slot_ctx) do
        {:ok, _, _, _} = ok -> ok
        _ -> nil
      end
    end)
  end

  defp match_compound_clause(clause, text, library, slot_ctx, prev_mode, next_slot_idx, m_ctx) do
    with no_dot when not is_nil(no_dot) <- Map.get(clause, :compiled_no_dot),
         {:ok, raw_bindings, rest, trace_tags} <- match_compiled_prefix(no_dot, text, slot_ctx),
         {:ok, op, specs, next_idx, c_bindings, resolved_info} <-
           instantiate_clause(clause, raw_bindings, prev_mode, next_slot_idx, m_ctx) do
      sing_subj = effective_singular_player_binding(clause, c_bindings, prev_mode)
      trace_tags = apply_resolved_subject_trace(trace_tags, resolved_info)

      match_connector_rest(
        {op, specs, [clause.id | trace_tags]},
        rest,
        library,
        prev_mode,
        next_idx,
        m_ctx,
        sing_subj
      )
    else
      _ -> []
    end
  end

  defp instantiate_clause(clause, raw_bindings, prev_mode, next_slot_idx, m_ctx) do
    clause_targets =
      case {Map.get(m_ctx, :spell_card?, false), Map.get(clause, :spell_targets)} do
        {true, st} when is_list(st) -> st
        _ -> Map.get(clause, :targets, [])
      end

    with {:ok, c_bindings, slot_specs, idx1, resolved_info} <-
           extract_target_slots(clause.slots, raw_bindings, next_slot_idx, m_ctx),
         {:ok, remapped_targets, remap, next_idx} <-
           allocate_clause_targets(clause_targets, idx1),
         {:ok, static_specs} <- Instantiator.instantiate(remapped_targets, c_bindings),
         {:ok, raw_op} <-
           clause.ir |> TargetSpec.remap_slots(remap) |> Instantiator.instantiate(c_bindings),
         specs = slot_specs ++ static_specs,
         {:ok, resolved_op} <- resolve_inline_op_anaphora(raw_op, m_ctx, specs),
         op = maybe_rebind_inherited(resolved_op, clause, prev_mode),
         :ok <- Validator.validate_effect(op, valid_slot_set(m_ctx, specs)) do
      {:ok, op, specs, next_idx, c_bindings, resolved_info}
    end
  end

  # Resolves literal `{:anaphoric, pronoun}` nodes embedded directly in YAML clause
  # IR (outside subject slots) once target slots for the clause have been allocated.
  defp resolve_inline_op_anaphora({:anaphoric, pron}, m_ctx, specs) do
    resolve_anaphora(pron, m_ctx, specs)
  end

  defp resolve_inline_op_anaphora(tuple, m_ctx, specs) when is_tuple(tuple) do
    with {:ok, list} <- resolve_inline_list_anaphora(Tuple.to_list(tuple), m_ctx, specs) do
      {:ok, List.to_tuple(list)}
    end
  end

  defp resolve_inline_op_anaphora(list, m_ctx, specs) when is_list(list) do
    resolve_inline_list_anaphora(list, m_ctx, specs)
  end

  defp resolve_inline_op_anaphora(%{} = map, m_ctx, specs) when not is_struct(map) do
    Enum.reduce_while(map, {:ok, %{}}, fn {k, v}, {:ok, acc} ->
      case resolve_inline_op_anaphora(v, m_ctx, specs) do
        {:ok, rv} -> {:cont, {:ok, Map.put(acc, k, rv)}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp resolve_inline_op_anaphora(other, _m_ctx, _specs), do: {:ok, other}

  defp resolve_inline_list_anaphora(list, m_ctx, specs) do
    result =
      Enum.reduce_while(list, {:ok, []}, fn elem, {:ok, acc} ->
        case resolve_inline_op_anaphora(elem, m_ctx, specs) do
          {:ok, re} -> {:cont, {:ok, [re | acc]}}
          {:error, _} = err -> {:halt, err}
        end
      end)

    case result do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      {:error, _} = err -> err
    end
  end

  defp finish_sentence_rest(op, specs, cids, "", _library, _next_idx, _m_ctx),
    do: [{[op], specs, cids}]

  defp finish_sentence_rest(op, specs, cids, " " <> next_raw, library, next_idx, m_ctx) do
    case String.trim_leading(next_raw, " ") do
      "" -> []
      next_text -> finish_next_sentence(op, specs, cids, next_text, library, next_idx, m_ctx)
    end
  end

  defp finish_sentence_rest(_op, _specs, _cids, _rest, _library, _next_idx, _m_ctx), do: []

  defp finish_next_sentence(op, specs, cids, next_text, library, next_idx, m_ctx) do
    case match_post_move_inspection(op, specs, cids, next_text, library, next_idx, m_ctx) do
      [_ | _] = post_move_matches ->
        post_move_matches

      [] ->
        Enum.map(
          match_clause_sequence(next_text, library, :sentence, next_idx, m_ctx),
          fn {more_ops, more_specs, more_ids} ->
            {[op | more_ops], specs ++ more_specs, cids ++ more_ids}
          end
        )
    end
  end

  defp match_post_move_inspection(
         {:move_zone, _, _, _} = op,
         specs,
         cids,
         next_text,
         library,
         next_idx,
         m_ctx
       ) do
    case parse_post_move_inspection(next_text) do
      {:ok, pred, when_tag, cond_sentence, trailing_rest} ->
        cond_sentence
        |> match_clause_sequence(library, :start, next_idx, m_ctx)
        |> Enum.flat_map(
          &wrap_post_move_body(
            &1,
            {op, specs, cids},
            {pred, when_tag, trailing_rest},
            library,
            next_idx,
            m_ctx
          )
        )

      :nomatch ->
        []
    end
  end

  defp match_post_move_inspection(_op, _specs, _cids, _next_text, _library, _next_idx, _m_ctx),
    do: []

  defp wrap_post_move_body(
         {body_ops, body_specs, body_ids},
         {op, specs, cids},
         {pred, when_tag, trailing_rest},
         library,
         next_idx,
         m_ctx
       ) do
    body_op = combine_ops(body_ops)

    wrapped =
      {:let, :moved, op, {:if, {:moved_matches?, {:var, :moved}, pred, when_tag}, body_op, nil}}

    all_specs = specs ++ body_specs
    ids_prefix = cids ++ ["if_moved" | body_ids]

    if Validator.validate_effect(wrapped, valid_slot_set(m_ctx, body_specs)) == :ok do
      append_post_move_trailing(
        wrapped,
        all_specs,
        ids_prefix,
        trailing_rest,
        library,
        next_idx + length(body_specs),
        advance_match_ctx(m_ctx, body_specs, body_op)
      )
    else
      []
    end
  end

  defp append_post_move_trailing(wrapped, all_specs, ids_prefix, "", _library, _idx, _ctx) do
    [{[wrapped], all_specs, ids_prefix}]
  end

  defp append_post_move_trailing(wrapped, all_specs, ids_prefix, trailing_rest, library, idx, ctx) do
    trailing_rest
    |> match_clause_sequence(library, :sentence, idx, ctx)
    |> Enum.map(fn {tail_ops, tail_specs, tail_ids} ->
      {[wrapped | tail_ops], all_specs ++ tail_specs, ids_prefix ++ tail_ids}
    end)
  end

  # Splits at the first sentence boundary (quote-aware) so only the single conditional
  # sentence is scoped under `{:if, {:moved_matches?, ...}, ...}`; any trailing sentences
  # execute unconditionally after the `:let`.
  defp parse_post_move_inspection(text) do
    {first_sentence, trailing} = split_first_sentence(text)

    cond do
      match =
          Regex.run(
            ~r/\AIf it's an? (Time Lord|[A-Z][A-Za-z'’-]*) card, (.+\.)\z/s,
            first_sentence
          ) ->
        [_, st, cond_sentence] = match

        if CreatureTypes.member?(st),
          do: {:ok, {:and, [:card, {:subtype, st}]}, :after, cond_sentence, trailing},
          else: :nomatch

      match =
          Regex.run(
            ~r/\AIf it was an? (artifact|creature|enchantment|instant|land|planeswalker|sorcery) card, (.+\.)\z/s,
            first_sentence
          ) ->
        [_, t_str, cond_sentence] = match

        {:ok, {:and, [:card, {:type, Map.fetch!(@post_move_card_types, t_str)}]}, :before,
         cond_sentence, trailing}

      true ->
        :nomatch
    end
  end

  defp strip_trigger_restrictions(rest) do
    if String.ends_with?(rest, " This ability triggers only once each turn.") do
      {String.replace_suffix(rest, " This ability triggers only once each turn.", ""), 1}
    else
      {rest, nil}
    end
  end

  # CR 601.2d: Lowers `{:divided, {:slot, id}, total}` nodes from effect IR onto
  # the matching `%TargetSpec{divide: total}` so cast/activation-time target
  # division knows the total amount to distribute.
  defp lower_divided_specs(effect, specs) do
    {lowered, div_map} = do_lower_divided(effect, %{})

    updated_specs =
      Enum.map(specs, fn %TargetSpec{id: id} = spec ->
        case Map.fetch(div_map, id) do
          {:ok, total} -> %{spec | divide: total}
          :error -> spec
        end
      end)

    {lowered, updated_specs}
  end

  defp do_lower_divided({:divided, {:slot, slot_id}, total}, acc) do
    {{:divided, slot_id}, Map.put(acc, slot_id, total)}
  end

  defp do_lower_divided(tuple, acc) when is_tuple(tuple) do
    {list, acc2} =
      tuple
      |> Tuple.to_list()
      |> Enum.map_reduce(acc, &do_lower_divided/2)

    {List.to_tuple(list), acc2}
  end

  defp do_lower_divided(list, acc) when is_list(list) do
    Enum.map_reduce(list, acc, &do_lower_divided/2)
  end

  defp do_lower_divided(map, acc) when is_map(map) and not is_struct(map) do
    {pairs, acc2} =
      Enum.map_reduce(map, acc, fn {k, v}, a ->
        {v2, a2} = do_lower_divided(v, a)
        {{k, v2}, a2}
      end)

    {Map.new(pairs), acc2}
  end

  defp do_lower_divided(other, acc), do: {other, acc}

  defp strip_activation_restrictions(rest) do
    strip_activation_restrictions_loop(rest, %{
      timing: nil,
      mpt: nil,
      mpo: nil,
      act_cond: nil
    })
  end

  defp strip_activation_restrictions_loop(rest, acc) do
    case strip_one_activation_sentence(rest, acc) do
      {:ok, next_rest, next_acc} ->
        strip_activation_restrictions_loop(next_rest, next_acc)

      :none ->
        {rest, acc.timing, acc.mpt, acc.mpo, acc.act_cond}
    end
  end

  defp strip_one_activation_sentence(rest, acc) do
    case strip_single_known_activation_sentence(rest, acc) do
      {:ok, _, _} = ok -> ok
      :none -> strip_compound_activation_sentence(rest, acc)
    end
  end

  defp strip_compound_activation_sentence(rest, acc) do
    case Regex.run(~r/\A(.+) Activate (.+)\.\z/s, rest) do
      [_, prefix_rest, clause_body] ->
        case parse_activation_restriction_body(clause_body, acc) do
          {:ok, next_acc} -> {:ok, prefix_rest, next_acc}
          :error -> :none
        end

      _ ->
        :none
    end
  end

  defp strip_single_known_activation_sentence(rest, acc) do
    cond do
      is_nil(acc.timing) and elem(strip_sorcery_timing(rest), 1) != nil ->
        {next_rest, timing} = strip_sorcery_timing(rest)
        {:ok, next_rest, %{acc | timing: timing}}

      elem(strip_activation_condition(rest), 1) != nil ->
        {next_rest, cond_expr} = strip_activation_condition(rest)
        {:ok, next_rest, merge_act_cond(acc, cond_expr)}

      is_nil(acc.mpt) and is_nil(acc.mpo) and
          (elem(strip_activation_limit(rest), 1) != nil or
             elem(strip_activation_limit(rest), 2) != nil) ->
        {next_rest, mpt, mpo} = strip_activation_limit(rest)
        {:ok, next_rest, %{acc | mpt: mpt, mpo: mpo}}

      true ->
        :none
    end
  end

  defp parse_activation_restriction_body(body, acc) do
    parts = String.split(body, " and ")

    Enum.reduce_while(parts, {:ok, acc}, fn part, {:ok, cur} ->
      case parse_single_activation_part(String.trim(part), cur) do
        {:ok, updated} -> {:cont, {:ok, updated}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp parse_single_activation_part("only as a sorcery", %{timing: nil} = acc),
    do: {:ok, %{acc | timing: :sorcery}}

  defp parse_single_activation_part("only during your turn", acc),
    do: {:ok, merge_act_cond(acc, :during_your_turn)}

  defp parse_single_activation_part("only once each turn", %{mpt: nil, mpo: nil} = acc),
    do: {:ok, %{acc | mpt: 1}}

  defp parse_single_activation_part("no more than once each turn", %{mpt: nil, mpo: nil} = acc),
    do: {:ok, %{acc | mpt: 1}}

  defp parse_single_activation_part("only once", %{mpt: nil, mpo: nil} = acc),
    do: {:ok, %{acc | mpo: 1}}

  defp parse_single_activation_part("no more than twice each turn", %{mpt: nil, mpo: nil} = acc),
    do: {:ok, %{acc | mpt: 2}}

  defp parse_single_activation_part("only if " <> cond_raw, acc) do
    case Slots.parse_value(:activation_condition, cond_raw, %{}) do
      {:ok, cond_expr} -> {:ok, merge_act_cond(acc, cond_expr)}
      _ -> :error
    end
  end

  defp parse_single_activation_part(part, %{mpt: nil, mpo: nil} = acc) do
    case Regex.run(~r/\A(?:only )?no more than ([a-z]+|[1-9][0-9]*) times each turn\z/, part) do
      [_, n_raw] ->
        case Slots.parse_value(:pos_number, n_raw, %{}) do
          {:ok, n} -> {:ok, %{acc | mpt: n}}
          _ -> :error
        end

      _ ->
        :error
    end
  end

  defp parse_single_activation_part(_part, _acc), do: :error

  defp merge_act_cond(%{act_cond: nil} = acc, cond_expr), do: %{acc | act_cond: cond_expr}

  defp merge_act_cond(%{act_cond: existing} = acc, cond_expr),
    do: %{acc | act_cond: {:and, [existing, cond_expr]}}

  # Kept for Manifest ClauseRecorder visibility alongside `strip_activation_restrictions/1`.
  defp strip_sorcery_timing(rest) do
    if String.ends_with?(rest, " Activate only as a sorcery.") do
      {String.replace_suffix(rest, " Activate only as a sorcery.", ""), :sorcery}
    else
      {rest, nil}
    end
  end

  defp strip_activation_condition(rest) do
    cond do
      String.ends_with?(rest, " Activate only during your turn, before attackers are declared.") ->
        {String.replace_suffix(
           rest,
           " Activate only during your turn, before attackers are declared.",
           ""
         ), :before_your_attackers}

      String.ends_with?(rest, " Activate only during your upkeep.") ->
        {String.replace_suffix(rest, " Activate only during your upkeep.", ""),
         :during_your_upkeep}

      String.ends_with?(rest, " Activate only during your turn.") ->
        {String.replace_suffix(rest, " Activate only during your turn.", ""), :during_your_turn}

      match = Regex.run(~r/\A(.+) Activate only if ([^.]+)\.\z/s, rest) ->
        [_, prefix_rest, cond_raw] = match
        parse_activation_condition_suffix(prefix_rest, cond_raw, rest)

      true ->
        {rest, nil}
    end
  end

  defp parse_activation_condition_suffix(prefix_rest, cond_raw, orig_rest) do
    case Slots.parse_value(:activation_condition, cond_raw, %{}) do
      {:ok, cond_expr} -> {prefix_rest, cond_expr}
      _ -> {orig_rest, nil}
    end
  end

  defp strip_activation_limit(rest) do
    cond do
      String.ends_with?(rest, " Activate only once each turn.") ->
        {String.replace_suffix(rest, " Activate only once each turn.", ""), 1, nil}

      String.ends_with?(rest, " Activate no more than twice each turn.") ->
        {String.replace_suffix(rest, " Activate no more than twice each turn.", ""), 2, nil}

      String.ends_with?(rest, " Activate only once.") ->
        {String.replace_suffix(rest, " Activate only once.", ""), nil, 1}

      true ->
        {rest, nil, nil}
    end
  end

  defp match_connector_rest(
         {op, specs, cids},
         " and " <> next_raw,
         library,
         _prev_mode,
         next_idx,
         m_ctx,
         sing_subj
       ) do
    next_text = String.trim_leading(next_raw, " ")

    if next_text == "" do
      []
    else
      next_mode = and_continuation_mode(op, sing_subj)
      next_ctx = advance_match_ctx(m_ctx, specs, op)

      Enum.map(
        match_clause_sequence(next_text, library, next_mode, next_idx, next_ctx),
        fn {more_ops, more_specs, more_ids} ->
          {[op | more_ops], specs ++ more_specs, cids ++ more_ids}
        end
      )
    end
  end

  defp match_connector_rest(
         {op, specs, cids},
         ", then " <> next_raw,
         library,
         _prev_mode,
         next_idx,
         m_ctx,
         sing_subj
       ) do
    next_text = String.trim_leading(next_raw, " ")

    if next_text == "" do
      []
    else
      next_mode =
        case sing_subj do
          {:ok, inherited} -> {:after_then_singular_player, inherited}
          _ -> :after_then
        end

      next_ctx = advance_match_ctx(m_ctx, specs, op)

      Enum.map(
        match_clause_sequence(next_text, library, next_mode, next_idx, next_ctx),
        fn {more_ops, more_specs, more_ids} ->
          {[op | more_ops], specs ++ more_specs, cids ++ more_ids}
        end
      )
    end
  end

  # Trailing resolution-time condition on a single atomic clause: "<clause> if <cond>."
  # Restricted to sentence-initial clauses (`:start` or `:sentence`) so compound
  # "A and B if C." / "A, then B if C." sentences fail loudly rather than mis-scoping C.
  defp match_connector_rest(
         {op, specs, [cid | trace_tags]},
         " if " <> _ = rest,
         library,
         prev_mode,
         next_idx,
         m_ctx,
         _sing_subj
       )
       when prev_mode in [:start, :sentence] do
    with [_, cond_str, after_dot] <- Regex.run(~r/\A (if [^.\n]+)\.(.*)\z/s, rest),
         {:ok, raw_cond} <- Slots.parse_value(:if_condition, cond_str, slot_ctx(library)),
         {:ok, cond_expr} <- resolve_trailing_if_cond(raw_cond, cond_str, op, specs),
         wrapped = {:if, cond_expr, op, nil},
         :ok <- Validator.validate_effect(wrapped, valid_slot_set(m_ctx, specs)) do
      next_ctx = advance_match_ctx(m_ctx, specs, wrapped)

      finish_sentence_rest(
        wrapped,
        specs,
        [cid <> ":if" | trace_tags],
        after_dot,
        library,
        next_idx,
        next_ctx
      )
    else
      _ -> []
    end
  end

  defp match_connector_rest(_matched, _rest, _library, _prev_mode, _next_idx, _m_ctx, _sing_subj),
    do: []

  # CR 702.33a/d / CR 115.4: In "<clause> if it was kicked.", "it" refers to the clause's
  # singular kickable object target (a spell or permanent, never a player or off-battlefield
  # card). When no target is introduced, allow `{SELF}` only if `op` has no non-`:self`
  # object reference (so e.g. `:enchanted_object` is never silently misbound to `{SELF}`).
  defp resolve_trailing_if_cond({:paid_cost?, :kicker}, "if it was kicked", op, []) do
    if op_has_non_self_object_ref?(op), do: :error, else: {:ok, {:paid_cost?, :kicker}}
  end

  defp resolve_trailing_if_cond(
         {:paid_cost?, :kicker},
         "if it was kicked",
         _op,
         [%TargetSpec{id: sid, count: 1, filter: filter}]
       ) do
    if kickable_target_filter?(Predicate.normalize(filter)) do
      {:ok, {:paid_cost?, :kicker, {:slot, sid}}}
    else
      :error
    end
  end

  defp resolve_trailing_if_cond({:paid_cost?, :kicker}, "if it was kicked", _op, _specs),
    do: :error

  defp resolve_trailing_if_cond(cond_expr, _cond_str, _op, _specs), do: {:ok, cond_expr}

  defp kickable_target_filter?(:spell), do: true
  defp kickable_target_filter?(:permanent), do: true

  defp kickable_target_filter?({:and, preds}) when is_list(preds) do
    Enum.any?(preds, &kickable_target_filter?/1) and
      not Enum.any?(preds, &non_kickable_filter_conjunct?/1)
  end

  defp kickable_target_filter?({:or, [_ | _] = preds}) do
    Enum.all?(preds, &kickable_target_filter?/1)
  end

  defp kickable_target_filter?(_other), do: false

  defp non_kickable_filter_conjunct?(p)
       when p in [
              :player,
              :opponent,
              :controller,
              :activated_ability,
              :triggered_ability,
              :suspended_card,
              :card,
              :permanent_card
            ],
       do: true

  defp non_kickable_filter_conjunct?({:in_zone, z}) when z != :battlefield, do: true

  defp non_kickable_filter_conjunct?({comb, preds})
       when comb in [:and, :or] and is_list(preds) do
    Enum.any?(preds, &non_kickable_filter_conjunct?/1)
  end

  defp non_kickable_filter_conjunct?(_other), do: false

  defp op_has_non_self_object_ref?(atom)
       when atom in [
              :grantor,
              :enchanted_object,
              :equipped_creature,
              :triggering_object,
              :sacrificed_cost_object,
              :convoking_creatures
            ],
       do: true

  defp op_has_non_self_object_ref?({tag, _})
       when tag in [:slot, :var, :created_tokens, :tracked, :linked_exiled, :anaphoric],
       do: true

  defp op_has_non_self_object_ref?({tag, _, _})
       when tag in [:objects_in, :exclude_var],
       do: true

  defp op_has_non_self_object_ref?(tuple) when is_tuple(tuple) do
    tuple |> Tuple.to_list() |> Enum.any?(&op_has_non_self_object_ref?/1)
  end

  defp op_has_non_self_object_ref?(list) when is_list(list) do
    Enum.any?(list, &op_has_non_self_object_ref?/1)
  end

  defp op_has_non_self_object_ref?(%{} = map) when not is_struct(map) do
    map |> Map.values() |> Enum.any?(&op_has_non_self_object_ref?/1)
  end

  defp op_has_non_self_object_ref?(_other), do: false

  defp and_continuation_mode(_op, {:ok, inherited}), do: {:after_and_singular_player, inherited}

  defp and_continuation_mode(op, _sing_subj) do
    cond do
      op_subject_is_controller?(op) -> :after_and_controller
      op_subject_is_self?(op) -> :after_and_self
      true -> :after_and_non_controller
    end
  end

  defp clause_allowed_in_mode?(%{continuation_mode: :and_controller_only}, prev_mode),
    do: prev_mode == :after_and_controller

  defp clause_allowed_in_mode?(%{continuation_mode: :and_self_only}, prev_mode),
    do: prev_mode == :after_and_self

  defp clause_allowed_in_mode?(%{continuation_mode: :and_singular_player_only}, prev_mode),
    do: match?({:after_and_singular_player, _}, prev_mode)

  defp clause_allowed_in_mode?(%{continuation_mode: :then_singular_player_only}, prev_mode),
    do: match?({:after_then_singular_player, _}, prev_mode)

  defp clause_allowed_in_mode?(%{bare_verb_controller?: true}, :after_and_non_controller),
    do: false

  defp clause_allowed_in_mode?(%{bare_verb_controller?: true}, :after_and_self),
    do: false

  defp clause_allowed_in_mode?(%{bare_verb_controller?: true}, {:after_and_singular_player, _}),
    do: false

  defp clause_allowed_in_mode?(_clause, _prev_mode), do: true

  defp effective_singular_player_binding(clause, c_bindings, prev_mode) do
    case singular_player_binding(clause.slots, c_bindings) do
      {:ok, _} = found ->
        found

      :none ->
        case {clause.continuation_mode, prev_mode} do
          {mode, {:after_and_singular_player, inherited}}
          when mode in [:and_singular_player_only, :then_singular_player_only] ->
            {:ok, inherited}

          {mode, {:after_then_singular_player, inherited}}
          when mode in [:and_singular_player_only, :then_singular_player_only] ->
            {:ok, inherited}

          _ ->
            :none
        end
    end
  end

  defp singular_player_binding(slots, c_bindings) do
    case Enum.find(slots, fn {_name, type} ->
           type in [:player_singular_subject, :single_player_singular_subject]
         end) do
      {name, _type} -> Map.fetch(c_bindings, name)
      nil -> :none
    end
  end

  # Rebinds `:controller` in inherited singular-player continuation clauses
  # (such as `"<player> draws a card and loses 1 life."` or `"<player> discards
  # a card, then draws a card."`) to the preceding clause's player subject.
  defp maybe_rebind_inherited(
         {:change_life, dir, :controller, amt},
         %{continuation_mode: :and_singular_player_only},
         {:after_and_singular_player, inherited_subj}
       ) do
    {:change_life, dir, inherited_subj, amt}
  end

  defp maybe_rebind_inherited(
         {:draw_cards, :controller, amt},
         %{continuation_mode: :then_singular_player_only},
         {:after_then_singular_player, inherited_subj}
       ) do
    {:draw_cards, inherited_subj, amt}
  end

  defp maybe_rebind_inherited(op, _clause, _prev_mode), do: op

  defp allocate_clause_targets([], start_idx), do: {:ok, [], %{}, start_idx}

  defp allocate_clause_targets(clause_targets, start_idx) do
    with {:ok, raw_specs, remap, next_idx} <-
           Enum.reduce_while(
             clause_targets,
             {:ok, [], %{}, start_idx},
             &allocate_next_clause_target/2
           ) do
      remapped_specs =
        Enum.map(raw_specs, fn %TargetSpec{filter: filter} = spec ->
          %{spec | filter: TargetSpec.remap_slots(filter, remap)}
        end)

      {:ok, remapped_specs, remap, next_idx}
    end
  end

  defp allocate_next_clause_target(%TargetSpec{id: old_id} = spec, {:ok, acc, remap, idx}) do
    case Enum.at(TargetSpec.slot_ids(), idx) do
      nil ->
        {:halt, {:error, :too_many_target_slots}}

      new_id ->
        {:cont, {:ok, acc ++ [%{spec | id: new_id}], Map.put(remap, old_id, new_id), idx + 1}}
    end
  end

  @doc false
  def op_subject_is_controller?({:discard_cards_random, :controller, _}), do: true
  def op_subject_is_controller?({:draw_cards, :controller, _}), do: true
  def op_subject_is_controller?({:discard_cards, :controller, _}), do: true
  def op_subject_is_controller?({:mill, :controller, _}), do: true
  def op_subject_is_controller?({:surveil, :controller, _}), do: true
  def op_subject_is_controller?({:scry, :controller, _}), do: true
  def op_subject_is_controller?({:change_life, _, :controller, _}), do: true
  def op_subject_is_controller?({:create_token, :controller, _, _}), do: true
  def op_subject_is_controller?({:create_token, :controller, _, _, _}), do: true
  def op_subject_is_controller?({:investigate, :controller, _}), do: true
  def op_subject_is_controller?({:search_library, :controller, _, _}), do: true
  def op_subject_is_controller?({:look_top_and_pick, :controller, _, _, _}), do: true
  def op_subject_is_controller?({:shuffle_zone_into_library, :controller, _}), do: true
  def op_subject_is_controller?({:choose_and_move, :controller, _, _, _, _}), do: true
  def op_subject_is_controller?({:choose_and_untap, :controller, _, _}), do: true

  def op_subject_is_controller?({:create_delayed_trigger, %{body: %{effect: effect}}}),
    do: op_subject_is_controller?(effect)

  def op_subject_is_controller?({:create_delayed_trigger, %{body: body}}),
    do: op_subject_is_controller?(body)

  def op_subject_is_controller?(_), do: false

  defp op_subject_is_self?({:deal_damage, _, _}), do: true
  defp op_subject_is_self?({:register_effect, :continuous, %{target: :self}}), do: true
  defp op_subject_is_self?({:modify_counters, :add, :self, _, _}), do: true
  defp op_subject_is_self?({:tap, :self}), do: true
  defp op_subject_is_self?({:untap, :self}), do: true
  defp op_subject_is_self?({:regenerate, :self}), do: true
  defp op_subject_is_self?(_), do: false

  defp strip_you_may_prefix("You may " <> rest), do: {:ok, rest}
  defp strip_you_may_prefix("you may " <> rest), do: {:ok, rest}
  defp strip_you_may_prefix(_), do: :nomatch

  defp strip_if_kicked_prefix("If {SELF} was kicked, " <> rest) do
    if String.starts_with?(rest, "instead ") or String.contains?(rest, " instead.") do
      :nomatch
    else
      {:ok, rest}
    end
  end

  defp strip_if_kicked_prefix(_), do: :nomatch

  defp slot_ctx(%Library{subjects_by_domain: subs, keywords: kws, subject_parts: sp} = library) do
    %{subjects: subs, keywords: kws, subject_parts: sp, library: library}
  end

  defp build_match_ctx(opts) when is_list(opts) do
    env = Keyword.get(opts, :env)
    cost_list = if is_map(env), do: Map.get(env, :cost, []), else: []
    env_kind = if is_map(env), do: Map.get(env, :kind), else: nil

    %{
      ability_kind: Keyword.get(opts, :ability_kind, env_kind),
      station_card?: Keyword.get(opts, :station_card?, false),
      trigger_event: Keyword.get(opts, :trigger_event, if(is_map(env), do: Map.get(env, :event))),
      trigger_filter:
        Keyword.get(opts, :trigger_filter, if(is_map(env), do: Map.get(env, :filter))),
      trigger_caster:
        Keyword.get(opts, :trigger_caster, if(is_map(env), do: Map.get(env, :caster))),
      trigger_attached_creature?:
        Keyword.get(
          opts,
          :trigger_attached_creature?,
          attached_creature_prefix_pattern?(Keyword.get(opts, :prefix_pattern))
        ),
      condition_mentions_self?:
        Keyword.get(
          opts,
          :condition_mentions_self?,
          if(is_map(env), do: trigger_condition_mentions_self_only?(env), else: false)
        ),
      cost_mentions_self?:
        Keyword.get(opts, :cost_mentions_self?, cost_mentions_self?(cost_list)),
      cost_introduces_object?:
        Keyword.get(opts, :cost_introduces_object?, cost_introduces_object?(cost_list)),
      cost_introduces_battlefield_object?:
        Keyword.get(
          opts,
          :cost_introduces_battlefield_object?,
          cost_introduces_battlefield_object?(cost_list)
        ),
      cost_introduces_graveyard_object?:
        Keyword.get(
          opts,
          :cost_introduces_graveyard_object?,
          cost_introduces_graveyard_object?(cost_list)
        ),
      spell_card?: Keyword.get(opts, :spell_card?, env_kind == :spell),
      forbid_self_other?: Keyword.get(opts, :forbid_self_other?, false),
      introduced_object?: Keyword.get(opts, :introduced_object?, false),
      subject_parts: Keyword.get(opts, :subject_parts),
      prior_specs: Keyword.get(opts, :prior_specs, []),
      prior_ops: Keyword.get(opts, :prior_ops, [])
    }
  end

  defp advance_match_ctx(m_ctx, specs, op) do
    %{
      m_ctx
      | prior_specs: m_ctx.prior_specs ++ specs,
        prior_ops: m_ctx.prior_ops ++ [op]
    }
  end

  defp valid_slot_set(m_ctx, specs) do
    MapSet.new(m_ctx.prior_specs ++ specs, & &1.id)
  end

  # --- Left-to-right target slot extraction and anaphoric resolution ---

  defp extract_target_slots(declared_slots, raw_bindings, start_idx, m_ctx) do
    Enum.reduce_while(
      declared_slots,
      {:ok, raw_bindings, [], start_idx, %{}},
      &extract_next_target_slot(&1, &2, m_ctx)
    )
  end

  defp extract_next_target_slot({name, type}, {:ok, bindings, specs, idx, r_info}, m_ctx) do
    case Map.fetch(bindings, name) do
      {:ok, {:target_spec, filter}} ->
        alloc_target_slot(name, filter, 1, nil, {bindings, specs, idx, r_info}, m_ctx)

      {:ok, {:target_spec, filter, count}} ->
        alloc_target_slot(name, filter, count, nil, {bindings, specs, idx, r_info}, m_ctx)

      {:ok, {:target_spec, filter, count, constraint}} ->
        alloc_target_slot(name, filter, count, constraint, {bindings, specs, idx, r_info}, m_ctx)

      {:ok, {:anaphoric, pron}} ->
        resolve_anaphoric_slot(name, pron, bindings, specs, idx, r_info, m_ctx)

      {:ok, {:player_controlled_mass, type_pred, player_filter}} ->
        alloc_player_controlled_mass_slot(
          name,
          type_pred,
          player_filter,
          {bindings, specs, idx, r_info},
          m_ctx
        )

      {:ok, {:objects_in, zone, pred}} ->
        resolve_objects_in_slot(name, zone, pred, bindings, specs, idx, r_info, m_ctx)

      {:ok, other} ->
        resolve_other_slot(name, type, other, {bindings, specs, idx, r_info}, m_ctx)

      :error ->
        {:halt, {:error, {:missing_slot_binding, name}}}
    end
  end

  defp alloc_player_controlled_mass_slot(name, type_pred, player_filter, acc, m_ctx) do
    case alloc_target_slot(name, player_filter, 1, nil, acc, m_ctx) do
      {:cont, {:ok, next_bindings, next_specs, next_idx, next_r_info}} ->
        {:slot, slot_id} = Map.fetch!(next_bindings, name)
        wrapped_bindings = Map.put(next_bindings, name, {type_pred, {:slot, slot_id}})
        {:cont, {:ok, wrapped_bindings, next_specs, next_idx, next_r_info}}

      other ->
        other
    end
  end

  # Rejects `:other` self-exclusion references in contexts where `{SELF}` is not a
  # distinct permanent (spells, `forbid_self_other?`, or clauses with prior targets
  # for `:choose_own_permanent` / `:sentence_if_condition`).
  defp check_static_other_slot(type, val, state, m_ctx)
       when type in [:static_singular, :static_plural] do
    if (Map.get(m_ctx, :forbid_self_other?, false) or Map.get(m_ctx, :spell_card?, false)) and
         contains_other_atom?(val) do
      {:halt, {:error, :ambiguous_other}}
    else
      {:cont, {:ok, elem(state, 0), elem(state, 1), elem(state, 2), elem(state, 3)}}
    end
  end

  defp check_static_other_slot(type, val, state, m_ctx)
       when type in [:choose_own_permanent, :sentence_if_condition] do
    has_prior_targets? = elem(state, 1) != [] or Map.get(m_ctx, :prior_specs, []) != []

    if (Map.get(m_ctx, :forbid_self_other?, false) or Map.get(m_ctx, :spell_card?, false) or
          has_prior_targets?) and ir_contains_other_atom?(val) do
      {:halt, {:error, :ambiguous_other}}
    else
      {:cont, {:ok, elem(state, 0), elem(state, 1), elem(state, 2), elem(state, 3)}}
    end
  end

  defp check_static_other_slot(_type, _val, {bindings, specs, idx, r_info}, _m_ctx) do
    {:cont, {:ok, bindings, specs, idx, r_info}}
  end

  defp resolve_other_slot(name, type, val, {bindings, specs, idx, r_info}, m_ctx) do
    case resolve_value_anaphora(val, m_ctx, specs) do
      {:ok, resolved_val} ->
        updated_bindings =
          if resolved_val == val, do: bindings, else: Map.put(bindings, name, resolved_val)

        check_static_other_slot(type, resolved_val, {updated_bindings, specs, idx, r_info}, m_ctx)

      {:error, _} = err ->
        {:halt, err}
    end
  end

  defp resolve_value_anaphora({:count, {:objects_in, zone, pred}}, m_ctx, specs) do
    with {:ok, resolved_zone} <- resolve_zone_anaphora(zone, m_ctx, specs),
         {:ok, resolved_pred} <- resolve_filter_anaphora(pred, m_ctx, specs) do
      {:ok, {:count, {:objects_in, resolved_zone, resolved_pred}}}
    end
  end

  defp resolve_value_anaphora({:mul, n, inner}, m_ctx, specs) do
    with {:ok, resolved_inner} <- resolve_value_anaphora(inner, m_ctx, specs) do
      {:ok, {:mul, n, resolved_inner}}
    end
  end

  defp resolve_value_anaphora({:add, left, right}, m_ctx, specs) do
    with {:ok, r_left} <- resolve_value_anaphora(left, m_ctx, specs),
         {:ok, r_right} <- resolve_value_anaphora(right, m_ctx, specs) do
      {:ok, {:add, r_left, r_right}}
    end
  end

  defp resolve_value_anaphora(other, _m_ctx, _specs), do: {:ok, other}

  defp resolve_zone_anaphora({:hand_of, {:anaphoric, pron}}, m_ctx, specs) do
    with {:ok, resolved} <- resolve_anaphora(pron, m_ctx, specs) do
      {:ok, {:hand_of, resolved}}
    end
  end

  defp resolve_zone_anaphora(zone, _m_ctx, _specs), do: {:ok, zone}

  defp resolve_objects_in_slot(name, zone, pred, bindings, specs, idx, r_info, m_ctx) do
    with {:ok, resolved_zone} <- resolve_zone_anaphora(zone, m_ctx, specs),
         {:ok, pred1} <- resolve_filter_anaphora(pred, m_ctx, specs),
         {:ok, resolved_pred} <- resolve_mass_other_contextual(resolved_zone, pred1, m_ctx, specs) do
      resolved_val = {:objects_in, resolved_zone, resolved_pred}
      next_r_info = Map.put(r_info, name, %{comb_ids: [], ir: resolved_val})
      {:cont, {:ok, Map.put(bindings, name, resolved_val), specs, idx, next_r_info}}
    else
      {:error, _} = err -> {:halt, err}
    end
  end

  defp resolve_anaphoric_slot(name, pron, bindings, specs, idx, r_info, m_ctx) do
    case resolve_anaphora(pron, m_ctx, specs) do
      {:ok, resolved} ->
        next_r_info = Map.put(r_info, name, %{comb_ids: [], comb_contributions: [], ir: resolved})
        {:cont, {:ok, Map.put(bindings, name, resolved), specs, idx, next_r_info}}

      {:error, _} = err ->
        {:halt, err}
    end
  end

  defp alloc_target_slot(name, filter, count, constraint, {bindings, specs, idx, r_info}, m_ctx) do
    with {:ok, filter1} <- resolve_filter_anaphora(filter, m_ctx, specs),
         {:ok, resolved_filter, comb_ids, comb_contribs} <-
           resolve_target_other_contextual(filter1, m_ctx, specs) do
      finalize_allocated_target_slot(
        name,
        resolved_filter,
        {count, constraint, comb_ids, comb_contribs},
        {bindings, specs, idx, r_info}
      )
    else
      {:error, _} = err -> {:halt, err}
    end
  end

  defp finalize_allocated_target_slot(
         name,
         resolved_filter,
         {count, constraint, comb_ids, comb_contribs},
         {bindings, specs, idx, r_info}
       ) do
    case Enum.at(TargetSpec.slot_ids(), idx) do
      nil ->
        {:halt, {:error, :too_many_target_slots}}

      slot_id ->
        spec = %TargetSpec{
          id: slot_id,
          filter: resolved_filter,
          count: count,
          constraint: constraint
        }

        resolved_spec_ir = build_resolved_target_spec_ir(resolved_filter, count, constraint)

        next_r_info =
          Map.put(r_info, name, %{
            comb_ids: comb_ids,
            comb_contributions: comb_contribs,
            ir: resolved_spec_ir
          })

        updated = Map.put(bindings, name, {:slot, slot_id})
        {:cont, {:ok, updated, specs ++ [spec], idx + 1, next_r_info}}
    end
  end

  defp build_resolved_target_spec_ir(filter, 1, nil), do: {:target_spec, filter}
  defp build_resolved_target_spec_ir(filter, c, nil), do: {:target_spec, filter, c}
  defp build_resolved_target_spec_ir(filter, c, k), do: {:target_spec, filter, c, k}

  # Resolves `:other_contextual` in `{:objects_in, zone, pred}` (e.g. `"each other
  # creature"`) to `:other` only when `{SELF}` is an unambiguous permanent with no
  # overlapping preceding target slots or prior/cost-introduced objects.
  defp resolve_mass_other_contextual(zone, pred, m_ctx, specs) do
    if contains_other_contextual?(pred) do
      domain = mass_zone_domain(zone)
      all_preceding = m_ctx.prior_specs ++ specs

      overlapping? =
        Enum.any?(all_preceding, fn %TargetSpec{filter: f} ->
          target_domains_overlap?(domain, predicate_target_domain(f))
        end)

      cond do
        Map.get(m_ctx, :forbid_self_other?, false) or Map.get(m_ctx, :spell_card?, false) ->
          {:error, :ambiguous_other}

        prior_introduces_object?(m_ctx) or cost_introduces_object_in_domain?(m_ctx, domain) ->
          {:error, :ambiguous_other}

        player_only_target_filter?(pred) ->
          {:error, :ambiguous_other}

        overlapping? ->
          {:error, :ambiguous_other}

        true ->
          {:ok, replace_other_contextual(pred, [:other])}
      end
    else
      {:ok, pred}
    end
  end

  # Resolves `:other_contextual` in target filters (`"another target ..."`):
  # maps to `:other` (excluding `{SELF}`) when no overlapping preceding target
  # exists, or to `{:not_in_slot, id}` for each overlapping preceding target in
  # the same primary head family, gated by the corresponding subject combinator.
  defp resolve_target_other_contextual(filter, m_ctx, specs) do
    if contains_other_contextual?(filter) do
      domain = predicate_target_domain(filter)
      all_preceding = m_ctx.prior_specs ++ specs

      overlapping =
        Enum.filter(all_preceding, fn %TargetSpec{filter: f} ->
          target_domains_overlap?(domain, predicate_target_domain(f))
        end)

      spell_card? = Map.get(m_ctx, :spell_card?, false)
      forbid_self_other? = Map.get(m_ctx, :forbid_self_other?, false)
      cost_intro? = cost_introduces_object_in_domain?(m_ctx, domain)
      subject_parts = Map.get(m_ctx, :subject_parts)

      resolve_target_other_cases(
        filter,
        domain,
        overlapping,
        spell_card?,
        forbid_self_other? or cost_intro?,
        subject_parts
      )
    else
      {:ok, filter, [], []}
    end
  end

  defp resolve_target_other_cases(
         filter,
         domain,
         [],
         spell_card?,
         forbid_self_other?,
         subject_parts
       ) do
    cond do
      spell_card? or forbid_self_other? or domain == :player ->
        {:error, :ambiguous_other_target}

      SubjectGrammar.combinator_enabled?(subject_parts, "subj_comb_other_first_target") ->
        {:ok, replace_other_contextual(filter, [:other]), ["subj_comb_other_first_target"],
         [{"subj_comb_other_first_target", :other}]}

      true ->
        {:error, {:disabled_combinator, "subj_comb_other_first_target"}}
    end
  end

  defp resolve_target_other_cases(
         filter,
         _domain,
         overlapping,
         spell_card?,
         _forbid_self_other?,
         subject_parts
       ) do
    same_family? =
      spell_card? or
        Enum.all?(overlapping, fn %TargetSpec{filter: pf} ->
          same_primary_head_family?(pf, filter)
        end)

    cond do
      not same_family? ->
        {:error, :ambiguous_other_target}

      SubjectGrammar.combinator_enabled?(subject_parts, "subj_comb_other_post_target") ->
        not_in_slots = Enum.map(overlapping, &{:not_in_slot, &1.id})

        contrib =
          case not_in_slots do
            [single] -> single
            many -> {:and, many}
          end

        {:ok, replace_other_contextual(filter, not_in_slots), ["subj_comb_other_post_target"],
         [{"subj_comb_other_post_target", contrib}]}

      true ->
        {:error, {:disabled_combinator, "subj_comb_other_post_target"}}
    end
  end

  defp contains_other_atom?(:other), do: true

  defp contains_other_atom?({op, list}) when op in [:and, :or] and is_list(list),
    do: Enum.any?(list, &contains_other_atom?/1)

  defp contains_other_atom?({:not, inner}), do: contains_other_atom?(inner)
  defp contains_other_atom?(_), do: false

  # Stops at `{:grant_ability, _}` because `:other` inside a granted ability
  # excludes the granted permanent rather than the outer grantor permanent.
  defp ir_contains_other_atom?(:other), do: true
  defp ir_contains_other_atom?({:grant_ability, _inner}), do: false

  defp ir_contains_other_atom?(tuple) when is_tuple(tuple) do
    tuple |> Tuple.to_list() |> Enum.any?(&ir_contains_other_atom?/1)
  end

  defp ir_contains_other_atom?(list) when is_list(list) do
    Enum.any?(list, &ir_contains_other_atom?/1)
  end

  defp ir_contains_other_atom?(map) when is_map(map) and not is_struct(map) do
    map |> Map.values() |> Enum.any?(&ir_contains_other_atom?/1)
  end

  defp ir_contains_other_atom?(_), do: false

  defp contains_other_contextual?(:other_contextual), do: true

  defp contains_other_contextual?({op, list}) when op in [:and, :or] and is_list(list),
    do: Enum.any?(list, &contains_other_contextual?/1)

  defp contains_other_contextual?({:not, inner}), do: contains_other_contextual?(inner)
  defp contains_other_contextual?(_), do: false

  defp replace_other_contextual({:and, list}, replacements) when is_list(list) do
    expanded =
      Enum.flat_map(list, fn
        :other_contextual -> replacements
        other -> [replace_other_contextual(other, replacements)]
      end)

    {:and, expanded}
  end

  defp replace_other_contextual({:or, list}, replacements) when is_list(list) do
    {:or, Enum.map(list, &replace_other_contextual(&1, replacements))}
  end

  defp replace_other_contextual({:not, inner}, replacements) do
    {:not, replace_other_contextual(inner, replacements)}
  end

  defp replace_other_contextual(:other_contextual, [single]), do: single
  defp replace_other_contextual(:other_contextual, many), do: {:and, many}
  defp replace_other_contextual(other, _replacements), do: other

  defp mass_zone_domain(:battlefield), do: :permanent

  defp mass_zone_domain(z)
       when z in [:graveyard, :your_graveyard, :all_graveyards, :opponents_graveyards],
       do: :graveyard

  defp mass_zone_domain(_), do: :other_zone

  defp predicate_target_domain(filter) do
    cond do
      filter_mentions_graveyard?(filter) -> :graveyard
      filter_mentions_stack?(filter) -> :stack
      filter == :any_target or filter_is_mixed_player_perm?(filter) -> :any
      player_only_target_filter?(filter) -> :player
      true -> :permanent
    end
  end

  defp target_domains_overlap?(d, d), do: true
  defp target_domains_overlap?(:any, d) when d in [:player, :permanent], do: true
  defp target_domains_overlap?(d, :any) when d in [:player, :permanent], do: true
  defp target_domains_overlap?(_, _), do: false

  defp filter_mentions_graveyard?({:in_zone, z}) when z in [:graveyard, :your_graveyard], do: true
  defp filter_mentions_graveyard?(:card), do: true
  defp filter_mentions_graveyard?(:permanent_card), do: true

  defp filter_mentions_graveyard?({op, list}) when op in [:and, :or] and is_list(list),
    do: Enum.any?(list, &filter_mentions_graveyard?/1)

  defp filter_mentions_graveyard?(_), do: false

  defp filter_mentions_stack?(a)
       when a in [:spell, :creature_spell, :noncreature_spell, :stack_object],
       do: true

  defp filter_mentions_stack?({op, list}) when op in [:and, :or] and is_list(list),
    do: Enum.any?(list, &filter_mentions_stack?/1)

  defp filter_mentions_stack?(_), do: false

  defp filter_is_mixed_player_perm?({:or, list}) when is_list(list) do
    Enum.any?(list, &player_only_target_filter?/1) and
      Enum.any?(list, &permanent_matching_filter?/1)
  end

  defp filter_is_mixed_player_perm?(_), do: false

  defp same_primary_head_family?(f1, f2) do
    case {primary_head_family(f1), primary_head_family(f2)} do
      {same, same} when is_atom(same) -> true
      {{:types, s1}, {:types, s2}} -> not MapSet.disjoint?(s1, s2)
      _ -> false
    end
  end

  defp primary_head_family(filter) do
    cond do
      filter == :any_target or filter_is_mixed_player_perm?(filter) ->
        :any_target

      player_only_target_filter?(filter) ->
        :player

      filter_mentions_stack?(filter) ->
        :stack

      true ->
        types = collect_positive_head_types(filter, MapSet.new())
        untyped_or_typed_family(types, filter)
    end
  end

  defp untyped_or_typed_family(types, filter) do
    cond do
      MapSet.size(types) > 0 -> {:types, types}
      filter_mentions_graveyard?(filter) -> :any_card
      true -> :any_permanent
    end
  end

  defp collect_positive_head_types({:type, t}, acc), do: MapSet.put(acc, t)

  defp collect_positive_head_types({:subtype, st}, acc) when is_binary(st) do
    case Subtypes.set_of(st) do
      :spell -> acc
      card_type -> MapSet.put(acc, card_type)
    end
  end

  defp collect_positive_head_types({op, list}, acc) when op in [:and, :or] and is_list(list) do
    Enum.reduce(list, acc, &collect_positive_head_types/2)
  end

  defp collect_positive_head_types(_other, acc), do: acc

  defp apply_resolved_subject_trace(trace_tags, resolved_info) when map_size(resolved_info) == 0,
    do: trace_tags

  defp apply_resolved_subject_trace(trace_tags, resolved_info) do
    extra_subs =
      resolved_info
      |> Map.values()
      |> Enum.flat_map(& &1.comb_ids)
      |> Enum.map(&{:sub, &1})

    updated =
      Enum.map(trace_tags, fn
        {:breakdown, %{slot_name: sname} = bd} ->
          case Map.fetch(resolved_info, sname) do
            {:ok, %{comb_ids: cids, ir: new_ir} = info} ->
              extra_contribs = Map.get(info, :comb_contributions, [])
              existing_contribs = Map.get(bd, :part_contributions, [])

              {:breakdown,
               bd
               |> Map.put(:part_ids, Enum.uniq(bd.part_ids ++ cids))
               |> Map.put(:part_contributions, Enum.uniq(existing_contribs ++ extra_contribs))
               |> Map.put(:ir, new_ir)}

            :error ->
              {:breakdown, bd}
          end

        other ->
          other
      end)

    updated ++ extra_subs
  end

  defp resolve_filter_anaphora({:attached_to_anaphoric, pron}, m_ctx, specs) do
    case resolve_attached_to_anaphora(pron, m_ctx, specs) do
      {:ok, {:slot, slot_id}} -> {:ok, {:attached_to_slot, slot_id}}
      {:error, _} = err -> err
    end
  end

  defp resolve_filter_anaphora({:controller_anaphoric, pron}, m_ctx, specs) do
    case resolve_anaphora(pron, m_ctx, specs) do
      {:ok, {:slot, slot_id}} -> {:ok, {:controller, {:slot, slot_id}}}
      {:ok, :triggering_player} -> {:ok, {:controller, :triggering_player}}
      {:ok, _other} -> {:error, {:unresolved_controller_anaphora, pron}}
      {:error, _} = err -> err
    end
  end

  defp resolve_filter_anaphora({comb, preds}, m_ctx, specs)
       when comb in [:and, :or] and is_list(preds) do
    Enum.reduce_while(preds, {:ok, []}, fn p, {:ok, acc} ->
      case resolve_filter_anaphora(p, m_ctx, specs) do
        {:ok, rp} -> {:cont, {:ok, acc ++ [rp]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, resolved} -> {:ok, {comb, resolved}}
      err -> err
    end
  end

  defp resolve_filter_anaphora({:not, inner}, m_ctx, specs) do
    with {:ok, r} <- resolve_filter_anaphora(inner, m_ctx, specs), do: {:ok, {:not, r}}
  end

  defp resolve_filter_anaphora(other, _m_ctx, _specs), do: {:ok, other}

  defp stamp_static_group_children(%{kind: :static_group, statics: subs} = ab, line)
       when is_list(subs) do
    stamped =
      subs
      |> Enum.with_index(1)
      |> Enum.map(fn {sub, sub_idx} ->
        Map.merge(sub, %{id: {:line, line, sub_idx}, line: line})
      end)

    %{ab | statics: stamped}
  end

  defp stamp_static_group_children(ab, _line), do: ab

  defp prior_introduces_object?(m_ctx) do
    Map.get(m_ctx, :introduced_object?, false) or introduces_object_op?(m_ctx.prior_ops)
  end

  defp singular_target_count?(count), do: count in [1, {:up_to, 1}]

  defp resolve_attached_to_anaphora(pron, m_ctx, current_clause_specs) do
    all_preceding = m_ctx.prior_specs ++ current_clause_specs

    matching_object_specs =
      Enum.filter(all_preceding, fn %TargetSpec{filter: filter} ->
        object_target_filter?(filter) and anaphora_matches_filter?(pron, filter)
      end)

    cond do
      prior_introduces_object?(m_ctx) and m_ctx.prior_specs != [] ->
        {:error, {:ambiguous_anaphora, pron}}

      length(matching_object_specs) == 1 ->
        [%TargetSpec{id: slot_id, count: count}] = matching_object_specs

        if singular_target_count?(count),
          do: {:ok, {:slot, slot_id}},
          else: {:error, {:plural_anaphora_antecedent, pron, count}}

      matching_object_specs == [] ->
        {:error, {:unresolved_anaphora, pron}}

      true ->
        {:error, {:ambiguous_anaphora, pron}}
    end
  end

  defp resolve_anaphora(:its_controller, m_ctx, current_clause_specs) do
    all_preceding = m_ctx.prior_specs ++ current_clause_specs

    matching_object_specs =
      Enum.filter(all_preceding, fn %TargetSpec{filter: filter} ->
        object_target_filter?(filter)
      end)

    resolve_its_controller_anaphora(matching_object_specs, all_preceding, m_ctx)
  end

  defp resolve_anaphora(:that_creatures_controller, m_ctx, current_clause_specs) do
    all_preceding = m_ctx.prior_specs ++ current_clause_specs

    matching_object_specs =
      Enum.filter(all_preceding, fn %TargetSpec{filter: filter} ->
        object_target_filter?(filter) and anaphora_matches_filter?(:that_creature, filter)
      end)

    resolve_its_controller_anaphora(matching_object_specs, all_preceding, m_ctx)
  end

  defp resolve_anaphora(:triggering_creatures_controller, m_ctx, current_clause_specs) do
    all_preceding = m_ctx.prior_specs ++ current_clause_specs

    has_object_or_any_spec? =
      Enum.any?(all_preceding, fn %TargetSpec{filter: filter} ->
        object_target_filter?(filter) or any_target_filter?(filter)
      end)

    cond do
      has_object_or_any_spec? or prior_introduces_object?(m_ctx) ->
        {:error, {:ambiguous_anaphora, :triggering_creatures_controller}}

      triggering_object_anaphora?(:that_creature, m_ctx, false) ->
        {:ok, {:controller_of, :triggering_object}}

      true ->
        {:error, {:unresolved_anaphora, :triggering_creatures_controller}}
    end
  end

  defp resolve_anaphora(:that_spells_controller, m_ctx, current_clause_specs) do
    all_preceding = m_ctx.prior_specs ++ current_clause_specs

    matching_object_specs =
      Enum.filter(all_preceding, fn %TargetSpec{filter: filter} ->
        object_target_filter?(filter) and anaphora_matches_filter?(:that_spell, filter)
      end)

    resolve_its_controller_anaphora(matching_object_specs, all_preceding, m_ctx)
  end

  defp resolve_anaphora(:defending_player, m_ctx, _current_clause_specs) do
    if m_ctx.ability_kind == :triggered and m_ctx.trigger_event == :attacks do
      {:ok, :triggering_player}
    else
      {:error, {:unresolved_anaphora, :defending_player}}
    end
  end

  defp resolve_anaphora(:that_player, m_ctx, current_clause_specs) do
    all_preceding = m_ctx.prior_specs ++ current_clause_specs

    matching_player_specs =
      Enum.filter(all_preceding, fn %TargetSpec{filter: filter} ->
        player_only_target_filter?(filter)
      end)

    case matching_player_specs do
      [%TargetSpec{id: slot_id, count: count}] ->
        if singular_target_count?(count) do
          {:ok, {:slot, slot_id}}
        else
          {:error, {:plural_anaphora_antecedent, :that_player, count}}
        end

      [] ->
        if m_ctx.ability_kind == :triggered and trigger_yields_that_player?(m_ctx) do
          {:ok, :triggering_player}
        else
          {:error, {:unresolved_anaphora, :that_player}}
        end

      _multiple ->
        {:error, {:ambiguous_anaphora, :that_player}}
    end
  end

  # Plural object pronouns (`:those_creatures`, `:those_permanents`, `:they`) resolve
  # strictly against a unique preceding multi-target object slot.
  defp resolve_anaphora(pron, m_ctx, _current_clause_specs)
       when pron in [:those_creatures, :those_permanents, :they] do
    matching_object_specs =
      Enum.filter(m_ctx.prior_specs, fn %TargetSpec{filter: filter, count: count} ->
        object_target_filter?(filter) and not singular_target_count?(count) and
          plural_anaphora_matches_filter?(pron, filter)
      end)

    cond do
      prior_introduces_object?(m_ctx) and matching_object_specs != [] ->
        {:error, {:ambiguous_anaphora, pron}}

      length(matching_object_specs) == 1 ->
        [%TargetSpec{id: slot_id}] = matching_object_specs
        {:ok, {:slot, slot_id}}

      matching_object_specs == [] ->
        {:error, {:unresolved_anaphora, pron}}

      true ->
        {:error, {:ambiguous_anaphora, pron}}
    end
  end

  # Object pronouns (`:it`, `:that_creature`, etc.) resolve only against prior clauses
  # (never `current_clause_specs`, preventing self-binding like `{:fight, {:slot, :t1}, {:slot, :t1}}`),
  # and never silently ignore prior specs when an intervening op introduced an object.
  defp resolve_anaphora(pron, m_ctx, _current_clause_specs) do
    matching_object_specs =
      Enum.filter(m_ctx.prior_specs, fn %TargetSpec{filter: filter} ->
        object_target_filter?(filter) and anaphora_matches_filter?(pron, filter)
      end)

    prior_self? = op_references_subject?(m_ctx.prior_ops, :self)
    prior_trig? = op_references_subject?(m_ctx.prior_ops, :triggering_object)
    has_any_target? = Enum.any?(m_ctx.prior_specs, &any_target_filter?(&1.filter))

    cond do
      prior_introduces_object?(m_ctx) and matching_object_specs != [] ->
        {:error, {:ambiguous_anaphora, pron}}

      prior_introduces_object?(m_ctx) ->
        {:error, {:unresolved_anaphora, pron}}

      has_any_target? ->
        {:error, {:ambiguous_anaphora, pron}}

      length(matching_object_specs) == 1 ->
        [spec] = matching_object_specs
        resolve_single_object_anaphora(pron, spec, m_ctx, prior_self?, prior_trig?)

      matching_object_specs == [] ->
        resolve_contextual_object_anaphora(pron, m_ctx, prior_self?, prior_trig?)

      true ->
        {:error, {:ambiguous_anaphora, pron}}
    end
  end

  defp resolve_its_controller_anaphora(matching_object_specs, all_preceding, m_ctx) do
    if its_controller_ambiguous?(matching_object_specs, all_preceding, m_ctx) do
      {:error, {:ambiguous_anaphora, :its_controller}}
    else
      resolve_its_controller_specs(matching_object_specs, m_ctx)
    end
  end

  defp its_controller_ambiguous?(matching_object_specs, all_preceding, m_ctx) do
    Enum.any?(all_preceding, &any_target_filter?(&1.filter)) or
      (prior_introduces_object?(m_ctx) and matching_object_specs != [])
  end

  defp resolve_its_controller_specs([], _m_ctx),
    do: {:error, {:unresolved_anaphora, :its_controller}}

  defp resolve_its_controller_specs([%TargetSpec{id: slot_id, count: count}], m_ctx) do
    prior_other? =
      op_references_subject?(m_ctx.prior_ops, :self) or
        op_references_subject?(m_ctx.prior_ops, :triggering_object)

    cond do
      prior_other? -> {:error, {:ambiguous_anaphora, :its_controller}}
      singular_target_count?(count) -> {:ok, {:controller_of, {:slot, slot_id}}}
      true -> {:error, {:plural_anaphora_antecedent, :its_controller, count}}
    end
  end

  defp resolve_its_controller_specs(_multiple, _m_ctx),
    do: {:error, {:ambiguous_anaphora, :its_controller}}

  defp resolve_single_object_anaphora(
         pron,
         %TargetSpec{id: slot_id, count: count},
         m_ctx,
         prior_self?,
         prior_trig?
       ) do
    cond do
      pron == :it and (prior_self? or prior_trig?) ->
        {:error, {:ambiguous_anaphora, :it}}

      prior_trig? and triggering_object_anaphora?(pron, m_ctx, false) ->
        {:error, {:ambiguous_anaphora, pron}}

      singular_target_count?(count) ->
        {:ok, {:slot, slot_id}}

      true ->
        {:error, {:plural_anaphora_antecedent, pron, count}}
    end
  end

  defp resolve_contextual_object_anaphora(pron, m_ctx, prior_self?, prior_trig?) do
    introduced_obj? = prior_introduces_object?(m_ctx)

    case prior_it_anaphora(pron, prior_self?, prior_trig?, introduced_obj?) do
      {:ok, _} = ok ->
        ok

      {:error, _} = err ->
        err

      :continue ->
        resolve_fallback_object_anaphora(pron, m_ctx, prior_self?, prior_trig?, introduced_obj?)
    end
  end

  defp prior_it_anaphora(:it, true, true, false), do: {:error, {:ambiguous_anaphora, :it}}
  # CR 608.2c: When a prior clause explicitly named `:triggering_object` and did
  # not name `:self`, a subsequent `"it"` refers to that named object rather than
  # falling back to the trigger prefix's `:self` (e.g., `"tap that creature and
  # it doesn't untap"`).
  defp prior_it_anaphora(:it, false, true, false), do: {:ok, :triggering_object}
  defp prior_it_anaphora(_pron, _prior_self?, _prior_trig?, _introduced_obj?), do: :continue

  defp resolve_fallback_object_anaphora(pron, m_ctx, prior_self?, prior_trig?, introduced_obj?) do
    cond do
      self_anaphora?(pron, m_ctx, prior_self?, introduced_obj?) ->
        {:ok, :self}

      ambiguous_distinct_self_trigger?(pron, m_ctx, prior_trig?) ->
        {:error, {:ambiguous_anaphora, :it}}

      triggering_object_anaphora?(pron, m_ctx, introduced_obj?) ->
        {:ok, :triggering_object}

      true ->
        {:error, {:unresolved_anaphora, pron}}
    end
  end

  defp self_anaphora?(:it, m_ctx, prior_self?, false) do
    activated_self_antecedent?(m_ctx, prior_self?) or
      triggered_self_antecedent?(m_ctx, prior_self?)
  end

  defp self_anaphora?(_pron, _m_ctx, _prior_self?, _introduced_obj?), do: false

  defp activated_self_antecedent?(%{ability_kind: :activated} = m_ctx, prior_self?) do
    prior_self? or
      (Map.get(m_ctx, :cost_mentions_self?, false) and
         not Map.get(m_ctx, :cost_introduces_object?, false))
  end

  defp activated_self_antecedent?(_m_ctx, _prior_self?), do: false

  defp triggered_self_antecedent?(%{ability_kind: :triggered} = m_ctx, prior_self?) do
    m_ctx.trigger_filter == :self or prior_self? or
      Map.get(m_ctx, :condition_mentions_self?, false)
  end

  defp triggered_self_antecedent?(_m_ctx, _prior_self?), do: false

  defp ambiguous_distinct_self_trigger?(:it, %{ability_kind: :triggered} = m_ctx, false) do
    m_ctx.trigger_filter != :self and trigger_filter_mentions_distinct_self?(m_ctx.trigger_filter)
  end

  defp ambiguous_distinct_self_trigger?(_pron, _m_ctx, _prior_trig?), do: false

  defp triggering_object_anaphora?(:that_card, %{ability_kind: :triggered} = m_ctx, false) do
    m_ctx.trigger_filter != :self and
      (m_ctx.trigger_event in [:discards_card, :cycled, :cast_spell, :dies] or
         trigger_filter_matches_card?(m_ctx.trigger_filter)) and
      object_yielding_trigger_event?(m_ctx.trigger_event)
  end

  defp triggering_object_anaphora?(:that_creature, %{ability_kind: :triggered} = m_ctx, false) do
    if combat_other_creature_event?(m_ctx.trigger_event) do
      true
    else
      m_ctx.trigger_filter != :self and
        (trigger_filter_matches_creature?(m_ctx.trigger_filter) or
           (m_ctx.trigger_filter == {:predicate, :attached} and
              Map.get(m_ctx, :trigger_attached_creature?, false))) and
        object_yielding_trigger_event?(m_ctx.trigger_event)
    end
  end

  defp triggering_object_anaphora?(:that_spell, %{ability_kind: :triggered} = m_ctx, false) do
    m_ctx.trigger_filter != :self and m_ctx.trigger_event == :cast_spell
  end

  defp triggering_object_anaphora?(pron, %{ability_kind: :triggered} = m_ctx, false)
       when pron not in [:that_creature_or_planeswalker, :that_permanent] do
    m_ctx.trigger_filter != :self and
      object_yielding_trigger_event?(m_ctx.trigger_event)
  end

  defp triggering_object_anaphora?(_pron, _m_ctx, _introduced_obj?), do: false

  defp attached_creature_prefix_pattern?(pattern) when is_binary(pattern) do
    String.contains?(pattern, "enchanted creature") or
      String.contains?(pattern, "equipped creature")
  end

  defp attached_creature_prefix_pattern?(_), do: false

  defp combat_other_creature_event?({:any_of, evs}) when is_list(evs),
    do: evs != [] and Enum.all?(evs, &combat_other_creature_event?/1)

  defp combat_other_creature_event?(ev),
    do:
      ev in [:blocks_creature, :becomes_blocked_by] or Preme.IR.DamageTrigger.names_creature?(ev)

  defp trigger_filter_matches_card?({:predicate, pred}), do: card_matching_filter?(pred)
  defp trigger_filter_matches_card?(pred), do: card_matching_filter?(pred)

  defp any_target_filter?(:any_target), do: true

  defp any_target_filter?({:or, preds}) when is_list(preds),
    do: Enum.any?(preds, &any_target_filter?/1)

  defp any_target_filter?({:and, preds}) when is_list(preds),
    do: Enum.any?(preds, &any_target_filter?/1)

  defp any_target_filter?(_), do: false

  defp trigger_filter_matches_creature?({:predicate, pred}),
    do: trigger_filter_matches_creature?(pred)

  defp trigger_filter_matches_creature?({:or, preds}) when is_list(preds) do
    non_self = Enum.reject(preds, &(&1 == :self))
    non_self != [] and Enum.all?(non_self, &creature_matching_filter?/1)
  end

  defp trigger_filter_matches_creature?(pred), do: creature_matching_filter?(pred)

  defp anaphora_matches_filter?(:that_creature, filter), do: creature_matching_filter?(filter)

  defp anaphora_matches_filter?(:that_permanent, filter), do: permanent_matching_filter?(filter)

  defp anaphora_matches_filter?(:that_creature_or_planeswalker, filter),
    do: creature_or_planeswalker_filter?(filter)

  defp anaphora_matches_filter?(:that_card, filter), do: card_matching_filter?(filter)

  defp anaphora_matches_filter?(:that_spell, filter), do: filter_mentions_stack?(filter)

  defp anaphora_matches_filter?(_pron, _filter), do: true

  defp plural_anaphora_matches_filter?(:those_creatures, filter),
    do: creature_matching_filter?(filter)

  defp plural_anaphora_matches_filter?(:those_permanents, filter),
    do: permanent_matching_filter?(filter)

  defp plural_anaphora_matches_filter?(:they, _filter), do: true

  defp card_matching_filter?(:card), do: true
  defp card_matching_filter?(:permanent_card), do: true
  defp card_matching_filter?({:and, preds}), do: Enum.any?(preds, &card_matching_filter?/1)
  defp card_matching_filter?({:or, preds}), do: Enum.all?(preds, &card_matching_filter?/1)
  defp card_matching_filter?(_), do: false

  defp player_only_target_filter?(:player), do: true
  defp player_only_target_filter?(:opponent), do: true

  defp player_only_target_filter?({:or, preds}) when is_list(preds) and preds != [],
    do: Enum.all?(preds, &player_only_target_filter?/1)

  defp player_only_target_filter?({:and, preds}) when is_list(preds),
    do: Enum.any?(preds, &player_only_target_filter?/1)

  defp player_only_target_filter?(_), do: false

  defp permanent_matching_filter?(:permanent), do: true
  defp permanent_matching_filter?(:nonland_permanent), do: true

  defp permanent_matching_filter?({:and, preds}),
    do: Enum.any?(preds, &permanent_matching_filter?/1)

  defp permanent_matching_filter?({:or, preds}),
    do: Enum.all?(preds, &permanent_matching_filter?/1)

  defp permanent_matching_filter?(_), do: false

  defp object_target_filter?(:player), do: false
  defp object_target_filter?(:opponent), do: false
  defp object_target_filter?(:any_target), do: false

  defp object_target_filter?({:or, preds}) when is_list(preds),
    do: Enum.all?(preds, &object_target_filter?/1)

  defp object_target_filter?({:and, preds}) when is_list(preds),
    do: Enum.all?(preds, &object_target_filter?/1)

  defp object_target_filter?(_), do: true

  defp creature_matching_filter?({:type, :creature}), do: true
  defp creature_matching_filter?({:subtype, {:chosen, :creature_type}}), do: true
  defp creature_matching_filter?({:subtype, st}) when is_binary(st), do: CreatureTypes.member?(st)
  defp creature_matching_filter?(:creature), do: true

  defp creature_matching_filter?({:and, preds}),
    do: Enum.any?(preds, &creature_matching_filter?/1)

  defp creature_matching_filter?({:or, preds}), do: Enum.all?(preds, &creature_matching_filter?/1)
  defp creature_matching_filter?(_), do: false

  defp planeswalker_matching_filter?({:type, :planeswalker}), do: true

  defp planeswalker_matching_filter?({:and, preds}),
    do: Enum.any?(preds, &planeswalker_matching_filter?/1)

  defp planeswalker_matching_filter?({:or, preds}),
    do: Enum.all?(preds, &planeswalker_matching_filter?/1)

  defp planeswalker_matching_filter?(_), do: false

  defp creature_or_planeswalker_filter?({:or, preds}) when is_list(preds) do
    Enum.any?(preds, &creature_matching_filter?/1) and
      Enum.any?(preds, &planeswalker_matching_filter?/1) and
      Enum.all?(preds, &(creature_matching_filter?(&1) or planeswalker_matching_filter?(&1)))
  end

  defp creature_or_planeswalker_filter?({:and, preds}) when is_list(preds) do
    Enum.any?(preds, &creature_or_planeswalker_filter?/1)
  end

  defp creature_or_planeswalker_filter?(_), do: false

  @object_introducing_op_tags MapSet.new([
                                :create_token,
                                :investigate,
                                :create_emblem,
                                :search_library,
                                :look_top_and_pick,
                                :look_top_and_pile_split,
                                :choose_and_move,
                                :exile_top,
                                :reveal_until_and_move,
                                :cast_from_objects,
                                :copy_spell,
                                :choose_and_sacrifice,
                                :choose_keep_per_type_and_sacrifice,
                                :discard_cards,
                                :discard_hand,
                                :reveal_hand,
                                :choose_exile_from_hand_and_plot,
                                :draw_cards,
                                :mill,
                                :reveal_hand_and_choose_exile,
                                :reveal_hand_and_choose_discard,
                                :choose_and_untap,
                                :unless_player_acts,
                                :manifest,
                                :manifest_dread,
                                :cloak
                              ])

  defp introduces_object_op?(ops) do
    Enum.any?(ops, fn
      {:seq, inner} ->
        introduces_object_op?(inner)

      {:if, _, t, e} ->
        introduces_object_op?([t, e])

      {:may, _, inner} ->
        introduces_object_op?([inner])

      {:let, _, producer, body} ->
        introduces_object_op?([producer, body])

      {wrapper, _, _, body} when wrapper in [:let_objects, :let_int] ->
        introduces_object_op?([body])

      {:remove_counter_if_you_do, _, _, _, body} ->
        introduces_object_op?([body])

      {:may_pay_cost, _, costs, %{if_paid: p, if_not_paid: np}} ->
        cost_introduces_object?(costs) or
          introduces_object_op?(Enum.reject([p, np], &is_nil/1))

      {:may_pay_cost, _, costs, {:reflexive_trigger, _body}} ->
        cost_introduces_object?(costs)

      {:counter_unless_pays, _, costs, _stack_subj} ->
        cost_introduces_object?(costs)

      op when is_tuple(op) and tuple_size(op) >= 2 ->
        MapSet.member?(@object_introducing_op_tags, elem(op, 0))

      _ ->
        false
    end)
  end

  defp cost_mentions_self?(costs) when is_list(costs) do
    Enum.any?(costs, fn
      {:sacrifice, :self} -> true
      {:exile, :self} -> true
      {:exile_from_graveyard, :self} -> true
      {:discard, :self} -> true
      {:return_to_hand, :self} -> true
      {:add_counters, :self, _, _} -> true
      {:remove_counters, :self, _, _} -> true
      _ -> false
    end)
  end

  defp cost_mentions_self?(_), do: false

  defp cost_introduces_object?(costs) when is_list(costs) do
    cost_introduces_battlefield_object?(costs) or cost_introduces_graveyard_object?(costs)
  end

  defp cost_introduces_object?(_), do: false

  defp cost_introduces_battlefield_object?(costs) when is_list(costs) do
    Enum.any?(costs, fn
      {:tap_objects, _, _} -> true
      {:tap_creatures_total_power, _} -> true
      {:tap_object, :grantor} -> true
      {:remove_counters_among, _, _, _} -> true
      _ -> false
    end)
  end

  defp cost_introduces_battlefield_object?(_), do: false

  defp cost_introduces_graveyard_object?(costs) when is_list(costs) do
    Enum.any?(costs, fn
      {:discard, _, _} -> true
      {:discard_random, _, _} -> true
      :discard_hand -> true
      {:sacrifice, :self, _} -> false
      {:sacrifice, _, _} -> true
      _ -> false
    end)
  end

  defp cost_introduces_graveyard_object?(_), do: false

  defp cost_introduces_object_in_domain?(m_ctx, :permanent),
    do: Map.get(m_ctx, :cost_introduces_battlefield_object?, false)

  defp cost_introduces_object_in_domain?(m_ctx, :graveyard),
    do: Map.get(m_ctx, :cost_introduces_graveyard_object?, false)

  defp cost_introduces_object_in_domain?(_m_ctx, _domain), do: false

  defp trigger_filter_mentions_distinct_self?({:predicate, pred}),
    do: trigger_filter_mentions_distinct_self?(pred)

  defp trigger_filter_mentions_distinct_self?({:targets_object, :self}), do: true
  defp trigger_filter_mentions_distinct_self?(:dealt_damage_by_self_this_turn), do: true

  defp trigger_filter_mentions_distinct_self?({comb, preds})
       when comb in [:and, :or] and is_list(preds),
       do: Enum.any?(preds, &trigger_filter_mentions_distinct_self?/1)

  defp trigger_filter_mentions_distinct_self?({:not, inner}),
    do: trigger_filter_mentions_distinct_self?(inner)

  defp trigger_filter_mentions_distinct_self?(_), do: false

  defp op_references_subject?(target, target), do: true
  defp op_references_subject?({:objects_in, _zone, _pred}, _target), do: false

  defp op_references_subject?(term, target) do
    case Preme.IR.EffectScope.classify(term) do
      {:nested_ability, %{outer: outer}} ->
        Enum.any?(outer, &op_references_subject?(&1, target))

      _ ->
        transparent_references_subject?(term, target)
    end
  end

  defp transparent_references_subject?(list, target) when is_list(list),
    do: Enum.any?(list, &op_references_subject?(&1, target))

  defp transparent_references_subject?(tuple, target) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.any?(&op_references_subject?(&1, target))

  defp transparent_references_subject?(map, target) when is_map(map) and not is_struct(map),
    do: map |> Map.values() |> Enum.any?(&op_references_subject?(&1, target))

  defp transparent_references_subject?(_other, _target), do: false

  defp object_yielding_trigger_event?(ev),
    do: Preme.IR.TriggerReferences.trigger_event_refs(ev).allow_object?

  # CR 508.5 / CR 608.2c: Only triggers that actually introduce a distinct player
  # (not controller-only triggers or `{:attacks_with_count, _}` where `triggering_subject`
  # is the attacking player) may bind `"that player"` to `:triggering_player`.
  defp trigger_yields_that_player?(m_ctx) do
    trigger_event_yields_that_player?(
      m_ctx.trigger_event,
      Map.get(m_ctx, :trigger_filter),
      Map.get(m_ctx, :trigger_caster)
    )
  end

  defp trigger_event_yields_that_player?({:any_of, evs}, filter, caster) when is_list(evs) do
    evs != [] and Enum.all?(evs, &trigger_event_yields_that_player?(&1, filter, caster))
  end

  defp trigger_event_yields_that_player?({:damage, _} = event, _filter, _caster),
    do: Preme.IR.DamageTrigger.supports?(event, :player)

  defp trigger_event_yields_that_player?(:becomes_targeted, filter, _caster),
    do: filter not in [:controller, :you]

  defp trigger_event_yields_that_player?(:cast_spell, _filter, caster),
    do: caster not in [nil, :controller, :you]

  defp trigger_event_yields_that_player?(ev, filter, _caster)
       when ev in [:life_gained, :life_lost, :draws_card, :discards_card, :cycled] do
    filter not in [nil, :controller, :you, :self]
  end

  defp trigger_event_yields_that_player?({tag, _}, filter, _caster)
       when tag in [:step_begins, :nth_card_drawn] do
    filter not in [nil, :controller, :you, :self]
  end

  defp trigger_event_yields_that_player?(ev, {:predicate, pred}, _caster)
       when ev in [:dies, :leaves_battlefield, :sacrificed] do
    predicate_mentions_opponent?(pred)
  end

  defp trigger_event_yields_that_player?(_, _filter, _caster), do: false

  defp predicate_mentions_opponent?({:controller, :opponent}), do: true

  defp predicate_mentions_opponent?({comb, preds}) when comb in [:and, :or] and is_list(preds),
    do: Enum.any?(preds, &predicate_mentions_opponent?/1)

  defp predicate_mentions_opponent?(_), do: false

  defp cartesian_product([]), do: [[]]

  defp cartesian_product([head | tail]) do
    tail_prod = cartesian_product(tail)
    for h <- head, t <- tail_prod, do: [h | t]
  end

  defp maybe_put_targets(map, []), do: map
  defp maybe_put_targets(map, specs), do: Map.put(map, :targets, specs)

  defp combine_ops([single]), do: single
  defp combine_ops(many), do: {:seq, many}

  # --- Pattern matching and trace helpers ---

  defp match_compiled_full(%{regex: regex, slots: slots}, text, slot_ctx) do
    case Regex.run(regex, text, capture: :all_but_first) do
      nil -> :nomatch
      captures -> parse_slot_captures(slots, captures, slot_ctx)
    end
  end

  defp match_compiled_prefix(%{regex: regex, slots: slots}, text, slot_ctx) do
    case Regex.run(regex, text, capture: :all_but_first) do
      nil ->
        :nomatch

      captures ->
        {slot_caps, [rest]} = Enum.split(captures, length(slots))

        case parse_slot_captures(slots, slot_caps, slot_ctx) do
          {:ok, bindings, trace_tags} -> {:ok, bindings, rest, trace_tags}
          :nomatch -> :nomatch
        end
    end
  end

  defp parse_slot_captures(slots, captures, slot_ctx) do
    Enum.zip(slots, captures)
    |> Enum.reduce_while({:ok, %{}, []}, &parse_one_slot_capture(&1, &2, slot_ctx))
  end

  defp parse_one_slot_capture({{name, type}, raw}, {:ok, acc, trace_acc}, slot_ctx) do
    eff_slot_ctx = resolve_delayed_body_slot_ctx(type, acc, slot_ctx)

    case Slots.parse_value_with_trace(type, raw, eff_slot_ctx) do
      {:ok, val, %{subject_ids: s_ids, nested_ids: n_ids} = trace} ->
        bds =
          trace
          |> Map.get(:breakdowns, [])
          |> Enum.map(fn bd -> {:breakdown, Map.put(bd, :slot_name, name)} end)

        tags = Enum.map(s_ids, &{:sub, &1}) ++ Enum.map(n_ids, &{:nested, &1}) ++ bds
        {:cont, {:ok, Map.put(acc, name, val), trace_acc ++ tags}}

      {:error, _} ->
        {:halt, :nomatch}
    end
  end

  defp resolve_delayed_body_slot_ctx(
         :delayed_body,
         acc,
         %{delayed_trigger_filter: :from_prior_target} = slot_ctx
       ) do
    resolved_filter =
      case Map.get(acc, "target") do
        {:target_spec, filter} ->
          if creature_matching_filter?(filter), do: {:predicate, filter}, else: :any

        {:target_spec, filter, _} ->
          if creature_matching_filter?(filter), do: {:predicate, filter}, else: :any

        {:target_spec, filter, _, _} ->
          if creature_matching_filter?(filter), do: {:predicate, filter}, else: :any

        {:anaphoric, :that_creature} ->
          {:predicate, {:type, :creature}}

        _ ->
          :any
      end

    Map.put(slot_ctx, :delayed_trigger_filter, resolved_filter)
  end

  defp resolve_delayed_body_slot_ctx(_type, _acc, slot_ctx), do: slot_ctx

  defp split_trace_ids(raw_ids) do
    {tids, subs, nesteds, breakdowns} =
      Enum.reduce(raw_ids, {[], [], [], []}, fn
        {:sub, id}, {t, s, n, b} -> {t, [id | s], n, b}
        {:nested, id}, {t, s, n, b} -> {t, s, [id | n], b}
        {:breakdown, bd}, {t, s, n, b} -> {t, s, n, [bd | b]}
        id, {t, s, n, b} when is_binary(id) -> {[id | t], s, n, b}
      end)

    {Enum.reverse(tids), subs |> Enum.reverse() |> Enum.uniq(),
     nesteds |> Enum.reverse() |> Enum.uniq(), Enum.reverse(breakdowns)}
  end

  # --- Tool-side ambiguity diagnostics ---

  defp derive_slot_body_extractors(entries, target_slot_type) do
    entries
    |> Enum.flat_map(&extract_pattern_body_specs(&1, target_slot_type))
    |> Enum.uniq_by(&elem(&1, 1))
    |> Enum.map(fn {marker, src} -> {marker, Regex.compile!(src)} end)
  end

  defp extract_pattern_body_specs(%{pattern: pat, slots: slots}, target_slot_type)
       when is_binary(pat) and is_list(slots) do
    slots
    |> Enum.filter(fn {_name, type} -> type == target_slot_type end)
    |> Enum.flat_map(fn {name, type} ->
      build_body_extractor_spec(pat, "{#{name}:#{type}}")
    end)
  end

  defp extract_pattern_body_specs(_entry, _target_slot_type), do: []

  defp build_body_extractor_spec(pat, placeholder) do
    case String.split(pat, placeholder, parts: 2) do
      [before, _after] when before != "" ->
        lead = before |> String.split(". ") |> List.last() |> String.trim_leading()
        build_lead_extractor_spec(lead)

      _ ->
        []
    end
  end

  defp build_lead_extractor_spec(""), do: []

  defp build_lead_extractor_spec(lead) do
    marker =
      case String.split(lead, "{", parts: 2) do
        [lit | _] -> String.downcase(lit)
        _ -> ""
      end

    body_rx =
      lead
      |> then(&Regex.split(~r/\{[a-z][a-z0-9_]*:[a-z0-9_]+\}/, &1, include_captures: true))
      |> Enum.with_index()
      |> Enum.map_join("", fn {part, idx} -> lead_part_to_regex(part, idx == 0) end)

    prefix_anchor = if Regex.match?(~r/\A[A-Za-z0-9]/, lead), do: "\\b", else: ""
    [{marker, prefix_anchor <> body_rx <> "([^\\n]+)"}]
  end

  defp lead_part_to_regex(part, first?) do
    if Regex.match?(~r/\A\{[a-z][a-z0-9_]*:[a-z0-9_]+\}\z/, part) do
      "[^,\\n]+?"
    else
      escape_lead_literal(part, first?)
    end
  end

  defp escape_lead_literal(part, true) do
    case String.next_grapheme(part) do
      {first, rest} ->
        up = String.upcase(first)
        down = String.downcase(first)

        if up != down do
          "[" <> Regex.escape(up) <> Regex.escape(down) <> "]" <> Regex.escape(rest)
        else
          Regex.escape(part)
        end

      nil ->
        ""
    end
  end

  defp escape_lead_literal(part, false), do: Regex.escape(part)

  defp diagnose_slot_ambiguities(
         library,
         %NormalizedAbility{text: text, bullets: nil},
         spell_card?,
         _forbid_self_other?
       ) do
    slot_ctx = slot_ctx(library)

    whole_ambs = diagnose_whole_abilities(library.abilities, text, slot_ctx)
    composed_ambs = diagnose_composed_prefixes(library, text, slot_ctx)

    spell_ambs =
      if spell_card? do
        diagnose_clause_sequence(text, library, :start, slot_ctx)
      else
        []
      end

    whole_ambs ++ composed_ambs ++ spell_ambs
  end

  defp diagnose_slot_ambiguities(
         library,
         %NormalizedAbility{text: text, bullets: [_ | _] = bullets},
         spell_card?,
         forbid_self_other?
       ) do
    [header | _] = String.split(text, "\n", parts: 2)
    header = String.trim(header)
    slot_ctx = slot_ctx(library)
    bullet_texts = Enum.map(bullets, &strip_bullet_marker/1)

    prefix_ambs =
      library.prefixes
      |> Enum.filter(&modal_prefix?/1)
      |> WordFilter.candidates(header)
      |> Enum.flat_map(&diagnose_prefix_head(&1, header, slot_ctx))

    headers =
      match_spell_modal_headers(header, spell_card?, slot_ctx) ++
        match_ability_modal_headers(library.prefixes, header, slot_ctx)

    bullet_ambs =
      if headers == [] do
        Enum.flat_map(bullet_texts, &diagnose_clause_sequence(&1, library, :start, slot_ctx))
      else
        Enum.flat_map(
          headers,
          &diagnose_modal_bullets(
            &1,
            bullet_texts,
            library,
            slot_ctx,
            spell_card?,
            forbid_self_other?
          )
        )
      end

    prefix_ambs ++ bullet_ambs
  end

  defp diagnose_whole_abilities(abilities, text, slot_ctx) do
    diagnose_whole_templates(abilities, text, slot_ctx) ++
      diagnose_static_group_sentences(abilities, text, slot_ctx)
  end

  defp diagnose_whole_templates(abilities, text, slot_ctx) do
    abilities
    |> WordFilter.candidates(text)
    |> Enum.flat_map(&diagnose_whole_template(&1, text, slot_ctx))
  end

  defp diagnose_static_group_sentences(abilities, text, slot_ctx) do
    with true <- String.contains?(text, ". "),
         sentences when length(sentences) >= 2 <- Regex.split(~r/(?<=\.)\s+/, text) do
      statics = Enum.filter(abilities, &(&1.kind == :static))

      Enum.flat_map(sentences, &diagnose_whole_templates(statics, &1, slot_ctx))
    else
      _ -> []
    end
  end

  defp diagnose_whole_template(tmpl, text, slot_ctx) do
    case diag_match_compiled_full(tmpl.compiled, text, slot_ctx) do
      {:ambiguous, errs} -> errs
      _ -> []
    end
  end

  defp diagnose_composed_prefixes(library, text, slot_ctx) do
    library.prefixes
    |> WordFilter.candidates(text)
    |> Enum.reject(&Map.has_key?(&1.envelope, :mode_count))
    |> Enum.flat_map(fn prefix ->
      case diag_match_compiled_prefix(prefix.compiled, text, slot_ctx) do
        {:ambiguous, errs} ->
          errs

        {:ok, p_bindings, rest} when rest != "" ->
          diagnose_prefix_rest(prefix, p_bindings, rest, library, slot_ctx)

        _ ->
          []
      end
    end)
  end

  defp diagnose_prefix_head(prefix, header, slot_ctx) do
    case diag_match_compiled_prefix(prefix.compiled, header, slot_ctx) do
      {:ambiguous, errs} -> errs
      _ -> []
    end
  end

  defp diagnose_prefix_rest(prefix, p_bindings, rest, library, slot_ctx) do
    case Instantiator.instantiate(prefix.envelope, p_bindings) do
      {:ok, env} ->
        {body_rest, _restrictions} = extract_prefix_restrictions(env.kind, rest)
        diagnose_clause_sequence(body_rest, library, :start, slot_ctx)

      _ ->
        []
    end
  end

  defp diagnose_modal_bullets(
         {env, _mode_count, _header_id, _allow_repeat?},
         bullet_texts,
         library,
         slot_ctx,
         spell_card?,
         forbid_self_other?
       ) do
    bullet_ctx =
      build_match_ctx(
        env: env,
        spell_card?: spell_card? or env.kind == :spell,
        forbid_self_other?: forbid_self_other?,
        subject_parts: library.subject_parts
      )

    bullet_texts
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {b_text, idx} ->
      multi_ambs =
        case match_clause_sequence(b_text, library, :start, 0, bullet_ctx) do
          many when length(many) > 1 ->
            [{:ambiguous_modal_bullet, idx, b_text, Enum.map(many, &elem(&1, 2))}]

          _ ->
            []
        end

      slot_ambs = diagnose_clause_sequence(b_text, library, :start, slot_ctx)
      multi_ambs ++ slot_ambs
    end)
  end

  defp diagnose_clause_sequence(text, library, prev_mode, slot_ctx) do
    {errs, _visited} =
      do_diagnose_clause_sequence(text, library, prev_mode, slot_ctx, MapSet.new())

    errs
  end

  defp do_diagnose_clause_sequence("", _library, _prev_mode, _slot_ctx, visited),
    do: {[], visited}

  defp do_diagnose_clause_sequence(text, library, prev_mode, slot_ctx, visited) do
    key = {text, prev_mode}

    if MapSet.member?(visited, key) do
      {[], visited}
    else
      visited1 = MapSet.put(visited, key)
      wrapper_nexts = clause_wrapper_continuations(text, prev_mode)

      {clause_errs, clause_nexts} =
        library.clauses
        |> WordFilter.candidates(text)
        |> diagnose_clauses_in_mode(text, prev_mode, slot_ctx)

      Enum.reduce(wrapper_nexts ++ clause_nexts, {clause_errs, visited1}, fn {next_text,
                                                                              next_mode},
                                                                             {e_acc, v_acc} ->
        {sub_e, v2} = do_diagnose_clause_sequence(next_text, library, next_mode, slot_ctx, v_acc)
        {e_acc ++ sub_e, v2}
      end)
    end
  end

  defp diagnose_clauses_in_mode(clauses, text, prev_mode, slot_ctx) do
    Enum.reduce(clauses, {[], []}, fn clause, {e_acc, n_acc} ->
      if clause_allowed_in_mode?(clause, prev_mode) do
        {ce, cn} = diagnose_single_clause(clause, text, slot_ctx)
        {e_acc ++ ce, n_acc ++ cn}
      else
        {e_acc, n_acc}
      end
    end)
  end

  defp clause_wrapper_continuations(text, prev_mode) do
    []
    |> maybe_add_wrapper(strip_you_may_prefix(text), :start)
    |> maybe_add_wrapper(
      if(prev_mode in [:start, :sentence], do: strip_if_kicked_prefix(text), else: :nomatch),
      :start
    )
    |> maybe_add_then_wrapper(text, prev_mode)
    |> maybe_add_may_cost_wrapper(text, prev_mode)
  end

  defp maybe_add_wrapper(acc, {:ok, rest}, mode), do: [{rest, mode} | acc]
  defp maybe_add_wrapper(acc, :nomatch, _mode), do: acc

  defp maybe_add_then_wrapper(acc, "Then " <> after_then, :sentence),
    do: [{after_then, :after_then} | acc]

  defp maybe_add_then_wrapper(acc, _text, _mode), do: acc

  defp maybe_add_may_cost_wrapper(acc, text, prev_mode) when prev_mode in [:start, :sentence] do
    case parse_may_cost_header(text) do
      {:ok, _costs, _tag, after_if_you_do} ->
        case split_first_sentence(after_if_you_do) do
          {first_sent, ""} -> [{first_sent, :start} | acc]
          _ -> acc
        end

      _ ->
        acc
    end
  end

  defp maybe_add_may_cost_wrapper(acc, _text, _prev_mode), do: acc

  defp diagnose_single_clause(clause, text, slot_ctx) do
    {pe, pn} = diagnose_period_clause(clause, text, slot_ctx)
    {ce, cn} = diagnose_compound_clause(clause, text, slot_ctx)
    {pe ++ ce, pn ++ cn}
  end

  defp diagnose_period_clause(clause, text, slot_ctx) do
    case diag_match_compiled_prefix(clause.compiled, text, slot_ctx) do
      {:ambiguous, errs} ->
        {errs, []}

      {:ok, _bindings, " " <> next_raw} ->
        case String.trim_leading(next_raw, " ") do
          "" -> {[], []}
          trimmed -> {[], [{trimmed, :sentence}]}
        end

      _ ->
        {[], []}
    end
  end

  defp diagnose_compound_clause(clause, text, slot_ctx) do
    case Map.get(clause, :compiled_no_dot) do
      nil ->
        {[], []}

      no_dot ->
        case diag_match_compiled_prefix(no_dot, text, slot_ctx) do
          {:ambiguous, errs} -> {errs, []}
          {:ok, _bindings, rest} -> {[], connector_continuations(rest)}
          _ -> {[], []}
        end
    end
  end

  defp connector_continuations(" and " <> rest),
    do: [{rest, :after_and_controller}, {rest, :after_and_non_controller}]

  defp connector_continuations(", and " <> rest),
    do: [{rest, :after_and_controller}, {rest, :after_and_non_controller}]

  defp connector_continuations(", then " <> rest), do: [{rest, :after_then}]
  defp connector_continuations(_rest), do: []

  defp diagnose_inner_bodies(library, ab, extractors, depth) do
    quoted_ambs = diagnose_quoted_inner_bodies(library, ab, extractors, depth)

    reflexive_ambs =
      diagnose_body_extractor_list(library, ab.text, extractors.reflexive, :reflexive)

    delayed_ambs = diagnose_body_extractor_list(library, ab.text, extractors.delayed, :delayed)
    quoted_ambs ++ reflexive_ambs ++ delayed_ambs
  end

  defp diagnose_quoted_inner_bodies(library, ab, %{quoted?: true} = extractors, depth)
       when depth < 2 do
    if String.contains?(ab.text, "\"") do
      Regex.scan(~r/"([^"\n]+)"/, ab.text)
      |> Enum.flat_map(fn [_, inner] ->
        diagnose_one_quoted_span(library, ab, inner, extractors, depth)
      end)
    else
      []
    end
  end

  defp diagnose_quoted_inner_bodies(_library, _ab, _extractors, _depth), do: []

  defp diagnose_one_quoted_span(library, ab, inner, extractors, depth) do
    trimmed = String.trim(inner)
    base_text = if String.ends_with?(trimmed, "."), do: trimmed, else: trimmed <> "."
    norm_text = Normalizer.normalize_self_nouns(base_text)
    inner_ab = %{ab | raw: norm_text, text: norm_text, bullets: nil}

    diagnose_ambiguities(
      library,
      inner_ab,
      spell_card?: false,
      allow_grantor?: true,
      extractors: extractors,
      depth: depth + 1
    )
    |> Enum.map(fn err -> {:ambiguous_inner_match, trimmed, err} end)
  end

  defp diagnose_body_extractor_list(library, text, extractors, kind) do
    slot_ctx = slot_ctx(library)
    down_text = String.downcase(text)

    Enum.flat_map(extractors, fn {marker, regex} ->
      if marker == "" or String.contains?(down_text, marker) do
        scan_body_occurrences(regex, marker, text)
        |> Enum.flat_map(&diagnose_extracted_body(library, &1, kind, slot_ctx))
      else
        []
      end
    end)
  end

  defp scan_body_occurrences(regex, marker, text) do
    Regex.scan(regex, text)
    |> Enum.flat_map(fn [_, body] ->
      trimmed = String.trim(body)
      split_same_line_bodies(trimmed, marker, regex)
    end)
    |> Enum.uniq()
  end

  # Re-splits greedy `([^\n]+)` body captures when the same reflexive or delayed
  # lead marker appears more than once on a single line.
  defp split_same_line_bodies(trimmed, marker, regex) when marker != "" do
    if String.contains?(String.downcase(trimmed), marker) do
      case Regex.run(regex, trimmed, return: :index) do
        [{start, _len} | _] when start > 0 ->
          first = trimmed |> binary_part(0, start) |> String.trim()
          rest = binary_part(trimmed, start, byte_size(trimmed) - start)
          [first | scan_body_occurrences(regex, marker, rest)]

        _ ->
          [trimmed]
      end
    else
      [trimmed]
    end
  end

  defp split_same_line_bodies(trimmed, _marker, _regex), do: [trimmed]

  defp diagnose_extracted_body(library, trimmed, :reflexive, slot_ctx) do
    match_amb =
      case match_reflexive_body(library, trimmed) do
        {:error, {:ambiguous_reflexive_body, text, count}} ->
          [{:ambiguous_inner_match, text, {:ambiguous_reflexive_body, count}}]

        _ ->
          []
      end

    slot_amb =
      diagnose_clause_sequence(trimmed, library, :start, slot_ctx)
      |> Enum.map(&{:ambiguous_inner_match, trimmed, &1})

    match_amb ++ slot_amb
  end

  defp diagnose_extracted_body(library, trimmed, :delayed, slot_ctx) do
    match_amb =
      case match_delayed_body(library, trimmed) do
        {:error, {:ambiguous_delayed_body, text, count}} ->
          [{:ambiguous_inner_match, text, {:ambiguous_delayed_body, count}}]

        _ ->
          []
      end

    slot_amb =
      diagnose_clause_sequence(trimmed, library, :start, slot_ctx)
      |> Enum.map(&{:ambiguous_inner_match, trimmed, &1})

    match_amb ++ slot_amb
  end

  defp diag_match_compiled_full(%{regex: regex, slots: slots}, text, slot_ctx) do
    case Regex.run(regex, text, capture: :all_but_first) do
      nil -> :nomatch
      captures -> diag_parse_slot_captures(slots, captures, slot_ctx)
    end
  end

  defp diag_match_compiled_prefix(%{regex: regex, slots: slots}, text, slot_ctx) do
    case Regex.run(regex, text, capture: :all_but_first) do
      nil ->
        :nomatch

      captures ->
        {slot_caps, [rest]} = Enum.split(captures, length(slots))

        case diag_parse_slot_captures(slots, slot_caps, slot_ctx) do
          {:ok, bindings} -> {:ok, bindings, rest}
          other -> other
        end
    end
  end

  defp diag_parse_slot_captures(slots, captures, slot_ctx) do
    {bindings, ambs, ok?} =
      Enum.zip(slots, captures)
      |> Enum.reduce({%{}, [], true}, &diag_parse_one_slot(&1, &2, slot_ctx))

    cond do
      ambs != [] -> {:ambiguous, ambs}
      ok? -> {:ok, bindings}
      true -> :nomatch
    end
  end

  defp diag_parse_one_slot({{name, type}, raw}, {acc, err_acc, ok_acc}, slot_ctx) do
    case Slots.parse_value(type, raw, slot_ctx) do
      {:ok, val} ->
        {Map.put(acc, name, val), err_acc, ok_acc}

      {:error, reason} ->
        next_errs = if Slots.ambiguity_error?(reason), do: err_acc ++ [reason], else: err_acc
        {acc, next_errs, false}
    end
  end
end
