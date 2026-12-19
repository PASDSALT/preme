# Vintage cycle 08 — Retrace

Starting from PREME f86ac5b and Oracle 028edf7, library 0.42.0 adds
**10 complete cards** on the November 27, 2026 Vintage snapshot. That
brings coverage to **13,159 of 32,454 (40.5%)** with 19,295 remaining.
This cycle took one Tier 3 change through casting and cost payment.

## Coverage and meaning

The forecast and dry run agreed. The independent reviewer compared all
17 printed instances with the compiled meaning, including the Oracle ID,
face, line, text, cost, types, source zone and keyword. The 17 new matches
were the only changes across 59,200 ability records. All 34,339 earlier
matches and all 13,149 previously compiling cards kept their fingerprints.

| Newly supported | Behavior observed after paying for Retrace |
| --- | --- |
| Flame Jab, Syphon Life | Damage and life loss, with the corresponding life gain for Syphon Life |
| Oona's Grace, Raven's Crime | Targeted draw or discard, separate from the land paid to cast the spell |
| Monstrify | A 2/2 creature becomes 6/6 |
| Cenn's Enlistment, Savage Conception | Two 1/1 Kithkin Soldiers or one 3/3 Beast |
| Call the Skybreaker, Spitting Image | Hybrid payment followed by a 5/5 flying Elemental or a Bear Cub copy |
| Throes of Chaos | Cascade skips a land and casts Memnite for free above the original spell |

Seven more cards now have Retrace but still need other text. They are
Decaying Time Loop, Embrace the Unknown, Formless Genesis, Glamerdye,
Reality Scramble, Waves of Aggression and Worm Harvest.

## How casting works

[CastPlans](../lib/preme/stack/cast_plans.ex) offers Retrace in the
caster's graveyard. The plan adds one land discard to the existing
payment process. This preserves timing, mana requirements, cost
modifiers, other additional costs and the normal destination when the
spell leaves the stack. The player can use the permission again when
the card is back in the graveyard, with a fresh object ID.

The [author tests](../test/preme/vintage_retrace_test.exs) cast each
new card, cancel at mana and discard selection, reject invalid payment,
check both cards' identities and resolve the printed effect. When
Oona's Grace costs the caster Dakmor Salvage, the land can replace
that very draw with Dredge. A separate [Snapcaster Mage test](../test/preme/vintage_graveyard_cast_test.exs)
starts both paths from the same prompt. Flashback leaves the land
in hand and exiles Flame Jab. Retrace spends the land and puts the
spell back into the graveyard. The temporary Flashback grant does
not follow the returning card.

All three [Oracle scenarios](../oracle/scenarios/templates/vintage-retrace.yaml)
failed on the original template library and passed with Retrace.
They exercise two graveyard casts after a hand cast, the Dredge
interaction, and paying again after Counterspell.

## Independent checks

The [review suite](../test/preme/vintage_retrace_review_test.exs) at
603cdd4 examines an instant and a sorcery in five zones, two steps,
four hand configurations and two mana pools. Of 160 positions, 18
allow a cast and 142 do not. Forty positions also check direct requests.
The model assumes no other mana sources. Longer histories cover taxes,
multitype lands, overlapping costs, hidden and public redirects, other
permissions, a departing player, countering and losing the last target.
Additional local probes checked a competing discard for Skirge Familiar,
departing targets and hands whose only valid payment requires saving a
creature land for the second cost.

### An event lost during cancellation

In a four-player probe, one effect sent discarded cards to exile and
a synthetic effect put them into the library without revealing them.
The latter cannot pay a cost that specifies a land (CR 701.9c).
When the Leyline of the Void owner conceded during the choice, the
remaining effect forced rollback. The state kept the concession but
clients received only the cancellation event. The hidden redirect is
a test fixture. We have no printed example of this interaction in the
supported pool.

[The fix](../lib/preme/event_pipeline.ex) keeps the events of a new
action that resumes a replacement choice, while rolling back the
uncommitted payment. [Two regressions](../test/preme/vintage_discard_rollback_test.exs)
check immediate cancellation and a later answer to a refreshed prompt.
The first failed before the fix. Both now deliver the concession
exactly once, with no cost or cast events on the cancelled path.

## Seeded games

All four repeated-card games finished with zero retries and invariant
findings. Replays checked the spell's graveyard ID against the move to
the stack and matched the selected land to the discard event. Eleven
Flame Jab, three Raven's Crime and one Syphon Life casts paid Retrace.
The [recurring suite](../test/preme/vintage_games_test.exs) keeps
both two-player seat assignments.

| Setup | Seed | Steps | Retrace casts |
| --- | ---: | ---: | ---: |
| Red in seat A against green | 17 | 288 | 3 |
| Red in seat B against green | 17 | 287 | 3 |
| Red, green, black | 312 | 695 | 2 |
| Red, black, green | 17 | 586 | 7 |

## Mutation review

The independent reviewer froze the fault ideas before reading the
implementation and committed 17 isolated edits at 421bd54. The first
12 author tests at 9e95057 detected eight by assertion. Seven survived.
The two remaining edits removed the discard prompt or discarded-card
event. Both caused a helper error as well as assertions elsewhere, so
neither counted as a detection in that run.

At 36b52fd the tests assert the prompt and zone shape before reading
them. The same 12 tests then detected ten edits by assertion with no
errors. The seven misses concerned foreign graveyards, exile, timing,
creature lands, color, a separate permission and a further printed cost.
The nine independent tests cover those cases. Scores exclude the two
rollback tests, the Snapcaster Mage interaction and the games.

To repeat the combined run from PREME with the default card store,
use the following commands. The recorded runs used a focused card store
and seed 17.

```sh
MIX_ENV=test mix compile
for plan in scripts/vintage_retrace*_review_faults.json; do
  python3 scripts/vintage_mutations.py "$(mktemp -d)" --plan "$plan" || exit 1
done
```

## Retrospective

Testing the ten new cards caught the common payment and resolution
mistakes. The permission matrix found legal-action errors that all ten
successful casts missed. The synthetic departure probe exposed a
different failure even though the resulting board looked right.
The [testing standard](testing-vintage.md) now checks both the restored
state and the events clients receive across cancellation.

## Release checks

- PREME 36b52fd pins Oracle 8a33bd2. The initial implementation took
  about seven minutes. The extra probes and rollback fix brought the
  elapsed time through the engine changes to about eleven minutes.
- All four saved action logs replayed on the release build with matching
  outcomes, source objects and land payments across 1,856 steps.
- Template validation and the D5 scenario gate passed with the two
  existing exceptions. All 517 Foundations cards compile. The manifest,
  coverage baseline, formatting and strict Credo checks passed on the
  final changes, including 22 Elixir files.
- The recurring corpus passed 717 checks including five properties.
  PREME passed all 2,688 checks including nine properties at seed 17
  with six parallel cases. The corpus is a subset of that total.
- Oracle passed 27,656 checks with no failures or blocks. Its 160
  pending entries matched cycle 07 exactly. The release run reproduced
  the first run's output after the rollback fix.
- On the final build, the corrected author tests detected 10/17 edits.
  Together with independent review they detected 17/17 by completed
  assertion, with no errors, timeouts or survivors.

## Next cycle

Pair **Fading N** (ten potential completions among seventeen cards)
with **Vanishing N** (five among eighteen) if the counter and trigger
paths can be shared. Blastoderm and Calciderm provide a direct
comparison. Fading sacrifices the permanent on an upkeep when it
cannot remove a fade counter. Vanishing triggers sacrifice when the
last time counter is removed, including outside upkeep. Test both
with counters doubled or prevented on entry, an extra removal before
upkeep and responses to each trigger. If this requires a new event
subsystem, split the batches. Jump-start remains a smaller follow-up
to Retrace with nine potential completions among twelve cards.
