# Vintage cycle 03 — Renown and Evolve

Two Tier 2 batches start at PREME b0cca43 and Oracle 8064838 on the
November 27, 2026 snapshot. Template version 0.37.0 brings Vintage
compilation from 13,052 to 13,078 of 32,454 cards (40.3%). All earlier
fingerprints are unchanged. Foundations still matches all 517 cards.

## Why the estimate was low

The [candidate ranking](../scripts/vintage_candidates.py) predicted 13
Renown and 11 Evolve cards. The dry run found two more. Propagator Drone
and Tyranid Prime grant Evolve through existing templates. Tyranid Prime
also has its own printed instance. Of 59,200 ability lines, 44 gained
matches on 43 distinct cards. These cover 20 instances of Renown,
22 of Evolve and two grants. All earlier ability fingerprints agree.
Reviewers checked the meaning dump against the pinned card texts and
compiled keyword parameters, including the two grants.

| New support | Cards completing |
| --- | --- |
| Renown 1 | Akroan Sergeant, Firefiend Elemental, Knight of the Pilgrim's Road, Kytheon's Irregulars, Pharika's Disciple, Stalwart Aven, Topan Freeblade, Undercity Troll, War Oracle |
| Renown 2 | Citadel Castellan, Constable of the Realm, Rhox Maulers |
| Renown 6 | Outland Colossus |
| Evolve | Adaptive Snapjaw, Battering Krasis, Clinging Anemones, Cloudfin Raptor, Crocanura, *Darwin, Adaptive Mutant*, Elusive Krasis, Experiment One, Gluttonous Slug, Scurry Oak, Shambleshark |
| Evolve grants | Propagator Drone, Tyranid Prime |

Seven Renown cards and ten Evolve cards still have unsupported text.
In particular, this cycle does not implement arbitrary abilities that
refer to becoming renowned or to a creature evolving. The 26 witnesses
cover the changed abilities on the named cards. They do not certify
every ability or combination of the cards.

## What was exercised

- [Renown](../test/preme/vintage_renown_test.exs) uses positive combat
  damage to a player. Check the source, damage, life total and pending
  trigger before resolving. Check the counter count, designation, event
  and both player views afterward. Constable of the Realm's counter
  trigger exiles a real target. Dealing damage only to a blocker earns
  no designation.
- [Evolve](../test/preme/vintage_evolve_test.exs) checks both stats at
  entry and resolution. Scurry Oak has both an accepted and a declined
  trigger after growth. Tyranid Prime gives Cloudfin Raptor a second
  instance. The three simultaneous triggers resolve in either order.
  A Topan Freeblade granted Evolve grows first, hits for three and earns
  Renown, leaving it with two counters.
- The four [Oracle scenarios](../oracle/scenarios/templates/vintage-growth.yaml)
  failed on the old library and passed on the new one. They separate
  player and creature damage, equality and a changed comparison while a
  trigger waits. The release pins Oracle 55ebbeb.

## Independent tests and boundaries

Both reviewers froze expected outcomes and fault descriptions before
reading the implementation or ordinary tests. The implementation and
initial witnesses are at ace44c4. The release stores the designation in
zone metadata and includes additional grant probes at 3c39bc2.

The [Renown model](../test/preme/vintage_renown_review_test.exs) (9b50538)
uses a double striker with N of 1, 2 or 6, zero or one prior counter and
one of three replacement settings. In 18 two-hit histories the first hit
adds N, twice N, or half N rounded down, then marks the permanent even
when no counter was placed. The second hit uses the new power and never
triggers Renown again. Separate traces cover noncombat damage, another
attacker, two instances with either resolving first, a change of control
and a blink before or after resolution.

The [Evolve model](../test/preme/vintage_evolve_review_test.exs) (2ca74d6,
9cb9fb2) uses three source sizes, two initial counter counts and seven
entrants. Of 42 entry pairs, 27 triggered. Each was checked with three
responses for 81 resolution comparisons. Further probes change control,
switch which stat qualifies, remove and recast the source, bounce the
entrant, and create two tokens together. Controlled Soldiers can see
Propagator Drone enter and retain their triggers when it leaves.
Opposing Soldiers receive no grant. An Arcbound Worker enters with its
Modular counter in time for the comparison.

Both models are bounded two-player checks. They do not enumerate all
replacement orders, multiplayer turn orders or arbitrary continuous effects.

## Defects found during review

1. A v10 save made before Renown could load successfully and then fail
   during projection. [Loading](../lib/preme/game_state.ex) restores a
   false designation on older objects, including phased-out permanents,
   and rejects invalid marker values. Current saves preserve the marker
   through round trips. The value lives in zone metadata, which resets
   on a zone change. Moving it there also kept GameObject below the
   project's struct-size warning threshold.
2. Returning Shambleshark to hand and recasting it while its old Evolve
   trigger waited left the new object unchanged as expected. The engine
   nevertheless reported a failed intervening condition for the old
   trigger even when the old 2/1 was smaller than the 2/2 entrant.
   [Evaluation](../lib/preme/ir/eval.ex) now uses last known information
   for either departed creature. A paired regression checks the resolution
   event after the original leaves as a 2/1 or a boosted 5/4. The event
   distinguishes two outcomes that leave identical counter totals.

## Test effectiveness

The initial named tests detected 2/12 Renown faults and 3/12 Evolve
faults. These are the focused ExUnit tests alone, excluding separate
Oracle cases and games. A successful first combat hit tells us little
about the second. An uncontested large entrant cannot distinguish a
comparison made at entry from one made again at resolution. Both examples
also miss a large class of wrong-controller and wrong-object behavior.

The [testing standard](testing-vintage.md) now asks authors to repeat an
event, interrupt it between trigger and resolution and compare event
outcomes even when final state is identical. These checks belong in the
first draft of the next batch.

| Independently proposed faults | Initial tests | With review tests |
| --- | ---: | ---: |
| Renown | 2/12 | 12/12 |
| Evolve | 3/12 | 12/12 |

The first Renown tests detected the wrong recipient and a cap at two.
The first Evolve tests detected equality and either single-stat comparison.
The expanded tests detected all 24 edits with completed assertion failures.
This measures discrimination against these specific mistakes. Both real
defects above came from review outside the fault set.

The eight plans at c0880ca and f16950d implement the independent fault
descriptions. Two Renown edits needed guards for a missing original
permanent (60815ec). Moving the designation into zone metadata required
updating the zone-change edit. The release plans all passed their clean
baselines with 22 Renown tests or 29 Evolve tests. There were no stale
edits, timeouts or crashes in the scored release runs. Repeating the
initial suites on that same build reproduced all five detections and
the same 19 surviving edits.

Local scoring at seed 17 used a focused store. To repeat with the default
test store, run the following commands in PREME using Bash.

```sh
MIX_ENV=test mix compile
for plan in scripts/vintage_{renown,evolve}*_review_faults.json; do
  python3 scripts/vintage_mutations.py "$(mktemp -d)" --plan "$plan" || exit 1
done
```

## Gameplay

Only two of four initial games with Topan Freeblade exercised both
mechanics. Switching to Stalwart Aven let the attacker fly over Hill Giant.
The stress deck used 11 Islands, 13 Plains, 16 Cloudfin Raptors and 20
Stalwart Avens against 26 Mountains and 34 Hill Giants.

| Growth seat | Seed | Evolve counters | Renown designations |
| --- | ---: | ---: | ---: |
| A | 17 | 6 | 2 |
| A | 312 | 11 | 1 |
| B | 17 | 2 | 2 |
| B | 312 | 2 | 3 |

All four games finished and replayed to the same outcomes with zero
prompt retries or invariant findings. Each trigger produced one counter
in these games. The [recurring games](../test/preme/vintage_games_test.exs)
keep both seats at seed 17 and check that each Aven earns the designation
only once per object.

## Release checks

Local comparisons, models, witnesses, games and logs are in
`data/runs/vintage-pilot/cycle-03`. Engine and test revisions took
about 13 minutes elapsed with review and verification running concurrently.

- The Vintage corpus passed 515 checks including five properties in 92.2 seconds.
- The template gate passed with the same two exceptions. Formatting,
  the compiler manifest, pool comparison and strict Credo passed. Raising
  Credo's parsing timeout allowed it to check all 30 changed Elixir files.
- An earlier build timed out reading the pool during concurrent checks.
  Superseded runs were stopped. The full release suite passed 2,484
  checks including nine properties at seed 17 with six parallel cases
  in 311.5 seconds.
- Oracle passed 27,640 cases with no failures or blocks. All 160 pending
  cases and their reasons matched cycle 02.

## Next cycle

Living weapon (12 possible completions among 19 cards) and For Mirrodin!
(8 among 13) share an Equipment trigger that creates a token and attaches
the Equipment to it. Check that a 0/0 Germ survives long enough to receive
the Equipment. Compare a 2/2 Rebel, remove the Equipment in response,
and test a replacement that doubles the tokens. Verify which token gets
the Equipment and when state-based actions run. Confirm the 20 predicted
completions in a dry run. Myriad ranks first individually at 13, with
a separate set of multiplayer and combat questions.
