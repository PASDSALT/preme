# Vintage cycle 11 — Riot and four-player profiling

Starting at PREME 86a0a32 and Oracle 9f95b0e, library 0.45.0 adds
**10 complete cards**. That brings the November 27, 2026 Vintage pool
to **13,194 of 32,454 (40.7%)**, with 19,260 remaining. This cycle
covered one entry replacement with permanent effects and a performance
investigation requested by the [cycle 10 review](vintage-cycle-10.md).

## What happened to the four-player slowdown?

The earlier 13.5–13.7% elapsed-time increase from cycle 05 to 10 did
not repeat. The four-player seed 312 workload ran with four BEAM
schedulers on each intermediate release. The six releases differed
by less than 0.02% in runner process reductions, a measure of BEAM work.
The timings do not isolate a regression to a specific change.

| Revision | Elapsed ms | Process reductions |
| --- | ---: | ---: |
| 05 | 40,675 | 2,258,260,858 |
| 06 | 36,136 | 2,258,660,659 |
| 07 | 34,647 | 2,258,391,296 |
| 08 | 35,915 | 2,258,421,712 |
| 09 | 36,104 | 2,258,631,987 |
| 10 | 36,799 | 2,258,412,766 |
| 11 after the event filter change | 30,751 | 1,806,838,602 |

Each row is one run, in order 10, 05, 08, 07, 06, 09 and 11.
Store loading was outside the measurement. Every run finished after
1,320 identical actions and 30 turns with D winning, zero retries and
zero findings. The action SHA-256 was
`8FBF828A4190365799DC1F5DAEE694E023FF406269117E6633917CCECEA32610`.

A second process sampled the runner's stack every five milliseconds
to a depth of 22 frames. On cycle 10, 3,259 of 6,068 samples included
`Layers.evaluate_snapshot/1`. Building the event context appeared in
2,037 samples. These counts overlap. On a nonempty transition, the
runner filtered events for four players and the invariant checker
filtered them for all four and a spectator. Each viewer rebuilt the
same two characteristic snapshots.

[The change](../lib/preme/projection/events.ex) prepares the two
snapshots and shared transition metadata once per caller, reducing
18 snapshot builds to four. Each viewer still gets fresh projections,
visibility and disclosure history. A [draw regression](../test/preme/vintage_event_filter_test.exs)
alternates viewers and repeats the owner and spectator. Replaying the
entire game before and after the change also produced identical hashes
of the five filtered event streams across all steps.

This run used **20.0% fewer reductions** and took 16.4% less time.
The single-run timing is descriptive. The [benchmark](../scripts/vintage_bench.exs)
now reports runner process reductions alongside elapsed time for all
workloads. Use the same script on both revisions.

A repeat with the final build, the same snapshot and the new benchmark
script on both revisions yielded the following counts. Every action
hash, winner, step count and turn count matched cycle 10. Other suites
were active, so elapsed times from this repeat are omitted.

| Workload | Cycle 10 reductions | Cycle 11 reductions | Change |
| --- | ---: | ---: | ---: |
| Median of three duels after warm-up | 463,025,352 | 410,389,173 | −11.4% |
| Three players | 1,524,879,047 | 1,275,978,093 | −16.3% |
| Four players | 2,260,650,646 | 1,795,058,293 | −20.6% |

## Coverage and behavior

The candidate report predicted nine completions on 13 cards. The dry
run found the 13 printed Riot lines and **three grants** on 15 distinct
cards. All 34,404 earlier ability matches across 59,200 records retained
their fingerprints. All 13,184 earlier complete cards kept theirs.
Independent review checked the proposed and delivered matches against
the raw faces, costs, types, printed stats, quantities and grant filters.

| How Riot applies | Newly compiling cards |
| --- | --- |
| Printed | Arcbound Slasher, Burning-Tree Vandal, Clamor Shaman, Frenzied Arynx, Ghor-Clan Wrecker, Gruul Beastmaster, Rampaging Rendhorn, Wrecking Beast, Zhur-Taa Goblin |
| Granted to nontoken creatures you control | Rhythm of the Wild |

Gruul Spellbreaker, Ravager Wurm, Skarrgan Hellkite, Spider-Punk and
Uncivil Unrest remain partial. Spider-Punk matches both printed Riot
and the grant to other Spiders. The review tested the grant lines of
both partial grantors in isolation. Additional Counterspell probes
confirmed that Rhythm protects its controller's creature spells.

Under CR 702.136 and 614.12 the prospective controller decides once
per instance as the permanent enters. Taking the counter adds one to
any existing placement. If another effect rounds that addition down to
zero, the decision still stands. Declining gives the new object haste
even if Modular supplied four counters. The haste persists through a
change of control or loss of the grantor. A token copy makes its own
decision. A prohibition against placing counters would make that option
unavailable. Revisit this when adding such effects to the engine.

The four [Oracle scenarios](../oracle/scenarios/templates/vintage-riot.yaml)
failed on the prior library and passed on the new one. They distinguish
both choices, Modular counters and a subsequent Graft transfer.
[Author tests](../test/preme/vintage_riot_test.exs) paid for every
new spell, compared both outcomes for each creature, checked same-turn
attack eligibility and tried all four answer pairs on a Zhur-Taa Goblin
under Rhythm.

## Independent review and retrospective

The reviewer froze 13 [checks](../test/preme/vintage_riot_review_test.exs)
at 5505a09 and added four for the newly discovered grants at bbf786d.
They cover repeated instances, replacement ordering, token copies,
temporary ability loss, recasting and multiplayer departures. Additional
probes included Clone and independently choosing for each token under
Doubling Season or Anointed Procession.

A shared Unleash bug surfaced while reviewing borrowed entrants. Rise
of the Dark Realms returned two Rakdos Cacklers with different owners.
If the current entrant's owner left, the prospective controller still
got a choice for a missing card. Two of four [regressions](../test/preme/vintage_unleash_departure_test.exs)
failed on 86a0a32. All four pass after refreshing the pending plan when
the prompted object leaves. A bystander departure preserves the live
choice. These checks are outside the mutation score.

The 10 author tests at 9906a11 detected **7 of 16** independent edits
from 16b7810 by completed assertion. The nine survivors explain why
testing both branches on every newly compiling card was insufficient.

| Missed behavior | Independent probe |
| --- | --- |
| Wrong chooser, invalid answer accepted, entrant or haste hidden | Borrow a card, submit nonbooleans, inspect player views |
| Haste on Unleash, haste ends at cleanup, token lacks haste | Mix keywords, remove abilities temporarily, copy after either choice |
| Placement ordering skipped, departed entrant still prompted | Combine Graft and Doubling Season, remove the current entrant's owner |

The 27 combined tests detected **16 of 16**. All six clean baselines
and 32 edited runs finished. Each detection had an assertion witness.
The runs used seed 17 with a focused card store. To repeat the expanded
checks with the full store, run these commands from PREME.

```sh
MIX_ENV=test mix compile
for plan in scripts/vintage_riot_*_review_faults.json
do
  python3 scripts/vintage_mutations.py "$(mktemp -d)" --plan "$plan" || exit 1
done
```

## Seeded games

The heuristic chose the counter at every Riot prompt. Replay branched
from each of those same 27 decisions to check haste too. Both outcomes
checked counters, including Modular, and effective haste on the new
battlefield object. All four games finished without invariant findings.

| Seats in order | Seed | Steps | Riot decisions | Winner |
| --- | ---: | ---: | ---: | --- |
| Red, green | 17 | 274 | 7 | B |
| Green, red | 17 | 249 | 4 | A |
| Red, green, Graft | 17 | 637 | 6 | B |
| Green, Graft, red | 312 | 968 | 10 | A |

The two [recurring duels](../test/preme/vintage_games_test.exs) require
both seats to reach Riot and zero prompt retries. The third deck used
the recurring Graft list from cycle 10. At seed 312 the bot tried one
blocker against menace. The engine rejected it and the bot retried
successfully. Repeating that game with the rejected prompt logged gave
the same action hash. The bot's blocker selection remains a follow-up.

## Release checks and next cycle

- PREME 9906a11 pins Oracle c51ef90. About 17 minutes elapsed through
  the engine commit including profiling and independent review.
- Template checks and D5 passed with the same two exceptions. All 517
  Foundations cards compile. Both baseline checks and formatting passed.
  Strict Credo reported 24 issues across 24 changed Elixir files. All
  24 matched the previous release by rule, message and function in the
  playtest runner and invariant checker.
- The recurring run passed 812 checks including five properties.
  The initial full run caught a stale assertion using the forecast of
  nine completions. The corrected test checks all 13,194 fingerprints.
  The full rerun at seed 17 with six parallel cases passed all 2,783
  checks including nine properties and the recurring suite.
- Oracle passed 27,669 checks with zero failures or blocks. All 160
  pending entries match cycle 10.

**Jump-start** is the next recommended batch. The regenerated list
predicts nine completions among twelve printed occurrences. It reuses
the discard and rollback paths exercised by Retrace. Compare casting
the same card from hand and graveyard, and require exile on every exit
from the stack after a Jump-start cast. Include a countered spell,
return to hand, a copied spell and a cancelled payment. Check the full
dry run for additional grants before freezing the list.
