# Independent cycle 31 predictions

I used the November 27 snapshot, the CR in the local rules directory and
the public engine helpers at f9da970. I have not seen the candidate,
author tests or results. I assume Contentious Plan and a list of tagged
player and object references. Only its mana cost is waived in the fixture.

CR 701.34a and 115.10a allow any subset of marked permanents and players,
including an opposing permanent with shroud. Each selected recipient gets
one more of each existing kind. Invalid submissions cannot advance the
decision. CR 608.2c–d places the choice after responses and before drawing.
CR 616.1 gives the affected permanent's controller the replacement choice
even when another player puts the counters on it. CR 704.4 and 704.5c
defer poison loss until after the draw. The six executable cases cover
these predictions in ordinary multiplayer rules.

## Proposed independent single edits

1. For player recipients only, add just one kind even when multiple kinds
   are present. The mixed subset matrix should fail for poison plus energy.
2. Attribute placement on a permanent to its controller. A rival Vorinclex
   then doubles instead of halving the caster's addition.
3. Resume the following instruction before finishing a replacement choice.
   The pending replacement test should detect the premature draw. If the
   continuation is generic, delete the remaining instructions on that
   suspension instead and check the missing draw after either order.

## Scores against 47007ff

The six cases in c3683d8 passed unchanged alongside the ten ordinary
tests on an 80-record subset with fixture digests at seed 17. No setup
corrections or extra probes were needed. The continuation is shared,
so the third fault drops remaining instructions when a replacement
choice interrupts Proliferate.

| Independent edit | Ordinary | With review |
| --- | --- | --- |
| Give players only the first counter kind | detected | detected |
| Attribute placement to the permanent's controller | survived | detected |
| Lose the draw after a replacement prompt | survived | detected |

All detections were assertion failures. No candidate defect reproduced.
Comparing the full exports preserved all 91,654 record identities and all
earlier compiled fingerprints. Each of the 58 newly matched abilities
used the Proliferate template. The normalized instructions and their
template sequences agreed, including four modal lines and two sorcery-only
activations. The additions completed 49 cards.
