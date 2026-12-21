# Vintage cycles 26–30 retrospective

The five cycles added **56 complete cards** and **80 matched abilities**.
Coverage on the November 27 snapshot rose from 13,436 to **13,492 of
32,454** (41.57%). The previous five cycles added 102 cards. Two
consecutive exports per cycle and the integrated export retained 91,654
keys. No earlier match disappeared or changed its fingerprint.

The strongest finding came from replaying **what the bot chose**.
The engine correctly rejected illegal declarations. Both the original
tests and the independent rules probes could pass while the playtest
driver still made those choices. We confirmed two new policy defects
and one older omission. No new engine rules defect surfaced in this
window. That leaves routine detection of real rules defects unmeasured.

## Evidence by cycle

| Cycle | First PREME / Oracle | New lines / cards | Focused passes | First full run at seed 17 | Oracle passed | Reviewer edits before → after |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| [26](vintage-cycle-26.md) | 366ddc1 / 0dc0ec9 | 18 / 8 | 9 | 3,342/3,346 | 18,669 | 1/2 → 2/2 |
| [27](vintage-cycle-27.md) | 95519f8 / fb19349 | 15 / 9 | 9 | 3,353/3,355 | 18,672 | 2/2 → 2/2 |
| [28](vintage-cycle-28.md) | 281a054 / f497e25 | 11 / 5 | 6 | 3,361/3,361 | 18,673 | 1/2 → 2/2 |
| [29](vintage-cycle-29.md) | 84eac61 / 6bb6b01 | 13 / 11 | 25 | 3,386/3,386 | 18,675 | 3/3 → 3/3 |
| [30](vintage-cycle-30.md) | 3d9c3cd / 33e7998 | 23 / 23 | 25 | 3,411/3,411 | 18,678 | 2/3 → 3/3 |

The register preserves each first candidate. Full runs used isolated
builds after the reviewed fingerprint updates, alongside the independent
work. Cycle 27 also had a warning cleanup. The full runs were not five
pristine replays of the original commits. Reviewers froze predictions
before seeing the candidates. They could prepare them before the code
was ready. Registration specified scope, seeds and bounded interactions,
but omitted numerical time budgets and explicit tiers. The tier labels
in the reports are retrospective. Keep those fields in the next initial
registration. There was one local integration window for these cycles.

The first two full runs exposed four stale version or pool checks and
two dry-run examples whose proposed wording had become supported.
Reruns of the affected files passed 65 and 24 checks respectively.
These were fixture maintenance. Each Oracle pin passed 19 source and
73 snapshot tests at seed 17. Source validation found zero problems
across 3,836 to 3,839 files. Eleven new scenarios cover the five batches.

## First-candidate replay

[Registered results](vintage-detection.json) through cycle 30, from
`mix preme.detection`. The observation period ends at local integration.
A batch closes five cycles after its own release, starting at cycle 31.

| Window | Batches | Known causes | Suite first | Frozen suite | Unknown | Sensitivity |
| --- | ---: | ---: | --- | --- | ---: | --- |
| Completed | 0 | 0 | unmeasured | unmeasured | 0 | — |
| Provisional | 5 | 2 | 0/2 | 0/1 | 1 | 0/2 to 1/2 |

Both observations concern Tier 2 combat changes. For each [policy
regression](../test/preme/vintage_combat_policy_test.exs), construct a
public combat position, project for the deciding seat, ask the heuristic
for its first answer and submit it unchanged. Replays used seed 17 and
the same reduced snapshot on both sides of each comparison.

* **26-skulk-policy**, first signaled by game retries during cycle 30.
  The parent lacked this keyword path. Against Furtive Homunculus the
  bot chose Hill Giant while Bear Cub was legal. The engine returned
  `cannot_block_skulk`. The nine focused cases passed. Adding the
  witness gave 9/10 on cycle 26 and 10/10 with the eligibility fix
  applied in isolation. The full run had four unrelated failures, so
  the [protocol](vintage-detection.md) leaves the common suite unknown.
* **29-company-policy**, first found by a follow-up probe during cycle
  30. The parent lacked the companion restrictions. Mogg Flunkies
  attacked or blocked alone. The engine returned `cant_attack_alone`
  or `cant_block_alone`. Count the missing companion information once
  across both prompts. The ordinary 25 passed. Three witnesses gave
  25/28 on the original and 28/28 with the policy and prompt fixes.
  The third witness pairs two restricted creatures against Gaea's
  Protector. The first repair declined that compulsory block and got
  `must_be_blocked_requirement_unmet`. That intermediate error belongs
  to repair history. The full run and Oracle permitted the original
  omission, a confirmed miss.
* **Older static evasion**, excluded. Amrou Kithkin already elicited an
  illegal Hill Giant block on 82b70fb. The same missing static eligibility
  information affects artifact blockers, flying-only exceptions and
  the new power floor. We kept all four regressions.

All 74 ordinary focused cases passed on the cycle 30 source with and
without the first repair. All seven initial driver witnesses failed on
the former and passed on the latter. d3f279a exposes pair eligibility
and companion requirements to the driver, including refreshed prompts.
dad35d8 handles a compulsory pair for a single demand. All eight witnesses
pass. These hints leave final legality with the engine. They do not solve
all combinations of simultaneous blocking requirements.

## Independent tests and injected faults

The author detected **15/15** targeted changes, three per cycle. The
reviewers' **12** edits scored **9/12** against the ordinary focused
files and **12/12** after adding 16 independent tests. These paired
comparisons use the same candidate source for each edit. The author
used the full snapshot for cycle 26. Other mutation runs used snapshot
slices with relevant setup and fixture cards. Scores concern the
specified files. The full suite did not run against every mutation.

| Scope | Blind predictions | Integrated tests | Added cases | Time from prediction to packaged work |
| --- | --- | --- | ---: | ---: |
| 26–28 | d83046f | d0f190c | 6 | 13 min 27 s |
| 29 | 321b384 | 29addc8 | 4 | 18 min 31 s |
| 30 | 440f6f4 | a016b13 | 6 | 21 min 41 s |

These overlapping intervals include waiting for implementations.
Blind hashes refer to local reviewer histories. The integrated commits
carry the runnable cases and fault plans. The cycle 29 reviewer used
Gaea's Protector when Prized Unicorn was unsupported. It tests a
mandatory block rather than requiring every eligible creature to block.
The cycle 30 reviewer corrected a phase assertion.

The missed edits used printed blocker power, bypassed a lower bound
when skulk also applied, and required an empty stack before activation.
Two static evasion edits and one opponent-turn edit overlapped author
ideas. Removing those gives **6/9 → 9/9**. The previous review scored
2/8 → 8/8 on different mechanics. These small, deliberately chosen sets
cannot measure detection of naturally occurring errors. There were
zero closed batches with eligible historical fixes, so the held-out
draw is unmeasured. No older anecdotes were substituted.

## Second review and sample

Within each of cycles 26–29, sort new card names by SHA-256 of the
UTF-8 string `17:` followed by the name. Take three per cycle, then
the first missing mechanic in that order.

| Cycle | Draw | Supplement |
| --- | --- | --- |
| 26 | Farbog Revenant, Rancid Rats, Vampire Cutthroat | Behind the Scenes |
| 27 | Argothian Sprite, Fen Hauler, Changeling Outcast | Treetop Scout |
| 28 | Skarrgan Pit-Skulk, Battering Wurm, Den Protector | — |
| 29 | Mogg Flunkies, Loyal Pegasus, Trusty Companion | — |

All 14 compiled definitions, including 27 abilities and their effective
source zones, matched their first release at each subsequent checkpoint.
Three fresh reviewers froze separate expectations. The first two covered
this sample. The third added Shu Farmer from cycle 30.

| Scope | Blind → integrated | Cases | Elapsed seconds | Additional causes |
| --- | --- | ---: | ---: | ---: |
| 26–28 | a790436 → e26bce1 | 6 | 124 | 0 |
| 29 | b19eb78 → 8ce084b | 5 | 110 | 0 |
| 30 | 717aa0e → 98f046b | 3 | about 118 | 0 |

That is zero additional causes across four sampled batches in about
0.065 reviewer-hours, plus zero for the extra batch in about 0.033 hours.
No new cause was available for a paired detection replay. These were
short probes on reduced inputs. They included a synthetic pump and
removal. Setup corrections involved object targets, replacing unsupported
Taunting Elf with Gaea's Protector and reading the initial turn number.
The extra combat probe overlaps an ordinary case.

## Game evidence

Run `mix run scripts/vintage_combat_games.exs` on the pinned inputs.
The [script](../scripts/vintage_combat_games.exs) also accepts a local
snapshot slice. The decks deliberately repeat three spells apiece.
Seeds 17 and 312 cover 20 seat-swapped duels, two three-player and
two four-player games. The cap is 4,000 steps or 90 turns per game.

All 24 finished before the repair with 11,927 steps, 40 retries in
eight games and zero invariant findings. The repeat finished all 24
in 12,043 steps with zero retries and zero findings. Replaying accepted
actions to completion counted 209 skulk attacks, 153 attacks by the
static evasion group, 86 by the power group, 81 by the companion group
and 33 early activations. The [scorecard](vintage-scorecard.md) lists
focused evidence separately. An attack count alone cannot tell us
whether a particular block was legal.

## Performance and maintenance

The [fixed benchmark](../scripts/vintage_bench.exs) used the same 19
deck cards from the pinned snapshot and four BEAM schedulers on
82b70fb and the integrated branch. The first pass ran alongside other
checks. It preceded the last compulsory-block fallback. The second
pass reverses the order on the final code after the other full runs.

All four runs agreed on action hashes, steps, turns and winners. Times
are milliseconds before → after. The duel uses the median of three
after warmup. Reductions count work in the runner process only.

| Game | Steps / turns | Winner | Concurrent | Reverse order | Reverse reductions, millions |
| --- | --- | --- | ---: | ---: | ---: |
| Duel, seed 17 | 384 / 13 | A | 2,048 → 3,197 | 760 → 754 | 62.81 → 62.84 |
| Three seats, seed 17 | 942 / 25 | A | 8,996 → 11,583 | 3,012 → 2,792 | 260.08 → 260.12 |
| Four seats, seed 312 | 1,320 / 30 | D | 12,764 → 15,806 | 4,219 → 3,898 | 363.51 → 363.49 |

The initial slowdown did not recur. Reverse-order reductions changed
by less than 0.1%. These fixed decks do not exercise the new cards.

The full suite grew from 3,337 to 3,449 checks. That includes 74
ordinary tests, 16 first-review tests, 14 second-review tests and eight
driver regressions. The five first full runs took 381.0, 334.2, 370.6,
565.9 and 594.6 seconds, with substantial competing load. Cycle 25
took 430.8 seconds before review. Elapsed times include contention.
The local observation window spans December 20–21, 2026, beginning
around 23:26 Eastern. Active engineering time was not tracked separately.
There is no production telemetry or post-merge follow-up yet.

## Integrated checks

* At seed 17 the full suite passed 3,449 checks including nine properties
  in 370.7 seconds. The recurring corpus passed 1,439 in 84.5 seconds.
  The offline run passed 381 with one excluded. These suites overlap.
* Oracle passed 18,678 with zero failures and zero blocked. The same
  160 pending IDs and reasons matched the baseline in all five runs
  and the integrated run. After these runs a README correction moved
  the pin from 33e7998 to aa77261. The source fingerprints and expanded
  inputs matched byte for byte. All 22 activated-ability scenarios
  passed again on the final pin.
* Templates, compiler manifest and coverage checks passed. All 517
  Foundations cards still compile. The two existing scenario exceptions
  remain. The final export was identical to cycle 30.
* Repository formatting passed. Static validation verified 575 edits
  and paths across 114 plans. The scores above only cover 27 edits.
  Strict Credo still reports five existing complexity or nesting issues
  in the playtest heuristic, the same functions as on 82b70fb.

## Next investigation

The refreshed structural ranking estimates 37 completions from
proliferate across 54 affected cards. Treat that as an estimate until
a dry run confirms it. Before implementing, cover choosing zero objects,
player and permanent counters, multiple counter kinds on one object and
choice legality in the projected policy. Record these author checks in
the ordinary suite. Keep independent probes separate until both sets
are frozen.
