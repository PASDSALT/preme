# PREME Template Library & IR Design

Design note for the template library, IR, checker, coverage report, and abilities (Batch 2 foundations, Batch 3 non-targeted triggered abilities, and Batch 4 targeted spells/triggers, continuous effects, static abilities, Auras, and kicker), governed by D16 and D18 (`oracle/docs/DECISIONS.md`).

---

## 1. Guiding Principles (D18)

- **Zero card data in `lib/`:** Engine code holds no card names and no card-specific logic. Cards and tokens are assembled at run time solely from Scryfall bulk data (`data/scryfall/`) plus the template library (`templates/`).
- **One ability is the unit:** An ability is an Oracle paragraph (with modal bullets grouped onto their header), carrying its 1-based Oracle line number (`activate.line` in `oracle/docs/SCENARIOS.md`).
- **Typed slots and composition:** Templates use typed slots (`{name:type}`) and compose from three small libraries—**prefixes**, **effect clauses**, and **subject phrases**—plus a closed **keyword table** and a **whole-ability** library for static/replacement abilities and genuine one-offs.
- **Checked and fail-loud:** Every template passes static checks (IR validator, no card names, every slot used, zero ambiguity). Any card or token with even one unmatched ability fails loudly as `supported?: false`—never running with partial rules text.

### Damage triggers

Write `event: ["damage", "combat", "player"]` for combat damage to a player.
The decoder produces `{:damage, {status, recipient}}`. The existing ability
`filter` selects the source, except on passive damage where it selects the recipient.
The decoder accepts `combat`, `noncombat` and `either`. Only `either` applies to passive totals.

| Recipient | Filters | One occurrence per | Singular references |
|---|---|---|---|
| `any` | self, predicate | source and combat status | source object |
| `player` | self, predicate | hit on a player | source object and player |
| `opponent` | self, predicate, controller | hit on an opponent | amount only |
| `creature` | self, predicate | hit on a creature | damaged creature |
| `self` | self | damaged object across all sources | damaged object |

All forms supply the damage and event amounts after prevention. A controller
filter uses current or last known control. Grouping follows from the recipient.
An `any_of` may combine hit predicates or source totals, but mixing grouping
units is ambiguous and fails validation. Matching alternatives on one hit count once.
The grammar still recognizes only the published phrases.

---

## 2. Normalization & Splitting (`Preme.Templates.Normalizer`)

Given a card or token's raw `oracle_text`, `name`, and `supertypes`, normalization produces `[%NormalizedAbility{line, raw, text, bullets}]`:

1. **Line numbering first (1-based):** Split raw `oracle_text` on `\r?\n` into non-empty lines and assign 1-based Oracle line numbers *before* stripping reminder text. This guarantees line numbers match `data/derived/fdn.json` and `SCENARIOS.md` (`activate.line`, `cites.lines`) even when an earlier line is reminder-only (e.g., `Dryad Militant` line 1 `({G/W} can be paid...)` keeps line 2 as line 2; basic lands' line 1 `({T}: Add {W}.)` drops to empty so CR 305.6 intrinsic mana sits at line 1).
2. **Modal bullet grouping:** Consecutive lines starting with `• ` (U+2022) attach to the immediately preceding non-bullet line as one ability unit (D18 #1). The grouped ability retains its header's 1-based line number; any non-bullet line after the bullets retains its own original 1-based line number.
3. **Reminder text removal (CR 207.2):** Strip parenthesized reminder text (`~r/\([^)]*\)/`) from each line/bullet, collapse spaces, and trim. Drop lines whose stripped text is `""`. (A survey of all 517 Foundations cards confirms zero nested parentheses.)
4. **Self-reference normalization outside quoted text:** Split each text into alternating unquoted and `"..."` quoted spans. **Quoted spans are untouched** so granted abilities (e.g., `Fishing Pole`, `Electroduplicate`) preserve inner referents until parsed in their own scope. On unquoted spans:
   - Replace the card's full `name` (case-exact, word-bounded) with `{SELF}`, **except** when immediately preceded by `"named "` (CR 201.5, e.g., `Hare Apparent`).
   - For `:legendary` cards, also replace the shortened legend name (CR 201.5c: prefix before `","` or `" the "`, length `>= 3`, word-bounded, case-exact, not preceded by `"named "`) with `{SELF}` (covers all 19 shortened legend names in Foundations, e.g., `Arahbo`, `Arcanis`, `Alesha`'s -> `{SELF}'s`).
   - Replace case-insensitive self-reference phrases from a closed noun list (`this creature`, `this land`, `this artifact`, `this enchantment`, `this planeswalker`, `this permanent`, `this spell`, `this card`, `this token`, `this Aura`, `this Equipment`) with `{SELF}`. Phrases like `"this turn"`, `"this way"`, `"this mana"`, `"this ability"`, and `"this phase"` are never rewritten.
   - Collapse internal runs of whitespace to single spaces and trim.

---

## 3. Library Format, Location & Versioning (`templates/`)

The template library is pure YAML data stored under `templates/` at the repository root—**never under `lib/`**—and loaded at run time by `Preme.Templates.Loader` (using `yaml_elixir`):

```
templates/
  manifest.yaml     # schema_version, library_version
  keywords.yaml     # supported keyword abilities (CR 702)
  subjects.yaml     # Library 1: subject phrase -> SubjectExpr IR
  prefixes.yaml     # Library 2: prefix pattern -> ability envelope
  clauses.yaml      # Library 3: effect clause pattern -> IR Op
  abilities.yaml    # Whole-ability templates (static/replacement & one-offs)
```

### Versioning Apart from Engine Code (D18)

`templates/manifest.yaml` declares `schema_version: 1` (the file format understood by the loader) and `library_version: "0.5.0"` (semver bumped independently of `mix.exs`). `Preme.Templates.version/1` computes a deterministic `sha256` digest over the canonical sorted YAML bytes under `templates/` and returns `%{schema_version, library_version, digest}`. Replays and reports identify the exact template snapshot by `{library_version, digest}` without coupling it to engine code versions.

### Data Schema of the Libraries

Template IR values are written as YAML lists/maps/strings that decode deterministically into canonical `Preme.IR` terms using a closed tag table (zero runtime atom minting via `String.to_atom/1`). Strings beginning with `"$"` (e.g., `"$amount"`, `"$who"`) denote slot value substitution—kept syntactically distinct from runtime target slots `{:slot, atom}`.

- **`keywords.yaml`:** Lists each supported keyword's lowercase text, canonical atom, and CR citation. Batch 2 includes exactly 13 keywords: `flying`, `reach`, `trample`, `vigilance`, `lifelink`, `deathtouch`, `haste`, `menace`, `defender`, `indestructible`, `flash`, `first strike`, `double strike`. All other keywords stay unmatched.
- **`subjects.yaml`:** Entries `{id, domain, pattern, ir}` mapping normalized subject phrases (case-insensitive on initial letter) to `SubjectExpr` IR, `{:target_spec, Predicate.t()}` (for targeted phrases), or `Predicate.t()` (for static/enchant filters), tagged with `domain: player | object | spell | any | static_singular | static_plural | enchant` so clauses only match domain-compatible subjects:
  - `player`: `"you"` -> `:controller`, `"each opponent"` -> `:each_opponent` (Batch 4, non-targeting per CR 115.10a).
  - `object`: `"{SELF}"` -> `:self`; Batch 4 targeted object filters -> `{:target_spec, pred}`: `"target creature"`, `"target artifact or enchantment"`, `"target creature or planeswalker"` (allowing `:planeswalker` before planeswalker cards are supported), `"target creature an opponent controls"`, `"target nonland permanent an opponent controls"`.
  - `spell` (Batch 4): `"target spell"` -> `{:target_spec, :spell}`, `"target creature spell"` -> `{:target_spec, {:and, [:spell, {:type, :creature}]}}`, `"target noncreature spell"` -> `{:target_spec, {:and, [:spell, {:not, {:type, :creature}}]}}`.
  - `any` (Batch 4): `"any target"` -> `{:target_spec, :any_target}` (CR 115.4: creature, player, planeswalker, or battle).
  - `static_singular` / `static_plural` / `enchant` (Batch 4): `"{SELF}"` -> `:self`, `"Enchanted creature"` -> `{:and, [:attached, {:type, :creature}]}` (CR 303.4b / 109.2); `"Creatures you control"` -> `{:and, [:permanent, {:type, :creature}, {:controller, :you}]}` (CR 109.2, excluding creature spells on `:stack`); `"creature"` -> `{:and, [:permanent, {:type, :creature}]}`.
- **`prefixes.yaml`:** Entries `{id, kind, pattern, envelope}` for ability openings (`activated`, `triggered`, `static`, `spell`):
  - `activated_cost_colon` (Batch 2): `"{costs:cost_list}: "` -> `%{kind: :activated, cost: "$costs", source_zones: [:battlefield]}`
  - `trigger_self_enters` (Batch 3): `"When {SELF} enters, "` -> `%{kind: :triggered, event: :enters_battlefield, filter: :self, source_zones: [:battlefield]}` (covers both `"When {SELF} enters, ..."` and `"When this land enters, ..."` via `Normalizer`)
  - `trigger_self_dies` (Batch 3): `"When {SELF} dies, "` -> `%{kind: :triggered, event: :dies, filter: :self, source_zones: [:battlefield]}`
  - `trigger_player_gains_life` (Batch 3): `"Whenever {who:player_subject} gain life, "` -> `%{kind: :triggered, event: :life_gained, filter: "$who", source_zones: [:battlefield]}` (with `you -> :controller` matching life gained by the trigger's controller per CR 119.9)
- **`clauses.yaml`:** Entries `{id, pattern, ir}` for effect clauses. Like `subjects.yaml`, clause patterns match their initial literal letter case-insensitively so the same clause composes after both activated colons (`": Draw a card."`) and trigger commas (`", draw a card."`):
  - `add_mana_symbols`: `"Add {mana:mana_symbols}."` -> `{:add_mana, "$mana", 1}`
  - `add_mana_pair`: `"Add {a:mana_symbol} or {b:mana_symbol}."` -> `{:add_mana_choice, ["$a", "$b"], 1}`
  - `add_mana_any_color`: `"Add one mana of any color."` -> `{:add_mana_choice, [:W, :U, :B, :R, :G], 1}`
  - `gain_life`: `"{who:player_subject} gain {amount:pos_number} life."` -> `{:change_life, :gain, "$who", "$amount"}` (matches `"You gain 3 life."`, `"you gain 1 life."`, `"you gain 7 life."`)
  - `scry` (Batch 3): `"Scry {amount:pos_number}."` -> `{:scry, :controller, "$amount"}` (matches `"scry 1."`, `"Scry 2."`, ...)
  - `draw_card_singular` / `draw_cards_plural` (Batch 3): `"Draw {count:singular_one} card."` / `"Draw {count:plural_number} cards."` -> `{:draw_cards, :controller, "$count"}`
  - `create_predefined_token_singular` / `create_predefined_token_plural` (Batch 3): `"Create {count:singular_one} {token:predefined_token} token."` / `"Create {count:plural_number} {token:predefined_token} tokens."` -> `{:create_token, :controller, {:predefined, "$token"}, "$count"}` (covers Treasure, Food, and plural token creation from Scryfall CR 111.10 records)
  - `put_counter_singular` (Batch 3): `"Put {count:singular_one} {counter:counter_kind} counter on {target:object_subject}."` -> `{:modify_counters, :add, "$target", "$counter", "$count"}` (plural counter placement deferred until a card in scope exercises it)
  - `deal_damage` (Batch 4): `"{SELF} deals {amount:pos_number} damage to {target:damage_subject}."` -> `{:deal_damage, "$target", "$amount"}` (matches Boltwave and general direct-damage clauses over damageable subjects per CR 120.1a)
  - `deal_damage_kicked` (Batch 4): `"{SELF} deals {base:pos_number} damage to {target:damage_subject}. If {SELF} was kicked, it deals {kicked:pos_number} damage instead."` -> `{:deal_damage, "$target", {:if, {:paid_cost?, :kicker}, "$kicked", "$base"}}` (unambiguous against `deal_damage` because the second sentence has no standalone clause)
  - `destroy_permanent` (Batch 4): `"Destroy {target:object_subject}."` -> `{:destroy, "$target"}` (covers Disenchant, Hero's Downfall, and Meteor Golem's ETB trigger)
  - `return_to_hand` (Batch 4): `"Return {target:object_subject} to its owner's hand."` -> `{:move_zone, "$target", :hand, %{}}` (covers Unsummon, Bigfin Bouncer, and Exclusion Mage)
  - `counter_stack_object` (Batch 4): `"Counter {target:spell_subject}."` -> `{:counter_stack_object, "$target"}` (covers Cancel, Essence Scatter, and Negate)
  - `modify_pt_duration` (Batch 4): `"{target:object_subject} gets {pt:pt_mod} {dur:duration}."` -> `{:register_effect, :continuous, %{duration: "$dur", target: "$target", modifications: [{:layer7c, {:modify_pt, "$pt"}}]}}` (covers Giant Growth, Stab, and Fleeting Distraction line 1)
- **`abilities.yaml`:** Whole-ability templates `{id, kind, pattern, ir}` for static/replacement/keyword-cost abilities and genuine one-offs:
  - `self_enters_tapped` (Batch 2): `"{SELF} enters tapped."` -> `%{kind: :replacement, event: :enters_battlefield, applies_to: :self, replace_with: [:tapped]}` (CR 614.1d).
  - `kicker_ability` (Batch 4): `"Kicker {cost:mana_cost}"` -> `%{kind: :kicker, cost: "$cost"}` (CR 702.33a).
  - `enchant_ability` (Batch 4): `"Enchant {filter:enchant_filter}"` -> `%{kind: :enchant, filter: "$filter"}` (CR 702.5a / 303.4a).
  - `static_plural_pt` (Batch 4): `"{who:static_plural} get {pt:pt_mod}."` -> `%{kind: :static, filter: "$who", modifications: [{:layer7c, {:modify_pt, "$pt"}}], condition: nil, source_zones: [:battlefield]}` (covers Anthem of Champions).
  - `static_singular_pt_keywords` (Batch 4): `"{who:static_singular} gets {pt:pt_mod} and has {kws:keyword_list}."` -> `%{kind: :static, filter: "$who", modifications: [{:layer7c, {:modify_pt, "$pt"}}, {:layer6, {:grant_keyword, kw}}, ...], condition: nil, source_zones: [:battlefield]}` (via `layer6_keywords` list expansion in `Loader.instantiate/2`; covers Unflinching Courage and Untamed Hunger).
  - `static_cant_block` / `static_cant_attack_or_block` (Batch 4): `"{who:static_singular} can't block."` -> `[{:rule, :cant_block}]`; `"{who:static_singular} can't attack or block."` -> `[{:rule, :cant_attack}, {:rule, :cant_block}]` (covers Vampire Interloper and Pacifism).

### Battlefield entry

One paragraph supplies one replacement effect. The engine applies its parts in order before checking for other effects under CR 616.1. An earlier choice is available to later counter expressions.

| YAML `replace_with` | Compiled IR |
|---|---|
| `["tapped", ["choose", "color"]]` | `[:tapped, {:choose, :color}]` |
| `[["counters", "charge", 2]]` | `[{:counters, "charge", 2}]` |
| `["optional", ["pay_life", 2], [], ["tapped"]]` | `{:optional, {:pay_life, 2}, [], [:tapped]}` |

Self-entry lists also support a creature type choice and `{:grant, :haste}`. An optional decision selects the first list on acceptance or the second on decline. Either list can be empty. Decisions include paying life, revealing a card, returning a permanent, and the keyword choices Riot and Unleash. For a reveal with an alternative control condition, meeting that condition without revealing skips both lists. Effects on other entrants use `modification` and allow only tapping and adding counters.

---

## 4. Typed Slots (`Preme.Templates.Slots`)

Placeholders in patterns have the form `{name:type}` where `name` is `[a-z][a-z0-9_]*` and `type` is in a closed registry (`{SELF}` has no `:type` and is a literal token).

| Slot type | Accepted text | Parsed IR value | Validation |
| --- | --- | --- | --- |
| `pos_number` | Positive integer digits (`>= 1`) or closed English words (`"one"`..`"twenty"`) | `pos_integer()` | Rejects `"0"`, `"a"`/`"an"`, negative, or unknown words |
| `number` | Non-negative integer digits (`>= 0`) or English words (`"zero"`, `"one"`..`"twenty"`) | `non_neg_integer()` | Rejects `"a"`/`"an"`, negative, or unknown words |
| `singular_one` | Singular count (`"a"`, `"an"`, `"one"`, `"1"`) | `1` | Used with singular nouns; rejects `>= 2` and `"0"` |
| `plural_number` | Plural integer digits (`>= 2`) or English words (`"two"`..`"twenty"`) | `pos_integer()` (`>= 2`) | Used with plural nouns; rejects `"0"`, `"1"`, `"a"`/`"an"`/`"one"` |
| `mana_symbol` | Single symbol: `{W}`, `{U}`, `{B}`, `{R}`, `{G}`, `{C}` | `:W \| :U \| :B \| :R \| :G \| :C` | Closed 6-symbol table; rejects `{X}`, generic, hybrid |
| `mana_symbols` | One or more consecutive `mana_symbol` tokens (`"{C}{C}"`, `"{G}"`) | `%{mana_type => pos_integer()}` | At least 1 valid symbol; no trailing/invalid chars |
| `mana_cost` | Non-empty Scryfall mana cost (`"{2}"`, `"{1}{G}"`) | `ManaCost.normalized()` | Delegates to `Preme.ManaCost.parse/1`; rejects empty, `{X}`, and hybrid symbols in Batch 2 |
| `cost_list` | Comma-separated cost elements (`"{T}"`, `"{T}, Sacrifice {SELF}"`, `"{2}, {T}, Sacrifice {SELF}"`) | `[cost_element()]` (`:tap`, `{:mana, cost}`, `{:sacrifice, :self}`) | Non-empty; rejects empty segments, unknown elements, duplicate `:tap` / `{:sacrifice, :self}` / `{:mana, _}`, and `{X}` / hybrid mana costs |
| `player_subject` | Phrase matched against `subjects.yaml` with `domain: player` | `IR.Op.subject_expr()` | Must match a `:player` entry and pass `IR.Validator` |
| `object_subject` | Phrase matched against `subjects.yaml` with `domain: object` | `IR.Op.subject_expr() \| {:target_spec, Predicate.t()}` | Longest literal first; targeted entries are extracted into `targets` by `Matcher` |
| `spell_subject` | Phrase matched against `subjects.yaml` with `domain: spell` | `{:target_spec, Predicate.t()}` | Stack-scoped spell target filters (`target spell`, `target creature spell`, `target noncreature spell`) |
| `damage_subject` | Damageable subjects from `subjects.yaml` (`:any`, `:player`, and `:object` entries marked `damageable: true`: `any target`, `each opponent`, `target creature`, `target creature or planeswalker`, `target creature an opponent controls`) | `IR.Op.subject_expr() \| {:target_spec, Predicate.t()}` | Enforces CR 120.1a (rejects non-damageable subjects like `target artifact or enchantment` or `target nonland permanent`) |
| `static_singular`, `static_plural`, `enchant_filter` | Phrases from `subjects.yaml` (`domain: static_singular \| static_plural \| enchant`) | `Predicate.t()` | Separates singular/plural verb agreement and Aura `Enchant` filters |
| `pt_mod` | Signed power/toughness modifier (`"+1/+1"`, `"-2/-2"`, `"-1/-0"`, `"+2/+1"`) | `{integer(), integer()}` | Exact `^[+-]\d+\/[+-]\d+$`; preserves negative values (CR 107.1b) |
| `duration` | Closed duration phrase (`"until end of turn"`) | `:until_end_of_turn` | Closed duration atom table; rejects unknown duration phrases |
| `keyword_list` | Exact English conjunction of supported keywords from `keywords.yaml`: `A`, `A and B`, or `A, B, ..., and C` (Oxford comma for 3+) | `[keyword_atom()]` | Non-empty; rejects bare comma pairs like `"flying, vigilance"`; every token must exist in `keywords.yaml` |
| `predefined_token` | Closed CR 111.10 predefined token names (`"Treasure"`, `"Food"`) | `:treasure \| :food` | Closed CR 111.10 atom table; rejects non-predefined names |
| `counter_kind` | Built-in permanent/player counter kinds (`"+1/+1"`, `"-1/-1"`, `"stun"`, `"loyalty"`, `"charge"`, etc.), canonical `±P/±T` counters (CR 122.1a), and open marker counter kinds | `String.t()` | Validated against implemented SBAs/Preflight (including `"-1/-1"` since Batch S CR 704.5q and `"loyalty"` CR 704.5i); stays `String.t()` (zero atom minting) |

Future batches add remaining slot types (`color`, `creature_type`, `card_type`, `zone`) in `Preme.Templates.Slots` without changing the matcher.

---

## 5. Deterministic Whole-Ability Matcher (`Preme.Templates.Matcher`)

Matching is pure, deterministic, and **whole-ability-or-nothing** (no partial prefix/suffix matches are ever accepted). Stages 1, 2, and 3 all require `bullets == nil` (D18 #1 & #6: modal abilities fail loudly as unmatched until a dedicated modal stage matches both header and bullets completely):

1. **Keyword line stage:** Split on `", "` (preserving single keywords). If *every* token (lowercased) is in `keywords.yaml`, emit `%{id: {:line, line}, line: line, kind: :keyword, keywords: [...]}`. If *any* token is unknown (e.g., `"Flying, ward {2}"`), reject the whole line as a keyword match and fall through.
2. **Whole-ability stage (`abilities.yaml`):** Try compiled patterns ordered deterministically by `(literal_char_count desc, slot_count asc, id asc)`. Each pattern compiles to a full-string anchored match (`^...$`); every slot parser must succeed and produce valid IR.
3. **Composition stage (`prefixes.yaml` + `clauses.yaml` + `subjects.yaml`):**
   - Match a prefix from `prefixes.yaml` anchored at byte 0 (`^<prefix>`), ordered deterministically by specificity.
   - Match the remaining non-empty body left-to-right into one or more clauses from `clauses.yaml` (separated by single space between sentences, matching each clause's initial literal letter case-insensitively) until the cursor reaches the exact end of the text.
   - **Stage 3b — Spell-ability clause stage (CR 113.3a, Batch 4):** When matching an ability on a card with `:instant in types or :sorcery in types` (`spell_card?: true` passed to `Matcher.match/3` and `Matcher.all_matches/3`), also match prefix-less clause sequences directly into `%{kind: :spell, targets: [...], effect: effect}`. Permanent cards never enter Stage 3b.
   - **Deterministic target extraction (Batch 4):** As slots are bound in left-to-right pattern and clause order (before substituting into the IR template), each `{:target_spec, filter}` binding is assigned the next closed slot atom (`:t1`..`:t4`), replaced in the binding map by `{:slot, slot_id}`, and appended as `%Preme.TargetSpec{id: slot_id, filter: filter, count: 1}` onto `compiled.targets`. Binding-order extraction guarantees textual target order (`SCENARIOS.md`) regardless of IR operand order or Elixir map key sorting.
   - Wrap a single clause's op directly or multiple clauses as `{:seq, ops}` inside the envelope, stamping `id: {:line, line}`, `line: line`, and `text: normalized_text`.
4. **Exhaustive enumeration for checking (`Matcher.all_matches/3`):** Alongside `Matcher.match/3` (which returns the deterministic first match), `Matcher.all_matches/3` enumerates *every* valid match across Stages 1–3b so `Checker` #5 proves zero ambiguity rather than hiding a second match behind greedy priority.
5. **Fail loudly (D18 #6):** If no stage matches an ability completely, `Templates.compile/3` immediately returns `{:unsupported, {:unmatched_ability, line, normalized_text}}`. `CardLoader` sets `supported?: false, abilities: []` so the card or token is never executed with missing text.

---

## 6. Target IR & Interpreter (`Preme.IR.*`, `Preme.Effects.VM`)

Under D16, PIE's IR (`../pie/lib/pie/ir/`) is the starting point, ported incrementally behind the oracle with zero `{:mfa, _}` or `{:custom, _}` escape hatches in loaded definitions.

### Ported & Extended in Batches 2–4

- **`Preme.IR.Op`** (subset of `Pie.IR.Op` plus fresh `:scry`):
  - `value_expr`: `integer()`, `:x`, `{:neg, v}`, `{:add | :sub | :mul | :min | :max, v, v}`, `{:if, cond_expr, v, v}` (Batch 4, e.g., Burst Lightning kicker replacement).
  - `cond_expr`: `boolean()`, `{:cmp, cmp_op, v, v}`, `{:and | :or, [c]}`, `{:not, c}`, `{:paid_cost?, :kicker}` (Batch 4, CR 702.33d).
  - `subject_expr`: `{:slot, atom()}` (Batch 4, resolved target slot), `:self`, `:controller`, `:owner`, `:active_player`, `:each_player`, `:each_opponent`, `{:controller_of, s}`, `{:owner_of, s}`.
  - `atomic_op`:
    - `{:add_mana, mana_type | %{mana_type => pos_integer()}, value_expr}`
    - `{:add_mana_choice, [mana_type], value_expr}` (enforcing CR 106.1a by listing only allowed mana types)
    - `{:change_life, :gain | :lose, subject_expr, value_expr}`
    - `{:draw_cards, subject_expr, value_expr}` (Batch 3, CR 121.2 one-at-a-time draws)
    - `{:scry, subject_expr, value_expr}` (Batch 3, fresh op, CR 701.22a–d + D13 `CardsShown`)
    - `{:create_token, subject_expr, {:predefined, :treasure | :food}, value_expr}` (Batch 3, CR 111.10 Scryfall token lookup)
    - `{:modify_counters, :add | :remove, subject_expr, String.t(), value_expr}` (Batch 3, CR 122.1)
    - `{:deal_damage, subject_expr, value_expr}` (Batch 4, CR 120 noncombat damage to creatures/players/planeswalkers)
    - `{:destroy, subject_expr}` (Batch 4, CR 701.8a respecting `:indestructible`)
    - `{:move_zone, subject_expr, :hand | :graveyard | :exile | :battlefield, map()}` (Batch 4, `:hand` returns to each object's owner's hand per CR 400.3; library destinations registered in `Characteristics.mana_ability?/1`)
    - `{:counter_stack_object, subject_expr}` (Batch 4, CR 701.6a–b countering spells/abilities)
    - `{:register_effect, :continuous, %{duration, target, modifications}}` (Batch 4, CR 611.2a/c floating continuous effect)
  - `combinator_op`: `{:seq, [op]}`, `{:if, cond_expr, t(), t()}` (Batch 4).
  - Ability IR shapes: `:keyword`, `:activated` (now supporting `targets`), `:replacement` (`replace_with: [:tapped]`), `:triggered` (now supporting `targets` per CR 603.3d), `:spell` (`%{id, line, kind: :spell, targets, effect, text}`), `:static` (`%{id, line, kind: :static, filter: Predicate.t(), modifications, condition, source_zones, text}`), `:enchant` (`%{id, line, kind: :enchant, filter: Predicate.t(), text}`), and `:kicker` (`%{id, line, kind: :kicker, cost: ManaCost.normalized(), text}`).
- **`Preme.IR.Eval`** (subset of `Pie.IR.Eval`): pure `resolve_refs/4`, `resolve_objects/4` (resolving `{:slot, id}` to still-legal live targets; returning `[]` for `:self` when `source_object_id` left its zone per CR 400.7), `resolve_players/4`, `eval_int_checked/4` / `eval_int/4`, and `eval_bool_checked/4` / `eval_bool/4` (including `{:paid_cost?, :kicker}`, `{:object_stat, ...}` with LKI fallback per CR 608.2h, and CR 608.2b `:no_information` propagation for illegal target slots per PIE finding #11).
- **`Preme.IR.Validator`** (subset of `Pie.IR.Validator`): total structural validator for abilities (including `:spell`, `:static`, `:enchant`, `:kicker`, `TargetSpec`s, and `Predicate`s), costs, effects (rejecting invalid token/counter kinds, unknown modifications, unbound/unknown slots, non-positive literal counts, domain-mismatched subjects, and `{:mfa, _}`—zero silent no-ops).
- **`Preme.IR.ManaAbility`** (adapted into `Preme.Characteristics.mana_ability?/1`): derives CR 605.1a mana-ability status structurally from `targets`, `cost`, and reachable IR ops—never a trusted flag (PIE finding #8). Every `IR.Op` that moves a card to or from a library (including `:draw_cards` and `:move_zone` to/from library) is registered in `Characteristics.mana_ability?/1`'s library-movement check.
- **`Preme.Effects.VM`** (continuation interpreter): runs `IR.Op.t()` via `VM.run/4` through `EventPipeline` and serializable `%Prompt{}` continuations (`:choose_mana`, `:scry`), serving CR 605.3b mana abilities, CR 608.2c non-permanent spells, and activated/triggered ability resolution (`docs/CORE.md` §5.1–§5.2).

### Deferred to Later Batches

Modal abilities (`ModeSpec`, `"Choose one —"`), equipment & equip, planeswalkers & loyalty abilities, spell/permanent copies & retargeting, control-changing effects, CR 613 Layers 1–5 (copy/control/text/type/color) and Layers 7a/7b/7d, delayed triggers (CR 603.7), `X` costs & divided targets (`divide`), `{:objects_in, ...}` queries, lexical `:let` / `:may` / `:choose_objects` / `:for_each_player` VM combinators, discard/custom-token ops, and general CR 614/616 replacement ordering. (Batches 5–7 have since taken most of these; §9–§11 say which. Still deferred after Batch 7: layer-1 "becomes a copy" effects, 7a/7d, retargeting other than a copy's new targets, `X` costs and `divide`.)

---

## 7. Template Checks, Coverage Report & `mix preme.templates`

### Checks (`Preme.Templates.Checker`)

Every template file and entry under `templates/` is verified before use and by `mix preme.templates`:

1. **Schema & uniqueness:** Valid manifest (`schema_version: 1`), required keys present, unique `id`s per library, all slot types in `Preme.Templates.Slots`.
2. **IR validity (D18 #5):** Each template is instantiated with type-correct sample values for every slot (`pos_number -> 1`, `number -> 0`, `singular_one -> 1`, `plural_number -> 2`, `mana_symbol -> :G`, `mana_symbols -> %{G: 1}`, `mana_cost -> %{generic: 1}`, `cost_list -> [:tap]`, `player_subject -> :controller`, `object_subject -> :self`, `spell_subject -> {:slot, :t1}`, `damage_subject -> :controller`, `static_singular -> :self`, `static_plural -> {:and, [:permanent, {:type, :creature}, {:controller, :you}]}`, `enchant_filter -> {:and, [:permanent, {:type, :creature}]}`, `pt_mod -> {1, 1}`, `duration -> :until_end_of_turn`, `keyword_list -> [:flying]`, `predefined_token -> :treasure`, `counter_kind -> "+1/+1"`; `prefixes.yaml` envelopes are validated with a sample valid effect `{:add_mana, %{G: 1}, 1}`). `Checker` #2 validates `subjects.yaml` per domain (`SubjectExpr` or `{:target_spec, Predicate.t()}` for `player`/`object`/`spell`/`any`; `Predicate.t()` for `static_singular`/`static_plural`/`enchant`) and passes sample allowed target slots (`[:t1]`) when validating standalone `clauses.yaml` entries so `IR.Validator` still rejects unknown/unbound slots.
3. **No card names (D18 #5):** Every template `id`, `pattern`, and IR string literal is scanned (word-bounded) against all 517 card names and 19 shortened legend names from `data/derived/fdn.json` (excluding CR 305.6 basic land type words). Any single-word card names that also appear in lowercase in Foundations rules text are derived dynamically from `fdn.json` and matched case-sensitively—zero card names appear in `lib/`. Any match fails the check.
4. **Exact slot usage (D18 #5):** Every `{name:type}` declared in `pattern` is referenced (`"$name"`) in `ir`/`envelope`; every `"$name"` in `ir`/`envelope` is declared in `pattern`; no duplicate slot names in one pattern.
5. **Zero ambiguity on Foundations (D19 #2):** Using `Matcher.all_matches/3` (passing `spell_card?:` derived from each record's `type_line`), every normalized ability across all 517 cards, 30 tokens, and 2 emblems in `data/derived/fdn.json` (excluding the `Copy` placeholder entry) matches at most one template/composition (multiple matches on the same Foundations text fail the check).

### Coverage Report (`Preme.Templates.Coverage`) & Mix Task

`HEX_OFFLINE=1 mix preme.templates [--top N]` loads `templates/` and `data/derived/fdn.json` (classifying `fdn.json["tokens"]` into 30 tokens, 2 emblems, and 1 `Copy` placeholder):
- Runs `Preme.Templates.Checker.check_all/2`. If any check fails, prints all errors and exits non-zero (`Mix.raise/1`).
- Reports:
  - Template library version (`library_version` + `sha256` digest) and entry counts per library (`keywords`, `subjects`, `prefixes`, `clauses`, `abilities`).
  - Foundations cards fully matched (`N / 517`, `%`), tokens fully matched (`M / 30`), and emblems fully matched (`E / 2`).
  - Top matched normalized abilities ranked by distinct Foundations card count.
  - Top `N` (default 20) unmatched normalized abilities ranked by how many Foundations cards carry them, guiding the next batch (D19).

---

## 8. Adding Templates Without Changing Engine Code

When a later batch adds phrasings whose IR operations and slot types already exist:

1. Add entries to `templates/subjects.yaml`, `templates/prefixes.yaml`, `templates/clauses.yaml`, `templates/abilities.yaml`, or `templates/keywords.yaml`.
2. Bump `library_version` in `templates/manifest.yaml`.
3. Run `HEX_OFFLINE=1 mix preme.templates` to verify all five checks pass and inspect the new coverage counts.
4. Run `HEX_OFFLINE=1 mix preme.oracle` to verify newly unblocked card scenarios pass and no prior scenario regresses.

Engine code under `lib/` changes only when a batch introduces a new IR operation, slot type, cost element, or rules subsystem—never for a new card or a new phrasing of an existing IR operation.

---

## 9. Batch 5 Extensions: Triggers, Predicates, Token Specs, Library & Optional Ops

Merged library version bumps to `"0.5.0"` (`templates/manifest.yaml`), unifying Batches 4 and 5 cleanly with zero duplicates and zero ambiguity.

### 9.1 Ability-Word Normalization (`Preme.Templates.AbilityWords`)

CR 207.2c ability words (`Landfall`, `Raid`, `Morbid`, `Threshold`, etc.) have no rules meaning. `Normalizer` strips a leading `<AbilityWord> — ` prefix strictly from the closed CR 207.2c list defined in new module `Preme.Templates.AbilityWords` (pure rules data, zero card names; modal headers like `"Choose one —"` are not in CR 207.2c and are untouched). This lets `Landfall — <land entry trigger> ...`, `Raid — When {SELF} enters, if you attacked this turn, ...`, and `[raid counter on entry]` match their base templates without duplication.

### 9.2 New Slot Types (`Preme.Templates.Slots`)

`Slots.compile_pattern/4` and `Slots.parse_value/3` accept a slot context carrying both `subjects_by_domain` and the loaded `keywords` map from `templates/keywords.yaml` (single source of truth, D18).

| Slot type | Accepted text | Parsed IR value | Validation / Checker sample |
| --- | --- | --- | --- |
| `step_name` | `"upkeep"`, `"end step"` | `:upkeep \| :end_step` | Closed table; sample `:upkeep` |
| `permanent_trigger_filter` | `"[another \| a \| an] [nontoken ]<perm_noun> you control"` (e.g., `"a land you control"`, `"another creature you control"`, `"a nontoken creature you control"`) | `{:predicate, Predicate.t()}` | Closed permanent noun table (`artifact`, `creature`, `enchantment`, `land`, `planeswalker` -> `{:type, t}`; `permanent` -> omits type check, CR 205.2a); sample `{:predicate, {:and, [{:type, :creature}, {:controller, :you}]}}` |
| `if_condition` | `"if you attacked this turn"`, `"if a creature died this turn"`, `"if you control [another \| a \| an] <CreatureType>"` | `IR.Op.cond_expr()` (`{:attacked_this_turn, :controller}`, `:creature_died_this_turn`, `{:exists, {:objects_in, :battlefield, pred}}`) | Subtype validated against closed CR 205.3m creature-type table (kept as `String.t()`, zero atom minting); sample `{:attacked_this_turn, :controller}` |
| `card_filter` | `"basic land"` (extensible to further card filters as batches test them) | `Predicate.t()` (`{:and, [{:supertype, :basic}, {:type, :land}]}`) | Closed table; sample `{:and, [{:supertype, :basic}, {:type, :land}]}` |
| `creature_token_spec` | `"<P>/<T> <colors> <Subtype(s)>"` (e.g., `"1/1 red Goblin"`, `"1/1 green Elf Warrior"`, `"1/1 black and green Insect"`, `"4/4 red Dragon"`) | `%{power, toughness, colors, types: [:creature], subtypes}` | Non-negative P/T integers; standalone `"colorless"` or duplicate-free CR 105.1 color list (`white`..`green`, supporting `", "`, `" and "`, `", and "`); 1+ CR 205.3m creature types; sample `%{power: 1, toughness: 1, colors: [:green], types: [:creature], subtypes: ["Elf"]}` |
| `keyword_list` | Exact English conjunction (`A`, `A and B`, `A, B, ..., and C`) of supported keywords from loaded `keywords.yaml` (with default fallback) | `[keyword_atom()]` | Every token must exist in `keywords.yaml` with no duplicates; rejects bare comma pairs; sample `[:flying]` |

### 9.3 Compound Clause Connectors & Optional `"you may "` Wrapper (`Preme.Templates.Matcher`)

Without rewriting existing clauses, `Matcher.match_clause_sequence/2` adds two deterministic, ambiguity-checked composition rules:

1. **Clause connectors (`" and "` and `", then "`):** A clause pattern ending in `"."` may also match without its trailing period when immediately followed by `" and "` or `", then "` and another valid clause sequence (composing into `{:seq, ops}`). Bare-verb `:controller`-continuation clauses (such as `"lose {amount:pos_number} life."` or subjectless `"draw ..."` after `" and "`) are guarded so they match after `" and "` **only** when the immediately preceding clause's player subject is `:controller` (CR 608.2c), preventing misattribution after non-controller subjects.
2. **Optional `"you may "` wrapper:** If a clause segment starts with `"you may "` (case-insensitive on `"y"`), `Matcher` strips `"you may "`, matches a **single atomic clause** from `clauses.yaml` (not a `", then "` / `" and "` compound, avoiding making mandatory follow-ups optional per CR 608.2d), and wraps it in `{:may, :controller, op}`. Because `"search your library ..., put that card ..., then shuffle."` is one atomic clause, both `"you may draw a card."` and `"you may search ..."` wrap cleanly.

`Matcher.all_matches/2` enumerates all paths, so `Checker` #5 continues to guarantee zero ambiguity across all 517 Foundations cards, 30 tokens, and 2 emblems.

### 9.4 New IR Operations, Expressions & Template Entries

- **`Preme.IR.Op` / `Eval` / `Validator` / `Templates.Loader` additions:**
  - `value_expr`: `{:object_stat, :power | :toughness | {:counters, String.t()}, subject_expr}`
  - `cond_expr`: `{:attacked_this_turn, subject_expr}`, `:creature_died_this_turn`, `{:exists, subject_expr}`
  - `subject_expr`: `:triggering_object`, `:triggering_player`, `{:objects_in, :battlefield, Predicate.t()}`
  - `trigger_event`: `:attacks`, `{:damage, {:combat, :player}}`, `{:step_begins, :upkeep | :end_step}`, `{:any_of, [trigger_event]}`
  - `trigger_filter`: `:any`, `{:predicate, Predicate.t()}`
  - `token_spec`: `{:custom, custom_token_spec, [keyword_atom()]}`
  - `atomic_op`: `{:deal_damage, subject_expr, value_expr}` (unified with Batch 4), `{:discard_cards, subject_expr, value_expr}`, `{:mill, subject_expr, value_expr}`, `{:surveil, subject_expr, value_expr}`, `{:search_library, subject_expr, Predicate.t(), search_opts}`, `{:sacrifice, subject_expr}`, `{:move_zone, subject_expr, :hand | :graveyard | :exile, map()}` (unified with Batch 4, with `:hand` always returning to owner's hand per CR 400.3 and tracking CR 400.7e zone changes), `{:double_counters, subject_expr, String.t()}`
  - `combinator_op`: `{:may, subject_expr, t()}`
  - `replacement`: `replace_with: [{:counters, String.t(), pos_integer()}]`, optional `condition: cond_expr | nil`
- **Merged YAML entries (deduplicated against Batch 4):**
  - `subjects.yaml`: `each_opponent` (single unified entry), `that_player` (`player` -> `:triggering_player`), `that_creature` (`object` -> `:triggering_object`).
  - `prefixes.yaml`: `trigger_self_enters_or_dies`, `trigger_self_enters_if`, `trigger_self_attacks`, `trigger_self_combat_damage_player`, `trigger_your_step_begins`, `trigger_your_step_begins_if`, `trigger_any_step_begins`, `trigger_permanent_enters`, `trigger_permanent_dies`.
  - `clauses.yaml`: `add_mana_any_one_color_plural`, `lose_life_singular_verb` (`"{who} loses {amount} life."`), `and_controller_lose_life` (`"lose {amount} life."`, `:and_controller_only` continuation), `player_draw_card_singular`, `discard_card_singular` / `discard_cards_plural`, `player_discard_card_singular`, `surveil`, `mill_plural`, `create_creature_token_singular` / `plural` (with `[]` keywords and with `with {kws:keyword_list}`), `search_library_battlefield_tapped_it` / `that_card` / `up_to_plural`, `sacrifice_object`, `put_x_counters_equal_power`, `double_counters` (with `deal_damage` and `return_to_hand` unified with Batch 4's clauses).
  - `abilities.yaml`: `self_enters_with_counter_singular`, `self_enters_with_counters_plural`, `self_enters_with_counter_singular_if`.

---

## 10. Batch 6 Extensions: Modes, Equipment, Planeswalkers, Keywords & Conditional Statics

Library version bumps to `"0.6.0"` (`templates/manifest.yaml`), keeping zero card names, zero ambiguity (`Checker` #5 across all 517 cards, 30 tokens, and 2 emblems), and generalizing across all 32 Batch 6 cards plus `Vivien Reid Emblem`.

### 10.1 Keywords & Parameterized Keyword Lines (`keywords.yaml`, `Matcher` Stage 1)

- **`keywords.yaml` additions:** `hexproof` (`:hexproof`, CR 702.11), `prowess` (`:prowess`, CR 702.108), `changeling` (`:changeling`, CR 702.73).
- **Parameterized keywords in Stage 1:** Each comma-separated token on a keyword line matches either a plain keyword from `keywords.yaml` or a closed parameterized keyword form:
  - `"hexproof from {quality}"` (CR 702.11d): `quality` in CR 105.1 colors (`white`..`green` -> `{:color, c}`) or plural card types (`instants` -> `{:type, :instant}`, `sorceries` -> `{:type, :sorcery}`, `artifacts`, `enchantments`, `creatures`, `planeswalkers`) -> `{:hexproof_from, pred}`. Handles standalone lines (`Hexproof from black`) and mixed lines (`Lifelink, hexproof from <type>`).
  - `"ward {mana_cost}"` / `"ward—{cost_list}."` (CR 702.21a): parses mana cost (`Ward {2}` -> `{:ward, [{:mana, %{generic: 2}}]}`) or general `cost_list` including `{:pay_life, n}` (`Ward—Pay 7 life.`, `Ward—{5}, Pay 7 life.`).

### 10.2 Modal Matching, Trailing Restrictions, Anaphoric Pronouns & Quoted Emblem Text (`Matcher`)

1. **Modal stage (Stage 4, `bullets != nil`, CR 700.2):** Handles abilities with bulleted modes (both modal spells like Abrade/Bushwhack/Boros Charm/Goblin Surprise/Seeker's Folly/Valorous Stance and modal triggers like Apothecary Stomper/Sylvan Scavenging/Wardens of the Cycle):
   - Matches modal header: `"Choose {n:mode_count} —"` (for `spell_card?: true`, producing `kind: :spell`), or any triggered prefix from `prefixes.yaml` followed by `"choose {n:mode_count} —"` (preserving `event`, `filter`, `condition`).
   - Matches each bullet `b_i` (`i = 1..k`) independently via `match_clause_sequence/2` with its own fresh target-slot extraction (`:t1..:t4`), producing `%ModeSpec{id: i, label: b_i, targets: mode_targets, effect: mode_effect}`. All bullets must match completely or the whole ability fails loudly.
2. **Trailing resolution-time condition on atomic clauses:** If a single atomic clause segment ends in `" {cond:if_condition}."` (never a multi-sentence sequence, mirroring `"you may "` in §9.3 #2), `Matcher` strips the trailing condition, matches that single atomic clause, and wraps it in `{:if, cond_expr, op, nil}` (distinct from prefix intervening-`if` conditions; checked only on resolution).
3. **Trailing activation restriction on activated abilities:** If an activated ability body ends in `" Activate only once each turn."` (CR 602.5b), `Matcher` strips the restriction sentence, matches the preceding clause sequence, and sets `max_per_turn: 1` on the compiled `:activated` ability.
4. **Anaphoric pronoun resolution (`domain: "object"`):** `"it"` and `"that creature"` live in `subjects.yaml` under `domain: "object"` as `{:anaphoric, :it}` and `{:anaphoric, :that_creature}` (replacing `that_creature`'s hardcoded `"triggering_object"`). In `Matcher`, they resolve deterministically before IR validation: to `{:slot, s}` when a single unambiguous preceding **object** target slot exists (and its filter matches creatures for `:that_creature`); else to `:self` on `:activated` or `:self`-filtered triggers with no preceding token-creating/object-introducing clause (Predator Ooze L2); else to `:triggering_object` on object-yielding triggers (preserving Batch 5); otherwise `:nomatch`.
5. **Multi-sentence static paragraphs (`kind: :static_group`):** Stage 2 also allows a paragraph of 2+ matching static ability sentences (e.g. Elenda line 2) to compose into `%{kind: :static_group, statics: [s1, s2, ...]}` (with each sub-static stamped `id: {:line, line, sub_idx}`) when no single whole-ability template matches the full paragraph.
6. **Quoted inner ability (`quoted_ability` slot):** For `"You get an emblem with \"{inner:quoted_ability}\""` (period inside quotes, matching Foundations Oracle text), `Matcher` compiles the quoted text recursively through `Templates.Matcher.match/3` (`spell_card?: false`), stamping `source_zones: [:command]` and failing loudly if unsupported—zero bespoke emblem IR.

### 10.3 New Slot Types (`Preme.Templates.Slots`)

| Slot type | Accepted text | Parsed IR value | Validation / Checker sample |
| --- | --- | --- | --- |
| `loyalty_cost` | Signed loyalty cost `"+N"`, `"0"`, `"−N"` (U+2212) or `"-N"` | `integer()` | Rejects non-integer / unsigned non-zero; sample `1` |
| `mode_count` | `"one"`, `"two"`, `"three"` | `pos_integer()` | Closed word table; sample `1` |
| `color` | CR 105.1 color word (`"white"`..`"green"`) | `ManaCost.card_color()` | Closed 5-color table; sample `:black` |
| `creature_type` | Any CR 205.3m creature subtype (`Preme.Templates.CreatureTypes`) | `String.t()` | Zero atom minting; sample `"Pirate"` |
| `plural_object_subject` | Plural battlefield object phrases from `subjects.yaml` (`"Creatures you control"`, `"Creatures your opponents control"`, `"Permanents you control"`) | `{:objects_in, :battlefield, Predicate.t()}` | Domain-checked for plural verb agreement (`get`/`gain`); sample `{:objects_in, :battlefield, {:and, [:permanent, {:type, :creature}, {:controller, :you}]}}` |
| `attached_creature_subject` | `"equipped creature"` / `"enchanted creature"` (`domain: "attached_creature"`) | `{:and, [:attached, {:type, :creature}]}` | Shared between Equipment and Aura combat-damage triggers without altering `filter: :self`; sample `{:and, [:attached, {:type, :creature}]}` |
| `dynamic_value` | `"your life total"` (extensible to further count/stat phrases) | `IR.Op.value_expr()` (`{:life_total, :controller}`) | Closed table; sample `{:life_total, :controller}` |
| `static_condition` | `"any player controls a {c:color} permanent"`, `"your life total is greater than your starting life total"`, `"your life total is at least {n:pos_number} greater than your starting life total"` | `IR.Op.cond_expr()` | Closed pattern list; sample `:during_your_turn` |
| `quoted_ability` | Any supported single-line ability inside `"..."` | compiled ability map | Recursively matched & validated; sample `%{kind: :static, filter: {:and, [:permanent, {:type, :creature}, {:controller, :you}]}, modifications: [{:layer7c, {:modify_pt, {1, 1}}}], source_zones: [:command]}` |
| `if_condition` / `card_filter` (extended) | Adds `"if you control a creature with power {n:pos_number} or greater"` (`if_condition`) and `"creature or land"` (`card_filter`) | `{:exists, {:objects_in, :battlefield, {:and, [:permanent, {:type, :creature}, {:controller, :you}, {:stat_cmp, :power, :>=, n}]}}}` / `{:or, [{:type, :creature}, {:type, :land}]}` | Reuses Batch 5 slot types with zero new ambiguity |
| `object_subject` (extended) | Adds `"equipped creature"` / `"enchanted creature"` (`:attached_creature`), `"it"` / `"that creature"` (`{:anaphoric, ...}`), `"up to one target creature"` (`{:target_spec, pred, {:up_to, 1}}`), `"two target creatures controlled by different players"` (`{:target_spec, pred, 2, :different_controllers}`), `"target artifact"`, `"target creature you control"`, `"target creature you don't control"`, `"target creature with toughness {n} or greater"`, `"target {st:creature_type} you control"`, `"target artifact, enchantment, or creature with flying"` | `subject_expr \| {:target_spec, pred[, count[, constraint]]}` | `Matcher` extracts optional `count` and `constraint` onto `%TargetSpec{}` |

### 10.4 New IR Operations, Expressions & Template Entries

- **`Preme.IR.Op` / `Eval` / `Validator` / `Templates.Loader` additions:**
  - `keyword_atom`: adds `:hexproof`, `:prowess`, `:changeling`, plus parameterized `{:hexproof_from, Predicate.t()}` and `{:ward, [cost_element()]}`.
  - `cost_element`: adds `{:loyalty, integer()}` and `{:pay_life, pos_integer()}` (extending `cost_list` slot to parse `"Pay {n} life"`).
  - `Predicate.t()`: adds `{:stat_cmp, :power | :toughness, cmp_op(), integer()}` and `:dealt_damage_by_self_this_turn`.
  - `value_expr`: adds `{:life_total, subject_expr()}`, `{:starting_life, subject_expr()}`.
  - `cond_expr`: adds `:during_your_turn`.
  - `subject_expr`: adds `:attached_creature`.
  - `trigger_event`: adds `:cast_spell`, `:becomes_targeted`.
  - `atomic_op`: `{:attach_self, subject_expr()}`, `{:fight, subject_expr(), subject_expr()}`, `{:create_emblem, subject_expr(), compiled_ability}`, `{:counter_unless_pays, subject_expr(), [cost_element()], subject_expr()}`, `{:look_top_and_pick, subject_expr(), value_expr(), Predicate.t(), map()}`.
  - Ability fields: optional `timing: :sorcery`, `loyalty?: boolean()`, `max_per_turn: pos_integer()`, `modes: [ModeSpec.t()]`, `mode_count`, `allow_repeat_modes?`, `source_zones` allowing `:command`, and `kind: :static_group` (`statics: [static_map]`).
- **New YAML entries:**
  - `subjects.yaml`: `equipped_creature` (in `static_singular` -> `{:and, [:attached, {:type, :creature}]}` alongside `enchanted_creature`, in `attached_creature` for trigger prefixes, and in `object` -> `:attached_creature`), `it` / `that_creature` (`object` -> `{:anaphoric, :it | :that_creature}`), `target_opponent` (`player_singular`), `target_player_or_planeswalker` (`damageable`), `target_artifact`, `target_creature_you_control`, `target_creature_you_dont_control`, `up_to_one_target_creature`, `two_target_creatures_different_players`, `target_creature_toughness_gte`, `target_subtype_you_control`, `target_artifact_enchantment_or_flyer`, `creatures_you_control` / `creatures_opponents_control` / `permanents_you_control` (`plural_object_subject`).
  - `prefixes.yaml`: `loyalty_activated` (`"{loyalty:loyalty_cost}: "`), `trigger_attached_combat_damage_player` (`"Whenever {who:attached_creature_subject} deals combat damage to a player, "` -> `filter: {:predicate, "$who"}`, keeping `trigger_self_combat_damage_player` with `filter: :self`), `trigger_dealt_damage_by_self_dies` (`"Whenever a creature dealt damage by {SELF} this turn dies, "`).
  - `clauses.yaml`: `attach_self`, `fight`, `create_emblem` (`"{who:player_plural_subject} get an emblem with \"{inner:quoted_ability}\""`), `look_top_and_pick`, `search_library_hand_reveal`, `put_counters_plural`, `lose_life_plural_verb`, `player_discard_cards_plural`, `modify_pt_plural_duration`, `grant_keywords_singular_duration`, `grant_keywords_plural_duration`, `modify_pt_and_keywords_duration`, `deal_damage_equal_self_power`, `create_x_creature_tokens_where_x`, `choose_and_return_to_owners_hands` (`"Choose {target:object_subject}. Return those creatures to their owners' hands."`).
  - `abilities.yaml`: `equip_ability`, `static_singular_pt`, `static_singular_keywords`, `static_plural_pt_keywords`, `static_during_your_turn_pt_keywords`, `static_as_long_as_pt_keywords`, `static_pt_as_long_as`, `static_additional_pt_as_long_as`.

---

## 11. Batch 7 Extensions: Characteristic Changes, Control, Copies, Replacement and Delayed Triggers

Library version `"0.7.3"` (0.7.2 plus review fixes: explicit `"replace"` type-phrase mode for `"loses all other card types"` templates, and dedicated `:that_creature_or_planeswalker` anaphora with strict `Enum.all?` creature-target matching). The checks in §7 are unchanged: no card names, every slot used, no ambiguity across the 517 cards, 30 tokens and 2 emblems. The engine side is `docs/CORE.md` §13.

### 11.1 Two Generic Shapes, Not One Template per Card

- **Characteristic changes** are a modification list (`{:layer2, ...}` to `{:layer7b, ...}` and `{:player, ...}`, CORE §13.1) built from slots: a type phrase gives the layer-4 change, its colors the layer-5 change, its P/T the layer-7b change. The same list serves statics, floating effects (`{:register_effect, :continuous, _}`) and entering effects (`move_zone` `effects:`).
- **Replacement and prevention effects** are one ability kind, `%{kind: :replacement | :prevention, pattern, modification, condition, source_zones}` (CORE §13.3), and one floating op, `{:register_effect, :replacement, %{duration, affected, pattern, modification}}`. A template fills the pattern's slots (source, recipient, object, zones, player) and picks the modification (`{:multiply_amount, n}`, `{:add_amount, n}`, `:prevent`, `{:redirect, :exile}`). The Batch 2–5 `self_enters_*` templates keep their IR (`event: "enters_battlefield", applies_to: "self", replace_with`), which Stage 1 reads as `pattern: {:enters, :self}`; "As {SELF} enters, choose a creature type." uses that shape too, with `replace_with: [["choose", "$k"]]`.
- **"Enchanted creature"/"Equipped creature" as a static subject** now compiles to `["and", ["attached", "permanent"]]` (CR 303.4b; see CORE §13.1).

### 11.2 New Slot Types (`Preme.Templates.Slots`)

| Slot type | Accepted text | Parsed IR value | Validation / Checker sample |
| --- | --- | --- | --- |
| `type_phrase` | `a \| an`, then optional `<P>/<T>`, optional colors, optional subtypes, then card types; at least one subtype or card type: `"a black Skeleton creature"`, `"a green and white Citizen creature"`, `"a colorless land"`, `"a 3/3 creature"`, `"a 0/0 Elemental creature"`, `"a Werewolf"`, `"an Angel"` | `%{pt, colors, subtypes, card_types}` (`colors: nil` when absent, `[]` for `colorless`) | Subtypes are creature types only (`CreatureTypes`, CR 205.3m: every FDN type phrase names creature types); a phrase that names both subtypes and card types must name `creature` (or `kindred`), so `"an Elemental land"` is refused (CR 205.3d). Card types in the CR 205.2a table. `Preme.Subtypes` (CR 205.3g–m) is used by the layers, not by this parser. Sample `%{pt: nil, colors: nil, subtypes: ["Angel"], card_types: []}` |
| `pt_set` | `"1/1"`, `"0/0"` | `{integer(), integer()}` | Unsigned; sample `{1, 1}` |
| `proper_name` | Capitalized words after `named ` | `String.t()` | The name comes from the card's text, never from a template; sample `"Proper Name"` |
| `damage_source` | `"a source you control"`, `"a creature you control"` (`:permanent`, CR 109.2) | `Predicate.t()` | Sample `{:controller, :you}` |
| `damage_recipient` | `"an opponent or a permanent an opponent controls"`, `"a permanent or player"` | `Predicate.t()` over players and permanents | Sample `{:or, [:opponent, {:and, [:permanent, {:controller, :opponent}]}]}` |
| `damage_kind` | `"combat "`, `"noncombat "`, `""` | `true \| false \| :any` | Sample `true` |
| `prevention_subject` | `"other creatures you control"`, `"{SELF}"` | `Predicate.t()` | Sample `:self` |
| `player_keyword` | `"hexproof"` (closed: only keywords defined for players, CR 702.11c) | `:hexproof` | Sample `:hexproof`; the validator also rejects any other keyword in `{:player, _}` |
| `spell_filter` | `"an instant or sorcery spell"`, `"a red instant or sorcery spell"` | `Predicate.t()` (`:spell` and type and color) | Sample `{:and, [:spell, {:or, [{:type, :instant}, {:type, :sorcery}]}]}` |
| `choice_kind` | `"creature type"` (color later) | `:creature_type` | Closed table |
| `delayed_body` | A clause sequence ending the text, matched in its own target scope (like `quoted_ability`) by `Matcher.match_delayed_body/2` | `%{targets: [TargetSpec.t()], effect: IR.Op.t(), text}` | Validated as a `:cast_spell` triggered ability (so "that spell" is allowed); fails loudly if unmatched or ambiguous |
| `granted_ability` | A quoted ability granted to a permanent; the missing final period is added before matching | compiled ability (kept on the battlefield, unlike `quoted_ability`'s command zone) | Recursively matched and validated |
| `ordinal` | `"second"`, `"third"` | `pos_integer()` | Sample `2` |
| `card_filter` (extended) | `"instant or sorcery"`. Every `card_filter` value is a bare card-type phrase, without an article or the word "card", which the template's own text holds (`"{count:singular_one} {filter:card_filter} card"`, `"an {what:card_filter} card"`) | `{:or, [{:type, :instant}, {:type, :sorcery}]}` | `:card` is new in `Predicate` (`kind == :card`, CR 108.2b); the replacement template adds it (`["and", ["card", "$what"]]`), so a spell copy is not matched |
| `self_condition` (new) | A condition whose subject is the source, written after a literal `{SELF}`: `"has {n} or more {kind} counters on it"` | `{:cmp, :gte, {:object_stat, {:counters, kind}, :self}, n}` (parsed as `static_condition` of `"{SELF} " <> raw`) | So a following "it" can only mean the source; sample `{:cmp, :gte, {:object_stat, {:counters, "+1/+1"}, :self}, 3}` |
| `static_condition` (extended) | `"you have {n} or more life"`, `"{SELF} has {n} or more {kind} counters on it"` | `{:cmp, :>=, {:life_total, :controller}, n}`, `{:cmp, :>=, {:object_stat, {:counters, kind}, :self}, n}` | Reuses Batch 6 forms |
| `self_dies_condition` (new) | `"if it wasn't a(n) {st:creature_type}"` (used only by `trigger_self_dies_if`, not general `:if_condition`) | `{:not, {:lki_matches, :self, {:subtype, st}}}` | Read from LKI (CR 603.10a); sample `{:not, {:lki_matches, :self, {:subtype, "Elf"}}}` |
| `plural_creature_target_subject` (new) | Plural creature target subjects (`domain: "plural_creature_target"`, e.g. `"two target creatures controlled by different players"`) | `{:target_spec, pred, count[, constraint]}` | Used by `choose_and_return_to_owners_hands`; `Checker` verifies plural count (`> 1`) and creature filter |
| `permanent_trigger_filter` (extended) | Adjective lists such as `"a nontoken, non-Angel creature you control"` | adds `:nontoken`, `{:not, {:subtype, st}}` | Subtype checked: a "non-" word that is not a creature type is an error (`{:invalid_subtype, word, raw}`), never a marker inside the predicate |

### 11.3 Abilities (`abilities.yaml`)

- **Replacement and prevention:** `replace_damage_double` (`"If {src:damage_source} would deal damage to {rec:damage_recipient}, it deals double that damage instead."` → `{:damage, %{source, recipient, combat: :any}}`, `{:multiply_amount, 2}`: Twinflame Tyrant, Gratuitous Violence); `prevent_damage_to` (`"Prevent all {k:damage_kind}damage that would be dealt to {who:prevention_subject}."`) and `prevent_damage_to_and_by_self` (`"... dealt to and dealt by {SELF}."`), both `kind: :prevention`, `:prevent` (Crystal Barricade, Fog Bank); `replace_life_gain_plus` (`[life gain bonus {n:pos_number}]`); `replace_tokens_twice` and `replace_counters_twice` (Doubling Season's two lines, `{:multiply_amount, 2}`); `replace_to_graveyard_exile` (`[graveyard replacement by card filter {what:card_filter}]`, object `{:and, [:card, what]}`: Dryad Militant; a text with "a" instead of "an" needs its own pattern, since patterns have no alternatives); `as_enters_choose` (`"As {SELF} enters, choose a {k:choice_kind}."`, the "enters" shape with `replace_with: [{:choose, kind}]`).
- **Layers:** `static_you_control` (`"You control {who:static_singular}."` → `{:layer2, {:set_controller, :source_controller}}`); `static_loses_all_and_is` (`"{who:static_singular} loses all abilities and is {tp:type_phrase} with base power and toughness {pt:pt_set}."`, and a variant ending `" named {name:proper_name}."`: layers 3, 4 `{:set, _}`, 5, 6 `:lose_all_abilities`, 7b); `static_is_with_ability_loses_others` (`"{who:static_singular} is {tp:type_phrase} with \"{inner:granted_ability}\" and loses all other card types and abilities."`: Imprisoned in the Moon); `static_pt_keywords_and_type` (`"{who} gets {pt}, has {kws}, and is {tp:type_phrase} in addition to its other types."`: Angelic Destiny); `static_as_long_as_keywords_and_type` (`"As long as {SELF} {cond:self_condition}, it has {kws} and is {tp} in addition to its other types."`: Skyknight Squire; the filter is `self`, and the condition's subject is the literal `{SELF}`, so "it" cannot mean anything else); `static_self_chosen_type` (`"{SELF} is the chosen type in addition to its other types."`); `static_player_keyword` (`"You have {kw:player_keyword}."` → player filter `:controller`, `{:player, {:grant_keyword, kw}}`). `static_pt_as_long_as` takes the new conditions (Angel of Vitality), and `static_plural_pt` the new subject `"Other creatures you control of the chosen type"` (filter with `{:subtype, {:chosen, :creature_type}}`).

### 11.4 Clauses, Prefixes and Subjects

- **Becoming:** `becomes_type` (`"{obj:object_subject} becomes {tp:type_phrase}."`, Mild-Mannered Librarian) and variants with `" with {kws:keyword_list}"`, `" and all creature types"` and a `{dur:duration}`, written as separate patterns since patterns have no optional parts. A part of the type phrase that is absent is `:keep`; one that is present is `{:set, _}` (CR 205.1a), so "becomes a Werewolf" replaces creature types and keeps Creature. A following literal `"It's still a land."` (the only form in FDN; a slot would play no part, since CR 205.1b keeps every prior type) belongs to the same template (D18 #1) and turns both card types and subtypes into `{:add, _}` (Soulstone Sanctuary). `may_have_become` (`"Then you may have {obj} become {tp:type_phrase} {dur:duration}. It's still a land."`, wrapped in `{:may, :controller, _}`: Crawling Barrens). Duration absent means `:permanent`.
- **Control:** `gain_control_duration` (`"Gain control of {obj:object_subject} {dur:duration}."`) and `player_gains_control` (`"{who:player_subject} gains control of {obj:object_subject}."`), both `{:register_effect, :continuous, _}` with `{:layer2, {:set_controller, who}}`, `who` fixed at registration; `untap_object` (`"Untap {obj:object_subject}."` → `{:untap, obj}`).
- **Copies:** `create_token_copy` (`"Create a token that's a copy of {obj:object_subject}."` → `{:create_token, :controller, {:copy_of, obj}, 1}`) and its kicked form (`"... If {SELF} was kicked, create {n:plural_number} of those tokens instead."` → count `{:if, {:paid_cost?, :kicker}, n, 1}`, the CR 614.15 self-replacement folded into the value); `copy_that_spell_new_targets` (`[copy followed by optional retargeting]`) and `copy_that_spell_and_may_new_targets` (`[copy joined to optional retargeting]`), both → `{:copy_spell, :triggering_object, %{new_targets?: true}}`.
- **Floating replacement:** `dies_exile_instead` (`"If {obj:object_subject} would die this turn, exile it instead."` → `{:register_effect, :replacement, %{duration: :until_end_of_turn, affected: obj, pattern: {:zone_move, %{from: :battlefield, to: :graveyard}}, modification: {:redirect, :exile}}}`: Scorching Dragonfire, Obliterating Bolt, Elspeth's Smite) and `prevent_damage_to_this_turn` (`"Prevent all {k:damage_kind}damage that would be dealt to {obj:object_subject} this turn."`: Fleeting Flight).
- **Returning:** `return_to_battlefield_owner_counter_has_and_is` (`"Return {obj} to the battlefield under its owner's control with {count:singular_one} {counter} counter on it. It has {kws} and is {tp} in addition to its other types."`) and `return_to_battlefield_owner_counters_its` (`"... with {count:plural_number} {counter} counters on it. It's {tp} in addition to its other types."`), both → `{:move_zone, obj, :battlefield, %{controller: :owner, counters: [{kind, n}], effects}}` (Valkyrie's Call, Infernal Vessel; the second sentence belongs to the same template, D18 #1). The existing `return_to_hand` matches `"return {SELF} to its owner's hand."`; the VM follows the departed Aura per CR 400.7f (CORE §13.6).
- **Delayed triggers:** `delayed_next_cast` (`"When you next cast {f:spell_filter} this turn, {body:delayed_body}"` in a spell → `{:create_delayed_trigger, %{event: :cast_spell, filter: f, once?: true, expires: :end_of_turn, body}}`: Teach by Example); `add_mana_spent_delayed` (`"Add {mana:mana_symbols}. When that mana is spent to cast {f:spell_filter}, {body:delayed_body}"`, after the `{T}: ` prefix) compiles to `{:add_mana_tracked, mana, 1, %{filter: f, body}}` (Pyromancer's Goggles); `body` is `%{targets, effect, text}`. `delayed_body` is a new slot type compiled like `quoted_ability`: a nested clause-sequence match with its own target scope (`:t1..:t4` restart), so targets inside it go on the delayed trigger, chosen when it is put on the stack (CR 603.3d, 603.7), never on the spell or the mana ability (which would stop being a mana ability, CR 605.1a). No body in this batch has a target.
- **Prefixes:** `trigger_nth_card_drawn` (`"Whenever you draw your {n:ordinal} card each turn, "` → `{:nth_card_drawn, n}`, filter `:controller`), `trigger_attached_dies` (`"When enchanted creature dies, "`, look-back `{:predicate, {:and, [:attached, {:type, :creature}]}}`), and `trigger_self_dies_if` with the new `if_condition`.
- **Subjects:** `"another target nonland permanent you control"`, `"target permanent you control"`, `"target attacking or blocking creature"`, `"that card"` (`:triggering_object`), `"that creature or planeswalker"` (anaphoric), `"Enchanted permanent"` (`static_singular`, `:attached`), `"Other creatures you control of the chosen type"` (`static_plural`), and enchant filters `"permanent"` and `"creature, land, or planeswalker"`. "That spell" appears only inside the copy clauses' literal text.
- **Trailing restriction:** `" Activate only once."` sets `max_per_object: 1` (CR 602.5b), beside `" Activate only once each turn."`.

### 11.5 IR Additions (`Preme.IR.Op`, `Validator`, `Loader`)

- `modification`: `{:layer2, {:set_controller, {:player, pid} | :source_controller | subject}}`, `{:layer3, {:set_name, String.t()}}`, `{:layer4, {:type_change, spec}}`, `{:layer5, {:set_colors, [color]}}`, `{:layer6, :lose_all_abilities | {:grant_ability, ability}}`, `{:layer7b, {:set_base_pt, {p, t}}}`, `{:player, {:grant_keyword, kw}}`. `:layer1` is rejected.
- `atomic_op`: `{:register_effect, :replacement, %{duration, affected, kind, pattern, modification}}`, `{:create_token, subj, {:copy_of, subj}, value}`, `{:copy_spell, :triggering_object, %{new_targets?}}`, `{:create_delayed_trigger, %{event: :cast_spell, filter, expires, once?, body}}`, `{:add_mana_tracked, mana, value, %{filter, body}}` (a mana-producing op for CR 605.1a; `Characteristics.mana_ability?/1` treats it like `:add_mana`), `{:untap, subj}`; `{:move_zone, subj, :battlefield, %{controller: :owner, counters, effects}}`.
- `cond_expr`: `{:lki_matches, :self, Predicate.t()}`. `Predicate`: `:card`, `:attacking_or_blocking`, `{:subtype, {:chosen, :creature_type}}`. `trigger_event`: `{:nth_card_drawn, n}`. Ability fields: `kind: :prevention`, `pattern`, `modification`, `max_per_object`. The validator rejects unknown pattern and modification tags, so a misspelled replacement fails at load, not silently at run time.
- These shapes are meant to reach beyond the 30 cards; for example Self-Reflection's `"Create a token copy of <target>."` and Secluded Courtyard's `"<creature type choice at land entry>"` use the same templates. Phase B reports the coverage.

---

## 12. Batch 8 Extensions: Costs, Flashback, X, Reflexive Triggers, Retargeting & Mass Effects

Library version bumps to `"0.8.0"` (`templates/manifest.yaml`), keeping all §7 checks intact (zero card names, exact slot usage, zero ambiguity across all 517 Foundations cards, 30 tokens, and 2 emblems). Engine mechanics are in `docs/CORE.md` §14.

### 12.1 Generalizing Across Cost Abilities, Subjects, Amounts & Connectors

- **One shape per cost family:** Static spell cost reductions (`Mocking Sprite`, `Dragonlord's Servant`, `Ballyrush Banneret`) share one `abilities.yaml` template parameterized by `{spells:spell_cost_filter}` and `{cost:mana_cost}` -> `{:rule, {:cost_reduction, %{filter, mana}}}`. Self-reductions (`Bolt Bend`, `Arcane Epiphany`, `Luminous Rebuke`) share `"{SELF} costs {cost:mana_cost} less to cast {cond:if_condition}."` (since `Normalizer` rewrites `"this spell"` to `{SELF}`), with `Ghalta`'s dynamic `"{SELF} costs {X} less to cast, where X is {val:dynamic_value}."` as its dynamic-amount sibling. Mandatory additional costs (`Arbiter of Woe`, `Thrill of Possibility`, `Seize the Spoils`) share `"As an additional cost to cast {SELF}, {cost:additional_cost}."`, and choice additional costs (`Eaten Alive`) use `"{a:additional_cost} or {b:additional_cost}"`. Flashback (`Think Twice`, `Bulk Up`, `Mystical Teachings`, `Revenge of the Rats`) is one keyword-cost template `"Flashback {cost:mana_cost}"`.
- **Mass subjects & amounts instead of per-card clauses:** Mass battlefield phrases (`"all creatures"`, `"all creatures you control"`, `"each creature without flying"`, `[nonland permanents filtered by cost and controller]`, `"each creature you control with a {kind:counter_kind} counter on it"`) live in dedicated `mass_object` / `plural_object` domains in `subjects.yaml` (`{:objects_in, :battlefield, pred}`), kept out of singular `domain: "object"` so singular-verb/singular-pronoun clauses (`return_to_hand`, `modify_pt_duration`, `fight`, `double_power_duration`) never accept plural mass subjects, while `destroy`, `untap`, and `damage` clauses accept mass/plural subjects cleanly (`"all creatures you control"` also serves `plural_object_subject` for Venom Connoisseur). `"Each creature you control with a {kind:counter_kind} counter on it"` lives in `static_singular` (`Gnarlid Colony` reuses `static_singular_keywords`). `"For each ... this way"` and `"for each creature card in your graveyard"` use lexical `:let` and a dedicated `for_each_value` slot rather than bespoke ops.
- **Matcher connectors & kicker follow-ups (`Preme.Templates.Matcher`):**
  - Tag bare singular-verb continuations (`"loses {n} life."`) with a dedicated `continuation_mode: "and_singular_player_only"` (never matching standalone), matching only after `" and "` following a singular-player clause and inheriting the preceding clause's **post-extraction** `SubjectExpr` (`:each_opponent`, `{:slot, :t1}`, etc., preventing duplicate target slots). Bare `"gain {n} life."` uses `"and_controller_only"` after `"You draw ..."`.
  - Add sentence-level `"If {SELF} was kicked, {body}"` wrapper (for `Into the Roil`'s `"If this spell was kicked, draw a card."`), wrapping the matched single follow-up clause in `{:if, {:paid_cost?, :kicker}, op, nil}` while keeping unambiguous against `"If {SELF} was kicked, ... instead."` replacement clauses (`Burst Lightning`, `Grow from the Ashes`, `Divine Resilience`).

### 12.2 New & Extended Slot Types (`Preme.Templates.Slots`)

| Slot type | Accepted text | Parsed IR value | Validation / Checker sample |
| --- | --- | --- | --- |
| `spell_cost_filter` | `"Instant and sorcery spells"`, `"{st:creature_type} spells"`, `"{a:creature_type} spells and {b:creature_type} spells"` | `Predicate.t()` (`{:or, [{:type, :instant}, {:type, :sorcery}]}`, `{:subtype, st}`, `{:or, [{:subtype, a}, {:subtype, b}]}`) | Subtypes checked against `CreatureTypes` (CR 205.3m); sample `{:subtype, "Dragon"}` |
| `additional_cost` | `"sacrifice a creature"`, `"discard a card"`, `"pay {cost:mana_cost}"` | `%{option: atom(), cost: [cost_element()]}` (`:sacrifice`, `:discard`, `:pay`) | Closed table matching `SCENARIOS.md` `option` verbs; sample `%{option: :discard, cost: [{:discard, :any, 1}]}` |
| `cost_list` (extended) | Now allows `{X}` (`"{X}"` -> `[{:mana, %{X: 1}}]`); `mana_cost` continues rejecting `{X}` | `[cost_element()]` | Still rejects unknown/Phyrexian symbols |
| `counter_kind` (extended) | Adds `"fellowship"` (kept `String.t()`, zero atom minting) | `String.t()` | Closed table alongside `"+1/+1"`, `"stun"`, `"loyalty"` |
| `if_condition` (extended) | Adds `"if it targets a tapped creature"`, `"if it was kicked"`, `"if there are {n:pos_number} or more creatures on the battlefield"` | `{:targets_match, pred}`, `{:paid_cost?, :kicker}`, `{:cmp, :gte, {:count, {:objects_in, :battlefield, ...}}, n}` | Reuses existing `if_condition` slot across triggers, cost reductions, and alternative costs |
| `dynamic_value` (extended) | Quantities only: adds `"the total power of creatures you control"` (keeps `"your life total"`) | `{:sum_stat, :power, ...}` | Distinct from `for_each_value`; sample `{:life_total, :controller}` |
| `for_each_value` | `"each creature card in your graveyard"` (extensible `"for <each_phrase>"` count expressions) | `{:count, {:objects_in, :your_graveyard, {:and, [:card, {:type, :creature}]}}}` | Closed pattern list; sample `{:count, {:objects_in, :your_graveyard, {:and, [:card, {:type, :creature}]}}}` |
| `mass_object_subject` | Mass battlefield phrases from `subjects.yaml` (`domain: "mass_object"`, e.g. `"all creatures"`, `"all creatures you control"`, `"each creature without flying"`, `"each creature you control with a {kind:counter_kind} counter on it"`, Steel Hellkite's `"each nonland permanent ..."`) | `{:objects_in, :battlefield, Predicate.t()}` | Kept distinct from singular `object_subject`; `damage_subject` also includes `damageable: true` `mass_object` entries |
| `stack_object_subject` | `"target spell or ability with a single target"` (`domain: "stack_object"`) | `{:target_spec, {:and, [:stack_object, :single_target]}}` | Extracted into `targets` by `Matcher` |
| `keyword` | Single supported keyword from `keywords.yaml` (e.g. `"flash"`) | `keyword_atom()` | Closed table; sample `:flash` |
| `card_filter` (extended) | Bare card-type phrase only (§11.2 invariant): adds `"instant"` | `{:type, :instant}` | Preserves bare-phrase invariant for all `search_library` / replacement templates |
| `reflexive_body` | Clause sequence after `"When you do, "` (e.g. `"put X +1/+1 counters on {SELF}."`), compiled in its own target scope (`:t1..:t4`) with `:x` allowed | `%{targets: [TargetSpec.t()], effect: IR.Op.t(), text}` | Mirrors `delayed_body` (§11.2); fails loudly if unmatched or ambiguous |

### 12.3 New Templates (`abilities.yaml`, `prefixes.yaml`, `clauses.yaml`, `subjects.yaml`)

- **`abilities.yaml`:**
  - `flashback_ability`: `"Flashback {cost:mana_cost}"` -> `%{kind: :flashback, cost: "$cost"}` (CR 702.34a).
  - `static_cost_reduction`: `"{spells:spell_cost_filter} you cast cost {cost:mana_cost} less to cast."` -> `%{kind: :static, filter: {:player, :you}, modifications: [{:rule, {:cost_reduction, %{filter: "$spells", mana: "$cost"}}}]}`.
  - `self_cost_reduction_if` / `self_cost_reduction_x`: `"{SELF} costs {cost:mana_cost} less to cast {cond:if_condition}."` and `"{SELF} costs {X} less to cast, where X is {val:dynamic_value}."` -> `%{kind: :cost_reduction, amount: ..., condition: ...}`.
  - `additional_cost_single` / `additional_cost_choice`: `"As an additional cost to cast {SELF}, {c:additional_cost}."` and `"... {a:additional_cost} or {b:additional_cost}."` -> `%{kind: :additional_cost, cost | choice}`.
  - `alternative_cost_if`: `"You may pay {cost:mana_cost} rather than pay {SELF}'s mana cost {cond:if_condition}."` -> `%{kind: :alternative_cost, cost: [{:mana, "$cost"}], condition: "$cond"}`.
  - `static_cast_without_paying`: `"<free casting from hand>"` -> `%{kind: :static, filter: {:player, :you}, modifications: [{:rule, {:alt_cost_permission, %{from: :hand, filter: :any, cost: :without_paying}}}]}` (Omniscience).
  - `self_enters_with_counters_if_kicked`: `"If {SELF} was kicked, it enters with {n:plural_number} {k:counter_kind} counters on it."` -> CR 614.1c replacement with `condition: {:paid_cost?, :kicker}`.
  - `as_enters_choose_and_counters`: `[entry choice and typed counter {k:counter_kind}]` -> `replace_with: [{:choose, :creature_type}, {:counters, "$k", count_expr}]` (Banner of Kinship L1; literal `"creature type"` guarantees type agreement with `"of the chosen type"`).
  - `static_plural_pt_for_each_counter`: `"{target:static_plural} get {pt:pt_mod} for each {k:counter_kind} counter on {SELF}."` -> `{:layer7c, {:modify_pt_scaled, "$pt", {:object_stat, {:counters, "$k"}, :self}}}` (Banner of Kinship L2).
- **`prefixes.yaml`:** `trigger_self_attacks_first_time` (`"Whenever {SELF} attacks for the first time each turn, "` -> `event: :attacks, filter: :self, first_time_each_turn?: true`).
- **`clauses.yaml`:** `exile_permanent` (`"Exile {target:object_subject}."`); `destroy_mass` (`"Destroy {target:mass_object_subject}."`); `untap_mass` (`"Untap {target:mass_object_subject}."`); `change_target_single` (`"Change the target of {target:stack_object_subject}."` -> `{:retarget, "$target", :change_all}`); `double_power_duration` (`"Double {target:object_subject}'s power {dur:duration}."` -> `{:double_power, "$target", "$dur"}`); `player_sacrifices_singular` / `player_sacrifices_plural` (`"{who:player_singular_subject} sacrifices {n:singular_one} creature of their choice."` / `"... {n:plural_number} creatures of their choice."` -> `{:choose_and_sacrifice, "$who", creature_pred, "$n"}`); `destroy_all_and_gain_life_per` (`"Destroy {target:mass_object_subject}. You gain {n:pos_number} life for each creature destroyed this way."` -> `{:let, :destroyed, {:destroy, "$target"}, {:change_life, :gain, :controller, {:mul, "$n", {:count_destroyed, {:var, :destroyed}}}}}`); `mill_x_and_create_tapped_tokens_per` (`[mill with per-card effect {who:player_singular_subject} {spec:creature_token_spec}]` -> `{:let, :milled, {:mill, "$who", :x}, {:create_token, :controller, {:custom, "$spec", []}, {:count_moved, {:var, :milled}, {:and, [:card, {:type, :creature}]}, :graveyard}, %{tapped?: true}}}`); `create_tapped_token_for_each` (`"Create a tapped {spec:creature_token_spec} creature token for {val:for_each_value}."`); `draw_per_and_those_gain_kw` (`"Draw a card for {subj:mass_object_subject}. Those creatures gain {kws:keyword_list} {dur:duration}."` -> `{:let_objects, :those, "$subj", {:seq, [{:draw_cards, :controller, {:count, {:var, :those}}}, {:register_effect, :continuous, ...}]}}`); `exile_top_and_cast_free` (`[exile from each library]` -> `{:let, :exiled, {:exile_top, :each_player, 1}, {:cast_from_objects, :controller, {:var, :exiled}, %{count: :any_number, without_paying?: true}}}`); `may_pay_x_when_you_do` (`"you may pay {X}. When you do, {body:reflexive_body}"` -> `{:may_pay_cost, :controller, [{:mana, %{X: 1}}], {:reflexive_trigger, "$body"}}`); `additional_combat_phase` (`"After this phase, there is an additional combat phase."` -> `{:add_extra_phase, :combat, :after_current}`); `if_second_resolution_gain_kw` (`"If this is the {n:ordinal} time this ability has resolved this turn, {target:plural_object_subject} gain {kws:keyword_list} {dur:duration}."`); `search_basic_land_kicked_two` (`Grow from the Ashes`, `max: {:if, {:paid_cost?, :kicker}, 2, 1}`); `grant_kw_kicked_any_number` (`Divine Resilience`, `TargetSpec.count: {:if_kicked, {:range, 0, :infinity}, 1}`); `search_library_type_or_keyword_hand_reveal` (`"Search your library for an {filter:card_filter} card or a card with {kw:keyword}, reveal it, put it into your hand, then shuffle."`, Mystical Teachings); plus `"put X {k:counter_kind} counters on {target:object_subject}."` (used inside `reflexive_body`), `"loses {n:pos_number} life."` (`and_singular_player_only`), and `"gain {n:pos_number} life."` (`and_controller_only`).
- **`subjects.yaml`:** `"each player"` (`player` singular -> `:each_player`), `"target player"` (`player` singular -> `{:target_spec, :player}`), `"target nonland permanent"` (`object`), `"target spell or ability with a single target"` (`stack_object`), `"all creatures"` (`mass_object`), `"all creatures you control"` (`mass_object` and `plural_object`), `"each creature without flying"` (`mass_object`, `damageable: true`), `"each creature you control with a {kind:counter_kind} counter on it"` (`mass_object`), `[nonland permanents filtered by cost and controller]` (`mass_object`), `"Creatures you control of the chosen type"` (`static_plural`), and `"Each creature you control with a {kind:counter_kind} counter on it"` (`static_singular`).

### 12.4 IR Additions (`Preme.IR.Op`, `Eval`, `Validator`, `Loader`)

- **Abilities & modifications:** `kind: :flashback | :cost_reduction | :additional_cost | :alternative_cost`; `{:rule, {:cost_reduction, %{filter, mana}}}`; `{:rule, {:alt_cost_permission, %{from, filter, cost}}}`; `{:layer7c, {:modify_pt_scaled, {dp, dt}, value_expr}}`; `replace_with: [{:choose, choice_kind}, {:counters, counter_kind, value_expr}]`; trigger option `first_time_each_turn?: boolean()`; `TargetSpec.count` adds `{:range, 0, :infinity}` and `{:if_kicked, count, count}`.
- **Predicates, values, conditions & subjects:** `Predicate`: `:stack_object`, `:single_target`, `:tapped`, `{:has_counter, String.t()}`, `{:mana_value_eq, :x | non_neg_integer()}`, `:controller_dealt_combat_damage_by_self_this_turn`. `SubjectExpr`: `{:objects_in, :your_graveyard, Predicate.t()}`, `{:var, atom()}`. `ValueExpr`: `{:count, subject_expr}`, `{:sum_stat, :power, subject_expr}`, `{:count_destroyed, {:var, atom()}}`, `{:count_moved, {:var, atom()}, Predicate.t(), :graveyard}`, `:ability_resolution_count_this_turn`. `CondExpr`: `{:targets_match, Predicate.t()}`.
- **VM ops:** `{:let, atom(), op, op}`, `{:let_objects, atom(), subject_expr, op}`, `{:choose_and_sacrifice, subject_expr, Predicate.t(), value_expr}`, `{:exile_top, subject_expr, value_expr}`, `{:cast_from_objects, subject_expr, subject_expr, map()}`, `{:may_pay_cost, subject_expr, [cost_element()], {:reflexive_trigger, map()}}`, `{:retarget, subject_expr, :change_all}`, `{:double_power, subject_expr, duration}`, `{:add_extra_phase, :combat, :after_current}`, and optional `opts` map (`%{tapped?: boolean()}`) on `:create_token`. `Characteristics.mana_ability?/1` registers `:exile_top` as library-moving and descends into `:let`, `:let_objects`, `:may_pay_cost` (ignoring the reflexive trigger body, which is a separate triggered ability, CR 603.12).

---

## 13. Batch 9 Extensions: Graveyard Clauses, Spell-Cast Prefixes & Zone Permissions

Library version bumps to `"0.9.0"` (`templates/manifest.yaml`), keeping all §7 checks intact (zero card names, exact slot usage, zero ambiguity across all 517 Foundations cards, 30 tokens, and 2 emblems). Engine mechanics are in `docs/CORE.md` §15.

### 13.1 Generalizing Across Prefixes, Graveyard Clauses & Trailing Restrictions

- **One spell-cast trigger prefix family (`prefixes.yaml`):** `"Whenever {caster:cast_player} {filter:cast_spell_filter}, "` (and its turn-qualified sibling `"Whenever {caster:cast_player} {filter:cast_spell_filter} {turn:turn_timing}, "` for `Brineborn Cutthroat`) covers all 19 spell-cast triggers in Batch 9—whether `you cast` or `an opponent casts`, and whatever the spell filter (any spell, creature, noncreature, instant or sorcery, noncreature or Dragon, color/chosen-color, or targeting `{SELF}`).
- **One return-from-graveyard clause family (`clauses.yaml`):** `"Return {cards:gy_return_subject} to {dest:return_dest}."` (and `"Return {cards:gy_return_subject} to the battlefield tapped."`) handles `Zombify`, `Vampire Soulcaller`, `Elvish Regrower`, `Driver of the Dead`, `Alesha`, `Fiendish Panda`, `Raise the Past`, `Macabre Waltz`, `Cemetery Recruitment`, `Flamewake Phoenix`, and `Reassembling Skeleton`—with targeted, `"up to N"`, `"all"`, and `{SELF}` graveyard subjects, plus destination slot (`your hand` -> `:hand`, `the battlefield` -> `:battlefield`). Functioning from `:graveyard` is derived structurally by CR 113.6 in the engine (`docs/CORE.md` §15.1), never hardcoded per card.
- **Matcher extensions (`Preme.Templates.Matcher`):**
  - Strip trailing `" Activate only as a sorcery."` on activated abilities (`Suspicious Shambler`, `Tinybones` L3), setting `timing: :sorcery` (alongside existing `" Activate only once each turn."` / `" Activate only once."`).
  - Add sentence-level `"If it's a {st:creature_type} card, {body}"` / `"If it was a {t:card_type} card, {body}"` post-move inspection wrapper (or atomic follow-up clauses wrapping the preceding `:move_zone` in `{:let, :moved, move_op, {:if, {:moved_matches?, {:var, :moved}, pred, :after | :before}, body, nil}}`), serving `Cemetery Recruitment` and `Scavenging Ooze` cleanly without duplicating return/exile clauses.
  - Extend `AbilityWords` check to confirm `"Ferocious"` (CR 207.2c) is stripped alongside `"Raid"` and `"Landfall"`.

### 13.2 New & Extended Slot Types (`Preme.Templates.Slots`)

| Slot type | Accepted text | Parsed IR value | Validation / Checker sample |
| --- | --- | --- | --- |
| `cast_player` | `"you cast"`, `"an opponent casts"` | `:you \| :opponent` | Closed table; sample `:you` |
| `cast_spell_filter` | `"a spell"`, `"a creature spell"`, `"a noncreature spell"`, `"an instant or sorcery spell"`, `"a noncreature or {st:creature_type} spell"`, `"a {c1:color} or {c2:color} spell"`, `"a {c1:color} or {c2:color} instant or sorcery spell"`, `"a spell of the chosen color"`, `"a spell that targets {SELF}"` | `Predicate.t()` (`:spell` conjoined with type/subtype/color/chosen-color/`{:targets_object, :self}`) | Subtypes checked via `CreatureTypes`, colors via CR 105.1; sample `{:and, [:spell, {:not, {:type, :creature}}]}` |
| `turn_timing` | `"during your turn"`, `"during an opponent's turn"` | `:your_turn \| :opponents_turn` | Closed table; sample `:opponents_turn` |
| `gy_return_subject` | Graveyard subjects from `subjects.yaml` (`domain: "gy_return"`): `"{SELF} from your graveyard"`, `"target creature card from your graveyard"`, `"target permanent card from your graveyard"`, `"target creature card with mana value {n:pos_number} or less from your graveyard"`, `[graveyard creature under a cost ceiling]`, `"another target non-{st:creature_type} creature card with mana value less than or equal to {SELF}'s power from your graveyard"`, `"up to {n:plural_number} target creature cards from your graveyard"`, `"all creature cards with mana value {n:pos_number} or less from your graveyard"` | `SubjectExpr \| {:target_spec, Predicate.t()[, count]}` | Keeps `from: :graveyard` on `:self` so CR 113.6m derives `[:graveyard]`; uses `plural_number` for plural `"cards"`; sample `{:target_spec, {:and, [:card, {:type, :creature}, {:in_zone, :your_graveyard}]}}` |
| `gy_exile_subject` | `"target card from a graveyard"`, `"up to one target card from a graveyard"`, `"each opponent's graveyard"` (`domain: "gy_exile"`) | `SubjectExpr \| {:target_spec, Predicate.t()[, count]}` | Sample `{:target_spec, {:and, [:card, {:in_zone, :graveyard}]}}` |
| `return_dest` | `"your hand"`, `"the battlefield"` | `:hand \| :battlefield` | Closed table; sample `:hand` |
| `plural_subtype` | Pluralized permanent subtype (e.g. `"Gates"` -> `"Gate"`, invariant plurals `"Plains"` / `"Fish"` / `"Equipment"`, irregular plurals `"Mice"` -> `"Mouse"`) | `String.t()` | Validated strictly via closed `Preme.Subtypes.permanent_subtype?/1` (excludes `:planeswalker` fallback and spell subtypes); sample `"Gate"` |
| `choice_kind` (extended) | Adds `"color"` alongside `"creature type"` | `:creature_type \| :color` | Closed table; `As {SELF} enters, choose a color.` reuses `as_enters_choose` |
| `counter_kind` (extended) | Adds `"stash"` alongside `"+1/+1"`, `"stun"`, `"loyalty"`, `"fellowship"` | `String.t()` | Zero atom minting |
| `cost_list` (extended) | Adds `"Exile {SELF} from your graveyard"` (`{:exile_from_graveyard, :self}`), `"Sacrifice another creature"` (`{:sacrifice, {:and, [:permanent, {:type, :creature}, :other, {:controller, :you}]}, 1}`), `"Remove {n:plural_number} {k:counter_kind} counters from {SELF}"` (`{:remove_counters, :self, k, n}`) | `[cost_element()]` | Uses `plural_number` before `"counters"`; still rejects unknown elements and duplicates |
| `permanent_trigger_filter` (extended) | Adds subtype-based permanent triggers (`"a {st} you control"`, e.g. `"a Gate you control"`, validated strictly via `Preme.Subtypes.permanent_subtype?/1`) | `{:predicate, Predicate.t()}` | Rejects unknown words and spell subtypes; zero atom minting |

### 13.3 New Templates (`abilities.yaml`, `prefixes.yaml`, `clauses.yaml`, `subjects.yaml`) & IR Additions

- **`abilities.yaml`:**
  - `affinity_for_subtype`: `"Affinity for {st:plural_subtype}"` -> `%{kind: :cost_reduction, amount: {:count, {:objects_in, :battlefield, {:and, [:permanent, {:subtype, "$st"}, {:controller, :you}]}}}}` (CR 702.41a, `Gate Colossus`).
  - `static_must_attack`: `"{target:static_singular} attacks each combat if able."` -> `[{:rule, :must_attack}]` (`Flamewake Phoenix`).
  - `static_cant_be_blocked_by_power_lte`: `"{target:static_singular} can't be blocked by creatures with power {n:pos_number} or less."` -> `[{:rule, {:cant_be_blocked_by, {:stat_cmp, :power, :lte, "$n"}}}]` (`Gate Colossus`).
  - `cda_pt_opponents_graveyards`: `[graveyard count defines both stats]` -> `%{kind: :static, filter: :self, modifications: [{:layer7a, {:set_pt_cda, {:count, {:objects_in, :opponents_graveyards, :card}}}}]}` (`Consuming Aberration`, CR 113.6a / 604.3).
  - `cast_from_gy_remove_counters`: `[remove counters to cast from graveyard {n:plural_number}]` -> `%{kind: :cast_permission, from: :your_graveyard, additional_cost: [{:remove_counters_among, {:and, [:permanent, {:type, :creature}, {:controller, :you}]}, "$n"}]}` (`Quilled Greatwurm`, CR 113.6f).
  - `static_play_each_perm_type_from_gy`: `[per-turn land and spell permission]` -> `%{kind: :static, filter: {:player, :you}, condition: :during_your_turn, modifications: [{:rule, {:play_permission, %{from: :your_graveyard, allow_lands?: true, filter: :permanent_card, per_permanent_type_per_turn?: true, mana_of_any_type?: false}}}]}` (`Muldrotha`).
  - `static_play_exiled_not_owned_with_counter`: `[play cards owned by others on your turn {k:counter_kind}]` -> `%{kind: :static, filter: {:player, :you}, condition: :during_your_turn, modifications: [{:rule, {:play_permission, %{from: :exile, allow_lands?: true, filter: {:and, [:card, {:not, {:owner, :you}}, {:has_counter, "$k"}]}, per_permanent_type_per_turn?: false, mana_of_any_type?: true}}}]}` (`Tinybones`).
- **`prefixes.yaml`:** `trigger_cast_spell` / `trigger_cast_spell_during` (generalized spell-cast prefixes), `trigger_self_becomes_tapped` (`"Whenever {SELF} becomes tapped, "` -> `event: :becomes_tapped, filter: :self`), `trigger_permanent_deals_combat_damage_during` (`"Whenever {who:permanent_trigger_filter} deals combat damage {turn:turn_timing}, "` -> `event: {:damage, {:combat, :any}}, filter: "$who", during: "$turn"`), `trigger_opponent_discards_card` (`"Whenever an opponent discards a card, "` -> `event: :discards_card, filter: :opponent`), and `trigger_your_beginning_of_combat_if` (`"At the beginning of combat on your turn, {cond:if_condition}, "` -> `event: {:step_begins, :beginning_of_combat}, filter: :controller, condition: "$cond"`).
- **`clauses.yaml`:** `return_from_gy` / `return_from_gy_tapped`, `exile_gy_cards` (`"Exile {target:gy_exile_subject}."`), `put_self_from_gy_top_library`, `tap_object` (`"Tap {target:object_subject}."`), `modify_pt_and_keywords_plural_duration` (`Balmor`), `may_pay_mana_return_self_from_gy` (`Flamewake Phoenix`), `player_loses_life_unless_discards` (`Painful Quandary`, CR 118.12a), `each_player_sac_and_may_return_another` (`Deadly Brew`), `exile_and_return_next_end_step` (`Kykar` mode 1), `create_x_tokens_spell_mv_haste_eot` (`Ovika`), `put_counter_per_spell_color` (`Ramos`), `copy_spell_per_prior_cast_new_targets` (`Thousand-Year Storm`), `reveal_until_land_to_graveyard` (`Consuming Aberration`), `put_that_many_counters` (`Quilled Greatwurm`), and `exile_from_their_gy_with_counter` (`Tinybones` L1).
- **New IR operations & types (`Preme.IR.Op`, `Eval`, `Validator`, `Loader`):**
  - `ability`: adds `kind: :cast_permission`. `cost_element`: adds `{:exile_from_graveyard, :self}`, `{:remove_counters, :self, String.t(), pos_integer()}`, `{:remove_counters_among, Predicate.t(), pos_integer()}`.
  - `modification`: adds `{:layer7a, {:set_pt_cda, value_expr}}`, `{:rule, :must_attack}`, `{:rule, {:cant_be_blocked_by, Predicate.t()}}`, `{:rule, {:play_permission, map()}}`. `replacement_transform` supports `[{:choose, :creature_type | :color}]`.
  - `Predicate`: adds `{:in_zone, :graveyard | :your_graveyard | :exile}`, `:permanent_card`, `{:owner, :you | :opponent}`, `{:color, {:chosen, :color}}`, `{:targets_object, :self}`, `{:mana_value_cmp, cmp_op, integer() | {:source_stat, :power}}`.
  - `SubjectExpr`: adds `{:objects_in, :opponents_graveyards, Predicate.t()}`, `{:created_tokens, {:var, atom()}}`, `{:tracked, non_neg_integer()}`. `ValueExpr`: adds `{:object_stat, :mana_value | :color_count, subject_expr}`, `:triggering_damage_amount`, `{:spells_cast_before_this_turn, subject_expr, Predicate.t()}`. `CondExpr`: adds `{:moved_matches?, {:var, atom()}, Predicate.t(), :before | :after}`, `{:player_sacrificed?, {:var, atom()}, subject_expr}`.
  - `trigger_event`: adds `:becomes_tapped`, `{:damage, {:combat, :any}}`, `:discards_card`, `{:step_begins, :beginning_of_combat}` (plus optional `caster`, `during` fields).
  - `atomic_op`: adds `{:tap, subject_expr}`, `{:choose_and_move, subject_expr, :your_graveyard, Predicate.t(), zone_dest, map()}`, `{:reveal_until_and_move, subject_expr, Predicate.t(), :graveyard}`; extends `{:move_zone, subj, :hand | :graveyard | :exile | :battlefield | :library, opts}`, `{:copy_spell, subj, %{optional(:count) => value_expr, optional(:new_targets?) => boolean()}}`, `{:may_pay_cost, subj, cost_list, {:reflexive_trigger, body} | %{if_paid: op, if_not_paid: op}}`, and `{:create_delayed_trigger, ...}` with `event: {:step_begins, :end_step}` + `tracked_var: atom()`. `Characteristics.mana_ability?/1` adds `:reveal_until_and_move` to `@library_ops`.
  - **Contextual trigger-referent validation (`Preme.IR.Validator`):** `validate_trigger_referents/3` gates `:triggering_damage_amount` strictly to `{:damage, {:combat, :any}}` / `{:damage, {:combat, :player}}` triggers and `{:spells_cast_before_this_turn, ...}` strictly to `:cast_spell` triggers, rejecting them (along with `:triggering_object` / `:triggering_player`) across non-matching triggers, spells, activated abilities, `static.modifications`, `cost_reduction.amount`, `replacement.replace_with`, and reflexive triggers.

---

## 14. Batch 10 Extensions: Long Tail (Part 1)

Library version bumps to `"0.10.0"` (`templates/manifest.yaml`), keeping all §7 invariants intact (zero card names, exact slot usage, zero ambiguity across all 517 Foundations cards, 30 tokens, and 2 emblems). Engine mechanics are in `docs/CORE.md` §16.

### 14.1 Generalization Patterns, Normalizer & Matcher Extensions

- **Quoted grantor self-reference (`Preme.Templates.Normalizer`):** Inside double-quoted text (`"..."`) on an ability (e.g. `Equipped creature has "{2}, Tap Sample Tool: Put a marker on Sample Tool."`), `Normalizer` rewrites occurrences of the owning card's name (and short legend name) to `{GRANTOR}` (distinct from `{SELF}`, which remains the creature that has the granted ability). This eliminates card names from quoted granted abilities without losing grantor identity (CR 201.5a).
- **Trailing trigger limit & modal header (`Preme.Templates.Matcher`):**
  - Strip trailing `" This ability triggers only once each turn."` on triggered abilities (`Exemplar of Light`), setting `max_triggers_per_turn: 1`.
  - Recognize `"choose one that hasn't been chosen —"` in modal headers (`Demonic Pact`), setting `mode_count: 1, unique_modes_per_object?: true`.
  - Generalized damage-source subject `"It"` at the start of an activated/triggered effect (`Fanatical Firebrand`: `"It deals 1 damage to any target."`) binds to `:self` in the existing damage clause family.
  - Reuse `"Morbid"` stripping already in `AbilityWords` (`Tragic Banshee`) and plural/singular static keyword templates (`"Creatures you control have {kw:keyword}."`, `Garruk's Uprising` L2).
- **Generalized clause families (never per-card):**
  - **Linked exile:** `"Exile {target:object_subject} until {SELF} leaves the battlefield."` covers both `Banishing Light` (1 target) and `Prayer of Binding` (up to 1 target + separate `"You gain 2 life."` sentence).
  - **Token copies with exceptions:** `"Create a token that's a copy of {target:object_subject}, except {exc:copy_exceptions}."` covers `Electroduplicate`, `Chandra` +1, and `Abyssal Harvester` (`"it"` -> `:var` from the preceding exile sentence).
  - **Divided damage / counters:** `"{SELF} deals {n:pos_number} damage divided as you choose among {target:divide_targets}."` (`Chandra` -4) and `"Distribute {n:pos_number} {kind:counter_kind} counters among {target:divide_targets}"` (`Biogenic Upgrade`). Template IR writes `["divided", "$target", "$n"]` so `"$n"` satisfies `Checker` #4 (exact slot usage), and `Matcher` lowers it to `TargetSpec.divide: n` + `{:divided, slot_id}`.

### 14.2 New & Extended Slot Types (`Preme.Templates.Slots`)

| Slot type | Accepted text | Parsed IR value | Validation / Checker sample |
| --- | --- | --- | --- |
| `copy_exceptions` | `"it has {kw:keyword} and \"{ab:triggered_ability}\""`, `"it's a {st:creature_type} in addition to its other types"` | `%{add_subtypes, add_keywords, add_abilities}` | Composes existing `keyword`, `creature_type`, and nested `triggered_ability` (replacing `"this token"` with `{SELF}`); sample `%{add_subtypes: ["Nightmare"]}` |
| `divide_targets` | `"any number of target creatures and/or planeswalkers"`, `"one, two, or three target creatures"` | `{:target_spec, Predicate.t(), count}` (with `divide` attached by `Matcher` from `["divided", "$target", "$n"]`) | Closed filter table + bounded range; sample `{:target_spec, {:and, [:permanent, {:type, :creature}]}, {:range, 1, 3}}` |
| `mana_restriction` | `"an {st:creature_type} spell"`, `"a {st:creature_type} spell"`, `"a creature spell"` | `Predicate.t()` (`{:and, [:spell, ...]}`) | Subtypes checked via `CreatureTypes`; sample `{:and, [:spell, {:subtype, "Angel"}]}` |
| `granted_ability` (extended) | Existing Batch 7 quoted activated abilities plus quoted activated abilities containing `{GRANTOR}` (appending `"."` only if not already ending with `"."`) | `ability()` (`kind: :activated`) | Compiled recursively through the same template library; preserves Batch 7 non-`{GRANTOR}` abilities |
| `cast_player` (extended) | Adds `"a player casts"` (`Kaito Emblem`) alongside `"you cast"`, `"an opponent casts"` | `:you \| :opponent \| :any` | Closed table; sample `:any` |
| `counter_kind` (extended) | Adds `"bait"`, `"poison"` alongside `"+1/+1"`, `"stun"`, `"loyalty"`, `"fellowship"`, `"stash"` | `String.t()` | Closed table, zero atom minting |
| `cost_list` (extended) | Adds `"Tap {GRANTOR}"` (`{:tap_object, :grantor}`) and `"Return {SELF} to its owner's hand"` (`{:return_to_hand, :self}`) | `[cost_element()]` | Rejects unknown elements and duplicates |
| `permanent_trigger_filter` (extended) | Adds power/keyword/non-subtype qualifiers (`"a creature you control with power {n} or greater"`, `"another creature you control with power {n} or less"`, `"a creature you control with {kw}"`, `"another non-{st} creature you control"`, `"{SELF} or another creature you control"`) — keeping `"equipped creature"` in `attached_creature_subject` | `{:predicate, Predicate.t()}` (`{:or, [:self, ...]}` for `"{SELF} or ..."`) | Validated strictly via `CreatureTypes` / `keywords`; zero ambiguity with `trigger_attached_combat_damage_player` |
| `gy_exile_subject` (extended) | Adds `[recently milled or discarded creature target]` | `{:target_spec, {:and, [:card, {:type, :creature}, {:in_zone, :graveyard}, :put_in_graveyard_this_turn]}}` | Reuses `subjects.yaml` `gy_exile` domain |

### 14.3 New Templates & IR Additions (`Preme.IR.Op`, `Validator`, `Loader`)

- **Parameterized keywords (`Matcher` Stage 1 / `abilities.yaml`, keeping `keywords.yaml` flat):** `"Protection from <all>"` parses in Stage 1's parameterized-keyword matcher to `{:protection, :everything}`; `"Crew {n:pos_number}"` parses in `abilities.yaml` (matching `Equip`) to `%{kind: :keyword, keywords: [{:crew, "$n"}]}`.
- **`abilities.yaml`:**
  - `static_plural_have_keyword` (`"Creatures you control have {kw:keyword}."`), `static_equipped_has_ability` (`"Equipped creature has \"{ab:granted_ability}\"."`), `static_cant_lose_opponents_cant_win` (`Herald`), `static_cast_as_flash` (`High Fae Trickster`), `static_extra_land_play` (`Loot` L1), `static_self_cant_be_countered` / `static_spells_cant_be_countered` (`Sphinx`), `static_look_top_library` / `static_cast_creatures_top_library` / `static_spend_any_mana_creatures` (`Vizier`), `cost_reduction_gy_cards` (`Tolarian Terror`), `enters_with_x_counters` (`Wildwood Scourge`), `enters_with_additional_counter_per_subtype` (`Giada` L2), and `replace_gy_reveal_shuffle` (`Darksteel Colossus`, `Progenitus`).
- **`prefixes.yaml`:** `trigger_permanent_combat_damage_player` (`"Whenever {who:permanent_trigger_filter} deals combat damage to a player, "`, for `Fynn` L2 and `Kaito` L1), `trigger_counters_put_on_self_by_you` (`"Whenever you put one or more {k:counter_kind} counters on {SELF}, "`), `trigger_counters_put_on_other` (`"Whenever one or more {k:counter_kind} counters are put on {who:permanent_trigger_filter}, "`), `trigger_equipped_becomes_untapped` (`"Whenever {who:attached_creature_subject} becomes untapped, "`), and `trigger_your_beginning_of_combat` (`"At the beginning of combat on your turn, "`).
- **`clauses.yaml` & `subjects.yaml`:** `exile_until_self_leaves`, `exile_and_return_next_end_step_under_your_control`, `create_copy_token_except`, `exile_all_other_subtype_tokens_you_control`, `deal_damage_equal_to_power` (`Bite Down`), `deal_damage_divided`, `distribute_and_double_counters` (`Biogenic Upgrade`), `double_each_kind_of_counter` (`Zimone`), `each_opponent_loses_x_gain_lost` (`Exsanguinate`), `opponent_sacs_gain_toughness` (`Tribute to Hunger`), `player_gets_counters` (`Fynn`), `win_game` / `lose_game` (`Maze's End`, `Demonic Pact`), `add_restricted_mana` (`Giada`), `add_mana_exile_top_play_one` (`Chandra` +2), `cast_target_subtype_from_gy_this_turn` (`Zul Ashur`), `search_basic_land_reveal_shuffle_top` (`Campus Guide`), `reveal_top_x_put_permanents_mv_lte_x_rest_gy` (`Genesis Wave`), `look_top_n_reveal_creature_mv_lte_lands_rest_bottom` (`Loot` L2), `mill_then_return_from_gy` (`Inspiration from Beyond`), `draw_per_distinct_mv` (`Lunar Insight`), `search_subtype_battlefield_win_if_distinct` (`Maze's End`), `may_pay_mana_draw` (`Mentor of the Meek`), `remove_counter_if_you_do_create_token` (`Fishing Pole`), `cant_be_blocked_this_turn` (`Kaito` +1), `get_triggered_emblem` (`Kaito` -9), `morbid_modify_pt_eot` (`Tragic Banshee`), `each_opponent_keep_per_type_sac_rest` (`Liliana` -9), plus `subjects.yaml` entries for `"up to {n} other target creatures you control"`, `"another target creature you own"`, `"up to two target creatures and/or artifacts you control"`, `"target creature or planeswalker you don't control"`, `"target nonland permanent an opponent controls"`, `"up to one target nonland permanent an opponent controls"`.
- **New IR operations & types (`Preme.IR.Op`, `Validator`):**
  - `keyword_entry`: `{:crew, pos_integer()}`, `{:protection, :everything}`. `cost_element`: `{:tap_creatures_total_power, pos_integer()}`, `{:tap_object, :grantor}`, `{:return_to_hand, :self}`.
  - `modification`: `{:rule, :cant_lose | :cant_win | :cant_be_countered | {:cant_be_countered_filter, Predicate.t()} | {:conditional_flash, Predicate.t()} | {:extra_land_plays, pos_integer()} | {:look_top_of_library, :you} | {:spend_any_mana, Predicate.t()}}`. `replacement_modification`: `{:redirect, :owner_library, %{reveal?: boolean(), shuffle?: boolean()}}`. `replacement_transform` supports `[{:counters, String.t(), value_expr()}]` (generalizing `pos_integer()`). `replacement_pattern`: `{:enters, Predicate.t()}`.
  - `Predicate`: `:put_in_graveyard_this_turn` (reusing existing `:token` and `{:not, {:subtype, st}}`). `SubjectExpr`: `:grantor`, `{:exclude_var, subject_expr(), {:var, atom()}}`. `ValueExpr`: `{:divided, TargetSpec.slot_id()}`, `{:sum_life_lost, {:var, atom()}}`, `{:sum_moved_stat, {:var, atom()}, :power | :toughness}`, `{:count_distinct, :mana_value | :name, subject_expr()}`. `token_spec`: `{:copy_of, subject_expr(), map()}`.
  - `trigger_event`: `:counters_put`, `:becomes_untapped` (plus optional `by_you?: boolean()`, `counter_kind: String.t()`, `max_triggers_per_turn: pos_integer()`, `unique_modes_per_object?: boolean()`).
  - `atomic_op`: `{:exile_until, subject_expr(), {:leaves_battlefield, :self}}`, `{:win_game, subject_expr()}`, `{:lose_game, subject_expr()}`, `{:modify_player_counters, :add | :remove, subject_expr(), String.t(), value_expr()}`, `{:remove_counter_if_you_do, subject_expr(), String.t(), pos_integer(), t()}`, `{:choose_keep_per_type_and_sacrifice, subject_expr()}`, `{:grant_play_permission, subject_expr(), subject_expr(), map()}`; extends `{:add_mana, mana_spec(), value_expr(), map()}` (restricted mana), `{:double_counters, subject_expr(), String.t() | :each}`. `Validator` ensures `:grantor` appears only inside granted abilities and `{:divided, slot_id}` references a declared `divide != nil` target slot.

### 14.4 Batch 10 Audit Hardening (`v0.10.1`)

Library version bumps to `"0.10.1"` (`templates/manifest.yaml`) with stricter domain, slot, normalization, and checker invariants (still matching 354/517 Foundations cards, 30/30 tokens, 2/2 emblems with zero ambiguity):

- **Quoted self-grants vs `{GRANTOR}` (`Normalizer`, `Matcher`, `Validator`):** `Normalizer` inspects the lead-in before each quoted span so self-granting abilities (`"{SELF} ... gains \"...\""` without intervening `except`/`token`/`copy`/`target`) rewrite the card's own name to `{SELF}` (CR 201.5), while other-object grants rewrite to `{GRANTOR}` (CR 201.5a). `Validator.validate_ability/2` and `Matcher` thread `allow_grantor?: true` through all grantable permanent ability kinds (`:activated`, `:triggered`, `:static`, `:static_group`, `:keyword`, `:replacement`, `:prevention`).
- **Anaphoric `"it"` guard (`Matcher.introduces_object_op?/1`):** Extended to include `:search_library`, `:look_top_and_pick`, `:choose_and_move`, `:exile_top`, `:reveal_until_and_move`, `:cast_from_objects`, `:copy_spell`, `:choose_and_sacrifice`, and recursion through `:let`, `:let_objects`, and `:may_pay_cost`.
- **Slot & subject-domain separation (`Slots`, `Loader`, `Checker`, `subjects.yaml`, `clauses.yaml`):**
  - Added `:divide_creature_targets` (`"one, two, or three target creatures"`) for `distribute_and_double_counters` alongside `{n:plural_number}` (preventing planeswalkers or singular `"1 counters"`).
  - Moved the three multi-target plural subjects out of singular `domain: "object"` into `domain: "multi_target_object"` (`:multi_target_object_subject`, paired with `put_counter_singular_multi` and `double_each_kind_of_counter_multi`).
  - Split mass `"each opponent's graveyard"` into `domain: "gy_exile_mass"` while `:gy_exile_single_subject` (singular `domain: "gy_exile"`) gates `exile_gy_copy_except_exile_other_tokens` and `:gy_exile_subject` covers both for `exile_gy_cards`.
  - `:copy_exceptions` normalizes self-nouns via `Normalizer.normalize_self_nouns/1` and restricts `add_abilities` (in both `Slots` and `Validator`) to grantable permanent ability kinds.
- **Checker hardening (`Preme.Templates.Checker`):** Enforces singular-only targets in `:object` and `:gy_exile`; normalizes forbidden card names and template strings by stripping apostrophes and replacing `-`/`_` with spaces so `snake_case` IDs cannot bypass card-name checks; and scans clause `targets`.

## 15. Batch 11 Extensions: Long Tail (Part 2)

### 15.1 Scope & Versioning

Library version bumps to `"0.11.0"` (`templates/manifest.yaml`), matching all 40 Batch 11 Foundations cards (bringing Foundations coverage to 394/517 cards) via general, reusable templates with zero card names in `templates/` or `lib/` (D18). Several Batch 11 clauses already match under Batches 1–10 (`static_must_attack`, `cant_be_blocked_duration`, `kicker_ability`, `Threshold`/`Landfall` in `AbilityWords`, and `look_top_and_pick` with `rest_destination: :bottom_random`).

### 15.2 New & Extended Slot Types (`Preme.Templates.Slots`)

| Slot type | Accepted text | Parsed IR value | Validation / Checker sample |
| --- | --- | --- | --- |
| `plural_subtype` | Plural creature/permanent subtypes (`"Walls"`, `"Vampires"`, `"Elves"`, `"Gates"`) | Singular `String.t()` (`"Wall"`, `"Vampire"`, `"Elf"`, `"Gate"`) | Singularized & checked against `CreatureTypes` / `Subtypes`; sample `"Wall"` |
| `permanent_subtype` | Singular permanent subtypes (`"Gate"`, `"Elf"`, `"Forest"`, etc.) | `String.t()` | Checked against `Subtypes.permanent_subtypes/0`; sample `"Gate"` |
| `subtype_list` | 1–3 space-separated creature types (`"Human Faerie Detective"`, `"Human Faerie Rogue"`) | `[String.t()]` | Every token validated in `CreatureTypes`; sample `["Human", "Faerie", "Detective"]` |
| `token_ability` | `"\"<token blocking restriction>\""` | `[ability()]` (`[%{kind: :static, filter: :self, modifications: [{:rule, :cant_block}]}]`) | Closed table / recursive static parse; sample `[%{kind: :static, ...}]` |
| `counter_kind` (extended) | Adds `"revival"` alongside existing counter kinds | `String.t()` | Closed table, zero atom minting |
| `static_condition` (extended) | Adds `"there are {n} or more cards in your graveyard"` (English number words or digits) alongside existing `"you have {n} or more life"` (`{:cmp, :gte, {:life_total, :controller}, n}`) | `CondExpr` (`{:cmp, :gte, {:count, {:objects_in, :your_graveyard, :card}}, n}`) | Validated positive integer `n` |
| `static_singular` / `static_plural` (extended) | Adds `"Enchanted land"` (`{:and, [:attached, :permanent]}`), `"Other {st:creature_type} creatures you control"`, `"Attacking {st:plural_subtype} you control"`, `"creatures you control with {k:counter_kind} counters on them"` | `Predicate.t()` | Composes existing `creature_type`, `plural_subtype`, `counter_kind` |
| `granted_ability` (extended) | Extends quoted activated abilities to also accept quoted triggered abilities (`Kellan` line 1) | `ability()` (`kind: :activated \| :triggered`) | Compiled recursively through the template library |
| `cost_list` (extended) | Adds `"Exile {SELF}"` (`{:exile, :self}`) | `[cost_element()]` | Rejects unknown elements and duplicates |
| `permanent_trigger_filter` (extended) | Adds `"a creature an opponent controls"`, `"another nontoken creature"`, `"a {st:creature_type} you control"` | `{:predicate, Predicate.t()}` | Validated via `CreatureTypes`; zero overlap with existing filters |

### 15.3 New Templates (`abilities.yaml`, `prefixes.yaml`, `clauses.yaml`, `subjects.yaml`)

- **`abilities.yaml`:**
  - `static_no_max_hand_size` (`"<unlimited hand size>"`), `static_cant_be_blocked_by_subtype` (`"{target:static_singular} can't be blocked by {st:plural_subtype}."`), `static_opponents_creatures_enter_tapped` (`"<tapped entry for opposing creatures>"`), `static_as_long_as_keyword` / `static_as_long_as_pt_and_keyword` (threshold / life-total static grants), `static_during_your_turn_keyword_singular` / `_plural` (`"During your turn, {target} has/have {kw}."`), `static_power_cda_gy_instant_sorcery` (`[power from instant and sorcery count]`). Upgrade existing `static_plural_have_keyword` from `{kw:keyword}` to `{kws:keyword_list}` (no duplicate two-keyword template), and reuse `static_equipped_has_ability` (`"{target:static_singular} has \"{inner:granted_ability}\""`) for `"Enchanted land"` (no ambiguous duplicate).
  - `as_enters_look_hand_choose_name` (`[inspect opposing hand on entry]`), `static_chosen_name_cant_activate` (`"<chosen-name activation restriction with mana exception>"`), `enters_with_counters_if_cast` (`"{SELF} enters with {n:plural_number} {k:counter_kind} counters on it if you cast it."`), `conditional_flash_surcharge` (`"You may cast {SELF} as though it had flash if you pay {cost:mana_cost} more to cast it."`).
- **`prefixes.yaml`:**
  - `trigger_self_enters_or_attacks` (`"Whenever {SELF} enters or attacks, "`), `trigger_attack_with_n_or_more` (`"Whenever you attack with {n:plural_number} or more creatures, "`), `trigger_source_noncombat_damage_opponent` (`[noncombat damage from friendly source]`), `trigger_opponent_loses_life` (`"Whenever an opponent loses life, "`), `trigger_opponent_draws_card` (`"Whenever an opponent draws a card, "`), `trigger_self_dies_if_counter` (`"When {SELF} dies, if it had a {k:counter_kind} counter on it, "`).
- **`clauses.yaml` & `subjects.yaml`:**
  - `end_the_turn` (`"End the turn."`), `exile_self` (`"Exile {SELF}."`), `shuffle_gy_into_library` (`"Shuffle your graveyard into your library."`), `destroy_target_and_same_name` (`[destroy a target and matching permanents {target:object_subject}]`), `boost_pt_and_must_be_blocked_eot` (`[temporary group stat change {target:mass_singular_subject} {pt:pt_mod}]`), `deal_damage_create_tokens_excess` (damage + `:let` + create `excess` tokens), `draw_that_many_cards` / `gain_that_much_life` (trigger-amount draw/life), `gain_n_life_per_subtype` (`"you gain {n:pos_number} life for each {st:permanent_subtype} you control."`), `add_persistent_mana` (`[mana production with temporary retention {mana:mana_symbols}]`), `add_mana_per_subtype` (`"Add {mana:mana_symbols} for each {st:creature_type} you control."`).
  - `search_card_exile_linked_shuffle` (`"you may search your library for {filter:search_card_filter}, exile it, then shuffle."`), `may_put_linked_exiled_in_owners_hand` (`[optional return of exiled card to hand]`), `reveal_hand_choose_discard` (`"{victim:player_target} reveals their hand. You choose {filter:hand_card_filter} from it. That player discards that card."`), `look_top_reveal_creature_power_lte_rest_bottom` (`[inspect and select library cards {n:plural_number} {p:pos_number}]`), `draw_x_or_if_x_gte_10_instead` (shuffle GY, draw X, untap up to N lands, permanent no max hand size), `grant_flashback_until_eot` (`[grant flashback to a graveyard spell {target:gy_instant_sorcery_target}]`).
  - `if_subtype_become_subtypes_and_gain_ability` / `if_subtype_become_pt_subtypes_and_gain_keyword` (`Kellan` levels), `put_counter_each_creature_those_gain_keyword_eot` (`Felidar Retreat` mode 2), `return_self_next_end_step_one_fewer_counter` (`Nine-Lives Familiar` L2), `may_sacrifice_other_creature_if_you_do` (`Redcap` / `High-Society Hunter`), `may_pay_life_if_you_do` (`Crossway Troublemakers`), `destroy_land_both_may_search_basic` (`Demolition Field` L2), `create_tokens_with_ability` (`Redcap` L2).
  - `subjects.yaml`: `"land"` (`domain: "enchant"`), `"each player"` (`domain: "damageable"` and `domain: "player_singular"` for APNAP `"each player draws a card"`, CR 121.2c), `"each creature you control"` (`domain: "mass_singular"`), `"all attacking creatures"` (`domain: "mass_plural"`), `"target creature or enchantment"` (`domain: "object"`), `"target nonbasic land an opponent controls"` (`domain: "object"`), `"target instant or sorcery card in your graveyard"` (`domain: "gy_flashback"`).

### 15.4 New IR Operations & Validator Rules (`Preme.IR.Op`, `Preme.IR.Validator`)

- **Ability kind, costs & modifications:** `ability.kind: :conditional_flash_cost` (`%{cost: mana_cost}`); `cost_element`: `{:exile, :self}`; `modification`: `{:layer7a, {:set_cda_power, value_expr()}}`, `{:layer6, {:grant_ability, %{kind: :flashback, cost: :card_mana_cost}}}`, `{:rule, :must_be_blocked | {:set_max_hand_size, :infinity} | {:block_non_mana_activated_abilities, {:chosen, :card_name}}}`; `replacement_modification`: `{:look_hand_and_choose_name, Predicate.t()}` (as-enters choice).
- **Triggers, predicates, subjects, values, conditions:** `trigger_event`: `{:attacks_with_count, pos_integer()}`, `{:damage, {:noncombat, :opponent}}`, `:life_lost`, `:draws_card`, `{:any_of, [trigger_event()]}`. `Predicate`: `:attacking`, `{:same_object, subject_expr()}`, `{:same_name_as, subject_expr()}`. `SubjectExpr`: `{:linked_exiled, :self}`, `{:controller_of, subject_expr()}`. `ValueExpr`: `{:sum_excess_damage, {:var, atom()}}`, `:triggering_damage_amount`, `:triggering_life_amount`, `{:lki_counter_count, :self, String.t()}`, `{:max, value_expr(), value_expr()}`, `{:sub, value_expr(), value_expr()}`. `CondExpr`: `:was_cast`, `{:lki_matches, :self, Predicate.t()}` (reusing existing `:during_your_turn` and `{:life_total, :controller}`).
- **Atomic ops & `Validator`:** `:end_turn`, `{:reveal_hand_and_choose_discard, subject_expr(), subject_expr(), Predicate.t()}`, `{:shuffle_zone_into_library, subject_expr(), :your_graveyard}`, `{:choose_and_untap, subject_expr(), Predicate.t(), {:up_to, pos_integer()}}`, `{:let_int, atom(), value_expr(), t()}`; extends `:add_mana` opts with `persist_until_eot?: boolean()`, `:search_library` opts with `link_to_source?: boolean()`, `:may_pay_cost` with `{:pay_life, pos_integer()}` and `{:sacrifice, Predicate.t()}`, and `TokenSpec` with `abilities: [ability()]`. `Validator` verifies `:triggering_damage_amount` only on damage triggers, `:triggering_life_amount` only on `:life_gained`/`:life_lost` triggers, `:was_cast` only on ETB replacements, `:card_mana_cost` only on Layer 6 `:flashback` grants, and `link_to_source?: true` only with `destination: :exile`. `Characteristics.@library_ops` includes `:shuffle_zone_into_library`, and `Op.reachable_ops/1` traverses `:let_int`.

---

## 16. Batch 12 Extensions: Long Tail (Part 3)

### 16.1 Scope, Versioning & Generalization Patterns

Library version bumps to `"0.12.0"` (`templates/manifest.yaml`), matching all 40 Batch 12 Foundations cards with zero card names in `templates/` or `lib/` and zero ambiguity across all 517 cards, 30 tokens, and 2 emblems (§7). Engine rules are in `docs/CORE.md` §18.

- **One clause per mechanic:** Two exact untap-prohibition templates (`"{SELF} doesn't untap during your untap step."` and `"{who:static_singular} doesn't untap during its controller's untap step."`) cover `Slumbering Cerberus` and `Starlight Snare` without conflating `"your"` (CR 109.5) and `"its controller's"` or leaving an unused slot (D18 #5); `search_library` templates parameterize filter, count, reveal, and destination across all six search cards; `{:fight, a, b}` serves `Affectionate Indrik` and `Primal Might` alongside `Bushwhack`; `"{who} discards their hand"` serves `Myojin` and `Dragon Mage`; `"you may sacrifice {what}. If you do, {body}"` generalizes Batch 11's sacrifice-if-you-do pattern to `Springbloom Druid`.
- **Matcher & anaphoric refinements (`Preme.Templates.Matcher`):**
  - Fix `creature_matching_filter?({:subtype, st})` to check `CreatureTypes.member?(st)` (so `{:subtype, "Equipment"}` is not treated as creature-compatible, letting `:that_creature` resolve unambiguously to `{:slot, :t1}` on `Fiery Annihilation`). Add anaphoric `"that permanent"` (unique preceding permanent target slot, `Feed the Swarm`), `{:anaphoric, :its_controller}` (`"its controller"` -> `{:controller_of, {:slot, slot_id}}` for the unique preceding object target slot, `Stroke of Midnight`), and leading `"Then "` on follow-up clauses (`Felling Blow`, `Primal Might`, `Ordeal of Nylea`).
  - Bare `"draws {n:plural_number} cards."` with `continuation_mode: "then_singular_player_only"` inherits the preceding player subject after `", then "` (`Dragon Mage`: `:each_player`); narrow the `"you may "` guard in `Matcher` from `not is_tuple(prev_mode)` to `not match?({:after_and_singular_player, _}, prev_mode)`.

### 16.2 New & Extended Slot Types (`Preme.Templates.Slots`)

| Slot type | Accepted text | Parsed IR value | Validation / Checker sample |
| --- | --- | --- | --- |
| `proper_name` (extended) | Capitalized proper names allowing interior lowercase title-case connectors (`of`, `the`, `and`, `in`, `on`, `to`, `for`, `from`, `a`, `an`, `at`, `by`) between capitalized words (e.g., `"Scion of the Deep"`, `"Hare Apparent"`) | `String.t()` | Zero card names in `templates/`; sample `"Proper Name"` |
| `counter_kind` (extended) | Adds `"incubation"`, `"page"`, `"divinity"`, `"soul"` (generalizing `self_condition`'s counter regex to `@counter_kind_set`) | `String.t()` | Closed table, zero atom minting |
| `cost_list` (extended) | Adds `"Put {n:singular_one} {k:counter_kind} counter on {SELF}"`, `"Remove {n:singular_one} {k:counter_kind} counter from {SELF}"`, `"Sacrifice a creature"` | `[cost_element()]` (`{:add_counters, :self, k, 1}`, `{:remove_counters, :self, k, 1}`, `{:sacrifice, creature_pred, 1}`) | Rejects unknown elements and duplicates |
| `if_condition` (extended) | Adds `"if you've gained {n:pos_number} or more life this turn"`, `"if there are {n:pos_number} or more cards in your graveyard"` | `CondExpr` (`{:cmp, :gte, {:life_gained_this_turn, :controller}, n}`, `{:cmp, :gte, {:count, {:objects_in, :your_graveyard, :card}}, n}`) | Reused across triggers and cost reductions |
| `while_condition` | `"you control a creature with power {n:pos_number} or greater"` | `CondExpr` (`{:exists, {:objects_in, :battlefield, {:and, [:permanent, {:type, :creature}, {:controller, :you}, {:stat_cmp, :power, :gte, n}]}}}`) | Used with trigger-time-only `trigger_condition` (non-intervening-`if`, CR 603.4) |
| `self_condition` (extended) | Adds `"has {n:singular_one} {k:counter_kind} counter on it"` (kept in `self_condition`, never `static_condition`, so non-`{SELF}` templates cannot misbind `"it"` to `:self`) | `{:cmp, :gte, {:object_stat, {:counters, k}, :self}, 1}` | Validated against `@counter_kind_set`; supports `"a"` / `"an"` |
| `dynamic_value` (extended) | Adds `"the amount of life you gained this turn"`, `"the greatest power among other creatures you control"`, `"the number of other creatures you control named {name:proper_name}"` | `{:life_gained_this_turn, :controller}`, `{:max_stat, :power, ...}`, `{:count, {:objects_in, :battlefield, {:and, [..., {:name, name}]}}}` | Closed pattern list |
| `for_each_value` (extended) | Adds `"each attacking {st:creature_type} you control"` | `{:count, {:objects_in, :battlefield, {:and, [:permanent, {:subtype, st}, {:controller, :you}, :attacking]}}}` | Validated via `CreatureTypes` |
| `card_filter` (extended) | Bare phrase only (§11.2 invariant): adds `"land"` | `{:type, :land}` | Preserves bare-phrase invariant across all templates |
| `search_card_filter` | Singular card-noun phrase: `"instant or sorcery card with mana value {n:pos_number}"` | `{:and, [{:or, [{:type, :instant}, {:type, :sorcery}]}, {:mana_value_eq, n}]}` | Distinct from bare `card_filter` and plural filters |
| `sac_permanent_filter` | `"a land"`, `"another creature"` | `Predicate.t()` | Closed table; sample `{:and, [:permanent, {:type, :land}, {:controller, :you}]}` |
| `dynamic_pt_mod` | `"+X/+X"` (alongside signed `pt_mod`) | `{:x, :x}` | Closed table; sample `{:x, :x}` |

### 16.3 New Templates (`abilities.yaml`, `prefixes.yaml`, `clauses.yaml`, `subjects.yaml`)

- **`abilities.yaml`:** `static_players_cant_gain_life` (`"<life gain prohibition>"`), `static_self_doesnt_untap_in_untap_step` (`"{SELF} doesn't untap during your untap step."`), `static_doesnt_untap_in_untap_step` (`"{who:static_singular} doesn't untap during its controller's untap step."`), `opening_hand_begin_battlefield` (`[opening-hand deployment]`), `enters_with_counter_if_cast_from_hand` (`"{SELF} enters with {n:singular_one} {k:counter_kind} counter on it if you cast it from your hand."`), `enters_with_x_counters_where_x` (`"{SELF} enters with X {k:counter_kind} counters on it, where X is {val:dynamic_value}."`), `static_self_has_keyword_as_long_as` (`"{SELF} has {kw:keyword} as long as it {cond:self_condition}."`), `deck_any_number_named` (`"A deck can have any number of cards named {name:proper_name}."`).
- **`prefixes.yaml`:** `trigger_self_attacks_while` (`"Whenever {SELF} attacks while {cond:while_condition}, "` -> `trigger_condition`, not intervening-`if`), `trigger_self_attacks_if` (`"Whenever {SELF} attacks, {cond:if_condition}, "`), `trigger_attached_attacks` (`"Whenever {who:attached_creature_subject} attacks, "`), `trigger_you_draw_card` (`"Whenever you draw a card, "`), `trigger_you_sacrifice_self` (`"When you sacrifice {SELF}, "`), `trigger_any_step_begins_if` (`"At the beginning of each {step:step_name}, {cond:if_condition}, "`), `trigger_state_counters_gte` (`"When there are {n:pos_number} or more {k:counter_kind} counters on {SELF}, "` -> `event: :state_trigger, trigger_condition: ...`).
- **`clauses.yaml` & `subjects.yaml`:** `deal_damage_primary_and_up_to_other_targets` (`Drakuseth`), `may_have_fight` (`Affectionate Indrik`), `modify_pt_x_duration` (`Primal Might`), `player_loses_life_equal_to_object_mv` (`Feed the Swarm`), `player_loses_x_life_where_x` (`Midnight Snack`), `player_loses_life_equal_to_counters` (`Ravenous Amulet`), `if_player_exact_life_deal_damage` (`Hidetsugu's Second Rite`), `gain_n_life_for_each` (`Dwynen`), `draw_if_attacking_otherwise_deal_damage` (`Garna`), `create_named_legendary_creature_token` (`Kiora`), `create_tokens_equal_to_dynamic` (`Hare Apparent`), `its_controller_creates_token` (`Stroke of Midnight`), `exile_self_if_you_do_gain_life` (`Mazemind Tome`), `player_discards_hand` (`Myojin`, `Dragon Mage`), `then_draws_cards_plural` (`Dragon Mage`), `reveal_until_card_to_hand_rest_bottom_random` (`Spinner of Souls`), `look_top_separate_piles_opponent_chooses` (`Curator of Destinies`), `owner_puts_top_or_bottom_library` (`Uncharted Voyage`), `add_mana_spell_gains_keyword_duration` (`Carnelian Orb`), `search_library_any_card_to_hand` (`Rune-Scarred Demon`), `search_library_reveal_hand` (`Expedition Map`), `search_library_singular_filter_reveal_hand` (`Micromancer`), `search_library_basic_or_subtype_bf_tapped` (`"Search your library for up to {n:plural_number} basic land cards and/or {st:permanent_subtype} cards, ..."`, `Circuitous Route`), `may_sacrifice_perm_if_you_do_search` (`Springbloom Druid`), `put_x_counters_where_x_self_power` (`Halana and Alena`), `then_if_counters_gte_sacrifice_self` (`Ordeal of Nylea`), `draw_cards_equal_to_self_power` (`Prime Speaker Zegana`), `put_gy_mass_onto_battlefield_under_your_control` (`Rise of the Dark Realms`). New `subjects.yaml` entries: `"target permanent"`, `"target creature or enchantment an opponent controls"`, `"another target creature you control"`, `"up to one target creature you don't control"`, `"up to one target Equipment attached to that creature"`, `"target artifact or enchantment that player controls"`, `"target opponent"`, `"all creature cards from all graveyards"` (`gy_mass`).

### 16.4 New IR Operations & Validator Rules (`Preme.IR.Op`, `Preme.IR.Validator`)

- **Abilities, costs & modifications:** `ability.kind: :opening_hand` (`%{action: :begin_on_battlefield}`), `ability.kind: :deck_rule` (`%{rule: {:any_number_in_deck, String.t()}}`); `cost_element`: `{:add_counters, :self, String.t(), pos_integer()}`; `modification`: `{:rule, :cant_gain_life | :doesnt_untap_in_untap_step}`, `{:layer7c, {:modify_pt, {value_expr(), value_expr()}}}` (evaluated at registration).
- **Triggers, predicates, subjects, values & conditions:** `trigger_event`: `:state_trigger`, `:sacrificed` (plus optional `trigger_condition` on `:triggered`); `Predicate`: `{:not_in_slot, TargetSpec.slot_id()}`, `{:attached_to_slot, TargetSpec.slot_id()}`, `{:controller, :triggering_player}`, `{:name, String.t()}`; `SubjectExpr`: `{:objects_in, :all_graveyards, Predicate.t()}`; `ValueExpr`: `{:life_gained_this_turn, subject_expr()}`, `{:max_stat, :power | :toughness, subject_expr()}`; `CondExpr`: `:was_cast_from_hand`, `{:lki_matches, subject_expr(), Predicate.t()}` (generalized beyond `:self`), `{:cmp, :eq, ...}`.
- **Atomic ops & `Validator`:** `{:deal_damage_batch, [{subject_expr(), value_expr()}]}`, `{:discard_hand, subject_expr()}`, `{:look_top_and_pile_split, subject_expr(), subject_expr(), value_expr(), map()}`; extends `:reveal_until_and_move` with `%{match_dest, rest_dest}`, `:move_zone` to `:library` with `position: :owner_choice`, `:add_mana` opts with `on_spend_effect: %{filter, duration, modifications}`, and `{:custom, spec, kws}` token specs with optional `name` and `supertypes`. `Validator` verifies `{:not_in_slot, s}` / `{:attached_to_slot, s}` reference an earlier declared target slot, `{:controller, :triggering_player}` appears only on player-yielding triggers, `:was_cast_from_hand` only on ETB replacements, `:state_trigger` has a non-nil `trigger_condition`, and `Characteristics.@library_ops` includes `:look_top_and_pile_split`.

---

## 17. Batch 13 Extensions: Long Tail (Part 4)

### 17.1 Scope, Versioning & Generalization Patterns

Library version bumps to `"0.13.0"` (`templates/manifest.yaml`), matching all 40 Batch 13 Foundations cards (bringing coverage from 440/517 to 480+/517) with zero card names in `templates/` or `lib/` and zero ambiguity across all 517 cards, 30 tokens, and 2 emblems (§7). Engine rules are in `docs/CORE.md` §19.

- **One clause/subject family per mechanic (never per card):**
  - **Creature lords & static keywords:** Existing `static_plural_pt`, `static_plural_pt_keywords`, and `static_plural_have_keyword` already handle `"{target:static_plural} get {pt}"`, `"... and have {kws}"`, and `"... have {kws}"`. Adding generalized `static_plural` subjects (`"Other creatures you control"`, `"Other {c:color} creatures you control"`, `"Other {st:plural_subtype} you control"`, `"Creatures you control of the chosen color"`, and `"{a:plural_subtype} you control and other {b:plural_subtype} you control"`) covers `Wilt-Leaf Liege`, `Heraldic Banner`, `Death Baron`, `Dropkick Bomber` L1, `Arahbo` L1, `Lyra Dawnbringer`, `Aggressive Mammoth`, and `Corsair Captain` with zero duplicate ability templates.
  - **First-time-each-turn trigger prefix:** One generalized prefix family (`"Whenever you gain life for the first time each turn, "` and `[first life gain per turn]` -> `event: :life_gained, filter: :controller, first_time_each_turn?: true[, during: :your_turn]`) reuses Batch 8's `first_time_each_turn?` + Batch 9's `during` across `Vanguard Seraph` and `Cat Collector` (alongside Batch 8's `trigger_self_attacks_first_time`).
  - **Multi-alternative `"unless"` clause:** `"{who:player_singular_subject} loses {n:pos_number} life unless that player {a:unless_action} or {b:unless_action}."` compiles to `{:unless_player_acts, "$who", %{option: :lose_life, kind: :lose_life, amount: "$n"}, ["$a", "$b"]}` (`Perforating Artist`), parameterizing player, amount, and both alternatives.
  - **Trailing activation conditions (`Preme.Templates.Matcher`):** Alongside existing `" Activate only as a sorcery."` and `" Activate only once [each turn]."`, `Matcher` strips trailing `" Activate only during your turn."` (`activation_condition: :during_your_turn`, `Wishclaw Talisman`) and `" Activate only if {cond:activation_condition}."` (`Ayli` L3, `Cryptic Caves`).
  - **Granted trigger, anaphoric `"it"` & `"If you do"` wrappers (`Preme.Templates.Matcher`):** Existing `granted_ability` (Batch 11) compiles quoted `"When {SELF} dies, ..."` and `"When {SELF} deals combat damage, ..."` triggers recursively through the same prefix/clause library (`Fake Your Own Death`, `Undying Malice`, `Dropkick Bomber` L2). A sentence-level `"you may pay {cost:mana_cost}. If you do, {body}"` wrapper compiles single-sentence `body` in the **outer** target scope (unlike `"When you do, {body:reflexive_body}"`, CR 603.12) and rejects multi-sentence text after `"If you do, "` (CR 118.12 / 608.2c) so trailing conditional sentences or `"If you don't"`/`"Otherwise"` branches fail loudly rather than compiling unconditionally; obsolete `may_pay_mana_draw_card` and `may_pay_mana_return_self_from_gy` are removed from `clauses.yaml` so `Mentor of the Meek`, `Flamewake Phoenix`, and `Kalastria Highborn` all match uniquely (preserving `Characteristics.source_zones/1` `[:graveyard]` derivation through `:may_pay_cost`). `resolve_anaphora(:it, ...)` inspects prior outer-scope ops (`m_ctx.prior_ops`, skipping nested ability scopes and set-filter predicates): when prior ops reference `:self` (and not `:triggering_object`), `"it"` binds to `:self` (CR 201.5 / 608.2c); when both `:self` and `:triggering_object` appeared, or when a non-`:self` trigger filter itself mentions a distinct `{SELF}` (`{:targets_object, :self}` / `:dealt_damage_by_self_this_turn`) with no prior op disambiguating it, `"it"` fails loudly with `{:ambiguous_anaphora, :it}` (D18).

### 17.2 New & Extended Slot Types (`Preme.Templates.Slots`)

| Slot type | Accepted text | Parsed IR value | Validation / Checker sample |
| --- | --- | --- | --- |
| `activation_condition` | `"you control {n:pos_number} or more {what:plural_perm_noun}"`, `"you have at least {n:pos_number} life more than your starting life total"` | `CondExpr` | Reuses closed permanent-noun table (`creatures`, `lands`, etc.); sample `:during_your_turn` |
| `unless_action` | `"sacrifices a nonland permanent of their choice"`, `"sacrifices a creature of their choice"`, `"discards a card"` | `%{option: :sacrifice \| :discard, kind: :sacrifice \| :discard, filter: Predicate.t(), count: pos_integer()}` | Closed action table matching `SCENARIOS.md` `option` verbs; `sample_value/2` varies by `idx` (`:sacrifice`, `:discard`) so distinct-option validation passes |
| `plural_perm_noun` | `"creatures"`, `"lands"`, `"artifacts"`, `"enchantments"`, `"permanents"` | `Predicate.t()` (`{:and, [:permanent, {:type, t}]}` or `:permanent`) | Closed CR 205.2a table; sample `{:and, [:permanent, {:type, :creature}]}` |
| `sentence_duration` | `"Until end of turn"`, `"Until the end of your next turn"` | `:until_end_of_turn \| :until_end_of_your_next_turn` | Sentence-initial capitalized duration (keeping lowercase `duration` strict mid-sentence); sample `:until_end_of_your_next_turn` |
| `counter_kind` (extended) | Adds `"wish"` alongside existing counter kinds | `String.t()` | Closed table, zero atom minting |
| `duration` (extended) | Adds `"until the end of your next turn"` alongside `"until end of turn"` | `:until_end_of_turn \| :until_end_of_your_next_turn` | Closed lowercase duration atom table |
| `unless_condition` | `"you attacked this turn"` | `CondExpr` (`{:attacked_this_turn, :controller}`) | Bare condition after `"unless "` (negated by clause IR); sample `{:attacked_this_turn, :controller}` |
| `if_condition` (extended) | Adds `"if an opponent lost life this turn"`, `"if you control {n:pos_number} or more {what:plural_perm_noun}"` | `{:lost_life_this_turn, :each_opponent}`, `{:cmp, :gte, {:count, {:objects_in, :battlefield, ...}}, n}` | Shared across triggers and conditions |
| `dynamic_value` (extended) | Adds `"the number of creatures you control"`, `"the number of cards in your opponents' graveyards"` | `{:count, {:objects_in, :battlefield \| :opponents_graveyards, ...}}` | Unifies `Crusader of Odric` and `Consuming Aberration` under one CDA template |
| `for_each_value` (extended) | Adds `"each attacking creature"` | `{:count, {:objects_in, :battlefield, {:and, [:permanent, {:type, :creature}, :attacking]}}}` | Reused by `gain_n_life_for_each` (`Ancestor Dragon`) |
| `permanent_trigger_filter` (extended) | Adds `"another nontoken {st:creature_type} you control"`, `"{SELF} or another [nontoken ]{st:creature_type} you control"` | `{:predicate, Predicate.t()}` | Validated via `CreatureTypes`; covers `Lathliss`, `Arahbo`, `Kalastria Highborn` |
| `search_card_filter` (extended) | Moves indefinite article into the slot: `"an instant or sorcery card with mana value {n:pos_number}"`, `"a creature card with mana value {n:pos_number} or greater"` | `{:and, [:card, ...]}` | Updating `search_library_singular_filter_reveal_hand` to `"Search your library for {filter:search_card_filter}, ..."` covers both `Micromancer` and `Fierce Empath` |

### 17.3 New Templates (`abilities.yaml`, `prefixes.yaml`, `clauses.yaml`, `subjects.yaml`)

- **`abilities.yaml`:** `static_singular_pt_for_each_subtype` (`"{target:static_singular} gets {pt:pt_mod} for each {st:permanent_subtype} you control."`, `Blanchwood Armor`), `static_cant_be_blocked_as_long_as` (`"{target:static_singular} can't be blocked as long as {cond:static_condition}."`, `Cephalid Inkmage`), `cda_pt_dynamic` (`"{SELF}'s power and toughness are each equal to {val:dynamic_value}."`, generalizing and replacing `cda_pt_opponents_graveyards` for `Crusader of Odric` and `Consuming Aberration`), `replace_opponent_discard_to_battlefield` (`[opponent-caused discard]`, `Wilt-Leaf Liege`).
- **`prefixes.yaml`:** `trigger_player_gains_life_first_time` (`"Whenever you gain life for the first time each turn, "`, `Vanguard Seraph`), `trigger_player_gains_life_first_time_your_turn` (`[first life gain per turn]`, `Cat Collector`), `trigger_one_or_more_creatures_attack` (`"Whenever one or more creatures you control attack, "` -> `{:attacks_with_count, 1}, filter: :controller`, `Ancestor Dragon`), `trigger_self_deals_combat_damage` (`"When {SELF} deals combat damage, "` -> `{:damage, {:combat, :any}}, filter: :self`, used inside `Dropkick Bomber`'s granted trigger).
- **`clauses.yaml` & `subjects.yaml`:**
  - Clauses: `add_mana_chosen_color` (`"Add one mana of the chosen color."`, `Heraldic Banner`), `add_mana_any_color_restricted_chosen_type` (`[restricted colored mana]`, `Secluded Courtyard`), `gain_life_sacrificed_toughness` (`"<gain life based on sacrificed toughness>"`, `Ayli` L2), `lose_life_unless_action_or_action` (`Perforating Artist`), `discard_unless_condition` (`"Discard {n:singular_one} card unless {cond:unless_condition}."`, `Chart a Course`), `opponent_gains_control_self` (`"An opponent gains control of {SELF}."`, `Wishclaw Talisman`), `its_controller_creates_predefined_tokens_plural` (`An Offer You Can't Refuse`), `player_create_predefined_token_singular` (`"{who:player_plural_subject} create {count:singular_one} {token:predefined_token} token."`, `Fake Your Own Death` inner trigger), `create_creature_tokens_and_reflexive` (`"Create {count:plural_number} {spec:creature_token_spec} creature tokens with {kws:keyword_list}. When you do, {body:reflexive_body}"`, `Faebloom Trick`), `create_named_creature_tokens_plural` (`"Create {count:plural_number} {spec:creature_token_spec} creature tokens named {name:proper_name}."`, `Koma`, reusing existing apostrophe-capable `proper_name`), `until_eot_grant_ability` / `until_eot_pt_and_grant_ability` / `until_eot_keywords_and_grant_ability` (`Undying Malice`, `Fake Your Own Death`, `Dropkick Bomber` L2), `return_bf_tapped_owner` / `_with_counter` (parameterized with `{target:object_subject}` so `"it"` resolves via `Matcher` anaphora to `:self` in `:self`-filtered `:dies` triggers and to `{:slot, s}` after a target), `exile_gy_if_creature_drain` (`Soul-Shackled Zombie`), `exile_top_choose_play_duration` (`"Exile the top {n:plural_number} cards of your library. Choose one of them. {dur:sentence_duration}, you may play that card."`, `Strongbox Raider`), `return_all_nonland_target_player_controls` (`River's Rebuke`), `exile_target_players_graveyard` (`Angel of Finality`).
  - Subjects (`subjects.yaml`): `static_plural` (`"Other creatures you control"`, `"Other {c:color} creatures you control"`, `"Other {st:plural_subtype} you control"`, `"Creatures you control of the chosen color"`, `"{a:plural_subtype} you control and other {b:plural_subtype} you control"`); `plural_object` (`"{st:plural_subtype} you control"`, `Lathliss` L3); `object` (`"target creature or planeswalker that's {c1:color} or {c2:color}"`, `"another target {st:creature_type} you control"`, `"up to one other target permanent you control"`, `"target tapped creature"` [`damageable: true`]); `spell` (`"target artifact or creature spell"`); `gy_return` (`"target {st:creature_type} creature card from your graveyard"`); `gy_exile_multi` (`"up to {n:plural_number} target cards from a single graveyard"` with `constraint: :same_zone`, preserving `Checker`'s singular-only invariant on `gy_exile`).

### 17.4 New IR Operations & Validator Rules (`Preme.IR.Op`, `Preme.IR.Validator`)

- **Abilities, durations, targets & patterns:** `:activated` adds optional `activation_condition: cond_expr() | nil`; `duration` adds `:until_end_of_your_next_turn`; `TargetSpec.constraint` adds `:same_zone`; `replacement_pattern` adds `{:discard, %{object: :self, by: :opponent}}`; `replacement_modification` adds `{:redirect, :battlefield, %{controller: :owner}}`; `modification` extends `{:layer2, {:set_controller, :chosen_opponent}}`.
- **Predicates, subjects & conditions:** `Predicate` adds `{:controller, {:slot, TargetSpec.slot_id()}}`; `SubjectExpr` adds `:sacrificed_cost_object` and `{:objects_in, {:graveyard_of, subject_expr()}, Predicate.t()}`; `CondExpr` adds `{:lost_life_this_turn, subject_expr()}`.
- **Atomic ops & `Validator`:** Adds `{:unless_player_acts, subject_expr(), %{option: atom(), kind: :lose_life, amount: value_expr()}, [map()]}` and `{:queue_reflexive_trigger, delayed_body()}`; extends `{:add_mana, {:chosen, :color}, value_expr()}` and 4-tuple `{:add_mana_choice, [mana_type()], value_expr(), %{optional(:only_for) => Predicate.t() | %{spell: Predicate.t(), ability_source: Predicate.t()}}}`. `Validator` ensures `:sacrificed_cost_object` appears only in `:activated` abilities with a `{:sacrifice, pred, _}` cost, `{:controller, {:slot, s}}` references a declared player target slot, `:same_zone` applies only to object target slots, `{:redirect, :battlefield, opts}` requires `%{controller: :owner}` (matching `Loader` and `Replacements.modify/4`, zero silent no-ops), `:unless_player_acts` rejects duplicate `option` atoms across alternatives or collisions with the default option, `{:queue_reflexive_trigger, body}` validates `body` in an isolated target scope with boundary clauses in `do_validate_divided_refs/3` and `validate_trigger_referents/3`, and `Characteristics.moves_library_card?/1` returns `false` for `{:queue_reflexive_trigger, _body}` (CR 605.1a / 603.12).

---

## 18. Batch 14 Extensions: Long Tail (Part 5 — Final 34 Cards)

### 18.1 Scope, Versioning & Generalization Patterns

Library version bumps to `"0.14.0"` (`templates/manifest.yaml`), matching the final 34 Foundations cards (reaching **517/517 cards**, 30/30 tokens, 2/2 emblems) with zero card names in `templates/` or `lib/` and zero ambiguity across the entire Foundations pool (§7). Engine rules are in `docs/CORE.md` §20.

- **One clause/subject family per mechanic (never per card):**
  - **Static anthems & filtered buffs:** Existing `static_plural_pt` (`"{target:static_plural} get {pt:pt_mod}."`) handles both `Goblin Oriflamme` (`"Attacking creatures you control"`) and `Empyrean Eagle` (`"Other creatures you control with {kw:keyword}"`) via new `static_plural` subjects—no duplicate ability templates.
  - **Conditional static keyword grants:** Existing `static_as_long_as_keywords` (`"As long as {cond:static_condition}, {target:static_singular} has {kws:keyword_list}."`) handles `Kargan Dragonrider` (extending `static_condition` with `"you control a/an {st:creature_type}"`); existing `static_as_long_as_pt_keywords` handles `Ghitu Lavarunner` (extending `static_condition` with `"there are {n} or more instant and/or sorcery cards in your graveyard"`). Replacing `static_self_has_keyword_as_long_as` with one generalized `static_self_has_keywords_as_long_as` (`"{SELF} has {kws:keyword_list} as long as {cond:self_as_long_as_condition}."`) covers both `Kitesail Corsair` (`"it's attacking"`) and `Myojin` (`"it has a divinity counter on it"`) while preserving the `self_condition` boundary so non-`{SELF}` templates can never misbind `"it"`.
  - **Targeted removal & counters:** Existing `destroy_permanent`, `counter_stack_object`, and `return_from_gy` reuse generalized subjects (`"target enchantment"`, `"target {c1:color} or {c2:color} creature"`, `"target {c1:color} or {c2:color} spell"`, `"target artifact, enchantment, or creature with power {n:pos_number} or greater"`, `"target instant or sorcery card from your graveyard"`).
  - **Generalized `"You may <cost>. If you do, <sentence>."` wrapper & cost-aware anaphora (`Preme.Templates.Matcher`):** Extends Batch 13's `match_may_pay_mana_if_you_do` into `match_may_cost_if_you_do`, compiling single-sentence bodies in the outer target scope across all three optional costs: `"you may pay {mana_cost}"` (`Frenzied Goblin`, `Mentor of the Meek`, `Flamewake Phoenix`, `Kalastria Highborn`), `"you may discard a card"` (`Incinerating Blast`), and `"you may sacrifice {sac_permanent_filter}"` (`Vampire Gourmand`, `Springbloom Druid`, `High-Society Hunter`, removing both `may_sacrifice_perm_if_you_do_search_bf_tapped` and `may_sacrifice_other_creature_counter` from `clauses.yaml` so every card matches uniquely while multi-sentence `Redcap Gutter-Dweller` remains unaffected). Whenever an optional cost (`match_may_cost_if_you_do` or `introduces_object_op?/1`) introduces a discarded/sacrificed/tapped/exiled object, `m_ctx` marks `introduced_object?: true` so `resolve_anaphora/3` and `anaphora_candidate_specs/2` refuse to bind `"it"` back to `:self`, `:triggering_object`, or an earlier target slot (D18 fail-loud). Similarly, `:activated` abilities pass `cost_mentions_self?` and `cost_introduces_object?` on `m_ctx`, binding `"it"` to `:self` only when `prior_self? or (cost_mentions_self? and not cost_introduces_object?)`.

### 18.2 New & Extended Slot Types (`Preme.Templates.Slots`)

| Slot type | Accepted text | Parsed IR value | Validation / Checker sample |
| --- | --- | --- | --- |
| `basic_land_type` | `"Plains"`, `"Island"`, `"Swamp"`, `"Mountain"`, `"Forest"` | `String.t()` | Closed CR 305.6 table; sample `"Island"` |
| `self_as_long_as_condition` | `"it's attacking"`, `"it {self_condition}"` (e.g. `"it has a {k} counter on it"`) | `CondExpr` (`{:matches, :self, :attacking}` or existing `self_condition`) | Scoped strictly to `{SELF}` statics; sample `{:matches, :self, :attacking}` |
| `step_name` (extended) | Adds `"draw step"` alongside `"upkeep"`, `"end step"` | `:upkeep \| :draw \| :end_step` | Closed table |
| `cost_list` (extended) | Adds `"Tap {n:plural_number} untapped {st:plural_subtype} you control"` | `{:tap_objects, {:and, [:permanent, {:subtype, st}, {:controller, :you}]}, n}` | Uses `plural_number` (`>= 2`) before plural subtype; validated via `Subtypes.permanent_subtype?/1`; rejects duplicates |
| `permanent_trigger_filter` (extended) | Adds `"a {c:color} creature you control"` | `{:predicate, {:and, [:permanent, {:type, :creature}, {:color, c}, {:controller, :you}]}}` | Validated via `@card_color_map` |
| `if_condition` (extended) | Adds `"if creatures you control have total power {n:pos_number} or greater"` and `"if you control another creature with power {n:pos_number} or greater"` | `{:cmp, :gte, {:sum_stat, :power, ...}, n}` / `{:exists, {:objects_in, :battlefield, {:and, [:other, ...]}}}` | Reuses existing `Eval` `:sum_stat` (signed per CR 107.1b) and `:exists` |
| `static_condition` (extended) | Adds `"you control a/an {st:creature_type}"` and `"there are {n} or more instant and/or sorcery cards in your graveyard"` | `{:exists, {:objects_in, :battlefield, ...}}` / `{:cmp, :gte, {:count, {:objects_in, :your_graveyard, ...}}, n}` | Subtype checked via `CreatureTypes`; English number words or digits for `n` |
| `dynamic_value` (extended) | Adds `"the number of attacking creatures"`, `"the number of {st:plural_subtype} you control"`, `"{SELF}'s power"` | `{:count, {:objects_in, :battlefield, ...}}`, `{:object_stat, :power, :self}` | Shared across `Jazal`, `Krenko`, `Volley Veteran`, `Ashroot Animist` |
| `for_each_value` (extended) | Adds `"each {noun:perm_noun} you control"` (e.g. `"each land you control"`) | `{:count, {:objects_in, :battlefield, {:and, [:permanent, {:type, t}, {:controller, :you}]}}}` | Closed CR 205.2a permanent noun table |

### 18.3 New Templates (`abilities.yaml`, `prefixes.yaml`, `clauses.yaml`, `subjects.yaml`)

- **`abilities.yaml`:** `static_self_has_keywords_as_long_as` (`"{SELF} has {kws:keyword_list} as long as {cond:self_as_long_as_condition}."`, replacing `static_self_has_keyword_as_long_as`), `static_singular_pt_for_each_basic_land_type` (`"{target:static_singular} gets {pt:pt_mod} for each basic {st:basic_land_type} you control."`, `source_zones: [:battlefield]`), and `self_enters_tapped_and_choose` (`"{SELF} enters tapped. As it enters, choose a {k:choice_kind}."` -> `replace_with: [:tapped, {:choose, "$k"}]`).
- **`prefixes.yaml`:** `trigger_each_combat_begins` (`"At the beginning of each combat, "` -> `event: {:step_begins, :beginning_of_combat}, filter: :any`), `trigger_each_players_step_begins` (`"At the beginning of each player's {step:step_name}, "` -> `event: {:step_begins, "$step"}, filter: :any`), `trigger_you_attack` (`"Whenever you attack, "` -> `event: {:attacks_with_count, 1}, filter: :controller`), and `trigger_permanent_attacks` (`"Whenever {who:permanent_trigger_filter} attacks, "` -> `event: :attacks, filter: "$who"`).
- **`clauses.yaml` & `subjects.yaml`:**
  - Clauses (reusing existing `modify_pt_and_keywords_duration` for `Battlesong Berserker` and `create_x_creature_tokens_where_x` for `Krenko`): `cant_block_duration` (`"{target:object_subject} can't block {dur:duration}."` — `Frenzied Goblin`, `Sower of Chaos`), `may_have_modify_pt_duration` (`"You may have {target:object_subject} get {pt:pt_mod} {dur:duration}."` — `Battle-Rattle Shaman`), `sentence_duration_plural_pt_and_keywords` (`"{dur:sentence_duration}, {target:plural_object_subject} get {pt:pt_mod} and gain {kws:keyword_list}."` — `Heroic Reinforcements`), `plural_modify_pt_dynamic_x` (`"{target:plural_object_subject} get +X/+X {dur:duration}, where X is {val:dynamic_value}."` — `Jazal Goldmane`, literal `+X/+X` emitting `{:layer7c, {:modify_pt, {{:max, "$val", 0}, {:max, "$val", 0}}}}`), `singular_gain_keywords_and_pt_dynamic_x` (`"{target:object_subject} gains {kws:keyword_list} and gets +X/+X {dur:duration}, where X is {val:dynamic_value}."` — `Ashroot Animist`, literal `+X/+X` with `{:max, "$val", 0}` per CR 107.1b), `if_object_is_subtype_gains_keywords` (`"If {subj:anaphoric_subject} is a {st:creature_type}, it gains {kws:keyword_list} {dur:duration}."` — `Ingenious Leonin`), `any_opponent_may_sacrifice_if_does` (`[optional opponent sacrifice {n:singular_one} {k:counter_kind}]` — `Desecration Demon`), `player_draws_additional_card` (`"{who:player_singular_subject} draws an additional card."` — `Dictate of Kruphix`), `create_that_many_creature_tokens` (`"Create that many {spec:creature_token_spec} creature tokens."` — `Lathril` L2), `for_each_create_predefined_token` (`"For {val:for_each_value}, create {count:singular_one} {token:predefined_token} token."` — `Brass's Bounty`), `anaphoric_deals_damage_equal_to_dynamic` (`"{source:anaphoric_subject} deals damage to {target:damage_subject} equal to {val:dynamic_value}."` — `Volley Veteran`), `search_library_any_card_to_graveyard` (`"Search your library for {count:singular_one} card, put that card into your graveyard, then shuffle."` — `Vile Entomber`), and `look_top_may_put_one_top_rest_gy` (`[library selection {count:plural_number} {pick:singular_one}]` — `Gutless Plunderer`).
  - Subjects (`subjects.yaml`): `static_plural` (`"Attacking creatures you control"`, `"Other creatures you control with {kw:keyword}"`); `plural_object` (`"Attacking creatures you control"`, `"Other creatures you control"`); `object` (`"target enchantment"`, `"target {c1:color} or {c2:color} creature"`, `"target artifact, enchantment, or creature with power {n:pos_number} or greater"`, `"another target attacking creature you control"`); `spell` (`"target {c1:color} or {c2:color} spell"`); `gy_return` (`"target instant or sorcery card from your graveyard"`).

### 18.4 New IR Operations & Validator Rules (`Preme.IR.Op`, `Preme.IR.Validator`)

- **Cost element, trigger event, condition, replacement & op extensions:**
  - `cost_element`: adds `{:tap_objects, Predicate.t(), pos_integer()}` (validated for valid `Predicate` and `n > 0`).
  - `base_trigger_event`: extends `{:step_begins, :upkeep | :draw | :beginning_of_combat | :end_step}`.
  - `cond_expr`: adds `{:matches, subject_expr(), Predicate.t()}` (validated for valid subject/slot refs and `Predicate`).
  - `replacement_transform` composes tapping and choosing as `[:tapped, {:choose, :color | :creature_type}]`.
  - `atomic_op`: extends `{:may_pay_cost, subj, costs, map}` with optional `bind_players?: boolean()`, `{:search_library, ...}` `destination` with `:graveyard`, and `{:look_top_and_pick, ...}` `destination` with `:library_top`. `Characteristics.@library_ops` already includes `:search_library` and `:look_top_and_pick`, and `Validator` checks all new destinations, cost elements, conditions, and transforms with zero silent no-ops.

### 18.5 Quality-Gate Audit Hardening (`v0.14.1`)

Library version bumps to `"0.14.1"` (`templates/manifest.yaml`) with Foundations coverage remaining **517/517 cards** (30/30 tokens, 2/2 emblems, 0 ambiguity):

- **Anaphoric `that player` & object pronoun safety (`Preme.Templates.Matcher`, `Loader`, `Checker`, `templates/subjects.yaml`):**
  - Replaced `player_yielding_trigger_event?/1` with `trigger_yields_that_player?/1`, checking event + `trigger_filter` + `trigger_caster` so `{:attacks_with_count, _}` and controller-only (`:controller` / `:you` / `:self`) triggers never bind `"that player"` to `:triggering_player`.
  - Replaced hardcoded `"triggering_player"` in `target_artifact_or_enchantment_that_player_controls` (`templates/subjects.yaml`) with `["controller_anaphoric", "that_player"]` (decoded in `Loader`, checked in `Checker`, and resolved in `Matcher.resolve_filter_anaphora/3` against explicit player targets first or `:triggering_player` when valid).
  - Stopped wiping `prior_specs` in `anaphora_candidate_specs/2` when `prior_introduces_object?` is true, and stopped reading `current_clause_specs` for object pronouns (`:it`, `:that_creature`, etc.) so same-clause targets cannot self-bind (e.g., `{:fight, {:slot, :t1}, {:slot, :t1}}`), while preserving same-clause binding for `:its_controller` and `{:attached_to_slot, _}`.
- **Sub-kind ability filtering & Normalizer lead-ins (`Preme.Templates.Slots`, `Preme.Templates.Normalizer`):**
  - `Slots` adds `valid_emblem_ability?/1` and `valid_grantable_ability?/1` across `:quoted_ability`, `:granted_ability`, `:token_ability`, and `:copy_exceptions`, rejecting `equip?: true`, `{:loyalty, _}` costs, `applies_to: :self` replacements, and non-battlefield `source_zones`.
  - `Normalizer.self_granting_lead_in?/1` extracts the prefix before `gains?/has/have <keyword list>` before splitting clauses on `,`, and `next_unquoted_lead_in/2` preserves the lead-in across `" and has "` / `" and gains "` chains.
- **Token ability IDs & CR 205.3m two-word creature subtypes (`Preme.Tokens`, `Preme.Templates.CreatureTypes`, `Preme.CardLoader`):**
  - `Tokens.build_definition/2` assigns unique sequential `{:line, idx}` IDs (via `Map.put`) to all token abilities and re-stamps `:static_group` children to `{:line, idx, sub_idx}`.
  - `CreatureTypes.merge_multiword_tokens/1` derives multi-word creature types from the CR 205.3m list and is reused by `CardLoader.parse_type_line/2` when `:creature` or `:kindred` is present (zero creature type names in `card_loader.ex`).

---

## 19. Post-Foundations Tooling & `:attached_creature` Fix (Batch H)

Tooling supporting the post-Foundations expansion to all Vintage-legal/restricted non-Un cards (D1 & D5, revised 2026-12-03), plus one targeted CR 303.4m / CR 608.2h rules fix.

**Measured costs & counts (D7 Scryfall snapshot, `templates/` v0.14.1):**
- **Vintage pool (`Preme.CardPool.vintage/1`):** `32,495` Vintage `legal`/`restricted` cards in `oracle-cards`, `41` excluded Un-cards (all `default-cards` printings have `set_type == "funny"`, vs. `47` with `set_type == "funny"` in `oracle-cards` because 6 have non-`funny` reprints), `32,454` in-pool cards, `0` missing from `default-cards`.
- **Coverage (`mix preme.coverage --pool vintage --diff --fail-on-diff`):** `2.74s` analysis (`11.95s` wall-clock including gzip streaming of both Scryfall bulk files). Vintage-minus-Un: `5,962 / 32,454` compiling (`18.4%`), `517 / 517` Foundations compiling, `36,798` unmatched abilities across `26,407` cards (`22,402` matched / `59,200` total). Cross-check (`--include-un`, all `32,495` Vintage cards): `36,854` unmatched abilities across `26,448` cards (exact match with the orchestrator's count).
- **Manifest & ratchet (`mix preme.manifest --check` / `--write-snapshot`):** `0.84s` check, `1.69s` snapshot write (`baselines/compiler_manifest.json`); `ManifestGaps.compute/0` mechanically detects **40** Validator/runtime-vs-Loader/Slots gaps.
- **Dry run (`mix preme.dry_run PATH --pool vintage`):** `12.53s` analysis (`20.94s` wall-clock including Scryfall pool load) for a single-template addition (base + merged pool match, pool-wide D18 card-name scan, pool-wide D19 zero-ambiguity check, and Foundations card/token/emblem invariance gate).
- **Fast ExUnit checks (`mix test`):** Full 517-card Foundations baseline invariance check + compiler manifest ratchet run inside `test/preme/batch_h_tooling_test.exs` in `< 1s`.

**Invariants:**
- **Zero card data in `lib/` (D18):** No card names or per-card rules live under `lib/`. Pool definitions come from `data/scryfall/` and `data/derived/fdn.json` at run time; committed snapshots (`baselines/`) live outside `lib/` and outside `templates/`.
- **Foundations behaviour & IR unchanged:** `Preme.Deck.Pool` (D14), `Preme.Oracle.*`, and `mix preme.templates` keep Foundations as their default with unchanged behaviour. All 517 Foundations cards compile to identical IR before and after Batch H, and all oracle scenarios continue to pass.
- **No loader/slot gaps closed here:** Batch H discovers and reports gaps mechanically without closing them, so no card's compilation status changes.

---

### 19.1 The Card Pool, as Data (`Preme.CardPool`)

`Preme.Deck.Pool` (`lib/preme/deck/pool.ex`) remains the D14 constructed deck-validation pool of *supported* traditional cards indexed by name. To inspect pools that include unsupported and multi-face cards (for coverage, baselines, and dry runs), Batch H introduces a separate pure data module `Preme.CardPool` (`lib/preme/card_pool.ex`):

```elixir
%Preme.CardPool{
  name: :foundations | :vintage,
  source_files: [Path.t()],
  cards: [map()],               # raw Scryfall card maps, sorted deterministically by oracle_id
  excluded: [map()],            # excluded Un-cards: %{oracle_id, name, sets: [%{set, set_type}]}
  stats: %{
    vintage_legal_or_restricted: non_neg_integer(),
    excluded_un_cards: non_neg_integer(),
    missing_from_default_cards: non_neg_integer(),
    total: non_neg_integer()
  }
}
```

**Public API:**
- `CardPool.load(pool_name, opts \\ []) :: {:ok, t()} | {:error, term()}` (`pool_name :: :foundations | :vintage`).
- `CardPool.vintage(opts \\ []) :: {:ok, t()} | {:error, term()}`:
  1. Locates the latest `data/scryfall/oracle-cards-*.jsonl.gz` and `data/scryfall/default-cards-*.jsonl.gz` (matching `CardLoader.load_default/1`; overridable via `:root`, `:oracle_path`, `:default_path` for tests).
  2. Streams `oracle-cards-*.jsonl.gz` line-by-line and selects every record with `get_in(raw, ["legalities", "vintage"]) in ["legal", "restricted"]` and a non-empty binary `oracle_id` (deduplicated by `oracle_id`). Records `vintage_legal_or_restricted` (expected: `32,495`).
  3. Streams `default-cards-*.jsonl.gz` line-by-line in one pass (O(`|vintage|`) memory, never loading all printings into RAM). For each printing, extracts its `oracle_id` (falling back to distinct `card_faces[*]["oracle_id"]` when top-level `"oracle_id"` is `nil`, as on `reversible_card` printings); if in the Vintage set, tracks whether it has any printing with `set_type != "funny"` and collects `%{set, set_type}` for `"funny"` printings.
  4. An `oracle_id` is classified as an **Un-card** iff it has at least one printing in `default-cards` and **every** printing has `set_type == "funny"` (at the D7 snapshot: `47` Vintage-legal cards have `set_type == "funny"` in `oracle-cards`, of which `6` have non-`funny` printings in `default-cards`, yielding **41** excluded Un-cards and **32,454** in-pool cards; also tracks `missing_from_default_cards` to surface any anomaly).
  5. Optional `include_un?: true` returns all Vintage-legal/restricted cards (used for the 32,495-card cross-check).
  6. Sorts `cards` by `oracle_id` ascending and `excluded` by `{name, oracle_id}` ascending.
- `CardPool.foundations(opts \\ []) :: {:ok, t()} | {:error, term()}`:
  - Reads `data/derived/fdn.json` (overridable via `:fdn_path` / `:root`), normalizing each of the 517 card records into the same Scryfall card map shape (`"layout" => "normal"`, `"oracle_text" => Enum.join(lines, "\n")`), sorted by `oracle_id`.
- `CardPool.foundations_oracle_ids(opts \\ []) :: {:ok, MapSet.t(String.t())} | {:error, term()}`:
  - Returns the `MapSet` of the 517 Foundations `oracle_id`s from `data/derived/fdn.json`, used by the baseline diff and dry run to enforce the Foundations invariance gate.

---

### 19.2 Full-Pool Coverage Report, Baseline & Diff (`Preme.Templates.PoolCoverage`, `Preme.Templates.Fingerprint`, `Preme.Templates.Baseline`)

#### 19.2.1 Deterministic Fingerprinting (`Preme.Templates.Fingerprint`)

Computes deterministic SHA-256 fingerprints over canonical Elixir IR terms using OTP's deterministic ETF encoding (`:erlang.term_to_binary(term, [:deterministic])`, which canonically sorts all map keys):
- `Fingerprint.ir_hash(term)` -> `"sha256:" <> hex` (first 32 lowercase hex chars = 128 bits, collision-free while keeping JSONL and the committed baseline compact).
- Per-ability fingerprint hashes the compiled ability map returned by `Matcher.match/3`.
- Per-card fingerprint hashes the ordered list of per-face compiled ability lists (`[face_0_abilities, ...]`) for single- or multi-face compiling cards (so any change to any ability's compiled IR, order, targets, or envelope changes the card's fingerprint).

#### 19.2.2 Non-Short-Circuiting Multi-Face Coverage (`Preme.Templates.PoolCoverage`)

`PoolCoverage.analyze(pool, library, opts \\ [])` evaluates every card in `pool.cards` in parallel:
- **Parallelism & determinism:** Partitions `pool.cards` (already sorted by `oracle_id`) into fixed-size chunks (`250` cards/chunk) and runs `Task.async_stream/3` with `max_concurrency: System.schedulers_online()`, `ordered: true`, `timeout: :infinity`, avoiding per-card process/copy overhead while guaranteeing byte-identical output order to sequential execution. On the full 32,454-card Vintage pool, parallel analysis runs in ~2.7s (~12s wall-clock including Scryfall decompression), well under the 1-minute target without needing to alter `Matcher.match/3`.
- **Face extraction:**
  - Single-faced cards (`"card_faces"` absent/empty): 1 face (`face_index: 0`) using top-level `name`, `type_line`, `mana_cost`, `power`, `toughness`, `loyalty`, `oracle_text`.
  - Multi-faced cards (`"card_faces" => [_ | _] = faces`): 1 face per entry (`face_index: 0..(n-1)`), reading per-face `name`, `type_line` (fallback top-level), `mana_cost` (fallback top-level on `face_index == 0` when face omits it), `power`, `toughness`, `loyalty`, `oracle_text`.
- **Per-ability matching (never stopping at first unmatched):**
  - Parses each face's `type_line` via a shared `CardLoader` helper (`parse_type_line/2`) to obtain `supertypes` and `types` (falling back to checking `"Legendary"` / `"Instant"` / `"Sorcery"` strictly on the left half before `" — "` only if `type_line` has an unsupported type word, so subtypes never match).
  - Normalizes `oracle_text` via `Normalizer.normalize(oracle_text, %{name: face_name, supertypes: supertypes})`.
  - Calls `Matcher.match(library, ab, spell_card?: spell_card?)` on **every** normalized ability of **every** face, recording `{line, raw, normalized, matched?, stage, template_ids, ir_fingerprint, compiled}`.
- **Card-level blockers (all collected, never short-circuited):**
  - `layout`: when `layout not in ["normal", "token", "emblem"]` -> `%{kind: "layout", layout: layout}`.
  - `mana_symbol`: when `ManaCost.parse/1` fails on a face's `mana_cost`, scans all `{...}` tokens for every unsupported symbol, and if the failure is malformed non-brace text (`{:invalid_mana_cost_string, _}`) records `symbols: [raw]` (with `reason: "invalid_mana_cost_string"`) so `symbols` is never empty; non-binary `mana_cost` values are caught cleanly with `reason: "non_binary_mana_cost"` -> `%{kind: "mana_symbol", face_index: i, mana_cost: raw, symbols: [...]}`.
  - `stat`: checks `power`, `toughness`, `loyalty` per face via `CardLoader`'s stat parser; flags any `{:dynamic, s}` with `s != "*"` (and any dynamic `loyalty`) -> `%{kind: "stat", face_index: i, stat: name, value: s}`.
  - `dynamic_pt_without_cda`: when `power == "*"` or `toughness == "*"` and all abilities on the face matched, checks CR 208.2a Layer 7a CDA coverage (`CardLoader.dynamic_pt_covered?/3`) -> `%{kind: "dynamic_pt_without_cda", face_index: i}`.
  - `type_line`: if `parse_type_line/2` fails -> `%{kind: "type_line", face_index: i, reason: ...}`.
- **`compiles?` parity with `CardLoader.parse_card/2`:** A card has `compiles?: true` iff `blockers == []` and `abilities_unmatched == 0`. Unit tests assert exact agreement with `CardLoader.parse_card/2` (`supported?` and `abilities`) on Foundations and sample non-Foundations cards.

#### 19.2.3 Machine-Readable JSONL Output & Summary

- **Card record (`cards.jsonl`, sorted by `oracle_id`):**
  ```json
  {"record":"card","oracle_id":"...","name":"...","layout":"normal","foundations":true,"compiles":true,"ir_fingerprint":"sha256:...","face_count":1,"abilities_total":2,"abilities_matched":2,"abilities_unmatched":0,"blockers":[]}
  ```
- **Ability record (`abilities.jsonl`, sorted by `{oracle_id, face_index, line}`):**
  ```json
  {"record":"ability","oracle_id":"...","card_name":"...","layout":"normal","face_index":0,"face_name":"...","line":1,"raw":"...","normalized":"...","matched":true,"stage":"composed","template_ids":["trigger_self_enters","draw_card_singular"],"ir_fingerprint":"sha256:..."}
  ```
- **Short summary (stdout & optional `summary.json`):** pool name, card/excluded counts, `missing_from_default_cards` (with an explicit `WARNING:` line in `format_summary/1` whenever non-zero), library version/digest, elapsed seconds, cards compiling (`N/total`, `%`), cards with zero unmatched abilities, cards with unmatched abilities, total/matched/unmatched abilities, blocker counts by kind (top layouts, top unsupported mana symbols, stats, dynamic-P/T-without-CDA, type-line), and top `N` unmatched normalized abilities by distinct card count.

#### 19.2.4 Committed Baseline & Diff (`baselines/pool_coverage.tsv`, `Preme.Templates.Baseline`)

- **Location:** `baselines/pool_coverage.tsv` (outside `lib/` and outside `templates/`, so it neither adds card data to `lib/` nor affects `Loader`'s `templates/` digest).
- **Format:** One metadata header line followed by one sorted tab-separated line per **compiling** card in the Vintage-minus-Un pool:
  ```tsv
  # schema=1 pool=vintage pool_size=32454 compiling=<N> foundations=517
  <oracle_id>\t<ir_fingerprint>\t<name>
  ```
  At ~6,000 compiling cards × ~85 bytes/line, the file is ~500 KB, clean to commit, and line-diffable in git.
- **Diff (`Baseline.diff(current_results, baseline_doc, foundations_ids)` & `Baseline.diff_foundations/3`):**
  - `Baseline.read/1` parses the `# schema=1 pool=<pool> ...` header alongside the entries map.
  - `mix preme.coverage --diff` validates that the requested `--pool` matches the baseline file's `pool` header and fails loudly on mismatch (preventing `--pool foundations --diff` from falsely flagging ~5,500 non-Foundations Vintage cards as regressions).
  - `Baseline.diff/3` partitions differences into:
    - `newly_compiling`: `oracle_id` in current compiling set but not baseline.
    - `no_longer_compiling`: `oracle_id` in baseline but not current compiling set.
    - `changed_ir`: `oracle_id` in both with `current_fp != baseline_fp`.
    - `foundations_changes`: any entry in the three lists whose `oracle_id` is in `foundations_ids`, plus any Foundations `oracle_id` missing from the current compiling set.
  - **Foundations hard gate:** Whenever `foundations_changes != []`, `Baseline.diff` marks `foundations_ok?: false` and the Mix task exits non-zero (never passes silently).
  - **Fast ExUnit check (`Baseline.diff_foundations/3`):** Filters baseline rows to `foundations_ids` and checks all 517 Foundations cards against `baselines/pool_coverage.tsv` on every `mix test` run (< 1s) so Foundations IR drift fails `mix test` immediately, while full-pool diff runs via `mix preme.coverage --pool vintage --diff`.

**Mix command (`lib/mix/tasks/preme.coverage.ex`):**
```bash
HEX_OFFLINE=1 mix preme.coverage [--pool vintage|foundations] [--include-un] \
  [--out-dir DIR] [--jsonl PATH] [--top 20] \
  [--diff] [--fail-on-diff] [--write-baseline] [--baseline baselines/pool_coverage.tsv]
```
`--fail-on-diff` implies `--diff` (and cannot be combined with `--include-un`); unknown options and unexpected positional arguments fail loudly with `Mix.Error` in all three tasks (`preme.coverage`, `preme.manifest`, `preme.dry_run`).

---

### 19.3 Compiler Manifest, Mechanical Gaps & Ratchet (`Preme.Templates.ClauseRecorder`, `Manifest`, `ManifestGaps`)

#### 19.3.1 Drift-Free Code Extraction

To guarantee the manifest can never drift from `Loader`, `Slots`, `Matcher`, `Normalizer`, and `AbilityWords`:
1. **Direct table exports (`manifest_tables/0`):** `Loader`, `Slots`, `Matcher`, `Normalizer`, `AbilityWords`, and `IR.Validator` each expose `manifest_tables/0` returning their own module attributes directly (slot types, closed atom/string tables, subject domains, counter kinds, durations, trigger events, rule modifications, keyword maps, literal-brace regex source, matcher composition constants, `@self_ref_nouns`, and CR 207.2c `@ability_words`). Local literal option-key lists (`allowed = [...]`, `allowed_keys = [...]`, and inline `Map.keys(opts) -- [...]`) inside `Loader` and `IR.Validator` are captured directly from the AST by `ClauseRecorder`.
2. **Compile-time clause & body recording (`Preme.Templates.ClauseRecorder`):** A small `@on_definition` / `@before_compile` macro module attached to `Loader`, `Slots` (`parse_*`, `valid_*`, `slot_regex_fragment/2`, `emblem_permanent_only_ability?/1`, `filter_references_permanent_self_or_attached?/1`), `Matcher` (all composition, keyword-line, trailing-clause, modal, and anaphora functions), `Normalizer`, `AbilityWords`, `IR.Validator`, and the runtime evaluators (`Preme.IR.Eval`, `Preme.Effects.VM`, `Preme.Effects.LibraryActions`, `Preme.Triggers`, `Preme.Replacements`, `Preme.Layers`) records **both** normalized AST head patterns/guards **and** body-dispatched patterns (regex literals, `Regex.compile!` string fragments, `Map.get`/`Map.fetch`/`Map.fetch!`/`Map.has_key?`/`Access.get` option reads, and `cond`/`case`/`fn`/`if` string/atom/tuple matches) into `__manifest_clauses__/0` at compile time — with zero runtime source-file reading, zero private Elixir APIs, zero hand-maintained parallel lists, and full Dialyzer/Credo compliance.

#### 19.3.2 Manifest Schema & Emitters (`Preme.Templates.Manifest`)

`Manifest.build/0` assembles a deterministic map covering every surface the template compiler accepts (independent of `templates/*.yaml`, so wording-only template additions do not trip the compiler ratchet), emitting **values** (not just keys) for every closed map table and including every recorded function across all five compiler modules (`Loader`, `Slots`, `Matcher`, `Normalizer`, `AbilityWords`):
- `schema_version: 1`
- `slots`: every slot type in `Slots.slot_types()`, closed-table `key => inspected_ir` maps (not only keys), full sorted `creature_types` (`CreatureTypes.all/0`) and `permanent_subtypes` (`Subtypes.all_permanent_subtypes/0`) lists + counts, `by_type` clauses + `parse_value_generic`, all `helper_parsers` (including `slot_regex_fragment/2` and `valid_*_ability?/1`), and `literal_braces_regex` / mana-cost regexes.
- `subjects`: `domains`, `predicate_domains`, `allowed_subject_slot_types`, `verb_forms`, `slot_ids`, `loader_slot_ids`, `target_constraints`, `subject_atoms`, `subject_forms`, `subject_entry_forms`, `target_count_forms`.
- `predicates`: `predicate_atoms`, `predicate_forms`, `card_types`, `supertypes`, `card_colors`, `cmp_ops`, `controller_rels`, `owner_rels`.
- `ir_terms`: `ops`, `values` (+ `object_stats`), `conditions`, `modifications` (+ `rule_mod_atoms`), `abilities` (+ `ability_kinds`, `ability_target_clauses`), `replacements` (`events`, `applies_to`, `patterns`, `modifications`, `transforms`, `transform_atoms`), `option_decoders`, `helper_decoders` (every remaining `Loader.__manifest_clauses__/0` function so zero recorded decoders can be silently omitted), `let_vars`, `zones`, `zone_dests`, `search_dests`, `predefined_tokens`, `mana_types`, `life_dirs`, `counter_dirs`, `keywords`, `timings`.
- `durations`: `loader` (`@duration_atoms`) and `slots` (`@duration_map`, `@sentence_duration_map`).
- `trigger_events`: `loader_atoms`, `loader_forms`, `step_atoms`, `trigger_filters`, `trigger_filter_forms`, `caster_atoms`, `during_atoms`.
- `counter_kinds`: `loader` (`@counter_kind_strings`) and `slots` (`@counter_kind_set`).
- `cost_elements`: `loader_forms`, `slots_cost_element_forms`, `slots_ward_cost_element_forms`, `slots_additional_cost_forms`, `literal_braces_regex`.
- `prefixes_and_clauses`: `files`, `entry_decoders`, `prefix_envelopes`, `continuation_modes`, `no_dot_blocked_tags`, `matcher_hexproof_from_qualities`, `matcher_object_yielding_trigger_events`, `matcher_post_move_card_types`, and all recorded `matcher_clauses`.
- `normalization`: `self_ref_nouns`, `self_ref_regex`, `normalizer_clauses`, CR 207.2c `ability_words`, `ability_words_prefix_regex`, and `ability_words_clauses`.

A dedicated completeness test in `test/preme/batch_h_tooling_test.exs` asserts that every recorded function in `__manifest_clauses__/0` and every table (with its values) in `manifest_tables/0` across `Loader`, `Slots`, `Matcher`, `Normalizer`, and `AbilityWords` appears in `Manifest.build/0`.

Emitters:
- `Manifest.to_json(manifest)` — canonical pretty-printed JSON with deterministically sorted object keys.
- `Manifest.to_text(manifest)` — human-readable sectioned summary for reviewers and classification agents.

#### 19.3.3 Mechanical Gap Detector (`Preme.Templates.ManifestGaps`)

`ManifestGaps.compute/0` mechanically diffs `IR.Validator` and the runtime modules (`Preme.IR.Eval`, `Preme.Effects.VM`, `Preme.Effects.LibraryActions`, `Preme.Triggers`, `Preme.Replacements`, `Preme.Layers` — all via `manifest_tables/0` + `ClauseRecorder`'s `__manifest_clauses__/0`, with zero private APIs or hand-maintained lists) against `Loader` and `Slots`. At v0.14.1, `ManifestGaps.compute/0` reports **48** gaps across 12 categories (exact tool output):
- **`ability_field` (10):** `activated (abilities.yaml)` and `activated (prefixes.yaml envelope)` missing `activation_condition`, `max_per_object`, `max_per_turn`; `additional_cost (direct cost list)`; `triggered (prefixes.yaml envelope)` missing `max_triggers_per_turn`, `source_controller`, `unique_modes_per_object`.
- **`cond_expr` (3):** `attacked_this_turn`, `creature_died_this_turn`, `during_your_turn` (rejected as literal YAML by `Loader.decode_cond_ir/1`).
- **`cost_element` (9):** `Slots.parse_cost_element/1` missing `discard`, `remove_counters_among`, `tap_creatures_total_power`, general `sacrifice (general predicate/count)`, general `tap_objects (general predicate)`, and plural `add_counters (plural count > 1)`; `{T}` literal brace excluded from `Slots.@known_literal_brace_re`; hybrid mana rejected by `Slots` mana-cost regexes; literal mana maps rejected by `Loader.decode_cost_elem_ir/1`.
- **`duration` (1):** `permanent` missing from `Slots.@duration_map`.
- **`ir_op` (2):** `counter_unless_pays`; `create_token:copy_of (literal exceptions map)`.
- **`keyword` (2):** `equip` absent from `Loader.@keyword_atoms` and `Slots.@keyword_text_map`.
- **`modification` (8):** `layer2:set_controller (subject expression)`, `layer3:set_name (literal string)`, `layer4:type_change (direct YAML spec)`, `layer5:set_colors (direct YAML form)`, `layer6:grant_ability (literal ability map)`, `layer6:grant_keyword (parameterized keyword)`, `layer7b:set_base_pt (literal [p, t])`, `rule:cost_reduction (amount field)` (also mechanically checks `player:grant_keyword` and `rule:play_permission` option keys).
- **`option_key` (4):** `create_delayed_trigger (end_step).filter` (`:loader`), `create_delayed_trigger.once` (`:loader`, read by `VM.step/6`), `look_top_and_pick.tapped` (`:validator_and_loader`, read by `LibraryActions`), `look_top_and_pick.up_to` (`:validator_and_loader`, read by `LibraryActions`). Runtime option checks cover all four `LibraryActions` operations (`look_top_and_pick`, `search_library`, `reveal_until_and_move`, `look_top_and_pile_split`) and all `VM` option-reading operations (`add_mana`, `create_token`, `move_zone`, `copy_spell`, `grant_play_permission`, `cast_from_objects`, `choose_and_move`, `create_delayed_trigger`).
- **`step_name` (1):** `beginning_of_combat` missing from `Slots.@step_name_map`.
- **`target_spec` (2):** `ability_targets: constraint`, `ability_targets: divide`.
- **`trigger_event` (1):** `leaves_battlefield` missing from `Loader.@trigger_event_atoms`.
- **`value_expr` (5):** `add`, `min`, `neg`, `starting_life`, `sum_stat`.

Each gap is emitted as `%{layer: :loader | :slots | :validator_and_loader, category: atom(), item: String.t(), source: String.t(), detail: String.t()}` — both in JSON and in readable text. **None of these gaps are closed in Batch H.**

#### 19.3.4 Manifest Ratchet (`baselines/compiler_manifest.json`)

- Committed snapshot at `baselines/compiler_manifest.json` (generated by `mix preme.manifest --write-snapshot`).
- An ExUnit test in `test/preme/batch_h_tooling_test.exs` asserts `Manifest.to_json(Manifest.build()) == File.read!("baselines/compiler_manifest.json")`, reporting the exact key-path diff on mismatch so any new IR term, slot, predicate, or option shows up explicitly in review.

**Mix command (`lib/mix/tasks/preme.manifest.ex`):**
```bash
HEX_OFFLINE=1 mix preme.manifest [--format text|json] [--out PATH] [--gaps] [--gaps-only] \
  [--check] [--write-snapshot] [--snapshot baselines/compiler_manifest.json]
```

---

### 19.4 Dry Run for Proposed Templates (`Preme.Templates.DryRun`)

`mix preme.dry_run PATH/TO/proposed.yaml` evaluates proposed template additions without ever writing to `templates/`.

**Input schema:** One YAML file kept outside `templates/` (the task rejects any path whose `Path.expand/1` equals `Path.expand(templates_dir)` or starts with `Path.expand(templates_dir) <> "/"`) containing any subset of the five `templates/*.yaml` section keys (`keywords`, `subjects`, `prefixes`, `clauses`, `abilities`), each with entries in the exact schema of the corresponding `templates/*.yaml` file. Unknown top-level keys fail loudly.

**Pipeline (`Preme.Templates.DryRun.run/2`):**
1. **In-memory merge & per-entry decode validation (`Loader.load_with_additions/2`):**
   - Reads the base `templates/` files in memory and decodes the proposed YAML file.
   - Validates every proposed entry individually (checking duplicate `id`s against base + earlier proposed entries — and for `keywords`, duplicate normalized `text` since keywords have no `id` — allowed keys, slot types, closed-tag IR, regex compilation) so **every** broken proposed entry is reported with its `{section, id_or_text_or_index, reason}` rather than stopping at the first error.
   - Builds the merged in-memory `%Library{}` by combining the raw YAML lists and running the normal decode/compile pipeline so any proposed `keywords` or `subjects` automatically recompile all base `prefixes`, `clauses`, and `abilities` regexes with the expanded slot context.
2. **D18/D19 template checks (`Checker.check_all/2` + pool-wide card-name & ambiguity checks):**
   - Runs all 5 D18/D19 checks on the merged in-memory library against Foundations (`data/derived/fdn.json`), attributing errors back to the proposing `{section, id}` where possible.
   - **Pool-wide D18 card-name check (proposed entries):** Parameterizes `Checker.check_no_card_names` to also scan every proposed entry against all card names and shortened legend names in the target pool, excluding single-word names that appear as genuine rules words in the pool's Oracle text (including sentence-initial capitalized rules words like `"Flash"`, `"Vigilance"`, `"Sacrifice"`, `"Exile"`, `"Counter"`, `"Destroy"`, derived dynamically from the pool's rules text — zero card names in `lib/`).
   - **Pool-wide D19 zero-ambiguity check & no-break gate:** Runs `Matcher.diagnose_ambiguities/3` across **all unique `{spell_card?, normalized_ability}` pairs in the target pool** (both matched and unmatched) plus `Checker.check_pool_subject_ambiguity/4` for any proposed `subjects.yaml` entries (and static subject-domain overlap checks in `Checker.check_subjects/1`). Without altering `Templates.compile/3` or `CardLoader`, `Matcher.diagnose_ambiguities/3` surfaces multiple top-level matches, slot-level ambiguities (`:ambiguous_subject`, `:ambiguous_quoted_ability`, `:ambiguous_granted_ability`, `:ambiguous_token_ability`, `:ambiguous_delayed_body`, `:ambiguous_reflexive_body`) that normal matching folds into `:nomatch`, modal-bullet ambiguities even when another bullet is unmatched, and every occurrence (`Regex.scan`) of inner quoted, reflexive, and delayed bodies using extractors derived directly from the merged library (`Matcher.inner_body_extractors/1`, never a hardcoded list). Any ambiguity OR any previously compiling card that stops compiling (`no_longer_compiling != []`, naming both the card and each broken ability) fails the dry run non-zero.
   - If any decode error or check error occurred, prints all errors per proposed entry and exits non-zero.
3. **Parallel pool compilation & diff (`base_library` vs `merged_library`):**
   - Loads the target pool (`--pool vintage` by default, or `--pool foundations` for fast iteration) and runs one parallel pass normalizing each face once and matching against both `base_library` and `merged_library`.
   - Computes:
     - **Newly matched abilities:** previously `:nomatch`, now `{:ok, compiled, meta}`, recording `{oracle_id, card_name, face_index, line, raw, normalized, stage, template_ids, ir, ir_fingerprint}`.
     - **Changed/lost abilities:** previously matched, now `:nomatch` or different `ir_fingerprint` (with before/after IR).
     - **Cards newly compiling** (`compiles?: false -> true`), **cards no longer compiling** (`true -> false`), and **cards whose compiled IR changed** (`true -> true` with different card `ir_fingerprint`).
     - **Foundations gate:** fails non-zero if any of the 517 Foundations cards, 30 Foundations tokens, or 2 Foundations emblems (from `data/derived/fdn.json`) changes compiled IR, newly compiles, or stops compiling (or if any Foundations ability changes match/IR).
4. **Reviewer-friendly sampling output:**
   - **Readable text (stdout):** Summary counts + per-entry status, followed by **Newly Matched Abilities grouped by proposed template ID** (and within each template, grouped by `{normalized_text, semantic_ir}` with boilerplate `:id`/`:line`/`:text` stripped, ranked by distinct card count), showing card count, sample card names (configurable via `--sample N`, default 5), the normalized text, and pretty-formatted compiled IR (targets + effect/envelope) so a reviewer can immediately inspect semantics (such as catching `"another target creature"` misbinding). `--ungrouped` lists every individual card ability.
   - **Machine-readable (`--out PATH`):** Writes JSONL of every newly matched/changed ability with its full IR + card diff summary for programmatic random sampling.

**Mix command (`lib/mix/tasks/preme.dry_run.ex`):**
```bash
HEX_OFFLINE=1 mix preme.dry_run PATH/TO/proposed.yaml [--pool vintage|foundations] \
  [--out PATH] [--sample 5] [--ungrouped]
```

---

### 19.5 Rules Fix: `:enchanted_object` (CR 303.4m) vs. `:equipped_creature` (CR 301.5f) & LKI (CR 608.2h, CR 400.7j)

#### 19.5.1 Root Cause & Fix (`lib/preme/ir/op.ex`, `validator.ex`, `eval.ex`, `loader.ex`, `templates/`)

Under **CR 303.4m**, *"An ability of a permanent that refers to the 'enchanted [object or player]' refers to whatever object or player that permanent is attached to, even if the permanent with the ability isn't an Aura"*, whereas under **CR 301.5f**, *"An ability of a permanent that refers to the 'equipped creature' refers to whatever creature that permanent is attached to, even if the permanent with the ability isn't an Equipment."* Under **CR 608.2h**, if the Aura/Equipment or its host left its zone before resolution, last known information is used (and under **CR 400.7j**, earlier same-effect moves into public zones can be tracked via `env[:"$moved_objects"]`).

**Fix:**
- **Split the IR subject reference in two:** Replaced `:attached_creature` with `:enchanted_object` (CR 303.4m) and `:equipped_creature` (CR 301.5f) in `Op`, `IR.Validator`, `Loader`, `Slots`, `IR.Eval`, and `templates/subjects.yaml` (`enchanted_creature_object -> "enchanted_object"`, `equipped_creature_object -> "equipped_creature"`).
- **Unified host lookup & LKI preservation (`lib/preme/ir/eval.ex`):**
  - `attached_source_host_ref/3` reads live `obj.attached_to` when `src_oid` is on `:battlefield` (so an unattached live Equipment on `:battlefield` resolves to `[]` per CR 608.2h), falling back to `lookup_lki(state, src_oid, ctx).attached_to` when `src_oid` has departed.
  - `do_resolve_refs(state, :enchanted_object, ctx, _env)` returns `[{:object, oid}]` for any integer `oid` (preserving departed hosts in `resolve_refs/4` so `{:controller_of, _}`, `{:owner_of, _}`, `{:deal_damage_from, _}`, `{:copy_of, _}`, `{:object_stat, _}`, and CR 400.7j `resolve_objects/4` work, while live-only resolvers `resolve_live_refs/4` and `resolve_objects/4` drop departed objects), and `[{:player, pid}]` for a non-lost player (CR 303.4c / CR 800.4a).
  - `do_resolve_refs(state, :equipped_creature, ctx, _env)` returns `[{:object, oid}]` iff the host is a `:battlefield` `:creature` (checking live characteristics when live, or `%LKI{zone: :battlefield, characteristics: %{types: types}}` when departed), and `[]` otherwise (so an Equipment whose former host stopped being a creature resolves to `[]` per CR 301.5f).
  - Removed the redundant `:attached_creature` special case from `resolve_objects_for_info/4`.
- **Static & trigger templates (`templates/subjects.yaml`, `templates/prefixes.yaml`):**
  - Updated `equipped_creature` (`static_singular`) in `templates/subjects.yaml` to `["and", ["attached", "permanent", ["type", "creature"]]]` (CR 301.5f), keeping `enchanted_creature` as `["and", ["attached", "permanent"]]` (CR 303.4m).
  - Dropped `["type", "creature"]` from Aura `"enchanted creature"` triggers whose event does not already require a creature: `trigger_attached_dies` (`event: "dies"`, CR 700.4) -> `filter: ["predicate", "attached"]`, and split `trigger_attached_becomes_untapped` (`"equipped creature"`, keeping `["type", "creature"]` per CR 301.5f) from `trigger_enchanted_becomes_untapped` (`"enchanted creature"` -> `filter: ["predicate", "attached"]`, CR 303.4m).
  - Kept `["and", ["attached", ["type", "creature"]]]` on `trigger_attached_attacks` (`event: "attacks"`) and `trigger_attached_combat_damage_player` (`event: ["damage", "combat", "player"]`), whose events already require a creature (CR 508.1a, CR 510.1a).
- **Foundations IR changes (12 cards, updated in `baselines/pool_coverage.tsv`):**
  1. *Adventuring Gear* L1: `:attached_creature` -> `:equipped_creature` (CR 301.5f).
  2. *Starlight Snare* L2: `:attached_creature` -> `:enchanted_object` (CR 303.4m).
  3. *Angelic Destiny* L3: `filter: {:predicate, {:and, [:attached, {:type, :creature}]}}` -> `filter: {:predicate, :attached}` (CR 303.4m + CR 700.4).
  4. *Basilisk Collar*, *Celestial Armor*, *Fireshrieker*, *Fishing Pole*, *Goldvein Pick*, *Leyline Axe*, *Pirate's Cutlass*, *Quick-Draw Katana*, *Swiftfoot Boots* (9 Equipment cards): `"Equipped creature"` static filter `{:and, [:attached, :permanent]}` -> `{:and, [:attached, :permanent, {:type, :creature}]}` (CR 301.5f).

#### 19.5.2 Real-Game & Unit Test Plan

- **Real-game Foundations test (`test/preme/batch_h_attached_creature_test.exs`):**
  - *Starlight Snare* (L2 compiling to `:enchanted_object`) + *High Fae Trickster* + *Imprisoned in the Moon* + *Bear Cub*: confirms *Starlight Snare*'s ETB trigger resolves via LKI and taps *Bear Cub* after it becomes a noncreature land and SBA CR 704.5m puts *Starlight Snare* into its owner's graveyard.
- **Focused unit tests (`test/preme/batch_h_attached_creature_test.exs`):**
  1. Live Aura on a noncreature resolves `:enchanted_object` to `[{:object, host_oid}]` and `:equipped_creature` to `[]`.
  2. Departed attachment with a live noncreature host resolves `:enchanted_object` to `[{:object, host_oid}]` and `:equipped_creature` to `[]` (CR 301.5f).
  3. Live unattached Equipment on `:battlefield` resolves both to `[]` (CR 608.2h).
  4. Departed creature host is preserved in `Eval.resolve_refs/4` (enabling `{:controller_of, _}`, `{:owner_of, _}`, `{:object_stat, _}`, `{:deal_damage_from, _}`, `{:copy_of, _}`, and CR 400.7j `env[:"$moved_objects"]` tracking) while `Eval.resolve_live_refs/4` and `Eval.resolve_objects/4` return `[]`.
  5. Aura attached to `{:player, pid}` resolves `:enchanted_object` to `[{:player, pid}]` while `lost?: false` and `[]` once `lost?: true` (`:equipped_creature` always `[]`).
  6. Aura attached to a live graveyard object resolves `:enchanted_object` to `[{:object, oid}]` (`:equipped_creature` `[]`).
  7. Template compilation tests verifying `:enchanted_object`, `:equipped_creature`, and trigger filters across `:dies`, `:becomes_untapped`, and `:attacks`.
- **Oracle regression check:** Full `HEX_OFFLINE=1 mix preme.oracle` run passes with zero regressions.

---

### 19.6 Implementation Modules & Test Matrix

| File | Role |
| --- | --- |
| `lib/preme/card_pool.ex` | Pure pool loader (`:foundations`, `:vintage`, Un-card exclusion from `default-cards`, Foundations ID set). |
| `lib/preme/templates/fingerprint.ex` | Canonical deterministic SHA-256 IR fingerprinting (`:erlang.term_to_binary/2` with `[:deterministic]`). |
| `lib/preme/templates/pool_coverage.ex` | Parallel, deterministic, multi-face, non-short-circuiting coverage & blocker analyzer + JSONL/summary emitters. |
| `lib/preme/templates/baseline.ex` | Read/write/diff `baselines/pool_coverage.tsv` with hard Foundations invariance failure. |
| `lib/preme/templates/clause_recorder.ex` | Compile-time `@on_definition` / `@before_compile` AST head + body recorder (`head`, `guards`, `regexes`, `allowed_keys`, `opt_reads`, `body_patterns`) for drift-free introspection. |
| `lib/preme/templates/manifest.ex` | Code-generated compiler manifest (`build/0`, `to_json/1`, `to_text/1`, snapshot ratchet check). |
| `lib/preme/templates/manifest_gaps.ex` | Mechanical diff of `IR.Validator` + runtime (`Eval`, `VM`, `LibraryActions`, `Triggers`, `Replacements`, `Layers`) vs `Loader` + `Slots`. |
| `lib/preme/templates/dry_run.ex` | In-memory proposed YAML loader, per-entry validator, D18/D19 checker, parallel pool diff, reviewer-friendly report. |
| `lib/preme/templates/loader.ex`, `slots.ex`, `matcher.ex`, `checker.ex`, `ir/validator.ex`, `ir/eval.ex`, `effects/vm.ex`, `effects/library_actions.ex`, `triggers.ex`, `replacements.ex`, `layers.ex`, `subtypes.ex` | Expose `manifest_tables/0` (on `Loader`, `Slots`, `Matcher`, `Validator`), promote local option-key lists to module attributes, attach `ClauseRecorder`, expose `Subtypes.all_permanent_subtypes/0`, add `Loader.load_with_additions/2`, and add pool-wide D18/D19 checks to `Checker` (zero runtime behaviour change beyond the `:attached_creature` fix). |
| `lib/preme/card_loader.ex` | Expose existing `parse_type_line/2`, `parse_stat/1`, `dynamic_pt_covered?/3` as `@doc false` helpers for `PoolCoverage` parity. |
| `lib/preme/ir/eval.ex` | CR 303.4m / CR 608.2h fix for `:attached_creature` + unified `attached_source_host_ref/3`. |
| `lib/mix/tasks/preme.{coverage,manifest,dry_run}.ex` | CLI tasks for coverage/baseline, manifest/gaps/ratchet, and proposed-template dry run. |
| `baselines/pool_coverage.tsv`, `baselines/compiler_manifest.json` | Committed Vintage-pool compilation baseline and compiler manifest ratchet snapshot. |
| `test/preme/batch_h_tooling_test.exs`, `test/preme/batch_h_attached_creature_test.exs` | Unit & integration tests for pool, coverage, baseline diff, manifest ratchet, gap detector, dry run, and `:attached_creature` real-game + unit tests. |

---

## 20. Batch J: Compiler Plumbing Past Foundations

Design note for Batch J: closing all fifty plumbing blocks catalogued in `data/pass/plumbing-pieces.json`, fixing false gaps in `Preme.Templates.ManifestGaps`, and extending `Preme.Templates.DryRun` with subject/nested template provenance and CR 607.2a linked-exile warnings.

Under D5 ("Tier rules settled 2026-12-04"), **Batch J adds zero entries to `templates/*.yaml`**. Every change below extends only the compiler (`Normalizer`, `Slots`, `Matcher`, `Loader`), `IR.Validator` (and targeted runtime/projection guards where verification uncovered a bug), `Manifest`/`ManifestGaps`, and `DryRun`. Every block is verified directly against `lib/` and `data/rules/MagicCompRules.txt` (effective 2026-11-06) before implementation, and proven with fixture-only template compilation tests plus game-level tests wherever a newly admitted IR shape reaches an untested runtime path.

### 20.1 Verification Summary of All 50 Blocks

Independent code verification of all 50 entries in `data/pass/plumbing-pieces.json` against `lib/` found that **all 50 have implemented runtime semantics** (0 `DO_NOT_BUILD`):
- **37 `BUILD`**: runtime already executes the full meaning; only compiler (`Normalizer`, `Loader`, `Slots`, `Matcher`, `Subtypes`), `Targeting`, or `IR.Validator` blocks it.
- **13 `BUILD_BOUNDED`**: runtime executes the meaning for a well-defined subset, requiring explicit bounds or small defensive fixes (in `Validator`, `Matcher`, `Eval`, `LibraryActions`, `VM`, or `Projection.Descriptions`) so ambiguous or unimplemented shapes remain rejected (notably `"-1/-1"` counters without CR 704.5q annihilation, hidden-information mandatory `look_top_and_pick`, `:triggering_object` on `filter: :self` triggers, `:sacrificed_cost_object` in spell targets, and `:lki_counter_count` vs `:triggering_move`).

---

### 20.2 Normalizer Extensions (`Preme.Templates.Normalizer`, `AbilityWords`) — Blocks #1–#2

#### 20.2.1 Order of Operations

`Normalizer.normalize/2` runs in strict order so flavor words and ability words are removed **before** self-name and pronoun normalization (preventing a card whose flavor word contains its own name—e.g. *Typhoid Mary, Fractured*'s `• Example Mode — Draw two cards.` or *Dathon and Picard at El-Adrel*'s `• Temba, His Arms Wide — ...`—from turning into `• {SELF} — ...` or rewriting a flavor-word pronoun):

1. Split on `\r?\n`, assign 1-based line numbers, group modal bullets (`• ...`) onto their header line.
2. Strip parenthesized reminder text (CR 207.2).
3. Strip CR 207.2c ability words (`AbilityWords.strip_prefix/1`) and CR 207.2d flavor words (`Normalizer.strip_flavor_word/1`) on:
   - top-level ability lines (`<Flavor> — <Body>`),
   - Saga chapter lines (`<Chapters> — <Flavor> — <Body>` -> `<Chapters> — <Body>`), and
   - modal bullet lines (`• <Flavor> — <Body>` -> `• <Body>`, and Tiered `• <Flavor> — {<cost>} — <Body>` -> `• {<cost>} — <Body>`), **except** when the group header is a CR 614.12c anchor-choice header (`As ... enters, choose <A> or <B>.`).
4. Normalize self-references (outside `"..."` quotes, with proper-name `"named ..."` masking and subtype-position guards) and unambiguous legendary third-person pronouns.
5. Normalize `{SELF}` vs `{GRANTOR}` inside quoted spans (unchanged semantics, with `self_granting_clauses?` continuing to work because Step 4 normalizes legendary `he`/`she` to `it`).

#### 20.2.2 Block #1 — `plumbing:normalizer_flavor_words` (CR 207.2d)

CR 207.2c lists 66 ability words in `data/rules/MagicCompRules.txt` (all 66 are already in `AbilityWords.@ability_words`). Two non-CR-listed ability words appear in Vintage (`Corrupted` on 24 cards, `Will of the Planeswalkers` on 5 cards) and behave identically to flavor words.

**How `Normalizer` distinguishes a flavor word from an ability word, a cost, a keyword, a modal header, or a mode/table label** (audited exhaustively against all 32,454 Vintage-minus-Un cards: **489/489 true positives, 0 false positives**):

1. **Ability word (CR 207.2c) runs first:** `AbilityWords.strip_prefix/1` strips any exact CR 207.2c `<AbilityWord> — ` prefix on top-level lines.
2. **Unspaced em-dash (`<Prefix>—<Rest>`, no spaces around `—`) is NEVER stripped:** preserves every parameterized keyword cost (`Ward—Pay 7 life.`, `Equip—...`, `Suspend 3—...`, `Kicker—...`, `Flashback—...`, `Escape—...`, `Cumulative upkeep—...`, `Morph—...`, `Partner—...`) and d20 ranges (`1—9 | ...`).
3. **Trailing em-dash (modal header ending in ` —`) is NEVER stripped:** preserves `Choose one —`, `When {SELF} enters, choose one —`, `At the beginning of <step>, choose an unused mode —`, etc.
4. **Closed rules-bearing spaced-dash prefixes (case-insensitive) are NEVER stripped:**
   - `exhaust` (CR 702.177), `power-up` (CR 702.193), `max speed` (CR 702.178), `boast` (CR 702.142), `to solve` (CR 720.3a), `solved` (CR 702.169 / CR 720.3c), `forecast` (CR 702.57), `companion` (CR 702.139), `∞` (CR 702.186).
5. **Structural non-flavor guards (NEVER stripped):**
   - Prefix starts with `+` or `{` (Spree `+ {1} — `, Pawprint `{P} — `, Tiered `{0} — `).
   - Prefix starts with `Prototype ` (CR 702.160: `Prototype {1}{W} — 2/2`).
   - Prefix contains `|` (d20 / Station table rows: `1 | Trapped! — ...`, `8+ | Multivector Assault Mode — ...`).
   - Prefix is a die-roll result `^\d+(?:\s+or\s+\d+)?$` (*Comet, Stellar Pup*: `1 or 2 — `, `3 — `, `4 or 5 — `, `6 — `; does **not** block flavor words like `10,000 Needles — `).
   - Prefix ends with `faces a villainous choice` (case-insensitive, CR 701.55 mid-sentence ` — `). Note that a line with BOTH a leading flavor word AND a later `faces a villainous choice —` strips only the leading flavor word (splitting on `" — "` with `parts: 2`, never globally).
   - Prefix contains an unbalanced `"` (prevents stripping across a quoted ability like `"Landfall — ..."`).
6. **Saga chapter lines (`^[IVX]+(?:,\s*[IVX]+)* — `):** Keep the chapter prefix `<Chapters> — `, and if the remainder itself begins with `<Flavor> — <Body>` passing guards 4–5, strip only `<Flavor> — ` (producing `<Chapters> — <Body>`, e.g. `III — Ultimate Jecht Shot — Each opponent...` -> `III — Each opponent...`).
7. **Modal bullet lines (`• `) & CR 614.12c anchor-word guard:** If the group's stripped header is a CR 614.12c anchor-choice header (`~r/\AAs .+ enters, choose .+? or .+?\./i`, e.g. *Monastery Siege*'s `"As {SELF} enters, choose A or B."`, *Mirrodin Besieged*, *Phenomenon Investigators*), **do NOT strip bullet prefixes** (`• Khans — ...`, `• Dragons — ...`, `• Mirran — ...`, `• Believe — ...` are rules-bearing linked anchor words per CR 614.12c, never flavor words). Otherwise strip the bullet marker `• `, apply the same single-prefix flavor stripper (guards 4–5) so `• Hail — Return ...` -> `• Return ...` and Tiered `• Thunder — {0} — ...` -> `• {0} — ...` (never stripping `{0} — ` because of the `{` guard), then re-attach `• `.

**Required unit test cases:** ability word (`Landfall — ...`), top-level flavor word (`Rapid-fire Battle Cannon — ...`, `10,000 Needles — ...`, `I. AM. TALKING! — ...`, `Corrupted — ...`), bullet flavor word (`• Hail — ...`, `• Typhoid Mary — ...`), Tiered bullet (`• Thunder — {0} — ...`), CR 614.12c Siege anchor bullets preserved (*Monastery Siege*: `• Khans — ...`, `• Dragons — ...`), Saga chapter + flavor word (`III — Ultimate Jecht Shot — ...`), unspaced keyword cost (`Ward—Pay 7 life.`), spaced keyword (`Boast — {1}{R}: ...`, `Exhaust — ...`, `Forecast — ...`), modal header (`Choose one —`), die-roll label (`1 or 2 — ...`, `• 2 — menace`), villainous choice (`... faces a villainous choice — ...`), and `|` table row (`1 | Trapped! — ...`).

#### 20.2.3 Block #2 — `normalizer_self_ref` (CR 201.5 & CR 201.5c)

1. **`"this <word>"` self-reference normalization (with explicit reviewer confirmation on `"this spell"`):**
   - **Foundations conflict flagged for reviewer:** 20 Foundations cards (*Burst Lightning*, *Divine Resilience*, *Luminous Rebuke*, *Arcane Epiphany*, *Curator of Destinies*, *Arbiter of Woe*, *Blasphemous Edict*, *Koma, World-Eater*, *Tolarian Terror*, *Eaten Alive*, *Thrill of Possibility*, *Ghalta, Primal Hunger*, *Grow from the Ashes*, *Into the Roil*, *Seize the Spoils*, *Harbinger of the Tides*, *Sphinx of the Final Word*, *Sanguine Indulgence*, *Bolt Bend*, *Rite of Replication*) contain `"this spell"` outside reminder text, and all existing `templates/*.yaml` patterns match `{SELF}` (zero templates match literal `"this spell"`). Across all 32,454 Vintage cards, `"this spell"` (1,247 occurrences + 130 `"this spell's"`) is 100% a CR 201.5 self-reference to the spell on the stack. Removing `"spell"` from self-ref normalization would break 20 Foundations cards and violate Foundations invariance (Item 5) unless templates were edited (prohibited in Batch J).
   - **Proposed rule:**
     - **Generic object-zone nouns** (`permanent`, `card`, `token`, `spell`, `emblem`) always rewrite `"this <noun>"` -> `{SELF}`.
     - **Never rewritten:** `"this ability"`, `"this turn"`, `"this way"`, `"this mana"`, `"this door"`, `"this phase"`, `"this step"`, `"this combat"`, `"this game"`, `"this effect"`, `"this cost"`, `"this process"`, `"this activation"`, `"this one"`, `"this draft"`, `"this booster"`, or any non-matching word.
     - **Type/subtype-gated `"this <word>"`:** Thread `types` and `subtypes` (or parsed `type_line`) into `Normalizer.normalize/2`'s `info` map from all 6 production callers (`CardLoader`, `Templates`, `PoolCoverage`, `DryRun`, `Checker`, `Coverage`). When `info` supplies card `types`/`subtypes`: rewrite `this <word>` (case-insensitive, word-bounded—so possessives like `"this Vehicle's"` -> `"{SELF}'s"`) iff `<word>` is a generic object-zone noun, OR one of the card's own card types or subtypes, OR one of the 7 permanent animation/bestow base types (`creature`, `land`, `artifact`, `enchantment`, `planeswalker`, `Aura`, `Equipment` — required for *Chronatog Totem*, an `Artifact` that animates and says `"This creature"`, and Bestow cards *Glyph Elemental* / *Nyxborn Hydra*, `Enchantment Creature` cards without `Aura` on the type line that say `"this Aura"`). When `info` omits `types`/`subtypes` (e.g. `Normalizer.normalize_self_nouns/1` for quoted granted abilities or legacy test maps `%{name: "..."}`), fall back to the closed 19-noun set (existing 11 + `Vehicle`, `Saga`, `Siege`, `Spacecraft`, `Class`, `Case`, `Room`, `emblem`), which has **0 false positives across all 32,454 Vintage cards** (and rejects `"this door"` on Rooms).
2. **CR 201.5c shortened legendary names (without comma or `" the "`):**
   - Replace single `short_legend_name/2` logic with a deterministic candidate list `short_legend_names/2` (keeping `short_legend_name/2` returning the primary candidate for backward compatibility, and updating `Checker` to use `short_legend_names/2`):
     1. **Comma stem:** prefix before `","` — lower length floor from `>= 3` to `>= 1` (covers *Me, the Immortal* -> `Me`, *MJ, Rising Star* -> `MJ`, *Ao, the Dawn Sky* -> `Ao`, *Q, Stacking the Deck* -> `Q`; use `(?<![A-Za-z0-9{])` left boundary so `Q` cannot match `{Q}`).
     2. **`" of "` BEFORE `" the "`:** fixes 51 Vintage legends containing both `" of "` and `" the "` (e.g. *Durnan of the Yawning Portal*, *Kaalia of the Vast*, *Elrond of the White Council*) that currently produce bogus `"Durnan of"` / `"Kaalia of"` instead of `"Durnan"` / `"Kaalia"`, plus 25 plain `" of "` legends (*Jedit Ojanen of Efrava* -> `Jedit Ojanen`). (0 legends have `" the "` before `" of "`.)
     3. **`" the "` stem** and **`" and "` stem** (*Shang-Chi and the Ten Rings* -> `Shang-Chi`).
     4. **Titled legends (`Title + Last` and `Title + First`):** when the full name (or pre-comma stem, for *Ensign Harry Kim, Operations* -> `Ensign Kim`) begins with a closed title (`Dr.`, `Captain`, `Commander`, `Lieutenant`, `Ensign`, `Professor`, `Major`, `General`, `Admiral`, `Sergeant`, `Inspector`), derive `"<Title> <LastWord>"` (*Dr. Beverly Crusher* -> `Dr. Crusher`, *Commander Raffi Musiker* -> `Commander Musiker`, *Dr. Leonard "Bones" McCoy* -> `Dr. McCoy`). For `King`/`Queen`/`Lord`/`Lady` + `<First> <RomanNumeral>` (*King Darien XLVIII*), derive `"<Title> <First>"` (`King Darien`).
     5. **First-word fallback on multi-word legendary names without `,` / ` of ` / ` the `:** (*Darigaaz Reincarnated* -> `Darigaaz`, *Arni Brokenbrow* -> `Arni`, *Niv-Mizzet Reborn* -> `Niv-Mizzet`, *Edgar Markov* -> `Edgar`, *Ajani Vengeant* -> `Ajani`, *Chandra Ablaze* -> `Chandra`, *Garruk Relentless* -> `Garruk`, *Kaito Shizuki* -> `Kaito`, *Karn Liberated* -> `Karn`, etc.), strictly excluded if the first word is an article/title (`The`, `A`, `An`, `Dr.`, `King`, `Captain`, etc.), a **non-planeswalker** card type or subtype (`Sliver`, `Dragon`, etc. — planeswalker subtypes from CR 205.3j are intentionally allowed here and protected in subtype position by item 3's subtype-position guard), or a common English/MTG word (`Space`, `Grand`, `High`, `Elder`, `Master`, `Great`, `Dark`, `Iron`, `Soul`, etc.), and never replacing inside a token-creation declaration (`create <Name>, a ...` like *Marit Lage's Slumber*).
   - Apply candidates longest-first after full `name` replacement.
3. **Fixing false self-name normalizations:**
   - **Subtype-position guard:** Never rewrite `<name>` to `{SELF}` when:
     - immediately preceded by `non-` (*Gideon, the Oathsworn*: `non-Gideon creatures`), OR
     - immediately followed by `\s+(?:creatures?|planeswalkers?|cards?|spells?|permanents?|tokens?|lands?|artifacts?|enchantments?)` (*Assembly-Worker*: `Target Assembly-Worker creature`, *Lizard, Connors's Curse*: `a green Lizard creature`, *Lukka*: `a Lukka planeswalker`), OR
     - `<name>` is a known subtype (`Subtypes.permanent_subtype?/1`) AND immediately preceded by `\b(?:a|an|each|all|target|other|another)\s+(?:(?:white|blue|black|red|green|colorless)\s+)?` (*Coward*: `becomes a Coward in addition`, *Garruk, Cursed Huntsman*: `on each Garruk you control`).
   - **Literal-name masking (CR 201.5 / CR 707.9b / CR 701.42 / CR 712):** Before self-name or shortened-legend replacement (both outside and inside quotes), mask only the captured `<ProperNameSpan>` in:
     - `(?i:\bnamed)\s+(<ProperNameSpan>)` (multi-word `"named <CardName>"` spans including comma/and lists, stopping at lowercase non-connector words),
     - `(?i:\bcreates?)\s+(<ProperNameSpan>),\s+(?:a|an)\b` (named token declarations in any letter case, e.g. sentence-initial `"Create Tamiyo's Notebook, a..."`),
     - `(?i:\bnames?\s+(?:is|are))\s+(<ProperNameSpan>)` (copy name overrides such as `"except its/his/her name is <Name>"`; keeping `"name is"` unmasked preserves legendary possessive `"her name"` -> `"its name"`),
     - `(?i:\bmeld(?:\s+them)?\s+into)\s+(<ProperNameSpan>)` (meld result names such as `"meld them into Urza, Planeswalker"`),
     - any distinct declared token name from `"create <TokenName>, a(n)"` that strictly extends one of the card's own names without being a substring of any self-name (protecting follow-up references like `"attached to Stangg Twin"` and `"noted for Volo's Journal"` while never masking `"Minsc & Boo"` or `"Marit Lage's Slumber"`).
   - **Named token's own name inside `:token_ability`:** Sentence #41 (*The Sentry, Golden Guardian*: `...creates The Void, a legendary 5/5 ... with "<mandatory attack for named source>"`) refers to the token's own name inside a quoted token ability, not the card's own name; left out of `Normalizer` (which normalizes a card's own text) and noted for future `:token_ability` context threading.
4. **Gendered third-person pronouns (`he`/`him`/`his`/`himself`/`she`/`her`/`herself`):**
   - Pool-wide audit across 32,454 Vintage cards: 156 faces contain a gendered pronoun; 154 are Legendary characters referring unambiguously to `{SELF}`, 1 is a bullet flavor word stripped by Block #1 (*Dathon and Picard at El-Adrel*), and 1 is non-legendary (*Liliana's Defeat*, referring to `"that permanent"`).
   - **Unambiguous rule:** On **`:legendary` cards only**, outside `"..."` quotes and outside `"named ..."` masks, normalize gendered third-person singular pronouns to neuter **`it` / `its` / `itself`** (preserving initial capitalization; NOT `{SELF}`, matching Oracle convention and existing templates like `"When {SELF} enters, it deals ..."` and `"If {SELF} is a Scout, it becomes ..."`):
     - `he` / `she` / `him` -> `it` (`He`/`She` -> `It`; `he's`/`she's` -> `it's`),
     - `his` -> `its` (`His` -> `Its`),
     - `himself` / `herself` -> `itself`,
     - `her` -> `its` **only** when immediately followed by a closed possessive head noun/adjective (`owner's`, `owner`, `controller's`, `controller`, `power`, `toughness`, `loyalty`, `name`, `other`, `additional`, `mana`, `base`, `morph`, `sneak`, `ability`, `abilities`, `color`, `colors`, `type`, `types`, `subtype`, `subtypes`, `supertype`, `supertypes`, `activated`, `triggered`, `static`), else `it` (object position: `on her.` -> `on it.`, `put her into her owner's library` -> `put it into its owner's library`, and *Elektra, Femme Fatale*'s `you may have her deal 2 damage to you.` -> `you may have it deal 2 damage to you.`).
   - Because this runs before `self_granting_lead_in?`, *Nog, Ambitious Cadet*'s `"If {SELF} is a Rogue, he becomes ... and gains \"Whenever Nog becomes tapped, surveil 2.\""` automatically normalizes `he` -> `it` and binds `{SELF}` instead of `{GRANTOR}`.
   - On non-legendary cards (e.g. *Liliana's Defeat*), gendered pronouns are **left untouched** (referent cannot be determined from card metadata alone).

---

### 20.3 Verification & Design of Blocks #3–#50

#### 20.3.1 Master Verdict Table (All 50 Blocks)

| # | Block ID | Verdict | Files Touched | Bounded Guard / Key Note |
| ---: | --- | --- | --- | --- |
| 1 | `plumbing:normalizer_flavor_words` | `BUILD_BOUNDED` | `normalizer.ex`, `manifest.ex` | Closed rules-bearing + structural guards (§20.2.2) |
| 2 | `normalizer_self_ref` | `BUILD_BOUNDED` | `normalizer.ex`, `checker.ex`, `card_loader.ex`, `templates.ex`, `pool_coverage.ex`, `dry_run.ex`, `coverage.ex`, `manifest.ex` | Keeps `"this spell"` (§20.2.3); subtype & `"named ..."` guards; legendary-only gendered pronouns |
| 3 | `plumbing:slots_creature_token_extra_types` | `BUILD` | `slots.ex` | CR 205.3d subtype-type correlation checked via `Subtypes` |
| 4 | `plumbing:loader_trigger_leaves_battlefield` | `BUILD` | `loader.ex` | Add `"leaves_battlefield"` to `@trigger_event_atoms` |
| 5 | `plumbing:loader_activated_activation_condition` | `BUILD` | `loader.ex`, `matcher.ex`, `slots.ex`, `stack.ex` | Conjoin envelope + suffix conditions; pass `from_object_id` in `Stack.check_activation_condition` |
| 6 | `plumbing:slots_cost_list_sacrifice_general` | `BUILD` | `slots.ex` | `flat_map` for `"Sacrifice {SELF} and ..."`; scope `:other` per disjunct |
| 7 | `plumbing:look_top_and_pick_up_to` | `BUILD_BOUNDED` | `validator.ex`, `loader.ex`, `library_actions.ex` | Reject `up_to?: false` on hidden filtered picks (CR 400.2 / 701.20e / 701.23b); auto-resolve forced all-revealed sets except `:library_top` with >= 2 cards |
| 8 | `plumbing:loader_layer4_type_change_direct` | `BUILD` | `loader.ex` | Closed card types & permanent subtypes; reject empty/no-op spec |
| 9 | `plumbing:slots_literal_brace_tap` | `BUILD` | `slots.ex` | Add `T` (not `Q`) to `@known_literal_brace_re` |
| 10 | `plumbing:loader_additional_cost_direct` | `BUILD` | `loader.ex` | Direct `"cost"` and map elements inside `"choice"` |
| 11 | `plumbing:validator_triggering_object_with_target` | `BUILD_BOUNDED` | `validator.ex`, `matcher.ex` | Keep forbidden on `filter: :self` triggers with object targets; tighten `Matcher` typed-pronoun ambiguity check |
| 12 | `plumbing:loader_create_token_literal_spec` | `BUILD` | `loader.ex`, `validator.ex` | Literal map in `custom`, `custom_with_abilities`, `custom_named`, `custom_named_with_abilities`; optional `nil` P/T for noncreature non-Vehicle tokens (CR 208.3) |
| 13 | `plumbing:loader_layer2_set_controller_subject` | `BUILD` | `loader.ex` | Delegate non-sentinel `who` to `decode_subject_ir/1` |
| 14 | `plumbing:loader_trigger_source_controller` | `BUILD` | `loader.ex` | Expose `"source_controller"` (`"you" \| "opponent"`) on triggered envelopes |
| 15 | `plumbing:slots_planeswalker_subtype` | `BUILD` | `subtypes.ex`, `slots.ex`, `manifest.ex` | Closed 87-entry CR 205.3j table + dedicated `:planeswalker_subtype` slot |
| 16 | `value_count_players` | `BUILD` | `validator.ex`, `eval.ex` | Widen `{:count, subj}` to `validate_subject_expr`; filter `lost?: true` players in `Eval` |
| 17 | `counter_pt_nonstandard` | `BUILD_BOUNDED` | `characteristics.ex`, `validator.ex`, `loader.ex`, `slots.ex`, `preflight.ex` | Allow canonical same-sign non-zero `+X/+Y` / `-X/-Y` (CR 122.1a) on permanents (Batch S subsequently enabled `"-1/-1"` via CR 704.5q) and reject on players |
| 18 | `plumbing:loader_delayed_trigger_once` | `BUILD` | `loader.ex`, `validator.ex` | Expose `"once"` boolean on all 3 `create_delayed_trigger` clauses; boolean guard in Validator |
| 19 | `plumbing:loader_layer6_grant_keyword_param` | `BUILD` | `loader.ex`, `continuous_effect.ex` | Shared `decode_keyword_entry_ir/1` (`crew`, `ward`, `hexproof_from`, `protection: everything`) |
| 20 | `plumbing:loader_value_sum_stat` | `BUILD` | `loader.ex` | Add `["sum_stat", "power" \| "toughness", subj]` |
| 21 | `plumbing:loader_activated_max_per_turn` | `BUILD` | `loader.ex`, `matcher.ex` | Expose `"max_per_turn"` in Loader; parse `"no more than N times each turn"` + compound sentences in Matcher |
| 22 | `plumbing:loader_layer5_set_colors_direct` | `BUILD` | `loader.ex` | Add `["layer5", ["set_colors", colors_or_ref]]` |
| 23 | `plumbing:loader_token_named_with_abilities` | `BUILD` | `loader.ex`, `slots.ex`, `validator.ex` | Add `custom_named_with_abilities` + inline/list abilities (flattened 1 level); CR 208.3 `nil` P/T for noncreature tokens |
| 24 | `plumbing:slots_proper_name_comma` | `BUILD_BOUNDED` | `slots.ex` | Allow `, (?:the )?[A-Z]` inside `@proper_name_frag` (never swallowing `, a Wolf` / `, an Elf`) |
| 25 | `plumbing:loader_copy_of_literal_exceptions` | `BUILD` | `loader.ex` | Literal map `add_subtypes`/`add_keywords`/`add_abilities` in `copy_of` |
| 26 | `plumbing:loader_token_keyword_param` | `BUILD` | `loader.ex` | Reuse `decode_keyword_entry_ir/1` inside `decode_keywords_ir/1` |
| 27 | `plumbing:loader_value_neg` | `BUILD` | `loader.ex` | Add `["neg", inner]` to `decode_value_ir/1` |
| 28 | `plumbing:matcher_semicolon_keywords` | `BUILD` | `matcher.ex` | Accept `"; "` alongside `", "` in `split_keyword_tokens/1` |
| 29 | `plumbing:slots_cost_list_tap_objects_general` | `BUILD` | `slots.ex` | Singular & plural permanent/subtype `"Tap ... untapped ... you control"` |
| 30 | `plumbing:validator_spell_sacrificed_cost_object` | `BUILD_BOUNDED` | `validator.ex`, `card_loader.ex`, `pool_coverage.ex` | Allow in spell `effect`/`modes`, keep forbidden in `targets` (CR 601.2c); shared card-level check in `CardLoader` & `PoolCoverage` |
| 31 | `plumbing:loader_unless_action_general` | `BUILD` | `loader.ex`, `slots.ex` | Literal alternative maps in `decode_unless_alts_ir/1` + plural/count>1 `:unless_action` forms |
| 32 | `plumbing:matcher_anaphora_condition_self` | `BUILD_BOUNDED` | `matcher.ex` | Set `condition_mentions_self?` only when condition references `:self` and NOT `:triggering_object` |
| 33 | `plumbing:validator_attached_to_slot_bf` | `BUILD_BOUNDED` | `validator.ex`, `eval.ex`, `matcher.ex`, `checker.ex`, `loader.ex` | Bound to `:battlefield_objects`/`:target_spec`; fix CR 608.2b short-circuit in `Eval`; wire `Matcher`/`Checker` |
| 34 | `plumbing:validator_delayed_trigger_triggering_move` | `BUILD_BOUNDED` | `validator.ex` | Separate `:allow_triggering_move_track?` so `:lki_counter_count` stays `filter == :self` |
| 35 | `plumbing:matcher_may_sacrifice_anaphoric_it` | `BUILD_BOUNDED` | `matcher.ex`, `descriptions.ex` | Bound `:it` to `{:ok, :self}`; fix `cost_introduces_object?/1` and `Descriptions.format_cost_element/2` |
| 36 | `plumbing:loader_layer7b_set_base_pt_literal` | `BUILD_BOUNDED` | `loader.ex` | Bound literal `[p, t]` to non-negative integers (matching Validator/Layers) |
| 37 | `plumbing:targeting_attached_to_source` | `BUILD` | `targeting.ex` | Populate `attached_to_source?` (with live-unattached vs departed-LKI parity with `Eval`/`VM`) |
| 38 | `plumbing:slots_grant_loyalty_ability` | `BUILD` | `slots.ex` | Drop `not loyalty_ability?` from `valid_grantable_ability?/1` (keep on emblems); normalize leading `[0]:`/`[+N]:`/`[−N]:` |
| 39 | `plumbing:slots_token_ability_cda` | `BUILD_BOUNDED` | `slots.ex` | Split `valid_token_ability?/1` allowing CDA statics (`layer7a`/`all_creature_types`) + `equip?`; keep `valid_grantable_ability?` battlefield-only |
| 40 | `state_trigger_intervening_if` | `BUILD` | `validator.ex` | Drop `and is_nil(Map.get(ab, :condition))` in `validate_state_trigger_opt/2` |
| 41 | `trigger_nth_card_drawn_any_player` | `BUILD` | `validator.ex` | Allow `:opponent` and `:any` on `{:nth_card_drawn, n}` |
| 42 | `plumbing:loader_triggered_ability` | `BUILD` | `loader.ex` | Add `"triggered"` clause to `decode_ability_ir/1` (`abilities.yaml`) |
| 43 | `plumbing:loader_value_starting_life` | `BUILD` | `loader.ex` | Add `["starting_life", subj]` to `decode_value_ir/1` |
| 44 | `plumbing:matcher_anaphora_self_or_other_creature` | `BUILD_BOUNDED` | `matcher.ex` | Bound `{:or, [:self, creature_pred]}` strictly inside `trigger_filter_matches_creature?/1` |
| 45 | `plumbing:matcher_hexproof_from_qualities` | `BUILD` | `matcher.ex` | Add `"monocolored"`, `"multicolored"`, `"colorless"`, `"colored"` matching `Projection.Descriptions` |
| 46 | `plumbing:matcher_modal_repeat_modes` | `BUILD` | `matcher.ex`, `validator.ex` | Parse repeat-modes header (`allow_repeat_modes?: true`); guard against `unique_modes_per_object?` and relax `valid_mode_count?/3` |
| 47 | `plumbing:validator_loader_sacrifice_by` | `BUILD` | `op.ex`, `validator.ex`, `loader.ex`, `vm.ex`, `descriptions.ex`, `manifest_gaps.ex` | Expose `{:sacrifice_by, payer, obj}`; add `VM.may_option_legal?` & `Descriptions` label; drop from `@vm_internal_frames` |
| 48 | `plumbing:validator_move_zone_from_hand` | `BUILD` | `validator.ex`, `characteristics.ex` | Allow `:hand` (and `:battlefield`) in `validate_move_zone_from/2`; derive `[:hand]` in `Characteristics.source_zones/2` (CR 113.6m) |
| 49 | `plumbing:validator_same_name_as_triggering_object` | `BUILD_BOUNDED` | `validator.ex`, `descriptions.ex` | Allow `{:same_name_as, :triggering_object}` strictly in `mode: :battlefield_objects` + `Projection.Descriptions` formatting |
| 50 | `plumbing:validator_trigger_life_gained_filter` | `BUILD` | `validator.ex` | Allow `:opponent` and `:any` on `:life_gained` triggers |

---

#### 20.3.2 Loader Forms & Examples (`Preme.Templates.Loader`)

- **Trigger events (#4):** `"leaves_battlefield"` in `@trigger_event_atoms` (valid top-level and inside `["any_of", ...]`).
  ```yaml
  event: "leaves_battlefield"
  ```
- **Activated ability fields (#5, #21):** `"activation_condition"` (decoded via `decode_optional_cond_ir/1`) and `"max_per_turn"` (`pos_integer() | "$ref"`) accepted in both `prefixes.yaml` (`kind: "activated"`) and `abilities.yaml` (`kind: "activated"`).
  ```yaml
  kind: "activated"
  cost: "$cost"
  activation_condition: ["not", ["exists", ["objects_in", "battlefield", ["and", ["permanent", ["type", "creature"], ["controller", "you"]]]]]]
  max_per_turn: 2
  ```
- **Triggered ability fields & whole-ability triggered entries (#14, #42):**
  - `"source_controller": "opponent" | "you"` on `prefixes.yaml` triggered envelopes and `abilities.yaml` `"triggered"` entries.
  - Full `kind: "triggered"` in `abilities.yaml` (`decode_ability_ir/1`) with `event`, `filter`, `effect`, plus optional `targets`, `source_zones`, `condition`, `trigger_condition`, `source_controller`, `max_triggers_per_turn`, `caster`, `during`, `first_time_each_turn`, `counter_kind`.
  ```yaml
  kind: "triggered"
  event: ["step_begins", "upkeep"]
  filter: "controller"
  source_zones: ["battlefield", "graveyard"]
  trigger_condition: ["matches", "self", ["in_zone", "your_graveyard"]]
  effect: ["deal_damage", "controller", 1]
  ```
- **Direct additional costs (#10):** `kind: "additional_cost"` accepts direct `"cost": [...]` or `"choice": [{"cost": [...]}, "$ref", ...]` decoded via `decode_cost_list_ir/1`.
  ```yaml
  kind: "additional_cost"
  cost: [["sacrifice", ["and", ["permanent", ["or", [["type", "artifact"], ["type", "creature"]]], ["controller", "you"]]], 1]]
  ```
- **Direct Layer 2, 4, 5, 6, 7b modifications (#8, #13, #19, #22, #36):**
  - `["layer2", ["set_controller", who]]`: accepts `"source_controller"`, `"chosen_opponent"`, or any `decode_subject_ir/1` expression (e.g. `["owner_of", "$target"]`, `"triggering_player"`, `"$who"`).
  - `["layer4", ["type_change", %{"card_types" => ..., "subtypes" => ..., "all_creature_types" => ...}]]`: `"card_types"` is `"keep"` | `["add" | "set", [...]]` (closed `@card_type_atoms`); `"subtypes"` is `"keep"` | `["add" | "set", list_or_ref]` (closed `Subtypes.permanent_subtype?/1` or `["chosen", "creature_type"]` or `"$ref"`); rejects empty/no-op spec.
  - `["layer5", ["set_colors", colors_or_ref]]`: `"$ref"` or list (including `[]` for colorless) of `@card_color_atoms` / `"$ref"` (no duplicate literals).
  - `["layer6", ["grant_keyword", kw_entry]]` (#19) & token `keywords` (#26): shared `decode_keyword_entry_ir/1` accepts plain keyword atoms, `"$ref"`, `["crew", n_or_ref]`, `["ward", costs_or_ref]`, `["hexproof_from", pred]`, and `["protection", "everything"]`.
  - `["layer7b", ["set_base_pt", "$ref" | [p, t]]]`: literal `[p, t]` bounded to non-negative integers (`p >= 0, t >= 0`, matching `Validator` and `Layers`).
- **Custom tokens & copy exceptions (#12, #23, #25, #26):**
  - `decode_custom_token_spec_ir/1` accepts `"$ref"` or a literal YAML map `%{"colors", "types", "subtypes", optional "power", optional "toughness", optional "supertypes", optional "name"}` (CR 205.3d subtype-type correlation enforced; `"power"` and `"toughness"` default to `nil` for noncreature non-Vehicle tokens per CR 208.3, and `Validator.validate_token_pt` enforces non-negative integers iff `:creature in types` or `"Vehicle" in subtypes`, else `nil, nil`).
  - New `["custom_named_with_abilities", name, supertypes, spec, keywords, abilities]` alongside `custom`, `custom_with_abilities`, `custom_named`; `abilities` accepts `"$ref"` or a list of `"$ref"` / inline `decode_ability_ir/1` maps (flattened 1 level during `instantiate/2` so `:token_ability` (`[ab]`) and inline maps compose cleanly).
  - `["copy_of", obj_subj, exceptions]`: `exceptions` accepts `"$ref"` or a literal YAML map with subset of `"add_subtypes"`, `"add_keywords"` (using `decode_keyword_entry_ir/1`), `"add_abilities"` (flattened 1 level).
- **Values (#20, #27, #43):** `["sum_stat", "power" | "toughness", subj]`, `["neg", val]`, `["starting_life", player_subj]`.
- **Ops & options (#7, #18, #31, #47):**
  - `look_top_and_pick` option `"up_to": boolean()` (omitted/default `true`, only stored as `up_to?: false` when explicitly false so existing IR is untouched).
  - `create_delayed_trigger` option `"once": boolean()` on all three delayed-trigger clauses (default `true`).
  - `unless_player_acts` alternatives accept `"$ref"` or literal `%{"option" => "sacrifice" | "discard", "kind" => "sacrifice" | "discard", "filter" => pred, "count" => pos_int_or_ref}`.
  - `["sacrifice_by", payer_subj, obj_subj]` -> `{:sacrifice_by, payer_subj, obj_subj}`.
- **Counter kinds (#17):** `decode_counter_kind_ir/1` accepts `@counter_kind_strings` (including `"-1/-1"` since Batch S CR 704.5q), open marker counter kinds, and any canonical non-zero `±P/±T` string accepted by `Characteristics.valid_nonstandard_pt_counter?/1`.

---

#### 20.3.3 Slot & Subtype Extensions (`Preme.Templates.Slots`, `Preme.Subtypes`)

- **`creature_token_spec` (#3):** Accepts optional trailing card types `(?: (?:artifact|enchantment|land))+` before the template's literal `" creature token(s)"` (e.g. `"1/1 green Forest Dryad land"`, `"2/2 colorless Robot artifact"`, `"1/1 white Glimmer enchantment"`), rejecting duplicate types and enforcing CR 205.3d subtype-to-type correlation via `Subtypes.correlated?/2` (`"Forest Dryad land"` passes; `"Forest Dryad"` without `"land"` is rejected).
- **Literal `{T}` brace (#9):** Add `T` (never `Q`) to `@known_literal_brace_re` so prefix/ability patterns can combine literal `{T}` with non-`cost_list` slots (`"{T}, Sacrifice {p:sac_permanent_filter}: "`).
- **General `cost_list` sacrifice & tap-objects (#6, #29):**
  - `parse_cost_element_list/3` uses `flat_map` so `"Sacrifice {SELF} and <phrase>"` expands to `[{:sacrifice, :self}, {:sacrifice, pred, count}]`.
  - `"Sacrifice <count> <descriptor>"` handles singular (`a`/`an`/`another`) and plural (`<plural_number>`) counts, permanent card types, singular/plural permanent subtypes (`Subtypes`), `token`/`tokens`, `nontoken`, `nonland`, optional trailing `you control`, and `or`-disjunctions with `:other` scoped strictly to the disjunct that wrote `"another"` (e.g. `"Sacrifice another creature or an artifact"` -> `{:or, [{:and, [{:type, :creature}, :other]}, {:type, :artifact}]}`).
  - `"Tap <count> [other] untapped <descriptor> you control"` handles singular (`an`/`another`/`one` -> `1`) and plural (`<plural_number>` -> `>= 2`) card types and permanent subtypes (e.g. `"Tap an untapped creature you control"` -> `{:tap_objects, {:and, [:permanent, {:type, :creature}, {:controller, :you}]}, 1}`).
- **Planeswalker subtypes (#15):** Add the exact closed 87-entry CR 205.3j planeswalker subtype table (`Ajani`..`Zariel` from `data/rules/MagicCompRules.txt:1440`) to `Preme.Subtypes`, include it in `permanent_subtype?/1` and `all_permanent_subtypes/0` (updating `test/preme/batch9_test.exs:97`), and expose a dedicated `:planeswalker_subtype` slot (`sample: "Ajani"`) for `"{pw:planeswalker_subtype} planeswalker"` patterns.
- **`activation_condition` (#5):** Generalize `parse_value(:activation_condition, ...)` and its regex fragment to cover general `Validator`/`Eval`-supported conditions: `"you control no <perm_plural>"`, `"you control <N> or more [<color>] <perm_plural>"`, `"you control a/an <type_or_subtype> [or a/an <type_or_subtype>]"`, `"{SELF}'s power/toughness is <N> or greater/less"`, `"there are <N> or more <counter> counters on {SELF}"`, `"{SELF} has <N> or more <counter> counters on it"`, and `"enchanted <perm> is tapped/untapped"`.
- **`proper_name` with commas (#24):** Update `@proper_name_frag` to allow `, (?:the )?[A-Z][A-Za-z'’-]*` (matching `"Vraska, Regal Gorgon"`, `"Silver Surfer, Galactus's Herald"`, `"Kiora, the Rising Tide"` while never swallowing `", a Wolf"` or `", an Elf"`).
- **Nonstandard `+X/+Y` / `-X/-Y` `counter_kind` (#17):** Append `(?:\+(?:0|[1-9][0-9]*)\/\+(?:0|[1-9][0-9]*)|-(?:0|[1-9][0-9]*)\/-(?:0|[1-9][0-9]*))` (matching signs per CR 122.1a) to `@counter_kind_frag` and route **all** regex captures (including `parse_value(:self_condition)` and `parse_sc_self_counters`) through `parse_value(:counter_kind, ...)`, which enforces `Characteristics.valid_nonstandard_pt_counter?/1` (canonical matching-sign non-zero; `"-1/-1"` is accepted since Batch S implemented CR 704.5q).
- **Granted loyalty abilities & CDA token abilities (#38, #39, #23):**
  - `parse_value(:granted_ability, ...)` (and `match_copy_exception_ability/2`) normalizes leading bracketed loyalty syntax `~r/\A\[(0|[+−-][1-9][0-9]*)\]:/u` -> `"\\1:"`, and `valid_grantable_ability?/1` drops `not loyalty_ability?(ab)` (while `valid_emblem_ability?/1` keeps it).
  - Split out `valid_token_ability?/1` for `:token_ability`, admitting `battlefield_source_zones?(ab) or cda_static_ability?(ab)` (bounded strictly to self-filtered `:static` / `:static_group` whose modifications are all Layer 7a CDAs or `{:layer4, :all_creature_types}`) and allowing `equip?: true`, while keeping `valid_grantable_ability?/1` strictly battlefield-only and non-equip.
- **`unless_action` (#31):** Extend for plural-verb and count `> 1` forms (`"discard two cards"`, `"discards two cards"`, `"sacrifice a creature of their choice"`, etc.).

---

#### 20.3.4 Matcher Extensions (`Preme.Templates.Matcher`)

- **Semicolon-separated keyword lines (#28):** Generalize `split_keyword_tokens/1` to accept both `", "` and `"; "` (preserving `trim: false` so trailing/double separators still fail).
- **Hexproof-from color-cardinality qualities (#45):** Add `"monocolored"`, `"multicolored"`, `"colorless"`, and `"colored"` to `@hexproof_from_qualities` using the exact predicate definitions already matched by `Projection.Descriptions` (`@colored_pred`, `@multicolored_pred`).
- **Activated restriction stripping (#5, #21):** Generalize `strip_activation_restrictions/1` and `strip_activation_limit/1` to parse `"Activate no more than once / twice / <N> times each turn."`, compound single-sentence restrictions (`"Activate only as a sorcery and only once each turn."`, `"Activate only if <cond> and only during your turn."`), and multi-sentence restrictions in any order (rejecting duplicates). Conjoin envelope + stripped `:activation_condition` with `{:and, [a, b]}` instead of overwriting.
- **Modal repeat modes (#46):** Extend `match_spell_modal_headers/3` (and optionally non-unique modal triggers) to match `"Choose <count>. You may choose the same mode more than once."` (with optional trailing ` —`, supporting `"one"`..`"five"` and `"up to one"`..`"up to five"`) and pass `allow_repeat_modes?: Map.get(env, :allow_repeat_modes?, false)` in `build_modal_combo_match/7`.
- **Anaphora & optional sacrifice (#11, #32, #33, #35, #44):**
  - **#11 guard:** Tighten `resolve_single_object_anaphora/5` to return `{:error, {:ambiguous_anaphora, pron}}` not only for `pron == :it and (prior_self? or prior_trig?)`, but also whenever `prior_trig?` is true AND a typed pronoun (`:that_creature`, etc.) also matches `m_ctx.trigger_filter` (preventing silent misbinding when Clause 1 mentions both `:triggering_object` and a creature target slot).
  - **#32 bound:** Set `condition_mentions_self?: true` in `composed_match_ctx/1` **only** when the prefix's `condition`/`trigger_condition` references `:self` and does **not** reference `:triggering_object`; include it in `triggered_self_antecedent?/2` (`:it` only, leaving `"that creature"`/`"that spell"` resolving to `:triggering_object`).
  - **#33 mass-subject anaphora:** Run `resolve_filter_anaphora/3` on `{:objects_in, :battlefield, pred}` bindings inside `extract_next_target_slot/3` (and support `{:attached_to_anaphoric, _}` substitution in `Checker.validate_subject_for_domain` for mass/plural domains).
  - **#35 bound:** Thread `m_ctx` into `parse_may_sacrifice_header/2`; accept `"{SELF}"` -> `{:sacrifice, :self, 1}` and `"it"` **only** when `resolve_anaphora(:it, m_ctx, [])` resolves to `{:ok, :self}`. Fix `cost_introduces_object?({:sacrifice, :self, _}) -> false` and `Projection.Descriptions.format_cost_element({:sacrifice, :self, 1}, ctx)`.
  - **#44 bound:** In `trigger_filter_matches_creature?/1` ONLY (never bare `creature_matching_filter?/1`), allow `{:or, preds}` when `non_self = Enum.reject(preds, &(&1 == :self))` is non-empty and `Enum.all?(non_self, &creature_matching_filter?/1)`.

---

#### 20.3.5 Validator, Targeting & Defensive Runtime Guards

- **#7 (`look_top_and_pick.up_to?`):** Accept `:up_to?` (`boolean()`, default `true`) in `validate_look_top_and_pick_opts/4`, rejecting `up_to?: false` unless `reveal_all?: true` OR (`filter_pred in [:any, :card]` and `is_nil(max_mv)`) per CR 400.2 / CR 701.20e (and CR 701.23b hidden-zone fail-to-find by analogy). Mirror the guard in `LibraryActions.build_look_pick_plan/8`, and auto-resolve in `gather_look_pick_choices/6` when `reveal_all? and not up_to? and plan.min == plan.max and plan.max == length(plan.candidates) and (Map.get(opts, :destination, :hand) != :library_top or length(plan.candidates) <= 1)` (eliminating spurious prompts on forced all-revealed sets while preserving genuine `:library_top` ordering choices when `>= 2` cards are picked).
- **#11 (`:triggering_object` with object target):** In `Validator.triggered_eff_refs/2`, allow `:triggering_object` alongside object targets **only when `not cond_refs.self_filter?`** (`filter != :self`), preserving the guard that catches `"When {SELF} enters, target creature... Return that creature"` bugs while admitting non-`:self` object-yielding triggers (e.g. `[equipped attacker damage]`).
- **#16 (`{:count, player_subj}`):** Widen `validate_value_expr({:count, subj}, ...)` from `validate_object_subject_expr` to `validate_subject_expr`; in `Eval.eval_int_checked({:count, subj})`, drop `{:player, pid}` refs whose player has `lost?: true`.
- **#17 (nonstandard `+X/+Y` / `-X/-Y` counters):** Define `Characteristics.valid_nonstandard_pt_counter?/1` (canonical matching-sign `\+(0|[1-9][0-9]*)/\+(0|[1-9][0-9]*)` or `-(0|[1-9][0-9]*)/-(0|[1-9][0-9]*)` per CR 122.1a, rejecting mixed signs and zero-delta; `"-1/-1"` is accepted since Batch S implemented CR 704.5q annihilation in `Preme.SBA`). Allow across all permanent-counter checks in `Validator` (and `Oracle.Preflight`), keeping `:modify_player_counters` restricted to `@counter_kinds`.
- **#30 (spell `:sacrificed_cost_object`):** Allow `:sacrificed_cost_object` in `:spell` `effect` and `modes`, keeping it **forbidden in `targets`** (CR 601.2c target choice precedes CR 601.2h cost payment) and forbidden on non-sacrifice `:activated` / `:triggered` / `:static` / `:replacement`. Expose a `@doc false` card-level helper `CardLoader.sacrificed_cost_object_covered?/1` requiring a `:sacrifice` cost element in an `:additional_cost`/`:alternative_cost`/`:kicker` ability whenever a spell references `:sacrificed_cost_object`, invoked in both `CardLoader.finalize_compiled_card/2` and `PoolCoverage` (preserving `CardLoader`/`PoolCoverage` parity).
- **#33 (`{:attached_to_slot, id}` on `:battlefield_objects`):** Widen `do_validate_predicate` to `mode in [:target_spec, :battlefield_objects]` and add `{:attached_to_slot, id}` to `validate_pred_declared_slots/3`. Fix the CR 608.2b bug in `Eval.do_resolve_refs(state, {:objects_in, :battlefield, pred}, ctx, env)` by returning `[]` whenever `predicate_has_illegal_target_slot?(pred, ctx, env)` is true.
- **#34 (`tracked_source: :triggering_move`):** Add `:allow_triggering_move_track?` (true for `:dies`, `:leaves_battlefield`, `:sacrificed`, and all-matching `:any_of`) separately from `:allow_self_move_trigger?` (which stays `filter == :self` for `{:lki_counter_count, :self, _}`).
- **#37 (`Targeting` `attached_to_source?`):** Add `resolve_source_attached_host_oid/2` in `Preme.Targeting` (checking live `:battlefield` `obj.attached_to` first with no LKI fallback when live and unattached, falling back to `state.lki` / `ctx.source_lki` only when departed, and guarding `is_integer(host)`) and populate `attached_to_source?` in `build_object_predicate_context/5`.
- **#40, #41, #46, #47, #48, #49, #50:**
  - #40: drop `and is_nil(Map.get(ab, :condition))` in `validate_state_trigger_opt/2`.
  - #41: allow `:opponent` and `:any` filters on `{:nth_card_drawn, n}`.
  - #46: reject `allow_repeat_modes? and unique_modes_per_object?` and relax `valid_mode_count?/3` upper bound when `allow_repeat_modes?: true`. `validate_modal_target_budget/3` rejects phantom modal target fields (`:prefix_targets`, `:suffix_targets`, non-empty `:targets`, `:aura?`, `:enchant_target?`, `:aura_target`) with `:unsupported_modal_target_fields` and enforces the slot limit directly from `length(TargetSpec.slot_ids())` across every chosen instance of a repeated mode. `Validator.validate_spell_target_budget/1` (wired into both `CardLoader` and `PoolCoverage`) enforces the same `TargetSpec.slot_ids()` budget across all positional `:spell` paragraphs on a face (without debiting the separate Aura `:enchant` slot) and rejects multiple modal `:spell` abilities on one face.
  - #47: expose `{:sacrifice_by, payer_subj, obj_subj}` in `IR.Op`, `Validator`, `Loader`, `VM.may_option_legal?`, and `Projection.Descriptions.@may_action_labels`.
  - #48: allow `:hand` (and `:battlefield`) in `validate_move_zone_from/2`, and extend `Characteristics.source_zones/2` under CR 113.6m to derive `[:hand]` when an ability moves `:self` with `from: :hand` (unless an earlier cost/effect such as `{:return_to_hand, :self}` puts `:self` into `:hand`).
  - #49: allow `{:same_name_as, :triggering_object}` strictly in `mode: :battlefield_objects` (the only mode where `Eval` populates `:resolved_objects`), and add formatting clauses in `Projection.Descriptions` (`do_format_predicate/3` and `classify_conjunct/4`).
  - #50: allow `:opponent` and `:any` filters on `:life_gained`.

---

### 20.4 Manifest & Gap List Fixes (`Preme.Templates.Manifest`, `ManifestGaps`)

1. **Fixing the four false gaps in `ManifestGaps` / `Validator`:**
   - **`during_your_turn` (and `creature_died_this_turn`) in `diff_cond_exprs/2`:** `Loader.decode_cond_ir/1` already handles both inside a `case str` body (`loader.ex:1854-1855`). Scan `body_patterns` in `diff_cond_exprs/2` (matching `extract_loader_value_tags/1`), clearing both false gaps mechanically.
   - **`unique_modes_per_object` in `diff_triggered_ability_keys/2`:** `Matcher` Stage 4 (`matcher.ex:779, 786`) already parses `"choose <n> that hasn't been chosen —"` and sets `:unique_modes_per_object? => true` without `prefixes.yaml`. Exclude `"unique_modes_per_object"` from `diff_triggered_ability_keys/2` (mirroring `"targets"` at `manifest_gaps.ex:928`).
   - **`:equip` keyword atom:** Under CR 702.6a, Equip is an activated ability (`%{kind: :activated, equip?: true, ...}`), never a keyword atom in `%{kind: :keyword}` or Layer 6 `grant_keyword`. Remove `:equip` from `Validator.@keyword_atoms` (keeping `:equip` in `Op.keyword_atom()`, `Layers.extract_ability_keywords/1`, `Projection.Descriptions`, and `PlainDataCheck` where `Characteristics.keywords` exposes it). This eliminates both `[loader] equip` and `[slots] equip` false gaps.
   - **Splitting `diff_cost_elements/4` into activated, spell, and ward costs:** Currently `diff_cost_elements/4` unions `validate_cost_element/1`, `validate_spell_cost_element/1`, and `validate_ward_cost_element/1` and diffs all of them against `Slots.parse_cost_element/1` (activated costs), producing false `cost_list: discard` and `cost_list: remove_counters_among` gaps. Split the check into:
     1. **Loader coverage:** union of all three validator functions vs `Loader.decode_cost_elem_ir/1` (+ literal mana map check).
     2. **Activated cost slots (`category: :activated_cost_element`):** `validate_cost_element/1` (minus `:loyalty`) vs `Slots.parse_cost_element/1` (+ restricted cost forms + `{T}` brace + hybrid mana).
     3. **Spell cost slots (`category: :spell_cost_element`):** `validate_spell_cost_element/1` vs `Slots.parse_additional_cost/1` (plus `Loader` direct costs).
     4. **Ward cost slots (`category: :ward_cost_element`):** `validate_ward_cost_element/1` vs `Slots.parse_ward_cost_element/1`.
   - Also remove `"sacrifice_by"` from `ManifestGaps.@vm_internal_frames` once `{:sacrifice_by, payer, obj}` is promoted to a first-class validated/loaded IR op (#47).
2. **Projected gap delta:**
   - **Before Batch J:** 48 gaps (7 false gaps + 41 real gaps).
   - **Closed by Batch J:** 7 false gaps fixed + 21 real gaps closed (#4, #5×2, #6, #7, #8, #9, #10, #13, #14, #18, #19, #20, #21×2, #22, #25, #27, #29, #36, #43).
   - **Projected remaining:** ~20–21 genuine gaps (`activated max_per_object` ×2, `triggered max_triggers_per_turn`, `cond_expr: attacked_this_turn`, `activated_cost_element: tap_creatures_total_power`, `add_counters (plural)`, `hybrid mana`, `literal mana map`, `spell_cost_element: remove_counters_among` in `:additional_cost` slot, `duration: permanent`, `ir_op: counter_unless_pays`, `layer3:set_name`, `layer6:grant_ability (literal)`, `rule:cost_reduction (amount)`, `look_top_and_pick.tapped`, `create_delayed_trigger (end_step).filter`, `step_name: beginning_of_combat`, `ability_targets: constraint`, `ability_targets: divide`, `value_expr: add`, `value_expr: min`).
3. **Ratchet & manifest completeness:** Wire every new table/function in `Normalizer`, `Slots`, `Loader`, and `Matcher` into `Manifest.build/0`, update `test/preme/batch_h_tooling_test.exs` gap assertions for the closed/fixed gaps, and regenerate `baselines/compiler_manifest.json`.

---

### 20.5 Dry Run Extensions (`Preme.Templates.DryRun`, `Slots`, `Matcher`, `PoolCoverage`)

1. **Subject & nested template ID provenance:**
   - Add `Slots.parse_value_with_trace/3` returning `{:ok, val, %{subject_ids: [String.t()], nested_ids: [String.t()]}} | {:error, reason}` (with `Slots.parse_value/3` delegating and dropping the trace so all existing callers stay unchanged):
     - Subject slots (`match_subject_domain_with_trace/3`): recursively trace child slots inside slotted `subjects.yaml` entries and record `[entry.id | child_sub_ids]` and `child_nested_ids` (propagating nested keyword IDs from subjects).
     - Keyword slots (`:keyword`, `:keyword_list`, `:copy_exceptions`, `:permanent_trigger_filter`): emit `"keyword:<atom>"` into `nested_ids` so proposed keywords matched inside slots or subjects are attributed.
     - Nested ability slots (`:quoted_ability` for `create_emblem`, `:granted_ability` for `static_*_have_ability` / `static_is_with_ability_loses_others`, `:token_ability`, `:copy_exceptions`): record `meta.subject_template_ids` and `meta.template_ids ++ meta.nested_template_ids`.
     - Nested body slots (`:delayed_body`, `:reflexive_body` for `may_pay_mana_when_you_do` etc.): add `Matcher.match_delayed_body_with_trace/2` and `Matcher.match_reflexive_body_with_trace/2` returning `{:ok, body, %{subject_ids, nested_ids}}`.
   - Extend `Matcher.match_meta` with `subject_template_ids: [String.t()]` and `nested_template_ids: [String.t()]` (deduplicated in encounter order), propagated through `PoolCoverage.ability_result` without changing `ir_fingerprint` (which hashes `compiled` IR only).
   - In `DryRun`:
     - Strip `Matcher` wrapper decorations (`"may:"`, `"if_kicked:"`, `"modal:"` prefixes and `":if"` suffix) before matching against `proposed_ids` across `template_ids ++ subject_template_ids ++ nested_template_ids` so wrapped proposed templates are neither marked unused nor misgrouped.
     - Emit an explicit **"Unused proposed entries (0 newly matched abilities)"** list in `DryRun.format/2` so a reviewer immediately sees when a proposed subject/clause/ability/keyword matched nothing.
     - Print `subjects: [...]` and `nested: [...]` on every newly matched ability group/line when non-empty, and emit `"subject_template_ids"` and `"nested_template_ids"` in `DryRun.write_jsonl/2`.
2. **CR 607.2a / 607.2b linked-exile warning (`exile_link_warnings`):**
   - Inspect compiled abilities recursively (descending through `ab.cost`, `ab.choice`, `Op.reachable_ops/1`, `modes`, `delayed_body`, `reflexive_body`, `statics`, `modifications`, and granted/token/emblem abilities) to detect any **unlinked exile** operation:
     - non-`:self` exile cost elements in `ab.cost`, `ab.choice`, `{:may_pay_cost, _, costs, _}`, or `{:counter_unless_pays, _, costs, _}` without `link_to_source?: true`,
     - `{:move_zone, _, :exile, opts}` without `link_to_source?: true`,
     - `{:choose_and_move, _, _, _, :exile, opts}` without `link_to_source?: true`,
     - `{:search_library, _, _, opts}` with `destination: :exile` and without `link_to_source?: true`,
     - `{:look_top_and_pick, _, _, _, opts}` with `destination: :exile` or `rest_destination: :exile` and without `link_to_source?: true`,
     - `{:look_top_and_pile_split, _, _, _, opts}` with any exile destination and without `link_to_source?: true`,
     - `{:reveal_until_and_move, _, _, :exile | %{match_dest: :exile} | %{rest_dest: :exile}}` without `link_to_source?: true`,
     - `{:exile_top, _, _}` and `{:exile, _}`,
     - `{:register_effect, :replacement, %{modification: {:redirect, :exile}}}` or `%{kind: :replacement, modification: {:redirect, :exile}}` without `link_to_source?: true`.
     - (`{:exile_until, _, {:leaves_battlefield, :self}}` is already linked and does **not** trigger the warning.)
   - Warn in **both directions** on the same face (`other.line != m.line`, after reminder stripping) against `@exile_link_ref_re` (`~r/\b(?:exiled (?:with|by)|(?:the|an|that|each|any|those) exiled cards?)\b/i`):
     - Forward: newly matched unlinked-exile ability beside any referencing sibling paragraph.
     - Reverse: newly matched referencing ability beside an already-matched unlinked-exile sibling ability.
   - Deduplicate per `{oracle_id, face_index, line}` merging `referencing_lines`. Print a `CR 607.2a linked-exile warnings` section in `DryRun.format/2` and include `"exile_link_warning"` in `DryRun.write_jsonl/2`. Warnings stay advisory (do not fail `ok?`).

---

### 20.6 Baselines, Test Strategy & Open Reviewer Confirmations

1. **Baselines:**
   - Foundations invariance is a hard gate: all 517 cards, 30 tokens, and 2 emblems in `data/derived/fdn.json` must retain identical compiled IR.
   - Regenerate `baselines/pool_coverage.tsv` after implementation and report every newly compiling card and every card whose IR changed (expected from Blocks #1–#2 and possibly #28/#45/#46/#6/#29), attributed by block. Zero cards may stop compiling.
2. **Tests:**
   - **Fixture-template compiler tests:** For each of the 50 blocks, load a test-only fixture YAML (never touching `templates/`) matching a real sampled sentence from `data/pass/plumbing-pieces.json`, verify compiled IR + `IR.Validator.validate_ability/1 == :ok`, and test negative/bounded rejection cases.
   - **Game-level engine tests:** Exercise runtime paths not previously covered by the Foundations oracle:
     - granted loyalty ability on a non-planeswalker permanent (CR 606.2/606.3 shared once-per-turn + loyalty counter cost),
     - custom token with a Layer 7a CDA (and fallback to 0/0 under `:lose_all_abilities`),
     - nonstandard P/T counters (`+1/+0`, `-0/-1` killing a 1-toughness creature) + `"-1/-1"` rejection,
     - mandatory `look_top_and_pick` (`up_to?: false`, both unrestricted hidden pick and forced all-revealed pick),
     - `Targeting` `:attached` / `{:not, :attached}` live & departed-LKI,
     - `{:sacrifice_by, :each_player, ...}` simultaneous APNAP mass sacrifice,
     - `:move_zone` with `from: :hand` from a hidden-zone activated ability,
     - `:state_trigger` with intervening-if `:condition` rechecked on resolution (CR 603.4 + 603.8),
     - `{:nth_card_drawn, n}` with `:opponent`/`:any` and `:life_gained` with `:opponent`/`:any`,
     - `:spell` using `:sacrificed_cost_object`,
     - repeatable delayed trigger (`once?: false`),
     - `{:count, :each_opponent}` / `{:count, :each_player}` excluding lost players,
     - `{:attached_to_slot, :t1}` in `:battlefield_objects` including partially-illegal multi-target CR 608.2b short-circuit.
3. **Resolved Reviewer Confirmations:**
   1. **`"this spell"` in `Normalizer` (§20.2.3 #1):** Confirmed — keep `"spell"` in generic object-zone self-refs (100% self-ref across Vintage, preserves all 20 Foundations cards), never rewrite `"this ability"`/`"this turn"`/`"this way"`/`"this door"`/etc., and type/subtype-gate additional `this <word>` phrases.
   2. **Gendered pronouns on legendary cards (§20.2.3 #4):** Confirmed with Finding #5 fix (closed possessive head-word list for `"her"` -> `"its"`, so *Elektra, Femme Fatale*'s `"have her deal"` -> `"have it deal"`).
   3. **Mandatory all-revealed `look_top_and_pick` (#7):** Confirmed with Finding #8 fix (guard auto-resolve against `destination == :library_top` with `>= 2` candidates; cite CR 400.2 / CR 701.20e / CR 701.23b).

---

### 20.7 Post-Commit Audit Fixes (`Preme.CostSolver`, `Stack`, `PaymentPlanner`, `LegalActions`, `Validator`, `Normalizer`, `DryRun`, `Slots`)

Following the post-commit audit of Batch J, six findings (F1–F6) were fixed at their roots:

1. **F1 — Joint non-mana cost payability (`Preme.CostSolver`, `Stack`, `LegalActions`, `PaymentPlanner`):**
   - Any self battlefield-leaving cost (`{:sacrifice, :self}`, `{:exile, :self}`, `{:return_to_hand, :self}`) excludes `src_oid` from all other battlefield-leaving cost elements (`initial_excluded_leave_oids/2`), and multiple self-moves from the same zone or conflicting `:tap` + `{:tap_object, :grantor}` on the same object are rejected upfront.
   - `Preme.CostSolver` checks simultaneous satisfiability across contested resource pools before any `:pay_cost_objects` / `:remove_counters` prompt opens:
     - **Forbidden to share an object:** tap + tap (CR 701.26a, CR 118.3); battlefield-leave + battlefield-leave (CR 400.7, CR 701.21a, CR 701.13a, CR 118.3); hand-discard + hand-discard (CR 400.7, CR 701.9a, CR 118.3); graveyard-exile + graveyard-exile (CR 400.7, CR 701.13a, CR 118.3). Solved via exact unit-capacity bipartite matching (and transversal-matroid minimum-crew-power matching when `{:tap_objects, ...}` combines with `{:tap_creatures_total_power, n}`).
     - **Allowed to share an object:** tap + battlefield-leave (e.g. `{T}, Sacrifice a creature:`), remove counters + battlefield-leave, and tap + remove counters (CR 601.2h: player pays non-random costs in any order; `Stack` applies taps and in-place counter changes before zone moves); multiple counter removals on the same permanent iff the `(oid, kind)` counter pool satisfies their sum (CR 122.1, solved via exact capacitated flow).
   - Shared across `Stack` (upfront activation/spell checks + mid-prompt deadlock rejection; `Validator.validate_unique_cost_kinds/1` and `Stack` also reject duplicate `{:tap_creatures_total_power, n}` costs), `LegalActions` (witness solver via `Stack.solve_pending_cost_prompt/3`), and `PaymentPlanner` (`check_pre_mana_battlefield_costs/4` evaluated after probing — failing open with `{:unsure, :set_aside_sources}` when an admitted or aborted CR 605.1a mana ability alters the battlefield, handling departed LKI sources cleanly, `live_object_costs_available?/2`, and `Prober` witness solving with battlefield tap-state invalidation in `global_signature/2`).
2. **F2 — Worst-case target slot budget (`Validator`, `CardLoader`, `PoolCoverage`, `Stack`, `Matcher`):** Derived uniformly from `TargetSpec.slot_ids/0` across ability-level repeated-mode checks (rejecting phantom `:prefix_targets`/`:suffix_targets`/non-empty `:targets`/Aura fields) and face-level multi-paragraph `:spell` checks (keeping Aura `:enchant` on its separate dedicated slot); removed duplicate hardcoded slot-ID lists in `Stack` and `Matcher`.
3. **F3 — Literal-name protection (`Normalizer`):** Case-insensitive `"create <Name>, a(n)"`, `"name(s) is/are <Name>"`, `"meld [them] into <Name>"`, and distinct follow-up declared token names (see §20.2.3 #3).
4. **F4 & F5 — `DryRun` & `Slots` provenance/warnings:** See §20.5 #1 and #2.
5. **F6 — Batch J test hardening:** Exact error-reason assertions, valid/exercised fixture templates (`becomes_targeted`, literal `{T}` cost matching its pattern, `custom_named_with_abilities`, `["controller_of", "self"]`), departed-LKI `:attached` test, negative controller-acting trigger assertions, and CR 603.4 + CR 603.8 state-trigger stack suppression and resolution recheck.

---

## 21. Batch K: Main-Line Template Gate & Meaning-Review Dump

Design note for the template-side half of Batch K (D5 "Tier rules settled 2026-12-04", D18): enforcing D5's rule that every non-Foundations template joins `templates/` only with at least one oracle scenario on a real card, and building the deterministic meaning-review dump (`mix preme.meaning`) plus its blind reviewer brief (`docs/agents/meaning-reviewer.md`). Companion oracle adapter and runner design lives in `docs/CORE.md` §25. Batch K adds **zero** entries to `templates/*.yaml`, deletes **zero** templates, and changes **no** rules of play.

---

### 21.1 Shared Template-ID Normalization (`Preme.Templates.Matcher`)

Promote `DryRun`'s private wrapper-stripping helpers into shared public helpers on `Preme.Templates.Matcher` so `DryRun`, `Oracle.Runner` (Batch K §25.2), `Templates.ScenarioGate` (§21.2), and `Templates.MeaningDump` (§21.3) share one exact definition of used template IDs:

- `Matcher.normalize_template_id/1`: strips repeated `"may:"`, `"if_kicked:"`, and `"modal:"` prefixes and `":if"` suffixes (leaving `"keyword:<atom>"` and all YAML entry IDs intact).
- `Matcher.all_used_template_ids/1`: given a `match_meta()` or `PoolCoverage.ability_result()`, returns `Enum.uniq` (preserving encounter order) of normalized IDs across `template_ids ++ Map.get(x, :subject_template_ids, []) ++ Map.get(x, :nested_template_ids, [])`.
- `Matcher.builtin_template_tags/0`: single closed table of all built-in non-YAML matcher tags (`"keyword:ward"`, `"keyword:hexproof_from"`, `"keyword:protection_from_everything"`, `"modal_spell"`, `"modal_spell_repeat"`, `"may_pay_mana"`, `"may_discard"`, `"may_sacrifice"`, `"if_moved"`, `"sorcery_only"`, `"once_per_turn"`, `"max_per_turn"`, `"once"`, `"triggers_once_per_turn"`, `"activation_condition"`) used by `MeaningDump` so the catalog never drifts from `Matcher`.

---

### 21.2 Main-Line Rule for Templates (`Preme.Templates.ScenarioGate`, `mix preme.templates`, `mix test`)

#### 21.2.1 Where the Check Lives & Why

The check lives in a pure module `Preme.Templates.ScenarioGate` (invoked by **`mix preme.templates`** alongside `Templates.check/2`, and enforced by an ExUnit test in **`mix test`**—deliberately kept outside `Checker.check_all/2` so `Preme.Templates.DryRun` can validate proposed templates before scenarios exist) rather than inside `mix preme.oracle`:

1. **Library-wide invariant vs. per-path scenario runner:** Checking that every entry of `templates/{abilities,clauses,prefixes}.yaml` unused by Foundations has a scenario *somewhere* in `oracle/scenarios/templates/` is a global template-library invariant (D5/D18). Putting it in `mix preme.oracle` would either break targeted single-file runs (`mix preme.oracle FILE`) and `scripts/mutate_worker.exs` hint runs, or alter `mix preme.oracle`'s scenario totals (which must stay unchanged at 4,358 on the current oracle).
2. **Automated gate enforcement:** The original internal batch runner ran `mix test` and `mix preme.oracle` (not `mix preme.templates`) after every batch. Wiring `ScenarioGate.check/4` into **both** `mix preme.templates` (for template authors and local checks) **and** a live ExUnit test in `test/preme/batch_k_tooling_test.exs` (mirroring `Checker.check_all/2` in `templates_test.exs` and the `baselines/compiler_manifest.json` ratchet in `batch_h_tooling_test.exs`) ensures the main-line gate is enforced automatically on every batch.
3. **Defense in depth for unknown template names:** If a template-file scenario names a `template` not in `templates/`, **both** `ScenarioGate` (in `mix preme.templates` + `mix test`) **and** `Oracle.Runner`'s per-scenario provenance check (§25.2 #3) fail loudly.

#### 21.2.2 Exact Rules Checked (`Preme.Templates.ScenarioGate.check/4`)

Inputs (all injectable for fixture testing without touching `templates/` or `oracle/`):
- `library :: Library.t()`
- `fdn :: map()` (decoded `data/derived/fdn.json`)
- `template_scenarios` — directory path (defaults to `Path.join(root, "oracle/scenarios/templates")`) or preloaded `[{rel_path, doc}]`
- `exceptions :: MapSet.t(String.t()) | [String.t()]` (defaults to `ScenarioGate.read_exceptions(root)`)

Steps:
1. **Compute Foundations-used template IDs (`fdn_used_ids`):**
   - Scan all 517 cards, 30 tokens, and 2 emblems from `fdn` (classifying `fdn["tokens"]` via `Checker.classify_fdn_tokens/1`, excluding the `Copy` placeholder—matching `Checker.check_zero_ambiguity/2` and `Coverage.report/3`).
   - Normalize each record's `lines` (`Normalizer.normalize/2`) and match each ability via `Matcher.match(library, ab, spell_card?: spell_card?)`.
   - Union `Matcher.all_used_template_ids(meta)` across every matched ability—including `nested_template_ids` so templates exercised inside Foundations emblems, granted abilities, token abilities, delayed triggers, and reflexive triggers are recognized as Foundations-used.
2. **Load all `*.yaml` files in `scenarios/templates/`:**
   - If the directory does not exist, treat as `[]` (no template files yet).
   - Validate each `.yaml` file strictly: must parse to a map with non-empty string `doc["family"]`, map `doc["templates"]`, list `doc["scenarios"]`, and every scenario entry a map. Any violation emits `{:invalid_template_scenario_file, {rel_path, reason}}` instead of crashing.
   - Extract:
     - `covered_ids`: all non-empty string `s["template"]` values across all `scenarios` lists (actual scenarios are required to count as coverage—listing an ID in the top-level `templates:` map alone does not satisfy D5).
     - `referenced_entries`: every `{rel_path, scenario_id, tid}` from `s["template"]` AND every `{rel_path, :templates_header, tid}` from `Map.keys(doc["templates"])`.
3. **Partition library IDs:**
   - `checked_ids`: all `entry.id` from `library.abilities ++ library.clauses ++ library.prefixes`.
   - `all_template_ids`: `checked_ids` union all `entry.id` from `library.subjects` (since a template-file scenario may validly name a `subjects.yaml` ID in `template:`, §25.2 #3).
4. **Emit errors (all collected, never short-circuiting):**
   - **Missing scenario:** for every `id` in `checked_ids` where `id not in fdn_used_ids`, `id not in covered_ids`, and `id not in exceptions`:
     `{:missing_template_scenario, id}`
   - **Unknown template in scenario file:** for every `{rel_path, where, tid}` in `referenced_entries` where `tid not in all_template_ids`:
     `{:unknown_scenario_template, {rel_path, where, tid}}`
   - **Stale exception:** for every `id` in `exceptions`:
     - if `id not in checked_ids`: `{:stale_template_exception, {id, :not_in_library}}`
     - if `id in fdn_used_ids`: `{:stale_template_exception, {id, :used_by_foundations}}`
     - if `id in covered_ids`: `{:stale_template_exception, {id, :covered_by_scenario}}`

#### 21.2.3 Committed Exception List & Shrinking-Only Ratchet (`baselines/template_scenario_exceptions.txt`)

- **Location:** `baselines/template_scenario_exceptions.txt` (kept out of `templates/` so `Loader.digest` hashes only pure template YAML). Plain sorted UTF-8 text, one template ID per line, `#` header comments ignored; parsed by `ScenarioGate.read_exceptions/1` (rejecting duplicates or unsorted entries in the ratchet test).
- **Verified contents (2 genuinely Foundations-unused entries):** Mechanically verifying `data/derived/fdn.json` with normalized IDs (`Matcher.normalize_template_id/1`, stripping `"may:"`/`"if_kicked:"`/`"modal:"`/`:if`) shows that 9 of the 11 entries reported by an un-normalized scan are in fact used by Foundations cards under `"may:"` (`Kiora, the Rising Tide`, `Affectionate Indrik`, `Hoarding Dragon` L2 & L3, `Gate Colossus` L3, `Spinner of Souls`, `Solemn Simulacrum`, `Micromancer`/`Fierce Empath`, and `Campus Guide`). Only **2** entries in `templates/{abilities,clauses,prefixes}.yaml` are genuinely unused by any Foundations card, token, or emblem:
  1. `double_each_kind_of_counter`
  2. `trigger_enchanted_becomes_untapped`
  Both `baselines/template_scenario_exceptions.txt` and `@initial_exceptions` are seeded with these **2** verified IDs (zero templates deleted in Batch K).
- **How the test holds the list to only shrinking:**
  - The ratchet test in `test/preme/batch_k_tooling_test.exs` holds the fixed upper-bound set `@initial_exceptions` (`MapSet.new(["double_each_kind_of_counter", "trigger_enchanted_becomes_untapped"])`) and asserts:
    1. `current_exceptions` has no duplicates and is sorted;
    2. `MapSet.subset?(current_exceptions, @initial_exceptions)` (adding any new exception fails immediately, while removing an ID passes with zero test changes);
    3. `ScenarioGate.check(library, fdn, template_dir, current_exceptions) == :ok` (removing stale entries as soon as a template wave lands its scenario or deletes a dead template).
- **Dead-vs-waiting classification (build step report):** Run a diagnostic pass over the full 32,454-card Vintage pool (`Matcher.match/3` and `Matcher.all_matches/3`) without modifying or deleting any template, reporting for all 11 entries (and specifically the 2 genuinely Foundations-unused entries plus the 7 from the batch prompt) whether each is Foundations-used, **waiting** (matches non-compiling pool cards), or **dead** (matches 0 pool abilities or shadowed on every pool ability it matches).

#### 21.2.4 Extending the Check to `subjects.yaml` (Batch L) and `keywords.yaml`

- **`subjects.yaml` (Batch L compositional subjects):**
  - `Matcher` already records `meta.subject_template_ids` (including child subject IDs recursively composed inside slotted subjects via `Slots.parse_value_with_trace/3`), and `Oracle.Runner`'s template provenance check (§25.2 #3) already accepts `subject_template_ids`.
  - Once Batch L settles the compositional subject format (stems, modifiers, qualifiers, and how each piece emits its ID into `subject_template_ids`), extending `ScenarioGate` requires only adding those subject-piece IDs to `checked_ids` (using the exact same `fdn_used_ids` computation, which already collects `subject_template_ids`).
  - The one design decision Batch L must settle is **granularity**: whether every compositional modifier/qualifier piece requires its own template scenario (including a refusal edge under `illegal`, e.g., `"nontoken"`, `"tapped"`, `"you don't control"`), while closed vocabulary tables (creature types, colors, basic land types) remain exempt as slot-level closed tables rather than per-value scenarios.
- **`keywords.yaml` (D5 Tier 3):**
  - `Matcher` already emits `"keyword:<atom>"` into `template_ids` (Stage 1 keyword lines) and `nested_template_ids` (keyword slots/subjects).
  - Under D5 Tier 3, each new keyword past Foundations gets a core rules file (`scenarios/core/<keyword>.yaml`). Extending `ScenarioGate` to `keywords.yaml` would check that every `"keyword:<atom>"` not in `fdn_used_ids` is exercised either by a scenario in `scenarios/core/<keyword>.yaml` (verified by checking that a card in that file's `setup` compiles with `"keyword:<atom>"` in `all_used_template_ids`) or by a template-file scenario naming `"keyword:<atom>"`.

---

### 21.3 Meaning-Review Dump (`Preme.Templates.MeaningDump`, `Mix.Tasks.Preme.Meaning`)

#### 21.3.1 CLI Interface (`lib/mix/tasks/preme.meaning.ex`)

```bash
HEX_OFFLINE=1 mix preme.meaning NAMES_FILE --out-dir DIR [--dir TEMPLATES_DIR] [--pool vintage|foundations]
```

- `NAMES_FILE`: path to a UTF-8 text file of exact card names, one per line (trimming whitespace, skipping empty lines, deduplicating).
- `--out-dir DIR`: required output directory (refuses paths inside `templates/`, `oracle/`, or `lib/`). Writes `DIR/index.md` and `DIR/templates/<file>.md`. Before writing `DIR/templates/`, clears stale `.md` files inside `DIR/templates/` (if it already exists) so re-running into the same directory leaves no leftover files from a previous run.
- `--dir TEMPLATES_DIR`: defaults to `Templates.default_dir()`.
- `--pool vintage|foundations`: defaults to `vintage` (`CardPool.load/2`, ensuring exact Vintage-minus-Un pool membership and multi-face `PoolCoverage` parity).

#### 21.3.2 Pure Core & Determinism (`lib/preme/templates/meaning_dump.ex`)

`MeaningDump.build/3` takes `(card_names, %CardPool{}, %Library{}, opts)` and returns a pure deterministic report struct; `MeaningDump.write/2` writes the rendered Markdown files. **Zero timestamps, zero elapsed milliseconds, and zero absolute paths** appear in the output, guaranteeing two runs on the same input produce byte-for-byte identical files.

1. **Card analysis & CR 607.2a warnings:**
   - Index `pool.cards` by exact `"name"`. Process requested names in sorted order:
     - Absent from pool -> record in `unknown_cards`.
     - Present -> run `PoolCoverage.analyze_card(raw, library, fdn_ids, true)` (`keep_compiled?: true`) while retaining per-face metadata (`name`, `mana_cost`, `type_line`, `power`, `toughness`, `loyalty`, `oracle_text`).
     - Run CR 607.2a linked-exile warning detection on the card by invoking `DryRun.detect_exile_link_warnings(matched_abs, card_res.abilities)` (promoting `DryRun.detect_exile_link_warnings/2` to a clean documented helper shared by `DryRun` and `MeaningDump`—zero duplicated detection logic!). Because every matched ability on the card is passed as the first argument, this emits the exact CR 607.2a warnings Batch J's dry run emits for any unlinked exile paired with an exile-referencing sibling paragraph on the same face.
   - Sort collected warnings deterministically by `{card_name, oracle_id, face_index, line}`.

2. **Template catalog & per-template grouping:**
   - Build a metadata table for every entry in `library`:
     - `abilities.yaml` (`:abilities`): `pattern`, `raw_ir`, `kind`.
     - `prefixes.yaml` (`:prefixes`): `pattern`, `raw_ir` (envelope), `kind`.
     - `clauses.yaml` (`:clauses`): `pattern`, `raw_ir`, `raw_targets`.
     - `subjects.yaml` (`:subjects`): `pattern`, `raw_ir`, `domain`.
     - `keywords.yaml` (`:keywords`, keyed `"keyword:#{kw.atom}"`): `pattern: kw.text`, `raw_ir: kw.atom`, `cr: kw.cr`.
     - Built-in matcher tags from `Matcher.builtin_template_tags/0` (`"keyword:ward"`, `"keyword:hexproof_from"`, `"keyword:protection_from_everything"`, `"modal_spell"`, `"modal_spell_repeat"`, `"may_pay_mana"`, `"may_discard"`, `"may_sacrifice"`, `"if_moved"`, `"sorcery_only"`, `"once_per_turn"`, `"max_per_turn"`, `"once"`, `"triggers_once_per_turn"`, `"activation_condition"`): tagged `:matcher` with their built-in description so no emitted template ID is silently dropped or uncataloged.
   - For every matched ability `ab` among the input cards:
     - Determine roles for each normalized ID:
       - `own` (`ab.template_ids`),
       - `subject` (`ab.subject_template_ids`),
       - `nested` (`ab.nested_template_ids`).
       (An ability using the same ID in multiple roles records all roles sorted deterministically, and contributes **once** to that template's ability list.)
     - Attach each ability entry to every template ID it uses.
   - **Collision-free deterministic filenames:** `safe_filename(tid)` maps `[A-Za-z0-9_-]+` IDs to `<tid>.md` and replaces `:` with `__` (`keyword:flying` -> `keyword__flying.md`, `keyword:ward` -> `keyword__ward.md`), asserting filename uniqueness before writing.

3. **Output format & side-by-side ordering:**
   - **`index.md`:**
     1. Summary header: library version + digest, card counts (requested, found, compiling in full, not compiling in full, unknown), ability counts (total, matched, unmatched), template count, CR 607.2a warning count.
     2. **Templates by usage:** Markdown table ordered by `{-ability_count, -distinct_card_count, section_rank, template_id}` with columns: `Template ID`, `Section`, `Abilities`, `Cards`, `Roles`, `File` (relative link `templates/<file>.md`).
     3. **CR 607.2a Linked-Exile Warnings:** sorted list naming each card (`oracle_id`), face, line, normalized text, and referencing sibling line(s) (or `None.` if empty).
     4. **Cards That Do Not Compile In Full:** sorted by `{card_name, oracle_id}`, listing layout, every blocker (`card.blockers`), and every unmatched ability (`face`, `line`, `raw`, `normalized`).
     5. **Unknown Card Names** (if any): sorted list.
   - **`templates/<file>.md`:**
     1. Template header: ID, section, kind/domain/CR, counts (`N abilities across M cards`), role breakdown, YAML `pattern`, and pretty-printed `raw_ir` (plus `raw_targets` when non-empty).
     2. **Abilities using this template**, sorted by `{ab.normalized, semantic_ir_fingerprint, ab.card_name, ab.oracle_id, ab.face_index, ab.line}` so identical normalized texts and identical compiled semantics sit immediately side by side for rapid blind review:
        - Card name (`oracle_id`), mana cost, type line, P/T or loyalty, and `[DOES NOT COMPILE IN FULL]` badge if applicable.
        - **Full Oracle text** of the card (1-based line-numbered; for multi-face cards, each face is labeled `Face 0 (<name>)`, `Face 1 (<name>)`, ... with its own 1-based line numbers matching `ab.face_index` and `ab.line`) so the reviewer sees every sibling ability on the card.
        - This ability's **line**, **role(s)** (`own` / `subject` / `nested`), **all template IDs** (`own`, `subject`, `nested`), **raw text**, and **normalized text**.
        - **Pretty-printed compiled IR** (`inspect(compiled, pretty: true, width: 100, limit: :infinity, printable_limit: :infinity)`).
        - Inline CR 607.2a warning note if this `{oracle_id, face_index, line}` triggered one.

---

### 21.4 Blind Meaning-Reviewer Brief (`docs/agents/meaning-reviewer.md`)

- **Structure (modeled on `docs/agents/code-reviewer.md`):**
  1. **Role & strict blindness:** Reviews one or more files from a `mix preme.meaning` dump (`index.md` and `templates/<file>.md`) to judge whether each template's compiled IR faithfully implements every matched card's Oracle text under the rules (D5 Tier 1 gate). Read-only; **never** reads `oracle/` (scenarios or docs) and **never** reads engine code under `lib/` (D19 #3: *"A blind reviewer reads the templates against the Oracle text, not against the engine"*).
  2. **Sources to read:**
     - Assigned dump files (`index.md`, `templates/<file>.md`).
     - `data/rules/MagicCompRules.txt` (Comprehensive Rules, effective 2026-11-06) — always check against this text, never memory.
     - `data/derived/pool.json` — official rulings (with `cards_sharing`) for each card under review.
     - `docs/TEMPLATES.md` (slots, normalization, anaphora, IR ops/expressions/conditions/durations, loader forms, validator bounds — esp. §2–§6, §9–§20) and `docs/CORE.md` (event pipeline, triggers, replacements, layers, targeting, combat, turn structure — esp. §2, §4–§6, §11–§20) for exact IR semantics.
  3. **What to check on every ability (silent-drop & CR 607 checklist):**
     - **Conditions:** intervening-`if` (CR 603.4) vs. resolution-time `if` (CR 608.2a) vs. activation condition (CR 602.5b) vs. static `"as long as"` condition (CR 611.3a).
     - **Durations:** `"until end of turn"`, `"until your next turn"`, `"for as long as..."`, or permanent duration (CR 611.2a–b).
     - **Exclusions & qualifiers:** `"another"` / `"other"`, `"nontoken"`, `"nonland"`, `"non-<subtype>"`, `"tapped"`/`"untapped"`, `"attacking"`/`"blocking"`, color/type filters.
     - **Controller / owner / player scope:** `"you control"` vs. `"you don't control"` vs. `"an opponent controls"`, `"its owner's hand/graveyard/library"` vs. `"your ..."` (CR 400.3), `"you"` vs. `"each player"` vs. `"each opponent"` vs. `"that player"` (CR 603.10a).
     - **Quantifiers & optionality:** `"up to"`, `"may"` (and scope of `"you may"` over following sentences per CR 608.2d), `"if you do"` / `"when you do"` (CR 603.12 reflexive trigger vs. inline conditional vs. unconditional follow-up).
     - **Target restrictions & targeting:** target vs. non-targeting `"choose"` (CR 115.10a), `"any target"` (CR 115.4), count/zone/controller/subtype/stat limits, divided amounts (CR 601.2d), anaphora (`"it"`, `"that creature"`, `"that player"`, `"that card"`).
     - **Reminder / flavor text:** parenthesized text that is not purely reminder text, or rules-bearing prefixes accidentally stripped (CR 207.2).
     - **Links between abilities on the card (CR 607) -> Tier 2:** linked exile abilities (CR 607.2a, starting from the dump's CR 607.2a warnings) and any non-exile link (`"the chosen color/type/card name"`, `"as long as"`, or one ability referring to another's result). Flag any linked card (or card with an own ruling `cards_sharing < 3`) as **Tier 2** (must not land as Tier 1).
     - **Event, zone, replacement, token & counter semantics:** `source_zones` (CR 113.6), `:dies` vs. `:leaves_battlefield`, combat damage vs. any damage, replacement vs. trigger (CR 614.1 vs. 603.1), `{SELF}` vs. `{GRANTOR}`, token P/T/types/abilities (CR 111.10 / 208.3), counter kind and sign.
  4. **Report format:**
     - **Wrong abilities / Tier 2 escalations** (most serious first): card name, line number, template ID, category, what the Oracle text means, what the IR does, evidence (CR numbers, official rulings, `docs/` IR definition), and confidence.
     - **Sound templates:** concise list of templates found sound on every ability inspected (no padding).

#### 21.4.1 50-Card Trial Run Note for Orchestrator

Batch K asks to run `mix preme.meaning` on 50 cards of the 371 that Batch J made compile, spread across the templates they use, and include the index in the final report. Because `command(git)` is denied to the implementer (`scripts/agy_agent.sh`), the prior pre-Batch-J `baselines/pool_coverage.tsv` is not directly readable via `git show`. During the build step, unless the orchestrator supplies the exact 371-card name list via `--notes`, we will mechanically select 50 compiling non-Foundations cards from `baselines/pool_coverage.tsv` whose text directly exercises Batch J's plumbing features (flavor words, shortened legend names, legendary gendered pronouns, semicolon keywords, general sacrifice/tap costs, nonstandard P/T counters, activation conditions / `no more than N times`, repeat modes, extra-type tokens, etc.) spread greedily across distinct templates.

---

### 21.5 Template-Gate & Meaning-Dump Implementation & Test Plan

- **Modules added / modified:**
  - `lib/preme/templates/matcher.ex`: expose shared `normalize_template_id/1` and `all_used_template_ids/1`.
  - `lib/preme/templates/dry_run.ex`: delegate ID normalization to `Matcher`; document `detect_exile_link_warnings/2` for shared use with `MeaningDump`.
  - `lib/preme/templates/scenario_gate.ex`: pure D5 main-line template rule checker + exception file parser.
  - `lib/mix/tasks/preme.templates.ex`: run `ScenarioGate.check/4` alongside `Templates.check/2` (supporting `--scenarios-dir` / `--exceptions` overrides).
  - `lib/preme/templates/meaning_dump.ex` & `lib/mix/tasks/preme.meaning.ex`: deterministic meaning-review dump builder, Markdown renderer, and Mix task.
  - `baselines/template_scenario_exceptions.txt`: committed shrinking exception list (verified 2 genuinely Foundations-unused IDs: `double_each_kind_of_counter`, `trigger_enchanted_becomes_untapped`).
  - `docs/agents/meaning-reviewer.md`: the blind meaning-reviewer brief.
- **Fixture & ratchet test plan (`test/preme/batch_k_tooling_test.exs`, never modifying `templates/` or `oracle/`):**
  1. `ScenarioGate` on fixture libraries + fixture `scenarios/templates/*.yaml` dirs:
     - passing when every non-Foundations `abilities`/`clauses`/`prefixes` entry is covered by a scenario or listed in `exceptions`, while Foundations-used entries (including nested ones) need no template file and `subjects`/`keywords` are excluded;
     - failing when a non-Foundations `abilities`, `clauses`, or `prefixes` entry has no scenario and is not excepted (even if listed in the file's `templates:` header with no scenario);
     - failing when a template-file scenario (or `templates:` header) names a template ID not in `templates/`;
     - failing when an exception is stale (used by Foundations, covered by a scenario, or absent from the library);
     - failing on malformed YAML or malformed schema (non-map `templates:`, non-list `scenarios:`, non-map scenario entry) in `scenarios/templates/`.
  2. Live ratchet test on real `templates/`, `data/derived/fdn.json`, `oracle/scenarios/templates/`, and `baselines/template_scenario_exceptions.txt`: asserts sorted, unique, subset of the fixed initial 2 IDs (only shrinking), and `ScenarioGate.check == :ok`.
  3. `MeaningDump` on fixture cards + fixture library:
     - generates `index.md` ordered by ability count and one `templates/<file>.md` per used ID across own, subject, and nested IDs (with pattern, raw IR, full Oracle text, raw/normalized text, and pretty-printed compiled IR);
     - lists non-compiling cards with blockers and all unmatched abilities, plus unknown card names;
     - includes CR 607.2a linked-exile warnings in both `index.md` and the affected template file(s);
     - proves byte-for-byte determinism across two independent runs into separate temp directories, and verifies stale `.md` cleanup when re-running into the same directory.

---

## 22. Batch L: Compositional Grammar for Subject Phrases

Design note for Batch L (D1, D5 "Tier rules settled 2026-12-04", D18): replacing whole-phrase subject entries in `templates/subjects.yaml` with a deterministic, data-driven compositional grammar built from reusable parts (`templates/subject_parts.yaml`) plus a small flat table for non-compositional referents (`templates/subjects.yaml`).

**Motivation.** The main line currently holds **125** flat entries across **23** domains in `templates/subjects.yaml`. Three classification passes over 3,000 sampled Vintage pool sentences (`data/pass/subjects-coverage-pass.yaml`, `subject-notes-run02.md`, `subject-notes-run03.md`) showed that ~20–25% of wording-only sentences needed *only* another flat subject phrase and proposed **191** more flat entries (316 total, including 24 exact phrases duplicated across domains). Across all 32,454 Vintage-minus-Un cards (59,200 normalized abilities; 36,058 currently unmatched), thousands of distinct subject phrases are orthogonal combinations of a few dozen reusable parts. Building subjects from parts lets each part be written, grounded in the Comprehensive Rules, reviewed blind, and gated by oracle scenarios once.

---

### 22.1 Guiding Rules

1. **Data in `templates/`, combining logic in `lib/` (D18):** Every word, pattern, and IR fragment contributed by a part lives in `templates/subject_parts.yaml` (and non-compositional flat entries remain in `templates/subjects.yaml`). `Preme.Templates.SubjectGrammar` contains only the pure structural parser, scope rules, attribute derivation, and domain projection—zero card names and zero hardcoded card-specific phrases.
2. **One unambiguous reading or no match:** If a phrase is genuinely ambiguous under English/Oracle scope rules, or could match both a flat entry and the compositional grammar, it **must not match** (overlap is rejected at load time; runtime ambiguity returns `{:error, {:ambiguous_subject, ...}}`).
3. **Zero unintended IR drift on compiling cards:** Every currently compiling card in the Vintage baseline (`baselines/pool_coverage.tsv`: 6,333 cards, including all 517 Foundations cards) must keep its exact SHA-256 `ir_fingerprint`.
4. **D5 main-line gate extends to subject parts:** Every subject part and every non-additive combinator carries a unique template ID reported in `meta.subject_template_ids` and gated by `Preme.Templates.ScenarioGate`.

---

### 22.2 The Six Compositional Axes & Part Catalog

A compositional subject phrase has the linear surface structure:

```text
[Header] [PreMod*] HeadList [Controller] [Qualifier*] [Zone] [PostZone]
```

(plus two bounded coordinated forms for symmetric two-branch lists where each branch carries its own header or per-branch controller, §22.4.7). All part IDs live in the global template-ID namespace (`~r/\A[a-z0-9_]+\z/`) with the `subj_*` prefix.

Pool counts below are **distinct Vintage-minus-Un cards** (out of 32,454 cards / 59,200 normalized abilities; 23,142 matched, 36,058 unmatched) containing each construct in normalized ability text. `FDN?` indicates whether at least one Foundations card, token, or emblem already exercises that part on the main line.

#### Axis 1 — Quantifier / Target Headers (`headers`, 20 parts)

Determines `mode` (`:target | :mass_each | :mass_all | :bare_plural | :bare_enchant`), grammatical `number` (`:singular | :plural`), target `count` (`1 | {:up_to, 1} | pos_integer() | {:up_to, pos_integer()} | {:range, 1, 2} | {:range, 0, :infinity}`), `other?`, and `each_of?`.

| Part ID | Pattern | Mode / Number / Count | `other?` | CR | FDN? | Pool Cards (Total / Unmatched) |
| --- | --- | --- | --- | --- | --- | ---: |
| `subj_hdr_target` | `"target"` | `:target`, singular, `1` | `false` | 115.1a–d | Yes | 12,021 / 9,026 |
| `subj_hdr_another_target` | `"another target"` | `:target`, singular, `1` | `true` | 115.3, 201.5 | Yes | 428 / 353 |
| `subj_hdr_up_to_one_target` | `"up to one target"` | `:target`, singular, `{:up_to, 1}` | `false` | 115.6 | Yes | 597 / 519 |
| `subj_hdr_up_to_one_other_target` | `"up to one other target"` | `:target`, singular, `{:up_to, 1}` | `true` | 115.3, 115.6 | Yes | 119 / 116 |
| `subj_hdr_n_target` | `"{n:plural_number} target"` | `:target`, plural, `"$n"` | `false` | 115.3 | Yes | 505 / 479 |
| `subj_hdr_n_other_target` | `"{n:plural_number} other target"` | `:target`, plural, `"$n"` | `true` | 115.3 | No | 19 / 17 |
| `subj_hdr_up_to_n_target` | `"up to {n:plural_number} target"` | `:target`, plural, `{:up_to, "$n"}` | `false` | 115.3, 115.6 | Yes | 387 / 365 |
| `subj_hdr_up_to_n_other_target` | `"up to {n:plural_number} other target"` | `:target`, plural, `{:up_to, "$n"}` | `true` | 115.3, 115.6 | No | 14 / 12 |
| `subj_hdr_one_or_two_target` | `"one or two target"` | `:target`, plural, `{:range, 1, 2}` | `false` | 115.3 | No | 45 / 45 |
| `subj_hdr_any_number_target` | `"any number of target"` | `:target`, plural, `{:range, 0, :infinity}` | `false` | 115.3, 115.6 | No | 149 / 147 |
| `subj_hdr_any_number_other_target` | `"any number of other target"` | `:target`, plural, `{:range, 0, :infinity}` | `true` | 115.3, 115.6 | No | 7 / 7 |
| `subj_hdr_each_of_up_to_n_target` | `"each of up to {n:plural_number} target"` | `:target`, plural, `{:up_to, "$n"}`, `each_of?: true` | `false` | 115.3, 115.6 | Yes | 57 / 55 |
| `subj_hdr_each_of_up_to_n_other_target` | `"each of up to {n:plural_number} other target"` | `:target`, plural, `{:up_to, "$n"}`, `each_of?: true` | `true` | 115.3, 115.6 | Yes | 5 / 3 |
| `subj_hdr_each` | `"each"` | `:mass_each`, singular, `nil` | `false` | 115.10a | Yes | 3,457 / 3,062 |
| `subj_hdr_each_other` | `"each other"` | `:mass_each`, singular, `nil` | `true` | 115.10a, 201.5 | No | 345 / 343 |
| `subj_hdr_all` | `"all"` | `:mass_all`, plural, `nil` | `false` | 115.10a | Yes | 1,128 / 1,097 |
| `subj_hdr_all_other` | `"all other"` | `:mass_all`, plural, `nil` | `true` | 115.10a, 201.5 | No | 116 / 113 |
| `subj_hdr_other_plural` | `"other"` | `:bare_plural`, plural, `nil` | `true` | 115.10a, 201.5 | Yes | 651 / 502 |
| `subj_hdr_bare_plural` | `""` (empty; plural head) | `:bare_plural`, plural, `nil` | `false` | 115.10a, 611.3a | Yes | — (implicit) |
| `subj_hdr_bare_enchant` | `""` (empty; singular head, `:enchant` only) | `:bare_enchant`, singular, `nil` | `false` | 702.5a, 303.4a | Yes | — (implicit) |

*Explicitly deferred headers:* `"X target"` (118 cards) and `"up to X target"` (44 cards) are omitted until `Preme.TargetSpec.target_count()` supports `:x` / `{:up_to, :x}` (CR 107.3a), ensuring the grammar never emits invalid IR.

#### Axis 2 — Pre-Modifiers (`pre_modifiers`, 24 parts)

Zero or more space-separated (or comma-separated for negated chains like `"nonland, nontoken"` and `"non-Vampire, non-Werewolf, non-Zombie"`) adjectives preceding a head noun. Duplicate pre-modifiers are rejected. Each part declares its `scope_class` (governing list distribution in §22.4.4) and `allowed_zones` / `allowed_heads`.

| Part ID | Pattern | IR Contribution | Compatibility / Scope Class | CR | FDN? | Pool Cards (Total / Unmatched) |
| --- | --- | --- | --- | --- | --- | ---: |
| `subj_pre_legendary` | `"legendary"` | `{:supertype, :legendary}` | universal (`:battlefield`, `:stack`, `:graveyard`) | 205.4d | No | 195 / 195 |
| `subj_pre_nonlegendary` | `"nonlegendary"` | `{:not, {:supertype, :legendary}}` | universal (`:battlefield`, `:stack`, `:graveyard`) | 205.4d | No | 44 / 44 |
| `subj_pre_basic` | `"basic"` | `{:supertype, :basic}` | land-only (`:land` head) | 205.4c | No | 442 / 325 |
| `subj_pre_nonbasic` | `"nonbasic"` | `{:not, {:supertype, :basic}}` | land-only (`:land` head) | 205.4c | Yes | 69 / 67 |
| `subj_pre_snow` | `"snow"` | `{:supertype, :snow}` | universal (`:battlefield`, `:stack`, `:graveyard`) | 205.4g | No | 60 / 60 |
| `subj_pre_nontoken` | `"nontoken"` | `:nontoken` | universal permanent (`:battlefield` only) | 111.6 | No | 333 / 294 |
| `subj_pre_token` | `"token"` (pre-nominal) | `:token` | universal permanent (`:battlefield` only) | 111.6 | No | 2,603 / 1,784* |
| `subj_pre_nonland` | `"nonland"` | `{:not, {:type, :land}}` | `:permanent` / `:permanent_card` / non-land head | 205.2a | Yes | 779 / 677 |
| `subj_pre_noncreature` | `"noncreature"` | `{:not, {:type, :creature}}` | non-creature head (`:permanent`, `:spell`, `:card`, etc.) | 205.2a | Yes | 401 / 318 |
| `subj_pre_nonartifact` | `"nonartifact"` | `{:not, {:type, :artifact}}` | non-artifact head | 205.2a | No | 57 / 57 |
| `subj_pre_nonenchantment` | `"nonenchantment"` | `{:not, {:type, :enchantment}}` | non-enchantment head | 205.2a | No | 8 / 8 |
| `subj_pre_noncolor` | `"non{c:color}"` | `{:not, {:color, "$c"}}` | universal (`:battlefield`, `:stack`, `:graveyard`) | 202.2a | No | 119 / 119 |
| `subj_pre_non_subtype` | `"non-{st:permanent_subtype}"` (or repeated comma chain) | `{:not, {:subtype, "$st"}}` | head compatible with `Subtypes.set_of(st)` (or `:permanent`/`:card`) | 205.3 | Yes | 202 / 197 |
| `subj_pre_color` | `"{c:color}"` (case-insensitive initially) | `{:color, "$c"}` | universal (`:battlefield`, `:stack`, `:graveyard`) | 202.2a | Yes | 653 / 625 |
| `subj_pre_color_or_color` | `"{c1:color} or {c2:color}"` (`c1 != c2`) | `{:or, [{:color, "$c1"}, {:color, "$c2"}]}` | universal (`:battlefield`, `:stack`, `:graveyard`) | 202.2a | Yes | 8+ / 4+ |
| `subj_pre_colorless` | `"colorless"` | `{:not, {:or, [{:color, :white}, ..., {:color, :green}]}}` | universal | 202.2b | No | 71 / 70 |
| `subj_pre_multicolored` | `"multicolored"` | 10-pair `{:or, [{:and, [{:color, c1}, {:color, c2}]}, ...]}` | universal | 202.2c | No | 59 / 59 |
| `subj_pre_monocolored` | `"monocolored"` | `{:and, [colored, {:not, multicolored}]}` | universal | 202.2 | No | 9 / 9 |
| `subj_pre_tapped` | `"tapped"` | `:tapped` | universal permanent (`:battlefield` only) | 110.5 | Yes | 169 / 122 |
| `subj_pre_untapped` | `"untapped"` | `{:not, :tapped}` | universal permanent (`:battlefield` only) | 110.5 | No | 207 / 150 |
| `subj_pre_attacking` | `"attacking"` | `:attacking` | creature-compatible permanent (`:battlefield`) | 508.1a | Yes | 682 / 602 |
| `subj_pre_blocking` | `"blocking"` | `{:and, [:attacking_or_blocking, {:not, :attacking}]}` | creature-compatible permanent (`:battlefield`) | 509.1a, 506.3a | No | 153 / 107 |
| `subj_pre_attacking_or_blocking` | `"attacking or blocking"` | `:attacking_or_blocking` | creature-compatible permanent (`:battlefield`) | 508.1a, 509.1a | Yes | 98 / 52 |
| `subj_pre_non_spell_subtype` | `"non-{st:spell_subtype}"` | `{:not, {:subtype, "$st"}}` | spell / instant / sorcery head | 205.3k | No | 1 / 1 |

*\*The 2,603 / 1,784 count covers both pre-nominal `"token <noun>"` and compound head `"<noun> token(s)"`.*

*Note on case-insensitive initial color/subtype slots:* In sentence-initial positions (`static_plural`, `static_singular`, `plural_object`), the grammar allows an uppercase initial letter on the first token (fixing run 03's limitation that forced `"White creatures and {c:color} creatures"` to hardcode `"White"`).

*Explicitly deferred pre-modifiers:* `"historic"` (52 cards), `"modified"` (42 cards), `"face-down"` (38 cards), `"blocked"` (10 cards), and `"unblocked"` (8 cards) have no `Preme.Predicate` IR atoms yet and are deferred to engine batches that implement those predicates.

#### Axis 3 — Head Nouns & Lists (`heads`, 24 parts)

Every head atom defines its singular and plural surface forms, IR predicate(s), default zone (`:battlefield` per CR 109.2, `:stack` per CR 109.2b, `:card` per CR 109.2a, or `:player`), and whether it guarantees damageability (CR 120.1a). **Compound type heads** (`artifact creature`, `enchantment creature`, `land creature`, `creature token`, `<subtype> creature`, `<subtype> token`) are first-class head atoms so they never mis-scope over list disjuncts (§22.4.4).

| Part ID | Singular / Plural | Base & Head IR | Entity Kind / `damageable?` | CR | FDN? |
| --- | --- | --- | --- | --- | --- |
| `subj_head_creature` | `"creature"` / `"creatures"` | `[{:type, :creature}]` | object (`true` on `:battlefield`) | 109.2, 205.2a | Yes |
| `subj_head_artifact` | `"artifact"` / `"artifacts"` | `[{:type, :artifact}]` | object (`false`) | 109.2, 205.2a | Yes |
| `subj_head_enchantment` | `"enchantment"` / `"enchantments"` | `[{:type, :enchantment}]` | object (`false`) | 109.2, 205.2a | Yes |
| `subj_head_land` | `"land"` / `"lands"` | `[{:type, :land}]` | object (`false`) | 109.2, 205.2a | Yes |
| `subj_head_planeswalker` | `"planeswalker"` / `"planeswalkers"` | `[{:type, :planeswalker}]` | object (`true` on `:battlefield`) | 109.2, 205.2a | Yes |
| `subj_head_permanent` | `"permanent"` / `"permanents"` | `[]` (base `:permanent` / `:permanent_card`) | object (`false`) | 110.1, 110.4a | Yes |
| `subj_head_token` | `"token"` / `"tokens"` | `[:token]` (base `:permanent`) | object (`false`) | 111.6 | No |
| `subj_head_card` | `"card"` / `"cards"` | `[]` (base `:card`; requires zone or non-BF qual) | card (`false`) | 109.2a | Yes |
| `subj_head_spell` | `"spell"` / `"spells"` | `[]` (base `:spell`) | spell (`false`) | 109.2b, 112.1 | Yes |
| `subj_head_instant` | `"instant"` / `"instants"` | `[{:type, :instant}]` (only with `card` or `spell`) | card/spell (`false`) | 110.4, 205.2a | Yes |
| `subj_head_sorcery` | `"sorcery"` / `"sorceries"` | `[{:type, :sorcery}]` (only with `card` or `spell`) | card/spell (`false`) | 110.4, 205.2a | Yes |
| `subj_head_player` | `"player"` / `"players"` | `:player` | player (`true`) | 115.2, 120.1a | Yes |
| `subj_head_opponent` | `"opponent"` / `"opponents"` | `:opponent` | player (`true`) | 115.2, 120.1a | Yes |
| `subj_head_spell_or_ability` | `"spell or ability"` | `:stack_object` | stack (`false`) | 115.2, 405.1 | Yes |
| `subj_head_spell_act_or_trig_ability` | `"spell, activated ability, or triggered ability"` | `:stack_object` | stack (`false`) | 405.1, 605.3b | No |
| `subj_head_permanent_subtype` | `"{st:permanent_subtype}"` / `"{st:plural_subtype}"` | `[{:subtype, "$st"}]` | object (`true` iff `set_of(st) == :planeswalker`) | 205.3g–j, 205.3m | Yes |
| `subj_head_spell_subtype` | `"{st:spell_subtype}"` (with `spell`/`card`) | `[{:subtype, "$st"}]` | card/spell (`false`) | 205.3k | No |
| `subj_head_artifact_creature` | `"artifact creature"` / `"artifact creatures"` | `[{:type, :artifact}, {:type, :creature}]` | object (`true` on `:battlefield`) | 205.2b | No |
| `subj_head_enchantment_creature` | `"enchantment creature"` / `"enchantment creatures"` | `[{:type, :enchantment}, {:type, :creature}]` | object (`true` on `:battlefield`) | 205.2b | No |
| `subj_head_land_creature` | `"land creature"` / `"land creatures"` | `[{:type, :land}, {:type, :creature}]` | object (`true` on `:battlefield`) | 205.2b | No |
| `subj_head_creature_token` | `"creature token"` / `"creature tokens"` | `[{:type, :creature}, :token]` | object (`true` on `:battlefield`) | 111.6, 205.2c | No |
| `subj_head_subtype_creature` | `"{st:permanent_subtype} creature"` / `"{st:permanent_subtype} creatures"` | `[{:type, :creature}, {:subtype, "$st"}]` | object (`true` on `:battlefield`) | 205.3c, 205.3m | Yes |
| `subj_head_subtype_token` | `"{st:permanent_subtype} token"` / `"{st:permanent_subtype} tokens"` | `[:token, {:subtype, "$st"}]` | object (`false`) | 111.6, 205.3 | No |
| `subj_head_typed_card_or_spell` | `<HeadList> card(s)` / `<HeadList> spell(s)` suffix | switches base to `:card` (standalone `"permanent card(s)"` -> `:permanent_card`; `permanent` in a multi-branch `card` list -> CR 110.4a permanent-type disjunction) or `:spell` (`"permanent spell(s)"` -> `:spell` + CR 110.4b non-land permanent-type disjunction `{:or, [{:type, :artifact}, {:type, :battle}, {:type, :creature}, {:type, :enchantment}, {:type, :planeswalker}]}`) | card/spell (`false`); whitelisted heads only (before `card(s)`: card types, permanent/spell subtypes, `permanent`, compound creature types; before `spell(s)`: same minus `land`; never `token`, `player`, `opponent`, `card`, `spell`) | 109.2a–b, 110.4a–b, 111.6 | Yes |

*Closed subtype vocabulary:* `permanent_subtype` uses `Preme.Subtypes.permanent_subtype?/1` (all CR 205.3g–j, 205.3m artifact, enchantment, land, planeswalker, and creature subtypes—resolving run 03's limitation where `permanent_subtype` was missing from `subjects.yaml` and forced `Food` / `Vehicle` / `Spacecraft` into workarounds), and `spell_subtype` uses `Preme.Subtypes` CR 205.3k (`Adventure`, `Arcane`, `Lesson`, `Omen`, `Trap`). Individual subtype names are closed CR vocabulary, not per-value templates (§22.9).

*N-way lists:* `HeadList` accepts 1 to N branches separated by English list syntax (`A or B`, `A, B, or C`, `A and B`, `A, B, and C`, `A and/or B`, `A, B, and/or C`; Oxford comma required for 3+, rejecting duplicate branches), governed by Scope Rule 6 (§22.4.6).

#### Axis 4 — Controller / Owner Post-Modifiers (`controllers`, 8 parts)

| Part ID | Pattern | IR Contribution | Allowed Base / Context | CR | FDN? | Pool Cards (Total / Unmatched) |
| --- | --- | --- | --- | --- | --- | ---: |
| `subj_ctrl_you_control` | `"you control"` | `{:controller, :you}` | `:permanent`, `:spell` | 109.4, 109.5 | Yes | 7,646 / 6,063 |
| `subj_ctrl_opponent_controls` | `"an opponent controls"` | `{:controller, :opponent}` | `:permanent`, `:spell`; **rejects `:mass_all` and `:bare_plural`** (D17: singular opponent) | 109.4 | Yes | 867 / 663 |
| `subj_ctrl_opponents_control` | `"your opponents control"` | `{:controller, :opponent}` | `:permanent`, `:spell` | 109.4 | Yes | 264 / 241 |
| `subj_ctrl_you_dont_control` | `"you don't control"` | `{:not, {:controller, :you}}` | `:permanent`, `:spell` | 109.4, 109.5 | Yes | 233 / 168 |
| `subj_ctrl_you_own` | `"you own"` | `{:owner, :you}` | `:permanent`, `:card`, `:spell` | 108.3 | Yes | 156 / 155 |
| `subj_ctrl_you_own_not_control` | `"you own but don't control"` | `[{:owner, :you}, {:not, {:controller, :you}}]` | `:permanent`, `:spell` | 108.3, 109.4 | No | 2 / 2 |
| `subj_ctrl_that_player_controls` | `"that player controls"` | `{:controller_anaphoric, :that_player}` | `:permanent`, `:spell` (resolved in `Matcher`; forbidden in static/enchant) | 109.4 | Yes | 221 / 217 |
| `subj_ctrl_defending_player_controls` | `"defending player controls"` | `{:controller_anaphoric, :defending_player}` | `:permanent`; **resolved in `Matcher` strictly when `m_ctx.trigger_event == :attacks`** (forbidden in static/enchant/other events) | 508.5 | No | 134 / 134 |

*CR 508.5 safety guard on `subj_ctrl_defending_player_controls`:* `Preme.IR.Eval.extract_event_player/3` resolves `:triggering_player` to the defending player **only** on single-attacker `%Events.DeclareAttackers{}` triggers. Emitting the dedicated marker `{:controller_anaphoric, :defending_player}` (distinct from `that_player_controls`) lets `Matcher` resolve it to `{:controller, :triggering_player}` **strictly** when `m_ctx.trigger_event == :attacks`—rejecting `{:any_of, ...}`, `{:attacks_with_count, n}`, non-attack triggers, static/enchant abilities, activated abilities, and spells (catching the latent bug in the coverage pass's unconstrained `defending_player` / `target_creature_defending_player_controls`). Flat `defending_player` uses `{:anaphoric, :defending_player}` with the exact same `m_ctx.trigger_event == :attacks` guard.

#### Axis 5 — Qualifier Post-Modifiers (`qualifiers`, 21 parts)

| Part ID | Pattern | IR Contribution | Scope Rule on Lists / Entity Guard | CR | FDN? | Pool Cards (Total / Unmatched) |
| --- | --- | --- | --- | --- | --- | ---: |
| `subj_qual_with_keyword` | `"with {kw:keyword}"` | `{:keyword, "$kw"}` | creature-narrow on mixed list (§22.4.3) | 702 | Yes | 1,282 / 984 |
| `subj_qual_without_keyword` | `"without {kw:keyword}"` | `{:not, {:keyword, "$kw"}}` | creature-narrow on mixed list (§22.4.3) | 702 | Yes | 121 / 103 |
| `subj_qual_power_lte` | `"with power {n:pos_number} or less"` | `{:stat_cmp, :power, :lte, "$n"}` | creature-only; creature-narrow on mixed list | 208.3 | Yes | 167 / 123 |
| `subj_qual_power_gte` | `"with power {n:pos_number} or greater"` | `{:stat_cmp, :power, :gte, "$n"}` | creature-only; creature-narrow on mixed list | 208.3 | Yes | 204 / 168 |
| `subj_qual_toughness_lte` | `"with toughness {n:pos_number} or less"` | `{:stat_cmp, :toughness, :lte, "$n"}` | creature-only; creature-narrow on mixed list | 208.3 | No | 16 / 16 |
| `subj_qual_toughness_gte` | `"with toughness {n:pos_number} or greater"` | `{:stat_cmp, :toughness, :gte, "$n"}` | creature-only; creature-narrow on mixed list | 208.3 | Yes | 18 / 10 |
| `subj_qual_mv_lte` | `"with mana value {n:pos_number} or less"` | `{:mana_value_cmp, :lte, "$n"}` | shared across all list branches (§22.4.3) | 202.3 | Yes | 369 / 347 |
| `subj_qual_mv_gte` | `"with mana value {n:pos_number} or greater"` | `{:mana_value_cmp, :gte, "$n"}` | shared across all list branches | 202.3 | No | 99 / 98 |
| `subj_qual_mv_eq_x` | `"with mana value X"` | `{:mana_value_eq, :x}` | shared across all list branches | 202.3, 107.3a | No | 150 / 148 |
| `subj_qual_mv_eq_n` | `"with mana value {n:number}"` | `{:mana_value_eq, "$n"}` | shared across all list branches | 202.3 | No | 17 / 16 |
| `subj_qual_mv_lte_self_power` | `"with mana value less than or equal to {SELF}'s power"` | `{:mana_value_cmp, :lte, {:source_stat, :power}}` | shared across all list branches; forbidden in static/enchant | 202.3, 608.2h | Yes | 12 / 10 |
| `subj_qual_with_counter` | `"with a/an {k:counter_kind} counter on it"` / `"with {k:counter_kind} counters on them"` | `{:has_counter, "$k"}` | `:battlefield` permanents; singular/plural agreement | 122.1 | Yes | 425 / 352 |
| `subj_qual_without_counter` | `"that doesn't have a/an {k:counter_kind} counter on it"` | `{:not, {:has_counter, "$k"}}` | `:battlefield` singular permanents | 122.1 | No | 1 / 1 |
| `subj_qual_of_chosen_type` | `"of the chosen type"` | `{:subtype, {:chosen, :creature_type}}` | creature heads only (`:battlefield` / `:card` / `:spell`); non-creature heads refused until chosen planeswalker/land/card types exist | 614.12a, 205.3m | Yes | 91 / 83 |
| `subj_qual_of_chosen_color` | `"of the chosen color"` | `{:color, {:chosen, :color}}` | `:battlefield` / `:card` / `:spell` | 614.12a | Yes | 59 / 37 |
| `subj_qual_attached_to_that_creature` | `"attached to that creature"` | `{:attached_to_anaphoric, :that_creature}` | `:battlefield` permanents (resolved in `Matcher`; forbidden in static/enchant) | 301.5, 303.4 | Yes | 35 / 34 |
| `subj_qual_thats_color_or_color` | `"that's {c1:color} or {c2:color}"` (`c1 != c2`) | `{:or, [{:color, "$c1"}, {:color, "$c2"}]}` | shared across all list branches | 202.2a | Yes | 8 / 4 |
| `subj_qual_thats_subtype_list` | `"that's a {s1:permanent_subtype}, ..., or a {sk:permanent_subtype}"` (`k >= 2`) | `{:or, [{:subtype, "$s1"}, ...]}` | singular head; shared | 205.3 | No | 11 / 11 |
| `subj_qual_different_controllers` | `"controlled by different players"` | `constraint: :different_controllers` | plural target (`count >= 2`), `:battlefield` | 115.3 | Yes | 1+ |
| `subj_qual_single_target` | `"with a single target"` | `:single_target` | `:stack_object` / `:spell` target only (forbidden in static/enchant) | 115.9a | Yes | 13 / 12 |
| `subj_qual_not_on_battlefield` | `"that aren't on the battlefield"` | `{:not, :permanent}` | `:card` plural (`static_plural`, e.g. off-BF card abilities) | 109.2a, 110.1 | No | 13 / 13 |

#### Axis 6 — Zone Post-Modifiers (`zones`, 8 parts)

Require a `card`/`cards` head (`CR 109.2a`), never a bare permanent noun and never a `:controller` modifier (`CR 109.4`: cards in graveyards have owners, not controllers).

| Part ID | Pattern | Preposition | Target IR / Mass Zone | Extra Pred / Constraint | CR | FDN? | Pool Cards (Total / Unmatched) |
| --- | --- | --- | --- | --- | --- | --- | ---: |
| `subj_zone_from_your_gy` | `"from your graveyard"` | `:from` | `{:in_zone, :your_graveyard}` / `:your_graveyard` | — | 109.2a, 404 | Yes | 1,664 / 1,385 |
| `subj_zone_in_your_gy` | `"in your graveyard"` | `:in` | `{:in_zone, :your_graveyard}` / `:your_graveyard` | — | 109.2a, 404 | Yes | 701 / 648 |
| `subj_zone_from_opponents_gy` | `"from an opponent's graveyard"` | `:from` | `{:in_zone, :graveyard}` (**target only; mass refused**) | `{:owner, :opponent}`; `constraint: :same_zone` when `max_count > 1` (D17) | 109.2a, 108.3 | No | 43 / 43 |
| `subj_zone_in_opponents_gy` | `"in an opponent's graveyard"` | `:in` | `{:in_zone, :graveyard}` (**target only; mass refused**) | `{:owner, :opponent}`; `constraint: :same_zone` when `max_count > 1` (D17) | 109.2a, 108.3 | No | 4 / 4 |
| `subj_zone_from_a_gy` | `"from a graveyard"` | `:from` | `{:in_zone, :graveyard}` (**target only; mass refused**) | `constraint: :same_zone` when `max_count > 1` (D17) | 109.2a, 404 | Yes | 246 / 189 |
| `subj_zone_in_a_gy` | `"in a graveyard"` | `:in` | `{:in_zone, :graveyard}` (**target only; mass refused**) | `constraint: :same_zone` when `max_count > 1` (D17) | 109.2a, 404 | No | 26 / 26 |
| `subj_zone_from_single_gy` | `"from a single graveyard"` | `:from` | `{:in_zone, :graveyard}` (plural target only) | `constraint: :same_zone` | 109.2a, 115.3 | Yes | 27 / 26 |
| `subj_zone_from_all_gys` | `"from all graveyards"` | `:from` | mass `:all_graveyards` (non-target only) | — | 109.2a, 404 | Yes | 16 / 14 |

---

### 22.3 Comprehensive Rules Grounding

Every grammatical rule and IR projection is anchored directly in `data/rules/MagicCompRules.txt` (effective 2026-11-06):

- **CR 109.2 (zone defaults):** *"If a spell or ability uses a description of an object that includes a card type or subtype, but doesn't refer to a specific zone or include the word 'card,' 'spell,' 'source,' or 'scheme,' it means a permanent of that card type or subtype on the battlefield."* -> Bare card-type and permanent-subtype heads always emit base `:permanent`.
- **CR 109.2a & CR 109.2b:** *"card"* + a zone name means a card in that zone (`:card` / `:permanent_card` + zone predicate); *"spell"* means a spell on the stack (`:spell`, which CR 112.1 / 112.1a defines as a card or copy of a spell on the stack, never an ability).
- **CR 109.4 & CR 109.5:** Only objects on the stack or battlefield have a controller; *"you"* / *"your"* refers to the source's controller. Consequently, `{:controller, _}` is allowed only on `:permanent` and `:spell` subjects, while graveyard cards use `{:owner, _}` (CR 108.3) or zone ownership (`:your_graveyard`).
- **CR 110.1, 110.4a, 110.5:** Permanents exist only on the battlefield; `"permanent card"` means an artifact, battle, creature, enchantment, land, or planeswalker card (`:permanent_card`); tapped/untapped is permanent status (`:tapped` / `{:not, :tapped}`, valid only on `:battlefield`).
- **CR 111.6:** A token is not a card and is distinguished from nontoken permanents (`:token` / `:nontoken`, valid only on `:battlefield` permanents—never with `card` or `spell`).
- **CR 115.1, 115.1a–d, 115.2, 115.3, 115.4, 115.5, 115.6, 115.10a:** Targeting requires the word `"target"` (or Aura `Enchant`, CR 115.1b / 702.5a); `"each"`, `"all"`, and bare plurals never target (CR 115.10a). One instance of `"target"` cannot choose the same object twice, while separate instances of `"target"` can unless restricted by `"another"`/`"other"` (CR 115.3). `"up to"` and `"any number of"` allow 0 targets (CR 115.6). `"any target"` is a flat rules term (CR 115.4). A spell or ability cannot target itself on the stack (CR 115.5).
- **CR 120.1a:** Damage can be dealt only to creatures, players, planeswalkers, and battles—used to derive `damageable?` structurally (§22.5).
- **CR 201.5:** On a permanent's ability, `"another"` / `"other"` without an earlier target excludes the source object itself (`:other`).
- **CR 202.2a–c & CR 202.3:** Five colors, colorless (no colored mana symbols/indicator), multicolored (two or more colors), and mana value (defined for every object in every zone).
- **CR 205.2–205.4:** Card types, multi-type permanents (CR 205.2b: `"artifact creature"`), correlated subtypes (CR 205.3c/g–m), and supertypes (`basic`/`nonbasic` CR 205.4c, `legendary` CR 205.4d, `snow` CR 205.4g).
- **CR 208.3:** Only creatures have power and toughness on the battlefield, grounding the creature-only restriction and narrow list attachment for `with power/toughness ...`.
- **CR 301.5f & CR 303.4m:** `"equipped creature"` requires the attached permanent to be a creature while `"enchanted <noun>"` refers to whatever the Aura is attached to regardless of type—keeping both flat (§22.8).
- **CR 405.1 & CR 605.3b:** Objects on the stack are spells, activated abilities, and triggered abilities (mana abilities do not use the stack), grounding `"target spell, activated ability, or triggered ability"` -> `:stack_object`.
- **CR 506.3a, 508.1a, 508.5, 509.1a:** Attacking and blocking are mutually exclusive creature combat states (`blocking` == `:attacking_or_blocking` ∧ `¬:attacking`), and `"defending player"` is defined for an attacking creature's trigger.

---

### 22.4 Scope Rules, Pool Evidence & Ambiguity Refusal

Every scope rule below was audited across all 32,454 Vintage-minus-Un cards (59,200 normalized abilities). Where the pool reads two ways, the counts for each reading are stated and the grammar refuses the ambiguous case.

#### 22.4.1 Scope Rule 1 — `"another"` / `"other"` (CR 115.3 vs CR 201.5)

**Pool evidence (all 59,200 abilities, split per modal bullet):**
- **First target in the mode/ability (no earlier target): 497 permanent abilities, 0 spell abilities.** **497 / 497 (100%)** exclude the source permanent (`:other`).
- **After an earlier target in the same mode/ability, on a spell: 73 spell abilities.** **73 / 73 (100%)** exclude the earlier target(s) (`{:not_in_slot, :t1}`, etc.; CR 115.5 already forbids self-targeting on the stack).
- **After an earlier target in the same mode/ability, on a permanent: 23 single-mode abilities** (excluding separate modal bullets such as *Ertai Resurrected* and *Dr. Leonard "Bones" McCoy*, where each bullet has its own fresh target list starting at `:t1`):
  - **19 / 23** have an earlier target of the **same primary type family** and mean `{:not_in_slot, prior}` (NOT `:other`!): e.g. *Ulvenwald Tracker* (ruling `64ed7f6c`: *"can't be the same creature as the first target"*, allowing Ulvenwald Tracker itself as `:t2` when `:t1` is another creature), *Blue Dragon* (ruling `24afab86`), *Ral Zarek* (ruling `3a8f9804`), *Drooling Groodion*, *Domri Rade*, *Simic Guildmage*, *Combine Guildmage*, *Saheeli, Sublime Artificer*, *Razia, Boros Archangel*, *Wayta, Trainer Prodigy*, *Phantom Blade*, *Phyrexian Splicer*, *Cybernetica Datasmith*, *The Brothers' War*, *Garruk, Savage Herald*, *Itzquinth*, *The Super Hero Civil War*, *Fall of Gil-galad*, *The Curse of Fenric*.
  - **1 / 23** (*Stiltzkin, Moogle Merchant*: `"Target opponent gains control of another target permanent you control"`) has a **domain-disjoint** earlier target (`player` vs `permanent`) and means `:other` (`!= {SELF}`).
  - **3 / 23** (*Rhino, Terrible Trampler*: `"destroy target artifact or land. Distribute ... among up to three other target creatures"`; *Kinetic Ooze*: `"destroy up to one target artifact or enchantment ... on any number of other target creatures"`; *Amy Rose*: `"attach up to one target Equipment to it. Then up to one other target attacking creature ..."`) have a **partially overlapping different permanent type** (`artifact`/`land`/`Equipment` vs `creature`) on a **creature source**—genuinely two-way between `!= {SELF}` and `!= :t1` (e.g., an artifact creature or animated Equipment).

**Grammar rule:**
The subject parser NEVER hardcodes `:other` on targeted `"another"` / `"other"` phrases; it emits a placeholder atom `:other_contextual` that `Matcher.extract_target_slots/4` resolves deterministically with full knowledge of `spell_card?` and `prior_specs`:

1. **Non-targeting `"other"` (`each other`, `all other`, `other <plural>`):** Resolves to `:other` **only** on non-spell sources (`not spell_card?`) for non-player object heads when neither `prior_introduces_object?(m_ctx)` nor any overlapping prior target slot exists in the current clause/mode. **Refuses** (`{:error, :ambiguous_other}`) whenever `spell_card?: true` (where `{SELF}` is on `:stack`), whenever `prior_introduces_object?(m_ctx)` is true (where `"other"` excludes a created token or chosen object), whenever an overlapping prior target exists (e.g. `[destroy lands sharing a name]`), or on `:player`/`:opponent` heads (`"each other player"` / `"each other opponent"` are refused rather than mapped).
2. **Targeted `"another"` / `"other"` with 0 prior targets in the current mode:**
   - Permanent / non-spell source (`not spell_card?`) with a **non-player** head: resolves to `:other` (emits combinator tag `subj_comb_other_first_target`, enabled in `subject_parts.yaml`).
   - Spell source (`spell_card?: true`) OR `:player`/`:opponent` head (`"another target player"` / `"another target opponent"` with no earlier player target): **refuses** (0 spell cards in pool; `:other` on a player head never matches in `Predicate.matches_player?/3`).
3. **Targeted `"another"` / `"other"` with 1+ prior targets in the current mode:**
   - Partition `prior_specs` into `disjoint` vs `overlapping` with the current target's entity/zone domain (`player`, `permanent`, `spell`/`stack`, `graveyard`).
   - If `overlapping == []`: resolves to `:other` on a permanent source with a **non-player** head (covers *Stiltzkin*, emitting `subj_comb_other_first_target`); refuses on a spell or on a `:player`/`:opponent` head.
   - If `overlapping != []` and (`spell_card?` OR every overlapping prior slot shares the same primary head family as the current target—e.g. creature/creature, permanent/permanent, player/player, artifact/artifact-or-creature): resolves to `Enum.map(overlapping, &{:not_in_slot, &1.id})` **iff** combinator `subj_comb_other_post_target` is enabled in `library.subject_parts.combinators` (covers all 73 spells and all 19 same-family permanent cards, including post-target `"another target player"`). If `subj_comb_other_post_target` is not enabled in the loaded library, **refuses**.
   - Otherwise (permanent source with a different-type overlapping prior permanent target—the 3 cards *Rhino*, *Kinetic Ooze*, *Amy Rose*): **refuses** (`{:error, :ambiguous_other_target}`).

#### 22.4.2 Scope Rule 2 — Controller / Owner Post-Modifier After a List of Nouns

**Pool evidence:** **340 / 340 (100%)** object-only lists with a trailing controller/owner (`target artifact or creature an opponent controls` ×8, `target creature or planeswalker an opponent controls` ×17, `target creature or planeswalker you don't control` ×11, `target artifact or enchantment an opponent controls` ×11, `target instant or sorcery spell you control` ×16, `artifacts, creatures, and lands your opponents control` ×3, `target artifact, creature, or land you control` ×2, etc.) apply the controller/owner to **every** branch of the list. When a player (`player`/`opponent`) is mixed with permanents, Oracle text never relies on a trailing controller to skip the player; it either omits controllers (`target player or planeswalker`, 8+ cards) or places the controller explicitly on each permanent branch (`[opposing player or controlled object]`, 14+ cards).

**Grammar rule:**
- On an **all-object** list (`permanent` or `spell`), a trailing controller/owner scopes over the **entire** list: `{:and, [base, {:or, branches}, controller_pred]}` (emits combinator tag `subj_comb_list_shared_controller` when `length(branches) >= 2`).
- On a **player + permanent** list, a bare trailing controller after the whole list is **refused**; per-permanent-branch controllers are supported via the coordinated player+permanent form (§22.4.7).

#### 22.4.3 Scope Rule 3 — Qualifier Post-Modifiers (`with`/`without`) After a List of Nouns

**Pool evidence (154 list + `with`/`without` matches in Vintage):**
- **`with mana value ...`:** **100%** of bare noun lists in the pool (e.g. *Obscura Charm*, *Fragmentize*, *Test of Courage*, *Recommission*, *Hero of the Dunes*, *Earth Kingdom Jailer*, *March of Otherworldly Light*, *Divide by Zero*, *Molder*, *Tameshi*, *League Guildmage*, *Halo Forager*, *Roving Actuator*) apply the mana-value bound to **every** branch. (Repeated-article phrases like `"a land card or a creature card with mana value ..."` are not bare noun lists and are not matched.)
- **`with power/toughness ...` and `with`/`without <keyword>`:** All **13** mixed noncreature+creature lists in the pool (*Broken Wings* ×7, *Spider Food* ×3, *Shoot Down* ×1, *Exorcise* ×1, *Make Your Move* ×1, plus *Atraxa's Fall*) have the exact shape `<noncreature types>, or creature with <flying | power N or greater>`, where the qualifier attaches **strictly to the final `creature` branch** (CR 208.3: noncreature artifacts/enchantments have no power/toughness).

**Grammar rule:**
- **Universal qualifiers** (`mana_value_*`, `that's <c1> or <c2>`, `of the chosen type/color`, `that aren't on the battlefield`) scope over **every** branch: `{:and, [base, {:or, branches}, qual]}` (emits `subj_comb_list_shared_mv` for mana-value qualifiers on lists, and `subj_comb_list_shared_qual` for non-MV shared qualifiers on lists; `subj_qual_of_chosen_type` is further restricted to all-creature lists).
- **Creature qualifiers** (`with/without <keyword>`, `with power/toughness ...`):
  - If **every** branch is a creature head (`creature`, `<subtype> creature`, `artifact creature`, etc.): scopes over **every** branch.
  - If the list has 1+ noncreature permanent branches (`artifact`, `enchantment`, `land`, `planeswalker`) followed by a **final `creature` branch**: attaches **narrowly to the final `creature` branch only** (`{:or, [..., {:and, [{:type, :creature}, qual]}]}`), emitting `subj_comb_list_narrow_creature_qual`.
  - Any other mixed list with `with`/`without <keyword>`, `with power/toughness`, or `with a <counter> counter` (e.g. `"creature or artifact with flying"`, `"artifact or enchantment with a counter on it"`, `"creature or planeswalker with hexproof"`): **refused** (ambiguous attachment).

#### 22.4.4 Scope Rule 4 — Pre-Modifiers Before a List & Compound Heads (`land creature or nonbasic land`)

**Pool evidence (34 pre-modifier + list matches and 50+ compound-head + list matches):**
- **Compound heads never distribute across `or`/`and`/`and/or`:** *Bumi Bash* (`"target land creature or nonbasic land"`, 1 card), *Blaster* / *Cid* / *Iron Spider* / *Mechtitan Core* / *Canoptek Spyder* (`"artifact creature(s) and[/or] Vehicle(s)/Hero(es)"`, 5 cards), *Purge* (`"target artifact creature or black creature"`, 1 card), *Amrou Seekers* / *Seeker* / *Skirk Shaman* / *Firefright Mage* (`"artifact creatures and/or white/red creatures"`, 4 cards), *Regent's Authority* (`"enchantment creature or legendary creature"`, 1 card) — **100%** treat `<type> creature` as a single atomic head.
- **Explicit pre-modifiers on 2+ branches are branch-local:** *Chandra's Defeat* (`"target red creature or red planeswalker"`), *Liliana's Defeat*, *Radiant Purge*, *Lara Croft*, *Guerrilla Gorilla* (×3), *Bello* (`"each non-Equipment artifact and non-Aura enchantment"`), *White creatures and `<color>` creatures*.
- **Single pre-modifier on Branch 1 only:** *The Mighty Thor* / *The Measure of a Man* / *Churning Reservoir* / *Bag of Devouring* / *Sunder the Gateway* / *Nahiri's Resolve* (`"nontoken <A> or <B>"`, 8 cards), *Sunshot Militia* et al. (`"untapped <A> and/or <B>"`, 12 cards), *Mox Amber* / *Mobilized District* / *Nicol Bolas, Dragon-God* (`"legendary <A> and/or <B>"`, 3 cards), *Toil to Renown* / *Sands of Time* / *Prowl* / *Aang and Katara* (`"tapped/untapped <A> or/and <B>"`, 5 cards), *Unyaro Griffin* / *Chandra, Flame's Catalyst* / *Maestros Confluence* / *Iroh, Grand Lotus* (`"<color|monocolored|non-Lesson> instant or sorcery <spell|card>"`, 4 cards) — **100%** distribute the pre-modifier across **every** branch when it is universally compatible with every branch!
- **One two-way / incompatible case:** *Venser's Diffusion* (`"target nonland permanent or suspended card"`, 1 card) mixes a permanent-only pre-modifier on branch 1 with a different-zone modified branch 2.

**Grammar rule:**
1. Parse compound heads (`artifact creature`, `enchantment creature`, `land creature`, `creature token`, `<subtype> creature`, `<subtype> token`) as single `HeadAtom`s, never as pre-modifiers.
2. If **2+ branches** carry explicit pre-modifiers (or Branch 2+ carries a pre-modifier, as in `"land creature or nonbasic land"` where Branch 1 is compound head `land creature` with 0 pre-modifiers and Branch 2 has `nonbasic`): every pre-modifier is **branch-local** (`{:or, [branch1_pred, branch2_pred, ...]}`), emitting `subj_comb_list_branch_premod`.
3. If **only Branch 1** carries pre-modifiers: distribute them over the entire list (`{:and, [base, {:or, branches}, pre_mods...]}`), emitting `subj_comb_list_shared_premod`, **iff** every pre-modifier's `scope_class` is compatible with **every** branch (e.g. `legendary`, `nonlegendary`, `snow`, `nontoken`, `token`, `tapped`, `untapped`, color/colorless/monocolored/multicolored, `non<color>`, or `non-<subtype>` whose subtype set matches every branch).
4. Otherwise (e.g. `"target attacking creature or planeswalker"`, `"target nonbasic land or creature"`, `"target non-Elf creature or artifact"`, `"target nonland permanent or suspended card"`): **refuse** (ambiguous scope).

#### 22.4.5 Scope Rule 5 — Zone Post-Modifier After a List

**Pool evidence:** **100%** of graveyard card lists (`target artifact or enchantment card from your graveyard`, `target instant or sorcery card in your graveyard`, `[one or two creature or planeswalker card targets]`, `all artifact and enchantment cards from all graveyards`, `[optional creature or Food card in graveyard]`) share one trailing `card`/`cards` noun and one trailing zone phrase applying to **every** branch.

**Grammar rule:** Both `:card` (or `:permanent_card`) and the zone (`{:in_zone, _}` for targets; `{:objects_in, zone, _}` for mass) scope over the entire list. Mixing a `card` branch with a non-`card` branch is refused.

#### 22.4.6 Scope Rule 6 — List Connectors (`or`, `and`, `and/or`)

All three produce set union (`{:or, [...]}`) over the branches, gated strictly by header mode and grammatical number:

| Header Mode / Number | Allowed Connectors | Rejected | Pool Examples |
| --- | --- | --- | --- |
| Singular target (`target`, `another target`, `up to one [other] target`), `Enchant` | `or` | `and`, `and/or` | `target artifact, creature, or land you control` |
| Plural target (`N`, `up to N`, `one or two`, `any number of`, `each of up to N`) | `and/or`, `or` | bare `and` (avoids "choose one of each" ambiguity) | `two target artifacts, creatures, and/or lands you control`; `one or two target creature and/or planeswalker cards` |
| Mass singular (`each [other]`) | `and`, `and/or`, `or` | — | `each creature and planeswalker`; `each artifact creature and/or Vehicle you control` |
| Mass plural / bare plural (`all [other]`, `other`, bare plural) | `and`, `and/or` | bare `or` (avoids choice ambiguity) | `Creatures and planeswalkers you control`; `all artifacts and enchantments`; `untapped artifacts and/or creatures you control` |

#### 22.4.7 Bounded Coordinated Forms

Two clean, unambiguous multi-branch patterns from the pool and the 191 entries require per-branch headers or per-branch controllers:
1. **Repeated-quantifier mass coordination:** `"each <NP1> and each <NP2>"` (e.g. `"each creature and each planeswalker"`, `"each attacking creature and each blocking creature"`) -> `{:or, [pred1, pred2]}` **strictly when both branches are object zones (`:battlefield` or `:graveyard`, same zone, never `:player`)** with no trailing shared post-modifier outside the branches.
2. **Player + per-branch-controller permanent disjunction (in `:any` / `:damage`):** `"target <player|opponent>, <perm1> <ctrl>, or <perm2> <ctrl>"` (e.g. `[opposing player or controlled object]`) -> `{:or, [:opponent, {:and, [:permanent, {:or, [p1, p2]}, ctrl]}]}` when both permanent branches share the exact same controller.

Color-split plurals (`"White creatures and {c:color} creatures"`) require no special rule—they fall directly out of Scope Rule 4 #2 (2+ branches with explicit branch-local color pre-modifiers, factored to `{:and, [:permanent, {:type, :creature}, {:or, [{:color, c1}, {:color, c2}]}]}` when all branches share the same head).

#### 22.4.8 Canonical Conjunct Order & Shorthand Folding (Zero Fingerprint Drift)

To guarantee identical SHA-256 `ir_fingerprint` across all 6,333 compiling cards (and all 517 Foundations cards) without per-card exceptions, `SubjectGrammar` emits `{:and, conjuncts}` in one fixed canonical order matching the main line's existing convention:

1. Header exclusion: `:other` or `{:not_in_slot, s}` (resolved in `Matcher`)
2. Base predicate: `:permanent` | `:permanent_card` | `:card` | `:spell` | `:stack_object`
3. Negated subtype pre-modifiers: `{:not, {:subtype, st}}` (matching English `"non-Elf creature"` and Foundations *Alesha*)
4. Head type / subtype / disjunction: `{:type, _}`, `{:subtype, _}`, `{:or, [...]}`
5. Remaining pre-modifiers: `{:supertype, _}`, `{:not, {:supertype, _}}`, `:token` / `:nontoken`, `{:not, {:type, _}}`, `{:color, _}` / `{:not, {:color, _}}` / `{:or, [colors]}`, `{:color, {:chosen, :color}}` (matching Foundations *Heraldic Banner*), `:tapped` / `{:not, :tapped}`, combat status (`:attacking`, `:attacking_or_blocking`, `{:and, [:attacking_or_blocking, {:not, :attacking}]}`)
6. Controller / owner: `{:controller, _}`, `{:not, {:controller, _}}`, `{:controller_anaphoric, _}`, `{:owner, _}`
7. Post-qualifiers: `{:subtype, {:chosen, :creature_type}}`, `{:keyword, _}` / `{:not, {:keyword, _}}`, `{:has_counter, _}` / `{:not, {:has_counter, _}}`, `{:stat_cmp, ...}`, `{:mana_value_cmp, ...}` / `{:mana_value_eq, ...}`, `{:attached_to_anaphoric, _}`, `:single_target`, `{:not, :permanent}`
8. Target graveyard zone: `{:in_zone, :your_graveyard | :graveyard}` (only for `:target_spec`; mass GY puts the zone in `{:objects_in, zone, pred}`)
9. Post-zone owner filter: `{:owner, :opponent}` (for `"from an opponent's graveyard"` targets)

Canonical shorthand folds (matching `Preme.Predicate.normalize/1` aliases already present in `baselines/pool_coverage.tsv`):
- `{:and, [single]}` -> `single` (`:permanent`, `:spell`, `:stack_object`, `:player`, `:opponent`).
- `{:and, [:permanent, {:not, {:type, :land}} | rest]}` (when `:other` is absent) -> `{:and, [:nonland_permanent | rest]}` (folding `{:and, [:nonland_permanent]}` -> `:nonland_permanent`).
- `{:and, [:spell, {:type, :creature}]}` -> `:creature_spell`; `{:and, [:spell, {:not, {:type, :creature}}]}` -> `:noncreature_spell`.
- Factoring identical heads across branch-local pre-mods (e.g. `"White creatures and black creatures"` -> `{:and, [:permanent, {:type, :creature}, {:or, [{:color, :white}, {:color, :black}]}]}`).

---

### 22.5 Derived Attributes (Replacing Manual YAML Flags)

Flat entries previously maintained `domain`, `verb_form`, `damageable`, target `count`, `up_to`, and `constraint` by hand. Every one of these is now derived mechanically from `%ParsedSubject{}`:

| Attribute | Derivation Rule |
| --- | --- |
| **`verb_form`** | `:singular` when `header.number == :singular` (including `each [other]` and `each of up to N [other] target`) or single-player flat ref; `:plural` when `header.number == :plural` (or flat `"you"` / `"they"`). |
| **`damageable?`** (CR 120.1a) | `true` iff **every** branch guarantees a player (`:player`, `:opponent`), `:any_target`, OR a `:battlefield` permanent whose predicate guarantees `{:type, :creature}`, `{:type, :planeswalker}`, `:attacking`, `:attacking_or_blocking`, or a CR 205.3j planeswalker subtype (`Subtypes.set_of(st) == :planeswalker`). Bare creature subtypes without `"creature"` or combat status (e.g. `"target Elf"`) derive `damageable?: false` under CR 205.3m (Kindred noncreature permanents can carry creature subtypes), which is more rules-accurate and affects 0 compiling pool cards (verified across all 32,454 cards). |
| **`creature_only?`** | `true` iff `:battlefield` permanent and every branch guarantees `{:type, :creature}` (used by `damageable_creature_subject` and `plural_creature_target_subject`). |
| **`count` & `up_to`** | Taken directly from `header.count` (`1`, `{:up_to, 1}`, `n`, `{:up_to, n}`, `{:range, 1, 2}`, `{:range, 0, :infinity}`). |
| **`constraint`** | Derived from qualifier/zone parts (`:different_controllers` from `subj_qual_different_controllers`, `:same_zone` from `subj_zone_from_single_gy`); multiple conflicting constraints are rejected. |
| **`entity_kind` & `zone`** | Derived from `heads` + `zone` (`:player`, `:permanent`, `:card`, `:spell`, `:stack_object`, `:mixed_player_permanent`). |

---

### 22.6 Data Layout, Regex Envelope & Compilation Pipeline (D18)

- **Files under `templates/`:**
  - `templates/subject_parts.yaml`: pure YAML data holding the 6 axis tables (`headers`, `pre_modifiers`, `heads`, `controllers`, `qualifiers`, `zones`) and the **active combinator enablement table** (`combinators`). `SubjectGrammar` refuses any parse that requires a part or combinator not present in `library.subject_parts`. Added to `Loader.@files` so `Loader.digest` hashes it automatically; `manifest.yaml` bumps to `schema_version: 2` (with `Loader` still accepting `schema_version: 1` flat-only fixture libraries in existing tests).
  - `templates/subjects.yaml`: retained for the **25** flat non-compositional entries (§22.8).
- **Proposed additions (`Loader.load_with_additions/2` & `DryRun`):**
  - `Loader.@proposed_sections` accepts `"subject_parts"` (any subset of the 6 axis lists plus `"combinators"`) alongside `"keywords"`, `"subjects"`, `"prefixes"`, `"clauses"`, and `"abilities"`, merging them in memory and validating every proposed part/combinator individually.
  - `Preme.Templates.DryRun` attributes newly matched abilities back to proposed subject part and combinator IDs, reports unused proposed parts/combinators, runs flat-vs-grammar overlap checks, and runs pool-wide D18 card-name checks on proposed subject parts.
- **New pure compiler module (`Preme.Templates.SubjectGrammar`):**
  - `SubjectGrammar.compile/2` (called by `Loader`): validates every part and combinator entry (closed keys, valid `subj_*` ID format, valid IR fragments), builds lookup indices and bounded capture regexes per domain, and runs the load-time flat-vs-grammar overlap check (§22.8).
  - `SubjectGrammar.parse_for_domain/3` (`(domain, raw, library) -> {:ok, ir, trace} | {:error, reason}`): parses `raw` into `%ParsedSubject{}`, checks scope rules (§22.4) and active combinator enablement, derives attributes (§22.5), verifies the domain acceptance contract (§22.7), projects to the domain's IR shape, and returns `%{subject_ids: [...], nested_ids: [...], breakdowns: [...]}`.
- **D18 #5 static checks (`Checker` & `Loader.check_library_id_namespace/1`):**
  - `Loader.check_library_id_namespace/1` includes all IDs from `library.subject_parts` (all 6 axes + `combinators`) in the global unique-ID and reserved-tag check.
  - `Checker.check_no_card_names/2`, slot-parity checking, and `Checker.check_subjects/1` validate every part and combinator in `library.subject_parts` against `fdn.json` (and `pool.json` in `DryRun`)—zero card-name checks inside `Loader` or `SubjectGrammar`.
- **Bounded capture regex (avoiding combinatorial regex blowup):**
  Instead of enumerating all combinations as a giant `a|b|c|...` alternation in `Slots.slot_regex_fragment/2`, each compositional domain compiles a compact, non-backtracking **grammar envelope regex** built directly from `subject_parts.yaml`'s closed token vocabularies (header prefixes + pre-mod words + head words/subtypes + connector words + controller/qualifier/zone tails) unioned with that domain's flat entries. Outer clauses/abilities capture the candidate span once; `Slots.parse_value_with_trace/3` then runs exact structural parsing via `SubjectGrammar.parse_for_domain/3`. Because the envelope regex is strictly bounded to subject-part tokens (never `.*?`), it never swallows surrounding clause punctuation or verbs and stays fast across all 32,454 cards.
- **Compiler manifest & ratchet (`Manifest`):** `SubjectGrammar` exposes `manifest_tables/0` (domain contracts, scope-rule constants, combinator tags) and attaches `ClauseRecorder`, keeping `baselines/compiler_manifest.json` drift-free.

---

### 22.7 Domain Projection & Slot Acceptance Contracts

The 23 domains exist because clauses require **4 IR projection shapes** paired with strict grammatical and semantic constraints:

1. **`Predicate.t()`** — bare filter predicate for `:static`, `:enchant`, and attachment triggers.
2. **`{:target_spec, Predicate.t() [, count [, constraint]]}`** — targeting spec extracted by `Matcher` into `%TargetSpec{}` + `{:slot, :tN}`.
3. **`{:objects_in, zone, Predicate.t()}`** — non-targeting mass/plural battlefield or graveyard query (`CR 115.10a`).
4. **`IR.Op.subject_expr()` / `{:anaphoric, _}`** — atomic subject expressions (`:self`, `:controller`, `:each_player`, `:each_opponent`, `:enchanted_object`, `:equipped_creature`, `{:anaphoric, _}`).

Each of the **27** existing subject slot types in `Preme.Templates.Slots` maps to an explicit **acceptance contract** in `SubjectGrammar.Domains`. A clause slot can **never** accept a subject whose quantifier, cardinality, zone, preposition, or damageability would silently change the clause's meaning:

| Slot Type | IR Shape | Allowed Modes | Count / Number | Allowed Zones & Entities | Extra Guards / Flat Domains |
| --- | --- | --- | --- | --- | --- |
| `object_subject` | `#2` / `#4` | `:target` | `1`, `{:up_to, 1}` (singular) | `:battlefield` object | Flat `:object` (`{SELF}`, `{GRANTOR}`, anaphors, attached host) |
| `multi_target_object_subject` | `#2` | `:target` | `max >= 2` or `:infinity` (plural, incl. `each_of?`) | `:battlefield` object | Rejects singular `count: 1` / `{:up_to, 1}` |
| `plural_creature_target_subject` | `#2` | `:target` | `max >= 2`, `not each_of?` | `:battlefield` creature-only | `creature_only?: true` |
| `spell_subject` | `#2` | `:target` | `1`, `{:up_to, 1}` | `:stack` `:spell` | Rejects abilities & permanents |
| `stack_object_subject` | `#2` | `:target` | `1`, `{:up_to, 1}` | `:stack` `:stack_object` | Rejects bare permanents |
| `damage_subject` | `#2` / `#3` / `#4` | `:target`, `:mass_each`, `:mass_all` | `1`, `{:up_to, 1}`, or mass (`:each_player`, `:each_opponent`, `each creature...`) | `:player`, `:battlefield` damageable, `:mixed_player_permanent` | **`damageable?: true` (CR 120.1a)**; flat `:any`, `:player` |
| `damageable_creature_subject` | `#2` | `:target` | `1`, `{:up_to, 1}` | `:battlefield` creature-only | **`damageable?: true` & `creature_only?: true`** |
| `plural_object_subject` | `#3` | `:bare_plural`, `:mass_all` | plural | `:battlefield` object | Never `:target`, never `:mass_each` |
| `mass_object_subject` | `#3` | `:mass_each`, `:mass_all` | singular or plural | `:battlefield` object | Never `:target`, never `:bare_plural`; flat `:mass_object` |
| `mass_creature_subject` | `#3` | `:mass_each`, `:mass_all` | singular or plural | `:battlefield` creature-only | `creature_only?: true`; never `:target` |
| `mass_singular_subject` | `#3` | `:mass_each` | singular (`each [other]`) | `:battlefield` object | Singular verb agreement (`gets`/`has`); never `:target` |
| `mass_plural_subject` | `#3` | `:mass_all`, `:bare_plural` | plural (`all [other]`, bare plural) | `:battlefield` object | Plural verb agreement (`their owners' hands`); never `:target` |
| `static_singular` | `#1` / `#4` | `:mass_each` | singular (`Each [other] ...`) | `:battlefield` object | Flat `:static_singular` (`{SELF}`, `Enchanted ...`, `Equipped creature`); never `:target` |
| `static_plural` | `#1` | `:bare_plural`, `:mass_all` | plural | `:battlefield` object, `:stack` spell (`"spells"`), off-BF `:card` | Flat `:static_plural`; never `:target` |
| `enchant_filter` | `#1` | `:bare_enchant` | singular (no header!) | `:battlefield` object or `:player` | Never `"target"`, `"each"`, `"all"`, `"other"` |
| `attached_creature_subject` | `#1` | flat only | — | — | Flat `:attached_creature` only |
| `player_subject` | `#2` / `#4` | `:target`, `:mass_each` | singular | `:player` | Flat `:player` (`you`, `that player`, `its controller`, etc.) |
| `player_plural_subject` | `#4` | flat only | `verb_form: :plural` | `:player` | Flat `:player` with `verb_form: :plural` (`you`, future `they`) |
| `player_singular_subject` | `#2` / `#4` | `:target`, `:mass_each` | `verb_form: :singular` | `:player` | Flat `:player` with `verb_form: :singular` |
| `single_player_singular_subject` | `#2` / `#4` | `:target` (never `:mass_each`) | `verb_form: :singular`, single player | `:player` | Excludes `:each_player` / `:each_opponent` |
| `gy_return_subject` | `#2` / `#3` / `#4` | `:target` or `:mass_all` | any target count or `all` | `:graveyard` `:card`, prep `:from` | Flat `:gy_return` (`{SELF} from your graveyard`) |
| `gy_exile_subject` | `#2` / `#3` | `:target` or `:mass_all` | `1`, `{:up_to, 1}`, or `all` | `:graveyard` `:card`, prep `:from` | Flat `:gy_exile_mass` (`each opponent's graveyard`) |
| `gy_exile_single_subject` | `#2` | `:target` | `1`, `{:up_to, 1}` | `:graveyard` `:card`, prep `:from` | Rejects plural targets and mass GY |
| `gy_exile_multi_subject` | `#2` | `:target` | `max >= 2` or `:infinity` | `:graveyard` `:card`, prep `:from` | Rejects singular targets and mass GY |
| `gy_cast_subject` | `#2` | `:target` | `1` | `:your_graveyard` `:card`, prep `:from` | Singular target from your GY only |
| `gy_flashback_subject` | `#2` | `:target` | `1` | `:your_graveyard` instant/sorcery `:card`, prep `:in` | Preposition `:in` only |
| `gy_mass_subject` | `#3` | `:mass_all` | plural (`all ...`) | `:graveyard` `:card`, prep `:from` | Never `:target` |

*Zero clause churn in Batch L:* Every existing entry in `templates/{prefixes,clauses,abilities}.yaml` keeps its current slot type name and automatically inherits compositional subjects through this contract table.

---

### 22.8 What Stays Flat & Load-Time Overlap Rejection

Of the **125** main-line entries in `templates/subjects.yaml`, the compositional grammar replaces **100** entries and **25** remain flat across five non-compositional categories:

1. **Self, grantor, and deictic/anaphoric pronouns (12 entries):** `self` (`"{SELF}"`, `object`), `static_self` (`"{SELF}"`, `static_singular`), `gy_return_self` (`"{SELF} from your graveyard"`, `gy_return`), `grantor` (`"{GRANTOR}"`, `object`), `you` (`"you"`, `player`), `it` (`"it"`, `object`), `that_creature`, `that_card`, `that_permanent`, `that_creature_or_planeswalker`, `that_player`, `anaphoric_its_controller` (`"its controller"`). *(Future non-FDN flat anaphors: `"they"`, `"that creature's controller"`, `"that spell's controller"`, and attack-guarded `"defending player"`.)*
   - *Why flat:* Atomic referents resolved by anaphora/context, not quantifier + modifier + head compositions.
2. **Attachment host references (8 entries):** `equipped_creature_object`, `enchanted_creature_object`, `attached_equipped_creature`, `attached_enchanted_creature`, `enchanted_creature`, `equipped_creature`, `enchanted_permanent`, `enchanted_land`. *(Future non-FDN: `enchanted_permanent_object`.)*
   - *Why flat:* CR 303.4m vs CR 301.5f asymmetry (§19.5) and atomic host subject refs (`:enchanted_object`, `:equipped_creature`).
3. **Idiomatic rules shorthand `"any target"` (1 entry):** `any_target` (`"any target"`, `any` -> `{:target_spec, :any_target}`, CR 115.4).
   - *Why flat:* Single idiomatic rules keyword phrase, not `"any"` + head noun `"target"`.
4. **Whole-zone-as-object graveyard phrases (1 entry):** `gy_exile_each_opponents_graveyard` (`"each opponent's graveyard"`, `gy_exile_mass`). *(Future non-FDN: `"all graveyards"`.)*
   - *Why flat:* Names a zone directly rather than cards in a zone.
5. **Single-card bespoke relative/asymmetric clauses (3 entries):** `mass_each_nonland_mv_x_combat_damaged_controller` (1 card in Vintage), `subtype_a_and_other_subtype_b_you_control` (asymmetric `:other` on branch 2 only), and `gy_exile_target_creature_put_there_this_turn` (1 card in Vintage).
   - *Why flat:* Genuine one-offs whose inclusion as general grammar parts would add complexity for a single card.

**Strict no-overlap enforcement (no silent precedence):**
Neither flat entries nor the grammar may shadow the other:
- **Load-time rejection (`Loader.load/1`, `Loader.load_with_additions/2`, `Checker.check_subjects/1`):** For every flat entry `e` in `subjects.yaml`, the loader instantiates its sample phrase (`Slots.sample_subject_phrase(e)`) and runs `SubjectGrammar.parse_for_domain/3` across every domain `e` participates in (including derived `:damage`, `:damageable_creature`, and `:player_*`). If the grammar also parses that phrase, loading fails immediately with `{:error, {:subject_flat_grammar_overlap, e.id, domain, phrase, part_ids}}`.
- **Match-time defense in depth (`Slots.parse_value_with_trace/3`):** Every domain lookup evaluates BOTH flat entries and `SubjectGrammar.parse_for_domain/3`; if both match a runtime phrase, it returns `{:error, {:ambiguous_subject, raw, [flat_id | part_ids]}}` (surfaced loudly by `Checker.check_zero_ambiguity/2` and `Matcher.diagnose_ambiguities/3`).

---

### 22.9 Testing the Parts & Non-Additive Combinations (`ScenarioGate`, D5)

#### 22.9.1 Extending `Preme.Templates.ScenarioGate`

Batch K (§21.2.4) left `subjects.yaml` outside `checked_ids` pending Batch L's grammar. Batch L extends `ScenarioGate.check/4`:

1. **Trace reporting:** Every compositional parse emits the exact ordered list of part IDs (`subj_hdr_*`, `subj_pre_*`, `subj_head_*`, `subj_ctrl_*`, `subj_qual_*`, `subj_zone_*`) plus any triggered non-additive combinator ID (`subj_comb_*`, §22.9.3) into `meta.subject_template_ids` (and any inner keyword IDs `"keyword:<atom>"` into `meta.nested_template_ids`). `Matcher.all_used_template_ids/1` and `Oracle.FileChecks.verify_card_uses_template/4` already read `subject_template_ids`, so an oracle template file in `scenarios/templates/<family>.yaml` can name any subject part ID or combinator ID in its `templates:` header and scenario `template:` field immediately.
2. **Expanded `checked_ids` (driven solely from the library, never a hardcoded list in code):** Add to `ScenarioGate`'s `checked_ids`:
   - all remaining flat subject IDs in `library.subjects`,
   - all enabled part IDs in `library.subject_parts` (`headers`, `pre_modifiers`, `heads`, `controllers`, `qualifiers`, `zones`)—excluding only empty-pattern implicit headers (`pattern == ""`), and
   - all enabled combinator IDs in `library.subject_parts.combinators`.
   *(Closed slot-level vocabulary tables—CR 205.3 subtypes, CR 105.1 colors, positive/plural numbers, counter kinds, and Tier-3 keywords—stay exempt from per-value scenarios; the **part** introducing each slot is the gated unit.)*
3. **Foundations-used vs Foundations-unused parts & combinators (settled):**
   Under D5, no Foundations-unused template or combinator may join `templates/` without an oracle scenario (and Batch K's shrinking ratchet on `baselines/template_scenario_exceptions.txt` forbids adding new exceptions). Therefore:
   - **`templates/subject_parts.yaml` (main line):** ships **only the Foundations-used parts and the 5 Foundations-covered combinators** (`subj_comb_other_first_target`, `subj_comb_list_shared_controller`, `subj_comb_list_narrow_creature_qual`, `subj_comb_list_shared_qual`, `subj_comb_each_of_up_to_n`), so `ScenarioGate` passes with **zero** new exceptions in `baselines/template_scenario_exceptions.txt` and `SubjectGrammar` refuses any parse requiring a staged Foundations-unused part or combinator.
   - **`data/pass/subject_parts_proposed.yaml` (outside `templates/`):** holds the **Foundations-unused parts and the 6 Foundations-unused combinators** (`subj_comb_other_post_target`, `subj_comb_list_shared_mv`, `subj_comb_list_shared_premod`, `subj_comb_list_branch_premod`, `subj_comb_repeated_each_objects`, `subj_comb_player_or_controlled_perm`), plus the 6 non-compositional flat entries from the 191 under `subjects:`, verified via `mix preme.dry_run data/pass/subject_parts_proposed.yaml` and ready to move into `templates/subject_parts.yaml` as soon as the oracle's template writers land their `scenarios/templates/subjects-*.yaml` files under D5/D15.

#### 22.9.2 What a Scenario for a Subject Part Must Show (Template-Writer & Reviewer Checklist)

Every Foundations-unused compositional subject part (`subj_hdr_*`, `subj_pre_*`, `subj_head_*`, `subj_ctrl_*`, `subj_qual_*`, `subj_zone_*`) and flat anaphoric/zone subject requires scenarios in `scenarios/templates/subjects-<axis>.yaml` on a real card from the Vintage pool (preferring the card whose wording the most other cards share, D5). Scenarios must prove **both** what matches and what is excluded under the Comprehensive Rules:

- **Headers (`subj_hdr_*`):**
  - *Basic:* exercise the header's cardinality (choose `N`, choose `0` and `N` for `"up to N"`, choose `1` and `2` for `"one or two"`, choose `0` and `>= 2` for `"any number of"`, affect multiple matching permanents for `"each"` / `"all"`).
  - *Refusal / non-targeting edge:* refuse `N - 1` and `N + 1` targets under `illegal`; refuse duplicate targeting of the same object (CR 115.3); for `"other"`/`"another"`, refuse `{SELF}` (or prior target); for non-targeting mass (`each`, `all`, bare plural), include a **hexproof** permanent and assert it **is** affected (CR 115.10a).
- **Pre-modifiers (`subj_pre_*`):**
  - *Basic:* affect an object satisfying the modifier.
  - *Not-happen (excluded object):* place an otherwise-identical object violating **only** that modifier (e.g. nonlegendary for `legendary`; a token for `nontoken`; a black creature—and a multicolored black-and-white creature—for `nonblack`; a tapped permanent for `untapped`; a basic land for `nonbasic`; a creature with the excluded subtype or changeling for `non-<Subtype>`). Refuse it under `illegal` (or make it the sole candidate for a trigger so CR 603.3d removes it) or assert it is untouched by a mass/static effect.
- **Heads (`subj_head_*`):**
  - *Basic:* affect an object of that type/subtype/zone.
  - *Not-happen:* refuse/ignore an object of a wrong type, wrong subtype, or wrong zone (e.g. a creature card in graveyard vs permanent on battlefield per CR 109.2; a non-Equipment artifact for `Equipment`).
  - *Kindred noncreature check (CR 205.3m, CR 308.2):* for `subj_head_subtype_creature` (`"<Subtype> creature(s)"`) and coordinated `"<Subtype1> or/and <Subtype2> creature(s) [card|spell]"`, include a **Kindred noncreature permanent or card** carrying that creature subtype (e.g. a Kindred Enchantment — Elf or a Kindred Instant with Changeling in the graveyard) and prove it is **refused / not matched** while a genuine creature of that subtype matches.
- **Controllers / Owners (`subj_ctrl_*`):**
  - *Basic:* affect an object with the required controller/owner.
  - *Not-happen:* refuse/ignore an identical object with the wrong controller/owner; for `"you own but don't control"`, exclude both a permanent you own-and-control AND one an opponent owns-and-controls.
  - *3-player defending-player proof (CR 508.5, D17):* for `subj_ctrl_defending_player_controls` (`"defending player controls"`), run a **3-player** scenario testing **both** (a) attacking Player B and (b) attacking a planeswalker controlled by Player B, while Player C also controls matching permanents. Prove only Player B's permanents match (never Player C's and never your own).
- **Qualifiers (`subj_qual_*`):**
  - *Basic:* match at the exact boundary (`power == N`, `toughness == N`, `mv == N`, `mv == X`, has counter/keyword, lacks counter/keyword).
  - *Not-happen (boundary ± 1):* refuse/ignore an object just past the boundary (`N + 1` for `"or less"`, `N - 1` for `"or greater"`, `mv != X`, wrong counter kind, creature that *does* have the counter for `"that doesn't have a <k> counter on it"`, creature with the keyword for `"without"`).
  - *Off-battlefield zone proof (CR 109.2a, CR 110.1):* for `subj_qual_not_on_battlefield` (`"that aren't on the battlefield"`), prove matching cards you own in **hand** and in **graveyard** are affected (e.g. gain flash / can be cast off-turn), while matching permanents on the **battlefield** and matching cards owned by an **opponent** in hand/graveyard are **not** affected.
  - *Chosen-type proof (CR 614.12a):* for `subj_qual_of_chosen_type` (creature heads only), prove a creature of the chosen creature type matches while a creature of another type does not.
- **Zones (`subj_zone_*`):**
  - *Basic:* affect a matching card in the named graveyard.
  - *Not-happen & 3-player same-graveyard proof (CR 109.2a, CR 108.3, D17):* refuse/ignore a matching card in the wrong player's graveyard. For `"from an opponent's graveyard"`, `"in an opponent's graveyard"`, `"from a graveyard"`, `"in a graveyard"`, and `"from a single graveyard"` with plural target count (`count >= 2`), include a **3-player** scenario with matching cards in two different opponents' graveyards: prove selecting one card from each graveyard is **refused under `illegal`** (`constraint: :same_zone`), while selecting two cards from the same opponent's graveyard succeeds.
- **Flat Anaphoric & Combat Player Subjects (`defending_player`, `that_creatures_controller`, `that_spells_controller`):**
  - *3-player defending-player proof (CR 508.5, D17):* for `defending_player`, run a **3-player** scenario testing both attacking Player B directly AND attacking a planeswalker controlled by Player B; prove the effect hits Player B in both cases and leaves Player C unaffected.
  - *Last-known-information proof (CR 608.2h):*
    - For `that_creatures_controller`: steal a creature owned by Player B so Player A controls it (or vice versa), then destroy/exile it with an ability whose follow-up affects `"that creature's controller"`. Prove the effect applies to the creature's **last controller on the battlefield** via LKI, **not** its owner.
    - For `that_spells_controller`: counter a spell controlled by Player B and follow up with an effect on `"that spell's controller"` (e.g. dealing damage / losing life). Prove the effect still resolves against Player B via LKI even though the countered spell has already moved from the stack to the graveyard.

#### 22.9.3 Non-Additive Combinations & How Each Is Tested (Template-Writer & Reviewer Checklist)

Eleven compositional subject combinations have scope or interaction semantics that are **not** the sum of their individual parts. The engine emits an explicit combinator ID (`subj_comb_*`) into `subject_template_ids` for each one, so `ScenarioGate` gates every combinator directly (5 are already covered by Foundations cards; 6 require scenarios in `scenarios/templates/subjects-combinators.yaml` before they move onto the main line under D5/D15). Each combinator scenario must prove the exact non-additive boundary listed below:

| Combinator ID | Combination | Why Not Additive | Required Scenario Proof | FDN? |
| --- | --- | --- | --- | --- |
| `subj_comb_other_first_target` | `"another"`/`"other"` on `:t1` of a permanent (CR 201.5) | Excludes `{SELF}` while allowing up to `N` other targets | Refuse `{SELF}` under `illegal`; accept another matching permanent | Yes |
| `subj_comb_other_post_target` | `"another"`/`"other"` after an earlier overlapping target (CR 115.3) | Excludes `:t1` (`{:not_in_slot, :t1}`), **NOT** `{SELF}` | Refuse `[a, a]` under `illegal`; on a creature source (*Ulvenwald Tracker*), prove `[b, self]` **succeeds** | No |
| `subj_comb_list_shared_controller` | Noun list + trailing controller (`A or B an opponent controls`) | Naive narrow scope leaves `A` uncontrolled | Refuse **your own `A`** (first branch) under `illegal`; accept opponent's `A` and opponent's `B` | Yes |
| `subj_comb_list_shared_mv` | Noun list + trailing mana value (`A or B with MV <= N`) | Naive narrow scope leaves `A` unbounded | Refuse **`A` with MV `N + 1`** (first branch) under `illegal`; accept `A` and `B` at MV `N` | No |
| `subj_comb_list_shared_qual` | Noun list + trailing universal non-MV qualifier (`A or B that's red or blue`, `A or B of the chosen color`) | Naive narrow scope leaves `A` unqualified | Refuse **`A` failing the qualifier** (first branch) under `illegal`; accept qualifying `A` and qualifying `B` | Yes |
| `subj_comb_list_narrow_creature_qual` | Mixed noncreature + `creature` + `with <kw\|P/T>` (`artifact, enchantment, or creature with flying`) | Opposite of shared MV: naive broad scope rejects non-flying artifacts | Accept an artifact with **no flying / no power** AND a flying creature; refuse a non-flying creature under `illegal` | Yes |
| `subj_comb_list_shared_premod` | Shared pre-modifier on list (`nontoken artifact or enchantment`, `tapped Merfolk or Kithkin creature`) | Naive narrow scope leaves Branch 2 unconstrained; coordinated `<Sub1> or <Sub2> creature` also distributes `{:type, :creature}` to every subtype | Refuse a **token enchantment** / **untapped Kithkin creature** (second branch) under `illegal`; for coordinated subtype creatures, also refuse a **Kindred noncreature** of Branch 1's subtype (CR 205.3m, CR 308.2) | No |
| `subj_comb_list_branch_premod` | Compound head or branch-local pre-mod on list (`land creature or nonbasic land`, `artifact creatures and Vehicles`, `Elf or Soldier creature`, `Vampire or Wizard creature card`) | Pre-mod / compound type on one branch must NOT leak onto an unrelated branch, while coordinated `<Sub1> or/and <Sub2> creature(s)` MUST distribute `{:type, :creature}` across all coordinated subtypes | Accept a **basic** land creature AND a **noncreature** nonbasic land while refusing a basic noncreature land under `illegal`; for coordinated `<Sub1> or/and <Sub2> creature(s) [card\|spell]`, accept creatures of both subtypes and **refuse a Kindred noncreature permanent or graveyard card** carrying Branch 1's subtype (CR 205.3m, CR 308.2) | No |
| `subj_comb_each_of_up_to_n` | `"each of up to N [other] target <plural>"` (CR 115.3, 115.6, 608.2b) | `"each"` normally means non-targeting mass, yet this **does** target and allows 0 | Accept `0` and `N` targets; refuse `N + 1`; refuse a **hexproof** creature (proves targeting!); verify partial resolution when one target becomes illegal | Yes |
| `subj_comb_repeated_each_objects` | `"each <object_np1> and each <object_np2>"` | Coordinates two separate mass object clauses into one union over matching object zones (never `:player`) | Affect matching objects from both branches (including hexproof, CR 115.10a) and leave non-matching objects untouched | No |
| `subj_comb_player_or_controlled_perm` | `"target <player>, <perm1> <ctrl>, or <perm2> <ctrl>"` | Mixes a player head with per-branch-controller permanent heads without letting the controller leak onto the player | Accept the named player and an opponent-controlled permanent of either type; refuse your own permanent of either type under `illegal` | No |

#### 22.9.4 Impact on Oracle Format & Briefs

- **`oracle/docs/SCENARIOS.md` (zero breaking schema changes):** The frozen v1 template-file format (`family`, `templates.<id>.pattern`, scenario `template: <id>`, `cites.card`, `cites.lines`) requires **no schema change**. One small non-breaking note is recommended for the orchestrator to add under "A template file": clarify that `templates:` may name subject part IDs (`subj_*`) and combinator IDs (`subj_comb_*`) whose `pattern:` is the part's wording fragment (e.g. `"nontoken"` or `"<list> with mana value {n} or less"`), and that each part/combinator gets its own focused scenario (`template:` remains a single string).
- **`oracle/docs/agents/template-writer.md` and `oracle/docs/agents/reviewer.md` (brief updates for orchestrator):** Add the per-axis scenario checklist (§22.9.2) and non-additive combinator checklist (§22.9.3) so template writers and blind reviewers verify excluded objects, boundary ± 1 edges, hexproof non-targeting checks, first/second-branch leak checks, and post-target `{SELF}` legality.

---

### 22.10 Meaning-Review Dump (`mix preme.meaning`)

To let the blind meaning reviewer (`docs/agents/meaning-reviewer.md`) judge every subject part across **every** surface phrase and card that uses it:

1. **Catalog registration (`Preme.Templates.MeaningDump`):**
   - Register every part from `library.subject_parts` under `section: :subject_parts` and every combinator from `SubjectGrammar.combinator_tags/0` under `section: :subject_combinators` (ordered in `index.md` right after `:subjects`), showing `pattern`, `raw_ir`, and `extra` (axis, scope class, domain/header metadata).
   - Each used part/combinator gets its own `templates/<id>.md` file (e.g. `templates/subj_pre_nontoken.md`, `templates/subj_comb_list_shared_controller.md`).
2. **Distinct-Phrases Summary Table at top of `templates/subj_*.md`:**
   Before the individual card abilities, every subject-part and combinator dump file prints a deduplicated summary table of every distinct `{surface_phrase, slot_domain, projected_subject_ir}` observed in the dump:
   ```markdown
   ## Distinct Phrases Using `subj_ctrl_opponent_controls`

   | Phrase | Slot Domain | Abilities | Cards | Sample Card | Projected Subject IR |
   | --- | --- | ---: | ---: | --- | --- |
   | `target artifact or creature an opponent controls` | `object_subject` | 8 | 8 | Vault Guardsman | `{:target_spec, {:and, [:permanent, {:or, [{:type, :artifact}, {:type, :creature}]}, {:controller, :opponent}]}}` |
   ```
   Abilities below are sorted by `{matched_phrase, subject_ir_fp, ab.normalized, ab.semantic_fp, ab.card_name, ab.oracle_id, ab.face_index, ab.line}` so identical phrases sit side by side.
3. **Per-Ability Subject Breakdown:**
   Every ability entry that used one or more compositional or flat subjects prints a concise **Parsed subject(s)** block between **Normalized** and **Compiled IR**, showing each part's IR contribution alongside the final projected subject IR (and marking flat `subjects.yaml` entries with `, flat`):
   ```markdown
   - **Parsed subject(s):**
     - `target` (`object_subject`): `"target artifact or creature an opponent controls"` -> `subj_hdr_target` (`{:target, 1}`), `subj_head_artifact` (`{:type, :artifact}`), `subj_head_creature` (`{:type, :creature}`), `subj_ctrl_opponent_controls` (`{:controller, :opponent}`), `subj_comb_list_shared_controller` (`{:combinator, :shared_controller}`) -> `{:target_spec, {:and, [:permanent, {:or, [{:type, :artifact}, {:type, :creature}]}, {:controller, :opponent}]}}`
     - `who` (`player_subject`, flat): `"its controller"` -> `anaphoric_its_controller` (`{:anaphoric, :its_controller}`) -> `{:controller_of, {:slot, :t1}}`
   ```
4. **By-distinct-ability dump mode (`mix preme.meaning NAMES_FILE --out-dir DIR --by-ability [--max-file-bytes N]`):**
   For large Tier 1 landing reviews (such as `data/pass/main-norulings.txt`), `--by-ability` deduplicates matched abilities by `{normalized_text, semantic_ir_fingerprint}` (stripping `:id`/`:line` at both top-level and `:static_group` child levels) so each distinct ability is reviewed once under a stable content-addressed ID (`ab_<12hex>`):
   - **Grouping & size splitting:** entries are grouped by ability family (`keywords`, `enchant_and_equip`, `static`, `replacement_and_prevention`, `activated_mana`, `activated_loyalty`, `activated`, `triggered`, `spell`, `modal`, `other`), sorted within each group by primary template ID, full template IDs, subject IDs, and normalized text, and split into `abilities/<group>[_NN].md` files so no file exceeds `--max-file-bytes` (default `120_000` bytes).
   - **Per-file template reference:** every template ID (`own`, `subject`, `nested`) referenced by a file's entries appears once at the top of that file with its section, pattern, and template IR.
   - **Per-entry fields & card context:** each entry lists all distinct raw texts (showing what normalization stripped), normalized text, per-line template IDs, **Parsed subject(s)** (compositional + flat), canonical compiled IR, **Effective runtime semantics**, and the cards using it (count, name, type line, `in_fdn`, CR 607.2a warnings). Entries used by `<= 5` cards also embed each card's full Oracle text and official rulings inline.
   - **Card index:** `index.md` embeds every card inline when within `--max-file-bytes`, or shards into `cards/cards_NN.md` files listing each card's `in_fdn` flag, full Oracle text, rulings, CR 607.2a warnings, CR 305.6 intrinsic land abilities, and the stable `ab_...` entry IDs of its abilities (so a card counts as reviewed when all of its listed entries are).
   - The existing per-template mode (without `--by-ability`) remains unchanged.
5. **Revised meaning-reviewer brief (`docs/meaning-reviewer.md`):** Because `docs/agents/` is fenced from implementers, Batch L writes the full revised blind meaning-reviewer brief (incorporating the **Distinct Phrases** summary table, per-ability **Parsed subject(s)** blocks, `subj_comb_*` scope-rule checks, chosen-type and coordinated subtype-list checks, and `--by-ability` dump guidance) to `docs/meaning-reviewer.md` for the orchestrator to move into `docs/agents/meaning-reviewer.md`.

---

### 22.11 Build-Step Acceptance Checks & Implementation Plan

#### Acceptance Checks Required in the Build Step

1. **Zero compiled-card drift:** `HEX_OFFLINE=1 mix preme.coverage --pool vintage --diff` reports **0** `no_longer_compiling`, **0** `changed_ir` across all 6,333 baseline compiling cards, and **0** `foundations_changes` across all 517 Foundations cards (plus 30 tokens and 2 emblems). Any difference is treated as a grammar bug unless proven against the CR that the old IR was wrong (and left unchanged in Batch L).
2. **Complete 191-entry audit table:** For every one of the 191 proposed entries in `data/pass/subjects-coverage-pass.yaml` (`data/pass/subjects-coverage-pass-new-ids.txt`), test every pool phrase the entry matched against the full grammar (main-line parts + proposed non-FDN parts) and report a full 191-row table partitioned into:
   - **Read identically** (equivalent normalized Predicate/TargetSpec/SubjectExpr IR),
   - **Read differently (and why)** — expected strictly for entries whose proposed IR had a rules bug (e.g. `:other` instead of `{:not_in_slot, :t1}` on post-target `"another"`, `{st:plural_subtype}` on singular `"creature or Food card"`, unguarded `defending_player` -> `triggering_player`, untyped `its_controller` on `"that creature's/spell's controller"`),
   - **Not read (and why)** — expected strictly for the ~6 flat non-compositional entries (`defending_player`, `that_creatures_controller`, `that_spells_controller`, `they`, `enchanted_permanent_object`, `gy_exile_all_graveyards`) or genuinely ambiguous phrases.
3. **Newly compiling Vintage pool cards:** Report exact count of newly compiling cards with **no other template changes** (both with Foundations-used main-line parts alone and with the proposed non-FDN parts via `DryRun`), broken down by the parts they use.
4. **Accounting of the 125 main-line entries:** Report exact list of the **100** replaced entries and **25** flat entries remaining in `templates/subjects.yaml`.
5. **Fixture-only unit & negative test suite (`test/preme/batch_l_subject_grammar_test.exs`, never mutating `templates/` or `oracle/`):**
   - Parsing, IR projection, attribute derivation, and trace provenance across all 6 axes and all 27 slot contracts.
   - Load-time rejection of flat-vs-grammar overlap (`:subject_flat_grammar_overlap`) and match-time ambiguity rejection.
   - Every scope rule (all 6 rules + all 11 combinators), passing and failing, including every phrase that **must not match**:
     - `"target"` in non-targeting mass/static/enchant slots; `"each"`/`"all"`/bare plural in singular target slots; plural target in singular `object_subject` slot; non-damageable subject in `damage_subject`; non-creature in `damageable_creature_subject`;
     - `"another target creature"` as `:t1` on a spell; `"other target creatures"` after a different-type overlapping permanent target on a permanent (*Rhino*, *Kinetic Ooze*, *Amy Rose*);
     - `"target attacking creature or planeswalker"`, `"target nonbasic land or creature"`, `"target non-Elf creature or artifact"`, `"target creature or artifact with flying"`, `"target opponent or creature an opponent controls"` without per-branch guard, `"target creature card you control from your graveyard"` (CR 109.4);
     - `"defending player controls"` on a non-attack trigger.
   - `ScenarioGate` fixture tests for subject parts and combinators (missing part scenario, missing combinator scenario, unknown part ID, Foundations-covered pass, closed-table exemption).
   - `MeaningDump` fixture tests verifying `templates/subj_*.md`, the **Distinct Phrases** table, per-ability **Parsed subject(s)** blocks, and byte-for-byte determinism.
   - Quality gate: `mix format --check-formatted`, `mix compile --warnings-as-errors` (dev and test), `mix credo --strict`, `mix dialyzer`, `mix test`, `mix preme.templates`, and full `mix preme.oracle` (zero regressions).

#### Planned Modules & Files (Build Step)

| File | Role |
| --- | --- |
| `templates/subject_parts.yaml`, `templates/subjects.yaml`, `templates/manifest.yaml` | Compositional part tables (Foundations-used parts + 5 Foundations-covered combinators on main line), 25 retained flat entries, `schema_version: 2`. |
| `data/pass/subject_parts_proposed.yaml` | Foundations-unused parts + 6 Foundations-unused combinators (plus 6 flat entries from the 191) validated via `DryRun` and ready for oracle-first D5 admission. |
| `lib/preme/templates/subject_grammar.ex` | Pure parser, scope-rule engine, combinator enablement check, attribute derivation, canonical IR emitter, domain acceptance contracts, bounded capture regex builder. |
| `lib/preme/templates/loader.ex`, `slots.ex`, `matcher.ex`, `checker.ex`, `dry_run.ex` | Load `subject_parts.yaml` (and `"subject_parts"` in `load_with_additions/2`), enforce flat-vs-grammar disjointness & D18 checks in `Checker`/`DryRun`, delegate subject slots with trace + breakdown, resolve `:other_contextual` and `{:controller_anaphoric, :defending_player}` in `Matcher`. |
| `lib/preme/templates/scenario_gate.ex` | Derive checked subject part and combinator IDs directly from `library.subject_parts` and `library.subjects`. |
| `lib/preme/templates/meaning_dump.ex` | Catalog `:subject_parts` & `:subject_combinators`, render **Distinct Phrases** tables and **Parsed subject(s)** blocks. |
| `docs/meaning-reviewer.md` | Full revised blind meaning-reviewer brief for orchestrator transfer to `docs/agents/meaning-reviewer.md`. |
| `lib/preme/templates/manifest.ex`, `baselines/compiler_manifest.json`, `baselines/pool_coverage.tsv` | Wire `SubjectGrammar` into compiler manifest, refresh manifest snapshot, and append newly compiling main-line cards to pool baseline (0 changed IR, Foundations unchanged). |
| `test/preme/batch_l_subject_grammar_test.exs` | Fixture-only grammar, scope, refusal, overlap, `DryRun`, `ScenarioGate`, and `MeaningDump` tests. |

#### Resolved Confirmations (from Design Review & Orchestrator)

1. **Foundations-unused parts & combinators rollout (D5):** Confirmed — `templates/subject_parts.yaml` ships only Foundations-used parts and the 5 Foundations-covered combinators (zero new exceptions in `baselines/template_scenario_exceptions.txt`); Foundations-unused parts and combinators are staged in `data/pass/subject_parts_proposed.yaml` and enabled only when listed in `subject_parts.yaml`.
2. **Canonical shorthand folding:** Confirmed — fold `:nonland_permanent`, `:creature_spell`, `:noncreature_spell`, and canonical conjunct ordering in `SubjectGrammar` so all 6,333 baseline compiling cards preserve exact SHA-256 `ir_fingerprint`.

---

### Batch X (Helper Wave 2 — Library v0.26.0) Slot & Template Additions

- **New slot kind `:living_swap_type`:** Closed lowercase singular permanent-type word (`"artifact" => :artifact`, `"creature" => :creature`, `"enchantment" => :enchantment`, `"land" => :land`, `"planeswalker" => :planeswalker`), paired with `{=what}s` backreference matching in `each_player_exile_gy_sac_bf_return_exiled` (`templates/clauses.yaml`).
- **`{S}` snow mana symbol in cost slots:** Added `S` to `@known_literal_brace_re`, `@canonical_mana_cost_re`, `@canonical_mana_cost_x_re`, and cost-list / cycling / additional-cost mana regexes in `Preme.Templates.Slots` so `{S}` is accepted in cost slots (`mana_cost`, `x_mana_cost`, `cost_list`, `cycling_mana_cost`, `additional_cost`) and as a known literal brace in clause patterns (`add_persistent_mana_per_snow_spent`, `if_snow_spent_skip_next_untap`).
- **`:spell_cost_filter` extension:** Added closed phrases `"Spells"` (`:any`), `"Instant spells"`, `"Sorcery spells"`, `"White/Blue/Black/Red/Green spells"`, `"Artifact and enchantment spells"`, and `"Artifact, instant, and sorcery spells"`.
- **`:dynamic_value` extension:** Added `"the amount of {S} spent to cast {SELF}" => :snow_mana_spent` (matched case-sensitively before downcasing so `{S}` and `{SELF}` braces stay exact).
- **`:keyword` extension:** Added `"fuse" => :fuse` in `Slots` and `templates/keywords.yaml` (`CR 702.102`).
- **31 new templates across 5 families:** `suspend-and-time-2` (5 subjects + 3 clauses), `suspend-grant-and-snow-1` (6 clauses), `cost-increases-and-fuse-1` (4 static cost-increase abilities + `keyword:fuse` + 1 clause), `manifest-1` (7 clauses), and `manifest-dread-and-cloak-1` (4 clauses). All 31 pass `ScenarioGate` with zero new exceptions.
