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

## Card-filter slots in `templates/slots.ex`

Five card-noun filter slots share canonical predicate ASTs in `@card_predicates`
inside `lib/preme/templates/slots.ex`, while each position keeps its own
accepted phrase list and surface contract explicit:

| Slot | Surface owned by slot | `:card` in slot IR | Definition in `slots.ex` |
|---|---|---|---|
| `:card_filter` | Bare phrase (article and `"card"` live in template) | No (GY/replacement templates wrap `:card`) | `@card_filter_bare_phrases` (`@shared_bare_card_filters`) + `@basic_land_type_set` |
| `:hand_cycling_card_filter` | Bare phrase (`"Each {filter} card in your hand"`) | No (template wraps `{:in_zone, :your_hand}` and `:card`) | `@hand_cycling_card_filter_map` (`@shared_bare_card_filters ++ [...]`) |
| `:hand_card_filter` | Article + phrase + `"card"` | Yes (`{:and, [:card, ...]}`) | `@hand_card_filter_map` |
| `:search_card_filter` | Article + phrase + `"card with mana value ..."` | Yes (`{:and, [:card, pred, mv]}`) | Local `parse_value(:search_card_filter, ...)` + `slot_regex_fragment/2` |
| `:look_reveal_card_filter` | Article + phrase (`"card"` stays in template) | No (`"a permanent"` returns `:permanent_card`) | `@look_reveal_card_filter_map` + local subtype-or-land regex |

### Adding a phrase in only one position

1. **Reuse or define the predicate once:** check `@card_predicates` first. If
   the bare predicate does not exist yet (for example, `"planeswalker" => {:type, :planeswalker}`),
   add it once to `@card_predicates`. Do not add it to `@shared_bare_card_filters`
   unless both `:card_filter` and `:hand_cycling_card_filter` should accept it.
2. **Opt in only the target slot:**
   - **`:card_filter` only:** change `@card_filter_bare_phrases` from
     `@shared_bare_card_filters` to `@shared_bare_card_filters ++ ["<phrase>"]`.
     Both `@card_filter_map` and `slot_regex_fragment(:card_filter, _)` derive
     from `@card_filter_bare_phrases`; `:hand_cycling_card_filter` stays unchanged.
   - **`:hand_cycling_card_filter` only:** append `"<phrase>"` to the list in
     `@hand_cycling_card_filter_map`. Its parser and regex derive from that map;
     `:card_filter` stays unchanged.
   - **`:hand_card_filter` only:** add `{"a <phrase> card", ["<key>"]}` (or
     multiple keys in exact conjunction order) to `@hand_card_filter_map`. Its
     `:card` wrapper, parser, and regex derive from that list.
   - **`:look_reveal_card_filter` only:** add `{"a" | "an", "<key>"}` to
     `@look_reveal_card_filter_map`. Its closed parser lookup, manifest table,
     and closed regex alternation derive from that map.
   - **`:search_card_filter` only:** add an explicit mana-value branch in
     `parse_value(:search_card_filter, ...)` using `Map.fetch!(@card_predicates, ...)`
     and the matching alternation in `slot_regex_fragment(:search_card_filter, _)`.
     Always require a mana-value (or other disjoint) qualifier so it cannot
     overlap `search_library_hand_reveal` (`:card_filter`).
3. **Verify:** run `mix test test/preme/card_filter_grid_test.exs test/preme/slot_patterns_test.exs test/preme/slot_manifest_test.exs`,
   update the comparison grid rows for the newly accepted cells, refresh the
   compiler manifest snapshot if `Manifest.check_snapshot/1` reports drift, and
   confirm zero multi-match lines across the Vintage pool.
