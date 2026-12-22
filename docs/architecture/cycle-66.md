# Cycle 66 • Phase B: Departure, rollback & CR 616.1 completeness

Following [Cycle 65](cycle-65.md) (Phase A), Phase B closed the
remaining multiplayer departure, rollback/undo, nested recording
attribution, and CR 616.1 pausable-replacement gaps across
`Playtest.Session`, `Stack.UndoDiff`, `Stack.Cancellation`, `Triggers`,
`Effects`, `Combat`, `Prompt.Announcement`, `Replacements`, and
`EventPipeline`, while extracting `EventPipeline.CompoundMove` as a
standalone isolated rule and freeing `Stack.TargetAnnouncement` from the
core runtime cycle.

## What changed

- **Nested rollback attribution & `UndoDiff` coverage (`a0a3562`, `54361df`).**
  - Recognized `on_complete: {_mod, :finish_mana_ability, %{object_id: oid, ability_id: ab_id}}`
    in [Prompt.StackContext.action_id/1](../../lib/preme/prompt/stack_context.ex).
  - Updated [Playtest.Session](../../lib/preme/playtest/session.ex) to
    push nested non-mana announcement frames (`mana: nil`), close
    multiple completed inner frames on commit (`close_completed_frames/3`),
    fold committed non-mana frames + children atomically into their
    enclosing frame (`fold_into_parent/2`), match `%Events.ActionCancelled{}`
    entries by `event.action`, and recurse into retained frame children
    in `undo/4`. Verified the six-action recording handoff reproducer
    produces `root_attempt: 1`, exact `rolled_back_attempts: [1, 2, 3, 4, 6]`,
    and `cancelled: MapSet.new([{:activate_mana_ability, 2, {:line, 1}}])`.
  - Propagated `cast_ctx.non_reversible?` into `fin_ctx.effect_non_reversible?`
    in `Stack.after_cast_costs/3`, and updated
    [Stack.Cancellation.restore_cast/6](../../lib/preme/stack/cancellation.ex)
    to interrupt an enclosing mana-ability prompt via
    `PaymentResume.interrupt/2` before `PaymentResume.partial_rollback/5`
    so prefix + suffix stay atomic across cancelled nested casts (CR 734.1).
  - Extended [Stack.UndoDiff](../../lib/preme/stack/undo_diff.ex) and
    [Stack.ManaRollback](../../lib/preme/stack/mana_rollback.ex) with
    phased-in restoration (including phase-in + zone-move in one
    activation and a live-presence guard against duplicating departed
    permanents), departed `ReplacementEffect` filtering + generic
    `with_remaining/2`, full in-place `GameObject` (including `:timestamp`)
    and `GameObject.Meta` value diffing, and `transfer_field_changes/2`
    rebasing across partial rollback. Added an AST-backed
    `GameState`/`GameObject`/`Meta` field-partition ratchet to
    [architecture_ratchets_test.exs](../../test/preme/architecture_ratchets_test.exs).
    It checks field names for `GameState` and exercises undo round trips for
    `GameObject` and `Meta`. It does not enumerate the fields of `Player`,
    `CombatState` or `TurnHistory`.
- **Unified `Triggers` targeting & departure handler fixes (`b6a1870`, `54361df`).**
  - Generalized [Stack.TargetPlan.context/2](../../lib/preme/stack/target_plan.ex)
    for trigger action maps and decoupled
    [Stack.TargetAnnouncement](../../lib/preme/stack/target_announcement.ex)
    from `alias Preme.Stack` (passing `owner` explicitly from `Stack`,
    removing `target_announcement.ex` from the core SCC).
  - Unified `:handle_trigger_choose_targets` and
    `:handle_trigger_divide_among_targets` in
    [Triggers](../../lib/preme/triggers.ex) onto `TargetPlan` /
    `TargetAnnouncement`, fixing prior-slot re-validation, departed
    division target checks, and `{:ok, min_m, max_m}` unpacking in
    `:handle_trigger_choose_modes` refresh.
  - Fixed multi-player `more_pids` preservation for
    `:handle_choose_manifest_or_cloak_from_hand` and
    `:handle_choose_manifest_dread` in
    [Effects.Departure](../../lib/preme/effects/departure.ex) and
    [Effects.FaceDown](../../lib/preme/effects/face_down.ex), plus
    `Player.live?/2` checks in `Effects.VM.handle_myriad`,
    `Engine.prune_suspended_prompts`, and `Combat`.
  - Added opponent-library departure refresh to `:handle_choose_objects`
    and `:handle_order_library_cards` (and filtered
    `after_look_pick_chosen_moves` by both `player_id` and
    `library_owner_id`) in
    [Effects.LibraryActions](../../lib/preme/effects/library_actions.ex).
  - Added `refresh_blocker_damage_after_departure` in
    [Combat](../../lib/preme/combat.ex) (handling both
    `handle_other_player_departed` and prompted-defender
    `handle_player_departed`, re-validating surviving blocker assignments
    against live powers/choices, and re-including newly eligible live
    defenders) and preserved `prompt.id` on `:handle_enlist` refresh.
  - Extended [Prompt.Announcement](../../lib/preme/prompt/announcement.ex)
    `payment_source_available?/2` to all `Stack` prompts so zombie
    `:choose_x` / `:choose_hybrid` mana-ability prompts cancel cleanly
    when their borrowed source leaves.
- **Stage-1 replacement departure refresh, CR 616.1 completeness & `EventPipeline.CompoundMove` (`0c7a50a`, `54361df`).**
  - Extracted [EventPipeline.CompoundMove](../../lib/preme/event_pipeline/compound_move.ex)
    as a standalone isolated rule unifying all six compound `MoveZone`
    builders across `Replacements` and `EventPipeline` (fixing a live
    `PlayLand` `active_face` drift).
  - Retired `Replacements.replace_one/2` completely: planeswalker/battle
    `RemoveCounter` and `DrawCard` `MoveZone` (lazily resolved per draw
    with `deferred_draw_players` ordering and empty-library CR 121.4 /
    704.5b support) now route through pausable
    [EventPipeline.Batch](../../lib/preme/event_pipeline/batch.ex)
    sub-batches with shared `batch_id` stamping and
    `maybe_end_game_after_losses`.
  - Converted Cascade exile and bottom-of-library moves in
    [Effects.VM](../../lib/preme/effects/vm.ex) from synchronous
    `EventPipeline.apply_event` to pausable
    `EventPipeline.apply_all_with_batch_events`, storing only
    `prev_top` / `prev_lib_len` (no hidden `prev_lib` order leak under
    `Determinize`).
  - Replaced three ad-hoc Stage-1 departure clauses in
    [EventPipeline](../../lib/preme/event_pipeline.ex) with
    `replacement_prompt_needs_refresh?/3` covering
    `:choose_replacement`, `:choose_prevention_split`, `:choose_attach`,
    `@board_dependent_replacement_reasons` (`:myriad_attack`,
    `:mobilize_attack`, `:devour`, `:return`, `:enter_as_copy`,
    `:look_hand`, `:reveal`), missing prompt objects, and departed
    entering objects; pruned departed non-active items even on
    non-refreshed prompts via `Replacements.prune_departed_non_active/3`;
    and audited `ctx[:batch]`, `ctx[:draw_completion]`, and list
    `sub.applied` in `EventPipeline.determinize_prompt/3`.
  - Updated [Replacements](../../lib/preme/replacements.ex) with generic
    `paused_key` uncommitted-key cleanup across departure refresh,
    stale finite prevention-shield split release + re-prompting
    (`prune_stale_shield_splits/3`), and deferred `enters_tapped?: true`
    application for `{:enters_tapped_and_choose, kind}`.
  - Updated `docs/architecture/release/manifest.txt` (only
    `library_actions` clause hash changed for the `library_owner_id`
    fix; `manifest`, `gaps`, and `vm` stayed byte-identical) and
    realigned four displaced fault-injection targets in
    `scripts/vintage_*_faults.json` (verified 100% mutant kill rate).

## Metrics and tradeoffs

Compared with [cycle 65](health-4eab29a.md), the
[current report](health-54361df.md) records:

- Largest mutually dependent group: **28 → 27 files** (groups: `27, 11, 4`; `lib/preme/stack/target_announcement.ex` decoupled from `Preme.Stack`)
- Standalone rules: **54 → 55 files** (`56` modules, `3,940` LOC; added `EventPipeline.CompoundMove`)
- Compile edges: **74 → 74** (zero added)
- Selected public APIs with `@spec`: **53 / 53 (100%)**

## Verification

- Full ExUnit suite (`--seed 1701`): **4,069 passed** (9 properties, 4,060 tests)
- Offline suite (`scripts/test_offline.sh --seed 1701`): **553 passed** (1 property, 552 tests), 1 excluded
- Standalone isolated rule tests: **96 passed**; structure tests: **8 passed** (`57` isolated rules and private representation access checked across `285` files)
- Mutation target & plan integrity: **259 ready and 53 unavailable since t07**; **748 edits and test paths across 168 plans** verified
- Release comparisons (`scripts/architecture/verify.sh --full`): **26/26** fixtures matched, `compiler_pool` matched across all 32,454 cards, Oracle matched all 18,847 outcomes
- Recording-mining reproducer (`CHECK_ROOT=1 session.exs`): `root_attempt: 1`, `rolled_back_attempts: [1, 2, 3, 4, 6]`, `cancelled: MapSet.new([{:activate_mana_ability, 2, {:line, 1}}])`
