## 28. Batch R: Mechanics Wave 3 & Missing Rules

Batch R implements the **fourteen** runtime building blocks and **45 templates** planned in `data/pass/mech-3/plan.yaml` (oracle pinned at `1a7bcdc`, ~520 newly compiling Vintage cards across 7 template families, 12 new core scenario files, and extensions to `core/mana.yaml` and `core/counters.yaml`), plus **three missing core rules** (CR 205.4e legendary spells, CR 115.6 / 601.2d divided "any number of targets", and CR 118.12a "you may [do X] unless [player pays]") and the adapter/rulings-run-1 updates logged in `oracle/docs/SCENARIOS.md`.

- **Version bumps:**
  - `templates/manifest.yaml`: bump `library_version` from `"0.19.0"` to `"0.20.0"`.
  - `Preme.GameState`: bump `@format_version` from `5` to `6` because persisted structs gain new fields:
    - `Preme.TurnHistory`: `damage_dealt_to_players: %{optional(Player.id()) => non_neg_integer()}` (default `%{}`).
    - `Preme.CombatState`: `unblocked_attackers: MapSet.t(GameObject.object_id())` (default `MapSet.new()`), validated in `GameState.from_binary/1`.
    - `Preme.GameObject`: `face_down?: boolean()` (default `false`) for CR 406.3 / 406.3a face-down exile semantics.
    All new fields use plain `:safe`-serializable terms (D18) with zero closures or runtime-minted atoms.
- **Explicit scope narrowings and expansions honored from `data/pass/mech-3/plan.yaml` (`changes`):**
  - *Energy (`subsystem_energy`):* drop variable-amount energy payments (`pay any amount of {E}`, `pay one or more {E}`, `Pay X {E}`) and `Whenever {SELF} blocks, `; keep fixed-amount energy gains, costs, optional `If you do` / reflexive `When you do` payments, `unless you pay {E}`, energy-gain triggers, and `Unearth—Pay eight {E}`.
  - *Hybrid mana (`mana:hybrid`):* drop the 10 Shadowmoor/Eventide multi-mana filter lands and colorless hybrid `{C/W}..{C/G}`; keep all 10 two-color hybrids (`{W/U}..{G/U}`) and 5 monocolored 2-brid hybrids (`{2/W}..{2/G}`) across `ManaCost`, `Slots`, `Stack`, `CostModifiers`, and `PaymentPlanner`.
  - *Cumulative upkeep (`kw:cumulative_upkeep`):* drop snow (`{S}`), choice-of-mana (`{W} or {U}`), and bespoke non-standard cost actions; keep `Cumulative upkeep {cost:mana_cost}` and `Cumulative upkeep—{costs:cost_list}.` (including Layer 6 granted cumulative upkeep).
  - *Marker counters (`open_marker_counter_kinds`):* strictly exclude all unimplemented CR 122.1b–j special-rules counters and player-only counters from the open marker validator so no card compiles silently without its rules; add `self_enters_tapped_with_counters_plural`.
  - *Random card selection (`random_card_selection`):* scope strictly to card-selection randomness (hand discard clauses, spell additional discard cost, optional/unless random discard, random graveyard return); defer non-card randomness.
  - *Explore (`action_explore`):* expand with CR 111.10s **Map** tokens (`:map` in `CardStore` and `:predefined_token`) plus `player_singular_create_predefined_token_plural`.
  - *Mechanics Wave 4:* explicitly out of scope for Batch R (infect, toxic, wither, persist/undying, intimidate, unleash, backup, station, ETB optional costs, opponent conditions, `-1/-1` counter SBA cancellation, skip-next-untap); any failing Wave 4 or out-of-wave card scenarios are listed in `baselines/oracle_pending.tsv` as `card <name>`.
- **Build order** follows `plan.yaml`'s `order`:
  1. Shroud (`kw:shroud`)
  2. Horsemanship (`kw:horsemanship`)
  3. Flanking (`kw:flanking`)
  4. Bloodthirst (`kw:bloodthirst`)
  5. Hybrid Mana (`mana:hybrid`)
  6. Marker Counters of Any Kind (`open_marker_counter_kinds`)
  7. Cumulative Upkeep (`kw:cumulative_upkeep`)
  8. Energy (`subsystem_energy`)
  9. Rebound (`kw:rebound`)
  10. Encore (`kw:encore`)
  11. Ninjutsu (`kw:ninjutsu`)
  12. Explore & Map Tokens (`action_explore`)
  13. Random Card Selection (`random_card_selection`)
  14. Object Queries in Hand and Exile (`zone_query_non_bf_gy`)

---

### 28.1 Block 1 — Shroud (`kw:shroud`, CR 702.18a–b, 115.1, 115.1b, 303.4f, 608.2b, 702.6a)

- **State / Actions / Events / Replacements:** None added. `:shroud` is a static keyword atom in `Characteristics.keywords` and in `RuleEffects.player_keywords`.
- **Templates & Slots (2 — `shroud-and-evasion-1`):**
  - `keyword:shroud` (`templates/keywords.yaml`, atom `:shroud`, `cr: "702.18"`).
  - `static_singular_cant_be_blocked_and_keywords` (`templates/abilities.yaml`): `"{target:static_singular} can't be blocked and has {kws:keyword_list}."` -> `modifications: [["rule", ["cant_be_blocked_by", "any"]], ["layer6_keywords", "$kws"]]` (using the loader's `{:expand_layer6_keywords, ref}` syntax matching `static_singular_keywords`).
  - Extend `Preme.Templates.Slots`: add `"shroud" => :shroud` to `@keyword_text_map` and `@player_keyword_map`, and update `slot_regex_fragment(:player_keyword, _subs)` (currently hardcoded `"(?:hexproof)"`) to derive from `@player_keyword_map` (`"(?:hexproof|shroud)"`) so existing `static_player_keyword` matches `"You have shroud."`.
- **Where it plugs in:**
  - `Preme.IR.Op` / `Preme.IR.Validator` / `Preme.Templates.Loader` / `Preme.Templates.SubjectGrammar`: allow `:shroud` in `keyword_atom()` and `{:player, {:grant_keyword, :shroud}}`.
  - `Preme.Targeting.can_be_targeted?/4`:
    - **Battlefield permanent (`{:object, oid}`):** check `MapSet.member?(target_chars.keywords, :shroud)` **before** the `target_chars.controller_id == src_ctrl -> true` bypass (right beside `blocked_by_protection?`), returning `false` for **every** spell or ability (including controller's spells, activated abilities, Equip, cast Auras, and targeted triggers). Non-battlefield zones (`:graveyard`, `:stack`, `:exile`, `:hand`) already return `true` (CR 113.6). Non-spell Aura attachment (CR 303.4f) and CR 704.5m SBA checks call `matches_filter?/5`, which bypasses `can_be_targeted?/4`, so uncast Auras attach legally and already-attached Auras/Equipment remain attached.
    - **Player (`{:player, pid}`):** check `RuleEffects.player_has_keyword?(rules, pid, :shroud)` **before** `src_ctrl == pid -> true`, blocking both opponents and the shrouded player themselves while leaving non-targeting `"each player"` / `"each opponent"` effects unaffected.
  - Redundancy (CR 702.18b) and Layer 6 ability loss/grants flow automatically through `MapSet` `keywords` and `RuleEffects.player_keywords`.
- **CR rules:** CR 702.18a–b, CR 113.6, CR 115.1, CR 115.1b, CR 303.4f, CR 608.2b, CR 702.6a.

---

### 28.2 Block 2 — Horsemanship (`kw:horsemanship`, CR 702.31a–c, 509.1b)

- **State / Actions / Events / Replacements:** None added. `:horsemanship` is a static evasion keyword atom in `Characteristics.keywords`.
- **Templates (2 — `shroud-and-evasion-1`):**
  - `keyword:horsemanship` (`templates/keywords.yaml`, atom `:horsemanship`, `cr: "702.31"`).
  - `static_singular_cant_be_blocked_by_keyword` (`templates/abilities.yaml`): `"{target:static_singular} can't be blocked by creatures with {kw:keyword}."` -> `modifications: [{:rule, {:cant_be_blocked_by, {:keyword, "$kw"}}}]` (reusing `RuleEffects.cant_be_blocked_by` and `RuleEffects.can_block_attacker?/5`).
- **Where it plugs in:**
  - `Preme.IR.Op` / `Preme.IR.Validator` / `Preme.Templates.Slots` / `Preme.Templates.Loader` / `Preme.Templates.SubjectGrammar`: add `:horsemanship`.
  - `Preme.Combat.validate_blocker_evasion/5`: when `:horsemanship in attacker_chars.keywords`, reject the blocker with `{:error, {:cannot_block_horsemanship, bid, aid}}` unless `:horsemanship in blocker_chars.keywords`. One-way only (CR 702.31b): a creature with `:horsemanship` can freely block an attacker without `:horsemanship`; `:reach` and `:flying` do not satisfy `:horsemanship`; independent stacking with `:flying` / `cant_be_blocked_by` holds automatically because `validate_blocker_evasion/5` runs all evasion checks conjunctively, and `can_legally_block_pair?/5` delegates to it for CR 509.1c must-be-blocked requirements. Multiple instances are redundant via `MapSet` (CR 702.31c).
- **CR rules:** CR 702.31a–c, CR 509.1b.

---

### 28.3 Block 3 — Flanking (`kw:flanking`, CR 702.25a–b, 509.2, 509.3d, 509.1h, 704.5f)

- **State / Actions / Events / Replacements:** None added. `:flanking` is a triggered keyword atom synthesized in `Preme.Characteristics`.
- **Templates (1 — `shroud-and-evasion-1`):**
  - `keyword:flanking` (`templates/keywords.yaml`, atom `:flanking`, `cr: "702.25"`).
- **Where it plugs in:**
  - `Preme.IR.Op` / `Preme.IR.Validator` / `Preme.Templates.Slots` / `Preme.Templates.Loader` / `Preme.Templates.SubjectGrammar`: add `:flanking`.
  - `Preme.Characteristics.synthesize_single_keyword_trigger/5`: add clause for `:flanking` synthesizing a `:triggered` ability on `source_zones: [:battlefield]` with:
    - `event: :becomes_blocked_by`
    - `filter: :self`
    - `other_filter: {:not, {:keyword, :flanking}}` (checked **only at trigger time** against the blocker's characteristics — NOT an intervening-`if` `condition`, so granting `:flanking` to the blocker in response does not stop the trigger from resolving)
    - `effect: {:register_effect, :continuous, %{duration: :until_end_of_turn, target: :triggering_object, modifications: [{:layer7c, {:modify_pt, {-1, -1}}}]}}` (non-targeting, so hexproof/shroud blockers still shrink, and resolves via CR 113.7a even if the flanking attacker leaves combat)
    - preserving `from_object_id`, `from_entity_id`, and `from_line` via `stamp_keyword_provenance/3` so multiple granted instances (e.g., *Cavalry Master* `line: 2`, *Jabari's Banner* `line: 1`) trigger separately (CR 702.25b) with accurate `{ trigger: <attacker>, from: <grantor>, line: <n> }` stack provenance.
  - Reuses Batch Q's `%Events.DeclareBlockers{}` -> `:becomes_blocked_by` per-`{attacker, blocker}` pair subject extraction in `Preme.Triggers` (CR 509.3d): triggers once per non-flanking blocker, never when blocking or unblocked, and never retroactively when gaining flanking after blockers are declared.
- **CR rules:** CR 702.25a–b, CR 509.1h, CR 509.2, CR 509.3d, CR 704.5f, CR 113.7a.

---

### 28.4 Block 4 — Bloodthirst (`kw:bloodthirst`, CR 702.54a–c, 614.1c, 400.7a, 120.3a)

- **State / Actions / Events / Replacements:**
  - `Preme.TurnHistory`: add `damage_dealt_to_players: %{optional(Player.id()) => non_neg_integer()}` (default `%{}`), reset on `TurnStarted`.
  - In `TurnHistory.record_event/2`: match `%Events.DealDamage{target: {:player, pid}, amount: amt}` with `amt > 0` (both `combat?: true` and `combat?: false`, incrementing `damage_dealt_to_players[pid]` by `amt` — and retaining `combat_damage_to_players` when `combat?: true`). Never update from `%Events.LifeChange{}` (so life loss, paying life, and completely prevented damage under CR 615.6 never enable bloodthirst, while damage dealt to an opponent that doesn't reduce life still counts per CR 702.54a). Add `TurnHistory.damage_dealt_to_player/2` and `TurnHistory.damage_dealt_to_opponents(history, state, controller_id)` (summing across all opponent player IDs in `state.turn_order`, D17).
  - Parameterized keyword entries `{:bloodthirst, pos_integer()}` and `:bloodthirst_x`.
- **Templates (3 — `combat-and-spell-keywords-1`):**
  - `keyword:bloodthirst` (Stage 1 parameterized keyword `"bloodthirst {n:pos_number}"` in `Preme.Templates.Matcher`, listed in `Matcher.parameterized_keyword_ids/0`).
  - `keyword:bloodthirst_x` (Stage 1 parameterized keyword `"bloodthirst X"` in `Preme.Templates.Matcher`, listed in `Matcher.parameterized_keyword_ids/0`).
  - `trigger_cast_subtype_gains_bloodthirst` (`templates/abilities.yaml`): `"Whenever you cast a {st:creature_type} creature spell, it gains bloodthirst {n:pos_number}."` -> `:triggered` (`event: :cast_spell`, `filter: {:predicate, {:and, [:spell, {:controller, :you}, {:type, :creature}, {:subtype, "$st"}]}}`, `effect: {:register_effect, :continuous, %{duration: :permanent, target: :triggering_object, modifications: [{:layer6, {:grant_keyword, {:bloodthirst, "$n"}}}]}}`).
- **Where it plugs in:**
  - **CR 400.7a stack-to-battlefield persistence (`Preme.Layers`, `Preme.EventPipeline`):** PREME already implements CR 400.7a `object_id` migration on `:stack -> :battlefield` in **both** `Layers.migrate_stack_effects_for_prospective/4` (for prospective ETB characteristic evaluation) and `EventPipeline.maybe_migrate_spell_effects/5` (for the entered permanent). Thus granting `{:bloodthirst, 3}` via a `:permanent` `%ContinuousEffect{}` locked to `triggering_object` on `:stack` automatically persists both during ETB replacement evaluation AND onto the permanent on `:battlefield` (so `has: [bloodthirst]` holds on both stack and battlefield, and drops cleanly if the spell is countered or bounces).
  - **Multi-instance ETB replacement (`Preme.Replacements` — CR 702.54a–c, 614.1c):**
    - IMPORTANT: `Characteristics.keywords` is a `MapSet`, which deduplicates identical `{:bloodthirst, 3}` entries! To preserve multiple identical bloodthirst instances (e.g., two *Bloodlord of Vaasgoth* triggers granting `{:bloodthirst, 3}` + `{:bloodthirst, 3}`, or printed `bloodthirst 3` + granted `bloodthirst 3`, CR 702.54c), collect bloodthirst instances as a **list with multiplicity** from `chars.abilities` (each `%{kind: :keyword}` entry plus each Layer 6 granted `{:bloodthirst, n}` / `:bloodthirst_x`, or by synthesizing a `%{kind: :replacement, event: :enters_battlefield, applies_to: :self, replace_with: {:bloodthirst, n | :x}}` ability per keyword instance inside `Characteristics.synthesize_single_keyword_trigger/5`!).
    - Synthesizing one `%{kind: :replacement, event: :enters_battlefield, applies_to: :self, replace_with: {:bloodthirst, n | :x}}` per keyword instance in `Characteristics` (mirroring `:bushido` / `:soulshift` / `:flanking`) cleanly preserves multiplicity (each instance gets its own candidate key `{:self_etb, oid, ab.id}`), is automatically stripped by Layer 6 `:lose_all_abilities`, and applies identically whether the creature was cast or put onto the battlefield (e.g., *Zombify*)!
    - Gate `{:bloodthirst, _}` applicability inside `Replacements.matching_entering_ability?/4` on `TurnHistory.damage_dealt_to_opponents(state.turn_history, state, ev.controller_id) > 0` so an inapplicable bloodthirst replacement never enters `:choose_replacement` when competing with another ETB replacement.
    - In `Replacements.modify/4` for `{:bloodthirst, n}`: add `n` `"+1/+1"` counters to `ev.enters_with_counters`; for `{:bloodthirst, :x}`: add `TurnHistory.damage_dealt_to_opponents(state.turn_history, state, ev.controller_id)` `"+1/+1"` counters (interacting naturally with counter doublers like *Doubling Season* via CR 616.1).
    - Update `Replacements.commuting_self_etb?/2` (removing the `at_most_one_counter_entry?/1` restriction for purely additive self-ETB counter mods) so `{:enters_with_counters, _, _}`, `{:enters_tapped_and_with_counters, _, _}`, and `{:bloodthirst, _}` commute with each other and with `:enters_tapped`/`:choose` whenever `not has_global_etb_or_counter_replacement?(sctx)` — preventing spurious `:choose_replacement` prompts on multiple bloodthirst instances while still prompting whenever a global ETB/counter replacement like *Doubling Season* is active.
  - Update `Characteristics.keyword_in_set?/2` (`:bloodthirst` matches `{:bloodthirst, _}` and `:bloodthirst_x`), `Oracle.Expectations.keyword_to_string/1`, `Projection.Descriptions`, and `Oracle.PlainDataCheck`.
- **CR rules:** CR 702.54a–c, CR 614.1c, CR 400.7a, CR 120.3a, CR 615.6–7.

---

### 28.5 Block 5 — Hybrid Mana (`mana:hybrid`, CR 107.4e, 202.2, 202.2d, 202.3f, 601.2b, 601.2f, 602.2b)

- **State / Actions / Events / Replacements:** No new state fields, actions, events, or replacements. Extends `Preme.ManaCost` key space with monocolored 2-brid symbols `{:hybrid_2, mana_color()}` (`{2/W}`, `{2/U}`, `{2/B}`, `{2/R}`, `{2/G}`) alongside existing `{:hybrid, a, b}`.
- **Templates & Slots (0 new YAML template IDs; pure runtime & slot widening):**
  - Extend `Preme.Templates.Slots`:
    - `@known_literal_brace_re`: accept `2\/[WUBRG]`.
    - `@canonical_mana_cost_re` and `@canonical_mana_cost_x_re` (plus `:mana_cost`, `:cost_list`, `:ward_cost_list`, `:additional_cost`, `:cycling_mana_cost`): accept all 15 CR 107.4e hybrid symbols (`{W/U}..{G/U}` and `{2/W}..{2/G}`) in canonical mana-cost positions via `ManaCost.parse/1` (while keeping `:mana_symbols` for mana production strictly concrete `{W|U|B|R|G|C}`).
  - Extend `Preme.Templates.Matcher`: update `parse_may_pay_mana_header/2` and `parse_ward_mana_keyword/1` regexes to accept hybrid symbols (`{W/U}..{G/U}`, `{2/W}..{2/G}`).
- **Where it plugs in (every module touching `{:hybrid, a, b}`):**
  - `Preme.ManaCost`:
    - `cost_key`: add `{:hybrid_2, mana_color()}`.
    - `parse_hybrid_symbol/1`: parse `"2/W".."2/G"` into `{:ok, {:hybrid_2, color}}` (this automatically unblocks `Preme.CardLoader.parse_mana_cost/2` for all 9 already-matched 2-brid cards).
    - `canonicalize_key/1`: accept `{:hybrid_2, c}` when `c in @mana_colors`.
    - `colors/1` (`symbol_card_colors/1`): `{:hybrid_2, c} -> [Map.fetch!(@mana_to_card_color, c)]` (CR 202.2d: `{2/R}` is red only, even if paid with `{6}`).
    - **`mana_value/2` (CR 202.3f — Planner Trap #4):** add explicit clause `{{:hybrid_2, _c}, v}, acc when is_integer(v) and v > 0 -> acc + 2 * v` BEFORE `{_k, v}, acc -> acc + v` (so `{2/R}{2/R}{2/R}` has `mana_value: 6` and `{2/W}{2/U}{2/B}{2/R}{2/G}` has `mana_value: 10` in every zone including `:stack`!).
    - `has_hybrid?/1`: return `true` for `{:hybrid_2, _}` as well as `{:hybrid, _, _}`.
    - `expand_hybrid_costs/1`: split both `{:hybrid, _, _}` and `{:hybrid_2, _}`; for `{{:hybrid_2, c}, count}`, expand `k <- 0..count` adding `c: count - k` and `:generic: 2 * k`.
    - `format/1`: format `{:hybrid_2, c}` in WUBRG order (`"2/W".."2/G"`) before two-color hybrids per CR 107.4.
  - `Preme.CostModifiers` & `Preme.Stack`:
    - `Preme.Stack` already runs `:choose_hybrid` in CR 601.2b **before** `CostModifiers.compute_total_cost/4` (CR 601.2f) and `apply_cycling_cost_reductions_to_cost/4`. Keep `:choose_hybrid` on spells, activated abilities, and mana abilities (CR 601.2b / 602.2b) so `{2/C}` chosen as `{2}` becomes `%{generic: 2}` before Stage 3 of `CostModifiers` (allowing generic cost reductions such as *Mocking Sprite* on *Flame Javelin* to reduce `{2}{R}{R}` to `{1}{R}{R}` and `{6}` to `{5}` while leaving `{R}{R}{R}` unreduced).
    - For optional resolution payments (`:may_pay_cost`, ward, cumulative upkeep), do **not** run a pre-prompt `:choose_hybrid` (which would force a hybrid choice even when declining `pay_cost: false` and is unsupported in `StepExecutor.resolve_prompts/6`); instead keep hybrid symbols directly on `:pay_optional_cost`'s `mana_cost` and extend `ManaPool.do_expand_payable_costs/1`, `PaymentPlanner` / `D1Solver`, and `StepExecutor.verify_optional_pool_rejection/6` to handle `{:hybrid_2, c}` directly on `:pay_optional_cost`.
  - `Preme.ManaPool`: update `do_expand_payable_costs/1` for `{:hybrid_2, c}` (and in `cost_to_generic/1` for `any_type? = true`, note each `{2/C}` can be satisfied by 1 mana of any type via the `c` branch, so expand before collapsing to generic rather than using `ManaCost.mana_value/1`).
  - `Preme.PaymentPlanner.D1Solver`: handle `{:hybrid_2, c}` cleanly (expanding 2-brid branches via `ManaCost.expand_hybrid_2_costs/1` before fixed-demand flow solving, since `{2/C}` has variable mana count 1 vs 2, comparing and ranking all branches by §23.3's full plan `policy_cost`).
  - `Preme.LegalActions`: update `spell_x_boundable?/4` so any cost with `{:hybrid_2, _}` does not short-circuit X-bounding when generic cost reductions are present.
  - `Preme.IR.Validator` & `Preme.Oracle.PlainDataCheck` & `Preme.Oracle.StepExecutor`: allow `{:hybrid_2, c}` in `valid_activated_mana_key?/2`, `validate_mana_cost_allow_x/1`, `validate_normalized_mana_cost/1`, `PlainDataCheck.valid_mana_cost_key?/1` / `allowed_tuple?/2`, and `StepExecutor.expand_hybrid_costs/1`.
- **CR rules:** CR 107.4e, CR 202.2, CR 202.2d, CR 202.3f, CR 601.2b, CR 601.2f, CR 602.2b, CR 118.7a.

---

### 28.6 Block 6 — Marker Counters of Any Kind (`open_marker_counter_kinds`, CR 122.1, 122.1a–j, 614.1c–d, 400.7)

- **State / Actions / Events / Replacements:**
  - `GameObject.counters` (`%{String.t() => pos_integer()}`) already stores arbitrary string counter kinds with zero atom minting.
  - Add replacement transform `{:enters_tapped_and_with_counters, String.t(), value_expr()}` to `Preme.IR.Op.replacement_transform()`, `Preme.IR.Validator`, `Preme.Templates.Loader`, and `Preme.Replacements`.
- **Templates & Slots (1 — `upkeep-and-graveyard-keywords-1` + `:counter_kind` slot widening):**
  - `self_enters_tapped_with_counters_plural` (`templates/abilities.yaml`): `"{SELF} enters tapped with {count:plural_number} {counter:counter_kind} counters on it."` -> `%{kind: :replacement, event: :enters_battlefield, applies_to: :self, replace_with: {:enters_tapped_and_with_counters, "$counter", "$count"}}`.
  - **Open marker counter validator (Planner Trap #1 — shared helper `Preme.Characteristics.valid_marker_counter_kind?/1` or `Preme.CounterKinds`):**
    - Accepts:
      1. Explicitly supported built-in permanent counters: `"+1/+1"`, `"-1/-1"`, `"stun"`, `"loyalty"`, and any `Characteristics.valid_nonstandard_pt_counter?/1` (`±X/±Y`).
      2. Any lowercase single-word or hyphenated marker counter matching `~r/\A[a-z][a-z-]*\z/` that is **NOT** in the closed `@excluded_counter_kinds` set:
         - **CR 122.1b keyword counters:** `"flying"`, `"first"`, `"double"`, `"strike"`, `"deathtouch"`, `"decayed"`, `"exalted"`, `"haste"`, `"hexproof"`, `"indestructible"`, `"lifelink"`, `"menace"`, `"reach"`, `"shadow"`, `"trample"`, `"vigilance"`, plus multi-word keyword counter forms (`"first strike"`, `"double strike"`).
         - **CR 122.1c, g–j special-rules permanent counters:** `"shield"`, `"defense"`, `"finality"`, `"rad"`, `"hone"`.
         - **Player-only counters:** `"energy"`, `"experience"`, `"ticket"`, `"acorn"`, `"blight"` (note: `"poison"` remains allowed in `Slots` `:counter_kind` so existing `player_gets_counters_plural` continues matching `"poison"`, while `IR.Validator` enforces `valid_permanent_counter_kind?/1` — excluding `"poison"` and `"energy"` — on permanent counter ops and `valid_player_counter_kind?/1` — allowing `"poison"` and `"energy"` — on `:modify_player_counters`).
         - **English stop words & determiners/quantifiers:** `"a"`, `"an"`, `"the"`, `"one"`, `"two"`, `"three"`, `"four"`, `"five"`, `"six"`, `"seven"`, `"eight"`, `"nine"`, `"ten"`, `"more"`, `"less"`, `"fewer"`, `"those"`, `"these"`, `"that"`, `"this"`, `"all"`, `"no"`, `"any"`, `"each"`, `"every"`, `"many"`, `"much"`, `"some"`, `"its"`, `"their"`, `"your"`, `"his"`, `"her"`, `"of"`, `"on"`, `"in"`, `"to"`, `"for"`, `"with"`, `"from"`, `"by"`, `"as"`, `"at"`, `"or"`, `"and"`, `"x"`, `"additional"`, `"extra"`, `"same"`, `"other"`, `"another"`, `"different"`, `"kind"`, `"kinds"`, `"type"`, `"types"`, `"counter"`, `"counters"`, `"number"`, `"total"`, `"half"`, `"double"`, `"twice"`.
    - **Article `"a"` / `"an"` matching:** audit every template and `Slots` regex using `:counter_kind` (`put_counter_singular`, `self_enters_with_counter_singular`, `parse_cost_element` `"Remove a/an ... counter from {SELF}"`, `subj_qual_with_counter`, `parse_sc_self_counters`, `parse_ac_self_counters`, `self_condition`) to confirm both `"a"` and `"an"` match vowel-initial marker kinds (`"an oil counter"`, `"an age counter"`, `"an ice counter"`, `"an egg counter"`, `"an hour counter"`, `"an aim counter"`).
    - Verify via `Preme.Templates.Checker` #5 and `mix preme.coverage` that **zero** cards with shield/finality/defense/rad/hone/keyword counters compile silently without their rules and **zero** Foundations ambiguity is introduced.
- **Where it plugs in:**
  - `Preme.Templates.Slots`: widen `:counter_kind` regex fragment and `parse_value(:counter_kind, ...)` (and cost/condition counter parsers) to use the shared marker-counter validator.
  - `Preme.IR.Validator`: update `valid_permanent_counter_kind?/1` to use the same validator (and allow `"energy"` + `"poison"` in `valid_player_counter_kind?/1` for `:modify_player_counters`).
  - `Preme.Replacements.modify/4`: handle `{:enters_tapped_and_with_counters, kind, count_expr}` by setting `enters_tapped?: true` AND adding `max(Eval.eval_int(...), 0)` counters of `kind` onto `ev.enters_with_counters` in one self-replacement step (so *Vivid Crag* enters both tapped and with 2 charge counters simultaneously, and *Doubling Season* doubles the entering charge counters to 4). Mark it commuting with other additive ETB counter/tapped mods in `commuting_self_etb_mod?/1`.
- **CR rules:** CR 122.1, CR 122.1a–j, CR 400.7, CR 614.1c–d, CR 616.1.

---

### 28.7 Block 7 — Cumulative Upkeep (`kw:cumulative_upkeep`, CR 702.24a–b, 118.3, 118.12, 122.1, 701.21a)

- **State / Actions / Events / Replacements:**
  - Uses `"age"` marker counters on `GameObject.counters` (from Block 6) via `%Events.AddCounter{kind: "age", amount: 1}` through `Preme.EventPipeline`.
  - Add IR op `{:cumulative_upkeep, :self, [Op.cost_element()]}` to `Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Templates.Loader`, and `Preme.Effects.VM`.
- **Templates (2 — `upkeep-and-graveyard-keywords-1`):**
  - `cumulative_upkeep_ability` (`templates/abilities.yaml`): `"Cumulative upkeep {cost:mana_cost}"` -> `%{kind: :triggered, cumulative_upkeep?: true, event: {:step_begins, :upkeep}, filter: :controller, source_zones: [:battlefield], effect: {:cumulative_upkeep, :self, [{:mana, "$cost"}]}}`.
  - `cumulative_upkeep_cost_ability` (`templates/abilities.yaml`): `"Cumulative upkeep—{costs:cost_list}."` -> same triggered shape with `effect: {:cumulative_upkeep, :self, "$costs"}`.
- **Where it plugs in:**
  - `Preme.Layers.ability_keywords/1`: report `:cumulative_upkeep` when `Map.get(ab, :cumulative_upkeep?, false) == true` (so `has: [cumulative upkeep]` checks work on printed and Layer 6 granted instances).
  - `Preme.Templates.Slots.valid_grantable_ability?/1`: already allows `:triggered` abilities with `:battlefield in source_zones(ab)`, so `static_equipped_has_ability` / `static_plural_have_ability` automatically support *Mana Chains* (`"Enchanted creature has 'Cumulative upkeep {1}.'"`) and *Breath of Dreams* with full `{ trigger: <perm>, from: <aura>, line: 2 }` provenance (CR 702.24b).
  - `Preme.Effects.VM` execution of `{:cumulative_upkeep, :self, unit_costs}` (CR 702.24a–b — Planner Trap #6):
    1. **On-battlefield departure check (CR 702.24a):** Look up `ctx.source_object_id` in `state.objects`. If absent or `obj.zone != :battlefield`, **do nothing** (add no age counter, ask no payment, do not sacrifice).
    2. **Add 1 `"age"` counter first:** Emit `%Events.AddCounter{object_id: src_oid, kind: "age", amount: 1, by_player_id: ctrl, from_effect?: true}` via `EventPipeline.apply_all_and_continue/4` (so counter doublers apply and any LTB trigger like *Phyrexian Etchings* sees the added age counter even if the player declines to pay!).
    3. **Count total `"age"` counters `k`:** Re-read `k = Map.get(state.objects[src_oid].counters, "age", 0)` after Step 2 (counting pre-existing age counters and age counters added by any earlier cumulative upkeep instance per CR 702.24b). If `k <= 0` (e.g., prevented from getting counters), the scaled cost is 0 and nothing is sacrificed.
    4. **Scale `unit_costs` by `k` (no partial payments, CR 702.24a):**
       - `{:mana, mc}` -> `{:mana, ManaCost.scale(mc, k)}` (multiply every mana count by `k`, keeping hybrid symbols directly on `:pay_optional_cost`'s `mana_cost` without a pre-prompt `:choose_hybrid`).
       - `{:pay_life, n}` -> `{:pay_life, n * k}`.
       - `{:sacrifice, pred, n}` -> `{:sacrifice, pred, n * k}` (requires `n * k` **distinct** matching permanents; cannot sacrifice the same creature twice).
       - `{:discard, pred, n}` -> `{:discard, pred, n * k}` (requires `n * k` distinct matching cards).
       - `{:add_counters, :self, kind, n}` -> `{:add_counters, :self, kind, n * k}` (putting `n * k` counters on `:self`, e.g., *Aboroth*'s `-1/-1` counters).
    5. **Delegate to `:may_pay_cost`:** Run `{:may_pay_cost, :controller, scaled_costs, %{if_paid: nil, if_not_paid: {:sacrifice, :self}}}`:
       - Extend `VM`'s `:may_pay_cost` branch handler to support `{:add_counters, :self, kind, n}` (via `:pay_optional_cost` `pay_cost: true | false`, paying by emitting `%Events.AddCounter{object_id: src_oid, kind: kind, amount: n, from_effect?: false}`).
       - For `{:sacrifice, pred, m}` / `{:discard, pred, m}`: if fewer than `m` legal candidates exist, auto-decline without prompting and sacrifice `:self`; otherwise prompt `:sacrifice_objects` / `:discard` (`optional?: true, count: m`) accepting `m` distinct objects to pay or `[]` to decline (rejecting duplicates or partial counts `1..(m-1)`!).
       - For `{:mana, _}` / `{:pay_life, _}` / `{:add_counters, ...}`: always emit `:pay_optional_cost` with accurate `non_mana_payable?` (never auto-declining mana costs inside `VM` before mana abilities can be activated per CR 608.2g, and never emitting `%Events.OptionalActionDeclined{}`; rejecting paid answers when unpayable, while `StepExecutor.answer_pay_optional_cost_default/7` auto-declines when unpayable and still honors explicit `pay_cost: false` / `illegal: { pay_cost: true }`). Declining sacrifices `:self` through indestructible (CR 701.17a).
  - Control changes naturally shift upkeep triggering and age-counter counting to the new controller (`filter: :controller`, sacrificing to owner's graveyard).
- **CR rules:** CR 702.24a–b, CR 118.3, CR 118.12, CR 122.1, CR 701.17a, CR 701.21a.

---

### 28.8 Block 8 — Energy (`subsystem_energy`, CR 107.14, 122.1, 118.3, 118.12, 602.2, 603.12, 605.1a, 605.3b)

- **State / Actions / Events / Replacements:**
  - Reuses `Preme.Player.counters` keyed by `"energy"` (`%{optional(String.t()) => pos_integer()}`), `%Events.AddPlayerCounter{player_id, kind: "energy", amount}`, `%Events.RemovePlayerCounter{player_id, kind: "energy", amount}`, and `{:modify_player_counters, :add | :remove, subject, "energy", value_expr}` (energy counters persist across steps/phases/turns and never empty like mana pools).
  - Add cost element `{:pay_energy, pos_integer()}` to `Preme.IR.Op.cost_element()`.
  - Add trigger event `:player_counters_added` (with optional `counter_kind: String.t()` and `during: :your_turn | :opponents_turn` or `condition: :during_your_turn`) to `Preme.IR.Op.base_trigger_event()`.
- **Templates & Slots (8 — `energy-1` + `:energy_amount` slot + `:cost_list` & `parse_may_cost_header` extensions):**
  - New slot `:energy_amount` in `Preme.Templates.Slots`: matches one or more consecutive `{E}` symbols (`"{E}"` -> `1`, `"{E}{E}"` -> `2`, ..., `"{E}{E}{E}{E}{E}"` -> `5`) OR `{n:pos_number} {E}` (`"six {E}"` -> `6`, `"eight {E}"` -> `8`), returning `pos_integer()`. Also add `E` to `@known_literal_brace_re`.
  - Extend `:cost_list` (`parse_cost_element/1` + `check_unique_costs/1`) with `"Pay {amount:energy_amount}"` -> `{:pay_energy, amount}` (rejecting duplicate `:pay_energy` in one cost list).
  - Extend `Preme.Templates.Matcher.parse_may_cost_header/2` to accept `"You may pay {amount:energy_amount}. If you do, <sentence>."` -> `{:may_pay_cost, :controller, [{:pay_energy, amount}], %{if_paid: body, if_not_paid: nil}}`.
  - 8 templates:
    1. `get_energy` (`clauses.yaml`): `"{who:player_plural_subject} get {amount:energy_amount}."` -> `{:modify_player_counters, :add, "$who", "energy", "$amount"}`.
    2. `and_controller_get_energy` (`clauses.yaml`, `continuation_mode: :and_controller_only`): `"Get {amount:energy_amount}."` -> `{:modify_player_counters, :add, :controller, "energy", "$amount"}`.
    3. `get_that_many_energy` (`clauses.yaml`): `"{who:player_plural_subject} get that many {E}."` -> `{:modify_player_counters, :add, "$who", "energy", :triggering_event_amount}` (resolving `DealDamage.amount` on damage triggers or `LifeChange.delta` on life-gain triggers, reusing existing `:triggering_damage_amount` / `:triggering_life_amount` or unified `:triggering_event_amount` in `IR.Eval`).
    4. `may_pay_energy_when_you_do` (`clauses.yaml`): `"You may pay {amount:energy_amount}. When you do, {body:reflexive_body}"` -> `{:may_pay_cost, :controller, [{:pay_energy, "$amount"}], {:reflexive_trigger, "$body"}}`.
    5. `sacrifice_self_unless_pay_energy` (`clauses.yaml`): `"Sacrifice {SELF} unless you pay {amount:energy_amount}."` -> `{:may_pay_cost, :controller, [{:pay_energy, "$amount"}], %{if_paid: nil, if_not_paid: {:sacrifice, :self}}}`.
    6. `trigger_you_get_energy` (`prefixes.yaml`): `"Whenever you get one or more {E}, "` -> `event: :player_counters_added, counter_kind: "energy", filter: :controller`.
    7. `trigger_you_get_energy_during` (`prefixes.yaml`): `"Whenever you get one or more {E} {turn:turn_timing}, "` -> `event: :player_counters_added, counter_kind: "energy", filter: :controller, trigger_condition: "$turn"`.
    8. `unearth_cost_ability` (`abilities.yaml`): `"Unearth—{costs:cost_list}."` -> same compiled shape as `unearth_ability` (`kind: :activated, unearth?: true, source_zones: [:graveyard], timing: :sorcery, cost: "$costs", effect: {:unearth_return, :self}`).
- **Where it plugs in:**
  - **Activated & Mana Ability Costs (`Preme.Stack`, `Preme.Characteristics`, `Preme.LegalActions`, `Preme.CostSolver` — Planner Trap #9):**
    - `Characteristics.mana_ability?/1`: `{:pay_energy, n}` does NOT move library cards and does NOT require a target, so `<tap and spend energy for colored mana>` (*Aether Hub*, *Servant of the Conduit*, *Solar Transformer*) is structurally recognized as a CR 605.1a mana ability!
    - `Stack.check_non_mana_cost_element/2` (both upfront and at CR 601.2h / CR 605.3b payment time, in `activate_ability`, `activate_mana_ability`, and `cast_spell` if present): check `Map.get(player.counters, "energy", 0) >= n` (returning `{:error, :insufficient_energy}` if short).
    - Payment emits `%Events.RemovePlayerCounter{player_id: player_id, kind: "energy", amount: n}` through `EventPipeline` BEFORE priority passes (not refunded if the ability is countered or the source leaves).
    - `PaymentPlanner.Prober`: include `player.counters` in `Prober.global_signature/2` and mark abilities that emit `%Events.RemovePlayerCounter{}` as `sensitive?` in `Prober.finalize_probe_results/6` (alongside `life_sens?`) so spending `{E}` on one mana ability invalidates cached probe outcomes for other energy-paying mana abilities sharing the player's energy pool.
  - **Resolution Optional / Reflexive / Unless Energy Payments (`Preme.Effects.VM`):**
    - Extend `extract_optional_costs/1` and `:pay_optional_cost` handling in `VM` to extract `energy_cost` from `{:pay_energy, n}` alongside `mana_cost` and `life_cost` (for both `{:reflexive_trigger, body}` and `%{if_paid, if_not_paid}` forms).
    - Follow the existing `:pay_life` pattern: always emit `:pay_optional_cost` with `non_mana_payable?` incorporating `player_energy >= energy_cost` (never emitting `%Events.OptionalActionDeclined{}` from `:may_pay_cost`), and reject paid answers with `{:error, :insufficient_energy}` if short. `StepExecutor.answer_pay_optional_cost_default/7` automatically answers `false` when `not optional_cost_payable?` while still honoring explicit `pay_cost: false` and `illegal: { pay_cost: true }`. Note for `sacrifice_self_unless_pay_energy` (*Lathnu Hellion*): if the player has enough energy, offer the `:pay_optional_cost` choice even if `{SELF}` already left the battlefield (CR 118.12a: paying is still legal; declining simply attempts to sacrifice an absent permanent).
    - For `may_pay_energy_when_you_do` (CR 603.12): on `pay_cost: true`, emit `%Events.RemovePlayerCounter{kind: "energy", amount: n}` and immediately queue the reflexive trigger (inheriting the originating ability's `line`), which chooses targets only when put onto `:stack` and can be responded to independently.
  - **Energy-Gain Triggers (`Preme.Triggers`):**
    - Add `%Events.AddPlayerCounter{kind: kind, amount: amt}` (`amt > 0`) to `post_triggerable_event?/1`, emitting `{:player_counters_added, kind}` / `{{:player, pid}, ev}` ONCE per `%Events.AddPlayerCounter{}` event (so gaining `{E}{E}{E}` in one event triggers *Fabrication Module* / *Brotherhood Scribe* **once**, not three times; gaining poison counters or removing energy does not match `counter_kind: "energy"`).
- **CR rules:** CR 107.14, CR 122.1, CR 118.3, CR 118.12, CR 602.2, CR 603.12, CR 605.1a, CR 605.3b.

---

### 28.9 Block 9 — Rebound (`kw:rebound`, CR 702.88a–c, 608.2b, 608.2g, 608.2n, 118.9a, 107.3b, 603.7a)

- **State / Actions / Events / Replacements:**
  - `stack_data` already records `cast_from_zone` / `origin_zone` (verify `origin_zone` is stamped on `stack_data` for all cast spells in `Preme.Stack`, including hand, exile, graveyard/flashback, and library).
  - Add `%Events.MoveZone{}` field `rebound_controller_id: Player.id() | nil` (default `nil`) OR register the upkeep `%Preme.DelayedTrigger{}` inside `EventPipeline.execute(%Events.MoveZone{})` when `ev.rebound_controller_id != nil` and the final destination is `:exile` (so the delayed trigger tracks the exact `new_object_id` created in `:exile`!).
  - Reuses `:rebound` keyword atom, `Preme.Replacements` `:zone_move` self-replacement pipeline, `Preme.DelayedTrigger`, and `:cast_from_objects` / `:choose_cast_from_exile` VM continuation.
- **Templates (2 — `combat-and-spell-keywords-1`):**
  - `keyword:rebound` (`templates/keywords.yaml`, atom `:rebound`, `cr: "702.88"`).
  - `static_spells_you_control_have_rebound` (`templates/abilities.yaml`): `"{spells:spell_cost_filter} you control have rebound."` -> `:static` (`filter: {:and, [:spell, {:controller, :you}, "$spells"]}`, `modifications: [{:layer6, {:grant_keyword, :rebound}}]`).
- **Where it plugs in:**
  - `Preme.Layers`: evaluate `static_spells_you_control_have_rebound` on `:stack` spells controlled by the static's controller (reusing Batch Q's stack-spell keyword grant path; note unlike cascade/storm, CR 702.88a checks rebound on `:stack` for any instant/sorcery spell you control, while copies still never rebound because `obj.kind != :card`).
  - **Rebound self-replacement (`Preme.Replacements.own_candidates/3` & `Preme.EventPipeline` — Planner Trap #7, CR 702.88a/c):**
    - Add `rebound_zone_move_candidates/4` right beside `flashback_zone_move_candidates/4`: matches a `:zone_move` (`%Events.MoveZone{from: :stack, to: {:graveyard, _}}`) **iff**:
      1. `ev.reason == :resolve_spell` (NEVER `:countered`, NEVER `:fizzled` under CR 608.2b!),
      2. `obj.kind == :card` (NEVER `:copy` under CR 707.10!),
      3. `Map.get(obj.stack_data, :origin_zone) == {:hand, chars.controller_id}` (cast from its controller's hand — holds for Omniscience `without_paying` and Blasphemous Edict `alternative` from hand, false for flashback/exile/library casts, and false when recast from exile on upkeep so no infinite loop!),
      4. `MapSet.member?(chars.keywords, :rebound)` (deduplicated by `MapSet`, so multiple rebound instances are redundant per CR 702.88c — one candidate with `key: {:rule, :rebound}`, `source_object_id: obj.object_id`, `source_entity_id: obj.entity_id`).
    - **Competing replacements (CR 616.1):** Because rebound is a standard `:zone_move` replacement candidate on the `:stack -> :graveyard` move, if *Dryad Militant* also competes to exile the resolving spell, the affected spell's controller chooses `replacement_order` between `[spell, militant]` (picking rebound creates the delayed trigger; picking *Dryad Militant* exiles it without creating the rebound delayed trigger!).
    - Applying rebound sets `to: :exile, rebound_controller_id: chars.controller_id` on the `%Events.MoveZone{}`.
    - In `EventPipeline.execute(%Events.MoveZone{to: :exile, rebound_controller_id: ctrl_pid})`: after moving the card into `:exile` with `new_oid`, immediately create and append `%Preme.DelayedTrigger{controller_id: ctrl_pid, source_object_id: old_oid, source_entity_id: old_obj.entity_id, source_name: old_chars.name, line: nil, event: {:step_begins, :upkeep}, filter: :controller, once?: true, expires: :never, tracked_object_ids: [new_oid], effect: {:cast_from_objects, :controller, {:tracked, 0}, %{without_paying?: true, ignore_timing?: true, forbid_alternative_costs?: true, single_optional?: true}}}` (CR 603.7a, 702.88a–b).
  - **Upkeep delayed trigger resolution (`Preme.Effects.VM` & `Preme.Stack`):**
    - Fires once on `ctrl_pid`'s next upkeep (never opponent's upkeep). Because `line: nil`, stack item is `{ trigger: <card> }`.
    - Executing `{:cast_from_objects, :controller, {:tracked, 0}, opts}`: if `new_oid` is still live in `:exile`, prompt `:choose_cast_from_exile` with `[new_oid]` (`without_paying?: true, ignore_timing?: true, forbid_alternative_costs?: true`) so:
      - `casts: [{ card: ..., targets: [...] }]` casts the card from exile (including sorceries during upkeep per CR 608.2g), forcing `X = 0` (CR 107.3b), forbidding other alternative costs (CR 702.88b / 118.9a), allowing optional additional costs like kicker (paying mana for kicker), and recording `origin_zone: :exile` so it resolves to the graveyard normally;
      - `casts: []` declines and leaves the card permanently in exile (one-shot delayed trigger consumed, CR 603.7b).
- **CR rules:** CR 702.88a–c, CR 608.2b, CR 608.2g, CR 608.2n, CR 616.1, CR 118.9a, CR 107.3b, CR 603.7a–b, CR 707.10.

---

### 28.10 Block 10 — Encore (`kw:encore`, CR 702.141a, 508.1d, 602.2, 603.7a, 704.5d, 707.2)

- **State / Actions / Events / Replacements:**
  - `Preme.RuleEffects`: add `must_attack_player: %{optional(GameObject.object_id()) => MapSet.t(Player.id())}` (default `%{}`) and `must_attack_players(rules, oid)` helper.
  - Add IR op `{:encore_create_tokens}` and subject expression `{:tracked, :all}` (resolving all live `object_id`s in `ctx.tracked_object_ids`) to `Preme.IR.Op`, `Preme.IR.Validator`, `Preme.IR.Eval`, `Preme.Templates.Loader`, and `Preme.Effects.VM`.
- **Templates & Slots (2 — `upkeep-and-graveyard-keywords-1` + `:gy_encore_filter` slot):**
  - New slot `:gy_encore_filter` in `Preme.Templates.Slots`: `"artifact creature" => {:and, [{:type, :artifact}, {:type, :creature}]}`, `"creature" => {:type, :creature}`.
  - `encore_ability` (`templates/abilities.yaml`): `"Encore {cost:mana_cost}"` -> `%{kind: :activated, encore?: true, source_zones: [:graveyard], timing: :sorcery, cost: [{:mana, "$cost"}, {:exile_from_graveyard, :self}], effect: {:encore_create_tokens}}`.
  - `static_gy_cards_have_encore_mana_cost` (`templates/abilities.yaml`): `[grant encore in graveyard {filter:gy_encore_filter}]` -> `:static` (`filter: {:and, [:card, {:zone, :your_graveyard}, "$filter"]}`, `modifications: [{:layer6, {:grant_ability, %{kind: :activated, encore?: true, source_zones: [:graveyard], timing: :sorcery, cost: [:card_mana_cost, {:exile_from_graveyard, :self}], effect: {:encore_create_tokens}}}}]`).
- **Where it plugs in:**
  - `Preme.Characteristics.source_zones/2` & `Preme.Layers.ability_keywords/1`: add `encore?: true -> [:graveyard]` and report `:encore` in `ability_keywords/1` (so `has: [encore]` works on printed and *Wire Surgeons*-granted graveyard cards).
  - `Preme.Layers.apply_single_mod/5` / `grant_stamped_ability/4`: when a granted `:activated` ability has `:card_mana_cost` in `cost` (mirroring Flashback's `cost: :card_mana_cost`), read `acc.mana_cost`: substitute `{:mana, acc.mana_cost}` when `acc.mana_cost != nil`, or substitute `:unpayable` inside the cost list (`[:unpayable, {:exile_from_graveyard, :self}]`, rejected in `Stack.check_non_mana_cost_element/2` and `LegalActions`, preserving the `[Op.cost_element()]` list invariant for all `:activated` consumers!) when `acc.mana_cost == nil` (so *Wire Surgeons* grants encore equal to each artifact creature card's printed mana cost with `from_object_id` / `from_entity_id` / `from_line` provenance, and stops granting when *Wire Surgeons* leaves the battlefield).
  - `Preme.Effects.VM` execution of `{:encore_create_tokens}` (CR 702.141a):
    1. Build the copiable token `%CardDefinition{}` explicitly from `ctx.source_lki.base` (never `ctx.source_lki.characteristics`, so Layer 6 granted abilities like *Wire Surgeons*'s encore are NOT copied onto the token per CR 707.2, and counters/non-copy effects like *Eaten by Piranhas* are ignored), since the card was exiled to pay the activation cost before priority passed.
    2. Collect every non-lost opponent `opp_id` of `ctx.controller_id` in `GameState.apnap_order(state, include_lost?: false)` (D17 N-player; 1 opponent in 1v1). Emit one `%Events.CreateToken{controller_id: ctrl, token_def: copy_def, amount: 1}` per opponent **simultaneously in a single `EventPipeline.apply_all_and_continue/4` batch** (CR 702.141a, CR 603.6a, CR 608.2c, CR 616.1 — avoiding PIE findings #6/#7, tracking each event's index -> `opp_id` so all tokens created by that event, including *Doubling Season* extras, receive that opponent's attack requirement).
    3. For every created token `tok_oid` associated with `opp_id`, register:
       - `%Events.RegisterContinuousEffect{effect: %ContinuousEffect{duration: :permanent, affected_object_ids: MapSet.new([tok_oid]), modifications: [{:layer6, {:grant_keyword, :haste}}]}}` (permanent haste per CR 702.141a);
       - `%Events.RegisterContinuousEffect{effect: %ContinuousEffect{duration: :until_end_of_turn, affected_object_ids: MapSet.new([tok_oid]), modifications: [{:rule, {:must_attack_player, opp_id}}]}}`.
    4. If at least one token was created, emit one `%Events.CreateDelayedTrigger{}` for `{:step_begins, :end_step}` (`filter: :any`, `once?: true`, `line: nil`, `source_object_id: ctx.source_object_id`, `source_entity_id: ctx.source_entity_id`, `source_name: ctx.source_name`, `tracked_object_ids: all_created_tok_oids`, `effect: {:sacrifice, {:tracked, :all}}`).
    - Because encore tokens have NO exile replacement on leaving `:battlefield` (unlike unearth), sacrificing or destroying them moves them to the graveyard (firing `"When this creature dies"` triggers like *Impulsive Pilferer* / *Phyrexian Triniform*) before SBA 704.5d ceases them. Because `{:sacrifice, {:tracked, :all}}` checks `controller_id == ctx.controller_id` (CR 701.17a), a stolen encore token cannot be sacrificed by the encore activator, and `once?: true` consumes the delayed trigger on that end step.
  - `Preme.Combat.validate_must_attack_requirements/4` (CR 508.1d):
    - For each legal attacker `aid` in `candidates` (already excluding tapped, summoning-sick, defender, and `cant_attack`), check `req_pids = RuleEffects.must_attack_players(rules, aid)`:
      - Filter `req_pids` to players `pid` where `{:player, pid} in valid_targets` (and not prevented by any attack-player restriction/cost).
      - If non-empty, require `answer[aid]` to be `{:player, pid}` for one of those `pid`s (rejecting `attack: []`, omitting `aid`, or attacking a planeswalker `{:object, pw_oid}` controlled by `pid`).
- **CR rules:** CR 702.141a, CR 508.1d, CR 602.2, CR 603.7a, CR 701.17a, CR 704.5d, CR 707.2.

---

### 28.11 Block 11 — Ninjutsu (`kw:ninjutsu`, CR 702.49a–c, 508.4, 508.4a–d, 509.1h, 602.2)

- **State / Actions / Events / Replacements:**
  - `Preme.CombatState`: add `unblocked_attackers: MapSet.t(GameObject.object_id())` (default `MapSet.new()`).
  - `Preme.RuleEffects`: add `ninjutsu_cost_reductions: %{optional(Player.id()) => [ManaCost.normalized()]}` (default `%{}`) and `apply_ninjutsu_cost_reductions/3` (mirroring `cycling_cost_reductions`, except generic-only / `reduces_colored?: false` for `{1}` less unless colored reduction is explicitly present).
  - `Preme.Events.MoveZone`: add optional `enters_attacking_target: CombatState.attack_target() | nil` (default `nil`) and `enters_attacking_defender: Player.id() | nil` (default `nil`).
  - Add cost elements `:reveal_self_from_hand` and `{:return_unblocked_attacker, pos_integer()}` and VM op `{:put_self_onto_bf_tapped_and_attacking}` to `Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Templates.Loader`, `Preme.Stack`, and `Preme.Effects.VM`.
- **Templates (2 — `combat-and-spell-keywords-1`):**
  - `ninjutsu_ability` (`templates/abilities.yaml`): `"Ninjutsu {cost:mana_cost}"` -> `%{kind: :activated, ninjutsu?: true, source_zones: [:hand], cost: [{:mana, "$cost"}, :reveal_self_from_hand, {:return_unblocked_attacker, 1}], effect: {:put_self_onto_bf_tapped_and_attacking}}`.
  - `static_ninjutsu_cost_reduction` (`templates/abilities.yaml`): `"Ninjutsu abilities you activate cost {cost:mana_cost} less to activate."` -> `:static` (`filter: {:player, :you}`, `modifications: [{:rule, {:ninjutsu_cost_reduction, "$cost"}}]`).
- **Where it plugs in:**
  - **Unblocked attacker tracking (`Preme.Combat`, `Preme.CombatState` — Planner Trap #2, CR 509.1h, 508.4d):**
    - `unblocked_attackers` starts **empty** during `:declare_attackers` (no attacker is unblocked before blockers are declared!).
    - At CR 509.1h — inside `Combat.prompt_next_defender(state, [], prior_events)` right when `blockers_declared?: true` is set — populate `combat.unblocked_attackers` with every live `aid` in `Map.keys(combat.attackers)` where `not MapSet.member?(combat.blocked_attackers, aid)`.
    - A blocked attacker whose blocker dies remains in `blocked_attackers` and is **never** added to `unblocked_attackers` (CR 509.1h).
    - `unblocked_attackers` persists through `:declare_blockers`, `:combat_damage` (both `:first_strike` and `:regular`), and `:end_of_combat`, and `CombatState.remove_combatant/2` deletes any removed attacker from `unblocked_attackers`.
  - **Source zone, keyword reporting & CR 702.49b continuous reveal (`Preme.Characteristics`, `Preme.Layers`, `Preme.Stack`, `Preme.Projection`):**
    - `Characteristics.source_zones(%{kind: :activated, ninjutsu?: true}, _opts) -> [:hand]`; `Layers.ability_keywords/1` reports `:ninjutsu` whenever `Map.get(ab, :ninjutsu?, false) == true` (in all zones!).
    - `Stack.put_ability_on_stack/5` already calls `maybe_reveal_hidden_activation_source/2`, emitting `%Events.CardsShown{entity_ids: [eid], viewers: state.turn_order, reason: :reveal, from_library?: false}` and stamping `stack_data.source_revealed?: true`. `Preme.Projection.revealed_by_stack_ability?/2` (`projection.ex:90`) already keeps any hand card `visible_to: state.turn_order` for the exact lifetime of its stack ability, reverting to `[owner]` when the ability leaves `:stack` (resolves or is Stifled)!
  - **Cost validation, payment & attack-target capture (`Preme.Stack`, `Preme.CostSolver`, `Preme.LegalActions`):**
    - Apply `RuleEffects.apply_ninjutsu_cost_reductions/3` to mana costs of `ninjutsu?: true` activations (after CR 601.2b hybrid choices, reducing generic mana only for `{1}` less via `CostModifiers.subtract_mana(acc, red, false)`).
    - `{:return_unblocked_attacker, 1}` is legal **iff** `state.combat != nil` and `state.combat.blockers_declared? == true` and there is at least one live `:battlefield` permanent `oid` in `state.combat.unblocked_attackers` whose effective characteristics from `Characteristics.all(state)` satisfy `chars.controller_id == player_id` AND `:creature in chars.types` (CR 702.49a, D16).
    - Interactive payment prompts `:pay_cost_objects` with `cost_kind: :return`, `candidates: unblocked_oids`, `count: 1` (answered by `choices.<p>.return`).
    - Before returning the chosen attacker `ret_oid`, capture its `attack_target = Map.get(state.combat.attackers, ret_oid)` and `attack_defender = Map.get(state.combat.attacker_defenders, ret_oid)` onto the stack ability's `stack_data` (`ninjutsu_attack_target`, `ninjutsu_attack_defender`), then move `ret_oid` to `{:hand, ret_obj.owner_id}` via `%Events.MoveZone{reason: :cost}` (CR 400.3: stolen attackers return to their **owner's** hand, and `EventPipeline` removes `ret_oid` from `state.combat` before priority passes).
  - **Resolution — entering tapped and attacking (`Preme.Effects.VM`, `Preme.EventPipeline` — CR 702.49c, 508.4, 508.4a–d):**
    - On `{:put_self_onto_bf_tapped_and_attacking}`: check that `ctx.source_object_id` is still live in `{:hand, ctx.controller_id}` (CR 400.7 — if discarded or moved before resolution, do nothing).
    - Validate `target = ctx.ninjutsu_attack_target` against CR 508.4a:
      - `{:player, pid}` is valid iff player `pid` exists and `not lost?`;
      - `{:object, pw_oid}` is valid iff `pw_oid` is live on `:battlefield`, `:planeswalker in pw_chars.types`, and `pw_chars.controller_id != ctx.controller_id` (still controlled by a defending player).
      - Also require `state.combat != nil`. If valid, set `enters_attacking_target: target, enters_attacking_defender: defender_pid`; otherwise set both to `nil` (enters tapped and **not** attacking per CR 508.4a!).
    - Emit `%Events.MoveZone{object_id: src_oid, to: :battlefield, controller_id: ctx.controller_id, reason: :effect, enters_tapped?: true, enters_attacking_target: ..., enters_attacking_defender: ...}` through `EventPipeline`.
    - In `EventPipeline.execute(%Events.MoveZone{to: :battlefield, enters_attacking_target: target})` (when `not is_nil(target)` and `state.combat != nil` and `:creature in new_chars.types`): add `new_oid => target` to `combat.attackers`, `new_oid => defender_pid` to `combat.attacker_defenders`, set `any_attacker_declared?: true`, and (when `combat.blockers_declared? == true`) add `new_oid` to `combat.unblocked_attackers` (CR 508.4d). **Never** emit `%Events.DeclareAttackers{}` (CR 508.4: enters attacking, never "attacked", ignores defender/summoning sickness per CR 508.4c, never triggers `"Whenever a creature attacks"` / raid). Note: entering during `:first_strike` combat damage step leaves `new_oid` absent from `combat.had_first_strike_at_start`, so it deals regular combat damage in the regular step even if granted first strike afterward (CR 510.4)!
- **CR rules:** CR 702.49a–c, CR 508.4, CR 508.4a–d, CR 509.1h, CR 510.4, CR 400.3, CR 400.7, CR 602.2, CR 701.20a.

---

### 28.12 Block 12 — Explore & Map Tokens (`action_explore`, CR 701.44a–c, 111.10s, 701.20a, 614.5, 605.1a)

- **State / Actions / Events / Replacements:**
  - Add `%Events.Explore{object_id, controller_id, count: 1}` (replacement-carrying event for CR 614.5 explore replacements like *Topography Tracker*) and `%Events.ExploreCompleted{object_id, controller_id, revealed_card_id: nil, was_land?: false}` (triggering event for `:explores`) to `Preme.Events`.
  - Add `:explore` replacement pattern `{:explore, Predicate.t()}` and modification `:explore_twice` (`{:multiply_amount, 2}`) to `Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Templates.Loader`, and `Preme.Replacements`.
  - Add `:explores` to `Preme.IR.Op.base_trigger_event()`, and `{:explore, subject_expr(), value_expr()}` to `Preme.IR.Op.atomic_op()`.
  - Index CR 111.10s **Map** token (`"Map" => {:map, [:artifact], []}`) in `Preme.CardStore.@predefined_token_specs` (plus `IR.Op`, `IR.Validator`, `Templates.Loader`, `Templates.Slots.@predefined_token_map`).
- **Templates (6 — `explore-1`):**
  1. `explore_object` (`clauses.yaml`): `"{target:object_subject} explores."` -> `{:explore, "$target", 1}`.
  2. `explore_twice` (`clauses.yaml`): `"{target:object_subject} explores, then it explores again."` -> `{:explore, "$target", 2}`.
  3. `explore_x_times` (`clauses.yaml`): `"{target:object_subject} explores X times."` -> `{:explore, "$target", :x}`.
  4. `trigger_creature_you_control_explores` (`prefixes.yaml`): `"Whenever a creature you control explores, "` -> `event: :explores, filter: {:predicate, {:and, [:permanent, {:type, :creature}, {:controller, :you}]}}`.
  5. `replace_explore_twice` (`abilities.yaml`): `"<explore twice instead>"` -> `%{kind: :replacement, pattern: {:explore, {:and, [:permanent, {:type, :creature}, {:controller, :you}]}}, modification: {:multiply_amount, 2}}`.
  6. `player_singular_create_predefined_token_plural` (`clauses.yaml`): `"{who:player_singular_subject} creates {count:plural_number} {token:predefined_token} tokens."` -> `{:create_token, "$who", {:predefined, "$token"}, "$count"}`. *(Replaces existing identically-patterned `player_create_predefined_tokens_plural` at `templates/clauses.yaml:1376` by renaming its ID — identical pattern and identical IR, so zero Foundations IR change and zero duplicate-pattern ambiguity!)*
- **Where it plugs in:**
  - `Preme.Characteristics.mana_ability?/1`: add `:explore` to `@library_ops` (CR 605.1a criterion 4: explore reveals/moves library cards).
  - `Preme.Replacements`: classify `%Events.Explore{}` as `:explore`; match static/floating `{:explore, pred}` against the exploring permanent's live `Characteristics.get(state, oid)` when on `:battlefield`, falling back to `Map.get(state.lki, oid) || ctx.source_lki` if departed (CR 701.44c — so a permanent turned into a noncreature Land by *Imprisoned in the Moon* does NOT match `creature you control`, and a stolen creature that died before exploring uses its last-known battlefield controller from `state.lki[oid]`!). Apply `{:multiply_amount, 2}` once per replacement effect (CR 614.5: two *Topography Tracker*s double `1 -> 2 -> 4` explores, and `count == 0` emits no `%Events.Explore{}` so nothing is replaced!).
  - `Preme.Effects.VM` execution of `{:explore, target_subj, count_expr}` (CR 701.44a–c — Planner Trap #5):
    - Evaluate `n = Eval.eval_int(state, count_expr, ctx, env)`. If `n <= 0` (e.g., `X = 0` or uncast *Jadelight Spelunker* via *Zombify*), no-op (no explore, no replacement, no `:explores` trigger).
    - Resolve exploring object(s) and their controller:
      - When an object `oid` is live on `:battlefield`, read its current controller from `Characteristics.get!(state, oid).controller_id` (CR 701.44a, never blindly using `ctx.controller_id`!).
      - For untargeted subjects (`:self`, `:triggering_object`, etc.) whose `oid` left `:battlefield` before resolution (CR 701.44c / CR 608.2h), resolve its last-known snapshot from `Map.get(state.lki, oid) || ctx.source_lki` (using `state.lki[oid]` first because post-event triggers like `:enters_battlefield` have `source_lki: nil` and `state.lki[oid]` captures the true controller at the moment it left the battlefield, even if stolen before dying!), marking `absent?: true`.
      - For targeted subjects (`{:slot, sid}`), CR 608.2b already verified validity / fizzling; skip illegal slots.
    - For each of the `n` iterations, plan `%Events.Explore{object_id: oid, controller_id: ctrl, count: 1}` through `Preme.Replacements` (yielding `effective_count` sequential single explores, e.g., `2` under one *Topography Tracker* or `4` under two).
    - Each single explore on `{oid, ctrl}` runs atomically in sequence:
      1. Look at `Zones.ids(state, {:library, ctrl})`:
         - **Empty library (CR 701.44a–b):** Do NOT set `drew_from_empty_library?` (no draw, no loss); reveal nothing; if `oid` is live on `:battlefield`, emit `%Events.AddCounter{object_id: oid, kind: "+1/+1", amount: 1, by_player_id: ctrl, from_effect?: true}`; emit `%Events.ExploreCompleted{object_id: oid, controller_id: ctrl, was_land?: false}`; proceed to next iteration.
         - **Non-empty library `[top_oid | _]`:** Emit `%Events.CardsShown{entity_ids: [top_obj.entity_id], viewers: state.turn_order, reason: :explore, from_library?: true}` (D13 reveal to ALL players; non-reversible under CR 734.1). Read `top_chars = Characteristics.get!(state, top_oid)`.
         - **Land branch (`:land in top_chars.types`):** Move `top_oid` to `{:hand, ctrl}` via `%Events.MoveZone{reason: :explore}` (NOT `%Events.DrawCard{}`!), put NO `+1/+1` counter, emit `%Events.ExploreCompleted{object_id: oid, controller_id: ctrl, revealed_card_id: top_oid, was_land?: true}`.
         - **Nonland branch:** If `oid` is live on `:battlefield`, apply `%Events.AddCounter{object_id: oid, kind: "+1/+1", amount: 1, by_player_id: ctrl, from_effect?: true}` (and continue even if absent per CR 701.44c); then pause with a `:confirm_may` prompt to `ctrl` ("Put revealed card into graveyard?"): if `true`, move `top_oid` to `{:graveyard, ctrl}` via `%Events.MoveZone{reason: :explore}` (else leave on top of library); emit `%Events.ExploreCompleted{object_id: oid, controller_id: ctrl, revealed_card_id: top_oid, was_land?: false}`; continue remaining iterations.
  - `Preme.Triggers`: match `%Events.ExploreCompleted{object_id: oid}` in `post_triggerable_event?/1` for `:explores`, evaluating `filter` against live `Characteristics` on `:battlefield` with fallback to `state.lki[oid]` (CR 701.44c — so a creature that died before exploring still triggers *Merfolk Cave-Diver* / *Wildgrowth Walker* under its last-known controller, while a noncreature Land permanent does not!).
  - `Preme.Events.non_reversible?/1`: include `%Events.CardsShown{reason: :explore, entity_ids: [_ | _], from_library?: true}` and `%Events.ExploreCompleted{}`.
- **CR rules:** CR 701.44a–c, CR 111.10s, CR 701.20a, CR 614.5, CR 605.1a, CR 608.2b.

---

### 28.13 Block 13 — Random Card Selection (`random_card_selection`, CR 701.9b, 402.1, 601.2a, 601.2h, 608.2d, 118.3, 118.12)

- **State / Actions / Events / Replacements:**
  - Add pure deterministic uniform sampling helper `Preme.GameState.pick_random(state, list, n)` (alongside existing `pick_random/2` and `shuffle_list/2`): clamps `k = min(max(n, 0), length(list))`, returns `{[], state}` for `k == 0`, `{list, state}` for `k == length(list)`, otherwise runs partial Fisher–Yates over `list` using `:rand.seed_s(state.rng)` and re-exports `state.rng` (100% pure and `:safe`-serializable).
  - Add IR ops `{:discard_cards_random, subject_expr(), value_expr()}` and `{:move_random_card, :your_graveyard, Predicate.t(), :hand, value_expr()}` to `Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Templates.Loader`, and `Preme.Effects.VM`.
- **Templates & Slots (7 — `random-card-selection-1` + `:additional_cost` & `parse_may_cost_header` extensions):**
  - Extend `Preme.Templates.Slots` `:additional_cost` with `"discard a card at random"` -> `%{id: :discard_random, cost: [{:discard_random, :card, 1}]}` (reused by `additional_cost_single`: *Acceptable Losses*, *Sonic Burst*, *Sonic Seizure*).
  - Extend `Preme.Templates.Matcher.parse_may_cost_header/2` with `"You may discard a card at random. If you do, <sentence>."` -> `{:may_pay_cost, :controller, [{:discard_random, :card, 1}], %{if_paid: body, if_not_paid: nil}}` (*Gallia of the Endless Dance*).
  - 7 templates (`templates/clauses.yaml`):
    1. `discard_card_random_singular`: `"Discard {count:singular_one} card at random."` -> `{:discard_cards_random, :controller, "$count"}`.
    2. `discard_cards_random_plural`: `"Discard {count:plural_number} cards at random."` -> `{:discard_cards_random, :controller, "$count"}`.
    3. `player_discard_card_random_singular`: `"{who:player_singular_subject} discards {count:singular_one} card at random."` -> `{:discard_cards_random, "$who", "$count"}`.
    4. `player_discard_cards_random_plural`: `"{who:player_singular_subject} discards {count:plural_number} cards at random."` -> `{:discard_cards_random, "$who", "$count"}`.
    5. `player_discard_x_cards_random`: `"{who:player_singular_subject} discards X cards at random."` -> `{:discard_cards_random, "$who", :x}`.
    6. `sacrifice_self_unless_discard_random`: `"Sacrifice {target:anaphoric_subject} unless you discard {count:singular_one} card at random."` -> `{:may_pay_cost, :controller, [{:discard_random, :card, "$count"}], %{if_paid: nil, if_not_paid: {:sacrifice, "$target"}}}`.
    7. `return_gy_card_random_to_hand`: `"Return {count:singular_one} {filter:card_filter} card at random from your graveyard to your hand."` -> `{:move_random_card, :your_graveyard, "$filter", :hand, "$count"}` (binding `"$count"` to satisfy D18 item 5 / `Checker`).
- **Where it plugs in:**
  - **Spell additional cost `{:discard_random, :card, n}` (`Preme.Stack`, `Preme.CostSolver`, `Preme.LegalActions`):**
    - Upfront check in `Stack.check_non_mana_costs/6` (and post-`:pay_mana` CR 601.2h re-check): because the cast spell moves from `{:hand, pid}` to `:stack` at CR 601.2a before payment, count remaining matching cards in `{:hand, pid}` excluding the cast spell itself; reject if `< n` (illegal when it is the only card in hand!).
    - Payment samples `n` cards via `GameState.pick_random/3` with **no `:discard` prompt**, emits `%Events.DiscardCard{reason: :cost, caused_by_controller_id: player_id}` through `EventPipeline` before priority passes (triggering discard triggers above the spell and applying discard replacements).
  - **Effect ops (`Preme.Effects.VM`):**
    - `{:discard_cards_random, player_subj, count_expr}`: evaluates `n`; if `n <= 0`, no-op. Resolves live players in APNAP order, samples `min(n, length(hand_ids))` cards per player via `GameState.pick_random/3` with **no `:discard` prompt**, and emits all `%Events.DiscardCard{reason: :effect, caused_by_controller_id: ctx.controller_id}` events simultaneously through `EventPipeline` (so discard triggers and replacements like *Wilt-Leaf Liege* / *Dryad Militant* fire/apply!).
    - `{:move_random_card, :your_graveyard, filter_pred, :hand, count_expr}`: evaluates `n = Eval.eval_int(state, count_expr, ctx, env)` and matching cards in `{:graveyard, ctx.controller_id}` at resolution time (so a creature that died in response to its ETB like *Woodland Sleuth* is eligible!), picks `min(max(n, 0), length(matches))` via `GameState.pick_random/3` with **no prompt**, and emits `%Events.MoveZone{to: {:hand, owner_id}, reason: :effect}` (no-op if `n <= 0` or 0 matches).
    - **Optional / unless random discard in `:may_pay_cost` (`VM`):** when `costs` contains `{:discard_random, pred, n}` (picks no object!), follow the existing `:pay_life` pattern: always emit `%Prompt{kind: :pay_optional_cost, options: %{mana_cost: %{}, life_cost: 0, energy_cost: 0, non_mana_payable?: count_matching_hand >= n, ...}}` (never emitting `%Events.OptionalActionDeclined{}` from `:may_pay_cost`; answered by `choices.<p>.pay_cost: true | false`, **never** `choices.discard`!, rejecting paid answers when `< n` while `StepExecutor.answer_pay_optional_cost_default/7` auto-declines when unpayable and still honors explicit `pay_cost: false` / `illegal: { pay_cost: true }`). On `true`, sample `n` cards via `GameState.pick_random/3` and emit `%Events.DiscardCard{reason: :cost}` through `EventPipeline`, then run `if_paid`.
- **CR rules:** CR 701.9b, CR 402.1, CR 601.2a, CR 601.2h, CR 608.2d, CR 118.3, CR 118.12.

---

### 28.14 Block 14 — Object Queries in Hand and Exile (`zone_query_non_bf_gy`, CR 400.1, 402.1, 406.3, 406.3a, 603.4, 604.3, 613.4a, 613.4c, 704.5f)

- **State / Actions / Events / Replacements:**
  - `Preme.GameObject`: add `face_down?: boolean()` (default `false`; preserved only while in `:exile`, reset to `false` on zone change via `reset_for_zone/3`), and `Preme.Events.MoveZone`: add `face_down?: boolean()` (default `false`).
  - Extend `Preme.IR.Op.subject_expr()` `{:objects_in, zone_spec, Predicate.t()}` with `:your_hand`, `:opponents_hands`, `{:hand_of, subject_expr()}`, `:exile`, `:your_library`, `:stack`, `:command`.
- **Templates & Slots (7 — `zone-queries-1` + slot extensions):**
  - Extend `Preme.Templates.Slots`:
    - `:dynamic_value`: `"the number of cards in your hand"` -> `{:count, {:objects_in, :your_hand, :card}}`, `"twice the number of cards in your hand"` -> `{:mul, 2, {:count, {:objects_in, :your_hand, :card}}}`, `"the number of cards in that player's hand"` -> `{:count, {:objects_in, {:hand_of, :triggering_player}, :card}}` (or `{:anaphoric, :that_player}` resolved by `Matcher`), `[owned instant and sorcery count]` -> `{:add, {:count, {:objects_in, :your_graveyard, {:and, [:card, {:or, [{:type, :instant}, {:type, :sorcery}]}]}}}, {:count, {:objects_in, :exile, {:and, [:card, {:owner, :you}, {:or, [{:type, :instant}, {:type, :sorcery}]}]}}}}`.
    - `:for_each_value`: `"each card in your hand"` -> `{:count, {:objects_in, :your_hand, :card}}`, `[owned creatures in exile and graveyard]` -> `{:add, {:count, {:objects_in, :your_graveyard, {:and, [:card, {:type, :creature}]}}}, {:count, {:objects_in, :exile, {:and, [:card, {:owner, :you}, {:type, :creature}]}}}}`.
    - `:static_condition`, `:if_condition`, `:activation_condition`: add hand/exile predicates (`you have no cards in hand`, `an opponent has no cards in hand`, `you have a card in hand`, `you have {n} or more cards in hand`, `you have {n} or fewer cards in hand`, `you have exactly {n} cards in your hand`, `you own a card in exile`, `an opponent owns a card in exile`), and verify `Matcher.strip_activation_restrictions/1` accepts `"Activate only as a sorcery and only if {cond:activation_condition}."` (*Dread Wanderer*).
    - New slot `:opponent_hand_condition`: `"if that player has no cards in hand"` (`:eq, 0`), `"if that player has {n} or fewer cards in hand"` (`:lte, n`), `"if that player has {n} or more cards in hand"` (`:gte, n`) over `{:count, {:objects_in, {:hand_of, :triggering_player}, :card}}`.
    - New slot `:signed_x_pt_mod`: `"+X/+X"`, `"-X/-X"`, `"+X/-X"`, `"+X/+0"`, `"+0/+X"`, `"-X/-0"`, `"-0/-X"` -> `{dx_expr, dy_expr}`.
  - 7 templates:
    1. `trigger_each_opponents_step_begins_if` (`prefixes.yaml`): `"At the beginning of each opponent's {step:step_name}, {cond:opponent_hand_condition}, "` -> `event: {:step_begins, "$step"}, filter: :opponent, condition: "$cond"`.
    2. `anaphoric_they` (`subjects.yaml`): `"they"` (`domain: :player, verb_form: :plural`, resolving to `:triggering_player` or single preceding player target via `Matcher` — see §28.16 on `wave-proposed.yaml` overlap).
    3. `static_singular_pt_for_each_card_in_hand` (`abilities.yaml`): `"{target:static_singular} gets {pt:pt_mod} for each card in your hand."` -> `modifications: [{:layer7c, {:modify_pt_scaled, "$pt", {:count, {:objects_in, :your_hand, :card}}}}]`.
    4. `static_singular_keywords_as_long_as` (`abilities.yaml`): `"{target:static_singular} has {kws:keyword_list} as long as {cond:static_condition}."` -> `condition: "$cond", modifications: [["layer6_keywords", "$kws"]]` (see §28.16 on `wave-proposed.yaml` overlap).
    5. `static_as_long_as_plural_pt` (`abilities.yaml`, **moved from `data/pass/wave-proposed.yaml`**): `"As long as {cond:static_condition}, {target:static_plural} get {pt:pt_mod}."` -> `condition: "$cond", modifications: [{:layer7c, {:modify_pt, "$pt"}}]`.
    6. `modify_pt_dynamic_where_x` (`clauses.yaml`): `"{target:object_subject} gets {pt:signed_x_pt_mod} {dur:duration}, where X is {val:dynamic_value}."` -> `{:let_int, :dyn_x, "$val", {:register_effect, :continuous, %{duration: "$dur", target: "$target", modifications: [{:layer7c, {:modify_pt, "$pt"}}]}}}`, locking in X at resolution time (CR 611.2d, 608.2h).
    7. `gain_life_equal_dynamic` (`clauses.yaml`): `"{who:player_plural_subject} gain life equal to {val:dynamic_value}."` -> `{:change_life, :gain, "$who", "$val"}`.
- **Where it plugs in:**
  - **Zone queries & CR 406.3a face-down exile (`Preme.IR.Eval`, `Preme.Characteristics`, `Preme.Projection` — Planner Trap #8):**
    - Extend `Eval.do_resolve_refs/4` for `{:objects_in, zone, pred}` to enumerate `:your_hand`, `:opponents_hands`, `{:hand_of, player_subj}`, `:exile`, `:your_library`, `:stack`, `:command`.
    - **CR 406.3a face-down exile handling (`Preme.Layers` & `Preme.Projection`):** Add an early `%GameObject{zone: :exile, face_down?: true}` clause to **both** `Layers.fast_characteristics/1` and `Layers.init_entry/1` returning all-blank characteristics (`name: ""`, `mana_cost: nil`, `mana_value: 0`, `power: nil`, `toughness: nil`, `loyalty: nil`, `supertypes: []`, `types: []`, `subtypes: []`, `colors: []`, `keywords: MapSet.new()`, `abilities: []`, `controller_id: obj.owner_id`, per CR 406.3a, CR 109.3, CR 202.3a), and exclude `zone == :exile and face_down?` from `Layers.fast_path?/1` and `off_board_static_ids` so CDAs (*Maro*, *Crackling Drake*, Devoid, Changeling) never run in face-down exile, while `owner_id`, `zone: :exile`, and `kind: :card` (not characteristics per CR 109.3) remain intact! Therefore:
      - *Crackling Drake* (`{:and, [:card, {:owner, :you}, {:or, [{:type, :instant}, {:type, :sorcery}]}]}`) ignores face-down exiled cards automatically (no card types!),
      - *Warden of the Beyond* (`{:and, [:card, {:owner, :opponent}]}`) STILL counts face-down exiled cards owned by an opponent (ownership and card-ness are not characteristics!),
      - `Projection.visible_to_with_rules/3` returns `[]` for `%GameObject{zone: :exile, face_down?: true}` (CR 406.3).
  - **Layer 7a CDAs in all zones (`Preme.Layers` — CR 604.3, Planner Trap #8):**
    - `Layers.fast_path?/1` already returns `false` whenever any non-face-down-exiled object in ANY zone has an active CDA (`static_active_in_zone?/2` checks `Characteristics.source_zones(ab)` which returns `@all_zone_kinds` for CDAs), and `collect_active_object_ids/1` includes `off_board_static_ids` so *Maro*, *Sylvan Yeti*, and *Crackling Drake* evaluate their Layer 7a CDAs in `:hand`, `:library`, `:graveyard`, `:exile`, `:stack`, and `:battlefield`!
    - Verify `Layers.evaluate_static_cda/3` resolves `controller_id` to `obj.owner_id` when the CDA object is off-battlefield (CR 109.5: off-battlefield objects have no controller and use their owner for `"your hand"` / `"you own"`), so *Maro* in Alice's hand counts Alice's hand (including *Maro* itself!).
    - Verify `Layers.fast_characteristics/1` is never called directly to bypass CDAs when hand/exile contents exist.
  - **Opponent upkeep intervening-`if` (`Preme.IR.Validator`, `Preme.Triggers` — CR 603.4):**
    - Explicitly add `{:step_begins, _}, :opponent` to `Validator.validate_trigger_event_filter_compat/2` (which currently permits only `:controller` and `:any`) and to `Preme.Triggers` so `filter: :opponent` on `{:step_begins, step}` matches `scan_state.active_player_id != ctrl`, binds `triggering_player_id: scan_state.active_player_id`, evaluates `condition` BOTH at trigger time (`maybe_queue_trigger`) AND at resolution time (`Stack.resolve_ability`), and resolves `:triggering_player` for `anaphoric_they` / `"that player"`.
  - **Resolution-time dynamic P/T (`Preme.Effects.VM`):**
    - Support `{:let_int, var, val_expr, body}` (already in `IR.Op`) evaluating `val_expr` once at resolution time and locking concrete `{dp, dt}` integers onto the registered `%ContinuousEffect{}` (`{:layer7c, {:modify_pt, {dp, dt}}}`), so hand size changes later in the turn do not change *Inner Calm, Outer Strength*'s locked bonus (CR 611.2d).
- **CR rules:** CR 109.3, CR 109.5, CR 400.1, CR 402.1, CR 406.3, CR 406.3a, CR 603.4, CR 604.3, CR 611.2d, CR 613.4a, CR 613.4c, CR 704.5f.

---

### 28.15 Three Missing Core Rules (Item 3)

Each fixed at its root with dedicated unit tests:

1. **Legendary Instants and Sorceries (CR 205.4e, ruling `966dc750`):**
   - **Rule:** A player cannot cast an instant or sorcery spell with supertype `:legendary` unless they currently control a permanent on `:battlefield` with `:legendary in perm_chars.supertypes` AND (`:creature in perm_chars.types` or `:planeswalker in perm_chars.types`). Checked **only** when beginning to cast the spell (not on resolution — losing the legendary permanent in response does not counter or fizzle the spell). Driven strictly from the card's effective type line (`supertypes` + `types`), never from stripped reminder text.
   - **Where it plugs in:**
     - Add shared helper `Preme.Stack.satisfies_legendary_spell_restriction?(state, player_id, spell_chars, chars_map)`: returns `true` unless `:legendary in spell_chars.supertypes and (:instant in spell_chars.types or :sorcery in spell_chars.types)`, in which case returns `Enum.any?` over `:battlefield` permanents with `c.controller_id == player_id and :legendary in c.supertypes and (:creature in c.types or :planeswalker in c.types)`.
     - Call in `Preme.Stack.do_cast_spell/5` (rejecting with `{:error, :legendary_spell_requires_legendary_creature_or_planeswalker}` before moving to stack), `Preme.Stack.candidate_cast_actions/5`, and `Preme.Stack.cast_spell_during_resolution/5` (note: keep `VM.prompt_cast_from_exile/6` offering the card or enforcing in `cast_spell_during_resolution/5` consistently with cascade's `illegal: { casts: [...] }` pattern).
   - **Fixes:** `core/legendary-spells.yaml#requires-legendary-creature-or-planeswalker-you-control` and `#type-changing-auras-and-supertype-independence`.

2. **"Any Number of Targets", Divided (CR 115.6, CR 601.2d, ruling `38fd5b78`):**
   - **Rule:** A spell or ability that divides an amount `"among any number of targets..."` permits **zero** targets to be chosen (`min_count = 0`), in which case no division is announced and nothing is divided/dealt on resolution. Where text says `"one or more targets"` or names specific counts (`"one, two, or three target creatures"`), the minimum remains `1`.
   - **Where it plugs in:**
     - `Preme.Templates.Slots.parse_value(:divide_targets, "any number of target creatures and/or planeswalkers", _)` (`slots.ex:1553–1556`): change `{:range, 1, :infinity}` to **`{:range, 0, :infinity}`** (while keeping `"one, two, or three target creatures"` at `{:range, 1, 3}`). Audit all other `"any number of target..."` specs across `slots.ex` and `templates/` to confirm every `"any number"` uses min `0` and every `"one or more"` / explicit count keeps min `>= 1`.
     - `Preme.Stack` (`continue_cast_targets`, `continue_cast_divisions`, `continue_activate_targets`, `continue_activate_divisions`) and `Preme.Effects.VM` (`:deal_damage` with `{:divided, slot_id}`) already skip `:divide_among_targets` and deal 0 damage when `chosen_refs == []`.
   - **Fixes:** `cards/chandra-flameshaper.yaml#minus-four-target-restrictions` (and updates *Chandra, Flameshaper*'s IR `TargetSpec` count from `{:range, 1, :infinity}` to `{:range, 0, :infinity}`).

3. **"You May [Do Something] Unless [a Player Pays]" (CR 118.12a):**
   - **Rule:** `"You may [do something] unless [a player pays cost]"` means `"[That player] may pay [cost]. If they don't, you may [do something]."` The payer decides first (and pays even if the controller would later decline); only if the payer declines (or cannot pay) is the controller asked whether to perform `[do something]`.
   - **Where it plugs in:**
     - `Preme.Templates.Matcher.try_atomic_may_clause/6` (`matcher.ex:1679`): replace unconditional `wrapped = {:may, :controller, inner_op}` with helper `wrap_atomic_may(inner_op)` — explicitly setting **`bind_players?: false`** so `VM` never auto-rebinds `:controller` on `{:may, :controller, ...}` to `payer` and still runs `if_not_paid` under CR 800.4f if `payer` concedes:
       - `{:counter_unless_pays, payer, costs, target}` -> `{:may_pay_cost, payer, costs, %{if_paid: nil, if_not_paid: {:may, :controller, {:counter_stack_object, target}}, bind_players?: false}}`
       - `{:may_pay_cost, payer, costs, %{if_paid: nil, if_not_paid: do_op} = opts}` -> `{:may_pay_cost, payer, costs, opts |> Map.put(:if_not_paid, {:may, :controller, do_op}) |> Map.put(:bind_players?, false)}`
       - any other `inner_op` -> `{:may, :controller, inner_op}`.
     - Ensure `Preme.IR.Validator` and `Preme.Templates.Loader` accept `bind_players?: false` on `:may_pay_cost` branch specs.
     - Note: in `Preme.Effects.VM`, when `payer` is `{:controller_of, {:slot, sid}}` and `:sid` became illegal on a multi-target spell, `Eval.resolve_players` returns `[]` so `may_pay_cost` cleanly skips; when `:sid` was the sole target and left `:stack`, CR 608.2b already fizzled the spell/ability before `VM` ran. When `target` is uncounterable (CR 101.2), the payer still gets the payment choice first, and if they decline, the controller gets the `:may` choice (and attempting to counter is a no-op).
   - **Cards whose IR changes:** Proven with a unit test (e.g., *Complicate*: payer is asked `:pay_optional_cost` first, pays `{1}` before controller is ever asked `:confirm_may`, and on decline controller can still answer `may: false` to leave the spell uncountered). All affected pool cards (*Complicate* and any other compiled pool cards matching `"you may ... unless ... pays"`) will be reported from `mix preme.coverage --pool vintage --diff`.

---

### 28.16 Template Library, Provenance, `ScenarioGate`, & Staged `wave-proposed.yaml` Hygiene

- **45 templates** across 7 template families matching `oracle/scenarios/templates/*.yaml` (`shroud-and-evasion-1`: 5, `energy-1`: 8, `upkeep-and-graveyard-keywords-1`: 5, `combat-and-spell-keywords-1`: 7, `explore-1`: 6, `random-card-selection-1`: 7, `zone-queries-1`: 7), bumping `templates/manifest.yaml` `library_version` to `"0.20.0"`.
- **`ScenarioGate` (D5):**
  - Add `:shroud`, `:horsemanship`, `:flanking`, `:rebound` to `templates/keywords.yaml` (auto-checked as `"keyword:<atom>"`).
  - Add `"keyword:bloodthirst"` and `"keyword:bloodthirst_x"` to `Preme.Templates.Matcher.parameterized_keyword_ids/0`.
  - Ensure `:keyword` / `:keyword_list` / `:player_keyword` slot provenance emits `"keyword:shroud"`, `"keyword:horsemanship"`, `"keyword:flanking"`, `"keyword:rebound"` into `trace_tags` -> `meta.nested_template_ids` so template scenario provenance checks pass with zero new entries in `baselines/template_scenario_exceptions.txt`.
- **Reconciling existing `templates/clauses.yaml` & `data/pass/wave-proposed.yaml`:**
  - Rename existing `player_create_predefined_tokens_plural` (`templates/clauses.yaml:1376`) to `player_singular_create_predefined_token_plural` (identical pattern and IR -> zero Foundations IR diff, satisfies `explore-1.yaml` with zero duplicate-pattern collision).
  - Move `static_as_long_as_plural_pt` out of `data/pass/wave-proposed.yaml` onto `templates/abilities.yaml` (avoiding a duplicate).
  - Check `mix preme.dry_run data/pass/wave-proposed.yaml --pool vintage` against staged entries that share patterns/subsumptions with Wave 3 (`they` vs `anaphoric_they`, `static_singular_hexproof_as_long_as_static_cond` / `static_singular_keywords_as_long_as_n_artifacts` vs `static_singular_keywords_as_long_as`): report any staged entry made redundant or ambiguous by Wave 3, narrowing any new Wave 3 template rather than a staged entry unless the staged entry is superseded/wrong (per prompt item 7).

---

### 28.17 Oracle Adapter Updates (`SCENARIOS.md` 2026-12-05)

1. **Player `"energy"` counters (`Preme.Oracle.Preflight`):**
   - Extend `@supported_player_counters` from `~w(poison)` to `~w(poison energy)` (`Setup`, `Expectations`, and `Projection` already handle arbitrary `player.counters` maps).
2. **Arbitrary permanent marker counters (`Preme.Oracle.Preflight`):**
   - Replace the closed 13-name `@supported_permanent_counters` check in `Preflight` with the shared `valid_permanent_counter_kind?/1` validator (unblocking permanent marker-counter scenarios using `bounty`, `charge`, `age`, etc. — while `"energy"` is unblocked as a player counter in item 1 — and still rejecting unimplemented special-rules counters like `shield`/`finality`/`rad`).
3. **`choices.return` on `activate` (`Preme.Oracle.Preflight`, `Preme.Oracle.StepExecutor`):**
   - `StepExecutor.handle_action_pay_cost_objects/6` already routes `cost_kind: :return` to `ChoicePool.pop_legal(pool, pid, "return")` (and `illegal.return`); extend `StepExecutor.pay_cost_choice_key/1` (mana-ability path) with `:return -> "return"` as well for uniformity.
4. **`pay_cost` for non-object-picking resolution costs (`Preme.Oracle.StepExecutor`):**
   - Random-discard optional/unless resolution costs (`Minotaur Explorer`, `Gallia`) and counter-adding cumulative upkeep costs (`Aboroth`) emit `:pay_optional_cost` with `mana_cost: %{}` and `non_mana_payable?: true`, which `answer_pay_optional_cost` already answers from `choices.<p>.pay_cost` without expecting `choices.discard`.
5. **Hybrid payment selection including `{2/C}` (`Preme.Oracle.StepExecutor`, `Preme.PaymentPlanner`):**
   - Extend `StepExecutor.expand_hybrid_costs/1` and `PaymentPlanner` / `D1Solver` to support `{:hybrid_2, color}` alongside `{:hybrid, a, b}` so the adapter tries all hybrid choices (`{2/R}` as `{R}` or `{2}`, `{W/U}` as `{W}` or `{U}`) and selects one that pays the post-modifier total cost (and fails an `illegal` step only when every choice fails).
6. **Multiple instances of a `using` cost (`Preme.Oracle.StepExecutor`):**
   - In `resolve_distinct_cost_successes/4`, when multiple plans succeed and all share the same explicit `using` (e.g., two `:flashback` costs on one card) with no competing `flash_source` or zone `permission_source` (where `with:` would disambiguate), pick the first payable plan rather than failing as ambiguous (per `SCENARIOS.md` "from the rulings writers", while keeping ambiguity failure for competing `with:` flash/zone permissions).
7. **`line` on reflexive vs delayed triggers (`Preme.Triggers`, `Preme.Oracle.Expectations`, `Preme.Oracle.StepExecutor`):**
   - Keep Batch Q's behavior per `SCENARIOS.md` "after engine batch Q": delayed triggers carry `line: nil`, while reflexive triggers keep the originating ability's `line` (and a bare `{ trigger: label }` expectation matches when unambiguous).
8. **Keyword expectation strings (`Preme.Oracle.Expectations`):**
   - Map `:shroud -> "shroud"`, `:horsemanship -> "horsemanship"`, `:flanking -> "flanking"`, `:rebound -> "rebound"`, `:ninjutsu -> "ninjutsu"`, `:encore -> "encore"`, `:cumulative_upkeep -> "cumulative upkeep"`, `{:bloodthirst, _} -> "bloodthirst"`, `:bloodthirst_x -> "bloodthirst"`.

---

### 28.18 Projection, Invariant Checks, `LegalActions`, PIE Reference & Unit Test Plan

- **Projection & Checks (`Preme.Projection`, `Preme.Projection.Events`, `Preme.Projection.Descriptions`, `Preme.Projection.Details`, `Preme.Oracle.Checks`, `Preme.Oracle.PlainDataCheck`):**
  - Keep `%Events.Explore{}` internal/omitted from public projected event streams; project `%Events.ExploreCompleted{}` cleanly without leaking hidden info; keep `CardsShown{reason: :explore}` feeding `shown_to` for all players (D13).
  - In `Projection.visible_to_with_rules/3`, return `[]` for `%GameObject{zone: :exile, face_down?: true}` (CR 406.3); rely on existing `revealed_by_stack_ability?/2` for CR 702.49b ninjutsu hand reveals.
  - Describe all new keywords (`:shroud`, `:horsemanship`, `:flanking`, `{:bloodthirst, n}`, `:bloodthirst_x`, `:rebound`, `:encore`, `:ninjutsu`, `:cumulative_upkeep`), new cost elements (`{:pay_energy, n}`, `:reveal_self_from_hand`, `{:return_unblocked_attacker, n}`), `{:hybrid_2, c}`, and `{:rule, {:must_attack_player, pid}}` / `{:rule, {:ninjutsu_cost_reduction, mc}}` in `Descriptions` / `Details`, and update `PlainDataCheck` allowlists (`valid_projected_keyword?/1`, `valid_mana_cost_key?/1`, `allowed_tuple?/2`, `plain_replacement_id?/1`).
- **`Preme.LegalActions`:**
  - Enforce CR 205.4e legendary spell restriction in `candidate_cast_actions/5`; enumerate `{:pay_energy, n}` and `{:return_unblocked_attacker, 1}` activated abilities (respecting `ninjutsu_cost_reductions` and `unblocked_attackers`); handle `{:hybrid_2, c}` in `spell_x_boundable?/4`.
- **PIE reference (D16):**
  - Reviewed `../pie/docs/ARCHITECTURE.md`, `../pie/docs/FLOW.md`, and `../pie-research/pie-findings/README.md`. PREME retains its pure event-pipelined architecture and avoids all documented PIE defects: structural CR 605.1a mana-ability check for energy mana abilities and `:explore` (#8), full CR 400.7a / Layer evaluation for bloodthirst and all-zone hand/exile CDAs (#2, #10), CR 601.2h post-`:pay_mana` re-validation for energy/ninjutsu/random-discard costs (#12), clean CR 734.1 rollback (#17), and explicit PRNG inside `%GameState{}` for random card selection.
- **Fresh unit tests:**
  - Dedicated unit tests for:
    - Shroud (permanent + player, self-targeting blocked, CR 303.4f uncast Aura allowed);
    - Horsemanship (one-way, reach/flying independence, `cant_be_blocked_by` keyword);
    - Flanking (per-blocker trigger, non-intervening-if, multiple granted instances provenance);
    - Bloodthirst (damage vs life loss vs prevented damage, non-cast ETB, Bloodthirst X total, CR 400.7a stack grant + multi-instance stacking);
    - Hybrid `{2/C}` (CR 202.3f mana value = 6/10, CR 202.2d colors, generic cost reduction interaction, activated hybrid costs);
    - Marker counters (open validator accepting marker kinds including vowel-initial `"an oil counter"`, strictly rejecting CR 122.1b–j special-rules counters and stop words, `enters_tapped_and_with_counters` + Doubling Season);
    - Cumulative upkeep (departure check, add-counter-before-prompt LKI, multi-instance shared age counters, distinct sacrifice count, `-1/-1` scaling, control change);
    - Energy (persists across turns, CR 605.1a mana ability, single trigger on multi-`{E}` gain, optional + reflexive CR 603.12 + unless payments, Unearth energy cost);
    - Rebound (only normal resolve from hand on card, never counter/fizzle/copy/exile, competing replacement with Dryad Militant, upkeep free cast ignoring sorcery timing with `X=0` and no alt costs);
    - Encore (sorcery-speed graveyard activation, upfront exile cost, N-player token copies with permanent haste + `must_attack_player` rejecting planeswalker attack, end-step delayed sacrifice firing dies triggers, stolen token not sacrificed, Wire Surgeons dynamic mana-cost grant);
    - Ninjutsu (`unblocked_attackers` timing window CR 509.1h, blocked-with-dead-blocker rejected, CR 702.49b reveal/revert on Stifle, CR 508.4 no `DeclareAttackers`, CR 508.4a dead planeswalker enters not attacking, first-strike step ninja deals regular damage, Silver-Fur Master generic-only reduction);
    - Explore & Map tokens (land/nonland/empty-library/LKI departed/noncreature branches, `X=0` no-op, CR 614.5 Topography Tracker doubling, Map token CR 111.10s indexing and sorcery activation);
    - Random card selection (`GameState.pick_random/3` determinism/bounds, no-prompt random discard/return, spell additional cost excluding self at CR 601.2a, `pay_cost` optional/unless random discard);
    - Hand/exile zone queries (all-zone Layer 7a CDAs including self-in-hand, CR 406.3a face-down exile ignored by type queries yet counted for ownership, resolution-time locked X P/T, opponent-upkeep intervening-`if` with `anaphoric_they`);
    - Three missing rules: CR 205.4e legendary spells (with/without legendary creature/planeswalker, losing in response, Witness Protection vs Imprisoned in the Moon); CR 115.6 / 601.2d divided `"any number of targets"` accepting `[]` while `"one, two, or three"` still requires `>= 1`; CR 118.12a `"you may [do X] unless [player pays]"` asking the payer first (and letting controller still decline after nonpayment).
