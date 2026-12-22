# Cycle 49 • Prevention, payment and targeting

The [audit](cycle-48.md) identified one order-dependent choice and
three possible areas of duplication. Following hand costs through a real
cast uncovered a second behavioral discrepancy. Card expansion stays paused.

## Prevention

[PreventionSplit](../../lib/preme/replacements/prevention_split.ex) decides
whether to ask and checks the allocation. [Replacements](../../lib/preme/replacements.ex)
gathers eligible hits against the **live** subevent, including already
applied effects. It retains the plan index alongside the event and other
applicable replacement keys. The values used for the decision stay private.
The player answers with local indices. See the [driver guide](engine-api.md#observations-and-decisions).

CR 615.7 gives the affected player or controller the choice when a shield
cannot cover simultaneous sources. The old comparison used ability kind,
event and text. Reversing a batch could change the gain trigger that fired.
Now both orders prompt, whether the two texts are absent, equal or distinct.
[Engine tests](../../test/preme/prevention_overlap_test.exs) apply both splits
in each case and check the surviving trigger, life and shield exhaustion.
Run `MIX_ENV=test mix run scripts/architecture/prevention_overlap.exs` for
the [driver check](../../scripts/architecture/prevention_overlap.exs). It
submits all 12 answers from projected options and checks that the other
seat receives no prompt.

Two identical hits of two can leave one or two positive hits after a
shield prevents two. Automatic allocation therefore requires stronger
evidence than matching source descriptions. Identical one-point subevents
with no competing replacement allow a permutation. The existing
[finite-shield test](../../test/preme/batch_q_mechanics_test.exs) also
expects automatic handling when a single plain noncombat point reaches
a player. The first version prompted here and failed that test. We kept
this shortcut for batches made entirely of matching damage on a board
of ability-free, keyword-free battlefield objects with no delayed triggers.
The sources must match on controller, types, subtypes and colors.
Combat history and object damage history retain source identity.

This conservative test can ask more often, including when unrelated
cards occupy other zones. It never checks hidden card identities to
justify skipping a choice. Expanding automatic handling requires a
separate argument about observable outcomes. The [small model](../../test/preme/replacements/prevention_split_test.exs)
checks 4,704 two-entry allocations, omitted zeroes, invalid replies,
live history, competition and the exceptions above.

## Hand costs

The original activation path permitted reveals to share cards with a
discard. Casting reserved every selected card. The first extraction
preserved that discrepancy, and the release comparisons passed. The
local Comprehensive Rules settle the question. Revealing keeps a card
in its zone and a revealed card may be revealed again (701.20b–c).
Spells and activated abilities use the same payment process (601.2h,
602.2b). Random costs follow ordinary payments.

[HandPlan](../../lib/preme/stack/hand_plan.ex) gives each reveal a separate
candidate pool. Multiple cards within one reveal must still be distinct.
All discards use one pool. Automatic answers reserve enough for remaining
demands without making a random selection. The locked spell cost list
keeps a stable order within ordinary and random costs so rebuilding a
prompt sees the same suffix. The event list reveals cards before they
leave. The spell, activation, mana planner and special action paths use
the same hand rule. Special actions also check competing zone departures
together before asking for a payment.

[Enumeration](../../test/preme/stack/hand_plan_test.exs) covers all
512 triples of three-card pools. [Real payments](../../test/preme/hand_payment_test.exs)
use a single available card in both orders, including random discard on
a spell, repeated reveals and turning a permanent face up. A separate
[assignment test](../../test/preme/cost_assignment_test.exs) reserves the
only eligible future random discard.

Two intentional fixture changes are recorded in [verify.sh](../../scripts/architecture/verify.sh).
The pinned release files are unchanged.

* Of 504 object selections, zero-based rows 174, 195, 258, 279, 342,
  363, 426 and 447 now include previously selected cards for spell
  reveals. The other selections and all 252 counter allocations match.
* In [special costs](../../scripts/architecture/special_costs.exs) the
  second reveal can use all three hand cards. Both successful responses
  now check the exact candidate list. The other five families match.

### Special action coverage

Run `MIX_ENV=test mix run scripts/architecture/turn_face_up_costs.exs`
to [check the repair](../../scripts/architecture/turn_face_up_costs.exs) from [cycle 50](cycle-50.md).
Morph and disguise originally used only spell cost validation. With each ability, a
synthetic test of random discard, adding a counter to another permanent,
and removing counters across permanents passed validation but failed
during turning face up with `:unsupported_cost_element`. The local
pool of 32,454 records has no printed morph or disguise cost using these
forms. This is a contract issue for custom definitions.

## Target groups

[TargetGroup](../../lib/preme/stack/target_group.ex) uses the largest zone
group or the number of distinct controllers as the maximum legal size.
A complete selection must fit that capacity. Incremental search rejects
a conflicting key immediately. [Targeting](../../lib/preme/targeting.ex)
keeps announcement and retargeting errors separate. At resolution, each
surviving target needs a current key. Compare it with the available keys
of its peers, including last known information. A conflict between two
peers alone does not invalidate the third target.

[The model](../../test/preme/stack/target_group_test.exs) compares all
subsets of four targets across 512 key and constraint assignments,
including unavailable keys. The Oracle's independent subset picker
remains separate.

## Departure and layers

The [departure comparison](../../test/preme/offer_refresh_test.exs) checks
the entire offer and saved callback for mandatory sacrifice and optional
life gain across three board sizes after a bystander leaves. The VM already
uses the same ObjectChoices and OptionalAction queries. No new abstraction
was needed. Layers still recomputes dependencies after each applied effect.

## Evidence

Compared with [cycle 48](health-ff84382.md), the [new report](health-02d6121.md)
shows three more standalone files and seven more runtime edges. The library
lost two lines across 13 changed files. Compile and export edges and the
three groups of mutually dependent files stayed stable. The useful change
is the ability to test a choice against a small independent model while
retaining the engine tests that catch timing and compatibility mistakes.

The standalone suite passed 68 tests. All nine faults in the
[prevention](../../scripts/vintage_prevention_split_faults.json),
[hand](../../scripts/vintage_hand_plan_faults.json) and
[target](../../scripts/vintage_target_group_faults.json) plans failed by
assertion. The offline run passed 456 checks with one exclusion.
The full verification run passed six architecture checks, all 26 fixture
comparisons with the two recorded changes above, and 3,964 engine checks
including nine properties. All 18,847 pinned Oracle results matched with
18,687 passing and 160 pending.
