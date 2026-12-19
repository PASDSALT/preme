# Vintage cycle 07 — Dredge

PREME 14daf8d and Oracle f3aff24 started at 13,138 cards. Template
library 0.41.0 adds **11 complete cards**, reaching **13,149 of 32,454**
(40.5%) on the November 27, 2026 Vintage snapshot. Another 19,305
remain. This cycle covered one Tier 3 change, replacing a draw.

## Coverage and meaning

The forecast and the dry run agreed. The independent reviewer checked
the Oracle IDs, faces, lines, reminder text, quantities and compiled
meaning for all 14 occurrences. Across 59,200 ability records only these
14 changed. All 34,325 earlier matches and all 13,138 previously compiling
cards retained their fingerprints.

| Dredge | Newly compiling | Still missing other text |
| ---: | --- | --- |
| 1 | Grave-Shell Scarab, Shenanigans | — |
| 2 | Dakmor Salvage, Moldervine Cloak | Golgari Brownscale, Necroplasm, Nightmare Void |
| 3 | Darkblast, Greater Mossdog, Life from the Loam, Shambling Shell | — |
| 4 | Golgari Thug | — |
| 5 | Stinkweed Imp | — |
| 6 | Golgari Grave-Troll | — |

Brownscale needs the trigger for returning from the graveyard to hand.
Necroplasm needs the end-step destruction effect keyed to its counters.
Nightmare Void needs the targeted hand reveal and discard choice.

## Draw behavior

The [replacement](../lib/preme/event_pipeline/dredge.ex) looks for
eligible cards when the draw step or a resolving instruction submits
an individual draw. The player can draw normally or select a graveyard
object. The engine runs the ordinary mill through replacement effects and
graveyard ordering before returning the chosen card. It checks eligibility
again on the next draw. Returning a card this way neither increments draw
history nor produces a draw trigger.

The [author tests](../test/preme/vintage_dredge_test.exs) exercise all
11 newly supported cards. Grave-Shell Scarab goes to the graveyard to pay
for its own ability, then replaces the resulting draw from there. The
tests distinguish the original card from its successive object IDs and
check what the chooser, opponent and spectator can see.

All three [Oracle scenarios](../oracle/scenarios/templates/vintage-dredge.yaml)
failed against the old library. Under the new library, two initially
failed because the public data validator rejected the choice tuple.
It now accepts that shape in option lists. Divination can dredge a
freshly milled copy on its second draw, decline before accepting, or
draw both cards when the library is too small.

## Bounded verification

The [independent model](../test/preme/vintage_dredge_review_test.exs)
checks 30 outcomes across all six printed numbers, N−1, N and N+1
library cards and both branches when eligible. It checks top-card
identities, the owner's ordering, empty-library loss, event delivery,
draw triggers, spell continuation and interrupted four-player draws.
The review initially required a particular hand order. CR 402.3 allows
the hand to be rearranged, so the test now compares membership and
checks chronology in the events.

A separate local cross-check used the same six numbers, three sizes,
zero to two same-named sources and both a turn draw and a one-card
spell. All 108 boards and 180 legal paths agreed with the expected
hand, remaining library, graveyard and draw result. This bound excludes
arbitrary board states and other draw-replacement families.

## Multiplayer regression

An extra probe found a deadlock outside the fault plans. When one
player had Rest in Peace and another had Leyline of the Void, their
opponent could be choosing a replacement for a milled card. If both
owners conceded, every offered answer became invalid. Ordinary mill
reproduced this on 14daf8d.

The shared event pipeline now recalculates pending replacement choices
when another player leaves. The [regression](../test/preme/vintage_mill_replacement_test.exs)
starts with three effects, drops to two, rejects the stale prompt ID,
then automatically applies the single survivor. It repeats before and
after planning the first card. Both cases failed before the fix. The
extra two-source probes passed for ordinary mill and Dredge. The ordinary
mill fixture also exiles the resolving sorcery, so the probe counts that
card separately from the two it milled.

## Games and replay

Four repeated-card games finished without prompt retries or invariant
findings. The [two recurring games](../test/preme/vintage_games_test.exs)
put Darkblast, Stinkweed Imp and Golgari Thug in each seat against
creatures. Replays compare the number of returns and mills against
the decisions in the action log.

| Seats | Seed | Steps | Returns | Cards milled |
| --- | ---: | ---: | ---: | ---: |
| Dredge in A | 17 | 352 | 6 | 18 |
| Dredge in B | 17 | 471 | 8 | 24 |
| Three players | 17 | 1,625 | 17 | 53 |
| Three players | 312 | 649 | 0 | 0 |

The last game supplies no Dredge witness. A completed game alone would
have missed that distinction.

## Review and mutation scoring

The independent reviewer froze the cases at 33cbcdb and committed the
hand-order correction and isolated edits at 7357626. The author suite
at 29ab0db detected 12 of 17. The five misses were skipping mill
replacements, limiting Dredge to once per instruction, dropping later
instructions and stopping after a concession during either the initial
choice or graveyard ordering.

With the seven review tests, all 17 edits produced completed assertion
witnesses. No timeouts or crashes counted as detections. The separate
multiplayer regression and games are outside the score. The runs used
seed 17 and a focused card store. To repeat the expanded runs from
PREME with the default store, use the following commands.

```sh
MIX_ENV=test mix compile
for plan in scripts/vintage_dredge*_review_faults.json; do
  python3 scripts/vintage_mutations.py "$(mktemp -d)" --plan "$plan" || exit 1
done
```

## Retrospective

The card-by-card tests caught the wrong amounts, objects and
destinations. Review added the histories where the next event depends
on the previous decision. Even after those tests caught every seeded
fault, the extra multiplayer probe still exposed a real bug. Keep both
forms of review. [The testing standard](testing-vintage.md) now asks
for departures by the controller or owner of a competing effect as
well as the chooser. Test the shared operation by itself, too.

## Release checks

- PREME 29ab0db pins Oracle 028edf7. The implementation and replay
  tests took about 13 minutes through the engine commit. The full runs
  overlapped, so their elapsed times include competing work.
- All 691 checks in the recurring corpus passed, including five
  properties. The full PREME suite passed 2,662 checks, including nine
  properties, at seed 17 with six parallel cases.
- The template checks and scenario gate passed with the existing two
  exceptions. All 517 Foundations cards still compile. The compiler
  manifest and pool baseline checks passed. Formatting and strict Credo
  passed across the 20 changed Elixir files.
- The release replay reproduced all four outcomes over 3,097 steps.
  All 31 selected object IDs returned in order, and the 95 cards milled
  matched the total of the choices. Rerunning the original mutation
  suite on the final build reproduced all five misses.
- Oracle passed 27,653 checks with zero failures or blocks. The 160
  pending cases matched cycle 06 exactly. The rerun after fixing the
  departure bug produced identical output.

## Next cycle

Several families tie at ten potential completions. Prioritize **Retrace**
(ten of seventeen). It combines graveyard casting with discarding a land
as an additional cost. Oona's Grace can exercise Dredge on the resulting
draw, and Dakmor Salvage can be both the land discarded and the card
returned. Check that the costs are paid only on a successful cast, a
cancelled announcement restores the land and a countered spell can be
cast again if it returns to the graveyard. Treat this as a separate
casting and payment review. Fading N also projects ten of seventeen.
