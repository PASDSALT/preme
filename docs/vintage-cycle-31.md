# Vintage cycle 31 — Proliferate across players and permanents during resolution

Library 0.65.0 added **49 complete cards** and 58 ability matches.
Coverage reached **13,541 of 32,454**. Consecutive exports agreed and
preserved every previous match and fingerprint.

## First candidate

Tier 2. First candidate 47007ff follows f9da970 with Oracle 95fa239 and
the November 27 snapshot. Ordinary checks use seed 17, the focused
`test/preme/vintage_proliferate_test.exs` file, the complete engine suite
and all pinned Oracle checks. Run each once and preserve the first
results. Compare and update pool counts before the full run.

Review budget is 6 blind cases and 3 isolated edits, with about
10 active minutes. Record setup corrections and extra probes separately.
Additional games use seeds 17 and 312 outside the ordinary checks.

## Behavior and evidence

CR 701.34a makes this an optional selection of any number of players
and permanents with positive counters. They get one more of each kind
present. The effect takes a snapshot of the kinds and places the
counters through the ordinary replacement pipeline. The choices do
not target. A player leaving refreshes the remaining options.

Ten tests enumerated all eight subsets of two permanents and one
player, tried invalid selections and submitted the projected policy
answer. Oracle checked a multi-kind choice and the empty choice.
All three author edits failed assertions. The [review](vintage-proliferate-review.md)
caught a wrong placement controller and a lost draw across a replacement
prompt. The extended public tests reached an actual proliferation choice
and added a counter to a land with each newly completed card. They use
free casting or supplied mana to isolate the changed behavior.

See the [five-cycle review](vintage-review-05.md) for full results,
including the additional games and independent probes.
