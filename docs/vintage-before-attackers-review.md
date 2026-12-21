# Independent cycle 30 predictions

Based on the local snapshot, public actions and CR 117.1b, 506.8a,d,g,
507.2, 508.1–2 and 602.5. No implementation or ordinary tests inspected.

* Priority during upkeep and draw suffices. At beginning of combat a second
  activation can respond to a first. Independent tap costs remain binding.
* Passing priority to an opponent with their own copy must not give them
  the active player's window. Both the action list and direct proposal
  should deny activation before any prompt or payment.
* Even a choice of zero attackers closes the window. A source held back
  while another attacks is also too late. A later main phase cannot reopen it.
* A targeted sacrifice should allow cancellation before commitment, then
  remove the source at payment while damage waits for resolution.

Proposed independent single edits, each starting with a clean candidate

1. Add an empty-stack requirement only to this timing check.
2. Drop the active-player requirement only for this timing check.
3. Extend this timing window into declare attackers when the attacker set
   is empty (or through the entire step if the set is unavailable).

If multiple combat phases can occur, the first declaration is the cutoff.
The public scenarios here exercise a single combat only.

## Score against 3d9c3cd

Blind predictions and cases were committed in 440f6f4. My initial assertion
looked for postcombat main in the step field. Main phases have a nil step,
so I corrected that assertion to read the phase. The corrected baseline
passed 25 ordinary and six independent cases on a reduced snapshot with
the affected cards, basic lands, setup cards and fixture lines.

| Isolated edit | Ordinary | With review |
| --- | --- | --- |
| Require an empty stack | survived | detected |
| Allow either turn | detected | detected |
| Allow a declaration with zero attackers | detected | detected |

Allowing either turn duplicates the meaning of the author's opponent-turn
fault. Of the two distinct additional meanings the review catches one
missed by the ordinary file. No candidate defect reproduced.

The full Vintage exports had identical keys across 91,654 records.
All 23 new ability fingerprints used the intended restriction and matched
the corresponding costs and effect families. They added 23 compiling
cards. No previously compiled fingerprint changed or disappeared.
