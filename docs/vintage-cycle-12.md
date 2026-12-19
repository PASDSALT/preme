# Vintage cycle 12 — Jump-start

PREME c2c3b50 pins Oracle d9f240e. Library 0.46.0 adds **nine
complete cards** on the November 27, 2026 snapshot. **13,203 of 32,454
Vintage cards compile (40.7%)**, leaving 19,251. This Tier 3 change
touches graveyard casting, payment and stack exit.

## Coverage and meaning

The forecast, dry run and delivered coverage agree. The change added
12 matches to the 34,420 earlier matches across 59,200 ability rows.
All previous ability fingerprints and all 13,194 complete card
fingerprints were unchanged from PREME e582dc7. Independent review
compared the raw text, reminder text, face, line, card identifier, mana
cost, types and active zones to the compiled meaning. No further grants
or linked-exile warnings appeared. Dihada's Ploy, Risk Factor and Start
the TARDIS still need other text.

The [author tests](../test/preme/vintage_jump_start_test.exs) play each
of the nine spells from both hand and graveyard. They check legal
actions, payment, refusing the wrong route, cancelling before commitment,
the player's view of the cast, the spell's effect and the destination of
the same card across object changes.

| New card | Effect checked on both routes |
| --- | --- |
| Beacon Bolt | One damage with an instant in the graveyard, two after discarding another. The resolving spell is still on the stack. |
| Chemister's Insight, Radical Idea | Draw two or one from the library respectively. |
| Direct Current | The opposing player loses two life. |
| Gravitic Punch | A 2/2 creature deals two damage to the opposing player. |
| Maximize Altitude, Maximize Velocity | Bear Cub becomes 3/3 with flying or haste respectively. |
| Quasiduplicate | A 2/2 Bear Cub token appears. |
| Sonic Assault | Hill Giant taps and its controller loses two life. |

Extra probes varied the creature for Gravitic Punch and confirmed
that it dealt damage equal to its power at two, three and four power.
Beacon Bolt counted its owner's spells in both exile and graveyard,
including a discarded Shock, and ignored the opponent's cards.

## Which permission was used?

Under CR 702.133a a player can cast the instant or sorcery from
their own graveyard by discarding a card in addition to its other costs. A land and
a nonland are both legal choices. [Cast plans](../lib/preme/stack/cast_plans.ex)
preserve mana, other costs, timing and alternative costs. Only plans
using Jump-start carry its [stack exit replacement](../lib/preme/replacements.ex).
Whenever that card would move from the stack to another zone, it goes
to exile. A separate permission to cast the card from the graveyard can
have its own costs and destination.

A synthetic draw spell with Storm tested copying. The player first cast
Memnite, then used Jump-start. Both the copy and original drew a card.
The copy required no second payment and left exile empty. The original
went to exile. Other probes covered paying an alternative green cost,
Archfiend of Ifnir killing the last target in response to the discard,
and casting Basking Rootwalla with Madness above the original spell.

The three [Oracle scenarios](../oracle/scenarios/templates/vintage-jump-start.yaml)
failed with the previous template library and passed on 0.46.0.
They cast Direct Current twice, counter Chemister's Insight, and Dredge
back the land just discarded for Radical Idea. The first run exposed
the default rendering of the internal atom as two words. Both projected
rules text and Oracle keyword comparisons now use the printed hyphen.

## Independent review

The [review tests](../test/preme/vintage_jump_start_review_test.exs)
were frozen at 27b92c7 with a fixture correction at 8e0e239. A bounded
model checks 160 positions across an instant and a sorcery, five zones,
two steps, four hands and two mana pools. Direct requests supplement
the legal action comparison. Other cases include taxes, two discards,
a restored payment prompt, a hidden discard destination, losing the last
target, returning a spell to hand and a player leaving during payment.
The extra graveyard permission and stack bounce use synthetic fixtures.

The 10 author tests detected **9 of 17** independent edits in a45bc1b.
Exercising every card on both routes missed eight distinctions.

| Surviving edit | Distinguishing case |
| --- | --- |
| Permit a foreign graveyard or accept any mana color | Vary the zone and fund the cast with green mana alone. |
| Lose Flashback or hide the discard in the cost display | Compare both plans offered by Snapcaster Mage before paying. |
| Label the exit as Flashback or exile every spell cast from the graveyard | Inspect candidates during replacement ordering and use a separate normal permission. |
| Exile on graveyard moves alone or only after successful resolution | Return the spell to hand, counter it or remove its only target. |

The 20 combined tests detected **17 of 17**. Two runs in the first
comparison overlapped a compile and could not load modules. The entire
comparison was repeated with the stable build, seed 17 and a focused
card store. All eight baselines and 34 edited runs completed. Each
detection had an assertion witness. To repeat the expanded suite with
the full card store, run these commands from PREME.

```sh
MIX_ENV=test mix compile
for plan in scripts/vintage_jump_start_*_review_faults.json
do
  python3 scripts/vintage_mutations.py "$(mktemp -d)" --plan "$plan" || exit 1
done
```

## Game evidence

Twelve seeded stress games ended without invariant findings or retries.
Replay matched 24 Jump-start casts to the selected discards and to
24 stack-to-exile moves. Radical Idea accounted for 19, Direct Current
for four and Quasiduplicate for one.

| Seats | Seeds | Games | Jump-start casts |
| --- | --- | ---: | ---: |
| Red and green, both seat orders | 17 | 2 | 1 |
| Red with only Direct Current and lands against green, both orders | 17, 312 | 4 | 0 |
| Blue and green, both seat orders | 17, 312 | 4 | 10 |
| Red, blue, green | 17 | 1 | 6 |
| Red, green, blue | 312 | 1 | 7 |

The [recurring tests](../test/preme/vintage_games_test.exs) keep the
four blue and green duels. Each reached Jump-start at least once.
Red used 28 Mountains, 18 Direct Current and 14 Hill Giants. The
second red list used 36 Mountains and 24 Direct Current.

Two instants can leave the stack in the opposite order to their casts.
Replay therefore pairs payment and exit by stack ID. An early check for
cards still in exile at game end also missed ten valid exits. Their
owners had since left the multiplayer games. Checking the actual move
and entity at each exit accounted for all ten.

## Release checks and follow-up

- About 12 minutes elapsed through the engine commit, including the
  independent review. The longer checks continued afterward.
- All 517 Foundations cards compile. Template checks, D5 with its two
  existing exceptions, the compiler manifest and the Vintage baseline
  passed. Formatting and strict Credo passed on 22 changed Elixir files.
- Oracle passed 27,672 checks with zero failures or blocks. All 160
  pending cases matched cycle 11. The new scenarios also passed on a
  final focused replay.
- The full run passed 2,807 checks including nine properties at seed
  17 with six parallel cases. The recurring run passed 836 of those
  checks including five properties.
- While the full suites ran, a lint cleanup simplified the existing
  Changeling and Devoid condition and shortened a test alias. The old
  and new predicate agreed on all 3,193 empty, single and ordered
  two-keyword inputs from the library. The repeated pool report
  was byte-identical. The recurring suite ran on the final build.

For the next cycle, pair **Battle cry** and **Rampage** if the existing
combat event machinery suffices. Each has nine potential completions.
Exercise which creatures are attacking when Battle cry resolves and
which blockers still count for Rampage after one leaves. Include
multiple instances, an attacker entering after declaration, reversed
trigger order and changes to combat before resolution. Keep either
batch separate if it needs new combat events.
