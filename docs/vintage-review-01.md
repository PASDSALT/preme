# Independent review of the first three Vintage batches

Three reviewers each compared one batch's printed abilities with the compiled
instructions before inspecting the implementation and tests. They found no
blocking issue in the changed abilities. Each batch had one reviewer. This
review does not establish agreement between reviewers or full coverage of
other abilities on these cards.

| Batch | PREME | Oracle | Changed abilities | Newly compiling cards | Partial matches |
| --- | --- | --- | ---: | ---: | ---: |
| [Draw](vintage-draw.md) | 9e3d296 | 5cf2e2c | 25 | 21 | 4 |
| [Land entry](vintage-land-entry.md) | 6ad0494 | 7dc1587 | 68 | 62 | 6 |
| [Blocking](vintage-blocks.md) | 1bb2869 | 2986cc6 | 55 | 47 | 8 |
| Total | | | 148 | 130 | 18 |

## Combined check

The 14 additions were staged together against the template directory from
`vintage-baseline-2026-12-16` on the pinned 20261127 card data. The combined
dry run reproduced all 278 records from the three individual runs, including
the ability instructions and new card fingerprints. No card appeared in
multiple batches. All 12,815 original fingerprints were preserved, for a
total of 12,945 compiling cards out of 32,454. There were no ambiguities
or Foundations changes.

## Test findings addressed

- **Sole target becomes illegal.** In three-player games the target concedes
  before Mindculling, Test of Conviction's draw mode or Sphinx of
  Enlightenment's trigger resolves. The spell or ability fails to resolve
  and the caster draws nothing, even when drawing precedes the targeted
  instruction in the text.
- **Discard quantity.** Bad Deal and Mindculling now face a three-card
  hand. A surviving original card and two cards in the graveyard distinguish
  discarding two from discarding the whole hand.
- **Power after declaration.** Giant Badger can block Amrou Kithkin at
  power two. Its triggered increase to four preserves the block, and
  the creatures deal combat damage to one another.
- **Triggered damage recipients.** Goblin Swine-Rider's triggered damage
  reaches a separate combat pair and spares idle creatures on both sides.

## Remaining scope

Thran Portal remains unsupported. Its new entry condition is correct.
A pre-existing chosen-type template in the locally generated `templates/abilities.yaml`
reads a creature type for its third ability, while the preceding instruction
asks for a basic land type. Resolve the choice binding, intrinsic mana
ability and activation cost together before counting the card.

The land tests select surveil on five modal triggers. Their other modes
remain outside the entry checks. Combat coverage is limited to declared
blocks. Revisit trigger collection when effects that add blockers after
declaration are supported.

## Discriminating checks

Two isolated edits to the test card definitions made Bad Deal and
Mindculling discard three cards and made Goblin Swine-Rider damage every
creature. All 82 original draw and blocking tests accepted these changes.
The revised tests produced three assertion failures, one for each affected
card. An initial idle creature died to the incorrect damage and prompted
for graveyard order. Using an idle Hill Giant isolates the damage assertion.
The unmodified cards passed all 153 focused tests on seed 312.

The local verification records are under
`data/runs/vintage-pilot/review-01` in the workspace.

The full seed 17 run passed 2,216 tests and four properties. It started
before the idle creature adjustment. The focused seed 312 run, formatting
and strict Credo checks cover the final fixtures. Engine code, template
definitions, Oracle scenarios and the coverage baseline are unchanged by
this review.
