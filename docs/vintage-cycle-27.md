# Vintage cycle 27 — Artifact blockers, flying and two-way restrictions

Library 0.61.0 added **9 complete cards** and 15 ability
matches. **13,453 of 32,454** Vintage cards compiled. Two pool
exports agreed byte for byte with no lost matches or changed existing
fingerprints. The Foundations checks stayed green.

## Candidate and scope

Tier 1 wording extension. First candidate 95519f8 follows 4e8a3db with Oracle fb19349 on the November 27 snapshot.
The ordinary checks were the [focused tests](../test/preme/vintage_evasion_test.exs),
the full suite at seed 17 and all pinned Oracle cases. The original
registration is in the history of this file. See the
[five-cycle report](vintage-review-04.md) for independent review,
[author edits](../scripts/vintage_evasion_faults.json), games and release results.

Three static templates reuse the existing blocking rules. Artifact
creatures cannot block one group. Only flying permits blocking another,
even when a creature has reach. The third group can neither block nor
be blocked. Seven, three and five lines matched respectively. Each
wording completed three cards.

Nine ordinary tests exercised five blocker profiles per attacker and
the reverse role. Three Oracle scenarios checked damage or survival.
All three author edits and both independent edits failed assertions
in the original tests. The independent edits overlapped the author's
ideas about reach and the defensive restriction.

Two dry-run fixtures had used artifact evasion as a hypothetical
unsupported ability. The real template made those proposals ambiguous.
We moved both to the narrower artifact enchantment creature case and
kept the success and conflict assertions. All 24 checks in the file
then passed. The matrix also moved to a shared helper to avoid warnings
about branches that are constant within one generated test.
