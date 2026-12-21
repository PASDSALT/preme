# Vintage cycle 33 — Trigger once for simultaneous damage to a permanent

Library 0.67.0 added **30 complete cards** and 31 ability matches.
Coverage reached **13,589 of 32,454**. Consecutive exports agreed and
preserved every previous match and fingerprint.

## First candidate

Tier 2. First candidate a6ca9b8 follows a55986f with Oracle 5630362 and
the November 27 snapshot. Ordinary checks use seed 17, the focused
`test/preme/vintage_hurt_test.exs` file, the complete engine suite
and all pinned Oracle checks. Run each once and preserve the first
results. Compare and update pool counts before the full run.

Review budget is 4 blind cases and 2 isolated edits, with about
6 active minutes. Record setup corrections and extra probes separately.
Additional games use seeds 17 and 312 outside the ordinary checks.

The compiler comparison found 31 new lines, 30 new cards and no
changes to earlier matches. The first focused run passed 8/9. Hornet
Nest needs a token clause with keywords that this batch does not add.
The original mutation baseline therefore failed. With the supported
Saber Ants choice in 7250246, all nine tests passed and all three
author edits failed assertions. Keep these repaired scores separate
from the frozen run.

## Behavior and evidence

CR 603.2c and 510.2 require one trigger per recipient for a simultaneous
hit. Group positive executed damage by recipient within the batch.
Keep the sum for effects that refer to the damage amount. Preserve
outgoing triggers separately. Lethal damage still triggers an ability
before state-based actions remove its source.

Oracle exercised the Raptor draw and a lethal hit. With the broken
fixture excluded the eight remaining cases detected suppressing lethal
triggers and missed splitting a simultaneous hit by source. The four
review cases caught both. The later matrix exercised every printed
recipient with a second creature as a control and checked the ability
granted by Strength of Will. Initial setups using two identical legends
or two copies of Fungus Sliver introduced legend choices or two granted
abilities. Using Hill Giant for the control removed those confounders.

See the [five-cycle review](vintage-review-05.md) for full results,
including the additional games and independent probes.

A [retrospective check](vintage-review-05.md#retrospective-findings)
found that the trigger validator admitted an unavailable player. The
new negative assertion failed before af7f0f9 and passed afterward.
The broken original fixture leaves frozen detection unknown.
