defmodule Preme.Templates.MeaningDump.Markdown do
  @moduledoc """
  Shared deterministic Markdown rendering and sorted-map term inspection helpers
  used by `Preme.Templates.MeaningDump` and
  `Preme.Templates.MeaningDump.ByAbility`.
  """

  @doc "Renders the CR 607.2a linked-exile warnings Markdown section."
  def render_exile_warnings_section([]) do
    "## CR 607.2a Linked-Exile Warnings\n\nNone."
  end

  def render_exile_warnings_section(warnings) do
    lines =
      Enum.flat_map(warnings, fn w ->
        refs =
          Enum.map_join(w.referencing_lines, "; ", fn r ->
            "line #{r.line}: `#{collapse_newlines(r.normalized)}`"
          end)

        [
          "- **#{w.card_name}** (`#{w.oracle_id}`, face #{w.face_index}, line #{w.line}): `#{collapse_newlines(w.normalized)}`",
          "  - Referencing sibling paragraph(s): #{refs}"
        ]
      end)

    (["## CR 607.2a Linked-Exile Warnings (#{length(warnings)})", ""] ++ lines)
    |> Enum.join("\n")
  end

  @doc "Renders the unknown card names Markdown section, or `\"\"` when empty."
  def render_unknown_cards_section([]), do: ""

  def render_unknown_cards_section(unknown) do
    lines = Enum.map(unknown, &"- `#{&1}`")
    (["## Unknown Card Names (#{length(unknown)})", ""] ++ lines) |> Enum.join("\n")
  end

  @doc "Formats a card's `in_fdn` boolean as a review-dump badge string."
  def format_fdn_flag(true), do: "yes (`in_fdn: true`; untiered)"
  def format_fdn_flag(false), do: "no (`in_fdn: false`)"

  @doc "Formats normalized official rulings as Markdown bullet lines."
  def format_rulings_lines([]), do: ["- **Official rulings:** (none)"]

  def format_rulings_lines(rulings) do
    items =
      Enum.map(rulings, fn r ->
        own_tag = if r.cards_sharing < 3, do: ", own ruling", else: ""

        "  - `#{r.id}` (cards_sharing: #{r.cards_sharing}#{own_tag}): #{collapse_newlines(r.text)}"
      end)

    ["- **Official rulings (#{length(rulings)}):**" | items]
  end

  @doc "Collapses multi-line text onto a single line separated by `\" / \"`."
  def collapse_newlines(text) when is_binary(text) do
    text
    |> String.split(~r/\r?\n/, trim: true)
    |> Enum.join(" / ")
  end

  @doc "Renders a labeled Markdown metadata bullet, or `nil` when `val` is empty."
  def optional_meta_line(_label, nil, _fmt), do: nil
  def optional_meta_line(_label, "", _fmt), do: nil
  def optional_meta_line(label, val, fmt), do: "- **#{label}:** #{fmt.(val)}"

  @doc "Renders a labeled Markdown metadata bullet of template IDs, or `nil` when empty."
  def optional_id_meta_line(_label, []), do: nil
  def optional_id_meta_line(label, ids), do: "- **#{label}:** #{format_id_list(ids)}"

  @doc "Formats single-face or multi-face Oracle text with 1-based line numbers."
  def format_full_oracle_text([single]) do
    format_numbered_lines(Map.get(single, "oracle_text") || "")
  end

  def format_full_oracle_text(faces) when is_list(faces) do
    faces
    |> Enum.with_index()
    |> Enum.map_join("\n\n", fn {f, idx} ->
      "Face #{idx} (#{Map.get(f, "name") || ""}) — #{Map.get(f, "type_line") || ""}:\n" <>
        format_numbered_lines(Map.get(f, "oracle_text") || "")
    end)
  end

  defp format_numbered_lines(text) do
    case String.split(text, ~r/\r?\n/, trim: true) do
      [] -> "(no rules text)"
      lines -> lines |> Enum.with_index(1) |> Enum.map_join("\n", fn {l, n} -> "#{n}. #{l}" end)
    end
  end

  @doc "Formats a face's power/toughness or planeswalker loyalty, or `nil` if absent."
  def format_face_stats(face) do
    p = Map.get(face, "power")
    t = Map.get(face, "toughness")
    l = Map.get(face, "loyalty")

    cond do
      is_binary(p) and is_binary(t) -> "#{p}/#{t}"
      is_binary(l) -> "Loyalty #{l}"
      true -> nil
    end
  end

  @doc "Formats a list of template IDs as backtick-quoted Markdown, or `\"(none)\"`."
  def format_id_list([]), do: "(none)"
  def format_id_list(ids), do: Enum.map_join(ids, ", ", &"`#{&1}`")

  @doc "Maps a catalog section atom to its human-readable source filename label."
  def section_label(:abilities), do: "abilities.yaml"
  def section_label(:prefixes), do: "prefixes.yaml"
  def section_label(:clauses), do: "clauses.yaml"
  def section_label(:subjects), do: "subjects.yaml"
  def section_label(:subject_parts), do: "subject_parts.yaml"
  def section_label(:subject_combinators), do: "subject_parts.yaml (combinator)"
  def section_label(:keywords), do: "keywords.yaml"
  def section_label(:matcher), do: "matcher (built-in)"

  # Sort map keys deterministically so small maps do not depend on BEAM atom
  # creation order, including inside nested IR terms.
  @term_options [limit: :infinity, printable_limit: :infinity, custom_options: [sort_maps: true]]

  @doc "Pretty-prints an Elixir term with deterministically sorted map keys (width 100)."
  def pretty_term(term), do: inspect(term, [pretty: true, width: 100] ++ @term_options)

  @doc "Formats an Elixir term on a single line with deterministically sorted map keys."
  def compact_term(term), do: inspect(term, @term_options)

  @doc "Formats subject-grammar parse breakdowns as Markdown bullet lines."
  def format_parsed_subjects([]), do: []

  def format_parsed_subjects(breakdowns) when is_list(breakdowns) do
    items =
      Enum.map(breakdowns, fn bd ->
        slot_name = Map.get(bd, :slot_name, "subject")
        slot_domain = Map.get(bd, :slot_type) || Map.get(bd, :domain)
        flat_tag = if Map.get(bd, :kind) == :flat, do: ", flat", else: ""
        parts_str = format_part_contributions(bd)
        ir_str = compact_term(bd.ir)

        "  - `#{slot_name}` (`#{slot_domain}`#{flat_tag}): `\"#{bd.phrase}\"` -> #{parts_str} -> `#{ir_str}`"
      end)

    ["- **Parsed subject(s):**" | items]
  end

  defp format_part_contributions(%{part_contributions: contribs})
       when is_list(contribs) and contribs != [] do
    Enum.map_join(contribs, ", ", fn {part_id, contrib_ir} ->
      c_str = compact_term(contrib_ir)
      "`#{part_id}` (`#{c_str}`)"
    end)
  end

  defp format_part_contributions(bd) do
    Enum.map_join(Map.get(bd, :part_ids, []), ", ", &"`#{&1}`")
  end
end
