# Oracle adapter guide to card ordering

Use this guide when an engine prompt asks a player to put cards in order.
The engine determines which cards are eligible and validates the permutation.
The adapter selects an answer from the scenario. See the
scenario choice definitions and
automatic answers.

## Choosing and submitting an answer

[CardOrder.answer/4](../../lib/preme/oracle/card_order.ex) receives the current
context, the player named by the prompt, the prompt itself and the choice pool.
Its result determines the next step.

| Result | Caller responsibility |
| --- | --- |
| `{:ok, pool, ids}` | Submit the ordered object IDs once, retaining the returned pool. |
| `{:unanswered, pool}` | Apply the ordinary missing-answer or illegal-step policy with this pool. |
| `{:fail, reason}` | Propagate the diagnostic unchanged. |

An explicit illegal answer is tried first against the current immutable state.
Rejection consumes that choice. Acceptance fails the scenario. No resulting
state or events from the probe enter the live action. The caller still needs
the updated pool even when a required library answer is absent.

[StepExecutor](../../lib/preme/oracle/step_executor.ex) has three callers because
the work to resume differs.

| Caller | What must survive the prompt |
| --- | --- |
| `resolve_prompts/6` | Ordinary response handling, automatic combat policy and illegal-step exploration. |
| `handle_action_result/6` | The original actor and action, including a later mana choice and checks for unused answers. |
| `continue_explicit_mana_source/6` | The chosen mana, remaining payment sources and the original payment context. |

The last two callers handle graveyard ordering during costs. Both update the
context with the events emitted on pause before resolving labels. For example,
milling moves the cards to the graveyard before asking their owner for the
order. [LiveLabels](../../lib/preme/oracle/live_labels.ex) follows each stable
entity ID to its current object ID. Looking up the pre-move object would give
the wrong answer. Settling that order must not emit the move events again.

## Defaults at t07

- Graveyard order uses the presented order when omitted. Use the prompt owner's
  choices even when another player initiated the action.
- Library order uses the presented order only for zero or one card or when
  all cards have the same comparison key. Labeled and face-down cards use
  their entity identity. Other cards use their name and owner.
- [ChoicePool](../../lib/preme/oracle/choice_pool.ex) consumes top and bottom
  answers separately when the scenario supplies both. Both lists run top first.

## Regression checks

Run `scripts/architecture/verify.sh --quick` to compare the t07 adapter outcomes,
including exact failure messages. The [focused tests](../../test/preme/card_order_test.exs)
exercise pool consumption and object identity. The [t05 suite](../../test/preme/slice_t05_graveyard_order_test.exs)
covers multiplayer departures, token handling, mana abilities and event delivery.
