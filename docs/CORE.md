# PREME Core Design

Contributor checklists — [Adding a filter](adding-a-filter.md), [Adding an event](adding-an-event.md), [Adding an effect shape](adding-an-effect-shape.md), [Adding a condition](adding-a-condition.md), and [Adding an amount](adding-an-amount.md).

Design note for the pure rules engine core, Scryfall card loader, per-viewer projection, and oracle scenario adapter (Batch 1 foundations, extended in Batch 2 alongside `docs/TEMPLATES.md`, Batch 3 triggered abilities, and Batch 4 targets, spells, continuous effects/layers 6 & 7c, static abilities, and Auras). Governed by D1, D4, D13, D16–D19 (`oracle/docs/DECISIONS.md`) and `oracle/docs/SCENARIOS.md`.

The design is kept as one file per section in `docs/core/`. It was split on 2026-12-11, when the
single file had grown to 1.36 MB, past what the local model's edit tool accepts (1 MiB). Section
numbers did not change, so a reference such as "CORE.md §24.8" or "CORE.md section 37" means
section 24.8 in `docs/core/24-…` or `docs/core/37-…`.

A new design note is a new file in `docs/core/`, numbered after the last one
(`NN-short-name.md`, its heading `## NN. Title`), with a line added to the list below.

For current implementation locations, see the [PREME module guide](architecture/OWNERSHIP.md).

## Sections

1. [Architecture & Boundaries](core/01-architecture-and-boundaries.md)
2. [Data Model](core/02-data-model.md)
3. [Engine Contract & Continuations](core/03-engine-contract-and-continuations.md)
4. [Event Pipeline](core/04-event-pipeline.md)
5. [Turn Structure, Priority, Stack, Costs, Combat & SBAs](core/05-turn-structure-priority-stack-costs-combat-and-sbas.md)
6. [Characteristics Read Path](core/06-characteristics-read-path.md)
7. [Card Loader & Template Library](core/07-card-loader-and-template-library.md)
8. [Per-Viewer Projection](core/08-per-viewer-projection.md)
9. [Oracle Adapter](core/09-oracle-adapter.md)
10. [PIE Modules Ported & Changes](core/10-pie-modules-ported-and-changes.md)
11. [Batch 5 Design: Extended Triggers, Turn History, Tokens, Library Actions & ETB Counters](core/11-batch-5-design-extended-triggers-turn-history-tokens-library.md)
12. [Batch 6 Design: Equipment, Planeswalkers, Modes, Keywords & Conditional Statics](core/12-batch-6-design-equipment-planeswalkers-modes-keywords.md)
13. [Batch 7 Design: Layers 1–5 and 7b, Copies, Control, Replacement and Prevention, Delayed Triggers](core/13-batch-7-design-layers-1-5-and-7b-copies-control-replacement.md)
14. [Batch 8 Design: Costs, Alternative/Additional Costs, X, Flashback, Reflexive Triggers, Retargeting & Mass Effects](core/14-batch-8-design-costs-alternative-additional-costs-x.md)
15. [Batch 9 Design: Graveyard Abilities, Zone Permissions & Spell-Cast Triggers](core/15-batch-9-design-graveyard-abilities-zone-permissions.md)
16. [Batch 10: Long Tail Rules](core/16-batch-10-long-tail-rules.md)
17. [Batch 11: Long Tail Rules](core/17-batch-11-long-tail-rules.md)
18. [Batch 12: Long Tail Rules](core/18-batch-12-long-tail-rules.md)
19. [Batch 13: Long Tail Rules](core/19-batch-13-long-tail-rules.md)
20. [Batch 14: Long Tail Rules](core/20-batch-14-long-tail-rules.md)
21. [Quality-Gate Audit Hardening](core/21-quality-gate-audit-hardening.md)
22. [Batch A for Drivers: Game Start](core/22-batch-a-for-drivers-game-start.md)
23. [Batch B for Drivers: Legal Actions, Automatic Payment & Per-Viewer Events](core/23-batch-b-for-drivers-legal-actions-automatic-payment.md)
24. [Batch D for Drivers: Stack, Priority, Combat & Prompt Projections](core/24-batch-d-for-drivers-stack-priority-combat-and-prompt.md)
25. [Batch K: Oracle Runner & Adapter Past Foundations](core/25-batch-k-oracle-runner-and-adapter-past-foundations.md)
26. [Batch P: Mechanics Wave 1](core/26-batch-p-mechanics-wave-1.md)
27. [Batch Q: Mechanics Wave 2](core/27-batch-q-mechanics-wave-2.md)
28. [Batch R: Mechanics Wave 3 & Missing Rules](core/28-batch-r-mechanics-wave-3-and-missing-rules.md)
29. [Batch S: Mechanics Wave 4](core/29-batch-s-mechanics-wave-4.md)
30. [Batch T: Format Wave 1](core/30-batch-t-format-wave-1.md)
31. [Batch W: Helper Wave 1](core/31-batch-w-helper-wave-1.md)
32. [Payment Planner Policy-Optimality Fixes](core/32-payment-planner-policy-optimality-fixes.md)
33. [Batch X: Helper Wave 2](core/33-batch-x-helper-wave-2.md)
34. [Batch Y: Engine Fixes](core/34-batch-y-engine-fixes.md)
35. [Batch Z: Engine Fixes](core/35-batch-z-engine-fixes.md)
36. [Slice t01: `divide` on `trigger_targets`](core/36-slice-t01-divide-on-trigger-targets.md)
37. [Slice t03: Optional Actions on Named Objects Answered by `may`](core/37-slice-t03-optional-actions-on-named-objects-answered-by-may.md)
38. [Slice t04: `scry` and `surveil` as `{ each: [..] }`](core/38-slice-t04-scry-and-surveil-as-each.md)
39. [Slice t05: Graveyard Order](core/39-slice-t05-graveyard-order.md)
40. [Slice t06: `for` on Trigger Entries](core/40-slice-t06-for-on-trigger-entries.md)
41. [Slice t02: Deck Cases Past Foundations](core/41-slice-t02-deck-cases-past-foundations.md)
42. [Slice t07: Abilities an Object Grants to Itself](core/42-slice-t07-self-granted-abilities.md)
