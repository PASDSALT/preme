defmodule Preme.Templates.Checker do
  @moduledoc """
  Static and corpus-level verification checks enforced on every template library
  under `templates/`.

  `check_all/2` runs five verification gates against a loaded
  `Preme.Templates.Loader.Library` and the decoded Foundations baseline corpus
  (`data/derived/fdn.json`):

    1. **Schema, ID namespace, and closed slot types** — valid unique template
       IDs across all sections, no collisions with reserved built-in IDs, and no
       overlap between flat `subjects.yaml` entries and `subject_parts.yaml`.
    2. **IR validity** — instantiates every keyword, compositional subject part,
       flat subject, prefix, clause, and ability with type-valid sample bindings
       and validates the resulting IR via `Preme.IR.Validator` (plus CR 109.5
       graveyard-return wording checks on `{:move_zone, :self, _, %{from: :graveyard}}`).
    3. **Zero card names** — rejects any card name, proper token name, or
       shortened legendary name appearing in template IDs, patterns, or raw IR
       strings (with case-sensitive handling for single-word names that also
       occur as lowercase rules words).
    4. **Exact slot declaration/usage parity** — every `{name:type}` declared in
       a pattern must be referenced via `"$name"`, and every `"$name"` reference
       must match a declared slot.
    5. **Zero ambiguity** — runs exhaustive `Preme.Templates.Matcher.diagnose_ambiguities/3`
       across every Foundations card (517), token (30), and emblem (2), catching
       top-level, slot-level, modal-bullet, and nested inner-body ambiguities.

  Additional pool-wide entry points (`check_proposed_card_names/2`,
  `check_pool_ambiguity/3`, `check_pool_subject_ambiguity/4`, and
  `check_pool_inner_ambiguity/3`) support dry-run validation of proposed
  templates against larger card pools without hardcoding card names.
  """

  alias Preme.IR.Validator
  alias Preme.Templates.Loader
  alias Preme.Templates.Loader.Library
  alias Preme.Templates.Matcher
  alias Preme.Templates.Normalizer
  alias Preme.Templates.Slots
  alias Preme.Templates.SubjectGrammar

  @basic_land_types MapSet.new(["Plains", "Island", "Swamp", "Mountain", "Forest"])
  @sample_effect {:add_mana, %{G: 1}, 1}

  @typedoc """
  Verification failure returned as `{error_tag, detail}`, where `error_tag`
  identifies the failed check (e.g. `:invalid_ability_ir`, `:unused_slots`,
  `:card_name_in_template`, `:ambiguous_match`).
  """
  @type check_error :: {atom(), term()}

  @doc """
  Runs all static and corpus-level verification checks against `library` and the
  decoded `fdn` corpus map (from `data/derived/fdn.json`).

  Returns `:ok` when every check passes, or `{:error, errors}` containing all
  accumulated `t:check_error/0` tuples.
  """
  @spec check_all(Library.t(), map()) :: :ok | {:error, [check_error()]}
  def check_all(%Library{} = library, fdn) when is_map(fdn) do
    errors =
      check_id_namespace(library) ++
        check_keywords(library) ++
        check_subject_parts(library) ++
        check_subjects(library) ++
        check_prefixes(library) ++
        check_clauses(library) ++
        check_abilities(library) ++
        check_no_card_names(library, fdn) ++
        check_zero_ambiguity(library, fdn)

    if errors == [], do: :ok, else: {:error, errors}
  end

  defp check_id_namespace(%Library{} = library) do
    library
    |> Loader.check_library_id_namespace()
    |> Enum.map(fn
      {:invalid_template_id, section, id} -> {:invalid_template_id, {section, id}}
      {:reserved_builtin_id, section, id} -> {:reserved_builtin_id, {section, id}}
      {:duplicate_global_id, id, s1, s2} -> {:duplicate_global_id, {id, s1, s2}}
    end)
  end

  @doc """
  Partitions `fdn["tokens"]` into `{tokens, emblems, placeholders}` by inspecting
  each entry's `"type_line"` and `"name"`.

  For the Foundations dataset (`data/derived/fdn.json`), this yields 30 playable
  tokens, 2 emblems (`"Emblem..."` type line), and 1 `"Copy"` placeholder token.
  """
  @spec classify_fdn_tokens([map()]) :: {[map()], [map()], [map()]}
  def classify_fdn_tokens(entries) when is_list(entries) do
    Enum.reduce(entries, {[], [], []}, fn entry, {toks, embs, phs} ->
      tl = Map.get(entry, "type_line") || ""
      name = Map.get(entry, "name") || ""

      cond do
        tl == "Token" and name == "Copy" ->
          {toks, embs, phs ++ [entry]}

        String.starts_with?(tl, "Emblem") ->
          {toks, embs ++ [entry], phs}

        true ->
          {toks ++ [entry], embs, phs}
      end
    end)
  end

  # --- Check 1, 2, 4: Per-Library Slot & IR Checks ---

  defp check_keywords(%Library{keyword_list: kws}) do
    Enum.flat_map(kws, fn kw ->
      case Validator.validate_keyword(kw.atom) do
        :ok -> []
        {:error, reason} -> [{:invalid_keyword_ir, {kw.text, reason}}]
      end
    end)
  end

  defp check_subject_parts(%Library{subject_parts: nil}), do: []

  defp check_subject_parts(%Library{subject_parts: %SubjectGrammar{} = sp, subjects: subjects}) do
    overlap_errs =
      case Loader.check_subject_flat_grammar_overlap(subjects, sp) do
        :ok -> []
        {:error, reason} -> [{:subject_flat_grammar_overlap, reason}]
      end

    part_errs =
      Enum.flat_map(SubjectGrammar.all_entries(sp), &check_one_subject_part/1)

    overlap_errs ++ part_errs
  end

  defp check_one_subject_part(%{axis: :combinators}), do: []

  defp check_one_subject_part(%{axis: :headers} = entry),
    do: check_slot_parity(:subject_parts, entry)

  defp check_one_subject_part(%{axis: :pre_modifiers} = entry) do
    slot_errs = check_slot_parity(:subject_parts, entry)
    samples = sample_bindings(entry.slots)

    ir_errs =
      with {:ok, inst} <- Loader.instantiate(entry.ir, samples),
           :ok <- Validator.validate_predicate(substitute_attached_to_anaphoric(inst)) do
        []
      else
        {:error, reason} -> [{:invalid_subject_part_ir, {entry.id, reason}}]
      end

    slot_errs ++ ir_errs
  end

  defp check_one_subject_part(%{axis: :heads} = entry) do
    slot_errs =
      (check_slot_parity_for_slots(
         :subject_parts,
         entry.id,
         entry.sing_compiled.slots,
         entry.slot_refs
       ) ++
         check_slot_parity_for_slots(
           :subject_parts,
           entry.id,
           entry.plur_compiled.slots,
           entry.slot_refs
         ))
      |> Enum.uniq()

    samples = sample_bindings(entry.slots)

    ir_errs =
      case entry.ir do
        [] ->
          []

        list when is_list(list) ->
          with {:ok, inst_list} <- Loader.instantiate(list, samples),
               :ok <- validate_predicate_list(inst_list) do
            []
          else
            {:error, reason} -> [{:invalid_subject_part_ir, {entry.id, reason}}]
          end

        atom ->
          case Validator.validate_predicate(atom) do
            :ok -> []
            {:error, reason} -> [{:invalid_subject_part_ir, {entry.id, reason}}]
          end
      end

    slot_errs ++ ir_errs
  end

  defp check_one_subject_part(%{axis: :controllers} = entry) do
    subbed = Enum.map(entry.ir, &substitute_attached_to_anaphoric/1)

    case validate_predicate_list(subbed) do
      :ok -> []
      {:error, reason} -> [{:invalid_subject_part_ir, {entry.id, reason}}]
    end
  end

  defp check_one_subject_part(%{axis: :qualifiers} = entry) do
    slot_errs =
      entry.compiled_list
      |> Enum.flat_map(fn comp ->
        check_slot_parity_for_slots(:subject_parts, entry.id, comp.slots, entry.slot_refs)
      end)
      |> Enum.uniq()

    ir_errs =
      if is_nil(entry.ir) do
        []
      else
        samples = sample_bindings(entry.slots)

        with {:ok, inst} <- Loader.instantiate(entry.ir, samples),
             subbed = substitute_attached_to_anaphoric(inst),
             :ok <- validate_qualifier_ir(subbed, entry.allow_in_static?) do
          []
        else
          {:error, reason} -> [{:invalid_subject_part_ir, {entry.id, reason}}]
        end
      end

    slot_errs ++ ir_errs
  end

  defp check_one_subject_part(%{axis: :zones} = entry) do
    if is_nil(entry.extra_pred) do
      []
    else
      case Validator.validate_predicate(entry.extra_pred) do
        :ok -> []
        {:error, reason} -> [{:invalid_subject_part_ir, {entry.id, reason}}]
      end
    end
  end

  defp validate_qualifier_ir(pred, true), do: Validator.validate_predicate(pred)

  defp validate_qualifier_ir(pred, false) do
    Validator.validate_target_spec(%Preme.TargetSpec{id: :t1, filter: pred, count: 1})
  end

  defp validate_predicate_list(preds) when is_list(preds) do
    Enum.reduce_while(preds, :ok, fn p, :ok ->
      case Validator.validate_predicate(p) do
        :ok -> {:cont, :ok}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp check_subjects(%Library{subjects: subjects, subjects_by_domain: by_domain} = library) do
    slot_ctx = %{subjects: by_domain, keywords: library.keywords, library: library}

    Enum.flat_map(subjects, fn entry ->
      slot_errs = check_slot_parity(:subjects, entry)
      samples = sample_bindings(entry.slots)

      ir_errs =
        with {:ok, inst} <- Loader.instantiate(entry.ir, samples),
             :ok <- validate_subject_for_domain(entry.domain, inst) do
          []
        else
          {:error, reason} -> [{:invalid_subject_ir, {entry.id, reason}}]
        end

      overlap_errs = check_subject_entry_overlap(entry, by_domain, slot_ctx)
      gy_self_errs = check_gy_return_self_subject(entry)
      slot_errs ++ ir_errs ++ overlap_errs ++ gy_self_errs
    end)
  end

  defp check_gy_return_self_subject(%{domain: :gy_return, ir: :self, pattern: pat, id: id}) do
    if String.contains?(pat, "from your graveyard") do
      []
    else
      [{:invalid_self_gy_return_pattern, id}]
    end
  end

  defp check_gy_return_self_subject(_entry), do: []

  defp check_subject_entry_overlap(entry, by_domain, slot_ctx) do
    phrase = Slots.sample_subject_phrase(entry)

    entry
    |> subject_check_domains()
    |> Enum.flat_map(fn domain ->
      domain_entries = Map.get(by_domain, domain, [])

      case Slots.check_subject_phrase_for_domain(domain, phrase, domain_entries, slot_ctx) do
        {:error, {:ambiguous_subject, raw, ids}} ->
          [{:ambiguous_subject, {domain, entry.id, raw, ids}}]

        _ ->
          []
      end
    end)
  end

  defp subject_check_domains(entry) do
    if entry.domain in [:any, :player] or
         (entry.domain in [:object, :mass_object, :mass_creature] and
            Map.get(entry, :damageable, false)) do
      [entry.domain, :damage]
    else
      [entry.domain]
    end
  end

  defp check_prefixes(%Library{prefixes: prefixes}) do
    Enum.flat_map(prefixes, fn entry ->
      slot_errs = check_slot_parity(:prefixes, entry)
      samples = sample_bindings(entry.slots)

      ir_errs =
        with {:ok, env} <- Loader.instantiate(entry.envelope, samples),
             full_ab = Map.merge(env, %{id: {:line, 1}, line: 1, effect: @sample_effect}),
             :ok <- Validator.validate_ability(full_ab) do
          []
        else
          {:error, reason} -> [{:invalid_prefix_ir, {entry.id, reason}}]
        end

      slot_errs ++ ir_errs
    end)
  end

  defp check_clauses(%Library{clauses: clauses}) do
    Enum.flat_map(clauses, fn entry ->
      slot_errs = check_slot_parity(:clauses, entry)
      samples = sample_bindings(entry.slots, entry.ir)
      target_sets = clause_target_sets(entry)

      ir_errs =
        Enum.flat_map(target_sets, &validate_clause_with_targets(entry, samples, &1))

      self_gy_errs = check_self_move_zone_from_gy(entry)
      slot_errs ++ ir_errs ++ self_gy_errs
    end)
  end

  defp clause_target_sets(entry) do
    base = [Map.get(entry, :targets, [])]

    case Map.get(entry, :spell_targets) do
      st when is_list(st) -> base ++ [st]
      _ -> base
    end
  end

  defp validate_clause_with_targets(entry, samples, raw_targets) do
    with {:ok, inst_targets} <- Loader.instantiate(raw_targets, samples),
         :ok <- Validator.validate_target_specs(inst_targets),
         {:ok, op} <- Loader.instantiate(entry.ir, samples),
         op = substitute_clause_anaphoric(op),
         clause_slots = valid_clause_sample_slots(samples, inst_targets),
         :ok <- Validator.validate_effect(op, clause_slots) do
      []
    else
      {:error, reason} -> [{:invalid_clause_ir, {entry.id, reason}}]
    end
  end

  # Clause-only anaphoric placeholders are resolved during full ability assembly;
  # substitute a concrete IR player expression here so isolated clause validation passes.
  defp substitute_clause_anaphoric({:anaphoric, :triggering_creatures_controller}),
    do: {:controller_of, :triggering_object}

  defp substitute_clause_anaphoric(tuple) when is_tuple(tuple) do
    tuple |> Tuple.to_list() |> Enum.map(&substitute_clause_anaphoric/1) |> List.to_tuple()
  end

  defp substitute_clause_anaphoric(list) when is_list(list),
    do: Enum.map(list, &substitute_clause_anaphoric/1)

  defp substitute_clause_anaphoric(%{} = map) when not is_struct(map),
    do: Map.new(map, fn {k, v} -> {k, substitute_clause_anaphoric(v)} end)

  defp substitute_clause_anaphoric(other), do: other

  defp valid_clause_sample_slots(samples, inst_targets) do
    from_targets = Enum.map(inst_targets, & &1.id)

    from_samples =
      samples
      |> Map.values()
      |> Enum.flat_map(fn
        {:slot, id} when is_atom(id) -> [id]
        {:target_spec, _} -> [:t1]
        {:target_spec, _, _} -> [:t1]
        {:target_spec, _, _, _} -> [:t1]
        _ -> []
      end)

    MapSet.new(from_targets ++ from_samples)
  end

  defp check_abilities(%Library{abilities: abilities}) do
    Enum.flat_map(abilities, fn entry ->
      slot_errs = check_slot_parity(:abilities, entry)
      samples = sample_bindings(entry.slots)

      ir_errs =
        with {:ok, ab} <- Loader.instantiate(entry.ir, samples),
             full_ab = Map.merge(ab, %{id: {:line, 1}, line: 1}),
             :ok <- Validator.validate_ability(full_ab) do
          []
        else
          {:error, reason} -> [{:invalid_ability_ir, {entry.id, reason}}]
        end

      self_gy_errs = check_self_move_zone_from_gy(entry)
      slot_errs ++ ir_errs ++ self_gy_errs
    end)
  end

  # CR 109.5: VM interprets `{:move_zone, :self, _, %{from: :graveyard}}` as
  # controller's graveyard (`:your_graveyard`). Reject any clause or ability that
  # authors it without `"from your graveyard"` (or a `:gy_return_subject` slot,
  # whose `:self` entries are verified above to contain `"from your graveyard"`).
  defp check_self_move_zone_from_gy(%{id: id, pattern: pat, slots: slots, ir: ir}) do
    has_gy_return_slot? = Enum.any?(slots, fn {_name, kind} -> kind == :gy_return_subject end)

    if ir_has_self_move_zone_from_gy?(ir) and
         not String.contains?(pat, "from your graveyard") and
         not has_gy_return_slot? do
      [{:self_move_zone_from_graveyard_requires_your_graveyard, id}]
    else
      []
    end
  end

  defp ir_has_self_move_zone_from_gy?({:move_zone, :self, _dest, %{from: :graveyard}}), do: true

  defp ir_has_self_move_zone_from_gy?(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.any?(&ir_has_self_move_zone_from_gy?/1)

  defp ir_has_self_move_zone_from_gy?(list) when is_list(list),
    do: Enum.any?(list, &ir_has_self_move_zone_from_gy?/1)

  defp ir_has_self_move_zone_from_gy?(%{} = map) when not is_struct(map),
    do: map |> Map.values() |> Enum.any?(&ir_has_self_move_zone_from_gy?/1)

  defp ir_has_self_move_zone_from_gy?(_other), do: false

  defp check_slot_parity(section, %{id: id, slots: slots, slot_refs: refs}) do
    check_slot_parity_for_slots(section, id, slots, refs)
  end

  defp check_slot_parity_for_slots(section, id, slots, refs) do
    declared = MapSet.new(slots, &elem(&1, 0))
    used = MapSet.new(refs)
    unused = MapSet.difference(declared, used) |> MapSet.to_list() |> Enum.sort()
    unbound = MapSet.difference(used, declared) |> MapSet.to_list() |> Enum.sort()

    errs = []
    errs = if unused != [], do: [{:unused_slots, {section, id, unused}} | errs], else: errs
    errs = if unbound != [], do: [{:unbound_slot_refs, {section, id, unbound}} | errs], else: errs
    Enum.reverse(errs)
  end

  defp validate_subject_for_domain(:player, {:anaphoric, pron})
       when pron in [
              :its_controller,
              :that_player,
              :defending_player,
              :that_creatures_controller,
              :that_spells_controller
            ],
       do: :ok

  defp validate_subject_for_domain(:player, {:target_spec, pred}),
    do: Validator.validate_predicate(pred)

  defp validate_subject_for_domain(:player, expr),
    do: Validator.validate_player_subject_expr(expr)

  defp validate_subject_for_domain(:object, {:anaphoric, pron})
       when pron in [
              :it,
              :that_creature,
              :that_permanent,
              :that_creature_or_planeswalker,
              :that_card,
              :that_artifact,
              :that_enchantment,
              :that_land,
              :that_planeswalker,
              :that_spell,
              :that_equipment,
              :that_aura,
              :that_token
            ],
       do: :ok

  defp validate_subject_for_domain(domain, {:target_spec, pred})
       when domain in [:object, :gy_return, :gy_exile, :gy_cast, :gy_flashback] do
    Validator.validate_target_spec(%Preme.TargetSpec{
      id: :t1,
      filter: substitute_attached_to_anaphoric(pred),
      count: 1
    })
  end

  defp validate_subject_for_domain(domain, {:target_spec, pred, count})
       when domain in [:object, :gy_exile] do
    if count in [1, {:up_to, 1}] do
      Validator.validate_target_spec(%Preme.TargetSpec{
        id: :t1,
        filter: substitute_attached_to_anaphoric(pred),
        count: count
      })
    else
      {:error, {:plural_target_in_singular_domain, domain, count}}
    end
  end

  defp validate_subject_for_domain(domain, {:target_spec, pred, count})
       when domain in [:gy_return, :gy_cast, :multi_target_object, :gy_exile_multi] do
    Validator.validate_target_spec(%Preme.TargetSpec{id: :t1, filter: pred, count: count})
  end

  defp validate_subject_for_domain(domain, {:target_spec, pred, count, constraint})
       when domain in [:gy_return, :gy_cast, :multi_target_object, :gy_exile_multi] do
    Validator.validate_target_spec(%Preme.TargetSpec{
      id: :t1,
      filter: pred,
      count: count,
      constraint: constraint
    })
  end

  defp validate_subject_for_domain(domain, {:target_spec, pred, count, constraint})
       when domain in [:object, :gy_exile] do
    if count in [1, {:up_to, 1}] do
      Validator.validate_target_spec(%Preme.TargetSpec{
        id: :t1,
        filter: substitute_attached_to_anaphoric(pred),
        count: count,
        constraint: constraint
      })
    else
      {:error, {:plural_target_in_singular_domain, domain, count}}
    end
  end

  defp validate_subject_for_domain(:gy_exile, expr) do
    {:error, {:mass_subject_in_singular_gy_exile_domain, expr}}
  end

  defp validate_subject_for_domain(domain, expr)
       when domain in [:object, :gy_return, :gy_cast],
       do: Validator.validate_object_subject_expr(expr)

  defp validate_subject_for_domain(domain, {:objects_in, :battlefield, pred})
       when domain in [
              :plural_object,
              :mass_object,
              :mass_creature,
              :mass_singular,
              :mass_plural
            ] do
    subbed = substitute_attached_to_anaphoric(pred)
    slots = if subbed != pred, do: MapSet.new([:t1]), else: MapSet.new()
    Validator.validate_object_subject_expr({:objects_in, :battlefield, subbed}, nil, slots)
  end

  defp validate_subject_for_domain(domain, expr)
       when domain in [
              :plural_object,
              :mass_object,
              :mass_creature,
              :mass_singular,
              :mass_plural,
              :gy_exile_mass,
              :gy_mass
            ],
       do: Validator.validate_object_subject_expr(expr)

  defp validate_subject_for_domain(:plural_creature_target, {:target_spec, pred, count}) do
    validate_plural_creature_target(pred, count, nil)
  end

  defp validate_subject_for_domain(
         :plural_creature_target,
         {:target_spec, pred, count, constraint}
       ) do
    validate_plural_creature_target(pred, count, constraint)
  end

  defp validate_subject_for_domain(domain, {:target_spec, pred})
       when domain in [:spell, :any, :stack_object] do
    Validator.validate_target_spec(%Preme.TargetSpec{id: :t1, filter: pred, count: 1})
  end

  defp validate_subject_for_domain(domain, pred)
       when domain in [:static_singular, :static_plural, :enchant, :attached_creature],
       do: Validator.validate_predicate(pred)

  defp validate_subject_for_domain(domain, expr),
    do: {:error, {:invalid_subject_for_domain, domain, expr}}

  # Subject-level anaphoric placeholders are resolved once bound into an ability;
  # substitute concrete sample IR predicates so standalone validation succeeds.
  defp substitute_attached_to_anaphoric({:attached_to_anaphoric, _}), do: {:attached_to_slot, :t1}

  defp substitute_attached_to_anaphoric({:controller_anaphoric, _}),
    do: {:controller, :triggering_player}

  defp substitute_attached_to_anaphoric({comb, preds})
       when comb in [:and, :or] and is_list(preds),
       do: {comb, Enum.map(preds, &substitute_attached_to_anaphoric/1)}

  defp substitute_attached_to_anaphoric({:not, inner}),
    do: {:not, substitute_attached_to_anaphoric(inner)}

  defp substitute_attached_to_anaphoric(other), do: other

  defp validate_plural_creature_target(pred, count, constraint) do
    plural_count? =
      case count do
        n when is_integer(n) and n > 1 -> true
        {:up_to, n} when is_integer(n) and n > 1 -> true
        _ -> false
      end

    with true <- plural_count? || {:error, {:non_plural_creature_target_count, count}},
         true <-
           creature_predicate?(pred) || {:error, {:non_creature_plural_target_filter, pred}} do
      Validator.validate_target_spec(%Preme.TargetSpec{
        id: :t1,
        filter: pred,
        count: count,
        constraint: constraint
      })
    end
  end

  defp creature_predicate?({:type, :creature}), do: true

  defp creature_predicate?({:and, preds}) when is_list(preds),
    do: Enum.any?(preds, &creature_predicate?/1)

  defp creature_predicate?(_), do: false

  # Build type-valid sample slot bindings; counter-kind slots used inside
  # `:modify_player_counters` must sample a player counter kind ("poison").
  defp sample_bindings(slots, ir \\ nil) do
    base =
      slots
      |> Enum.with_index()
      |> Map.new(fn {{name, type}, idx} -> {name, Slots.sample_value(type, idx)} end)

    ir
    |> collect_player_counter_slot_refs()
    |> Enum.reduce(base, fn name, acc -> Map.put(acc, name, "poison") end)
  end

  defp collect_player_counter_slot_refs({:modify_player_counters, _, _, {:slot_ref, name}, _}),
    do: [name]

  defp collect_player_counter_slot_refs(tuple) when is_tuple(tuple) do
    tuple |> Tuple.to_list() |> Enum.flat_map(&collect_player_counter_slot_refs/1)
  end

  defp collect_player_counter_slot_refs(list) when is_list(list) do
    Enum.flat_map(list, &collect_player_counter_slot_refs/1)
  end

  defp collect_player_counter_slot_refs(map) when is_map(map) do
    map |> Map.values() |> Enum.flat_map(&collect_player_counter_slot_refs/1)
  end

  defp collect_player_counter_slot_refs(_), do: []

  # --- Check 3: No Card Names ---

  # Single-word card names that also appear in lowercase inside some card's rules
  # text are derived from the corpus and matched case-sensitively so lowercase
  # rules verbs/nouns never cause false positives; all other card names and
  # shortened legend names are matched case-insensitively with non-alphanumeric
  # boundaries (including underscore-normalized template IDs).

  defp check_no_card_names(%Library{} = library, fdn) do
    {ci_names, cs_names} = collect_forbidden_card_names(fdn)
    ci_rx = compile_boundary_regex(ci_names, "i")
    cs_rx = compile_boundary_regex(cs_names, "")

    entries =
      subject_part_card_name_entries(SubjectGrammar.all_entries(library.subject_parts)) ++
        Enum.map(library.subjects, &{:subjects, &1.id, &1.pattern, &1.raw_ir}) ++
        Enum.map(library.prefixes, &{:prefixes, &1.id, &1.pattern, &1.raw_ir}) ++
        Enum.map(
          library.clauses,
          &{:clauses, &1.id, &1.pattern,
           [&1.raw_ir, Map.get(&1, :raw_targets, []), Map.get(&1, :raw_spell_targets)]}
        ) ++
        Enum.map(library.abilities, &{:abilities, &1.id, &1.pattern, &1.raw_ir}) ++
        Enum.map(library.keyword_list, &{:keywords, &1.text, &1.text, &1.atom})

    Enum.flat_map(entries, &check_entry_card_names(&1, ci_rx, cs_rx))
  end

  defp subject_part_card_name_entries(parts) when is_list(parts) do
    Enum.map(parts, fn part ->
      pats =
        [
          Map.get(part, :pattern),
          Map.get(part, :singular),
          Map.get(part, :plural)
          | Map.get(part, :alt_patterns, [])
        ]
        |> Enum.filter(&is_binary/1)
        |> Enum.join(" ")

      {:subject_parts, part.id, pats, Map.get(part, :raw_ir)}
    end)
  end

  defp check_entry_card_names({section, id, pat, raw_ir}, ci_rx, cs_rx) do
    [id, pat | collect_strings(raw_ir)]
    |> Enum.flat_map(fn s -> [s, normalize_for_card_name_check(s)] end)
    |> Enum.uniq()
    |> Enum.flat_map(&match_card_name_in_string(&1, section, id, ci_rx, cs_rx))
  end

  defp match_card_name_in_string(str, section, id, ci_rx, cs_rx) do
    hit =
      (ci_rx && match_first(ci_rx, str)) ||
        (cs_rx && match_first(cs_rx, str))

    if hit, do: [{:card_name_in_template, {section, id, hit, str}}], else: []
  end

  defp normalize_for_card_name_check(str) when is_binary(str) do
    str
    |> String.replace(~r/['’]/u, "")
    |> String.replace(~r/[-_]+/, " ")
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
  end

  defp compile_boundary_regex([], _opts), do: nil

  defp compile_boundary_regex(names, opts) do
    alt =
      names
      |> Enum.sort_by(&(-String.length(&1)))
      |> Enum.map_join("|", &Regex.escape/1)

    Regex.compile!("(?<![A-Za-z0-9])(?:" <> alt <> ")(?![A-Za-z0-9])", opts)
  end

  defp match_first(rx, str) do
    case Regex.run(rx, str) do
      [hit | _] -> hit
      nil -> nil
    end
  end

  defp collect_forbidden_card_names(fdn) do
    cards = Map.get(fdn, "cards", [])
    tokens = Map.get(fdn, "tokens", [])

    lowercase_rules_words = collect_lowercase_rules_words(cards ++ tokens)
    proper_tokens = Enum.filter(tokens, &proper_token?/1)

    all =
      (cards ++ proper_tokens)
      |> Enum.flat_map(&forbidden_names_for_record/1)
      |> Enum.uniq()

    Enum.split_with(all, fn name ->
      not (single_word?(name) and MapSet.member?(lowercase_rules_words, String.downcase(name)))
    end)
  end

  defp collect_lowercase_rules_words(records) do
    records
    |> Enum.flat_map(fn rec -> Map.get(rec, "lines") || [] end)
    |> Enum.flat_map(fn line ->
      Regex.scan(~r/(?<![A-Za-z0-9])[a-z]+(?![A-Za-z0-9])/, line)
      |> List.flatten()
    end)
    |> MapSet.new()
  end

  defp proper_token?(token) do
    name = Map.get(token, "name") || ""
    tl = Map.get(token, "type_line") || ""

    subtype_part =
      case String.split(tl, " — ", parts: 2) do
        [_, sub] -> String.trim(sub)
        _ -> nil
      end

    name != "" and name not in ["Treasure", "Food", "Copy"] and name != subtype_part
  end

  defp forbidden_names_for_record(rec) do
    name = Map.get(rec, "name") || ""
    tl = Map.get(rec, "type_line") || ""
    shorts = Normalizer.short_legend_names(name, String.contains?(tl, "Legendary"))

    [name | shorts]
    |> Enum.reject(&(is_nil(&1) or &1 == ""))
    |> Enum.flat_map(fn n -> [n, normalize_for_card_name_check(n)] end)
    |> Enum.reject(&(&1 == "" or MapSet.member?(@basic_land_types, &1)))
  end

  defp single_word?(name), do: Regex.match?(~r/^[A-Za-z]+$/, name)

  defp collect_strings(str) when is_binary(str), do: [str]
  defp collect_strings(list) when is_list(list), do: Enum.flat_map(list, &collect_strings/1)

  defp collect_strings(map) when is_map(map),
    do: Enum.flat_map(Map.values(map), &collect_strings/1)

  defp collect_strings(_), do: []

  # --- Check 5: Zero Ambiguity Across Foundations Corpus ---

  defp check_zero_ambiguity(%Library{} = library, fdn) do
    cards = Map.get(fdn, "cards", [])
    {tokens, emblems, _placeholders} = classify_fdn_tokens(Map.get(fdn, "tokens", []))
    extractors = Matcher.inner_body_extractors(library)

    all_records =
      Enum.map(cards, &{:card, &1}) ++
        Enum.map(tokens, &{:token, &1}) ++
        Enum.map(emblems, &{:emblem, &1})

    flat_map_in_chunks(all_records, &check_record_ambiguity(&1, library, extractors))
  end

  @doc """
  Runs `fun` over `records` like `Enum.flat_map/2`, processing independent
  40-record chunks concurrently via `Task.async_stream/3` while preserving
  record order.
  """
  @spec flat_map_in_chunks([record], (record -> [result])) :: [result]
        when record: term(), result: term()
  def flat_map_in_chunks(records, fun) when is_list(records) and is_function(fun, 1) do
    records
    |> Enum.chunk_every(40)
    |> Task.async_stream(&Enum.flat_map(&1, fun), ordered: true, timeout: :infinity)
    |> Enum.flat_map(fn {:ok, results} -> results end)
  end

  defp check_record_ambiguity({kind, rec}, library, extractors) do
    %{name: name, abilities: abilities, spell_card?: spell_card?} = Normalizer.record(rec)

    abilities
    |> Enum.flat_map(&check_ability_ambiguity(&1, library, kind, name, spell_card?, extractors))
  end

  defp check_ability_ambiguity(norm_ab, library, kind, name, spell_card?, extractors) do
    library
    |> Matcher.diagnose_ambiguities(norm_ab, spell_card?: spell_card?, extractors: extractors)
    |> Enum.map(&format_diagnosed_ambiguity(&1, kind, name, norm_ab))
  end

  defp format_diagnosed_ambiguity({:ambiguous_match, ids}, kind, name, norm_ab) do
    {:ambiguous_match, {kind, name, norm_ab.line, norm_ab.text, ids}}
  end

  defp format_diagnosed_ambiguity(
         {:ambiguous_inner_match, inner_text, detail},
         kind,
         name,
         norm_ab
       ) do
    {:ambiguous_inner_match, {kind, name, norm_ab.line, inner_text, detail}}
  end

  defp format_diagnosed_ambiguity({:ambiguous_subject, raw, ids}, kind, name, norm_ab) do
    {:ambiguous_subject, {kind, name, norm_ab.line, norm_ab.text, raw, ids}}
  end

  defp format_diagnosed_ambiguity(
         {:ambiguous_modal_bullet, idx, b_text, ids},
         kind,
         name,
         norm_ab
       ) do
    {:ambiguous_match, {kind, name, norm_ab.line, "bullet #{idx}: #{b_text}", ids}}
  end

  defp format_diagnosed_ambiguity(other, kind, name, norm_ab) do
    {:ambiguous_inner_match, {kind, name, norm_ab.line, norm_ab.text, other}}
  end

  # --- Pool-Wide Checks for Proposed Templates ---

  @doc """
  Checks proposed template entries against all card names and shortened legendary
  names derived dynamically from `pool_cards` (such as a full Vintage pool).

  `proposed_entries` is a map with optional keys `:subject_parts`, `:subjects`,
  `:prefixes`, `:clauses`, `:abilities`, and `:keywords`. Template placeholders
  and closed IR tags from `Preme.Templates.Loader` are excluded before matching,
  as are CR 305.6 basic land types, single-word names that appear as genuine
  rules words in other cards' text, and printed multi-word keywords in `:keywords`.

  Returns a list of `t:check_error/0` tuples (empty when clean).
  """
  @spec check_proposed_card_names(map(), [map()]) :: [check_error()]
  def check_proposed_card_names(proposed_entries, pool_cards)
      when is_map(proposed_entries) and is_list(pool_cards) do
    entries =
      subject_part_card_name_entries(Map.get(proposed_entries, :subject_parts, [])) ++
        Enum.map(
          Map.get(proposed_entries, :subjects, []),
          &{:subjects, &1.id, &1.pattern, &1.raw_ir}
        ) ++
        Enum.map(
          Map.get(proposed_entries, :prefixes, []),
          &{:prefixes, &1.id, &1.pattern, &1.raw_ir}
        ) ++
        Enum.map(
          Map.get(proposed_entries, :clauses, []),
          &{:clauses, &1.id, &1.pattern,
           [&1.raw_ir, Map.get(&1, :raw_targets, []), Map.get(&1, :raw_spell_targets)]}
        ) ++
        Enum.map(
          Map.get(proposed_entries, :abilities, []),
          &{:abilities, &1.id, &1.pattern, &1.raw_ir}
        ) ++
        Enum.map(
          Map.get(proposed_entries, :keywords, []),
          &{:keywords, &1.text, &1.text, &1.atom}
        )

    if entries == [] do
      []
    else
      index = build_pool_forbidden_name_index(pool_cards)
      closed_ir_tags = loader_closed_ir_tags()

      Enum.flat_map(entries, fn entry ->
        check_entry_against_name_index(entry, index, closed_ir_tags)
        |> Enum.reject(&printed_keyword_collision?(&1, entry, pool_cards))
      end)
    end
  end

  # A whole keyword may itself be a card title. Require both the closed
  # spelling and a different card that actually prints the keyword alone
  # on a line (possibly with reminder text). Never exempt a clause or ID.
  defp printed_keyword_collision?(
         {:card_name_in_template, {:keywords, text, text, text}},
         {:keywords, text, text, atom},
         cards
       )
       when is_atom(atom) and not is_nil(atom) do
    String.contains?(text, " ") and Slots.manifest_tables().keyword_text[text] == atom and
      Enum.any?(cards, &prints_keyword?(&1, text))
  end

  defp printed_keyword_collision?(_, _, _), do: false

  defp prints_keyword?(card, text) do
    String.downcase(card["name"] || "") != text and
      Enum.any?(Map.get(card, "keywords", []), &(String.downcase(&1) == text)) and
      Enum.any?(String.split(card["oracle_text"] || "", "\n"), fn line ->
        line |> String.split(" (", parts: 2) |> hd() |> String.downcase() == text
      end)
  end

  @doc """
  Runs exhaustive `Preme.Templates.Matcher.diagnose_ambiguities/3` across a
  deduplicated list of `{spell_card?, %NormalizedAbility{}, card_name}` tuples
  (both matched and unmatched), detecting top-level shadowing, slot-level
  ambiguity (`:ambiguous_subject`, etc.), modal-bullet ambiguity, and nested
  inner quoted/reflexive/delayed body ambiguity.

  ## Options

    * `:concurrency` — maximum parallel worker chunks. Defaults to
      `System.schedulers_online/0`.
  """
  @spec check_pool_ambiguity(
          Library.t(),
          [{boolean(), Normalizer.NormalizedAbility.t(), String.t()}],
          keyword()
        ) :: [check_error()]
  def check_pool_ambiguity(%Library{} = library, unique_abilities, opts \\ [])
      when is_list(unique_abilities) do
    concurrency = Keyword.get(opts, :concurrency, System.schedulers_online())
    extractors = Matcher.inner_body_extractors(library)

    unique_abilities
    |> Enum.chunk_every(200)
    |> Task.async_stream(
      fn chunk ->
        Enum.flat_map(chunk, fn {spell_card?, norm_ab, card_name} ->
          check_ability_ambiguity(norm_ab, library, :card, card_name, spell_card?, extractors)
        end)
      end,
      max_concurrency: concurrency,
      ordered: true,
      timeout: :infinity
    )
    |> Enum.flat_map(fn {:ok, errs} -> errs end)
  end

  @doc """
  Scans unique pool abilities for any phrase matched by a proposed `subjects.yaml`
  entry that becomes ambiguous within its domain in `library`, catching subject
  overlaps even inside unmatched abilities where no clause matches yet.

  ## Options

    * `:concurrency` — maximum parallel worker chunks. Defaults to
      `System.schedulers_online/0`.
  """
  @spec check_pool_subject_ambiguity(
          Library.t(),
          [map()],
          [{boolean(), Normalizer.NormalizedAbility.t(), String.t()}],
          keyword()
        ) :: [check_error()]
  def check_pool_subject_ambiguity(%Library{}, [], _unique_abilities, _opts), do: []

  def check_pool_subject_ambiguity(
        %Library{} = library,
        proposed_subjects,
        unique_abilities,
        opts
      )
      when is_list(proposed_subjects) and is_list(unique_abilities) do
    concurrency = Keyword.get(opts, :concurrency, System.schedulers_online())

    slot_ctx = %{
      subjects: library.subjects_by_domain,
      keywords: library.keywords,
      library: library
    }

    scanners =
      Enum.flat_map(proposed_subjects, fn entry ->
        rx = Slots.subject_scan_regex(entry, slot_ctx)

        Enum.map(subject_check_domains(entry), fn domain ->
          {domain, rx, Map.get(library.subjects_by_domain, domain, [])}
        end)
      end)

    unique_abilities
    |> Enum.chunk_every(200)
    |> Task.async_stream(
      fn chunk ->
        Enum.flat_map(chunk, fn {_spell_card?, norm_ab, card_name} ->
          scan_ability_for_subject_ambiguity(norm_ab, card_name, scanners, slot_ctx)
        end)
      end,
      max_concurrency: concurrency,
      ordered: true,
      timeout: :infinity
    )
    |> Enum.flat_map(fn {:ok, errs} -> errs end)
    |> Enum.uniq()
  end

  defp scan_ability_for_subject_ambiguity(norm_ab, card_name, scanners, slot_ctx) do
    Enum.flat_map(scanners, &scan_one_subject_scanner(&1, norm_ab, card_name, slot_ctx))
  end

  defp scan_one_subject_scanner({domain, rx, domain_entries}, norm_ab, card_name, slot_ctx) do
    Regex.scan(rx, norm_ab.text)
    |> Enum.flat_map(fn [_full, phrase | _] ->
      check_scanned_subject_phrase(domain, phrase, domain_entries, slot_ctx, norm_ab, card_name)
    end)
  end

  defp check_scanned_subject_phrase(domain, phrase, domain_entries, slot_ctx, norm_ab, card_name) do
    case Slots.check_subject_phrase_for_domain(domain, phrase, domain_entries, slot_ctx) do
      {:error, {:ambiguous_subject, raw, ids}} ->
        [{:ambiguous_subject, {:card, card_name, norm_ab.line, norm_ab.text, raw, ids}}]

      _ ->
        []
    end
  end

  @doc """
  Convenience wrapper over `check_pool_ambiguity/3` for deduplicated
  `{%NormalizedAbility{}, card_name}` pairs, running ambiguity diagnosis
  (including library-derived inner-body extractors) with `spell_card?: false`.
  """
  @spec check_pool_inner_ambiguity(
          Library.t(),
          [{Normalizer.NormalizedAbility.t(), String.t()}],
          keyword()
        ) :: [check_error()]
  def check_pool_inner_ambiguity(%Library{} = library, unique_abilities, opts \\ [])
      when is_list(unique_abilities) do
    wrapped =
      Enum.map(unique_abilities, fn {norm_ab, card_name} -> {false, norm_ab, card_name} end)

    check_pool_ambiguity(library, wrapped, opts)
  end

  defp build_pool_forbidden_name_index(pool_cards) do
    {lower_rules, cap_rules, full_names, short_names} =
      Enum.reduce(
        pool_cards,
        {MapSet.new(), MapSet.new(), [], []},
        &accumulate_pool_name_data/2
      )

    pattern_index = index_name_list(full_names ++ short_names, lower_rules, cap_rules)

    id_names =
      full_names ++
        Enum.filter(short_names, fn short ->
          short |> normalize_for_card_name_check() |> tokenize_words() |> length() >= 2
        end)

    id_index = index_name_list(id_names, lower_rules, cap_rules)

    # A printed multiword keyword may start with a one-word legendary
    # shorthand. Keep checking full names and multiword shorthands.
    keywords =
      pool_cards
      |> Enum.flat_map(&Map.get(&1, "keywords", []))
      |> Enum.filter(&String.contains?(&1, " "))
      |> MapSet.new(&String.downcase/1)

    %{pattern: pattern_index, id: id_index, keywords: keywords}
  end

  defp index_name_list(names, lower_rules, cap_rules) do
    {ci_set, cs_set, max_len} =
      Enum.reduce(names, {MapSet.new(), MapSet.new(), 1}, fn raw_name, acc ->
        index_one_card_name(raw_name, acc, lower_rules, cap_rules)
      end)

    %{ci: ci_set, cs: cs_set, max_len: max_len}
  end

  defp index_one_card_name(raw_name, {ci, cs, mx}, lower_rules, cap_rules) do
    norm = normalize_for_card_name_check(raw_name)
    tokens = tokenize_words(norm)
    token_count = length(tokens)

    cond do
      token_count == 0 or MapSet.member?(@basic_land_types, norm) ->
        {ci, cs, mx}

      token_count == 1 ->
        index_single_word_name(hd(tokens), {ci, cs, mx}, lower_rules, cap_rules)

      true ->
        phrase_ci = Enum.map_join(tokens, " ", &String.downcase/1)
        {MapSet.put(ci, phrase_ci), cs, max(mx, min(token_count, 10))}
    end
  end

  defp index_single_word_name(word, {ci, cs, mx}, lower_rules, cap_rules) do
    down = String.downcase(word)
    in_lower? = MapSet.member?(lower_rules, down)
    in_cap? = MapSet.member?(cap_rules, word)

    cond do
      in_lower? and (in_cap? or word == down) -> {ci, cs, mx}
      in_lower? -> {ci, MapSet.put(cs, word), max(mx, 1)}
      true -> {MapSet.put(ci, down), cs, max(mx, 1)}
    end
  end

  defp accumulate_pool_name_data(raw, {lower_acc, cap_acc, full_acc, short_acc}) do
    faces =
      case Map.get(raw, "card_faces") do
        [_ | _] = list -> list
        _ -> [raw]
      end

    {next_lower, next_cap, face_full, face_short} =
      Enum.reduce(faces, {lower_acc, cap_acc, [], []}, &accumulate_face_name_data(&1, raw, &2))

    top_name = Map.get(raw, "name") || ""
    all_full = if top_name != "", do: [top_name | face_full], else: face_full
    {next_lower, next_cap, all_full ++ full_acc, face_short ++ short_acc}
  end

  defp accumulate_face_name_data(face, raw, {la, ca, full_acc, short_acc}) do
    name = Map.get(face, "name") || Map.get(raw, "name") || ""
    tl = Map.get(face, "type_line") || Map.get(raw, "type_line") || ""
    oracle_text = Map.get(face, "oracle_text") || ""
    legendary? = String.contains?(tl, "Legendary")
    shorts = Normalizer.short_legend_names(name, legendary?)

    # Strip self-references before collecting rules words so a card's own
    # name never whitelists itself as a rules word.
    norm_text =
      oracle_text
      |> Normalizer.normalize(%{
        name: name,
        supertypes: if(legendary?, do: [:legendary], else: []),
        type_line: tl
      })
      |> Enum.map_join("\n", & &1.text)

    la2 = add_regex_words(~r/(?<![\p{L}\p{N}])\p{Ll}+(?![\p{L}\p{N}])/u, norm_text, la)
    ca2 = add_regex_words(~r/(?<![\p{L}\p{N}])\p{Lu}\p{Ll}+(?![\p{L}\p{N}])/u, norm_text, ca)
    added_full = if name == "", do: [], else: [name]
    added_short = Enum.reject(shorts, &(is_nil(&1) or &1 == ""))
    {la2, ca2, added_full ++ full_acc, added_short ++ short_acc}
  end

  defp add_regex_words(rx, text, set) do
    rx
    |> Regex.scan(text)
    |> Enum.reduce(set, fn [w], acc -> MapSet.put(acc, w) end)
  end

  defp check_entry_against_name_index(
         {section, id, pat, raw_ir},
         %{pattern: pat_index, id: id_index, keywords: keywords},
         closed_ir_tags
       ) do
    id_hits =
      [id, normalize_for_card_name_check(id)]
      |> Enum.uniq()
      |> Enum.flat_map(&match_name_index_in_string(&1, section, id, id_index))

    ir_strings =
      raw_ir
      |> collect_strings()
      |> Enum.reject(&closed_ir_string?(&1, closed_ir_tags))

    pattern_index =
      if section == :keywords and MapSet.member?(keywords, pat), do: id_index, else: pat_index

    pat_ir_hits =
      [pat | ir_strings]
      |> Enum.map(&strip_template_placeholders/1)
      |> Enum.flat_map(fn s -> [s, normalize_for_card_name_check(s)] end)
      |> Enum.uniq()
      |> Enum.flat_map(&match_name_index_in_string(&1, section, id, pattern_index))

    Enum.uniq(id_hits ++ pat_ir_hits)
  end

  defp strip_template_placeholders(str) when is_binary(str) do
    str
    |> String.replace(~r/\{[a-z][a-z0-9_]*:[a-z][a-z0-9_]*\}/, " ")
    |> String.replace(~r/\{(?:SELF|GRANTOR)\}/, " ")
    |> String.replace(~r/\$[a-z][a-z0-9_]*/, " ")
  end

  defp closed_ir_string?(str, closed_ir_tags) do
    String.starts_with?(str, "$") or MapSet.member?(closed_ir_tags, str)
  end

  # Collect closed IR tag strings from Loader's manifest tables and recorded
  # clauses so engine IR vocabulary is never flagged as a card-name hit.
  defp loader_closed_ir_tags do
    table_strings =
      Loader.manifest_tables()
      |> Map.values()
      |> Enum.flat_map(&extract_table_strings/1)

    clause_strings =
      Loader.__manifest_clauses__()
      |> Map.values()
      |> List.flatten()
      |> Enum.flat_map(&extract_clause_string_literals/1)

    MapSet.new(table_strings ++ clause_strings)
  end

  defp extract_table_strings(%MapSet{} = set), do: Enum.filter(set, &is_binary/1)

  defp extract_table_strings(map) when is_map(map) do
    Enum.filter(Map.keys(map), &is_binary/1)
  end

  defp extract_table_strings(list) when is_list(list), do: Enum.filter(list, &is_binary/1)
  defp extract_table_strings(_), do: []

  defp extract_clause_string_literals(clause) do
    raw =
      List.wrap(clause.head) ++
        List.wrap(clause.guards) ++
        List.flatten(clause.allowed_keys) ++
        List.wrap(clause.body_patterns) ++
        List.wrap(clause.opt_reads)

    Enum.flat_map(raw, &scan_clause_literal_strings/1)
  end

  defp scan_clause_literal_strings(str) do
    found =
      Regex.scan(~r/"([a-z0-9_?!-]+)"/, str)
      |> Enum.map(&Enum.at(&1, 1))

    if Regex.match?(~r/\A[a-z0-9_?!-]+\z/, str), do: [str | found], else: found
  end

  defp match_name_index_in_string(str, section, id, %{ci: ci, cs: cs, max_len: max_len}) do
    tokens = tokenize_words(str)
    count = length(tokens)

    if count == 0 do
      []
    else
      find_first_name_hit(tokens, count, min(count, max_len), ci, cs)
      |> case do
        nil -> []
        hit -> [{:card_name_in_template, {section, id, hit, str}}]
      end
    end
  end

  defp find_first_name_hit(tokens, count, max_n, ci, cs) do
    tuple = List.to_tuple(tokens)

    Enum.find_value(0..(count - 1), fn start_idx ->
      upper = min(max_n, count - start_idx)

      Enum.find_value(upper..1//-1, fn len ->
        check_ngram_hit(tuple, start_idx, len, ci, cs)
      end)
    end)
  end

  defp check_ngram_hit(tuple, start_idx, 1, ci, cs) do
    word = elem(tuple, start_idx)
    down = String.downcase(word)

    cond do
      MapSet.member?(ci, down) -> word
      MapSet.member?(cs, word) -> word
      true -> nil
    end
  end

  defp check_ngram_hit(tuple, start_idx, len, ci, _cs) do
    phrase =
      Enum.map_join(start_idx..(start_idx + len - 1), " ", &elem(tuple, &1))

    if MapSet.member?(ci, String.downcase(phrase)), do: phrase, else: nil
  end

  defp tokenize_words(str) when is_binary(str) do
    Regex.scan(~r/[\p{L}\p{N}]+/u, str)
    |> List.flatten()
  end
end
