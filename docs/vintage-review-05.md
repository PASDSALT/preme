# Vintage review 05 · cycles 31–35

On the November 27 card snapshot, the library moved from 0.64.0 to
0.69.0 and from 13,492 to **13,623 of 32,454** Vintage cards (41.98%).
All 517 Foundations cards remain supported. The five changes completed
131 cards and matched 151 additional lines. Each new card has a public
action witness for the changed behavior. Other text on those cards
can still have defects.

**Review found two real defects after the first review and the wider
card tests.** Both were fixed before integration. The revised tests
caught every deliberately targeted reviewer edit but made no gain on
two independently transferred faults. Continue independent review and
test the contracts shared by multiple cards.

## First candidates

Each row links to the scope and preregistration. All five are Tier 2.
The engine counts include nine properties, with seed 17. The full checks
include the reviewed coverage counts. Cycle 33's full run followed a
fixture repair. Oracle counts are passes, with zero failed or blocked and
the same 160 pending IDs and reasons throughout.

| Cycle | First code | Oracle | Cards | Lines | Focused | Full engine | Oracle passes | Independent faults before → after |
| --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| [31](vintage-cycle-31.md) | 47007ff | 95fa239 | 49 | 58 | 10/10 | 3,459 | 18,680 | 1/3 → 3/3 |
| [32](vintage-cycle-32.md) | 979bd9d | 8ca2346 | 18 | 21 | 6/6 | 3,465 | 18,681 | 0/2 → 2/2 |
| [33](vintage-cycle-33.md) | a6ca9b8 | 5630362 | 30 | 31 | 8/9 | 3,474 | 18,683 | 1/2 → 2/2 isolated |
| [34](vintage-cycle-34.md) | 906559d | 2e19f9c | 12 | 17 | 11/11 | 3,485 | 18,685 | 1/2 → 2/2 |
| [35](vintage-cycle-35.md) | 1806f9d | 3fdf516 | 22 | 24 | 15/15 | 3,500 | 18,687 | 0/2 → 2/2 |

Two coverage exports and two manifests agreed per cycle. Comparison
over 91,654 card and line records preserved the previous keys, matches
and compiled fingerprints. The final export after both repairs also
matched the cycle 35 export byte for byte.

## What did the tests detect?

From [the register](vintage-detection.json) with `mix preme.detection`
at cycle 35, counting distinct observed causes under the [protocol](vintage-detection.md).

| Window | Batches | Known causes | Suite first | Frozen catches with known result | Unknown | Range |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Closed 26–30 | 5 | 2 | 0/2 | 0/1 | 1 | 0/2 to 1/2 |
| Provisional 31–35 | 5 | 2 | 0/2 | 0/1 | 1 | 0/2 to 1/2 |

The closed causes concern bot decisions. The remaining uncertainty
is the [cycle 26 replay](vintage-review-04.md#first-candidate-replay).
The newer causes affect validation and multiplayer rules. These are
small samples selected by discovery. We cannot estimate how many
undiscovered defects remain or infer overall recall.

### Retrospective findings

A fresh source audit identified both issues. The two new assertions
failed together on 2e6d308 and passed after af7f0f9. Run
`mix test test/preme/vintage_retrospective_test.exs --seed 17`.

* **33, trigger references.** The new received-damage event supplies
  an object and amount. Its validator also accepted a triggering
  player, which the runtime could not resolve. The negative assertion
  returned `:ok` before the fix. Now it returns an invalid-context error.
  No currently compiled card was shown to depend on this invalid use.
  The original Hornet Nest fixture failed before checking the amount.
  It is excluded as a setup mistake. The ordinary full run used Saber
  Ants after 7250246, so the original suite result stays unknown.
* **35, owner concession.** In three seats A took B's Bear Cub with
  Act of Treason. B conceded. The Cub disappeared, then A cast
  Greenwheel Liberator. It entered without its two counters. Cycle 35
  added a departure set but the direct removal event bypassed recording.
  The completed event now supplies the previous controller through its
  snapshot. The original green suite missed this. Three extra checks
  varied retaining a Lotus Petal sacrifice on cancellation and preserving
  an earlier departure. These passed.

### Targeted edits

The first reviewers froze predictions in c3683d8, 095db90 and 29e5449.
The corresponding test commits on this branch are 9ae57e8, 4e78aea,
1c6c94e, 446426f and bb65774. Six cases for cycle 31 and four per later
cycle gave 22 predictions. No behavioral prediction needed changing.
The budget was ten active minutes for 31 and six per subsequent cycle.
The cycle 31 mutation runs took about 47 and 26 seconds, 32 took
49 and 14 seconds, and 33 took 29 and 24 seconds. The final reviewer
reported about 3.5 and 1.5 minutes for 34 and 35 plus shared planning.
These include different amounts of setup and build time.

Author edits scored 12/12 across the four clean baselines. The broken
cycle 33 fixture blocked its original mutation baseline. After repair
its author edits scored 3/3. For the independent comparison, omitting
just that fixture allowed eight ordinary and twelve combined cases
in cycle 33. Overall **3/11 → 11/11** becomes **2/10 → 10/10** after
removing the shared Saga prediction. The two one-kind proliferation
edits exercised different recipient classes. The tests and edits came
from the same reviewers, so this measures selected cases and cannot
separate the value of independence from additional test volume.

### Held-out transfers

An independent author [froze two policy transfers](vintage-heldout-35.md)
before inspecting this batch. Both private witnesses distinguished
the isolated edits at seed 17. No transfer was blocked. The scored
selections excluded private witnesses and original regressions. The
comparison used the engine at 2e6d308, identical filtered card inputs,
the five repaired focused files and the existing Island, partial undo,
cost assignment and payment constraints files. The expansion included
the review, second pass and card matrices. This is a targeted comparison.
The complete repository suite was not scored against these edits.

| Transfer | Original 164 | Expanded 325 |
| --- | --- | --- |
| Ignore each attacker's eligible defenders | 3 failures | Same 3 failures |
| Drop the minimum total power from the crew prompt | 0 failures | 0 failures |

Both clean selections passed. One expanded crew run collided with a
rebuild. The rerun used the isolated cycle 35 build of the same engine
source. Both selections caught **1/2**. The existing Island tests
already exercised the first response. For crew, the added regression
submits the projected heuristic answer with either one 3/3 or two 2/2
creatures. After scoring, the crew edit caused `:invalid_cost_objects`
for the pair. The clean seven-case retrospective file passed.
That later catch does not change either score.

## Second pass and gameplay

Order new names by SHA-256 of UTF-8 `17:<name>` and take three per
earlier cycle. The 12 draws plus Lingering Phantom covered 21 abilities.
Their definitions and source zones stayed identical across later
releases. The cumulative sample counts were 3, 6, 9, 13 and 13.

Three fresh reviewers froze cases at c1c5f35, 6c718b0 and 829a1fe.
The integrated tests are cb9f83d, 5294b72 and 626a0dc. Six cases for
31–32 (seed 431334, 250 seconds), three for 33 (3809, 172 seconds) and
four for 34 (914573, 263 seconds including setup) passed. The last group
needed the shared store and an explicit black mana payment. The sample
found zero additional causes across four batches in about 0.19 reviewer
hours. The later source audit above was separate.

`mix run scripts/vintage_combat_games.exs --history` uses seeds 17 and
312 for 20 swapped duels and four multiplayer games. The first schedule
with Bear Cub in the revolt deck took 12,908 steps and showed no positive
revolt. Replacing that slot with Lotus Petal produced 12,763 steps,
four counter entries and two draw triggers. The retained run also saw
16 proliferation answers, 17 Lurking Deadeye triggers, 15 dinosaur
triggers and six Paladin triggers. All 24 finished with zero retries
and no invariant findings. Replay matched byte for byte. The earlier
combat schedule retained all 24 results including steps and retries.
Runs used local subsets of the reference snapshot.

## Release checks and next work

* Engine passed 3,668 checks in 254 files, including nine properties.
  Offline passed 381 with one exclusion. The recurring corpus passed
  1,658. A cleanup moved a condition literal into its own decoder
  clause. The manifest test caught the new shape. Two regenerated
  manifests agreed and the full suite passed with a372eea.
* Oracle validated 3,844 files and passed its 19 offline and 73
  snapshot tests. The final README-only pin e5c82a5 retained identical
  expanded inputs. PREME passed 18,687 checks with 160 pending.
* Formatting, template checks, the manifest and 600 edits across
  124 mutation plans passed validation. Strict Credo retained the five
  existing complexity and nesting findings in the heuristic.
* The 19-card benchmark matched outcomes, turns, steps and action
  digests against f9da970 in both orders. Median duel time in ms
  went 1,263 → 1,204 and 1,356 → 1,252. Three seats went 5,490 →
  4,997 and 5,418 → 4,983. Four seats went 8,100 → 7,249 and 8,427 →
  7,460. Runner reductions changed by less than 0.1% in these summaries.
  Other jobs were active, so elapsed times cannot establish a speedup.
* The structural scan estimates 22 completions for Ring temptation
  and 15 for cast-or-copy triggers. Investigate actual event coverage
  before choosing the next batch. The estimates omit implementation cost.
