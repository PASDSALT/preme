# Vintage cycle 34 — Trigger for legendary spells, artifacts and Sagas

Library 0.68.0 added **12 complete cards** and 17 ability matches.
Coverage reached **13,601 of 32,454**. Consecutive exports agreed and
preserved every previous match and fingerprint.

## First candidate

Tier 1. First candidate 906559d follows 44edac1 with Oracle 2e19f9c and
the November 27 snapshot. Ordinary checks use seed 17, the focused
`test/preme/vintage_historic_test.exs` file, the complete engine suite
and all pinned Oracle checks. Run each once and preserve the first
results. Compare and update pool counts before the full run.

Review budget is 4 blind cases and 2 isolated edits, with about
6 active minutes. Record setup corrections and extra probes separately.
Additional games use seeds 17 and 312 outside the ordinary checks.

## Behavior and evidence

The prefix reuses cast filtering. Under CR 700.6 an artifact, legendary
spell or Saga qualifies. Multiple qualifying characteristics still
produce one trigger. The caster must be the controller of the ability.
Lingering Phantom uses the existing graveyard source-zone rule.

Eleven focused tests covered all eight combinations of characteristics
on a synthetic spell plus printed cards and an opponent control.
Oracle contrasted Ornithopter and Bear Cub. All three author faults
failed assertions. The independent author also predicted the Saga
fault and caught a missed substitution of owner for controller.
The later matrix compared the two casts for all twelve cards, including
the graveyard source.

See the [five-cycle review](vintage-review-05.md) for full results,
including the additional games and independent probes.
