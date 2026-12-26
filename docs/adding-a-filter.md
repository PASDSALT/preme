# Adding a filter

Paths below start in `lib/preme/`. For a new event, see [Adding an event](adding-an-event.md); for a new effect instruction, see [Adding an effect shape](adding-an-effect-shape.md); for a new condition, see [Adding a condition](adding-a-condition.md); for a new amount, see [Adding an amount](adding-an-amount.md).

1. Define the term in `predicate.ex`. In `ir/validator.ex`, add a general atom to
   `@predicate_atoms` or a restricted form to `do_validate_predicate/3`. Check target,
   payment, trigger and zone modes separately. Reject uses that need unavailable choices.
2. Add facts to `@type context` in `predicate.ex` and populate them once in
   `predicate/facts.ex` (`build_object_facts/9` for per-object facts, or the
   `%Predicate.Facts{}` constructors + `object_context/3` for observer/source
   facts, making unavailable contexts explicit as `:unavailable`). Supply them
   for live objects and last-known information. Record new history at the event
   that establishes it and reset it at the right turn boundary.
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

## Card, graveyard, hand, cycling, and discard filter slots in `templates/slots.ex`

Repeated card-zone predicate meanings live in one leaf module,
`Preme.Templates.CardPredicates` (`lib/preme/templates/card_predicates.ex`),
consumed by `Preme.Templates.Slots`. Each phrase maps canonically to its flat
conjunct list (`conjuncts/1`), while `fetch/1` projects single-element lists to
their bare predicate and multi-element lists (`"basic land"`, `"artifact creature"`)
to `{:and, list}`. This lets callers preserve flat versus nested conjunctions
without duplicating predicate definitions.

* **Battlefield permanent vs card-zone permanent vs discard permanent:**
  - On the battlefield (CR 110.1), `Preme.Templates.PermanentNouns` maps
    unrestricted `"permanent"` to `[]` (any permanent on the battlefield, zero
    card-type conjuncts).
  - In hand, library, and graveyard card zones (CR 110.4a), `CardPredicates`
    maps `"permanent"` to `:permanent_card` (consumed by
    `:look_reveal_card_filter`, `:choose_hand_card`, and
    `:choose_hand_cards_plural`).
  - Discard costs enumerate `CardPredicates.permanent_card_types_predicate/0`
    (`{:or, [{:type, :artifact}, {:type, :battle}, {:type, :creature}, {:type, :enchantment}, {:type, :land}, {:type, :planeswalker}]}`)
    under `:card` (including `:battle`, uncolored only). Preserve that distinction.

Each position in `lib/preme/templates/slots.ex` keeps its own accepted wording,
surface contract, wrappers, color-prefix rules, exclusions, quantities, and
subtype fallbacks explicit:

| Position | Surface owned by position | `:card` / conjunction shape in IR | Definition in `slots.ex` |
|---|---|---|---|
| `:card_filter` | Bare phrase (article and `"card"` live in template) | Bare (`fetch!/1`; GY/replacement templates wrap nested `{:and, [:card, "$filter"]}`) | `@card_filter_bare_phrases` (`@shared_bare_card_filters`) + `@basic_land_type_set` |
| `:hand_cycling_card_filter` | Bare phrase (`"Each {filter} card in your hand"`) | Bare (`fetch!/1`; template wraps `{:in_zone, :your_hand}` + `:card`, nested) | `@hand_cycling_card_filter_map` (`@shared_bare_card_filters ++ [...]`) |
| `:hand_card_filter` | Article + phrase + `"card"` | Wrapped `{:and, [:card, ...]}` | `@hand_card_filter_map` |
| `:search_card_filter` | Article + phrase + `"card with mana value ..."` | Wrapped `{:and, [:card, pred, mv]}` | Local `parse_value(:search_card_filter, ...)` + `slot_regex_fragment/2` |
| `:look_reveal_card_filter` | Article + phrase (`"card"` stays in template) | Bare (`"a permanent"` -> `:permanent_card`) | `@look_reveal_card_filter_map` + local subtype-or-land regex |
| `:gy_unearth_filter` | Bare phrase (`"Each {filter} card in your graveyard"`) | Bare (`fetch!/1`; template wraps `{:in_zone, :your_graveyard}` + `:card`, nested) | `@gy_unearth_filter_phrases` / `@gy_unearth_filter_map` |
| `:gy_encore_filter` | Bare phrase (`"Each {filter} card in your graveyard"`) | Bare (`fetch!/1`; stricter subset of unearth; template wraps zone + `:card`, nested) | `@gy_encore_filter_phrases` / `@gy_encore_filter_map` |
| `:cycling_type` | Capitalized type/subtype prefix (`"{kind}cycling"`) | Flat `{:and, [:card \| conjuncts]}` (all 9 card types, `"Basic land"`, permanent/spell subtypes) | `@cycling_type_card_types`, `parse_value(:cycling_type, ...)` |
| `:choose_hand_card` / `:choose_hand_cards_plural` | Article/plural + modifier + noun + `"card(s)"` | Flat `[:card \| conjuncts] ++ mods` (`"permanent"` -> `[:permanent_card]`); noun before modifier | `NounPositions` (`@modifier_noun_specs` derives both regex fragment and parser once) |
| `:hand_reveal_card` | Article + basic-land disjunction or permanent subtype (`"card"` stays in template) | Bare `{:subtype, st}` or `{:or, [{:subtype, st1}, {:subtype, st2}]}` | `NounPositions` (`@hand_reveal_rules` derives both regex fragment and parser once) |
| `:cost_list` discard costs | `"Discard <qty> [other] [color] <desc> card(s) [at random]"` | Flat `{:and, [:card \| color \| conjuncts \| other]}`; uncolored-only `"basic land"` and 6-type `"permanent"` (incl. `:battle`) | `@discard_card_filter_types`, `@discard_noncolor_conjuncts`, `@discard_uncolored_only_conjuncts`, `parse_discard_cost_phrase/2` |

Graveyard targeting/mass slots (`:gy_return_subject`, `:gy_exile_subject`,
`:gy_exile_single_subject`, `:gy_exile_multi_subject`, `:gy_cast_subject`,
`:gy_flashback_subject`, `:gy_mass_subject`) belong to the truly independent
compositional `Preme.Templates.SubjectGrammar` (`templates/subject_parts.yaml`),
and `:gy_card_types_scope` is a closed graveyard-scope enum.

### Adding a phrase in only one position

1. **Reuse or define the predicate once:** check `Preme.Templates.CardPredicates`
   first. Add a new canonical card phrase once in `@compound_conjuncts` (as its
   flat conjunct list) rather than duplicating predicate ASTs inside `Slots`.
   Do not add it to `@shared_bare_card_filters` unless both `:card_filter` and
   `:hand_cycling_card_filter` should accept it.
2. **Opt in only the target position in `lib/preme/templates/slots.ex`:**
   - **`:card_filter` only:** extend `@card_filter_bare_phrases`.
   - **`:hand_cycling_card_filter` only:** append to `@hand_cycling_card_filter_map`.
   - **`:hand_card_filter` only:** add `{phrase, keys}` to `@hand_card_filter_map`.
   - **`:look_reveal_card_filter` only:** add `{art, key}` to `@look_reveal_card_filter_map`.
   - **`:search_card_filter` only:** add an explicit mana-value branch in
     `parse_value(:search_card_filter, ...)` using `CardPredicates.fetch!/1`
     and the matching alternation in `slot_regex_fragment(:search_card_filter, _)`.
     Always require a mana-value (or other disjoint) qualifier so it cannot
     overlap `search_library_hand_reveal` (`:card_filter`).
   - **`:gy_unearth_filter` / `:gy_encore_filter` only:** add the phrase to
     `@gy_unearth_filter_phrases` or `@gy_encore_filter_phrases` (parser,
     `slot_regex_fragment/2`, manifest `closed_values`, and `SlotPatternsTest`
     derive automatically from the slot map).
   - **`:choose_hand_card` / `:choose_hand_cards_plural` / `:hand_reveal_card`:** edit the
     single position definition in `lib/preme/templates/noun_positions.ex`
     (`@modifier_noun_specs` for `:choose_hand_card` / `:choose_hand_cards_plural`,
     or `@hand_reveal_rules` / `rule_pattern/4` for `:hand_reveal_card`). Both
     `Slots.compile_pattern/4` regex fragments and `Slots.parse_value/3` derive
     from that single definition; do not edit `slot_regex_fragment/2` in
     `slots.ex`.
   - **Discard costs (`:cost_list`):** add to `@discard_noncolor_phrases` for
     both bare and color-prefixed discard costs, or to
     `@discard_uncolored_only_conjuncts` for uncolored-only phrases. Never
     replace the six-type permanent disjunction (including `:battle`) with
     `:permanent_card` or battlefield `:permanent`.
3. **Verify:** run `mix test test/preme/card_filter_grid_test.exs test/preme/card_graveyard_discard_grid_test.exs test/preme/card_predicates_test.exs test/preme/slot_patterns_test.exs test/preme/slot_manifest_test.exs`,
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
| `:permanent_trigger_filter` | All 6 core nouns under `<det> [nontoken] [non-Sub] <noun> you control`, 3 closed literals, plus colored/power/keyword creature and subtype branches | Slot emits `:other` / `:nontoken` / `{:controller, :you | :opponent}`; bare `"another creature"` and `"a creature"` stay excluded for dedicated prefixes | Yes (`{:predicate, ...}`) | `NounPositions` (`@permanent_trigger_literal_map`, `@permanent_trigger_rules`, `rule_pattern/4` — derives both regex fragment and parser) |
| `:sac_permanent_filter` | Closed 2 phrases: `"a land"`, `"another creature"` | Slot emits `:other` (after type) and implicit `{:controller, :you}` (CR 701.17a) | No | `Slots` (`@sac_permanent_filter_map`) |
| `:choose_own_permanent` | Restricted 5 core nouns (`land`, `creature`, `permanent`, `artifact`, `enchantment`; no `planeswalker`, compounds, or subtypes) + closed modifier list | Slot emits `:other` (guarded on spells/prior targets by `Matcher.check_static_other_slot/4`) and **omits** controller; template (`you`/`they control`) and consumers (`ObjectChoices.choose_and_move_candidates`, `Replacements.entry_offer`) enforce acting-player control; bare `"a permanent"` unwraps to `:permanent` | No | `NounPositions` (`@modifier_noun_specs[:choose_own_permanent]` — derives both regex fragment and parser) |
| `:copy_permanent_filter` | Closed 11 phrases (`any ... on the battlefield`, `a/an ... you control`, `a creature an opponent controls`, disjunctions, `nonland permanent`) + power/subtype branches | Slot emits controller when stated (`:you`, `:opponent`) and **never** emits `:other`; `Replacements` excludes `entering_oid` (CR 707.5) | No | `NounPositions` (`@copy_permanent_filter_map`, `@copy_permanent_rules`, `rule_pattern/4` — derives both regex fragment and parser) |

### Adding a permanent phrase in only one position

1. **Reuse or define the noun once:** check `Preme.Templates.PermanentNouns`
   first. Core nouns belong in `@core_nouns` and repeated compounds in
   `@compound_nouns`. Never encode an unrestricted permanent as `nil`.
2. **Opt in only the target position (edit once; regex and parser derive together):**
   - **`:permanent_trigger_filter`:** edit `lib/preme/templates/noun_positions.ex`
     (`@permanent_trigger_literal_map` or `@permanent_trigger_rules` + `rule_pattern/4`).
     Never add bare `"another creature"` or `"a creature"` without retiring the
     competing prefixes in `templates/prefixes.yaml`.
   - **`:sac_permanent_filter`:** add a `{det, noun, other?}` tuple to
     `@sac_permanent_filter_map` in `lib/preme/templates/slots.ex`. Remember
     `Matcher.parse_may_sacrifice_header/2` also parses `"If you do,"` through this slot.
   - **`:choose_own_permanent`:** edit `@modifier_noun_specs[:choose_own_permanent]`
     in `lib/preme/templates/noun_positions.ex` (`allowed_nouns`, `determiners`,
     or `simple_modifiers`). Both regex boundary and parser update together. Never
     bake `{:controller, :you}` into this slot, because
     `player_returns_own_permanent_to_hand` binds opponents.
   - **`:copy_permanent_filter`:** edit `lib/preme/templates/noun_positions.ex`
     (`@copy_permanent_filter_map` or `@copy_permanent_rules` + `rule_pattern/4`).
3. **Verify:** run `mix test test/preme/noun_position_boundaries_test.exs test/preme/noun_positions_test.exs test/preme/permanent_noun_grid_test.exs test/preme/permanent_nouns_test.exs test/preme/slot_patterns_test.exs test/preme/slot_manifest_test.exs`,
   update the comparison grid rows, refresh the compiler manifest snapshot if
   `Manifest.check_snapshot/1` reports drift, and verify zero multi-match lines
   across the Vintage pool.
