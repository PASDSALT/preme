# Local reasoning in PREME

Card expansion is paused. The immediate priority is to make individual
rule decisions understandable and verifiable without running a game.
Keep the independent Oracle and the full engine tests for interactions.

## Start here

From a clean checkout with Elixir installed, run

```sh
elixir scripts/architecture/local_rules.exs
```

The script loads the listed source files directly. It needs no Mix build,
card snapshot, Oracle checkout or application startup. The same ExUnit
tests run under `mix test`. Keep tests that construct games outside the
three directories the script loads.

For a rule change, identify which function decides the result, which
facts it reads, and when those facts were observed. Give the rule a
contract in ordinary data. Put board lookups in the caller. Put prompts,
pauses, event application and saved callback names in the coordinator.
A shared decision can be evaluated again when a player leaves or an
object moves. Reusing stale results can be as wrong as having two
implementations.

## First boundaries

| Question | Decision owner | Information outside the decision |
| --- | --- | --- |
| Which creatures assign in this step? | [DamageStep](../../lib/preme/combat/damage_step.ex) | [Damage](../../lib/preme/combat/damage.ex) snapshots first and double strike before filtering for positive power. |
| How much more damage would be lethal? | [Trample.required/4](../../lib/preme/combat/trample.ex) | The caller supplies toughness, marked damage, other hits and the next source's deathtouch. |
| Should the player divide damage? Is the answer legal? | [DamageAssignment](../../lib/preme/combat/damage_assignment.ex) | Damage supplies possible support when offering a choice and actual distributions, including forced hits, when validating it. Combat owns prompt IDs and callbacks. |
| Could another block satisfy more requirements? | [BlockRequirements.satisfied?/3](../../lib/preme/combat/block_requirements.ex) | Combat checks pair eligibility, company restrictions, limits and the proposed declaration first. The search receives weights, minimum group sizes, capacities and eligible IDs. |
| Who deals noncombat damage to whom, and in what order? | [DamagePlan](../../lib/preme/effects/damage_plan.ex) | [NoncombatDamage](../../lib/preme/effects/noncombat_damage.ex) resolves expressions and live references. VM distinguishes skipping an instruction from completing a batch, even an empty one. |
| Which dependency groups can be applied next? | [DependencySolver.sink_scc_keys/2](../../lib/preme/layers/dependency_solver.ex) | Layers determines graph edges and breaks ties. |

### Why the distinction between possible and actual hits matters

A 1-power attacker with trample and deathtouch shares a 4-toughness
blocker with an ordinary 2-power attacker. The original offer calculation
reduced lethal to one and then subtracted the other attacker's two.
It prompted for a choice even though assigning the one point to the
defender would leave the blocker short of lethal. Subtract ordinary hits
first. A source with deathtouch must assign a positive amount to count.

The [public regression](../../test/preme/batch_t_review_fixes_test.exs)
checks that combat advances without this prompt. The [local tests](../../test/preme/combat)
compare the offer and the accepted answers with enumerated divisions.
They also check an attacked planeswalker separately from a blocking creature.

## What the small tests establish

| Model | Bound and independent check |
| --- | --- |
| Lethal damage | 11,200 combinations of toughness, marked damage, two supporting hits and three deathtouch flags. Enumerate the first sufficient extra hit. |
| Single blocker | 1,600 combinations of positive power, toughness, marks, supporting damage and deathtouch. Enumerate every split between blocker and defender. |
| Mandatory blocks | 4,096 two-attacker, two-blocker inputs. Enumerate legal subsets for each attacker and compare the maximum weight against the optimized search for each submitted declaration. |
| Strike timing | All 16 transitions between the four combinations of first and double strike. |
| Layer dependencies | All 4,096 directed graphs on four labeled vertices without self-edges. Check reachability in both directions independently of the production graph algorithm. |
| Noncombat damage | Check 768 share and target combinations, source and player ordering, and fight powers from −2 through 5. [VM tests](../../test/preme/noncombat_damage_test.exs) check the resulting events on a board. |

These bounds say nothing about whether a trigger took the right snapshot,
a replacement was applied twice, or a cancelled payment retained its
prerequisites. Pair local tests with observable engine outcomes. For
interruptible actions, compare the next decision and events as well as
the immediate state. Use [the branch helper](../../test/support/branch_helper.exs)
and the [release checks](../../README.md#engineering-and-regression-checks).

### Replay the VM extraction

With the full checkout and the original public commit available locally,
run the following from the repository root.

```sh
MIX_ENV=test mix run scripts/architecture/damage_parity.exs
```

This compares the VM at `f2a9fa7` against the current implementation using
the same current supporting modules. It checks complete results for three
active players, 64 target subsets, four amounts and five instructions.
The 3,840 calls per VM include repeats because division and fight ignore
the amount. All cases resolve synchronously. For moved targets, run
`mix preme.mutations tmp/recipient --plan scripts/vintage_damage_recipient_faults.json`.
This plan now owns the `damage_old_id` edit from the cycle 43 history plan.

## Remaining work

1. **Combat declarations.** Separate pair eligibility from whole-declaration
   constraints. Check the composition of menace, company restrictions,
   blocking limits and multiple mandatory attacks against enumeration.
   The weighted solver alone cannot establish that its inputs are feasible.
2. **Effect execution.** Use the damage example to separate counter changes
   and zone movement from VM control flow. Preserve the distinction between
   original divided targets and references that follow a moved object.
   Verify lexical event capture across a replacement prompt.
3. **Casting and activation.** Enumerate transitions for announcement,
   payment, interruption, departure and cancellation. Specify when each
   decision locks and when it must be refreshed. Keep saved callbacks
   compatible while moving decisions out of Stack.
4. **Partial rollback.** Compare retained activations against replay on
   small histories with refunds and repeated changes. Record prerequisites
   at the time of payment. Check dependency closure before changing the
   representation of undo information.
5. **Events and triggers.** Make occurrence grouping, observer identity and
   pre-event versus post-event facts explicit for simultaneous batches.

Before resuming expansion, review evidence from those boundaries together.
Can a reviewer find one owner per decision? Can the local suite run without
a card store? Do independent models detect seeded mistakes? Can the same
public tests run before and after the extraction? Track missed analogous
paths and changes required outside the owner. File sizes alone cannot
answer those questions.
