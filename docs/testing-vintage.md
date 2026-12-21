# PREME testing standard for Vintage changes

Use a pinned pool and report four separate outcomes for every batch.
1. **Compilation** records the Oracle IDs, layouts, faces and IR fingerprints.
2. **Meaning** records an independent comparison of every changed ability with its Oracle text.
3. **Behavior** records what was observed through public actions, including failures, unexercised branches and blocked setups.
4. **Interactions** record which combinations of rules, choices, orders and retained costs were checked against independent expectations.

A card can compile while any of the other columns remains unknown. A successful cast alone does not establish the effect. Do not count skipped prompts, cancelled casts or unsupported faces as passing behavioral checks.

## Operating cycle

Use the [scorecard](vintage-scorecard.md) to track completed cycles. Start
from the last merged PREME and Oracle revisions in separate worktrees.
Pin the card snapshot and run the coverage report before selecting work.

Generate a fresh planning report from the current library.

```sh
out="$(mktemp -d)"
MIX_ENV=test mix preme.coverage --pool vintage --diff --jsonl "$out/pool.jsonl"
mix preme.candidates "$out/pool.jsonl" --top 30
```

The first column counts distinct cards whose only unmatched family is
the one listed and whose layout, symbols and stats are supported. The
second counts all affected cards. The script groups positive trailing
keyword numbers. Confirm the proposed pattern matches each printed form
before estimating effort. Use `--top 0` to include families with zero
immediate completions.

### Rank reusable components

Generate the combined JSONL report above on the same revision and template
library as the planner. Older exports lack the face-level `spell_card` flag.
The default family ranking still accepts them.

```sh
mix preme.candidates "$out/pool.jsonl" --structural --top 30
mix preme.candidates "$out/pool.jsonl" --structural --kind condition --top 10
mix preme.candidates "$out/pool.jsonl" --structural --json --top 0 > "$out/components.jsonl"
```

The planner changes one fragment in a copy of each unmatched paragraph
and asks the matcher for a unique interpretation. Filter with `--kind` to
compare candidates within one category.

| Kind | Diagnostic change |
| --- | --- |
| trigger | Substitute a supported enters trigger, preserving a simple intervening condition |
| cost | Substitute a tap cost |
| condition | Remove an intervening if |
| restriction | Remove a trailing activation limit or condition |
| subject | Substitute a simpler target or group |
| effect | Replace one sentence with scry, preserving the remaining sentences |
| wording | Try a shorter pronoun for a card, creature or permanent reference |

**Estimated cards** must have no layout, symbol or stat blockers. Every
unmatched paragraph on the card must pass a probe for the same component.
**Affected cards** include every distinct card where the planner tried
that component, including failed probes and blocked cards. Rows overlap.
For example, a search effect and a change to its pronoun can cover the
same IDs. Never sum estimates across rows.

Template examples come from the substituted paragraph. Predicate slots
show where the same condition language parses today. Check timing and
referents before sharing a predicate between contexts. Intervening
conditions must hold at trigger time and again at resolution. Activation
conditions are checked when activating. The planner cannot establish
those behaviors. Simple text boundaries can also miss compound phrases,
absorb a qualifier or select the wrong object in a quoted ability.

With `--json`, each line gives the mode, component, kind, sorted Oracle
ID lists (`cards` and `affected`), template IDs and predicate slots. Compare
ID sets, since the same total can hide different cards.

Once you have a proposal outside the template directory, run

```sh
mix preme.candidates --proposed "$out/proposed.yaml" --json --top 0
```

This runs a fresh Vintage dry run against the current library. It refuses
to report confirmations on failure or changes to previously matched IR.
Each newly compiling card appears once under the complete set of proposed
template IDs used in its newly matched lines, including nested and subject
templates. Joint dependencies stay together. Here `affected` covers cards
with new matches in that group, including cards with remaining blockers.
Use `mix preme.dry_run` for detailed diagnostics and IR review. Engine
changes still require a separate before/after coverage comparison.

### Select and verify a batch

1. Rank missing abilities by whole cards they could complete. Count a card
   once, discount other unmatched lines and layout blockers, and verify
   estimates with the dry run. Also identify a shared engine capability
   that would unblock later work. Record the next such candidate if this
   cycle only extends existing wording.
2. Size the cycle by its highest risk. Aim for 2–3 related batches of
   reusable mechanics, 3–5 small wording extensions or one subsystem
   change. Keep each batch independently testable. Update the measured
   baseline only after comparing old and new fingerprints.
3. From cycle 26, follow the [real defect protocol](vintage-detection.md).
   Register each first complete candidate before running planned tests.
   Preserve its revision and results, including failures. Exercise
   interactions across batches and with older cards.
4. Have independent reviewers evaluate meaning and behavior as described
   below. Run their faults against the frozen suite first. Retain failures,
   add minimal regressions and score the same edits again.
5. Record a short retrospective. Explain what the tests missed, why the
   new checks distinguish it, and any surviving edits. Change shared
   testing practice when the failure can recur across mechanics.
6. Apply the release criteria below. Fast-forward Oracle first, then PREME
   with the exact Oracle revision pinned. Check both main branches and
   regenerate the remaining work list for the next cycle.

Every fifth completed cycle, revisit a seeded sample of older cards,
exercise old and new mechanics together, run longer multiplayer games,
and compare engine speed, test duration, maintenance effort and defects
found after merge with previous cycles. Preserve the seeded draw. If
it skips a mechanic, add the first card from that mechanic in the same
seeded order and report the supplement separately. Record the sample,
seeds and observation window even when no issue is found. Report completed
and provisional first-candidate results separately. Compare them with
the [held-out sample](vintage-detection.md#calibrating-injected-faults)
when enough prior evidence exists.

## Choose a tier before assigning work

Classify a change by the riskiest behavior it touches. A one-line template
that changes how choices are made belongs with the underlying mechanic.

| Evidence | Tier 1 · existing template semantics | Tier 2 · reusable mechanic | Tier 3 · engine subsystem |
| --- | --- | --- | --- |
| Example | Another wording of a draw effect | Renown, evolve, modular, blocking limits | Priority, layers, replacement ordering, rollback |
| Fingerprints, independent meaning review, public witnesses, discrimination checks, Oracle scenarios, targeted mutations and historical replay | Required | Required | Required |
| Interaction cases and generated properties | Select by risk | Required | Required |
| Separately authored mutations | Select by risk | Required | Required |
| Independent bounded reference model | Optional | Required for interacting constraints or state transitions | Required |
| Targeted games and independent behavior review | Per batch | Per mechanic | Per subsystem |

For each applicable dimension record a case that would distinguish a plausible
wrong implementation. Mark omissions explicitly. A happy-path example often
accepts several wrong implementations too.

| Dimension | Discriminating question |
| --- | --- |
| Quantity | Can the fixture distinguish exactly N from all, too few and too many? |
| Scope | Is an otherwise similar object outside the affected set still unchanged? |
| Recipient | Would swapping controller, owner, target or opponent change the assertion? |
| Timing | Which observable event or prompt distinguishes before from after? |
| Multiplicity | Do two sources, recipients or events cause the correct number of effects? |
| Identity | Does a new object in the same zone or with the same name inherit stale state? |
| Legality | Does the nearest forbidden choice fail while its legal neighbor succeeds? |
| Persistence | What remains after the source changes, expires or leaves? |
| Interruption | What happens on cancellation, retargeting, lost targets or rollback? |

### Trigger checks from [cycle 01](vintage-cycle-01.md)

For self triggers, run the same event on a second object while the source
remains present. For player choices, separate owner, active player and
trigger controller. Change control again before resolution and assert
which player may respond. Return the source before its old trigger resolves
and verify that the new object does not inherit the old choice. Test the
largest printed quantity even when it only appears on a partial card.
An isolated line can demonstrate a rule but does not earn a complete card.

### Casting checks from [cycle 02](vintage-cycle-02.md)

List each way to start the cast. Include ordinary priority, a granted
permission and a spell or ability offering a cast during resolution.
For each path, compare the offered options with direct attempts. Check
a case where the list must disappear, then add one legal neighbor and
verify the exact list. For split cards make different halves meet
different conditions. All conditions must hold for the same half.

Vary timing, zone owner and payment method separately. Check resolution,
countering, losing the last target and a move to a different zone.
Verify identity across cancellation and retry. For Oracle provenance,
count cited lines across faces in order and run the scenario file through
`mix preme.oracle` to check both behavior and template attribution.

### Repeated events and pending triggers from [cycle 03](vintage-cycle-03.md)

Include these checks in the first draft for triggers with a condition.
Repeat the event on the same object, then on a same-named neighbor.
Queue two instances together and resolve them in both orders. Change
one relevant fact while the trigger waits. Check the resolution event
as well as the final state, especially when the original source leaves.
For counters, include a replacement that reduces placement to zero.
Verify any independent designation separately.

When adding persistent state, load an older save and project both player
views. Include phased-out objects and a current round trip. During the
coverage dry run, look for grants through existing templates and cards
that both grant and have the keyword. Exercise the overlapping instances.

### Choices after replacements from [cycle 04](vintage-cycle-04.md)

Start with two candidates. Make zero, one and then both legal. For a
mandatory single selection, check that zero skips the action, one acts
automatically and two prompt with exactly the legal IDs. Replay every
answer from a saved prompt. Reject an unrelated ID, the wrong player
and multiple answers. A later event check cannot detect every bad prompt.

Where a replacement creates more objects, track which IDs came from this
resolution. Change control before resolution and check separately who
creates the objects, who owns them and who chooses. Repeat the effect
when the source already has an attachment, and after it leaves and returns.
In game replays, pair production and use within the same resolution if a
later action could give the same final board.

### Multiplayer choices from [cycle 05](vintage-cycle-05.md)

Vary the defender and the seat order. With two other opponents, decline
the first and accept the second. Check the complete prompt shape before
reading an option so a missing prompt produces a useful assertion.

For a decision that can span multiple prompts, have a player concede
while their choice is open, after accepting an effect but before the
next answer, and after selecting a destination but before the batch
executes. Check which choices remain, who answers and which commitments
survive. Recheck earlier destinations at execution. Follow each created
ID through damage, early removal and delayed cleanup as applicable.

At the five-cycle review, run the [fixed benchmark](../scripts/vintage_bench.exs)
before and after the change on the same snapshot with the same scheduler
count. Compare action hashes and outcomes before interpreting times.
Record the runner process's BEAM reductions alongside wall time. When
time shifts but reductions stay steady, repeat in reverse order and
profile intermediate revisions before attributing a regression. For
changes to visibility or event processing, compare each player's and
the spectator's filtered events on the same replay. Identical action
logs alone can miss a change in what a player sees.
Keep shared-machine timings separate from release gate results.

### Departing players and trigger orders from [cycle 06](vintage-cycle-06.md)

Vary who leaves. Include the chooser, the affected opponent, the owner
of a borrowed object and an uninvolved player. With repeated choices,
interrupt the first, middle and last answers. Include both a single
effect that expands into several objects and multiple effects waiting
in the same batch. Assert that a departed player receives no further
prompt, and check the remaining effects by controller and object ID.

Interrupt before ordering triggers as well as during target selection.
Leave zero, one and at least two triggers with legal targets. Inspect
the list of trigger IDs and whether each has a unique target, even when
the final resolution looks correct. Submit the answer with the original
prompt ID if the same ordering decision survives. When ordering yields
to a new target selection, require a fresh ID. Repeat with an older card sharing
the ordering code. Keep one game or fixed trace per seat that exercises
the ability and attribute the event to its source when another ability
could cause the same result.

### Repeated draws and replacement choices from [cycle 07](vintage-cycle-07.md)

For a replacement that changes eligibility for the next event, run the
same trace from a turn action and inside a resolving spell. Start just
below, at and above the resource threshold. Vary the number of eligible
sources, including duplicate names. Decline once, then accept. Make a
new source eligible during the first replacement and use it on the
next event. Check object identities, event order, history, triggers
and the next instruction after the batch.

Interrupt a nested choice by removing the owner of a competing effect
while the chooser stays. Leave two effects, then one. Check that a
changed decision rejects the old ID, that a unique mandatory effect
proceeds automatically and that earlier work is delivered once. Repeat
with the same underlying event outside the new mechanic. Track the
cards moved by the effect separately from the resolving spell.

### Casting and cancellation from [cycle 08](vintage-cycle-08.md)

For a new casting permission, compare legal actions with direct cast
requests from the hand, both graveyards, exile and library. Vary timing,
mana color, exact funding and multitype cost objects. Grant a second
permission to the same object and branch at the choice. Check the
projected costs, resources spent, exit zone and which grants remain
after a zone change.

When an independent action forces a payment rollback, verify both the
restored state and the ordered events. A concession stays committed.
Count its event exactly once, whether rollback happens on that action
or after a later answer. Reject any event that still charges the
cancelled cost. In test helpers, assert that an expected prompt or
zone entry exists before reading it. A missing prompt should produce
an assertion witness when a fault deletes that stage.

### Counter transitions from [cycle 09](vintage-cycle-09.md)

Include every printed number in the small model, even when only a partial
card uses it. Put the isolated keyword on a simple permanent in that case.
Try ordinary entry, doubling, rounding down to zero and a second instance.
Check the source with an unrelated counter and a second source that keeps
its own counters.

Distinguish starting empty from losing the last counter. Check the stack
after each change. Remove counters outside upkeep, respond before removal,
then add one after the last-counter trigger is on the stack. Change control
on both sides of that event and counter each trigger separately. For game
replay, count the actual sacrifices for each mechanic in each seat. If one
is missing repeatedly, change the matchup and preserve the original counts.

### Distinguishable choices from [cycle 10](vintage-cycle-10.md)

If two triggers have the same source and wording, can a player tell
which one will affect which object? Run both orders from the same state.
Use two identical tokens, then two creatures with different names. Inspect
the ordering prompt, stack and final choice through the player's view.
Match the displayed object to the object that changes after acceptance.
A trigger ID can distinguish two entries without explaining the choice.
Check the opponent's view too. Remove one endpoint and make sure the
public reference cannot follow it into a hidden zone.

For counter moves, check both endpoints before and after a pending
placement replacement. Distinguish an impossible move from a legal
placement reduced to zero. Reverse replacement order and interrupt
the prompt by removing either player. Track offers, actual decisions
and replayed alternatives separately in game evidence.

### Entry choices and keyword grants from [cycle 11](vintage-cycle-11.md)

Check the entire dry-run delta for nested uses of a keyword. A grant
can complete a card outside the forecast. Exercise printed and granted
instances together, then remove the grantor. Check an excluded token
alongside a token copy with the printed keyword.

Record the choice separately from its observable result. A counter
already on an entrant can disguise a declined addition. A replacement
can reduce a chosen addition to zero. Assert the other consequence
directly, including how long it lasts. For a borrowed card, interrupt
the pending choice by removing its owner while the chooser remains.
Verify that earlier decisions stand and a sibling's choice still works.

### Stack exits from [cycle 12](vintage-cycle-12.md)

Compare two permissions on the same card with the same origin. Check
the payment and destination under each. Try both a counter and a
non-graveyard destination such as returning the spell to hand. Copy the
spell and track which object carries a replacement.

For game replays, link each source to its stack ID, actual payment
and exit. Include two instants on the stack together. In multiplayer,
a card can move to exile and later leave the game with its owner.
Assert the destination at the transition, before subsequent actions
can remove the evidence.

### Combat bonuses from [cycle 13](vintage-cycle-13.md)

Change combat membership on either side of resolution. Have a creature
enter attacking, remove a blocker and let a shared blocker leave between
two triggers. Check each source and each instance separately. Inspect
the bonus at resolution, after combat and after cleanup. Include both
the source leaving and a recipient leaving.

Count triggers and positive outcomes separately in seeded games. If the
policy always picks a single blocker, replay a second legal declaration
at the same prompt. Count these alternate branches separately from the
actions taken in the original game.

### Destruction replacements from [cycle 14](vintage-cycle-14.md)

Test both the original event and each new event a replacement creates.
Make destruction impossible first on the protected object and then on
the object that would be destroyed in its place. Give each its own
regeneration shield. Change the destination of the second object and
try a simultaneous wipe. Check two identical sources controlled by a
different player, including what happens if that player leaves.

Assert the surviving object's identity, zone and damage together.
A partial damage clear can cause a second check of state-based actions
to destroy the creature. Pattern matching the expected object turns
that disappearance into an assertion failure. Mark a bystander too,
so an accidental global damage clear is observable.

### Attack history and prevention from [cycle 15](vintage-cycle-15.md)

For restrictions that depend on an earlier event, derive eligibility
from the public event. Hold the spell constant and vary the history.
Include no attack, a different opponent, a planeswalker, split attacks,
a later entrant and a departed attacker. Check both sides of the step
boundary and a second combat. Compare advertised actions, direct attempts
and offers during resolution. Keep an unrestricted control and test an
alternate cost so the restriction cannot silently grant permission.

For prevention, count registrations and damage actually prevented
separately. In a controlled replay, branch just before damage, remove
only the prevention being tested and repeat the same action. Record
damage on the alternate branch separately from the game log. Check a
noncombat source during combat, later entrants, damage that cannot be
prevented and any capacity left after competing shields apply.

### Linked costs from [cycle 16](vintage-cycle-16.md)

Exercise two payments on different sources and two instances on one
source. Decline either one, try to reuse the first payment and order
the resulting triggers both ways. Identify the object linked to each
payment in the player view and check the intermediate result after
each resolution. Use unequal power and toughness when only one stat
matters. Change that stat before resolution, then after it. Repeat with
the object leaving play and verify which value survives.

Count payments, triggers and successful effects separately. If totals
differ, trace the same source and ability through resolution. An effect
can legitimately do nothing when its recipient has left.

### Additional costs and spell copies

When two costs compete for the same objects, put the weaker condition
first and give the player exactly one way to pay both. For every offered
single-object choice, finish the payment from that prompt. Check that
an impossible choice is absent and that submitting it directly leaves
the decision intact. Also try the reverse order. Distinguish resources
that can overlap (tap then sacrifice) from those that must be disjoint
(two sacrifices or two taps). Recheck after mana abilities.

For each optional cost, decline it alone and alongside a paid instance.
Match each paid ability to its own trigger, then match each created
copy to its original object ID. Counter the original and the trigger
in separate runs. Keep and change targets, verify the original targets
are unchanged and check that creating a copy emits no second cast.

When reusing a cost prompt, test its existing callers through the scenario
reader. Use the same payment type for a spell and an activated ability
in one turn. Check which action consumes each answer. For example,
Conspire uses player choices while activated abilities read `activate.tap`.

### Carrying payments through entry from [cycle 18](vintage-cycle-18.md)

For a payment linked to an entry trigger, compare four histories.
Cast the spell, copy the spell, create a token copy of the permanent,
then test an entry replacement that copies a different permanent.
Put the same keyword on the same line of both cards, then change just
the second keyword. Check which payment survives in each history.
Decline the replacement too.

Pay two identical instances different amounts. Swap the amounts while
holding the total fixed. Both players must be able to identify each
count on the stack. The controller must also see it when ordering
triggers. Check token counts by source, ability and resolution. Token
replacement processing may emit separate events for simultaneous
entries. Prove simultaneity by having the newcomers observe each other.

For optional mana costs, hold total mana constant while changing one
source's color. Test the engine's payment check and the playtest bot's
ability to finish a smaller or unmodified cast. Include a replay that
actually pays more than once.

### Mana spent on spells from [cycle 19](vintage-cycle-19.md)

For effects that read a payment, hold the spell and total cost fixed.
Change the colors actually spent, leave other colors in the pool and
include a colorless payment. Separate the legality of an allocation from
its effect. A permission to spend mana as though it were another color
preserves the color spent. A filter consumes one payment and produces
mana for another. Cancel after using the filter and check both resources.

Use the payment event for the spell as the replay reference. Match by
stack object ID so mana spent on another cost cannot leak in. Contrast
a copied spell with a paid spell entering as a copy. Where a rule ignores
type changes, make the printed, copied and final types disagree across
the cases. Check that a zero contribution creates no extra ordering prompt.

### Entry choices and X from [cycle 20](vintage-cycle-20.md)

For an optional subset, compare the offered IDs with an independent model
of eligibility. Exercise every subset of a small board, including a proper
nonempty subset. Reject duplicates and an ineligible ID mixed with valid
ones. Track each selected ID through replacements and the final event.
For simultaneous entrants and repeated instances, verify that an earlier
commitment removes that ID from later offers. Include multiple tokens
created by one event. Concede the owner of a borrowed entrant while the
chooser stays, then try the old prompt ID.

For an X threshold test one below, exactly at and above it. Use doubling
and halving to put the observed result on the opposite side of the
threshold. Separate X of the resolving spell from choices linked to a
particular ability, and test a copy acquired on entry. Include X = 0
beside another optional replacement. Count actual threshold crossings in
game logs. If the normal policy misses the branch, keep those results and
run a separate targeted policy.

### Combat choices from the [cycles 26–30 review](vintage-review-04.md)

For each new declaration restriction, give the playtest policy the
player's actual projection. Include an attractive illegal choice, a
legal alternative and a case with no legal partner. Submit its first
answer unchanged through the public engine. Include a compulsory
declaration and refresh the prompt after a player leaves when relevant.
Keep the direct rules assertions too. A driver can choose illegal moves
even when the engine rejects them correctly.

Record prompt retries by seat and seed alongside completions and
invariant findings. Reproduce unexpected retries before counting a game
as clean. For power comparisons vary both creatures after entry and
combine upper and lower bounds. For timing restrictions compare the
same position with an empty stack and with a response pending.

### Interactions from the [cycles 21–25 review](vintage-review-03.md)

- After paying a cost, check which abilities are legal while the first
  ability is still on the stack. Change the condition again before resolution.
- Separate owner, controller and active player. Remove a source or its
  owner and check which object supplied the last known information. For
  phased attachments, continue through untap with and without the host.
- For private choices, compare projected state and event logs for the
  chooser, opponents and spectator after each decision. Check that public
  events such as shuffles remain visible and that old object IDs cannot
  identify hidden moves. Repeat with duplicate names and a second choice.

## Separate authorship and scoring

1. The implementer supplies the scope, rules, pinned data and public interface.
   Keep ordinary tests and expected examples out of the initial handoff.
2. The adversarial author commits examples and fault descriptions independently,
   before inspecting ordinary tests. Include a reachable input and an observable
   difference for each fault. Then map each fault to one isolated edit.
3. The reviewer compares printed text to the meaning dump first, then reviews
   the frozen tests, witnesses, omissions, scores and fixes. Record authorship,
   commit IDs and dispositions in the [scorecard](vintage-scorecard.md).

Use a clean baseline and the same tests, seed and build for every mutant.
Finish compilation before scoring. A concurrent compile can temporarily
remove a module from the shared build. Keep the failure log and rerun
the affected plan on a stable build if this happens.
Count only completed runs with assertion witnesses. Record surviving edits,
stale edits, timeouts and crashes separately. Reproduce survivors on a minimal
public trace before classifying them. Preserve the original score when adding
tests. A generated mutation run by the implementer provides useful evidence
and leaves the independent-author column open.

For Elixir source changes the adversarial author can supply a separate
[JSON plan](../scripts/vintage_blocker_faults.json). After freezing the cases,
set the source and focused test paths, then give each exact source fragment
a set of named replacements. Each fragment must occur once. Review the edits
as code before running them. The [scorer](../lib/mix/tasks/preme.mutations.ex)
loads each variant in memory in its own VM and saves logs and witness names.

Before release, check all saved plans from the PREME root. If a source
fragment has moved or now occurs twice, repair its context and rerun
the affected edits. The static check verifies paths and unique fragments.
Only an executed edit with an assertion witness earns a detection.

```sh
mix preme.mutations --check-plans
MIX_ENV=test mix compile
mix preme.mutations "$(mktemp -d)" --plan scripts/vintage_blocker_faults.json
```

## Recurring checks

Run `scripts/vintage_corpus.sh` on each batch and during nightly checks.
The script loads the shared card pool before the test timers start.
The cases are ordinary ExUnit tests and also run in the full suite. The
[shared helpers](../test/support/vintage_helper.exs) check successful action
transitions and event counts. Callers must explicitly assert rejected actions.
Keep card-specific expectations and prompt choices in the tests.

The corpus includes draw interruption, land entry and payment, blocking
triggers and limits, effect delivery and undo history. Games replay both
seats and count actual attacks, blocks and alternative choices separately.
Require at least one relevant branch per seat. Add a fixture when a policy
never chooses the needed action. Keep the broader nightly campaign below.

## Before implementation

- Name the decision owner in the [module guide](architecture/OWNERSHIP.md).
  Identify any parallel offer, validation and execution paths. Describe the
  facts the owner needs and the smallest independent check of its answer.

- Pin the engine, card data, seeds and planned scope. Use the Vintage pool for support and the appropriate deck pool for deck legality. List affected mechanics and their producers, consumers and possible reversals.
- Describe expected legal and illegal decisions, events, identities and state changes from rules and card text. Use an independent author for high-risk expectations. Include a known witness when repairing a bug and demonstrate the failure before changing code.
- For staged templates use `mix preme.dry_run PROPOSAL --pool vintage`. Inspect newly matched abilities, changed existing cards and ambiguity. Use `mix preme.wave_order` to plan large proposals.

## Every change

- Run `scripts/architecture/check.sh`. Register isolated decisions with
  bounded tests and compare offers against accepted replies. Document any
  boundary exception and the condition for removing it.

- Run focused ExUnit checks and public Engine scenarios. Cover success, rejection, zero and boundary values, optional branches, opposing control and invalidated targets where applicable. Assert returned values explicitly. Check events, hidden information, identity, ordering and final state as appropriate. Exercise cancellation and retaining a dependent action separately.
- For each new reusable mechanic include parameterized properties or a small exhaustive model. Generate relevant pairwise interactions plus causal chains of three or more actions. Always retain historical counterexamples. Use separate expectations for payment feasibility and final state. Include nested prompts and a second source using the first source's resources.
- Run `mix preme.templates`, `mix preme.coverage --pool vintage --diff`, `mix preme.oracle` and `mix test` before merging. Compare against the pinned baseline. Investigate every changed fingerprint and new pending or blocked scenario. Never refresh baselines simply to pass checks.
- Give an independent reviewer the affected cards and `mix preme.meaning NAMES_FILE --pool vintage --out-dir DIR` output before showing implementation rationale. Review all affected templates, parameter variants and exceptional faces. Record unresolved interpretations.

## Per mechanic batch and continuous testing

- Seed plausible independent rule mistakes and rerun unchanged tests. Record assertion failures, expected-result matches, timeouts and crashes separately. Require a witness for each mutation before treating it as detectable. Explain survivors and ensure critical obligations have discriminating checks.
- For changes to priority, layers, replacement, combat, identity, payment and multiplayer rules, compare a bounded state or transition model against the engine. State bounds and assumptions. Check rejected commands too. Use a solver for complex invariants where useful. Shared implementation logic limits independence.
- Nightly, run seeded heuristic and random games plus targeted decks for newly enabled interactions. Rotate seats and player counts. Record actual plays, branches reached, prompts and invariant failures. Preserve seeds and replay artifacts. Periodically sample previously supported cards for fresh review.
- Keep failed drafts, shrink counterexamples and triage them as engine error, bad fixture, incorrect expectation or unresolved. Add a permanent public regression for confirmed defects. Do not silently weaken a failing scenario.

## Release decision

Review the [architecture observations](architecture/complexity.md) across
the cycle. Explain changes outside the designated owner and investigate
recurring co-changes. Keep numerical trends advisory. Before resuming
expansion and about every five expansion cycles, obtain a fresh structural
review of the recent diffs and decision ownership.

From cycle 26 update the [register](vintage-detection.json), run
`mix preme.detection` and reconcile it with the scorecard. Record every
confirmed root cause once. Preserve unknowns and excluded cases with
their reasons. A high mutation score cannot clear a real defect.

Block on confirmed regressions, unexplained baseline losses, incorrect semantics, unresolved critical failures or a missing required behavioral witness. Record owner and disposition for other gaps. Report elapsed engineering time separately from compute and review, plus verified cards, escaped defects and regressions. A bounded pass applies only to the tested families.

## Worked example from the Vintage pilot

For a new draw clause, use different numbers for draw, loss and mill. Check both the top cards' identities and how many cards changed zones. Cast with several player counts, a short library and a replacement effect. Record events at the action that emitted them and check that no zone transition is reported twice. In the pilot, tests that checked only translation missed all three seeded execution mistakes.

For payment cancellation, draw a dependency graph from the scenario. If a source creates an object, another source taps it or removes a counter, and a third sacrifices it, retaining the second action requires the first even when the third is reversed. Vary which costs share the object and whether the activations are nested. Recheck the intermediate and final states.

## Lessons from cycles 31–35

For a new trigger, list the object, player and amounts the event
actually supplies. Test both resolution of available references and
rejection of absent references by the validator. For turn history,
trace each way the fact can change. Try owner concession with a
borrowed permanent in a three-player game, then compare cancelled
and retained mana sacrifices with and without an earlier departure.

For prompts with group constraints, submit the heuristic's first
answer from the projected view, without retries. Pair a single valid
choice with a case that requires multiple choices to meet a threshold.
Keep the blind transfer score frozen before adding a regression.
See the [cycle 35 evidence](vintage-review-05.md).
