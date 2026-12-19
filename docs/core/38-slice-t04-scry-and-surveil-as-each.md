## 38. Slice t04: `scry` and `surveil` as `{ each: [..] }` (`Preme.Oracle.Preflight`, `Preme.Oracle.ChoicePool`, `Preme.Oracle.StepExecutor`, CR 701.22, 701.25, `SCENARIOS.md` 2026-12-10)

Adds support for the 2026-12-10 `SCENARIOS.md` `{ each: [..] }` form on `scry` and `surveil`
answers in the oracle adapter, for one resolution that scries or surveils more than once in sequence
(such as Cryptic Annelid's `"scry 1, then scry 2, then scry 3"`). Follows the exact FIFO pattern and
strictness of `choose: { each: [..] }` and `new_targets: { each: [..] }`. Preserves D16 (pure core
untouched; `%GameState{}` read exclusively through `Preme.Projection`), D17 (N-player: queues keyed
per `{pid, key}`), D18 (zero card names or card-specific rules in `lib/`), zero template or IR
changes (`mix preme.templates` and `mix preme.coverage --pool vintage --diff` unchanged), and zero
edits to `oracle/`.

### 38.1 Engine Assessment — Zero Engine Changes Required

- `Preme.Effects.VM` (`:scry`, CR 701.22a–d, CR 701.20e) and `Preme.Effects.LibraryActions`
  (`:surveil`, CR 701.25a–c) already execute sequential scry and surveil instructions in `:seq`
  order:
  1. Each `:scry` / `:surveil` step snapshots `looked = Enum.take(Zones.card_ids(state, {:library,
     pid}), n)` from the live library at that point in resolution, emits `%Events.CardsShown{
     entity_ids: eids, viewers: [pid], reason: :scry | :surveil}` (D13), and emits `%Prompt{kind:
     :scry | :surveil, player_id: pid, options: %{cards: looked, count: length(looked)}}` (skipping
     the prompt when `looked == []` per CR 701.22d / CR 701.25a).
  2. `VM.handle_scry/4` and `LibraryActions.handle_surveil/4` validate that `top ++ bottom` (or
     `top ++ graveyard`) is a proper-list exact partition/permutation of `prompt.options.cards`
     (`length(combined) == length(expected_cards)`, `length(Enum.uniq(combined)) ==
     length(expected_cards)`, and `MapSet.new(combined) == MapSet.new(expected_cards)`), returning
     `{:error, :invalid_scry_choice}` or `{:error, :invalid_surveil_choice}` whenever an answer
     omits a looked-at card, duplicates a card, or names any card that scry/surveil did not look at.
  3. `EventPipeline.execute/3` applies `%Events.ScryCompleted{}` as `top ++ remaining ++ bottom`
     (leaving bottomed cards in sequential bottom-to-bottommost order) and `%Events.SurveilCompleted{}`
     by moving `graveyard` cards to `{:graveyard, pid}` (CR 400.7 fresh `object_id`s) and placing
     `top ++ remaining` in `{:library, pid}`, before resuming the next instruction in `rest_frames`.
- Therefore, no engine, template, or compiler changes are needed, and none are made.

### 38.2 `Preme.Oracle.Preflight`

Today `check_single_choice_value/2` handles `"scry"` and `"surveil"` without the `illegal?` flag
and blocks any key outside `["top", "bottom"]` / `["top", "graveyard"]` — which is why both
scenarios in `data/pass/t04/held/cryptic-annelid.yaml` currently report
`"unsupported scry choice key(s): each"`.

Move `"scry"` and `"surveil"` into `check_single_choice_value/3` (matching `"choose"` and
`"new_targets"`), delegating to shared helpers `check_look_choice/4` and `check_look_entry/3`:

- **Keys:** `"scry"` allows entry keys `["top", "bottom"]`; `"surveil"` allows `["top", "graveyard"]`.
  Either key may be omitted in an entry (defaulting to `[]`), matching existing oracle scenarios
  (e.g., `scry: { bottom: [first] }`, `surveil: { top: [c1] }`).
- **Legal `{ each: [..] }` (`illegal? == false`):**
  - Accepts `%{"each" => [_, _ | _] = entries} = val` when `is_list(entries)` and `map_size(val) == 1`
    — **two or more entries only**, the shape `SCENARIOS.md` defines (`{ each: [..] }` "where one
    resolution scries or surveils more than once") and the one `oracle/scripts/check_scenarios.exs`
    enforces (`look_problems/4`: `%{"each" => [_, _ | _]}`, rejecting fewer with
    `"#{kind}: each needs a list of two or more answers"`). `Preflight` matches the checker: a
    zero- or one-entry `each` is schema-invalid and blocked here, never answered leniently. (This is
    deliberately stricter than `choose`'s `Preflight` clause, which accepts 1+ entries — a
    pre-existing leniency toward a shape the checker already rejects, left untouched as out of this
    slice's scope.)
  - Validates every element of `entries` via `check_look_entry/3` (which accepts only single-answer
    maps with keys in `allowed_keys` and list-of-binary values — so nested `%{"each" => ...}` inside
    an entry is rejected as `"unsupported #{kind} choice key(s): each"`, wrong keys like `"graveyard"`
    on `scry` or `"bottom"` on `surveil` are rejected, and non-map / non-list / non-string entries
    are rejected).
- **Malformed `{ each: ... }` or sibling keys (`illegal? == false`):**
  - `%{"each" => _}` failing the guard above (empty list, **single entry**, non-list, or extra
    sibling keys such as `%{"each" => [...], "top" => []}`) returns
    `{:blocked, "unsupported #{kind} choice value: #{inspect(val)}"}`.
- **`illegal` (`illegal? == true`):**
  - Per `SCENARIOS.md` (`"illegal holds at most one answer of each kind"`), `%{"each" => _}` under
    `choices.<player>.illegal` is blocked with
    `{:blocked, "unsupported illegal #{kind} choice value: #{inspect(val)}"}`, matching `choose`,
    `new_targets`, and `may`.
  - A single illegal answer (`illegal: { scry: { top: [..], bottom: [..] } }` or `surveil`) continues
    to validate via `check_look_entry/3` and pass preflight.
- **Single answer (no `"each"`):**
  - Validated via `check_look_entry/3`: rejects unknown keys (`"unsupported #{kind} choice key(s): ..."`)
    and non-list / non-string values (`"unsupported #{kind} choice value: ..."`), preserving full
    compatibility with all existing single-answer `scry` and `surveil` scenarios.

### 38.3 `Preme.Oracle.ChoicePool`

Add FIFO queue popping for `"scry"` and `"surveil"`, mirroring `pop_legal_choose/2` and
`pop_legal_new_targets/2`:

- `@spec pop_legal_scry(t(), atom()) :: {:ok, term(), t()} | :none | :exhausted`
- `@spec pop_legal_surveil(t(), atom()) :: {:ok, term(), t()} | :none | :exhausted`
- Both delegate to private `pop_legal_each(pool, pid, key)`:
  - Key `{pid, key}` absent from `pool.legal` → `:none`.
  - Key `{pid, key}` already in `pool.used_legal` → `:exhausted`.
  - `%{"each" => [head | tail]} = val when map_size(val) == 1`: pops `head`, stores
    `%{"each" => tail}` at `{pid, key}`, and marks `{pid, key}` in `used_legal` iff `tail == []`
    (`mark_used_if_empty/3`), returning `{:ok, head, next_pool}`.
  - `%{"each" => []} = val when map_size(val) == 1`: returns `:exhausted` (and if never popped in
    a step with 0 prompts, stays absent from `used_legal` so `check_all_used/1` reports it unused).
  - Any other value `val` (normal single-answer map, or malformed mixed `%{"each" => ..., "top" => ...}`
    when `StepExecutor` is invoked without `Preflight`): marks `{pid, key}` in `used_legal` and
    returns `{:ok, val, next_pool}`.
- **Guarding `map_size(val) == 1`:** ensures a malformed map mixing `"each"` with `"top"` / `"bottom"`
  / `"graveyard"` never silently drops sibling keys if `StepExecutor` is driven directly; it falls
  through to `translate_scry_spec` / `translate_surveil_spec`, which rejects `"each"` as an unknown
  key.
- **Unused-answer strictness (`check_all_used/1`):** requires no changes. Because `{pid, key}` is
  only inserted into `used_legal` once `tail == []`, any unconsumed tail entries (more entries in
  `each` than prompts asked, or 0 prompts asked) leave `{pid, key}` unmarked and cause
  `ChoicePool.check_all_used/1` to return `{:error, "unused choices: #{pid}.#{key}"}`.
- **N-player independence (D17):** keyed by `{pid, "scry"}` and `{pid, "surveil"}`, so multiple
  players scrying/surveiling in the same step have independent queues, and `"scry"` and `"surveil"`
  never interfere with each other.

### 38.4 `Preme.Oracle.StepExecutor`

- **Prompt dispatch (`answer_choice_prompt/7`):**
  - Add a clause matching `key when key in ["scry", "surveil"]` (just below the `"choose"` clause):
    1. Runs `maybe_test_illegal_choice(ctx, pid, pool, key, translate)`. If `choices.<player>.illegal`
       carries a single `scry` / `surveil` entry, it is tested and marked used on the first prompt of
       that kind in the step; on subsequent prompts `pop_illegal` returns `:none`. (If an illegal
       `%{"each" => ...}` ever bypassed `Preflight`, `translate` returns `{:fail, ...}` — not
       `{:invalid_choice, _}` — so `test_illegal_choice_answer/6` fails the scenario loudly instead
       of treating it as an engine refusal.)
    2. Pops from `ChoicePool.pop_legal_scry(pool, pid)` or `ChoicePool.pop_legal_surveil(pool, pid)`:
       - `{:ok, raw, next_pool}` → `submit_translated_prompt(ctx, pid, raw, translate, next_pool, auto, mode)`.
         Each prompt re-projects `view = Projection.omniscient(ctx.state)` fresh in `answer_scry/6`
         and `answer_surveil/6`, so zone transitions (e.g., surveil 1 moving a card to the graveyard
         with a fresh CR 400.7 `object_id`) are reflected immediately when resolving labels for the
         next prompt.
       - `:exhausted` → `{:fail, "unanswered question: #{key} exhausted for #{pid}"}` (strictly
         failing both fewer entries in `each` than prompts asked, and a single non-`each` answer when
         the step asks two or more scry/surveil questions).
       - `:none` → `on_none.(pool)` (`unanswered_or_illegal/7`, failing with
         `"unanswered question: #{key} for #{pid}"`).
- **Translation & non-looked-at card strictness (`translate_scry_spec/3`, `translate_surveil_spec/3`):**
  - Consolidate into a shared private `translate_look_spec/6` (`"bottom"`/`:bottom` for `"scry"`,
    `"graveyard"`/`:graveyard` for `"surveil"`):
    - Rejects unknown keys (including `"each"` if a nested `each` or malformed map bypassed
      `Preflight`) with `{:fail, "unknown #{kind} choice key(s): ..."}`.
    - Guards `is_list(top_labels) and is_list(second_labels)`, returning
      `{:fail, "invalid #{kind} choice: #{inspect(spec)}"}` instead of raising `FunctionClauseError`
      if a non-list value bypasses `Preflight`.
    - Resolves every label through `translate_label_list(view, ctx.labels, ...)` (unknown labels fail
      with `{:fail, "label ... not found in live state"}`) and forwards `%{top: top_oids, bottom: ...}`
      / `%{top: top_oids, graveyard: ...}` to `Engine.handle_action/3`.
  - **Engine as single source of truth for looked-at cards:** the adapter deliberately does *not*
    short-circuit card membership against `prompt.options.cards` inside `translate_look_spec/6`.
    Forwarding resolved `object_id`s to `Engine.handle_action/3` ensures `VM.handle_scry/4` and
    `LibraryActions.handle_surveil/4` always reject any entry naming a card that scry/surveil did
    not look at (a deeper library card, a card bottomed out of reach by an earlier scry, a card
    already moved to the graveyard by an earlier surveil, a card in another zone, a duplicate, or an
    omitted looked-at card) with `{:error, :invalid_scry_choice}` / `{:error, :invalid_surveil_choice}`
    — failing normal steps with `"prompt response rejected: :invalid_scry_choice"` /
    `"prompt response rejected: :invalid_surveil_choice"`, and genuinely verifying engine refusal on
    `illegal: { scry | surveil }` rather than masking an engine bug.

### 38.5 Test & Verification Plan

Add a dedicated test suite `test/preme/slice_t04_scry_surveil_each_test.exs` (independent of
gitignored `data/pass/` paths per D7; synthetic `%CardDefinition{}` / inlined scenarios only):

1. **`Preme.Oracle.Preflight`:**
   - Accepts valid `scry: { each: [..] }` and `surveil: { each: [..] }` (two or more entries; full
     keys and omitted optional keys), and single-map legal/`illegal`.
   - Blocks 1-entry `each` (the format requires two or more answers), empty `each: []`, non-list
     `each`, sibling keys alongside `each`, nested `each` inside an entry, wrong entry keys
     (`graveyard` in `scry.each`, `bottom` in `surveil.each`), non-map entries, non-list / non-string
     label lists, and `illegal: { scry | surveil: { each: [..] } }`.
2. **`Preme.Oracle.ChoicePool`:**
   - `pop_legal_scry/2` and `pop_legal_surveil/2`: `:none` when absent; single map pops once then
     `:exhausted`; `{ each: [e1, e2, e3] }` pops FIFO, keeps key unused while tail non-empty, marks
     used on final pop, then `:exhausted`; `{ each: [e1] }` (one entry, tested directly, bypassing
     `Preflight`) pops once then `:exhausted`; `{ each: [] }` returns `:exhausted` on pop and unused if
     never popped; mixed `%{"each" => [e1], "top" => []}` does not unpack `"each"`; independent queues
     for `:alice` and `:bob` and for `"scry"` vs `"surveil"`.
3. **End-to-end `StepExecutor` (both `scry` and `surveil` `{ each: [..] }`):**
   - **Right:** sequential multi-scry (`scry 1, then scry 2, then scry 3`) on both a large library
     and a 4-card cycling library (checking final library order and `shown_to`); sequential
     multi-surveil (`surveil 1, then surveil 2, then surveil 2`, checking library top, graveyard
     order, and `shown_to`); single non-`each` answer still passes a single scry/surveil; multi-player
     sequential scry/surveil in one step; `illegal: { scry | surveil: bad }` paired with legal `each`.
   - **Too few:** 3 scries / surveils with 2 `each` entries; 2 scries / surveils with a single
     non-`each` map → fail with `"unanswered question: scry/surveil exhausted"`. A 1-entry `each` is
     blocked at `Preflight` (tested there above), so 1-entry exhaustion is tested directly on
     `StepExecutor`, bypassing `Preflight` as for `each: []` → `"unanswered question: scry/surveil exhausted"`.
   - **Too many:** 2 scries / surveils with 3 `each` entries; 0 prompts (empty library) with `each`
     → all fail with `"unused choices: alice.scry"` / `"unused choices: alice.surveil"`.
   - **Entry naming a card that scry/surveil did not look at:**
     - `scry`: entry 1 naming deeper library card `c2`; entry 2 naming `c1` bottomed out of top-2
       reach by scry 1; entry omitting a looked-at card; entry naming a battlefield card → all fail
       with `:invalid_scry_choice`.
     - `surveil`: entry 1 naming deeper library card `c2`; entry 2 naming `c1` already put into
       graveyard by surveil 1; entry omitting a looked-at card → all fail with `:invalid_surveil_choice`.
   - **Direct `StepExecutor` malformed inputs:** nested `each`, non-list `"top"`/`"bottom"`/`"graveyard"`,
     mixed `"each"` + `"top"`, and `illegal: { scry | surveil: { each: [...] } }` → all fail cleanly
     without crashing or passing as an engine refusal.

Acceptance & quality commands to run during the build phase:
- `HEX_OFFLINE=1 mix preme.oracle data/pass/t04/held/cryptic-annelid.yaml` (2/2 passing)
- `HEX_OFFLINE=1 mix preme.oracle` (0 failed, 161 pending)
- `HEX_OFFLINE=1 mix preme.templates` and `HEX_OFFLINE=1 mix preme.coverage --pool vintage --diff` (unchanged)
- `HEX_OFFLINE=1 mix format --check-formatted`, `HEX_OFFLINE=1 mix compile --warnings-as-errors` (dev and `MIX_ENV=test`), `HEX_OFFLINE=1 mix test`, `HEX_OFFLINE=1 mix credo --strict`, `HEX_OFFLINE=1 mix dialyzer`

**Review finding applied (adapter leniency).** The first draft of §38.2 proposed `Preflight`
accepting a 1-entry `{ each: [single] }` "matching `choose` and `new_targets`". The reviewer found
that `SCENARIOS.md` defines `{ each: [..] }` only "where one resolution scries or surveils more
than once", and `oracle/scripts/check_scenarios.exs` (`look_problems/4`) explicitly requires
`%{"each" => [_, _ | _]}` ("each needs a list of two or more answers"), so a 1-entry `each` is
schema-invalid. This section now rejects 0- and 1-entry `each` in `Preflight` (§38.2), and the
test plan (§38.5) asserts that block while testing 1-entry exhaustion directly on `ChoicePool`
and `StepExecutor`, as for `each: []` — the 2-entries-on-3-looks case still exercises exhaustion
through the full `Preflight` + `StepExecutor` path.
