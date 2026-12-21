# Vintage cycle 32 — Restrict targets to creatures dealt damage this turn

Library 0.66.0 added **18 complete cards** and 21 ability matches.
Coverage reached **13,559 of 32,454**. Consecutive exports agreed and
preserved every previous match and fingerprint.

## First candidate

Tier 2. First candidate 979bd9d follows 2ea609e with Oracle 8ca2346 and
the November 27 snapshot. Ordinary checks use seed 17, the focused
`test/preme/vintage_damaged_test.exs` file, the complete engine suite
and all pinned Oracle checks. Run each once and preserve the first
results. Compare and update pool counts before the full run.

Review budget is 4 blind cases and 2 isolated edits, with about
6 active minutes. Record setup corrections and extra probes separately.
Additional games use seeds 17 and 312 outside the ordinary checks.

## Behavior and evidence

The new subject qualifier uses actual damage events and the current
object ID. It works after armor clears damage and when wither replaces
marked damage with counters. The same permanent returning with a new
object ID no longer qualifies. Shared qualifiers constrain both
branches of a creature or planeswalker choice.

Six focused checks distinguished two identical creatures. Three author
edits failed. Two review edits survived, one reading current marks and
one following the entity across a zone change. Four extra cases caught
both. Oracle checked an illegal choice before damage, an undamaged
neighbor and the final draw. A later test matrix verified the offered
target, rejection and acceptance for all 18 cards, including abilities
and modal entry triggers.

See the [five-cycle review](vintage-review-05.md) for full results,
including the additional games and independent probes.
