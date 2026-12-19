# Vintage cycle 09 — Fading and Vanishing

Template library 0.43.0 adds **15 complete cards**, bringing the November
27, 2026 Vintage snapshot to **13,174 of 32,454 (40.6%)**. Another 19,280
remain. Both batches were Tier 2 changes using the existing counter,
replacement and trigger mechanisms.

## Meaning and scope

Starting from PREME dff2e2b and Oracle 8a33bd2, the forecast and dry run
agreed on 35 new lines. Across 59,200 ability records all 34,356 earlier
matches retained their fingerprints. So did the 13,159 complete cards.
Independent review checked each new line against the printed number, card,
face, type, cost, source zone, compiled keyword and synthesized abilities.

| Keyword | New complete cards by printed value |
| --- | --- |
| Fading 2 | Rejuvenation Chamber, Skyshroud Behemoth, Skyshroud Ridgeback |
| Fading 3 | Blastoderm, Cloudskate, Phyrexian Prowler, Woodripper |
| Fading 4 | Defender en-Vec, Jolting Merfolk |
| Fading 5 | Ancient Hydra |
| Vanishing 1 | Lavacore Elemental, Soultether Golem |
| Vanishing 2 | Waning Wurm |
| Vanishing 3 | Deep Forest Hermit |
| Vanishing 4 | Calciderm |

Seven more Fading cards and thirteen more Vanishing cards still need
other text. In particular, Parallax Nexus, Parallax Tide and Parallax Wave
retain linked-exile warnings. Unnumbered Vanishing (CR 702.63b) on Tidewalker
and Out of Time remains outside these patterns. Both cards have other
blockers. The coverage count measures compilation. The behavioral witnesses
below apply to the new keywords and the interactions they exercise.

## The difference at zero

Both keywords put counters on the entering permanent as a replacement.
An upkeep trigger watches its controller's turn. The two rules part ways
when that trigger would remove the last counter.

| Situation | Fading (CR 702.32a) | Vanishing (CR 702.63a) |
| --- | --- | --- |
| Already empty at upkeep | Trigger and sacrifice if still empty at resolution | No upkeep trigger |
| Remove the last counter | Survive that upkeep | Queue a separate sacrifice trigger |
| Remove the last counter outside upkeep | Wait for upkeep | Trigger immediately |
| Add one in response to a pending sacrifice | An empty source can now remove it at upkeep resolution | The last-counter event already happened, so the sacrifice still resolves |

Vanishing tests the upkeep condition at triggering and resolution. Its
separate sacrifice ability uses the last-time-counter event shared with
Suspend and filters by source. Countering either trigger with Stifle
leaves the other rule intact.

## Behavioral checks

The [18 author tests](../test/preme/vintage_expiry_test.exs) cast and pay
for each new card and check its entry counters and player projection.
Skyshroud Behemoth enters tapped. Deep Forest Hermit has counters before
its trigger makes four 2/2 Squirrels. Phyrexian Prowler spends a fade counter
while upkeep is pending. Starting with one or two distinguishes sacrifice
from surviving at zero. Dust of Moments removes the last time counters
from opposing creatures in a single resolution. The nonactive player's
sacrifice resolves first.

All five [Oracle scenarios](../oracle/scenarios/templates/vintage-expiry.yaml)
failed against the previous library and passed with the new one. They cover
doubled entry, both sides of the Fading boundary, a separate Vanishing
trigger and multiple removals outside upkeep.

The independent [review tests](../test/preme/vintage_expiry_review_test.exs)
were frozen at 916a149 with final assertion guards and fault plans in
68f44c7. They include the following bounded checks.

- All eleven printed keyword and number pairs enter normally, under
  Doubling Season or under opposing Vorinclex. These 33 cases include
  Fading 7 and Vanishing 12 on synthetic creatures, since no new complete
  card reaches either number.
- Sixteen upkeep cases vary the keyword, controller and starting count
  from zero through three. Each permanent also has two unrelated counters.
  Twelve external removal cases vary the starting amount and quantity
  removed with a second source still present.
- Further traces change control and abilities, counter each stage,
  add counters in response, blink a source, combine duplicate instances
  and interrupt ordering with a concession. Separate exploratory probes
  covered copying, competing entry replacements, Suspend and player
  departures during simultaneous sacrifices.

## Games and replay

All 14 repeated-card stress games finished with no invariant findings
or prompt retries. Replaying 7,605 steps reproduced every winner and
recorded 23 Fading and 56 Vanishing sacrifices.

| Decks | Seeds and order | Fading | Vanishing |
| --- | --- | ---: | ---: |
| Red and green | 17, 39, 101, 312 in both seats | 0 | 12 |
| Red and black | 17 and 312 in both seats | 15 | 30 |
| Red, black, green | 17 | 8 | 8 |
| Red, green, black | 312 | 0 | 6 |

Green used 24 Forests and 36 Bear Cubs. All eight red versus green
games ended without a Fading sacrifice. Changing the opposing deck
improved the evidence more than changing the seed. The recurring
[games](../test/preme/vintage_games_test.exs) use red versus black at
seed 17 with seats swapped. They check empty counters and the controller's
upkeep at sacrifice and require Phyrexian Prowler, Lavacore Elemental and
Waning Wurm in each replay. Together they produced eight Fading and
nineteen Vanishing sacrifices.

## Mutation review

The original focused tests detected **13 of 20** independent edits by
assertion. Seven passed. The three plans cover
[entry](../scripts/vintage_expiry_entry_review_faults.json),
[keyword abilities](../scripts/vintage_expiry_keyword_review_faults.json)
and [last-counter events](../scripts/vintage_expiry_last_review_faults.json).
Each edit is scored once across the pair. Oracle scenarios and games are
outside the focused mutation score.

| Original survivors | Distinguishing check |
| --- | --- |
| Ignore doubling, overwrite duplicate instances | Compare replaced counts and stack both instances |
| Cap Fading at 5 or Vanishing at 4 | Include the highest values on partially supported cards |
| Run during every upkeep | Put the source on the nonactive player's side |
| Check zero again at sacrifice | Add a time counter after the last one is removed |
| Force the new controller to sacrifice | Change control after the trigger is stacked |

Adding the 12 review tests raised detection to **20 of 20**. All six
baseline runs and all 40 mutated runs completed with no errors or
timeouts. For a fresh build use the following commands.

```sh
MIX_ENV=test mix compile
for plan in scripts/vintage_expiry_*_review_faults.json
do
  python3 scripts/vintage_mutations.py "$(mktemp -d)" --plan "$plan" || exit 1
done
```

## Retrospective

Casting every complete card exercised neither of the two highest printed
values. The [testing standard](testing-vintage.md) now includes values
from partial cards in the bounded model and distinguishes an empty source
from a transition to zero. It also asks for a matchup change when seeded
games repeatedly miss a mechanic.

No engine defect surfaced within these bounds. Fading currently checks for
an available counter before issuing removal. If a future effect prevents
removing a fade counter that is still present, revisit the resolution check
and add a failed-removal witness.

## Release checks

- PREME 4ab92e0 pins Oracle b078e96. Engineering through the engine and
  replay test commit took about nine minutes. Review and the longer checks
  overlapped that work.
- Template validation and D5 passed with the two existing exceptions.
  All 517 Foundations cards compile. Manifest, coverage, formatting and
  strict Credo checks passed, including 16 changed Elixir files.
- Oracle passed 27,661 checks with no failures or blocks. Its 160 pending
  entries match cycle 08 exactly.
- The recurring corpus passed 749 checks including five properties in
  227.5 seconds on the shared machine.
- The full PREME run passed 2,720 checks including nine properties in
  271.3 seconds at seed 17 with six parallel cases. That total includes
  the recurring corpus.

## Next cycle

Start with **Graft N** (10 potential completions among 13 affected cards).
It shares the entry-counter path and adds an optional move to another
creature. CR 122.5 requires both ends of the move to be possible. Test
a recipient leaving before resolution and a source spending its last
counter in response. Treat the move as the cycle's sole subsystem change
if it needs new engine machinery. Otherwise consider pairing it with
**Riot** (9 potential completions among 13 cards) for entry choices and
an interaction with Modular on Arcbound Slasher.

Cycle 10 is also the five-cycle review. Repeat the [cycle 05 sample
and fixed workload](vintage-cycle-05.md) on the latest five cycles.
Include mixed multiplayer games, post-merge defects, test duration and
maintenance costs.
