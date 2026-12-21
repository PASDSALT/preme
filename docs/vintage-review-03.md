# Vintage cycles 21–25 retrospective

The five releases added **102 complete cards** and **129 newly matched
abilities**. On the November 27 snapshot, coverage rose from 13,334 to
13,436 of 32,454 cards (41.40%). The previous five cycles added 73.
The [scorecard](vintage-scorecard.md) tracks each batch.

Three reviewers found no meaning mismatch across 130 affected lines.
They found one real interaction defect in older phasing code. The release
tests caught **2 of 8** independently chosen faults. Seven additional
tests brought that to **8 of 8**. The strongest reason to keep separate
review is the six missed faults, especially the three in private search.

## What changed

| Cycle | PREME / Oracle | New lines | New cards | Independent edits caught before → after | Full checks | Seconds |
| --- | --- | ---: | ---: | --- | ---: | ---: |
| [21](vintage-cycle-21.md) | 696c3e1 / af6032e | 23 | 21 | 0/1 → 1/1 | 3,207 | — |
| [22](vintage-cycle-22.md) | 51d6961 / aeffac0 | 26 | 22 | 0/1 → 1/1 | 3,233 | 311.2 |
| [23](vintage-cycle-23.md) | ab9a322 / 4442e2a | 43 | 30 | 0/1 → 1/1 | 3,266 | 313.9 |
| [24](vintage-cycle-24.md) | 4f232e4 / e1f6f8f | 14 | 11 | 0/3 → 3/3 | 3,281 | 244.7 |
| [25](vintage-cycle-25.md) | d57ad32 / 68555d5 | 23 | 18 | 2/2 → 2/2 | 3,322 | 430.8 |

Consecutive coverage exports retained the same 91,654 keys. No prior
match disappeared. Only Eternal Dragon and its second ability changed
existing fingerprints. The review included that migration, effective
source zones and newly matched lines on incomplete cards. A line check
does not establish support for the rest of a partial card.

## One defect outside the mutation scores

With three players, B's Gift of Wrath phased out with A's Rainbow Efreet.
A conceded. At B's next untap the engine returned the Aura by itself.
It went to the graveyard and its trigger created a Spirit for B.
The first divergence was at untap, after a correct concession step.

Under CR 702.26g/k/n the host leaves with its owner. An indirectly phased
Aura has no independent return scheduled. The engine had assigned both
objects the host's return player, then transferred both schedules to B.
This code predates cycle 21. Cycle 23 made the extra trigger observable.

[The regression and control](../test/preme/vintage_checkpoint_25_test.exs)
save and restore the phased pair. Before 6550aa6 only the host-loss
case failed. Now the [untap step](../lib/preme/phasing.ex) starts with
directly scheduled objects and follows surviving attachment chains.
When C leaves instead, both objects return together and keep their IDs.
Older saves that already stored an indirect attachment as a direct
schedule lack the distinction and retain their old schedule.

## What the original tests missed

Reviewers worked independently of the original author. They drafted
expectations before inspecting ordinary tests and then mapped faults to
source. The drafts were local, with tests and edits committed together
in 2df95e6 after inspection. This falls short of the blind precommit
procedure. Each group used its frozen focused tests at seed 17, then
added its review file and scored the same edits with assertion witnesses.

- [Timing](../scripts/vintage_timing_review_faults.json), 81 → 84 tests.
  Both extra empty-stack requirements already failed on Eternal Dragon.
  A delayed death condition survived. Sacrificing Aven Augur must enable
  Caged Zombie before the Augur ability resolves. Other checks remove one
  target, activate Nim Devourer twice across zone changes and remove a
  power requirement after a draw is already on the stack.
- [Combat and departures](../scripts/vintage_transitions_review_faults.json),
  59 → 62 tests. The original cases missed loss of granted lifelink after
  the source left and loss of last known information when a stolen
  creature's owner conceded. Count the first under combat and the second
  under departures. The new cases also check Goblin Cadets as blockers
  disappear.
- [Search](../scripts/vintage_search_review_faults.json), 15 → 16 tests.
  Two stacked nonactive searches with duplicate names exercise six
  ordered choices. Inspecting the log as well as the projected board
  caught disclosure of a selected object's former ID, disclosure of the
  library to a spectator and suppression of a public shuffle. These were
  injected changes. No release leak was observed. Borrowed sources,
  publicly visible top cards and shuffle distribution remain outside
  this probe.

The original author caught 34/34 separately selected edits. The
[previous review](vintage-cycle-20.md#five-cycle-review) went from
58/140 to 140/140. These fault sets differ in size and selection.
None measures a release defect rate. For future batches, inspect stack
state immediately after costs, separate owner from controller, and
compare each viewer's event log at every private decision. The
[testing guide](testing-vintage.md) carries these checks forward.

## Older sample and interactions

Sort each earlier cycle's new cards by SHA-256 of UTF-8 `17:` followed
by the card name. Keep the first three, then add the first representative
of each missing mechanic in the same order.

| Cycle | Original draw | Supplement |
| --- | --- | --- |
| 21 | Infected Vermin, Centaur Garden, Repeating Barrage | Skirsdag High Priest, Bonders' Enclave |
| 22 | Agents of S.H.I.E.L.D., Thoughtweft Imbuer, Raging Gorilla | — |
| 23 | Firemaw Kavu, Tocasia's Onulet, Spellgorger Barbarian | Mouser Foundry |
| 24 | Tamiyo's Journal, Diabolic Intent, Profane Tutor | — |

All 15 compiled definitions and 27 abilities, including effective zones,
matched from their first supported release through cycle 25. We reran
the original public fixtures. Other abilities on these cards may have
received only a meaning check.

Three additional cases in 6550aa6 check a Bloodsoaked Champion return
before Angelic Exaltation counts creatures, a Thragtusk sacrifice to
Life Chisel before life gain, and Syndicate Messenger's Afterlife trigger
before Diabolic Intent opens a search. These and the two phasing checks
are outside the mutation scores.

## Fixed games and maintenance

The [benchmark](../scripts/vintage_bench.exs) compared 47dc083, the
pre-cycle-21 main after the throughput work, with d57ad32 on the same
snapshot and four BEAM schedulers. After warmup we ran three duels and
a three-player game at seed 17 and a four-player game at seed 312.
Action hashes, winners, steps and turns matched. All finished without
invariant findings or prompt retries.

| Game | Steps / turns | Winner | Milliseconds before → after | Runner reductions, millions |
| --- | --- | --- | ---: | ---: |
| Median duel | 384 / 13 | A | 1,117 → 1,102 | 62.4 → 62.4 |
| Three players | 942 / 25 | A | 11,011 → 17,387 | 289.4 → 309.8 |
| Four players | 1,320 / 30 | D | 21,031 → 17,543 | 419.8 → 412.9 |

Other checks overlapped the first pass. After they finished, we reran
8f50fca first and 47dc083 second with the same 19 deck cards extracted
from the snapshot. All four passes matched on action hashes and results.
The repeat gave 698 → 717 ms for duels, 2,743 → 2,725 ms for three
players and 4,051 → 3,899 ms for four (older → newer). Runner reductions
differed by less than 0.1% in each repeat pair. They exclude work in
other processes. The three-player slowdown did not recur. A different
store size limits comparisons across passes and a single multiplayer
pair cannot establish a speed trend. The cycle 20 timing predates
6545078 and is unsuitable as a baseline for these five releases.

During the local December 20, 2026 window from cycle 21 through this
review, 48 targeted games completed across the releases. We traced no
new post-merge defect to the five releases. There is no production
telemetry. The full suite grew from 3,131 checks at cycle 20 (335.1 s)
to 3,322 before review. Cycle 21 elapsed time and engineering hours per
release are unavailable. Maintenance included 20 Oracle cases, 155
focused release tests and 12 new checkpoint tests.

## Verification

- Seed 17 passed 167 focused checks, 1,327 recurring checks (104.7 s)
  and 3,334 full checks including nine properties (396.2 s). These
  suites overlap. Runtime depends on machine load and preloading.
- Oracle 68555d5 passed 18,667 checks with no failures or blocked cases.
  All 160 pending IDs and reasons matched the baseline.
- Template validation and the Vintage coverage diff passed. The export
  matched cycle 25 byte for byte. No coverage baseline or Oracle change
  was needed.
- The full runs used the phasing fix before extraction of its private
  schedule helper. The phasing tests passed again after extraction.
  The final focused run followed a formatting-only change in 8f50fca.
  Repository formatting and all 548 edits across 104 saved plans
  passed static checks. Only the eight independent edits were scored
  in this review.
