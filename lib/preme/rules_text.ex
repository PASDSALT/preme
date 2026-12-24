defmodule Preme.RulesText do
  @moduledoc """
  Pure, card-name-free rules-text renderer for compiled engine structures.

  Formats keyword lists, hexproof/protection quality predicates,
  `%Preme.TargetSpec{}` entries, normalized predicates, and compiled cost
  lists/elements into player-facing English text. Called directly by
  `Preme.Characteristics` to synthesize text for granted keyword abilities and
  delegated by `Preme.Projection.Descriptions` for prompt descriptions and
  projected game-state views.

  ## Formatting contract

  - Target specs, predicates, and costs expose paired `format_*` and
    `describe_*` functions: `format_*` returns `{:ok, value} | {:error, reason}`
    and never silently drops an unsupported node, while `describe_*` unwraps
    `{:ok, value}` and raises `ArgumentError` on error.
  - Predicates are normalized via `Preme.Predicate.Match.normalize/1` before
    rendering; conjunctions are partitioned into pre-modifiers, head nouns,
    and post-modifiers to emit idiomatic rules phrasing.
  - An optional `ctx` map supplies dynamic context when available
    (`:self_label`, `:grantor_label`, `:choices`, `:x_value`, `:source_power`,
    `:kicked?`, `:retarget?`).
  """
  alias Preme.ManaCost
  alias Preme.Predicate.Match
  alias Preme.TargetSpec

  @typedoc """
  Player-facing projection of a `%Preme.TargetSpec{}` slot for target
  selection or retargeting prompts:

  - `:id` — target slot identifier from `%Preme.TargetSpec{}`.
  - `:description` — rendered English targeting phrase (e.g. `"any target"`,
    `"up to two target creatures you control"`).
  - `:min` / `:max` — effective inclusive bounds on how many targets must be
    chosen.
  - `:constraint` — multi-target constraint (`:different_controllers`,
    `:same_zone`, etc.), or `nil` when at most one target can be chosen.
  - `:divide` — positive integer quantity to divide among chosen targets
    (CR 601.2d), or `nil` when not dividing or when retargeting.
  """
  @type projected_target_spec :: %{
          id: TargetSpec.slot_id(),
          description: String.t(),
          min: non_neg_integer(),
          max: non_neg_integer(),
          constraint: TargetSpec.constraint(),
          divide: pos_integer() | nil
        }

  @colored_pred Preme.QualityPredicates.colored()
  @multicolored_pred Preme.QualityPredicates.multicolored()
  @monocolored_pred Preme.QualityPredicates.monocolored()

  @all_colors_set MapSet.new(Preme.ManaTypes.colors())
  @multicolored_pairs MapSet.new(Preme.QualityPredicates.color_pairs(), &MapSet.new/1)

  # CR 702.21a: Pure-mana ward costs use a space (`"ward {2}"`), whereas
  # non-mana or composite ward costs use an em-dash and trailing period.
  @pure_mana_regex ~r/\A(?:\{(?:0|[1-9][0-9]*|[WUBRGCSX]|2\/[WUBRG]|W\/U|W\/B|U\/B|U\/R|B\/R|B\/G|R\/G|R\/W|G\/W|G\/U)\})+\z/

  @any_target_norm Match.normalize(:any_target)

  @number_words %{
    0 => "zero",
    1 => "one",
    2 => "two",
    3 => "three",
    4 => "four",
    5 => "five",
    6 => "six",
    7 => "seven",
    8 => "eight",
    9 => "nine",
    10 => "ten"
  }

  @type_plural %{
    artifact: "artifacts",
    battle: "battles",
    creature: "creatures",
    enchantment: "enchantments",
    instant: "instants",
    kindred: "kindred",
    land: "lands",
    planeswalker: "planeswalkers",
    sorcery: "sorceries"
  }

  @irregular_noun_plurals %{
    "sorcery" => "sorceries",
    "kindred" => "kindred",
    "spell or ability" => "spells or abilities",
    "permanent card" => "permanent cards",
    "card or permanent" => "cards or permanents",
    "Elf" => "Elves",
    "Wolf" => "Wolves",
    "Dwarf" => "Dwarves",
    "Werewolf" => "Werewolves",
    "Mouse" => "Mice",
    "Ox" => "Oxen",
    "Fish" => "Fish",
    "Elk" => "Elk",
    "Sheep" => "Sheep",
    "Squid" => "Squid",
    "Merfolk" => "Merfolk",
    "Kithkin" => "Kithkin",
    "Eldrazi" => "Eldrazi",
    "Fungus" => "Fungi",
    "Homunculus" => "Homunculi",
    "Pegasus" => "Pegasi",
    "Cyclops" => "Cyclopes",
    "Plains" => "Plains",
    "Locus" => "Loci",
    "Arcane" => "Arcane"
  }

  # --- Keywords and quality predicates ---

  @doc """
  Formats a list of keyword atoms and parameterized keyword tuples into a
  comma-separated keyword line with the first entry capitalized.

  Supports numeric parameterized keywords (`:crew`, `:bushido`, `:soulshift`,
  `:bloodthirst`, `:toxic`, `:afterlife`, `:dredge`, `:mobilize`, `:fabricate`,
  `:renown`, `:modular`, `:graft`, `:devour`, `:rampage`, `:casualty`,
  `:fading`, `:vanishing`, `:backup`), mana/text cost keywords (`:squad`,
  `:offspring`, `:ward`), `:typecycling`, `:protection` (including exempt
  variants), `:hexproof_from`, special spellings (`:for_mirrodin`,
  `:jump_start`, `:bloodthirst_x`), and generic snake-case atoms. Returns `""`
  for non-list inputs.
  """
  @spec format_keywords([term()]) :: String.t()
  def format_keywords(kws) when is_list(kws) do
    kws
    |> Enum.with_index()
    |> Enum.map_join(", ", fn {kw, idx} ->
      formatted = format_single_keyword(kw)
      if idx == 0, do: capitalize_first(formatted), else: formatted
    end)
  end

  def format_keywords(_), do: ""

  defp format_single_keyword({:crew, n}), do: "crew #{n}"
  defp format_single_keyword({:bushido, n}), do: "bushido #{n}"
  defp format_single_keyword({:soulshift, n}), do: "soulshift #{n}"
  defp format_single_keyword({:bloodthirst, n}), do: "bloodthirst #{n}"
  defp format_single_keyword(:for_mirrodin), do: "For Mirrodin!"
  defp format_single_keyword(:jump_start), do: "jump-start"
  defp format_single_keyword(:bloodthirst_x), do: "bloodthirst X"
  defp format_single_keyword({:toxic, n}), do: "toxic #{n}"
  defp format_single_keyword({:afterlife, n}), do: "afterlife #{n}"
  defp format_single_keyword({:dredge, n}), do: "dredge #{n}"
  defp format_single_keyword({:mobilize, n}), do: "mobilize #{n}"
  defp format_single_keyword({:fabricate, n}), do: "fabricate #{n}"
  defp format_single_keyword({:renown, n}), do: "renown #{n}"
  defp format_single_keyword({:modular, n}), do: "modular #{n}"
  defp format_single_keyword({:graft, n}), do: "graft #{n}"
  defp format_single_keyword({:devour, n}), do: "devour #{n}"
  defp format_single_keyword({:rampage, n}), do: "rampage #{n}"

  defp format_single_keyword({kind, cost}) when kind in [:squad, :offspring] and is_map(cost),
    do: "#{kind} #{ManaCost.format(cost)}"

  defp format_single_keyword({kind, text}) when kind in [:squad, :offspring] and is_binary(text),
    do: "#{kind} #{text}"

  defp format_single_keyword({:casualty, n}), do: "casualty #{n}"
  defp format_single_keyword({:fading, n}), do: "fading #{n}"
  defp format_single_keyword({:vanishing, n}), do: "vanishing #{n}"
  defp format_single_keyword({:backup, n}), do: "backup #{n}"
  defp format_single_keyword({:typecycling, v}), do: "#{v}cycling"
  defp format_single_keyword({:protection, :everything}), do: "protection from everything"

  defp format_single_keyword({:protection, pred}) when not is_binary(pred) do
    "protection from #{describe_hexproof_quality(pred)}"
  end

  defp format_single_keyword({:protection, pred, {:exempt, _}}) when not is_binary(pred) do
    "protection from #{describe_hexproof_quality(pred)}"
  end

  defp format_single_keyword({:protection, text}) when is_binary(text) do
    "protection from #{text}"
  end

  defp format_single_keyword({:hexproof_from, pred}) when not is_binary(pred) do
    "hexproof from #{describe_hexproof_quality(pred)}"
  end

  defp format_single_keyword({:hexproof_from, text}) when is_binary(text) do
    "hexproof from #{text}"
  end

  defp format_single_keyword({:ward, [{:mana, mc}]}) when is_map(mc) do
    "ward #{ManaCost.format(mc)}"
  end

  defp format_single_keyword({:ward, costs}) when is_list(costs) do
    "ward—#{describe_cost_list(costs)}."
  end

  defp format_single_keyword({:ward, text}) when is_binary(text) do
    if Regex.match?(@pure_mana_regex, text), do: "ward #{text}", else: "ward—#{text}."
  end

  defp format_single_keyword(kw) when is_atom(kw) do
    kw |> Atom.to_string() |> String.replace("_", " ")
  end

  @doc """
  Formats a quality predicate (or pre-formatted string) as the object of
  `"hexproof from ..."` (CR 702.11d–f) or `"protection from ..."` (CR 702.16).

  Recognizes individual colors, card types, subtypes, `:spell`, `:token`,
  common compound spell and permanent filters, canonical color-cardinality
  predicates from `Preme.QualityPredicates` (`"colored"`, `"colorless"`,
  `"monocolored"`, `"multicolored"`), and `{:or, preds}` disjunctions joined
  with `" and from "`. Falls back to `describe_predicate_plural/1` for other
  predicates.
  """
  @spec describe_hexproof_quality(term()) :: String.t()
  def describe_hexproof_quality(text) when is_binary(text), do: text
  def describe_hexproof_quality({:color, c}) when is_atom(c), do: Atom.to_string(c)
  def describe_hexproof_quality({:type, t}) when is_atom(t), do: Map.get(@type_plural, t, "#{t}s")
  def describe_hexproof_quality({:subtype, st}) when is_binary(st), do: pluralize_noun(st)
  def describe_hexproof_quality(:spell), do: "spells"
  def describe_hexproof_quality(:token), do: "tokens"
  def describe_hexproof_quality({:and, [:spell, {:type, t}]}) when is_atom(t), do: "#{t} spells"

  def describe_hexproof_quality({:and, [:spell, {:color, c}]}) when is_atom(c),
    do: "#{c} spells"

  def describe_hexproof_quality({:and, [:spell, {:not, {:type, :creature}}]}),
    do: "noncreature spells"

  def describe_hexproof_quality({:and, [:spell, {:not, @colored_pred}]}),
    do: "colorless spells"

  def describe_hexproof_quality({:and, [:spell, {:or, [{:type, :instant}, {:type, :sorcery}]}]}),
    do: "instant and sorcery spells"

  def describe_hexproof_quality({:and, [{:type, :artifact}, {:type, :creature}]}),
    do: "artifact creatures"

  def describe_hexproof_quality({:and, [{:supertype, :legendary}, {:type, :creature}]}),
    do: "legendary creatures"

  def describe_hexproof_quality({:and, [:permanent, {:supertype, :snow}]}),
    do: "snow permanents"

  def describe_hexproof_quality({:and, [:spell, @colored_pred]}), do: "colored spells"
  def describe_hexproof_quality({:and, [:spell, @multicolored_pred]}), do: "multicolored spells"

  def describe_hexproof_quality({:and, [:spell, @monocolored_pred]}),
    do: "monocolored spells"

  def describe_hexproof_quality({:not, @colored_pred}), do: "colorless"
  def describe_hexproof_quality(@colored_pred), do: "colored"

  def describe_hexproof_quality(@monocolored_pred),
    do: "monocolored"

  def describe_hexproof_quality(@multicolored_pred), do: "multicolored"

  def describe_hexproof_quality({:or, preds}) when is_list(preds) and preds != [] do
    Enum.map_join(preds, " and from ", &describe_hexproof_quality/1)
  end

  def describe_hexproof_quality(other), do: describe_predicate_plural(other)

  # --- Target specifications ---

  @doc """
  Projects a `%Preme.TargetSpec{}` and effective `{min_n, max_n}` bounds into
  `{:ok, t:projected_target_spec/0}` or `{:error, reason}`.

  Behavior depends on `ctx[:retarget?]`:

  - When `false` (default, choose-target prompt), resolves `{:if_kicked, ...}`
    counts via `ctx[:kicked?]`, resolves `:divide` (`:x` via `ctx[:x_value]`),
    preserves printed count phrasing such as `"up to ..."` or
    `"any number of ..."` when bounds match, and clears `:constraint` to `nil`
    whenever at most one target can be chosen.
  - When `true` (retargeting prompt, CR 115.7), derives count phrasing directly
    from `{min_n, max_n}`, forces `:divide` to `nil`, and clears `:constraint`
    when `max_n <= 1`.

  Hoists `:other` and `{:not_in_slot, _}` out of top-level conjunctions so
  `"another target ..."` / `"other target ..."` precedes `"target"`, applies
  multi-target constraint wording (`:different_controllers`, `:same_zone`),
  and joins plural two-branch disjunctions with `"and/or"`.
  """
  @spec format_target_spec(
          TargetSpec.t(),
          {non_neg_integer(), non_neg_integer()},
          map()
        ) :: {:ok, projected_target_spec()} | {:error, term()}
  def format_target_spec(%TargetSpec{} = spec, {min_n, max_n}, ctx \\ %{}) do
    if Map.get(ctx, :retarget?, false) do
      format_retarget_spec(spec, {min_n, max_n}, ctx)
    else
      format_choose_target_spec(spec, {min_n, max_n}, ctx)
    end
  end

  defp format_retarget_spec(%TargetSpec{} = spec, {min_n, max_n}, ctx) do
    count = if min_n == max_n, do: min_n, else: {:range, min_n, max_n}
    constraint = if max_n <= 1, do: nil, else: spec.constraint
    plural? = target_count_plural?(count)

    with {:ok, desc} <-
           format_target_phrase(spec.filter, count, constraint, nil, plural?, ctx) do
      {:ok,
       %{
         id: spec.id,
         description: desc,
         min: min_n,
         max: max_n,
         constraint: constraint,
         divide: nil
       }}
    end
  end

  defp format_choose_target_spec(%TargetSpec{} = spec, {min_n, max_n}, ctx) do
    spec_count = resolve_target_count(spec.count, ctx)
    divide = resolve_divide(spec.divide, ctx)
    count = effective_choose_target_count(spec, spec_count, divide, {min_n, max_n})
    constraint = if single_or_zero_target_count?(count), do: nil, else: spec.constraint
    plural? = target_count_plural?(count)

    with {:ok, desc} <-
           format_target_phrase(spec.filter, count, constraint, divide, plural?, ctx) do
      {:ok,
       %{
         id: spec.id,
         description: desc,
         min: min_n,
         max: max_n,
         constraint: constraint,
         divide: divide
       }}
    end
  end

  defp single_or_zero_target_count?(count) do
    case spec_count_bounds(count) do
      {_min_c, max_c} when is_integer(max_c) and max_c <= 1 -> true
      _ -> false
    end
  end

  # CR 601.2d: Dividing a positive quantity among "any number of targets"
  # requires at least 1 target at runtime while retaining "any number of"
  # wording; when a dynamic `:divide` resolves to `nil` (e.g. X = 0) and
  # bounds collapse to `{0, 0}`, render zero targets.
  defp effective_choose_target_count(%TargetSpec{divide: raw_div}, _spec_count, nil, {0, 0})
       when not is_nil(raw_div),
       do: 0

  defp effective_choose_target_count(_spec, spec_count, divide, {min_n, max_n}) do
    {raw_min, spec_max} = spec_count_bounds(spec_count)

    phrase_min =
      if is_integer(divide) and spec_count == {:range, 0, :infinity},
        do: 1,
        else: raw_min

    cond do
      min_n == phrase_min -> spec_count
      min_n == max_n -> min_n
      spec_max == :infinity -> {:range, min_n, :infinity}
      true -> {:range, min_n, max(spec_max, max_n)}
    end
  end

  defp spec_count_bounds({:range, n, n}) when is_integer(n) and n >= 0, do: {n, n}

  defp spec_count_bounds(spec_count) do
    TargetSpec.count_bounds(%TargetSpec{id: :t1, filter: :any, count: spec_count})
  end

  @doc """
  Same as `format_target_spec/3`, returning the `t:projected_target_spec/0`
  directly or raising `ArgumentError` if the filter predicate cannot be
  formatted.
  """
  @spec describe_target_spec(
          TargetSpec.t(),
          {non_neg_integer(), non_neg_integer()},
          map()
        ) :: projected_target_spec()
  def describe_target_spec(%TargetSpec{} = spec, bounds, ctx \\ %{}) do
    case format_target_spec(spec, bounds, ctx) do
      {:ok, projected} ->
        projected

      {:error, reason} ->
        raise ArgumentError, "cannot describe TargetSpec #{inspect(spec)}: #{inspect(reason)}"
    end
  end

  defp resolve_target_count({:if_kicked, kicked_c, base_c}, ctx) do
    chosen = if Map.get(ctx, :kicked?, false), do: kicked_c, else: base_c
    resolve_target_count(chosen, ctx)
  end

  defp resolve_target_count(count, _ctx), do: count

  defp target_count_plural?(1), do: false
  defp target_count_plural?({:up_to, 1}), do: false
  defp target_count_plural?({:range, 0, 1}), do: false
  defp target_count_plural?({:range, 1, 1}), do: false
  defp target_count_plural?(_), do: true

  defp format_target_phrase(filter, count, constraint, divide, plural?, ctx) do
    norm = Match.normalize(filter)

    case unwrap_target_filter(norm) do
      {:any_target, other?} ->
        phrase =
          count
          |> format_any_target_phrase(other?, divide)
          |> apply_target_constraint(constraint)

        {:ok, phrase}

      {:other_only, true} ->
        noun =
          maybe_plural("permanent", plural?)
          |> apply_target_constraint(constraint)

        {:ok, format_counted_target_phrase(count, true, noun, divide)}

      {{:pred, inner_pred}, other?} ->
        fmt_opts = %{plural?: plural?, and_or_plural?: plural?}

        with {:ok, base_noun} <- do_format_predicate(inner_pred, ctx, fmt_opts) do
          noun = apply_target_constraint(base_noun, constraint)
          {:ok, format_counted_target_phrase(count, other?, noun, divide)}
        end
    end
  end

  # Hoist `:other` and `{:not_in_slot, _}` out of top-level conjunctions so
  # `"another target ..."` / `"other target ..."` is placed before `"target"`.
  defp unwrap_target_filter(@any_target_norm), do: {:any_target, false}
  defp unwrap_target_filter(:other), do: {:other_only, true}
  defp unwrap_target_filter({:not_in_slot, _}), do: {:any_target, true}

  defp unwrap_target_filter({:and, preds}) when is_list(preds) do
    flat = flatten_and(preds)
    {other_preds, rest} = Enum.split_with(flat, &other_target_conjunct?/1)
    other? = other_preds != []
    classify_unwrapped_conjuncts(rest, other?)
  end

  defp unwrap_target_filter(other), do: {{:pred, other}, false}

  defp other_target_conjunct?(:other), do: true
  defp other_target_conjunct?({:not_in_slot, _}), do: true
  defp other_target_conjunct?(_), do: false

  defp classify_unwrapped_conjuncts([], true), do: {:other_only, true}
  defp classify_unwrapped_conjuncts([@any_target_norm], other?), do: {:any_target, other?}
  defp classify_unwrapped_conjuncts([single], other?), do: {{:pred, single}, other?}
  defp classify_unwrapped_conjuncts(many, other?), do: {{:pred, {:and, many}}, other?}

  defp format_any_target_phrase(1, false, _divide), do: "any target"
  defp format_any_target_phrase(1, true, _divide), do: "another target"
  defp format_any_target_phrase(0, other?, _divide), do: "zero #{other_word(other?)}targets"

  defp format_any_target_phrase(n, other?, _divide) when is_integer(n) and n >= 2,
    do: "#{count_word(n)} #{other_word(other?)}targets"

  defp format_any_target_phrase({:up_to, 1}, other?, _divide),
    do: "up to one #{other_word(other?)}target"

  defp format_any_target_phrase({:up_to, n}, other?, _divide) when is_integer(n) and n >= 2,
    do: "up to #{count_word(n)} #{other_word(other?)}targets"

  defp format_any_target_phrase({:range, n, n}, other?, divide) when is_integer(n),
    do: format_any_target_phrase(n, other?, divide)

  defp format_any_target_phrase({:range, 0, n}, other?, divide) when is_integer(n) and n >= 1,
    do: format_any_target_phrase({:up_to, n}, other?, divide)

  defp format_any_target_phrase({:range, 0, :infinity}, other?, _divide),
    do: "any number of #{other_word(other?)}targets"

  defp format_any_target_phrase({:range, 1, :infinity}, other?, divide)
       when not is_nil(divide),
       do: "any number of #{other_word(other?)}targets"

  defp format_any_target_phrase({:range, min_c, :infinity}, other?, _divide)
       when is_integer(min_c) and min_c >= 1,
       do: "#{count_word(min_c)} or more #{other_word(other?)}targets"

  defp format_any_target_phrase({:range, m, n}, other?, _divide)
       when is_integer(m) and is_integer(n) and m < n,
       do: "#{range_words(m, n)} #{other_word(other?)}targets"

  defp format_counted_target_phrase(1, false, noun, _divide), do: "target #{noun}"
  defp format_counted_target_phrase(1, true, noun, _divide), do: "another target #{noun}"

  defp format_counted_target_phrase(0, other?, noun, _divide),
    do: "zero #{other_word(other?)}target #{noun}"

  defp format_counted_target_phrase(n, other?, noun, _divide) when is_integer(n) and n >= 2,
    do: "#{count_word(n)} #{other_word(other?)}target #{noun}"

  defp format_counted_target_phrase({:up_to, 1}, other?, noun, _divide),
    do: "up to one #{other_word(other?)}target #{noun}"

  defp format_counted_target_phrase({:up_to, n}, other?, noun, _divide)
       when is_integer(n) and n >= 2,
       do: "up to #{count_word(n)} #{other_word(other?)}target #{noun}"

  defp format_counted_target_phrase({:range, n, n}, other?, noun, divide) when is_integer(n),
    do: format_counted_target_phrase(n, other?, noun, divide)

  defp format_counted_target_phrase({:range, 0, n}, other?, noun, divide)
       when is_integer(n) and n >= 1,
       do: format_counted_target_phrase({:up_to, n}, other?, noun, divide)

  defp format_counted_target_phrase({:range, 0, :infinity}, other?, noun, _divide),
    do: "any number of #{other_word(other?)}target #{noun}"

  defp format_counted_target_phrase({:range, 1, :infinity}, other?, noun, divide)
       when not is_nil(divide),
       do: "any number of #{other_word(other?)}target #{noun}"

  defp format_counted_target_phrase({:range, min_c, :infinity}, other?, noun, _divide)
       when is_integer(min_c) and min_c >= 1,
       do: "#{count_word(min_c)} or more #{other_word(other?)}target #{noun}"

  defp format_counted_target_phrase({:range, m, n}, other?, noun, _divide)
       when is_integer(m) and is_integer(n) and m < n,
       do: "#{range_words(m, n)} #{other_word(other?)}target #{noun}"

  defp other_word(true), do: "other "
  defp other_word(false), do: ""

  defp count_word(n) when is_integer(n), do: Map.get(@number_words, n, Integer.to_string(n))

  defp range_words(m, n) when n - m == 1, do: "#{count_word(m)} or #{count_word(n)}"

  defp range_words(m, n) when n - m == 2,
    do: "#{count_word(m)}, #{count_word(m + 1)}, or #{count_word(n)}"

  defp range_words(m, n), do: "#{count_word(m)} to #{count_word(n)}"

  defp apply_target_constraint(base_desc, :different_controllers) do
    "#{base_desc} controlled by different players"
  end

  defp apply_target_constraint(base_desc, :same_zone) do
    if String.contains?(base_desc, "in a graveyard") do
      String.replace(base_desc, "in a graveyard", "in the same graveyard", global: false)
    else
      "#{base_desc} in the same graveyard"
    end
  end

  defp apply_target_constraint(base_desc, _constraint), do: base_desc

  defp resolve_divide(n, _ctx) when is_integer(n) and n > 0, do: n

  defp resolve_divide(:x, ctx) when is_map(ctx) do
    case Map.get(ctx, :x_value) do
      x when is_integer(x) and x > 0 -> x
      _ -> nil
    end
  end

  defp resolve_divide(_other, _ctx), do: nil

  # --- Predicates ---

  @doc """
  Normalizes `pred` via `Preme.Predicate.Match.normalize/1` and formats it
  into an English noun phrase, returning `{:ok, String.t()}` or
  `{:error, reason}` if any predicate node is unsupported.

  ## Options

  - `:plural?` — pluralize the rendered head noun (default `false`).
  - `:and_or_plural?` — join two-branch `:or` disjunctions with `"and/or"`
    instead of `"or"` (default `false`).

  ## Context keys (`ctx`)

  Consults `:self_label`, `:choices` (map of chosen color or subtype values),
  `:x_value`, and `:source_power` when present.
  """
  @spec format_predicate(term(), map(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def format_predicate(pred, ctx \\ %{}, opts \\ []) do
    fmt_opts = %{
      plural?: Keyword.get(opts, :plural?, false),
      and_or_plural?: Keyword.get(opts, :and_or_plural?, false)
    }

    pred
    |> Match.normalize()
    |> do_format_predicate(ctx, fmt_opts)
  end

  @doc """
  Singular wrapper around `format_predicate/3` (`plural?: false`), returning
  the rendered string directly or raising `ArgumentError` on error.
  """
  @spec describe_predicate(term(), map()) :: String.t()
  def describe_predicate(pred, ctx \\ %{}) do
    case format_predicate(pred, ctx, plural?: false) do
      {:ok, text} ->
        text

      {:error, reason} ->
        raise ArgumentError, "cannot describe predicate #{inspect(pred)}: #{inspect(reason)}"
    end
  end

  @doc """
  Plural wrapper around `format_predicate/3` (`plural?: true`), returning the
  rendered string directly or raising `ArgumentError` on error.
  """
  @spec describe_predicate_plural(term(), map()) :: String.t()
  def describe_predicate_plural(pred, ctx \\ %{}) do
    case format_predicate(pred, ctx, plural?: true) do
      {:ok, text} ->
        text

      {:error, reason} ->
        raise ArgumentError,
              "cannot describe plural predicate #{inspect(pred)}: #{inspect(reason)}"
    end
  end

  # Use generic negation only for established forms. New qualifiers need an
  # explicit decision about wording in both standalone and compound phrases.
  defguardp generic_negation(inner)
            when is_tuple(inner) or
                   inner in [
                     :any,
                     :any_target,
                     :self,
                     :other,
                     :attached,
                     :permanent,
                     :permanent_card,
                     :nonland_permanent,
                     :suspended_card,
                     :spell,
                     :activated_ability,
                     :triggered_ability,
                     :cast_spell,
                     :cast_from_own_hand,
                     :creature_spell,
                     :noncreature_spell,
                     :stack_object,
                     :player,
                     :opponent,
                     :controller,
                     :nontoken,
                     :card,
                     :attacking_or_blocking,
                     :attacking,
                     :face_down,
                     :has_adventure,
                     :single_target,
                     :controller_dealt_combat_damage_by_self_this_turn,
                     :dealt_damage_by_self_this_turn,
                     :put_in_graveyard_this_turn
                   ]

  defp do_format_predicate(:any, _ctx, %{plural?: false}), do: {:ok, "any card or permanent"}
  defp do_format_predicate(:any, _ctx, %{plural?: true}), do: {:ok, "any cards or permanents"}
  defp do_format_predicate(:player, _ctx, %{plural?: p?}), do: {:ok, maybe_plural("player", p?)}

  defp do_format_predicate(:opponent, _ctx, %{plural?: p?}),
    do: {:ok, maybe_plural("opponent", p?)}

  defp do_format_predicate(:controller, _ctx, _opts),
    do: {:ok, "you"}

  defp do_format_predicate(:permanent, _ctx, %{plural?: p?}),
    do: {:ok, maybe_plural("permanent", p?)}

  defp do_format_predicate(:permanent_card, _ctx, %{plural?: p?}),
    do: {:ok, maybe_plural("permanent card", p?)}

  defp do_format_predicate(:spell, _ctx, %{plural?: p?}), do: {:ok, maybe_plural("spell", p?)}

  defp do_format_predicate(:cast_spell, _ctx, %{plural?: p?}),
    do: {:ok, maybe_plural("cast spell", p?)}

  defp do_format_predicate(:cast_from_own_hand, _ctx, %{plural?: p?}),
    do: {:ok, "#{maybe_plural("spell", p?)} cast from hand"}

  defp do_format_predicate({:first_spell_cast_this_turn, :any}, _ctx, _opts),
    do: {:ok, "first spell cast this turn"}

  defp do_format_predicate({:first_spell_cast_this_turn, :exile}, _ctx, _opts),
    do: {:ok, "first spell cast from exile this turn"}

  defp do_format_predicate(:stack_object, _ctx, %{plural?: p?}),
    do: {:ok, maybe_plural("spell or ability", p?)}

  defp do_format_predicate(:activated_ability, _ctx, %{plural?: p?}),
    do: {:ok, maybe_plural("activated ability", p?)}

  defp do_format_predicate(:triggered_ability, _ctx, %{plural?: p?}),
    do: {:ok, maybe_plural("triggered ability", p?)}

  defp do_format_predicate({:source_matches, inner}, ctx, opts) do
    with {:ok, inner_str} <- do_format_predicate(inner, ctx, %{opts | plural?: false}) do
      {:ok, "#{maybe_plural("ability", opts.plural?)} from #{indefinite(inner_str)} source"}
    end
  end

  defp do_format_predicate(:card, _ctx, %{plural?: p?}), do: {:ok, maybe_plural("card", p?)}
  defp do_format_predicate(:self, ctx, _opts), do: {:ok, self_label(ctx, "this object")}
  defp do_format_predicate(:other, _ctx, %{plural?: false}), do: {:ok, "another permanent"}
  defp do_format_predicate(:other, _ctx, %{plural?: true}), do: {:ok, "other permanents"}

  defp do_format_predicate(:attached, _ctx, %{plural?: p?}),
    do: {:ok, "attached #{maybe_plural("permanent", p?)}"}

  defp do_format_predicate(:tapped, _ctx, %{plural?: p?}),
    do: {:ok, "tapped #{maybe_plural("permanent", p?)}"}

  defp do_format_predicate(:token, _ctx, %{plural?: p?}), do: {:ok, maybe_plural("token", p?)}

  defp do_format_predicate(:nontoken, _ctx, %{plural?: p?}),
    do: {:ok, "nontoken #{maybe_plural("permanent", p?)}"}

  defp do_format_predicate(:was_dealt_damage, _ctx, %{plural?: plural}),
    do:
      {:ok,
       if(plural,
         do: "objects that were dealt damage this turn",
         else: "object that was dealt damage this turn"
       )}

  defp do_format_predicate({:not, :was_dealt_damage}, _ctx, %{plural?: plural}),
    do:
      {:ok,
       if(plural,
         do: "objects that weren't dealt damage this turn",
         else: "object that wasn't dealt damage this turn"
       )}

  defp do_format_predicate(:suspended_card, _ctx, %{plural?: p?}),
    do: {:ok, maybe_plural("suspended card", p?)}

  defp do_format_predicate(:attacking, _ctx, %{plural?: p?}),
    do: {:ok, "attacking #{maybe_plural("creature", p?)}"}

  defp do_format_predicate(:attacking_or_blocking, _ctx, %{plural?: p?}),
    do: {:ok, "attacking or blocking #{maybe_plural("creature", p?)}"}

  defp do_format_predicate(:single_target, _ctx, %{plural?: p?}),
    do: {:ok, "#{maybe_plural("spell or ability", p?)} with a single target"}

  defp do_format_predicate(:dealt_damage_by_self_this_turn, ctx, %{plural?: p?}) do
    {:ok,
     "#{maybe_plural("permanent", p?)} dealt damage by #{self_label(ctx, "this source")} this turn"}
  end

  defp do_format_predicate(:put_in_graveyard_this_turn, _ctx, %{plural?: p?}) do
    {:ok, "#{maybe_plural("card", p?)} put into a graveyard this turn"}
  end

  defp do_format_predicate(:controller_dealt_combat_damage_by_self_this_turn, ctx, %{plural?: p?}) do
    {:ok,
     "#{maybe_plural("permanent", p?)} controlled by a player dealt combat damage by #{self_label(ctx, "this creature")} this turn"}
  end

  defp do_format_predicate({:type, t}, _ctx, %{plural?: p?}) when is_atom(t),
    do: {:ok, maybe_plural(Atom.to_string(t), p?)}

  defp do_format_predicate({:supertype, s}, _ctx, _opts) when is_atom(s),
    do: {:ok, Atom.to_string(s)}

  defp do_format_predicate({:subtype, {:chosen, k}}, ctx, %{plural?: p?}) do
    case chosen_value(ctx, k) do
      nil -> {:ok, if(p?, do: "chosen types", else: "chosen type")}
      val -> {:ok, maybe_plural(val, p?)}
    end
  end

  defp do_format_predicate({:subtype, st}, _ctx, %{plural?: p?}) when is_binary(st),
    do: {:ok, maybe_plural(st, p?)}

  defp do_format_predicate({:color, {:chosen, k}}, ctx, _opts),
    do: {:ok, chosen_label(ctx, k, "chosen color")}

  defp do_format_predicate({:color, c}, _ctx, _opts) when is_atom(c),
    do: {:ok, Atom.to_string(c)}

  defp do_format_predicate({:keyword, kw}, _ctx, %{plural?: p?}),
    do: {:ok, "#{maybe_plural("object", p?)} with #{format_single_keyword(kw)}"}

  defp do_format_predicate({:name, n}, _ctx, %{plural?: p?}) when is_binary(n),
    do: {:ok, "#{maybe_plural("object", p?)} named #{n}"}

  defp do_format_predicate({:controller, rel}, _ctx, %{plural?: p?}) do
    with {:ok, clause} <- format_controller_clause(rel) do
      {:ok, "#{maybe_plural("permanent", p?)} #{clause}"}
    end
  end

  defp do_format_predicate({:owner, rel}, _ctx, %{plural?: p?}) do
    with {:ok, clause} <- format_owner_clause(rel) do
      {:ok, "#{maybe_plural("card", p?)} #{clause}"}
    end
  end

  defp do_format_predicate({:in_zone, z}, _ctx, %{plural?: p?}) do
    with {:ok, clause} <- format_zone_clause(z) do
      {:ok, "#{maybe_plural("card", p?)} #{clause}"}
    end
  end

  defp do_format_predicate({:has_counter, kind}, _ctx, %{plural?: p?}) when is_binary(kind) do
    {:ok, "#{maybe_plural("permanent", p?)} with a #{kind} counter on it"}
  end

  defp do_format_predicate({:stat_cmp, :power, :lt, {:source_stat, :power}}, _ctx, %{
         plural?: plural
       }),
       do: {:ok, "#{maybe_plural("creature", plural)} with power less than this creature’s power"}

  defp do_format_predicate({:stat_cmp, stat, op, val}, _ctx, %{plural?: p?})
       when stat in [:power, :toughness] and is_integer(val) do
    with {:ok, cmp} <- format_cmp(op, val) do
      {:ok, "#{maybe_plural("creature", p?)} with #{stat} #{cmp}"}
    end
  end

  defp do_format_predicate({:mana_value_eq, val}, ctx, %{plural?: p?}) do
    with {:ok, mv} <- format_mv_val(val, ctx) do
      {:ok, "#{maybe_plural("object", p?)} with mana value #{mv}"}
    end
  end

  defp do_format_predicate({:mana_value_cmp, op, val}, ctx, %{plural?: p?}) do
    with {:ok, cmp} <- format_mv_cmp(op, val, ctx) do
      {:ok, "#{maybe_plural("object", p?)} with mana value #{cmp}"}
    end
  end

  defp do_format_predicate({:targets_object, :self}, ctx, %{plural?: p?}) do
    {:ok,
     "#{maybe_plural("spell or ability", p?)} that targets #{self_label(ctx, "this object")}"}
  end

  defp do_format_predicate({:attached_to_slot, _slot}, _ctx, %{plural?: p?}) do
    {:ok, "#{maybe_plural("permanent", p?)} attached to that permanent"}
  end

  defp do_format_predicate({:not_in_slot, _slot}, _ctx, %{plural?: false}),
    do: {:ok, "another target"}

  defp do_format_predicate({:not_in_slot, _slot}, _ctx, %{plural?: true}),
    do: {:ok, "other targets"}

  defp do_format_predicate({:same_object, :self}, ctx, _opts),
    do: {:ok, self_label(ctx, "this object")}

  defp do_format_predicate({:same_object, {:slot, _}}, _ctx, _opts), do: {:ok, "that object"}

  defp do_format_predicate({:same_object, oid}, _ctx, _opts) when is_integer(oid),
    do: {:ok, "that object"}

  defp do_format_predicate({:same_name_as, :self}, ctx, %{plural?: p?}) do
    {:ok, "#{maybe_plural("object", p?)} with the same name as #{self_label(ctx, "this object")}"}
  end

  defp do_format_predicate({:same_name_as, {:slot, _}}, _ctx, %{plural?: p?}) do
    {:ok, "#{maybe_plural("object", p?)} with the same name as that object"}
  end

  defp do_format_predicate({:same_name_as, :triggering_object}, _ctx, %{plural?: p?}) do
    {:ok, "#{maybe_plural("object", p?)} with the same name as that object"}
  end

  defp do_format_predicate({:same_name_as, name}, _ctx, %{plural?: p?}) when is_binary(name) do
    {:ok, "#{maybe_plural("object", p?)} named #{name}"}
  end

  defp do_format_predicate({:unchosen, kind}, _ctx, %{plural?: p?}) do
    {:ok, "#{maybe_plural("object", p?)} of the unchosen #{unchosen_label(kind)}"}
  end

  # CR 115.4: Canonical normalized `:any_target`.
  defp do_format_predicate(@any_target_norm, _ctx, %{plural?: p?}) do
    {:ok, if(p?, do: "any targets", else: "any target")}
  end

  defp do_format_predicate({:or, preds}, ctx, opts) when is_list(preds) and preds != [] do
    cond do
      multicolored_or_pred?(preds) ->
        {:ok, "multicolored"}

      all_colors_or_pred?(preds) ->
        {:ok, "colored"}

      true ->
        with {:ok, parts} <- map_ok(preds, &do_format_predicate(&1, ctx, opts)) do
          {:ok, join_or_with_opts(parts, opts)}
        end
    end
  end

  defp do_format_predicate({:and, preds}, ctx, opts) when is_list(preds) and preds != [] do
    case collapse_compound_conjuncts(flatten_and(preds)) do
      [:monocolored] -> {:ok, "monocolored"}
      normalized -> format_conjunction(normalized, ctx, opts)
    end
  end

  defp do_format_predicate({:not, {:type, t}}, _ctx, _opts) when is_atom(t),
    do: {:ok, "non#{t}"}

  defp do_format_predicate({:not, {:color, c}}, _ctx, _opts) when is_atom(c),
    do: {:ok, "non#{c}"}

  defp do_format_predicate({:not, {:subtype, st}}, _ctx, _opts) when is_binary(st),
    do: {:ok, "non-#{st}"}

  defp do_format_predicate({:not, {:subtype, {:chosen, k}}}, ctx, _opts),
    do: {:ok, "non-#{chosen_label(ctx, k, "chosen-type")}"}

  defp do_format_predicate({:not, {:supertype, s}}, _ctx, _opts) when is_atom(s),
    do: {:ok, "non#{s}"}

  defp do_format_predicate(:has_adventure, _ctx, _opts), do: {:ok, "object that has an Adventure"}
  defp do_format_predicate(:face_down, _ctx, _opts), do: {:ok, "face-down"}
  defp do_format_predicate({:not, :tapped}, _ctx, _opts), do: {:ok, "untapped"}
  defp do_format_predicate({:not, :token}, _ctx, _opts), do: {:ok, "nontoken"}

  defp do_format_predicate({:not, {:or, subs}}, ctx, opts) when is_list(subs) do
    cond do
      all_colors_or_pred?(subs) ->
        {:ok, "colorless"}

      multicolored_or_pred?(subs) ->
        {:ok, "non-multicolored"}

      true ->
        with {:ok, inner_str} <- do_format_predicate({:or, subs}, ctx, opts) do
          {:ok, "non-#{inner_str}"}
        end
    end
  end

  defp do_format_predicate({:not, inner}, ctx, opts) when generic_negation(inner) do
    with {:ok, inner_str} <- do_format_predicate(inner, ctx, opts) do
      {:ok, "non-#{inner_str}"}
    end
  end

  defp do_format_predicate(other, _ctx, _opts), do: {:error, {:unsupported_predicate, other}}

  # --- Conjunction classification and noun assembly ---

  defp flatten_and(preds) do
    Enum.flat_map(preds, fn
      {:and, inner} when is_list(inner) -> flatten_and(inner)
      p -> [p]
    end)
  end

  # Partitions flattened `:and` conjuncts into pre-modifiers, color
  # disjunctions, subtypes, head nouns, and post-modifiers. When paired with a
  # compound `:or` head noun, color disjunctions move into a trailing relative
  # clause (`"that's ..."` / `"that are ..."`) to avoid attachment ambiguity;
  # `:put_in_graveyard_this_turn` fuses with an existing graveyard zone clause.
  defp format_conjunction(normalized_preds, ctx, %{plural?: plural?} = opts) do
    init = %{
      pre: [],
      color_ors: [],
      subtypes: [],
      nouns: [],
      post: [],
      card?: false,
      zone_noun: nil,
      in_gy_zone?: false,
      put_in_gy_this_turn?: false
    }

    with {:ok, parts} <-
           reduce_ok(normalized_preds, init, &classify_conjunct(&1, ctx, opts, &2)) do
      {pre_extra, noun} = pick_conjunction_noun(parts, plural?)
      compound_or_noun? = Enum.any?(parts.nouns, &match?({:pair, _, _}, &1))
      color_ors = Enum.reverse(parts.color_ors)

      {color_pre, color_post} =
        cond do
          not compound_or_noun? -> {color_ors, []}
          plural? -> {[], Enum.map(color_ors, &"that are #{&1}")}
          true -> {[], Enum.map(color_ors, &"that's #{&1}")}
        end

      gy_turn_post =
        cond do
          not parts.put_in_gy_this_turn? -> []
          parts.in_gy_zone? and plural? -> ["that were put there this turn"]
          parts.in_gy_zone? -> ["that was put there this turn"]
          true -> ["put into a graveyard this turn"]
        end

      pre_str =
        (Enum.reverse(parts.pre) ++ color_pre ++ pre_extra)
        |> Enum.uniq()
        |> Enum.join(" ")

      post_str =
        (color_post ++ Enum.reverse(parts.post) ++ gy_turn_post)
        |> Enum.uniq()
        |> Enum.join(" ")

      text =
        [pre_str, noun, post_str]
        |> Enum.reject(&(&1 == ""))
        |> Enum.join(" ")

      {:ok, text}
    end
  end

  # Collapse canonical multi-conjunct expansions back into single adjectives
  # (`:attacking_or_blocking` + `{:not, :attacking}` -> `:blocking`;
  # colored + not-multicolored -> `:monocolored`).
  defp collapse_compound_conjuncts(preds) do
    preds
    |> collapse_blocking_conjuncts()
    |> collapse_monocolored_conjuncts()
  end

  defp collapse_blocking_conjuncts(preds) do
    if :attacking_or_blocking in preds and {:not, :attacking} in preds do
      preds
      |> Enum.reject(&(&1 in [:attacking_or_blocking, {:not, :attacking}]))
      |> then(&[:blocking | &1])
    else
      preds
    end
  end

  defp collapse_monocolored_conjuncts(preds) do
    has_colored? = Enum.any?(preds, &colored_pred_node?/1)
    has_not_multi? = Enum.any?(preds, &not_multicolored_pred_node?/1)

    if has_colored? and has_not_multi? do
      preds
      |> Enum.reject(&(colored_pred_node?(&1) or not_multicolored_pred_node?(&1)))
      |> then(&[:monocolored | &1])
    else
      preds
    end
  end

  defp colored_pred_node?({:or, subs}), do: all_colors_or_pred?(subs)
  defp colored_pred_node?(_), do: false

  defp not_multicolored_pred_node?({:not, {:or, subs}}), do: multicolored_or_pred?(subs)
  defp not_multicolored_pred_node?(_), do: false

  defp all_colors_or_pred?(subs) when is_list(subs) and length(subs) == 5 do
    colors =
      Enum.reduce_while(subs, MapSet.new(), fn
        {:color, c}, acc when is_atom(c) -> {:cont, MapSet.put(acc, c)}
        _, _acc -> {:halt, :mismatch}
      end)

    colors == @all_colors_set
  end

  defp all_colors_or_pred?(_), do: false

  defp multicolored_or_pred?(subs) when is_list(subs) and length(subs) == 10 do
    pairs =
      Enum.reduce_while(subs, MapSet.new(), fn
        {:and, [{:color, c1}, {:color, c2}]}, acc when c1 != c2 ->
          {:cont, MapSet.put(acc, MapSet.new([c1, c2]))}

        _, _acc ->
          {:halt, :mismatch}
      end)

    pairs == @multicolored_pairs
  end

  defp multicolored_or_pred?(_), do: false

  defp classify_conjunct(:any, _ctx, _opts, acc),
    do: {:ok, %{acc | zone_noun: acc.zone_noun || "card or permanent"}}

  defp classify_conjunct(:player, _ctx, _opts, acc),
    do: {:ok, %{acc | nouns: [{:simple, "player"} | acc.nouns]}}

  defp classify_conjunct(:opponent, _ctx, _opts, acc),
    do: {:ok, %{acc | nouns: [{:simple, "opponent"} | acc.nouns]}}

  defp classify_conjunct(:controller, _ctx, _opts, acc),
    do: {:ok, %{acc | nouns: [{:simple, "you"} | acc.nouns]}}

  defp classify_conjunct(:self, ctx, _opts, acc),
    do: {:ok, %{acc | post: ["that is #{self_label(ctx, "this object")}" | acc.post]}}

  defp classify_conjunct(:attached, ctx, _opts, acc),
    do: {:ok, %{acc | post: ["attached to #{self_label(ctx, "this permanent")}" | acc.post]}}

  defp classify_conjunct(:permanent, _ctx, _opts, acc),
    do: {:ok, %{acc | zone_noun: acc.zone_noun || "permanent"}}

  defp classify_conjunct(:permanent_card, _ctx, _opts, acc),
    do: {:ok, %{acc | nouns: [{:simple, "permanent card"} | acc.nouns]}}

  defp classify_conjunct(:card, _ctx, _opts, acc), do: {:ok, %{acc | card?: true}}
  defp classify_conjunct(:spell, _ctx, _opts, acc), do: {:ok, %{acc | zone_noun: "spell"}}

  defp classify_conjunct(:cast_spell, _ctx, _opts, acc),
    do: {:ok, %{acc | zone_noun: "spell"}}

  defp classify_conjunct(:cast_from_own_hand, _ctx, _opts, acc),
    do: {:ok, %{acc | zone_noun: "spell", post: ["cast from your hand" | acc.post]}}

  defp classify_conjunct({:first_spell_cast_this_turn, :any}, _ctx, _opts, acc),
    do: {:ok, %{acc | pre: ["first" | acc.pre], post: ["cast this turn" | acc.post]}}

  defp classify_conjunct({:first_spell_cast_this_turn, :exile}, _ctx, _opts, acc),
    do: {:ok, %{acc | pre: ["first" | acc.pre], post: ["cast from exile this turn" | acc.post]}}

  defp classify_conjunct(:stack_object, _ctx, _opts, acc),
    do: {:ok, %{acc | zone_noun: "spell or ability"}}

  defp classify_conjunct(:activated_ability, _ctx, _opts, acc),
    do: {:ok, %{acc | nouns: [{:simple, "activated ability"} | acc.nouns]}}

  defp classify_conjunct(:triggered_ability, _ctx, _opts, acc),
    do: {:ok, %{acc | nouns: [{:simple, "triggered ability"} | acc.nouns]}}

  defp classify_conjunct({:source_matches, inner}, ctx, _opts, acc) do
    with {:ok, inner_str} <-
           do_format_predicate(inner, ctx, %{plural?: false, and_or_plural?: false}) do
      {:ok, %{acc | post: ["from #{indefinite(inner_str)} source" | acc.post]}}
    end
  end

  defp classify_conjunct(:other, _ctx, _opts, acc), do: {:ok, %{acc | pre: ["other" | acc.pre]}}
  defp classify_conjunct(:tapped, _ctx, _opts, acc), do: {:ok, %{acc | pre: ["tapped" | acc.pre]}}
  defp classify_conjunct(:token, _ctx, _opts, acc), do: {:ok, %{acc | pre: ["token" | acc.pre]}}

  defp classify_conjunct(:nontoken, _ctx, _opts, acc),
    do: {:ok, %{acc | pre: ["nontoken" | acc.pre]}}

  defp classify_conjunct(:attacking, _ctx, _opts, acc),
    do: {:ok, %{acc | pre: ["attacking" | acc.pre]}}

  defp classify_conjunct(:blocking, _ctx, _opts, acc),
    do: {:ok, %{acc | pre: ["blocking" | acc.pre]}}

  defp classify_conjunct(:monocolored, _ctx, _opts, acc),
    do: {:ok, %{acc | pre: ["monocolored" | acc.pre]}}

  defp classify_conjunct(:attacking_or_blocking, _ctx, _opts, acc),
    do: {:ok, %{acc | pre: ["attacking or blocking" | acc.pre]}}

  defp classify_conjunct(:single_target, _ctx, _opts, acc),
    do: {:ok, %{acc | post: ["with a single target" | acc.post]}}

  defp classify_conjunct(:dealt_damage_by_self_this_turn, ctx, _opts, acc) do
    {:ok,
     %{acc | post: ["dealt damage by #{self_label(ctx, "this source")} this turn" | acc.post]}}
  end

  defp classify_conjunct({:not, :was_dealt_damage}, _ctx, %{plural?: plural}, acc) do
    verb = if plural, do: "weren't", else: "wasn't"
    {:ok, %{acc | post: ["that #{verb} dealt damage this turn" | acc.post]}}
  end

  defp classify_conjunct(:was_dealt_damage, _ctx, %{plural?: plural}, acc) do
    verb = if plural, do: "were", else: "was"
    {:ok, %{acc | post: ["that #{verb} dealt damage this turn" | acc.post]}}
  end

  defp classify_conjunct(:put_in_graveyard_this_turn, _ctx, _opts, acc),
    do: {:ok, %{acc | put_in_gy_this_turn?: true}}

  defp classify_conjunct(:controller_dealt_combat_damage_by_self_this_turn, ctx, _opts, acc) do
    {:ok,
     %{
       acc
       | post: [
           "controlled by a player dealt combat damage by #{self_label(ctx, "this creature")} this turn"
           | acc.post
         ]
     }}
  end

  defp classify_conjunct({:supertype, s}, _ctx, _opts, acc) when is_atom(s),
    do: {:ok, %{acc | pre: [Atom.to_string(s) | acc.pre]}}

  defp classify_conjunct({:color, {:chosen, k}}, ctx, _opts, acc),
    do: {:ok, %{acc | pre: [chosen_label(ctx, k, "chosen-color") | acc.pre]}}

  defp classify_conjunct({:color, c}, _ctx, _opts, acc) when is_atom(c),
    do: {:ok, %{acc | pre: [Atom.to_string(c) | acc.pre]}}

  defp classify_conjunct({:subtype, {:chosen, k}}, ctx, _opts, acc) do
    case chosen_value(ctx, k) do
      nil -> {:ok, %{acc | subtypes: [{:chosen_fallback, "chosen type"} | acc.subtypes]}}
      val -> {:ok, %{acc | subtypes: [val | acc.subtypes]}}
    end
  end

  defp classify_conjunct({:subtype, st}, _ctx, _opts, acc) when is_binary(st),
    do: {:ok, %{acc | subtypes: [st | acc.subtypes]}}

  defp classify_conjunct({:type, t}, _ctx, _opts, acc) when is_atom(t),
    do: {:ok, %{acc | nouns: [{:simple, Atom.to_string(t)} | acc.nouns]}}

  defp classify_conjunct({:or, subs}, ctx, opts, acc) when is_list(subs) and subs != [] do
    sing_opts = %{plural?: false, and_or_plural?: false}
    plur_opts = %{plural?: true, and_or_plural?: Map.get(opts, :and_or_plural?, false)}

    cond do
      multicolored_or_pred?(subs) ->
        {:ok, %{acc | pre: ["multicolored" | acc.pre]}}

      all_colors_or_pred?(subs) ->
        {:ok, %{acc | pre: ["colored" | acc.pre]}}

      Enum.all?(subs, &color_pred?/1) ->
        with {:ok, parts} <- map_ok(subs, &do_format_predicate(&1, ctx, sing_opts)) do
          {:ok, %{acc | color_ors: [join_or(parts) | acc.color_ors]}}
        end

      Enum.all?(subs, &noun_branch_pred?/1) ->
        with {:ok, sing_parts} <- map_ok(subs, &do_format_predicate(&1, ctx, sing_opts)),
             {:ok, plur_parts} <- map_ok(subs, &do_format_predicate(&1, ctx, plur_opts)) do
          {:ok,
           %{
             acc
             | nouns: [
                 {:pair, join_or(sing_parts), join_or_with_opts(plur_parts, plur_opts)}
                 | acc.nouns
               ]
           }}
        end

      true ->
        with {:ok, parts} <- map_ok(subs, &do_format_predicate(&1, ctx, sing_opts)) do
          {:ok, %{acc | post: ["(#{join_or(parts)})" | acc.post]}}
        end
    end
  end

  defp classify_conjunct({:not, {:type, t}}, _ctx, _opts, acc) when is_atom(t),
    do: {:ok, %{acc | pre: ["non#{t}" | acc.pre]}}

  defp classify_conjunct({:not, {:color, c}}, _ctx, _opts, acc) when is_atom(c),
    do: {:ok, %{acc | pre: ["non#{c}" | acc.pre]}}

  defp classify_conjunct({:not, {:subtype, st}}, _ctx, _opts, acc) when is_binary(st),
    do: {:ok, %{acc | pre: ["non-#{st}" | acc.pre]}}

  defp classify_conjunct({:not, {:subtype, {:chosen, k}}}, ctx, _opts, acc),
    do: {:ok, %{acc | pre: ["non-#{chosen_label(ctx, k, "chosen-type")}" | acc.pre]}}

  defp classify_conjunct(:has_adventure, _ctx, _opts, acc),
    do: {:ok, %{acc | post: ["that has an Adventure" | acc.post]}}

  defp classify_conjunct(:face_down, _ctx, _opts, acc),
    do: {:ok, %{acc | pre: ["face-down" | acc.pre]}}

  defp classify_conjunct({:not, :face_down}, _ctx, _opts, acc),
    do: {:ok, %{acc | pre: ["face-up" | acc.pre]}}

  defp classify_conjunct({:not, {:in_zone, :battlefield}}, _ctx, _opts, acc),
    do: {:ok, %{acc | post: ["that isn't on the battlefield" | acc.post]}}

  defp classify_conjunct({:not, :tapped}, _ctx, _opts, acc),
    do: {:ok, %{acc | pre: ["untapped" | acc.pre]}}

  defp classify_conjunct({:not, :token}, _ctx, _opts, acc),
    do: {:ok, %{acc | pre: ["nontoken" | acc.pre]}}

  defp classify_conjunct({:not, {:controller, :you}}, _ctx, _opts, acc),
    do: {:ok, %{acc | post: ["you don't control" | acc.post]}}

  defp classify_conjunct({:not, {:controller, :opponent}}, _ctx, _opts, acc),
    do: {:ok, %{acc | post: ["an opponent doesn't control" | acc.post]}}

  defp classify_conjunct({:not, {:owner, :you}}, _ctx, _opts, acc),
    do: {:ok, %{acc | post: ["you don't own" | acc.post]}}

  defp classify_conjunct({:not, {:owner, :opponent}}, _ctx, _opts, acc),
    do: {:ok, %{acc | post: ["an opponent doesn't own" | acc.post]}}

  defp classify_conjunct({:not, {:keyword, kw}}, _ctx, _opts, acc),
    do: {:ok, %{acc | post: ["without #{format_single_keyword(kw)}" | acc.post]}}

  defp classify_conjunct({:not, {:supertype, s}}, _ctx, _opts, acc) when is_atom(s),
    do: {:ok, %{acc | pre: ["non#{s}" | acc.pre]}}

  defp classify_conjunct({:not, {:or, subs}} = pred, ctx, _opts, acc) when is_list(subs) do
    cond do
      all_colors_or_pred?(subs) ->
        {:ok, %{acc | pre: ["colorless" | acc.pre]}}

      multicolored_or_pred?(subs) ->
        {:ok, %{acc | pre: ["non-multicolored" | acc.pre]}}

      true ->
        classify_generic_not_conjunct(pred, ctx, acc)
    end
  end

  defp classify_conjunct({:not, inner} = pred, ctx, _opts, acc) when generic_negation(inner) do
    classify_generic_not_conjunct(pred, ctx, acc)
  end

  defp classify_conjunct({:controller, rel}, _ctx, _opts, acc) do
    with {:ok, clause} <- format_controller_clause(rel) do
      {:ok, %{acc | post: [clause | acc.post]}}
    end
  end

  defp classify_conjunct({:owner, rel}, _ctx, _opts, acc) do
    with {:ok, clause} <- format_owner_clause(rel) do
      {:ok, %{acc | post: [clause | acc.post]}}
    end
  end

  defp classify_conjunct({:in_zone, z}, _ctx, _opts, acc) do
    with {:ok, clause} <- format_zone_clause(z) do
      in_gy? = z in [:graveyard, :your_graveyard]

      {:ok,
       %{acc | card?: true, in_gy_zone?: acc.in_gy_zone? or in_gy?, post: [clause | acc.post]}}
    end
  end

  defp classify_conjunct({:keyword, kw}, _ctx, _opts, acc),
    do: {:ok, %{acc | post: ["with #{format_single_keyword(kw)}" | acc.post]}}

  defp classify_conjunct({:has_counter, kind}, _ctx, _opts, acc) when is_binary(kind),
    do: {:ok, %{acc | post: ["with a #{kind} counter on it" | acc.post]}}

  defp classify_conjunct({:stat_cmp, :power, :lt, {:source_stat, :power}}, _ctx, _opts, acc),
    do: {:ok, %{acc | post: ["with power less than this creature’s power" | acc.post]}}

  defp classify_conjunct({:stat_cmp, stat, op, val}, _ctx, _opts, acc)
       when stat in [:power, :toughness] and is_integer(val) do
    with {:ok, cmp} <- format_cmp(op, val) do
      {:ok, %{acc | post: ["with #{stat} #{cmp}" | acc.post]}}
    end
  end

  defp classify_conjunct({:mana_value_eq, val}, ctx, _opts, acc) do
    with {:ok, mv} <- format_mv_val(val, ctx) do
      {:ok, %{acc | post: ["with mana value #{mv}" | acc.post]}}
    end
  end

  defp classify_conjunct({:mana_value_cmp, op, val}, ctx, _opts, acc) do
    with {:ok, cmp} <- format_mv_cmp(op, val, ctx) do
      {:ok, %{acc | post: ["with mana value #{cmp}" | acc.post]}}
    end
  end

  defp classify_conjunct({:targets_object, :self}, ctx, _opts, acc) do
    {:ok, %{acc | post: ["that targets #{self_label(ctx, "this object")}" | acc.post]}}
  end

  defp classify_conjunct({:attached_to_slot, _}, _ctx, _opts, acc),
    do: {:ok, %{acc | post: ["attached to that permanent" | acc.post]}}

  defp classify_conjunct({:not_in_slot, _}, _ctx, _opts, acc),
    do: {:ok, %{acc | pre: ["another" | acc.pre]}}

  defp classify_conjunct({:name, n}, _ctx, _opts, acc) when is_binary(n),
    do: {:ok, %{acc | post: ["named #{n}" | acc.post]}}

  defp classify_conjunct({:same_object, :self}, ctx, _opts, acc),
    do: {:ok, %{acc | post: ["that is #{self_label(ctx, "this object")}" | acc.post]}}

  defp classify_conjunct({:same_object, {:slot, _}}, _ctx, _opts, acc),
    do: {:ok, %{acc | post: ["that is that object" | acc.post]}}

  defp classify_conjunct({:same_object, oid}, _ctx, _opts, acc) when is_integer(oid),
    do: {:ok, %{acc | post: ["that is that object" | acc.post]}}

  defp classify_conjunct({:same_name_as, :self}, ctx, _opts, acc) do
    {:ok, %{acc | post: ["with the same name as #{self_label(ctx, "this object")}" | acc.post]}}
  end

  defp classify_conjunct({:same_name_as, {:slot, _}}, _ctx, _opts, acc),
    do: {:ok, %{acc | post: ["with the same name as that object" | acc.post]}}

  defp classify_conjunct({:same_name_as, :triggering_object}, _ctx, _opts, acc),
    do: {:ok, %{acc | post: ["with the same name as that object" | acc.post]}}

  defp classify_conjunct({:same_name_as, name}, _ctx, _opts, acc) when is_binary(name),
    do: {:ok, %{acc | post: ["named #{name}" | acc.post]}}

  defp classify_conjunct(:suspended_card, _ctx, %{plural?: plural}, acc) do
    clause = if plural, do: "that are suspended cards", else: "that is a suspended card"
    {:ok, %{acc | post: [clause | acc.post]}}
  end

  defp classify_conjunct({:unchosen, kind}, _ctx, _opts, acc),
    do: {:ok, %{acc | post: ["of the unchosen #{unchosen_label(kind)}" | acc.post]}}

  defp classify_conjunct(other, _ctx, _opts, _acc), do: {:error, {:unsupported_predicate, other}}

  defp classify_generic_not_conjunct({:not, inner}, ctx, acc) do
    with {:ok, inner_str} <-
           do_format_predicate(inner, ctx, %{plural?: false, and_or_plural?: false}) do
      {:ok, %{acc | post: ["that isn't #{inner_str}" | acc.post]}}
    end
  end

  defp pick_conjunction_noun(
         %{nouns: [], subtypes: subtypes, zone_noun: zn, card?: card?},
         plural?
       ) do
    ordered_subs = subtypes |> Enum.reverse() |> Enum.uniq()

    cond do
      ordered_subs != [] and zn == "spell" ->
        {format_subtype_modifiers(ordered_subs), maybe_plural("spell", plural?)}

      ordered_subs != [] and card? ->
        {format_subtype_modifiers(ordered_subs), maybe_plural("card", plural?)}

      ordered_subs != [] ->
        {[], format_subtype_as_noun(ordered_subs, plural?)}

      card? ->
        {[], maybe_plural("card", plural?)}

      not is_nil(zn) ->
        {[], maybe_plural(zn, plural?)}

      true ->
        {[], maybe_plural("target", plural?)}
    end
  end

  defp pick_conjunction_noun(
         %{nouns: nouns, subtypes: subtypes, zone_noun: zn, card?: card?},
         plural?
       ) do
    ordered_subs = subtypes |> Enum.reverse() |> Enum.uniq() |> format_subtype_modifiers()
    ordered_nouns = Enum.reverse(nouns)

    cond do
      zn == "spell" ->
        base = render_noun_list(ordered_nouns, false)
        {ordered_subs, "#{base} #{maybe_plural("spell", plural?)}"}

      card? and not String.ends_with?(render_noun_list(ordered_nouns, false), "card") ->
        base = render_noun_list(ordered_nouns, false)
        {ordered_subs, "#{base} #{maybe_plural("card", plural?)}"}

      true ->
        {ordered_subs, render_noun_list(ordered_nouns, plural?)}
    end
  end

  defp format_subtype_modifiers(subs) do
    Enum.map(subs, fn
      {:chosen_fallback, _} -> "chosen-type"
      st when is_binary(st) -> st
    end)
  end

  defp format_subtype_as_noun(subs, plural?) do
    {init, [last]} = Enum.split(subs, -1)

    last_str =
      case last do
        {:chosen_fallback, _} -> if(plural?, do: "chosen types", else: "chosen type")
        st when is_binary(st) -> maybe_plural(st, plural?)
      end

    init_strs = format_subtype_modifiers(init)
    Enum.join(init_strs ++ [last_str], " ")
  end

  defp render_noun_list(nouns, false) do
    Enum.map_join(nouns, " ", fn
      {:simple, s} -> s
      {:pair, s, _p} -> s
    end)
  end

  defp render_noun_list(nouns, true) do
    {init, [last]} = Enum.split(nouns, -1)

    init_strs =
      Enum.map(init, fn
        {:simple, s} -> s
        {:pair, s, _p} -> s
      end)

    last_str =
      case last do
        {:simple, s} -> pluralize_noun(s)
        {:pair, _s, p} -> p
      end

    Enum.join(init_strs ++ [last_str], " ")
  end

  defp color_pred?({:color, _}), do: true
  defp color_pred?(_), do: false

  defp noun_branch_pred?(pred) do
    simple_noun_pred?(pred) or compound_noun_pred?(pred)
  end

  defp compound_noun_pred?({:and, preds}) when is_list(preds) do
    Enum.any?(preds, fn
      {:type, _} -> true
      {:subtype, _} -> true
      _ -> false
    end)
  end

  defp compound_noun_pred?(_), do: false

  defp simple_noun_pred?({:type, _}), do: true
  defp simple_noun_pred?({:subtype, _}), do: true
  defp simple_noun_pred?(:player), do: true
  defp simple_noun_pred?(:opponent), do: true
  defp simple_noun_pred?(:permanent), do: true
  defp simple_noun_pred?(:spell), do: true
  defp simple_noun_pred?({:and, [{:supertype, _}, {:type, _}]}), do: true
  defp simple_noun_pred?(_), do: false

  defp format_controller_clause(:you), do: {:ok, "you control"}
  defp format_controller_clause(:opponent), do: {:ok, "an opponent controls"}
  defp format_controller_clause(:triggering_player), do: {:ok, "that player controls"}
  defp format_controller_clause({:slot, _}), do: {:ok, "that player controls"}
  defp format_controller_clause(other), do: {:error, {:unsupported_controller, other}}

  defp format_owner_clause(:you), do: {:ok, "you own"}
  defp format_owner_clause(:opponent), do: {:ok, "an opponent owns"}
  defp format_owner_clause(other), do: {:error, {:unsupported_owner, other}}

  defp format_zone_clause(:your_graveyard), do: {:ok, "in your graveyard"}
  defp format_zone_clause(:your_hand), do: {:ok, "in your hand"}
  defp format_zone_clause(:graveyard), do: {:ok, "in a graveyard"}
  defp format_zone_clause(:exile), do: {:ok, "in exile"}
  defp format_zone_clause(:battlefield), do: {:ok, "on the battlefield"}
  defp format_zone_clause(other), do: {:error, {:unsupported_zone, other}}

  defp format_cmp(:eq, v), do: {:ok, "#{v}"}
  defp format_cmp(:neq, v), do: {:ok, "not equal to #{v}"}
  defp format_cmp(:lte, v), do: {:ok, "#{v} or less"}
  defp format_cmp(:gte, v), do: {:ok, "#{v} or greater"}
  defp format_cmp(:lt, v), do: {:ok, "less than #{v}"}
  defp format_cmp(:gt, v), do: {:ok, "greater than #{v}"}
  defp format_cmp(other, _v), do: {:error, {:unsupported_cmp_op, other}}

  defp format_mv_cmp(op, {:source_stat, :power}, ctx) do
    case Map.get(ctx, :source_power) do
      p when is_integer(p) ->
        format_cmp(op, Integer.to_string(p))

      _ ->
        label =
          case Map.get(ctx, :self_label) do
            s when is_binary(s) and s != "" and s != "this card" -> "#{s}'s power"
            _ -> "this creature's power"
          end

        format_non_numeric_cmp(op, label)
    end
  end

  defp format_mv_cmp(op, val, ctx) do
    with {:ok, mv} <- format_mv_val(val, ctx) do
      format_cmp(op, mv)
    end
  end

  defp format_non_numeric_cmp(:eq, label), do: {:ok, "equal to #{label}"}
  defp format_non_numeric_cmp(:neq, label), do: {:ok, "not equal to #{label}"}
  defp format_non_numeric_cmp(:lte, label), do: {:ok, "less than or equal to #{label}"}
  defp format_non_numeric_cmp(:gte, label), do: {:ok, "greater than or equal to #{label}"}
  defp format_non_numeric_cmp(:lt, label), do: {:ok, "less than #{label}"}
  defp format_non_numeric_cmp(:gt, label), do: {:ok, "greater than #{label}"}
  defp format_non_numeric_cmp(other, _label), do: {:error, {:unsupported_cmp_op, other}}

  defp format_mv_val(:x, ctx) do
    case Map.get(ctx, :x_value) do
      x when is_integer(x) -> {:ok, Integer.to_string(x)}
      _ -> {:ok, "X"}
    end
  end

  defp format_mv_val({:source_stat, :power}, ctx) do
    case Map.get(ctx, :source_power) do
      p when is_integer(p) -> {:ok, Integer.to_string(p)}
      _ -> {:ok, "#{self_label(ctx, "this creature")}'s power"}
    end
  end

  defp format_mv_val(n, _ctx) when is_integer(n), do: {:ok, Integer.to_string(n)}
  defp format_mv_val(other, _ctx), do: {:error, {:unsupported_mv_val, other}}

  defp unchosen_label(:creature_type), do: "creature type"
  defp unchosen_label(:color), do: "color"

  defp unchosen_label(kind) when is_atom(kind),
    do: kind |> Atom.to_string() |> String.replace("_", " ")

  defp unchosen_label(_), do: "choice"

  defp self_label(ctx, fallback) do
    case Map.get(ctx, :self_label) do
      s when is_binary(s) and s != "" -> s
      _ -> fallback
    end
  end

  defp chosen_value(ctx, key) do
    case get_in(ctx, [:choices, key]) do
      val when is_binary(val) and val != "" -> val
      val when is_atom(val) and not is_nil(val) -> Atom.to_string(val)
      _ -> nil
    end
  end

  defp chosen_label(ctx, key, fallback), do: chosen_value(ctx, key) || fallback

  defp join_or_with_opts([a, b], %{and_or_plural?: true}), do: "#{a} and/or #{b}"
  defp join_or_with_opts(parts, _opts), do: join_or(parts)

  defp join_or([]), do: ""
  defp join_or([one]), do: one
  defp join_or([a, b]), do: "#{a} or #{b}"

  defp join_or(many) do
    {init, [last]} = Enum.split(many, -1)
    "#{Enum.join(init, ", ")}, or #{last}"
  end

  # --- Compiled costs ---

  @doc """
  Formats a list of compiled cost elements into a comma-separated cost string,
  returning `{:ok, String.t()}` or the first `{:error, reason}` encountered.
  """
  @spec format_cost_list([term()], map()) :: {:ok, String.t()} | {:error, term()}
  def format_cost_list(costs, ctx \\ %{}) when is_list(costs) do
    with {:ok, parts} <- map_ok(costs, &format_cost_element(&1, ctx)) do
      {:ok, Enum.join(parts, ", ")}
    end
  end

  @doc """
  Same as `format_cost_list/2`, returning the formatted string directly or
  raising `ArgumentError` if any cost element is unsupported.
  """
  @spec describe_cost_list([term()], map()) :: String.t()
  def describe_cost_list(costs, ctx \\ %{}) when is_list(costs) do
    case format_cost_list(costs, ctx) do
      {:ok, text} ->
        text

      {:error, reason} ->
        raise ArgumentError, "cannot describe cost list #{inspect(costs)}: #{inspect(reason)}"
    end
  end

  @doc """
  Formats a single compiled cost element into `{:ok, String.t()}` or
  `{:error, reason}`.

  Handles mana costs (`{:mana, map}`, `{:mana, :chosen_x}`,
  `{:mana, :card_mana_cost}`, `:card_mana_cost`), `:tap`, life and energy
  payments, loyalty deltas, unblocked-attacker return, revealing, discarding
  (targeted or random), sacrificing, exiling, tapping, returning objects,
  adding or removing counters, and `:unpayable`.

  Consults `ctx[:self_label]` for `:self` references and requires a non-empty
  `ctx[:grantor_label]` for `{:tap_object, :grantor}` (otherwise returning
  `{:error, {:missing_grantor_label, {:tap_object, :grantor}}}`).
  """
  @spec format_cost_element(term(), map()) :: {:ok, String.t()} | {:error, term()}
  def format_cost_element(elem, ctx \\ %{})
  def format_cost_element({:mana, mc}, _ctx) when is_map(mc), do: {:ok, ManaCost.format(mc)}
  def format_cost_element(:tap, _ctx), do: {:ok, "{T}"}
  def format_cost_element({:pay_life, n}, _ctx) when is_integer(n), do: {:ok, "Pay #{n} life"}

  def format_cost_element({:pay_energy, n}, _ctx) when is_integer(n) and n > 0 do
    if n <= 5,
      do: {:ok, "Pay " <> String.duplicate("{E}", n)},
      else: {:ok, "Pay #{n} {E}"}
  end

  def format_cost_element(:reveal_self_from_hand, ctx) do
    {:ok, "Reveal #{self_label(ctx, "this card")} from your hand"}
  end

  def format_cost_element({:return_unblocked_attacker, 1}, _ctx) do
    {:ok, "Return an unblocked attacking creature you control to its owner's hand"}
  end

  def format_cost_element({:return_unblocked_attacker, n}, _ctx) when is_integer(n) and n > 1 do
    {:ok, "Return #{n} unblocked attacking creatures you control to their owners' hands"}
  end

  def format_cost_element(:unpayable, _ctx), do: {:ok, "Unpayable"}

  def format_cost_element({:sacrifice, :self}, ctx) do
    {:ok, "Sacrifice #{self_label(ctx, "this permanent")}"}
  end

  def format_cost_element({:sacrifice, :self, 1}, ctx) do
    format_cost_element({:sacrifice, :self}, ctx)
  end

  def format_cost_element({:sacrifice, pred, 1}, ctx) when not is_integer(pred) do
    with {:ok, desc} <- format_predicate(pred, ctx, plural?: false) do
      {:ok, "Sacrifice #{indefinite(desc)}"}
    end
  end

  def format_cost_element({:sacrifice, pred, n}, ctx)
      when not is_integer(pred) and is_integer(n) do
    with {:ok, desc} <- format_predicate(pred, ctx, plural?: true) do
      {:ok, "Sacrifice #{n} #{desc}"}
    end
  end

  def format_cost_element({:sacrifice, 1, pred}, ctx) do
    with {:ok, desc} <- format_predicate(pred, ctx, plural?: false) do
      {:ok, "Sacrifice #{indefinite(desc)}"}
    end
  end

  def format_cost_element({:sacrifice, n, pred}, ctx) when is_integer(n) do
    with {:ok, desc} <- format_predicate(pred, ctx, plural?: true) do
      {:ok, "Sacrifice #{n} #{desc}"}
    end
  end

  def format_cost_element({:discard, :self}, ctx) do
    {:ok, "Discard #{self_label(ctx, "this card")}"}
  end

  def format_cost_element(:discard_hand, _ctx), do: {:ok, "Discard your hand"}

  def format_cost_element({:discard_random, :card, 1}, _ctx),
    do: {:ok, "Discard a card at random"}

  def format_cost_element({:discard_random, :card, n}, _ctx) when is_integer(n),
    do: {:ok, "Discard #{n} cards at random"}

  def format_cost_element({:discard_random, pred, 1}, ctx) do
    with {:ok, desc} <- format_predicate(pred, ctx, plural?: false) do
      {:ok, "Discard #{indefinite(desc)} at random"}
    end
  end

  def format_cost_element({:discard_random, pred, n}, ctx) when is_integer(n) do
    with {:ok, desc} <- format_predicate(pred, ctx, plural?: true) do
      {:ok, "Discard #{n} #{desc} at random"}
    end
  end

  def format_cost_element({:discard, 1}, _ctx), do: {:ok, "Discard a card"}
  def format_cost_element({:discard, n}, _ctx) when is_integer(n), do: {:ok, "Discard #{n} cards"}

  def format_cost_element({:discard, :any, 1}, _ctx), do: {:ok, "Discard a card"}
  def format_cost_element({:discard, 1, :any}, _ctx), do: {:ok, "Discard a card"}

  def format_cost_element({:discard, :any, n}, _ctx) when is_integer(n),
    do: {:ok, "Discard #{n} cards"}

  def format_cost_element({:discard, n, :any}, _ctx) when is_integer(n),
    do: {:ok, "Discard #{n} cards"}

  def format_cost_element({:discard, pred, 1}, ctx) when not is_integer(pred) do
    with {:ok, desc} <- format_predicate(pred, ctx, plural?: false) do
      {:ok, "Discard #{indefinite(desc)}"}
    end
  end

  def format_cost_element({:discard, 1, pred}, ctx) do
    with {:ok, desc} <- format_predicate(pred, ctx, plural?: false) do
      {:ok, "Discard #{indefinite(desc)}"}
    end
  end

  def format_cost_element({:discard, pred, n}, ctx) when not is_integer(pred) and is_integer(n) do
    with {:ok, desc} <- format_predicate(pred, ctx, plural?: true) do
      {:ok, "Discard #{n} #{desc}"}
    end
  end

  def format_cost_element({:discard, n, pred}, ctx) when is_integer(n) do
    with {:ok, desc} <- format_predicate(pred, ctx, plural?: true) do
      {:ok, "Discard #{n} #{desc}"}
    end
  end

  def format_cost_element({:tap_objects, pred, 1}, ctx) do
    with {:ok, desc} <- format_predicate(pred, ctx, plural?: false) do
      {:ok, "Tap #{indefinite(desc)}"}
    end
  end

  def format_cost_element({:tap_objects, pred, n}, ctx) when is_integer(n) do
    with {:ok, desc} <- format_predicate(pred, ctx, plural?: true) do
      {:ok, "Tap #{n} #{desc}"}
    end
  end

  def format_cost_element({:tap_creatures_total_power, n}, _ctx) when is_integer(n) do
    {:ok, "Tap creatures with total power #{n} or greater"}
  end

  def format_cost_element({:tap_object, :grantor}, ctx) do
    case Map.get(ctx, :grantor_label) do
      label when is_binary(label) and label != "" -> {:ok, "Tap #{label}"}
      _ -> {:error, {:missing_grantor_label, {:tap_object, :grantor}}}
    end
  end

  def format_cost_element({:exile, :self}, ctx) do
    {:ok, "Exile #{self_label(ctx, "this permanent")}"}
  end

  def format_cost_element({:exile_from_graveyard, :self}, ctx) do
    {:ok, "Exile #{self_label(ctx, "this card")} from your graveyard"}
  end

  def format_cost_element({:return_to_hand, :self}, ctx) do
    {:ok, "Return #{self_label(ctx, "this permanent")} to its owner's hand"}
  end

  def format_cost_element({:return_to_hand, pred, 1}, ctx) do
    with {:ok, desc} <- format_predicate(pred, ctx, plural?: false) do
      {:ok, "Return #{indefinite(desc)} you control to its owner's hand"}
    end
  end

  def format_cost_element({:return_to_hand, pred, n}, ctx) when is_integer(n) do
    with {:ok, desc} <- format_predicate(pred, ctx, plural?: true) do
      {:ok, "Return #{n} #{desc} you control to their owners' hands"}
    end
  end

  def format_cost_element({:exile_from_graveyard, pred, 1}, ctx) do
    with {:ok, desc} <- format_predicate(pred, ctx, plural?: false) do
      {:ok, "Exile #{indefinite(desc)} from your graveyard"}
    end
  end

  def format_cost_element({:exile_from_graveyard, pred, n}, ctx) when is_integer(n) do
    with {:ok, desc} <- format_predicate(pred, ctx, plural?: true) do
      {:ok, "Exile #{n} #{desc} from your graveyard"}
    end
  end

  def format_cost_element({:exile_permanent, pred, 1}, ctx) do
    with {:ok, desc} <- format_predicate(pred, ctx, plural?: false) do
      {:ok, "Exile #{indefinite(desc)} you control"}
    end
  end

  def format_cost_element({:exile_permanent, pred, n}, ctx) when is_integer(n) do
    with {:ok, desc} <- format_predicate(pred, ctx, plural?: true) do
      {:ok, "Exile #{n} #{desc} you control"}
    end
  end

  def format_cost_element({:add_counters_other, pred, kind, 1}, ctx) when is_binary(kind) do
    with {:ok, desc} <- format_predicate(pred, ctx, plural?: false) do
      {:ok, "Put a #{kind} counter on #{indefinite(desc)} you control"}
    end
  end

  def format_cost_element({:add_counters_other, pred, kind, n}, ctx)
      when is_binary(kind) and is_integer(n) do
    with {:ok, desc} <- format_predicate(pred, ctx, plural?: true) do
      {:ok, "Put a #{kind} counter on #{n} #{desc} you control"}
    end
  end

  def format_cost_element({:reveal_from_hand, pred, 1}, ctx) do
    with {:ok, desc} <- format_predicate(pred, ctx, plural?: false) do
      {:ok, "Reveal #{indefinite(desc)} from your hand"}
    end
  end

  def format_cost_element({:reveal_from_hand, pred, n}, ctx) when is_integer(n) do
    with {:ok, desc} <- format_predicate(pred, ctx, plural?: true) do
      {:ok, "Reveal #{n} #{desc} from your hand"}
    end
  end

  def format_cost_element({:remove_counters, :self, kind, 1}, ctx) do
    {:ok, "Remove a #{kind} counter from #{self_label(ctx, "this permanent")}"}
  end

  def format_cost_element({:remove_counters, :self, kind, n}, ctx) when is_integer(n) do
    {:ok, "Remove #{n} #{kind} counters from #{self_label(ctx, "this permanent")}"}
  end

  def format_cost_element({:remove_counters_among, pred, :any, 1}, ctx) do
    with {:ok, desc} <- format_predicate(pred, ctx, plural?: true) do
      {:ok, "Remove a counter from among #{desc}"}
    end
  end

  def format_cost_element({:remove_counters_among, pred, :any, n}, ctx) when is_integer(n) do
    with {:ok, desc} <- format_predicate(pred, ctx, plural?: true) do
      {:ok, "Remove #{n} counters from among #{desc}"}
    end
  end

  def format_cost_element({:remove_counters_among, pred, kind, 1}, ctx) when is_binary(kind) do
    with {:ok, desc} <- format_predicate(pred, ctx, plural?: true) do
      {:ok, "Remove a #{kind} counter from among #{desc}"}
    end
  end

  def format_cost_element({:remove_counters_among, pred, kind, n}, ctx)
      when is_binary(kind) and is_integer(n) do
    with {:ok, desc} <- format_predicate(pred, ctx, plural?: true) do
      {:ok, "Remove #{n} #{kind} counters from among #{desc}"}
    end
  end

  def format_cost_element({:add_counters, :self, kind, 1}, ctx) do
    {:ok, "Put a #{kind} counter on #{self_label(ctx, "this permanent")}"}
  end

  def format_cost_element({:add_counters, :self, kind, n}, ctx) when is_integer(n) do
    {:ok, "Put #{n} #{kind} counters on #{self_label(ctx, "this permanent")}"}
  end

  def format_cost_element({:loyalty, delta}, _ctx) when is_integer(delta) and delta > 0,
    do: {:ok, "+#{delta}"}

  def format_cost_element({:loyalty, delta}, _ctx) when is_integer(delta),
    do: {:ok, Integer.to_string(delta)}

  def format_cost_element({:mana, :chosen_x}, _ctx), do: {:ok, "{X}"}
  def format_cost_element({:mana, :card_mana_cost}, _ctx), do: {:ok, "its mana cost"}
  def format_cost_element(:card_mana_cost, _ctx), do: {:ok, "its mana cost"}

  def format_cost_element(other, _ctx), do: {:error, {:unsupported_cost_element, other}}

  @doc """
  Same as `format_cost_element/2`, returning the formatted string directly or
  raising `ArgumentError` on error.
  """
  @spec describe_cost_element(term(), map()) :: String.t()
  def describe_cost_element(elem, ctx \\ %{}) do
    case format_cost_element(elem, ctx) do
      {:ok, text} ->
        text

      {:error, reason} ->
        raise ArgumentError, "cannot describe cost element #{inspect(elem)}: #{inspect(reason)}"
    end
  end

  # --- English inflection helpers ---

  defp maybe_plural(noun, false), do: noun
  defp maybe_plural(noun, true), do: pluralize_noun(noun)

  defp pluralize_noun(noun) when is_binary(noun) do
    case Map.fetch(@irregular_noun_plurals, noun) do
      {:ok, plural} -> plural
      :error -> regular_plural(noun)
    end
  end

  defp regular_plural(noun) do
    down = String.downcase(noun)

    cond do
      String.ends_with?(down, ["s", "x", "z", "ch", "sh"]) ->
        noun <> "es"

      Regex.match?(~r/[bcdfghjklmnpqrstvwxz]y$/, down) ->
        String.slice(noun, 0, String.length(noun) - 1) <> "ies"

      true ->
        noun <> "s"
    end
  end

  # Prepends an indefinite article, avoiding double determiners on `"another "`
  # / `"any "` and fusing `"other "` into `"another "`.
  defp indefinite(phrase) when is_binary(phrase) do
    cond do
      String.starts_with?(phrase, ["another ", "any "]) ->
        phrase

      String.starts_with?(phrase, "other ") ->
        "an" <> phrase

      String.downcase(String.slice(phrase, 0, 1)) in ["a", "e", "i", "o", "u"] ->
        "an #{phrase}"

      true ->
        "a #{phrase}"
    end
  end

  defp capitalize_first(""), do: ""

  defp capitalize_first(str) do
    {first, rest} = String.split_at(str, 1)
    String.upcase(first) <> rest
  end

  defp map_ok(list, fun) do
    list
    |> Enum.reduce_while({:ok, []}, fn elem, {:ok, acc} ->
      case fun.(elem) do
        {:ok, val} -> {:cont, {:ok, [val | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      {:error, _} = err -> err
    end
  end

  defp reduce_ok(list, init, fun) do
    Enum.reduce_while(list, {:ok, init}, fn elem, {:ok, acc} ->
      case fun.(elem, acc) do
        {:ok, next} -> {:cont, {:ok, next}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end
end
