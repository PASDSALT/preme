# Tier 2 trial · one blocker per attacker

PREME 586babd, Oracle 2986cc6, the 20261127 card data and seed 17 form
the starting point. Helper extraction d4867c9 and engine change e030e48 bring the
library to 0.30.0 with one new SELF template. The
[Oracle scenario](../oracle/scenarios/templates/vintage-blocker-limit.yaml)
at 1d886cc checks both rejection and a legal mixed declaration.

## Contract and scope

CR 509.1b limits the number of creatures declared against each affected
attacker. The creature can still go unblocked. Under CR 509.1c a requirement
to block it if able contributes nothing when menace makes every nonempty
assignment illegal. The pinned rulings for Bristling Boar, Safewright Cavalry
and Sunder Shaman give the same result for menace.

The dry run and staged wave against the old templates predicted 10 cards.
The installed baseline adds precisely those fingerprints and preserves all
12,945 earlier entries, reaching 12,955 of 32,454. The compiler manifest
adds only the new rule atom. The meaning dump and a separate raw-text check
found 19 battlefield self restrictions including three abbreviated names and
the back face of Kessig Prowler. Nine cards still have unsupported abilities.
Controller-wide effects, equipment, added blockers after declaration and
unrelated abilities on the ten cards are outside the claim.

## Discriminating checks

The [public-action tests](../test/preme/vintage_blocker_limit_test.exs)
use the following witnesses.

| Dimension | Witness |
| --- | --- |
| Quantity and legality | On every new card, zero and any singleton succeed. Pairs and triples fail. |
| Scope and recipient | Change attacker order and block a different unrestricted attacker with multiple creatures. |
| Timing and persistence | A continuous ability-loss fixture applied before declaration permits a pair. A grant after declaration preserves both blocks through damage. |
| Multiplicity and identity | Two copies have distinct limits. A single creature may block both if it has extra capacity. |
| Interruption | Retry the same pending declaration after rejection and verify one committed event. No additional choice or payment is introduced. |

The bounded model enumerates three ordinary blockers, each choosing neither
attacker or one of two attackers. The first attacker has a limit and optional
menace. Each attacker independently has zero or one blocking requirement.
For each of eight configurations the model filters 27 declarations by
permitted counts, computes the highest achievable requirement score, then
compares every response and the accepted set of blocked attackers. Synthetic
static abilities isolate these combinations. The property varies identities,
order and blocker count from two through seven. These checks leave multiplayer,
arbitrary capacities and larger boards open.

## Mutation and gameplay evidence

Run the following in PREME with the pinned Oracle checkout.

```sh
scripts/vintage_corpus.sh
MIX_ENV=test mix compile
python3 scripts/vintage_mutations.py "$(mktemp -d)"
```

The [scorer](../scripts/vintage_mutations.py) expanded a separate
[fault plan](../scripts/vintage_blocker_faults.json) and ran the original 14 checks
in fresh VMs. Its [formatter](../scripts/vintage_witness.exs) records named
assertions separately from errors. A first baseline lacked StreamData's
application configuration. Loading it explicitly restored the green baseline
before scoring.

| Injected mistake | Failed checks | Example witness |
| --- | ---: | --- |
| Forbid one | 13 | Legal split |
| Allow two | 13 | Illegal pair |
| Reject only exactly two | 1 | Exhaustive model |
| Apply globally | 3 | Ability loss |
| Reverse membership | 14 | Ability loss |
| Ignore the limit when optimizing requirements | 1 | Exhaustive model |
| Skip declaration validation | 13 | Illegal pair |

In the original suite the model was the sole witness for two mistakes. Keep it when adding related
restrictions. The implementer generated these seven faults. The independent pass below
used two other agents with separate initial inputs.

The [game corpus](../test/preme/vintage_games_test.exs) uses repeated-card
stress decks, seeds 17 and 312 and both seats. All four games finished with
zero invariant findings. The policy chose no blocks in 40 Riders attacks.
Replay found four decisions per game with two available blockers. All 16
accepted a single block and rejected a pair on separate branches. The corpus
checks that each replay finishes and that every game reaches a probe.

The first Oracle draft reached an unanswered damage-assignment prompt.
The revised scenario observes the single Deeproot Warrior trigger from
two blockers while Norwood Riders has one. Damage allocation remains
outside this fixture.

## Independent review of d238445

The meaning reviewer checked all 19 Oracle IDs, faces, lines and compiled
instructions before reading the implementation and tests. Sixteen lines
use “This creature”. Huang Zhong, Tahngarth and Rocksteady use short names.
Sinuous Predator is the sole back face. All 19 self restrictions agree with
the snapshot. Seven of the 27 ruling entries reviewed confirm the menace
interaction. The reviewer found no engine defect and identified a timing
gap in the tests.

A separate author froze seven scenarios using printed text, rules and the
public interface before reading production code. The author then mapped
faults without reading the tests or previous plans. The largest-group fault
extends the mixed-attacker case to five blockers to avoid a tie. The
original test file and scorer hashes were verified before and after scoring.

| Independent fault | Failed checks out of 14 | Example witness |
| --- | ---: | --- |
| Count all assignments against each attacker | 3 | Split declaration |
| Check only the largest group | 1 | Generated attacker order and blocker counts |
| Apply a battlefield-wide cap | 2 | Exhaustive model |
| Let menace override the limit | 1 | Exhaustive model |
| Look up the limit on the blocker | 13 | Named card pair |
| Keep only the last source's limit | 1 | Shared blocker on two copies |

The two agents used the same model in separate contexts. The six faults
provide a second author's sample within the same mechanic. The score
cannot estimate a defect rate across Vintage.

Run both independent plans after compiling the test build.

```sh
for plan in combat layers; do
  python3 scripts/vintage_mutations.py "$(mktemp -d)" --plan "scripts/vintage_independent_${plan}.json"
done
```

After scoring, four new tests pin separate blockers on identical attackers,
an idle source alongside restricted defenders, a larger unrestricted group
beside an illegal pair, and gaining the limit after declaration. The timing
test injects a continuous effect between public actions, verifies that the
limit is active and checks that both blockers still deal damage. The ten
card tests now try all three singleton choices and a triple.

### Verification after review

All 18 focused checks passed. The revised suite detected all six independent
faults and all seven original faults. The mixed-group and last-source faults
now each have two witnesses. The bounded model remains the only witness
against letting menace override the restriction. Keep the model alongside
the generated property and named examples for interacting combat rules.

The full seed 17 rerun with five concurrent cases passed 2,242 checks
including five properties in 217.6 seconds. Formatting and strict Credo
passed. This review changed tests, fault plans and documentation only.
The engine and Oracle checkout match the original trial.

## Verification of the original trial

The recurring corpus passed 269 checks. Seed 17 passed 2,238 checks
including five properties in 260.9 seconds with five concurrent cases.
One earlier run under contention timed out parsing scenarios. The same
gate passed alone in 17.3 seconds and in the repeat with the default
timeout. Both mutation runs recorded the same assertion witnesses.
Formatting, strict Credo on the changed sources, template checks, compiler
manifest and coverage checks passed.
Oracle passed 27,603 cases with no failures or blocked cases. All 160 pending
cases and their reasons matched the prior batch.

Local run artifacts are under `data/runs/vintage-pilot/mechanics-01` in
the workspace. The `handoff` directory contains the 19 printed lines, rules
and helper interface for a separate author. The `meaning` directory holds the
review dump. See the [scorecard](vintage-scorecard.md).
