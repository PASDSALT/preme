defmodule Preme.Templates.Manifest do
  @moduledoc """
  Code-generated manifest of everything the PREME template compiler accepts.

  Reads exclusively from the `manifest_tables/0` accessors and compile-time
  `ClauseRecorder` AST snapshots (`__manifest_clauses__/0`) of `Loader`,
  `Slots`, `Matcher`, `Normalizer`, `AbilityWords`, `SubjectGrammar`, and
  `SubjectGrammar.Parser`, together with `CreatureTypes` and `Subtypes`. Because
  the manifest is derived directly from live code and tables, it cannot drift
  from the implementation.

  `check_snapshot/1` compares the live manifest against the committed JSON
  ratchet (`baselines/compiler_manifest.json`) so changes to accepted slots,
  subjects, predicates, IR terms, or normalization rules are caught explicitly.
  """

  alias Preme.Subtypes
  alias Preme.Templates.AbilityWords
  alias Preme.Templates.AmountGrammar
  alias Preme.Templates.ConditionGrammar
  alias Preme.Templates.CreatureTypes
  alias Preme.Templates.Loader
  alias Preme.Templates.Matcher
  alias Preme.Templates.Normalizer
  alias Preme.Templates.NounPositions
  alias Preme.Templates.SentenceModifiers
  alias Preme.Templates.Slots
  alias Preme.Templates.SubjectGrammar
  alias Preme.Templates.SubjectGrammar.Parser, as: SubjectGrammarParser

  @default_snapshot_path "baselines/compiler_manifest.json"

  # Loader clause keys placed into dedicated manifest sections; any remaining
  # recorded Loader functions are emitted automatically under `"helper_decoders"`.
  @categorized_loader_clauses MapSet.new([
                                "decode_subject_ir/1",
                                "decode_subject_entry_ir/2",
                                "decode_target_count_ir/1",
                                "decode_predicate_ir/1",
                                "decode_op_ir/1",
                                "decode_value_ir/1",
                                "decode_cond_ir/1",
                                "decode_modification_ir/1",
                                "decode_ability_ir/1",
                                "decode_ability_targets/1",
                                "decode_replacement_pattern/1",
                                "decode_replacement_modification/1",
                                "decode_replacement_transform/1",
                                "decode_move_zone_opt/1",
                                "decode_search_opts/1",
                                "decode_look_pick_opts/1",
                                "do_decode_choose_and_move_opts/1",
                                "decode_add_mana_opts/1",
                                "decode_trigger_event/1",
                                "decode_trigger_filter/1",
                                "decode_cost_elem_ir/1",
                                "decode_manifest/1",
                                "decode_keywords/1",
                                "decode_subject_entry/3",
                                "decode_prefixes/2",
                                "decode_clauses/2",
                                "decode_abilities/2",
                                "decode_envelope/1"
                              ])

  @doc "Default path of the committed compiler manifest ratchet snapshot."
  @spec default_snapshot_path(Path.t()) :: Path.t()
  def default_snapshot_path(root \\ File.cwd!()), do: Path.join(root, @default_snapshot_path)

  @doc """
  Builds the complete, deterministic compiler manifest map directly from
  `Loader`, `Slots`, `Matcher`, `Normalizer`, `AbilityWords`, `SubjectGrammar`,
  `SubjectGrammar.Parser`, `CreatureTypes`, and `Subtypes`.

  The returned map is schema version `1` with top-level sections `"slots"`,
  `"subjects"`, `"subject_grammar"`, `"predicates"`, `"ir_terms"`,
  `"durations"`, `"trigger_events"`, `"counter_kinds"`, `"cost_elements"`,
  `"prefixes_and_clauses"`, and `"normalization"`.
  """
  @spec build() :: map()
  def build do
    lt = Loader.manifest_tables()
    lc = Loader.__manifest_clauses__()
    st = Slots.manifest_tables()
    sc = Slots.__manifest_clauses__()
    mt = Matcher.manifest_tables()
    mc = Matcher.__manifest_clauses__()
    nt = Normalizer.manifest_tables()
    nc = Normalizer.__manifest_clauses__()
    at = AbilityWords.manifest_tables()
    ac = AbilityWords.__manifest_clauses__()
    sgt = SubjectGrammar.manifest_tables()
    sgc = SubjectGrammar.__manifest_clauses__()
    sgpc = SubjectGrammarParser.__manifest_clauses__()
    cgt = ConditionGrammar.manifest_tables()
    cgc = ConditionGrammar.__manifest_clauses__()
    agt = AmountGrammar.manifest_tables()
    agc = AmountGrammar.__manifest_clauses__()
    npt = NounPositions.manifest_tables()
    npc = NounPositions.__manifest_clauses__()
    smt = SentenceModifiers.manifest_tables()
    smc = SentenceModifiers.__manifest_clauses__()

    %{
      "schema_version" => 1,
      "slots" => build_slots_section(st, sc),
      "subjects" => build_subjects_section(lt, lc, mt),
      "subject_grammar" => build_subject_grammar_section(sgt, sgc, sgpc),
      "condition_grammar" => build_condition_grammar_section(cgt, cgc),
      "amount_grammar" => build_amount_grammar_section(agt, agc),
      "noun_positions" => build_noun_positions_section(npt, npc),
      "sentence_modifiers" => build_sentence_modifiers_section(smt, smc),
      "predicates" => build_predicates_section(lt, lc),
      "ir_terms" => build_ir_terms_section(lt, lc),
      "durations" => build_durations_section(lt, st),
      "trigger_events" => build_trigger_events_section(lt, lc),
      "counter_kinds" => build_counter_kinds_section(lt, st),
      "cost_elements" => build_cost_elements_section(lc, st, sc),
      "prefixes_and_clauses" => build_prefixes_and_clauses_section(lt, lc, mt, mc),
      "normalization" => build_normalization_section(nt, nc, at, ac)
    }
  end

  @doc """
  Encodes `manifest` (or any JSON-compatible term) as canonical pretty-printed
  JSON with deterministically sorted object keys.
  """
  @spec to_json(term()) :: String.t()
  def to_json(term) do
    encode_canonical(term, 0) <> "\n"
  end

  @doc "Formats `manifest` as human-readable text."
  @spec to_text(map()) :: String.t()
  def to_text(manifest) when is_map(manifest) do
    slots = manifest["slots"]
    subjects = manifest["subjects"]
    preds = manifest["predicates"]
    ir = manifest["ir_terms"]
    durs = manifest["durations"]
    trigs = manifest["trigger_events"]
    counters = manifest["counter_kinds"]
    costs = manifest["cost_elements"]
    pc = manifest["prefixes_and_clauses"]
    norm = manifest["normalization"]
    sg = Map.get(manifest, "subject_grammar", %{})
    cg = Map.get(manifest, "condition_grammar", %{})
    ag = Map.get(manifest, "amount_grammar", %{})
    np = Map.get(manifest, "noun_positions", %{})
    sm = Map.get(manifest, "sentence_modifiers", %{})

    sections = [
      "# PREME Template Compiler Manifest (schema #{manifest["schema_version"]})",
      "",
      "## 1. Slot Types (#{length(slots["slot_types"])})",
      "Literal braces accepted in patterns: #{slots["literal_braces_regex"]}",
      "Canonical mana_cost regex: #{slots["canonical_mana_cost_regex"]}",
      "Canonical mana_cost_x regex: #{slots["canonical_mana_cost_x_regex"]}",
      "CreatureTypes count: #{slots["creature_types_count"]}, Permanent subtypes count: #{slots["permanent_subtypes_count"]}",
      format_slot_entries(slots["by_type"]),
      "",
      "## 2. Subjects",
      "Domains (#{map_size(subjects["domains"])}): #{join_keys(subjects["domains"])}",
      "Predicate domains: #{Enum.join(subjects["predicate_domains"], ", ")}",
      "Allowed slot types inside subject patterns: #{Enum.join(subjects["allowed_subject_slot_types"], ", ")}",
      "Subject atoms: #{join_keys(subjects["subject_atoms"])}",
      "Subject IR forms (#{length(subjects["subject_forms"])}):",
      format_clause_list(subjects["subject_forms"]),
      "Subject entry IR forms (#{length(subjects["subject_entry_forms"])}):",
      format_clause_list(subjects["subject_entry_forms"]),
      "Target count forms (#{length(subjects["target_count_forms"])}):",
      format_clause_list(subjects["target_count_forms"]),
      "Target slot IDs: #{Enum.join(subjects["slot_ids"], ", ")}",
      "Target constraints: #{join_keys(subjects["target_constraints"])}",
      "",
      "## 3. Predicates",
      "Predicate atoms (#{map_size(preds["predicate_atoms"])}): #{join_keys(preds["predicate_atoms"])}",
      "Predicate IR forms (#{length(preds["predicate_forms"])}):",
      format_clause_list(preds["predicate_forms"]),
      "Card types: #{join_keys(preds["card_types"])}",
      "Supertypes: #{join_keys(preds["supertypes"])}",
      "Card colors: #{join_keys(preds["card_colors"])}",
      "Comparison ops: #{join_keys(preds["cmp_ops"])}",
      "Controller rels: #{join_keys(preds["controller_rels"])}",
      "Owner rels: #{join_keys(preds["owner_rels"])}",
      "",
      "## 4. IR Terms",
      "Effect Ops (#{length(ir["ops"])}):",
      format_clause_list(ir["ops"]),
      "Value Expressions (#{length(ir["values"])}):",
      format_clause_list(ir["values"]),
      "Condition Expressions (#{length(ir["conditions"])}):",
      format_clause_list(ir["conditions"]),
      "Modifications (#{length(ir["modifications"])}):",
      format_clause_list(ir["modifications"]),
      "Rule modification atoms: #{join_keys(ir["rule_mod_atoms"])}",
      "Ability IR shapes (#{length(ir["abilities"])}):",
      format_clause_list(ir["abilities"]),
      "Replacement patterns (#{length(ir["replacement_patterns"])}):",
      format_clause_list(ir["replacement_patterns"]),
      "Replacement modifications (#{length(ir["replacement_modifications"])}):",
      format_clause_list(ir["replacement_modifications"]),
      "Replacement transforms (#{length(ir["replacement_transforms"])}):",
      format_clause_list(ir["replacement_transforms"]),
      "Let vars: #{join_keys(ir["let_vars"])}",
      "Zones: #{join_keys(ir["zones"])}",
      "Zone destinations: #{join_keys(ir["zone_dests"])}",
      "Search destinations: #{join_keys(ir["search_dests"])}",
      "Predefined tokens: #{join_keys(ir["predefined_tokens"])}",
      "Keywords: #{join_keys(ir["keywords"])}",
      "Helper decoders (#{map_size(ir["helper_decoders"])}): #{join_keys(ir["helper_decoders"])}",
      "",
      "## 5. Durations",
      "Loader duration atoms: #{join_keys(durs["loader"])}",
      "Slots duration phrases: #{join_keys(durs["slots_duration"])}",
      "Slots sentence_duration phrases: #{join_keys(durs["slots_sentence_duration"])}",
      "",
      "## 6. Trigger Events",
      "Loader trigger event atoms (#{map_size(trigs["loader_atoms"])}): #{join_keys(trigs["loader_atoms"])}",
      "Loader trigger event forms:",
      format_clause_list(trigs["loader_forms"]),
      "Step atoms: #{join_keys(trigs["step_atoms"])}",
      "Trigger filters: #{join_keys(trigs["trigger_filters"])}",
      "Caster atoms: #{join_keys(trigs["caster_atoms"])}",
      "During atoms: #{join_keys(trigs["during_atoms"])}",
      "",
      "## 7. Counter Kinds",
      "Loader (#{length(counters["loader"])}): #{Enum.join(counters["loader"], ", ")}",
      "Slots (#{length(counters["slots"])}): #{Enum.join(counters["slots"], ", ")}",
      "",
      "## 8. Cost Elements",
      "Loader cost_elem_ir forms (#{length(costs["loader_forms"])}):",
      format_clause_list(costs["loader_forms"]),
      "Slots parse_cost_element forms (#{length(costs["slots_cost_element_forms"])}):",
      format_clause_list(costs["slots_cost_element_forms"]),
      "Slots parse_ward_cost_element forms (#{length(costs["slots_ward_cost_element_forms"])}):",
      format_clause_list(costs["slots_ward_cost_element_forms"]),
      "",
      "## 9. Prefixes, Clauses & Matcher Shapes",
      "Prefix envelope forms (#{length(pc["prefix_envelopes"])}):",
      format_clause_list(pc["prefix_envelopes"]),
      "Clause continuation modes: #{join_keys(pc["continuation_modes"])}",
      "No-dot blocked IR tags: #{Enum.join(pc["no_dot_blocked_tags"], ", ")}",
      "Matcher hexproof_from qualities: #{join_keys(pc["matcher_hexproof_from_qualities"])}",
      "Matcher composition & wrapper rules:",
      format_matcher_clauses(pc["matcher_clauses"]),
      "",
      "## 10. Normalization & Ability Words",
      "Self-reference nouns (#{length(norm["self_ref_nouns"])}): #{Enum.join(norm["self_ref_nouns"], ", ")}",
      "Ability words (#{length(norm["ability_words"])}): #{Enum.join(norm["ability_words"], ", ")}",
      "",
      "## 11. Subject Grammar",
      "Sections: #{Enum.join(Map.get(sg, "sections", []), ", ")}",
      "Header modes: #{join_keys(Map.get(sg, "header_modes", %{}))}",
      "Pre-modifier scope classes: #{join_keys(Map.get(sg, "premod_scope_classes", %{}))}",
      "Head kinds: #{join_keys(Map.get(sg, "head_kinds", %{}))}",
      "Qualifier scope rules: #{join_keys(Map.get(sg, "qualifier_scope_rules", %{}))}",
      "Domain contracts (#{map_size(Map.get(sg, "domain_contracts", %{}))}): #{join_keys(Map.get(sg, "domain_contracts", %{}))}",
      "",
      "## 12. Condition Grammar",
      "Positions (#{length(Map.get(cg, "positions", []))}): #{Enum.join(Map.get(cg, "positions", []), ", ")}",
      "Literal rules (#{map_size(Map.get(cg, "literal_rules", %{}))}): #{join_keys(Map.get(cg, "literal_rules", %{}))}",
      "Parameterized rules (#{length(Map.get(cg, "parameterized_rule_ids", []))}): #{Enum.join(Map.get(cg, "parameterized_rule_ids", []), ", ")}",
      "",
      "## 13. Amount Grammar",
      "Positions (#{length(Map.get(ag, "positions", []))}): #{Enum.join(Map.get(ag, "positions", []), ", ")}",
      "Canonical rules (#{length(Map.get(ag, "canonical_rule_ids", []))}): #{Enum.join(Map.get(ag, "canonical_rule_ids", []), ", ")}",
      "",
      "## 14. Noun Positions",
      "Positions (#{length(Map.get(np, "positions", []))}): #{Enum.join(Map.get(np, "positions", []), ", ")}",
      "Modifier-noun specs (#{map_size(Map.get(np, "modifier_noun_specs", %{}))}): #{join_keys(Map.get(np, "modifier_noun_specs", %{}))}",
      "",
      "## 15. Sentence Modifiers",
      "Modifiers (#{length(Map.get(sm, "modifiers", []))}): #{Enum.join(Map.get(sm, "modifiers", []), ", ")}",
      "Prefix decorations (#{map_size(Map.get(sm, "prefix_decorations", %{}))}): #{join_keys(Map.get(sm, "prefix_decorations", %{}))}",
      "Suffix decorations (#{map_size(Map.get(sm, "suffix_decorations", %{}))}): #{join_keys(Map.get(sm, "suffix_decorations", %{}))}"
    ]

    Enum.join(sections, "\n")
  end

  @doc """
  Compares the live manifest from `build/0` against the committed JSON snapshot
  at `snapshot_path`.

  Returns `:ok` on byte-identical canonical JSON,
  `{:error, {:manifest_drift, diff}}` with dot-separated changed/added/removed
  paths on drift, or `{:error, {:snapshot_read_error, path, reason}}` on I/O
  failure.
  """
  @spec check_snapshot(Path.t()) :: :ok | {:error, term()}
  def check_snapshot(snapshot_path \\ default_snapshot_path()) do
    current_json = build() |> to_json()

    case File.read(snapshot_path) do
      {:ok, saved_json} ->
        if current_json == saved_json do
          :ok
        else
          saved = JSON.decode!(saved_json)
          current = JSON.decode!(current_json)
          {:error, {:manifest_drift, diff_maps(saved, current, [])}}
        end

      {:error, reason} ->
        {:error, {:snapshot_read_error, snapshot_path, reason}}
    end
  end

  # --- Section Builders ---

  defp build_slots_section(st, sc) do
    slot_type_strs = Enum.map(st.slot_types, &Atom.to_string/1)
    slot_head_set = MapSet.new(slot_type_strs, &(":" <> &1))

    table_map = %{
      "damage_source" => stringify_map(st.damage_source),
      "damage_recipient" => stringify_map(st.damage_recipient),
      "damage_kind" => stringify_map(st.damage_kind),
      "prevention_subject" => stringify_map(st.prevention_subject),
      "choice_kind" => stringify_map(st.choice_kind),
      "cast_player" => stringify_map(st.cast_player),
      "turn_timing" => stringify_map(st.turn_timing),
      "return_dest" => stringify_map(st.return_dest),
      "prevention_damage_source" => stringify_map(st.prevention_damage_source),
      "gy_card_types_scope" => stringify_map(st.gy_card_types_scope),
      "ability_source_filter" => stringify_map(st.ability_source_filter),
      "sacrifice_player" => stringify_map(st.sacrifice_player),
      "hand_cast_spell_filter" => stringify_map(st.hand_cast_spell_filter),
      "ordinal" => stringify_map(st.ordinal),
      "spell_filter" => stringify_map(st.spell_filter),
      "mana_symbol" => stringify_map(st.mana_symbol),
      "plural_number" => stringify_map(st.plural_number_words),
      "pos_number" => stringify_map(st.pos_number_words),
      "number" => stringify_map(st.number_words),
      "singular_one" => st.singular_one_words,
      "predefined_token" => stringify_map(st.predefined_token),
      "counter_kind" => st.counter_kinds,
      "duration" => stringify_map(st.duration),
      "sentence_duration" => stringify_map(st.sentence_duration),
      "unless_action" => stringify_map(st.unless_action),
      "unless_condition" => stringify_map(st.unless_condition),
      "keyword" => stringify_map(st.keyword_text),
      "keyword_list" => stringify_map(st.keyword_text),
      "landwalk_keyword" => stringify_map(st.landwalk_keyword),
      "step_name" => stringify_map(st.step_name),
      "basic_land_type" => st.basic_land_types,
      "card_filter" => stringify_map(st.card_filter),
      "hand_cycling_card_filter" => stringify_map(st.hand_cycling_card_filter),
      "gy_unearth_filter" => stringify_map(st.gy_unearth_filter),
      "gy_encore_filter" => stringify_map(st.gy_encore_filter),
      "cycling_type" => stringify_map(st.cycling_type_card_types),
      "protection_quality_list" => stringify_map(st.protection_quality),
      "permanent_trigger_filter" => stringify_map(st.permanent_trigger_filter),
      "sac_permanent_filter" => stringify_map(st.sac_permanent_filter),
      "copy_permanent_filter" => stringify_map(st.copy_permanent_filter),
      "dynamic_pt_mod" => stringify_map(st.dynamic_pt_mod),
      "hand_card_filter" => stringify_map(st.hand_card_filter),
      "look_reveal_card_filter" => stringify_map(st.look_reveal_card_filter),
      "color" => stringify_map(st.card_color),
      "mode_count" => stringify_map(st.mode_count),
      "dynamic_value" => stringify_map(st.dynamic_value),
      "for_each_value" => stringify_map(st.for_each_value),
      "player_keyword" => stringify_map(st.player_keyword)
    }

    case Map.keys(table_map) -- slot_type_strs do
      [] ->
        :ok

      unused ->
        raise "templates/manifest.ex has closed values for unknown slots: #{inspect(unused)}"
    end

    parse_value_clauses = Map.fetch!(sc, "parse_value/3")

    by_type =
      Map.new(slot_type_strs, fn slot_str ->
        matching_clauses =
          Enum.filter(parse_value_clauses, fn c ->
            List.first(c.head) == ":" <> slot_str
          end)

        entry = %{
          "closed_values" => Map.get(table_map, slot_str),
          "clauses" => normalize_clauses(matching_clauses)
        }

        {slot_str, entry}
      end)

    generic_parse_value =
      parse_value_clauses
      |> Enum.reject(fn c -> MapSet.member?(slot_head_set, List.first(c.head)) end)
      |> normalize_clauses()

    helper_parsers =
      sc
      |> Map.delete("parse_value/3")
      |> Map.new(fn {k, v} -> {k, normalize_clauses(v)} end)

    creature_types = Enum.sort(CreatureTypes.all())
    permanent_subtypes = Enum.sort(Subtypes.all_permanent_subtypes())
    spell_subtypes = Enum.sort(Subtypes.all_spell_subtypes())

    %{
      "slot_types" => slot_type_strs,
      "card_predicates" => stringify_map(st.card_predicates),
      "permanent_card_types" => Enum.map(st.permanent_card_types, &Atom.to_string/1),
      "choose_hand_card_nouns" => st.choose_hand_card_nouns,
      "discard_card_filter_types" => stringify_map(st.discard_card_filter_types),
      "discard_uncolored_only_phrases" => stringify_map(st.discard_uncolored_only_phrases),
      "discard_noncolor_phrases" => stringify_map(st.discard_noncolor_phrases),
      "literal_braces_regex" => st.literal_braces_regex,
      "canonical_mana_cost_regex" => st.canonical_mana_cost_regex,
      "canonical_mana_cost_x_regex" => st.canonical_mana_cost_x_regex,
      "creature_types_count" => length(creature_types),
      "creature_types" => creature_types,
      "permanent_subtypes_count" => length(permanent_subtypes),
      "permanent_subtypes" => permanent_subtypes,
      "spell_subtypes_count" => length(spell_subtypes),
      "spell_subtypes" => spell_subtypes,
      "permanent_nouns" => stringify_map(st.permanent_noun),
      "permanent_noun_compounds" => stringify_map(st.permanent_noun_compounds),
      "choose_own_permanent_nouns" => st.choose_own_permanent_nouns,
      "plural_permanent_nouns" => stringify_map(st.plural_perm_noun),
      "type_phrase_card_types" => stringify_map(st.type_phrase_card_types),
      "emblem_ability_kinds" => Enum.map(st.emblem_ability_kinds, &Atom.to_string/1),
      "grantable_ability_kinds" => Enum.map(st.grantable_ability_kinds, &Atom.to_string/1),
      "by_type" => by_type,
      "parse_value_generic" => generic_parse_value,
      "helper_parsers" => helper_parsers
    }
  end

  defp build_subjects_section(lt, lc, mt) do
    %{
      "domains" => stringify_map(lt.domain_atoms),
      "predicate_domains" => Enum.map(lt.predicate_domains, &Atom.to_string/1),
      "allowed_subject_slot_types" => Enum.map(lt.allowed_subject_slot_types, &Atom.to_string/1),
      "verb_forms" => stringify_map(lt.verb_form_atoms),
      "slot_ids" => Enum.map(mt.slot_ids, &Atom.to_string/1),
      "loader_slot_ids" => stringify_map(lt.slot_id_atoms),
      "target_constraints" => stringify_map(lt.target_constraint_atoms),
      "subject_atoms" => stringify_map(lt.subject_atoms),
      "subject_forms" => normalize_clauses(Map.fetch!(lc, "decode_subject_ir/1")),
      "subject_entry_forms" => normalize_clauses(Map.fetch!(lc, "decode_subject_entry_ir/2")),
      "target_count_forms" => normalize_clauses(Map.fetch!(lc, "decode_target_count_ir/1"))
    }
  end

  defp build_subject_grammar_section(sgt, sgc, sgpc) do
    %{
      "sections" => sgt.sections,
      "header_modes" => stringify_map(sgt.header_modes),
      "premod_scope_classes" => stringify_map(sgt.premod_scope_classes),
      "head_kinds" => stringify_map(sgt.head_kinds),
      "qualifier_scope_rules" => stringify_map(sgt.qualifier_scope_rules),
      "domain_contracts" =>
        Map.new(sgt.domain_contracts, fn {k, v} ->
          {Atom.to_string(k), stringify_contract(v)}
        end),
      "clauses" => Map.new(sgc, fn {k, v} -> {k, normalize_clauses(v)} end),
      "parser_clauses" => Map.new(sgpc, fn {k, v} -> {k, normalize_clauses(v)} end)
    }
  end

  defp build_condition_grammar_section(cgt, cgc) do
    %{
      "positions" => Enum.map(cgt.positions, &Atom.to_string/1),
      "position_contracts" =>
        Map.new(cgt.position_contracts, fn {k, v} ->
          {Atom.to_string(k), stringify_condition_contract(v)}
        end),
      "literal_rules" => stringify_map(cgt.literal_rules),
      "parameterized_rule_ids" => Enum.map(cgt.parameterized_rule_ids, &Atom.to_string/1),
      "rules_by_position" =>
        Map.new(cgt.rules_by_position, fn {pos, ids} ->
          {Atom.to_string(pos), Enum.map(ids, &Atom.to_string/1)}
        end),
      "singular_perm_types" => stringify_map(cgt.singular_perm_types),
      "plural_perm_nouns" => stringify_map(cgt.plural_perm_nouns),
      "card_colors" => stringify_map(cgt.card_colors),
      "unless_condition_literals" => stringify_map(cgt.unless_condition_literals),
      "clauses" => Map.new(cgc, fn {k, v} -> {k, normalize_clauses(v)} end)
    }
  end

  defp build_amount_grammar_section(agt, agc) do
    %{
      "positions" => Enum.map(agt.positions, &Atom.to_string/1),
      "position_contracts" =>
        Map.new(agt.position_contracts, fn {k, v} ->
          {Atom.to_string(k), stringify_amount_contract(v)}
        end),
      "canonical_rule_ids" => Enum.map(agt.canonical_rule_ids, &Atom.to_string/1),
      "rules_by_position" =>
        Map.new(agt.rules_by_position, fn {pos, ids} ->
          {Atom.to_string(pos), Enum.map(ids, &Atom.to_string/1)}
        end),
      "literal_surfaces_by_position" =>
        Map.new(agt.literal_surfaces_by_position, fn {pos, lits} ->
          {Atom.to_string(pos), stringify_map(lits)}
        end),
      "parameterized_rules_by_position" =>
        Map.new(agt.parameterized_rules_by_position, fn {pos, ids} ->
          {Atom.to_string(pos), Enum.map(ids, &Atom.to_string/1)}
        end),
      "permanent_nouns" => stringify_map(agt.permanent_nouns),
      "proper_name_fragment" => agt.proper_name_fragment,
      "dynamic_value_literals" => stringify_map(agt.dynamic_value_literals),
      "for_each_value_literals" => stringify_map(agt.for_each_value_literals),
      "clauses" => Map.new(agc, fn {k, v} -> {k, normalize_clauses(v)} end)
    }
  end

  defp build_noun_positions_section(npt, npc) do
    %{
      "positions" => Enum.map(npt.positions, &Atom.to_string/1),
      "modifier_noun_specs" =>
        Map.new(npt.modifier_noun_specs, fn {pos, spec} ->
          {Atom.to_string(pos), stringify_modifier_noun_spec(spec)}
        end),
      "rules_by_position" =>
        Map.new(npt.rules_by_position, fn {pos, ids} ->
          {Atom.to_string(pos), Enum.map(ids, &Atom.to_string/1)}
        end),
      "permanent_trigger_filter" => stringify_map(npt.permanent_trigger_filter),
      "copy_permanent_filter" => stringify_map(npt.copy_permanent_filter),
      "choose_own_permanent_nouns" => npt.choose_own_permanent_nouns,
      "choose_hand_card_nouns" => npt.choose_hand_card_nouns,
      "clauses" => Map.new(npc, fn {k, v} -> {k, normalize_clauses(v)} end)
    }
  end

  defp build_sentence_modifiers_section(smt, smc) do
    %{
      "modifiers" => Enum.map(smt.modifiers, &Atom.to_string/1),
      "modifier_specs" =>
        Map.new(smt.modifier_specs, fn {kind, spec} ->
          {Atom.to_string(kind), stringify_sentence_modifier_spec(spec)}
        end),
      "prefix_decorations" => stringify_map(smt.prefix_decorations),
      "suffix_decorations" => stringify_map(smt.suffix_decorations),
      "clauses" => Map.new(smc, fn {k, v} -> {k, normalize_clauses(v)} end)
    }
  end

  defp stringify_sentence_modifier_spec(spec) when is_map(spec) do
    %{
      "position" => Atom.to_string(spec.position),
      "body_scope" => Atom.to_string(spec.body_scope),
      "allowed_modes" => Atom.to_string(spec.allowed_modes),
      "allow_slot_targets?" => spec.allow_slot_targets?,
      "allow_static_yaml_targets?" => spec.allow_static_yaml_targets?,
      "suppress_explicit_prefix" => spec.suppress_explicit_prefix,
      "decoration" => inspect(spec.decoration)
    }
  end

  defp stringify_modifier_noun_spec(spec) when is_map(spec) do
    %{
      "noun_source" => Atom.to_string(spec.noun_source),
      "allowed_nouns" => spec.allowed_nouns,
      "determiners" => spec.determiners,
      "simple_modifiers" => stringify_map(spec.simple_modifiers),
      "allow_color?" => spec.allow_color?,
      "allow_noncolor?" => spec.allow_noncolor?,
      "allow_color_or?" => spec.allow_color_or?,
      "forbid_same_color_or?" => spec.forbid_same_color_or?,
      "allow_subtype_permanent?" => spec.allow_subtype_permanent?,
      "suffix" => spec.suffix,
      "case_insensitive?" => spec.case_insensitive?,
      "error_tag" => Atom.to_string(spec.error_tag)
    }
  end

  defp stringify_amount_contract(contract) when is_map(contract) do
    %{
      "surface_style" => Atom.to_string(contract.surface_style),
      "allowed_categories" => Enum.map(contract.allowed_categories, &Atom.to_string/1),
      "allowed_referents" => Enum.map(contract.allowed_referents, &Atom.to_string/1),
      "error_tag" => Atom.to_string(contract.error_tag),
      "sample" => inspect(contract.sample),
      "sentence_forms" => contract.sentence_forms,
      "overlap_exclusions" =>
        Map.new(contract.overlap_exclusions, fn {rule_id, info} ->
          {Atom.to_string(rule_id), %{"templates" => info.templates, "reason" => info.reason}}
        end)
    }
  end

  defp stringify_condition_contract(contract) when is_map(contract) do
    %{
      "prefix" => contract.prefix,
      "allowed_categories" => Enum.map(contract.allowed_categories, &Atom.to_string/1),
      "allowed_referents" => Enum.map(contract.allowed_referents, &Atom.to_string/1),
      "error_tag" => Atom.to_string(contract.error_tag),
      "sample" => inspect(contract.sample),
      "sentence_forms" => contract.sentence_forms,
      "overlap_exclusions" =>
        Map.new(contract.overlap_exclusions, fn {rule_id, info} ->
          {Atom.to_string(rule_id), %{"templates" => info.templates, "reason" => info.reason}}
        end)
    }
  end

  defp stringify_contract(map) when is_map(map) do
    Map.new(map, fn {k, v} ->
      {Atom.to_string(k), stringify_contract_val(v)}
    end)
  end

  defp stringify_contract_val(v) when is_list(v), do: Enum.map(v, &stringify_contract_val/1)

  defp stringify_contract_val(v) when is_atom(v) and not is_boolean(v) and not is_nil(v),
    do: Atom.to_string(v)

  defp stringify_contract_val(v), do: v

  defp build_predicates_section(lt, lc) do
    %{
      "predicate_atoms" => stringify_map(lt.predicate_atoms),
      "predicate_forms" => normalize_clauses(Map.fetch!(lc, "decode_predicate_ir/1")),
      "card_types" => stringify_map(lt.card_type_atoms),
      "supertypes" => stringify_map(lt.supertype_atoms),
      "card_colors" => stringify_map(lt.card_color_atoms),
      "cmp_ops" => stringify_map(lt.cmp_op_atoms),
      "controller_rels" => stringify_map(lt.controller_rel_atoms),
      "owner_rels" => stringify_map(lt.owner_rel_atoms)
    }
  end

  defp build_ir_terms_section(lt, lc) do
    helper_decoders =
      lc
      |> Enum.reject(fn {k, _v} -> MapSet.member?(@categorized_loader_clauses, k) end)
      |> Map.new(fn {k, v} -> {k, normalize_clauses(v)} end)

    %{
      "ops" => normalize_clauses(Map.fetch!(lc, "decode_op_ir/1")),
      "values" => normalize_clauses(Map.fetch!(lc, "decode_value_ir/1")),
      "object_stats" => stringify_map(lt.object_stat_atoms),
      "conditions" => normalize_clauses(Map.fetch!(lc, "decode_cond_ir/1")),
      "modifications" => normalize_clauses(Map.fetch!(lc, "decode_modification_ir/1")),
      "rule_mod_atoms" => stringify_map(lt.rule_mod_atoms),
      "abilities" => normalize_clauses(Map.fetch!(lc, "decode_ability_ir/1")),
      "ability_kinds" => stringify_map(lt.ability_kind_atoms),
      "ability_target_clauses" => normalize_clauses(Map.fetch!(lc, "decode_ability_targets/1")),
      "replacement_events" => stringify_map(lt.replacement_event_atoms),
      "replacement_applies_to" => stringify_map(lt.replacement_applies_atoms),
      "replacement_patterns" => normalize_clauses(Map.fetch!(lc, "decode_replacement_pattern/1")),
      "replacement_modifications" =>
        normalize_clauses(Map.fetch!(lc, "decode_replacement_modification/1")),
      "replacement_transforms" =>
        normalize_clauses(Map.fetch!(lc, "decode_replacement_transform/1")),
      "replacement_transform_atoms" => stringify_map(lt.replacement_transform_atoms),
      "option_decoders" => %{
        "move_zone" => normalize_clauses(Map.fetch!(lc, "decode_move_zone_opt/1")),
        "search_library" => normalize_clauses(Map.fetch!(lc, "decode_search_opts/1")),
        "look_top_and_pick" => normalize_clauses(Map.fetch!(lc, "decode_look_pick_opts/1")),
        "choose_and_move" =>
          normalize_clauses(Map.fetch!(lc, "do_decode_choose_and_move_opts/1")),
        "add_mana" => normalize_clauses(Map.fetch!(lc, "decode_add_mana_opts/1"))
      },
      "helper_decoders" => helper_decoders,
      "let_vars" => stringify_map(lt.let_var_atoms),
      "zones" => stringify_map(lt.zone_atoms),
      "zone_dests" => stringify_map(lt.zone_dest_atoms),
      "search_dests" => stringify_map(lt.search_dest_atoms),
      "predefined_tokens" => stringify_map(lt.predefined_token_atoms),
      "mana_types" => stringify_map(lt.mana_atoms),
      "life_dirs" => stringify_map(lt.life_dir_atoms),
      "counter_dirs" => stringify_map(lt.counter_dir_atoms),
      "keywords" => stringify_map(lt.keyword_atoms),
      "timings" => stringify_map(lt.timing_atoms)
    }
  end

  defp build_durations_section(lt, st) do
    %{
      "loader" => stringify_map(lt.duration_atoms),
      "slots_duration" => stringify_map(st.duration),
      "slots_sentence_duration" => stringify_map(st.sentence_duration)
    }
  end

  defp build_trigger_events_section(lt, lc) do
    %{
      "loader_atoms" => stringify_map(lt.trigger_event_atoms),
      "loader_forms" => normalize_clauses(Map.fetch!(lc, "decode_trigger_event/1")),
      "step_atoms" => stringify_map(lt.step_atoms),
      "trigger_filters" => stringify_map(lt.trigger_filter_atoms),
      "trigger_filter_forms" => normalize_clauses(Map.fetch!(lc, "decode_trigger_filter/1")),
      "caster_atoms" => stringify_map(lt.caster_atoms),
      "during_atoms" => stringify_map(lt.during_atoms)
    }
  end

  defp build_counter_kinds_section(lt, st) do
    %{
      "loader" => lt.counter_kind_strings,
      "slots" => st.counter_kinds
    }
  end

  defp build_cost_elements_section(lc, st, sc) do
    additional_cost_clauses =
      sc
      |> Map.fetch!("parse_value/3")
      |> Enum.filter(&(List.first(&1.head) == ":additional_cost"))

    %{
      "loader_forms" => normalize_clauses(Map.fetch!(lc, "decode_cost_elem_ir/1")),
      "slots_cost_element_forms" => normalize_clauses(Map.fetch!(sc, "parse_cost_element/1")),
      "slots_ward_cost_element_forms" =>
        normalize_clauses(Map.fetch!(sc, "parse_ward_cost_element/1")),
      "slots_additional_cost_forms" => normalize_clauses(additional_cost_clauses),
      "literal_braces_regex" => st.literal_braces_regex
    }
  end

  defp build_prefixes_and_clauses_section(lt, lc, mt, mc) do
    %{
      "files" => lt.files,
      "entry_decoders" => %{
        "manifest" => normalize_clauses(Map.fetch!(lc, "decode_manifest/1")),
        "keywords" => normalize_clauses(Map.fetch!(lc, "decode_keywords/1")),
        "subjects" => normalize_clauses(Map.fetch!(lc, "decode_subject_entry/3")),
        "prefixes" => normalize_clauses(Map.fetch!(lc, "decode_prefixes/2")),
        "clauses" => normalize_clauses(Map.fetch!(lc, "decode_clauses/2")),
        "abilities" => normalize_clauses(Map.fetch!(lc, "decode_abilities/2"))
      },
      "prefix_envelopes" => normalize_clauses(Map.fetch!(lc, "decode_envelope/1")),
      "continuation_modes" => stringify_map(lt.continuation_mode_atoms),
      "no_dot_blocked_tags" => Enum.map(lt.no_dot_blocked_tags, &Atom.to_string/1),
      "matcher_hexproof_from_qualities" => stringify_map(mt.hexproof_from_qualities),
      "matcher_object_yielding_trigger_events" =>
        Enum.map(mt.object_yielding_trigger_events, &Atom.to_string/1),
      "matcher_post_move_card_types" => stringify_map(mt.post_move_card_types),
      "matcher_clauses" => Map.new(mc, fn {k, v} -> {k, normalize_clauses(v)} end)
    }
  end

  defp build_normalization_section(nt, nc, at, ac) do
    %{
      "self_ref_nouns" => nt.self_ref_nouns,
      "self_ref_regex" => nt.self_ref_regex,
      "rules_dash_prefixes" => nt.rules_dash_prefixes,
      "normalizer_clauses" => Map.new(nc, fn {k, v} -> {k, normalize_clauses(v)} end),
      "ability_words" => at.ability_words,
      "ability_words_prefix_regex" => at.prefix_regex,
      "ability_words_clauses" => Map.new(ac, fn {k, v} -> {k, normalize_clauses(v)} end)
    }
  end

  # --- Normalization & Formatting ---

  defp normalize_clauses(clauses) do
    Enum.map(clauses, fn c ->
      base = %{"head" => c.head}
      base = if c.guards != [], do: Map.put(base, "guards", c.guards), else: base
      base = if c.regexes != [], do: Map.put(base, "regexes", c.regexes), else: base

      base =
        if c.allowed_keys != [], do: Map.put(base, "allowed_keys", c.allowed_keys), else: base

      base = if c.opt_reads != [], do: Map.put(base, "opt_reads", c.opt_reads), else: base

      if c.body_patterns != [],
        do: Map.put(base, "body_patterns", c.body_patterns),
        else: base
    end)
  end

  defp join_keys(map) when is_map(map) do
    map |> Map.keys() |> Enum.sort() |> Enum.join(", ")
  end

  defp stringify_map(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {to_string(k), inspect(v)} end)
  end

  defp format_slot_entries(by_type) do
    by_type
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map_join("\n", fn {slot_name, info} ->
      case info["closed_values"] do
        vals when is_list(vals) ->
          "  - #{slot_name}: [#{Enum.join(vals, ", ")}]"

        vals when is_map(vals) ->
          "  - #{slot_name}: [#{join_keys(vals)}]"

        nil ->
          clause_count = length(info["clauses"] || [])
          "  - #{slot_name}: (parser, #{clause_count} clause(s))"
      end
    end)
  end

  defp format_clause_list(clauses) do
    Enum.map_join(clauses, "\n", fn c ->
      head = Enum.join(c["head"], ", ")
      guard = if c["guards"], do: " when " <> Enum.join(c["guards"], " and "), else: ""

      extras =
        []
        |> maybe_append_extra("keys", c["allowed_keys"])
        |> maybe_append_extra("regexes", c["regexes"])
        |> maybe_append_extra("patterns", c["body_patterns"])

      suffix = if extras == [], do: "", else: "  {" <> Enum.join(extras, "; ") <> "}"
      "  - (#{head})#{guard}#{suffix}"
    end)
  end

  defp maybe_append_extra(acc, _label, nil), do: acc
  defp maybe_append_extra(acc, _label, []), do: acc

  defp maybe_append_extra(acc, label, list) do
    acc ++ ["#{label}=#{inspect(list)}"]
  end

  defp format_matcher_clauses(mc) do
    mc
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map_join("\n", fn {fun_key, clauses} ->
      "  #{fun_key}:\n" <> Enum.map_join(clauses, "\n", &format_matcher_clause/1)
    end)
  end

  defp format_matcher_clause(c) do
    suffix = if c["regexes"], do: " regexes=#{inspect(c["regexes"])}", else: ""
    "    - (#{Enum.join(c["head"], ", ")})#{suffix}"
  end

  # --- Canonical Sorted-Key Pretty JSON ---

  defp encode_canonical(map, indent) when is_map(map) do
    if map_size(map) == 0 do
      "{}"
    else
      inner_indent = indent + 2
      pad = String.duplicate(" ", inner_indent)
      close_pad = String.duplicate(" ", indent)

      entries =
        map
        |> Enum.sort_by(fn {k, _v} -> to_string(k) end)
        |> Enum.map_join(",\n", fn {k, v} ->
          "#{pad}#{JSON.encode!(to_string(k))}: #{encode_canonical(v, inner_indent)}"
        end)

      "{\n#{entries}\n#{close_pad}}"
    end
  end

  defp encode_canonical([], _indent), do: "[]"

  defp encode_canonical(list, indent) when is_list(list) do
    if Enum.all?(list, &scalar_json?/1) do
      "[" <> Enum.map_join(list, ", ", &JSON.encode!/1) <> "]"
    else
      inner_indent = indent + 2
      pad = String.duplicate(" ", inner_indent)
      close_pad = String.duplicate(" ", indent)

      items =
        Enum.map_join(list, ",\n", fn v ->
          "#{pad}#{encode_canonical(v, inner_indent)}"
        end)

      "[\n#{items}\n#{close_pad}]"
    end
  end

  defp encode_canonical(other, _indent), do: JSON.encode!(other)

  defp scalar_json?(v) when is_binary(v) or is_number(v) or is_boolean(v) or is_nil(v), do: true
  defp scalar_json?(_), do: false

  # --- Snapshot Diff ---

  defp diff_maps(a, b, path) when is_map(a) and is_map(b) do
    keys = (Map.keys(a) ++ Map.keys(b)) |> Enum.uniq() |> Enum.sort()

    Enum.flat_map(keys, fn k ->
      sub = path ++ [k]

      case {Map.fetch(a, k), Map.fetch(b, k)} do
        {:error, {:ok, _}} -> [{:added, Enum.join(sub, ".")}]
        {{:ok, _}, :error} -> [{:removed, Enum.join(sub, ".")}]
        {{:ok, va}, {:ok, vb}} when va == vb -> []
        {{:ok, va}, {:ok, vb}} -> diff_maps(va, vb, sub)
      end
    end)
  end

  defp diff_maps(a, b, path) when a != b do
    [{:changed, Enum.join(path, ".")}]
  end

  defp diff_maps(_a, _b, _path), do: []
end
