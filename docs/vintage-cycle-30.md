# Vintage cycle 30 — Activations before attackers

Library 0.64.0 added **23 complete cards** from 23 newly matched
abilities. **13,492 of 32,454** Vintage cards compiled. Two exports
agreed byte for byte. All earlier fingerprints stayed put. Foundations
still compiled all 517 cards.

## Candidate and scope

Tier 2 mechanic. First candidate 3d9c3cd follows 9a98964 with Oracle 33e7998 on the
November 27 snapshot. The ordinary checks were the [focused file](../test/preme/vintage_before_attackers_test.exs),
the full engine suite at seed 17 and the pinned Oracle checks. The
initial registration is in this file's history.

CR 506.8a,d,g closes the window when the first declare attackers step
begins. Choosing zero attackers still closes it. Another combat does
not reopen it. The restriction also requires the controller's turn.
It permits responses on a nonempty stack given priority and payable costs.

The 25 ordinary tests include a nine-position matrix per card. Both
action enumeration and submitted actions must respect the window.
Three Oracle cases check beginning of combat, an empty attack and the
opponent's turn. All three [author edits](../scripts/vintage_before_attackers_faults.json)
failed assertions. The [independent review](vintage-before-attackers-review.md)
found a gap in response coverage. Requiring an empty stack survived the
ordinary file and failed with the new tests. No implementation error
reproduced. The [retrospective](vintage-review-04.md) covers the second
review, stress games and integrated release.
