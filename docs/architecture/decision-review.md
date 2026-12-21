# First review of local decisions

Compare the [starting report](health-587a0b1.md) and [second report](health-8f508b4.md)
with the [measurement guide](complexity.md). Both use the test environment
and the same toolchain. To inspect the whole change use
`git diff 587a0b1 8f508b4 -- lib`. This spans eight engine files and one
development task. No public driver format or saved callback name changed.

## What became easier to check

| Decision | Earlier paths | Owner and facts | What still needs a game |
| --- | --- | --- | --- |
| May undo remove this object or resource? | ManaRollback mixed the board, checkpoints and ordering rules | [ObjectDependencies](../../lib/preme/stack/object_dependencies.ex) sees availability at the rollback base, indexed uses and the proposed retained set | ManaRollback chooses the base and supplies identities. UndoDiff must restore the right objects. |
| Is any mode answer possible? | Spell, activation, trigger placement, refresh and pre-removal each checked the minimum | [ModeSpec](../../lib/preme/mode_spec.ex) gets printed modes, count, repetition and the current legal subset | Stack and Triggers determine eligibility and targetability. Stack-sensitive pre-removal still waits. Unambiguous choices require an additional uniqueness check. |
| Which plan or cost did the player choose? | Two Stack callbacks interpreted identifiers | [CastChoice](../../lib/preme/stack/cast_choice.ex) uses saved plans or payable options at the time of the question | Stack refreshes permissions before a pending plan is chosen. A selected plan supplies costs for later steps. Refreshing an additional cost restores just that question to the queue. |
| Which damage occurrences exist? | Two passes in Collection | [DamageBatch](../../lib/preme/triggers/damage_batch.ex) sees executed hits after prevention. Object totals use sorted IDs. Source totals use first occurrence and separate combat status. | Collection keeps individual hits for recipient-specific triggers and finds observers. |

The mode check has the strongest evidence of reduced duplication. A reviewer
can exercise all five minimum-count decisions by changing one predicate.
Prompt maxima still reflect printed bounds. The validator checks IDs against
the legal subset. For casting, one name can refer to two plans, while
additional costs accept the first matching name. The projected indices
disambiguate both. The [driver witness](../../test/preme/engine_api_test.exs)
submits both plans and both surviving costs, rejects the filtered index
and checks the life paid. A bystander leaves on either side of the plan
choice. In a separate three-player case, a departing target removes a
mode without changing the question ID.

## Evidence and limits

The [bounded models](local-reasoning.md) run with plain Elixir. In temporary
copies of the four owners, each of these edits caused an assertion failure.

| Owner | First edit | Second edit |
| --- | --- | --- |
| ObjectDependencies | Allow restoration by a retained action | Reverse the untap direction |
| ModeSpec | Require more than the minimum | Offer repeatable choices with no legal mode |
| CastChoice | Use a filtered position as the cost index | Accept the first ambiguous plan |
| DamageBatch | Reverse source order | Treat all damage as combat |

The rollback comparison covers 48 checkpoints and 224 responses. These
checks preserve prior behavior. The bounded models make a different claim
about the rule on small inputs. For two seeds and every subset of two
mana sources, the driver tests also compare the complete state after
sampling then cancelling with cancelling then sampling. Neither verifies every possible game.

The first release check caught stale damage fault locations. Three plans
span grouping and observer discovery. Each edit can now override its plan's
source so the same fault labels and witnesses follow the responsible code.
All 12 faults caused assertion failures after clean baselines. Run the
witnesses with separate output directories.

```sh
for plan in damage_batch hurt hurt_review; do
  MIX_ENV=test mix preme.mutations "tmp/$plan" --plan "scripts/vintage_${plan}_faults.json"
done
```

## How the measurements affected the decision

The library grew by 41 lines. The largest ten files shrank by 56 lines.
Three new runtime edges point to decision owners. Compile and export
edges and the 47, 11 and 4 file dependency groups stayed unchanged.
The standalone set grew from 18 to 23 files, including two existing
specification modules. Counting all 471 additional standalone lines as
newly separated logic would overstate the change.

Keep these signals advisory. The extra edges are easy to explain and
the large dependency group remains a separate investigation. The edits
to fault plans are a concrete cost of moving code that the library graph
misses. For the next review, record which files a reviewer had to open
to locate a decision, which parallel paths they missed and which tests
caught those omissions. Compare tasks of similar scope before claiming
a reduction in review time.
