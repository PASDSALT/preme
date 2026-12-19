## 36. Slice t01: `divide` on `trigger_targets` (`Preme.Oracle.Preflight`, `Preme.Oracle.ChoicePool`, `Preme.Oracle.StepExecutor`, CR 601.2d, 603.3d, `SCENARIOS.md` 2026-12-10)

Adds support for the 2026-12-10 `SCENARIOS.md` `divide: { label: n }` key on `trigger_targets` entries
(both legal and `choices.<player>.illegal.trigger_targets`) in the oracle adapter, matching the
strictness of `divide` on `cast` and `activate`. Preserves D16 (pure core untouched, `%GameState{}`
opaque via `Projection.omniscient/1`), D17 (N-player), D18 (zero card names or card-specific rules in
`lib/`), zero template or IR changes (`mix preme.templates` and `mix preme.coverage --pool vintage
--diff` unchanged), and zero edits to `oracle/`.

*Revised after design review (four findings). The changes are marked "Review" below and collected in
§36.6, which records each finding, the response, and the reason for anything not taken as written.*

### 36.1 Engine Assessment — Zero Engine Changes Required

- `Preme.Triggers` already implements CR 603.3d / CR 601.2d divisions cleanly:
  1. Every `%PendingTrigger{}` receives a globally unique positive integer `id` from
     `GameState.allocate_trigger_id/1`.
  2. `Triggers.stack_triggers_one_by_one/6` processes one trigger instance completely before advancing
     to the next, always emitting `%Prompt{kind: :choose_targets}` (carrying `source_kind:
     :triggered_ability`, `trigger_id: trigger.id`, `source_entity_id`, `line`, `from_entity_id`,
     `from_line`, `slot_id`, `spec`, `slot_index`, `total_slots`, `remaining_slot_bounds`) for every
     active target slot before `Triggers.continue_trigger_divisions/7` emits
     `%Prompt{kind: :divide_among_targets}` (carrying `source_kind: :triggered_ability`,
     `trigger_id: trigger.id`, `slot_id`, `total`, `targets: chosen_refs`).
  3. `Triggers.handle_trigger_divide_among_targets/4` validates the answer through
     `Targeting.validate_division/3` (exact target-ref key equality, positive integer shares `>= 1`,
     exact sum `== total`) and stores the validated map in `stack_data.divisions[slot_id]`, which
     `Preme.Effects.VM` already consumes for divided damage, counters and prevention shields (keeping
     each surviving legal target's original share under CR 608.2b).
- Because `:divide_among_targets` can only follow `:choose_targets` for the **same** unique
  `trigger_id`, the adapter can match the `trigger_targets` entry on
  `(pid, source_entity_id, line, from_entity_id, from_line)` at `:choose_modes` / `:choose_targets`,
  validate `divide` against the entry's `targets`, and bind that entry's `divide` strictly to
  `{pid, trigger_id}`. No engine change is needed, and none is made.

### 36.2 `Preme.Oracle.Preflight`

- Add `"divide"` to `@supported_trigger_target_keys`:
  `~w(trigger from line mode targets divide)`.
- In `check_trigger_target_entry/1`, add `:ok <- check_optional_divide(entry, "trigger_targets.divide")`
  (reusing `valid_divide_map?/1`, which requires a map from string labels to integer amounts —
  identical to `cast.divide` and `activate.divide`, and automatically covering both legal
  `trigger_targets` and `choices.<player>.illegal.trigger_targets`).
- Keep `check_trigger_entry_has_payload/1` requiring `"targets"` or `"mode"` (an entry with only
  `"divide"` remains blocked).
- Keep `@supported_choice_keys` unchanged (no `"prevent"` yet), so the scenarios in
  `data/pass/t01/held/angel-of-salvation.yaml` that also use `prevent` pass `trigger_targets.divide`
  validation and stay blocked strictly on `"unsupported choice key(s): prevent"`.

### 36.3 `Preme.Oracle.ChoicePool`

- Add `trigger_divide: %{optional({atom(), pos_integer()}) => %{String.t() => integer()}}` (default
  `%{}`) to `%ChoicePool{}` and `@type t`, holding the pending legal `divide` map bound to one
  in-progress trigger instance `{pid, trigger_id}` (analogous to `trigger_target_rest`).
- Add four helpers:
  - `put_trigger_divide(pool, pid, trigger_id, divide_map)` — binds `divide_map` to `{pid, trigger_id}`.
    **Review (Finding 4):** the clause carries the guard `when is_integer(trigger_id) and
    is_map(divide_map)` and there is **no** fallback clause for a `nil` or non-map argument. A silent
    no-op would drop an answer the rules require to be used (SCENARIOS.md: an unused answer fails the
    scenario), so a `nil` `trigger_id` is a caller error that `Preme.Oracle.StepExecutor` rejects
    loudly before it ever reaches this function (`require_trigger_id/2`, §36.4.1).
  - `get_trigger_divide(pool, pid, trigger_id)` — reads the bound `divide_map` or `nil` without
    consuming it (used during target-slot partitioning and divided-slot label validation).
  - `pop_trigger_divide(pool, pid, trigger_id)` — `{:ok, divide_map, next_pool}` (removing
    `{pid, trigger_id}`) or `:none`.
  - `has_other_trigger_divide?(pool, pid, trigger_id)` — `true` iff `pid` still has an unconsumed
    `trigger_divide` bound to some `other_tid != trigger_id`.
- Update `ChoicePool.check_all_used/1` to report any remaining entries in `trigger_divide` as unused
  choices (`"#{pid}.trigger_targets.divide(#{inspect(div_map)})"`), so any `divide` the engine never
  asks for fails the scenario at step end.

### 36.4 `Preme.Oracle.StepExecutor`

#### 36.4.1 Strict `divide`-vs-`targets` helpers (applied to both legal and `illegal` entries)

- `flatten_trigger_entry_targets/1`: flattens a flat target list (`[lbl, ...]`) or a modal nested
  target list (`[[lbl, ...], ...]`) into one flat list of entry targets.
- `validate_divide_subset_of_targets(divide_map, raw_targets, pid, where)`: verifies
  `MapSet.subset?(MapSet.new(Map.keys(divide_map)), MapSet.new(flatten_trigger_entry_targets(raw_targets)))`.
  Fails immediately (`{:fail, ...}`) whenever `divide` names any label not among the entry's `targets`
  — before any engine call, so an extra label can never pass as an engine refusal under `illegal`.
- `validate_divided_slot_labels(opts, slot_labels, divide_map, pid)`: invoked by
  `validate_divided_slot/4` whenever a target slot is divided (`not is_nil(opts.spec.divide)`) and
  `is_map(divide_map)`. Verifies exact `MapSet` equality `MapSet.new(Map.keys(divide_map)) ==
  MapSet.new(slot_labels)`, failing loudly if `divide` names a label outside the divided slot's targets
  or leaves one of them out. `MapSet` equality keeps duplicate-target entries
  (`targets: [c1, c1], divide: { c1: 5 }`) and empty ones (`targets: [], divide: {}`) intact so they
  reach the engine, matching `cast`.
  It runs **after** the slot has been cut, on the `slot_labels` returned by
  `slice_trigger_target_slot/6` / `slice_illegal_trigger_target_slot/6`. When the cut came from the
  `divide` itself (`divide_slot_size/3`, §36.4.4) the comparison is tautological; that is harmless,
  because the two checks that are *not* tautological — `validate_divide_subset_of_targets/4` against the
  entry's own `targets`, run before any cut — already reject a `divide` naming a label outside the
  entry or omitting one of its targets. There is no `validate_divide_matches_slot_targets/3` in the
  implementation.
- `verify_divide_keys_match_prompt_targets(div_map, prompt_targets, raw_div, pid)`: defence-in-depth
  check at `:divide_among_targets` verifying `MapSet.new(Map.keys(div_map)) ==
  MapSet.new(prompt_targets)` before `Engine.handle_action/3`.
- `require_trigger_id(trigger_id, where)`: `:ok` for an integer, `{:fail, ...}` otherwise (§36.3,
  Finding 4).
- `bind_entry_divide(pool, pid, trigger_id, entry_targets, divide, where)`: the single place a legal
  `divide` becomes bound. `nil` divide → `{:ok, pool}` unchanged; a map divide → subset check, then
  `require_trigger_id/2`, then `ChoicePool.put_trigger_divide/4`.

#### 36.4.2 Legal `trigger_targets` binding and consumption

- **Modal triggers (`pop_trigger_targets_mode/5`, `stash_modal_trigger_targets/7`):**
  - Reject any entry carrying `"divide"` without `"targets"` (`{:fail, ...}`).
  - List `mode` with `"targets"`: validate `validate_divide_subset_of_targets/4` and bind
    `entry["divide"]` with `bind_entry_divide/6` alongside `{:mode_queues, queues}` — *including* when
    `build_mode_target_queues/3` returns `{:ok, []}` for targetless modes, so the unconsumed `divide`
    fails cleanly as unused.
  - Single-integer `mode` with `"targets"` and **no** `"divide"`: unchanged. `ChoicePool.pop_trigger_mode/6`
    deletes only `"mode"` and leaves the entry for the immediately following `:choose_targets` prompt
    (`apothecary-stomper`, `charming-prince`, `demonic-pact` rely on this exact flow).
  - **Review (Finding 3):** single-integer `mode` with `"targets"` **and** `"divide"`: routed through
    `ChoicePool.pop_trigger_mode_entry/6` and `stash_modal_trigger_targets/7` with `[mode_val]` and
    `[targets]`, so the entry is removed from `legal[{pid, "trigger_targets"}]` and its targets are
    stashed in `trigger_target_rest` and its `divide` bound to `{pid, opts.trigger_id}`. Without this,
    a leftover `targets` + `divide` from one instance of a repeated modal trigger could be popped by
    another instance and silently consumed. The no-`divide` path is deliberately left alone: the leak
    needs a `divide` to matter, and rewriting the passing path would risk scenarios that pass today.
  - **Review (second pass, Finding 1):** the wrapping is for `build_mode_target_queues/3` only.
    `stash_modal_trigger_targets/7` takes the per-mode values (`[mode_val]`, `[targets]`) *and* the
    `answer_mode` to hand back, and returns `{:ok, answer_mode, queued}`. Returning the one-element
    list instead made `record_trigger_mode_order/3`'s `is_list(mode_val)` guard fire for a
    single-integer entry and record `tid => [mode_val]` in `ctx.trigger_mode_orders`, which
    `translate_flat_new_targets/4` then rejects against SCENARIOS.md's flat `new_targets` for a
    scalar `mode`.
- **Cross-trigger isolation (`check_no_other_trigger_rest/4`):** checks
  `ChoicePool.has_other_trigger_target_rest?/3` *and* (Review) `has_other_trigger_divide?/3` at the
  first slot, so an unconsumed `divide` from a previous trigger fails immediately and can never leak to
  another trigger instance.
- **Target selection (`answer_trigger_targets_from_pool/7`, `submit_trigger_target_slot/8`,
  `slice_trigger_target_slot/6`):**
  - When `answer_trigger_targets_from_pool/7` pops a matched `entry` (matched by `trigger`, `line`,
    `from`, bottom-to-top for repeated instances), `require_entry_targets/2` fails
    (`"#{pid}.trigger_targets entry without targets: ..."`) if `"targets"` is absent — Preflight
    rejects such an entry, so reaching here means the executor was driven without Preflight — and then
    runs `bind_entry_divide/6`, binding `entry["divide"]` to `{pid, trigger_id}`.
  - `submit_trigger_target_slot/8` reads `divide_map = ChoicePool.get_trigger_divide(pool, pid,
    trigger_id)`, passes it into `slice_trigger_target_slot/6` (and on through
    `pop_mode_target_slot/6` and `partition_targets_for_slot/5`, enabling `divide_slot_size/3` on
    multi-slot divided triggers as on `cast`), then runs `validate_divided_slot/4` →
    `validate_divided_slot_labels/4` when
    `not is_nil(opts.spec.divide)` and `is_map(divide_map)`.
  - If the trigger has no divided slot, or chooses `targets: []` so `Triggers` skips
    `:divide_among_targets`, `{pid, trigger_id}` stays in `ChoicePool.trigger_divide` and fails as an
    unused answer.
- **Division prompt (`answer_divide_among_targets/6`):**
  - Look up `ChoicePool.pop_trigger_divide(pool, pid, Map.get(opts, :trigger_id))` **first**, before
    `single_legal_division/2`:
    - `{:ok, raw_div, next_pool}`: translate with
      `translate_divide_map(Projection.omniscient(ctx.state), ctx.labels, raw_div)`, run
      `verify_divide_keys_match_prompt_targets/4`, and submit through `submit_prompt_answer/6`. An
      explicit `divide` on a one-target trigger (`{ targets: [bob], divide: { bob: 5 } }`) is therefore
      consumed and validated, and an invalid explicit legal `divide` (`{ bob: 4 }`) is forwarded to the
      engine and fails rather than being silently auto-answered.
    - `:none`: preserve the exact Batch Z (§35.3) fallback — auto-answer when
      `single_legal_division(targets, total)` returns `{:ok, div_map}`, enumerate under `:illegal`, and
      fail loudly (`"unanswered prompt :divide_among_targets ..."`) when several divisions are legal.

#### 36.4.3 `illegal.trigger_targets` with `divide`

- Never stash an `illegal` division into `ChoicePool.trigger_divide`; thread
  `bad_divide = Map.get(bad_entry, "divide")` as an argument from `maybe_test_illegal_trigger_target/7`
  and `verify_illegal_trigger_mode/5` → `verify_illegal_trigger_mode_targets/8` →
  `run_illegal_trigger_mode_targets/8` into `run_illegal_trigger_targets/8` and
  `continue_illegal_trigger_targets/7`.
- `check_illegal_entry_divide/2` rejects an entry carrying `"divide"` but no `"targets"`
  (`"#{pid}.illegal.trigger_targets entry with divide but no targets: ..."`) **before** the subset
  check, because Preflight allows such an entry (`"mode"` satisfies the payload check) and an empty
  `divide` against `nil` targets would pass `MapSet.subset?` tautologically and then slip through as a
  legitimate engine refusal. It then runs `validate_divide_subset_of_targets/4` upfront, so any
  malformed `divide` (extra label, or a label belonging to another undivided slot) returns
  `{:fail, ...}` rather than passing as an engine refusal.
- `bad_divide` is threaded into `slice_illegal_trigger_target_slot/6` (and on into
  `pop_mode_target_slot/6` / `partition_targets_for_slot/5`), and
  `validate_divided_slot_labels/4` runs on every divided slot.
- In `run_illegal_trigger_targets/8`, after `Engine.handle_action(state, pid, {:respond, bad_refs})`:
  - `{:error, _reason}` — the targets themselves were refused (six targets for a five-target division):
    return `{:ok, next_pool}`. `bad_divide` is not unused, because the game refused first
    (SCENARIOS.md: "Answers the game never asks for, because it refused first, are not unused"), and
    `ctx.state` stays at `:choose_targets` / `:choose_modes` for the legal entry.
  - `{:awaiting_input, ^pid, %Prompt{kind: :choose_targets} = next_prompt, next_state, _evs}` when
    `slot_idx < total_slots` — recurse through `continue_illegal_trigger_targets/7`, forwarding
    `bad_divide`.
  - `{:awaiting_input, ^pid, %Prompt{kind: :divide_among_targets} = div_prompt, div_state, _evs}` when
    `is_map(bad_divide)` — delegate to `run_illegal_trigger_divide/8`, which first requires
    `Map.get(div_prompt.options, :trigger_id) == Map.get(opts, :trigger_id)`, translates `bad_divide`
    against `Projection.omniscient(div_state)`, verifies
    `verify_divide_keys_match_prompt_targets/4`, submits it with
    `Engine.handle_action(div_state, pid, {:respond, div_map})`, returns `{:ok, next_pool}` on
    `{:error, _reason}` (a 0 share, a wrong sum, …) and `{:fail, accept_msg}` on any acceptance.
  - `_accepted` — including reaching `:divide_among_targets` with `bad_divide == nil`, or an undivided
    trigger accepting the bad targets — returns `{:fail, accept_msg}`.
- Because `div_state` is a discarded trial state, `ctx.state` stays where it was and the legal
  `trigger_targets` entry runs immediately afterwards.
- **Review (Finding 2):** `verify_illegal_trigger_mode/5` now requires
  `Map.get(trial_prompt.options, :trigger_id) == Map.get(prompt.options, :trigger_id)` before treating
  the trial `:choose_targets` prompt as belonging to the entry's trigger. Without the guard, a
  `bad_entry["mode"]` that selects a legal *targetless* mode on trigger 1 stacks trigger 1 and hands
  back trigger 2's `:choose_targets`; `bad_entry`'s `targets` and `divide` would then be offered to
  trigger 2, and trigger 1's acceptance would escape detection
  (`continue_illegal_trigger_targets/8` already carries this guard).

#### 36.4.4 Slot partition precedence (Review, Finding 1 — rejected; see §36.6)

`partition_targets_for_slot/5` is shared by `cast`, `activate` and `trigger_targets`, and a `divide_map`
is now threaded into it. The first review asked for the deterministic structural bounds to be applied
*before* the divide prefix. That was implemented and **rejected**: it breaks an existing passing test,
`test/preme/batch_y_test.exs`, "Item 5: Partitioning flat targets with an unbounded non-final slot /
unbounded first slot + fixed second slot splits unambiguously with and without divide". Magma Opus has a
divided unbounded slot `t1` followed by a slot `t2` fixed at 2; the `illegal` cast
`targets: ["cub", "gear"], divide: {"cub" => 4}` must be refused. With bounds first, `all_rest_fixed?`
cuts `t1` to 0 targets and hands `t2` both — a *legal* action — so the illegal entry is accepted.

The precedence is now:

1. `exactly_fixed_total?/4` — `cur_min == cur_max`, `all_rest_fixed?(rest_bounds)` **and**
   `length(rem_targets) == cur_max + sum(rest_bounds maxima)`: every slot involved has a fixed count and
   the targets given fill them exactly, so the cut is decided by structure alone and a `divide` cannot
   move it. (Second-review addition: this closes the residual gap where a fixed-count divided slot
   followed by a fixed-count slot could be cut to fit a short `divide` and pass as a target-count
   refusal. It cannot affect Magma Opus, whose divided slot is `{:range, 0, :infinity}`.)
2. `divide_slot_size/3` — when the slot is divided and the `divide` map's keys are exactly the first
   `map_size(divide_map)` remaining targets, that size is the cut. (`match_divide_prefix/3` renamed; it
   returns `k` or `nil` instead of `{:ok, k}` / `:none`.)
3. otherwise `partition_undivided_target_slot/6`, the pre-existing rules in their pre-existing order:
   `cur_min == cur_max`, then `all_rest_fixed?`, then `is_integer(cur_max)`, then `{:fail, ...}`.

The reasoning for 2 before 3: SCENARIOS.md requires a `divide` to list *every* target of the divided
slot, so the map *is* that slot's target list and the cut it implies is the only reading. The trailing
slots are then checked against their own bounds by the engine, and a `divide` that leaves one short makes
the action illegal — which is exactly what an `illegal` entry is for. A `rest_bounds`-minimum guard on
top of the divide prefix was also tried and rejected for the same reason as above.

The leniency the first review described is nevertheless closed, by checks that do not depend on the cut:
`validate_divide_subset_of_targets/4` (every `divide` key is one of the entry's targets) and
`validate_divided_slot_labels/4` (exact `MapSet` equality between the `divide`'s keys and the slot's
labels) run before and after the cut respectively, on data the `divide` did not produce.

### 36.5 Unit Tests and Verification

`test/preme/slice_t01_trigger_divide_test.exs` (fresh; no PIE tests ported; **36 cases**). 29 of them
drive `Preme.Oracle.Runner.run_scenario/3` over hand-built scenario maps against the real card store, so
each exercises preflight, the choice pool and the executor together. 3 put a made-up `CardDefinition`
straight into a state built by `Preme.Oracle.Setup.build/3` and call
`Preme.Oracle.StepExecutor.run_steps/4`, the way `test/preme/batch_y_test.exs` does — D8 restricts
made-up cards to oracle scenario files, not to ExUnit fixtures. The remaining 4 call
`Preme.Oracle.ChoicePool` directly.

1. *Preflight (6):* accepts a valid `divide` on a legal and on an `illegal` `trigger_targets` entry;
   blocks a non-map `divide`; blocks a `divide` whose amount is not an integer; blocks a `divide`-only
   entry with no `targets`/`mode`; keeps `prevent` blocked, so a scenario needing it stays blocked on
   `prevent` and not on `divide`.
2. *Trigger-instance binding (`trigger`, `line`, `from`, `targets`) (4):* a positive case where the
   division answers the trigger the entry names; negative cases where a `divide` on one instance never
   answers another (a `trigger` label that names nothing, a wrong `line`, and a granted `from` against
   an ungranted trigger).
3. *`divide` vs. `targets` strictness (5):* negative cases for `divide` naming a label outside
   `targets`, `divide` omitting one of the entry's targets, `divide: %{}` with non-empty `targets`, the
   same failure under `illegal` rather than passing as a refusal, and a modal entry with `mode` +
   `divide` but no `targets`.
4. *Unused `divide` (3):* `divide` on a trigger that divides nothing, `divide` with `targets: []` (the
   engine never asks for a division), and `divide` on a targetless modal mode — all failing as unused
   choices.
5. *`illegal.trigger_targets` with `divide` (7):* a 0 share, a sum below the total, a sum above the
   total, and more targets than the division allows (refused at `:choose_targets` before any division is
   asked) — each followed by the legal answer; plus negatives for the game *accepting* a refused
   division, an undivided trigger accepting targets offered with a `divide`, and an invalid explicit
   `divide` outside `illegal`.
6. *Omitted `divide` (4):* an omitted `divide` with one target, and one where every target gets one, are
   still auto-answered (Batch Z §35.3); an explicit `divide` on a one-target trigger is consumed and
   validated rather than auto-answered (a wrong explicit amount reaches the engine and fails); an omitted
   `divide` with more than one legal answer still fails loudly.
7. *Modal trigger with `divide`, synthetic card (3):* the fixture is "When {SELF} enters, choose
   one — • It deals 5 damage divided as you choose among any number of targets. • You gain 3 life.",
   because no card in the Scryfall store has a modal ability whose chosen mode divides. It covers the
   legal single-integer-`mode` + `targets` + `divide` path end to end (the 5 is split 3/2 and pinned by
   `expect` on 0/4 turtles), the `illegal` single-integer-`mode` + `divide` refusal followed by the
   legal entry (`run_illegal_trigger_divide/8`, expectation corrected for CR 704.5g), and an `illegal`
   entry with `mode` + `divide: %{}` but no `targets`, which must fail with "entry with divide but no
   targets" (§36.7.2).
8. *`Preme.Oracle.ChoicePool` internals (4):* `put_trigger_divide/4` + `get_trigger_divide/3` +
   `pop_trigger_divide/3` bind and consume one instance's division; `has_other_trigger_divide?/3`
   reports a division left over from another instance; `check_all_used/1` reports an unconsumed one; and
   `put_trigger_divide/4` raises `FunctionClauseError` for a missing instance id (§36.6.4), so no answer
   can be dropped silently. The offending `nil` goes through `apply/3` so the call stays outside the
   type checker and no spec has to be loosened.

**Not covered, and why.** No clause in `templates/clauses.yaml` has two target slots *and* a `divided`
instruction, so a multi-slot divided trigger does not exist in the card pool. The scalar-`answer_mode`
fix of §36.7.1 is *not* regression-covered by a scenario: its only observable consumer is
`translate_flat_new_targets/4`, reached through a copied or retargeted spell, and no fixture here builds
one — the legal case 7 passes with or without the fix. What the fix is verified by is that
`record_trigger_mode_order/3`'s `is_list(mode_val)` guard now sees the scalar for a single-integer
entry. Findings 2 and 3 of the first review need one ability's trigger to fire twice for the same
`source_entity_id` and `line` with different `trigger_id`s, which no store card produces; both are
covered at the `ChoicePool` level by case 8 and by the `trigger_id` guards themselves.

Acceptance and quality checks:

- `HEX_OFFLINE=1 mix preme.oracle data/pass/t01/held/angel-of-salvation.yaml`: 5 passed, 0 failed,
  2 blocked — strictly on `prevent`, not on `divide`.
- `HEX_OFFLINE=1 mix preme.oracle`: 27,573 passed, 0 failed, 161 pending, 0 blocked (27,734 total) —
  unchanged from the pinned baseline `fb42fae`.
- `HEX_OFFLINE=1 mix preme.templates` and
  `HEX_OFFLINE=1 mix preme.coverage --pool vintage --diff`: unchanged (no template, no IR).
- Quality gate: `mix format --check-formatted`, `mix compile --warnings-as-errors` in dev and in
  `MIX_ENV=test`, `mix test`, `mix credo --strict`, `mix dialyzer`.

### 36.6 Review findings and responses

1. **Multi-slot `match_divide_prefix/3` defeats `validate_divide_matches_slot_targets/3` under
   `illegal.trigger_targets` — disagreed with the recommended fix; the leniency it describes is closed
   by other means.** The recommended fix (deterministic structural bounds before the divide prefix, plus
   a `rest_bounds`-minimum guard inside `match_divide_prefix/4`) was implemented first and then reverted,
   because it breaks an existing passing test: `test/preme/batch_y_test.exs`, "unbounded first slot +
   fixed second slot splits unambiguously with and without divide". Magma Opus has a divided unbounded
   slot `t1` and a slot `t2` fixed at 2; the `illegal` cast `targets: ["cub", "gear"], divide:
   {"cub" => 4}` must be refused. With bounds first, `all_rest_fixed?` cuts `t1` to 0 targets and gives
   `t2` both, which the engine accepts, so the illegal entry passes. The minimum guard alone fails for
   the same reason: it pushes that case into the bounds branch. See §36.4.4.

   What the finding is right about is that a malformed `divide` must not be able to hide behind an
   engine error. That is closed without touching the precedence: `validate_divide_subset_of_targets/4`
   (§36.4.1) runs on the entry's own `targets` *before* any partitioning, so a `divide` naming a label
   outside the entry, or omitting one of its targets, fails the scenario with a strictness message. The
   reviewer's two examples are both caught there: `divide: { c1: 2, c2: 2, c3: 1 }` names `c3`, which is
   not among the entry's targets when the entry lists `[c1, c2]`; `divide: { c1: 5 }` leaves `c2`
   unnamed. The only residual effect is that `validate_divided_slot_labels/4`, which runs *after* the
   cut, is tautological when the cut came from the `divide` itself; there is no
   `validate_divide_matches_slot_targets/3` in the implementation, and `validate_divided_slot/4` is a
   no-op on an undivided slot. *Superseded in part by §36.7.4, which added `exactly_fixed_total?/4` as
   step 1 of the precedence and corrected these claims.*

2. **Cross-trigger leak in `verify_illegal_trigger_mode/5` — agreed, fixed as recommended.** The
   `:choose_targets` trial branch now requires the trial prompt's `trigger_id` to equal the
   `:choose_modes` prompt's, so advancing to a different trigger falls through to
   `{:fail, "illegal choice ... was accepted by engine"}`. See §36.4.3.
3. **Single-integer modal `trigger_targets` entry leaves `"targets"` and `"divide"` unbound — agreed,
   fixed narrowly.** Single-integer `mode` entries that carry `"divide"` now go through
   `pop_trigger_mode_entry/6` + `stash_modal_trigger_targets/7`, so their targets are stashed per
   `trigger_id` (caught by `has_other_trigger_target_rest?/3`) and their `divide` bound per
   `trigger_id` (caught by `has_other_trigger_divide?/3` and by `check_all_used/1`). I did **not**
   route *all* single-integer `mode` entries through the stash, as the finding's fix sketch suggests:
   `apothecary-stomper`, `charming-prince` and `demonic-pact` exercise that path today and pass, the
   leak only exists once a `divide` is present, and rewriting a passing path for a case the rules do
   not require is the wrong trade under D4. The narrow change gives the same isolation guarantee for
   every entry that can carry a `divide`.
4. **Conditional `put_trigger_divide/4` guard — agreed, fixed as recommended.** `put_trigger_divide/4`
   has the guard `when is_integer(trigger_id) and is_map(divide_map)` and no fallback clause, and
   `StepExecutor` rejects a `nil` `trigger_id` with `require_trigger_id/2` before binding, so a
   `divide` can never be dropped silently. See §36.3 and §36.4.1.

Checked and found sound by the review, unchanged here: the §36.1 engine assessment (CR 601.2d /
603.3d / 608.2b, and that `trigger_targets_unambiguous?/2` never marks multi-target divided triggers
interchangeable); the §36.2 preflight plan; the §36.4.2 precedence at `:divide_among_targets` (pop the
bound `divide` before `single_legal_division/2`, verify the translated keys against
`prompt.options.targets`, then call the engine); and D16/D17/D18, the slice's scope, and the
avoidance of the PIE defects listed in `pie-research/pie-findings/README.md`.


### 36.7 Second review: findings and responses

1. **`stash_modal_trigger_targets/6` returned a list where `:choose_modes` expects a scalar — agreed,
   fixed.** The single-integer-`mode` + `divide` branch wrapped the entry into `[mode_val]` / `[targets]`
   for `build_mode_target_queues/3` and returned that list as the mode answer, so
   `record_trigger_mode_order/3`'s `is_list(mode_val)` guard fired and recorded `tid => [mode_val]`.
   `stash_modal_trigger_targets/7` now takes the `answer_mode` separately and returns it unchanged, so a
   scalar `mode` stays scalar and SCENARIOS.md's flat `new_targets` for a single-integer `mode` still
   translates. See §36.4.2.
2. **`check_illegal_entry_divide/2` passed a `divide` with no `targets` tautologically — agreed, fixed.**
   Preflight allows a modal entry with `"mode"` + `"divide"` and no `"targets"` (the `"mode"` satisfies
   `check_trigger_entry_has_payload/1`), `flatten_trigger_entry_targets(nil)` is `[]`, and an empty
   `divide` is a subset of it, so the malformed entry could pass as a valid refusal. The function now
   rejects `"divide"` without `"targets"` before the subset check, mirroring the legal path. Covered by
   case 7 of §36.5.
3. **The test inventory in §36.5 did not match the suite — agreed, corrected.** §36.5 now lists exactly
   what the suite contains (36 cases: 6 preflight, 4 binding, 5 strictness, 3 unused, 7 illegal,
   4 omitted, 3 synthetic-card, 4 `ChoicePool`), and states plainly which paths are *not* covered end
   to end and why (no multi-slot divided clause in the template library; no store card with a modal
   divided mode; no store card that fires one ability's trigger twice; no fixture reaching
   `translate_flat_new_targets/4`). A second pass then found the synthetic fixture itself broken and
   fixed it — see §36.8.1.
4. **§36.4.1/§36.4.4/§36.6 made three claims the code did not support — agreed, corrected; plus one
   residual gap closed.**
   - §36.4.1 no longer claims `validate_divided_slot_labels/4` runs on a deterministic partition: it
     runs *after* the cut, on `slot_labels`, and the note now says which of the checks are tautological
     and which are not. The nonexistent `validate_divide_matches_slot_targets/3` is no longer named as
     if it existed.
   - §36.4.2 now documents `require_entry_targets/2`, the absent-`"targets"` check
     `answer_trigger_targets_from_pool/7` really has.
   - The comment over `divide_slot_size/3` said `map_size(rem_targets)`; it is `map_size(divide_map)`.
   - `partition_targets_for_slot/5` gained `exactly_fixed_total?/4` as step 1 of §36.4.4: when every
     slot involved has a fixed count and the targets given fill them exactly, structure decides the cut
     and a `divide` cannot move it. This closes the fixed-count variant of the gap the first review
     described without touching Magma Opus, whose divided slot is `{:range, 0, :infinity}`.

### 36.8 Third review: findings and responses

1. **Broken synthetic fixture and an inverted assertion — agreed, fixed.** `modal_divider_def/0` set
   `divide: true` on `%TargetSpec{}`, but the field is typed `nil | pos_integer() | :x`
   (`lib/preme/target_spec.ex`), and `Targeting.divide_total/2` returns `0` for anything else. That made
   `effective_count_bounds/2` return `{0, 0}`, which `Triggers.stack_triggers_one_by_one/6` rejects, so
   choosing mode 1 stacked the trigger without ever prompting `:choose_targets` or
   `:divide_among_targets`. The fixture now uses `divide: 5`.

   With the fixture fixed, the test "refuses an illegal division on a single-integer mode" was found to
   assert the wrong thing: it expected `{:fail, ...}` and then accepted any message matching
   `"accepted by engine"` or `"unused"`, so it proved nothing about `run_illegal_trigger_divide/8`. It
   now asserts `:ok`, i.e. the engine refuses `{ c1: 0, c2: 5 }` (CR 601.2d forbids a 0 share) and then
   applies the legal division. Its `expect` step also encoded CR 704.5g wrongly — a 2/2 Bear Cub dealt 5
   damage is destroyed as a state-based action before anyone gets priority — and now expects
   `"c1" => %{"zone" => "graveyard"}`. A new positive case pins the legal single-integer-`mode` +
   `divide` path by splitting 5 as 3/2 onto two 0/4 Aegis Turtles and asserting the marked damage, with
   the third turtle untouched.

   §36.5 no longer attributes the missing coverage to a harness limitation; the limitation was the
   fixture typo.
