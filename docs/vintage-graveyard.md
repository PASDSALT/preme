# Vintage Mechanics 04 — Graveyard replacements

This batch follows [Island attacks](vintage-island.md) on PREME be71144
and Oracle 47ca29a. On the November 27, 2026 snapshot, library 0.34.0
adds **Rest in Peace** and **Leyline of the Void**. Coverage is 13,019
of 32,454. All 13,017 prior rows retain their fingerprints.

## Text coverage and limits

The dry run found 27 newly matched abilities with zero ambiguities.
Twenty-five are the self-exile line on the backs of transform cards.
Those 25 cards remain unsupported. Playing them still requires the engine
to cast the correct face using disturb and track it across zone changes.

The final library shares one narrowly defined slot between self-exile
and the existing reveal-and-shuffle instruction. The meaning dump verified
the exile redirect on each of the 25 back faces and the library redirect
with both flags on all five existing shuffle lines. The source zones
include the stack. An isolated Hook-Haunt Drifter fixture exercises a
simultaneous destruction and a countered spell. The fixture uses a
synthetic mana cost to reach the stack without implementing disturb.

## Behavior and interactions

The two [Oracle scenarios](../oracle/scenarios/templates/vintage-graveyard.yaml)
at d48fe54 failed on the previous library and passed with the new one.
The [engine checks](../test/preme/vintage_graveyard_test.exs) cover the
following interactions through actions, prompts and events.

- Rest in Peace clears both graveyards on entry. Disenchant exiles the
  enchantment itself, then goes to its caster's graveyard.
- Leyline can begin on the battlefield or stay in the opening hand.
  Only cards going to an opponent's graveyard qualify. A stolen Leyline
  changes which player counts as an opponent. The destination graveyard
  depends on the moving card's owner under CR 400.3.
- A 16-case table crosses the two enchantments, card or token, owner and
  controller. Checking the move event distinguishes the paths before
  a token ceases to exist. A generated mill property checks identities
  and the library remainder on both sides of five. Mind Rot checks discard.
- Milling a Darksteel Colossus under opposing Leyline lets the affected
  player choose the replacement. One choice exiles the card and the other
  reveals it to both players and shuffles it back into the library.

## Games and faults

The [four seed 17 games](../test/preme/vintage_games_test.exs) use repeated
cards to exercise both seats. The first deck mix produced zero opposing
redirects in one Leyline game. Increasing Lightning Bolts from 16 to 26
produced 8 opposing redirects under Rest in Peace and 7 under Leyline.
These counts exclude the initial graveyard sweep. All four games finished
with zero retries and zero invariant findings.

The focused scorer detected 7/7 template faults and 4/4
[slot faults](../scripts/vintage_graveyard_faults.json) by assertion.
The temporary template copies changed Leyline to check control, check
the wrong owner, accept all cards, accept opposing tokens or apply only
on the battlefield. Two others restricted Rest in Peace to cards or to
tokens. The slot edits swapped destinations or dropped reveal or shuffle.
Each set used an unchanged test selection and focused card store with
seed 17. The author wrote both sets. The [independent review](vintage-review-02.md)
subsequently fixed how the owner sees a moving card.

## Verification

The full seed 17 run passed 2,346 checks with eight properties. After
adding the final cases and reveal assertions, all 24 focused gameplay
and graveyard checks passed with the full store.
Oracle passed 27,631 with zero failures or blocks. All 160 pending cases
and reasons match the previous run. The recurring corpus passed 384
checks with four properties. The template gate, compiler manifest,
baseline diff, formatting and strict Credo on changed Elixir files passed.
Local evidence is under `data/runs/vintage-pilot/mechanics-04`.
