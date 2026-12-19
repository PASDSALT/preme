## 27. Batch Q: Mechanics Wave 2

Batch Q implements the twelve runtime building blocks and **exact 54 templates** planned in `data/pass/mech-2/plan.yaml` (oracle pinned at `b901a95`, ~486 newly compiling Vintage cards across 10 template families and 12 core scenario files, plus the previously pending bestow scenario in `core/auras.yaml`).

- **Version bumps:**
  - `templates/manifest.yaml`: bump `library_version` from `"0.18.0"` to `"0.19.0"`.
  - `Preme.GameState`: bump `@format_version` from `4` to `5` because persisted structs gain new fields (`GameObject.bestowed?`, `DelayedTrigger.min_turn`, `ReplacementEffect.remaining`, `ContinuousEffect.unclaimed_next_spell_filter`, and `origin_zone` on `TurnHistory.spells_cast` entries). All new fields use plain serializable terms (D18) and keep `:safe` binary round-tripping intact.
- **Explicit narrowings honored from `data/pass/mech-2/plan.yaml` (`changes`):**
  - *Blocker-side restrictions:* drop token-creation clauses with quoted blocking restrictions, dynamic stat-comparison restrictions, and "can't block alone" / blocking costs; keep only the 5 planned predicate blocking-restriction templates.
  - *Bestow / Bushido / Soulshift / Storm:* drop X-cost/collect-evidence bestow, dynamic-X/lord/training bushido, dynamic-X soulshift CDA, and `if you cast it` storm triggers; keep the exact planned templates.
  - *Choose-and-move:* keep only the 7 planned templates covering battlefield-to-hand and hand-to-battlefield/exile.
  - *Delayed triggers & combat triggers:* keep only the 18 planned templates (5 in `delayed-triggers-1`, 6 in `delayed-triggers-combat-1`, 7 in `combat-triggers-1`).
  - *Prevention shields:* keep only the 6 planned finite-damage prevention shield templates.
- **Build order** follows `plan.yaml` (54 templates total = 1 + 3 + 5 + 1 + 1 + 1 + 1 + 7 + 3 + 7 + 18 + 6): (1) Fear, (2) Shadow, (3) Blocker-side predicate restrictions, (4) Exalted, (5) Bushido, (6) Soulshift, (7) Bestow, (8) Cascade, (9) Storm, (10) Choose-and-move from battlefield and hand, (11) Delayed triggers on other events & combat triggers, (12) Finite prevention shields.

---

### 27.1 Block 1 — Fear (`kw:fear`, CR 702.36a–c)

- **State / Actions / Events / Replacements:** None added. Fear is a static evasion keyword atom `:fear` stored in `Characteristics.keywords`.
- **Templates (1 — `evasion-keywords-1`):**
  - `keyword:fear` (`templates/keywords.yaml`, atom `:fear`). Existing templates (`grant_keywords_singular_duration`, `static_plural_have_keyword`, `:keyword` / `:keyword_list` slots) automatically pick up `:fear` without adding duplicate templates.
- **Where it plugs in:**
  - `Preme.Combat.validate_blocker_evasion/5`: when `:fear in attacker_chars.keywords`, reject the blocker unless `:artifact in blocker_chars.types or :black in blocker_chars.colors`. Because `validate_blocker_evasion/5` runs on Layer-evaluated `attacker_chars` and `blocker_chars`, Layer 4 type changes (making a blocker an artifact), Layer 5 color changes (including `:devoid` making a `{B}` creature colorless), and Layer 6 ability removal work automatically. Both `can_legally_block_pair?/5` and the CR 509.1c must-be-blocked requirement solver share this helper.
- **CR rules:** CR 702.36a–c (static evasion; multiple instances redundant; checks current effective colors and card types during Declare Blockers).

---

### 27.2 Block 2 — Shadow (`kw:shadow`, CR 702.28a–c, 609.4)

- **State / Actions / Events / Replacements:**
  - Add two distinct `MapSet`s to `Preme.RuleEffects` (`%RuleEffects{}`):
    - `can_block_shadow_as_shadow: MapSet.t()` (blocker treated as having shadow when blocking shadow attackers — CR 609.4).
    - `can_block_shadow_ignore: MapSet.t()` (shadow attackers treated as *not* having shadow for this blocker — CR 609.4, so if the blocker itself later gains shadow it can block neither shadow nor non-shadow attackers).
  - No new actions, events, or replacement effects.
- **Templates (3 — `evasion-keywords-1`):**
  - `keyword:shadow` (`templates/keywords.yaml`, atom `:shadow`; `Layers.@keyword_counter_map` already maps `"shadow" => :shadow`, and existing keyword-granting templates reuse `:shadow`).
  - `static_can_block_shadow_as_shadow` (`templates/abilities.yaml`, `{:rule, :can_block_shadow_as_shadow}`).
  - `static_can_block_shadow_ignore` (`templates/abilities.yaml`, `{:rule, :can_block_shadow_ignore}`).
- **Where it plugs in:**
  - `Preme.Layers`: apply `{:rule, :can_block_shadow_as_shadow}` and `{:rule, :can_block_shadow_ignore}` (scoped to `{target:static_singular}`) into `RuleEffects`. Neither grants `:shadow` to `keywords`.
  - `Preme.Combat.validate_blocker_evasion/5`:
    - Compute `attacker_shadow? = :shadow in attacker_chars.keywords and not RuleEffects.can_block_shadow_ignore?(rules, blocker_oid)`.
    - Compute `blocker_shadow? = :shadow in blocker_chars.keywords or (attacker_shadow? and RuleEffects.can_block_shadow_as_shadow?(rules, blocker_oid))`.
    - Require `attacker_shadow? == blocker_shadow?`.
- **CR rules:** CR 702.28a–c, CR 609.4.

---

### 27.3 Block 3 — Blocker-Side Predicate Restrictions (`combat_block_restriction_pred`, CR 509.1b)

- **State / Actions / Events / Replacements:**
  - Extend `Preme.RuleEffects` with three blocker-scoped restriction maps:
    - `can_block_only: %{object_id => [%{predicate: Predicate.t(), controller_id: player_id, source_object_id: object_id}]}`
    - `cant_block_attackers: %{object_id => [%{predicate: Predicate.t(), controller_id: player_id, source_object_id: object_id}]}`
    - `cant_block_objects: %{object_id => MapSet.t(object_id)}` populated by `{:rule, {:cant_block_object, attacker_oid}}` (locked at resolution per CR 611.2c).
  - No new actions, events, or replacement effects.
- **Templates (5 — `blocking-restrictions-1`) + 1 new slot (`:blocker_attacker_filter`):**
  - `static_singular_can_block_only` (`templates/abilities.yaml`): `"{target:static_singular} can block only {pred:blocker_attacker_filter}."`
  - `static_plural_can_block_only` (`templates/abilities.yaml`): `"{target:static_plural} can block only {pred:blocker_attacker_filter}."`
  - `static_singular_cant_block_pred` (`templates/abilities.yaml`): `"{target:static_singular} can't block {pred:blocker_attacker_filter}."`
  - `static_plural_cant_block_pred` (`templates/abilities.yaml`): `"{target:static_plural} can't block {pred:blocker_attacker_filter}."`
  - `cant_block_object_duration` (`templates/clauses.yaml`): `"{blocker:object_subject} can't block {attacker:object_subject} {dur:duration}."` -> `{:register_effect, :continuous, %{target: blocker, duration: dur, modifications: [{:rule, {:cant_block_object, attacker}}]}}` (resolving `attacker` to concrete `object_id`s at resolution time inside `VM`).
  - All attacker predicates use closed data `Preme.Predicate` terms.
- **Where it plugs in:**
  - `Preme.Layers`: record `%{predicate: pred, controller_id: eff.controller_id, source_object_id: eff.source_object_id}` under each affected blocker's `object_id`. Storing the **effect's** `controller_id` (not the blocker's controller) ensures controller-relative predicates (e.g., "creatures you control") evaluate from the restricting Aura/effect's controller even when enchanting an opponent's creature.
  - `Preme.Combat.validate_blocker_evasion/5`:
    1. Every entry in `RuleEffects.can_block_only[blocker_oid]` must match `(attacker_obj, attacker_chars)` under that entry's `controller_id` / `source_object_id` (conjunction across multiple "can block only..." effects).
    2. No entry in `RuleEffects.cant_block_attackers[blocker_oid]` may match `(attacker_obj, attacker_chars)` under that entry's context.
    3. `attacker_oid` must not be in `RuleEffects.cant_block_objects[blocker_oid]`.
  - Because `can_legally_block_pair?/5` calls `validate_blocker_evasion/5`, mandatory-block requirements ("must block if able") automatically treat forbidden pairs as illegal.
- **CR rules:** CR 509.1b (restrictions must all be obeyed; conjunction of multiple restrictions; checked against current Layer-evaluated attacker characteristics).

---

### 27.4 Block 4 — Exalted (`kw:exalted`, CR 702.83a–b, 506.5)

- **State / Actions / Events / Replacements:** None added. Exalted is keyword atom `:exalted`; its triggered ability is synthesized in `Preme.Characteristics`.
- **Templates (1 — `combat-and-death-keywords-1`):**
  - `keyword:exalted` (`templates/keywords.yaml`, atom `:exalted`; `Layers.@keyword_counter_map` already has `"exalted" => :exalted`, and existing `static_plural_have_keyword` / `grant_keywords_singular_duration` automatically grant `:exalted`).
- **Where it plugs in:**
  - `Preme.Characteristics.synthesize_single_keyword_trigger/5`: add clause for `:exalted` emitting a triggered ability with `event: :attacks_alone`, `filter: {:and, [:creature, {:controlled_by, :you}]}`, and effect `[{:register_effect, :continuous, %{target: :triggering_object, duration: :until_end_of_turn, modifications: [{:layer7c, {:modify_pt, 1, 1}}]}}]` (preserving `from_object_id`, `from_entity_id`, and `from_line` whenever granted via Layer 6, which `Layers.apply_single_mod/5` already forwards). Multiple instances on the same permanent each synthesize a separate trigger (CR 702.83b), and Layer 6 ability loss removes them.
  - `Preme.Triggers`: in `extract_subjects(%Events.DeclareAttackers{attackers: attackers})`, when `map_size(attackers) == 1`, emit `:attacks_alone` subject for the sole attacker alongside `:attacks`. Creatures put onto the battlefield attacking without being declared never emit `DeclareAttackers` and therefore never trigger exalted (CR 508.4).
  - Resolving the trigger buffs the attacker even if the exalted permanent left the battlefield before resolution (CR 113.7a).
- **CR rules:** CR 702.83a–b, CR 506.5, CR 508.4, CR 113.7a.

---

### 27.5 Block 5 — Bushido (`kw:bushido`, CR 702.45a–b, 509.3a, 509.3c)

- **State / Actions / Events / Replacements:** None added. Parameterized keyword `{:bushido, pos_integer()}` parsed in `Matcher` Stage 1 and synthesized into a triggered ability in `Characteristics`.
- **Templates (1 — `combat-and-death-keywords-1`):**
  - `keyword:bushido` (Stage 1 parameterized keyword in `Preme.Templates.Matcher`, listed in `Matcher.parameterized_keyword_ids/0` for `ScenarioGate`).
- **Where it plugs in:**
  - `Preme.Characteristics.synthesize_single_keyword_trigger/5`: for `{:bushido, n}`, synthesize a triggered ability with `event: {:any_of, [:blocks, :becomes_blocked]}`, `filter: :self`, and effect `[{:register_effect, :continuous, %{target: :self, duration: :until_end_of_turn, modifications: [{:layer7c, {:modify_pt, n, n}}]}}]`. Multiple instances each synthesize a separate trigger (CR 702.45b).
  - `Preme.Triggers`:
    - Mark `%Events.DeclareBlockers{}` as post-triggerable (`post_triggerable_event?/1`).
    - In `extract_subjects(%Events.DeclareBlockers{blockers: blockers})`, derive four distinct combat trigger events:
      - `:blocks` — once per declared blocker `bid` (CR 509.3a);
      - `:becomes_blocked` — once per distinct attacker `aid` that has at least one blocker (CR 509.3c, so multi-blocking an attacker fires bushido only **once**);
      - `:blocks_creature` — once per `{bid, aid}` blocking pair, subject `bid`, secondary `aid` (CR 509.3b, shared with Block 11);
      - `:becomes_blocked_by` — once per `{aid, bid}` blocking pair, subject `aid`, secondary `bid` (CR 509.3d, shared with Block 11).
    - `Preme.Combat.handle_declare_blockers/4` already emits `%Events.DeclareBlockers{player_id, blockers}`.
  - Extend `Characteristics.keyword_in_set?/2`, `Oracle.Expectations.keyword_to_string/1`, `Projection.Descriptions`, and `Oracle.PlainDataCheck` for `{:bushido, n}`.
- **CR rules:** CR 702.45a–b, CR 509.3a, CR 509.3c, CR 509.3f (removing the blocker before damage does not undo the trigger).

---

### 27.6 Block 6 — Soulshift (`kw:soulshift`, CR 702.46a–b)

- **State / Actions / Events / Replacements:** None added. Parameterized keyword `{:soulshift, non_neg_integer()}` parsed in `Matcher` Stage 1 and synthesized into a `:dies` triggered ability.
- **Templates (1 — `combat-and-death-keywords-1`):**
  - `keyword:soulshift` (Stage 1 parameterized keyword in `Preme.Templates.Matcher`, listed in `Matcher.parameterized_keyword_ids/0`).
- **Where it plugs in:**
  - `Preme.Characteristics.synthesize_single_keyword_trigger/5`: for `{:soulshift, n}`, synthesize a leaves-the-battlefield (`:dies`) triggered ability (`filter: :self`) with:
    - Target slot `:t1`: `%{zone: :your_graveyard, filter: {:and, [{:subtype, "Spirit"}, {:mana_value_cmp, :lte, n}]}, count: 1}` (evaluated when the trigger is put on the stack, so the dying Spirit itself is already in the graveyard if it has subtype Spirit and `mana_value <= n`, CR 603.3d / 702.46a; if no legal target exists, the trigger is removed without going on the stack).
    - Effect: `[{:may, :controller, [{:move_zone, {:slot, :t1}, :hand, %{}}]}]`.
  - Multiple instances trigger separately (CR 702.46b). If the creature is exiled instead of dying, `:dies` never fires. If the creature loses abilities before dying, the pre-event LKI snapshot lacks `{:soulshift, n}`, so it does not trigger (CR 603.10a).
  - Extend `Characteristics.keyword_in_set?/2`, `Oracle.Expectations.keyword_to_string/1`, `Projection.Descriptions`, and `Oracle.PlainDataCheck` for `{:soulshift, n}`.
- **CR rules:** CR 702.46a–b, CR 603.3d, CR 603.10a.

---

### 27.7 Block 7 — Bestow (`kw:bestow`, CR 702.103a–f, 608.3b, 608.3f, 704.5m)

- **State / Actions / Events / Replacements:**
  - Add `bestowed?: false` (`boolean()`) to `Preme.GameObject` and propagate `bestowed?: false` onto `Preme.LKI` snapshots and `%Events.CreateSpellCopy{}`.
  - Extend `%Events.UnattachPermanent{}` with `unbestow?: false`. In `EventPipeline.execute(%Events.UnattachPermanent{})`, match `when not is_nil(prev) or (ev.unbestow? and obj.bestowed?)` and always clear `bestowed?: false` whenever any bestowed permanent unattaches (preventing a no-op / infinite SBA loop if `attached_to` is already `nil`, e.g., after player departure or after an animated bestowed Aura becomes a creature).
  - No new public player action: `using: :bestow` is already parsed by the oracle adapter (Batch O) and passed as `opts[:using] == :bestow` to `{:cast_spell, oid, opts}`.
- **Templates (1 — `combat-and-death-keywords-1`):**
  - `bestow_ability` (`templates/abilities.yaml`): `"Bestow {cost:mana_cost}"` -> `%{kind: :bestow, cost: [{:mana, "$cost"}]}`. Existing Aura static templates already cover enchanted-creature grants (inert while `attached_to == nil`).
- **Where it plugs in:**
  - **Castability & Alternative Cost (`Preme.Stack`):**
    - In `base_and_self_alt_plans/5`, when `chars.abilities` contains `%{kind: :bestow, cost: cost}` (and no other alternative cost is already active, CR 118.9a), emit a cast plan with `using: :bestow`, `base_mana`, `non_mana`, and `bestowed?: true`.
    - **CR 702.103d modified-characteristics check:** Whenever evaluating whether a bestow plan is legal — including zone play permissions (e.g., *Muldrotha* `as: :enchantment` allowed, `as: :creature` forbidden; *Vizier of the Menagerie* creature-only top-of-library permission forbidden), timing/flash rules, and cost modifiers (*Thorn of Amethyst* taxes it as a noncreature spell; *Mana Matrix* reduces it as an enchantment spell) — compute the spell's characteristics as a **bestowed Aura** (Enchantment — Aura, no `:creature` type or creature subtypes, plus `%{kind: :enchant, filter: {:and, [:permanent, {:type, :creature}]}}`). Its printed `mana_value` is unchanged (CR 202.3).
    - During CR 601.2a–c, set `bestowed?: true` on the stack `%GameObject{}` before target selection so the standard Aura `:enchant` target prompt asks for a legal creature target (`CR 702.103b`).
  - **Layers (`Preme.Layers`):**
    - When `obj.bestowed? == true` and `obj.zone in [:stack, :battlefield]`, apply the bestow Layer 4 / Layer 6 intrinsic modification: remove `:creature` from `types` and all creature subtypes from `subtypes` (CR 205.1a), add `"Aura"` to `subtypes`, and add `%{kind: :enchant, filter: {:and, [:permanent, {:type, :creature}]}}` to `abilities`.
    - **Both** `Layers.fast_path?/1` must return `false` whenever any object has `bestowed?: true` **and** `Layers.fast_characteristics/1` must apply the bestow overlay directly (so direct callers such as `VM.copy_target_ctx/2` never see stale `:creature` on a bestowed copy during `:new_targets` protection checks — PIE finding #2).
  - **Zone changes & Spell Copies (`Preme.EventPipeline`, `Preme.Effects.VM`, `Preme.LKI`):**
    - Propagate `bestowed?` through `Preme.LKI`, `VM.lookup_stack_or_lki_spell/2`, `VM.build_spell_copy_template/4`, and `%Events.CreateSpellCopy{}` (CR 702.103c, 707.10).
    - On `MoveZone` from `:stack` to `:battlefield` (`reason: :resolve_spell`), preserve `bestowed?: old_obj.bestowed?` onto the entering permanent. On every other zone transition (e.g. battlefield to graveyard/hand/exile, blink, or cast normally), reset `bestowed?: false`.
  - **Resolution fallback (`Preme.Stack.resolve_spell/3` — CR 702.103e, 608.3b):**
    - When a stack spell has `obj.bestowed? == true` and `revalidate_targets/2` returns `:fizzled`, do **not** fizzle the spell. Clear `bestowed?: false` on the stack object, clear its Aura target attachment, **recompute** `chars = Characteristics.get!(updated_state, top_oid)` (so `resolve_permanent_spell` sees the updated Enchantment Creature characteristics rather than stale `"Aura"`), and proceed to `resolve_permanent_spell` so it enters the battlefield unattached under its controller's control (both for cards and for spell copies per CR 702.103c / 608.3f).
  - **SBA unattach fallback (`Preme.SBA.check_attachment_sbas/6` — CR 702.103f, 704.5m):**
    - In **both** the `:creature in chars.types` branch (for an animated bestowed Aura) and the `"Aura"` illegal/unattached branch, when `obj.bestowed? == true`, emit `%Events.UnattachPermanent{object_id: oid, unbestow?: true}` instead of moving to the graveyard.
    - `EventPipeline.execute` clears `attached_to: nil` and `bestowed?: false` in-place (preserving `object_id`, `entity_id`, counters, `tapped?`, and `controlled_since_turn_start` for CR 302.6 summoning sickness, with no ETB trigger).
  - **Bestow scenario in `core/auras.yaml`:** Now passes and is removed from `baselines/oracle_pending.tsv`.
- **CR rules:** CR 702.103a–f, CR 118.9a, CR 202.3, CR 205.1a, CR 302.6, CR 608.3b, CR 608.3f, CR 704.5m.

---

### 27.8 Block 8 — Cascade (`kw:cascade`, CR 702.85a–c, 107.3b, 118.9a, 202.3e)

- **State / Actions / Events / Replacements:**
  - Extend `TurnHistory.spells_cast` entries with `origin_zone: Zone.t()` so static grants scoped to spells cast from a particular zone (such as exile) or to the first spell cast this turn match unambiguously without mutable counters.
  - Extend `Preme.ContinuousEffect` with `unclaimed_next_spell_filter: Predicate.t() | nil` (default `nil`) for one-shot `"The next ... spell you cast this turn has cascade/storm."` effects.
  - Extend `:choose_cast_from_exile` prompt options (and `Stack.cast_spell_during_resolution/5`) with `max_spell_mv: non_neg_integer() | nil`, `without_paying?: true`, `ignore_timing?: true`, and `forbid_alternative_costs?: true`.
  - No new public actions or replacement effects.
- **Templates (7 — 5 in `cascade-1`, 2 in `cascade-and-storm-1`) + 1 new slot (`:next_spell_cascade_filter`):**
  - `keyword:cascade` (`templates/keywords.yaml`, atom `:cascade`).
  - `static_spells_have_cascade` (`templates/abilities.yaml`): `"{spells:spell_cost_filter} you cast have cascade."`
  - `static_hand_spells_have_cascade` (`templates/abilities.yaml`): `"{spells:spell_cost_filter} you cast from your hand have cascade."`
  - `static_spells_mv_gte_have_cascade` (`templates/abilities.yaml`): `"Spells you cast with mana value {n:pos_number} or greater have cascade."`
  - `static_first_spell_has_cascade` (`templates/abilities.yaml`): `"The first spell you cast each turn has cascade."`
  - `static_first_spell_from_exile_has_cascade` (`templates/abilities.yaml`): `[cascade for first exile cast]`
  - `next_spell_has_cascade` (`templates/clauses.yaml`): `"The next {filter:next_spell_cascade_filter} spell you cast this turn has cascade."`
- **Where it plugs in:**
  - **Stack-spell keyword grants (`Preme.Layers`):**
    - Evaluate static abilities granting `:cascade` (and `:storm`, Block 9) on `:stack` objects with `obj.kind == :card` (never copies, since copies are not cast — CR 707.10).
    - For "first spell you cast each turn" / "first spell you cast from exile each turn", check `TurnHistory.spells_cast` for the first entry cast by `controller_id` matching the zone/predicate filter and match iff `entry.object_id == obj.object_id`. This naturally handles spells cast before the granting permanent entered and guarantees a second spell cast in response never gains cascade.
    - `Layers.apply_single_mod({:layer6, {:grant_keyword, :cascade}}, ...)` already calls `Characteristics.synthesize_single_keyword_trigger/5` with `from_object_id`, `from_entity_id`, and `from_line`, preserving exact trigger provenance.
  - **One-shot next-spell effects (`Preme.Layers`, `Preme.EventPipeline`):**
    - `next_spell_has_cascade` (and `next_spell_has_storm` in Block 9) register an `:until_end_of_turn` `%ContinuousEffect{}` with `unclaimed_next_spell_filter: pred`, `modifications: [{:layer6, {:grant_keyword, :cascade}}]`, and `affected_object_ids: nil` (preserving `source_entity_id` and `source_line`).
    - Skip any `%ContinuousEffect{}` with `not is_nil(eff.unclaimed_next_spell_filter)` in `Layers.collect_floating_effects/3` and `Layers.floating_has_off_board_filter?/1` so unclaimed effects never leak onto unrelated active objects before being claimed.
    - In `EventPipeline.execute(%Events.CastSpell{object_id: spell_oid})`, **before** `Characteristics.get(state, oid)` snapshots the cast spell for `TurnHistory.record_spell_cast` (and before Stage 3 `Triggers.collect`): find every unclaimed continuous effect whose controller and `unclaimed_next_spell_filter` match the cast spell, lock `affected_object_ids: MapSet.new([spell_oid])`, and clear `unclaimed_next_spell_filter: nil`. Because claiming happens only on committed `CastSpell`, a cancelled cast rolled back under CR 734.1 never consumes the effect, and a second spell cast in response never shares it.
  - **Trigger synthesis (`Preme.Characteristics`):**
    - `:cascade` synthesizes a `:cast_spell` (`filter: :self`) trigger executing `[{:cascade, :triggering_object}]`. Multiple instances trigger separately (CR 702.85c), resolve above the spell on the stack, and still resolve if the triggering spell is countered (using `source_lki`, CR 113.7a).
  - **VM execution (`Preme.Effects.VM` & `Preme.Stack`):**
    - Implement `{:cascade, :triggering_object}`:
      1. Determine `spell_mv` from live `:stack` characteristics (including chosen `X` per CR 202.3e, or printed cost for alternative/reduced costs) falling back to `ctx.source_lki.mana_value`.
      2. Loop moving the top card of `controller_id`'s library to `:exile` face-up (`%Events.MoveZone{reason: :cascade}`) one at a time via `EventPipeline` until either the library is empty (no loss-by-draw) or a nonland card with `mana_value < spell_mv` is exiled (the "hit"). Collect all exiled `object_id`s.
      3. Whenever a nonland hit with `mana_value < spell_mv` was exiled, **always** prompt `:choose_cast_from_exile` with `[hit_oid]` (carrying `max_spell_mv: spell_mv - 1`, `without_paying?: true`, `ignore_timing?: true`, `forbid_alternative_costs?: true`) — never pre-filtering out uncastable hits (such as mandatory additional costs with an empty hand) so `illegal: { casts: [...] }` scenarios test cast rejection inside `Stack.cast_spell_during_resolution/5` (CR 601.2, `X = 0` per CR 107.3b, `max_spell_mv` per CR 702.85a, no alt costs per CR 118.9a). Skip prompting only when no nonland card with lesser mana value was exiled.
      4. After the player casts the hit (putting it on the stack above the original spell; if it also has cascade, its cascade triggers immediately) or declines (or if no hit was exiled), move all remaining exiled cards from this cascade that are still in `:exile` to the bottom of the owner's library in a random order using `state.rng` (preserving determinism and explicit PRNG).
- **CR rules:** CR 702.85a–c, CR 107.3b, CR 113.7a, CR 118.9a, CR 202.3e, CR 707.10, CR 734.1.

---

### 27.9 Block 9 — Storm (`kw:storm`, CR 702.40a–b, 707.10f, 608.3f, 111.13)

- **State / Actions / Events / Replacements:**
  - `TurnHistory.spells_cast` already records every cast spell in sequence; ensure each entry carries its monotonic sequence index (`seq`) and `object_id` (retaining entries from departed players per CR 702.40a / D17) so the storm trigger can count all spells strictly before the triggering spell.
  - No new public actions or replacement effects.
- **Templates (3 — `cascade-and-storm-1`):**
  - `keyword:storm` (`templates/keywords.yaml`, atom `:storm`).
  - `static_spells_have_storm` (`templates/abilities.yaml`): `"{spells:spell_cost_filter} you cast have storm."` (works both on `:battlefield` permanents and on `:command` emblems via existing `:quoted_ability` / emblem support).
  - `next_spell_has_storm` (`templates/clauses.yaml`): `[storm for next instant or sorcery]` (reusing Block 8's `unclaimed_next_spell_filter` claiming mechanism).
- **Where it plugs in:**
  - **Trigger synthesis (`Preme.Characteristics`):**
    - `:storm` synthesizes a `:cast_spell` (`filter: :self`) trigger executing `[{:copy_spell, :triggering_object, %{count: {:spells_cast_before_this_turn, :any_player, :any}, new_targets?: true}}]` (matching the existing 3-tuple `{:copy_spell, target, opts}` op in `Preme.Effects.VM`). Multiple instances trigger separately (CR 702.40b).
  - **Storm count evaluation (`Preme.Effects.Eval`):**
    - Add `{:spells_cast_before_this_turn, :any_player, :any}` to `eval_int_checked/3`: look up the triggering spell's cast entry in `state.turn_history.spells_cast` (by `triggering_object_id` or `source_object_id`) and count all entries with `entry.seq < trigger_seq`. This counts spells cast by **every** player (including departed players, countered/fizzled spells, and spells cast from non-hand zones), excludes the storm spell itself, excludes copies (never added to `spells_cast`), and excludes spells cast in response after the storm spell was put on the stack.
  - **Copying countered spells & `new_targets` (`Preme.Effects.VM` / `Preme.Stack`):**
    - If the storm spell left the stack before the storm trigger resolves, copy from `source_lki` (CR 707.10, 113.7a). Each copy inherits `X`, modes, splice/kicker/entwine/bestow choices, and current targets; prompt `:new_targets` once per copy that has targets. When storm count is `0`, the trigger resolves with no copies and no prompts.
  - **Permanent spell copies becoming tokens (`Preme.EventPipeline.maybe_promote_resolving_copy/4` — Planner Trap #3, CR 707.10f, 608.3f, 111.13):**
    - `EventPipeline.execute_live_create_spell_copy/3` already allocates an `entity_id` on `:stack` and `maybe_promote_resolving_copy/4` already promotes `kind: :copy -> :token` on `:battlefield` entry (`reason: :resolve_spell`). **Preserve `old_obj.entity_id`** during promotion (allocating a fresh `entity_id` and copying it onto `done_ev.entity_id` only as a fallback if `is_nil(old_obj.entity_id)`) so stack-to-battlefield `bind` labels stay intact.
    - Because this transition goes through `%Events.MoveZone{}` rather than `%Events.CreateToken{}`, token-creation replacement effects (e.g., Doubling Season) and "whenever you create a token" triggers do **not** apply to it (CR 111.13, CR 608.3f), while normal ETB triggers and battlefield-entry replacements still apply.
- **CR rules:** CR 702.40a–b, CR 111.13, CR 113.7a, CR 608.3f, CR 707.10, CR 707.10f.

---

### 27.10 Block 10 — Choosing and Moving from Battlefield and Hand (`choose_and_move_other_zones`, CR 101.4, 305.4)

- **State / Actions / Events / Replacements:** No new state fields, actions, events, or replacements. Generalizes the existing `Preme.Effects.VM` `:choose_and_move` op and its `:choose_objects` prompt.
- **Templates (7 — `choose-and-move-1`) + 3 new slots (`:choose_own_permanent`, `:choose_hand_card`, `:choose_hand_cards_plural`):**
  - `return_own_permanent_to_hand`: `"Return {filter:choose_own_permanent} you control to its owner's hand."`
  - `player_returns_own_permanent_to_hand`: `"{who:player_singular_subject} returns {filter:choose_own_permanent} they control to its owner's hand."`
  - `put_hand_card_onto_bf`: `"Put {filter:choose_hand_card} from your hand onto the battlefield."`
  - `put_hand_card_onto_bf_tapped`: `"Put {filter:choose_hand_card} from your hand onto the battlefield tapped."`
  - `put_any_number_hand_cards_onto_bf`: `"Put any number of {filter:choose_hand_cards_plural} from your hand onto the battlefield."`
  - `player_exiles_hand_card_singular`: `"{who:player_singular_subject} exiles {count:singular_one} card from their hand."`
  - `player_exiles_hand_cards_plural`: `"{who:player_singular_subject} exiles {count:plural_number} cards from their hand."`
- **Where it plugs in:**
  - **Zone & count generalization (`Preme.Effects.VM`):**
    - Extend `from_zone` in `:choose_and_move` to support `:battlefield` (restricted to permanents controlled by `chooser_pid`, honoring `:other` against `ctx.source_object_id`), `{:hand, :self}` / `:your_hand` (chooser's hand), `:your_graveyard`, `:any_graveyard`, and `:exile`.
    - Extend `count` to `pos_integer() | {:up_to, pos_integer()} | :any_number`, and support `tapped?: true` for battlefield entry.
    - Set `prompt.options.reason` to `:return` when `to_zone` is `:hand` from `:battlefield` or `:graveyard` (so `StepExecutor.answer_choose_objects/6` routes to `choices.<p>.return`) and `:choose` otherwise (routing to `choices.<p>.choose`).
  - **Collapsing `"you may "` into `min: 0` (`Preme.Effects.VM`):**
    - `Matcher.try_atomic_may_clause` wraps `"you may <clause>."` in `{:may, :controller, inner_ops}`. When `VM.step` executes `{:may, chooser, [{:choose_and_move, _} = inner]}`, collapse the optionality into `min: 0` on `:choose_and_move` instead of issuing a separate `:confirm_may` prompt (and if 0 eligible candidates exist, resolve as a no-op without prompting). This matches `SCENARIOS.md` (single `choose: []` / `return: []` to decline).
  - **APNAP simultaneous multi-player choice (`Preme.Effects.VM` — CR 101.4):**
    - When `chooser` is `:each_player` or `:each_opponent`, iterate players in APNAP order collecting every player's chosen `object_id`s **before** moving any object, then emit all `%Events.MoveZone{}` events together via `apply_all_and_continue/4` (or `move_objects_to_battlefield/8` for battlefield puts). This prevents an earlier player's bounced permanent from altering the board before the next player chooses, and ensures all leaves/enters replacements see the simultaneous move.
  - **Putting lands onto the battlefield (CR 305.4):**
    - Putting a land card from hand onto `:battlefield` via `:choose_and_move` emits `%Events.MoveZone{reason: :effect}`, never `%Events.PlayLand{}`, so `lands_played_this_turn` is untouched and land-play timing restrictions do not apply.
- **CR rules:** CR 101.4, CR 305.4, CR 400.3, CR 400.7.

---

### 27.11 Block 11 — Delayed Triggers on Other Events & Combat Trigger Prefixes (`delayed_trigger_other_events`, CR 400.7e, 509.3a–f, 510.3a, 514.3a, 603.7, 603.7g)

- **State / Actions / Events / Replacements:**
  - Add `min_turn: pos_integer() | nil` (default `nil`) to `Preme.DelayedTrigger`.
  - Extend `DelayedTrigger.event` type to include `{:step_begins, :upkeep | :end_of_combat | :cleanup}` and `:dies` (in addition to existing `{:step_begins, :end_step}`).
  - Add `cast_with_self_flash_sac?: false` to stack spell `stack_data` for conditional flash-with-cleanup-sacrifice static abilities.
  - Extend `VM` effect ops with `{:sacrifice_by_controller, subject}` (resolving the current controller of the permanent at trigger resolution time, rather than the delayed trigger's controller).
- **Templates (18 — 5 in `delayed-triggers-1`, 6 in `delayed-triggers-combat-1`, 7 in `combat-triggers-1`) + 2 new slots (`:delayed_dies_filter`, `:combat_creature_filter`, reusing existing `:delayed_body` parameterized by trigger event):**
  - *`delayed-triggers-1` (5):* `draw_card_next_turn_upkeep`, `flash_or_sacrifice_cleanup` (`%{kind: :conditional_flash_sacrifice}`), `pay_mana_next_upkeep_or_lose`, `delayed_when_object_dies_this_turn`, `delayed_whenever_creature_dies_this_turn`.
  - *`delayed-triggers-combat-1` (6):* `sacrifice_at_end_of_combat`, `destroy_at_end_of_combat`, `return_to_hand_at_end_of_combat`, `remove_counter_at_end_of_combat`, `put_counter_at_end_of_combat`, `deal_damage_at_end_of_combat`.
  - *`combat-triggers-1` (7):* `trigger_self_attacks_or_blocks_when`, `trigger_self_attacks_or_blocks`, `trigger_self_attacks_when`, `trigger_self_blocks_when`, `trigger_self_blocks_creature`, `trigger_self_blocks_or_becomes_blocked_by`, `trigger_self_combat_damage_creature`.
- **Where it plugs in:**
  - **Step-based delayed triggers (`Preme.Triggers.collect_delayed/3`):**
    - Match `%Events.StepChanged{step: step}` against `DelayedTrigger{event: {:step_begins, step}, min_turn: min_t}` when `is_nil(min_t) or after_state.turn_number >= min_t` and any `active_player_filter` (`:any`, `:you`, `:opponent`, `{:player, pid}`) matches `after_state.active_player_id`.
    - For `{:step_begins, :cleanup}`: fire when `Preme.Turn` enters `:cleanup` (before CR 514.2/514.3a checks), so any triggered cleanup delayed trigger enters `pending_triggers`, causes `Turn` to grant priority in cleanup, and schedules an extra cleanup step afterward (CR 514.3a).
  - **`:dies` delayed triggers (`Preme.Triggers.collect_delayed/3`, CR 400.7e):**
    - Inspect `%Events.MoveZone{from: :battlefield, to: {:graveyard, _}, object_id: old_oid, new_object_id: new_oid, lki_snapshot: lki}`:
      - Tracked one-shot (`tracked_object_ids != []`): fire iff `old_oid in dt.tracked_object_ids`, bind `triggering_subject: {:object, new_oid}` (so CR 400.7e finds the card in its owner's graveyard to return it), and consume the delayed trigger (`once?: true`).
      - Repeatable filtered (`filter != nil, once?: false`): evaluate `filter` against `lki` (pre-death battlefield characteristics) and fire once per matching dying creature without removing the delayed trigger until `ExpireContinuousEffects` drops `expires: :end_of_turn` entries in cleanup.
  - **Preserving `line: nil` and `source_lki` (`Preme.Triggers.queue_single_delayed/4`, `Preme.Turn` cleanup LKI GC):**
    - Update `Triggers.queue_single_delayed/4` to set `line: dt.line` directly (removing `|| 1` so delayed triggers carry `line: nil` as required by `SCENARIOS.md` line 430) and resolve `source_lki` from `state.lki[dt.source_object_id]` when the source permanent is no longer live (so end-of-combat damage triggers such as `deal_damage_at_end_of_combat` retain pre-departure source LKI for color/lifelink/deathtouch/name, CR 603.7d–e, 608.2h). Keep `DelayedTrigger.source_object_id` in cleanup LKI GC roots while the delayed trigger is live.
  - **Conditional flash-or-sacrifice (`Preme.Stack` — ruling `f31a9707`, CR 603.7g):**
    - Enumerate distinct flash timing permissions during cast planning (normal sorcery timing when applicable; each external `RuleEffects` flash source tagged with `flash_source: %{object_id, entity_id, name}` and `cast_with_self_flash_sac?: false`; and the card's own `%{kind: :conditional_flash_sacrifice}` tagged with `flash_source: self` and `cast_with_self_flash_sac?: true` when cast outside sorcery timing).
    - `filter_plans_by_with` matches `opts[:with]` against either zone `permission_source` or `flash_source`. When multiple distinct flash permissions remain and `with:` is omitted, pause with `:choose_cast_plan` (matching competing zone permissions) rather than silently picking one, so unanswered choices fail the scenario per `SCENARIOS.md`.
    - In `Stack.resolve_permanent_spell/6`, if `stack_data.cast_with_self_flash_sac? == true`, register a `%DelayedTrigger{event: {:step_begins, :cleanup}, once?: true, tracked_object_ids: [new_perm_oid], effect: [{:sacrifice_by_controller, {:tracked, 0}}], line: nil}` (CR 603.7g). Because `{:sacrifice_by_controller, _}` queries the permanent's **current** controller on resolution, if control changed before cleanup, the new controller sacrifices it. If the spell was countered, it never entered the battlefield and no delayed trigger is created.
  - **Combat trigger prefixes (`Preme.Triggers`):**
    - `:blocks`, `:becomes_blocked`, `:blocks_creature`, `:becomes_blocked_by` consume `%Events.DeclareBlockers{}` subjects from Block 5 (CR 509.3a–d/f).
    - `:deals_combat_damage_to_creature` consumes `%Events.DealDamage{combat?: true, target: {:object, target_oid}, amount: amt}` where `amt > 0` and `target_oid` is a creature on `:battlefield` (checked against `after_state` / `lki`), binding `triggering_subject: {:object, target_oid}` (CR 510.3a).
- **CR rules:** CR 400.7e, CR 509.3a–d/f, CR 510.3a, CR 514.3a, CR 603.7, CR 603.7d–e, CR 603.7g, CR 608.2h.

---

### 27.12 Block 12 — Finite Prevention Shields (`prevention_next_n_damage_shield`, CR 615.1, 615.6–7, 615.11–12)

- **State / Actions / Events / Replacements:**
  - Add `remaining: non_neg_integer() | nil` (default `nil`) to `Preme.ReplacementEffect`, and support `modification: {:prevent_up_to, pos_integer()}` alongside existing `:prevent`.
  - Add `unpreventable?: false` (`boolean()`) to `%Events.DealDamage{}` and a shared `Replacements.damage_unpreventable?(state, ev)` helper (combining `ev.unpreventable?` with any `RuleEffects` damage-can't-be-prevented rule check so CR 615.12 applies uniformly to **all** `:prevention` effects — both `:prevent` and `{:prevent_up_to, _}`). Note: if *Excruciator* in `core/replacement-and-prevention.yaml` does not compile because its static ability is out of wave, that scenario is tracked in `baselines/oracle_pending.tsv` as `card Excruciator`.
  - Add internal event `%Events.UpdatePreventionShield{effect_id: pos_integer(), remaining: non_neg_integer()}` (omitted from public projected event streams, executed in Stage 2).
- **Templates (6 — `prevention-shields-1`) + 1 new slot (`:prevention_target`):**
  - Add slot `:prevention_target` (`Preme.Templates.Slots`) accepting `:damage_subject`, `{SELF}`, and `it` (keeping `:damage_subject` strictly CR 120.1a damageable for `deal_damage` templates).
  - `prevent_next_n_damage`: `"Prevent the next {amount:pos_number} {kind:damage_kind}damage that would be dealt to {target:prevention_target} {dur:duration}."`
  - `prevent_next_x_damage`: `"Prevent the next X {kind:damage_kind}damage that would be dealt to {target:prevention_target} {dur:duration}."`
  - `prevent_next_n_damage_divided`: `"Prevent the next {amount:pos_number} damage that would be dealt {dur:duration} to any number of targets, divided as you choose."`
  - `prevent_next_n_damage_kicked`: `"Prevent the next {base:pos_number} damage that would be dealt to {target:prevention_target} {dur:duration}. If {SELF} was kicked, prevent the next {kicked:pos_number} damage that would be dealt to that permanent or player {dur2:duration} instead."`
  - `prevent_next_n_damage_by`: `"Prevent the next {amount:pos_number} damage that would be dealt by {target:object_subject} {dur:duration}."`
  - `prevent_next_n_damage_mass`: `"Prevent the next {amount:pos_number} damage that would be dealt to {target:mass_object_subject} {dur:duration}."`
- **Where it plugs in:**
  - **Creation (`Preme.Effects.VM`):**
    - Extend `{:register_effect, :prevention, spec}` supporting `amount` (integer or evaluated int expr; if `<= 0`, no-op and register nothing), `to` (player, single object, locked set of objects — registering one independent shield per object for CR 615.11 mass shields — or `:any`), `from` (optional source object locked at resolution), `combat_only?: boolean()`, `divisions` (registering one shield per valid target with its allocated share, dropping illegal targets per CR 608.2b), and `duration: :until_end_of_turn`. Each shield starts with `remaining: n`, `kind: :prevention`, `modification: {:prevent_up_to, n}`.
  - **Replacement planning & partial consumption (`Preme.Replacements`):**
    - Track `shield_remaining: %{effect_id => non_neg_integer()}` inside the replacement planning loop (`plan_batch`, `resume`, and `handle_player_departed`) so multiple simultaneous damage events in a single batch decrement the same shield accurately across sub-events.
    - Candidate eligibility: a `%ReplacementEffect{kind: :prevention, modification: {:prevent_up_to, _}}` is a candidate for `%Events.DealDamage{amount: amt}` iff `amt > 0`, `current_remaining > 0`, `effect_id` has not already applied to this damage sub-event, and its `to` / `from` / `combat_only?` filters match.
    - Application (CR 615.12 shared check across all `:prevention` effects):
      - If `damage_unpreventable?(state, ev)` is `true` (CR 615.12a): mark `effect_id` applied to this sub-event without reducing `ev.amount` or `remaining` (shield stays intact).
      - Otherwise for `{:prevent_up_to, _}`: compute `used = min(ev.amount, current_remaining)` and `new_rem = current_remaining - used`, update `shield_remaining[effect_id] = new_rem`, and append `%Events.UpdatePreventionShield{effect_id: eid, remaining: new_rem}` to `sub.notes`.
      - If `ev.amount - used == 0`, mark the sub-event `:prevented` (CR 615.6) while **preserving `sub.notes`** so Stage 2 still executes `%Events.UpdatePreventionShield{}` and decrements/removes the shield.
      - If `ev.amount - used > 0`, update `ev.amount = ev.amount - used` and continue planning (allowing additional shields or damage replacements to apply to the remaining damage, with CR 616.1 ordering handled by the existing `:choose_replacement` prompt).
    - In `EventPipeline.execute(%Events.UpdatePreventionShield{effect_id: eid, remaining: rem})`: if `rem <= 0`, remove the shield from `state.replacement_effects`; otherwise update its `remaining: rem`.
  - **Simultaneous non-interchangeable sources (CR 615.7 / PIE finding #18 boundary):**
    - When one finite shield covers multiple simultaneous `%Events.DealDamage{}` events in the same batch whose total exceeds `shield_remaining[eid]`, check whether the damage events are **interchangeable** (same recipient and identical distinguishing damage properties: `combat?`, lifelink, infect/wither, deathtouch, source-triggered damage riders). When interchangeable, sequential application in batch order produces the unique rules-equivalent outcome. When **non-interchangeable**, pause with a `:choose_prevention_split` prompt (carrying `effect_id`, `remaining`, and each candidate sub-event's source/recipient/amount/properties) for the affected player/controller to apportion `remaining` across the sub-events (avoiding silent list-order consumption per PIE finding #18; oracle adapter coverage is logged per `plan-report.md` item 2 if no `SCENARIOS.md` key exists yet).
- **CR rules:** CR 615.1, CR 615.6, CR 615.7, CR 615.11, CR 615.12, CR 615.12a, CR 616.1, CR 608.2b.

---

### 27.13 Template Library, Provenance & `ScenarioGate` (D5)

- **Exact 54 new templates** across 10 template families matching `data/pass/mech-2/plan.yaml` lines 1355–1419 (`evasion-keywords-1`: 4, `blocking-restrictions-1`: 5, `combat-and-death-keywords-1`: 4, `cascade-1`: 5, `cascade-and-storm-1`: 5, `choose-and-move-1`: 7, `delayed-triggers-1`: 5, `delayed-triggers-combat-1`: 6, `combat-triggers-1`: 7, `prevention-shields-1`: 6), bumping `templates/manifest.yaml` `library_version` to `"0.19.0"`.
- **`ScenarioGate` (D5):**
  - Add `:fear`, `:shadow`, `:exalted`, `:cascade`, `:storm` to `templates/keywords.yaml` (automatically included in `ScenarioGate` as `"keyword:<atom>"`).
  - Add `"keyword:bushido"` and `"keyword:soulshift"` to `Preme.Templates.Matcher.parameterized_keyword_ids/0` (automatically checked by `ScenarioGate` with zero new entries in `baselines/template_scenario_exceptions.txt`).
  - Ensure `:keyword` / `:keyword_list` slot provenance emits `"keyword:fear"`, `"keyword:shadow"`, `"keyword:exalted"`, `"keyword:cascade"`, `"keyword:storm"` into `nested_template_ids`.
- **Dry-run & pool baseline hygiene:**
  - Verify `mix preme.dry_run data/pass/wave-proposed.yaml --pool vintage` remains ambiguity-free on staged entries (narrowing any newly added template rather than a staged one unless the staged entry is wrong).
  - Regenerate `baselines/pool_coverage.tsv` (purely additive ~486 cards unless a scenario reveals an IR defect in an existing template; Foundations unchanged; all Tier 1 and Tier 2 fingerprints preserved).

---

### 27.14 Oracle Adapter Updates (`SCENARIOS.md` 2026-12-05)

Four adapter behaviors specified in `SCENARIOS.md` ("2026-12-05, from the mechanics wave 2 writers"):

1. **`with:` on `cast` for competing flash permissions (`Preme.Stack`, `Preme.Oracle.StepExecutor`):**
   - Extend `cast` permission selection (`with: <label>`) to match either zone `permission_source` or `flash_source` (e.g., casting a conditional-flash-sacrifice Aura under an external flash granter via `with: trickster` instead of its own conditional flash, ruling `f31a9707`). When multiple distinct flash permissions apply and `with:` is omitted, the engine pauses with `:choose_cast_plan` so the adapter fails an unanswered choice rather than silently selecting one.
2. **Delayed / reflexive triggers named by source with no `line` (`Preme.Triggers`, `Preme.Oracle.StepExecutor`, `Preme.Oracle.Expectations`, `Preme.Oracle.ChoicePool`):**
   - Delayed and reflexive triggers retain `line: nil` (fixing `Triggers.queue_single_delayed/4` so it no longer coerces `nil` to `1`). In `match_bare_trigger_order_eid/3`, `trigger_targets`, and `stack` expectations, ensure a bare `{ trigger: <label> }` / `<label>` with no `line` cleanly matches a delayed/reflexive trigger (`line == nil`) even when the same source permanent has multiple printed triggered abilities.
3. **`new_targets` single-legal-answer auto-keep (`Preme.Oracle.StepExecutor`):**
   - In `answer_new_targets/6`, when no `choices.<p>.new_targets` entry is supplied, automatically submit `:keep` **only** when every slot satisfies `MapSet.new(slot.legal_targets) == MapSet.new(slot.current)` **and** (`length(slot.current) <= 1` or `is_nil(slot.kept_division)` or all shares in `slot.kept_division` are equal). This auto-keeps storm copies with a single legal target while never suppressing a genuine permutation choice on unequal divided targets (CR 601.2d, 707.10c).
4. **Ability targets carrying `from` (`Preme.Oracle.Preflight`, `Preme.Oracle.StepExecutor`):**
   - Verify `{ trigger: <label>, from: <source> }` and `{ ability: <label>, from: <source>, line: <n> }` are accepted across all target positions (spell targets, trigger targets, `new_targets`, and `illegal` target checks), building on the `from` support already present in `Preflight.valid_target_entry?/1` and `StepExecutor.translate_target_ref/3`.
5. **Parameterized keyword expectation strings (`Preme.Oracle.Expectations`):**
   - Extend `keyword_to_string/1` with `{:bushido, _} -> "bushido"` and `{:soulshift, _} -> "soulshift"`.

---

### 27.15 Projection, Invariant Checks, `LegalActions`, PIE Reference & Unit Test Plan

- **Projection & Checks (`Preme.Projection.Events`, `Preme.Projection.Descriptions`, `Preme.Projection.Details`, `Preme.Oracle.Checks`, `Preme.Oracle.PlainDataCheck`):**
  - Keep `%Events.UpdatePreventionShield{}` internal/omitted from public event streams; ensure `UnattachPermanent` with `unbestow?: true` projects cleanly without leaking hidden info.
  - Describe all new keywords (`:fear`, `:shadow`, `:exalted`, `{:bushido, n}`, `{:soulshift, n}`, `:cascade`, `:storm`, `%{kind: :bestow}`), new `RuleEffects` blocking restrictions (`can_block_shadow_as_shadow`, `can_block_shadow_ignore`, `can_block_only`, `cant_block_attackers`, `cant_block_objects`), and finite prevention shields in `Descriptions` / `Details`.
  - Update `PlainDataCheck.valid_projected_keyword?/1` for `{:bushido, n}` / `{:soulshift, n}` (or their projected string forms) and `PlainDataCheck.plain_replacement_id?/1` for finite prevention shields.
  - Verify `Checks` L1–L5 across all new events (especially cascade face-up exile & randomized bottom-of-library return, storm token copies, and bestow SBA unattaching).
- **`Preme.LegalActions`:**
  - Enumerate `using: :bestow` cast actions using CR 702.103d modified characteristics; expose competing flash `with:` plans cleanly; support `:choose_cast_from_exile` with `max_spell_mv` / `forbid_alternative_costs?` and `:choose_objects` with `min: 0` / `:any_number` from `:battlefield` and `:hand`.
- **PIE reference (D16):**
  - Reviewed `../pie/docs/ARCHITECTURE.md`, `../pie/docs/FLOW.md`, and `../pie-research/pie-findings/README.md`. PREME keeps its pure, event-pipelined architecture and avoids all documented PIE defects: no fast-path bypass on bestowed objects (#2, enforced in both `fast_path?/1` and `fast_characteristics/1`), full Layer-evaluated characteristics for evasion/restrictions/storm/cascade (#6, #7), clean CR 734.1 rollback so unclaimed next-spell cascade/storm effects are never consumed on cancelled casts (#10, #11), explicit apportionment prompt for non-interchangeable simultaneous damage under a finite shield (#18), and explicit PRNG for cascade bottom-of-library randomization.
- **Fresh unit tests:**
  - Add targeted unit tests for each block's core invariants and edge cases:
    - Fear (artifact vs black vs devoid `{B}` creature, Layer 4/5/6 changes);
    - Shadow (bidirectional evasion, `can_block_shadow_as_shadow` vs `can_block_shadow_ignore` including shadow-granted ignore blocker blocking nothing, must-block interaction);
    - Blocker-side predicate restrictions (conjunction of `can_block_only`, controller-relative `cant_block_attackers` under opponent's Aura, `{:cant_block_object, oid}` lock-in);
    - Exalted (single attacker vs two attackers, put-onto-battlefield-attacking exclusion, multiple instances, Layer 6 grant provenance & source removal);
    - Bushido (single trigger when multi-blocked per CR 509.3c, `:blocks` per blocker, multiple instances);
    - Soulshift (self-targeting Spirit in graveyard, MV boundary, exile replacement preventing trigger, ability-loss LKI);
    - Bestow (CR 702.103d castability under Muldrotha/Vizier/Thorn, CR 702.103e fizzle-to-creature fallback with recomputed chars, CR 702.103f SBA unattach including already-`nil` `attached_to` and animated bestowed Aura, CR 702.103c copied bestowed spell preserving `bestowed?` and `entity_id`);
    - Cascade (X-spell MV, empty library without loss, uncastable hit still prompting `:choose_cast_from_exile`, `X=0` free cast, no alt costs, randomized bottom order, countered spell LKI, first-spell-from-exile tracking, unclaimed next-spell skipped in Layers and clean under CR 734.1 rollback);
    - Storm (all-player spell count including departed players before storm spell, excluding copies and responses, countered spell LKI, permanent-spell copy promoting `:copy -> :token` preserving `entity_id` and bypassing `CreateToken` replacements like Doubling Season);
    - Choose-and-move (collapsing `"you may"` into `min: 0`, APNAP simultaneous multi-player collection, CR 305.4 land-put not incrementing `lands_played_this_turn`);
    - Delayed triggers (upkeep `min_turn`, end-of-combat with preserved `source_lki` and `line: nil`, cleanup priority + extra cleanup CR 514.3a, `:dies` CR 400.7e tracked return & repeatable filtered death trigger, conditional flash competing `with:` pause & current-controller sacrifice after control change);
    - Finite prevention shields (partial consumption across simultaneous/sequential damage events, CR 615.6 zero-damage consumption, CR 615.12a unpreventable non-consumption across all prevention kinds, CR 615.7 non-interchangeable split prompt, CR 615.11 locked mass shields, CR 608.2b divided shields, `X=0` no-op);
    - `ScenarioGate` (`keyword:bushido`, `keyword:soulshift`, and new keyword-table entries) and adapter readings (`with:` flash, no-`line` delayed triggers, single-legal `new_targets` excluding unequal divisions).
