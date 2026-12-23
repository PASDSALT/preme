defmodule Preme.Templates.Candidates do
  @moduledoc """
  Diagnostic fragment ranker for unmatched abilities and proposal-impact
  attribution for dry runs.

  `rank/2` scans unmatched normalized ability records from a coverage JSONL
  report, extracts recurring syntactic fragments (`:trigger`, `:condition`,
  `:cost`, `:effect`, `:subject`, `:restriction`, and `:wording`), and probes
  whether replacing each fragment with a neutral stand-in allows
  `Preme.Templates.Matcher.all_matches/3` to produce a unique match.

  Substitutions are diagnostics only: a successful probe shows that the
  surrounding grammar already matches, not that the stand-in implements the
  original rules.

  `confirmed/1` complements `rank/2` after templates are authored by grouping
  actual newly matched and newly compiling cards from a passing
  `Preme.Templates.DryRun` result under the exact combination of proposed
  template IDs they depend on.
  """
  alias Preme.Templates.{Matcher, Slots}
  alias Preme.Templates.Normalizer.NormalizedAbility

  @doc """
  Ranks recurring unmatched fragments across coverage JSONL `records` against
  `library` in chunked parallel workers.

  Expects decoded `"card"` and `"ability"` JSON maps produced by
  `Preme.Templates.PoolCoverage` (each unmatched `"ability"` map must include a
  boolean `"spell_card"` field, and the unmatched ability count on each
  `"card"` record must match the number of unmatched `"ability"` records for
  that `oracle_id`; otherwise raises `ArgumentError`).

  Returns rows sorted descending by ready card count, then affected card count,
  then `{kind, component}`. Each row has:
    * `:kind` — fragment category (`:trigger`, `:condition`, `:cost`, `:effect`,
      `:subject`, `:restriction`, or `:wording`)
    * `:component` — extracted unmatched fragment text
    * `:predicates` — existing condition slot types that already parse the
      fragment in another execution context
    * `:cards` — sorted `oracle_id`s with no blockers where substituting this
      fragment makes every unmatched ability on the card match uniquely
    * `:affected` — sorted `oracle_id`s whose unmatched abilities yielded at
      least one probe for this fragment
    * `:templates` — sorted non-synthetic template IDs observed in successful
      probes for this fragment
  """
  def rank(records, library) do
    {cards, gaps} = Enum.reduce(records, {%{}, %{}}, &collect/2)

    for {id, lines} <- gaps do
      case cards[id] do
        {_, count} when count == length(lines) -> :ok
        _ -> raise ArgumentError, "Incomplete coverage for #{id}"
      end
    end

    gaps
    |> Enum.chunk_every(250)
    |> Task.async_stream(
      fn chunk ->
        Enum.flat_map(chunk, fn {id, lines} ->
          {blocked, _} = Map.fetch!(cards, id)
          rank_card(id, lines, blocked, library)
        end)
      end,
      timeout: :infinity
    )
    |> Enum.flat_map(fn {:ok, hits} -> hits end)
    |> Enum.group_by(&elem(&1, 0))
    |> Enum.map(fn {{kind, fragment}, hits} ->
      ready = for {_, id, true, _} <- hits, do: id
      evidence = for {_, _, _, ids} <- hits, tid <- ids, tid not in synthetic(kind), do: tid
      row(kind, fragment, ready, Enum.map(hits, &elem(&1, 1)), evidence)
    end)
    |> sort()
  end

  # Stand-in template IDs injected solely by diagnostic probes are excluded from
  # surrounding-grammar evidence.
  defp synthetic(:effect), do: ["scry"]
  defp synthetic(:trigger), do: ["trigger_self_enters", "trigger_permanent_enters"]
  defp synthetic(:cost), do: ["activated_cost_colon"]
  defp synthetic(_), do: []

  defp collect(
         %{
           "record" => "card",
           "oracle_id" => id,
           "blockers" => blockers,
           "abilities_unmatched" => count
         },
         {cards, gaps}
       ) do
    {Map.put(cards, id, {blockers != [], count}),
     if(count > 0, do: Map.put_new(gaps, id, []), else: gaps)}
  end

  defp collect(
         %{"record" => "ability", "matched" => false, "oracle_id" => id} = line,
         {cards, gaps}
       ) do
    unless is_boolean(line["spell_card"]) do
      raise ArgumentError,
            "Missing spell_card. Regenerate the report with mix preme.coverage --jsonl FILE"
    end

    {cards, Map.update(gaps, id, [line], &[line | &1])}
  end

  defp collect(_, acc), do: acc

  # Intersect successful substitutions across all missing lines of a card.
  # Multiple ways of testing the same fragment on one line count only once.
  defp rank_card(id, lines, blocked, library) do
    lines
    |> Enum.flat_map(fn line ->
      line["normalized"]
      |> probes(line["spell_card"])
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.map(fn {key, variants} ->
        ids = Enum.find_value(variants, &match_variant(library, line, &1))
        {key, ids}
      end)
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {key, results} ->
      ready = not blocked and length(results) == length(lines) and Enum.all?(results)
      {key, id, ready, Enum.flat_map(results, &(&1 || []))}
    end)
  end

  defp match_variant(library, line, text) do
    bullets =
      case String.split(text, "\n") do
        [_] -> nil
        [_ | rest] -> rest
      end

    ab = %NormalizedAbility{line: line["line"], text: text, raw: text, bullets: bullets}

    case Matcher.all_matches(library, ab, spell_card?: line["spell_card"]) do
      [{_, meta}] -> Matcher.all_used_template_ids(meta)
      _ -> nil
    end
  end

  # Keep the complete paragraph for each probe, including later sentences.
  defp probes(text, spell?) do
    {head, body, probes} = split(text)
    effects = if head != "" or spell?, do: clauses(head, body), else: []

    (probes ++ effects ++ subjects(text) ++ restrictions(text) ++ wording(head, body))
    |> Enum.reject(fn {_, variant} -> variant == text end)
  end

  defp split(text) do
    cond do
      m = Regex.run(~r/\A((?:When|Whenever|At) [^,."\n]+, )(?:(if [^,."\n]+), )?(.*)\z/s, text) ->
        [_, event, condition, body] = m
        head = if condition == "", do: event, else: event <> condition <> ", "

        # Effects referring to "that creature" need an event with an external object.
        neutral =
          if String.contains?(event, "creature") and not String.contains?(event, "{SELF}"),
            do: "Whenever a creature you control enters, ",
            else: "When {SELF} enters, "

        trigger =
          {{:trigger, String.trim_trailing(event, ", ")},
           neutral <> String.replace_prefix(text, event, "")}

        conditions = if condition == "", do: [], else: [{{:condition, condition}, event <> body}]
        {head, body, [trigger | conditions]}

      m = Regex.run(~r/\A([^".:\n]+): (.*)\z/s, text) ->
        [_, cost, body] = m
        {cost <> ": ", body, [{{:cost, cost}, "{T}: " <> body}]}

      true ->
        {"", text, []}
    end
  end

  defp restrictions(text) do
    case Regex.run(~r/\A(.+\. )((?:Activate only|Activate no more than) [^.]+\.)\z/, text) do
      [_, rest, restriction] -> [{{:restriction, restriction}, String.trim_trailing(rest)}]
      _ -> []
    end
  end

  defp clauses(head, body) do
    sentences = String.split(body, ". ")

    for {sentence, i} <- Enum.with_index(sentences),
        not String.contains?(sentence, ["\n", "\""]),
        not String.starts_with?(sentence, ["Activate only", "Activate no more than"]),
        String.ends_with?(body, ".") do
      fragment = sentence |> String.trim_trailing(".") |> downcase_first()
      replacement = if i == length(sentences) - 1, do: "scry 1.", else: "scry 1"
      {{:effect, fragment}, head <> Enum.join(List.replace_at(sentences, i, replacement), ". ")}
    end
  end

  defp downcase_first(<<letter, rest::binary>>) when letter in ?A..?Z,
    do: <<letter + 32, rest::binary>>

  defp downcase_first(text), do: text

  defp subjects(text) do
    # Bound the phrase at common predicate verbs. Multi-target clauses and
    # durations need individual review even when the substituted line matches.
    for [phrase] <-
          Regex.scan(
            ~r/\b(?:[Tt]arget|[Ee]ach|[Aa]ll) [^.,:;"\n]+?(?= gets? | gains? | can't | until | for as long | if | and | to its |[.,])/,
            text
          ),
        replacement =
          if(String.starts_with?(String.downcase(phrase), "target "),
            do: "target creature",
            else: "each creature"
          ) do
      {{:subject, downcase_first(phrase)},
       String.replace(text, phrase, replacement, global: false)}
    end
  end

  defp wording(head, body) do
    for {old, new} <- [{"that card", "it"}, {"that creature", "it"}, {"that permanent", "it"}],
        String.contains?(body, old) do
      sentence = body |> String.split(". ") |> Enum.find(&String.contains?(&1, old))
      phrase = sentence |> String.trim_trailing(".") |> downcase_first()

      {{:wording, phrase <> " (" <> old <> " → " <> new <> ")"},
       head <> String.replace(body, old, new, global: false)}
    end
  end

  @doc """
  Groups actual newly matched and newly compiling cards from a passing
  `Preme.Templates.DryRun` result (`%{ok?: true}`) by the exact sorted set of
  proposed template IDs they use.

  Joint dependencies receive their own row (`"id_a + id_b"`), preventing cards
  that require multiple proposed templates from being double-counted across
  rows. Returns the same row map shape as `rank/2` with `kind: :proposal`.
  """
  def confirmed(%{ok?: true} = result) do
    completed = MapSet.new(result.newly_compiling, & &1.oracle_id)

    result.newly_matched
    |> Enum.group_by(& &1.oracle_id)
    |> Enum.group_by(
      fn {_, lines} ->
        lines
        |> Enum.flat_map(&Matcher.all_used_template_ids/1)
        |> Enum.filter(&MapSet.member?(result.proposed_ids, &1))
        |> Enum.uniq()
        |> Enum.sort()
      end,
      &elem(&1, 0)
    )
    |> Enum.map(fn {ids, affected} ->
      name = if ids == [], do: "(unattributed)", else: Enum.join(ids, " + ")
      row(:proposal, name, Enum.filter(affected, &MapSet.member?(completed, &1)), affected, ids)
    end)
    |> sort()
  end

  # A predicate can already exist in a different execution context. Keep
  # this separate from matcher evidence for the surrounding paragraph.
  defp predicates(:restriction, "Activate only if " <> body),
    do: predicates(:condition, "if " <> String.trim_trailing(body, "."))

  defp predicates(:condition, "if " <> body) do
    for {slot, phrase} <- [
          if_condition: "if " <> body,
          sentence_if_condition: "If " <> body,
          activation_condition: body,
          while_condition: body
        ],
        match?({:ok, _}, Slots.parse_value(slot, phrase, %{})),
        do: slot
  end

  defp predicates(_, _), do: []

  defp row(kind, fragment, ready, affected, evidence) do
    %{
      kind: kind,
      component: fragment,
      predicates: predicates(kind, fragment),
      cards: Enum.sort(ready),
      affected: Enum.sort(affected),
      templates: evidence |> Enum.uniq() |> Enum.sort()
    }
  end

  defp sort(rows),
    do: Enum.sort_by(rows, &{-length(&1.cards), -length(&1.affected), &1.kind, &1.component})
end
