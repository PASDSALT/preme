defmodule Preme.Templates.MeaningDump.ByAbility do
  @moduledoc """
  Deterministic `--by-ability` meaning-review dump generator for auditing
  compiled abilities without repeating shared abilities across templates.

  Deduplicates matched abilities by `{normalized_text, semantic_ir_fingerprint}`
  so each distinct ability is reviewed once instead of once per template it uses:
    * `index.md` — summary counts, ability-file table, CR 607.2a warnings,
      non-compiling and unknown cards, and either an inline card index (when it
      fits within `max_file_bytes`) or links to sharded `cards/cards_NN.md`
      files;
    * `abilities/<group>_NN.md` — related abilities grouped into 11 ability
      families and packed under `max_file_bytes` (default `120_000` bytes),
      listing each file's referenced templates (pattern and raw IR) once at the
      top of the file;
    * `cards/cards_NN.md` — (when the card index exceeds `max_file_bytes`) every
      requested card with its Foundations flag, full Oracle text, rulings,
      CR 607.2a warnings, CR 305.6 intrinsic land abilities, and the stable
      entry IDs (`ab_<12hex>`) of its abilities.

  Emits zero timestamps, zero elapsed durations, and zero absolute paths so two
  runs on the same input always produce byte-for-byte identical output.
  """

  alias Preme.CardPool
  alias Preme.Templates.Fingerprint
  alias Preme.Templates.Loader.Library
  alias Preme.Templates.Matcher
  alias Preme.Templates.MeaningDump.Analysis
  alias Preme.Templates.MeaningDump.Markdown
  alias Preme.Templates.RuntimeSemantics

  @default_max_file_bytes 120_000
  @default_context_card_cutoff 5
  @header_byte_reserve 512

  @section_order %{
    abilities: 0,
    prefixes: 1,
    clauses: 2,
    subjects: 3,
    subject_parts: 4,
    subject_combinators: 5,
    keywords: 6,
    matcher: 7
  }

  @group_order %{
    "keywords" => 0,
    "enchant_and_equip" => 1,
    "static" => 2,
    "replacement_and_prevention" => 3,
    "activated_mana" => 4,
    "activated_loyalty" => 5,
    "activated" => 6,
    "triggered" => 7,
    "spell" => 8,
    "modal" => 9,
    "other" => 10
  }

  @typedoc "A deduplicated `{normalized_text, semantic_ir}` review entry with stable ID `ab_<12hex>`."
  @type ability_entry :: %{
          id: String.t(),
          group: String.t(),
          sort_key: tuple(),
          normalized: String.t(),
          semantic_fp: String.t(),
          raw_variants: [%{raw: String.t(), count: pos_integer()}],
          own_ids: [String.t()],
          subject_ids: [String.t()],
          nested_ids: [String.t()],
          all_template_ids: [String.t()],
          line_template_ids: %{optional(pos_integer()) => [String.t()]},
          subject_breakdowns: [map()],
          compiled: map(),
          runtime_semantics: RuntimeSemantics.t(),
          extra_runtime_semantics: [{String.t(), RuntimeSemantics.t()}],
          cards: [map()],
          card_count: non_neg_integer(),
          ability_count: non_neg_integer()
        }

  @typedoc "One rendered `abilities/<group>[_NN].md` output shard packed under `max_file_bytes`."
  @type ability_file :: %{
          filename: String.t(),
          rel_path: String.t(),
          group: String.t(),
          part: pos_integer(),
          total_parts: pos_integer(),
          template_ids: [String.t()],
          entries: [ability_entry()],
          content: String.t(),
          bytes: non_neg_integer()
        }

  @typedoc "One rendered `cards/cards_NN.md` card-index shard generated when the card index does not fit inline."
  @type card_index_file :: %{
          filename: String.t(),
          rel_path: String.t(),
          part: pos_integer(),
          total_parts: pos_integer(),
          first_card: String.t(),
          last_card: String.t(),
          card_count: non_neg_integer(),
          content: String.t(),
          bytes: non_neg_integer()
        }

  @typedoc "Complete `--by-ability` dump bundle returned by `build/4`."
  @type dump :: %{
          mode: :by_ability,
          library_version: String.t(),
          library_digest: String.t(),
          max_file_bytes: pos_integer(),
          context_card_cutoff: non_neg_integer(),
          requested_count: non_neg_integer(),
          found_count: non_neg_integer(),
          compiling_count: non_neg_integer(),
          zero_template_count: non_neg_integer(),
          non_compiling_cards: [map()],
          unknown_cards: [String.t()],
          abilities_total: non_neg_integer(),
          abilities_matched: non_neg_integer(),
          abilities_unmatched: non_neg_integer(),
          entries: [ability_entry()],
          entry_file_by_id: %{optional(String.t()) => String.t()},
          ability_files: [ability_file()],
          card_records: [map()],
          card_index_files: [card_index_file()],
          inline_cards?: boolean(),
          exile_link_warnings: [map()],
          warnings_by_key: %{optional({String.t(), non_neg_integer(), pos_integer()}) => map()},
          index_content: String.t(),
          total_files: non_neg_integer(),
          total_bytes: non_neg_integer(),
          largest_file: {String.t(), non_neg_integer()}
        }

  @doc "Default maximum byte size per generated Markdown file (120 KB)."
  @spec default_max_file_bytes() :: pos_integer()
  def default_max_file_bytes, do: @default_max_file_bytes

  @doc "Default card-count cutoff for embedding full card Oracle text & rulings inside an entry."
  @spec default_context_card_cutoff() :: non_neg_integer()
  def default_context_card_cutoff, do: @default_context_card_cutoff

  @doc """
  Computes the stable, content-addressed entry ID (`ab_<12hex>`) for a distinct
  `{normalized_text, semantic_fp}` pair.
  """
  @spec stable_entry_id(String.t(), String.t()) :: String.t()
  def stable_entry_id(normalized, semantic_fp)
      when is_binary(normalized) and is_binary(semantic_fp) do
    digest =
      :crypto.hash(:sha256, :erlang.term_to_binary({normalized, semantic_fp}))
      |> Base.encode16(case: :lower)
      |> binary_part(0, 12)

    "ab_" <> digest
  end

  @doc """
  Builds a deterministic `--by-ability` dump structure for `card_names` against
  `pool` and `library`.

  Options:
    * `:foundations_ids` — `MapSet` of Foundations `oracle_id`s
    * `:pool_meta` — map from `oracle_id` to `%{in_fdn: boolean(), rulings: [...]}`
    * `:max_file_bytes` — target maximum bytes per file (default `120_000`)
    * `:context_card_cutoff` — max distinct cards on an entry to embed full card
      Oracle text & rulings inline (default `5`)
  """
  @spec build([String.t()], CardPool.t(), Library.t(), keyword()) :: dump()
  def build(card_names, %CardPool{} = pool, %Library{} = library, opts \\ [])
      when is_list(card_names) do
    fdn_ids = Keyword.get(opts, :foundations_ids, MapSet.new())
    pool_meta = Keyword.get(opts, :pool_meta, %{})
    max_file_bytes = Keyword.get(opts, :max_file_bytes, @default_max_file_bytes)
    context_cutoff = Keyword.get(opts, :context_card_cutoff, @default_context_card_cutoff)

    %{
      found: found_cards,
      unknown: unknown_cards,
      requested_count: requested_count,
      catalog: catalog,
      warnings: warnings,
      warnings_by_key: warnings_by_key
    } =
      Analysis.prepare(card_names, pool, library, fdn_ids, pool_meta)

    {entries, card_entry_map} = build_entries(found_cards, warnings_by_key)

    ability_files =
      pack_ability_files(entries, catalog, warnings_by_key, max_file_bytes, context_cutoff)

    entry_file_by_id =
      for f <- ability_files, e <- f.entries, into: %{} do
        {e.id, f.rel_path}
      end

    card_records = build_card_records(found_cards, card_entry_map, entry_file_by_id, warnings)
    non_compiling = build_non_compiling_cards(found_cards)
    {ab_total, ab_matched, ab_unmatched} = Analysis.sum_ability_counts(found_cards)

    zero_template_count =
      Enum.count(found_cards, &(&1.result.compiles? and &1.result.abilities_total == 0))

    base_meta = %{
      library_version: library.library_version,
      library_digest: library.digest,
      max_file_bytes: max_file_bytes,
      context_card_cutoff: context_cutoff,
      requested_count: requested_count,
      found_count: length(found_cards),
      compiling_count: length(found_cards) - length(non_compiling),
      zero_template_count: zero_template_count,
      non_compiling_cards: non_compiling,
      unknown_cards: unknown_cards,
      abilities_total: ab_total,
      abilities_matched: ab_matched,
      abilities_unmatched: ab_unmatched,
      entries: entries,
      entry_file_by_id: entry_file_by_id,
      ability_files: ability_files,
      card_records: card_records,
      exile_link_warnings: warnings,
      warnings_by_key: warnings_by_key
    }

    {index_content, card_index_files, inline_cards?} =
      render_index_and_card_files(base_meta, max_file_bytes)

    all_file_sizes =
      [{"index.md", byte_size(index_content)}] ++
        Enum.map(ability_files, &{&1.rel_path, &1.bytes}) ++
        Enum.map(card_index_files, &{&1.rel_path, &1.bytes})

    total_bytes = Enum.reduce(all_file_sizes, 0, fn {_p, b}, acc -> acc + b end)
    largest_file = Enum.max_by(all_file_sizes, &elem(&1, 1))

    base_meta
    |> Map.put(:mode, :by_ability)
    |> Map.put(:card_index_files, card_index_files)
    |> Map.put(:inline_cards?, inline_cards?)
    |> Map.put(:index_content, index_content)
    |> Map.put(:total_files, length(all_file_sizes))
    |> Map.put(:total_bytes, total_bytes)
    |> Map.put(:largest_file, largest_file)
  end

  @doc """
  Writes `index.md`, `abilities/*.md`, and (when sharded) `cards/*.md` under
  `out_dir`, clearing stale markdown files first so re-running is deterministic.
  """
  @spec write(dump(), Path.t()) :: :ok
  def write(%{mode: :by_ability} = dump, out_dir) when is_binary(out_dir) do
    abilities_out = Path.join(out_dir, "abilities")
    cards_out = Path.join(out_dir, "cards")

    File.mkdir_p!(abilities_out)
    clear_stale_markdown(abilities_out)

    if File.dir?(cards_out) do
      clear_stale_markdown(cards_out)
    end

    File.write!(Path.join(out_dir, "index.md"), dump.index_content)

    Enum.each(dump.ability_files, fn f ->
      File.write!(Path.join(out_dir, f.rel_path), f.content)
    end)

    if dump.card_index_files != [] do
      File.mkdir_p!(cards_out)

      Enum.each(dump.card_index_files, fn f ->
        File.write!(Path.join(out_dir, f.rel_path), f.content)
      end)
    end

    :ok
  end

  # --- Card Analysis & Entry Aggregation ---

  defp build_entries(found_cards, _warnings_by_key) do
    {grouped, card_entry_map} =
      Enum.reduce(found_cards, {%{}, %{}}, fn card_entry, acc ->
        accumulate_card_entries(card_entry, acc)
      end)

    entries =
      grouped
      |> Enum.map(fn {{normalized, sem_fp}, occs} ->
        finalize_entry(normalized, sem_fp, occs)
      end)
      |> Enum.sort_by(& &1.sort_key)

    {entries, card_entry_map}
  end

  defp accumulate_card_entries(
         %{faces: faces, result: res, pool_meta: card_meta},
         {grouped_acc, card_map_acc}
       ) do
    res.abilities
    |> Enum.filter(& &1.matched?)
    |> Enum.reduce({grouped_acc, card_map_acc}, fn ab, {g_acc, c_acc} ->
      sem_fp = Fingerprint.ir_hash(Analysis.strip_line_metadata(ab.compiled, true))
      entry_id = stable_entry_id(ab.normalized, sem_fp)

      face = Enum.at(faces, ab.face_index) || %{}
      type_line = Map.get(face, "type_line") || ""
      {face_types, face_subtypes} = Analysis.parse_face_types_and_subtypes(face, res.layout)
      runtime_sem = RuntimeSemantics.analyze_ability(ab.compiled, subtypes: face_subtypes)

      occ = %{
        entry_id: entry_id,
        oracle_id: res.oracle_id,
        card_name: res.name,
        compiles?: res.compiles?,
        in_fdn: card_meta.in_fdn,
        rulings: card_meta.rulings,
        layout: res.layout,
        face_index: ab.face_index,
        face_name: ab.face_name,
        type_line: type_line,
        faces: faces,
        face_types: face_types,
        face_subtypes: face_subtypes,
        line: ab.line,
        raw: ab.raw,
        normalized: ab.normalized,
        own_ids: ab.template_ids |> Enum.map(&Matcher.normalize_template_id/1) |> Enum.uniq(),
        subject_ids:
          ab.subject_template_ids |> Enum.map(&Matcher.normalize_template_id/1) |> Enum.uniq(),
        nested_ids:
          ab.nested_template_ids |> Enum.map(&Matcher.normalize_template_id/1) |> Enum.uniq(),
        line_template_ids: Map.get(ab, :line_template_ids, %{}),
        subject_breakdowns: Map.get(ab, :subject_breakdowns, []),
        compiled: ab.compiled,
        runtime_semantics: runtime_sem
      }

      key = {ab.normalized, sem_fp}
      g_next = Map.update(g_acc, key, [occ], &[occ | &1])

      c_item = %{face_index: ab.face_index, line: ab.line, entry_id: entry_id}
      c_next = Map.update(c_acc, res.oracle_id, [c_item], &[c_item | &1])

      {g_next, c_next}
    end)
  end

  defp finalize_entry(normalized, sem_fp, occs) do
    sorted_occs =
      Enum.sort_by(occs, fn o -> {o.card_name, o.oracle_id, o.face_index, o.line} end)

    rep = hd(sorted_occs)
    entry_id = rep.entry_id

    raw_variants =
      sorted_occs
      |> Enum.group_by(& &1.raw)
      |> Enum.map(fn {raw, list} -> %{raw: raw, count: length(list)} end)
      |> Enum.sort_by(&{-&1.count, &1.raw})

    canonical_compiled = Analysis.strip_line_metadata(rep.compiled, false)
    canonical_line_ids = normalize_entry_line_ids(rep.line_template_ids, rep.line)

    all_tids =
      (rep.own_ids ++ rep.subject_ids ++ rep.nested_ids)
      |> Enum.uniq()
      |> Enum.sort()

    # Check if any card in the entry has different runtime semantics (e.g., subtype-sensitive CR 113.6m)
    rep_sem_fp = Fingerprint.ir_hash(rep.runtime_semantics)

    extra_sem =
      sorted_occs
      |> Enum.reject(&(Fingerprint.ir_hash(&1.runtime_semantics) == rep_sem_fp))
      |> Enum.uniq_by(&Fingerprint.ir_hash(&1.runtime_semantics))
      |> Enum.map(&{&1.card_name, &1.runtime_semantics})

    group = classify_entry_group(canonical_compiled, rep.own_ids, rep.runtime_semantics)
    primary_tid = List.first(rep.own_ids) || ""
    card_count = sorted_occs |> Enum.map(& &1.oracle_id) |> Enum.uniq() |> length()

    sort_key =
      {
        Map.get(@group_order, group, 99),
        group,
        primary_tid,
        rep.own_ids,
        rep.subject_ids,
        normalized,
        entry_id
      }

    %{
      id: entry_id,
      group: group,
      sort_key: sort_key,
      normalized: normalized,
      semantic_fp: sem_fp,
      raw_variants: raw_variants,
      own_ids: rep.own_ids,
      subject_ids: rep.subject_ids,
      nested_ids: rep.nested_ids,
      all_template_ids: all_tids,
      line_template_ids: canonical_line_ids,
      subject_breakdowns: rep.subject_breakdowns,
      compiled: canonical_compiled,
      runtime_semantics: rep.runtime_semantics,
      extra_runtime_semantics: extra_sem,
      cards: sorted_occs,
      card_count: card_count,
      ability_count: length(sorted_occs)
    }
  end

  defp normalize_entry_line_ids(line_map, base_line)
       when is_map(line_map) and map_size(line_map) > 0 do
    line_map
    |> Enum.sort_by(&elem(&1, 0))
    |> Map.new(fn {ln, ids} -> {ln - base_line + 1, ids} end)
  end

  defp normalize_entry_line_ids(_, _), do: %{}

  defp classify_entry_group(%{modes: modes}, _own_ids, _runtime_sem) when is_list(modes),
    do: "modal"

  defp classify_entry_group(%{kind: :keyword}, _own_ids, _runtime_sem), do: "keywords"
  defp classify_entry_group(%{kind: :enchant}, _own_ids, _runtime_sem), do: "enchant_and_equip"
  defp classify_entry_group(%{equip?: true}, _own_ids, _runtime_sem), do: "enchant_and_equip"

  defp classify_entry_group(%{kind: k}, _own_ids, _runtime_sem)
       when k in [:static, :static_group],
       do: "static"

  defp classify_entry_group(%{kind: k}, _own_ids, _runtime_sem)
       when k in [:replacement, :prevention],
       do: "replacement_and_prevention"

  defp classify_entry_group(%{kind: :activated}, _own_ids, runtime_sem),
    do: classify_activated_group(runtime_sem)

  defp classify_entry_group(%{kind: :triggered}, _own_ids, _runtime_sem), do: "triggered"
  defp classify_entry_group(%{kind: :spell}, _own_ids, _runtime_sem), do: "spell"
  defp classify_entry_group(_compiled, _own_ids, _runtime_sem), do: "other"

  defp classify_activated_group(%{activated: %{mana_ability?: true}}), do: "activated_mana"
  defp classify_activated_group(%{activated: %{loyalty_ability?: true}}), do: "activated_loyalty"
  defp classify_activated_group(_), do: "activated"

  # --- Packing Ability Files Under max_file_bytes ---

  defp pack_ability_files(entries, catalog, warnings_by_key, max_file_bytes, context_cutoff) do
    template_blocks =
      entries
      |> Enum.flat_map(& &1.all_template_ids)
      |> Enum.uniq()
      |> Map.new(fn tid ->
        block = render_template_reference_block(tid, catalog)
        {tid, {block, byte_size(block) + 2}}
      end)

    entry_blocks =
      Map.new(entries, fn e ->
        block = render_entry_block(e, warnings_by_key, context_cutoff)
        {e.id, {block, byte_size(block) + 2}}
      end)

    entries
    |> Enum.chunk_by(& &1.group)
    |> Enum.flat_map(fn group_entries ->
      group = hd(group_entries).group

      pack_group_files(
        group,
        group_entries,
        template_blocks,
        entry_blocks,
        catalog,
        max_file_bytes
      )
    end)
  end

  defp pack_group_files(
         group,
         group_entries,
         template_blocks,
         entry_blocks,
         catalog,
         max_file_bytes
       ) do
    chunks =
      group_entries
      |> Enum.reduce([], fn entry, chunks_acc ->
        add_entry_to_chunks(entry, chunks_acc, template_blocks, entry_blocks, max_file_bytes)
      end)
      |> Enum.reverse()

    total_parts = length(chunks)

    chunks
    |> Enum.with_index(1)
    |> Enum.map(fn {chunk, part_idx} ->
      entries_in_part = Enum.reverse(chunk.entries_rev)

      sorted_tids =
        chunk.tids
        |> MapSet.to_list()
        |> Enum.sort_by(fn tid ->
          meta = lookup_template_meta(tid, catalog)
          {Map.get(@section_order, meta.section, 99), tid}
        end)

      filename = format_part_filename(group, part_idx, total_parts)
      rel_path = "abilities/" <> filename

      content =
        render_ability_file_content(
          group,
          part_idx,
          total_parts,
          entries_in_part,
          sorted_tids,
          template_blocks,
          entry_blocks
        )

      %{
        filename: filename,
        rel_path: rel_path,
        group: group,
        part: part_idx,
        total_parts: total_parts,
        template_ids: sorted_tids,
        entries: entries_in_part,
        content: content,
        bytes: byte_size(content)
      }
    end)
  end

  defp add_entry_to_chunks(entry, [], template_blocks, entry_blocks, _max_bytes) do
    [start_chunk(entry, template_blocks, entry_blocks)]
  end

  defp add_entry_to_chunks(entry, [cur | rest], template_blocks, entry_blocks, max_bytes) do
    {_eblock, e_bytes} = Map.fetch!(entry_blocks, entry.id)

    new_tids =
      Enum.reject(entry.all_template_ids, &MapSet.member?(cur.tids, &1))

    added_tmpl_bytes =
      Enum.reduce(new_tids, 0, fn tid, acc ->
        {_tb, tb_bytes} = Map.fetch!(template_blocks, tid)
        acc + tb_bytes
      end)

    projected = cur.bytes + added_tmpl_bytes + e_bytes

    if projected > max_bytes do
      [start_chunk(entry, template_blocks, entry_blocks), cur | rest]
    else
      updated = %{
        entries_rev: [entry | cur.entries_rev],
        tids: Enum.reduce(new_tids, cur.tids, &MapSet.put(&2, &1)),
        bytes: projected
      }

      [updated | rest]
    end
  end

  defp start_chunk(entry, template_blocks, entry_blocks) do
    {_eblock, e_bytes} = Map.fetch!(entry_blocks, entry.id)
    tids = MapSet.new(entry.all_template_ids)

    tmpl_bytes =
      Enum.reduce(tids, 0, fn tid, acc ->
        {_tb, tb_bytes} = Map.fetch!(template_blocks, tid)
        acc + tb_bytes
      end)

    %{
      entries_rev: [entry],
      tids: tids,
      bytes: @header_byte_reserve + tmpl_bytes + e_bytes
    }
  end

  defp format_part_filename(group, _part, 1), do: "#{group}.md"

  defp format_part_filename(group, part, _total) do
    pad = part |> Integer.to_string() |> String.pad_leading(2, "0")
    "#{group}_#{pad}.md"
  end

  # --- Card Records & Index / Card-Shard Rendering ---

  defp build_card_records(found_cards, card_entry_map, entry_file_by_id, warnings) do
    warnings_by_oid = Enum.group_by(warnings, & &1.oracle_id)

    found_cards
    |> Enum.map(fn %{faces: faces, result: res, pool_meta: card_meta} ->
      face0 = List.first(faces) || %{}
      {types, subtypes} = Analysis.parse_face_types_and_subtypes(face0, res.layout)
      intrinsic = RuntimeSemantics.intrinsic_land_abilities(types, subtypes)

      entry_refs =
        card_entry_map
        |> Map.get(res.oracle_id, [])
        |> Enum.sort_by(&{&1.face_index, &1.line})
        |> Enum.map(fn ref ->
          Map.put(ref, :file, Map.get(entry_file_by_id, ref.entry_id))
        end)

      %{
        oracle_id: res.oracle_id,
        name: res.name,
        layout: res.layout,
        compiles?: res.compiles?,
        in_fdn: card_meta.in_fdn,
        rulings: card_meta.rulings,
        faces: faces,
        type_line: Map.get(face0, "type_line") || "",
        mana_cost: Map.get(face0, "mana_cost") || "",
        stats: Markdown.format_face_stats(face0),
        abilities_total: res.abilities_total,
        entry_refs: entry_refs,
        intrinsic_land_abilities: intrinsic,
        warnings: Map.get(warnings_by_oid, res.oracle_id, [])
      }
    end)
    |> Enum.sort_by(&{&1.name, &1.oracle_id})
  end

  defp render_index_and_card_files(meta, max_file_bytes) do
    inline_blocks =
      Enum.map(meta.card_records, fn c ->
        block = render_card_index_entry(c, "")
        {c, block, byte_size(block) + 2}
      end)

    inline_cards_md =
      case inline_blocks do
        [] -> "## Cards\n\nNone."
        list -> "## Cards (#{length(list)})\n\n" <> Enum.map_join(list, "\n\n", &elem(&1, 1))
      end

    inline_index = render_index_document(meta, inline_cards_md, [])

    if byte_size(inline_index) <= max_file_bytes do
      {inline_index, [], true}
    else
      shard_blocks =
        Enum.map(meta.card_records, fn c ->
          block = render_card_index_entry(c, "../")
          {c, block, byte_size(block) + 2}
        end)

      card_files = pack_card_index_files(shard_blocks, max_file_bytes)
      sharded_section = render_card_shards_table(card_files)
      sharded_index = render_index_document(meta, sharded_section, card_files)
      {sharded_index, card_files, false}
    end
  end

  defp pack_card_index_files(card_blocks, max_file_bytes) do
    chunks =
      card_blocks
      |> Enum.reduce([], &add_card_block_to_chunks(&1, &2, max_file_bytes))
      |> Enum.reverse()

    total_parts = length(chunks)

    chunks
    |> Enum.with_index(1)
    |> Enum.map(&finalize_card_index_chunk(&1, total_parts))
  end

  defp add_card_block_to_chunks({card, block, b_bytes}, [], _max_file_bytes) do
    [%{items_rev: [{card, block}], bytes: @header_byte_reserve + b_bytes}]
  end

  defp add_card_block_to_chunks({card, block, b_bytes}, [cur | rest], max_file_bytes) do
    if cur.bytes + b_bytes > max_file_bytes do
      [%{items_rev: [{card, block}], bytes: @header_byte_reserve + b_bytes}, cur | rest]
    else
      [%{items_rev: [{card, block} | cur.items_rev], bytes: cur.bytes + b_bytes} | rest]
    end
  end

  defp finalize_card_index_chunk({chunk, idx}, total_parts) do
    items = Enum.reverse(chunk.items_rev)
    first_name = items |> hd() |> elem(0) |> Map.fetch!(:name)
    last_name = items |> List.last() |> elem(0) |> Map.fetch!(:name)
    pad = idx |> Integer.to_string() |> String.pad_leading(2, "0")
    filename = "cards_#{pad}.md"
    rel_path = "cards/" <> filename

    header =
      [
        "# Card Index (Part #{idx} of #{total_parts})",
        "",
        "- **Range:** #{first_name} — #{last_name}",
        "- **Cards in file:** #{length(items)}",
        "- **Review rule:** a card counts as reviewed when every entry ID listed under it has been reviewed (and any CR 305.6 intrinsic land abilities / zero-template card details checked).",
        "",
        "---"
      ]
      |> Enum.join("\n")

    body = Enum.map_join(items, "\n\n", &elem(&1, 1))
    content = header <> "\n\n" <> body <> "\n"

    %{
      filename: filename,
      rel_path: rel_path,
      part: idx,
      total_parts: total_parts,
      first_card: first_name,
      last_card: last_name,
      card_count: length(items),
      content: content,
      bytes: byte_size(content)
    }
  end

  # --- Markdown Rendering ---

  defp render_index_document(meta, cards_section, card_files) do
    sections =
      [
        render_index_header(meta, card_files),
        render_ability_files_table(meta.ability_files),
        cards_section,
        Markdown.render_exile_warnings_section(meta.exile_link_warnings),
        render_non_compiling_section(meta.non_compiling_cards),
        Markdown.render_unknown_cards_section(meta.unknown_cards)
      ]
      |> Enum.reject(&(&1 == ""))

    Enum.join(sections, "\n\n") <> "\n"
  end

  defp render_index_header(meta, card_files) do
    cards_note =
      if card_files == [] do
        "inline below"
      else
        "#{length(card_files)} file(s) under `cards/`"
      end

    [
      "# Meaning-Review Dump Index (By Distinct Ability)",
      "",
      "- **Mode:** `--by-ability` (one entry per distinct `{normalized text, compiled IR}`; max file size target: #{meta.max_file_bytes} bytes; inline card context cutoff: <= #{meta.context_card_cutoff} card(s))",
      "- **Template library:** v#{meta.library_version} (`#{meta.library_digest}`)",
      "- **Cards:** #{meta.requested_count} requested, #{meta.found_count} found in pool, #{meta.compiling_count} compile in full (#{meta.zero_template_count} with no template abilities), #{length(meta.non_compiling_cards)} do not compile in full, #{length(meta.unknown_cards)} unknown",
      "- **Abilities:** #{meta.abilities_matched} matched, #{meta.abilities_unmatched} unmatched (#{meta.abilities_total} total) -> **#{length(meta.entries)} distinct ability entries** across **#{length(meta.ability_files)} ability file(s)**",
      "- **Card index:** #{cards_note}",
      "- **CR 607.2a linked-exile warnings:** #{length(meta.exile_link_warnings)}",
      "- **Grouping:** entries are grouped by ability family (`keywords`, `enchant_and_equip`, `static`, `replacement_and_prevention`, `activated_mana`, `activated_loyalty`, `activated`, `triggered`, `spell`, `modal`, `other`) and sorted within each group by primary template ID, full template IDs, subject IDs, and normalized text so related abilities sit side by side."
    ]
    |> Enum.join("\n")
  end

  defp render_ability_files_table([]) do
    "## Ability Files\n\nNone."
  end

  defp render_ability_files_table(files) do
    rows =
      Enum.map(files, fn f ->
        ab_count = Enum.reduce(f.entries, 0, &(&1.ability_count + &2))

        card_count =
          f.entries
          |> Enum.flat_map(&Enum.map(&1.cards, fn c -> c.oracle_id end))
          |> Enum.uniq()
          |> length()

        "| [#{f.rel_path}](#{f.rel_path}) | `#{f.group}` | #{length(f.entries)} | #{ab_count} | #{card_count} | #{length(f.template_ids)} | #{f.bytes} |"
      end)

    ([
       "## Ability Files (#{length(files)})",
       "",
       "| File | Group | Entries | Ability Occurrences | Cards | Templates | Bytes |",
       "| --- | --- | ---: | ---: | ---: | ---: | ---: |"
     ] ++ rows)
    |> Enum.join("\n")
  end

  defp render_card_shards_table(card_files) do
    rows =
      Enum.map(card_files, fn f ->
        "| [#{f.rel_path}](#{f.rel_path}) | #{f.first_card} — #{f.last_card} | #{f.card_count} | #{f.bytes} |"
      end)

    ([
       "## Card Index Files (#{length(card_files)})",
       "",
       "Every requested card appears below with its Foundations flag (`in_fdn`), full Oracle text, official rulings, CR 607.2a warnings, CR 305.6 intrinsic land abilities, and the stable entry IDs of its abilities. A card counts as reviewed when all of its listed entry IDs have been reviewed.",
       "",
       "| File | Card Range | Cards | Bytes |",
       "| --- | --- | ---: | ---: |"
     ] ++ rows)
    |> Enum.join("\n")
  end

  defp render_ability_file_content(
         group,
         part_idx,
         total_parts,
         entries,
         sorted_tids,
         template_blocks,
         entry_blocks
       ) do
    part_label = if total_parts > 1, do: " (Part #{part_idx} of #{total_parts})", else: ""

    header =
      [
        "# Distinct Abilities: `#{group}`#{part_label}",
        "",
        "- **Distinct entries in file:** #{length(entries)}",
        "- **Templates used in file:** #{length(sorted_tids)}"
      ]
      |> Enum.join("\n")

    tmpls_body =
      case sorted_tids do
        [] ->
          "## Templates Used in This File\n\nNone."

        tids ->
          blocks = Enum.map(tids, fn tid -> elem(Map.fetch!(template_blocks, tid), 0) end)
          "## Templates Used in This File (#{length(tids)})\n\n" <> Enum.join(blocks, "\n\n")
      end

    entries_body =
      Enum.map_join(entries, "\n\n", fn e -> elem(Map.fetch!(entry_blocks, e.id), 0) end)

    header <> "\n\n---\n\n" <> tmpls_body <> "\n\n---\n\n## Entries\n\n" <> entries_body <> "\n"
  end

  defp render_template_reference_block(tid, catalog) do
    meta = lookup_template_meta(tid, catalog)
    extra_line = if meta.extra, do: " (#{meta.extra})", else: ""

    targets_block =
      if meta.raw_targets != [] do
        ["- **Targets:** `#{Markdown.compact_term(meta.raw_targets)}`"]
      else
        []
      end

    ([
       "### `#{meta.id}` — #{Markdown.section_label(meta.section)}#{extra_line}",
       "- **Pattern:** `#{Markdown.collapse_newlines(meta.pattern)}`",
       "- **Template IR:** `#{Markdown.compact_term(meta.raw_ir)}`"
     ] ++ targets_block)
    |> Enum.join("\n")
  end

  defp render_entry_block(entry, warnings_by_key, context_cutoff) do
    title_preview =
      entry.normalized
      |> Markdown.collapse_newlines()
      |> truncate_preview(90)

    raw_lines = render_raw_variants(entry.raw_variants)
    norm_lines = render_text_field("Normalized", entry.normalized)
    per_line_ids = render_entry_per_line_ids(entry.line_template_ids)
    parsed_subjects = Markdown.format_parsed_subjects(entry.subject_breakdowns)

    extra_sem_lines =
      Enum.flat_map(entry.extra_runtime_semantics, fn {cname, sem} ->
        ["", "**Alternate runtime semantics (e.g. #{cname}):**"] ++
          RuntimeSemantics.format_markdown(sem)
      end)

    cards_lines = render_entry_cards(entry, warnings_by_key, context_cutoff)

    [
      "### `#{entry.id}` — #{title_preview}",
      "",
      "- **Semantic fingerprint:** `#{entry.semantic_fp}`",
      "- **Usage:** #{entry.ability_count} occurrence(s) across #{entry.card_count} card(s)",
      "- **Own template IDs:** #{Markdown.format_id_list(entry.own_ids)}",
      Markdown.optional_id_meta_line("Subject template IDs", entry.subject_ids),
      Markdown.optional_id_meta_line("Nested template IDs", entry.nested_ids),
      per_line_ids
    ]
    |> Enum.reject(&is_nil/1)
    |> Kernel.++(raw_lines)
    |> Kernel.++(norm_lines)
    |> Kernel.++(parsed_subjects)
    |> Kernel.++([
      "",
      "**Compiled IR:**",
      "```elixir",
      Markdown.pretty_term(entry.compiled),
      "```",
      ""
    ])
    |> Kernel.++(RuntimeSemantics.format_markdown(entry.runtime_semantics))
    |> Kernel.++(extra_sem_lines)
    |> Kernel.++(["" | cards_lines])
    |> Enum.join("\n")
  end

  defp render_raw_variants([%{raw: raw, count: _}]) do
    render_text_field("Raw", raw)
  end

  defp render_raw_variants(variants) do
    items =
      Enum.map(variants, fn %{raw: raw, count: cnt} ->
        suffix = if cnt > 1, do: " (×#{cnt})", else: ""
        "  - `#{Markdown.collapse_newlines(raw)}`#{suffix}"
      end)

    ["- **Distinct raw texts (#{length(variants)}):**" | items]
  end

  defp render_entry_per_line_ids(line_map) when is_map(line_map) and map_size(line_map) > 0 do
    formatted =
      line_map
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map_join("; ", fn {ln, ids} -> "line #{ln}: #{Markdown.format_id_list(ids)}" end)

    "- **Per-line template IDs:** #{formatted}"
  end

  defp render_entry_per_line_ids(_), do: nil

  defp render_entry_cards(entry, warnings_by_key, context_cutoff) do
    if entry.card_count <= context_cutoff do
      header = "**Cards (#{entry.card_count}, full context included):**"

      blocks =
        entry.cards
        |> Enum.group_by(& &1.oracle_id)
        |> Map.values()
        |> Enum.sort_by(&{hd(&1).card_name, hd(&1).oracle_id})
        |> Enum.map(&render_entry_card_with_context(&1, warnings_by_key))

      [header, "" | Enum.intersperse(blocks, "")]
    else
      header = "**Cards (#{entry.card_count}; full Oracle text & rulings in card index):**"
      rows = Enum.map(entry.cards, &render_compact_card_row(&1, warnings_by_key))
      [header | rows]
    end
  end

  defp render_compact_card_row(c, warnings_by_key) do
    fdn = if c.in_fdn, do: " `[FDN]`", else: ""

    warn =
      if Map.has_key?(warnings_by_key, {c.oracle_id, c.face_index, c.line}),
        do: " **[CR 607.2a]**",
        else: ""

    "- **#{c.card_name}** (#{c.type_line}; face #{c.face_index}, line #{c.line})#{fdn}#{warn}"
  end

  defp render_entry_card_with_context(occs, warnings_by_key) do
    c = hd(occs)
    locs = Enum.map_join(occs, ", ", &"face #{&1.face_index} line #{&1.line}")
    badge = if c.compiles?, do: "", else: " [DOES NOT COMPILE IN FULL]"

    warn_lines =
      Enum.flat_map(occs, fn o ->
        case Map.fetch(warnings_by_key, {o.oracle_id, o.face_index, o.line}) do
          {:ok, w} ->
            refs =
              Enum.map_join(
                w.referencing_lines,
                "; ",
                &"line #{&1.line}: #{Markdown.collapse_newlines(&1.normalized)}"
              )

            [
              "> **CR 607.2a warning (face #{o.face_index}, line #{o.line}):** unlinked exile on a face whose other paragraph(s) reference exiled cards (#{refs})."
            ]

          :error ->
            []
        end
      end)

    ([
       "- **#{c.card_name}** (#{c.type_line}; #{locs})#{badge} — `in_fdn`: #{c.in_fdn}"
     ] ++
       Enum.map(Markdown.format_rulings_lines(c.rulings), &("  " <> &1)) ++
       Enum.map(warn_lines, &("  " <> &1)) ++
       [
         "  **Full Oracle text:**",
         "  ```text",
         indent_block(Markdown.format_full_oracle_text(c.faces), "  "),
         "  ```"
       ])
    |> Enum.join("\n")
  end

  defp render_card_index_entry(c, rel_prefix) do
    badge = if c.compiles?, do: "", else: " [DOES NOT COMPILE IN FULL]"

    entries_line =
      format_card_entry_refs(c.entry_refs, c.compiles?, c.abilities_total, rel_prefix)

    warn_lines =
      Enum.map(c.warnings, fn w ->
        refs =
          Enum.map_join(
            w.referencing_lines,
            "; ",
            &"line #{&1.line}: `#{Markdown.collapse_newlines(&1.normalized)}`"
          )

        "- **CR 607.2a warning (face #{w.face_index}, line #{w.line}):** `#{Markdown.collapse_newlines(w.normalized)}` (references: #{refs})"
      end)

    synth_lines =
      case c.intrinsic_land_abilities do
        [] ->
          []

        items ->
          texts = Enum.map_join(items, "; ", &"`#{&1.ability.text}`")
          ["- **CR 305.6 intrinsic land abilities:** #{texts}"]
      end

    [
      "### #{c.name}#{badge}",
      "",
      "- **Oracle ID:** `#{c.oracle_id}`",
      "- **Foundations (`in_fdn`):** #{Markdown.format_fdn_flag(c.in_fdn)}",
      "- **Type line:** #{c.type_line}",
      Markdown.optional_meta_line("Mana cost", c.mana_cost, &"`#{&1}`"),
      Markdown.optional_meta_line("Stats", c.stats, & &1),
      entries_line
    ]
    |> Enum.reject(&is_nil/1)
    |> Kernel.++(synth_lines)
    |> Kernel.++(Markdown.format_rulings_lines(c.rulings))
    |> Kernel.++(warn_lines)
    |> Kernel.++([
      "",
      "**Full Oracle text:**",
      "```text",
      Markdown.format_full_oracle_text(c.faces),
      "```"
    ])
    |> Enum.join("\n")
  end

  defp format_card_entry_refs([], true, 0, _rel_prefix) do
    "- **Ability entry IDs:** (none — zero template abilities)"
  end

  defp format_card_entry_refs([], false, 0, _rel_prefix) do
    "- **Ability entry IDs:** (none — does not compile in full)"
  end

  defp format_card_entry_refs([], _compiles?, total, _rel_prefix) do
    "- **Ability entry IDs:** (none — #{total} unmatched ability(ies))"
  end

  defp format_card_entry_refs(refs, _compiles?, _total, rel_prefix) do
    formatted = Enum.map_join(refs, ", ", &format_one_entry_ref(&1, rel_prefix))
    "- **Ability entry IDs (#{length(refs)}):** #{formatted}"
  end

  defp format_one_entry_ref(r, rel_prefix) do
    link = if r.file, do: " ([#{r.file}](#{rel_prefix}#{r.file}))", else: ""
    "f#{r.face_index}:L#{r.line} `#{r.entry_id}`#{link}"
  end

  defp render_non_compiling_section([]) do
    "## Cards That Do Not Compile in Full\n\nNone."
  end

  defp render_non_compiling_section(cards) do
    lines =
      Enum.flat_map(cards, fn c ->
        header = "- **#{c.name}** (`#{c.oracle_id}`, layout `#{c.layout}`)"
        blockers = Enum.map(c.blockers, &"  - Blocker: `#{Markdown.compact_term(&1)}`")

        unmatched =
          Enum.map(c.unmatched_abilities, fn ab ->
            "  - Unmatched (face #{ab.face_index}, line #{ab.line}): raw=`#{Markdown.collapse_newlines(ab.raw)}` | normalized=`#{Markdown.collapse_newlines(ab.normalized)}`"
          end)

        [header | blockers ++ unmatched]
      end)

    (["## Cards That Do Not Compile in Full (#{length(cards)})", ""] ++ lines)
    |> Enum.join("\n")
  end

  # --- Helpers ---

  defp build_non_compiling_cards(found_cards) do
    found_cards
    |> Enum.reject(& &1.result.compiles?)
    |> Enum.map(fn %{result: res} ->
      unmatched =
        res.abilities
        |> Enum.reject(& &1.matched?)
        |> Enum.map(fn ab ->
          %{face_index: ab.face_index, line: ab.line, raw: ab.raw, normalized: ab.normalized}
        end)

      %{
        oracle_id: res.oracle_id,
        name: res.name,
        layout: res.layout,
        blockers: res.blockers,
        unmatched_abilities: unmatched
      }
    end)
    |> Enum.sort_by(&{&1.name, &1.oracle_id})
  end

  defp lookup_template_meta(tid, catalog) do
    Map.get(catalog, tid, %{
      id: tid,
      section: :matcher,
      pattern: "(uncataloged matcher tag)",
      raw_ir: nil,
      raw_targets: [],
      extra: nil
    })
  end

  defp render_text_field(label, text) do
    if String.contains?(text, "\n") do
      ["", "**#{label}:**", "```text", text, "```"]
    else
      ["- **#{label}:** `#{text}`"]
    end
  end

  defp truncate_preview(str, max_len) do
    if String.length(str) > max_len do
      String.slice(str, 0, max_len - 3) <> "..."
    else
      str
    end
  end

  defp indent_block(text, prefix) do
    text
    |> String.split("\n")
    |> Enum.map_join("\n", &(prefix <> &1))
  end

  defp clear_stale_markdown(dir) do
    dir
    |> Path.join("*.md")
    |> Path.wildcard()
    |> Enum.each(&File.rm!/1)
  end
end
