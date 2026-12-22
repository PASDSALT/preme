# Cycle 65 • Phase A: Bug fixes and exhaustiveness ratchets

Following the [Cycle 64](cycle-64.md) architectural audit, Phase A closed
the concrete correctness bugs and cross-module drift surfaced across
determinization, IR scope/validation/matching, cost feasibility,
projection redaction, scoped cancellation and playtest attribution, and
added three AST-backed exhaustiveness ratchets so those bug classes
cannot silently regress.

## What changed

- **Determinization completeness & handler ratchet (`cf8d44a`, `4eab29a`).**
  - Implemented `determinize_prompt/3` on
    [SpecialActions](../../lib/preme/special_actions.ex) for
    `[:handle_choose_x, :handle_pay_mana, :handle_pay_cost_objects]`.
  - Removed seven multi-seat prompt handlers from
    `@single_seat_prompt_handlers` in
    [Effects.VM](../../lib/preme/effects/vm.ex) (`:handle_may_pay_cost`,
    `:handle_may_pay_branch`, `:handle_optional_discard_cost`,
    `:handle_optional_sacrifice_cost`, `:handle_optional_named_cost`,
    `:handle_optional_named_move`, `:handle_pay_optional_cost`), added
    single-seat guards for each (failing closed when `branch_acc` is
    absent), and guarded `:handle_confirm_may` on `consenting == []`.
  - Added recursive `prepare_prompt_tree/3` and `prepare_nested_in_map/3`
    in [Determinize](../../lib/preme/determinize.ex) traversing `:mode`,
    context keys, and callback keys (`:on_complete`, `:k`,
    `:on_illegal_filtered_discard`) so live enclosing prompts (including
    batched VM prompts underneath an `EventPipeline` replacement pause)
    are validated and rewritten instead of bypassed.
  - Guarded `:handle_replacement_choice` in
    [EventPipeline](../../lib/preme/event_pipeline.ex) against
    multi-item prior choices, prior prevention splits (`shield_splits` /
    `split_decided`), and references to moved OIDs across `Preme.Events.*`
    structs (`SurveilCompleted`, `ScryCompleted`, `LibraryBottomPut`,
    `LibraryTopPut`, `ExploreCompleted`) and 5-tuple
    `:optional_reveal_or_tapped` entries.
  - Added explicit `@prompt_handlers` whitelists and fail-closed
    catch-alls to `Stack`, `Engine`, `Combat`, `Turn`, `SBA`, `Triggers`
    and `GameStart`.
- **IR scope, validator, trigger-definition & matcher drift (`bb8a640`).**
  - Fixed [IR.EffectScope](../../lib/preme/ir/effect_scope.ex): corrected
    `:protection_from` → `:protection`, added
    `{:layer6, {:grant_protection, preds, :exempt_self}}` and
    `{:rule, {:cant_block_object, subj}}` (`outer: [subj]`), and isolated
    `:unclaimed_next_spell_filter` on `:register_effect` `:continuous`.
  - Migrated `moves_library_card?/1` in
    [Characteristics](../../lib/preme/characteristics.ex) onto
    `IR.EffectScope.classify/1`.
  - Added `validate_trigger_referents(filter, @no_trigger_refs, eff)` to
    delayed `:dies` triggers in
    [IR.Validator](../../lib/preme/ir/validator.ex) and registered
    `{Damage, :source, :opponent_hit}` in
    [Triggers.Definition](../../lib/preme/triggers/definition.ex)
    `@conflicts`.
  - Removed the stale `@object_yielding_trigger_events` table (and
    phantom `:put_into_graveyard`/`:exiled` atoms) from
    [Templates.Matcher](../../lib/preme/templates/matcher.ex), deriving
    both `object_yielding_trigger_event?/1` and `manifest_tables/0` from
    `IR.TriggerReferences`, and removed the contradictory
    `:deals_noncombat_damage_to_opponent` and `:enters_battlefield` arms
    from `trigger_event_yields_that_player?/3`.
  - Updated `baselines/compiler_manifest.json`,
    `baselines/compiler_manifest.sha256`,
    `docs/architecture/release/inputs.sha256` and
    `docs/architecture/release/manifest.txt` after verifying only
    `matcher_object_yielding_trigger_events` changed (`gaps`, `vm`,
    `library_actions` and all 32,454 `compiler_pool` outputs stayed
    byte-identical).
- **Cost feasibility, special actions, projection redaction & scoped
  cancellation (`f42b446`, `4eab29a`).**
  - Added `List.improper?(oids)` validation in
    `SpecialActions.handle_pay_cost_objects/4` and wired CR 701.9c
    `on_illegal_filtered_discard` rollback into
    `SpecialActions.commit_by_kind(:turn_face_up)`.
  - Fixed spell `:add_counters_other` reuse in
    [Stack.CostAssignment](../../lib/preme/stack/cost_assignment.ex) and
    aligned `before_mana/4` in
    [Stack.CostFeasibility](../../lib/preme/stack/cost_feasibility.ex)
    for joint battlefield-leaving spell costs, `:add_counters_other`,
    and `SpecialActions` battlefield-leaving costs (via runtime
    `DeparturePlan.requirements/1`, adding zero compile edges). Updated
    `docs/architecture/release/cost-assignments.txt` after verifying only
    `[{:sacrifice, :any, 2}, {:return_to_hand, :any, 2}]` on
    `:handle_pay_mana` changed from `:ok` to `{:error, :unpayable_cost}`.
  - Populated `life_cost` from `post_costs` and added
    `:handle_mana_ability_choose_x` and `SpecialActions.:handle_choose_x`
    to `announcement_facts/4` in
    [Prompt.PaymentSpec](../../lib/preme/prompt/payment_spec.ex).
  - Delegated `Replacements.accept_optional_life_payment?/1` to
    `Stack.PaymentAnswer.auto_policy/2` and `:optional_pay_life_or_tapped`
    to `LifePayment.payable?/2`.
  - Fixed `CardForetold` owner redaction (`card.name` now resolved via
    `resolve_face_up_name/3` instead of `nil`) and aligned hidden
    `BecomeRenowned` to emit `[%{type: :become_renowned, card: nil}]` in
    [Projection.Events](../../lib/preme/projection/events.ex). Restricted
    face-down `:exile` visibility in
    [Projection.Details](../../lib/preme/projection/details.ex) so only
    `:foretold` cards are visible to their owner (CR 406.3), matching
    `Projection.View`.
  - Added `{:choose_mana, eid}` to
    [Prompt.StackContext.action_id/1](../../lib/preme/prompt/stack_context.ex)
    and added `StackContext.announcement_open?/1` so drivers detect
    enclosing cancellable prompts without accessing `:continuation`.
  - Scoped `Events.cancelled?/2` in `PaymentPlanner.Prober`,
    `Oracle.StepExecutor` (propagating `event_leak_error` in
    `try_explicit_pay_plans/6`), and
    [Playtest.Session](../../lib/preme/playtest/session.ex) (handling
    cascading `%Events.ActionCancelled{}` events, folding inner
    committed frames before `undo/4`, and preserving open frames across
    nested non-cancellable prompts).
  - Added the five missing `:duplicate_*_event` finding kinds to
    [Playtest.Reproducer](../../lib/preme/playtest/reproducer.ex).
- **Three new AST exhaustiveness ratchets
  ([architecture_ratchets_test.exs](../../test/preme/architecture_ratchets_test.exs),
  included in `scripts/offline-tests.txt`).**
  1. Every `%Prompt{}` constructor's continuation module exports
     `determinize_prompt/3`, and every `handle_*/4` prompt handler is
     explicitly handled (no silent fallthrough).
  2. Every IR effect op validated by `IR.Validator` (including guard-list
     and bare-atom ops) is accounted for in `IR.EffectScope`, and every
     nested/isolated op has an explicit `EffectScope.classify/1` clause.
  3. Every finding kind emitted by `Playtest.Invariants`,
     `Playtest.Runner`, `Playtest.Attempt`, and `Playtest.Reproducer`
     (dynamically extracted from `Invariants.check_duplicate_events/4`
     and `Attempt.crash_kind/1`) is registered in
     `Playtest.Reproducer.finding_kinds/0`.

## Metrics and tradeoffs

Compared with [cycle 64](health-6fe8fff.md), the
[current report](health-4eab29a.md) records:

- Largest mutually dependent group: **28 files** (groups: `28, 11, 4`, unchanged)
- Compile edges: **74 → 74** (zero added)
- Selected public APIs with `@spec`: **53 / 53 (100%)**
- Standalone rules: **54 files / 55 modules / 3,848 LOC** (`Shared leaf support`: 2 files / 76 modules / 1,142 LOC)

## Verification

- Full ExUnit suite (`--seed 1701`): **4,027 passed** (9 properties, 4,018 tests)
- Offline suite (`scripts/test_offline.sh --seed 1701`): **516 passed** (1 property, 515 tests), 1 excluded
- Standalone isolated rule tests: **90 passed**; structure tests: **8 passed** (`56` isolated rules and private representation access checked across `284` files)
- Mutation plan integrity: **748 edits and test paths across 168 plans** verified (`259 ready and 53 unavailable since t07`)
- Release comparisons (`scripts/architecture/verify.sh --full`): **26/26** fixtures matched (with `manifest.txt` and `cost-assignments.txt` updated for verified 1-item behavioral fixes), `compiler_pool` matched across all 32,454 cards, Oracle matched all 18,847 outcomes
