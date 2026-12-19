## 26. Batch P: Mechanics Wave 1

Design note for the first Vintage mechanics wave (`data/pass/mech-1/plan.yaml`, `data/pass/mech-1/plan-report.md`, oracle pinned at `13d99df`; governed by D1, D5, D13, D16–D19). Builds **nine** runtime building blocks and lands **49** templates (bumping `templates/manifest.yaml` `library_version` from `"0.17.0"` to `"0.18.0"` and `Preme.GameState.@format_version` from `3` to `4` because persisted fields are added to `GameObject`, `LKI`, `Player`, `TurnHistory`, and `ReplacementEffect`, with `GameState.from_binary/1` rejecting stale v3 binaries cleanly). All core logic remains pure functions over `:safe`-serializable `%Preme.GameState{}` with zero card names in `lib/` (D18), N-player generality preserved (D17), and zero Foundations IR changes.

**Explicitly excluded from this wave (do not build):**
- `kw:convoke` (`keyword:convoke`, `static_spells_have_convoke`) — deferred pending a `SCENARIOS.md` `convoke` key on `cast`.
- `typecycling_pair` — deferred pending an intra-line ability selector on `activate`.
- `grant_protection_colorless_or_color_choice_duration` — deferred pending a legal `colorless`-or-color choice convention in `SCENARIOS.md`.
- `trigger_you_cycle_or_discard_card` is already on the main line (Batch O) and is not re-added; Block 5 ensures cycling triggers it exactly once (CR 702.29d).

Build order follows `plan.yaml`'s `order`: **26.1 Devoid → 26.2 Landwalk → 26.3 Activated Discard Costs → 26.4 Predefined Tokens & Investigate → 26.5 Cycling & Typecycling → 26.6 Echo → 26.7 Unearth → 26.8 Regenerate → 26.9 Protection**, followed by cross-cutting template/ScenarioGate, adapter, and projection/invariant integration (§26.10–§26.12).

---

### 26.1 Devoid (`kw:devoid` — CR 702.114a, 604.3, 604.3a, 613.1e, 613.1f, 613.3, 105.2c, 106.6)

- **State / Actions / Events / Replacements:** None added. Devoid is a pure Layer 5 characteristic-defining ability (CDA) that functions in every zone (CR 702.114a, 604.3, 113.6a).
- **Keywords & Templates (2):**
  - `keyword:devoid` in `templates/keywords.yaml` (`text: "devoid"`, `atom: "devoid"`, `cr: "702.114"`).
  - `add_mana_any_color_restricted` in `templates/clauses.yaml` (`[restricted colored mana {pred:mana_restriction}]` -> `{:add_mana_choice, [:W, :U, :B, :R, :G], 1, %{only_for: "$pred"}}`), extending `Preme.Templates.Slots` `:mana_restriction` with `"a spell with devoid" => {:and, [:spell, {:keyword, :devoid}]}` (which `Preme.ManaPool.restriction_allows?/2` already evaluates in `%{kind: :spell, chars: spell_chars}` and rejects for non-devoid spells and abilities).
- **Where it plugs in:**
  - `Preme.Characteristics.source_zones/2`: for `%{kind: :keyword, keywords: kws}` when `:devoid in kws`, return `@all_zone_kinds` (mirroring `:changeling`).
  - `Preme.Layers.fast_characteristics/1` (**avoiding the devoid fast-path trap**): add `apply_devoid_cda(base.colors, keywords)` — returning `[]` whenever `MapSet.member?(keywords, :devoid)` — directly in `fast_characteristics/1`. This guarantees devoid cards in **every** zone (`:hand`, `:library`, `:graveyard`, `:exile`, `:stack`, `:battlefield`) evaluate to `colors: []` even when `fast_path?(state)` is `true` (`continuous_effects == []`, no statics) and for off-battlefield cards skipped by `working` when `fast_path?(state)` is `false`.
  - `Preme.Layers.run_single_layer/4` for `:layer5` (**CR 613.1e, 613.1f, 613.3**):
    - In `initial_working_entry/1`, keep `colors: base.colors` (do not pre-strip before Layer 5) so Layer 5 owns devoid cleanly.
    - At the start of `:layer5` — **before** all non-CDA Layer 5 color-changing effects regardless of timestamp (CR 613.3) — apply the devoid CDA (`colors: []`) to every active working entry whose `entry.keywords` contains `:devoid`.
    - Because non-CDA Layer 5 effects run *after* the devoid CDA, an earlier-timestamp color-setter (e.g., *Darkest Hour*) or a temporary/Aura color-setter (e.g., *Niveous Wisps*, *Eaten by Piranhas*) overrides devoid to the new color(s) (`colors: [:black]`, `colors: [:white]`), while leaving `:devoid` intact if Layer 6 does not remove abilities.
    - Because Layer 5 runs *before* Layer 6 (CR 613.1e–f), a Layer 6 ability-removal effect without a color change (e.g., *Merfolk Trickster*) removes `:devoid` from `keywords`/`abilities` while leaving `colors: []` untouched — printed mana-cost colors are never restored.
    - If a devoid card has `:devoid` in a non-battlefield zone while `fast_path?(state)` is `false` and is not in `active_ids`, `working_or_fast_characteristics/3` delegates to `fast_characteristics/1`, which applies `apply_devoid_cda/2` and yields `colors: []`.

---

### 26.2 Landwalk (`kw:landwalk` — CR 702.14a–e, 509.1b, 613.1f)

- **State / Actions / Events / Replacements:**
  - `Preme.RuleEffects`: add `ignored_landwalks: MapSet.t(atom())` (default `MapSet.new()`) and `landwalk_ignored?(rules, kw)`.
  - No new actions, events, or replacements.
- **Keywords & Templates (11):**
  - 10 entries in `templates/keywords.yaml` (CR 702.14): `plainswalk`, `islandwalk`, `swampwalk`, `mountainwalk`, `forestwalk`, `artifact landwalk` (`:artifact_landwalk`), `nonbasic landwalk` (`:nonbasic_landwalk`), `legendary landwalk` (`:legendary_landwalk`), `snow forestwalk` (`:snow_forestwalk`), `snow swampwalk` (`:snow_swampwalk`). These flow automatically into Stage 1 keyword lines, `Slots` `:keyword`/`:keyword_list`, and Layer 6 grants.
  - `static_ignore_landwalk` in `templates/abilities.yaml`: `"Creatures with {kw:landwalk_keyword} can be blocked as though they didn't have {kw:landwalk_keyword}."` -> `:static` (`filter: {:player, :all}`, `modifications: [{:rule, {:ignore_landwalk, "$kw"}}]`).
    - New closed slot `:landwalk_keyword` in `Preme.Templates.Slots` (`plainswalk | islandwalk | swampwalk | mountainwalk | forestwalk`). Extend `Preme.Templates.Slots.parse_pattern/1` so repeating a named slot `{kw:kind}` in a pattern declares `:kw` once (satisfying D18 #5 / `Checker` with zero unused slots) while enforcing exact value equality across both occurrences on match.
- **Where it plugs in:**
  - `Preme.IR.Op` / `Preme.IR.Validator`: allow `{:rule, {:ignore_landwalk, kw}}` for the 5 basic landwalk atoms.
  - `Preme.Layers.evaluate_rule_effects/3`: handle `{:rule, {:ignore_landwalk, kw}}` by adding `kw` into `acc.ignored_landwalks`.
  - `Preme.Combat`: add a closed rules-defined `@landwalk_predicates` map:
    - Basic landwalks: `{:and, [:permanent, {:type, :land}, {:subtype, "Plains" | "Island" | "Swamp" | "Mountain" | "Forest"}]}`.
    - `:artifact_landwalk` => `{:and, [:permanent, {:type, :land}, {:type, :artifact}]}`.
    - `:nonbasic_landwalk` => `{:and, [:permanent, {:type, :land}, {:not, {:supertype, :basic}}]}`.
    - `:legendary_landwalk` => `{:and, [:permanent, {:type, :land}, {:supertype, :legendary}]}`.
    - `:snow_forestwalk` => `{:and, [:permanent, {:type, :land}, {:supertype, :snow}, {:subtype, "Forest"}]}`.
    - `:snow_swampwalk` => `{:and, [:permanent, {:type, :land}, {:supertype, :snow}, {:subtype, "Swamp"}]}`.
  - `Preme.Combat.validate_blocker_evasion/5` (CR 702.14b–e, CR 509.1b):
    - Determine defending player `def_pid = Map.get(state.combat.attacker_defenders, aid)` (works identically when attacking a player or planeswalker, CR 508.5).
    - For every `kw` in `attacker_chars.keywords` present in `@landwalk_predicates` where `not RuleEffects.landwalk_ignored?(rules, kw)`: check whether any live `:battlefield` permanent has effective `chars.controller_id == def_pid` and satisfies `Predicate.matches_object?(chars, pred, pred_ctx)` (evaluating effective Layer 4 types/supertypes/subtypes, e.g., a legendary creature turned into a Land by *Imprisoned in the Moon*). If so, reject with `{:error, {:blocked_by_landwalk, bid, aid, kw}}`.
    - Landwalk never inspects blocker's landwalk (CR 702.14d: does not cancel), multiple instances are redundant via `MapSet` (CR 702.14e), and because `validate_blocker_evasion/5` runs only during blocker declaration (CR 509.1b), gaining landwalk after blockers are declared never undoes an existing block (CR 506.4a). `can_legally_block_pair?/5` reuses `validate_blocker_evasion/5`, so CR 509.1c must-be-blocked requirements automatically respect landwalk.

---

### 26.3 Discard Costs on Activated Abilities (`cost_activated_discard` — CR 118.3, 113.6j, 113.6m, 602.2, 602.2b, 601.2h, 701.9a–c, 734.1)

- **State / Actions / Events / Replacements:**
  - Reuses existing `%Events.DiscardCard{player_id, object_id, reason, caused_by_controller_id}` and existing `:pay_cost_objects` (`cost_kind: :discard`) prompt. No new state fields or event structs added.
- **Templates / Slots (0 new YAML template IDs):**
  - Extends `Preme.Templates.Slots.parse_cost_element/1` inside `:cost_list` (reused by `activated_cost_colon`, `cycling_cost_ability`, `echo_cost_ability`, and Blood tokens):
    - `"Discard a card"` -> `{:discard, :card, 1}`
    - `"Discard {n:plural_number} cards"` -> `{:discard, :card, n}`
    - `"Discard a/an <filter> card"` -> `{:discard, pred, 1}` (closed filter table: card types, `nonland`, `noncreature`, `instant or sorcery`, `creature or land`, `artifact or creature`, `artifact or enchantment`, single leading color + non-color filter, bare colors, permanent/spell subtypes)
    - `"Discard {SELF}"` -> `{:discard, :self}`
    - `"Discard your hand"` -> `:discard_hand`
    - `"Discard a card at random"` / `"Discard {n:plural_number} cards at random"` -> `{:discard_random, :card, n}`
  - Note: `"Channel — "` ability-word prefix is already stripped by `Preme.Templates.AbilityWords` (CR 207.2c).
- **IR & Validator (`Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Templates.Loader`):**
  - Add `{:discard, Predicate.t(), pos_integer()}`, `{:discard, :self}`, `:discard_hand`, and `{:discard_random, Predicate.t(), pos_integer()}` to `cost_element()` and validate predicates/counts strictly.
- **Where it plugs in:**
  - `Preme.Characteristics`:
    - Update `cost_hand_disposition/1` to scan cost elements in order (mirroring `cost_graveyard_disposition/1`): `{:discard, :self}` appearing before any `{:return_to_hand, :self}` returns `:moves_self_out_of_hand`.
    - In `source_zones(%{kind: :activated} = ab, _opts)`, return `[:hand]` when `cost_hand_disposition(cost) == :moves_self_out_of_hand` (CR 113.6m — functions only in its owner's hand; refused from battlefield, graveyard, exile, or opponent's hand).
  - `Preme.Stack`, `Preme.CostSolver`, `Preme.LegalActions`, `Preme.PaymentPlanner`:
    - **Upfront & CR 601.2h re-validation (avoiding PIE finding #12):**
      - `{:discard, :self}`: requires `obj.zone == {:hand, player_id}` and at most one hand-leaving self cost; adds `obj.object_id` to `excluded_discard_oids` so a card cannot both discard itself and satisfy another discard cost in the same activation (CR 118.10).
      - `:discard_hand`: always payable, even with 0 cards in hand (CR 118.3, 701.9a).
      - `{:discard, pred, n}` and `{:discard_random, pred, n}`: collect matching cards in `{:hand, player_id}` excluding `excluded_discard_oids` and verify simultaneous satisfiability via `CostSolver.disjoint_assignable?/1` (both upfront in `check_non_mana_costs/6` and post-`:pay_mana` in `check_remaining_activation_interactive_costs/4`).
    - **Payment execution (CR 602.2b / 601.2h):**
      - Interactive `{:discard, pred, n}` prompts `:pay_cost_objects` (`cost_kind: :discard`, `candidates`, `count: n`, accepting `:cancel` for CR 734.1 rollback), validating distinctness and predicate match.
      - Non-interactive `{:discard, :self}` produces `%Events.DiscardCard{object_id: source_oid, ...}`; `:discard_hand` produces `%Events.DiscardCard{}` for every remaining card in `{:hand, player_id}` (0 events if empty); `{:discard_random, pred, n}` shuffles eligible candidates via `GameState.shuffle_list/2` (`state.rng`) and selects the first `n` with **no prompt** (CR 701.9b; marked non-reversible under CR 734.1).
      - Route all discard events through `EventPipeline.apply_all_and_continue/4` (so CR 616.1 discard replacements and discard triggers run before any player receives priority; `reason: :cycling` when `ability.cycling? == true`, else `reason: :cost`).
      - **CR 701.9c hidden-zone guard (on spells, activated abilities, and mana abilities, avoiding PIE finding #17):** after Stage 1 replacement planning, if any card discarded to pay a filtered discard cost (`Preme.Stack.filtered_discard_pred?/1`, i.e. `pred not in [:any, :card]`) has its destination replaced with a hidden zone (`{:library, _}` or `{:hand, _}`) without `reveal?: true`, its characteristics are undefined and cost payment is illegal — execute PREME's CR 734.1 rollback helper (`cancel_cast`, `cancel_ability_activation`, or `cancel_mana_ability`, which reverses only reversible actions and never silently undoes non-reversible mana abilities activated during CR 601.2g).
      - Mirror the same check/pay support in `activate_mana_ability` for any mana ability carrying a discard cost.

---

### 26.4 Predefined Tokens & Investigate (`predefined_tokens_extra` — CR 111.10c, 111.10e–h, 111.10t–x, 701.16a, 106.6)

- **Scope:** Adds the 10 CR 111.10 predefined tokens whose abilities compile in this wave — **Clue** (`:clue`, 111.10f), **Blood** (`:blood`, 111.10g), **Gold** (`:gold`, 111.10c), **Powerstone** (`:powerstone`, 111.10h), **Junk** (`:junk`, 111.10t), **Shard** (`:shard`, 111.10e), **Lander** (`:lander`, 111.10u), **Mutagen** (`:mutagen`, 111.10v), **Vibranium** (`:vibranium`, 111.10w), and **Heartwood** (`:heartwood`, 111.10x) — alongside existing `:treasure` and `:food`. Explicitly excludes Map (needs explore), Incubator (DFC token transform), and Role (CR 704.5y).
- **State / Actions / Events / Replacements:**
  - `state.predefined_tokens` automatically receives all 12 entries copied from `Preme.CardStore` at setup.
  - `%Events.Investigate{player_id, object_ids: []}`: provides a clean CR 701.16a event seam distinguishing investigating from direct Clue creation (ruling `21ebd210`), without triggering anything until investigate-trigger templates land.
  - `Preme.ManaPool.mana_restriction()`: add `{:forbid_spell, Predicate.t()}` (CR 106.6).
- **Templates & Slots (7 new in `templates/clauses.yaml` + `:predefined_token` slot extended):**
  - Extend `Preme.Templates.Slots` `@predefined_token_map` with `"Clue" => :clue`, `"Blood" => :blood`, `"Gold" => :gold`, `"Powerstone" => :powerstone`, `"Junk" => :junk`, `"Shard" => :shard`, `"Lander" => :lander`, `"Mutagen" => :mutagen`, `"Vibranium" => :vibranium`, `"Heartwood" => :heartwood` (automatically activating existing `create_predefined_token_*` templates).
  - 7 new clause templates:
    1. `investigate`: `"Investigate."` -> `{:investigate, :controller, 1}`
    2. `investigate_twice`: `"Investigate twice."` -> `{:investigate, :controller, 2}`
    3. `player_investigates`: `"{who:player_singular_subject} investigates."` -> `{:investigate, "$who", 1}`
    4. `create_tapped_predefined_token_singular`: `"Create {count:singular_one} tapped {token:predefined_token} token."` -> `{:create_token, :controller, {:predefined, "$token"}, "$count", %{tapped?: true}}`
    5. `create_tapped_predefined_token_plural`: `"Create {count:plural_number} tapped {token:predefined_token} tokens."` -> `{:create_token, :controller, {:predefined, "$token"}, "$count", %{tapped?: true}}`
    6. `player_singular_create_predefined_token_singular`: `"{who:player_singular_subject} creates {count:singular_one} {token:predefined_token} token."` -> `{:create_token, "$who", {:predefined, "$token"}, "$count"}`
    7. `add_mana_forbid_nonartifact_spell`: `[mana with a spending exclusion {mana:mana_symbols}]` -> `{:add_mana, "$mana", 1, %{only_for: {:forbid_spell, {:not, {:type, :artifact}}}}}`
- **Where it plugs in:**
  - `Preme.CardStore.maybe_index_predefined_token/2` (**avoiding the colorless-artifact trap**): replace the hardcoded `types: [:artifact], colors: []` clause with a closed CR 111.10 `@predefined_token_specs` table keyed by subtype name specifying `{kind, expected_types, expected_colors}` (e.g., `"Shard" => {:shard, [:enchantment], []}`, `"Heartwood" => {:heartwood, [:artifact], [:red, :green]}`, and the remaining 10 as `{kind, [:artifact], []}`). Match `layout: "token", supported?: true, supertypes: [], subtypes: [subtype], abilities: [_ | _]` with `defn.name == subtype <> " Token"`, `defn.types == expected_types`, and `Enum.sort(defn.colors) == Enum.sort(expected_colors)`. (All 10 subtypes are already classified in `Preme.Subtypes` under `@artifact_types` / `@enchantment_types`, so CR 205.1a type-stripping and CR 205.3e/g/h/m checks already hold.)
  - `Preme.ManaPool.restriction_allows?/2` (**avoiding the Powerstone/Vibranium restriction trap**): add explicit clauses for `{:forbid_spell, spell_pred}` *before* the generic predicate clause:
    - When `spend_context` is `%{kind: :spell, chars: %{} = chars} = ctx`: return `not Predicate.matches_object?(chars, Predicate.normalize(spell_pred), pred_ctx)`.
    - For **every** non-`:spell` context (`%{kind: :ability, ...}`, `%{kind: :optional_cost, ...}`, `nil`): return **`true`**.
    - Consequently, Powerstone `{C}`, Vibranium `{C}`, and *Hydraulic Helper* `{U}` are rejected ONLY when casting a nonartifact spell, and are freely spendable on artifact spells, activated abilities of any permanent (including nonartifact creatures and equip), and optional resolution costs (ward, echo, *Mentor of the Meek*).
  - `Preme.IR.Op` / `Preme.IR.Validator` / `Preme.Templates.Loader` / `Preme.Effects.VM`:
    - Add `{:forbid_spell, pred}` to `Validator.validate_mana_restriction/2`, `Loader.decode_mana_restriction_ir/1`, and `VM.resolve_mana_restriction/3` (matching existing `:only_for` mana restriction plumbing).
    - Accept all 12 predefined token atoms and `%{tapped?: true}` on `{:create_token, who, {:predefined, kind}, count, opts}`, setting `enters_tapped?: true` on `%Events.CreateToken{}`.
    - Add `{:investigate, player_subj, count}` op: resolves live players in APNAP order and executes `count` sequential `EventPipeline.apply_all_and_continue/4` passes, each pass creating one Clue token (`%Events.CreateToken{controller_id: pid, token_def: state.predefined_tokens[:clue], amount: 1}`) **simultaneously across all resolved players** (CR 101.4 / D17, avoiding PIE finding #6), followed by `%Events.Investigate{player_id: pid, object_ids: created_oids}` per player — so `"Investigate twice."` performs two distinct investigate actions (CR 701.16a).
    - Verify `Preme.PaymentPlanner` and `Preme.Stack` pass `%{kind: :ability, chars: source_chars}` for activated abilities and `%{kind: :optional_cost, chars: nil}` for optional costs so restricted mana usability is consistent everywhere.

---

### 26.5 Cycling and Typecycling (`kw:cycling` — CR 702.29a–f, 602.2, 603.2, 603.3, 614.6, 701.9a, 701.20a, 701.23a–b, 118.7a)

- **State / Actions / Events / Replacements:**
  - `Preme.Events.CardCycled`: `%Events.CardCycled{player_id, object_id, new_object_id, entity_id, cycle_number}` — emitted automatically in `Preme.EventPipeline` Stage 2 immediately after a `%Events.DiscardCard{reason: :cycling}` executes (carrying the post-replacement `new_object_id` and `entity_id`, so graveyard-to-exile replacements like *Dryad Militant* remain completely accurate).
  - `Preme.TurnHistory`: add `cards_cycled: %{optional(Player.id()) => non_neg_integer()}` with `record_cycle/2` and `cards_cycled/2` (mirroring `cards_drawn` / `life_gain_events`), stamping `cycle_number` on `%Events.CardCycled{}` so `"for the first time each turn"` checks `cycle_number == 1`.
  - `Preme.RuleEffects`: add `cant_cycle: MapSet.t(Player.id())` (default `MapSet.new()`, per-player per D17) and `cycling_cost_reductions: [%{controller_id: Player.id(), mana: ManaCost.normalized()}]` (default `[]`), with helpers `cant_cycle?(rules, pid)` and `cycling_cost_reduction_for(rules, pid)`.
- **Templates & Slots (12 new; `typecycling_pair` deferred, `trigger_you_cycle_or_discard_card` already on main line):**
  - New slots in `Preme.Templates.Slots`:
    - `:cycling_mana_cost`: canonical non-empty mana cost accepted by `ManaCost.parse/1` including 2-color hybrids (`{W/U}..{G/U}`), rejecting `{0}` and `{X}`.
    - `:cycling_type`: `"Basic land"` -> `{:and, [:card, {:supertype, :basic}, {:type, :land}]}`, capitalized card types (`"Artifact"`, `"Battle"`, `"Creature"`, `"Enchantment"`, `"Instant"`, `"Kindred"`, `"Land"`, `"Planeswalker"`, `"Sorcery"`) -> `{:and, [:card, {:type, t}]}`, and permanent/spell subtypes (`Subtypes.permanent_subtype?/1` or `Subtypes.spell_subtype?/1`, covering basic land subtypes and CR 205.3m creature subtypes) -> `{:and, [:card, {:subtype, st}]}`.
    - Extend `:card_filter` with `"creature" => {:type, :creature}` (and `"land" => {:type, :land}` if absent).
  - 6 templates in `templates/abilities.yaml`:
    1. `cycling_ability`: `"Cycling {cost:cycling_mana_cost}"` -> `:activated` (`cycling?: true`, `source_zones: [:hand]`, `cost: [{:mana, "$cost"}, {:discard, :self}]`, `effect: {:draw_cards, :controller, 1}`).
    2. `cycling_cost_ability`: `"Cycling—{costs:cost_list}."` -> `:activated` (`cycling?: true`, `source_zones: [:hand]`, `cost: "$costs" ++ [{:discard, :self}]`, `effect: {:draw_cards, :controller, 1}`).
    3. `typecycling_ability`: `"{kind:cycling_type}cycling {cost:mana_cost}"` -> `:activated` (`cycling?: true`, `typecycling?: true`, `source_zones: [:hand]`, `cost: [{:mana, "$cost"}, {:discard, :self}]`, `effect: {:search_library, :controller, "$kind", %{max: 1, destination: :hand, reveal?: true, shuffle?: true}}`).
    4. `static_cycling_cost_reduction`: `"Cycling abilities you activate cost {cost:mana_cost} less to activate."` -> `:static` (`filter: {:player, :you}`, `modifications: [{:rule, {:cycling_cost_reduction, "$cost"}}]`).
    5. `static_hand_cards_have_cycling`: `"Each {filter:card_filter} card in your hand has cycling {cost:mana_cost}."` -> `:static` (`filter: {:and, [{:in_zone, :your_hand}, "$filter"]}`, `modifications: [{:layer6, {:grant_ability, %{kind: :activated, cycling?: true, source_zones: [:hand], cost: [{:mana, "$cost"}, {:discard, :self}], effect: {:draw_cards, :controller, 1}}}}]`).
    6. `static_players_cant_cycle`: `"<cycling prohibition>"` -> `:static` (`filter: {:player, :all}`, `modifications: [{:rule, :cant_cycle}]`).
  - 6 new trigger prefixes in `templates/prefixes.yaml`:
    7. `trigger_self_cycled`: `"When you cycle {SELF}, "` -> `event: :cycled, filter: :self, source_zones: @all_zone_kinds` (CR 702.29c).
    8. `trigger_you_cycle_card`: `"Whenever you cycle a card, "` -> `event: :cycled, filter: :controller, source_zones: [:battlefield]`.
    9. `trigger_you_cycle_another_card`: `"Whenever you cycle another card, "` -> `event: :cycled, filter: :controller, other_card?: true, source_zones: [:battlefield]`.
    10. `trigger_you_cycle_another_card_first_time`: `[first other cycling event this turn]` -> `event: :cycled, filter: :controller, other_card?: true, first_time_each_turn?: true, condition: nil, source_zones: [:battlefield]` (trigger-time-only once-per-turn check, not an intervening-`if` per CR 603.4).
    11. `trigger_player_cycles_card`: `"Whenever a player cycles a card, "` -> `event: :cycled, filter: :any, source_zones: [:battlefield]`.
    12. `trigger_you_cycle_or_discard_another_card`: `"Whenever you cycle or discard another card, "` -> `event: :discards_card, filter: :controller, other_card?: true, source_zones: [:battlefield]`.
- **Where it plugs in:**
  - `Preme.Predicate`, `Preme.IR.Validator`, `Preme.Templates.Loader`: add `{:in_zone, :your_hand}` (`obj.zone == {:hand, ctx.controller_id}`) alongside existing `{:in_zone, :your_graveyard}`, and allow `other_card?: boolean()` on `:triggered` abilities.
  - `Preme.Layers`:
    - `ability_keywords(%{kind: :activated, cycling?: true})` returns `MapSet.new([:cycling])` — retaining `:cycling` in all zones (CR 702.29b), covering typecycling for CR 702.29f `"with cycling"` queries, and reflecting Layer 6 hand-card grants (e.g., *Rhet-Tomb Mystic*).
    - Ensure `any_off_board_filter_effect?/1` treats `{:in_zone, :your_hand}` as an off-board filter so Layer 6 evaluates cards in `{:hand, pid}` when *Rhet-Tomb Mystic* is on `:battlefield`.
    - Populate `RuleEffects.cant_cycle` (unioning resolved player IDs) and `RuleEffects.cycling_cost_reductions` in `evaluate_rule_effects/3`.
  - `Preme.Stack`, `Preme.LegalActions`, `Preme.PaymentPlanner`:
    - Gate activation of `cycling?: true` abilities on `not RuleEffects.cant_cycle?(rules, player_id)` (CR 702.29f, 101.2; stops both cycling and typecycling, including non-mana cycling).
    - Apply controller's `RuleEffects.cycling_cost_reductions` to the cycling mana cost via `CostModifiers.subtract_mana(mana_cost, delta, false)` (generic-only reduction, CR 118.7a, CR 601.2f; does not reduce colored mana or life costs).
    - Ensure hybrid mana costs in `cycling_mana_cost` (e.g., `{B/R}`) work through `activate_non_mana_ability`'s hybrid/mana payment path (reusing `ManaPool` hybrid expansion / `:choose_hybrid`).
    - When committing `{:discard, :self}` for a `cycling?: true` ability, emit `%Events.DiscardCard{player_id: player_id, object_id: source_oid, reason: :cycling, caused_by_controller_id: player_id}`.
  - `Preme.EventPipeline`: when `%Events.DiscardCard{reason: :cycling}` executes its `MoveZone` and succeeds, increment `TurnHistory.record_cycle(history, pid)` and append `%Events.CardCycled{player_id: pid, object_id: oid, new_object_id: moved.new_object_id, entity_id: moved.entity_id, cycle_number: n}` to the executed event stream.
  - `Preme.Triggers`:
    - Match `:cycled` against `%Events.CardCycled{}` in the post-event pass:
      - For `filter: :self` (CR 702.29c): inspect `after_state.objects[ev.new_object_id]` regardless of its destination zone (`:graveyard`, `:exile`, `:library`, etc.) — using `after_state.lki[ev.object_id]` as fallback if needed — with trigger `controller_id: ev.player_id` (CR 603.3a / 702.29c).
      - For battlefield observers (`:controller`, `:any`): when `other_card?: true` is set (on either `:cycled` or `:discards_card`), require `ev.entity_id != source_obj.entity_id` (and `source_oid not in [ev.object_id, ev.new_object_id]`); in `Triggers.first_time_ok?/4`, check `ev.cycle_number == 1` when `first_time_each_turn?: true` on `%Events.CardCycled{}`.
    - **CR 702.29d deduplication by construction:** Both `trigger_you_cycle_or_discard_card` (Batch O) and `trigger_you_cycle_or_discard_another_card` listen **only** to `:discards_card` (`%Events.DiscardCard{}`). Because cycling emits one `%Events.DiscardCard{reason: :cycling}` and one `%Events.CardCycled{}`, `:discards_card` triggers fire **once** on cycling and once on normal discard, while `:cycled` triggers fire **only** on cycling/typecycling and never on normal discard.

---

### 26.6 Echo (`kw:echo` — CR 702.30a–b, 603.4, 118.3, 118.12, 118.12a, 503.1a, 608.2h, 701.21a, 725.1b)

- **State / Actions / Events / Replacements (**avoiding the echo control-tracking & Time Stop / LKI traps**):**
  - `%Preme.Player{}`: add `upkeeps_begun: non_neg_integer()` (default `0`; initialized to `1` in `Engine.from_setup/2` for mid-game setups, `0` for `:pregame`/`:start`).
  - `%Preme.GameObject{}` and `%Preme.LKI{}`: add `control_acquired_at_upkeep: %{optional(Player.id()) => non_neg_integer()}` (default `%{}`; reset to `%{}` on zone change via `GameObject.reset_for_zone/3`, never copied onto token copies per CR 707.2).
  - No new actions, events, or replacements.
- **How `upkeeps_begun` + per-player `control_acquired_at_upkeep` solves every echo edge case cleanly (D17):**
  1. **Entering `:battlefield` (`MoveZone` / `CreateToken`):** sets `control_acquired_at_upkeep: %{ctrl => state.players[ctrl].upkeeps_begun}`.
  2. **Control changes (`EventPipeline` executing `%Events.ControlChanged{object_id: oid, to: new_ctrl}`, detected by `Preme.Layers.ControlReconciler`):** updates via `Map.put(obj.control_acquired_at_upkeep, new_ctrl, state.players[new_ctrl].upkeeps_begun)` — handling permanent steals (*Confiscate*), temporary steals returning at cleanup (*Involuntary Employment*), and in-response steals while an echo trigger is on the stack without erasing the prior controller's entry.
  3. **Upkeep entry (`EventPipeline` Stage 2 executing `%Events.StepChanged{step: :upkeep}`):** increments `state.players[active_player_id].upkeeps_begun` from `U - 1` to `U` **before** Stage 3 (`Triggers.collect`) collects beginning-of-upkeep triggers.
  4. **Intervening-`if` condition `:came_under_control_since_last_upkeep` (CR 702.30a, CR 603.4, CR 608.2h, CR 118.12a, CR 701.21a):**
     - Looks up `acq_u = Map.get(map, ctrl)` on the live object (falling back to `state.lki[source_oid] || sd.source_lki` if the source left `:battlefield` before resolution) and evaluates `is_integer(acq_u) and acq_u >= state.players[ctrl].upkeeps_begun - 1`.
     - **First upkeep after entry/steal (`acq_u == U - 1`):** `U - 1 >= U - 1` -> **`true`** both at trigger time and on resolution during upkeep `U` (even if bounced, destroyed, or stolen in response!). If stolen in response, the trigger still resolves and offers the optional cost; declining does nothing because `ctrl` no longer controls the permanent (CR 701.21a).
     - **Subsequent upkeep (`upkeeps_begun == U + 1`):** `U - 1 >= U` -> **`false`** — does NOT retrigger, even if the first echo trigger was exiled from the stack by *Time Stop* (CR 725.1b).
     - **Flashed in during upkeep `U`:** stamped `%{ctrl => U}` after upkeep `U` began; does not retroactively trigger in upkeep `U`, and on upkeep `U + 1` satisfies `U >= (U + 1) - 1` -> **`true`**.
     - **Scenario setup (`Engine.from_setup/2`):** mid-game setups initialize `upkeeps_begun: 1` for all players and stamp battlefield permanents with `%{controller_id => 0}` by default (already controlled before last upkeep), or `%{controller_id => 1}` when `sick: true`.
- **Templates (2 in `templates/abilities.yaml`):**
  1. `echo_ability`: `"Echo {cost:mana_cost}"` -> `:triggered` (`echo?: true`, `event: {:step_begins, :upkeep}`, `filter: :controller`, `source_zones: [:battlefield]`, `condition: :came_under_control_since_last_upkeep`, `effect: {:may_pay_cost, :controller, [{:mana, "$cost"}], %{if_paid: nil, if_not_paid: {:sacrifice, :self}}}`).
  2. `echo_cost_ability`: `"Echo—{costs:cost_list}."` -> `:triggered` (`echo?: true`, `event: {:step_begins, :upkeep}`, `filter: :controller`, `source_zones: [:battlefield]`, `condition: :came_under_control_since_last_upkeep`, `effect: {:may_pay_cost, :controller, "$costs", %{if_paid: nil, if_not_paid: {:sacrifice, :self}}}`).
- **Where it plugs in:**
  - `Preme.Layers.ability_keywords/1`: `%{kind: :triggered, echo?: true}` -> `MapSet.new([:echo])`.
  - `Preme.Triggers` & `Preme.IR.Eval`: support `:came_under_control_since_last_upkeep` at both trigger time and CR 603.4 resolution re-check (with LKI fallback when the permanent left `:battlefield`).
  - `Preme.Effects.VM`: reuses existing `{:may_pay_cost, :controller, costs, %{if_paid: nil, if_not_paid: {:sacrifice, :self}}}` (`start_optional_mana_life_cost`, `start_optional_discard_cost` emitting `:discard` with `optional?: true`, and `start_optional_sacrifice_cost` emitting `:sacrifice_objects` with `optional?: true`). When the permanent left `:battlefield` before resolution, the player still gets the optional choice to pay or decline (CR 118.12a), and declining runs `{:sacrifice, :self}` as a no-op; when the player cannot pay (empty hand, too few lands, insufficient mana), declining sacrifices the permanent even if indestructible (CR 701.21a, 702.12b).

---

### 26.7 Unearth (`kw:unearth` — CR 702.84a, 602.2, 602.5d, 603.7a–e, 614.1a, 614.6, 614.7, 400.7, 700.4, 707.2)

- **State / Actions / Events / Replacements:**
  - `%Preme.GameObject{}`: add `unearthed?: boolean()` (default `false`; reset to `false` on every zone change in `GameObject.reset_for_zone/3` unless `unearthed?: true` is explicitly passed on `:battlefield` entry; never copied onto token copies per CR 707.2).
  - `%Preme.Events.MoveZone{}`: add `unearthed?: false` so Stage 2 stamps `unearthed?: true` on the new battlefield `%GameObject{}`.
  - Rules-defined replacement `{:rule, :unearth}` in `Preme.Replacements.own_candidates/3` (mirroring `{:rule, :flashback}`): applies to `:zone_move` when `obj.zone == :battlefield and obj.unearthed? and to_zone != :exile` with `modification: {:redirect, :exile}`.
    - **Avoids the unearth blink trap:** checking `to_zone != :exile` ensures an effect already exiling the permanent (e.g., *Prayer of Binding* or exile-and-return blink) is NOT replaced (CR 614.7), preserving linked-exile tracking so it returns as a fresh object with `unearthed?: false`, no haste, and no unearth replacement.
    - **Not an ability on the permanent (CR 702.84a):** reads `obj.unearthed?` directly (never `chars.abilities`), so removing all abilities via *Eaten by Piranhas* still exiles it on leaving or at the end step.
- **Templates & Slots (2 in `templates/abilities.yaml`):**
  - New closed slot `:gy_unearth_filter` in `Preme.Templates.Slots`: `"creature"` -> `{:type, :creature}`, `"artifact"` -> `{:type, :artifact}`, `"artifact creature"` -> `{:and, [{:type, :artifact}, {:type, :creature}]}`, `"nonland"` -> `{:not, {:type, :land}}`.
  1. `unearth_ability`: `"Unearth {cost:mana_cost}"` -> `:activated` (`unearth?: true`, `source_zones: [:graveyard]`, `timing: :sorcery`, `cost: [{:mana, "$cost"}]`, `effect: {:unearth_return, :self}`).
  2. `static_gy_cards_have_unearth`: `"Each {filter:gy_unearth_filter} card in your graveyard has unearth {cost:mana_cost}."` -> `:static` (`filter: {:and, [{:in_zone, :your_graveyard}, "$filter"]}`, `modifications: [{:layer6, {:grant_ability, %{kind: :activated, unearth?: true, source_zones: [:graveyard], timing: :sorcery, cost: [{:mana, "$cost"}], effect: {:unearth_return, :self}}}}]`).
- **Where it plugs in:**
  - `Preme.Layers`: `ability_keywords(%{kind: :activated, unearth?: true})` -> `MapSet.new([:unearth])`; `any_off_board_filter_effect?/1` includes `{:in_zone, :your_graveyard}` for Layer 6 graveyard grants (*Sedris, the Traitor King*).
  - `Preme.Characteristics`: `source_zones(%{kind: :activated, unearth?: true})` -> `[:graveyard]`.
  - `Preme.Stack`: activates only from `{:graveyard, player_id}` at sorcery speed (`timing: :sorcery`, CR 602.5d, 307.1), respects *Sorcerous Spyglass*, puts an activated ability (not a spell) on `:stack`.
  - `Preme.IR.Op` / `Preme.IR.Validator` / `Preme.Effects.VM`: add `{:unearth_return, :self}`:
    1. Check that `source_oid` is still live in `{:graveyard, owner_id}`; if not (e.g., exiled by *Scavenging Ooze* in response), resolve and do nothing (CR 400.7, 609.3).
    2. Move `source_oid` to `:battlefield` under `controller_id` via `%Events.MoveZone{object_id: source_oid, to: :battlefield, controller_id: controller_id, reason: :unearth, unearthed?: true}` (running ETB replacements and triggering ETB abilities).
    3. In the post-move continuation (if `new_oid` landed on `:battlefield`):
       - Register a permanent Layer 6 `%ContinuousEffect{duration: :permanent, affected_object_ids: MapSet.new([new_oid]), modifications: [{:layer6, {:grant_keyword, :haste}}]}` (CR 702.84a — timestamped at entry so a later *Eaten by Piranhas* strips `:haste`).
       - Register a one-shot `%DelayedTrigger{event: {:step_begins, :end_step}, filter: :any, once?: true, expires: :never, tracked_object_ids: [new_oid], source_object_id: source_oid, source_entity_id: source_entity_id, source_name: source_name, line: line, effect: {:move_zone, {:tracked, 0}, :exile}}` (CR 603.7a–e).
  - `Preme.Triggers`: ensure `{:step_begins, :end_step}` delayed triggers with `filter: :any` fire at the beginning of **the next end step of any player** (including an opponent's end step if the controller's end step was skipped by *Time Stop*), and fire once even if `new_oid` already left the battlefield (CR 603.7b–c — resolving as a no-op if `new_oid` is no longer live on `:battlefield`, without touching any new blinked object).

---

### 26.8 Regeneration (`action_regenerate` — CR 701.19a, 701.19c, 614.8, 506.4, 509.1h, 514.2, 704.5f–h, 101.2)

- **State / Actions / Events / Replacements:**
  - `%Preme.ReplacementEffect{}`: add `one_shot?: boolean()` (default `false`).
  - `%Preme.Events.DestroyPermanent{}`: add `cant_be_regenerated?: boolean()` (default `false`).
  - New event `%Preme.Events.RegeneratePermanent{object_id, shield_effect_id, controller_id}` executed in Stage 2 when a regeneration shield replaces destruction.
  - `%Preme.RuleEffects{}`: add `cant_be_regenerated: MapSet.t(GameObject.object_id())` (default `MapSet.new()`) and `cant_be_regenerated?(rules, oid)`.
- **Templates (5 in `templates/clauses.yaml`):**
  1. `regenerate_object`: `"Regenerate {target:object_subject}."` -> `{:regenerate, "$target"}`
  2. `regenerate_mass`: `"Regenerate {target:mass_object_subject}."` -> `{:regenerate, "$target"}`
  3. `destroy_permanent_cant_regenerate`: `"Destroy {target:object_subject}. It can't be regenerated."` -> `{:destroy, "$target", %{cant_be_regenerated?: true}}`
  4. `destroy_mass_cant_regenerate`: `"Destroy {target:mass_object_subject}. They can't be regenerated."` -> `{:destroy, "$target", %{cant_be_regenerated?: true}}`
  5. `cant_be_regenerated_duration`: `"{target:object_subject} can't be regenerated this turn."` -> `{:register_effect, :continuous, %{filter: "$target", duration: :until_end_of_turn, modifications: [{:rule, :cant_be_regenerated}]}}`
- **Where it plugs in:**
  - `Preme.IR.Op` / `Preme.IR.Validator`: add `{:regenerate, subject_expr}`, `{:destroy, subject_expr, %{cant_be_regenerated?: boolean()}}`, and `{:rule, :cant_be_regenerated}`.
  - `Preme.Effects.VM`:
    - `{:regenerate, subj}`: resolves live `:battlefield` `object_id`s and emits one `%Events.RegisterReplacementEffect{}` per permanent with `%ReplacementEffect{kind: :replacement, duration: :until_end_of_turn, one_shot?: true, affected_object_ids: MapSet.new([oid]), pattern: {:destroy, :affected}, modification: :regenerate, text: "Regeneration shield"}`. Always legal even when `cant_be_regenerated` holds (CR 701.19c).
    - `{:destroy, subj, opts}`: emits `%Events.DestroyPermanent{object_id: oid, reason: :effect, cant_be_regenerated?: Map.get(opts, :cant_be_regenerated?, false)}`.
  - `Preme.Layers.evaluate_rule_effects/3`: union affected `oids` for `{:rule, :cant_be_regenerated}` into `acc.cant_be_regenerated`.
  - `Preme.Replacements` (two-phase `:destroy` lowering mirroring `CreateToken`'s `:outer -> :enter`):
    1. In `lower/3` for `%Events.DestroyPermanent{object_id: oid} = ev`: if off-battlefield or `:indestructible` (CR 702.12b / 614.17c), drop (`{[], :dropped}`) without consuming any shield. Otherwise create a `phase: :destroy` sub-event (`classify` -> `:destroy`).
    2. Thread `consumed_shields: MapSet.t(pos_integer())` through `plan`, `process_item`, `continue_item`, `loop`, and paused `{:choose, ...}` continuation state so one shield can never be consumed twice in a single batch even across replacement-order pauses.
    3. Match `{:destroy, :affected}` (`modification: :regenerate`) iff `oid in cand.affected`, `shield_id not in consumed_shields`, `ev.cant_be_regenerated? != true`, and `not RuleEffects.cant_be_regenerated?(rules, oid)` (CR 701.19c, 101.2). Multiple regeneration shields share identical `text` and `modification: :regenerate`, so CR 616.1 interchangeability applies the earliest shield automatically without spurious prompts.
    4. Applying `:regenerate` records `shield_id` in `consumed_shields` and finishes the sub-event as `{:final, [%Events.RegeneratePermanent{object_id: oid, shield_effect_id: shield_id, controller_id: perm_ctrl}]}`.
    5. If `phase: :destroy` finishes without replacement (`finish_sub` for `:destroy`), expand into `%Events.MoveZone{object_id: oid, to: {:graveyard, owner}, reason: ev.reason || :destroy}` wrapped for `{:compound, ev}` so `:zone_move` replacements (e.g., Unearth, *Dryad Militant*) run normally.
  - `Preme.EventPipeline`:
    - Stage 2 `execute(state, %Events.RegeneratePermanent{object_id: oid, shield_effect_id: sid})`: removes `sid` from `state.replacement_effects`; if `oid` is on `:battlefield`, clears `damage_marked: 0` and `damaged_by_deathtouch?: false`, sets `tapped?: true` (emitting `%Events.TapPermanent{object_id: oid, player_id: ctrl, changed?: true}` **only** when `not was_tapped`, matching `EventPipeline.execute(%Events.TapPermanent{})` so already-tapped regenerations emit no spurious `:tap_permanent` event), removes `oid` from `state.combat` via `CombatState.remove_from_combat/2` (preserving `blocked_attackers` per CR 506.4 / 509.1h), and leaves `oid` on `:battlefield` as the same object with counters and Auras intact.
    - Cleanup (`ExpireContinuousEffects{duration: :until_end_of_turn}`) already removes unused `:until_end_of_turn` replacement effects (CR 514.2).
  - `Preme.SBA`: `704.5g` (lethal damage) and `704.5h` (deathtouch) already emit `%Events.DestroyPermanent{}`, whereas `704.5f` (0 toughness), sacrifice, and exile emit `MoveZone` directly — so regeneration automatically replaces ONLY destruction and never 0-toughness, sacrifice, or exile (CR 701.8b). Combat damage triggers fire before SBAs run (CR 614.8).

---

### 26.9 Protection from a Quality or Chosen Color (`grant_protection_dynamic` — CR 702.16a–h, m–n, 704.5m–n, 105.4, 109.2, 303.4f, 608.2b, 615.12)

- **Unified Protection Representation & CR 702.16n Scoping (**avoiding the Aura exemption trap**):**
  - `Characteristics.keywords` carries protection entries in three closed shapes:
    - `{:protection, :everything}` — unchanged for *Progenitus* (CR 702.16j, preserving Foundations fingerprints).
    - `{:protection, pred}` — standard protection from quality predicate `pred` (CR 702.16a).
    - `{:protection, pred, {:exempt, aura_oid}}` — CR 702.16n `"This effect doesn't remove {SELF}"` protection granted by Aura `aura_oid`.
  - Shared helper `Preme.Characteristics.protected_from?(target_chars_or_keywords, source_obj, source_chars, opts \\ [])`:
    - Iterates over protection entries in `keywords`:
      - `{:protection, :everything}` -> `true` (never exempt).
      - `{:protection, pred}` -> `matches_protection_quality?(pred, source_obj, source_chars)` (never exempt).
      - `{:protection, pred, {:exempt, exempt_oid}}` -> returns `false` **only** when `Keyword.get(opts, :attachment_source_id) == exempt_oid`; otherwise evaluates `matches_protection_quality?(pred, source_obj, source_chars)`.
    - Consequently, an Aura with `"This effect doesn't remove {SELF}"` stays attached while other Auras of that quality go to the graveyard (CR 702.16c, 704.5m), AND a separate protection instance of the same quality from another source (lacking `{:exempt, aura_oid}`) still detaches that Aura (CR 702.16n).
    - **CR 702.16a exception to CR 109.2:** `matches_protection_quality?/3` evaluates `Predicate.matches_object?(source_chars, Predicate.normalize(pred), pred_ctx)` across **any** zone (battlefield, stack, graveyard, exile, hand, or LKI snapshot), never implicitly requiring `:permanent` / `:battlefield` — so protection from creatures stops graveyard creature abilities (*Rubblebelt Maverick*), protection from Goblins stops Goblin spells (*Tarfire*) and abilities, and protection from instant/sorcery spells (`{:and, [:spell, {:type, :instant}]}`) stops spells on `:stack` without blocking creature abilities.
- **State / Actions / Events / Replacements:**
  - Reuses existing `:choose_color` prompt (CR 105.4: `[:white, :blue, :black, :red, :green]`, rejecting `:colorless`, `:multicolored`, `:gold`), existing `obj.choices[:color]` (`as_enters_choose`), existing `RuleEffects.player_keywords`, and existing `:prevention` damage replacement hook. No new state fields or event structs added.
- **Templates & Slots (8 new; `grant_protection_colorless_or_color_choice_duration` deferred):**
  - New slot `:protection_quality_list` in `Preme.Templates.Slots` (used by Stage 1 parameterized keywords, `:keyword_list`, and Aura protection templates):
    - Single qualities: CR 105.1 colors (`white | blue | black | red | green`), plural card types (`artifacts | battles | creatures | enchantments | instants | kindred | lands | planeswalkers | sorceries`), spell qualities (`spells | instant spells | sorcery spells | creature spells | artifact spells | enchantment spells | planeswalker spells | noncreature spells | colored spells | colorless spells | monocolored spells | multicolored spells | <color> spells | instant and sorcery spells`), compound/type qualities (`artifact creatures | legendary creatures | snow permanents | tokens`), plural permanent subtypes via `Subtypes.singularize_permanent_subtype/1` plus spell subtypes (`"Arcane"`), color-count qualities (`colored | colorless | monocolored | multicolored`), and `"each color"` / `"all colors"` (expanding per CR 702.16h into all 5 color predicates).
    - CR 702.16g conjunctions `"{q1} and from {q2}"` and `"{q1}, from {q2}, and from {q3}"` expand into separate `{:protection, pred}` entries.
    - `"everything"` is explicitly excluded from `:protection_quality_list` so `"protection from everything"` remains unambiguously matched by `"keyword:protection_from_everything"` (keeping Foundations *Progenitus* unchanged).
    - **Protection-aware keyword tokenization (`Matcher` Stage 1 & `Slots` `:keyword_list`):** both `Matcher.split_or_empty_token/1` and `Slots.parse_value(:keyword_list, ...)` must keep `", from ..."` and `" and from ..."` attached to a preceding `"protection from ..."` token instead of splitting them into separate keywords; `Slots.slot_regex_fragment(:keyword_list, ...)` must match parameterized `"protection from ..."` phrases alongside plain keywords; and `Slots.parse_nested_or_plain_with_trace(:keyword_list, ...)` must map tuple keywords (`{:protection, :everything}` -> `"keyword:protection_from_everything"`, `{:protection, _}` -> `"keyword:protection_from"`, `{:hexproof_from, _}` -> `"keyword:hexproof_from"`, `{:ward, _}` -> `"keyword:ward"`) to their parameterized template IDs rather than string-interpolating them.
  - 8 templates:
    1. `keyword:protection_from` (Stage 1 parameterized keyword + `:keyword_list`): `"protection from {qual:protection_quality_list}"`.
    2. `grant_protection_color_choice_duration` (`clauses.yaml`): `"{target:object_subject} gains protection from the color of your choice {dur:duration}."` -> `{:choose_color_and_grant_protection, "$target", "$dur"}`.
    3. `choose_color_plural_protection_duration` (`clauses.yaml`): `"Choose a color. {target:plural_object_subject} gain protection from the chosen color {dur:duration}."` -> `{:choose_color_and_grant_protection, "$target", "$dur"}`.
    4. `static_singular_protection_chosen_color` (`abilities.yaml`): `"{target:static_singular} has protection from the chosen color."` -> `{:layer6, {:grant_protection_chosen_color, %{}}}`.
    5. `static_plural_protection_chosen_color` (`abilities.yaml`): `"{target:static_plural} have protection from the chosen color."` -> `{:layer6, {:grant_protection_chosen_color, %{}}}`.
    6. `static_singular_protection_no_remove_self` (`abilities.yaml`): `"{target:static_singular} has protection from {qual:protection_quality_list}. This effect doesn't remove {SELF}."` -> `{:layer6, {:grant_protection, "$qual", %{exempt_self?: true}}}`.
    7. `static_singular_protection_chosen_color_no_remove_self` (`abilities.yaml`): `[protection based on color choice {target:static_singular}]` -> `{:layer6, {:grant_protection_chosen_color, %{exempt_self?: true}}}`.
    8. `static_singular_pt_protection_no_remove_self` (`abilities.yaml`): `"{target:static_singular} gets {pt:pt_mod} and has protection from {qual:protection_quality_list}. This effect doesn't remove {SELF}."` -> `[{:layer7c, {:modify_pt, "$pt"}}, {:layer6, {:grant_protection, "$qual", %{exempt_self?: true}}}]`.
- **Where it plugs in (all four DEBT pillars + player protection):**
  - **(D) Damage (`Preme.Replacements.own_candidates/3` for `:damage`, CR 702.16e, 615.12):** generalize `{:protection, :everything}` to check `Characteristics.protected_from?(target_chars, src_obj, src_chars)` (resolving `src_obj`/`src_chars` from live `state.objects` with `state.lki[source_id]` fallback) for both `{:object, oid}` on `:battlefield` and `{:player, pid}` (via `RuleEffects.player_keywords[pid]`), emitting a `:prevention` candidate (`modification: :prevent`) so unpreventable damage (CR 615.12) still applies.
  - **(E) Enchanting & Equipping (`Preme.Targeting`, `Preme.SBA`, CR 702.16c–d, 702.16n, 704.5m–n, 303.4f):**
    - `Preme.Targeting.attachment_blocked_by_protection?/5` (for `{:object, oid}`) AND `Preme.Targeting.matches_filter?/5` for `{:player, pid}` (forwarding `chars_map` when `ctx[:attachment?]` is true): check `Characteristics.protected_from?(target_chars, src_obj, src_chars, attachment_source_id: src_oid)` for both non-spell Aura attachment and CR 704.5m Aura SBA checks, and check `RuleEffects.player_keywords[pid]` for player-enchanting Auras.
    - `Preme.SBA.illegal_non_aura_attachment?/4`: replace `{:protection, :everything}` with `Characteristics.protected_from?(host_chars, obj, chars)` for Equipment and Fortifications.
  - **(B) Blocking (`Preme.Combat.validate_blocker_evasion/5`, CR 702.16f):** replace `{:protection, :everything}` with `Characteristics.protected_from?(attacker_chars, blocker_obj, blocker_chars)`.
  - **(T) Targeting (`Preme.Targeting.can_be_targeted?/4`, CR 702.16b):** check `Characteristics.protected_from?(target_chars, src_obj, src_chars)` for battlefield permanents (and `RuleEffects.player_keywords[pid]` for players) **before** the controller-hexproof bypass, so a player's own spells/abilities of the protected quality are also blocked.
  - **Layers (`Preme.Layers`):**
    - Handle `{:layer6, {:grant_protection, preds, opts}}`: add `{:protection, pred}` (or `{:protection, pred, {:exempt, eff.source_object_id}}` when `opts[:exempt_self?]`) for each `pred` in `preds`.
    - Handle `{:layer6, {:grant_protection_chosen_color, opts}}`: read `state.objects[eff.source_object_id].choices[:color]`; if present, add `{:protection, {:color, c}}` (or `{:protection, {:color, c}, {:exempt, eff.source_object_id}}` when `opts[:exempt_self?]`).
  - **Effects VM (`Preme.Effects.VM`):**
    - Add `{:choose_color_and_grant_protection, target_subj, duration}`: if `target_subj` is `{:slot, slot_id}` and `slot_id` has no live valid target in `ctx.valid_targets` (CR 608.2b on a partially legal multi-target spell), skip prompting and no-op; otherwise (including non-targeted plural subjects like *Akroma's Blessing* even with 0 creatures) prompt `:choose_color` on resolution (NOT cast, so opponents can respond before seeing the color), validate `answer in [:white, :blue, :black, :red, :green]` (CR 105.4), resolve `target_subj` live `object_id`s at resolution time (CR 611.2c lock-in), and register a `%ContinuousEffect{duration: duration, affected_object_ids: MapSet.new(oids), modifications: [{:layer6, {:grant_keyword, {:protection, {:color, chosen}}}}]}`. (Supports player departure refresh in `handle_other_player_departed/5`.)

---

### 26.10 Template Library, Provenance & `ScenarioGate` (D5, Plan Report Item 4)

- **49 new templates** added across `templates/keywords.yaml`, `templates/abilities.yaml`, `templates/clauses.yaml`, `templates/prefixes.yaml`, and `Preme.Templates.Matcher` Stage 1 (`keyword:protection_from`), bumping `templates/manifest.yaml` `library_version` to `"0.18.0"`.
- **`Preme.Templates.ScenarioGate` (D5):**
  - Extend `checked_ids` in `ScenarioGate.check/4` to include:
    1. All keyword-table entries from `library.keywords` as `"keyword:#{kw.atom}"`.
    2. All Stage 1 parameterized keyword IDs from `Matcher.parameterized_keyword_ids/0` (`["keyword:ward", "keyword:hexproof_from", "keyword:protection_from_everything", "keyword:protection_from"]`).
  - All 16 pre-existing `keywords.yaml` entries and 3 pre-existing parameterized keywords are already used by Foundations cards, so zero new entries are added to `baselines/template_scenario_exceptions.txt`.
- **Keyword provenance inside `:keyword` / `:keyword_list` slots (`Preme.Templates.Matcher` + `Preme.Templates.Slots`):**
  - Emit `"keyword:<atom>"` (and `"keyword:protection_from"`, etc.) into `trace_tags` -> `meta.nested_template_ids` whenever a template parses keywords through `:keyword` or `:keyword_list` slots (so `landwalk-2.yaml`'s `Vectis Gloves` and `Trailblazer's Boots` pass `Runner` template provenance verification, and `ScenarioGate.foundations_used_ids/2` counts keywords granted inside Foundations templates as well as Stage 1 keyword lines).
- **Dry-run & ambiguity hygiene:** Narrow any new template rather than a staged `data/pass/wave-proposed.yaml` entry if an overlap occurs, and verify `mix preme.dry_run data/pass/wave-proposed.yaml --pool vintage` passes cleanly on what stays staged.

---

### 26.11 Oracle Adapter Updates (`SCENARIOS.md` 2026-12-05)

- **Activated discard costs (`Preme.Oracle.Preflight`, `Preme.Oracle.StepExecutor`):**
  - Confirm `choices.<player>.discard` (and `illegal.discard`) is accepted on `activate` steps and consumed by `handle_action_pay_cost_objects/6` when `:pay_cost_objects` (`cost_kind: :discard`) is asked — including when `length(candidates) == count` (so explicit single-choice `discard: [card]` answers are consumed rather than flagged unused).
- **Optional resolution costs picking objects (`Preme.Oracle.StepExecutor`):**
  - For `:discard` (`optional?: true`) and `:sacrifice_objects` (`optional?: true`) prompts produced by `VM` `:may_pay_cost` (e.g., echo's `"Echo—Discard a card."` and `"Echo—Sacrifice two lands."`), answer strictly from `choices.<player>.discard` / `choices.<player>.sacrifice` (with `[]` declining and `illegal.<key>` tested first), never from `pay_cost`. When the player has fewer candidates than required, `VM` auto-declines without prompting.
  - For `:pay_optional_cost` (mana/life echo costs), confirm existing `PaymentPlanner` auto-decline handles the unpayable case (`echo-cannot-pay-forces-sacrifice-even-if-indestructible`) when declining is the only legal answer.
- **Expectations (`Preme.Oracle.Expectations`):**
  - Extend `keyword_to_string/1`: keep `{:protection, :everything} -> "protection from everything"`, and map `{:protection, _}` and `{:protection, _, _}` -> `"protection"`.

---

### 26.12 Projection, Invariant Checks, PIE Reference & Unit Test Plan

- **Projection & Checks (`Preme.Projection.Events`, `Preme.Projection.Descriptions`, `Preme.Projection.Details`, `Preme.Oracle.Checks`, `Preme.Oracle.PlainDataCheck`):**
  - Filter `%Events.CardCycled{}` (`%{type: :card_cycled, player_id: pid, card: ...}` using `prev_allowed_oids` / visible destination) and `%Events.RegeneratePermanent{}` (`%{type: :regenerate_permanent, card: ...}`), keeping `%Events.Investigate{}` internal/omitted (or cleanly projected) and checking `Checks` L1–L5 + `PlainDataCheck` with zero hidden-information leaks.
  - Project `{:protection, pred}` and `{:protection, pred, {:exempt, aura_oid}}` to plain `{:protection, String.t()}` in `Descriptions.project_keyword/1` (stripping both compiled `Predicate.t()` and internal `aura_oid`), mark `{:protection, _, _}` in `Descriptions.redundant_keyword?/1`, and update `PlainDataCheck.valid_projected_keyword?/1` (for `{:protection, String.t()}`) and `PlainDataCheck.plain_replacement_id?/1` (for `{:rule, {:protection, _}}`, player protection, `{:rule, :unearth}`, and regeneration shields).
  - Describe all new keywords (`:devoid`, 10 landwalks, `:cycling`, `:echo`, `:unearth`, `{:protection, pred}`, `{:protection, pred, {:exempt, _}}`), new cost elements (`{:discard, :self}`, `:discard_hand`, `{:discard_random, ...}`), `{:forbid_spell, pred}` mana restrictions, and `:choose_color` VM prompts cleanly in plain words (`Descriptions` / `Details`).
  - `LegalActions`: support `:choose_color` from VM, `:discard` / `:sacrifice_objects` with `optional?: true`, `{:discard, ...}` activated costs, `cant_cycle?`, and cycling cost reductions.
- **PIE reference (D16):** Reviewed `../pie/docs/ARCHITECTURE.md`, `../pie/docs/FLOW.md`, and `../pie-research/pie-findings/README.md`. PREME keeps its fresh pure event-driven architecture (no PIE defects ported: no trusted `mana_ability?` flags, no fast-path layer bypass, no fixed-order cost validation against stale board state, and clean CR 734.1 rollback).
- **Fresh unit tests:** Add targeted unit tests covering each block's root mechanics and traps (devoid fast path & Layer 5/6 CDA ordering; landwalk predicates & `static_ignore_landwalk`; activated discard cost solver, `:discard_hand` at 0 cards, random discard RNG, CR 113.6m zone check, CR 701.9c rollback; CardStore indexing of all 12 predefined tokens including Shard & Heartwood and `{:forbid_spell, _}` across spell/ability/optional-cost contexts; cycling/typecycling triggers, CR 702.29c exile replacement, CR 702.29d single trigger, Fluctuator & Stabilizer; echo `upkeeps_begun` across control changes, Time Stop, flash-in-upkeep, and LKI; unearth `to_zone != :exile` blink exception, delayed trigger firing after departure, and copy non-inheritance; regeneration two-phase `:destroy` replacement, one-shot shield consumption, indestructible non-consumption, combat removal, and `cant_be_regenerated`; protection DEBT across zones/LKI and CR 702.16n per-instance Aura exemption; `ScenarioGate` keyword/parameterized checks and `:keyword_list` provenance).
