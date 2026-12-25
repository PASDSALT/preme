defmodule Preme.Templates.SentenceModifiers do
  @moduledoc """
  Single canonical owner of ordinary sentence-level optional and conditional
  modifiers in `Preme.Templates.Matcher`.

  Centralizes four decisions that previously repeated across separate matcher
  handlers, the diagnostic walker, and template-ID normalization:

    1. **Modifier recognition and mode admissibility** (`recognize_prefixes/2`,
       `recognize_trailing_if/5`, `mode_allowed?/2`) — recognizes ordinary
       prefixes (`:may`, `:if_kicked`, `:then_sentence`) and trailing
       conditionals (`:trailing_if`) in the exact continuation modes where each
       is legal.
    2. **Body and sentence delimiting** (`delimit_trailing_if/1`,
       `split_first_sentence/1`, `delimit_single_sentence/1`) — enforces exact
       punctuation and quote-aware sentence boundaries so a modifier never
       steals a following sentence, a compound connector, or a self-replacement
       `"... instead"` clause.
    3. **Clause and target admissibility** (`admit_atomic_clause/3`,
       `admit_targets/2`, `resolve_trailing_if_cond/4`) — enforces single-clause
       atomic scope (`continuation_mode == :any`, no static YAML `targets`),
       explicit `may_<id>` precedence, CR 601.2c target prohibition on
       `:if_kicked`, and CR 702.33a/d kickable-target binding on trailing
       `" if it was kicked."`.
    4. **IR assembly, validation, and trace decoration** (`assemble_ir/3`,
       `wrap_and_validate/4`, `decorate_template_id/2`,
       `strip_prefix_decoration/1`, `strip_wrapper_decorations/1`) — builds the
       existing `{:may, ...}`, CR 118.12a `unless`-inverted `:may_pay_cost`,
       and `{:if, ...}` IR terms, validates them with `Preme.IR.Validator`, and
       owns the `"may:"`, `"if_kicked:"`, and `":if"` template-ID decorations.

  `Preme.Templates.Matcher` supplies the existing clause body matcher, target
  slot allocator, anaphora context, and sentence continuation loop;
  `Preme.Templates.Slots` / `Preme.Templates.ConditionGrammar` remain the
  single owner of `:if_condition` parsing.

  ## Explicit boundary: what stays outside ordinary modifiers

    * **Optional-cost `"You may <cost>. If you do, <sentence>."`** stays
      explicit in `Matcher` (reusing `sentence_initial_mode?/1` and
      `delimit_single_sentence/1`) because it parses optional costs, sets
      `introduced_object?` for cost-created referents, allows compound
      single-sentence bodies in the outer target scope (CR 118.12 / CR 608.2c),
      and emits `{:may_pay_cost, ...}`.
    * **Post-move inspection `"If it's/was a <type/subtype> card, <sentence>."`**
      stays explicit in `Matcher` (reusing `split_first_sentence/1`) because it
      wraps the *preceding* `{:move_zone, ...}` in `{:let, :moved, ...}`.
    * **Reflexive triggers (`"When you do, {body:reflexive_body}"`), bound-X /
      life / multi-sentence `"If you do"` templates, explicit causative
      `may_have_*` / `may_gain_life` / `may_copy_it_new_targets` clauses,
      leading `if_cond_*` clauses, and all `"... instead"` replacement /
      self-replacement templates** stay explicit in `templates/` because their
      target timing (`EffectScope` `:nested_ability`, `{:if_kicked, ...}`),
      binding (`bind_x?: true`), grammar, or CR 614 / CR 614.15 semantics
      genuinely differ.
  """

  alias Preme.IR.Validator
  alias Preme.Predicate
  alias Preme.TargetSpec
  alias Preme.Templates.Loader.Library
  alias Preme.Templates.Slots

  use Preme.Templates.ClauseRecorder,
    prefixes: [
      "recognize_",
      "admit_",
      "assemble_",
      "wrap_",
      "resolve_",
      "delimit_",
      "split_",
      "do_split_",
      "mode_",
      "kickable_",
      "non_kickable_",
      "op_has_"
    ],
    functions: [
      :modifiers,
      :modifier?,
      :spec_for,
      :sentence_initial_mode?,
      :decorate_template_id,
      :strip_prefix_decoration,
      :strip_suffix_decoration,
      :strip_wrapper_decorations,
      :diagnostic_prefix_continuations,
      :diagnostic_trailing_if_continuations
    ]

  @typedoc "Ordinary sentence modifier kind owned by `SentenceModifiers`."
  @type modifier_kind :: :may | :if_kicked | :trailing_if | :then_sentence

  @typedoc "Clause continuation mode threaded through `Matcher.match_clause_sequence/5`."
  @type prev_mode ::
          :start
          | :sentence
          | :after_then
          | :after_and_controller
          | :after_and_self
          | :after_and_non_controller
          | {:after_and_singular_player, term()}
          | {:after_then_singular_player, term()}

  @typedoc "Recognized prefix modifier handed to `Matcher` for body matching."
  @type prefix_match ::
          {:atomic, :may | :if_kicked, String.t()}
          | {:mode_transition, :then_sentence, String.t(), :after_then}

  @modifiers [:may, :if_kicked, :trailing_if, :then_sentence]

  # Single source of truth shared directly by execution and `Manifest`:
  #   * `:allowed_modes` — evaluated by `mode_allowed?/2`
  #   * `:allow_slot_targets?` — evaluated by `admit_targets/2`
  #   * `:suppress_explicit_prefix` — evaluated by `admit_atomic_clause/3`
  #   * `:decoration` — derives `@prefix_decorations`, `@suffix_decorations`,
  #     `decorate_template_id/2`, `strip_prefix_decoration/1`,
  #     `strip_suffix_decoration/1`, and `strip_wrapper_decorations/1`
  @modifier_specs %{
    may: %{
      allowed_modes: :except_non_controller_and_singular_player_and,
      allow_slot_targets?: true,
      suppress_explicit_prefix: "may_",
      decoration: {:prefix, "may:"}
    },
    if_kicked: %{
      allowed_modes: :sentence_initial,
      allow_slot_targets?: false,
      suppress_explicit_prefix: nil,
      decoration: {:prefix, "if_kicked:"}
    },
    trailing_if: %{
      allowed_modes: :sentence_initial,
      allow_slot_targets?: true,
      suppress_explicit_prefix: nil,
      decoration: {:suffix, ":if"}
    },
    then_sentence: %{
      allowed_modes: :after_sentence_only,
      allow_slot_targets?: true,
      suppress_explicit_prefix: nil,
      decoration: :none
    }
  }

  @prefix_decorations for {kind, %{decoration: {:prefix, prefix}}} <- @modifier_specs,
                          into: %{},
                          do: {kind, prefix}

  @suffix_decorations for {kind, %{decoration: {:suffix, suffix}}} <- @modifier_specs,
                          into: %{},
                          do: {kind, suffix}

  @prefix_decoration_strings @prefix_decorations
                             |> Map.values()
                             |> Enum.sort_by(&{-byte_size(&1), &1})

  @suffix_decoration_strings @suffix_decorations
                             |> Map.values()
                             |> Enum.sort_by(&{-byte_size(&1), &1})

  @doc "Returns the closed ordered list of ordinary sentence modifier kinds."
  @spec modifiers() :: [modifier_kind()]
  def modifiers, do: @modifiers

  @doc "Returns `true` iff `kind` is an ordinary sentence modifier owned here."
  @spec modifier?(term()) :: boolean()
  def modifier?(kind), do: kind in @modifiers

  @doc "Returns the declarative specification map for `kind`, or `nil`."
  @spec spec_for(term()) :: map() | nil
  def spec_for(kind), do: Map.get(@modifier_specs, kind)

  @doc "Returns closed tables for `Preme.Templates.Manifest`."
  @spec manifest_tables() :: map()
  def manifest_tables do
    %{
      modifiers: @modifiers,
      modifier_specs: @modifier_specs,
      prefix_decorations: @prefix_decorations,
      suffix_decorations: @suffix_decorations
    }
  end

  # --- 1. Mode admissibility & modifier recognition ---

  @doc """
  Returns `true` when `prev_mode` is sentence-initial (`:start` or `:sentence`).

  Shared by `:if_kicked`, `:trailing_if`, and `Matcher`'s specialized
  optional-cost `"You may <cost>. If you do, <sentence>."` wrapper.
  """
  @spec sentence_initial_mode?(prev_mode()) :: boolean()
  def sentence_initial_mode?(prev_mode), do: prev_mode in [:start, :sentence]

  @doc """
  Returns `true` iff ordinary modifier `kind` is admissible in `prev_mode`,
  evaluated directly from `@modifier_specs[kind].allowed_modes`.
  """
  @spec mode_allowed?(modifier_kind(), prev_mode()) :: boolean()
  def mode_allowed?(kind, prev_mode) do
    case Map.fetch!(@modifier_specs, kind).allowed_modes do
      :except_non_controller_and_singular_player_and ->
        prev_mode != :after_and_non_controller and
          not match?({:after_and_singular_player, _}, prev_mode)

      :sentence_initial ->
        sentence_initial_mode?(prev_mode)

      :after_sentence_only ->
        prev_mode == :sentence
    end
  end

  @doc """
  Recognizes all admissible ordinary prefix modifiers at `(text, prev_mode)`
  in deterministic matcher order (`:may`, `:if_kicked`, `:then_sentence`).

  Consumed by both `Matcher.match_clause_sequence/5` and
  `diagnostic_prefix_continuations/2` so ordinary matching and ambiguity
  diagnostics share one recognition and mode-admission owner.
  """
  @spec recognize_prefixes(String.t(), prev_mode()) :: [prefix_match()]
  def recognize_prefixes(text, prev_mode) when is_binary(text) do
    []
    |> maybe_recognize_then_prefix(text, prev_mode)
    |> maybe_recognize_if_kicked_prefix(text, prev_mode)
    |> maybe_recognize_may_prefix(text, prev_mode)
  end

  defp maybe_recognize_may_prefix(acc, text, prev_mode) do
    if mode_allowed?(:may, prev_mode) do
      case recognize_may_prefix(text) do
        {:ok, after_may} -> [{:atomic, :may, after_may} | acc]
        :nomatch -> acc
      end
    else
      acc
    end
  end

  defp maybe_recognize_if_kicked_prefix(acc, text, prev_mode) do
    if mode_allowed?(:if_kicked, prev_mode) do
      case recognize_if_kicked_prefix(text) do
        {:ok, after_kicked} -> [{:atomic, :if_kicked, after_kicked} | acc]
        :nomatch -> acc
      end
    else
      acc
    end
  end

  defp maybe_recognize_then_prefix(acc, text, prev_mode) do
    if mode_allowed?(:then_sentence, prev_mode) do
      case recognize_then_prefix(text) do
        {:ok, after_then} -> [{:mode_transition, :then_sentence, after_then, :after_then} | acc]
        :nomatch -> acc
      end
    else
      acc
    end
  end

  defp recognize_may_prefix("You may " <> rest), do: {:ok, rest}
  defp recognize_may_prefix("you may " <> rest), do: {:ok, rest}
  defp recognize_may_prefix(_), do: :nomatch

  # CR 702.33a: Sentence-level "If {SELF} was kicked, <atomic clause>." wrapper
  # explicitly excludes self-replacement "... instead" forms (CR 614.15).
  defp recognize_if_kicked_prefix("If {SELF} was kicked, " <> rest) do
    if String.starts_with?(rest, "instead ") or String.contains?(rest, " instead.") do
      :nomatch
    else
      {:ok, rest}
    end
  end

  defp recognize_if_kicked_prefix(_), do: :nomatch

  defp recognize_then_prefix("Then " <> after_then) do
    if String.starts_with?(after_then, "if ") or String.starts_with?(after_then, "you may ") do
      :nomatch
    else
      {:ok, after_then}
    end
  end

  defp recognize_then_prefix(_), do: :nomatch

  @doc """
  Derives diagnostic clause-sequence continuations directly from
  `recognize_prefixes/2`, keeping `Matcher.diagnose_ambiguities/3` in lockstep
  with ordinary matching.
  """
  @spec diagnostic_prefix_continuations(String.t(), prev_mode()) :: [{String.t(), prev_mode()}]
  def diagnostic_prefix_continuations(text, prev_mode) when is_binary(text) do
    text
    |> recognize_prefixes(prev_mode)
    |> Enum.map(fn
      {:atomic, _kind, body_text} -> {body_text, :start}
      {:mode_transition, _kind, body_text, next_mode} -> {body_text, next_mode}
    end)
  end

  # --- 2. Sentence delimiting & trailing conditional recognition ---

  @doc """
  Splits `text` at the first quote-aware sentence boundary (`". "` outside
  double quotes, or `".\" "` closing a quoted ability/emblem), returning
  `{first_sentence, trailing_rest}`.
  """
  @spec split_first_sentence(String.t()) :: {String.t(), String.t()}
  def split_first_sentence(text) when is_binary(text) do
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

  @doc """
  Requires `text` to consist of exactly one quote-aware sentence with no
  trailing sentence after it.

  Used by both matching and diagnostics for `"You may <cost>. If you do, <S>."`
  so multi-sentence conditional bodies (or `"If you don't"` / `"Otherwise"`
  branches) fail loudly rather than compiling trailing sentences unconditionally.
  """
  @spec delimit_single_sentence(String.t()) :: {:ok, String.t()} | :nomatch
  def delimit_single_sentence(text) when is_binary(text) do
    case split_first_sentence(text) do
      {first_sentence, ""} -> {:ok, first_sentence}
      _ -> :nomatch
    end
  end

  @doc """
  Delimits a trailing `" if <cond>.<rest>"` suffix after a period-stripped
  atomic clause, returning `{:ok, cond_str, after_dot}` or `:nomatch`.
  """
  @spec delimit_trailing_if(String.t()) :: {:ok, String.t(), String.t()} | :nomatch
  def delimit_trailing_if(" if " <> _ = rest) do
    case Regex.run(~r/\A (if [^.\n]+)\.(.*)\z/s, rest) do
      [_, cond_str, after_dot] -> {:ok, cond_str, after_dot}
      _ -> :nomatch
    end
  end

  def delimit_trailing_if(_rest), do: :nomatch

  @doc """
  Recognizes, delimits, parses (via `Slots` / `ConditionGrammar` `:if_condition`),
  and resolves referents for a trailing `"<clause> if <cond>."` sentence
  modifier.

  Restricted to sentence-initial clauses (`:start` or `:sentence`) so compound
  `"A and B if C."` / `"A, then B if C."` sentences fail loudly rather than
  mis-scoping `C`.
  """
  @spec recognize_trailing_if(String.t(), prev_mode(), term(), [TargetSpec.t()], map()) ::
          {:ok, term(), String.t()} | :nomatch
  def recognize_trailing_if(rest, prev_mode, op, specs, slot_ctx) when is_binary(rest) do
    with true <- mode_allowed?(:trailing_if, prev_mode),
         {:ok, cond_str, after_dot} <- delimit_trailing_if(rest),
         {:ok, raw_cond} <- Slots.parse_value(:if_condition, cond_str, slot_ctx),
         {:ok, cond_expr} <- resolve_trailing_if_cond(raw_cond, cond_str, op, specs) do
      {:ok, cond_expr, after_dot}
    else
      _ -> :nomatch
    end
  end

  @doc """
  Diagnostic mirror for trailing `" if <cond>."` after a period-stripped clause.

  Checks the condition slot for `Slots.ambiguity_error?/1` and, when the
  condition parses cleanly, returns any trailing sentence continuation so
  ambiguities in subsequent sentences are not masked by a trailing condition.
  """
  @spec diagnostic_trailing_if_continuations(String.t(), prev_mode(), map()) ::
          {[term()], [{String.t(), prev_mode()}]}
  def diagnostic_trailing_if_continuations(rest, prev_mode, slot_ctx) when is_binary(rest) do
    if mode_allowed?(:trailing_if, prev_mode) do
      case delimit_trailing_if(rest) do
        {:ok, cond_str, after_dot} ->
          case Slots.parse_value(:if_condition, cond_str, slot_ctx) do
            {:ok, _cond_expr} ->
              {[], trailing_sentence_continuation(after_dot)}

            {:error, reason} ->
              if Slots.ambiguity_error?(reason), do: {[reason], []}, else: {[], []}
          end

        :nomatch ->
          {[], []}
      end
    else
      {[], []}
    end
  end

  defp trailing_sentence_continuation(" " <> next_raw) do
    case String.trim_leading(next_raw, " ") do
      "" -> []
      trimmed -> [{trimmed, :sentence}]
    end
  end

  defp trailing_sentence_continuation(_), do: []

  # --- 3. Clause, precedence, target, and referent admissibility ---

  @doc """
  Checks whether a candidate YAML `clause` is admissible as the body of an
  atomic prefix modifier (`:may` or `:if_kicked`).

  Both require single-clause `:any` continuation mode and empty static YAML
  `targets:`. `:may` additionally suppresses generic `"may:<id>"` wrapping when
  an explicit `"may_<id>"` clause exists in `library.clauses`, preserving
  deterministic single-reading precedence.
  """
  @spec admit_atomic_clause(:may | :if_kicked, map(), Library.t()) :: :ok | :error
  def admit_atomic_clause(kind, clause, %Library{} = library) when kind in [:may, :if_kicked] do
    spec = Map.fetch!(@modifier_specs, kind)

    with :any <- Map.get(clause, :continuation_mode, :any),
         [] <- Map.get(clause, :targets, []),
         false <-
           suppressed_by_explicit_clause?(spec.suppress_explicit_prefix, clause.id, library) do
      :ok
    else
      _ -> :error
    end
  end

  defp suppressed_by_explicit_clause?(nil, _clause_id, _library), do: false

  defp suppressed_by_explicit_clause?(prefix, clause_id, %Library{clauses: clauses})
       when is_binary(prefix) do
    explicit_id = prefix <> clause_id
    Enum.any?(clauses, &(&1.id == explicit_id))
  end

  @doc """
  Checks whether slot-extracted `specs` are admissible for `kind`, evaluated
  directly from `@modifier_specs[kind].allow_slot_targets?`.

    * `:may` (CR 603.5 / CR 608.2d) permits slot targets in the enclosing
      ability's target scope (targets are still chosen at cast/trigger time).
    * `:if_kicked` (CR 601.2c / CR 702.33a) refuses any new target slots so
      kicked-conditional targets are never compiled as unconditional outer
      targets.
  """
  @spec admit_targets(modifier_kind(), [TargetSpec.t()]) :: :ok | :error
  def admit_targets(kind, specs) when is_list(specs) do
    if Map.fetch!(@modifier_specs, kind).allow_slot_targets? or specs == [] do
      :ok
    else
      :error
    end
  end

  # CR 702.33a/d / CR 115.4: In "<clause> if it was kicked.", "it" refers to the
  # clause's singular kickable object target (a spell or permanent, never a
  # player or off-battlefield card). When no target is introduced, allow `{SELF}`
  # only if `op` has no non-`:self` object reference (so e.g. `:enchanted_object`
  # or `:triggering_object` is never silently misbound to `{SELF}`).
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

  # --- 4. IR assembly, validation, and trace decoration ---

  @doc """
  Assembles existing effect IR for ordinary modifier `kind` around `inner_op`.

  For `:may`, preserves CR 118.12a `unless`-payment inversion so
  `"You may [do X] unless [payer pays cost]"` compiles to
  `{:may_pay_cost, payer, costs, %{if_paid: nil, if_not_paid: {:may, :controller, X}, bind_players?: false}}`.
  """
  @spec assemble_ir(:may | :if_kicked | :trailing_if, term(), term()) :: term()
  def assemble_ir(:may, inner_op, _extra), do: wrap_atomic_may(inner_op)
  def assemble_ir(:if_kicked, inner_op, _extra), do: {:if, {:paid_cost?, :kicker}, inner_op, nil}
  def assemble_ir(:trailing_if, inner_op, cond_expr), do: {:if, cond_expr, inner_op, nil}

  # CR 118.12a: "You may [do something] unless [a player pays cost]" means
  # "[That player] may pay [cost]. If they don't, you may [do something]."
  # Explicitly set `bind_players?: false` so VM never rebinds `:controller` to
  # the payer and still runs `if_not_paid` under CR 800.4f if the payer departs.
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

  @doc """
  Assembles the modified effect IR via `assemble_ir/3` and validates it against
  `valid_slots` with `Preme.IR.Validator.validate_effect/2`.
  """
  @spec wrap_and_validate(:may | :if_kicked | :trailing_if, term(), term(), MapSet.t()) ::
          {:ok, term()} | {:error, term()}
  def wrap_and_validate(kind, inner_op, extra, valid_slots) do
    wrapped = assemble_ir(kind, inner_op, extra)

    case Validator.validate_effect(wrapped, valid_slots) do
      :ok -> {:ok, wrapped}
      {:error, _} = err -> err
    end
  end

  @doc """
  Decorates a base clause template ID with the canonical wrapper marker declared
  in `@modifier_specs[kind].decoration`.
  """
  @spec decorate_template_id(modifier_kind(), String.t()) :: String.t()
  def decorate_template_id(kind, cid) when is_binary(cid) do
    case Map.fetch!(@modifier_specs, kind).decoration do
      {:prefix, prefix} -> prefix <> cid
      {:suffix, suffix} -> cid <> suffix
      :none -> cid
    end
  end

  @doc """
  Strips one ordinary modifier prefix decoration derived from `@modifier_specs`
  from `id`, returning `{:ok, rest}` or `:none`.
  """
  @spec strip_prefix_decoration(String.t()) :: {:ok, String.t()} | :none
  def strip_prefix_decoration(id) when is_binary(id) do
    Enum.find_value(@prefix_decoration_strings, :none, fn prefix ->
      len = byte_size(prefix)

      if byte_size(id) >= len and binary_part(id, 0, len) == prefix do
        {:ok, binary_part(id, len, byte_size(id) - len)}
      end
    end)
  end

  @doc """
  Strips one ordinary modifier suffix decoration derived from `@modifier_specs`
  from `id`, returning `{:ok, rest}` or `:none`.
  """
  @spec strip_suffix_decoration(String.t()) :: {:ok, String.t()} | :none
  def strip_suffix_decoration(id) when is_binary(id) do
    Enum.find_value(@suffix_decoration_strings, :none, fn suffix ->
      len = byte_size(suffix)

      if byte_size(id) >= len and binary_part(id, byte_size(id) - len, len) == suffix do
        {:ok, binary_part(id, 0, byte_size(id) - len)}
      end
    end)
  end

  @doc """
  Strips all repeated ordinary modifier prefix and suffix decorations derived
  from `@modifier_specs` from `id`.
  """
  @spec strip_wrapper_decorations(String.t()) :: String.t()
  def strip_wrapper_decorations(id) when is_binary(id) do
    id
    |> drop_modifier_prefixes()
    |> drop_modifier_suffixes()
  end

  defp drop_modifier_prefixes(id) do
    case strip_prefix_decoration(id) do
      {:ok, rest} -> drop_modifier_prefixes(rest)
      :none -> id
    end
  end

  defp drop_modifier_suffixes(id) do
    case strip_suffix_decoration(id) do
      {:ok, rest} -> drop_modifier_suffixes(rest)
      :none -> id
    end
  end
end
