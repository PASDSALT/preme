defmodule Preme.Templates.MeaningDump.Analysis do
  @moduledoc """
  Shared card-preparation, ruling-normalization, IR metadata-stripping, and
  template-catalog helpers used by `Preme.Templates.MeaningDump` and
  `Preme.Templates.MeaningDump.ByAbility`.
  """

  alias Preme.CardLoader
  alias Preme.Templates.DryRun
  alias Preme.Templates.Loader.Library
  alias Preme.Templates.Matcher
  alias Preme.Templates.PoolCoverage
  alias Preme.Templates.SubjectGrammar

  @doc """
  Normalizes and deduplicates `card_names`, analyzes every matching card in
  `pool` against `library` (retaining compiled IR), builds the template catalog,
  and collects CR 607.2a linked-exile warnings across the matched abilities.
  """
  def prepare(card_names, pool, library, fdn_ids, pool_meta) do
    sorted_names =
      card_names
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()
      |> Enum.sort()

    by_name = Map.new(pool.cards, &{Map.get(&1, "name") || "", &1})
    catalog = template_catalog(library)

    {found_cards, unknown_cards} =
      partition_requested_cards(sorted_names, by_name, library, fdn_ids, pool_meta)

    warnings =
      found_cards
      |> Enum.flat_map(&detect_card_exile_warnings/1)
      |> Enum.sort_by(&{&1.card_name, &1.oracle_id, &1.face_index, &1.line})

    warnings_by_key =
      Map.new(warnings, fn w -> {{w.oracle_id, w.face_index, w.line}, w} end)

    %{
      found: found_cards,
      unknown: unknown_cards,
      requested_count: length(sorted_names),
      catalog: catalog,
      warnings: warnings,
      warnings_by_key: warnings_by_key
    }
  end

  defp partition_requested_cards(sorted_names, by_name, library, fdn_ids, pool_meta) do
    {found, unknown} =
      Enum.reduce(sorted_names, {[], []}, fn name, {f_acc, u_acc} ->
        case Map.fetch(by_name, name) do
          {:ok, raw} ->
            res = PoolCoverage.analyze_card(raw, library, fdn_ids, true)
            faces = PoolCoverage.extract_faces(raw)
            card_meta = resolve_card_pool_meta(raw, res.oracle_id, fdn_ids, pool_meta)
            {[%{raw: raw, faces: faces, result: res, pool_meta: card_meta} | f_acc], u_acc}

          :error ->
            {f_acc, [name | u_acc]}
        end
      end)

    {Enum.reverse(found), Enum.reverse(unknown)}
  end

  defp resolve_card_pool_meta(raw, oid, fdn_ids, pool_meta) do
    case Map.fetch(pool_meta, oid) do
      {:ok, meta} ->
        meta

      :error ->
        %{
          in_fdn: MapSet.member?(fdn_ids, oid) or Map.get(raw, "in_fdn") == true,
          rulings: normalize_rulings(Map.get(raw, "rulings") || [])
        }
    end
  end

  @doc """
  Normalizes raw ruling maps (with string or atom keys) into
  `%{id: String.t(), text: String.t(), cards_sharing: non_neg_integer()}`
  entries sorted by `:id`. Returns `[]` for non-list inputs.
  """
  def normalize_rulings(rulings) when is_list(rulings) do
    rulings
    |> Enum.map(fn r ->
      %{
        id: to_string(Map.get(r, "id") || Map.get(r, :id) || ""),
        text: to_string(Map.get(r, "text") || Map.get(r, :text) || ""),
        cards_sharing: Map.get(r, "cards_sharing") || Map.get(r, :cards_sharing) || 0
      }
    end)
    |> Enum.sort_by(& &1.id)
  end

  def normalize_rulings(_), do: []

  defp detect_card_exile_warnings(%{result: res}) do
    matched = Enum.filter(res.abilities, & &1.matched?)
    DryRun.detect_exile_link_warnings(matched, res.abilities)
  end

  @doc """
  Parses a face's `"type_line"` via `Preme.CardLoader.parse_type_line/2`,
  returning `{types, subtypes}` or `{[], []}` when the type line is unsupported.
  """
  def parse_face_types_and_subtypes(face, layout) do
    type_line = Map.get(face, "type_line") || ""

    case CardLoader.parse_type_line(type_line, layout) do
      {:ok, _supertypes, types, subtypes} -> {types, subtypes}
      {:unsupported, _reason} -> {[], []}
    end
  end

  @doc """
  Sums `{abilities_total, abilities_matched, abilities_unmatched}` across
  prepared card records.
  """
  def sum_ability_counts(found_cards) do
    Enum.reduce(found_cards, {0, 0, 0}, fn %{result: r}, {tot, mat, unm} ->
      {tot + r.abilities_total, mat + r.abilities_matched, unm + r.abilities_unmatched}
    end)
  end

  @doc """
  Strips positional metadata (`:id`, `:line`, and optionally `:text` when
  `drop_text?` is `true`) from a compiled ability map and any nested `:statics`
  entries so semantic IR fingerprints ignore line numbers.
  """
  def strip_line_metadata(compiled, drop_text?) when is_map(compiled) do
    keys = if drop_text?, do: [:id, :line, :text], else: [:id, :line]
    base = Map.drop(compiled, keys)

    case Map.get(base, :statics) do
      subs when is_list(subs) ->
        Map.put(base, :statics, Enum.map(subs, &strip_line_metadata(&1, drop_text?)))

      _ ->
        base
    end
  end

  @doc """
  Builds a unified `%{template_id => meta}` lookup catalog spanning every
  section of `library` (`abilities`, `prefixes`, `clauses`, `subjects`,
  `subject_parts`, `subject_combinators`, and `keywords`) plus built-in
  `Preme.Templates.Matcher` tags.
  """
  def template_catalog(%Library{} = library) do
    entries =
      Enum.map(library.abilities, fn e ->
        {e.id,
         %{
           id: e.id,
           section: :abilities,
           pattern: e.pattern,
           raw_ir: e.raw_ir,
           raw_targets: [],
           extra: "kind: #{e.kind}"
         }}
      end) ++
        Enum.map(library.prefixes, fn e ->
          {e.id,
           %{
             id: e.id,
             section: :prefixes,
             pattern: e.pattern,
             raw_ir: e.raw_ir,
             raw_targets: [],
             extra: "kind: #{e.kind}"
           }}
        end) ++
        Enum.map(library.clauses, fn e ->
          {e.id,
           %{
             id: e.id,
             section: :clauses,
             pattern: e.pattern,
             raw_ir: e.raw_ir,
             raw_targets: Map.get(e, :raw_targets, []),
             extra: nil
           }}
        end) ++
        Enum.map(library.subjects, fn e ->
          {e.id,
           %{
             id: e.id,
             section: :subjects,
             pattern: e.pattern,
             raw_ir: e.raw_ir,
             raw_targets: [],
             extra: "domain: #{e.domain}"
           }}
        end) ++
        Enum.map(SubjectGrammar.all_entries(library.subject_parts), &catalog_subject_part/1) ++
        Enum.map(library.keyword_list, fn kw ->
          tid = "keyword:#{kw.atom}"

          {tid,
           %{
             id: tid,
             section: :keywords,
             pattern: kw.text,
             raw_ir: kw.atom,
             raw_targets: [],
             extra: "CR #{kw.cr}"
           }}
        end) ++
        Enum.map(Matcher.builtin_template_tags(), fn {tid, info} ->
          {tid,
           %{
             id: tid,
             section: :matcher,
             pattern: info.pattern,
             raw_ir: info.description,
             raw_targets: [],
             extra: "built-in matcher tag"
           }}
        end)

    Map.new(entries)
  end

  defp catalog_subject_part(%{axis: :combinators} = e) do
    {e.id,
     %{
       id: e.id,
       section: :subject_combinators,
       pattern: e.pattern,
       raw_ir: e.raw_ir,
       raw_targets: [],
       extra: "axis: combinators"
     }}
  end

  defp catalog_subject_part(e) do
    pat =
      cond do
        is_binary(Map.get(e, :singular)) and is_binary(Map.get(e, :plural)) ->
          "#{e.singular} / #{e.plural}"

        is_binary(Map.get(e, :pattern)) ->
          e.pattern

        true ->
          ""
      end

    extra_parts =
      [
        "axis: #{e.axis}",
        if(Map.get(e, :mode), do: "mode: #{e.mode}"),
        if(Map.get(e, :scope_class), do: "scope_class: #{e.scope_class}"),
        if(Map.get(e, :scope_rule), do: "scope_rule: #{e.scope_rule}"),
        if(Map.get(e, :kind), do: "kind: #{e.kind}")
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(", ")

    {e.id,
     %{
       id: e.id,
       section: :subject_parts,
       pattern: pat,
       raw_ir: Map.get(e, :raw_ir),
       raw_targets: [],
       extra: extra_parts
     }}
  end
end
