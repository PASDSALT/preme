## 41. Slice t02: Deck Cases Past Foundations (`Preme.Deck`, `Preme.Deck.Pool`, `Preme.CardDefinition`, `Preme.CardLoader`, `Preme.Templates`, `Preme.Oracle.TokenIndex`, `Preme.Oracle.Runner`, CR 100.2a, 100.5, 101.1, 108.2a–b, 113.6n, 114.5, 201.2, 205.4c, D1, D5, D14, D18)

Moves constructed deck validation (`DECKS.md`, D14) from Foundations (`data/derived/fdn.json`, 517
cards) to the full Vintage card pool (`data/derived/pool.json`, 32,454 cards), decoupling deck
legality from whether a card's abilities compile for gameplay, reading all copy-limit exceptions
(including finite `"up to N"` limits such as Seven Dwarves and Nazgûl) through the template system
even when a card's other lines do not compile, and failing loudly if a pool card's deck-construction
line cannot be read. Preserves D5 (`FileChecks` continues rejecting `tier:` on Foundations cards),
D16 (pure core, immutable `:safe`-serializable state), D18 (zero card names or per-card rules in
`lib/`), zero edits to `oracle/`, `scripts/`, `docs/agents/`, or
`baselines/template_scenario_exceptions.txt`, and zero change in which cards compile under
`mix preme.coverage --pool vintage --diff`.

### 41.1 Scope vs. Gameplay Playability (`Preme.Deck.Pool`, `Preme.GameStart`)

Today `Preme.Deck.Pool.eligible_card?/1` conflates two distinct properties:

1. **Deck-legality eligibility (CR 100.2, 100.2d, 108.2a–b, 114.5, 205.2a, 718.1, D14):** whether a
   `%Preme.CardDefinition{}` is a traditional Magic card that may appear in a constructed deck list.
   Under the 2026-12-10 D14 decision, any card in the Vintage pool (`data/derived/pool.json`) is in
   scope for deck legality whether or not the engine can compile and play it yet.
2. **Gameplay playability (`Preme.Engine.new_game/1` / `Preme.GameStart`):** whether the engine can
   actually execute a game containing that card (`supported?: true` and a playable layout).

Split these explicitly on `Preme.Deck.Pool`:

- **`@traditional_layouts`** — the closed allow-list of traditional Magic card layouts present in
  the Vintage pool (all 14 layouts in `data/derived/pool.json`):
  `["normal", "adventure", "case", "class", "flip", "leveler", "meld", "modal_dfc", "mutate",
  "prepare", "prototype", "saga", "split", "transform"]`. Excludes `"token"`, `"emblem"`,
  `"double_faced_token"`, `"art_series"`, `"planar"`, `"scheme"`, `"vanguard"`, `"augment"`,
  `"host"`, etc.
- **`@playable_layouts`** — `["normal", "adventure", "modal_dfc", "split"]` (the layouts
  `CardLoader` compiles for gameplay).
- **`Pool.eligible_card?(defn)`** — checks:
  - `layout in @traditional_layouts`,
  - `meld_result?: false` (CR 713.1b, 713.5a, 108.2a — excludes the 7 combined back faces of meld
    pairs, which Scryfall emits as standalone `layout: "meld"` records with
    `"component" => "meld_result"` in `all_parts` even though they are not cards that may be put in
    a player's deck),
  - `is_binary(name) and name != ""`,
  - `proper_list?(supertypes)`, `proper_list?(abilities)`, `proper_list?(deck_rules)`,
    `proper_list?(unreadable_deck_rules)`,
  - `traditional_types?(types)` (non-empty proper list, every type in `@traditional_types`,
    rejecting `:conspiracy`, `:dungeon`, `:phenomenon`, `:plane`, `:scheme`, `:vanguard`, and
    typeless or bogus-type structs; CR 108.2a, 205.1, 205.2a),
  - `eligible_subtypes?(subtypes)` (proper list, none in `["Attraction", "Contraption"]`).
  - Does **not** require `supported?: true`.
- **Meld back faces excluded (`CR 713.1b`, `CR 713.5a`, `CR 108.2a`).** Seven `layout: "meld"`
  records in `data/derived/pool.json` are not standalone deckable cards: they are the *combined*
  back faces of the 14 front meld cards (`CR 713.1b`: "The back faces of a meld pair are used only
  to determine the characteristics of the melded permanent that pair becomes on the battlefield";
  `CR 713.5a`: use the front face for a meld card everywhere except the battlefield). Scryfall structurally marks each of the 7 with
  `"component" => "meld_result"` in `"all_parts"`, so `CardLoader.build_base_card_definition/1`
  tags `meld_result?: boolean()` directly from `raw["all_parts"]` (zero card names, D18-compliant),
  matching by `id` or printed `name` (an oracle-cards snapshot can pair one printing's `id` with
  another printing's `id` inside `all_parts`). `Pool.eligible_card?/1` rejects `meld_result?: true`,
  so `Pool.from_oracle_ids/2` over `data/derived/pool.json`'s 32,454 IDs admits the 14 front meld
  cards and rejects the 7 meld results (`Pool.size(vintage_deck_pool) == 32_447`). Updating
  `oracle/scripts/build_scope.exs` to drop those 7 IDs from `pool.json` remains an oracle-side
  follow-up.
- **`Pool.playable_card?(defn)`** — returns `eligible_card?(defn) and defn.supported? == true and
  defn.layout in @playable_layouts`.
- **Constructor contracts:**
  - `Pool.from_oracle_ids/2` and `Pool.from_definitions/1` filter through `eligible_card?/1`, so a
    pool built from `data/derived/pool.json`'s 32,454 `oracle_id`s includes every Vintage-pool card
    (compiled or not) and still excludes tokens, emblems, Conspiracies, Attractions, Contraptions,
    and malformed structs.
  - `Pool.from_supported/1` filters through `playable_card?/1` (plus `store.valid_card_names` when
    populated), remaining the pool of gameplay-ready supported traditional cards. The
    `valid_card_names` membership test is face-aware: `CardStore` indexes a multi-face card under
    its combined `"Face1 // Face2"` name, while `CardLoader.extract_valid_card_names/1` records only
    the individual face names (CR 201.4a–d, where each face's name is choosable). So a single-faced
    definition (`faces: []`) tests `MapSet.member?(valid_names, defn.name)` and a multi-face
    definition tests every `face.name` in `valid_card_names`. Without this, all 141 supported
    `adventure`, `modal_dfc`, and `split` cards would be dropped from `from_supported/1`.
- **`Preme.GameStart.validate_deck_cards/2`:** switches from `Pool.eligible_card?/1` to
  `Pool.playable_card?/1`, so `Engine.new_game/1` continues rejecting `supported?: false` cards as
  well as nontraditional/malformed definitions.
- **`Preme.Deck.expand/2`:** continues validating via `check_normalized_deck/2` and expanding to
  `[CardDefinition.t()]`; its doc notes that `Engine.new_game/1` additionally requires every card
  to satisfy `Pool.playable_card?/1`.

### 41.2 Printed Types & Independent Deck-Rule Extraction (`Preme.CardDefinition`, `Preme.CardLoader`)

In `CardLoader.parse_card/2` today, a card that fails `check_layout`, `check_static_stats`,
`parse_mana_cost`, or `parse_multiface_card` returns early with `supertypes: [], types: [],
subtypes: [], abilities: []`, and a `normal` card that fails `Templates.compile/3` discards all
abilities (`abilities: []`). Under Vintage-pool deck validation, that would:

1. drop every non-normal layout (`transform`, `saga`, `class`, `flip`, etc.), every unsupported-mana
   card (e.g. Phyrexian mana), and every uncompiled `adventure`/`modal_dfc`/`split` card from
   `Pool.from_oracle_ids/2` because `types` would be `[]`;
2. lose `deck_rule` abilities on uncompiled cards whose other lines do not match any template yet
   (Relentless Rats, Seven Dwarves, Nazgûl, Cid, Dragon's Approach, Rat Colony, Shadowborn Apostle,
   Slime Against Humanity, Sphinx's Approach, Templar Knight).

#### New fields on `%Preme.CardDefinition{}`

Add three `:safe`-serializable fields (bringing the struct to 22 fields, well below Credo's 32-field
limit, and never projected by `Preme.Projection.for_player/2`):

```elixir
@type deck_rule ::
        {:any_number_in_deck, String.t()}
        | {:max_in_deck, String.t(), pos_integer()}

@type unreadable_deck_rule :: {pos_integer(), String.t()}
```

- `meld_result?: boolean()` (default `false`) — `true` iff the Scryfall `layout: "meld"` record is
  the combined back face of a meld pair (`"component" => "meld_result"` in `raw["all_parts"]`,
  CR 713.1b, 713.5a).
- `deck_rules: [deck_rule()]` (default `[]`) — all compiled `:deck_rule` rules extracted from the
  card's Oracle text through `Preme.Templates`.
- `unreadable_deck_rules: [unreadable_deck_rule()]` (default `[]`) — 1-based `{line, text}` pairs
  for any line that states a deck-construction copy-limit rule which failed to match a unique
  `:deck_rule` template.

#### `Preme.CardLoader` population rules

`supported?`, `unsupported_reason`, and `abilities` do not change for any card:

1. **Compiled cards (`supported?: true`):**
   - `supertypes`, `types`, `subtypes`, and `abilities` are produced exactly as today (so `abilities`
     and `baselines/pool_coverage.tsv` IR fingerprints are untouched).
   - `deck_rules` is collected from `%{kind: :deck_rule, rule: rule}` entries in `abilities` (and,
     for `adventure` / `modal_dfc` / `split`, across the compiled `faces` too — `CardLoader` today
     keeps only the first face's compiled abilities in `abilities`, so the faces are scanned
     separately).
   - `unreadable_deck_rules` comes from the same candidate scan used for uncompiled cards: any
     deck-construction candidate line (see 41.4) that is *not* covered by a collected rule is
     recorded. A compiled card therefore cannot hide an unreadable deck line behind a line that
     happened to match some other template.
2. **Uncompiled cards (`supported?: false`), on any failure path:**
   - `supported?` stays `false`, `unsupported_reason` stays identical, and `abilities` stays `[]`.
   - **Printed types:** whenever `types == []`, parse `supertypes`, `types`, and `subtypes`
     non-raisingly from the card's printed `type_line`:
     - If `raw["card_faces"]` is a non-empty list of face maps: for `"split"` layout (CR 709.4, 709.4c
       — a split card's outside-game characteristics are both halves), parse each face's
       `"type_line"` and union `supertypes`, `types`, and `subtypes`; for every other multi-face
       layout (CR 712.6a — use the front face of a double-faced card everywhere except
       the battlefield and stack, also CR 710.2 flip,
       CR 716.4 adventurer, CR 721.4 omen, CR 723.4 preparation) parse the front face's
       `"type_line"`.
     - Otherwise, parse `raw["type_line"]` (splitting on `" // "` and taking the front segment if
       present).
     - If a non-pool card has an unknown type word (e.g. `"Card"`, `"Stickers"`), keep `types: []`
       so `Pool.eligible_card?/1` rejects it cleanly.
     - Verified against all 32,454 cards in `data/derived/pool.json`: 32,454 / 32,454 parse cleanly
       into known supertypes and traditional card types, and all 12 basic lands (including `Wastes`,
       `Snow-Covered Wastes`, and the five `Snow-Covered` basic lands) receive `:basic in supertypes`
       and `:land in types`.
   - **Deck rules:** run `Preme.Templates.extract_deck_rules/3` across the card's Oracle text to
     populate `deck_rules` and `unreadable_deck_rules`. Multi-face cards follow the same face rule as
     the printed types: `"split"` scans both faces in `raw["card_faces"]` with cumulative 1-based
     line offsets, every other multi-face layout scans only the front face.

### 41.3 Deck-Rule Templates, IR, Unicode Proper Names & `ScenarioGate`

#### New template (`templates/abilities.yaml`) and IR (`Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Templates.Loader`)

Add one `:deck_rule` template beside `deck_any_number_named` in `templates/abilities.yaml`:

```yaml
  - id: "deck_up_to_named"
    kind: "deck_rule"
    cr: "100.2a"
    pattern: "A deck can have up to {limit:plural_number} cards named {name:proper_name}."
    ir:
      kind: "deck_rule"
      rule: ["max_in_deck", "$name", "$limit"]
```

- `Preme.IR.Op.ability()` extends the `:deck_rule` variant's `:rule` type to:
  `{:any_number_in_deck, String.t()} | {:max_in_deck, String.t(), pos_integer()}`.
- `Preme.IR.Validator.do_validate_ability/2` accepts
  `%{kind: :deck_rule, rule: {:max_in_deck, name, limit}}` when
  `is_binary(name) and byte_size(name) > 0 and is_integer(limit) and limit >= 1`.
- `Preme.Templates.Loader.decode_ability_ir/1` decodes
  `%{"kind" => "deck_rule", "rule" => ["max_in_deck", name_raw, limit_raw]}` via
  `decode_slot_ref_only(name_raw, :invalid_deck_rule_name_ref)` and `decode_pos_int_or_ref/1` into
  `%{kind: :deck_rule, rule: {:max_in_deck, name, limit}}`.
  Both `:deck_rule` decoders use `decode_slot_ref_only/2` for the name (never the `:not_ref`
  fallthrough of `decode_slot_ref/1`, which would accept a raw YAML string literal), so a
  `:deck_rule` template cannot embed a card-name literal in its IR and slip past
  `Checker.check_no_card_names/2`, which only knows Foundations names (D18 #5: every template must
  "contain no card name"). The raw IR stays a *list* (`["max_in_deck", "$name", "$limit"]`) so
  `Slots.extract_refs/1` — which does not traverse tuples — still sees both slot refs and
  `Checker.check_slot_parity/3` passes.
- `Preme.Characteristics.source_zones(%{kind: :deck_rule}, _opts)` already returns `[]` for any
  `:deck_rule` ability.

#### Unicode letters in `:proper_name` (`Preme.Templates.Slots`, `Preme.Templates.Normalizer`)

Today `@proper_name_word` in `lib/preme/templates/slots.ex` is `"[A-Z][A-Za-z'’-]*"` and
`@proper_word` in `lib/preme/templates/normalizer.ex` is `"[A-Z][A-Za-z0-9'’-]*"`. Both fail on
non-ASCII Latin letters such as `û` (U+00FB) in `Nazgûl` (`"A deck can have up to nine cards named
Nazgûl."`).

- Widen `@proper_name_word` in `Slots` to `"[\\p{Lu}][\\p{L}'’-]*"` (every regex consumer of
  `@proper_name_frag` in `Slots` already compiles with the `"u"` Unicode flag).
- Widen `@proper_word` in `Normalizer` to `"[\\p{Lu}][\\p{L}0-9'’-]*"` (its consumers
  `@named_span_regex` etc. already compile with `"u"`), so `"named Nazgûl"` is masked in full
  instead of truncating before `û`.
- **Zero compilation-status impact:** verified across all 32,454 Vintage pool cards and
  `baselines/pool_coverage.tsv`:
  - `deck_up_to_named` matches only Seven Dwarves (line 2; line 1 remains unmatched) and Nazgûl
    (line 4; lines 2–3 remain unmatched), so neither changes whether it compiles.
  - No compiling card uses `:proper_name` with non-ASCII letters, and no non-compiling card starts
    compiling from widening `@proper_name_word` / `@proper_word`.
  - Thus `mix preme.coverage --pool vintage --diff` stays completely clean (0 cards changing
    compilation status, 0 IR fingerprint changes).

#### Targeted deck-rule matching (`Preme.Templates.Matcher`, `Preme.Templates`)

- **`Matcher.match_deck_rule(library, %NormalizedAbility{})`:** matches a single non-modal
  normalized ability exclusively against `Enum.filter(library.abilities, &(&1.kind == :deck_rule))`
  using the existing `match_single_whole_ability/6` pipeline (pattern regex, slot parsing, IR
  instantiation, `IR.Validator`). Returns:
  - `{:ok, compiled, meta}` when exactly one `:deck_rule` template matches;
  - `:nomatch` when zero match;
  - `:ambiguous` when two or more `:deck_rule` templates match.
- **`Templates.extract_deck_rules(oracle_text, card_info, library)`:**
  - Fast path: returns `{[], []}` immediately if `oracle_text in [nil, ""]`, or if every
    `:deck_rule` template in `library` contains `"deck"` (case-insensitive) and `oracle_text` does
    not match `~r/\bdeck\b/i`. This keeps `CardLoader.load_default/1` across ~39,000 Scryfall
    records effectively zero-overhead (only ~60 records mention `"deck"`).
  - Full path: normalizes `oracle_text` with `Normalizer.normalize(oracle_text, card_info)` (which
    strips CR 207.2 parenthesized reminder text and preserves literal names after `named`) and tests
    every normalized ability line with `Matcher.match_deck_rule/2`:
    - `{:ok, %{kind: :deck_rule, rule: rule}, _meta}` -> appends `rule` to `rules`.
    - `:ambiguous` -> appends `{ab.line, ab.text}` to `unreadable`.
    - `:nomatch` -> if `ab.text` matches `@deck_rule_candidate_regex`, appends `{ab.line, ab.text}`
      to `unreadable`; otherwise ignores the line.

#### `Preme.Templates.ScenarioGate` and D14

`ScenarioGate.check/5` requires every non-Foundations template in `abilities.yaml`, `clauses.yaml`,
and `prefixes.yaml` to appear in `oracle/scenarios/templates/*.yaml` (or in the strictly-shrinking
`baselines/template_scenario_exceptions.txt`). However, under **D14**, deck-construction rules are
static and validated before a game begins rather than played in scenarios (`source_zones: []`), and
`deck_up_to_named` is used only outside Foundations (Seven Dwarves, Nazgûl).

- Exclude `kind == :deck_rule` entries from `checked_ids` (the gameplay-scenario coverage set) in
  `ScenarioGate.check/5`, while retaining them in `all_template_ids`.
- `Preme.Templates.Checker.check_all/2` continues running all five template checks (schema/ID
  namespace, `IR.Validator` on sample bindings, zero card names, exact slot parity, zero ambiguity
  on Foundations) on every `:deck_rule` template.
- `baselines/template_scenario_exceptions.txt` is unchanged, preserving the shrinking-exception
  ratchet in `test/preme/batch_k_tooling_test.exs`.

### 41.4 Unreadable Deck-Construction Lines & `Preme.Deck` Validation

#### Detecting unreadable deck-construction lines

A line that did not match a `:deck_rule` template is flagged as an unreadable deck-construction
copy-limit line when its normalized text (reminder text already stripped) matches:

```elixir
@deck_rule_candidate_regex ~r/(?:\b(?:a|your)\s+deck\s+(?:can|can't|cannot|may|must)\b|\b(?:can|can't|cannot|may)\s+have\b.*\bin\s+(?:a|your)\s+deck\b)/i
```

Verified against every card in `data/derived/pool.json` (32,454 cards) and all ~39,000 Scryfall
Oracle records:

- Matches all 13 Vintage-pool copy-limit cards (all 13 of which match `deck_any_number_named` or
  `deck_up_to_named`, yielding **0** unreadable lines across the current Vintage pool).
- Matches unseen/hypothetical deck copy-limit phrasings (e.g., `"A deck can have up to twenty-five
  cards named ..."`, `"A deck can have only one card named ..."`, `"A deck can't have more than two
  cards named ..."`, `"You may have any number of cards named ... in your deck."`), as well as
  Seven Dwarves or Nazgûl if `deck_up_to_named` were absent.
- Produces **0 false positives** across the entire Vintage pool:
  - the 10 Companion cards (`"Companion — Your starting deck contains ..."`) are **not** flagged
    (under CR 702.139a, a companion card in the main deck carries no deck-construction restriction,
    and `DECKS.md` has no sideboard);
  - the 3 draft-only pregame reveal cards (`"Before you shuffle your deck to start the game, ..."`),
    Cryptic Spires (`"As you create your deck, ..."`), Fallaji Wayfarer (reminder text stripped),
    and Susan Foreman (`"planar deck"`) are **not** flagged.

#### What the validator does when a deck-construction line cannot be read

If an in-pool card present in the deck being validated has a non-empty `unreadable_deck_rules`:

1. **`Preme.Deck.validate/2` refuses to guess:** it **never** silently holds the card to the default
   4-copy limit (which would wrongly reject a higher limit like 7 or wrongly accept 4 copies of a
   stricter limit like 1) and **never** silently frees the card from the copy limit.
2. **Loud violation `{:unreadable_deck_rule, details}`:**
   - Extend `Preme.Deck.violation_reason()` with `:unreadable_deck_rule` and `violation()` with
     `{:unreadable_deck_rule, [{String.t(), pos_integer(), String.t()}]}` (list of
     `{card_name, line_no, normalized_text}` in first-seen deck order, then line order).
   - Emitted whenever any in-pool card present in the deck (at **any** count, including 1–4) has
     `unreadable_deck_rules != []`.
   - Copy-limit checking skips any card whose `unreadable_deck_rules != []` so the validator does
     not fabricate a `{:too_many_copies, [{name, count, 4}]}` violation alongside it, while still
     reporting any genuine scope (`:not_in_scope`), deck-size (`:too_few_cards`), or copy-limit
     violations on other cards in the deck.
   - Pool cards **not** present in the validated deck do not trigger `:unreadable_deck_rule`.
3. **Downstream effects:**
   - `Preme.Deck.expand/2` fails with `{:error, violations}` containing `:unreadable_deck_rule`.
   - `Preme.Oracle.Runner.run_deck_case/3` fails loudly with the `:unreadable_deck_rule` violation
     rather than silently accepting or silently matching `too_many_copies`. `DECKS.md` fixes the
     `reason` vocabulary at `too_few_cards`, `too_many_copies` and `not_in_scope`, so
     `:unreadable_deck_rule` is deliberately **not** added to the runner's `@deck_reason_map`: a
     deck case can neither expect it nor hide behind it, and the runner's existing clause reports
     `expected reason too_many_copies, got [:unreadable_deck_rule]` (or
     `expected legal deck, got violations: [{:unreadable_deck_rule, ...}]`).

#### Copy-limit rules in `Preme.Deck`

Generalize `collect_any_number_exemptions/1` to `collect_copy_limits/1`:

- For each in-pool card present in the deck (skipping cards with `unreadable_deck_rules != []`),
  collect rules from `defn.deck_rules` unioned with any `%{kind: :deck_rule, rule: rule}` entries in
  `defn.abilities` (so manually constructed `%CardDefinition{}` structs in unit tests continue to
  work):
  - `{:any_number_in_deck, allowed_name}` -> `:unlimited`
  - `{:max_in_deck, allowed_name, limit}` -> `{:max, limit}`
  - Merging multiple rules naming the same `allowed_name`: `:unlimited` dominates finite limits;
    two finite permissive rules combine via `{:max, max(a, b)}`.
- For each in-pool card `(name, count, defn)` in first-seen deck order:
  1. If `defn.unreadable_deck_rules != []` -> skip copy-limit check (already reported under
     `:unreadable_deck_rule`).
  2. Else if `:basic in defn.supertypes and :land in defn.types` -> `:unlimited` (CR 100.2a, CR
     205.4c — exempts basic lands regardless of snow supertype or absent land subtypes, including
     `Wastes`, `Snow-Covered Wastes`, and `Snow-Covered Plains`; nonbasic lands with basic land
     types are not exempt).
  3. Else look up `Map.get(copy_limits, name, {:max, @max_copies})`:
     - `:unlimited` -> legal at any count.
     - `{:max, limit}` -> legal iff `count <= limit`; otherwise emits `{name, count, limit}` under
       `:too_many_copies` (so 8 Seven Dwarves emits `{"Seven Dwarves", 8, 7}` and 10 Nazgûl emits
       `{"Nazgûl", 10, 9}`, never reading `"up to seven"` as unlimited or replacing it with 4).
- Violation ordering in `check_normalized_deck/2`:
  `[:not_in_scope, :too_few_cards, :unreadable_deck_rule, :too_many_copies]` (omitting empty
  entries).

### 41.5 Oracle Runner Deck Pool & Foundations Tier Check (`Preme.Oracle.TokenIndex`, `Preme.Oracle.Runner`)

Preserve Trap #1 (Foundations-only `tier:` rejection under D5) while moving deck scope to the
Vintage pool:

- **`Preme.Oracle.TokenIndex`:**
  - Keep `:card_oracle_ids` strictly as the 517 **Foundations** card `oracle_id`s.
    `Preme.Oracle.FileChecks.reject_foundations_tier/3` continues reading `:card_oracle_ids`, so a
    Foundations card file carrying `tier:` is still rejected.
  - Add `optional(:pool_oracle_ids) => [String.t()]` to `TokenIndex.t()`:
    - `from_pool/2` populates `pool_oracle_ids` with every `oracle_id` from `pool["cards"]`
      (all 32,454 Vintage pool cards).
    - `from_fdn/1` populates `pool_oracle_ids` with `fdn["cards"]` `oracle_id`s (fallback when
      `require_pool?: false` and `pool.json` is absent).
- **`Preme.Oracle.Runner.load_deck_pool/3`:**
  - When `:deck_pool` is not passed explicitly in `opts`, builds `Pool.from_oracle_ids(store, ids)`
    using `Map.get(token_index, :pool_oracle_ids) || Map.get(token_index, :card_oracle_ids, [])`.
  - Updates `default_token_index/0` fallback map to include `pool_oracle_ids: []`.
- **Moduledoc updates:**
  - `lib/preme/oracle/token_index.ex`: document `:card_oracle_ids` (Foundations, D5 `tier:` guard)
    vs `:pool_oracle_ids` (Vintage pool, D14 deck cases).
  - `lib/preme/deck/pool.ex`: document `eligible_card?/1` (traditional cards, independent of
    compilation) vs `playable_card?/1` (compiled playable cards for `Engine.new_game/1` /
    `from_supported/1`).
  - `lib/preme/card_pool.ex`: update the cross-reference to `Preme.Deck.Pool` (no longer
    "supported-only").
  - `lib/preme/deck.ex`: document `:max_in_deck`, independent deck-rule extraction, and
    `:unreadable_deck_rule`.

### 41.7 Review follow-ups applied after the design review

The findings below changed the build; each of items 1–6 of the second round and 1, 2, 4, 5 of the
first has a unit test that fails without its fix. Seven review findings changed the build (each has a unit test):

1. **A card's own limit is never raised to four (`Preme.Deck`).** `copy_limit_for/2` seeded its
   reduce with `{:max, @max_copies}`, and `merge_copy_limit/2` combines finite limits with `max/2`,
   so a card whose text set a limit *below* the default (CR 101.1: the card overrides the rule it
   contradicts) was silently held to four and accepted above its own limit. The default is now only
   the value for a card that states no limit of its own:
   `case self_copy_limits(defn, name) do [] -> {:max, @max_copies}; [first | rest] ->
   Enum.reduce(rest, first, &merge_copy_limit/2) end`. `Preme.IR.Validator` already allows any
   `limit >= 1`.
2. **`Pool.from_supported/1` judges whole records (`Preme.CardStore`, `Preme.CardLoader`).** The
   face-name test admitted a multi-face record whose halves are each separately printed as ordinary
   cards even though the record itself is not a traditional Magic card. `CardStore` gains
   `valid_oracle_ids`, filled during Scryfall ingestion by the same traditional-record test as
   `extract_valid_card_names/1` (legal/restricted/banned vintage, no Conspiracy type line) but keyed
   by `oracle_id`; `from_supported/1` prefers it and falls back to the face-aware name test when
   only names were supplied (so stores built without the loader, e.g. the test store, keep their
   behaviour). `valid_card_names` itself is unchanged: CR 201.4a needs every face name choosable for
   `:choose_card_name`.
3. **`Normalizer`'s `@proper_word` is widened as documented** (finding above: it was still ASCII, so
   `"named <Name>"` masks truncated before a non-ASCII letter and left the rest of the name to be
   rewritten by self-name substitution). Cited CR 201.1/201.2, not CR 201.3 (which is about
   interchangeable English names).
4. **A compiled card cannot hide an unreadable deck rule (`Preme.CardLoader`).**
   `attach_deck_information/3` dropped candidate lines that `defn.abilities` recorded as
   `%{kind: :deck_rule}`. Because `Templates.compile/3` keeps the *first* match on ambiguity, that
   filter erased ambiguous `:deck_rule` detections and left the card with `deck_rules: []` and
   `unreadable_deck_rules: []` — the validator then fell back to four copies instead of failing
   loudly (D18 #6, D19 #2). A line that uniquely matches a `:deck_rule` template is already absent
   from `extract_deck_rules/3`'s unreadable list, so the filter only ever hid ambiguity: it is
   removed, along with `compiled_deck_rule_lines/1`.
5. **No card name in `templates/abilities.yaml`'s comment either** (D18 #5): the `deck_up_to_named`
   comment now reads "A deck can have up to N cards named <itself>.".
6. **Stale template exceptions are checked against `checked_ids`** (`Preme.Templates.ScenarioGate`),
   so an exception naming a `:deck_rule` template — one that needs no scenario — is reported stale
   instead of passing silently.
7. **Citations corrected** in `Preme.Templates.Slots` (CR 201.1/201.2 rather than CR 201.3) and in
   comments that named cards.

#### Second-round review follow-ups

1. **No fabricated copy limit for a card the validator has not read (`Preme.Deck`).**
   `copy_limit_for/2`'s `:error` branch returned `{:max, @max_copies}`, so an out-of-scope name at
   five or more copies produced a `{:too_many_copies, [{name, count, 4}]}` fault alongside
   `:not_in_scope` for a card whose definition was never read (CR 100.2a exempts basic land cards;
   CR 108.2b/114.5 make tokens and emblems not cards at all). It now returns `:out_of_scope`, which
   `copy_violation_for_card/3` skips next to `:unreadable`; `:not_in_scope` is the whole fault.
2. **The Unicode widening reaches the module's other name regexes (`Preme.Templates.Normalizer`).**
   The literal-name lookarounds (`(?<![A-Za-z0-9{]) … (?![A-Za-z0-9])`, two sites) and the royal
   -numeral legend shortening (`[A-Z][A-Za-z'’-]+`) still used ASCII classes while
   `@proper_word` did not, so a non-ASCII letter acted as a word boundary: a card whose name is a
   prefix of a longer non-ASCII name rewrote that name's prefix and left the tail as ordinary text,
   and a legendary title with a non-ASCII given name was not shortened. All three now use
   `[\p{L}…]` classes.
3. **What `valid_card_names` / `valid_oracle_ids` are (`Preme.CardStore`, `Preme.Deck.Pool`).**
   They are CR 201.4a "is this a printed Magic card" sets — any vintage legality (including
   Vintage-banned), a type line that is not a Conspiracy card — not the Vintage format's legality
   list, and they do not exclude every Un-card. Their doc comments said otherwise; the comments now
   say what they are and point at `from_oracle_ids/2` for format scope (D1, D14). The behaviour is
   deliberately unchanged: `valid_card_names` predates this slice and feeds `:choose_card_name`
   (CR 201.4a) and the oracle preflight, and deck scope is decided by the pool's `oracle_id` list,
   which is where D1's exclusions already live.
4. **Tests strengthened and completed.** The `@proper_word` test now uses a `:legendary` card and
   asserts the whole line, so it fails if the widening is reverted; a new test covers a shorter
   name not splitting a longer non-ASCII one (finding 2 above); and the `ScenarioGate` test now
   passes `["deck_up_to_named"]` as exceptions, which is stale under `checked_ids`.
5. **No card names in comments** (`Preme.Templates.Normalizer`): the declared-token-name comment
   used printed card and token names as examples; it now describes the rule generically.

#### Third-round review follow-ups

1. **Combined meld back faces rejected from deck scope (`Preme.CardDefinition`, `Preme.CardLoader`,
   `Preme.Deck.Pool`, CR 713.1b, 713.5a, 108.2a).** `CardLoader.build_base_card_definition/1` now
   tags `meld_result?: boolean()` structurally from Scryfall's `"all_parts"` (`"component" =>
   "meld_result"`, matching on `"id"` or printed `"name"` so printings whose `"all_parts"` points
   at a sibling printing ID are still caught, zero card names per D18). `Pool.eligible_card?/1`
   requires `meld_result?: false`, excluding all 7 meld results while keeping all 14 front meld
   cards (`Pool.size(vintage_deck_pool) == 32_447`).
2. **Multi-face outside-game names and fail-loud foreign `:deck_rule` handling (`Preme.Deck`,
   CR 709.4a, 710.2, 712.6a, 716.4, 721.4, 723.4, D18 #6).** `Preme.Deck` now matches extracted
   `:deck_rule` targets against the card's outside-game face name(s) — front face for non-split
   multi-face layouts (`adventure`, `flip`, `modal_dfc`, `prepare`, `transform`), either half for
   `split` — in addition to `defn.name` (Scryfall's combined `"Front // Back"` key in `Pool`). Any
   extracted `:deck_rule` naming none of the card's own outside-game names (including a rule naming
   a non-split DFC's back face or another card) or carrying an unrecognized rule shape is reported
   as `:unreadable_deck_rule` instead of silently falling back to four copies.
3. **Rule citation corrected (`Preme.Deck.Pool`).** `traditional_types?/1` now cites CR 108.2a /
   CR 205.1 / CR 205.2a instead of CR 108.3 (which defines card ownership).

### 41.6 Expected Oracle Results & Test Plan

- **Held deck cases (`mix preme.oracle data/pass/t02/held/decks/*.yaml`):** all 4 must pass:
  - `card-not-in-scope.yaml` (Chaos Orb banned in Vintage -> `not_in_scope`),
  - `relentless-rats-any-number.yaml` (20 Relentless Rats + 40 Swamps -> legal),
  - `wastes-any-number.yaml` (5 Wastes + 55 Plains -> legal),
  - `snow-covered-wastes-any-number.yaml` (60 Snow-Covered Wastes -> legal).
- **Full oracle (`mix preme.oracle`, pinned at `439f247`):** 0 failed apart from the 3 Foundations-era
  deck files that the landing oracle change rewrites/deletes (`oracle/decks/card-not-in-scope.yaml`,
  `oracle/decks/out-of-scope-basic-land.yaml`, `oracle/decks/out-of-scope-exception-card.yaml`), and
  161 pending.
- **New & updated unit tests:**
  - Seven Dwarves: 7 copies legal, 8 copies illegal with `{:too_many_copies, [{"Seven Dwarves", 8, 7}]}`.
  - Nazgûl: 9 copies legal, 10 copies illegal with `{:too_many_copies, [{"Nazgûl", 10, 9}]}` (also
    verifies Unicode `:proper_name` matching and normalization).
  - Card whose `:deck_rule` is read although another of its lines does not compile (both real cards
    such as Relentless Rats / Seven Dwarves / Nazgûl and all 13 Vintage-pool exception cards).
  - Basic snow land (`Snow-Covered Plains`, `Snow-Covered Wastes`) and basic land with no land type
    (`Wastes`, `Snow-Covered Wastes`) at any count (5, 60), while nonbasic lands with basic land
    types remain limited to 4.
  - Pool card that does not compile (normal unmatched ability, Phyrexian mana, and non-normal layout
    such as `transform` / `saga`): in scope for `Preme.Deck.validate/2`, while still rejected by
    `Pool.playable_card?/1`, `Pool.from_supported/1`, and `Engine.new_game/1`.
  - Card outside the Vintage pool (e.g. Chaos Orb, Un-card, token, emblem): `not_in_scope`.
  - `Pool.from_supported/1` keeps compiled multi-face cards (`adventure`, `modal_dfc`, `split`,
    indexed under their combined `"Face1 // Face2"` name) while still excluding silver-border/acorn
    names absent from `store.valid_card_names`.
  - Unreadable deck-construction line (synthetic card with an unmatched `"A deck can have ..."` line
    and real Seven Dwarves parsed against a library without `deck_up_to_named`): fails loudly with
    `{:unreadable_deck_rule, ...}` at counts 1, 4, and 5 (neither silently held to 4 nor freed), and
    all 32,447 eligible traditional cards in the live Vintage pool (32,454 IDs in `pool.json` minus
    the 7 combined meld back faces rejected per CR 713.1b / 713.5a) have `unreadable_deck_rules ==
    []` and `Pool.size(vintage_deck_pool) == 32_447`.
  - Foundations card file with a `tier:` header still rejected by `FileChecks` / `Runner` (D5).
  - `ScenarioGate` test verifying `:deck_rule` templates do not require gameplay scenarios while
    `Checker.check_all/2` still validates them.
  - Update existing `Pool.from_oracle_ids/2` / `Pool.from_definitions/1` assertion in
    `test/preme/deck_and_start_adapter_test.exs` to reflect the separation of deck scope from
    compilation.
- **Quality gate & tooling checks (build step):**
  `mix format --check-formatted`, `mix compile --warnings-as-errors` (dev and test),
  `mix credo --strict`, `mix dialyzer`, `mix test`, `mix preme.templates`,
  `mix preme.coverage --pool vintage --diff`, `mix preme.oracle data/pass/t02/held/decks/*.yaml`,
  and `mix preme.oracle`.
