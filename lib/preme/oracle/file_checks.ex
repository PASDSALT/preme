defmodule Preme.Oracle.FileChecks do
  @moduledoc """
  Adapter-side structural, provenance, compilation, and IR-fingerprint checks
  for template scenario files and tiered card files, invoked by
  `Preme.Oracle.Runner`.

    * Template files (`scenarios/templates/*.yaml`): validates file schema and
      `templates:` header coverage, runs each scenario, and verifies per-scenario
      template provenance (`cites.card` present in `setup`, full card
      compilation, in-range `cites.lines`, and actual use of `template` on the
      cited lines).
    * Tiered card files (`scenarios/cards/*.yaml` with `tier: 1 | 2`): enforces
      that Foundations cards do not declare a `tier:`, verifies `oracle_id` and
      `name` parity, checks Tier 1 / Tier 2 ruling rules and Tier 1 `lines:`
      freshness, checks full compilation, verifies `baselines/pool_coverage.tsv`
      IR fingerprint parity, and runs Tier 2 scenarios.
  """

  alias Preme.CardDefinition
  alias Preme.CardStore
  alias Preme.Oracle.TokenIndex
  alias Preme.Templates.Baseline
  alias Preme.Templates.Fingerprint
  alias Preme.Templates.Loader.Library
  alias Preme.Templates.Matcher
  alias Preme.Templates.Normalizer

  @players ~w(alice bob)
  @reserved_labels ~w(alice bob card token_of)
  @setup_zones ~w(battlefield hand library graveyard exile)

  @typedoc "Category of an oracle file or scenario check result."
  @type result_kind :: :scenario | :template_scenario | :tier1 | :tier2 | :deck

  @typedoc "Outcome map produced for each file-level check or executed scenario."
  @type scenario_result :: %{
          required(:file) => String.t(),
          required(:id) => String.t(),
          required(:kind) => result_kind(),
          required(:status) => :pass | :fail | :blocked,
          required(:reason) => String.t() | nil
        }

  @typedoc "Result of loading `baselines/pool_coverage.tsv` passed from `Preme.Oracle.Runner`."
  @type baseline_result :: {:ok, Baseline.baseline_doc()} | {:error, term()}

  @typedoc "Callback executing a single scenario map against the card store and token index."
  @type run_scenario_fn :: (map(), String.t(), CardStore.t(), TokenIndex.t() -> scenario_result())

  @doc """
  Validates and runs a template scenario file (`family:`), checking schema,
  `templates:` header coverage, scenario execution via `run_fn`, and
  per-scenario template provenance.

  Returns a list of `:template_scenario` results in declaration order (preceded
  by any header-coverage failure).
  """
  @spec run_template_file(
          map(),
          String.t(),
          CardStore.t(),
          TokenIndex.t(),
          Library.t(),
          run_scenario_fn()
        ) :: [scenario_result()]
  def run_template_file(doc, rel, %CardStore{} = store, token_index, %Library{} = library, run_fn)
      when is_map(doc) and is_function(run_fn, 4) do
    case validate_template_file_schema(doc, rel) do
      {:error, reason} ->
        [fail_result(rel, "<format>", :template_scenario, reason)]

      {:ok, header_keys, scenarios} ->
        header_fails = check_template_header_coverage(header_keys, scenarios, rel)

        scenario_results =
          Enum.map(scenarios, fn s ->
            run_one_template_scenario(s, header_keys, rel, store, token_index, library, run_fn)
          end)

        header_fails ++ scenario_results
    end
  end

  @doc """
  Validates and runs a tiered card file (`tier: 1` or `tier: 2`).

  Verifies non-Foundations membership, `oracle_id`/`name` consistency, ruling
  dispositions, full card compilation, Tier 1 `lines:` freshness, and
  `baselines/pool_coverage.tsv` IR fingerprint parity. For Tier 2 files,
  appends the scenario results executed via `run_fn` (keeping their `:scenario`
  kind so pending-scenario rules apply only to scenarios, never to the card
  check itself).
  """
  @spec run_tiered_card_file(
          map(),
          String.t(),
          CardStore.t(),
          TokenIndex.t(),
          Library.t(),
          baseline_result(),
          run_scenario_fn()
        ) :: [scenario_result()]
  def run_tiered_card_file(
        doc,
        rel,
        %CardStore{} = store,
        token_index,
        %Library{} = library,
        baseline_result,
        run_fn
      )
      when is_map(doc) and is_function(run_fn, 4) do
    case doc["tier"] do
      1 ->
        run_tier1_file(doc, rel, store, token_index, library, baseline_result)

      2 ->
        run_tier2_file(doc, rel, store, token_index, library, baseline_result, run_fn)

      other ->
        [
          fail_result(
            rel,
            "<tier>",
            :tier1,
            "invalid tier #{inspect(other)} for #{inspect(doc["card"])}"
          )
        ]
    end
  end

  # --- Template file helpers ---

  defp validate_template_file_schema(doc, rel) do
    with :ok <- validate_template_family(doc["family"], Path.basename(rel, ".yaml")),
         {:ok, header_keys} <- validate_template_headers(doc["templates"]),
         {:ok, scenarios} <- validate_template_scenarios(doc["scenarios"]) do
      {:ok, header_keys, scenarios}
    end
  end

  defp validate_template_family(family, expected) when is_binary(family) and family != "" do
    if family == expected do
      :ok
    else
      {:error,
       "template file family #{inspect(family)} does not match file name #{inspect(expected <> ".yaml")}"}
    end
  end

  defp validate_template_family(_other, _expected),
    do: {:error, "template file missing or invalid family"}

  defp validate_template_headers(templates) when is_map(templates) and map_size(templates) > 0 do
    Enum.reduce_while(templates, {:ok, MapSet.new()}, fn {tid, spec}, {:ok, acc} ->
      case validate_template_header_entry(tid, spec) do
        :ok -> {:cont, {:ok, MapSet.put(acc, tid)}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp validate_template_headers(_other),
    do: {:error, "template file missing or empty templates map"}

  defp validate_template_header_entry(tid, _spec) when not (is_binary(tid) and tid != "") do
    {:error, "template file has non-string or empty template key: #{inspect(tid)}"}
  end

  defp validate_template_header_entry(tid, %{} = spec) do
    extra_keys = Map.keys(spec) -- ["pattern"]

    cond do
      extra_keys != [] ->
        {:error, "templates.#{tid}: unknown key(s) #{Enum.join(extra_keys, ", ")}"}

      not (is_binary(spec["pattern"]) and spec["pattern"] != "") ->
        {:error, "templates.#{tid}: pattern must be a non-empty string"}

      true ->
        :ok
    end
  end

  defp validate_template_header_entry(tid, other) do
    {:error, "templates.#{tid}: must be a map with pattern, got #{inspect(other)}"}
  end

  defp validate_template_scenarios([_ | _] = scenarios) do
    if Enum.all?(scenarios, &is_map/1) do
      {:ok, scenarios}
    else
      {:error, "template file contains non-map scenario entry"}
    end
  end

  defp validate_template_scenarios(_other),
    do: {:error, "template file missing or empty scenarios list"}

  defp check_template_header_coverage(header_keys, scenarios, rel) do
    covered =
      scenarios
      |> Enum.map(& &1["template"])
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> MapSet.new()

    uncovered =
      header_keys
      |> MapSet.difference(covered)
      |> MapSet.to_list()
      |> Enum.sort()

    case uncovered do
      [] ->
        []

      ids ->
        [
          fail_result(
            rel,
            "<templates>",
            :template_scenario,
            "template(s) listed in templates: have no scenario: #{Enum.join(ids, ", ")}"
          )
        ]
    end
  end

  defp run_one_template_scenario(s, header_keys, rel, store, token_index, library, run_fn) do
    res = %{run_fn.(s, rel, store, token_index) | kind: :template_scenario}

    if res.status == :fail do
      res
    else
      case verify_template_provenance(s, header_keys, store, library) do
        :ok -> res
        {:fail, reason} -> %{res | status: :fail, reason: reason}
      end
    end
  end

  defp verify_template_provenance(scenario, header_keys, store, library) do
    with {:ok, expected} <- fetch_scenario_template(scenario, header_keys),
         {:ok, card_name, cited_lines} <- fetch_template_cites(scenario),
         :ok <- verify_cited_card_in_setup(scenario["setup"], card_name),
         {:ok, defn} <- fetch_compiled_card_by_name(store, card_name),
         :ok <- verify_cited_lines_in_range(defn, cited_lines) do
      verify_card_uses_template(defn, cited_lines, expected, library)
    end
  end

  defp fetch_scenario_template(scenario, header_keys) do
    case scenario["template"] do
      tid when is_binary(tid) and tid != "" ->
        if MapSet.member?(header_keys, tid) do
          {:ok, tid}
        else
          {:fail, "scenario template #{inspect(tid)} is not listed under templates:"}
        end

      other ->
        {:fail, "template scenario missing or invalid template field: #{inspect(other)}"}
    end
  end

  defp fetch_template_cites(%{"cites" => %{} = cites}) do
    card = cites["card"]
    lines = cites["lines"]

    cond do
      not (is_binary(card) and card != "") ->
        {:fail, "template scenario missing or invalid cites.card: #{inspect(card)}"}

      not (is_list(lines) and lines != [] and Enum.all?(lines, &(is_integer(&1) and &1 >= 1))) ->
        {:fail, "template scenario for #{card} missing or invalid cites.lines: #{inspect(lines)}"}

      true ->
        {:ok, card, lines}
    end
  end

  defp fetch_template_cites(_), do: {:fail, "template scenario missing cites map"}

  defp verify_cited_card_in_setup(setup, card_name) do
    if MapSet.member?(extract_setup_card_names(setup), card_name) do
      :ok
    else
      {:fail, "cites.card #{inspect(card_name)} does not appear in setup"}
    end
  end

  defp extract_setup_card_names(setup) when is_map(setup) do
    for p <- @players,
        is_map(setup[p]),
        z <- @setup_zones,
        entries = setup[p][z],
        is_list(entries),
        entry <- entries,
        name <- entry_card_names(entry),
        into: MapSet.new() do
      name
    end
  end

  defp extract_setup_card_names(_), do: MapSet.new()

  defp entry_card_names(name) when is_binary(name), do: [name]
  defp entry_card_names(%{"card" => name}) when is_binary(name), do: [name]
  defp entry_card_names(%{"token_of" => _}), do: []

  defp entry_card_names(map) when is_map(map) and map_size(map) == 1 do
    [{label, val}] = Map.to_list(map)
    if label in @reserved_labels, do: [], else: entry_card_names(val)
  end

  defp entry_card_names(_), do: []

  defp fetch_compiled_card_by_name(store, card_name) do
    case CardStore.fetch_by_name(store, card_name) do
      {:ok, %CardDefinition{supported?: true} = defn} ->
        {:ok, defn}

      {:ok, %CardDefinition{unsupported_reason: reason}} ->
        {:fail, "cites.card #{card_name} does not compile in full (#{inspect(reason)})"}

      {:error, _} ->
        fallback_non_normal_card_error(store, card_name)
    end
  end

  defp fallback_non_normal_card_error(%CardStore{by_oracle_id: by_id}, card_name) do
    case Enum.find(
           Map.values(by_id),
           &(&1.name == card_name and &1.layout not in ["token", "emblem"])
         ) do
      %{unsupported_reason: reason} ->
        {:fail, "cites.card #{card_name} does not compile in full (#{inspect(reason)})"}

      nil ->
        {:fail, "cites.card #{card_name} is not found in card store"}
    end
  end

  defp verify_cited_lines_in_range(%CardDefinition{} = defn, cited_lines) do
    line_count = length(CardDefinition.all_oracle_lines(defn))
    bad = Enum.reject(cited_lines, &(&1 in 1..line_count//1))

    if bad == [] do
      :ok
    else
      {:fail,
       "cites.lines [#{Enum.join(bad, ", ")}] out of range for #{defn.name} (has #{line_count} line(s))"}
    end
  end

  defp verify_card_uses_template(%CardDefinition{} = defn, cited_lines, expected, library) do
    case match_all_abilities(defn, library) do
      {:error, unmatched} ->
        {:fail,
         "cites.card #{defn.name} does not compile in full; unmatched abilities: #{format_unmatched(unmatched)}"}

      {:ok, matched_pairs} ->
        check_expected_in_cited_ids(defn.name, matched_pairs, cited_lines, expected)
    end
  end

  defp check_expected_in_cited_ids(card_name, matched_pairs, cited_lines, expected) do
    cited_ids =
      matched_pairs
      |> Enum.flat_map(fn {_ab, meta} ->
        Matcher.used_template_ids_for_lines(meta, cited_lines)
      end)
      |> Enum.uniq()

    if expected in cited_ids do
      :ok
    else
      all_ids =
        matched_pairs
        |> Enum.flat_map(fn {_ab, meta} -> Matcher.all_used_template_ids(meta) end)
        |> Enum.uniq()

      {:fail, format_template_mismatch(card_name, cited_lines, expected, cited_ids, all_ids)}
    end
  end

  defp format_template_mismatch(card_name, cited_lines, expected, cited_ids, all_ids) do
    base =
      "#{card_name} cites.lines [#{Enum.join(cited_lines, ", ")}] did not use template #{inspect(expected)}; " <>
        "used on cited lines: #{inspect(cited_ids)}"

    if cited_ids == [] and all_ids != [] do
      base <> " (card used overall: #{inspect(all_ids)})"
    else
      base
    end
  end

  # --- Tiered card file helpers ---

  defp run_tier1_file(doc, rel, store, token_index, library, baseline_result) do
    if doc["scenarios"] in [nil, []] do
      [
        verify_tiered_card(
          doc,
          rel,
          "<tier1>",
          :tier1,
          store,
          token_index,
          library,
          baseline_result
        )
      ]
    else
      [
        fail_result(
          rel,
          "<tier1>",
          :tier1,
          "Tier 1 card file for #{doc["card"]} must not have scenarios"
        )
      ]
    end
  end

  defp run_tier2_file(doc, rel, store, token_index, library, baseline_result, run_fn) do
    card_res =
      verify_tiered_card(
        doc,
        rel,
        "<tier2>",
        :tier2,
        store,
        token_index,
        library,
        baseline_result
      )

    case validate_tier2_scenarios(doc, token_index) do
      {:ok, scenarios} ->
        [card_res | Enum.map(scenarios, &run_fn.(&1, rel, store, token_index))]

      {:fail, reason} ->
        [card_res, fail_result(rel, "<format>", :tier2, reason)]
    end
  end

  defp validate_tier2_scenarios(doc, token_index) do
    case doc["scenarios"] do
      [] ->
        validate_tier2_empty_scenarios(doc, token_index)

      [_ | _] = scenarios ->
        if Enum.all?(scenarios, &is_map/1) do
          {:ok, scenarios}
        else
          {:fail, "Tier 2 card file for #{doc["card"]} contains non-map scenario entry"}
        end

      _ ->
        {:fail, "Tier 2 card file for #{doc["card"]} missing or invalid scenarios list"}
    end
  end

  defp validate_tier2_empty_scenarios(doc, token_index) do
    rulings = doc["rulings"]
    oid = doc["oracle_id"]
    own_ruling_ids = Map.get(token_index, :own_ruling_oracle_ids)

    cond do
      not is_nil(rulings) and not is_map(rulings) ->
        {:fail, "Tier 2 card file for #{doc["card"]} has non-map rulings"}

      has_tested_ruling?(rulings) ->
        {:fail, "Tier 2 card file for #{doc["card"]} has a tested ruling but scenarios is empty"}

      is_struct(own_ruling_ids, MapSet) and is_binary(oid) and
          not MapSet.member?(own_ruling_ids, oid) ->
        {:fail,
         "Tier 2 card file for #{doc["card"]} has no own rulings and must have at least one scenario"}

      not has_out_of_scope_or_not_applicable_ruling?(rulings) ->
        {:fail,
         "Tier 2 card file for #{doc["card"]} has empty scenarios without any out_of_scope or not_applicable ruling"}

      true ->
        {:ok, []}
    end
  end

  defp verify_tiered_card(doc, rel, id, kind, store, token_index, library, baseline_result) do
    card_name = doc["card"]

    with :ok <- validate_card_name(card_name),
         {:ok, oid} <- fetch_required_oracle_id(doc, card_name),
         :ok <- reject_foundations_tier(oid, card_name, token_index),
         :ok <- check_tier_header_rules(doc, oid, card_name, token_index),
         {:ok, defn} <- fetch_card_by_oracle_id(store, oid, card_name),
         :ok <- check_full_compilation(defn, library),
         :ok <- check_tier1_lines(doc, defn),
         :ok <- check_baseline_fingerprint(defn, baseline_result) do
      %{file: rel, id: id, kind: kind, status: :pass, reason: nil}
    else
      {:fail, reason} -> fail_result(rel, id, kind, reason)
    end
  end

  defp check_tier_header_rules(%{"tier" => 1} = doc, oid, card_name, token_index) do
    rulings = doc["rulings"]
    own_ruling_ids = Map.get(token_index, :own_ruling_oracle_ids)

    cond do
      not is_nil(rulings) and not is_map(rulings) ->
        {:fail, "Tier 1 card file for #{card_name} has non-map rulings"}

      has_tested_ruling?(rulings) ->
        {:fail, "Tier 1 card file for #{card_name} must not have tested rulings"}

      is_struct(own_ruling_ids, MapSet) and MapSet.member?(own_ruling_ids, oid) ->
        {:fail,
         "Tier 1 card file for #{card_name} has own rulings (cards_sharing < 3): not Tier 1"}

      true ->
        :ok
    end
  end

  defp check_tier_header_rules(%{"tier" => 2} = doc, _oid, card_name, _token_index) do
    rulings = doc["rulings"]

    cond do
      Map.has_key?(doc, "lines") ->
        {:fail, "Tier 2 card file for #{card_name} must not have lines:"}

      not is_nil(rulings) and not is_map(rulings) ->
        {:fail, "Tier 2 card file for #{card_name} has non-map rulings"}

      true ->
        :ok
    end
  end

  defp check_tier_header_rules(_doc, _oid, _card_name, _token_index), do: :ok

  defp has_tested_ruling?(rulings) when is_map(rulings) do
    Enum.any?(rulings, fn {_id, disp} -> disp == "tested" end)
  end

  defp has_tested_ruling?(_), do: false

  defp has_out_of_scope_or_not_applicable_ruling?(rulings) when is_map(rulings) do
    Enum.any?(rulings, fn
      {_id, %{"out_of_scope" => reason}} when is_binary(reason) and reason != "" -> true
      {_id, %{"not_applicable" => reason}} when is_binary(reason) and reason != "" -> true
      _ -> false
    end)
  end

  defp has_out_of_scope_or_not_applicable_ruling?(_), do: false

  defp validate_card_name(name) when is_binary(name) and name != "", do: :ok

  defp validate_card_name(other),
    do: {:fail, "tiered card file missing or invalid card: #{inspect(other)}"}

  defp fetch_required_oracle_id(%{"oracle_id" => oid}, _card_name)
       when is_binary(oid) and oid != "",
       do: {:ok, oid}

  defp fetch_required_oracle_id(_doc, card_name),
    do: {:fail, "tiered card file for #{card_name} missing or invalid oracle_id"}

  defp reject_foundations_tier(oid, card_name, token_index) do
    fdn_ids = Map.get(token_index, :card_oracle_ids, [])

    if oid in fdn_ids do
      {:fail, "Foundations card #{card_name} (#{oid}) must not have a tier"}
    else
      :ok
    end
  end

  defp fetch_card_by_oracle_id(store, oid, card_name) do
    case CardStore.fetch_by_oracle_id(store, oid) do
      {:ok, %CardDefinition{name: ^card_name} = defn} ->
        {:ok, defn}

      {:ok, %CardDefinition{name: actual}} ->
        {:fail, "oracle_id #{oid} refers to #{actual}, not #{card_name}"}

      {:error, _} ->
        {:fail, "card #{card_name} (#{oid}) not found in card store"}
    end
  end

  defp check_tier1_lines(%{"tier" => 1} = doc, %CardDefinition{} = defn) do
    expected = CardDefinition.all_oracle_lines(defn)

    cond do
      not Map.has_key?(doc, "lines") ->
        {:fail, "Tier 1 card file for #{defn.name} is missing required lines:"}

      doc["lines"] != expected ->
        {:fail,
         "Tier 1 card file for #{defn.name} has stale or mismatched lines: (file has #{inspect(doc["lines"])}, card has #{inspect(expected)})"}

      true ->
        :ok
    end
  end

  defp check_tier1_lines(_doc, _defn), do: :ok

  defp check_full_compilation(%CardDefinition{supported?: true}, _library), do: :ok

  defp check_full_compilation(
         %CardDefinition{unsupported_reason: reason} = defn,
         library
       )
       when elem(reason, 0) in [:unmatched_ability, :invalid_ability] do
    case match_all_abilities(defn, library) do
      {:error, unmatched} ->
        {:fail,
         "#{defn.name} does not compile in full; unmatched abilities: #{format_unmatched(unmatched)}"}

      {:ok, _} ->
        {:fail, "#{defn.name} does not compile in full (#{inspect(defn.unsupported_reason)})"}
    end
  end

  defp check_full_compilation(%CardDefinition{} = defn, _library) do
    {:fail, "#{defn.name} does not compile in full: #{inspect(defn.unsupported_reason)}"}
  end

  defp check_baseline_fingerprint(%CardDefinition{} = defn, {:error, reason}) do
    {:fail, "cannot verify baseline IR for #{defn.name}: #{inspect(reason)}"}
  end

  defp check_baseline_fingerprint(%CardDefinition{} = defn, {:ok, %{entries: entries}}) do
    face_lists =
      case defn.faces do
        [_ | _] = faces -> Enum.map(faces, & &1.abilities)
        [] -> [defn.abilities]
      end

    actual_fp = Fingerprint.ir_hash(face_lists)

    case Map.fetch(entries, defn.oracle_id) do
      :error ->
        {:fail,
         "#{defn.name} (#{defn.oracle_id}) has no row in baselines/pool_coverage.tsv (current IR: #{actual_fp}); regenerate baseline"}

      {:ok, %{ir_fingerprint: ^actual_fp}} ->
        :ok

      {:ok, %{ir_fingerprint: base_fp}} ->
        {:fail,
         "#{defn.name} (#{defn.oracle_id}) IR fingerprint differs from baseline: baseline=#{base_fp}, current=#{actual_fp}"}
    end
  end

  # --- Shared ability matching helpers ---

  defp match_all_abilities(%CardDefinition{faces: [_ | _] = faces}, library) do
    {matched, unmatched} =
      Enum.reduce(faces, {[], []}, fn face, {m_acc, u_acc} ->
        {fm, fu} = match_face_abilities_with_offset(face, library, face.line_offset)
        {m_acc ++ fm, u_acc ++ fu}
      end)

    case unmatched do
      [] -> {:ok, matched}
      list -> {:error, list}
    end
  end

  defp match_all_abilities(%CardDefinition{} = defn, library) do
    {matched, unmatched} = match_face_abilities_with_offset(defn, library, 0)

    case unmatched do
      [] -> {:ok, matched}
      list -> {:error, list}
    end
  end

  defp match_face_abilities_with_offset(face, library, offset) do
    info = %{
      name: face.name,
      supertypes: face.supertypes,
      types: face.types,
      subtypes: face.subtypes
    }

    spell_card? = :instant in face.types or :sorcery in face.types
    norm_abilities = Normalizer.normalize(face.oracle_text, info)
    station_card? = Matcher.station_card?(norm_abilities)

    {matched_rev, unmatched_rev} =
      Enum.reduce(norm_abilities, {[], []}, fn ab, {m_acc, u_acc} ->
        case Matcher.match(library, ab, spell_card?: spell_card?, station_card?: station_card?) do
          {:ok, _compiled, meta} ->
            shifted_ab = %{ab | line: ab.line + offset}
            shifted_meta = shift_meta_lines(meta, offset)
            {[{shifted_ab, shifted_meta} | m_acc], u_acc}

          :nomatch ->
            {m_acc, [%{ab | line: ab.line + offset} | u_acc]}
        end
      end)

    {Enum.reverse(matched_rev), Enum.reverse(unmatched_rev)}
  end

  defp shift_meta_lines(meta, 0), do: meta

  defp shift_meta_lines(%{line_template_ids: lmap} = meta, offset) when is_map(lmap) do
    shifted = Map.new(lmap, fn {k, v} -> {k + offset, v} end)
    %{meta | line_template_ids: shifted}
  end

  defp shift_meta_lines(meta, _offset), do: meta

  defp format_unmatched(unmatched) do
    Enum.map_join(unmatched, "; ", fn ab -> "line #{ab.line}: #{inspect(ab.text)}" end)
  end

  defp fail_result(rel, id, kind, reason) do
    %{file: rel, id: id, kind: kind, status: :fail, reason: reason}
  end
end
