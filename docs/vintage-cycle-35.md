# Vintage cycle 35 — Track the last controller of departures for revolt and conditional counters

Library 0.69.0 added **22 complete cards** and 24 ability matches.
Coverage reached **13,623 of 32,454**. Consecutive exports agreed and
preserved every previous match and fingerprint.

## First candidate

Tier 2. First candidate 1806f9d follows 4fa54be with Oracle 3fdf516 and
the November 27 snapshot. Ordinary checks use seed 17, the focused
`test/preme/vintage_revolt_test.exs` file, the complete engine suite
and all pinned Oracle checks. Run each once and preserve the first
results. Compare and update pool counts before the full run.

Review budget is 4 blind cases and 2 isolated edits, with about
6 active minutes. Record setup corrections and extra probes separately.
Additional games use seeds 17 and 312 outside the ordinary checks.

## Behavior and evidence

Revolt records the controller immediately before a permanent leaves
the battlefield. The set lasts for the current turn. The broader
conditional counter pattern also completed three morbid creatures.
Both Oracle scenarios passed. The fifteen original tests killed
three author edits. Four independent checks killed two more edits
that survived the original file, covering a borrowed creature and
a token. Seventeen additional checks reached the printed counter,
entry or end-step behavior on the remaining paths. The Harpooner
setup required the engine's `tapped?` field.

A retrospective reviewer then found a different removal path. When
the owner of a borrowed creature conceded, the engine removed the
creature without recording a departure. See the [reproduction and
repair](vintage-review-05.md#retrospective-findings) in af7f0f9.

### Post-merge observation

A [partial rollback failure](architecture/cycle-36.md#partial-rollback)
also reproduced on the frozen engine. The first full run passed, so
this adds one missed cause. The review's original counts remain the
record of what was known at integration.

[Cycle 37](architecture/cycle-37.md) repaired the retained departure
in 1e491e0. The two-Petal cases now run in the regular suite. The
historical first-candidate miss stays in the register.
