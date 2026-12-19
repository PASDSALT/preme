# Vintage cycle 04 — Living weapon and For Mirrodin!

PREME 5adbf3c and Oracle 55ebbeb started this cycle at 13,078 of 32,454
Vintage cards on the November 27, 2026 snapshot. Library 0.38.0 brings
the total to **13,098 (40.4%)**, leaving 19,356. Both Tier 2 batches
use the same sequence of operations. The predicted 20 completions and
32 new matches agree with the dry run and the final compilation.
All previously matched lines and compiling cards retained their fingerprints.

## Scope

| Keyword | Newly compiling | Other text still unsupported |
| --- | --- | --- |
| Living weapon | Batterbone, Batterskull, *Bitterthorn, Nissa's Animus*, Colossal Dreadmask, Drossclaw, Flayer Husk, Mandibular Kite, Mortarpod, Necropouncer, Sickleslicer, Skinwing, Strandwalker | Bonehoard, Cranial Ram, Kaldra Compleat, Lashwrithe, Nettlecyst, Scytheclaw, Tangleweave Armor |
| For Mirrodin! | Barbed Batterfist, Dragonwing Glider, Goldwarden's Helm, Hexgold Halberd, Kemba's Banner, Mirran Bardiche, Sylvok Battle-Chair, Vulshok Splitter | Blade of Shared Souls, Bladehold War-Whip, Glimmer Lens, Hexgold Hoverwings, Hexplate Wallbreaker |

All 32 are first-line keywords on Equipment. Independent review compared
each match to the snapshot and meaning dump, including Kaldra Compleat
without reminder text. The [card tests](../test/preme/vintage_equipment_test.exs)
cast each of the 20 cards, check that the trigger waits on the stack,
then check the token's base characteristics, event order, attachment,
resulting stats and keywords. These witnesses cover the new behavior.
They leave other abilities such as Mortarpod's activated ability outside
this cycle's claims.

The first dry run rejected “Living weapon” because “Living” was also a
possible short form of a legendary name. The [checker](../lib/preme/templates/checker.ex)
now accepts that overlap only for a multiword keyword recorded in the
pool. It still checks full names and multiword short forms. A
[regression](../test/preme/batch_m_wave_order_test.exs) covers a
fabricated phrase, missing keyword evidence and full-name collisions.

## What distinguished the behaviors

[Keyword synthesis](../lib/preme/characteristics.ex) binds the tokens
created by this particular trigger. The existing create and attach
instructions run in order before state-based actions. This matters in
two opposite ways.

- A black 0/0 Phyrexian Germ survives when Flayer Husk gives it +1/+1.
  Destroying the Husk in response still produces a Germ, which then
  goes to the graveyard. A red 2/2 Rebel survives the loss of Barbed
  Batterfist. All four [Oracle scenarios](../oracle/scenarios/templates/vintage-equipment.yaml)
  failed with the old library and passed with the new one at 93de29e.
- Cloudfin Raptor sees the 0/0 Germ enter before Batterskull makes it
  a 4/4, so it does not trigger. A later Rebel does trigger it.
  Separate repeated casts ensure a second copy attaches to its own token.

With Doubling Season, the trigger controller creates both tokens.
Under CR 301.5c the current Equipment controller chooses where it goes.
We found the existing [VM](../lib/preme/effects/vm.ex) used the trigger
controller for that decision. A control change while the trigger waits
separates the two players. The fix changes who chooses and preserves the
original effect context.

The first implementation passed 10 of 12 independent tests. Both failures
came from a second problem. A creature Equipment without reconfigure
cannot equip either token. The event pipeline dropped a single illegal
attachment, but the VM still offered a choice between two illegal hosts.
Filtering for legality before deciding whether to ask fixed both failures.
A [mixed-host case](../test/preme/batch_o_test.exs) also requires a lone
legal host to receive the Equipment without a prompt.

## Independent checks

The reviewer froze expected results and plausible errors before inspecting
the implementation or ordinary tests. The [model](../test/preme/vintage_equipment_review_test.exs)
was committed at fc92b1e and 1e215fe. It crosses two keywords, both seats,
three placements of Doubling Season (including absent) and five paths.
The Equipment stays, changes control, returns to hand, has its trigger
countered or is also a creature. Free spells and constructed Equipment
isolate the conditions.

Of 60 histories, 12 countered triggers created nothing. Eight histories
offered two hosts. Replaying both choices after a save round trip gives
68 terminal branches. Four more traces cover bouncing and recasting the
source and both resolution orders of two keywords on one permanent.
All 12 tests passed after the fix. The bounds exclude multiplayer,
arbitrary combinations of replacements and general reconfigure behavior.

## Gameplay

The stress deck used 24 Mountains, 18 Flayer Husks and 18 Barbed
Batterfists against 26 Mountains and 34 Hill Giants. The counts below
pair each created token ID with its attachment in the same resolution.
Later equip actions cannot compensate for a missing initial attachment.

| Equipment seat | Seed | Germs equipped | Rebels equipped |
| --- | ---: | ---: | ---: |
| A | 17 | 6 | 2 |
| A | 312 | 7 | 7 |
| B | 17 | 5 | 3 |
| B | 312 | 3 | 5 |

All four games finished and replayed to the same outcomes, with zero
prompt retries and invariant findings. The [recurring games](../test/preme/vintage_games_test.exs)
retain both seats at seed 17.

## What the first tests missed

The 27 ordinary tests at d61ab00 detected 10 of 15 independently
specified faults. We scored both keywords together because the host
selection and source identity edits change the same code for both.
The first draft included two same-named sources, an interruption, both
branches of a choice, and a trigger from the previous batch. These
caught, for example, an unrelated source triggering and an engine
ignoring the second answer. The other five edits survived for distinct
reasons.

| Surviving edit | Case that distinguishes it |
| --- | --- |
| Current Equipment controller creates the tokens | Steal the Equipment in response and inspect ownership and control of every created token. |
| Trigger controller chooses the host | Steal the Equipment with Doubling Season on the original side. Verify which player may answer. |
| Offer illegal hosts | Keep both tokens and make the Equipment a creature. No prompt is legal. |
| Follow a recast source | Recast the Equipment before its old trigger resolves. The new permanent must keep its new attachment. |
| Skip a source that is already attached | Put both keywords on one permanent and resolve them in each order. The second attachment replaces the first. |

The [testing standard](testing-vintage.md) now asks for zero, one and
multiple legal hosts among several candidates. Check token production,
permission to answer and the identity of the final recipient separately.

The initial test draft counted a doubled creation as one event and used
an unqualified graveyard zone. PREME emits two creation events here
and records the graveyard owner. Both expectations were corrected
before scoring. The first independent test failures and subsequent
reruns are retained under `data/runs/vintage-pilot/cycle-04`.

The four plans at 3b7e782 implement 15 of the reviewer's proposed
distinctions. This includes the illegal prompt predicted before the
review found it. Scoring used a focused store and seed 17. To reproduce
the combined runs with the default store, run from PREME.

```sh
MIX_ENV=test mix compile
for plan in scripts/vintage_equipment*_review_faults.json; do
  python3 scripts/vintage_mutations.py "$(mktemp -d)" --plan "$plan" || exit 1
done
```

The 39 tests including review caught all 15 faults. Every clean baseline
passed, every mutant completed and every detection had an assertion
witness. There were no stale edits, crashes or timeouts. The same
preselected edits ran against both sets of tests. These scores apply
only to those edits. They cannot estimate an overall defect rate.

## Testing the shared behavior on older cards

Ten previously compiling cards used the same two operations through
`create_token_then_attach_self`. The [control-change regressions](../test/preme/vintage_attachment_test.exs)
at 04d4ab5 use Word of Seizing and Doubling Season with each of the ten,
Flayer Husk and Barbed Batterfist. They try both hosts and reject an
answer from the previous controller. The initial probe needed to select
a hybrid cost for Hook Swords. Three of the older cards also have an
optional payment. That choice stays with the trigger controller even
though the Equipment controller chooses the host.

We kept the new templates and tests and swapped only the VM module back
to 5adbf3c. All 12 probes then failed on who received the attachment
choice. All 12 passed with the corrected VM. The ten older cards show
why fingerprint comparisons alone cannot establish behavior. The
shared runtime changed while the compiled instructions stayed identical.
These additional probes are outside the 15-fault score.

## Release checks

The implementation and named tests at d61ab00 took about seven minutes
elapsed. Review ran concurrently. Including replay checks at f576c73 and
the older-card comparison brought elapsed engineering time to about
14 minutes. Test times below overlap.

- The template gate passed with the same two exceptions. All 517
  Foundations cards retained their fingerprints. The compiler manifest,
  coverage comparison, formatting and strict Credo passed.
- Oracle passed 27,644 cases with no failures or blocks. All 160 pending
  cases and their reasons matched cycle 03.
- The Vintage corpus passed 568 checks including five properties in
  99.3 seconds at seed 17.
- The full suite passed 2,539 checks including nine properties in
  174.7 seconds at seed 17 with six parallel cases.

## Next cycle

Myriad ranks first with 13 possible completions across 19 cards. Treat
it as a single Tier 3 change. PREME already registers a permanent moved
into combat by ninjutsu. Token creation needs to register attackers too,
without firing another round of attack triggers. Test a duel with no
other opponent, three and four players, optional copies, planeswalker
defenders, token doubling and exile at end of combat. Verify the forecast
before counting the cards. Mobilize could reuse that work in a later cycle.

Cycle 05 is also the first scheduled broad review. Before implementation,
record a seeded sample of earlier cards, mixed decks, performance baseline
and observation window. Reuse them after the change. Include multiplayer
games and compare escaped defects, engine speed, suite duration and
maintenance work across the five cycles.
