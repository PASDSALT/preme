# Adding a filter

Paths below start in `lib/preme/`. For a new event, see [Adding an event](adding-an-event.md); for a new effect instruction, see [Adding an effect shape](adding-an-effect-shape.md); for a new condition, see [Adding a condition](adding-a-condition.md); for a new amount, see [Adding an amount](adding-an-amount.md).

1. Define the term in `predicate.ex`. In `ir/validator.ex`, add a general atom to
   `@predicate_atoms` or a restricted form to `do_validate_predicate/3`. Check target,
   payment, trigger and zone modes separately. Reject uses that need unavailable choices.
2. Add facts to both the context type and `context_for_object/3` in `predicate.ex`.
   Supply them for live objects and last-known information. Record new history at
   the event that establishes it and reset it at the right turn boundary.
3. Implement `matches_object?/3` in `predicate/match.ex`. Read required facts with
   `fact!/2`. Decide how `matches_player?/3` handles the filter, including the
   object-only list. Check normalization, stack eligibility and target slot references
   in `target_spec.ex` if relevant.
4. In `rules_text.ex`, handle standalone and conjunct wording in
   `do_format_predicate/3` and `classify_conjunct/4`. Check positive, negative,
   singular and plural phrases in targets and costs.
5. Register decoded atoms in `templates/decoder/tables.ex`. Add grammar to
   `templates/subject_parts.yaml` at the repository root, including static eligibility.
   Check `templates/slots.ex` for whole phrases such as “each …”. For a new
   instruction, update its decoder, validator, IR and `effects/vm.ex` together.
6. Run `mix test test/preme/contextual_filter_test.exs test/preme/target_wording_test.exs`.
   The first test file derives examples from validator heads. Supply sample values
   for new variables and add a board where changing the fact reverses the answer.
   Include a departed object when history matters.

Follow the [card and release checks](adding-an-event.md#card-and-release-checks)
after changing grammar, support or engine behavior.
