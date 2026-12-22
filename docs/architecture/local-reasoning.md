# Local reasoning in PREME

Card expansion is paused. The immediate priority is to make individual
rule decisions understandable and verifiable without running a game.
Keep the independent Oracle and the full engine tests for interactions.

**Current checkpoint.** [Cycle 66](cycle-66.md) (Phase B) closed
multiplayer departure, rollback/undo, nested recording attribution, and
CR 616.1 pausable-replacement gaps: unified `Triggers` target/division
announcement onto `TargetPlan`/`TargetAnnouncement` (decoupling
`TargetAnnouncement` from `Stack` and cutting the largest SCC from 28
to 27 files), extracted `EventPipeline.CompoundMove` as a standalone
rule, retired `Replacements.replace_one/2` in favor of pausable
`EventPipeline.Batch` sub-batches (including lazy multi-draw deferral
and Cascade), completed Stage-1 departure refresh and finite
prevention-shield split re-evaluation, fixed `Combat`, `LibraryActions`,
`FaceDown`, and zombie `Announcement` departure handling, resolved
nested `Playtest.Session` rollback attribution and `Cancellation.cast`
prompt interruption, and extended `UndoDiff` with phased-in,
`ReplacementEffect`, `:timestamp`, and full `GameObject`/`Meta`
coverage backed by an AST field-partition ratchet. The
[current report](health-54361df.md) lists 55 standalone rule files
(plus 2 shared leaf support files), 74 compile edges, `27, 11, 4`
mutually dependent groups, and 100% `@spec` coverage (`53 / 53`) on
selected public APIs.

**Earlier checkpoints.** [Cycle 65](cycle-65.md) (Phase A) closed
correctness and drift bugs across determinization (`SpecialActions`,
multi-seat VM guards, nested prompt recursion, `EventPipeline`
replacement/split/moved-OID guards), `IR.EffectScope`, `IR.Validator`,
`Triggers.Definition`, `Templates.Matcher`, `Stack.CostFeasibility`,
`Prompt.PaymentSpec`, `Projection` redaction, scoped cancellation, and
`Playtest.Reproducer`, and added three AST-backed exhaustiveness
ratchets ([report](health-4eab29a.md)). [Cycle 64](cycle-64.md) moved prompt
description onto `Projection`, enforced one-way view boundaries
(returning the largest mutually dependent group from 47 to 28 files),
unified face-down base characteristics, auto-payment answers and IR
scope boundaries, moved determinization checks to continuation owners,
made simultaneous derived sub-batches cleanly resumable, scoped nested
announcement cancellation checks, and cleanly re-baselined the release
snapshots ([report](health-6fe8fff.md)). [Cycles 61–63](cycle-63.md)
followed repeated decisions inside functions and tables
([report](health-742407d.md)).
[Cycles 56–60](cycle-60.md) addressed all 12 policy
overlaps identified by the [decision ownership audit](decision-audit.md).
See [competing payments and independent review](cycle-54.md),
[turn-face-up costs](cycle-50.md),
[prevention, payment and targeting](cycle-49.md),
the [audit](cycle-48.md), [trigger domains](cycle-47.md) and the
[pre-audit report](health-a6fd47e.md). Compare the [pre-review report](health-8f94e7d.md)
and the [initial report](health-587a0b1.md). Use the
[review questions](decision-review.md#questions-for-an-independent-review)
and read the [independent findings and repairs](decision-review.md#independent-review-of-1035a71).
Trigger observations and occurrence ordering now have local witnesses.
The [driver contract](engine-api.md#driver-guide) covers partial rollback
and the first private decision in simultaneous scry and surveil batches.

## Start here

Use the [complexity checks and review questions](complexity.md) for each
extraction. Keep the reasoning evidence next to the decision owner.

From a clean checkout with Elixir installed, run

```sh
elixir scripts/architecture/local_rules.exs
```

The script loads the listed source files directly. It needs no Mix build,
card snapshot, Oracle checkout or application startup. The same ExUnit
tests run under `mix test`. Keep tests that construct games outside the
directories the script loads.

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
| Which attacks can be declared? | [AttackDeclaration](../../lib/preme/combat/attack_declaration.ex) | [Attacks](../../lib/preme/combat/attacks.ex) reads the board and builds fresh target lists. Use the plan for both the prompt and validation. |
| Can one creature block another? | [BlockPair](../../lib/preme/combat/block_pair.ex) | Check protection first, then [Evasion](../../lib/preme/combat/evasion.ex), then continuous restrictions and landwalk. |
| Does the declaration satisfy group restrictions? | [Blocks](../../lib/preme/combat/blocks.ex) | Check eligible creatures, assignment shape, pair restrictions, [company](../../lib/preme/combat/company.ex), limits and menace before scoring requirements. |
| Which creatures assign in this step? | [DamageStep](../../lib/preme/combat/damage_step.ex) | [Damage](../../lib/preme/combat/damage.ex) snapshots first and double strike before filtering for positive power. |
| How much more damage would be lethal? | [Trample.required/4](../../lib/preme/combat/trample.ex) | The caller supplies toughness, marked damage, other hits and the next source's deathtouch. |
| Should the player divide damage? Is the answer legal? | [DamageAssignment](../../lib/preme/combat/damage_assignment.ex) | Damage supplies possible support when offering a choice and actual distributions, including forced hits, when validating it. Combat owns prompt IDs and callbacks. |
| Could another block satisfy more requirements? | [BlockRequirements.satisfied?/3](../../lib/preme/combat/block_requirements.ex) | Blocks supplies the proposed counts, weights, group sizes, eligible IDs and capacities. Include optional attackers when a blocker needs company. |
| Who deals noncombat damage to whom, and in what order? | [DamagePlan](../../lib/preme/effects/damage_plan.ex) | [NoncombatDamage](../../lib/preme/effects/noncombat_damage.ex) resolves expressions and live references. VM distinguishes skipping an instruction from completing a batch, even an empty one. |
| Which counter kinds and amounts apply? | [CounterPlan](../../lib/preme/effects/counter_plan.ex) | [Counters](../../lib/preme/effects/counters.ex) resolves recipients and builds events. [Division](../../lib/preme/division.ex) looks up original tagged shares for both counters and damage. |
| Can we offer a move? Who controls the result? | [ZonePlan](../../lib/preme/effects/zone_plan.ex) | [ZoneMove](../../lib/preme/effects/zone_move.ex) checks live players and source zones, follows tracked references and builds events. Mandatory moves may reposition within a zone. |
| Which earlier targets must survive a departure? | [TargetPlan](../../lib/preme/stack/target_plan.ex) | [TargetAnnouncement](../../lib/preme/stack/target_announcement.ex) checks prior slots against the current board and builds questions for spells, activated abilities and triggers (without depending on `Stack`). `Stack` and `Triggers` each commit answers and own cancellation/removal. |
| How does a compound event lower to a `MoveZone`? | [CompoundMove](../../lib/preme/event_pipeline/compound_move.ex) | `Replacements` and `EventPipeline` share the six compound `MoveZone` builders (`PlayLand`, `DiscardCard`, `DestroyPermanent`, `CounterStackObject`, `SurveilCompleted`, `DrawCard`) so Stage 1 and Stage 2 never drift. |
| Is this division valid? | [Division](../../lib/preme/division.ex) | Targeting delegates allocation checks. Effects supply surviving references at resolution. Retargeting has separate positional rules in Targeting. |
| Which hits may share a shield automatically? | [PreventionSplit](../../lib/preme/replacements/prevention_split.ex) | Compare live hits before execution. Translate allocation indices back to plan items. |
| Can a turn-face-up cost be paid by the engine? | [TurnFaceUpCost](../../lib/preme/turn_face_up_cost.ex) | Check the supported forms after spell syntax. The same object categories control reservation and prompts. |
| What are a face-down object's base characteristics? | [FaceDown](../../lib/preme/face_down.ex) | `Stack` uses `:cast` (ward `{2}` on `:disguise` only); `Layers.Base` uses `:permanent` (ward `{2}` on `:disguise` and `:cloak`). |
| Which auto-payment answer policy applies? | [Stack.PaymentAnswer](../../lib/preme/stack/payment_answer.ex) | `Stack`, `SpecialActions` and `Effects.VM` share `:auto_pay`, `{:auto_pay, :auto \| :lands_only}` and `:auto_pay_x`; optional payments also accept `true`. |
| Which IR subtrees cross an ability scope boundary? | [IR.EffectScope](../../lib/preme/ir/effect_scope.ex) | Classifies `:nested_ability`, `:isolated` and `:transparent` subtrees; `TargetSpec`, `IR.TriggerReferences`, `Triggers.EventObject`, `Templates.Matcher` and `Characteristics` each apply their own policy over `classify/1`. |
| What consumes a card in hand? | [HandPlan](../../lib/preme/stack/hand_plan.ex) | Reserve distinct discards and allow reuse across reveals. Pay random costs last. |
| Which targets can share a slot? | [TargetGroup](../../lib/preme/stack/target_group.ex) | Targeting gathers zone and controller keys for the relevant instant. |
| Can fixed taps and crew both be paid? | [TapPlan](../../lib/preme/stack/tap_plan.ex) | CostDemands supplies the pending offer and remaining demands. Matching assigns each permanent at most once. |
| Must an ability source survive payment? | [PaymentSource](../../lib/preme/stack/payment_source.ex) | PaymentConstraints reserves the object. ActivationCost checks its existence and controller again after mana abilities and on departure. |
| Can payment resume or a snapshot be restored? | [PaymentRecovery](../../lib/preme/stack/payment_recovery.ex) | Announcement supplies reachability checks. ManaRollback tests retained activations. [Cancellation](../../lib/preme/stack/cancellation.ex) restores the announcement and reports the reversal. |
| Which activations survive a partial rollback? | [RollbackPlan](../../lib/preme/stack/rollback_plan.ex) | ManaRollback checks each candidate against [ObjectDependencies](../../lib/preme/stack/object_dependencies.ex), [ResourcePlan](../../lib/preme/stack/resource_plan.ex) for life and energy, and [ManaReplay](../../lib/preme/stack/mana_replay.ex) for mana. |
| Can a recorded payment spend the same units? | [ManaUnits](../../lib/preme/mana_units.ex) | ManaPool subtracts the allocation. ManaUnits matches spent units and verifies that the remaining counts still cover the unspent special units. |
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

### Why blocking restrictions must apply to the search

Two flying attackers each have to be blocked if possible. A third attacker
has menace. The only flying blocker can block twice but cannot block alone.
The second blocker can block only the creature with menace. The best legal
declaration puts both blockers on the menace attacker and the flyer on
one of the two mandatory attackers. Either choice is legal.

Checking the two requirements independently let the same spare block
supply company twice. That made both legal declarations fail. The
[regression](../../test/preme/vintage_company_test.exs) exercises both
choices through the engine. The search now carries the identity of a lone
restricted blocker and its assignments until a second blocker joins.
Before accepting a higher score it checks whether any legal companion
can still join, including against an optional attacker.

A prompt's `eligible_blockers` field remains a partial hint for drivers.
It covers selected restrictions. Always validate the whole answer.

## What the small tests establish

| Model | Bound and independent check |
| --- | --- |
| Lethal damage | 11,200 combinations of toughness, marked damage, two supporting hits and three deathtouch flags. Enumerate the first sufficient extra hit. |
| Single blocker | 1,600 combinations of positive power, toughness, marks, supporting damage and deathtouch. Enumerate every split between blocker and defender. |
| Attacks | 9,216 two-creature configurations. Score all choices across two players, a planeswalker and declining to attack. Compare every answer and the offered targets with the best legal attacks. |
| Evasion | 98,304 combinations of attacking and blocking keywords, shadow exceptions, power, colors and artifact status. Check the first rejection reason. |
| Company | 4,096 boards with two weighted demands and optional menace, plus 36 cases varying mandatory menace and a one-blocker limit. Compare complete declarations by blocker against the solver's search by attacker. |
| Mandatory blocks | 4,096 two-attacker, two-blocker inputs. Enumerate legal subsets for each attacker and compare the maximum weight against the optimized search for each submitted declaration. |
| Strike timing | All 16 transitions between the four combinations of first and double strike. |
| Layer dependencies | All 4,096 directed graphs on four labeled vertices without self-edges. Check reachability in both directions independently of the production graph algorithm. |
| Noncombat damage | Check 768 share and target combinations, source and player ordering, and fight powers from −2 through 5. [VM tests](../../test/preme/noncombat_damage_test.exs) check the resulting events on a board. |
| Counters | Enumerate 125 three-kind inventories and 125 triples of entry amounts with a repeated kind. Check tagged identities and missing shares. |
| Movement | Check 36 combinations of owner, chooser and effect controller under each control mode, 25 zone pairs per object kind, and three rotations of owner order. |
| Announcement | For each of two action types, enumerate 27 combinations of unanswered, empty and selected slots. Verify the earlier choices visible at each step, division order and distinct recipients. |
| Division | Compare 486 pairs of proposed shares against positive integer splits of totals one through six. Check every surviving subset of each valid pair. |
| Prevention | Two hit amounts from one to four, all capacities through total plus one, allocations from −1 to five per hit. Check sparse answers and stable indices. |
| Zone entry | Check 784 combinations of owner, origin, destination, types and controller loss. Test chosen faces and same-zone identity through the adapters. |
| Target references | Check order and membership on 4,096 nested filter and slot set combinations. |
| Cost limits | Compare three validation contexts on 64 subsets of six cost families, with single and repeated elements in both repeated orders. |
| Life payments | Compare 324 balance, reservation and amount combinations, including zero at negative life. |
| Hybrid mana | Compare both symbol forms through multiplicity five with independently counted units. Check duplicate payments through ManaCost and ManaPool. |
| Hand costs | Enumerate all 512 triples of candidate pools for two discards and one reveal over three cards. Check feasibility and two first choices. |
| Target groups | Check 512 assignments of four keys across two constraints, including missing values. Compare maximum size, incremental admission and one target at resolution. |
| Battlefield departures | Check all 512 triples of pools over three IDs against complete assignments. |
| Counter removal | Check 6,912 plans over three object and kind pairs against enumerated allocations. |
| Tap and crew | Compare feasibility and both first answers with 32,000 brute-force plans over three objects. Check every subset for 750 crew offers. |
| Payment source | Enumerate 2,744 ordered triples of 14 cost elements. A control requirement takes precedence over mere presence, which takes precedence over last known information. |
| Payment recovery | Check six combinations of old and new payment feasibility and 96 combinations of retained activations, reversibility and departure. |
| Rollback selection | Compare 64 possible dependency graphs of four ordered activations and all 16 keep requests with a separate recursive search for prerequisites. Check interrupted groups and snapshot suffixes separately. |
| Life and energy | Compare 8,640 combinations of three action histories, initial balances and retained subsets with a running balance after each payment and gain. |
| Object dependencies | Check 48 restoration histories and 3,200 combinations of production, subsequent use and retention. |
| Mode offers | For 140 configurations, enumerate valid answers independently and check availability, validation and printed order. |
| Cast answers | Check eight three-plan name assignments and all eight subsets of a three-option cost list. |
| Simultaneous damage | Check [5,832 triples](cycle-46.md) for source, recipient and pair totals, constituent hits and ordering. |
| Trigger domains | Check the 39 registered tags, 64 block relations, pre-departure controller groups and repeated time removals. |
| Trigger observation | Check controller and owner in four passes with stored or missing last known information. |
| Overlapping alternatives | Check 2,197 triples of match arms against independently numbered subjects with varying payloads. |
| Recorded mana units | Check 144 combinations of requested units and remaining counts. Also vary tags, restrictions and snow status independently. |

These bounds say nothing about whether a trigger took the right snapshot,
a replacement was applied twice, or a cancelled payment retained its
prerequisites. Pair local tests with observable engine outcomes. For
interruptible actions, compare the next decision and events as well as
the immediate state. Use [the branch helper](../../test/support/branch_helper.exs)
and the [release checks](../../README.md#engineering-and-regression-checks).

### Replay the combat extraction

Run the comparison in a fresh process from a checkout containing
`1a0a6c4`. It replaces the coordinator in that process only.

```sh
MIX_ENV=test mix run scripts/architecture/declaration_parity.exs
```

The 480 boards each exercise two prompts, 12 attack replies and 28 block
replies. Compare the complete return values, including rejected answers,
continuations, game states and events. The historical coordinator already
includes the company correction and uses the same current solver. Use
the independent model and public regression above to test that correction.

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

### Replay counter and movement decisions

```sh
MIX_ENV=test mix run scripts/architecture/movement_parity.exs
```

Run in a fresh process. The script reloads VM and OptionalAction from
`c5c36f4` under their original names so the engine resumes each version's
own callbacks. It compares 864 traces across three active players, 16
target subsets, two reply policies and nine operations. Both versions
share today's engine services. This checks compatibility within those
cases. The earlier [token fix](../../test/preme/move_resolution_test.exs)
has separate tests because it intentionally changed the prompt sequence.

The [replacement test](../../test/preme/vintage_proliferate_review_test.exs)
checks that a lexical binding captures the events before and after a
replacement choice exactly once, excluding the preceding instruction.
The proliferate and renown mutation plans now separate edits by source
module so losing a continuation and placing counters incorrectly can
be tested independently.

### Replay saved target choices

```sh
MIX_ENV=test mix run scripts/architecture/target_parity.exs
```

This script temporarily replaces three modules inside its process. Run
it on its own. It saves 152 checkpoints using Stack, Targeting and
Prompt.Announcement from `fbfe2ce`, restores the compiled modules, checks
that they generate identical checkpoints, then answers the old prompts.
The 910 outcomes cover legal choices, invalid replies, cancellation and
each player's concession. The two synthetic actions each have two
player-target slots, a division of three and an unpaid mana cost.
This comparison shares engine services across versions. It does not
exercise every target predicate or payment mechanism.

The [departure tests](../../test/preme/target_announcement_test.exs)
pin the decision independently. A chosen player leaving during division
cancels the announcement. During mana payment the same departure keeps
the chosen targets and shares. The [target plan](../../scripts/vintage_target_plan_faults.json)
and [division](../../scripts/vintage_division_faults.json) mutation plans
check seven and five seeded faults respectively.

## Announcement refresh in Stack

When another player leaves during an announcement, today's behavior
spans [Announcement](../../lib/preme/prompt/announcement.ex),
[Stack](../../lib/preme/stack.ex) and
[PaymentResume](../../lib/preme/prompt/payment_resume.ex).
The table describes the current implementation. Target selection and
division now share one path for spells and abilities. Other rows still
need independent transition tests.

| Pending decision | Preserve | Recompute |
| --- | --- | --- |
| Spell mode or casting plan | Origin object, face and permission options | Available plans with the spell restored to its original zone on the current board |
| Activation mode | Ability and source | Mode choices |
| Targets | Earlier selections in slot order | Validate earlier slots, then rebuild the current question |
| Division | Chosen targets and pending allocation question | Validate earlier slots while the question is pending |
| Additional cost choice | Earlier answers | Put this choice back at the front of the remaining choices |
| Object costs | Already selected cost events whose objects still exist | Feasibility of the unpaid suffix including the current cost |
| Mana payment | Announced targets even if one has left | Source availability, pool and applicable payment options |

The refreshed question keeps its ID. A casting plan that disappears
leaves an unused slot. A newly available plan gets a fresh slot. Rebuilding must not emit the original
events twice. A failed check routes through the original cancellation
callback. Test the special case of a payment shortfall separately.
If the player can still reach payment, a shortfall that already prevented
commitment before departure can leave the window open. Losing the
required source is a separate failure. Departure of the player answering
the prompt follows a different path through `Stack.handle_player_departed/5`.

### Interrupted payments and cancellation

```sh
MIX_ENV=test mix run scripts/architecture/payment_parity.exs
mix test test/preme/payment_{departure,replay}_test.exs
```

[Checkpoint replay](../../scripts/architecture/checkpoint_replay.exs)
loads the previous implementation in a fresh process. The payment replay
uses `dd865a1` and compares 104 prompts and 680 responses, covering
activation, casting, foretell, nested color choice, retention and
concession. The fixture uses borrowed permanents to distinguish losing
the source of an ability from losing the only way to pay for it.

[Departure tests](../../test/preme/payment_departure_test.exs) check
three timings across twelve boards. Finishing the nested choice can
supply the missing mana. It cannot restore a required tap source.
Cancelling an inner choice can cancel the outer action as well. Each
cancelled action reports its own reversed activations.

[Forward replay](../../test/preme/payment_replay_test.exs) starts at
the original board and activates only the sources expected to survive.
It compares players, objects, zones, priority, pending prompts and the
order of reported reversals. The 240 independent cases vary the order,
retained subset and timing of a bystander's departure. Another 64 cases
use a colorless to blue to green chain and an unrelated red source.
The test computes that chain's prerequisites directly. It does not
compare internal allocation counters or represent every mana restriction.

### Partial rollback

```sh
MIX_ENV=test mix run scripts/architecture/rollback_parity.exs
mix test test/preme/{mana_replay,payment_replay}_test.exs
```

RollbackPlan tries removing the newest activation first. For example,
if two earlier sources produced ordinary red mana, keeping a filter
that spent one red can allow the newer producer to be undone. A producer
activated after that payment cannot fund it. An interrupted parent is
reconsidered after its children, with all of its parts removed together.

Check each candidate in chronological order. A payment immediately
refunded can have zero net cost and still require a positive starting
balance. Life and energy use the maximum shortfall observed at a payment.
Mana replay checks the tap gains, initial payment, payments during
resolution and final gains in order. Older checkpoints with no exact
unit record still check the recorded tags and effects.

The forward tests now cover another 96 histories with interchangeable
mana, 32 with a restricted source and 48 with repeated refunds. These
bring the total to 480. Separately, the checkpoint comparison against
`f32b19f` covers 48 saved questions and 224 cancellation responses.
That comparison detects behavioral drift. The forward tests establish
the expected survivors independently for the cases they cover.

## Driver contracts

The [engine API](engine-api.md) now exposes structured attempts, shared
automatic decisions, viewer facts, prompt and combat offers, sampling,
store identity, mechanical features and rollout helpers. The engine tests
compare Runner and the stepper on one seeded game. Downstream drivers
should verify their own traces before replacing their loops.

## Remaining work

The five [audit priorities](decision-audit.md#refactoring-order-and-acceptance-checks)
have regression checks. Before expansion, review a small sample of real
card definitions against the inventory without adding cards. Focus on
cases where earlier filtering can suppress an otherwise legal option or
where a second observation can retain stale facts. Keep the grammar
boundary and the random discard limit explicit.

The [cycle 48 audit](cycle-48.md) led to three local owners and a
[departure comparison](cycle-49.md#departure-and-layers). [Cycle 50](cycle-50.md) aligned
turn-face-up cost validation with the special action payment path.
[Cycles 51–54](cycle-54.md) aligned departure and counter assignments and
closed two gaps at spell cost lock and mana activation. Keep the following
checks in place.

1. **Rollback.** Keep the bounded dependency models and cancellation
   comparisons when changing undo storage. Check shared changes and
   restoration order on sampled branches.
2. **Casting and activation.** Mode availability and answer decoding now
   have local owners. The [announcement tests](../../test/preme/announcement_refresh_test.exs)
   cover departures before and after a plan locks, lost alternatives and
   cancellation when a required mode becomes impossible. Preserve those
   checks while moving the remaining cost feasibility decisions.
3. **Events and triggers.** Use the [domain inventory](cycle-47.md) and
   [observation table](decision-review.md#trigger-observers-and-overlapping-events).
   For any new combination, identify the occurrence unit and payload.
   Exercise the validator and check the accepted case through Collection.
4. **Driver coverage.** Extend custom prompt formats as their rule owners
   move. The first seat can sample simultaneous scry and surveil. Further
   sampling after a private decision needs an explicit model for earlier
   choices. Profile real search workloads before considering optional
   presentation shortcuts.

Before resuming expansion, review evidence from those boundaries together.
Can a reviewer find one owner per decision? Can the local suite run without
a card store? Do independent models detect seeded mistakes? Can the same
public tests run before and after the extraction? Track missed analogous
paths and changes required outside the owner. File sizes alone cannot
answer those questions.
