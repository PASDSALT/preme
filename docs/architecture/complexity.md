# Measuring local reasoning

The goal is to understand, change and verify a decision with less surrounding
knowledge. Keep card expansion paused while testing this approach. A coordinator
can legitimately connect many systems. It should gather facts, sequence effects
and apply results while the rule owner decides the answer.

## What blocks a change

Run `scripts/architecture/check.sh` from a checkout with dependencies installed.
CI and both modes of `verify.sh` use it. The checks require no card snapshot.

* Register each isolated decision in [rule_files.exs](../../scripts/architecture/rule_files.exs)
  and add a bounded test. The plain Elixir suite exercises these files without
  the application. The compiled xref graph also checks unexercised paths. Every
  project edge from a registered file must end in another registered file.
  Board queries such as Combat.BlockPair belong outside this set.
* [Private representation and direction checks](../../scripts/architecture/boundaries.exs)
  restrict the three reserved binding atoms to their specific writers, readers
  and name escaper. Driver, compiler and Oracle directories cannot inspect the
  continuation key except for the Oracle's forbidden-key lists and three
  independent verification functions. Policy implementations cannot directly
  depend on GameState, Stack, Effects.VM or EventPipeline. Runtime modules
  cannot depend back on the view layer (`Projection.*` view/details/events/facts
  and `Prompt.Choices`), and `Templates.*` cannot add new runtime coordinator
  edges outside the explicitly tracked `ManifestGaps` and `RuntimeSemantics`
  audit modules.
* These are checks on literal source references and compiled file edges.
  They cannot establish the safety of dynamic dispatch, indirect data flow
  or code in other repositories. Review external consumers against the
  [driver contract](engine-api.md). Auto and Session are trusted engine
  adapters. Only their projected decisions belong in a policy.
* A change to a shared offer or validator needs a comparison against accepted
  replies, including refusals and invalidated choices. CI runs the synthetic
  [engine API tests](../../test/preme/engine_api_test.exs) offline. Add a
  witness for each new family. Keep independent expectations even if both
  paths use the same predicate.

Review edits to these checks like changes to the contract they protect.
Explain a new exception, its exact scope, owner and removal condition.
Changes to the standalone registry should also explain any removed evidence.

## What to measure

At a cycle boundary use a full checkout and the same Elixir and OTP versions.

```sh
scripts/architecture/health.sh > /tmp/preme-health.md
diff -u docs/architecture/health-587a0b1.md /tmp/preme-health.md
```

The [initial report](health-587a0b1.md) records the library at 587a0b1.
Keep that reference and save another report with each major checkpoint.
Record the range reviewed and explain consequential changes in the cycle note.
A diff invites investigation. No size, edge, complexity or coverage threshold
blocks a change. Do not split files, hide dependencies or weaken types merely
to improve a measure.

* The graph is test-environment Mix xref. Groups are strongly connected
  components of files across all edge kinds. Report membership because
  equal counts can hide a change of responsibility.
* Lines count newlines. Clauses count written def, defp and defdelegate
  declarations. Branch forms count if, unless, case, cond, with, receive
  and try nodes. This is a rough navigation aid. It misses branching
  through patterns and says nothing about rule correctness.
* Specs are matched to distinct public module, name and declared arity
  combinations, counting a default argument at full arity. Generated code
  and macros are outside the intended measure. The API set is listed in
  [health.exs](../../scripts/architecture/health.exs). Shared leaf support
  (`events.ex`, `templates/clause_recorder.ex`) is reported separately from
  standalone rule kernels so struct and macro counts do not inflate rule
  isolation metrics. Review actual fact and result types, especially where a
  map crosses an ownership boundary.
* Change frequency uses the last 50 non-merge commits touching lib, counting
  currently tracked source paths. Renames start a new history. The report
  highlights pairs touched together at least three times with no direct edge
  today. Check for shared data formats and routine batch edits before
  inferring duplication. Commit width is a proxy. Use the entire fix or
  mechanic range to judge how far a real change spread.

## Initial observations

The largest group grew from 28 to 47 files between 9419942 and 587a0b1
because `Prompt.describe/2` lived on the low-level `Prompt` struct module
and called `Projection` and `Prompt.Choices`. Moving prompt description to
`Projection.describe_prompt/2` returned the largest group to 28 files
(freeing 19 files) without indirection, and `boundaries.exs` now keeps the
view layer one-way.

Runner and Reproducer changed together in four commits. Both depend on
attempt semantics. Keep a shared replay witness and check each format change
for divergent interpretations. The compiler's RuntimeSemantics and ManifestGaps
also consult runtime defaults. Preserve single ownership when separating
these concerns.

## What a reviewer should record

For each change, record the decision and owner in [OWNERSHIP.md](OWNERSHIP.md)
and link the evidence in the [roadmap](local-reasoning.md) or a cycle note.

1. What independent paths previously answered the question? Which still do?
   Name the shared fact and the decision each consumer makes. Which consumers
   count different units or observe the fact at a different time?
2. What facts are needed and at what instant? Does the decision need an
   unrestricted state, a narrow snapshot or only ordinary values?
3. What can be checked in isolation? Record the bounds, independent model
   and integration witnesses, including failures that escaped earlier checks.
4. Which production files outside the owner changed and why? Which contracts
   changed? Compare with a similar earlier task before inferring improvement.

During rollback, casting and trigger work, collect these observations before
promoting another check. At the expansion decision and roughly every five
expansion cycles, ask a fresh reviewer to examine the report diff, ownership
guide and changes before reading the rationale. Look for competing owners,
representation leaks and rules returning to coordinators. Reviewers should
explain which change they would now find easier or harder.

See the [static tool trial](decision-review.md#static-tool-trial) on eight seeded mistakes. Defer additional
boundary libraries until the direction of dependencies has proved useful.
