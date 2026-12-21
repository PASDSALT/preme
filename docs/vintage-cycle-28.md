# Vintage cycle 28 — Blockers with lower power

Library 0.62.0 added **5 complete cards** and 11 ability
matches. **13,458 of 32,454** Vintage cards compiled. Two pool
exports agreed byte for byte with no lost matches or changed existing
fingerprints. The Foundations checks stayed green.

## Candidate and scope

Tier 2 mechanic. First candidate 281a054 follows 20d7ce0 with Oracle f497e25 on the November 27 snapshot.
The ordinary checks were the [focused tests](../test/preme/vintage_power_test.exs),
the full suite at seed 17 and all pinned Oracle cases. The original
registration is in the history of this file. See the
[five-cycle report](vintage-review-04.md) for independent review,
[author edits](../scripts/vintage_power_faults.json), games and release results.

The blocker must have at least the source's current power. The static
rule reuses the source-relative predicate from targeting. Combat passes
the evaluated characteristics so counters and continuous effects matter.
The scope is the self restriction. Team-wide effects are outside this
batch. The 11 matches span ten cards including both faces of a partial
card.

Six ordinary tests covered power immediately below, at and above the
boundary, with and without counters, and two sources on one battlefield.
Oracle checks the tie on Wandering Wolf. All three author edits failed.
The original suite caught using printed power and missed bypassing the
lower bound when the attacker also had skulk. A second test with both
restrictions permits exactly equal power and detects the remaining edit.
