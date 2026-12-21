# Vintage cycle 26 — Skulk

Library 0.60.0 added **8 complete cards** and 18 ability
matches. **13,444 of 32,454** Vintage cards compiled. Two pool
exports agreed byte for byte with no lost matches or changed existing
fingerprints. The Foundations checks stayed green.

## Candidate and scope

Tier 2 mechanic. First candidate 366ddc1 follows 82b70fb with Oracle 0dc0ec9 on the November 27 snapshot.
The ordinary checks were the [focused tests](../test/preme/vintage_skulk_test.exs),
the full suite at seed 17 and all pinned Oracle cases. The original
registration is in the history of this file. See the
[five-cycle report](vintage-review-04.md) for independent review,
[author edits](../scripts/vintage_skulk_faults.json), games and release results.

CR 702.118b compares current power as blockers are declared. A tie
is legal. The same check runs for gained and printed skulk. Seven
newly complete creatures have the keyword and Behind the Scenes grants
it to the controller's creatures. The 18 matches include 15 printed
lines and three grants. Partial cards still have other gaps.

The nine ordinary tests covered power zero through four for all eight
cards and an illegal member of a proposed pair of blockers. The new
Oracle cases cover a tie and a grant. All three author edits failed
assertions. The original tests missed a blocker using printed power
after a change. They caught loss of a granted keyword. Both independent
edits failed against the expanded tests.

The first engine run passed 3,342 of 3,346 checks. Three version
assertions and one pool-size assertion still expected cycle 25 values.
After verifying the diff, we updated the exact expectations and all
65 checks across those files passed. These were stale test inputs.

The [cycle 30 replay](vintage-review-04.md#first-candidate-replay)
confirmed that the playtest policy could propose an illegal declaration.
The engine rejected it correctly. See the [regressions](../test/preme/vintage_combat_policy_test.exs)
and the fixes in d3f279a and dad35d8.
