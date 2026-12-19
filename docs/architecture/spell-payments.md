# Spell casting costs and payment

The entry point for this part of casting is
[Stack.lock_and_pay_cast_costs/4](../../lib/preme/stack.ex). Choices of cast
plan, modes, X, targets and divisions are already made. Follow the request
through these stages to find the owner of a decision.

| Stage | Owner | Result |
| --- | --- | --- |
| Lock cost | [CastCost.lock/3](../../lib/preme/stack/cast_cost.ex) | Updated casting context and the snapshot used to compute it |
| Record cost | Stack | Total mana on the stack object |
| Zero mana | SpellPayment.validate_zero_cost/2 and Stack | Check requested helpers and remaining costs before continuing |
| Open payment | CastCost.prompt/5 | Serializable prompt with the original Stack callback |
| Explicit payment | [SpellPayment.validate/6](../../lib/preme/stack/spell_payment.ex) | Selected allocation, tags, unit preferences, updated context and convoking IDs, or an error |
| Automatic payment | Stack and [PaymentPlanner](../../lib/preme/payment_planner.ex) | A verified payment using the requested source policy |
| Continue or cancel | Stack | Advance to remaining non-mana costs or run the existing rollback path |

## Invariants

- Apply X to the raw cost before intrinsic reductions. If the chosen hybrid
  cost already includes additional mana, avoid adding it again and cap the
  reduction so the additional generic component survives.
- Keep the cast plan's any-type permission separate from the permission
  granted by live rules. The prompt displays their combination. Payment
  checks the live permission again after mana abilities may have resolved.
- An explicit payment reads live characteristics for helper eligibility.
  Check malformed lists and duplicates before checking keyword eligibility.
  The first error is part of the adapter's observable result.
- Pinned non-snow units restrict how much of the allocation can pay snow
  costs. Preserve both the tag preference and the unit preference.
- Helper validation appends proposed taps in convoke then improvise order,
  followed by delve moves. It reserves the delve IDs and records convoking
  objects. Stack retains the action's continuation and applies the costs
  through its commit path. An invalid answer leaves the prompt reusable.

## Evidence

The [payment replay](../../scripts/architecture/spell_payments.exs) submits
20 independent answers to each of 15 synthetic prompts. It covers ordinary
and automatic payment, cancellation, mixed helpers, pinned snow and non-snow
units, invalid objects, conflicts and duplicate IDs. Each digest includes the
original prompt and all responses. Successful results include both players'
views and filtered events. The X and object-cost replays cover adjacent stages.

Run `scripts/architecture/verify.sh --quick` for the frozen digests and
`MIX_ENV=test mix test test/preme/spell_payment_test.exs` for the focused
[contract tests](../../test/preme/spell_payment_test.exs).
