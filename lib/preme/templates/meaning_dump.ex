defmodule Preme.Templates.MeaningDump do
  @moduledoc """
  Deterministic meaning-review dump generator for auditing compiled card
  abilities against their Oracle text, official rulings, and runtime semantics.

  Given a list of card names, a `%Preme.CardPool{}`, and a
  `%Preme.Templates.Loader.Library{}`, `build/4` and `write/2` produce a
  template-grouped Markdown bundle:
    * `index.md` — templates ranked by ability count, compiling cards with no
      template abilities (including synthesized CR 305.6 intrinsic land mana
      abilities), CR 607.2a linked-exile warnings (shared with
      `Preme.Templates.DryRun`), cards that do not compile in full with all
      unmatched abilities and blockers, and unknown card names;
    * `templates/<file>.md` — one file per template ID used (in `:own`,
      `:subject`, or `:nested` roles), containing the template's pattern and raw
      IR (plus a distinct-phrases table for subject parts and combinators),
      followed by every matching ability among the input cards ordered by
      normalized text and compiled semantic IR.

  `build_by_ability/4` and `write_by_ability/2` expose the ability-deduplicated
  `--by-ability` format implemented in `Preme.Templates.MeaningDump.ByAbility`.

  Emits zero timestamps, zero elapsed durations, and zero absolute paths so two
  runs on the same input always produce identical bytes.
  """

  alias Preme.CardPool
  alias Preme.Templates.Fingerprint
  alias Preme.Templates.Loader.Library
  alias Preme.Templates.Matcher
  alias Preme.Templates.MeaningDump.Analysis
  alias Preme.Templates.MeaningDump.ByAbility
  alias Preme.Templates.MeaningDump.Markdown
  alias Preme.Templates.RuntimeSemantics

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

  @typedoc "Catalog metadata for a single template, keyword, subject part, or built-in matcher tag."
  @type template_meta :: %{
          id: String.t(),
          section: atom(),
          pattern: String.t(),
          raw_ir: term(),
          raw_targets: [term()],
          extra: String.t() | nil
        }

  @typedoc "Normalized official card ruling entry with cross-card sharing count."
  @type ruling_entry :: %{
          id: String.t(),
          text: String.t(),
          cards_sharing: non_neg_integer()
        }

  @typedoc "Per-card pool metadata loaded from `data/derived/pool.json`."
  @type pool_card_meta :: %{
          in_fdn: boolean(),
          rulings: [ruling_entry()]
        }

  @typedoc "A single matched ability occurrence annotated with roles, IR, rulings, and runtime semantics."
  @type ability_use :: %{
          oracle_id: String.t(),
          card_name: String.t(),
          compiles?: boolean(),
          in_fdn: boolean(),
          rulings: [ruling_entry()],
          layout: String.t(),
          face_index: non_neg_integer(),
          face_name: String.t(),
          faces: [map()],
          face_types: [atom()],
          face_subtypes: [String.t()],
          intrinsic_land_abilities: [%{ability: map(), semantics: RuntimeSemantics.t()}],
          line: pos_integer(),
          raw: String.t(),
          normalized: String.t(),
          roles: [atom()],
          own_ids: [String.t()],
          subject_ids: [String.t()],
          nested_ids: [String.t()],
          subject_breakdowns: [map()],
          line_template_ids: %{optional(pos_integer()) => [String.t()]},
          compiled: map(),
          runtime_semantics: RuntimeSemantics.t(),
          semantic_fp: String.t()
        }

  @typedoc "Aggregated review group for one template ID rendered to `templates/<filename>`."
  @type template_group :: %{
          id: String.t(),
          filename: String.t(),
          meta: template_meta(),
          abilities: [ability_use()],
          distinct_phrases: [map()],
          ability_count: non_neg_integer(),
          card_count: non_neg_integer(),
          role_counts: %{
            own: non_neg_integer(),
            subject: non_neg_integer(),
            nested: non_neg_integer()
          }
        }

  @typedoc "Complete template-grouped meaning-review dump returned by `build/4`."
  @type dump :: %{
          library_version: String.t(),
          library_digest: String.t(),
          requested_count: non_neg_integer(),
          found_count: non_neg_integer(),
          compiling_count: non_neg_integer(),
          zero_template_cards: [map()],
          non_compiling_cards: [map()],
          unknown_cards: [String.t()],
          abilities_total: non_neg_integer(),
          abilities_matched: non_neg_integer(),
          abilities_unmatched: non_neg_integer(),
          templates: [template_group()],
          exile_link_warnings: [map()],
          warnings_by_key: %{optional({String.t(), non_neg_integer(), pos_integer()}) => map()}
        }

  @doc """
  Loads per-card `in_fdn` and `rulings` (`id`, `text`, `cards_sharing`) indexed
  by `oracle_id` from `data/derived/pool.json` under `root`.
  """
  @spec load_pool_metadata(Path.t()) ::
          {:ok, %{optional(String.t()) => pool_card_meta()}} | {:error, term()}
  def load_pool_metadata(root \\ File.cwd!()) when is_binary(root) do
    path = Path.join([root, "data", "derived", "pool.json"])

    case File.read(path) do
      {:ok, bin} ->
        decoded = JSON.decode!(bin)

        meta_map =
          decoded
          |> Map.get("cards", [])
          |> Map.new(fn c ->
            oid = Map.fetch!(c, "oracle_id")

            {oid,
             %{
               in_fdn: Map.get(c, "in_fdn") == true,
               rulings: Analysis.normalize_rulings(Map.get(c, "rulings") || [])
             }}
          end)

        {:ok, meta_map}

      {:error, reason} ->
        {:error, {:pool_json_read_error, path, reason}}
    end
  end

  @doc """
  Reads card names from `path` (one per line, trimming whitespace, ignoring
  blank lines, deduplicating and sorting deterministically).
  """
  @spec read_card_names(Path.t()) :: {:ok, [String.t()]} | {:error, term()}
  def read_card_names(path) when is_binary(path) do
    case File.read(path) do
      {:ok, content} ->
        names =
          content
          |> String.split(~r/\r?\n/, trim: true)
          |> Enum.map(&String.trim/1)
          |> Enum.reject(&(&1 == ""))
          |> Enum.uniq()
          |> Enum.sort()

        {:ok, names}

      {:error, reason} ->
        {:error, {:names_file_read_error, path, reason}}
    end
  end

  @doc """
  Builds a deterministic template-grouped meaning-review dump structure for
  `card_names` against `pool` and `library`.

  Options:
    * `:foundations_ids` — `MapSet.t(String.t())` of Foundations `oracle_id`s
      (default empty)
    * `:pool_meta` — map from `oracle_id` to `pool_card_meta()` loaded via
      `load_pool_metadata/1` (default `%{}`)
  """
  @spec build([String.t()], CardPool.t(), Library.t(), keyword()) :: dump()
  def build(card_names, %CardPool{} = pool, %Library{} = library, opts \\ [])
      when is_list(card_names) do
    fdn_ids = Keyword.get(opts, :foundations_ids, MapSet.new())
    pool_meta = Keyword.get(opts, :pool_meta, %{})

    %{
      found: found_cards,
      unknown: unknown_cards,
      requested_count: requested_count,
      catalog: catalog,
      warnings: warnings,
      warnings_by_key: warnings_by_key
    } =
      Analysis.prepare(card_names, pool, library, fdn_ids, pool_meta)

    templates = build_template_groups(found_cards, catalog)

    zero_template_cards =
      found_cards
      |> Enum.filter(fn %{result: r} -> r.compiles? and r.abilities_total == 0 end)
      |> Enum.map(&build_zero_template_entry/1)
      |> Enum.sort_by(&{&1.name, &1.oracle_id})

    non_compiling =
      found_cards
      |> Enum.reject(& &1.result.compiles?)
      |> Enum.map(&build_non_compiling_entry/1)
      |> Enum.sort_by(&{&1.name, &1.oracle_id})

    {ab_total, ab_matched, ab_unmatched} = Analysis.sum_ability_counts(found_cards)

    %{
      library_version: library.library_version,
      library_digest: library.digest,
      requested_count: requested_count,
      found_count: length(found_cards),
      compiling_count: length(found_cards) - length(non_compiling),
      zero_template_cards: zero_template_cards,
      non_compiling_cards: non_compiling,
      unknown_cards: unknown_cards,
      abilities_total: ab_total,
      abilities_matched: ab_matched,
      abilities_unmatched: ab_unmatched,
      templates: templates,
      exile_link_warnings: warnings,
      warnings_by_key: warnings_by_key
    }
  end

  @doc """
  Builds a deterministic `--by-ability` dump (one entry per distinct
  `{normalized text, compiled IR}`) for `card_names`.
  """
  @spec build_by_ability([String.t()], CardPool.t(), Library.t(), keyword()) :: ByAbility.dump()
  def build_by_ability(card_names, %CardPool{} = pool, %Library{} = library, opts \\ []) do
    ByAbility.build(card_names, pool, library, opts)
  end

  @doc """
  Writes a `--by-ability` dump (`index.md`, `abilities/*.md`, and `cards/*.md`
  when sharded) under `out_dir`.
  """
  @spec write_by_ability(ByAbility.dump(), Path.t()) :: :ok
  def write_by_ability(dump, out_dir) do
    ByAbility.write(dump, out_dir)
  end

  # Internal compatibility shims delegating to Analysis and Markdown helpers.
  @doc false
  @spec template_catalog(Library.t()) :: %{optional(String.t()) => template_meta()}
  def template_catalog(%Library{} = library), do: Analysis.template_catalog(library)

  @doc false
  @spec format_parsed_subjects([map()]) :: [String.t()]
  def format_parsed_subjects(breakdowns), do: Markdown.format_parsed_subjects(breakdowns)

  @doc false
  @spec strip_line_metadata(map(), boolean()) :: map()
  defdelegate strip_line_metadata(compiled, drop_text?), to: Analysis

  @doc """
  Renders `index.md` content for `dump`.
  """
  @spec render_index(dump()) :: String.t()
  def render_index(dump) when is_map(dump) do
    sections =
      [
        render_index_header(dump),
        render_templates_table(dump.templates),
        render_zero_template_section(dump.zero_template_cards),
        Markdown.render_exile_warnings_section(dump.exile_link_warnings),
        render_non_compiling_section(dump.non_compiling_cards),
        Markdown.render_unknown_cards_section(dump.unknown_cards)
      ]
      |> Enum.reject(&(&1 == ""))

    Enum.join(sections, "\n\n") <> "\n"
  end

  @doc """
  Renders the Markdown file content for a single `template_group()` from `dump`.
  """
  @spec render_template_file(template_group(), dump()) :: String.t()
  def render_template_file(group, dump) when is_map(group) and is_map(dump) do
    header = render_template_header(group)

    uses =
      group.abilities
      |> Enum.with_index(1)
      |> Enum.map_join("\n\n", fn {use_item, idx} ->
        render_ability_use(use_item, idx, dump.warnings_by_key)
      end)

    header <> "\n\n" <> uses <> "\n"
  end

  @doc """
  Writes `index.md` and `templates/<file>.md` under `out_dir`, removing stale
  `templates/*.md` files first so re-running into the same directory stays
  deterministic.

  Returns `{:error, {:filename_collision, collisions}}` if two template IDs map
  to the same sanitized filename via `safe_filename/1`.
  """
  @spec write(dump(), Path.t()) :: :ok | {:error, term()}
  def write(dump, out_dir) when is_map(dump) and is_binary(out_dir) do
    templates_out = Path.join(out_dir, "templates")

    with :ok <- verify_unique_filenames(dump.templates) do
      File.mkdir_p!(templates_out)
      clear_stale_markdown(templates_out)
      File.write!(Path.join(out_dir, "index.md"), render_index(dump))

      Enum.each(dump.templates, fn group ->
        path = Path.join(templates_out, group.filename)
        File.write!(path, render_template_file(group, dump))
      end)

      :ok
    end
  end

  @doc """
  Validates that `out_dir` does not target `root` itself or `templates/`,
  `oracle/`, or `lib/` under `root` (including via its `templates/` output
  subdirectory). Returns `:ok` or `{:error, {:forbidden_out_dir, expanded, bad}}`.
  """
  @spec validate_out_dir(Path.t(), Path.t()) :: :ok | {:error, term()}
  def validate_out_dir(out_dir, root \\ File.cwd!()) when is_binary(out_dir) do
    expanded = Path.expand(out_dir)
    expanded_root = Path.expand(root)

    bad =
      if expanded == expanded_root do
        expanded_root
      else
        find_forbidden_dir([expanded, Path.join(expanded, "templates")], root)
      end

    if bad, do: {:error, {:forbidden_out_dir, expanded, bad}}, else: :ok
  end

  defp find_forbidden_dir(targets, root) do
    ["templates", "oracle", "lib"]
    |> Enum.map(&Path.expand(Path.join(root, &1)))
    |> Enum.find(fn dir -> Enum.any?(targets, &path_inside?(&1, dir)) end)
  end

  defp path_inside?(path, dir), do: path == dir or String.starts_with?(path, dir <> "/")

  @doc "Deterministic, filesystem-safe filename for a template ID."
  @spec safe_filename(String.t()) :: String.t()
  def safe_filename(tid) when is_binary(tid) do
    tid
    |> String.replace(":", "__")
    |> String.replace(~r/[^A-Za-z0-9_.-]/, "_")
    |> Kernel.<>(".md")
  end

  # --- Building & Grouping ---

  defp build_template_groups(found_cards, catalog) do
    by_tid =
      Enum.reduce(found_cards, %{}, fn card_entry, acc ->
        accumulate_card_template_uses(card_entry, acc)
      end)

    by_tid
    |> Enum.map(fn {tid, uses} -> finalize_template_group(tid, uses, catalog) end)
    |> Enum.sort_by(fn g ->
      {-g.ability_count, -g.card_count, Map.get(@section_order, g.meta.section, 99), g.id}
    end)
  end

  defp accumulate_card_template_uses(%{faces: faces, result: res, pool_meta: card_meta}, acc) do
    res.abilities
    |> Enum.filter(& &1.matched?)
    |> Enum.reduce(acc, fn ab, inner ->
      accumulate_ability_template_uses(ab, res, faces, card_meta, inner)
    end)
  end

  defp accumulate_ability_template_uses(ab, res, faces, card_meta, acc) do
    own = ab.template_ids |> Enum.map(&Matcher.normalize_template_id/1) |> Enum.uniq()
    subj = ab.subject_template_ids |> Enum.map(&Matcher.normalize_template_id/1) |> Enum.uniq()
    nest = ab.nested_template_ids |> Enum.map(&Matcher.normalize_template_id/1) |> Enum.uniq()
    line_ids = Map.get(ab, :line_template_ids, %{})

    face = Enum.at(faces, ab.face_index) || %{}
    {face_types, face_subtypes} = Analysis.parse_face_types_and_subtypes(face, res.layout)
    intrinsic = RuntimeSemantics.intrinsic_land_abilities(face_types, face_subtypes)
    runtime_sem = RuntimeSemantics.analyze_ability(ab.compiled, subtypes: face_subtypes)

    role_map = build_role_map(own, subj, nest)
    sem_fp = Fingerprint.ir_hash(strip_line_metadata(ab.compiled, true))

    Enum.reduce(role_map, acc, fn {tid, roles}, m ->
      use_item = %{
        oracle_id: res.oracle_id,
        card_name: res.name,
        compiles?: res.compiles?,
        in_fdn: card_meta.in_fdn,
        rulings: card_meta.rulings,
        layout: res.layout,
        face_index: ab.face_index,
        face_name: ab.face_name,
        faces: faces,
        face_types: face_types,
        face_subtypes: face_subtypes,
        intrinsic_land_abilities: intrinsic,
        line: ab.line,
        raw: ab.raw,
        normalized: ab.normalized,
        roles: roles,
        own_ids: own,
        subject_ids: subj,
        nested_ids: nest,
        subject_breakdowns: Map.get(ab, :subject_breakdowns, []),
        line_template_ids: line_ids,
        compiled: ab.compiled,
        runtime_semantics: runtime_sem,
        semantic_fp: sem_fp
      }

      Map.update(m, tid, [use_item], &[use_item | &1])
    end)
  end

  defp build_zero_template_entry(%{faces: faces, result: res, pool_meta: card_meta}) do
    face = List.first(faces) || %{}
    {types, subtypes} = Analysis.parse_face_types_and_subtypes(face, res.layout)
    intrinsic = RuntimeSemantics.intrinsic_land_abilities(types, subtypes)

    %{
      oracle_id: res.oracle_id,
      name: res.name,
      layout: res.layout,
      in_fdn: card_meta.in_fdn,
      rulings: card_meta.rulings,
      type_line: Map.get(face, "type_line") || "",
      mana_cost: Map.get(face, "mana_cost") || "",
      stats: Markdown.format_face_stats(face),
      intrinsic_land_abilities: intrinsic
    }
  end

  defp build_role_map(own, subj, nest) do
    pairs =
      Enum.map(own, &{&1, :own}) ++
        Enum.map(subj, &{&1, :subject}) ++
        Enum.map(nest, &{&1, :nested})

    Enum.reduce(pairs, %{}, &put_role/2)
  end

  defp put_role({tid, role}, acc) do
    Map.update(acc, tid, [role], &append_unique_role(&1, role))
  end

  defp append_unique_role(existing, role) do
    if role in existing, do: existing, else: existing ++ [role]
  end

  defp finalize_template_group(tid, uses, catalog) do
    meta =
      Map.get(catalog, tid, %{
        id: tid,
        section: :matcher,
        pattern: "(uncataloged matcher tag)",
        raw_ir: nil,
        raw_targets: [],
        extra: nil
      })

    sorted_uses =
      if meta.section in [:subject_parts, :subject_combinators] do
        Enum.sort_by(uses, fn u ->
          {phrase_key, ir_fp} = primary_breakdown_sort_key(u, tid)

          {phrase_key, ir_fp, u.normalized, u.semantic_fp, u.card_name, u.oracle_id, u.face_index,
           u.line}
        end)
      else
        Enum.sort_by(uses, fn u ->
          {u.normalized, u.semantic_fp, u.card_name, u.oracle_id, u.face_index, u.line}
        end)
      end

    distinct_phrases =
      if meta.section in [:subject_parts, :subject_combinators] do
        build_distinct_phrases(sorted_uses, tid)
      else
        []
      end

    card_count = sorted_uses |> Enum.map(& &1.oracle_id) |> Enum.uniq() |> length()

    role_counts = %{
      own: Enum.count(sorted_uses, &(:own in &1.roles)),
      subject: Enum.count(sorted_uses, &(:subject in &1.roles)),
      nested: Enum.count(sorted_uses, &(:nested in &1.roles))
    }

    %{
      id: tid,
      filename: safe_filename(tid),
      meta: meta,
      abilities: sorted_uses,
      distinct_phrases: distinct_phrases,
      ability_count: length(sorted_uses),
      card_count: card_count,
      role_counts: role_counts
    }
  end

  defp primary_breakdown_sort_key(u, tid) do
    matching =
      u
      |> Map.get(:subject_breakdowns, [])
      |> Enum.filter(&(tid in Map.get(&1, :part_ids, [])))

    case matching do
      [bd | _] -> {Map.get(bd, :phrase, ""), Fingerprint.ir_hash(Map.get(bd, :ir))}
      [] -> {"", ""}
    end
  end

  defp build_distinct_phrases(uses, tid) do
    uses
    |> Enum.flat_map(fn u ->
      u
      |> Map.get(:subject_breakdowns, [])
      |> Enum.filter(&(tid in Map.get(&1, :part_ids, [])))
      |> Enum.map(fn bd ->
        key = {bd.phrase, Map.get(bd, :slot_type) || Map.get(bd, :domain), bd.ir}
        {key, u.oracle_id, u.card_name}
      end)
    end)
    |> Enum.group_by(&elem(&1, 0))
    |> Enum.map(fn {{phrase, slot_domain, ir}, items} ->
      card_ids = items |> Enum.map(&elem(&1, 1)) |> Enum.uniq()
      sample_card = items |> Enum.map(&elem(&1, 2)) |> Enum.min()

      %{
        phrase: phrase,
        slot_domain: slot_domain,
        ir: ir,
        ability_count: length(items),
        card_count: length(card_ids),
        sample_card: sample_card
      }
    end)
    |> Enum.sort_by(fn row ->
      {-row.ability_count, -row.card_count, row.phrase, to_string(row.slot_domain)}
    end)
  end

  defp build_non_compiling_entry(%{result: res}) do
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
  end

  # --- Markdown Rendering ---

  defp render_index_header(dump) do
    [
      "# Meaning-Review Dump Index",
      "",
      "- **Template library:** v#{dump.library_version} (`#{dump.library_digest}`)",
      "- **Cards:** #{dump.requested_count} requested, #{dump.found_count} found in pool, #{dump.compiling_count} compile in full (#{length(dump.zero_template_cards)} with no template abilities), #{length(dump.non_compiling_cards)} do not compile in full, #{length(dump.unknown_cards)} unknown",
      "- **Abilities:** #{dump.abilities_matched} matched, #{dump.abilities_unmatched} unmatched (#{dump.abilities_total} total)",
      "- **Templates used:** #{length(dump.templates)}",
      "- **CR 607.2a linked-exile warnings:** #{length(dump.exile_link_warnings)}"
    ]
    |> Enum.join("\n")
  end

  defp render_templates_table([]) do
    "## Templates by Usage\n\nNone."
  end

  defp render_templates_table(templates) do
    rows =
      Enum.map(templates, fn g ->
        roles = format_role_counts(g.role_counts)

        "| `#{g.id}` | #{Markdown.section_label(g.meta.section)} | #{g.ability_count} | #{g.card_count} | #{roles} | [templates/#{g.filename}](templates/#{g.filename}) |"
      end)

    ([
       "## Templates by Usage",
       "",
       "| Template ID | Section | Abilities | Cards | Roles | File |",
       "| --- | --- | ---: | ---: | --- | --- |"
     ] ++ rows)
    |> Enum.join("\n")
  end

  defp render_zero_template_section([]) do
    "## Compiling Cards with No Template Abilities\n\nNone."
  end

  defp render_zero_template_section(cards) do
    blocks = Enum.map(cards, &format_zero_template_card/1)

    (["## Compiling Cards with No Template Abilities (#{length(cards)})"] ++ blocks)
    |> Enum.join("\n\n")
  end

  defp format_zero_template_card(c) do
    header =
      [
        "### #{c.name}",
        "",
        "- **Oracle ID:** `#{c.oracle_id}`",
        "- **Foundations (`in_fdn`):** #{Markdown.format_fdn_flag(c.in_fdn)}",
        "- **Type line:** #{c.type_line}",
        Markdown.optional_meta_line("Mana cost", c.mana_cost, &"`#{&1}`"),
        Markdown.optional_meta_line("Stats", c.stats, & &1)
      ]
      |> Enum.reject(&is_nil/1)

    rulings_lines = Markdown.format_rulings_lines(c.rulings)
    synth_lines = format_intrinsic_land_section(c.intrinsic_land_abilities)

    Enum.join(header ++ rulings_lines ++ synth_lines, "\n")
  end

  defp format_intrinsic_land_section([]) do
    ["- **Synthesized abilities:** (none — vanilla card)"]
  end

  defp format_intrinsic_land_section(items) do
    entries =
      Enum.flat_map(items, fn %{ability: ab, semantics: sem} ->
        [
          "",
          "**CR 305.6 intrinsic land ability (`#{ab.text}`):**",
          "```elixir",
          Markdown.pretty_term(ab),
          "```"
        ] ++ RuntimeSemantics.format_markdown(sem)
      end)

    ["- **Synthesized CR 305.6 intrinsic land abilities:** #{length(items)}" | entries]
  end

  defp render_non_compiling_section([]) do
    "## Cards That Do Not Compile in Full\n\nNone."
  end

  defp render_non_compiling_section(cards) do
    lines = Enum.flat_map(cards, &format_non_compiling_card/1)

    (["## Cards That Do Not Compile in Full (#{length(cards)})", ""] ++ lines)
    |> Enum.join("\n")
  end

  defp format_non_compiling_card(c) do
    header = "- **#{c.name}** (`#{c.oracle_id}`, layout `#{c.layout}`)"

    blocker_lines =
      Enum.map(c.blockers, fn b ->
        "  - Blocker: `#{Markdown.compact_term(b)}`"
      end)

    unmatched_lines =
      Enum.map(c.unmatched_abilities, fn ab ->
        "  - Unmatched (face #{ab.face_index}, line #{ab.line}): raw=`#{Markdown.collapse_newlines(ab.raw)}` | normalized=`#{Markdown.collapse_newlines(ab.normalized)}`"
      end)

    [header | blocker_lines ++ unmatched_lines]
  end

  defp render_template_header(g) do
    extra_line = if g.meta.extra, do: ["- **Metadata:** #{g.meta.extra}"], else: []

    targets_block =
      if g.meta.raw_targets != [] do
        [
          "",
          "**Template targets:**",
          "```elixir",
          Markdown.pretty_term(g.meta.raw_targets),
          "```"
        ]
      else
        []
      end

    distinct_block = render_distinct_phrases_table(g.id, Map.get(g, :distinct_phrases, []))

    ([
       "# Template: `#{g.id}`",
       "",
       "- **Section:** #{Markdown.section_label(g.meta.section)}",
       "- **Usage:** #{g.ability_count} ability(ies) across #{g.card_count} card(s) (#{format_role_counts(g.role_counts)})"
     ] ++
       extra_line ++
       [
         "",
         "**Pattern:**",
         "```text",
         g.meta.pattern,
         "```",
         "",
         "**Template IR:**",
         "```elixir",
         Markdown.pretty_term(g.meta.raw_ir),
         "```"
       ] ++ targets_block ++ distinct_block ++ ["", "---", "", "## Abilities Using `#{g.id}`"])
    |> Enum.join("\n")
  end

  defp render_distinct_phrases_table(_tid, []), do: []

  defp render_distinct_phrases_table(tid, rows) do
    table_rows =
      Enum.map(rows, fn r ->
        ir_str =
          r.ir
          |> Markdown.compact_term()
          |> String.replace("|", "\\|")

        phrase_str = String.replace(r.phrase, "|", "\\|")

        "| `#{phrase_str}` | `#{r.slot_domain}` | #{r.ability_count} | #{r.card_count} | #{r.sample_card} | `#{ir_str}` |"
      end)

    [
      "",
      "---",
      "",
      "## Distinct Phrases Using `#{tid}`",
      "",
      "| Phrase | Slot Domain | Abilities | Cards | Sample Card | Projected Subject IR |",
      "| --- | --- | ---: | ---: | --- | --- |"
    ] ++ table_rows
  end

  defp render_ability_use(u, idx, warnings_by_key) do
    meta_lines = render_ability_meta_lines(u, idx)
    rulings_lines = Markdown.format_rulings_lines(u.rulings)
    warning_lines = render_inline_warning(u, warnings_by_key)

    oracle_block = [
      "",
      "**Full Oracle text:**",
      "```text",
      Markdown.format_full_oracle_text(u.faces),
      "```"
    ]

    ability_block =
      [
        "",
        "**Ability (face #{u.face_index}, line #{u.line}):**"
      ] ++
        render_text_field("Raw", u.raw) ++
        render_text_field("Normalized", u.normalized) ++
        Markdown.format_parsed_subjects(Map.get(u, :subject_breakdowns, [])) ++
        [
          "",
          "**Compiled IR:**",
          "```elixir",
          Markdown.pretty_term(u.compiled),
          "```",
          ""
        ] ++ RuntimeSemantics.format_markdown(u.runtime_semantics)

    Enum.join(meta_lines ++ rulings_lines ++ warning_lines ++ oracle_block ++ ability_block, "\n")
  end

  defp render_ability_meta_lines(u, idx) do
    badge = if u.compiles?, do: "", else: " [DOES NOT COMPILE IN FULL]"
    face = Enum.at(u.faces, u.face_index) || %{}
    type_line = Map.get(face, "type_line") || ""
    mana_cost = Map.get(face, "mana_cost") || ""
    stats = Markdown.format_face_stats(face)
    roles_str = Enum.map_join(u.roles, ", ", &Atom.to_string/1)

    [
      "### #{idx}. #{u.card_name} (face #{u.face_index}, line #{u.line})#{badge}",
      "",
      "- **Oracle ID:** `#{u.oracle_id}`",
      "- **Foundations (`in_fdn`):** #{Markdown.format_fdn_flag(u.in_fdn)}",
      "- **Type line:** #{type_line}",
      Markdown.optional_meta_line("Mana cost", mana_cost, &"`#{&1}`"),
      Markdown.optional_meta_line("Stats", stats, & &1),
      optional_intrinsic_land_line(u.intrinsic_land_abilities),
      "- **Role for this template:** #{roles_str}",
      "- **Own template IDs:** #{Markdown.format_id_list(u.own_ids)}",
      Markdown.optional_id_meta_line("Subject template IDs", u.subject_ids),
      Markdown.optional_id_meta_line("Nested template IDs", u.nested_ids),
      optional_per_line_ids_line(u.line_template_ids)
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp optional_intrinsic_land_line([]), do: nil

  defp optional_intrinsic_land_line(items) do
    texts = Enum.map_join(items, "; ", &"`#{&1.ability.text}`")
    "- **Synthesized CR 305.6 intrinsic land abilities on face:** #{texts}"
  end

  defp optional_per_line_ids_line(line_map) when is_map(line_map) and map_size(line_map) > 1 do
    formatted =
      line_map
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map_join("; ", fn {ln, ids} -> "line #{ln}: #{Markdown.format_id_list(ids)}" end)

    "- **Per-line template IDs:** #{formatted}"
  end

  defp optional_per_line_ids_line(_), do: nil

  defp render_text_field(label, text) do
    if String.contains?(text, "\n") do
      [
        "",
        "**#{label}:**",
        "```text",
        text,
        "```"
      ]
    else
      ["- **#{label}:** `#{text}`"]
    end
  end

  defp render_inline_warning(u, warnings_by_key) do
    case Map.fetch(warnings_by_key, {u.oracle_id, u.face_index, u.line}) do
      {:ok, w} ->
        refs =
          Enum.map_join(
            w.referencing_lines,
            "; ",
            &"line #{&1.line}: #{Markdown.collapse_newlines(&1.normalized)}"
          )

        [
          "",
          "> **CR 607.2a warning:** unlinked exile on a face whose other paragraph(s) reference exiled cards (#{refs})."
        ]

      :error ->
        []
    end
  end

  defp format_role_counts(%{own: o, subject: s, nested: n}) do
    [{:own, o}, {:subject, s}, {:nested, n}]
    |> Enum.filter(fn {_k, v} -> v > 0 end)
    |> Enum.map_join(", ", fn {k, v} -> "#{k}=#{v}" end)
  end

  defp verify_unique_filenames(templates) do
    dupes =
      templates
      |> Enum.group_by(& &1.filename)
      |> Enum.filter(fn {_file, groups} -> length(groups) > 1 end)

    case dupes do
      [] ->
        :ok

      list ->
        {:error,
         {:filename_collision, Enum.map(list, fn {f, gs} -> {f, Enum.map(gs, & &1.id)} end)}}
    end
  end

  defp clear_stale_markdown(templates_out) do
    templates_out
    |> Path.join("*.md")
    |> Path.wildcard()
    |> Enum.each(&File.rm!/1)
  end
end
