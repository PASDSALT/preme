# Vintage Mechanics 02 — Modular N

This batch starts at PREME `2612ac6`, Oracle `b618f2a` and the November 27,
2026 snapshot. Library 0.32.0 replaces the literal Modular 1 pattern with a
positive-number slot. The existing keyword decoder, entry replacement and
targeted death trigger already take a number. No runtime change was needed.

## Scope and counts

| Printed value | Newly playable |
| --- | --- |
| 2 | Arcbound Hybrid, Arcbound Prototype, Arcbound Shikari, Arcbound Whelp, Scrapyard Recombiner |
| 3 | Arcbound Bruiser, Arcbound Condor |
| 4 | Arcbound Lancer |

The proposal dry run used a temporary library with the old literal removed
to avoid an overlapping pattern. Its 13 complete cards include five previously
supported ones. Comparing with the **actual** old baseline gives eight additions,
13,005 of 32,454 Vintage cards and no lost or changed fingerprints among the
12,997 prior entries. Foundations was unchanged.

All 23 printed keyword lines in the pool mapped to their printed number.
Ten cards still have unsupported text or layouts. For example, Arcbound
Overseer's Modular 6 compiles, but its upkeep trigger does not. The change
does not implement grants of Modular or replacement effects for its transfers.

## What distinguishes correct behavior

CR 702.43a gives the entry replacement the printed number. The optional
death trigger uses the actual number of +1/+1 counters immediately before
death (CR 603.10a). In the [Oracle case](../oracle/scenarios/templates/tv-triggers.yaml)
at `9214e81`, Scar cancels one of four counters on Arcbound Lancer before
sacrifice. All three remaining counters can go to an opposing Ornithopter.
The old library failed to compile the Lancer and the new library passed.

The [public tests](../test/preme/vintage_modular_test.exs) exercise entry,
target rejection, acceptance and decline for every supported Modular card.
Additional checks cover these cases.

- When the second Scar kills a Hybrid at the same time as counter
  cancellation, CR 704.8 uses the last count of one. This differs from
  both the printed two and the zero after cancellation.
- Shikari raises a Hybrid's count from two to three. Transferring those
  counters back to Shikari results in five. A generated property varies
  the source's last count from one to seven, the recipient's initial count
  from zero to four and unrelated charge counters from one to three.
- Day of Judgment kills two creatures with three and five counters.
  A bounded sum model checks the intermediate and final counts for two
  indestructible recipients across all 32 combinations of trigger order,
  targets and independent yes/no decisions.
- Turn to Frog before death prevents the trigger. Unsummon in response
  removes the target while another legal target remains.

## Games and fault checks

Four repeated-card games at seeds 17 and 312 finished with both seat orders,
no prompt retries and no invariant findings. The [recurring replay](../test/preme/vintage_games_test.exs)
at seed 17 branches at every optional transfer, checks a positive placement
on acceptance and no placement on decline, then continues the original game.
It reached three decisions with Prototype in seat A and five in seat B.

The [fault plan](../scripts/vintage_modular_faults.json) tests the existing
runtime behind the new template. All seven variants produced assertion
witnesses. The entry faults force one or cap the printed amount at three.
The death faults use the printed value, read or write charge counters, or
drop the artifact or creature requirement. These faults were authored with
the implementation. The [independent review](vintage-review-02.md)
later added seven more edits. The local scorer used the relevant card subset with the
same seed and tests for every variant. The commands below use the full store.

```sh
MIX_ENV=test mix compile
bash scripts/vintage_corpus.sh
python3 scripts/vintage_mutations.py "$(mktemp -d)" --plan scripts/vintage_modular_faults.json
mix preme.templates
mix preme.coverage --pool vintage --diff
mix preme.oracle
```

Local run evidence is under `data/runs/vintage-pilot/mechanics-02`.

## Verification

The seed 17 full run passed 2,317 checks including six properties. The
recurring corpus passed 349 checks including the subsequent template
boundary test. The final focused rerun passed all 26 Modular and gameplay
checks after simplifying the shared deck builder. Formatting, strict Credo
on changed sources, the template scenario gate, the compiler manifest
and the baseline diff all passed.

Oracle passed 27,627 cases with zero failures or blocks. The 160 pending
cases and their reasons match the Classics run.
