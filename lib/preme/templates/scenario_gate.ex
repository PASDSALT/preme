defmodule Preme.Templates.ScenarioGate do
  @moduledoc """
  Enforces scenario coverage and reference integrity for the template library.

  Checks four invariants across `templates/` and `oracle/scenarios/templates/*.yaml`:

    * **Coverage:** Every template ID in `abilities.yaml` (except `:deck_rule`
      copy-limit templates per CR 100.2a), `clauses.yaml`, `prefixes.yaml`,
      `keywords.yaml`, parameterized matcher keywords, checked subject-grammar
      entries, and `subjects.yaml` that is not exercised by any Foundations
      card (517), token (30), or emblem (2) must be named by at least one
      scenario's `template:` field in `oracle/scenarios/templates/*.yaml`,
      unless listed in the committed shrinking exception list
      (`baselines/template_scenario_exceptions.txt`).
    * **File schema:** Each template scenario file must declare a `family:`
      matching its filename stem, a non-empty `templates:` map of
      `id => %{"pattern" => non_empty_string}`, and a non-empty `scenarios:`
      list whose `template:` IDs appear in the file's `templates:` header.
    * **Reference validity:** Every template ID referenced by a scenario or
      `templates:` header must exist in the template library, unless exempted by
      `:pending` entries for uncompiled cards.
    * **No stale exceptions:** Every entry in the exception list must still be
      a checked library template ID that is neither used by Foundations nor
      already covered by a template scenario.

  Kept separate from `Preme.Templates.Checker.check_all/2` so
  `Preme.Templates.DryRun` can validate proposed templates before scenarios are
  authored.
  """

  alias Preme.Templates.Checker
  alias Preme.Templates.Loader.Library
  alias Preme.Templates.Matcher
  alias Preme.Templates.Normalizer
  alias Preme.Templates.SubjectGrammar

  @default_exceptions_rel "baselines/template_scenario_exceptions.txt"
  @default_scenarios_rel Path.join(["oracle", "scenarios", "templates"])

  @typedoc """
  Structured error tuple returned by `check/5`:

    * `{:invalid_template_scenario_file, {rel_path, reason}}` — malformed YAML
      file, missing/mismatched `family:`, invalid `templates:` header, or a
      scenario missing/unlisted `template:`
    * `{:missing_template_scenario, template_id}` — checked template ID unused
      by Foundations, uncovered by any template scenario, and not in exceptions
    * `{:unknown_scenario_template, {rel_path, where, template_id}}` — template
      ID named in a file header or scenario that does not exist in `library`
    * `{:stale_template_exception, {template_id, reason}}` — exception entry
      that is `:not_in_library`, `:used_by_foundations`, or `:covered_by_scenario`
  """
  @type gate_error ::
          {:invalid_template_scenario_file, {String.t(), term()}}
          | {:missing_template_scenario, String.t()}
          | {:unknown_scenario_template, {String.t(), term(), String.t()}}
          | {:stale_template_exception, {String.t(), atom()}}

  @doc "Default path of the committed shrinking template-scenario exception list."
  @spec default_exceptions_path(Path.t()) :: Path.t()
  def default_exceptions_path(root \\ File.cwd!()), do: Path.join(root, @default_exceptions_rel)

  @doc "Default directory containing template scenario YAML files."
  @spec default_scenarios_dir(Path.t()) :: Path.t()
  def default_scenarios_dir(root \\ File.cwd!()), do: Path.join(root, @default_scenarios_rel)

  @doc """
  Reads the committed template-scenario exception list (one ID per non-empty,
  non-`#` line). Returns `{:ok, [String.t()]}` preserving file order so callers
  can check sorting/uniqueness, or `{:error, reason}`.
  """
  @spec read_exceptions(Path.t()) :: {:ok, [String.t()]} | {:error, term()}
  def read_exceptions(path \\ default_exceptions_path()) when is_binary(path) do
    case File.read(path) do
      {:ok, content} ->
        ids =
          content
          |> String.split(~r/\r?\n/, trim: true)
          |> Enum.map(&String.trim/1)
          |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))

        {:ok, ids}

      {:error, reason} ->
        {:error, {:exceptions_read_error, path, reason}}
    end
  end

  @doc """
  Computes the `MapSet` of all normalized template IDs (own, subject, and
  nested) used by any Foundations card (517), token (30), or emblem (2) in `fdn`.
  """
  @spec foundations_used_ids(Library.t(), map()) :: MapSet.t(String.t())
  def foundations_used_ids(%Library{} = library, fdn) when is_map(fdn) do
    cards = Map.get(fdn, "cards", [])
    {tokens, emblems, _placeholders} = Checker.classify_fdn_tokens(Map.get(fdn, "tokens", []))

    Enum.reduce(cards ++ tokens ++ emblems, MapSet.new(), fn rec, acc ->
      collect_record_used_ids(rec, library, acc)
    end)
  end

  @doc """
  Checks `library` against `fdn`, `template_scenarios` (a directory path or a
  list of `{rel_path, decoded_doc}` pairs), and `exceptions` (enumerable of
  template ID strings). Returns `:ok` or `{:error, [gate_error()]}`.

  Options:
    * `:pending` — map of `"<rel_path>#<id>" => {:card, name} | :challenge`
      (parsed from `baselines/oracle_pending.tsv`). Unknown template IDs
      referenced only by scenarios marked pending for an uncompiled card
      (`{:card, _}`) are exempted so scenarios authored ahead of template
      support do not fail the gate prematurely.
  """
  @spec check(Library.t(), map(), Path.t() | [{String.t(), term()}], Enumerable.t(), keyword()) ::
          :ok | {:error, [gate_error()]}
  def check(%Library{} = library, fdn, template_scenarios, exceptions \\ [], opts \\ [])
      when is_map(fdn) and is_list(opts) do
    fdn_used = foundations_used_ids(library, fdn)
    exc_list = exceptions |> Enum.to_list() |> Enum.uniq() |> Enum.sort()
    exc_set = MapSet.new(exc_list)
    pending = Keyword.get(opts, :pending, %{})

    all_ids =
      Enum.map(library.abilities ++ library.clauses ++ library.prefixes, & &1.id) ++
        Enum.map(library.keyword_list, &"keyword:#{&1.atom}") ++
        Matcher.parameterized_keyword_ids() ++
        SubjectGrammar.checked_ids(library.subject_parts) ++
        Enum.map(library.subjects, & &1.id)

    # CR 100.2a: `:deck_rule` templates state deck-construction copy limits,
    # checked before a game starts and read by no game stage (`source_zones: []`).
    # They require no gameplay scenario, while remaining valid in `all_template_ids`.
    deck_rule_ids =
      library.abilities
      |> Enum.filter(&(&1.kind == :deck_rule))
      |> Enum.map(& &1.id)
      |> MapSet.new()

    checked_ids = MapSet.new(all_ids -- MapSet.to_list(deck_rule_ids))
    all_template_ids = MapSet.new(all_ids)

    {file_errors, covered_ids, referenced_entries} =
      load_and_extract_template_scenarios(template_scenarios)

    missing_errors =
      checked_ids
      |> MapSet.difference(fdn_used)
      |> MapSet.difference(covered_ids)
      |> MapSet.difference(exc_set)
      |> MapSet.to_list()
      |> Enum.sort()
      |> Enum.map(&{:missing_template_scenario, &1})

    pending_header_refs = compute_pending_header_refs(referenced_entries, pending)

    unknown_errors =
      referenced_entries
      |> Enum.reject(fn {rel, where, tid} ->
        MapSet.member?(all_template_ids, tid) or
          pending_unknown_ref?(rel, where, tid, pending, pending_header_refs)
      end)
      |> Enum.sort()
      |> Enum.map(&{:unknown_scenario_template, &1})

    stale_errors = check_stale_exceptions(exc_list, checked_ids, fdn_used, covered_ids)

    errors = file_errors ++ missing_errors ++ unknown_errors ++ stale_errors
    if errors == [], do: :ok, else: {:error, errors}
  end

  # --- Helpers ---

  defp collect_record_used_ids(rec, library, acc) do
    %{abilities: norm_abilities, spell_card?: spell_card?} = Normalizer.record(rec)

    options = Matcher.card_options(norm_abilities, spell_card?)

    Enum.reduce(norm_abilities, acc, fn ab, inner_acc ->
      case Matcher.match(library, ab, options) do
        {:ok, _compiled, meta} ->
          meta
          |> Matcher.all_used_template_ids()
          |> Enum.reduce(inner_acc, &MapSet.put(&2, &1))

        :nomatch ->
          inner_acc
      end
    end)
  end

  defp load_and_extract_template_scenarios(dir) when is_binary(dir) do
    if File.dir?(dir) do
      dir
      |> Path.join("*.yaml")
      |> Path.wildcard()
      |> Enum.sort()
      |> Enum.map(fn path ->
        rel = Path.basename(path)
        {rel, YamlElixir.read_from_file(path)}
      end)
      |> extract_from_loaded_docs()
    else
      {[], MapSet.new(), []}
    end
  end

  defp load_and_extract_template_scenarios(docs) when is_list(docs) do
    docs
    |> Enum.map(fn
      {rel, {:ok, _} = ok} -> {rel, ok}
      {rel, {:error, _} = err} -> {rel, err}
      {rel, doc} -> {rel, {:ok, doc}}
    end)
    |> extract_from_loaded_docs()
  end

  defp extract_from_loaded_docs(loaded) do
    Enum.reduce(loaded, {[], MapSet.new(), []}, fn {rel, res}, {errs, cov, refs} ->
      case res do
        {:error, reason} ->
          {errs ++ [{:invalid_template_scenario_file, {rel, reason}}], cov, refs}

        {:ok, doc} ->
          extract_one_doc(rel, doc, {errs, cov, refs})
      end
    end)
  end

  defp extract_one_doc(rel, doc, {errs, cov, refs}) when is_map(doc) do
    case validate_doc_shape(doc, rel) do
      :ok ->
        header_keys = doc["templates"] |> Map.keys() |> MapSet.new()
        header_refs = Enum.map(header_keys, fn tid -> {rel, :templates_header, tid} end)

        {next_errs, next_cov, scen_refs} =
          Enum.reduce(
            doc["scenarios"],
            {errs, cov, []},
            &extract_scenario_ref(rel, &1, header_keys, &2)
          )

        {next_errs, next_cov, refs ++ header_refs ++ Enum.reverse(scen_refs)}

      {:error, reason} ->
        {errs ++ [{:invalid_template_scenario_file, {rel, reason}}], cov, refs}
    end
  end

  defp extract_one_doc(rel, _other, {errs, cov, refs}) do
    {errs ++ [{:invalid_template_scenario_file, {rel, :not_a_map}}], cov, refs}
  end

  defp validate_doc_shape(doc, rel) do
    with :ok <- validate_doc_family(doc["family"], Path.basename(rel, ".yaml")),
         :ok <- validate_doc_templates(doc["templates"]) do
      validate_doc_scenarios(doc["scenarios"])
    end
  end

  defp validate_doc_family(family, expected) when is_binary(family) and family != "" do
    if family == expected, do: :ok, else: {:error, {:family_filename_mismatch, family, expected}}
  end

  defp validate_doc_family(_other, _expected), do: {:error, :missing_or_invalid_family}

  defp validate_doc_templates(t) when is_map(t) and map_size(t) > 0 do
    Enum.reduce_while(t, :ok, fn {tid, spec}, :ok ->
      case validate_doc_template_entry(tid, spec) do
        :ok -> {:cont, :ok}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp validate_doc_templates(t) when is_map(t), do: {:error, :empty_templates_map}
  defp validate_doc_templates(_other), do: {:error, :missing_or_invalid_templates_map}

  defp validate_doc_template_entry(tid, _spec) when not (is_binary(tid) and tid != "") do
    {:error, {:invalid_template_header_key, tid}}
  end

  defp validate_doc_template_entry(tid, %{} = spec) do
    extra = Map.keys(spec) -- ["pattern"]

    cond do
      extra != [] ->
        {:error, {:unknown_template_header_keys, tid, extra}}

      not (is_binary(spec["pattern"]) and spec["pattern"] != "") ->
        {:error, {:invalid_template_header_pattern, tid, spec["pattern"]}}

      true ->
        :ok
    end
  end

  defp validate_doc_template_entry(tid, other) do
    {:error, {:invalid_template_header_entry, tid, other}}
  end

  defp validate_doc_scenarios([]), do: {:error, :empty_scenarios_list}

  defp validate_doc_scenarios(scenarios) when is_list(scenarios) do
    if Enum.all?(scenarios, &is_map/1), do: :ok, else: {:error, :non_map_scenario_entry}
  end

  defp validate_doc_scenarios(_other), do: {:error, :missing_or_invalid_scenarios_list}

  defp extract_scenario_ref(rel, scenario, header_keys, {errs, cov, refs}) do
    sid = Map.get(scenario, "id", "?")

    case Map.get(scenario, "template") do
      tid when is_binary(tid) and tid != "" ->
        if MapSet.member?(header_keys, tid) do
          {errs, MapSet.put(cov, tid), [{rel, sid, tid} | refs]}
        else
          err = {:invalid_template_scenario_file, {rel, {:unlisted_scenario_template, sid, tid}}}
          {errs ++ [err], cov, [{rel, sid, tid} | refs]}
        end

      other ->
        err = {:invalid_template_scenario_file, {rel, {:missing_scenario_template, sid, other}}}
        {errs ++ [err], cov, refs}
    end
  end

  defp compute_pending_header_refs(_referenced_entries, pending) when map_size(pending) == 0 do
    MapSet.new()
  end

  defp compute_pending_header_refs(referenced_entries, pending) do
    referenced_entries
    |> Enum.reject(fn {_rel, where, _tid} -> where == :templates_header end)
    |> Enum.group_by(fn {rel, _sid, tid} -> {rel, tid} end)
    |> Enum.reduce(MapSet.new(), fn {{rel, tid}, scen_refs}, acc ->
      if all_scenarios_card_pending?(scen_refs, pending),
        do: MapSet.put(acc, {rel, tid}),
        else: acc
    end)
  end

  defp all_scenarios_card_pending?([], _pending), do: false

  defp all_scenarios_card_pending?(scen_refs, pending) do
    Enum.all?(scen_refs, fn {r, sid, _t} -> pending_card?(r, sid, pending) end)
  end

  defp pending_unknown_ref?(rel, :templates_header, tid, _pending, pending_header_refs) do
    MapSet.member?(pending_header_refs, {rel, tid})
  end

  defp pending_unknown_ref?(rel, sid, _tid, pending, _pending_header_refs) when is_binary(sid) do
    pending_card?(rel, sid, pending)
  end

  defp pending_unknown_ref?(_rel, _where, _tid, _pending, _pending_header_refs), do: false

  defp pending_card?(rel, sid, pending) when map_size(pending) > 0 do
    key = Path.join(@default_scenarios_rel, rel) <> "##{sid}"
    match?({:card, _}, Map.get(pending, key))
  end

  defp pending_card?(_rel, _sid, _pending), do: false

  defp check_stale_exceptions(exc_list, checked_ids, fdn_used, covered_ids) do
    Enum.flat_map(exc_list, fn id ->
      cond do
        not MapSet.member?(checked_ids, id) ->
          [{:stale_template_exception, {id, :not_in_library}}]

        MapSet.member?(fdn_used, id) ->
          [{:stale_template_exception, {id, :used_by_foundations}}]

        MapSet.member?(covered_ids, id) ->
          [{:stale_template_exception, {id, :covered_by_scenario}}]

        true ->
          []
      end
    end)
  end
end
