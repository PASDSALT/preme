# Cycle 64 • Structural boundaries, continuation ownership and clean re-baseline

Following [cycles 61–63](cycle-63.md) and an independent review of the
architectural trajectory, this pass reversed the 28-to-47 file cycle
regression, closed the remaining duplication and continuation-ownership
gaps, resolved four concrete engine bugs surfaced during extraction and
property testing, and cleanly re-baselined the frozen release snapshots.

## What changed

- **View layer decoupling & directional boundaries.** Moved prompt
  description from `Prompt.describe/2` onto
  [Projection.describe_prompt/2](../../lib/preme/projection.ex). The
  largest mutually dependent group returned from 47 to 28 files (freeing
  19 files across projection, prompt helpers, payment constraints and
  stack cost helpers) with zero new compile edges.
  [boundaries.exs](../../scripts/architecture/boundaries.exs) now
  enforces a one-way view layer (runtime modules cannot depend on
  projection or prompt choice modules) and blocks new runtime
  coordinator dependencies from `lib/preme/templates/*` outside the two
  existing allowlisted modules. [health.exs](../../scripts/architecture/health.exs)
  now reports shared leaf support (`events.ex` and
  `templates/clause_recorder.ex`) separately from standalone rule kernels.
  Fixed `:proliferate` choice specs in
  [Prompt.Choices](../../lib/preme/prompt/choices.ex) so players receive
  `role: :player` while permanents receive `role: :object`.
- **Owner-based determinization & Tier 4 specs.** Removed hardcoded
  continuation-map keys and prompt-kind hacks from
  [Determinize](../../lib/preme/determinize.ex). `Determinize.sample/4`
  now fails closed on non-empty `suspended_prompts` and dispatches
  prompt validation/rewriting to each continuation owner's
  `determinize_prompt/3` callback across all 10 prompt-owning modules,
  closing seven previously missed batched-private-choice leaks. Aligned
  [Replacements](../../lib/preme/replacements.ex) token zone-entry
  normalization order with `EventPipeline`. Added `@spec` annotations
  across all Tier 4 public APIs (`53 / 53`, 100%).
- **Remaining policy overlaps from cycle 63.** Added standalone rule
  modules [FaceDown](../../lib/preme/face_down.ex) (single owner for
  `:cast` vs `:permanent` face-down base characteristics and
  disguise/cloak ward `{2}`, shared by `Stack` and `Layers.Base`) and
  [Stack.PaymentAnswer](../../lib/preme/stack/payment_answer.ex) (single
  owner for `:auto_pay`, `{:auto_pay, :auto | :lands_only}`, optional
  `true` and `:auto_pay_x` across `Stack`, `SpecialActions` and
  `Effects.VM`).
- **Centralized IR scope boundaries.** Added standalone rule module
  [IR.EffectScope](../../lib/preme/ir/effect_scope.ex) classifying
  `:nested_ability`, `:isolated` and `:transparent` IR subtrees, and
  migrated `TargetSpec.remap_slots/2`, `IR.TriggerReferences`,
  `Triggers.EventObject` and `Templates.Matcher` onto it. This fixed a
  bug where `TargetSpec.remap_slots/2` skipped `tracked_subject` on
  `{:create_delayed_trigger, %{tracked_subject: ...}}` and eliminated
  traversal drift across the four walkers while matching the 32,454-card
  `compiler_pool` output byte-for-byte.
- **Resumable simultaneous sub-batches.** Added leaf struct
  [EventPipeline.Batch](../../lib/preme/event_pipeline/batch.ex) so
  derived simultaneous sub-batches (wither/infect/toxic damage counters
  and aggregated lifelink life gain) run through
  `Replacements.plan_batch` sequentially across CR 616.1 pauses before
  Stage 3 finalizes once. Previously, competing life-gain replacements
  on batch lifelink crashed `Replacements.replace_one` with
  `ArgumentError`. Legacy `%{sub_batch: ...}` v10 checkpoints remain
  supported.
- **Scoped announcement cancellation & reachability.** Tagged
  `Events.ActionCancelled` with an `:action` identity via
  [Prompt.StackContext.action_id/1](../../lib/preme/prompt/stack_context.ex)
  and added `Events.cancelled?/2`. Both `PaymentPlanner` and
  `LegalActions.can_reach?/3` now check whether the active announcement
  itself cancelled and stop driving at the active announcement's own
  commit boundary rather than continuing into an enclosing prompt. This
  fixed a real bug surfaced by `ManaAbilityLockTest` (seed `148211`)
  where a nested spell cast that could commit was wrongly cancelled on
  refresh—and rejected `:auto_pay` with `{:error, :action_cancelled}`—if
  committing it caused an outer announcement to cancel on resume. Also
  updated `ManaAbilityLockTest.settle/2` to pop activations when an
  enclosing prompt unwinds.
- **Clean release snapshot re-baseline.** Verified all 26 release
  comparisons matched before re-baselining, then removed the six inline
  `sed` patches from [verify.sh](../../scripts/architecture/verify.sh)
  and the `scripts/architecture/release_projection.exs` shim from the
  eight projection fixtures, regenerating `docs/architecture/release/*.txt`
  directly against the full public projection and `ActionCancelled.action`.

## Metrics and tradeoffs

Compared with [cycle 63](health-742407d.md), the
[current report](health-6fe8fff.md) records:

- Largest mutually dependent group: **47 → 28 files** (groups: `28, 11, 4`)
- Compile edges: **74 → 74** (zero added)
- Selected public APIs with `@spec`: **26 / 52 (50%) → 53 / 53 (100%)**
- Standalone rules: **54 files / 55 modules / 3,834 LOC** (with
  `Shared leaf support` separated out at 2 files / 76 modules / 1,142 LOC)

## Verification

- Full ExUnit suite (`--seed 1701`): **4,016 passed** (9 properties, 4,007 tests)
- Offline suite (`scripts/test_offline.sh --seed 1701`): **507 passed** (1 property, 506 tests), 1 excluded
- Standalone isolated rule tests: **89 passed**; structure tests: **8 passed** (`56` isolated rules checked across `284` files)
- Release comparisons (`scripts/architecture/verify.sh --full`): **26/26** fixtures matched, `compiler_pool` matched across all 32,454 cards, Oracle matched all 18,847 outcomes
- New mutation plans: [face-down](../../scripts/vintage_face_down_faults.json), [payment answer](../../scripts/vintage_payment_answer_faults.json), and [effect scope](../../scripts/vintage_effect_scope_faults.json) detected **10/10** seeded faults (`748 edits across 168 plans` verified)
