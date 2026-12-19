# Vintage cycle 06 — Mobilize and Mentor

PREME 8772559 and Oracle c3b03ec started with 13,119 compiling cards on
the November 27, 2026 Vintage snapshot. Library 0.40.0 reaches **13,138
of 32,454 (40.5%)**, leaving 19,316. The two batches reuse token entry,
delayed sacrifice and target validation. We applied Tier 3 checks to the
shared multiplayer changes.

## Forecast and results

The exact-family report predicted eight Mobilize cards and ten Mentor
cards. The dry run found a nineteenth completion because Nyxborn Unicorn
also grants Mentor. All 19 have public action tests. Independent reviewers
compared each changed line with its Oracle ID, face, text, quantity and
compiled meaning. All 34,292 earlier matched ability fingerprints and
all 13,119 earlier card fingerprints stayed the same.

| Mechanic | Newly compiling | Other text still missing |
| --- | --- | --- |
| Mobilize N | Bone-Cairn Butcher, Dalkovan Packbeasts, Dragonback Lancer, Nightblade Brigade, Reigning Victor, Shock Brigade, Venerated Stormsinger, Zurgo's Vanguard | Stadium Headliner, Voice of Victory, Zurgo Stormrender, *Zurgo, Thunder's Decree* |
| Mentor | Barging Sergeant, Blade Instructor, Boros Challenger, Goblin Banneret, Hammer Dropper, Light of the Legion, Nyxborn Unicorn, Parhelion Patrol, Sunhome Stalwart, *Tajic, Legion's Edge*, Tributary Instructor | Aegis of the Legion, *Aurelia, Exemplar of Justice*, Danny Pink, *Felisa, Fang of Silverquill*, *Iroh, Dragon of the West*, Legion Warboss, Ordruun Mentor, Truefire Captain, Wojek Bodyguard |

The 33 lines on 32 cards include eight Mobilize 1, three Mobilize 2,
one Mobilize 3, nineteen printed instances of Mentor and two grants.
Mobilize X remains unsupported. Aegis of the Legion still needs the
separate ability that listens for a creature mentoring another.

## What the tests establish

[The four Oracle scenarios](../oracle/scenarios/templates/vintage-attack-keywords.yaml)
at f3aff24 failed on the old library. With the new templates they check
one and three Warriors, a smaller legal attacker and an ineligible
equal-power attacker. The card tests and independent models use the
public engine interface.

- [Mobilize](../test/preme/vintage_mobilize_test.exs) checks each
  Warrior's characteristics, attacking status, damage and sacrifice at
  the next end step. Venerated Stormsinger observes the sacrifice. The
  controller chooses destinations separately after replacement effects.
  A tapped attacking token never makes a new attack declaration.
- [Mentor](../test/preme/vintage_mentor_test.exs) compares the current
  powers at selection and resolution, using last known information for
  a departed source. The bestowed Unicorn raises a Bear Cub's power
  above a Hill Giant's and gives the Cub the targeted trigger. We also
  exercise it as a creature.
- [Both together](../test/preme/vintage_attack_keywords_test.exs) use
  Blade Instructor and Dalkovan Packbeasts in both stack orders. Even
  when Mobilize resolves first, the target is already chosen. A second
  case uses an equal-power Dragonback Lancer. The Mentor trigger is
  removed before any Warriors enter.

The [Mobilize model](../test/preme/vintage_mobilize_review_test.exs)
at 7a3bac9 exercises 28 player allocations (91 tokens) and 16 pairs
of player and planeswalker destinations (32 tokens), three defender
concessions and five response cases. It distinguishes controlled,
stolen, removed and doubled tokens. Countering the delayed trigger
leaves the survivors in play.

The [Mentor model](../test/preme/vintage_mentor_review_test.exs) at
72f7be9 varies power and attacking status over 24 cases with six
mandatory choices and eighteen removed triggers. Further cases cover
shroud, different defenders, eight responses, power changes before
departure, counter replacements, duplicate instances and two Mentors
competing for one target. The initial run passed 13 of 14 checks.
Hardened Scales did not compile on this snapshot. The corrected fixture
at 7e226e8 compares Doubling Season under each controller.

## What review found beyond the models

**A cycle 05 escape.** Earlier Myriad tests interrupted the defender's
part of a choice. They missed the attacker conceding while additional
tokens still needed destinations. We reproduced the invalid prompt for
a departed player on 8772559 with and without Doubling Season. Four of
six Myriad interruptions failed. The final choice in each series passed.

The [regressions](../test/preme/vintage_attacker_departure_test.exs)
at e37d56e failed all four tests before the fix. They cover 15 possible
interruptions across Myriad and Mobilize with one or two tokens per
original token. The replacement plan now filters outstanding events
across all items and expanded tokens before continuing. Pending choices
for surviving players still work. All 15 branches passed.

**Stale trigger ordering.** A player borrows a creature, attacks with
it and two Mentors, then loses the borrowed creature when its owner
concedes. Ordering could still be requested with no stackable triggers
or just one. With two surviving triggers, the summary could still show
an ambiguous target when only one was legal. The old engine did
recheck legality after the unnecessary prompt. We found no incorrect
counter placement in this case.

All five [order regressions](../test/preme/vintage_order_departure_test.exs)
at 696c831 failed before the fix, including two that also failed with
Trusted Pegasus on 8772559. The correction at ae19a3b repeats the
normal eligibility and ordering process for the affected player and
the remaining queue. All five passed initially but had answered without a prompt ID.

**A regression caught by the full suite.** The existing [Batch G
test](../test/preme/batch_g_departure_refresh_test.exs) did send an ID.
It exposed a bug in our first correction. Rebuilding a still-valid order
allocated a fresh ID and broke a client responding with the original ID.
At 4069744 the same decision retains its ID while a new target selection
receives its own. We left the old test intact and added both ID checks
to the new tests. All seven focused checks then passed.

## Mutation scores

Two independent reviewers froze their expectations before inspecting
the implementation. The original suites at de03191 ran with seed 17
and a focused card store. The independent edits are at 431941a and
7e226e8. Scores exclude the subsequent concession regressions, mixed
mechanic tests and game replays.

| Mechanic | First suite | Survivors | With review |
| --- | --- | --- | --- |
| Mobilize | 8/12 in 9 tests | Requiring a live source, sacrificing a stolen token, retaining a stale choice or a departed defender | 12/12 in 22 tests |
| Mentor | 6/12 in 13 tests | Ignoring target counters or shroud, losing the source's last known power, skipping revalidation, requiring tapped attackers or merging instances | 12/12 in 27 tests |

To repeat the expanded runs with the default store, run from PREME.

```sh
MIX_ENV=test mix compile
for plan in scripts/vintage_{mobilize,mentor}*_review_faults.json; do
  python3 scripts/vintage_mutations.py "$(mktemp -d)" --plan "$plan" || exit 1
done
```

## Games and replay

We ran 13 heuristic games with repeated cards, 7,545 steps in all.
Every game finished with no prompt retries or invariant findings.
Replaying all saved actions on the release build reproduced the outcomes.
The replays checked exact token IDs against the delayed triggers and
attributed counter events to the resolving Mentor trigger.

- Four games with Blade Instructor, Dalkovan Packbeasts, Dragonback
  Lancer and Sunhome Stalwart yielded 17 Warriors and no Mentor counters.
  The policy skips zero-power attackers, so it passed over Packbeasts.
  These games used both seats at seed 17 and three players at 17 and 312.
- Nine games with Light of the Legion, Dragonback Lancer and Parhelion
  Patrol produced 22 Warriors, 13 stacked Mentor triggers and 12 counters.
  They used seat A at 17, seat B at 10, 17, 23, 42, 312 and 991, and
  three players at 17 and 312.
- Of all 39 Warriors, eight were sacrificed and 26 went to the graveyard
  by other means. Five were still on the battlefield when the game ended.
  Those five provide no evidence of end-step sacrifice.

The [recurring games](../test/preme/vintage_games_test.exs) use seat A
at seed 17 and seat B at seed 10. Together they produced nine Warriors,
four sacrifices and two Mentor counters. The assertions require a
Mentor counter on an attacker and at least one tracked Warrior sacrificed
in each game. A different ability on Light of the Legion can also add
counters, so checking the stack source matters.

## Retrospective

The extra reviewers found ten missed edits and two real problems that
were outside the original fault plans. In both problems a player left
during a sequence of decisions. Replaying only the final answer or
checking the eventual battlefield missed the prompt itself. Keep the
independent models and include the departing player's role when building
the interaction matrix. The [testing standard](testing-vintage.md) now
requires first, middle and last interruptions and a check of trigger
summaries after a departure.

All twelve mutation baselines passed. All 24 expanded detections had
completed assertion witnesses. No stale edits, timeouts or crashes were
counted. One older Myriad plan needed its source reference updated when
the destination helper was shared. Its 33-test baseline passed and the
edit that ignores the planeswalker answer was still detected. These
results are bounded by the specified examples. The games exercise
ordinary multiplayer combat. Direct tests cover planeswalker defenders. We did not test battles, multiplayer variants or arbitrary
chains of replacement effects.

## Release checks

The implementation, review and mixed game checks through ae19a3b took
about 11 minutes elapsed, with independent work in parallel. The prompt
ID correction and release reruns brought total elapsed time to about
22 minutes. Evidence is in the workspace under
`data/runs/vintage-pilot/cycle-06`.

- Coverage, compiler manifest, formatting and strict Credo passed.
  All 517 Foundations cards retained their fingerprints and the
  template scenario gate kept its two existing exceptions.
- The full Oracle run passed 27,650 cases with no failures or blocks.
  All 160 pending cases and reasons matched cycle 05. This run preceded
  the multiplayer ordering correction. All four new Oracle cases also
  passed on the corrected build.
- The dedicated Vintage run passed 667 checks including five properties
  in 273.6 seconds before the ID correction. Those tests also run in
  the full suite.
- The first full run passed 2,637 of 2,638 checks. After the ID fix,
  all 2,638 passed including nine properties in 300.6 seconds with
  seed 17 and six parallel cases.

## Next cycle

The refreshed ranking puts **Dredge N** first at 11 potential completions
from 14 cards. Treat it as a single Tier 3 change to draw replacement.
Start with a normal draw and a draw during spell resolution. Cross zero,
one and two eligible cards in the graveyard with library sizes N−1, N
and N+1. Include declining, multiple draws in sequence, replacement of
the milled cards' destination, duplicate names and leaving the game
during a choice. Check the number and identities of cards milled,
returned and drawn. The dry run determines the actual completion count.
