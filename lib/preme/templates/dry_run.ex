defmodule Preme.Templates.DryRun do
  @moduledoc """
  Dry-run verifier for proposed template additions kept in a YAML file strictly
  outside `templates/`.

  Never writes to `templates/`. The pipeline:
    1. Rejects any proposed file located inside `templates_dir`.
    2. Loads the base library merged in memory with the proposed additions,
       capturing per-entry decode errors.
    3. Runs `Preme.Templates.Checker.check_all/2` against Foundations and
       pool-wide card-name checks against the target `%Preme.CardPool{}`.
    4. Compiles the pool in parallel comparing base vs. merged libraries,
       collecting newly matched abilities, changed/lost abilities, card status
       diffs, unused proposed IDs, and CR 607.2a/607.2b advisory linked-exile
       warnings.
    5. Checks pool-wide top-level, slot, modal-bullet, nested-body, and
       proposed-subject ambiguity across deduplicated abilities.
    6. Enforces Foundations invariance across all 517 cards, 30 tokens, and 2
       emblems in `data/derived/fdn.json`.

  A dry run passes (`ok?: true`) only when decode errors, template check errors,
  pool ambiguity errors, Foundations changes, and `no_longer_compiling` cards
  are all empty.
  """

  alias Preme.CardPool
  alias Preme.IR.Op
  alias Preme.Templates
  alias Preme.Templates.Checker
  alias Preme.Templates.Loader
  alias Preme.Templates.Loader.Library
  alias Preme.Templates.Matcher
  alias Preme.Templates.Normalizer
  alias Preme.Templates.PoolCoverage

  @chunk_size 250
  @exile_link_ref_re ~r/\b(?:exiled (?:with|by)|(?:the|an|that|each|any|those) exiled cards?)\b/i

  @typedoc """
  Structured outcome returned inside `{:ok, result}` by `run/3`, including
  validation errors, ambiguity failures, Foundations invariance results,
  advisory CR 607.2a/607.2b linked-exile warnings, and per-ability / per-card
  base-vs-merged diffs.
  """
  @type result :: %{
          ok?: boolean(),
          proposed_path: Path.t(),
          pool: atom(),
          elapsed_ms: non_neg_integer(),
          decode_errors: [term()],
          check_errors: [term()],
          pool_ambiguity_errors: [term()],
          proposed_ids: MapSet.t(String.t()),
          unused_proposed_ids: [String.t()],
          exile_link_warnings: [map()],
          newly_matched: [map()],
          changed_abilities: [map()],
          newly_compiling: [map()],
          no_longer_compiling: [map()],
          changed_cards: [map()],
          foundations_changes: [map()],
          foundations_ok?: boolean()
        }

  @doc """
  Validates that `proposed_path` is strictly outside `templates_dir`
  (using `Path.expand/1` with trailing separator guard).
  """
  @spec validate_outside_templates_dir(Path.t(), Path.t()) :: :ok | {:error, term()}
  def validate_outside_templates_dir(proposed_path, templates_dir)
      when is_binary(proposed_path) and is_binary(templates_dir) do
    exp_prop = Path.expand(proposed_path)
    exp_dir = Path.expand(templates_dir)

    if exp_prop == exp_dir or String.starts_with?(exp_prop, exp_dir <> "/") do
      {:error, {:proposed_file_inside_templates_dir, proposed_path, templates_dir}}
    else
      :ok
    end
  end

  @doc """
  Runs the full dry-run pipeline for `proposed_path` against `pool` and `fdn`.

  Options:
    * `:templates_dir` — base templates directory (default `Templates.default_dir()`)
    * `:root` — repo root for loading `data/derived/fdn.json` (default `File.cwd!/0`)
    * `:fdn` — pre-decoded `fdn.json` map (optional, avoids re-reading in tests)
    * `:concurrency` — worker count (default `System.schedulers_online()`)
  """
  @spec run(Path.t(), CardPool.t(), keyword()) :: {:ok, result()} | {:error, term()}
  def run(proposed_path, %CardPool{} = pool, opts \\ []) when is_binary(proposed_path) do
    t0 = System.monotonic_time(:millisecond)
    templates_dir = Keyword.get(opts, :templates_dir, Templates.default_dir())
    root = Keyword.get(opts, :root, File.cwd!())
    concurrency = Keyword.get(opts, :concurrency, System.schedulers_online())

    with :ok <- validate_outside_templates_dir(proposed_path, templates_dir),
         {:ok, fdn} <- resolve_fdn(opts, root) do
      case Loader.load_with_additions(templates_dir, proposed_path) do
        {:error, {:proposed_entry_errors, errs}} ->
          {:ok,
           empty_failure_result(
             proposed_path,
             pool.name,
             System.monotonic_time(:millisecond) - t0,
             errs,
             []
           )}

        {:error, reason} ->
          {:error, reason}

        {:ok, loaded} ->
          run_checks_and_diff(%{
            proposed_path: proposed_path,
            pool: pool,
            fdn: fdn,
            base_lib: loaded.base,
            merged_lib: loaded.merged,
            proposed_entries: loaded.proposed_entries,
            proposed_ids: loaded.proposed_ids,
            concurrency: concurrency,
            t0: t0
          })
      end
    end
  end

  @doc """
  Formats a dry-run `result()` for human review on stdout.

  Options:
    * `:sample` — maximum example card names printed per grouped text/IR pair
      (default `5`)
    * `:ungrouped` — when `true`, list every newly matched ability individually
      instead of grouping by proposed template ID and semantic IR (default
      `false`)
  """
  @spec format(result(), keyword()) :: String.t()
  def format(res, opts \\ []) do
    sample_n = Keyword.get(opts, :sample, 5)
    ungrouped? = Keyword.get(opts, :ungrouped, false)
    elapsed_s = Float.round(res.elapsed_ms / 1000.0, 2)

    header = [
      "Dry run: #{res.proposed_path} (pool=#{res.pool}, #{elapsed_s}s)",
      "Status: #{if res.ok?, do: "PASS", else: "FAIL"}",
      "Decode errors:         #{length(res.decode_errors)}",
      "Template check errors: #{length(res.check_errors)}",
      "Pool ambiguity errors: #{length(res.pool_ambiguity_errors)}",
      "Newly matched abilities: #{length(res.newly_matched)}",
      "Changed/lost abilities:  #{length(res.changed_abilities)}",
      "Cards newly compiling:   #{length(res.newly_compiling)}",
      "Cards no longer compiling: #{length(res.no_longer_compiling)}",
      "Cards with changed IR:   #{length(res.changed_cards)}",
      "Exile-link warnings (advisory): #{length(Map.get(res, :exile_link_warnings, []))}",
      "Foundations changes:     #{length(res.foundations_changes)} (#{if res.foundations_ok?, do: "OK", else: "FAIL"})"
    ]

    sections =
      format_errors("Decode errors (per proposed entry)", res.decode_errors) ++
        format_errors("D18/D19 template check errors", res.check_errors) ++
        format_errors("Pool ambiguity errors", res.pool_ambiguity_errors) ++
        format_errors("Rejected abilities", Map.get(res, :rejected_abilities, [])) ++
        format_foundations_changes(res.foundations_changes) ++
        format_unused_proposed(Map.get(res, :unused_proposed_ids, [])) ++
        format_exile_link_warnings(Map.get(res, :exile_link_warnings, [])) ++
        format_card_changes("Cards newly compiling", res.newly_compiling) ++
        format_card_changes("Cards no longer compiling", res.no_longer_compiling) ++
        format_card_changes("Cards with changed IR", res.changed_cards) ++
        format_changed_abilities(res.changed_abilities) ++
        format_newly_matched(res.newly_matched, res.proposed_ids, sample_n, ungrouped?)

    Enum.join(header ++ sections, "\n")
  end

  @doc """
  Writes machine-readable JSONL records to `path` for every newly matched
  ability (with inspected IR), advisory exile-link warning, changed/lost
  ability, and card compilation status transition.
  """
  @spec write_jsonl(result(), Path.t()) :: :ok
  def write_jsonl(res, path) when is_binary(path) do
    File.mkdir_p!(Path.dirname(path))

    newly_lines =
      Enum.map(res.newly_matched, fn ab ->
        JSON.encode!(%{
          "record" => "newly_matched_ability",
          "oracle_id" => ab.oracle_id,
          "card_name" => ab.card_name,
          "face_index" => ab.face_index,
          "face_name" => ab.face_name,
          "line" => ab.line,
          "raw" => ab.raw,
          "normalized" => ab.normalized,
          "stage" => Atom.to_string(ab.stage),
          "template_ids" => ab.template_ids,
          "subject_template_ids" => Map.get(ab, :subject_template_ids, []),
          "nested_template_ids" => Map.get(ab, :nested_template_ids, []),
          "ir_fingerprint" => ab.ir_fingerprint,
          "ir" => inspect(ab.compiled, pretty: false, limit: :infinity)
        }) <> "\n"
      end)

    warning_lines =
      Enum.map(Map.get(res, :exile_link_warnings, []), fn w ->
        JSON.encode!(%{
          "record" => "exile_link_warning",
          "oracle_id" => w.oracle_id,
          "card_name" => w.card_name,
          "face_index" => w.face_index,
          "face_name" => w.face_name,
          "line" => w.line,
          "normalized" => w.normalized,
          "referencing_lines" => w.referencing_lines
        }) <> "\n"
      end)

    changed_lines =
      Enum.map(res.changed_abilities, fn ch ->
        JSON.encode!(%{
          "record" => "changed_ability",
          "oracle_id" => ch.oracle_id,
          "card_name" => ch.card_name,
          "face_index" => ch.face_index,
          "line" => ch.line,
          "normalized" => ch.normalized,
          "before_fingerprint" => ch.before_fingerprint,
          "after_fingerprint" => ch.after_fingerprint,
          "before_template_ids" => ch.before_template_ids,
          "after_template_ids" => ch.after_template_ids
        }) <> "\n"
      end)

    card_lines =
      Enum.map(res.newly_compiling ++ res.no_longer_compiling ++ res.changed_cards, fn c ->
        JSON.encode!(%{
          "record" => Atom.to_string(c.kind),
          "oracle_id" => c.oracle_id,
          "name" => c.name,
          "foundations" => c.foundations?,
          "before_fingerprint" => Map.get(c, :before_fingerprint),
          "after_fingerprint" => Map.get(c, :after_fingerprint)
        }) <> "\n"
      end)

    File.write!(path, newly_lines ++ warning_lines ++ changed_lines ++ card_lines)
    :ok
  end

  # --- Pipeline Internals ---

  defp resolve_fdn(opts, root) do
    case Keyword.get(opts, :fdn) do
      %{} = fdn ->
        {:ok, fdn}

      nil ->
        path = Path.join([root, "data", "derived", "fdn.json"])

        case File.read(path) do
          {:ok, bin} -> {:ok, JSON.decode!(bin)}
          {:error, reason} -> {:error, {:fdn_file_not_found, path, reason}}
        end
    end
  end

  defp empty_failure_result(proposed_path, pool_name, elapsed_ms, decode_errs, check_errs) do
    %{
      ok?: false,
      proposed_path: proposed_path,
      pool: pool_name,
      elapsed_ms: elapsed_ms,
      decode_errors: decode_errs,
      check_errors: check_errs,
      pool_ambiguity_errors: [],
      proposed_ids: MapSet.new(),
      unused_proposed_ids: [],
      exile_link_warnings: [],
      newly_matched: [],
      changed_abilities: [],
      newly_compiling: [],
      no_longer_compiling: [],
      changed_cards: [],
      foundations_changes: [],
      foundations_ok?: true
    }
  end

  defp run_checks_and_diff(ctx) do
    fdn_check_errs =
      case Checker.check_all(ctx.merged_lib, ctx.fdn) do
        :ok -> []
        {:error, errs} -> errs
      end

    pool_name_errs = Checker.check_proposed_card_names(ctx.proposed_entries, ctx.pool.cards)
    check_errs = Enum.uniq(fdn_check_errs ++ pool_name_errs)

    if check_errs != [] do
      {:ok,
       %{
         empty_failure_result(
           ctx.proposed_path,
           ctx.pool.name,
           System.monotonic_time(:millisecond) - ctx.t0,
           [],
           check_errs
         )
         | proposed_ids: ctx.proposed_ids
       }}
    else
      execute_pool_diff(ctx)
    end
  end

  defp execute_pool_diff(ctx) do
    %{
      proposed_path: proposed_path,
      pool: pool,
      fdn: fdn,
      base_lib: base_lib,
      merged_lib: merged_lib,
      proposed_ids: proposed_ids,
      concurrency: concurrency,
      t0: t0
    } = ctx

    fdn_card_ids =
      fdn
      |> Map.get("cards", [])
      |> MapSet.new(&Map.get(&1, "oracle_id", ""))

    chunk_results =
      pool.cards
      |> Enum.chunk_every(@chunk_size)
      |> Task.async_stream(
        fn chunk ->
          Enum.map(chunk, &compare_card(&1, base_lib, merged_lib, fdn_card_ids))
        end,
        max_concurrency: concurrency,
        ordered: true,
        timeout: :infinity
      )
      |> Enum.flat_map(fn {:ok, items} -> items end)

    newly_matched = Enum.flat_map(chunk_results, & &1.newly_matched)
    changed_abilities = Enum.flat_map(chunk_results, & &1.changed_abilities)
    newly_compiling = Enum.flat_map(chunk_results, & &1.newly_compiling)
    no_longer_compiling = Enum.flat_map(chunk_results, & &1.no_longer_compiling)
    changed_cards = Enum.flat_map(chunk_results, & &1.changed_cards)
    exile_link_warnings = Enum.flat_map(chunk_results, & &1.exile_link_warnings)

    used_proposed_ids =
      newly_matched
      |> Enum.flat_map(&all_ability_template_ids/1)
      |> Enum.map(&normalize_template_id/1)
      |> MapSet.new()

    unused_proposed_ids =
      proposed_ids
      |> Enum.reject(&MapSet.member?(used_proposed_ids, &1))
      |> Enum.sort()

    # Deduplicate ALL unique {spell_card?, norm_ab} across the pool (both matched and
    # unmatched) so Matcher.diagnose_ambiguities/3 and subject-phrase scanners catch
    # top-level shadowing, slot-level ambiguity (:ambiguous_subject, etc.), modal-bullet
    # ambiguity, and every occurrence of library-derived inner quoted/reflexive/delayed
    # bodies — never silently dropping an ambiguity behind :nomatch.
    unique_abilities =
      chunk_results
      |> Enum.flat_map(& &1.merged_ability_keys)
      |> Enum.uniq_by(fn {spell?, norm_ab, _card_name} ->
        {spell?, norm_ab.text, norm_ab.bullets}
      end)

    proposed_subjects = Map.get(ctx.proposed_entries, :subjects, [])

    pool_amb_errs =
      (Checker.check_pool_ambiguity(merged_lib, unique_abilities, concurrency: concurrency) ++
         Checker.check_pool_subject_ambiguity(
           merged_lib,
           proposed_subjects,
           unique_abilities,
           concurrency: concurrency
         ))
      |> Enum.uniq()

    # Foundations invariance gate across ALL 517 cards, 30 tokens, and 2 emblems.
    fdn_changes = check_foundations_invariance(fdn, base_lib, merged_lib)

    elapsed_ms = System.monotonic_time(:millisecond) - t0
    fdn_ok? = fdn_changes == []
    ok? = pool_amb_errs == [] and fdn_ok? and no_longer_compiling == []

    {:ok,
     %{
       ok?: ok?,
       proposed_path: proposed_path,
       pool: pool.name,
       elapsed_ms: elapsed_ms,
       decode_errors: [],
       check_errors: [],
       pool_ambiguity_errors: pool_amb_errs,
       rejected_abilities: Enum.flat_map(chunk_results, & &1.rejected_abilities),
       proposed_ids: proposed_ids,
       unused_proposed_ids: unused_proposed_ids,
       exile_link_warnings: exile_link_warnings,
       newly_matched: newly_matched,
       changed_abilities: changed_abilities,
       newly_compiling: Enum.sort_by(newly_compiling, &{&1.name, &1.oracle_id}),
       no_longer_compiling: Enum.sort_by(no_longer_compiling, &{&1.name, &1.oracle_id}),
       changed_cards: Enum.sort_by(changed_cards, &{&1.name, &1.oracle_id}),
       foundations_changes: fdn_changes,
       foundations_ok?: fdn_ok?
     }}
  end

  defp compare_card(raw, %Library{} = base_lib, %Library{} = merged_lib, fdn_ids) do
    base_res = PoolCoverage.analyze_card(raw, base_lib, fdn_ids, true)
    merged_res = PoolCoverage.analyze_card(raw, merged_lib, fdn_ids, true)

    {newly, changed, merged_keys} =
      compare_card_abilities(raw, base_res.abilities, merged_res.abilities)

    {nc, nlc, cc} = compare_card_status(base_res, merged_res)
    warnings = detect_exile_link_warnings(newly, merged_res.abilities)

    %{
      newly_matched: newly,
      changed_abilities: changed,
      newly_compiling: nc,
      no_longer_compiling: nlc,
      changed_cards: cc,
      exile_link_warnings: warnings,
      rejected_abilities:
        for(
          %{validation_error: error} = ab <- merged_res.abilities,
          not is_nil(error),
          do: {ab.card_name, ab.line, error}
        ),
      merged_ability_keys: merged_keys
    }
  end

  defp compare_card_abilities(raw, base_abs, merged_abs) do
    norm_lookup = build_norm_lookup(raw)

    Enum.zip(base_abs, merged_abs)
    |> Enum.reduce({[], [], []}, &accumulate_ability_diff(&1, &2, norm_lookup))
    |> then(fn {n, c, k} ->
      {Enum.reverse(n), Enum.reverse(c), Enum.reverse(k)}
    end)
  end

  defp build_norm_lookup(raw) do
    raw
    |> PoolCoverage.extract_faces()
    |> Enum.with_index()
    |> Enum.flat_map(&normalize_face_for_lookup/1)
    |> Map.new()
  end

  defp normalize_face_for_lookup({face, idx}) do
    face_name = Map.get(face, "name") || ""
    tl = Map.get(face, "type_line") || ""
    {left, _} = Preme.CardLoader.split_type_line(tl)
    supertypes = if String.contains?(left, "Legendary"), do: [:legendary], else: []

    Normalizer.normalize(Map.get(face, "oracle_text") || "", %{
      name: face_name,
      supertypes: supertypes,
      type_line: tl
    })
    |> Enum.map(fn ab -> {{idx, ab.line}, ab} end)
  end

  defp accumulate_ability_diff({b, m}, {new_acc, chg_acc, keys_acc}, norm_lookup) do
    norm_ab = Map.fetch!(norm_lookup, {m.face_index, m.line})
    next_keys = [{m.spell_card?, norm_ab, m.card_name} | keys_acc]

    cond do
      not b.matched? and m.matched? ->
        {[m | new_acc], chg_acc, next_keys}

      ability_changed?(b, m) ->
        {new_acc, [build_changed_ability(b, m) | chg_acc], next_keys}

      true ->
        {new_acc, chg_acc, next_keys}
    end
  end

  defp ability_changed?(%{matched?: true} = b, m) do
    not m.matched? or b.ir_fingerprint != m.ir_fingerprint
  end

  defp ability_changed?(_b, _m), do: false

  defp build_changed_ability(b, m) do
    %{
      oracle_id: b.oracle_id,
      card_name: b.card_name,
      face_index: b.face_index,
      line: b.line,
      normalized: b.normalized,
      before_fingerprint: b.ir_fingerprint,
      after_fingerprint: m.ir_fingerprint,
      before_template_ids: b.template_ids,
      after_template_ids: m.template_ids,
      before_compiled: b.compiled,
      after_compiled: m.compiled
    }
  end

  defp compare_card_status(base_res, merged_res) do
    cond do
      not base_res.compiles? and merged_res.compiles? ->
        {[
           %{
             kind: :newly_compiling,
             oracle_id: merged_res.oracle_id,
             name: merged_res.name,
             foundations?: merged_res.foundations?,
             after_fingerprint: merged_res.ir_fingerprint
           }
         ], [], []}

      base_res.compiles? and not merged_res.compiles? ->
        {[],
         [
           %{
             kind: :no_longer_compiling,
             oracle_id: base_res.oracle_id,
             name: base_res.name,
             foundations?: base_res.foundations?,
             before_fingerprint: base_res.ir_fingerprint,
             broken_abilities: collect_broken_abilities(base_res.abilities, merged_res.abilities)
           }
         ], []}

      base_res.compiles? and merged_res.compiles? and
          base_res.ir_fingerprint != merged_res.ir_fingerprint ->
        {[], [],
         [
           %{
             kind: :changed_ir,
             oracle_id: merged_res.oracle_id,
             name: merged_res.name,
             foundations?: merged_res.foundations?,
             before_fingerprint: base_res.ir_fingerprint,
             after_fingerprint: merged_res.ir_fingerprint
           }
         ]}

      true ->
        {[], [], []}
    end
  end

  defp collect_broken_abilities(base_abs, merged_abs) do
    Enum.zip(base_abs, merged_abs)
    |> Enum.flat_map(fn
      {%{matched?: true} = b, %{matched?: false}} ->
        [
          %{
            face_index: b.face_index,
            line: b.line,
            normalized: b.normalized,
            before_template_ids: b.template_ids
          }
        ]

      _ ->
        []
    end)
  end

  defp check_foundations_invariance(fdn, base_lib, merged_lib) do
    cards = Map.get(fdn, "cards", [])
    {tokens, emblems, _placeholders} = Checker.classify_fdn_tokens(Map.get(fdn, "tokens", []))

    records =
      Enum.map(cards, &{:card, "normal", &1}) ++
        Enum.map(tokens, &{:token, "token", &1}) ++
        Enum.map(emblems, &{:emblem, "emblem", &1})

    Checker.flat_map_in_chunks(records, fn {kind, layout, rec} ->
      raw = %{
        "oracle_id" => Map.get(rec, "oracle_id") || "",
        "name" => Map.get(rec, "name") || "",
        "layout" => layout,
        "mana_cost" => Map.get(rec, "mana_cost") || "",
        "type_line" => Map.get(rec, "type_line") || "",
        "power" => Map.get(rec, "power"),
        "toughness" => Map.get(rec, "toughness"),
        "loyalty" => Map.get(rec, "loyalty"),
        "oracle_text" => Enum.join(Map.get(rec, "lines") || [], "\n")
      }

      base_res = PoolCoverage.analyze_card(raw, base_lib, MapSet.new(), false)
      merged_res = PoolCoverage.analyze_card(raw, merged_lib, MapSet.new(), false)

      base_sig =
        {base_res.compiles?, base_res.ir_fingerprint,
         Enum.map(base_res.abilities, &{&1.line, &1.matched?, &1.ir_fingerprint})}

      merged_sig =
        {merged_res.compiles?, merged_res.ir_fingerprint,
         Enum.map(merged_res.abilities, &{&1.line, &1.matched?, &1.ir_fingerprint})}

      if base_sig == merged_sig do
        []
      else
        [
          %{
            kind: kind,
            oracle_id: raw["oracle_id"],
            name: raw["name"],
            before_compiles?: base_res.compiles?,
            after_compiles?: merged_res.compiles?,
            before_fingerprint: base_res.ir_fingerprint,
            after_fingerprint: merged_res.ir_fingerprint
          }
        ]
      end
    end)
  end

  # --- Formatting Helpers ---

  defp format_errors(_title, []), do: []

  defp format_errors(title, errs) do
    lines = Enum.map(errs, fn err -> "  - #{inspect(err)}" end)
    ["", "#{title} (#{length(errs)}):"] ++ lines
  end

  defp format_foundations_changes([]), do: []

  defp format_foundations_changes(changes) do
    lines =
      Enum.map(changes, fn c ->
        "  ! [#{c.kind}] #{c.name} (#{c.oracle_id}): " <>
          "compiles #{c.before_compiles?} -> #{c.after_compiles?}, " <>
          "IR #{c.before_fingerprint || "none"} -> #{c.after_fingerprint || "none"}"
      end)

    ["", "Foundations invariance FAILURES (#{length(changes)}):"] ++ lines
  end

  defp format_card_changes(_title, []), do: []

  defp format_card_changes(title, cards) do
    shown = Enum.take(cards, 30)
    more = length(cards) - length(shown)

    lines = Enum.flat_map(shown, &format_card_change/1)

    tail = if more > 0, do: ["  ... and #{more} more"], else: []
    ["", "#{title} (#{length(cards)}):"] ++ lines ++ tail
  end

  defp format_card_change(c) do
    fdn_tag = if c.foundations?, do: " [FOUNDATIONS]", else: ""

    case c.kind do
      :newly_compiling ->
        ["  + #{c.name}#{fdn_tag} (#{c.after_fingerprint})"]

      :no_longer_compiling ->
        header = "  - #{c.name}#{fdn_tag} (was #{c.before_fingerprint})"
        [header | Enum.map(Map.get(c, :broken_abilities, []), &format_broken_ability/1)]

      :changed_ir ->
        ["  ~ #{c.name}#{fdn_tag}: #{c.before_fingerprint} -> #{c.after_fingerprint}"]
    end
  end

  defp format_broken_ability(ab) do
    "      broken ability (face #{ab.face_index}, line #{ab.line}): #{ab.normalized}"
  end

  defp format_changed_abilities([]), do: []

  defp format_changed_abilities(changed) do
    shown = Enum.take(changed, 20)
    more = length(changed) - length(shown)

    lines =
      Enum.flat_map(shown, fn ch ->
        [
          "  ~ #{ch.card_name} (face #{ch.face_index}, line #{ch.line}): #{ch.normalized}",
          "      before [#{Enum.join(ch.before_template_ids, " + ")}]: #{inspect(ch.before_compiled)}",
          "      after  [#{Enum.join(ch.after_template_ids, " + ")}]: #{inspect(ch.after_compiled)}"
        ]
      end)

    tail = if more > 0, do: ["  ... and #{more} more"], else: []
    ["", "Changed/lost abilities (#{length(changed)}):"] ++ lines ++ tail
  end

  defp format_newly_matched([], _proposed_ids, _sample_n, _ungrouped?), do: []

  defp format_newly_matched(newly, _proposed_ids, _sample_n, true) do
    lines =
      Enum.flat_map(newly, fn ab ->
        subj_lines =
          format_optional_id_line("    subjects: ", Map.get(ab, :subject_template_ids, []))

        nested_lines =
          format_optional_id_line("    nested:   ", Map.get(ab, :nested_template_ids, []))

        [
          "  * #{ab.card_name} (face #{ab.face_index}, line #{ab.line}) [#{Enum.join(ab.template_ids, " + ")}]",
          "    text: #{ab.normalized}"
        ] ++
          subj_lines ++
          nested_lines ++
          ["    ir:   #{format_ir_for_review(ab.compiled)}"]
      end)

    ["", "Newly matched abilities (ungrouped, #{length(newly)}):"] ++ lines
  end

  defp format_newly_matched(newly, proposed_ids, sample_n, false) do
    by_template = Enum.group_by(newly, &ability_review_group_key(&1, proposed_ids))

    sections =
      by_template
      |> Enum.sort_by(fn {tid, items} -> {-length(items), tid} end)
      |> Enum.flat_map(&format_template_review_section(&1, sample_n))

    ["", "Newly matched abilities for review (#{length(newly)} total):"] ++ sections
  end

  defp ability_review_group_key(ab, proposed_ids) do
    hit =
      ab
      |> all_ability_template_ids()
      |> Enum.find_value(fn id ->
        norm_id = normalize_template_id(id)
        if MapSet.member?(proposed_ids, norm_id), do: norm_id
      end)

    hit || Enum.join(ab.template_ids, " + ")
  end

  defp format_template_review_section({tid, items}, sample_n) do
    groups =
      items
      |> Enum.group_by(&{&1.normalized, semantic_ir(&1.compiled)})
      |> Enum.map(fn {{norm, _sem}, group} ->
        card_names = group |> Enum.map(& &1.card_name) |> Enum.uniq() |> Enum.sort()
        %{norm: norm, count: length(card_names), cards: card_names, sample: hd(group)}
      end)
      |> Enum.sort_by(&{-&1.count, &1.norm})

    group_lines = Enum.flat_map(groups, &format_review_group(&1, sample_n))

    [
      "",
      "### Proposed template `#{tid}` (#{length(items)} abilities, #{length(groups)} distinct text/IR pairs)"
    ] ++ group_lines
  end

  defp format_review_group(g, sample_n) do
    sample_cards = Enum.take(g.cards, sample_n)
    extra = g.count - length(sample_cards)
    suffix = if extra > 0, do: " (+#{extra} more)", else: ""
    cards_str = Enum.join(sample_cards, ", ") <> suffix

    subj_lines =
      format_optional_id_line("    subjects:  ", Map.get(g.sample, :subject_template_ids, []))

    nested_lines =
      format_optional_id_line("    nested:    ", Map.get(g.sample, :nested_template_ids, []))

    [
      "  [#{g.count} card(s)] #{g.norm}",
      "    templates: #{Enum.join(g.sample.template_ids, " + ")}"
    ] ++
      subj_lines ++
      nested_lines ++
      [
        "    cards:     #{cards_str}",
        "    ir:        #{format_ir_for_review(g.sample.compiled)}"
      ]
  end

  defp format_optional_id_line(_prefix, []), do: []
  defp format_optional_id_line(prefix, ids), do: [prefix <> Enum.join(ids, ", ")]

  defp all_ability_template_ids(ab) do
    ab.template_ids ++
      Map.get(ab, :subject_template_ids, []) ++
      Map.get(ab, :nested_template_ids, [])
  end

  defp normalize_template_id(id) when is_binary(id), do: Matcher.normalize_template_id(id)

  defp format_unused_proposed([]), do: []

  defp format_unused_proposed(unused) do
    ["", "Unused proposed entries (0 newly matched abilities): #{Enum.join(unused, ", ")}"]
  end

  defp format_exile_link_warnings([]), do: []

  defp format_exile_link_warnings(warnings) do
    lines =
      Enum.flat_map(warnings, fn w ->
        refs =
          Enum.map_join(w.referencing_lines, "; ", fn r ->
            "line #{r.line}: #{r.normalized}"
          end)

        [
          "  ! #{w.card_name} (face #{w.face_index}, line #{w.line}): #{w.normalized}",
          "      other paragraph references exiled card(s): #{refs}"
        ]
      end)

    ["", "Exile-link warnings (CR 607.2a advisory, #{length(warnings)}):"] ++ lines
  end

  @doc """
  CR 607.2a / 607.2b advisory detector shared by `DryRun` and `MeaningDump`:
  warns when either:
    1. A target ability in `newly` compiles to an unlinked exile (effect, cost,
       or replacement redirect) while another paragraph on the same face
       references exiled cards; OR
    2. A target ability in `newly` references exiled cards while an already-
       matched sibling paragraph on the same face compiles to an unlinked exile.
  """
  @spec detect_exile_link_warnings([map()], [map()]) :: [map()]
  def detect_exile_link_warnings([], _all_abs), do: []

  def detect_exile_link_warnings(newly, all_abs) do
    forward = Enum.flat_map(newly, &check_ability_exile_link_warning(&1, all_abs))
    newly_keys = MapSet.new(newly, &{&1.face_index, &1.line})
    reverse = detect_reverse_exile_link_warnings(newly, all_abs, newly_keys)

    merge_exile_link_warnings(forward ++ reverse)
  end

  defp check_ability_exile_link_warning(m, all_abs) do
    if ability_has_unlinked_exile?(m.compiled) do
      refs = exile_referencing_sibling_lines(m, all_abs)
      build_exile_link_warning(m, refs)
    else
      []
    end
  end

  defp detect_reverse_exile_link_warnings(newly, all_abs, newly_keys) do
    newly_refs = Enum.filter(newly, &Regex.match?(@exile_link_ref_re, &1.normalized))

    Enum.flat_map(newly_refs, fn ref_ab ->
      all_abs
      |> Enum.filter(fn other ->
        other.face_index == ref_ab.face_index and other.line != ref_ab.line and
          other.matched? and not MapSet.member?(newly_keys, {other.face_index, other.line}) and
          ability_has_unlinked_exile?(other.compiled)
      end)
      |> Enum.flat_map(fn exile_ab ->
        build_exile_link_warning(exile_ab, [%{line: ref_ab.line, normalized: ref_ab.normalized}])
      end)
    end)
  end

  defp merge_exile_link_warnings(warnings) do
    warnings
    |> Enum.reduce({[], %{}}, fn w, {order, by_key} ->
      key = {w.oracle_id, w.face_index, w.line}

      case Map.fetch(by_key, key) do
        {:ok, existing} ->
          merged_refs =
            (existing.referencing_lines ++ w.referencing_lines)
            |> Enum.uniq_by(& &1.line)
            |> Enum.sort_by(& &1.line)

          {order, Map.put(by_key, key, %{existing | referencing_lines: merged_refs})}

        :error ->
          {[key | order], Map.put(by_key, key, w)}
      end
    end)
    |> then(fn {order, by_key} ->
      order |> Enum.reverse() |> Enum.map(&Map.fetch!(by_key, &1))
    end)
  end

  defp exile_referencing_sibling_lines(m, all_abs) do
    all_abs
    |> Enum.filter(fn other ->
      other.face_index == m.face_index and other.line != m.line and
        Regex.match?(@exile_link_ref_re, other.normalized)
    end)
    |> Enum.map(fn other -> %{line: other.line, normalized: other.normalized} end)
  end

  defp build_exile_link_warning(_m, []), do: []

  defp build_exile_link_warning(m, refs) do
    [
      %{
        oracle_id: m.oracle_id,
        card_name: m.card_name,
        face_index: m.face_index,
        face_name: m.face_name,
        line: m.line,
        normalized: m.normalized,
        referencing_lines: refs
      }
    ]
  end

  defp ability_has_unlinked_exile?(nil), do: false

  defp ability_has_unlinked_exile?(%{} = ab) do
    replacement_redirect_unlinked_exile?(ab) or
      costs_have_unlinked_exile?(Map.get(ab, :cost)) or
      choices_have_unlinked_exile?(Map.get(ab, :choice)) or
      effect_has_unlinked_exile?(Map.get(ab, :effect)) or
      Enum.any?(Map.get(ab, :modes, []), &ability_has_unlinked_exile?/1) or
      Enum.any?(Map.get(ab, :statics, []), &ability_has_unlinked_exile?/1) or
      mods_have_unlinked_exile?(Map.get(ab, :modifications, []))
  end

  defp ability_has_unlinked_exile?(_), do: false

  defp replacement_redirect_unlinked_exile?(
         %{
           kind: :replacement,
           modification: {:redirect, :exile}
         } = ab
       ) do
    not Map.get(ab, :link_to_source?, false)
  end

  defp replacement_redirect_unlinked_exile?(_), do: false

  defp choices_have_unlinked_exile?(choices) when is_list(choices) do
    Enum.any?(choices, fn
      %{cost: costs} -> costs_have_unlinked_exile?(costs)
      _ -> false
    end)
  end

  defp choices_have_unlinked_exile?(_), do: false

  defp costs_have_unlinked_exile?(costs) when is_list(costs) do
    Enum.any?(costs, &cost_elem_has_unlinked_exile?/1)
  end

  defp costs_have_unlinked_exile?(_), do: false

  defp cost_elem_has_unlinked_exile?({:exile, :self}), do: false
  defp cost_elem_has_unlinked_exile?({:exile_from_graveyard, :self}), do: false

  defp cost_elem_has_unlinked_exile?(elem) when is_tuple(elem) and tuple_size(elem) >= 2 do
    tag = elem(elem, 0)

    if is_atom(tag) and (tag == :exile or String.starts_with?(Atom.to_string(tag), "exile_")) do
      last = elem(elem, tuple_size(elem) - 1)
      not (is_map(last) and Map.get(last, :link_to_source?, false))
    else
      false
    end
  end

  defp cost_elem_has_unlinked_exile?(_), do: false

  defp mods_have_unlinked_exile?(mods) when is_list(mods) do
    Enum.any?(mods, fn
      {:layer6, {:grant_ability, inner_ab}} -> ability_has_unlinked_exile?(inner_ab)
      _ -> false
    end)
  end

  defp mods_have_unlinked_exile?(_), do: false

  defp effect_has_unlinked_exile?(nil), do: false

  defp effect_has_unlinked_exile?(eff) do
    eff
    |> Op.reachable_ops()
    |> Enum.any?(&op_has_unlinked_exile?/1)
  end

  defp op_has_unlinked_exile?({:exile, _}), do: true
  defp op_has_unlinked_exile?({:exile_top, _, _}), do: true
  defp op_has_unlinked_exile?({:exile_until, _, _}), do: false

  defp op_has_unlinked_exile?({:move_zone, _, :exile, opts}) when is_map(opts),
    do: not Map.get(opts, :link_to_source?, false)

  defp op_has_unlinked_exile?({:choose_and_move, _, _, _, :exile, opts}) when is_map(opts),
    do: not Map.get(opts, :link_to_source?, false)

  defp op_has_unlinked_exile?({:choose_and_move, _, _, _, :exile, _}), do: true

  defp op_has_unlinked_exile?({:look_top_and_pick, _, _, _, opts}) when is_map(opts) do
    exiles? = Map.get(opts, :destination) == :exile or Map.get(opts, :rest_destination) == :exile
    exiles? and not Map.get(opts, :link_to_source?, false)
  end

  defp op_has_unlinked_exile?({:look_top_and_pile_split, _, _, _, opts}) when is_map(opts) do
    exiles? =
      Enum.any?([:destination, :rest_destination, :chosen_dest, :other_dest], fn k ->
        Map.get(opts, k) == :exile
      end)

    exiles? and not Map.get(opts, :link_to_source?, false)
  end

  defp op_has_unlinked_exile?({:search_library, _, _, %{destination: :exile} = opts}),
    do: not Map.get(opts, :link_to_source?, false)

  defp op_has_unlinked_exile?({:reveal_until_and_move, _, _, :exile}), do: true

  defp op_has_unlinked_exile?({:reveal_until_and_move, _, _, opts}) when is_map(opts) do
    exiles? = Map.get(opts, :match_dest) == :exile or Map.get(opts, :rest_dest) == :exile
    exiles? and not Map.get(opts, :link_to_source?, false)
  end

  defp op_has_unlinked_exile?(
         {:register_effect, :replacement, %{modification: {:redirect, :exile}} = spec}
       ),
       do: not Map.get(spec, :link_to_source?, false)

  defp op_has_unlinked_exile?({:create_delayed_trigger, %{body: body}}),
    do: ability_has_unlinked_exile?(body)

  defp op_has_unlinked_exile?({:add_mana_tracked, _, _, %{body: body}}),
    do: ability_has_unlinked_exile?(body)

  defp op_has_unlinked_exile?({:may_pay_cost, _, costs, {:reflexive_trigger, body}}),
    do: costs_have_unlinked_exile?(costs) or ability_has_unlinked_exile?(body)

  defp op_has_unlinked_exile?({:may_pay_cost, _, costs, _spec}),
    do: costs_have_unlinked_exile?(costs)

  defp op_has_unlinked_exile?({:counter_unless_pays, _, costs, _}),
    do: costs_have_unlinked_exile?(costs)

  defp op_has_unlinked_exile?({:queue_reflexive_trigger, body}),
    do: ability_has_unlinked_exile?(body)

  defp op_has_unlinked_exile?({:create_emblem, _, inner_ab}),
    do: ability_has_unlinked_exile?(inner_ab)

  defp op_has_unlinked_exile?({:register_effect, :continuous, %{modifications: mods}}),
    do: mods_have_unlinked_exile?(mods)

  defp op_has_unlinked_exile?({:create_token, _, spec, _}),
    do: token_spec_has_unlinked_exile?(spec)

  defp op_has_unlinked_exile?({:create_token, _, spec, _, _}),
    do: token_spec_has_unlinked_exile?(spec)

  defp op_has_unlinked_exile?(_), do: false

  defp token_spec_has_unlinked_exile?({:custom, %{abilities: abs}, _}) when is_list(abs),
    do: Enum.any?(abs, &ability_has_unlinked_exile?/1)

  defp token_spec_has_unlinked_exile?({:copy_of, _, %{add_abilities: abs}}) when is_list(abs),
    do: Enum.any?(abs, &ability_has_unlinked_exile?/1)

  defp token_spec_has_unlinked_exile?(_), do: false

  defp semantic_ir(compiled) when is_map(compiled), do: Map.drop(compiled, [:id, :line, :text])
  defp semantic_ir(other), do: other

  defp format_ir_for_review(nil), do: "nil"

  defp format_ir_for_review(compiled) when is_map(compiled) do
    # Strip boilerplate line/id/text so the reviewer focuses immediately on semantics (kind, targets, effect, etc.).
    compact = Map.drop(compiled, [:id, :line, :text])

    inspect(compact, pretty: true, width: 100, limit: :infinity)
    |> String.replace("\n", "\n               ")
  end
end
