# Vintage cycle 29 — Attacking and blocking alone

Library 0.63.0 added **11 complete cards** and 13 ability
matches. **13,469 of 32,454** Vintage cards compiled. Two pool
exports agreed byte for byte with no lost matches or changed existing
fingerprints. The Foundations checks stayed green.

## Candidate and scope

Tier 2 mechanic. First candidate 84eac61 follows f0453f3 with Oracle 6bb6b01 on the November 27 snapshot.
The ordinary checks were the [focused tests](../test/preme/vintage_company_test.exs),
the full suite at seed 17 and all pinned Oracle cases. The original
registration is in the history of this file. See the
[five-cycle report](vintage-review-04.md) for independent review,
[author edits](../scripts/vintage_company_faults.json), games and release results.

CR 506.5 counts distinct creatures in the declaration. A companion
may attack a different opponent or block a different attacker. A
single blocker assigned to two attackers still blocks alone. A
required attack needs a legal destination and a partner when the
attacker cannot attack alone. Mandatory blocks also need a feasible
partner, respecting menace and limits on the number of blockers.

Five newly complete cards restrict attacks and six restrict both
declarations. Two further matches are partial, including a token's own
restriction on Toby, Beastie Befriender. The 25 ordinary tests include
all eleven cards in both roles, two restricted creatures together,
a multiple-block assignment and an attacker with a one-blocker limit.
Two Oracle scenarios cover attacking alone and splitting blocks. All
three author edits failed assertions.

The [cycle 30 replay](vintage-review-04.md#first-candidate-replay)
confirmed that the playtest policy could propose an illegal declaration.
The engine rejected it correctly. See the [regressions](../test/preme/vintage_combat_policy_test.exs)
and the fixes in d3f279a and dad35d8.
