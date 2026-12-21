# Vintage cycle 24 — Private library searches

Library 0.58.0 adds **11 cards**, bringing Vintage compilation to
**13,418 of 32,454 (41.34%)** on the November 27, 2026 snapshot.
19,036 cards remain unsupported. PREME pins Oracle e1f6f8f.

## Coverage

One [clause](../templates/clauses.yaml.in) recognizes the wording
“put that card” alongside the existing “put it” form. Both use the
existing search operation. The controller searches their own library
for one card of any type, puts it into their hand without revealing it,
then shuffles. No changes to the execution engine were needed.

The dry run matched 14 new lines and completed exactly the 11 forecast
cards. The final pool export agreed with every new line and card
fingerprint. All 34,726 earlier matches and 13,407 previously compiling
cards retained their fingerprints from ab9a322. The new total is 34,740
matched lines. The meaning dump found no linked-exile warnings.

Three partial matches remain. Dark Petition needs its spell mastery
condition. Splinter's Technique needs Sneak. Emeritus of Woe // Demonic
Tutor needs the prepare layout and additional abilities.

## Behavior

The [focused suite](../test/preme/vintage_private_search_test.exs) exercises
the new behavior on each completed card.

| Card | Check |
| --- | --- |
| Demonic Tutor, Diabolic Tutor, Razaketh's Rite | Every card in a mixed library is selectable. Empty, duplicate, oversized and opposing selections fail. |
| Grim Tutor | Life loss follows the search even with an empty library. |
| Demonic Collusion | Discarding two cards for buyback returns the spell along with the selected card. |
| Diabolic Intent | The sacrifice happens before the search. |
| Planar Portal, Ring of Three Wishes | Activation taps the artifact. The Ring also spends one wish counter. |
| Razaketh, the Foulblooded | Activation costs two life and another creature. Razaketh cannot pay for its own activation. |
| Tamiyo's Journal | Three Clues leave the battlefield as the activation cost. |
| Profane Tutor | Both time counters expire before the player can cast from exile for free. |

CR 701.23d requires a selection whenever the library has a card.
The tests check empty, singleton and five-card libraries. A successful
selection moves the same card to hand with a new object ID before the
shuffle. The empty search also produces one shuffle event.

Under CR 701.23e the search is private. The test branches from one prompt
into all five legal choices. The opponent and spectator each see identical
projections across all five outcomes. The searching player sees five
distinct outcomes. The event checks also cover the viewers during the
search and the absence of a reveal on selection.

The [four Oracle scenarios](../oracle/scenarios/templates/vintage-private-search.yaml)
cover mandatory selection, private visibility, an empty library with
follow-up life loss, a singleton library and the timing of an activation.

## Game replays

Ten stress games with repeated-card decks finished with zero invariant
findings and zero prompt retries. Each replay reached a finished game.
The logs contained 45 private search views and 45 cards moved by search.
Each seat order ran with seeds 17 and 312, a 5,000-step limit and a
180-turn limit.

| Seat orders | Games | Cards found |
| --- | ---: | ---: |
| Black and green, both orders | 4 | 19 |
| Red and black, both orders | 4 | 15 |
| Green, red, black | 2 | 11 |

| Deck | Cards and quantities |
| --- | --- |
| Black | 26 Swamp, 8 Demonic Tutor, 6 Grim Tutor, 10 Black Knight, 10 Sengir Vampire |
| Green | 26 Forest, 6 Ring of Three Wishes, 4 Planar Portal, 14 Bear Cub, 10 Colossal Dreadmaw |
| Red | 26 Mountain, 14 Goblin Chariot, 10 Hill Giant, 10 Lightning Bolt |

## Verification and review

All four scenarios failed under 0.57.0 on the missing search wording.
All four passed under 0.58.0. Oracle validation found zero problems
across 3,835 files. The 19 source and 73 snapshot tests passed.
Template checks and the scenario gate passed with two existing
exceptions. All 517 Foundations cards still compile. The refreshed
coverage baseline and compiler manifest checks passed.

Two early tests tried to pass priority while the player still had to
order cards in the graveyard. They now check and answer that prompt
after paying the discard or sacrifice cost. Formatting and strict Credo
passed on all five changed test files.

The engine passed 3,281 checks with seed 17, including nine properties.
The offline suite passed 378 checks with one snapshot test excluded.
The tests caught all eight [deliberate faults](../scripts/vintage_private_search_faults.json)
with assertion failures. Three changed selection counts, two exposed
private cards, two changed shuffle behavior and one sent the card to
the graveyard.

The full Oracle run passed 18,663 checks with zero failures or blocked
cases. All 160 pending IDs and reasons matched the previous baseline.

The implementation, tests, scenarios and mutations share an author.
See the subsequent [independent review](vintage-review-03.md).
