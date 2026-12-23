defmodule Preme.Templates.Loader do
  @moduledoc """
  Runtime loader, validator, and pre-compiler for the declarative YAML template
  library (`templates/`), producing `%Preme.Templates.Loader.Library{}` snapshots.

  ## Loading pipeline

  `load/1` reads the required YAML files (`manifest.yaml`, `keywords.yaml`,
  `subjects.yaml`, `prefixes.yaml`, `clauses.yaml`, `abilities.yaml`) plus
  `subject_parts.yaml` (optional in schema version 1, required in schema
  version 2), then runs:

    1. **Generated-file freshness verification** — when `.yaml.in` or `.sha256`
       generation artifacts exist for `abilities.yaml` or `clauses.yaml`, their
       SHA-256 stamp must match; standalone directories without either artifact
       are loaded directly.
    2. **Deterministic content digest** — computes `"sha256:<hex>"` over the
       sorted filenames and raw file bytes.
    3. **Closed-table IR decoding** — decodes all YAML IR nodes strictly through
       compile-time lookup tables in `Preme.Templates.Decoder.Tables` (zero
       runtime `String.to_atom/1`).
    4. **Subject indexing and overlap checks** — builds derived subject domain
       indexes (`:damage`, `:damageable_creature`, `:player_plural`,
       `:player_singular`, `:single_player_singular`) and rejects any flat
       subject phrase that also parses through `Preme.Templates.SubjectGrammar`.
    5. **Pattern compilation and specificity sorting** — pre-compiles prefix,
       clause (including `alt_patterns` and period-stripped compound forms), and
       whole-ability regexes via `Preme.Templates.Slots`, sorting each list by
       `{-literal_len, slot_count, id}`.
    6. **Global ID namespace validation** — enforces identifier syntax and
       uniqueness across all template sections and
       `Preme.Templates.Builtins.builtin_template_tags/0`.

  `load_with_additions/2` overlays a proposed additions YAML file entirely in
  memory without mutating disk, validating each proposed entry individually and
  recompiling prefixes, clauses, and abilities against any newly proposed
  keywords, subject parts, or subjects.

  This module also aggregates compile-time clause signatures from all
  `Preme.Templates.Decoder.*` modules via `Preme.Templates.ClauseRecorder` for
  manifest introspection.
  """

  alias Preme.Templates.Builtins
  alias Preme.Templates.Decoder.Fields
  alias Preme.Templates.Decoder.Tables
  alias Preme.Templates.Loader.Library
  alias Preme.Templates.Slots
  alias Preme.Templates.SubjectGrammar

  import Preme.Templates.Decoder.Expressions,
    only: [decode_predicate_ir: 1, decode_subject_entry_ir: 2, decode_target_count_ir: 1]

  import Preme.Templates.Decoder.Fields, only: [check_allowed_keys: 3, fetch_closed: 3]

  import Preme.Templates.Decoder.Instructions,
    only: [decode_ability_ir: 1, decode_ability_targets: 1, decode_op_ir: 1]

  import Preme.Templates.Decoder.Triggers, only: [decode_envelope: 1]

  @no_dot_blocked_tags Tables.no_dot_blocked_tags()

  use Preme.Templates.ClauseRecorder,
    prefixes: ["decode_"],
    include: [
      Preme.Templates.Decoder.Costs,
      Preme.Templates.Decoder.Expressions,
      Preme.Templates.Decoder.Fields,
      Preme.Templates.Decoder.Instructions,
      Preme.Templates.Decoder.Options,
      Preme.Templates.Decoder.Replacements,
      Preme.Templates.Decoder.Triggers
    ]

  @doc """
  Returns the closed compile-time decoder lookup tables for the compiler manifest.
  """
  defdelegate manifest_tables(), to: Preme.Templates.Decoder.Tables

  @doc """
  Loads, validates, and pre-compiles all template YAML files from `dir`
  (defaulting to `<cwd>/templates`).

  Returns `{:ok, %Preme.Templates.Loader.Library{}}` on success, or
  `{:error, reason}` if a file cannot be read, a generated YAML stamp is stale,
  YAML parsing or closed-table IR decoding fails, a flat subject overlaps the
  compositional subject grammar, or any template ID is invalid or duplicated.
  """
  @spec load(Path.t()) :: {:ok, Library.t()} | {:error, term()}
  def load(dir \\ Path.join(File.cwd!(), "templates")) when is_binary(dir) do
    with {:ok, raw_bytes} <- read_all_files(dir),
         {:ok, parsed} <- parse_all_yaml(raw_bytes) do
      build_library_from_parsed(dir, compute_digest(raw_bytes), parsed)
    end
  end

  @proposed_sections ["keywords", "subject_parts", "subjects", "prefixes", "clauses", "abilities"]

  @doc """
  Loads the base template library from `dir` together with proposed additions
  from `proposed_path` entirely in memory (never writing to `dir`).

  The proposed YAML root may contain any subset of `"keywords"`, `"subject_parts"`,
  `"subjects"`, `"prefixes"`, `"clauses"`, and `"abilities"`. Each proposed entry
  is validated individually so decode and duplicate-ID failures are collected
  together under `{:error, {:proposed_entry_errors, [{section, label, reason}]}}`.
  When all entries succeed, base prefixes, clauses, and abilities are recompiled
  against the merged keywords, subject parts, and subjects, returning:

    * `:base` — the unmodified base `Library.t()`
    * `:merged` — the overlaid `Library.t()` with `"+proposed"` appended to
      `:library_version` and `:digest`
    * `:proposed_entries` — map of decoded proposed entries by section atom
    * `:proposed_ids` — `MapSet` of all proposed template IDs
  """
  @spec load_with_additions(Path.t(), Path.t()) ::
          {:ok,
           %{
             base: Library.t(),
             merged: Library.t(),
             proposed_entries: map(),
             proposed_ids: MapSet.t(String.t())
           }}
          | {:error, term()}
  def load_with_additions(dir, proposed_path) when is_binary(dir) and is_binary(proposed_path) do
    with {:ok, raw_bytes} <- read_all_files(dir),
         {:ok, parsed} <- parse_all_yaml(raw_bytes),
         {:ok, proposed_raw} <- read_proposed_yaml(proposed_path),
         {:ok, base_lib} <- build_library_from_parsed(dir, compute_digest(raw_bytes), parsed) do
      merge_proposed_in_memory(dir, raw_bytes, parsed, proposed_raw, base_lib)
    end
  end

  defp build_library_from_parsed(dir, digest, parsed) do
    with {:ok, manifest} <- decode_manifest(parsed["manifest.yaml"]),
         {:ok, kw_list, kw_map} <- decode_keywords(parsed["keywords.yaml"]),
         {:ok, subject_parts} <-
           decode_optional_subject_parts(manifest.schema_version, dir, parsed, %{keywords: kw_map}),
         {:ok, subjects, subjects_by_domain} <-
           decode_subjects(parsed["subjects.yaml"], %{keywords: kw_map}),
         :ok <- check_subject_flat_grammar_overlap(subjects, subject_parts),
         slot_ctx = %{
           subjects: subjects_by_domain,
           keywords: kw_map,
           subject_parts: subject_parts
         },
         {:ok, prefixes} <- decode_prefixes(parsed["prefixes.yaml"], slot_ctx),
         {:ok, clauses} <- decode_clauses(parsed["clauses.yaml"], slot_ctx),
         {:ok, abilities} <- decode_abilities(parsed["abilities.yaml"], slot_ctx),
         :ok <-
           check_global_id_namespace(
             kw_list,
             subject_parts,
             subjects,
             prefixes,
             clauses,
             abilities
           ) do
      {:ok,
       %Library{
         dir: dir,
         schema_version: manifest.schema_version,
         library_version: manifest.library_version,
         digest: digest,
         keywords: kw_map,
         keyword_list: kw_list,
         subjects: subjects,
         subjects_by_domain: subjects_by_domain,
         subject_parts: subject_parts,
         prefixes: prefixes,
         clauses: clauses,
         abilities: abilities
       }}
    end
  end

  # Schema version 2 requires `subject_parts.yaml`; schema version 1 treats it as optional.
  defp decode_optional_subject_parts(2, dir, parsed, slot_ctx) do
    case Map.fetch(parsed, "subject_parts.yaml") do
      {:ok, raw} -> SubjectGrammar.decode(raw, slot_ctx)
      :error -> {:error, {:missing_subject_parts_file, Path.join(dir, "subject_parts.yaml")}}
    end
  end

  defp decode_optional_subject_parts(1, _dir, parsed, slot_ctx) do
    case Map.fetch(parsed, "subject_parts.yaml") do
      {:ok, raw} -> SubjectGrammar.decode(raw, slot_ctx)
      :error -> {:ok, nil}
    end
  end

  @doc """
  Verifies that no flat entry in `subjects` generates a sample phrase that also
  parses through `subject_parts` (`Preme.Templates.SubjectGrammar`) in an
  overlapping domain.

  Returns `:ok` when `subject_parts` is `nil` or no overlap exists, or
  `{:error, {:subject_flat_grammar_overlap, subject_id, domain, sample, part_ids}}`
  for the first conflicting entry.
  """
  @spec check_subject_flat_grammar_overlap([map()], SubjectGrammar.t() | nil) ::
          :ok | {:error, term()}
  def check_subject_flat_grammar_overlap(_subjects, nil), do: :ok

  def check_subject_flat_grammar_overlap(subjects, %SubjectGrammar{} = subject_parts) do
    Enum.reduce_while(subjects, :ok, fn entry, :ok ->
      sample = Slots.sample_subject_phrase(entry)
      domains = grammar_overlap_domains(entry.domain)

      case find_grammar_overlap(domains, sample, subject_parts) do
        nil ->
          {:cont, :ok}

        {dom, part_ids} ->
          {:halt, {:error, {:subject_flat_grammar_overlap, entry.id, dom, sample, part_ids}}}
      end
    end)
  end

  # Expands flat subject domains to the compositional grammar domains where an
  # overlapping parse would cause ambiguity; `:attached_creature` has no grammar rule.
  defp grammar_overlap_domains(:any), do: [:any, :damage]
  defp grammar_overlap_domains(:player), do: [:player, :player_singular, :single_player_singular]
  defp grammar_overlap_domains(:mass_creature), do: [:mass_creature, :mass_object]
  defp grammar_overlap_domains(:attached_creature), do: []
  defp grammar_overlap_domains(dom), do: [dom]

  defp find_grammar_overlap(domains, sample, subject_parts) do
    Enum.find_value(domains, fn dom ->
      case SubjectGrammar.parse_for_domain(dom, sample, subject_parts) do
        {:ok, _ir, %{subject_ids: part_ids}} -> {dom, part_ids}
        {:error, _} -> nil
      end
    end)
  end

  @doc """
  Returns `true` if `id` conforms to the template identifier syntax enforced
  across all library sections.
  """
  defdelegate valid_template_id?(id), to: Fields

  @doc """
  Checks global ID uniqueness and identifier format across all sections of
  `library` (`keywords`, `subject_parts`, `subject_combinators`, `subjects`,
  `prefixes`, `clauses`, `abilities`) and
  `Preme.Templates.Builtins.builtin_template_tags/0`.

  Returns a list of error tuples (empty when the namespace is valid).
  """
  @spec check_library_id_namespace(Library.t()) :: [term()]
  def check_library_id_namespace(%Library{} = lib) do
    collect_id_namespace_errors(
      lib.keyword_list,
      lib.subject_parts,
      lib.subjects,
      lib.prefixes,
      lib.clauses,
      lib.abilities
    )
  end

  defp check_global_id_namespace(kw_list, subject_parts, subjects, prefixes, clauses, abilities) do
    case collect_id_namespace_errors(
           kw_list,
           subject_parts,
           subjects,
           prefixes,
           clauses,
           abilities
         ) do
      [] -> :ok
      [first | _] -> {:error, first}
    end
  end

  defp collect_id_namespace_errors(kw_list, subject_parts, subjects, prefixes, clauses, abilities) do
    builtins = Map.new(Map.keys(Builtins.builtin_template_tags()), &{&1, :matcher})

    sp_entries =
      SubjectGrammar.all_entries(subject_parts)
      |> Enum.map(fn e ->
        sec = if e.axis == :combinators, do: :subject_combinators, else: :subject_parts
        {sec, e.id, e.id}
      end)

    entries =
      Enum.map(kw_list, &{:keywords, "keyword:#{&1.atom}", Atom.to_string(&1.atom)}) ++
        sp_entries ++
        Enum.map(subjects, &{:subjects, &1.id, &1.id}) ++
        Enum.map(prefixes, &{:prefixes, &1.id, &1.id}) ++
        Enum.map(clauses, &{:clauses, &1.id, &1.id}) ++
        Enum.map(abilities, &{:abilities, &1.id, &1.id})

    {_seen, rev_errs} =
      Enum.reduce(entries, {builtins, []}, fn {section, full_id, raw_id}, {seen, errs} ->
        fmt_errs =
          if valid_template_id?(raw_id),
            do: [],
            else: [{:invalid_template_id, section, raw_id}]

        case Map.fetch(seen, full_id) do
          {:ok, :matcher} ->
            {seen, [{:reserved_builtin_id, section, full_id} | fmt_errs ++ errs]}

          # Distinct keyword text aliases may map to the same keyword atom.
          {:ok, :keywords} when section == :keywords ->
            {seen, fmt_errs ++ errs}

          {:ok, prev_section} ->
            {seen, [{:duplicate_global_id, full_id, prev_section, section} | fmt_errs ++ errs]}

          :error ->
            {Map.put(seen, full_id, section), fmt_errs ++ errs}
        end
      end)

    Enum.reverse(rev_errs)
  end

  defp check_template_id_format(section, id) do
    if valid_template_id?(id), do: :ok, else: {:error, {:invalid_template_id, section, id}}
  end

  defp read_proposed_yaml(path) do
    with {:ok, bin} <- File.read(path),
         {:ok, doc} <- parse_proposed_doc(bin, path) do
      validate_proposed_root(doc)
    else
      {:error, reason} when is_atom(reason) ->
        {:error, {:proposed_file_read_error, path, reason}}

      {:error, _} = err ->
        err
    end
  end

  defp parse_proposed_doc(bin, path) do
    case YamlElixir.read_from_string(bin) do
      {:ok, nil} -> {:ok, %{}}
      {:ok, doc} when is_map(doc) -> {:ok, doc}
      {:ok, other} -> {:error, {:invalid_proposed_yaml_root, path, other}}
      {:error, reason} -> {:error, {:proposed_yaml_parse_error, path, reason}}
    end
  end

  defp validate_proposed_root(doc) do
    extra = Map.keys(doc) -- @proposed_sections

    cond do
      extra != [] ->
        {:error, {:unknown_proposed_sections, extra}}

      not Enum.all?(doc, &valid_proposed_section_value?/1) ->
        {:error, {:invalid_proposed_section_value, doc}}

      true ->
        normalized =
          Map.new(@proposed_sections, fn
            "subject_parts" -> {"subject_parts", Map.get(doc, "subject_parts") || %{}}
            sec -> {sec, Map.get(doc, sec) || []}
          end)

        {:ok, normalized}
    end
  end

  defp valid_proposed_section_value?({"subject_parts", v}), do: is_map(v) or is_nil(v)
  defp valid_proposed_section_value?({_k, v}), do: is_list(v) or is_nil(v)

  defp merge_proposed_in_memory(dir, raw_bytes, parsed, proposed, base_lib) do
    base_kw_raw = Map.fetch!(parsed["keywords.yaml"], "keywords")
    base_sub_raw = Map.fetch!(parsed["subjects.yaml"], "subjects")
    base_pre_raw = Map.fetch!(parsed["prefixes.yaml"], "prefixes")
    base_cls_raw = Map.fetch!(parsed["clauses.yaml"], "clauses")
    base_ab_raw = Map.fetch!(parsed["abilities.yaml"], "abilities")

    base_global_ids = library_global_id_set(base_lib)

    {kw_valid_raw, kw_decoded, kw_errs, seen_after_kw} =
      validate_proposed_keywords(proposed["keywords"], base_lib.keywords, base_global_ids)

    {:ok, merged_kw_list, merged_kw_map} =
      decode_keywords(%{"keywords" => base_kw_raw ++ kw_valid_raw})

    {merged_subject_parts, sp_decoded, sp_ids, sp_errs, seen_after_sp} =
      merge_proposed_subject_parts(
        base_lib.subject_parts,
        proposed["subject_parts"],
        seen_after_kw,
        %{keywords: merged_kw_map}
      )

    {sub_valid_raw, sub_decoded, sub_errs, seen_after_sub} =
      validate_proposed_subjects(proposed["subjects"], seen_after_sp, %{keywords: merged_kw_map})

    {:ok, merged_subjects, merged_subjects_by_domain} =
      decode_subjects(%{"subjects" => base_sub_raw ++ sub_valid_raw}, %{keywords: merged_kw_map})

    overlap_errs =
      case check_subject_flat_grammar_overlap(merged_subjects, merged_subject_parts) do
        :ok -> []
        {:error, reason} -> [{:subjects, :overlap, reason}]
      end

    merged_slot_ctx = %{
      subjects: merged_subjects_by_domain,
      keywords: merged_kw_map,
      subject_parts: merged_subject_parts
    }

    {pre_valid_raw, pre_decoded, pre_errs, seen_after_pre} =
      validate_proposed_section(:prefixes, proposed["prefixes"], seen_after_sub, fn entry ->
        decode_prefixes(%{"prefixes" => [entry]}, merged_slot_ctx)
      end)

    {cls_valid_raw, cls_decoded, cls_errs, seen_after_cls} =
      validate_proposed_section(:clauses, proposed["clauses"], seen_after_pre, fn entry ->
        decode_clauses(%{"clauses" => [entry]}, merged_slot_ctx)
      end)

    {ab_valid_raw, ab_decoded, ab_errs, _seen_after_ab} =
      validate_proposed_section(:abilities, proposed["abilities"], seen_after_cls, fn entry ->
        decode_abilities(%{"abilities" => [entry]}, merged_slot_ctx)
      end)

    all_errors = kw_errs ++ sp_errs ++ sub_errs ++ overlap_errs ++ pre_errs ++ cls_errs ++ ab_errs

    if all_errors != [] do
      {:error, {:proposed_entry_errors, all_errors}}
    else
      merged_parsed = %{
        "manifest.yaml" => parsed["manifest.yaml"],
        "keywords.yaml" => %{"keywords" => base_kw_raw ++ kw_valid_raw},
        "subjects.yaml" => %{"subjects" => base_sub_raw ++ sub_valid_raw},
        "prefixes.yaml" => %{"prefixes" => base_pre_raw ++ pre_valid_raw},
        "clauses.yaml" => %{"clauses" => base_cls_raw ++ cls_valid_raw},
        "abilities.yaml" => %{"abilities" => base_ab_raw ++ ab_valid_raw}
      }

      proposed_entries = %{
        keywords: kw_decoded,
        subject_parts: sp_decoded,
        subjects: sub_decoded,
        prefixes: pre_decoded,
        clauses: cls_decoded,
        abilities: ab_decoded
      }

      proposed_ids =
        MapSet.new(
          sp_ids ++
            Enum.map(kw_decoded, &"keyword:#{&1.atom}") ++
            Enum.map(sub_decoded, & &1.id) ++
            Enum.map(pre_decoded, & &1.id) ++
            Enum.map(cls_decoded, & &1.id) ++
            Enum.map(ab_decoded, & &1.id)
        )

      {:ok, merged_prefixes} = decode_prefixes(merged_parsed["prefixes.yaml"], merged_slot_ctx)
      {:ok, merged_clauses} = decode_clauses(merged_parsed["clauses.yaml"], merged_slot_ctx)
      {:ok, merged_abilities} = decode_abilities(merged_parsed["abilities.yaml"], merged_slot_ctx)

      merged_lib = %Library{
        dir: dir,
        schema_version: base_lib.schema_version,
        library_version: base_lib.library_version <> "+proposed",
        digest: compute_digest(raw_bytes) <> "+proposed",
        keywords: merged_kw_map,
        keyword_list: merged_kw_list,
        subjects: merged_subjects,
        subjects_by_domain: merged_subjects_by_domain,
        subject_parts: merged_subject_parts,
        prefixes: merged_prefixes,
        clauses: merged_clauses,
        abilities: merged_abilities
      }

      {:ok,
       %{
         base: base_lib,
         merged: merged_lib,
         proposed_entries: proposed_entries,
         proposed_ids: proposed_ids
       }}
    end
  end

  defp merge_proposed_subject_parts(base_parts, proposed_sp, seen, slot_ctx) do
    case SubjectGrammar.merge_proposed(base_parts, proposed_sp, seen, slot_ctx) do
      {:ok, merged, decoded, ids, next_seen} ->
        {merged, decoded, ids, [], next_seen}

      {:error, errs} ->
        {base_parts, [], [], errs, seen}
    end
  end

  defp library_global_id_set(%Library{} = lib) do
    MapSet.new(
      Map.keys(Builtins.builtin_template_tags()) ++
        Enum.map(lib.keyword_list, &"keyword:#{&1.atom}") ++
        Enum.map(SubjectGrammar.all_entries(lib.subject_parts), & &1.id) ++
        Enum.map(lib.subjects, & &1.id) ++
        Enum.map(lib.prefixes, & &1.id) ++
        Enum.map(lib.clauses, & &1.id) ++
        Enum.map(lib.abilities, & &1.id)
    )
  end

  defp validate_proposed_keywords(entries, base_kw_map, global_ids) do
    {valid_raw, decoded, errs, _seen_texts, next_global} =
      entries
      |> Enum.with_index(1)
      |> Enum.reduce(
        {[], [], [], MapSet.new(Map.keys(base_kw_map)), global_ids},
        &validate_one_proposed_keyword/2
      )

    {valid_raw, decoded, errs, next_global}
  end

  defp validate_one_proposed_keyword({entry, idx}, {v_acc, d_acc, e_acc, seen_texts, global_ids}) do
    label = proposed_keyword_label(entry, idx)

    case decode_keywords(%{"keywords" => [entry]}) do
      {:ok, [item], _map} ->
        accept_unique_keyword(entry, item, label, {v_acc, d_acc, e_acc, seen_texts, global_ids})

      {:error, reason} ->
        {v_acc, d_acc, e_acc ++ [{:keywords, label, reason}], seen_texts, global_ids}
    end
  end

  defp accept_unique_keyword(entry, item, label, {v_acc, d_acc, e_acc, seen_texts, global_ids}) do
    kw_tid = "keyword:#{item.atom}"

    cond do
      MapSet.member?(seen_texts, item.text) ->
        {v_acc, d_acc, e_acc ++ [{:keywords, label, {:duplicate_keyword, item.text}}], seen_texts,
         global_ids}

      Map.has_key?(Builtins.builtin_template_tags(), kw_tid) ->
        {v_acc, d_acc, e_acc ++ [{:keywords, label, {:reserved_builtin_id, :keywords, kw_tid}}],
         seen_texts, global_ids}

      true ->
        {v_acc ++ [entry], d_acc ++ [item], e_acc, MapSet.put(seen_texts, item.text),
         MapSet.put(global_ids, kw_tid)}
    end
  end

  defp proposed_keyword_label(%{"text" => text}, _idx) when is_binary(text) and text != "",
    do: text

  defp proposed_keyword_label(_entry, idx), do: "##{idx}"

  defp validate_proposed_subjects(entries, global_ids, kw_ctx) do
    {valid_raw, decoded, errs, next_global} =
      entries
      |> Enum.with_index(1)
      |> Enum.reduce({[], [], [], global_ids}, fn {entry, idx}, {v_acc, d_acc, e_acc, seen} ->
        label = proposed_entry_label(entry, idx)

        case decode_subject_entry(entry, seen, kw_ctx) do
          {:ok, item} ->
            {v_acc ++ [entry], d_acc ++ [item], e_acc, MapSet.put(seen, item.id)}

          {:error, reason} ->
            {v_acc, d_acc, e_acc ++ [{:subjects, label, reason}], seen}
        end
      end)

    {valid_raw, decoded, errs, next_global}
  end

  defp validate_proposed_section(section, entries, global_ids, decoder_fn) do
    {valid_raw, decoded, errs, next_global} =
      entries
      |> Enum.with_index(1)
      |> Enum.reduce({[], [], [], global_ids}, fn pair, acc ->
        validate_one_section_entry(pair, acc, section, decoder_fn)
      end)

    {valid_raw, decoded, errs, next_global}
  end

  defp validate_one_section_entry({entry, idx}, {v_acc, d_acc, e_acc, seen}, section, decoder_fn) do
    label = proposed_entry_label(entry, idx)

    case decoder_fn.(entry) do
      {:ok, [item]} ->
        accept_unique_section_item(entry, item, label, section, {v_acc, d_acc, e_acc, seen})

      {:error, reason} ->
        {v_acc, d_acc, e_acc ++ [{section, label, reason}], seen}
    end
  end

  defp accept_unique_section_item(entry, item, label, section, {v_acc, d_acc, e_acc, seen}) do
    if MapSet.member?(seen, item.id) do
      {v_acc, d_acc, e_acc ++ [{section, label, {:duplicate_id, section, item.id}}], seen}
    else
      {v_acc ++ [entry], d_acc ++ [item], e_acc, MapSet.put(seen, item.id)}
    end
  end

  defp proposed_entry_label(%{"id" => id}, _idx) when is_binary(id) and id != "", do: id
  defp proposed_entry_label(_entry, idx), do: "##{idx}"

  @doc """
  Instantiates a decoded template IR blueprint with slot `bindings`.

  Delegates to `Preme.Templates.Instantiator.instantiate/2`.
  """
  defdelegate instantiate(ir, bindings), to: Preme.Templates.Instantiator

  @doc """
  Expands a parsed type phrase map into layer modifications.

  Delegates to `Preme.Templates.Instantiator.type_phrase_mods/2`.
  """
  defdelegate type_phrase_mods(phrase, mode), to: Preme.Templates.Instantiator

  # --- File loading and digest ---

  defp read_all_files(dir) do
    with {:ok, required} <- read_required_files(dir),
         :ok <- verify_generated(dir, required, "abilities.yaml"),
         :ok <- verify_generated(dir, required, "clauses.yaml") do
      read_optional_subject_parts_file(dir, required)
    end
  end

  # Computes the lowercase hex SHA-256 stamp stored in `<file>.sha256` from the
  # `.yaml.in` recipe and generated YAML bytes separated by a null byte.
  @doc false
  def generated_stamp(source, yaml) do
    :crypto.hash(:sha256, [source, 0, yaml]) |> Base.encode16(case: :lower)
  end

  defp stale(path) do
    {:error,
     {:stale_template, path,
      "Restore the .yaml.in recipe if missing, move conflicting generated YAML aside and run elixir scripts/import_patterns.exs data/scryfall/oracle-cards-*.jsonl.gz"}}
  end

  defp verify_generated(dir, required, name) do
    path = Path.join(dir, name)
    stamp = File.read(path <> ".sha256")

    case File.read(path <> ".in") do
      # Only a library without either generation artifact is standalone.
      {:error, :enoent} when stamp == {:error, :enoent} ->
        :ok

      {:error, :enoent} ->
        stale(path)

      {:error, reason} ->
        {:error, {:template_file_read_error, path <> ".in", reason}}

      {:ok, source} ->
        if stamp == {:ok, generated_stamp(source, Map.fetch!(required, name))},
          do: :ok,
          else: stale(path)
    end
  end

  defp read_required_files(dir) do
    Enum.reduce_while(Tables.files(), {:ok, %{}}, fn filename, {:ok, acc} ->
      path = Path.join(dir, filename)

      case File.read(path) do
        {:ok, bin} ->
          {:cont, {:ok, Map.put(acc, filename, bin)}}

        {:error, :enoent} when filename in ["abilities.yaml", "clauses.yaml"] ->
          {:halt, stale(path)}

        {:error, reason} ->
          {:halt, {:error, {:template_file_read_error, path, reason}}}
      end
    end)
  end

  defp read_optional_subject_parts_file(dir, acc) do
    path = Path.join(dir, "subject_parts.yaml")

    case File.read(path) do
      {:ok, bin} -> {:ok, Map.put(acc, "subject_parts.yaml", bin)}
      {:error, :enoent} -> {:ok, acc}
      {:error, reason} -> {:error, {:template_file_read_error, path, reason}}
    end
  end

  defp compute_digest(raw_bytes) do
    hash =
      raw_bytes
      |> Map.keys()
      |> Enum.sort()
      |> Enum.reduce(:crypto.hash_init(:sha256), fn name, ctx ->
        ctx
        |> :crypto.hash_update(name)
        |> :crypto.hash_update("\n")
        |> :crypto.hash_update(Map.fetch!(raw_bytes, name))
        |> :crypto.hash_update("\n")
      end)
      |> :crypto.hash_final()
      |> Base.encode16(case: :lower)

    "sha256:" <> hash
  end

  defp parse_all_yaml(raw_bytes) do
    Enum.reduce_while(raw_bytes, {:ok, %{}}, fn {name, bin}, {:ok, acc} ->
      case YamlElixir.read_from_string(bin) do
        {:ok, doc} when is_map(doc) -> {:cont, {:ok, Map.put(acc, name, doc)}}
        {:ok, other} -> {:halt, {:error, {:invalid_yaml_root, name, other}}}
        {:error, reason} -> {:halt, {:error, {:yaml_parse_error, name, reason}}}
      end
    end)
  end

  # --- Section decoders ---

  defp decode_manifest(%{"schema_version" => sv, "library_version" => lv} = raw)
       when sv in [1, 2] and is_binary(lv) and lv != "" do
    with :ok <-
           check_allowed_keys(
             raw,
             ["schema_version", "library_version", "description"],
             :unknown_manifest_keys
           ) do
      {:ok, %{schema_version: sv, library_version: lv}}
    end
  end

  defp decode_manifest(other), do: {:error, {:invalid_manifest, other}}

  defp decode_keywords(%{"keywords" => list} = raw)
       when is_list(list) and map_size(raw) == 1 do
    Enum.reduce_while(list, {:ok, [], %{}}, fn entry, {:ok, acc_list, acc_map} ->
      with %{"text" => text, "atom" => atom_str, "cr" => cr} <- entry,
           :ok <- check_allowed_keys(entry, ["text", "atom", "cr"], :unknown_keyword_entry_keys),
           true <- is_binary(text) and is_binary(atom_str) and is_binary(cr),
           {:ok, atom} <- fetch_closed(Tables.keyword_atoms(), atom_str, :unknown_keyword_atom),
           norm_text = String.downcase(String.trim(text)),
           true <-
             not Map.has_key?(acc_map, norm_text) || {:error, {:duplicate_keyword, norm_text}} do
        item = %{text: norm_text, atom: atom, cr: cr}
        {:cont, {:ok, acc_list ++ [item], Map.put(acc_map, norm_text, item)}}
      else
        {:error, _} = err -> {:halt, err}
        other -> {:halt, {:error, {:invalid_keyword_entry, other}}}
      end
    end)
  end

  defp decode_keywords(other), do: {:error, {:invalid_keywords_file, other}}

  defp decode_subjects(%{"subjects" => list} = raw, subject_slot_ctx)
       when is_list(list) and map_size(raw) == 1 do
    res =
      Enum.reduce_while(list, {:ok, [], MapSet.new()}, fn entry, {:ok, acc, seen_ids} ->
        case decode_subject_entry(entry, seen_ids, subject_slot_ctx) do
          {:ok, item} -> {:cont, {:ok, acc ++ [item], MapSet.put(seen_ids, item.id)}}
          {:error, _} = err -> {:halt, err}
        end
      end)

    with {:ok, subjects, _seen} <- res do
      by_domain = Enum.group_by(subjects, & &1.domain)
      player_entries = Map.get(by_domain, :player, [])

      # CR 120.1a: The `:damage` union includes `:any`, `:player`, and damageable
      # `:object`/`:mass_object`/`:mass_creature` entries; player entries are also
      # indexed by grammatical verb form (`:plural` vs `:singular`) and single-player
      # restriction for subject-verb agreement in clause patterns.
      damage_entries =
        Enum.filter(subjects, fn s ->
          s.domain in [:any, :player] or
            (s.domain in [:object, :mass_object, :mass_creature] and s.damageable)
        end)

      damageable_creature_entries =
        Enum.filter(subjects, fn s ->
          s.domain == :object and s.damageable and creature_only_target_ir?(s.ir)
        end)

      by_domain =
        by_domain
        |> Map.put(:damage, damage_entries)
        |> Map.put(:damageable_creature, damageable_creature_entries)
        |> Map.put(:player_plural, Enum.filter(player_entries, &(&1.verb_form == :plural)))
        |> Map.put(:player_singular, Enum.filter(player_entries, &(&1.verb_form == :singular)))
        |> Map.put(
          :single_player_singular,
          Enum.filter(
            player_entries,
            &(&1.verb_form == :singular and &1.ir not in [:each_player, :each_opponent])
          )
        )

      {:ok, subjects, by_domain}
    end
  end

  defp decode_subjects(other, _ctx), do: {:error, {:invalid_subjects_file, other}}

  defp creature_only_target_ir?({:target_spec, {:and, parts}}) when is_list(parts),
    do: {:type, :creature} in parts

  defp creature_only_target_ir?({:target_spec, {:and, parts}, _count}) when is_list(parts),
    do: {:type, :creature} in parts

  defp creature_only_target_ir?(_), do: false

  defp decode_optional_verb_form(nil), do: {:ok, nil}

  defp decode_optional_verb_form(str) when is_binary(str) do
    fetch_closed(Tables.verb_form_atoms(), str, :unknown_verb_form)
  end

  defp decode_optional_verb_form(other), do: {:error, {:invalid_verb_form, other}}

  defp decode_prefixes(%{"prefixes" => list} = raw, subjects_by_domain)
       when is_list(list) and map_size(raw) == 1 do
    Enum.reduce_while(list, {:ok, [], MapSet.new()}, fn entry, {:ok, acc, seen_ids} ->
      with %{"id" => id, "kind" => kind_str, "pattern" => pat, "envelope" => raw_env} <- entry,
           :ok <-
             check_allowed_keys(
               entry,
               ["id", "kind", "pattern", "envelope"],
               :unknown_prefix_entry_keys
             ),
           true <- is_binary(id) and is_binary(pat) and is_map(raw_env),
           :ok <- check_template_id_format(:prefixes, id),
           true <- not MapSet.member?(seen_ids, id) || {:error, {:duplicate_id, :prefixes, id}},
           {:ok, kind} <-
             fetch_closed(Tables.ability_kind_atoms(), kind_str, :unknown_prefix_kind),
           {:ok, compiled} <- Slots.compile_pattern(pat, subjects_by_domain, false),
           {:ok, envelope} <- decode_envelope(raw_env),
           true <-
             envelope.kind == kind ||
               {:error, {:prefix_kind_mismatch, id, kind, envelope.kind}} do
        item = %{
          id: id,
          kind: kind,
          pattern: pat,
          raw_ir: raw_env,
          envelope: envelope,
          compiled: compiled,
          slots: compiled.slots,
          slot_refs: Slots.extract_refs(raw_env)
        }

        {:cont, {:ok, acc ++ [item], MapSet.put(seen_ids, id)}}
      else
        {:error, _} = err -> {:halt, err}
        other -> {:halt, {:error, {:invalid_prefix_entry, other}}}
      end
    end)
    |> case do
      {:ok, items, _} -> {:ok, sort_by_specificity(items)}
      {:error, _} = err -> err
    end
  end

  defp decode_prefixes(other, _), do: {:error, {:invalid_prefixes_file, other}}

  defp decode_clauses(%{"clauses" => list} = raw, slot_ctx)
       when is_list(list) and map_size(raw) == 1 do
    Enum.reduce_while(list, {:ok, [], MapSet.new()}, fn entry, {:ok, acc, seen_ids} ->
      with %{"id" => id, "pattern" => pat, "ir" => raw_ir} <- entry,
           cont_str = Map.get(entry, "continuation_mode", "any"),
           :ok <-
             check_allowed_keys(
               entry,
               [
                 "id",
                 "pattern",
                 "alt_patterns",
                 "ir",
                 "targets",
                 "spell_targets",
                 "continuation_mode"
               ],
               :unknown_clause_entry_keys
             ),
           true <- is_binary(id) and is_binary(pat),
           :ok <- check_template_id_format(:clauses, id),
           true <- not MapSet.member?(seen_ids, id) || {:error, {:duplicate_id, :clauses, id}},
           {:ok, cont_mode} <-
             fetch_closed(Tables.continuation_mode_atoms(), cont_str, :unknown_continuation_mode),
           {:ok, compiled} <-
             Slots.compile_pattern(pat, slot_ctx, false, case_insensitive_initial?: true),
           {:ok, alt_pats, compiled_alts} <-
             decode_clause_alt_patterns(Map.get(entry, "alt_patterns"), compiled.slots, slot_ctx),
           {:ok, targets} <- decode_ability_targets(Map.get(entry, "targets", [])),
           {:ok, spell_targets} <- decode_optional_spell_targets(Map.get(entry, "spell_targets")),
           {:ok, ir} <- decode_op_ir(raw_ir),
           {:ok, compiled_no_dot} <- compile_clause_no_dot(pat, ir, slot_ctx) do
        raw_targets = Map.get(entry, "targets", [])
        raw_spell_targets = Map.get(entry, "spell_targets")

        item = %{
          id: id,
          pattern: pat,
          alt_patterns: alt_pats,
          raw_ir: raw_ir,
          raw_targets: raw_targets,
          raw_spell_targets: raw_spell_targets,
          ir: ir,
          targets: targets,
          spell_targets: spell_targets,
          compiled: compiled,
          compiled_alts: compiled_alts,
          compiled_no_dot: compiled_no_dot,
          continuation_mode: cont_mode,
          bare_verb_controller?: bare_verb_controller_clause?(pat, ir, cont_mode),
          slots: compiled.slots,
          slot_refs:
            Enum.uniq(
              Slots.extract_refs(raw_ir) ++
                Slots.extract_refs(raw_targets) ++ Slots.extract_refs(raw_spell_targets || [])
            )
        }

        {:cont, {:ok, acc ++ [item], MapSet.put(seen_ids, id)}}
      else
        {:error, _} = err -> {:halt, err}
        other -> {:halt, {:error, {:invalid_clause_entry, other}}}
      end
    end)
    |> case do
      {:ok, items, _} -> {:ok, sort_by_specificity(items)}
      {:error, _} = err -> err
    end
  end

  defp decode_clauses(other, _), do: {:error, {:invalid_clauses_file, other}}

  defp decode_clause_alt_patterns(nil, _expected_slots, _slot_ctx), do: {:ok, [], []}

  defp decode_clause_alt_patterns(alts, expected_slots, slot_ctx)
       when is_list(alts) and alts != [] do
    expected_set = MapSet.new(expected_slots)

    Enum.reduce_while(alts, {:ok, [], []}, fn
      alt, {:ok, pats_acc, comp_acc} when is_binary(alt) ->
        with {:ok, comp} <-
               Slots.compile_pattern(alt, slot_ctx, false, case_insensitive_initial?: true),
             true <-
               MapSet.new(comp.slots) == expected_set ||
                 {:error, {:mismatched_alt_pattern_slots, alt, comp.slots, expected_slots}} do
          {:cont, {:ok, pats_acc ++ [alt], comp_acc ++ [comp]}}
        else
          {:error, _} = err -> {:halt, err}
        end

      other, _ ->
        {:halt, {:error, {:invalid_alt_pattern, other}}}
    end)
  end

  defp decode_clause_alt_patterns(other, _expected_slots, _slot_ctx),
    do: {:error, {:invalid_alt_patterns, other}}

  defp decode_optional_spell_targets(nil), do: {:ok, nil}
  defp decode_optional_spell_targets(raw), do: decode_ability_targets(raw)

  # Pre-compiles a period-stripped variant so `Matcher` can chain compound
  # `"<clause> and ..."`, `"<clause>, then ..."`, and trailing `" if <cond>."`
  # forms; skipped for multi-sentence clauses, `"You may "` clauses, and IR tags
  # listed in `@no_dot_blocked_tags`.
  defp compile_clause_no_dot(_pat, ir, _slot_ctx)
       when is_tuple(ir) and tuple_size(ir) >= 1 and elem(ir, 0) in @no_dot_blocked_tags,
       do: {:ok, nil}

  defp compile_clause_no_dot(pat, _ir, slot_ctx) do
    if String.ends_with?(pat, ".") and not String.contains?(pat, ". ") and
         not String.starts_with?(pat, "You may ") do
      trimmed = String.slice(pat, 0..-2//1)
      Slots.compile_pattern(trimmed, slot_ctx, false, case_insensitive_initial?: true)
    else
      {:ok, nil}
    end
  end

  # Flags clauses whose subject is hardcoded to `:controller` and whose pattern
  # begins with a literal letter (or whose mode is `:and_controller_only`), so
  # `Matcher` rejects them after non-controller `" and "` continuations.
  defp bare_verb_controller_clause?(_pat, _ir, :and_controller_only), do: true

  defp bare_verb_controller_clause?(pat, ir, _mode) do
    Regex.match?(~r/\A[A-Za-z]/, pat) and hardcoded_controller_ir?(ir)
  end

  @doc false
  def hardcoded_controller_ir?({:discard_cards_random, :controller, _}), do: true
  def hardcoded_controller_ir?({:draw_cards, :controller, _}), do: true
  def hardcoded_controller_ir?({:discard_cards, :controller, _}), do: true
  def hardcoded_controller_ir?({:mill, :controller, _}), do: true
  def hardcoded_controller_ir?({:surveil, :controller, _}), do: true
  def hardcoded_controller_ir?({:scry, :controller, _}), do: true
  def hardcoded_controller_ir?({:change_life, _, :controller, _}), do: true
  def hardcoded_controller_ir?({:create_token, :controller, _, _}), do: true
  def hardcoded_controller_ir?({:create_token, :controller, _, _, _}), do: true
  def hardcoded_controller_ir?({:investigate, :controller, _}), do: true
  def hardcoded_controller_ir?({:search_library, :controller, _, _}), do: true
  def hardcoded_controller_ir?({:look_top_and_pick, :controller, _, _, _}), do: true
  def hardcoded_controller_ir?({:shuffle_zone_into_library, :controller, _}), do: true
  def hardcoded_controller_ir?({:choose_and_move, :controller, _, _, _, _}), do: true
  def hardcoded_controller_ir?({:choose_and_untap, :controller, _, _}), do: true

  def hardcoded_controller_ir?({:create_delayed_trigger, %{body: %{effect: effect}}}),
    do: hardcoded_controller_ir?(effect)

  def hardcoded_controller_ir?({:create_delayed_trigger, %{body: body}}),
    do: hardcoded_controller_ir?(body)

  def hardcoded_controller_ir?(_), do: false

  defp decode_subject_entry(
         %{"id" => id, "domain" => dom_str, "pattern" => pat, "ir" => raw_ir} = entry,
         seen_ids,
         subject_slot_ctx
       )
       when is_binary(id) and is_binary(pat) do
    with :ok <-
           check_allowed_keys(
             entry,
             ["id", "domain", "pattern", "ir", "damageable", "verb_form"],
             :unknown_subject_entry_keys
           ),
         :ok <- check_template_id_format(:subjects, id),
         :ok <- check_unique_id(seen_ids, :subjects, id),
         {:ok, domain} <- fetch_closed(Tables.domain_atoms(), dom_str, :unknown_subject_domain),
         {:ok, damageable} <-
           decode_boolean_field(entry, "damageable", :invalid_damageable_flag, id),
         {:ok, verb_form} <- decode_optional_verb_form(Map.get(entry, "verb_form")),
         {:ok, ir} <- decode_subject_entry_ir(domain, raw_ir),
         {:ok, slots, compiled} <- compile_subject_slots(id, pat, subject_slot_ctx) do
      {:ok,
       %{
         id: id,
         domain: domain,
         damageable: damageable,
         verb_form: verb_form,
         pattern: pat,
         raw_ir: raw_ir,
         ir: ir,
         slots: slots,
         compiled: compiled,
         literal_len: subject_literal_len(compiled, pat),
         slot_refs: Slots.extract_refs(raw_ir)
       }}
    end
  end

  defp decode_subject_entry(other, _seen_ids, _subject_slot_ctx),
    do: {:error, {:invalid_subject_entry, other}}

  defp check_unique_id(seen_ids, section, id) do
    if MapSet.member?(seen_ids, id), do: {:error, {:duplicate_id, section, id}}, else: :ok
  end

  defp decode_boolean_field(entry, key, err_tag, id) do
    val = Map.get(entry, key, false)
    if is_boolean(val), do: {:ok, val}, else: {:error, {err_tag, id, val}}
  end

  defp compile_subject_slots(id, pat, subject_slot_ctx) do
    with {:ok, slots} <- Slots.extract_slots(pat),
         :ok <- check_subject_slot_types(id, slots),
         {:ok, compiled} <- compile_subject_pattern(pat, slots, subject_slot_ctx) do
      {:ok, slots, compiled}
    end
  end

  defp check_subject_slot_types(id, slots) do
    if Enum.all?(slots, fn {_n, t} -> t in Tables.allowed_subject_slot_types() end),
      do: :ok,
      else: {:error, {:unsupported_subject_slot_types, id, slots}}
  end

  defp compile_subject_pattern(_pat, [], _subject_slot_ctx), do: {:ok, nil}

  defp compile_subject_pattern(pat, _slots, subject_slot_ctx) do
    Slots.compile_pattern(pat, subject_slot_ctx, true, case_insensitive_initial?: true)
  end

  defp subject_literal_len(nil, pat), do: String.length(pat)
  defp subject_literal_len(compiled, _pat), do: compiled.literal_len

  defp decode_abilities(%{"abilities" => list} = raw, subjects_by_domain)
       when is_list(list) and map_size(raw) == 1 do
    Enum.reduce_while(list, {:ok, [], MapSet.new()}, fn entry, {:ok, acc, seen_ids} ->
      with %{"id" => id, "kind" => kind_str, "pattern" => pat, "ir" => raw_ir} <- entry,
           :ok <-
             check_allowed_keys(
               entry,
               ["id", "kind", "pattern", "ir", "cr"],
               :unknown_ability_entry_keys
             ),
           true <- is_binary(id) and is_binary(pat) and is_map(raw_ir),
           :ok <- check_template_id_format(:abilities, id),
           true <- not MapSet.member?(seen_ids, id) || {:error, {:duplicate_id, :abilities, id}},
           {:ok, kind} <-
             fetch_closed(Tables.ability_kind_atoms(), kind_str, :unknown_ability_kind),
           {:ok, compiled} <- Slots.compile_pattern(pat, subjects_by_domain, true),
           {:ok, ir} <- decode_ability_ir(raw_ir),
           true <-
             ability_kind_matches_ir?(kind, ir.kind) ||
               {:error, {:ability_kind_mismatch, id, kind, ir.kind}} do
        item = %{
          id: id,
          kind: kind,
          pattern: pat,
          raw_ir: raw_ir,
          ir: ir,
          compiled: compiled,
          slots: compiled.slots,
          slot_refs: Slots.extract_refs(raw_ir)
        }

        {:cont, {:ok, acc ++ [item], MapSet.put(seen_ids, id)}}
      else
        {:error, _} = err -> {:halt, err}
        other -> {:halt, {:error, {:invalid_ability_entry, other}}}
      end
    end)
    |> case do
      {:ok, items, _} -> {:ok, sort_by_specificity(items)}
      {:error, _} = err -> err
    end
  end

  defp decode_abilities(other, _), do: {:error, {:invalid_abilities_file, other}}

  defp ability_kind_matches_ir?(kind, kind), do: true
  defp ability_kind_matches_ir?(:static, :static_group), do: true
  defp ability_kind_matches_ir?(_, _), do: false

  # Internal decoder accessors exposing `Decoder.Expressions` helpers.
  @doc false
  @spec decode_predicate_ir_public(term()) :: {:ok, term()} | {:error, term()}
  def decode_predicate_ir_public(raw), do: decode_predicate_ir(raw)

  @doc false
  @spec decode_target_count_ir_public(term()) :: {:ok, term()} | {:error, term()}
  def decode_target_count_ir_public(raw), do: decode_target_count_ir(raw)

  # Internal delegate collecting `{:slot_ref, name}` references from decoded IR.
  @doc false
  defdelegate collect_slot_refs(term), to: Fields

  # Deterministic specificity order: longer literal text first, then fewer slots,
  # then lexicographic ID as a stable tie-breaker.
  defp sort_by_specificity(items) do
    Enum.sort_by(items, fn item ->
      {-item.compiled.literal_len, item.compiled.slot_count, item.id}
    end)
  end
end
