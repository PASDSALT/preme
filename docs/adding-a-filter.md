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

## Permanent noun meanings and permanent-filter slots

Repeated singular permanent noun meanings live in one leaf module,
`Preme.Templates.PermanentNouns` (`lib/preme/templates/permanent_nouns.ex`),
shared by `Preme.Templates.Slots` and `Preme.Templates.AmountGrammar`. Each
noun maps to the list of extra conjuncts added onto `:permanent`:
`"permanent"` maps to `[]` (unrestricted permanent), typed nouns map to
`[{:type, atom}]`, and repeated compound nouns (`"nonland permanent"`,
`"artifact or creature"`, `"artifact or enchantment"`) map to their canonical
conjunct list. Missing or invalid nouns return `:error` (never `nil`), so an
unrestricted permanent cannot be confused with an unknown word.

Each permanent-filter slot in `lib/preme/templates/slots.ex` keeps its own
accepted wording, source exclusion (`:other`), controller scope, token
restrictions, and IR wrapper explicit:

| Slot | Accepted nouns & surface | `:other` & controller ownership | Trigger wrapper | Definition in `slots.ex` |
|---|---|---|---|---|
| `:permanent_trigger_filter` | All 6 core nouns under `<det> [nontoken] [non-Sub] <noun> you control`, 3 closed literals, plus colored/power/keyword creature and subtype branches | Slot emits `:other` / `:nontoken` / `{:controller, :you | :opponent}`; bare `"another creature"` and `"a creature"` stay excluded for dedicated prefixes | Yes (`{:predicate, ...}`) | `@permanent_trigger_nouns`, `@permanent_trigger_literal_map`, `parse_permanent_trigger_filter/3`, `permanent_trigger_pred/4` |
| `:sac_permanent_filter` | Closed 2 phrases: `"a land"`, `"another creature"` | Slot emits `:other` (after type) and implicit `{:controller, :you}` (CR 701.17a) | No | `@sac_permanent_filter_map` |
| `:choose_own_permanent` | Restricted 5 core nouns (`land`, `creature`, `permanent`, `artifact`, `enchantment`; no `planeswalker`, compounds, or subtypes) + closed modifier list | Slot emits `:other` (guarded on spells/prior targets by `Matcher.check_static_other_slot/4`) and **omits** controller; template (`you`/`they control`) and consumers (`ObjectChoices.choose_and_move_candidates`, `Replacements.entry_offer`) enforce acting-player control; bare `"a permanent"` unwraps to `:permanent` | No | `@choose_own_permanent_nouns`, `parse_choose_own_permanent/2` |
| `:copy_permanent_filter` | Closed 11 phrases (`any ... on the battlefield`, `a/an ... you control`, `a creature an opponent controls`, disjunctions, `nonland permanent`) + power/subtype branches | Slot emits controller when stated (`:you`, `:opponent`) and **never** emits `:other`; `Replacements` excludes `entering_oid` (CR 707.5) | No | `@copy_permanent_filter_map`, `parse_copy_permanent_filter/2` |

### Adding a permanent phrase in only one position

1. **Reuse or define the noun once:** check `Preme.Templates.PermanentNouns`
   first. Core nouns belong in `@core_nouns` and repeated compounds in
   `@compound_nouns`. Never encode an unrestricted permanent as `nil`.
2. **Opt in only the target slot in `lib/preme/templates/slots.ex`:**
   - **`:permanent_trigger_filter`:** add to `@permanent_trigger_literal_map`
     (checked automatically by `SlotPatternsTest`) or the specialized branch in
     `parse_permanent_trigger_filter/3`. Never add bare `"another creature"` or
     `"a creature"` without retiring the competing prefixes in `templates/prefixes.yaml`.
   - **`:sac_permanent_filter`:** add a `{det, noun, other?}` tuple to
     `@sac_permanent_filter_map`. Remember `Matcher.parse_may_sacrifice_header/2`
     also parses `"If you do,"` through this slot.
   - **`:choose_own_permanent`:** extend `@choose_own_permanent_nouns` (shared
     by both `PermanentNouns.fetch_allowed/2` and `slot_regex_fragment/2`) or
     `parse_choose_own_permanent_mod/1`. Never bake `{:controller, :you}` into
     this slot, because `player_returns_own_permanent_to_hand` binds opponents.
   - **`:copy_permanent_filter`:** add a `{det, noun, scope}` tuple to
     `@copy_permanent_filter_map` (shared by parser, manifest `closed_values`,
     `SlotPatternsTest`, and `slot_regex_fragment/2`).
3. **Verify:** run `mix test test/preme/permanent_noun_grid_test.exs test/preme/permanent_nouns_test.exs test/preme/slot_patterns_test.exs test/preme/slot_manifest_test.exs`,
   update the comparison grid rows, refresh the compiler manifest snapshot if
   `Manifest.check_snapshot/1` reports drift, and verify zero multi-match lines
   across the Vintage pool.
