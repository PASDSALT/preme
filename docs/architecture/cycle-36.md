# Cycle 36 · Comparing branches of the same game

> Update after [cycle 37](cycle-37.md) — the partial rollback cases
> moved to the regular suite after the fix. The separate command now
> exercises just the two remaining synthetic failures.

This engineering cycle freezes the engine at `60c11c4` with Oracle
`e5c82a5`. No game rules, card templates or Oracle scenarios changed.
The [open cases](../../scripts/architecture/open_interactions_test.exs)
are executable examples of behavior the reference already gets wrong.

## Reproduce the checks

Run from a configured PREME checkout with the reference card data.

```sh
scripts/architecture/verify.sh --quick
scripts/architecture/verify.sh --full
mix test test/preme/vintage_branch_test.exs --seed 17
mix test scripts/architecture/open_interactions_test.exs --seed 17
```

The last command is separate and exits with a failure on the reference.
Three controls pass and three cases fail. An unexpected result in either
direction deserves investigation. When fixing a defect, move its cases
into the regular suite and preserve the original witness in Git.

## Using the branch helper

[Branch](../../test/support/branch_helper.exs) uses the existing public
action and invariant checks. Keep the same immutable checkpoint for
both runs. A response includes the current prompt ID and player.
Unexpected rejections report the step and action. Each step records
both states, the action, player and ordered events. For a viewer, use
`Branch.visible_events/2`. Raw steps can include private information
and belong in local test diagnostics.

The [payment tests](../../test/preme/vintage_branch_test.exs) fork at
a mana prompt. One path taps a Forest. Another starts a Shimmering
Grotto activation, taps the Forest and cancels the inner payment
while retaining the Forest. Both must return to the outer payment
with the same mana, tapped status, replacement effects and turn
history. Cancelling the outer action must restore the original state.

```elixir
paying = Branch.act(start, :a, {:cast_spell, ids.dragon})
inner = Branch.act(paying, :a, {:activate_mana_ability, ids.grotto, {:line, 2}})
outer = inner |> activate(ids.forest) |> Branch.reply({:cancel, keep: [ids.forest]})
direct = activate(paying, ids.forest)
Branch.assert_same(outer, direct, & &1.turn_history)
cancelled = Branch.reply(outer, :cancel)
Branch.assert_same(cancelled, start, & &1)
Branch.assert_replay(inner, cancelled)
```

Choose the observations before comparing branches. Use exact equality
when everything must be restored. For intentionally different paths,
name the fields that should agree and exercise the next action. For a
save and reload of the *same* path, `assert_replay/2` resubmits each
recorded action and compares every resulting state and event list.
The trace is newest first. Replays require a nonempty suffix belonging
to the supplied checkpoint.

The four helper tests passed. Corrupting an intermediate state or its
events failed the replay assertion even when the last state was unchanged.
In isolated copies, removing the prompt
ID, dropping events and comparing the first branch with itself each
caused a distinct run to fail one assertion. These are targeted checks
of the helper on a local card subset, outside the Vintage fault scores.

## Partial rollback

While casting Shivan Dragon, sacrifice two Lotus Petals and cancel the
cast keeping only one activation. Compare with sacrificing only that
Petal and retaining it on cancellation. Fork these paths with and
without an earlier departure. Then cast Greenwheel Liberator.

| Retained Petal | Earlier departure | Counters after one sacrifice | After both |
| --- | --- | ---: | ---: |
| First | No | 2 | 2 |
| First | Yes | 2 | 2 |
| Second | No | 2 | **0** |
| Second | Yes | 2 | 2 |

Both paths in the failing row agree on the hand, battlefield and mana.
Only the first sacrifice adds the controller to the departure set.
Reversing it clears the fact even though the second sacrifice still
counts. An earlier departure masks the error. Preserve each activation's
contribution when reversing a subset, then retest nested activations
and saved payments.

This failed on `dd89691`, which has the same engine code as the first
cycle 35 candidate `1806f9d`, and on the integrated version. The frozen
suite passed. The [register](../vintage-detection.json) records a
post-merge miss observed between releases. Cycle 36 covers architecture,
so the Vintage batch clock remains at 35.

| Vintage window | Batches | Causes | Suite first | Frozen catches | Unknown | Range |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Closed 26–30 | 5 | 2 | 0/2 | 0/1 | 1 | 0/2 to 1/2 |
| Provisional 31–35 | 5 | 3 | 0/3 | 0/2 | 1 | 0/3 to 1/3 |

## Other open cases

Both use validated synthetic instructions. Their implicated code
predates the recent Vintage batches. No affected printed card has
been verified.

* A counter watcher asks for +1/+1 counters. When one charge counter
  precedes three +1/+1 counters in one batch, the pending trigger
  carries charge and amount one. The opposite order works. Separate
  the identity used for grouping from the matching event's payload.
* An outer binding of two surrounds a sequence. Its first instruction
  shadows the binding with three and gains that much life. The next
  instruction should gain two. The VM gains six in total. Restore
  the outer binding when leaving the body and test paused execution.

## Reference provenance

The older release files remain available in `60c11c4:docs/architecture/release`.
They describe a different Oracle pin and eight different input digests.
The historical blocker edit missed its target after the predicate
gained a characteristics map. The updated edit still disables only
that restriction. Historical checks found 259 ready and 53 unavailable
targets. The separate plan checker validated 600 edits across 124 plans.

We captured the current engine before changing tests. Seven focused
reports matched the older files byte for byte. Eighteen changed hashes
with unchanged labels and case counts. All 130 compiler chunks retained
their boundaries and ability totals. The number compiling rose from
13,334 to 13,623 across 32,454 cards. The default Oracle results
moved from 18,647 to 18,687 passes with 160 pending. The reference
records current behavior, including the three known defects.

The verifier checks inputs before comparing results. It now reports
all mismatches in each stage. In an isolated reference copy, changing
two fixture hashes produced both failures and 23 matches. Changing
the input checksum and Oracle pin together reported both problems
before fixture execution. Keep these comparisons independent of
public behavior tests. Investigate individual changes before updating
the snapshots for a later release.
