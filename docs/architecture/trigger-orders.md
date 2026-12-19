# Oracle adapter guide to trigger ordering

[TriggerOrder](../../lib/preme/oracle/trigger_order.ex) maps scenario entries
to IDs from a pending trigger batch. It handles two kinds of evidence.
[StepExecutor](../../lib/preme/oracle/step_executor.ex) owns the prompt loop,
automatic ordering, submission, diagnostics for unanswered prompts and tracking
of the resulting stack objects.

## Explicit order

Call `translate_trigger_order(labels, triggers, entries)` with the original
batch. The scenario lists the top trigger first. The engine expects the bottom
one first. Each match consumes one pending instance and prepends its ID to
the answer. The engine checks that the submitted permutation is complete.

| Entry detail | Identity used for matching |
| --- | --- |
| Bare source | Prefer remaining ungranted triggers, then consider granted triggers. |
| `trigger` without `from` | Match the source's own ability. |
| `trigger` with `from` | Match the grantor, even when the grantor is the source. |
| `line` | Compare the grantor's line for a grant and the ability's own line otherwise. |
| `for` | Match the entity named by the triggering event. |

The matcher follows stable entity IDs. The current object may already have
changed zones. A delayed own trigger with no line can break an otherwise
ambiguous tie when neither grantor nor line was specified.

Keep the original batch and the remaining instances separate. Suppose one
ability fired for A and B. Naming A first leaves only B, but omitting the
event object on the second entry is still ambiguous under the t07 policy.
Check ambiguity against the entire batch for that ability. A pending instance
with no labelable event object can still match an unqualified entry.

## When explicit order is absent

The executor first handles illegal-action exploration and interchangeable
triggers. For other batches, `order_from_trigger_targets/4` peeks at the
player's target entries. The entries must cover the batch and the triggers
must share an origin. Distinguishable event objects require matching individual
instances. Otherwise keep the presented order after validating any supplied
event labels.

The result is an ordered ID list wrapped in `{:ok, ids}`, a diagnostic in
`{:fail, reason}`, or `false` if no order can be inferred. Leave the target
entries available for the later targeting prompts.

## Verification

Run `scripts/architecture/verify.sh --quick` to compare the two result digests
against the pinned t07 helpers. The [fixture](../../scripts/architecture/trigger_orders.exs)
uses batches of two synthetic instances and includes rejected and incomplete
answers. It exercises helper behavior, including exact errors. It does not
measure whole-game coverage. Use the [focused tests](../../test/preme/trigger_order_test.exs)
and [t06 integration tests](../../test/preme/slice_t06_for_on_trigger_entries_test.exs)
to diagnose differences.
