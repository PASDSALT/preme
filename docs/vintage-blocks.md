# Vintage expansion 3 — blocking

PREME `6ad0494` and the 20261127 card data are the starting point. This
batch uses library 0.29.0, seed 17 and [six Oracle scenarios at
2986cc6](../oracle/scenarios/templates/vintage-blocks.yaml). It reuses the
engine's existing blocking events and power comparison.

## Selection and compilation

Three patterns complete 47 cards and match eight more abilities on cards
that still have gaps. The dry run, wave order, baseline (`baselines/pool_coverage.tsv` after import)
and [public-action tests](../test/preme/vintage_blocks_test.exs) agree on
the 47 cards. The new total is **12,945 of 32,454**, with no changes to
previously compiling cards or Foundations and no ambiguity errors.

| Wording | New matches | New compiling cards |
| --- | ---: | ---: |
| Whenever this creature becomes blocked | 22 | 20 |
| Whenever this creature blocks | 20 | 19 |
| Cannot be blocked by creatures with power N or greater | 13 | 8 |

The eight partial matches are Anzrag, the Quake-Mole, Azure Beastbinder,
Bilbo, Unexpected Adventurer, Daxos of Meletis, Kithkin Armor, Lim-Dûl's
Paladin, Lydia Frye and Woolly Razorback. They remain outside the baseline.

## Meaning and behavior

All 55 newly matched abilities are on face 0 of normal cards. The author
checked the event, source or attachment, power threshold, optionality and
printed stat bonuses against the Oracle text. The [independent review](vintage-review-01.md)
found no blocking issue in this batch.

- **Restrictions (CR 509.1b).** Each of eight cards faces blockers with
  powers zero through five. Rejected declarations are retried with no
  blocks. Separate checks cover a mixed declaration, a power-changing
  counter and an Equipment restricting blocks only against its wearer.
- **Triggers (CR 509.3a and 509.3c).** Each of 39 cards is tested with
  and without a block. Attacking triggers see two blockers. A synthetic
  extra blocking ability lets a Giant Badger block two attackers. Both
  situations require a single trigger for the relevant creature.
- **Resolution.** Tests take both branches of optional effects and check
  the outcomes of bonuses, counters, draws, damage, life changes, untaps
  and regeneration. When both sides trigger, the active player stacks
  first and the defender resolves first. Other witnesses cover lethal
  damage, Kangee's effect expiring and an attacker returned to hand
  before Elite Javelineer's ability resolves.

The fixtures start on the battlefield at the beginning of combat. They
exercise the new blocking abilities through public actions. They do not
cover all casting costs, alternate faces, equipment activation, multiplayer
combats or every other ability on those cards.

Run `mix test test/preme/vintage_blocks_test.exs --seed 17` for the focused
suite. Local reports and the meaning dump are under
`data/runs/vintage-pilot/expansion-03` in the workspace.

## Mutation checks

Each mutation ran separately in a temporary template directory or an
isolated VM with the trigger collection module recompiled in memory.

| Fault | Failing tests out of 54 |
| --- | ---: |
| Allow a blocker exactly at the limit | 9 |
| Forbid lower powers instead of higher ones | 10 |
| Fire the blocking ability when its source becomes blocked | 23 |
| Fire the blocked attacker's ability when its source blocks | 22 |
| Repeat the attacker's trigger for every blocker | 20 |
| Repeat the blocker's trigger for every attacker | 1 |

An early version of the test driver crashed on the unexpected trigger
ordering prompt. Checking trigger counts immediately after declaration
caught the extra events before the prompt. A separate missing target
prompt is now an explicit assertion too. All six reruns produced assertion
failures with no crashes or timeouts. Only the two-attacker fixture detected
the last mutation.

## Final verification

ExUnit passed 2,213 tests and four properties. Oracle passed 27,602 cases
with 160 pending, zero failures and zero blocked. All six new scenarios
passed. The existing Chambered Nautilus scenario also passed, so its
pending entry was removed and the full suite rerun. No other pending
case or reason changed. The template, compiler manifest, formatting,
focused Credo and updated coverage checks passed.
