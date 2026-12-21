# Cycle 44 · One source dealing damage simultaneously

**Mourning Thrull triggers once when it deals damage to all opponents at
the same time.** In a three-player game with Ingris Stingerquill, attacking
with the Thrull causes it to deal one damage to each opponent. The Thrull's
controller gains two life on resolution of one trigger. Two one-life triggers
would give the same final total but create an ordering prompt and an extra
opportunity to respond.

## Ruling and scope

The repository's November 6, 2026 Comprehensive Rules provide the basis.
Under CR 700.1 and 603.2c, the trigger wording determines which occurrences
count. This trigger specifies the source and does not quantify recipients.
CR 120.4b places triggering after damage modification and prevention.
CR 120.9 limits the amount to the specified source. Together these support
one occurrence per simultaneous damage event from that source. This is
a rules interpretation, with no card-specific ruling assumed. Compare
[Chandra's Spitfire in the Core Set 2020 notes](https://magic.wizards.com/en/news/feature/core-set-2020-release-notes-2019-06-25)
for wording that specifically counts opponents.

[Collection](../../lib/preme/triggers/collection.ex) sums positive damage by
source and combat status within one executed batch. Separate instructions
stay separate. The engine's combat and noncombat producers emit separate
batches. Raw recipient hits still drive opponent and creature triggers.
Damage received by an object still groups by victim. [Eval](../../lib/preme/ir/eval.ex)
also recognizes the older combat aggregate for existing checkpoints.

## Evidence

The printed probe in the filtered runs for cycles 42 and 43 had stopped
on a missing card. Rerunning both original probes on `0a43836` with the
cards present reproduced the actual failures. The printed probe saw
`[1, 1]` instead of `[2]`. The synthetic probe saw `[2, 3]` instead of
`[5]`. Both passed on the repaired engine.

The [regular tests](../../test/preme/vintage_damage_batch_test.exs)
replay attacks through resolution with two to four players. Other cases
check partially and fully prevented hits, interleaved sources, raw damage
events, combat-only triggers and separate opponents. Four of six failed
on the old engine during development. All seven [injected faults](../../scripts/vintage_damage_batch_faults.json)
failed assertions after a passing baseline in the filtered worktree.

```sh
mix test test/preme/vintage_damage_batch_test.exs --seed 17
MIX_ENV=test mix preme.mutations tmp/damage-44 --plan scripts/vintage_damage_batch_faults.json
```

## Architecture comparison

The original comparison flagged the recorded trigger clauses. Comparing
`Preme.Triggers.__manifest_clauses__()` with cycle 43 isolated exactly
three replaced heads in `extract_subjects/3`. Two separate combat and
noncombat matches for `:deals_damage` became one aggregate match.
The combat-only match now requires the combat flag on that aggregate.
Applying just this substitution to cycle 43's recorded clauses and hashing
with the unchanged slot clauses predicted the new digest. The verifier
applies this one change to a temporary copy of the expected output.
The original t07 hashes remain untouched.

The full run passed all 3,776 routine checks and matched the compiler
pool and Oracle digest. Editing the comparison script during that run
produced a shell error after Oracle completed. I reran all 25 focused
comparisons with the saved script, checked the two full-run output files
directly against their references, and compared the Vintage export to
cycle 43 byte for byte. All matched with the documented clause change.
