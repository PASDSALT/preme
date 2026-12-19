# Independent review of Modular, Island attacks and graveyard replacements

Three reviewers each took one mechanic. Each recorded expectations from the
printed text, meaning dump and local rules before reading the diff and tests.
They then wrote adversarial examples and exact edits. The scores below are
separate-author results. The edits were mapped to source after inspection,
so the experiment does not measure fully blind fault discovery.

## Scope

| Batch | PREME | Oracle | Lines reviewed | New cards | Review changes |
| --- | --- | --- | ---: | ---: | --- |
| [Modular N](vintage-modular.md) | 5109af7 | 9214e81 | 23 | 8 | c190fcd |
| [Island attacks](vintage-island.md) | be71144 | 47ca29a | 26 | 12 | 0b428de |
| [Graveyard replacements](vintage-graveyard.md) | 5feb0de | d48fe54 | 32 | 2 | a9d73ed |

All 81 affected lines agreed with the intended interpretation, including
the original Modular 1 and reveal-and-shuffle cases. The comparison with
2612ac6 preserves all 12,997 previous fingerprints and adds 22 cards on
the November 27, 2026 pool. The 25 self-exile reverse faces still require
disturb and double-faced card support. They contribute zero new cards.

## Behavior findings

**An owner could not tell which card was being milled.** Under an opposing
Leyline of the Void, reverse the order of Progenitus and Blightsteel
Colossus in the library, then cast Tome Scour. The player got identical
replacement prompts with a missing source name. The raw engine candidates
already had the correct name. Under CR 400.6 the owner may inspect the
moving card. The [projection](../lib/preme/projection/view.ex) now lets the
owner identify that card in the candidate list. It uses the existing
visibility rules for object references. Both orders now let the owner
exile Progenitus and shuffle Blightsteel back. Opponents and spectators
only see a waiting prompt. Elven Chorus preserves the owner's existing
reference to the visible top card.

**Mandatory attack prompts could lead policies to illegal answers.** A
Shark under a mandatory attack effect stayed home against a large blocker.
When both opponents had Islands, a requirement to attack the second could
also lead the policy to attack the first. The validator rejected both
answers. The [combat prompt and validator](../lib/preme/combat.ex) now
share per-attacker choices, first applying restrictions and then any
feasible attack requirement. Policy defaults include required attacks.
Tests cover an unreachable required opponent with and without a separate
general requirement. No live model service was used.

The [Island model](../test/preme/vintage_island_test.exs) crosses land
control, planeswalker control, three further restrictions, mandatory
attacking and tapping. It checks 192 explicit declarations and 48 policy
defaults on 48 three-player boards. Other tests verify that a Shark can
block without an Island and that an exiled Island with a time counter
cannot enable an attack.

**Modular behavior held up.** The original helper followed whichever
player got a prompt. The [expanded tests](../test/preme/vintage_modular_test.exs)
assert that the last controller chooses both the target and whether to
transfer, including after Act of Treason. A returned source causes no
death trigger. A [cross-batch case](../test/preme/vintage_graveyard_test.exs)
destroys two Modular creatures together. Rest in Peace suppresses both
transfers. Leyline allows just the one whose card goes to the graveyard,
even after control changes.

## Independent fault scores

| Plan | Original tests | Expanded tests |
| --- | ---: | ---: |
| [Modular](../scripts/vintage_modular_review_faults.json) | 3/7 | 7/7 |
| [Island](../scripts/vintage_island_review_faults.json) | 6/8 | 8/8 |
| [Graveyard](../scripts/vintage_graveyard_review_faults.json) | 2/7 | 6/7 |
| Total | 11/22 | 21/22 |

The remaining edit asks for the controller's library in the replacement
layer. The [event pipeline](../lib/preme/event_pipeline.ex) normalizes
the destination to the owner's library under CR 400.3, then explicitly
shuffles the owner's library. The stolen Progenitus trace therefore
finishes correctly under this edit. Keep it as a surviving edit in the
raw score. The scorer exits nonzero for this plan.

A separate [follow-up edit](../scripts/vintage_shuffle_review_faults.json)
actually shuffled the last controller's library after the move. The test
originally checked that one shuffle occurred. It now checks the player
in that event, detecting this edit. This follow-up is excluded from the
independent score.

Each run used seed 17, an unmodified baseline and the same focused store
within each comparison. The later store adds the fixture cards Act of
Treason and Elven Chorus. Only completed suites with assertion witnesses
count. Intermediate Modular and graveyard runs with missing prompts
raised map errors. Explicit prompt matches fixed the tests and both plans
were rerun.
The final scores count no crashes or timeouts as detections.

Run the plans from PREME with the full store after compiling the test
environment. Review the expected survivor above when interpreting the
exit status.

```sh
MIX_ENV=test mix compile
for plan in scripts/vintage_*_review_faults.json
do
  out="$(mktemp -d)"
  echo "$plan $out"
  python3 scripts/vintage_mutations.py "$out" --plan "$plan" || echo "Inspect $out"
done
```

Local notes, original and expanded witnesses, and test logs live under
`data/runs/vintage-pilot/review-02`.

## Verification

The seed 17 full suite passed 2,370 checks, including eight properties.
The recurring corpus passed 401 checks. After tightening the two
missing-prompt assertions in 6ddb2bf, all 19 focused graveyard checks
passed with the full store. Formatting, the compiler manifest, the
template scenario gate with its two existing exceptions, and the pinned
coverage comparison passed. Strict Credo reported 25 refactoring
findings on the files changed during review, all in the Gemini policy
and playtest runner. The same functions had the same counts before
review. The Island batch's wider set of files has 36 existing findings.

Both Oracle runs passed 27,631 cases, with zero failures or blocks.
The final run includes the Elven Chorus refinement. The 160 pending
cases and reasons are identical to those at 5feb0de. Review and
follow-up checks took about 16 minutes including test execution.
There are no outstanding release blockers from this bounded review.
