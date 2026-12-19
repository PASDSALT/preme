## 25. Batch K: Oracle Runner & Adapter Past Foundations

Design note for the engine-side oracle adapter and runner extensions past Foundations (D1, D5 "Tier rules settled 2026-12-04", D14, D18; oracle `d9d4fbc`). Companion template-gate and meaning-review dump design lives in `docs/TEMPLATES.md` §21. Batch K adds **zero** templates to `templates/*.yaml`, changes **no** rules of play, and keeps all 4,358 current Foundations oracle cases passing identically.

### 25.1 Pool Data for the Adapter (`scripts/data.sh`, `Preme.Oracle.TokenIndex`, `Preme.Oracle.Preflight`, `Preme.Oracle.Setup`)

1. **Copying `pool.json` (`scripts/data.sh`):**
   - `scripts/data.sh` adds `cp "$src"/derived/pool.json data/derived/` alongside `cp "$src"/derived/fdn.json data/derived/` so the adapter has the Vintage pool scope file (`oracle/scripts/build_scope.exs` schema: `%{"scope" => "vintage", "cards" => [...], "tokens" => [...]}`).

2. **Pool-wide `TokenIndex` with Foundations-only `card_oracle_ids` (`lib/preme/oracle/token_index.ex`):**
   - `TokenIndex.from_pool/2` (and `from_pool/1`) builds:
     - `by_maker :: %{card_name => [token_oracle_id]}` from every card in `pool["cards"]` with non-empty `"makes_tokens"` (covering all 32,454 Vintage-minus-Un pool cards and their tokens/emblems).
     - `token_meta :: %{token_oracle_id => %{name: String.t(), type_line: String.t()}}` from `pool["tokens"]`.
     - `card_oracle_ids :: [String.t()]` strictly from the **517 Foundations cards** (`fdn["cards"]`, or `pool["cards"]` filtered by `c["in_fdn"] == true` when called as `from_pool/1` in unit tests).
   - Keeping `card_oracle_ids` strictly Foundations-only preserves **both** D14 deck validation (`Runner.load_deck_pool/3` calls `Pool.from_oracle_ids(store, token_index.card_oracle_ids)`, so deck cases stay judged against the 517 cards of `fdn.json` and `not_in_scope` rejects any card outside Foundations even if it compiles in `CardStore`) **and** `scripts/mutate_worker.exs` (which reads `token_index.card_oracle_ids` as `fdn_ids` when building its small store).
   - `TokenIndex.load_default(root \\ File.cwd!())` loads `data/derived/fdn.json` (always required for Foundations `card_oracle_ids`; failing with `{:error, {:fdn_file_not_found, path}}` if absent) and `data/derived/pool.json` when present (returning `from_pool(pool, fdn)`), failing with `{:error, {:pool_file_not_found, path}}` when `scripts/data.sh` has not copied it. Only `require_pool?: false` falls back to `from_fdn(fdn)`. Even under fallback, any scenario using a non-Foundations `token_of` fails loudly in `Preflight` (`:unknown_token_maker`). `TokenIndex.from_fdn/1` remains intact for existing tests.
   - `TokenIndex.resolve/4` keeps all existing ambiguity and lookup error tuples unchanged:
     - `{:error, {:unknown_token_maker, maker}}`
     - `{:error, {:ambiguous_token_of, maker, oids}}` (when a maker produces multiple tokens and `token_name` is `nil`)
     - `{:error, {:unknown_token_name, maker, token_name}}`
     - `{:error, {:ambiguous_token_name, maker, token_name, many}}` (including the 7 pool cards that make two distinct tokens with the same name, such as Wurmcoil Engine, `SCENARIOS.md` "Starting state — Tokens")
     - `{:error, {:unknown_oracle_id, oid}}`

3. **Uncompiled or unknown cards/tokens in scenario `setup`:**
   - **Today:**
     - `CardStore.by_name` indexes only `layout == "normal"` cards (`CardStore.put/2`), while non-normal layouts (transform, split, modal_dfc, adventure, saga, class, etc.) live only in `store.by_oracle_id` with `supported?: false, unsupported_reason: {:unsupported_layout, layout}`.
     - `Preflight.check_card_supported/2` returns `{:blocked, "unsupported card: #{name}"}` for uncompiled normal-layout cards and `{:blocked, "unknown card: #{name}"}` for non-normal or absent cards; `Preflight.check_token_supported/4` returns `{:blocked, ...}` for uncompiled or unresolvable `token_of` entries.
     - `Runner.execute_scenario/5` records `{:blocked, reason}` as `status: :blocked`, and `Mix.Tasks.Preme.Oracle` raises **only** when `failed > 0`—so a scenario naming an uncompiled card exits 0 instead of failing! Moreover, `Setup.build/3` does not independently check `defn.supported?`.
   - **After Batch K:**
     - `Preflight.check/3` widens its return type to `:ok | {:fail, String.t()} | {:blocked, String.t()}`:
       - `check_card_supported/2`: returns `:ok` iff `CardStore.fetch_by_name(store, name)` finds `%{supported?: true}`. On `%{supported?: false, unsupported_reason: reason}`, returns `{:fail, "card does not compile: #{name} (#{inspect(reason)})"}`. On `{:error, {:unknown_card, _}}`, scans `store.by_oracle_id` (error path only, zero hot-path cost) for a non-token/non-emblem record matching `name` so unsupported-layout pool cards report `{:fail, "card does not compile: #{name} (#{inspect(defn.unsupported_reason)})"}`, and genuinely absent cards report `{:fail, "unknown card in setup: #{name}"}`.
       - `check_token_supported/4`: returns `{:fail, "token of #{maker} does not compile: #{defn.name} (#{inspect(defn.unsupported_reason)})"}` when resolved `defn.supported?` is false, and `{:fail, "cannot resolve token_of #{maker}: #{inspect(reason)}"}` on `TokenIndex.resolve/4` errors (including ambiguity).
       - `check_filler/2`: returns `{:fail, "filler basic land Plains does not compile"}` if filler `"Plains"` is unsupported.
       - All `Preflight` `Enum.reduce_while` loops propagate both `{:fail, _}` and `{:blocked, _}`.
       - All existing `{:blocked, _}` checks for unsupported scenario format constructs (unknown setup options, `-1/-1` counters, `using: foretell`, malformed `start` setups, etc.) stay `{:blocked, _}` so existing adapter tests remain green.
     - `Setup.validate_entry_constraints/5` adds a defense-in-depth guard rejecting `defn.supported? != true` with `{:error, {:unsupported_card, defn.name, defn.unsupported_reason}}`, and `Setup.fetch_filler_def/1` likewise requires `defn.supported? == true` (returning `{:error, {:unsupported_card, defn.name, defn.unsupported_reason}}` otherwise), ensuring no caller of `Setup.build/3` can construct a game state with an uncompiled card or filler.
     - `Runner.execute_scenario/5` already maps `{:fail, reason}` to `%{status: :fail, reason: reason}` (and catches exceptions via `rescue`), so any scenario naming an uncompiled card in setup **always fails with a reason naming the card, never passes, never silently blocks with exit 0, and never crashes the run**.

---

### 25.2 New Files in the Oracle Runner (`Preme.Oracle.Runner`)

1. **File discovery (`Runner.discover_files/2`):**
   - Extend default discovery under `oracle/scenarios/` from `~w(cards core interactions)` to `~w(cards core interactions templates)`. When `oracle/scenarios/templates/` does not exist yet, `Path.wildcard/1` returns `[]` with zero effect on the current 4,358 cases. Explicit path/directory arguments continue to work recursively.

2. **Runner context & `:persistent_term` bundle:**
   - `Runner.run/2` accepts optional `:library` (`%Library{}`), `:baseline` (`Baseline.baseline_doc()`), and `:baseline_path` (`Path.t()`) overrides for fixture tests, defaulting to `Templates.load(Templates.default_dir(root))` and `Baseline.read(Baseline.default_path(root))`.
   - The `:persistent_term` payload becomes `{store, token_index, deck_pool, library, baseline_result}` (where `baseline_result` is `{:ok, baseline_doc} | {:error, reason}`).
   - A missing/unreadable baseline file only causes failure when a card file with a `tier` is actually run, keeping Foundations-only, core, interaction, template, and custom-root unit tests unaffected when no baseline is needed.
   - `scripts/mutate_worker.exs` passes `library: lib` into `Runner.run/2`, so a template mutation's provenance checks run against the mutated library rather than the unmutated `templates/` directory.

3. **Template files (`scenarios/templates/*.yaml`, top-level `"family"`):**
   - Dispatch `%{"family" => _} = doc` **before** `%{"scenarios" => _}` in `run_file/5`:
     - Validate file-level schema (`SCENARIOS.md`):
       - `is_binary(doc["family"]) and doc["family"] != ""`,
       - `is_map(doc["templates"]) and map_size(doc["templates"]) > 0`,
       - `is_list(doc["scenarios"]) and doc["scenarios"] != []`,
       - every scenario entry is a map.
       - Any violation returns `[%{file: rel, id: "<format>", status: :fail, reason: ...}]`.
     - Check header coverage (`SCENARIOS.md`): every key listed in `doc["templates"]` must be named by at least one scenario's `"template"`. If any listed template has no scenario, prepend a `:fail` result (`id: "<templates>"`) naming the uncovered template(s).
     - For each scenario `s`:
       1. Execute `run_scenario(s, rel, store, token_index)` as any other scenario.
       2. Run **template provenance verification** (`verify_template_provenance(s, doc["templates"], store, library)`) whenever `run_scenario` returns `:pass` OR `:blocked` (so `:blocked` — which does not fail `mix preme.oracle` — can never mask an invalid template citation or uncompiled `cites.card`; if `run_scenario` already failed with `:fail`, keep that `:fail` result):
          - Require non-empty string `expected = s["template"]` listed as a key in `doc["templates"]`.
          - Require non-empty string `card_name = get_in(s, ["cites", "card"])` that **appears in `s["setup"]`** (as a bare string, `%{"card" => card_name}`, or labeled entry in any zone of `alice` or `bob`).
          - Verify `card_name` exists in `store` and compiles in full (`defn.supported? == true`; on miss/unsupported, fail naming `card_name` and `unsupported_reason`).
          - Require non-empty list of positive integers `cited_lines = get_in(s, ["cites", "lines"])`, with **every** line in `1..line_count` where `line_count = length(String.split(defn.oracle_text, "\n", trim: true))` (so out-of-range lines like `[1, 99]` fail even when line 1 matches).
          - Normalize `defn.oracle_text` (passing `%{name: defn.name, supertypes: defn.supertypes, types: defn.types, subtypes: defn.subtypes}`) and match every normalized ability via `Matcher.match(library, ab, spell_card?: :instant in defn.types or :sorcery in defn.types)`:
            - If any ability fails to match (`:nomatch`), fail naming `card_name` and the unmatched ability.
            - Compute each normalized ability's 1-based Oracle line coverage: `ab.line..ab.line` when `ab.bullets == nil`, or `ab.line..(ab.line + length(ab.bullets))` when `ab.bullets` is a non-empty modal bullet list (matching `SCENARIOS.md` / `build_scope.exs` line numbering).
            - Select all abilities whose covered lines intersect `MapSet.new(cited_lines)`.
            - Collect all template IDs used by those abilities across `meta.template_ids ++ Map.get(meta, :subject_template_ids, []) ++ Map.get(meta, :nested_template_ids, [])`, normalized through shared `Matcher.normalize_template_id/1` (stripping `"may:"`, `"if_kicked:"`, `"modal:"` prefixes and `":if"` suffixes, deduplicated in encounter order).
            - If `expected` is in `used_ids`, keep the `:pass` (or `:blocked`) result. Otherwise return `:fail` with a reason naming `expected`, `card_name`, `cited_lines`, and the IDs the cited lines did use (plus all IDs the card used overall when `used_ids` is empty).
   - **How template files count in totals:** 1 result per scenario (`length(scenarios)` total on valid template files, identical to core/card scenarios; no extra synthetic item).

4. **Card files with a `tier` (`scenarios/cards/*.yaml` carrying `"tier"`):**
   - Dispatch `%{"card" => card_name, "tier" => tier} = doc` **before** `%{"scenarios" => _}` in `run_file/5`:
     - Reject any `tier` not in `[1, 2]` with `[%{file: rel, id: "<tier>", status: :fail, reason: "invalid tier #{inspect(tier)} for #{card_name}"}]`.
     - **Shared compile + baseline + format check (`verify_tiered_card(doc, rel, id, store, token_index, library, baseline_result)`):**
       1. Require `doc["oracle_id"]` to be a non-empty string (no silent fallback to `fetch_by_name`).
       2. Reject `tier` on Foundations cards (`SCENARIOS.md`): if `doc["oracle_id"]` is in `MapSet.new(token_index.card_oracle_ids)`, fail with `"Foundations card #{card_name} must not have a tier"`.
       3. Fetch `defn` via `CardStore.fetch_by_oracle_id(store, doc["oracle_id"])` and verify `defn.name == card_name` (failing on miss or name mismatch).
       4. **Full compilation check:** if `defn.supported? != true`:
          - When `match?({:unmatched_ability, _, _}, defn.unsupported_reason)`: re-normalize `defn.oracle_text` (with `defn`'s parsed `supertypes`, `types`, `subtypes`) and match every ability non-short-circuiting against `library` so the failure reason names `card_name` and **every** unmatched ability (`line N: "<normalized>"`).
          - Otherwise (earlier blockers such as `{:unsupported_layout, _}`, `{:dynamic_power, _}`, `{:invalid_mana_cost, _}`, `{:unknown_type_word, _}`, `:dynamic_pt_without_cda`, etc.): report `card_name` and `defn.unsupported_reason` directly without re-normalizing empty types/text.
       5. On `tier == 1`: verify `Map.has_key?(doc, "lines") and is_list(doc["lines"])` and `doc["lines"] == String.split(defn.oracle_text, "\n", trim: true)` (failing if missing or stale; runs after compilation check so unsupported-layout cards report `:unsupported_layout` instead of bogus empty-text line mismatches).
       6. **Baseline IR fingerprint check (`baselines/pool_coverage.tsv`, D5):**
          - Require `baseline_result == {:ok, baseline_doc}` (else fail naming `card_name` and the baseline read error).
          - Compute `actual_fp = Fingerprint.ir_hash([defn.abilities])`—matching `PoolCoverage.analyze_card/4`, which hashes `face_compiled_lists = Enum.map(face_analyses, & &1.compiled_abilities)` (a 1-element list `[abilities]` for single-faced cards).
          - Look up `defn.oracle_id` in `baseline_doc.entries`:
            - Missing row -> fail: `"#{card_name} (#{defn.oracle_id}) has no row in baselines/pool_coverage.tsv (current IR: #{actual_fp}); regenerate baseline"`.
            - Different fingerprint (`entry.ir_fingerprint != actual_fp`) -> fail: `"#{card_name} (#{defn.oracle_id}) IR fingerprint differs from baseline: baseline=#{entry.ir_fingerprint}, current=#{actual_fp}"`.
            - Matching fingerprint -> pass!
     - **Tier 1 (`tier == 1`):**
       - Reject if `doc["scenarios"]` is present and non-empty (`doc["scenarios"] not in [nil, []]`) with `status: :fail`.
       - Emit **1 result per Tier 1 file**: `%{file: rel, id: "<tier1>", status: :pass | :fail, reason: nil | String.t()}`.
       - **How Tier 1 counts in totals:** 1 item per Tier 1 file (parallel to how each deck case counts as 1 item in `passed` / `failed` / `total`).
     - **Tier 2 (`tier == 2`):**
       - If `not is_list(doc["scenarios"])`, fail with `[tier2_result, %{file: rel, id: "<format>", status: :fail, reason: "Tier 2 card file missing or invalid scenarios list"}]` (empty list `[]` is valid per `SCENARIOS.md` when all own rulings are `out_of_scope`/`not_applicable` and there are no linked abilities).
       - Otherwise emit **1 compile + baseline result** (`id: "<tier2>"`) PLUS **1 result per scenario** in `doc["scenarios"]` (`1 + length(scenarios)` results total per Tier 2 file). This keeps result counts deterministic across pass/fail and ensures a Tier 2 file with `scenarios: []` still reports its compile + baseline result.

5. **Foundations files (no `"tier"`, no `"family"`):**
   - Run through the exact existing `%{"scenarios" => scenarios}` and `%{"deck" => _}` branches without consulting `library` or `baseline_result`. All 4,358 current oracle cases (3,641 Foundations card scenarios + 451 core + 203 interactions + 17 game-start + 22 deck cases + 24 added gap scenarios) remain completely unchanged.

---

### 25.3 Adapter & Runner Implementation & Test Plan

- **Modules modified:**
  - `scripts/data.sh`: copy `pool.json` into `data/derived/`.
  - `lib/preme/oracle/token_index.ex`: add `from_pool/1,2`, update `load_default/1` to load `pool.json` + `fdn.json`, keep Foundations-only `card_oracle_ids` and all ambiguity error tuples.
  - `lib/preme/oracle/preflight.ex`: fail (not block) on uncompiled or unknown cards/tokens/filler in `setup`, naming the card and unsupported reason; propagate `{:fail, _}` through all `Enum.reduce_while` loops.
  - `lib/preme/oracle/setup.ex`: defense-in-depth `defn.supported?` check in `validate_entry_constraints/5`.
  - `lib/preme/oracle/runner.ex`: discover `scenarios/templates/*.yaml`, load/thread `library` and `baseline`, add template-file provenance verification and Tier 1 / Tier 2 compile + baseline verification.
- **Fixture test plan (`test/preme/batch_k_oracle_test.exs`, using temporary fixture files—never editing `oracle/` or `templates/`):**
  1. `TokenIndex.from_pool/1,2` resolving a non-Foundations pool card's token, `token_name` disambiguation, `:ambiguous_token_of`, `:unknown_token_name`, `:ambiguous_token_name` (same-name multi-token maker like Wurmcoil Engine), and preserving Foundations-only `card_oracle_ids`.
  2. Deck validation staying Foundations-only (`not_in_scope` rejects a compiling non-Foundations pool card).
  3. Scenario setup naming an uncompiled normal-layout card, an unsupported-layout card, an unknown card, or an uncompiled/ambiguous `token_of`: fails (`status: :fail`, never `:blocked`, never `:pass`, never crashes) with the card/maker named in `reason`; direct `Setup.build/3` also refuses uncompiled cards.
  4. Template files in `Runner.run/2`: passing when `cites.card` compiles and uses `template` as own ID, wrapped ID (`may:`/`modal:`/`:if`), subject ID, or nested ID (including modal bullet line numbers); failing when `cites.card` does not compile, when `cites.card` uses a different template (reason lists actual used IDs), when `cites.lines` points at a line not using the template, or when `scenarios` is empty.
  5. Tier 1 card files in `Runner.run/2`: passing as 1 result (`<tier1>`) when card compiles and matches baseline; failing naming the card and all unmatched abilities when it does not compile; failing naming the card when baseline row is missing or IR fingerprint differs; failing when `scenarios` is non-empty.
  6. Tier 2 card files in `Runner.run/2`: passing as `1 + N` results (`<tier2>` + scenarios) including `scenarios: []` (1 result); failing `<tier2>` on non-compiling card or baseline IR drift while still reporting scenario results.
  7. Parity check verifying `Fingerprint.ir_hash([defn.abilities])` matches `baselines/pool_coverage.tsv` rows for compiling cards in `CardStore`.

---

### 25.4 Pending Scenarios (`Preme.Oracle.Pending`, `baselines/oracle_pending.tsv`, Batch N)

Oracle files past Foundations (core shared-ruling files and template-family files) are written ahead of the engine, so some scenarios depend on a card the engine does not compile yet, or fail on a contested scenario rule/format defect under D19.

- **Checked pending list (`baselines/oracle_pending.tsv`):** a two-column TSV (`scenario\treason`, skipping blank lines and `#` comments) where each row names `<rel_path>#<id>` and one checked reason:
  - `card <name>` — the scenario fails **only** because `<name>` does not compile yet (matched against `Preflight` / `FileChecks` compilation error strings for that exact card name, including both `(...)` and `; unmatched abilities:` forms);
  - `challenge` — the scenario fails during gameplay execution on a contested rule/format issue documented in `docs/oracle-challenges.md` (compilation, parse/schema, setup/preflight, exception/crash, and Check 1–5 / projection / leak / `lands_only` invariant failures are rejected under `challenge`).
- **Strictness & Tier 1/2/deck exclusion:**
  - `Preme.Oracle.Pending.apply_to_results/3` converts a listed failing scenario into `status: :pending` (with `pending_reason`) **only** when its actual failure matches its listed reason.
  - A listed scenario that passes, fails for a different reason than listed (e.g., a different uncompiled card, a crash, or a runtime error under `card <name>`), or is blocked fails the run with a message instructing to update `baselines/oracle_pending.tsv`.
  - On a full oracle run (`paths == []`), any row in `baselines/oracle_pending.tsv` not matched by a scenario in the run fails as a stale pending entry.
  - Tier 1/Tier 2 card-level checks and deck legality cases (`kind` in `[:tier1, :tier2, :deck]`) can **never** be marked pending: listing one fails the run. A Tier 2 card file whose own card compiles (`<tier2>` passes) may still list an individual scenario (`kind: :scenario`) that fails on a helper card.
- **Runner output (`mix preme.oracle`):**
  - Prints `[PENDING] <file>#<id>: <reason>` for each pending scenario (adding the runtime failure detail in parentheses for `challenge` rows).
  - Reports pending scenarios in their own total (`passed`, `failed`, `pending`, `blocked`), overall and per kind. Pending scenarios do not fail the run; only `failed > 0` raises.

---

### 25.5 Multi-Mode Choices, Per-Mode Targets, Modal Activations & Bestow (`SCENARIOS.md` 2026-12-05, Batch O)

Supports the `SCENARIOS.md` 2026-12-05 format additions across `Preflight`, `ChoicePool`, `StepExecutor`, `ModeSpec`, `Stack`, `Triggers`, `Effects.VM`, `Targeting`, and `LegalActions`:

- **List `mode` and per-mode nested `targets` (CR 700.2d, 700.2h, 700.2i; ruling `5c7a47ca`):**
  - `mode` on `cast`, `casts` entries, `activate`, top-level `choices.<player>.mode`, and `trigger_targets` entries may be either a single 1-based integer or a non-empty list of 1-based positions (e.g., `mode: [2, 1]`, `mode: [2, 2, 3]`).
  - When `mode` is a list, `targets` (when present) must be a list of the same length containing one target list per chosen mode in the same order (`[]` for modes with no targets, e.g., `mode: [1, 3], targets: [[bears], []]`). Flat `targets` keeps its meaning when `mode` is an integer or omitted.
  - The engine's `ModeSpec.validate_selection/5` and `ModeSpec.compile_chosen/2` sort chosen modes stably into canonical printed order (preserving relative order of repeated entries of the same mode, CR 700.2d / ruling `5c7a47ca`) and record plain-data `mode_slots: [%{mode_id: id, slot_ids: [...]}]` on `stack_data` (spells, modal activated abilities, modal triggers, and spell copies).
  - `StepExecutor` aligns each per-mode target list with its mode in `mode`, stably sorts pairs into printed mode order matching `prompt.options.modes`, rejects non-empty target lists on targetless modes, and partitions each mode's targets strictly within that mode's own target slots (`act.mode_target_queues` for actions; `ChoicePool.trigger_target_rest` `{:mode_queues, queues}` for `trigger_targets`). Targetless multi-mode entries whose per-mode lists are all `[]` are marked consumed without waiting for a `:choose_targets` prompt.
- **Per-mode `new_targets` on copies and retargets (CR 700.2g, 707.10, 707.10c):**
  - `Preflight` accepts `new_targets` as `"keep"`, a flat target list, or a non-empty list of per-mode target lists.
  - `VM.prompt_new_targets/7` and `Targeting.build_retarget_options/2` expose plain-data `chosen_modes`, `mode_slots`, and `copied_from_object_id` / `stack_object_id` in prompt options. `StepExecutor` tracks each cast spell's original YAML `mode` list order (`ctx.cast_mode_orders`), reorders nested `new_targets` stably into printed order, validates per-mode target counts against `mode_slots` and `slots`, and flattens into engine slot order.
- **Modal activated abilities (`activate.mode`, CR 700.2a, 602.2b):**
  - `Preflight` and `StepExecutor` accept `mode` (integer or list) on `activate` and handle `:choose_modes` prompts with `source_kind: :activated_ability`.
  - `Stack.activate_non_mana_ability/5` checks `ability.modes` before X/hybrid/targets/costs, prompts `:choose_modes`, compiles chosen modes via `ModeSpec.compile_chosen/2`, and supports `:cancel` rollback (`:handle_activate_choose_modes`); `LegalActions.drive_prompt/6` enumerates `:choose_modes` for both `:spell` and `:activated_ability`.
- **Bestow (`using: bestow`, CR 702.103b):**
  - `Preflight` accepts `"bestow"` in `cast.using` (and `casts.using` under `illegal`), and `StepExecutor.parse_cast_using/1` parses `"bestow"` -> `:bestow`. Until bestow templates land in a later wave, scenarios naming uncompiled bestow cards are tracked in `baselines/oracle_pending.tsv` as `card <name>`.
