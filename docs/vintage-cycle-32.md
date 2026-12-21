# Vintage cycle 32 — Restrict targets to creatures dealt damage this turn

Tier 2. First candidate 979bd9d follows 2ea609e with Oracle 8ca2346 and
the November 27 snapshot. Ordinary checks use seed 17, the focused
`test/preme/vintage_damaged_test.exs` file, the complete engine suite
and all pinned Oracle checks. Run each once and preserve the first
results. Compare and update pool counts before the full run.

Review budget is 4 blind cases and 2 isolated edits, with about
6 active minutes. Record setup corrections and extra probes separately.
Additional games use seeds 17 and 312 outside the ordinary checks.
