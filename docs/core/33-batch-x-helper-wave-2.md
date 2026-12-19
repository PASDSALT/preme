## 33. Batch X: Helper Wave 2

Batch X builds the engine mechanics, 31 templates (across 5 template families), adapter updates (`SCENARIOS.md` 2026-12-08), and interchangeable replacement-order fix required to compile nine helper cards — *Shivan Sand-Mage*, *Suspend*, *Thalia, Guardian of Thraben*, *Icehide Golem*, *Tundra Fumarole*, *Soul Summons*, *Living Death*, *Wear // Tear*, and *Profit // Loss* (plus *Thorn of Amethyst*, *Delay*, *Doom's Time Platform*, *Graven Lore*, *Berg Strider*, *Manifest Dread*, *Vannifar, Evolved Enigma*, and ~102 newly compiling pool cards) — without any card names or card-specific rules in `lib/` (D18) and keeping N-player turn order throughout (D17). *Swirl the Mists* is out of scope for this wave (deferred to a Layer 3 text-change wave).

---

### 33.1 Static Spell Cost Increases (*Thalia, Guardian of Thraben*, *God-Pharaoh's Statue*, *Geist-Fueled Scarecrow*, *Alabaster Leech*, *Boreal Elemental*, CR 107.4a, 113.6, 115.1a–b, 115.3, 115.10a, 118.7, 118.7a, 118.8d, 118.9c–d, 202.3, 202.3e, 601.2b–c, 601.2f)

- **State, Actions, Events, Replacements & Prevention:**
  - Add rule modification `{:rule, {:cost_increase, map()}}` to `Preme.IR.Op.rule_mod()`, `Preme.IR.Validator`, `Preme.Templates.Loader`, and `Preme.Layers.apply_player_rule_mod/3`.
  - No new fields on `%Preme.RuleEffects{}`: `RuleEffects.cost_modifiers` and `Preme.CostModifiers.compute_total_cost/4` already implement CR 601.2f Stage 2 `:increase` modifiers before Stage 3 `:reduce` modifiers while leaving printed `mana_value` untouched (CR 202.3, CR 118.9c–d).
- **Templates & Slots (4 — `cost-increases-and-fuse-1` + `:spell_cost_filter` extension):**
  - Extend existing `:spell_cost_filter` in `Preme.Templates.Slots` to also accept: `"Spells"` (`:any`), `"Sorcery spells"` (`{:type, :sorcery}`), `"Instant spells"` (`{:type, :instant}`), `"White spells"` / `"Blue spells"` / `"Black spells"` / `"Red spells"` / `"Green spells"` (`{:color, c}`), `"Artifact and enchantment spells"` (`{:or, [{:type, :artifact}, {:type, :enchantment}]}`), and `"Artifact, instant, and sorcery spells"` (`{:or, [{:type, :artifact}, {:type, :instant}, {:type, :sorcery}]}`). (Also unlocks 9 cards on existing cost-reduction / uncounterable templates.)
  - Abilities (`templates/abilities.yaml`):
    1. `static_all_players_cost_increase`: `"{spells:spell_cost_filter} cost {cost:mana_cost} more to cast."` -> `%{kind: :static, filter: {:player, :all}, modifications: [{:rule, {:cost_increase, %{filter: "$spells", mana: "$cost"}}}]}` (*Thalia, Guardian of Thraben* L2; also compiles *Thorn of Amethyst*, *Sphere of Resistance*, etc.).
    2. `static_opponents_cost_increase`: `"{spells:spell_cost_filter} your opponents cast cost {cost:mana_cost} more to cast."` -> `%{kind: :static, filter: {:player, :opponent}, modifications: [{:rule, {:cost_increase, %{filter: "$spells", mana: "$cost"}}}]}` (*God-Pharaoh's Statue* L1).
    3. `static_you_cost_increase`: `"{spells:spell_cost_filter} you cast cost {cost:mana_cost} more to cast."` -> `%{kind: :static, filter: {:player, :you}, modifications: [{:rule, {:cost_increase, %{filter: "$spells", mana: "$cost"}}}]}` (*Geist-Fueled Scarecrow* L1, *Alabaster Leech* L1).
    4. `static_opponents_targeting_self_cost_increase`: `"Spells your opponents cast that target {SELF} cost {cost:mana_cost} more to cast."` -> `%{kind: :static, filter: {:player, :opponent}, modifications: [{:rule, {:cost_increase, %{filter: {:targets_object, :self}, mana: "$cost"}}}]}` (*Boreal Elemental* L2).
- **Where it plugs in:**
  - `Preme.IR.Validator`: allow `{:targets_object, :self}` in cost-modifier predicate validation (in addition to `:trigger_filter` mode).
  - `Preme.Layers.apply_player_rule_mod/3`: handle `{:rule, {:cost_increase, spec}}` via `apply_cost_increase_rule/3` (mirroring `apply_cost_reduction_rule/3`), appending `%{kind: :increase, players: players, filter: filter, mana: mana, controller_id: ctrl, source_object_id: source_oid}` into `RuleEffects.cost_modifiers` (resolving any `{:chosen, _}` in `filter` and functioning only on `:battlefield` per CR 113.6).
  - `Preme.CostModifiers`: thread `chosen_targets` from `compute_total_cost/4` into `modifier_applies?/6` and `filter_ok?/6` (`base_ctx` includes `chosen_targets: chosen_targets`), so `{:targets_object, :self}` (already implemented in `Preme.Predicate` using `Enum.any?` across all chosen target refs, CR 115.3) matches once per spell even if a spell (*Seeds of Strength*) targets `{SELF}` multiple times, matches Aura spells targeting `{SELF}` (CR 115.1b), ignores nontargeting spells (*Day of Judgment*, CR 115.10a), and never applies to activated abilities (CR 602.2b).
  - `Preme.Stack`: verify `CostModifiers.compute_total_cost/4` runs uniformly across normal casts, `{X}` casts (after CR 601.2b X choice, CR 107.3a), kicker/additional costs, alternative costs (`flashback`, `without_paying`, `alternative`, `madness`, `bestow`, `dash`, `foretell`, `plot`, `morph`/`megamorph`/`disguise`), cost-helper casts (`convoke`, `improvise`, `delve`), suspend-cast, cascade, and hand-free-cast (*Sram's Expertise*), always applying Stage 2 increases before Stage 3 reductions and never altering `mana_value` (CR 202.3, CR 601.2f).
- **CR rules:** CR 107.3a, CR 107.4a, CR 113.6, CR 115.1a–b, CR 115.3, CR 115.10a, CR 118.7, CR 118.7a, CR 118.8d, CR 118.9c–d, CR 202.3, CR 202.3e, CR 601.2b–c, CR 601.2f, CR 602.2b.

---

### 33.2 Time Counters on Permanents & Suspended Cards, and `"Suspended Card"` Targeting/Mass (*Shivan Sand-Mage*, *Timecrafting*, *Venser's Diffusion*, *Dust of Moments*, *Pestilent Haze*, CR 110.1, 115.1d, 115.2, 122.1, 603.2c, 603.3c–d, 609.3, 700.2b, 702.62a–b)

- **State, Actions, Events, Replacements & Prevention:**
  - Add `:suspended_card` predicate to `Preme.Predicate`, `Preme.IR.Op`, `Preme.IR.Validator`, and `Preme.Templates.Loader`.
  - Add `:battlefield_and_exile` zone selector to `{:objects_in, zone_selector, Predicate.t()}` in `Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Templates.Loader`, and `Preme.IR.Eval`.
  - No new events: reuses `%Events.AddCounter{}` and `%Events.RemoveCounter{}` (with existing `:time_counter_removed` per removed counter per CR 603.2c and `:last_time_counter_removed` once when remaining time counters hit `0` per CR 702.62a).
- **Templates (8 — `suspend-and-time-2`):**
  - Subjects (`templates/subjects.yaml`):
    1. `target_permanent_or_suspended_card` (`domain: object`): `"target permanent or suspended card"` -> target filter `{:or, [:permanent, :suspended_card]}` (*Shivan Sand-Mage* L1/L2).
    2. `target_permanent_with_counter_or_suspended_card` (`domain: object`): `"target permanent with a {k:counter_kind} counter on it or suspended card"` -> target filter `{:or, [{:and, [:permanent, {:has_counter, "$k"}]}, :suspended_card]}` (*Shivan Sand-Mage* L1/L3).
    3. `target_nonland_permanent_or_suspended_card` (`domain: object`): `"target nonland permanent or suspended card"` -> target filter `{:or, [{:and, [:permanent, {:not, {:type, :land}}]}, :suspended_card]}` (*Venser's Diffusion* L1).
    4. `mass_each_permanent_and_suspended_card` (`domain: mass_singular`): `"each permanent and each suspended card"` -> `{:objects_in, :battlefield_and_exile, {:or, [:permanent, :suspended_card]}}` (*Dust of Moments* L1).
    5. `mass_each_permanent_with_counter_and_suspended_card` (`domain: mass_singular`): `"each permanent with a {k:counter_kind} counter on it and each suspended card"` -> `{:objects_in, :battlefield_and_exile, {:or, [{:and, [:permanent, {:has_counter, "$k"}]}, :suspended_card]}}` (*Dust of Moments* L1).
  - Clauses (`templates/clauses.yaml`):
    6. `remove_counters_plural`: `"Remove {count:plural_number} {counter:counter_kind} counters from {target:object_subject}."` -> `{:modify_counters, :remove, "$target", "$counter", "$count"}` (*Shivan Sand-Mage* L1/L2).
    7. `remove_x_counters`: `"Remove X {counter:counter_kind} counters from {target:object_subject}."` -> `{:modify_counters, :remove, "$target", "$counter", :x}` (*Timecrafting* L1).
    8. `remove_counters_plural_mass`: `"Remove {count:plural_number} {counter:counter_kind} counters from {target:mass_singular_subject}."` -> `{:modify_counters, :remove, "$target", "$counter", "$count"}` (*Pestilent Haze* L1, *Dust of Moments* L1).
- **Where it plugs in:**
  - `Preme.Predicate`:
    - `:suspended_card` matches iff `zone == :exile` AND `Map.get(counters, "time", 0) > 0` AND `Enum.any?(chars.abilities, &(&1.kind == :suspend))` (matching `Preme.Characteristics.suspended?/2` and CR 702.62b). An exiled non-suspend card with time counters, an exiled suspend card with 0 time counters, a face-down exiled card, and a suspend card in graveyard/hand all fail `:suspended_card`.
    - Ensure `Predicate.context_for_object/2` supplies `counters: obj.counters` (and `zone: obj.zone`) everywhere targeting and `Eval` evaluate `:suspended_card` and `{:has_counter, k}`.
  - `Preme.Targeting`: ensure `candidate_objects/4` includes `:exile` objects whenever the target filter references `:suspended_card` (recursively inside `{:or, ...}` / `{:and, ...}`), applies hexproof/shroud/protection only to battlefield permanents (an exiled card has no controller and hexproof functions only on the battlefield per CR 113.6 / 702.11b), and revalidates targets at resolution under CR 608.2b (e.g., if a suspended card loses its last time counter or leaves exile before resolution, it is no longer a legal `"suspended card"` target).
  - `Preme.IR.Eval`: add `{:objects_in, :battlefield_and_exile, pred}` scanning `Zones.objects(state, :battlefield) ++ Zones.objects(state, :exile)` and filtering with `Predicate.matches_object?/3` against `chars_map` (so *Dust of Moments* updates battlefield permanents and exiled suspended cards simultaneously in one batch).
  - `Preme.Effects.VM` & `Preme.EventPipeline`:
    - Verify `{:modify_counters, :remove | :add, subj, kind, amount_expr}` in `VM` resolves both `:battlefield` and `:exile` objects, treats `amount <= 0` (e.g. `X = 0` on *Timecrafting*) as a clean no-op without emitting counter events, and allows `{:return_to_hand, ...}` (*Venser's Diffusion*) to move an exiled suspended card to its owner's hand.
    - `EventPipeline` `RemoveCounter` already caps removed count at `min(current, amt)` (CR 122.1) and works on exiled objects; verify `AddCounter` also permits adding counters to live `:exile` objects (without requiring `zone == :battlefield`, while counter replacements on permanents still apply only to `:battlefield` permanents).
    - Verify `Preme.Triggers` emits `:time_counter_removed` once for each removed time counter (CR 603.2c — *Dinosaurs on a Spaceship* triggers twice when *Shivan Sand-Mage* removes 2 counters at once) and `:last_time_counter_removed` once only when remaining time counters transition from `> 0` to `0` (CR 702.62a — *Riftmarked Knight* and suspend's cast trigger).
- **CR rules:** CR 110.1, CR 113.6, CR 115.1d, CR 115.2, CR 122.1, CR 603.2c, CR 603.3c–d, CR 608.2b, CR 609.3, CR 700.2b, CR 702.11b, CR 702.62a–b.

---

### 33.3 Exiling with Time Counters and Granting Suspend (*Suspend*, *Delay*, *Doom's Time Platform*, CR 101.2, 111.7, 113.2c, 118.8, 118.9a, 118.9d, 400.7, 400.7h, 400.7j, 406.3, 601.2h, 608.2b–c, 608.2g, 614.1a, 701.6a–b, 701.13a, 702.62a–d, 704.5d)

- **State, Actions, Events, Replacements & Prevention:**
  - Add IR ops `{:exile_and_suspend, subject_expr(), pos_integer()}` and `{:counter_and_suspend, subject_expr(), pos_integer()}` to `Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Templates.Loader`, and `Preme.Effects.VM`.
  - Allow optional `move: %Events.MoveZone{to: :exile, ...}` on `%Events.CounterStackObject{}` and update `Preme.Replacements.lower/3` for `%Events.CounterStackObject{}` to preserve a pre-supplied `ev.move` after the `cant_be_countered?` drop check (CR 614.15, CR 616.1a, CR 701.6a), so Stage 1 replacements still honor `"can't be countered"` and leave-stack replacements while redirecting the countered spell from graveyard to `:exile`.
  - Register a `duration: :permanent` `%Preme.ContinuousEffect{}` in Layer 6 locked to `affected_object_ids: MapSet.new([exiled_oid])` granting `%{kind: :suspend, count: nil, cost: nil}` with `source_object_id: ctx.source_object_id`, `source_entity_id: ctx.source_entity_id`, and `source_line: ctx.line`. Because `exiled_oid` is fresh per zone change (CR 400.7), the grant expires automatically the instant the card leaves `:exile`.
- **Templates (3 — `suspend-grant-and-snow-1`):**
  1. `exile_target_with_time_counters_gains_suspend` (`clauses.yaml`): `[exile with counters {target:object_subject} {count:plural_number}]` -> `{:exile_and_suspend, "$target", "$count"}` (*Suspend* L1).
  2. `counter_spell_exile_with_time_counters_gains_suspend` (`clauses.yaml`): `[counter spell with exile replacement {target:spell_subject} {count:plural_number}]` -> `{:counter_and_suspend, "$target", "$count"}` (*Delay* L1).
  3. `exile_gy_target_with_time_counters_gains_suspend` (`clauses.yaml`): `[exile from graveyard with counters {target:gy_exile_single_subject} {count:plural_number}]` -> `{:exile_and_suspend, "$target", "$count"}` (*Doom's Time Platform* L1).
- **Where it plugs in:**
  - **`Preme.Effects.VM`:**
    - `{:exile_and_suspend, target_subj, count}`: resolves target object (`:battlefield` permanent or `:graveyard` card), moves it to `:exile` (`face_down?: false, reason: :effect`) via `EventPipeline.apply_all_and_continue/4`. In the continuation, inspects the resulting `%Events.MoveZone{to: :exile, new_object_id: exiled_oid}`: if `exiled_oid` is live in `:exile` (CR 400.7j — tokens still enter exile briefly and cease to exist on post-resolution SBAs per CR 704.5d and never trigger on upkeep):
      1. Places `count` `"time"` counters on `exiled_oid` via `%Events.AddCounter{object_id: exiled_oid, kind: "time", amount: count, by_player_id: ctx.controller_id, from_effect?: true}` (CR 122.1).
      2. Checks `Characteristics.get(state, exiled_oid)` for `Enum.any?(chars.abilities, &(&1.kind == :suspend))`. Only if **false** (never duplicating suspend on *Durkwood Baloth*, CR 113.2c) AND `obj.kind == :card`, emits `%Events.RegisterContinuousEffect{}` with `duration: :permanent`, `filter: {:object_id, exiled_oid}`, `affected_object_ids: MapSet.new([exiled_oid])`, `source_object_id: ctx.source_object_id`, `source_entity_id: ctx.source_entity_id`, `source_line: ctx.line`, `modifications: [{:layer6, {:grant_ability, %{kind: :suspend, count: nil, cost: nil}}}]`.
    - `{:counter_and_suspend, target_subj, count}`: resolves target spell on `:stack` and executes `%Events.CounterStackObject{object_id: spell_oid, move: %Events.MoveZone{object_id: spell_oid, to: :exile, controller_id: owner_id, reason: :countered, position: :top}}` via `EventPipeline.apply_all_and_continue/4`. If the spell can't be countered (*Koma, World-Eater*, CR 101.2), Stage 1 prevents `CounterStackObject` so no `%Events.MoveZone{to: :exile}` occurs and the continuation is a clean no-op (no counters, no suspend grant). If countered and exiled as a live `:card` (`exiled_oid` in `:exile`), puts `count` `"time"` counters on `exiled_oid` and registers the same Layer 6 `:suspend` grant if it does not already have `:suspend`.
  - **`Preme.Layers` & `Preme.Characteristics` (Granted suspend trigger provenance — Planner Trap #5):**
    - Ensure `Layers.collect_active_object_ids/1` includes `:exile` objects targeted by floating `ContinuousEffect`s (and exits `fast_path?` whenever a floating effect targets an exiled object).
    - Extract `Characteristics.synthesize_suspend_triggers(ab_id, line, from_oid, from_opts)` (reused by both printed `synthesize_keyword_triggers/1` and granted abilities) producing the upkeep remove-counter trigger (`filter: :controller`, where controller of an exiled card is its `owner_id` per CR 109.5, `condition: :is_suspended`) and the `:last_time_counter_removed` cast trigger (`filter: :self`).
    - In `Layers.grant_stamped_ability/4`, add an explicit clause for `%{kind: :suspend}` that calls `Characteristics.synthesize_suspend_triggers(ab_id, line, trigs_from, from_entity_id: from_eid, from_line: line)`, stamps `granted?: true` on both triggers, and puts `:suspend` into `acc.keywords`. That preserves `from_entity_id` and `from_line` onto both triggers so scenario references `{ trigger: bolt, from: delay_a, line: 1 }` and `{ trigger: arbiter_a, from: susp_a, line: 1 }` match in `stack` and `trigger_order`.
  - **`Preme.Stack.cast_spell_during_resolution/5`:** Verify that suspend's last-time-counter cast trigger (`without_paying?: true`) enforces mandatory additional costs (e.g., *Bone Splinters* sacrifice), external cost increases (*Thalia*), optional additional costs (*Burst Lightning* kicker), and forbids choosing another alternative cost (*Blasphemous Edict*, CR 118.9a, CR 702.62d), refusing the cast and leaving the card exiled when unpayable (CR 601.2h).
- **CR rules:** CR 101.2, CR 109.5, CR 111.7, CR 113.2c, CR 118.8, CR 118.9a, CR 118.9d, CR 400.7, CR 400.7h, CR 400.7j, CR 406.3, CR 601.2h, CR 608.2b–c, CR 608.2g, CR 614.1a, CR 701.6a–b, CR 701.13a, CR 702.62a–d, CR 704.5d.

---

### 33.4 Snow Mana Symbol `{S}`, Snow-Source Mana Tracking, Paying `{S}`, and `D1Solver` Integration (*Icehide Golem*, *Arcum's Astrolabe*, CR 106.1b, 106.3, 106.11, 107.4h, 113.7a, 118.7a, 118.7g, 202.3, 205.4a–b, 205.4g, 601.2f, 602.2b)

- **State, Actions, Events, Replacements & Prevention:**
  - **`Preme.ManaCost`:** Add `:S` to `cost_key()` (`@symbol_map` `"S" => :S`, `canonicalize_key(:S) -> {:ok, :S}`, `format/1` printing `"{S}"`, `mana_value/2` counting `1` per `:S` per CR 202.3, `colors/1` contributing no color per CR 107.4h). `:S` is NOT added to `@mana_types` (CR 106.1b: snow is neither a color nor a type of mana — the six mana types remain `:W, :U, :B, :R, :G, :C`).
  - **`Preme.ManaPool`:**
    - Add `snow_source?: boolean()` (default `false`) to `special_unit()`. Plain non-snow units stay unboxed in `mana` counts; a unit produced by a snow source is recorded in `units` with `snow_source?: true` (and `expire_eot_persistence/1` keeps any unit with `snow_source?: true` when clearing `persist_until_eot?: false`, deleting only completely plain units).
    - Extend `unit_key()` / `payment_allocation()` to accept 3-tuple unit keys `{mana_type(), mana_restriction() | nil, boolean()}` (where `boolean()` is `snow_source?`) alongside existing 2-tuple `{mana_type(), mana_restriction() | nil}` and plain `mana_type()` keys so all existing callers remain backward-compatible while `D1Solver` and `PaymentPlanner` can pin exact `(type, restriction, snow_source?)` units.
    - Add `ManaPool.unit_class_counts/1` returning `[{{mana_type(), mana_restriction() | nil, boolean()}, pos_integer()}]` (keeping `restriction_counts/1` intact for existing callers) and `ManaPool.usable_snow_count/2`.
    - Extend `ManaPool.spend_tracked_with_effects/5` (or add `spend_tracked_detailed/5`) to also return `snow_spent :: non_neg_integer()`, counting the exact number of `snow_source?: true` units consumed. Have `ManaPool.validate_payment_with_units/4` materialize a legal witness of 3-tuple `{mt, restriction, snow?}` entries in `prefer_units` whenever `{:S, s}` (`s > 0`) is present (only assigning snow units toward `{S}` from mana types `t` with `alloc[t] > cost[t]`, or all types when `any_type?: true`, so a `{G}{S}` payment from `{G (snow), G (nonsnow), R (snow), R (nonsnow)}` with plain allocation `%{G: 1, R: 1}` spends `G (nonsnow)` + `R (snow)` rather than illegally spending `G (snow)` + `R (nonsnow)`!). When `spend_tracked` spends remaining unpinned units, prefer non-snow units for non-`{S}` generic/colored demands so snow mana stays available for later `{S}` costs.
  - **`Preme.Events.AddMana` & `Preme.Events.SpendMana`:**
    - Add `snow_source?: boolean()` (default `false`) to `%Events.AddMana{}` and `snow_spent: non_neg_integer()` (default `0`) to `%Events.SpendMana{}`.
  - **`Preme.GameState` persistence (`@format_version`):** Bump `@format_version` from `9` to `10` (covering `ManaPool.special_unit.snow_source?`, `GameObject.Meta.snow_mana_spent`, `LKI.snow_mana_spent`, `active_face: :both`, and `face_down_kind: :manifest | :cloak`), and update `GameState.valid_saved_objects?/1` to accept `active_face in [1, 2, :both]` and validate `meta.snow_mana_spent`.
- **Templates & Slots (0 new templates — slot & loader extension):**
  - Remove the `{S}` rejection naturally via `Preme.ManaCost.parse/1` in `Preme.CardLoader` (unlocking *Icehide Golem* and *Arcum's Astrolabe* immediately).
  - Extend `@known_literal_brace_re`, `@canonical_mana_cost_re`, and `@canonical_mana_cost_x_re` in `Preme.Templates.Slots` to accept `S` (allowing `{S}` in `mana_cost`, `cost_list`, `cycling_mana_cost`, and `x_mana_cost` — unlocking ~19 snow activated-ability and cumulative-upkeep cards such as *Chilling Shade*, *Frost Raptor*, *Frostpeak Yeti*, *Icebind Pillar*, *Mouth of Ronom*, *Thermopod*).
- **Where it plugs in:**
  - **`Preme.EventPipeline` (`AddMana` & CR 106.11):**
    - On `%Events.AddMana{mana_type: mt, source_id: src_id}`:
      - CR 106.11: if `mt == :S`, convert `mt` to `:C` before adding to `ManaPool`.
      - CR 106.3 / CR 113.7a / CR 205.4g: determine `snow_source?` by reading `Characteristics.get(state, src_id)` (falling back to `state.lki[src_id].characteristics` if the source already left the battlefield as a sacrifice cost!) and checking `:snow in source_chars.supertypes` (preserving `ev.snow_source?` if explicitly pre-stamped). Pass `snow_source?: snow_source?` to `ManaPool.add_special/4` and stamp it on the emitted `%Events.AddMana{}`.
  - **`Preme.CostModifiers.subtract_mana/3` (CR 107.4h, CR 118.7a, CR 118.7g):**
    - Generic reductions (`{:generic, amt}`) reduce **only** `:generic` — never `:S` (CR 107.4h, CR 118.7a: *Foundry Inspector* does not reduce *Icehide Golem*, *Heartstone* reduces *Frostpeak Yeti* `{1}{S}` to `{S}` and does not reduce *Frost Raptor* `{S}{S}`).
    - Snow reductions (`{:S, amt}` in `delta`) reduce **`:generic`** mana by `amt`, flooring at `0` (CR 118.7g: sacrificing *Icehide Golem* to *Blast-Furnace Hellkite*'s artifact offering reduces `{7}{R}{R}` by `{1}` generic to `{6}{R}{R}`).
  - **`Preme.ManaPool` (`can_pay?`, `validate_payment_with_units`, `payment_choices`, `unambiguous_payment`):**
    - In `expand_payable_costs/2`: when `any_type?: true` (CR 106.1b, CR 107.4h, CR 118.14 — *Vizier of the Menagerie*), convert all non-`:S` components (`:W, :U, :B, :R, :G, :C, :generic`) into `:generic`, while **strictly preserving `{:S, s}` intact**! `"Spend mana as though it were mana of any type"` NEVER waives the snow-source requirement.
    - **Exact feasibility & allocation check (Hall's condition for `{S}` + typed demands):** Because every snow unit has some concrete type `t in [:W, :U, :B, :R, :G, :C]` and can pay either its color `t` or `{S}` or `:generic`, checking only `usable[t] >= cost[t]` and `usable_snow >= s` is **insufficient** (e.g., pool `{G (snow), R (nonsnow)}` cannot pay `{G}{S}`, because the only `{G}` is also the only snow unit). Let `snow_usable[t]` be the count of usable `snow_source?: true` units of type `t`; after paying `cost[t]`, at most `min(snow_usable[t], usable[t] - cost[t])` snow units of type `t` remain free to pay `{S}`:
      $$\text{free\_snow} = \sum_{t \in \text{WUBRGC}} \min\bigl(\text{snow\_usable}[t],\ \text{usable}[t] - \text{cost}[t]\bigr)$$
      By Hall's marriage theorem on the bipartite graph between usable pool units and demands `(W, U, B, R, G, C, S, generic)`, `concrete_cost` is payable **if and only if**:
      1. `usable[t] >= cost[t]` for every `t in @mana_types`,
      2. `free_snow >= s`, AND
      3. `total_usable >= ManaCost.mana_value(concrete_cost)`.
      For validating an explicit allocation `alloc` + `pinned_units`, apply the exact same formula to the allocated units' snow capacities (`alloc_snow_cap[t]`): `Σ_t min(alloc_snow_cap[t], alloc[t] - cost[t]) >= s` (reducing to `Σ_t alloc_snow_cap[t] >= s` when `any_type?: true` since `cost[t] = 0`).
  - **`Preme.CostSolver`:** Update `validate_cost_helpers/6`, `solve_pool_with_helpers/6`, and `select_lands_for_helpers/7` so `:S` is never paid by Convoke, Improvise, or Delve (CR 107.4h: Convoke pays colored or generic, Improvise/Delve pay generic only; none produces snow mana), and respects the exact `free_snow >= s` condition when `s > 0`.
  - **`Preme.PaymentPlanner.D1Solver` & `Preme.PaymentPlanner.Prober` (fitting `{S}` cleanly into §23.3):**
    - **`Prober`:** Because `Prober` activates sources through the real engine into an empty pool, `outcome.mana_added` carries `snow_source?: true` on units from snow permanents automatically; additionally update `Prober`'s probe-pool seeding (`drive_probe/7`, `seed_allocation_for_cost/1`, and `can_complete_second_probe?/4`) to seed `n` `{:C, snow_source?: true}` units via `ManaPool.add_special/4` for each `{:S, n}` in an ability's mana cost so mana abilities with `{S}` in their activation cost are properly discovered.
    - **`D1Solver` graph:**
      1. Partition pool, `:single`, `:bundle`, and `:filter` outcomes using `ManaPool.unit_class_counts/1` -> `{{type, restriction, snow?}, count}`.
      2. Split outer hubs into 12 nodes `{:m_outer, mt, snow?}` (`mt in @mana_types`, `snow? in [false, true]`):
         - Every `{:m_outer, mt, snow?}` connects to `{:demand, mt}`, `{:demand, {:hybrid, mt, _}}`, and `{:demand, :generic}` (when `any_type? == true`, `{:demand, :generic}` has capacity `ManaCost.mana_value(cost) - s`, keeping `{:demand, :S}` separate!).
         - **ONLY** `{:m_outer, mt, true}` (`snow? == true`) connects to `{:demand, :S}` (`cap = s`, `cost = 0`, meta `{:outer_pay, mt}`).
         - Thus, in a mixed cost like `{1}{S}` or `{G}{S}`, the flow graph mathematically enforces Hall's theorem and NEVER spends snow mana on `{1}` or `{G}` when `{S}` needs it!
      3. Filter inputs (`accepted_filter_input_types`): track whether a 1-for-1 filter's input cost is `{S}` (`requires_snow_input?: true`, accepting all six `@mana_types` when `snow? == true`), admitting only `snow? == true` units into `f.in_node` when required.
      4. `bundle_outcome_class/4`: include `snow?` in the canonical tuple `{canon_type, restricted?, snow?, outer_usable?, filter_mask, count}` and check `not f.requires_snow_input? or snow?` when building `filter_mask` so `:bundle_choice` pruning never conflates snow and non-snow units.
      5. **Policy-cost tie-break (`unit_spend_cost/3` in §23.3):** Keep all 12 policy-cost levels and radices identical (`@min_unit_spend_cost = 10`, `@tagged_filter_weight = 10^6`, etc.) and refine level 12 `unit_spend_cost(type, restriction, snow?)` to prefer retaining snow mana floating when non-snow mana of the same restriction and coloredness can pay:
         - restricted colorless: nonsnow `10`, snow `11`
         - restricted colored: nonsnow `12`, snow `13`
         - unrestricted colorless: nonsnow `100`, snow `101`
         - unrestricted colored: nonsnow `102`, snow `103`
         Notice `10..13 < 100..103` and `13 < 20`, `103 < 200`, preserving every existing §23.3 invariant (pool-first, restricted before unrestricted, colorless before colored, fewer mana on `{2/X}` branches, ascending `oid_rank` strictly above unit spend) while breaking ties in favor of conserving snow mana!
      6. `extract_outer_unit_allocation/1` & filter `inner_pay`: emit 3-tuple `{mt, restr, snow?}` keys in `plan.unit_allocation` (and `inner_pay`) so `ManaPool.spend_tracked_with_effects` spends the exact snow/non-snow units chosen by the flow!
      7. Extend the existing `StreamData` property test for `D1Solver` with generators producing snow sources (`snow_source?: true` in pool, `:single`, `:bundle`, `:bundle_choice`, `:filter`) and `{S}` demands (including mixed `{1}{S}`, `{G}{S}`, `{2/W}{S}`, and `any_type?: true` with `{S}`), verifying both `D1Solver.solve/5` and `D1Solver.feasible?/5` against the independent exhaustive reference!
- **CR rules:** CR 106.1b, CR 106.3, CR 106.11, CR 107.4h, CR 113.7a, CR 118.7a, CR 118.7g, CR 118.14, CR 202.3, CR 205.4a–b, CR 205.4g, CR 601.2f, CR 602.2b.

---

### 33.5 Snow Mana Spent to Cast a Spell (*Tundra Fumarole*, *Graven Lore*, *Berg Strider*, CR 106.3, 106.4, 107.3c, 107.4h, 400.7, 400.7a, 400.7d, 500.5, 502.3, 514.2, 608.2c, 608.3a, 611.2a, 701.22a–b, 707.2, 707.10)

- **State, Actions, Events, Replacements & Prevention:**
  - Record `snow_mana_spent: non_neg_integer()` (default `0`) in:
    1. `stack_data` of a cast spell on `:stack` (`Preme.Stack`),
    2. `%Preme.GameObject.Meta{snow_mana_spent: non_neg_integer()}` (default `0`), copied from `stack_data.snow_mana_spent` ONLY when a cast permanent spell resolves from `:stack` to `:battlefield` (CR 400.7a, CR 400.7d, CR 608.3a; reset to `0` on every other zone change per CR 400.7, never copied onto permanent or spell copies per CR 707.2 / CR 707.10, and `0` when a creature enters without being cast such as via *Zombify*!),
    3. `%Preme.LKI{snow_mana_spent: non_neg_integer()}` (so an ETB trigger of *Berg Strider* still reads `snow_mana_spent` via LKI if *Berg Strider* leaves the battlefield before its trigger resolves, CR 608.2h).
  - Add value expression `:snow_mana_spent` to `Preme.IR.Op.value_expr()`, `Preme.IR.Validator`, `Preme.Templates.Loader`, and `Preme.IR.Eval`.
- **Templates & Slots (3 — `suspend-grant-and-snow-1` + `:dynamic_value` extension):**
  - Extend `@dynamic_value_map` in `Preme.Templates.Slots` with `"the amount of {S} spent to cast {SELF}" => :snow_mana_spent`.
  - Clauses (`templates/clauses.yaml`):
    1. `add_persistent_mana_per_snow_spent`: `[mana proportional to snow payment {mana:mana_symbols}]` -> `{:add_mana, "$mana", :snow_mana_spent, %{persist_until_eot?: true}}` (*Tundra Fumarole* L1).
    2. `scry_x_where_x`: `"Scry X, where X is {val:dynamic_value}."` -> `{:scry, :controller, "$val"}` (*Graven Lore* L1).
    3. `if_snow_spent_skip_next_untap`: `"If {S} was spent to cast {SELF}, {target:object_subject} doesn't untap during its controller's next untap step."` -> `{:if, {:cmp, :gte, :snow_mana_spent, 1}, {:skip_next_untap, "$target", :controllers_next}, nil}` (*Berg Strider* L1; matching existing `["skip_next_untap", "$target", "controllers_next"]` IR).
- **Where it plugs in:**
  - **`Preme.EventPipeline` (`SpendMana`):** Capture `snow_spent` from `ManaPool.spend_tracked_detailed/5` and stamp `snow_spent: snow_spent` onto the emitted `%Events.SpendMana{}`.
  - **`Preme.Stack`:**
    - When committing a cast spell's mana payment, sum `ev.snow_spent` across the `%Events.SpendMana{}` event(s) that paid the spell's total cost (including additional/kicker/tax mana, per CR 107.4h) and store `snow_mana_spent: total_snow_spent` in `stack_data`.
    - When resolving a permanent spell onto `:battlefield` (`resolve_permanent_spell`), pass `snow_mana_spent: if(cast?, do: Map.get(sd_map, :snow_mana_spent, 0), else: 0)` in `MoveZone.meta` -> `GameObject.reset_for_zone` -> `meta.snow_mana_spent`.
    - When resolving a spell or ability in `VM`, pass `snow_mana_spent` in `ctx` (or read from live `state.objects[src_oid]` / `state.lki[src_oid]`).
  - **`Preme.Effects.VM`:**
    - In `build_copy_template` (spell copies, CR 707.10): explicitly reset `snow_mana_spent: 0` in the copy's `stack_data` so copies of *Tundra Fumarole* add `0` mana and copies of *Graven Lore* scry `0` (skipping scry per CR 701.22b).
    - Verify `{:add_mana, mana_map, :snow_mana_spent, %{persist_until_eot?: true}}` is a clean no-op when `factor == 0` (already gated by `factor > 0` in `VM`), and uses `ManaPool.add_persistent` + `expire_eot_persistence` (CR 106.4, CR 500.5, CR 514.2).
    - Verify `{:scry, :controller, :snow_mana_spent}` is a clean no-op with no prompt and no `CardsShown` when `0` (CR 701.22b).
    - Verify `{:if, {:cmp, :gte, :snow_mana_spent, 1}, ...}` applies the existing skip-next-untap effect once even when multiple `{S}` were spent (*Berg Strider*).
  - **`Preme.IR.Eval`:** Evaluate `:snow_mana_spent` by reading `stack_data[:snow_mana_spent]` (for a `:stack` spell) or `meta.snow_mana_spent` (for a `:battlefield` permanent or its `LKI` snapshot), defaulting to `0`.
- **CR rules:** CR 106.3, CR 106.4, CR 107.3c, CR 107.4h, CR 400.7, CR 400.7a, CR 400.7d, CR 500.5, CR 502.3, CR 514.2, CR 608.2c, CR 608.2h, CR 608.3a, CR 611.2a, CR 701.22a–b, CR 707.2, CR 707.10.

---

### 33.6 *Living Death*'s Exile, Sacrifice, and Return (*Living Death*, *Living End*, *Scrap Mastery*, CR 101.4, 108.2b, 111.6, 400.7h, 603.3b, 603.6a, 603.10a, 608.2c, 614.1a, 614.6, 701.13a, 701.21a, 704.3, 704.5d)

- **State, Actions, Events, Replacements & Prevention:**
  - Add IR op `{:living_swap, CardDefinition.card_type()}` to `Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Templates.Loader`, `Preme.Effects.VM`, and `Preme.Projection.Descriptions`.
  - No new events: executes strictly through existing `%Events.MoveZone{}` (`reason: :effect` for exile, `reason: :sacrifice` for sacrifice, `reason: :effect` for return to battlefield) via `EventPipeline.apply_all_and_continue/4`, with zero state-based actions between the three phases (CR 608.2c, CR 704.3).
- **Templates & Slots (1 — `cost-increases-and-fuse-1` + 1 new slot):**
  - New slot kind `:living_swap_type` in `Preme.Templates.Slots`: closed lowercase singular permanent type word used with `{=what}s` pluralization (`"artifact" => :artifact`, `"creature" => :creature`, `"enchantment" => :enchantment`, `"land" => :land`, `"planeswalker" => :planeswalker`).
  - Clause (`templates/clauses.yaml`):
    1. `each_player_exile_gy_sac_bf_return_exiled`: `[symmetric exile and zone exchange {what:living_swap_type}]` -> `{:living_swap, "$what"}` (*Living Death* L1; also compiles *Living End* and *Scrap Mastery*).
- **Where it plugs in:**
  - **`Preme.Effects.VM`:** Execute `{:living_swap, card_type}` as three chained `EventPipeline.apply_all_and_continue/4` stages within one spell resolution (so SBAs never run mid-resolution per CR 704.3, and all triggers from all three stages queue and stack in APNAP order only after the spell finishes resolving per CR 603.3b):
    1. **Phase 1 — Simultaneous Exile from Graveyards:** In `GameState.apnap_order(state)` order, collect all `obj.kind == :card` objects in `{:graveyard, pid}` whose `Characteristics.get/2` has `card_type in chars.types`. Move all of them simultaneously to `:exile` (`face_down?: false, reason: :effect`). In the continuation (`:after_living_swap_exile`), inspect the executed `%Events.MoveZone{to: :exile, new_object_id: new_oid}` events and record `exiled_by_player = [{pid, new_oid}, ...]` ONLY for cards actually exiled in Phase 1 (CR 400.7j).
    2. **Phase 2 — Simultaneous Sacrifice from Battlefield:** In `apnap_order`, collect all live `:battlefield` permanents whose effective `controller_id == pid` and `card_type in chars.types` (sacrificing bypasses indestructible per CR 701.21a; tokens are sacrificed too and remain in graveyards until post-resolution SBAs per CR 704.5d, where `obj.kind == :token` automatically excludes them from card counts such as Undergrowth per CR 108.2b / CR 111.6!). Move all of them simultaneously to `{:graveyard, obj.owner_id}` with `reason: :sacrifice` (if a replacement like *Scorching Dragonfire* redirects a sacrificed creature to `:exile`, its `new_object_id` is NOT in `exiled_by_player` so it stays in exile per CR 614.6!). Because all creatures are sacrificed in one simultaneous batch, dies triggers (*Vengeful Bloodwitch*) see all of them via CR 603.10a look-back, and sacrificed ETB observers (*old Dazzling Angel*) are already gone before Phase 3.
    3. **Phase 3 — Simultaneous Return of Phase-1 Exiled Cards:** Filter `exiled_by_player` to `{pid, oid}` still live in `:exile`, and move all of them simultaneously to `:battlefield` (`controller_id: pid`, `reason: :effect`) via `EventPipeline.apply_all_and_continue/4`. All returning permanents enter simultaneously (so returning *Dazzling Angel* sees returning *Savannah Lions* per CR 603.6a, *Golgari Raiders*'s undergrowth ETB replacement sees all Phase-2 sacrificed creature cards in the graveyard while ignoring Phase-2 creature tokens, and APNAP ETB replacement choices pause and resume cleanly).
- **CR rules:** CR 101.4, CR 108.2b, CR 111.6, CR 400.7h, CR 603.3b, CR 603.6a, CR 603.10a, CR 608.2c, CR 614.1a, CR 614.6, CR 701.13a, CR 701.21a, CR 704.3, CR 704.5d.

---

### 33.7 Fuse (*Wear // Tear*, *Profit // Loss*, CR 118.9a–d, 202.3d, 307.1, 400.7g, 601.2b–c, 601.2f, 608.2b, 608.2g, 701.6a, 702.34a, 702.102a–d, 707.2, 707.10, 707.10c, 709.3a–b, 709.4a–d)

- **State, Actions, Events, Replacements & Prevention:**
  - Extend `Preme.GameObject.active_face` and `Preme.LKI.active_face` type from `1 | 2` to `1 | 2 | :both` (reset to `1` on leaving `:stack` / `:battlefield` per CR 400.7).
  - Add `:fuse` keyword to `templates/keywords.yaml`, `Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Templates.Loader`, `Preme.Templates.Slots`, `Preme.Characteristics.source_zones/2` (`[:hand, :stack]`, CR 702.102a), `Preme.Projection.Descriptions`, `Preme.Oracle.Expectations`, and `Preme.Oracle.PlainDataCheck`.
  - Add `face_slots: [%{face: 1 | 2, slot_ids: [TargetSpec.slot_id()]}] | nil` to fused spell `stack_data` (and `:choose_targets` / `:choose_new_targets` prompt options) so both the engine and adapter preserve the exact left-half / right-half target partition.
- **Templates (1 — `cost-increases-and-fuse-1`, shared by *Wear // Tear* and *Profit // Loss*):**
  1. `keyword:fuse` (`templates/keywords.yaml`): `"fuse"` (*Wear // Tear* L2; compiles 9 Fuse split cards including *Wear // Tear*, *Profit // Loss*, *Alive // Well*, *Down // Dirty*, *Far // Away*, *Protect // Serve*, *Ready // Willing*, *Toil // Trouble*, *Turn // Burn*).
- **Where it plugs in:**
  - **`Preme.CardDefinition.effective_base/3`:**
    - Add a clause for `(%CardDefinition{layout: "split", faces: [f1, f2]} = card, :stack, :both)` returning `{combined, [f1.name, f2.name]}` (identical combined characteristics to off-stack split cards: merged `mana_cost`, summed `mana_value`, unioned `colors` in WUBRG order, unioned `supertypes`/`types`/`subtypes`, concatenated `f1.abilities ++ f2.abilities`, and `split_names = [f1.name, f2.name]` per CR 202.3d, CR 702.102b, CR 709.4d!).
    - Ensure `Preme.Layers` preserves `names: [f1.name, f2.name]` on `:stack` when `split_names != nil` so `Projection` reports `names: [f1.name, f2.name]` for fused split spells (matching `name: [Turn, Burn]` in `SCENARIOS.md` 2026-12-08) while single-half split spells keep `names: nil` / single `name`.
  - **`Preme.Stack`:**
    - `validate_cast_face(state, obj, [1, 2])`: accept and return `{:ok, :both}` **iff** `obj.base.layout == "split"`, `:fuse in chars.keywords` via `Characteristics.get(state, obj.id)` (single characteristics read path per D16), AND `obj.zone == {:hand, player_id}` (CR 702.102a — strictly rejecting `face: [1, 2]` from `:exile` via *Cascade*/*Etali*/*Chandra*/*Redcap Gutter-Dweller*, from `:graveyard` via *Flashback*, or on non-fuse split cards like *Dead // Gone*!).
    - Cast-time permission & MV checks: fuse is NOT an alternative cost (CR 702.102a), so casting fused from hand via *Omniscience* (`using: :without_paying`) casts both halves free (paying any cost increase like *Thalia* once per CR 118.9d / CR 702.102c); casting fused from hand via *Sram's Expertise* (`from_zone: :hand, max_mana_value: 3`) checks combined `mana_value <= 3` (*Wear // Tear* MV 3 succeeds fused, *Profit // Loss* MV 5 refuses fused and accepts single half *Profit* MV 2 or *Loss* MV 3 per CR 202.3d, CR 709.4d!).
    - `build_spell_plan/2` (taking `chars` and `active_face` / `card.faces`):
      - When `active_face == :both`, compose face 1's spell abilities first and face 2's spell abilities second (`compose_spell_abilities` already remaps target slots sequentially `:t1, :t2, ...` and combines effects left-then-right in a single `{:seq, left_effects ++ right_effects}` per CR 702.102d!), and record `face_slots: [%{face: 1, slot_ids: left_sids}, %{face: 2, slot_ids: right_sids}]`.
      - Base mana cost is the merged `mana_cost` of both halves (`CostModifiers` applies cost increases and reductions **once** for the single spell, CR 601.2f, CR 702.102c).
      - Sorcery timing applies if `:sorcery in chars.types` (CR 307.1, CR 702.102b).
      - CR 601.2c: all required targets across BOTH halves must be legal on cast (and the same object may be chosen for both halves, e.g., *Turn // Burn* targeting *Cho-Manno* twice, because they are separate target slots `:t1` and `:t2`).
      - CR 608.2b revalidation: checks all targets across both halves together; the fused spell fizzles **only** if EVERY target across both halves is illegal (even if one half is untargeted and the other half's targets are all illegal, the whole spell fizzles; if one half's target is illegal and the other half's target is legal, the spell resolves and skips only operations targeting the illegal slot!).
      - Countering a fused spell counters the single stack object (neither half resolves, CR 701.6a).
  - **`Preme.Effects.VM`:**
    - `cast_from_objects` (`from_zone: :hand`): when validating `face: [1, 2]` (mapped to `:both`) on a split card with `:fuse` in hand, check `spell_filter` and `max_mana_value` against the combined `:both` characteristics (rejecting `face: [1, 2]` whenever `from_zone != :hand` per CR 702.102a).
    - Spell copying (`build_copy_template` & `prompt_new_targets`): preserves `active_face: :both`, `face_slots`, combined characteristics, and left-then-right resolution order (CR 707.2, CR 707.10, CR 707.10c), passing `face_slots` in `:choose_new_targets` prompt options.
  - **`Preme.LegalActions`:** Include `{:cast_spell, oid, %{using: ..., face: [1, 2]}}` (or `face: :both`, normalized consistently with `StepExecutor`'s legal-step inclusion check) for fuse split cards in `{:hand, player_id}` alongside `face: 1` and `face: 2`.
- **CR rules:** CR 118.9a–d, CR 202.3d, CR 307.1, CR 400.7g, CR 601.2b–c, CR 601.2f, CR 608.2b, CR 608.2g, CR 701.6a, CR 702.34a, CR 702.102a–d, CR 707.2, CR 707.10, CR 707.10c, CR 709.3a–b, CR 709.4a–d.

---

### 33.8 Manifest, Manifest Dread, Cloak, and Turning Face Up (*Soul Summons*, *Ethereal Ambush*, *Reality Shift*, *Scroll of Fate*, *Formless Nurturing*, *Fierce Invocation*, *Wildcall*, *Manifest Dread*, *Unwanted Remake*, *Conductive Machete*, *Vannifar, Evolved Enigma*, CR 104.3a, 110.5, 113.7a, 116.2b, 117.1c, 117.3c, 122.1a, 202.3a, 400.2, 401.2, 603.2, 603.6a, 605.1a, 608.2c–d, 609.3, 701.3a, 701.20a, 701.20e, 701.27a, 701.40a–g, 701.58a–g, 701.62a–b, 702.21a, 702.37b, 702.37e, 702.168d, 704.5a–b, 707.2, 708.2, 708.3, 708.5, 708.8, 708.9, 708.11, 712.12, 712.12a)

- **State, Actions, Events, Replacements & Prevention:**
  - Extend `Preme.GameObject.face_down_kind()` and `Preme.GameObject.Meta.face_down_kind` with `:manifest` and `:cloak`.
  - Add IR ops:
    - `{:manifest, player_subj, {:library_top, value_expr()} | :hand, map()}` (opts may carry `then_put_counters: {counter_kind, value_expr()}` for *Formless Nurturing* / *Fierce Invocation* / *Wildcall*),
    - `{:manifest_dread, player_subj, map()}` (opts may carry `attach_self?: boolean()` for *Conductive Machete*),
    - `{:cloak, player_subj, {:library_top, value_expr()} | :hand}`.
  - Extend `:special_action` `{:special_action, oid, :turn_face_up, opts}` with optional `using: :mana_cost | :morph | :megamorph | :disguise` in `opts`.
  - No new zone-move events: reuses `%Events.MoveZone{to: :battlefield, meta: %{face_down?: true, face_down_kind: :manifest | :cloak}}`, `%Events.CardsShown{}` (for manifest dread look `viewers: [pid], reason: :look`, CR 708.9 reveal on leaving/game-end, and CR 701.40g/701.58g instant/sorcery reveal), `%Events.TurnedFaceUp{}`, `%Events.AddCounter{}`, and `%Events.AttachPermanent{}`.
- **Templates (11 — 7 in `manifest-1`, 4 in `manifest-dread-and-cloak-1`):**
  - `manifest-1` (`templates/clauses.yaml`):
    1. `manifest_top_of_library`: `"Manifest the top card of your library."` -> `{:manifest, :controller, {:library_top, 1}, %{}}` (*Soul Summons* L1).
    2. `manifest_top_plural_of_library`: `"Manifest the top {count:plural_number} cards of your library."` -> `{:manifest, :controller, {:library_top, "$count"}, %{}}` (*Ethereal Ambush* L1).
    3. `player_manifests_top_of_library`: `"{who:player_singular_subject} manifests the top card of their library."` -> `{:manifest, "$who", {:library_top, 1}, %{}}` (*Reality Shift* L1).
    4. `manifest_from_hand`: `"Manifest a card from your hand."` -> `{:manifest, :controller, :hand, %{}}` (*Scroll of Fate* L1).
    5. `manifest_top_put_counter_singular`: `"Manifest the top card of your library, then put {count:singular_one} {counter:counter_kind} counter on it."` -> `{:manifest, :controller, {:library_top, 1}, %{then_put_counters: {"$counter", "$count"}}}` (*Formless Nurturing* L1).
    6. `manifest_top_put_counters_plural`: `"Manifest the top card of your library, then put {count:plural_number} {counter:counter_kind} counters on it."` -> `{:manifest, :controller, {:library_top, 1}, %{then_put_counters: {"$counter", "$count"}}}` (*Fierce Invocation* L1).
    7. `manifest_top_put_x_counters`: `"Manifest the top card of your library, then put X {counter:counter_kind} counters on it."` -> `{:manifest, :controller, {:library_top, 1}, %{then_put_counters: {"$counter", :x}}}` (*Wildcall* L1).
  - `manifest-dread-and-cloak-1` (`templates/clauses.yaml`):
    8. `manifest_dread`: `"Manifest dread."` -> `{:manifest_dread, :controller, %{}}` (*Manifest Dread* L1).
    9. `player_manifests_dread`: `"{who:player_singular_subject} manifests dread."` -> `{:manifest_dread, "$who", %{}}` (*Unwanted Remake* L1).
    10. `manifest_dread_attach_self`: `"Manifest dread, then attach {SELF} to that creature."` -> `{:manifest_dread, :controller, %{attach_self?: true}}` (*Conductive Machete* L1).
    11. `cloak_from_hand`: `"Cloak a card from your hand."` -> `{:cloak, :controller, :hand}` (*Vannifar, Evolved Enigma* L1/L2).
- **Where it plugs in:**
  - **`Preme.Layers.face_down_base_definition/1`:**
    - `:cloak` returns the same 2/2 colorless nameless typeless creature with `ward {2}` (`mana_value: 0`, no subtypes, no other abilities) as `:disguise` (CR 701.58a, CR 708.2), so `Layers.copiable_values/2` (*Self-Reflection* copying a cloaked permanent) also copies `ward {2}` onto the face-up 2/2 token copy (CR 707.2, CR 707.2b)!
    - `:manifest` falls into the 2/2 colorless nameless typeless creature with no abilities (no ward, CR 701.40a, CR 708.2).
  - **`Preme.Characteristics.mana_ability?/1`:** Mark `:manifest`, `:manifest_dread`, and `:cloak` as non-mana-ability ops (library/zone-moving effects, CR 605.1a).
  - **`Preme.Effects.VM`:**
    - **Library manifest (`{:manifest, player_subj, {:library_top, count_expr}, opts}`):**
      - Evaluate `count` (no-op if `<= 0`) and iterate **one card at a time** (CR 701.40e), stopping immediately if `{:library, pid}` is empty (never triggering an empty-library draw loss under CR 704.5b!).
      - Each card moves via `%Events.MoveZone{object_id: top_oid, to: :battlefield, controller_id: pid, reason: :effect, meta: %{face_down?: true, face_down_kind: :manifest}}` through `EventPipeline.apply_all_and_continue/4` (no `CardsShown` emitted; card is face down before entering so printed ETB abilities do not trigger, CR 708.3).
      - When `opts[:then_put_counters]` is `{kind, val_expr}` (*Formless Nurturing*, *Fierce Invocation*, *Wildcall*): ONLY in the continuation AFTER the card actually entered `:battlefield` (`new_oid` live on `:battlefield`) AND `n = eval_int(val_expr) > 0` (`X = 0` on *Wildcall* emits no counter event so *Wildwood Scourge* does not trigger!), execute `%Events.AddCounter{object_id: new_oid, kind: kind, amount: n, by_player_id: pid, from_effect?: true}` (CR 608.2c: creature enters as 2/2 BEFORE receiving counters, so *Mentor of the Meek* triggers and *Garruk's Uprising* does not!).
    - **Hand manifest / cloak (`{:manifest, player_subj, :hand, %{}}`, `{:cloak, player_subj, :hand}`):**
      - Collect live cards in `{:hand, pid}`; if empty, no-op (CR 609.3).
      - Otherwise prompt `%Prompt{kind: :choose_objects, player_id: pid, options: %{candidates: hand_oids, min: 1, max: 1, reason: :choose_manifest_from_hand | :choose_cloak_from_hand}}` (exact 1 card; candidates hidden from opponents in `Projection` under D13), then move chosen card to `:battlefield` face down with `face_down_kind: :manifest | :cloak`, `controller_id: pid`, emitting NO `CardsShown`.
    - **Manifest dread (`{:manifest_dread, player_subj, opts}`, CR 701.62a–b):**
      - Resolve `pid` (using LKI for `"Its controller"` on *Unwanted Remake* after *Confiscate*, CR 608.2h). Take `top_oids = Enum.take(Zones.ids(state, {:library, pid}), 2)`:
        - `0` cards: no `CardsShown`, no prompt, no move (no draw loss under CR 704.5b; no attach).
        - `1` card (`[only_oid]`): emit `%Events.CardsShown{entity_ids: [eid], viewers: [pid], reason: :look}` (CR 701.20e), manifest `only_oid` directly with no choice prompt (ruling `676fcffb`), then if `opts[:attach_self?]` and both `{SELF}` and `manifested_oid` are live on `:battlefield`, execute `%Events.AttachPermanent{object_id: self_oid, target_id: manifested_oid}` (if *Conductive Machete* was already destroyed, it still manifested dread per CR 113.7a / ruling `4e89cc26` and skips attaching).
        - `2` cards (`[c1, c2]`): emit `%Events.CardsShown{entity_ids: [e1, e2], viewers: [pid], reason: :look}`, prompt `%Prompt{kind: :choose_objects, player_id: pid, options: %{candidates: [c1, c2], min: 1, max: 1, reason: :choose_manifest_dread}}` (cards visible ONLY to `pid` in `Projection` under D13). On `[chosen_oid]`, attempt to manifest `chosen_oid` onto `:battlefield` (`face_down?: true, face_down_kind: :manifest`), then in the continuation move **every** card from `[c1, c2]` that is still in `{:library, pid}` (not manifested — so if *Grafdigger's Cage* prevents manifesting `chosen_oid`, BOTH cards go to the graveyard per CR 701.62a / CR 701.40f!) to `{:graveyard, card.owner_id}` (`reason: :effect`), then if `opts[:attach_self?]`, attach `{SELF}` to `manifested_oid` if both are live on `:battlefield`.
  - **`Preme.SpecialActions` (`do_turn_face_up/4`, `available_turn_face_up_methods/3`, `candidate_special_actions/3`):**
    - Compute all legal turn-face-up methods for a face-down battlefield permanent controlled by `player_id`:
      1. **`:mana_cost` (CR 701.40b, CR 701.58b, CR 712.12):** Legal iff `obj.meta.face_down_kind in [:manifest, :cloak]` AND the card's **printed front face** (`CardDefinition.face_at(obj.base, 1)`) has `:creature in front.types` AND `front.mana_cost != nil` (`%{}` for `{0}` *Memnite* IS payable; `nil` for *Dryad Arbor* is NOT; noncreature front face *Mystic Skull* is NOT even though back face is a creature). Evaluated directly from the underlying card's front face — **ignoring** Layer 4 type-changing effects (*Imprisoned in the Moon*) and Layer 6 ability-removing effects (*Eaten by Piranhas*), because CR 701.40b / CR 701.58b is granted by the manifest/cloak rule, not an ability on the card! Under CR 107.3g / CR 107.3h, `{X}` in `front.mana_cost` is treated as `0` (`ManaCost.substitute_x(front.mana_cost, 0)` immediately, rejecting any `opts[:x]` via `ensure_no_unexpected_x/1`, keeping `:choose_x` strictly for `:morph`, `:megamorph`, and `:disguise` per CR 107.3d).
      2. **`:morph` / `:megamorph` / `:disguise` (CR 701.40c–d, CR 701.58c–d, CR 702.37e, CR 702.168d):** Evaluated on `hyp_chars` (under current continuous effects, so *Eaten by Piranhas* blocks morph/megamorph/disguise while leaving `:mana_cost` legal!).
    - Method selection with `opts[:using]`:
      - If `using` is given (`:mana_cost | :morph | :megamorph | :disguise`): require it in `available_methods`, else return `{:error, {:turn_face_up_method_unavailable, using}}`.
      - If `using` is omitted (`nil`): succeed with the sole method when `length(available_methods) == 1`; return `{:error, :ambiguous_turn_face_up_method}` when `length(available_methods) > 1` (e.g., manifested *Aerie Bowmasters* with both `:mana_cost` and `:megamorph`); return `{:error, :no_turn_face_up_ability}` when `[]`.
      - In `ensure_action_object_still_valid/3`: re-check that `ctx.method` is still among `available_turn_face_up_methods/3` before finalizing turn-face-up.
    - Cost & counter rules:
      - `RuleEffects.apply_morph_cost_increases` applies ONLY when `method in [:morph, :megamorph]` (never `:mana_cost` or `:disguise`).
      - Megamorph `+1/+1` counter (CR 702.37b) is added ONLY when `method == :megamorph` — NEVER when `method == :mana_cost` (even if the card has megamorph: rulings `dbb1cd8e`, `0735ec61`).
      - Turning face up does not use the stack, retains priority (CR 116.2b, CR 117.3c), does not trigger ETB abilities (CR 708.8), and preserves attachments, counters, damage, tapped status, and combat state (while immediately removing cloak's `ward {2}`).
    - `candidate_special_actions/3`: emit `{:special_action, oid, :turn_face_up, %{using: m}}` for each available method `m` (so `LegalActions` and `Checks` unambiguously identify the exact method on both single-method and multi-method face-down permanents).
  - **`Preme.EventPipeline` (CR 701.40g, CR 701.58g, CR 708.9):**
    - In `%Events.TurnedFaceUp{}` execution: if `obj.meta.face_down_kind in [:manifest, :cloak]` and the underlying card's front face has `:instant in types or :sorcery in types`, emit `%Events.CardsShown{entity_ids: [obj.entity_id], viewers: state.turn_order, reason: :reveal}` and leave `obj` face down WITHOUT emitting `%Events.TurnedFaceUp{}` (so turned-face-up triggers never fire, CR 701.40g / CR 701.58g).
    - Existing CR 708.9 face-down reveals (`maybe_reveal_leaving_face_down` on leaving `:battlefield` for graveyard/exile/hand/library, `reveal_face_down_on_game_end` on winning/losing, and `reveal_face_down_on_departure` on `concede`) already trigger for every `face_down?: true` battlefield permanent regardless of `face_down_kind`.
  - **`Preme.Projection`:** Verify `visible_to_with_rules/3` already returns `[chars.controller_id]` for face-down `:battlefield` permanents (following control changes like *Involuntary Employment*, CR 708.5), and ensure `:choose_manifest_from_hand`, `:choose_cloak_from_hand`, and `:choose_manifest_dread` keep candidate card identities redacted from non-acting viewers in `Projection.for_player/2` (D13).
- **CR rules:** CR 104.3a, CR 110.5, CR 113.7a, CR 116.2b, CR 117.1c, CR 117.3c, CR 122.1a, CR 202.3a, CR 400.2, CR 401.2, CR 603.2, CR 603.6a, CR 605.1a, CR 608.2c–d, CR 608.2h, CR 609.3, CR 701.3a, CR 701.20a, CR 701.20e, CR 701.27a, CR 701.40a–g, CR 701.58a–g, CR 701.62a–b, CR 702.21a, CR 702.37b, CR 702.37e, CR 702.168d, CR 704.5a–b, CR 707.2, CR 707.2b, CR 708.2, CR 708.3, CR 708.5, CR 708.8, CR 708.9, CR 708.11, CR 712.12, CR 712.12a.

---

### 33.9 Interchangeable Replacement Order (`Preme.Replacements`, CR 306.5b, 616.1, 616.1e–f)

- **Root Cause:** `Preme.Replacements.interchangeable?/2` currently recognizes only identical text+modification (`same_text_and_mod?`) and self-ETB modifiers when no global ETB/counter replacement exists (`commuting_self_etb?`). When a planeswalker (*Ajani, Caller of the Pride*) enters under *Oath of Gideon* (`enters_with_counters: "loyalty", 1`), its own CR 306.5b starting-loyalty replacement (`{:rule, :loyalty}` -> `enters_with_counters: "loyalty", 4`) and *Oath of Gideon*'s global replacement compete under CR 616.1e, so `interchangeable?/2` returns `false` and prompts `:choose_replacement` even though both are purely additive ETB counter replacements that strictly commute — failing `core/state-based-actions.yaml#legend-rule-on-duplicate-oath-triggers-etb-then-chooses-one-before-trigger-resolves`.
- **Root Fix (`commuting_additive_counters_etb?/3` in `Preme.Replacements`):**
  - Narrowly extend `interchangeable?/3` alongside `commuting_self_etb?/2` to recognize **purely additive `:enters_with_counters` replacements**: when `kind == :enter`, every competing candidate in `many` has modification `{:enters_with_counters, kind, n}` (including CR 306.5b `{:rule, :loyalty}` alongside *Oath of Gideon*'s global loyalty addition), AND no counter-multiplying/halving replacement nor any non-counter-additive `:enters` replacement exists in `sctx.global`.
  - Unlike a blanket event-equality simulation, this preserves required CR 616.1 `replacement_order` choices for non-interchangeable effects (*Twinflame Tyrant* + *Fog Bank*, *Vorinclex* + *Doubling Season*, *Adaptive Automaton* + *Authority of the Consuls*, *Coldsteel Heart* + global `:enters`) per `SCENARIOS.md` and D19, while auto-ordering purely additive `:enters_with_counters` combinations (*Ajani* + *Oath of Gideon*) and still prompting whenever a multiplier/halver (*Vorinclex*, *Doubling Season*, `core/counter-replacements.yaml`) is present.
- **CR rules:** CR 306.5b, CR 614.1c, CR 616.1, CR 616.1e, CR 616.1f.

---

### 33.10 Adapter Format Updates (`SCENARIOS.md` 2026-12-08) & Removing `bind` Label Disambiguation

1. **`using` on `special` for `turn_face_up` (`Preme.Oracle.Preflight`, `StepExecutor`):**
   - `Preflight`: add `"using"` to `@supported_special_keys`, accepted **only** when `spec["action"] == "turn_face_up"` with values in `~w(mana_cost morph megamorph disguise)`; refuse `"using"` on `suspend`/`foretell`/`plot` and refuse unknown values rather than ignoring them.
   - `StepExecutor`: parse optional `spec["using"]` into `:mana_cost | :morph | :megamorph | :disguise` and pass `%{using: using_atom}` (or `%{}` when omitted) to `{:special_action, oid, :turn_face_up, opts}`. When `using` is omitted and more than one turn-face-up cost applies, `SpecialActions` returns `{:error, :ambiguous_turn_face_up_method}` and `StepExecutor` fails the step loudly. Update `verify_step_legal_actions` for `"special"` to match both omitted and explicit `:using`.
2. **`shown_to` public-zone-face-up-to-hidden-zone reading (`Preme.Oracle.StepExecutor`):**
   - `SCENARIOS.md` (2026-12-08): `"A card that entered a public zone face up and left it for a hidden zone, both since the previous expect, counts as shown to every player, as the cards cascade exiles and then puts on the bottom of a library do."`
   - Track `entered_public_face_up :: MapSet.t(GameObject.entity_id())` on `StepExecutor`'s `ctx` (initialized to `MapSet.new()`, reset to `MapSet.new()` on every `expect` alongside `shown_to: %{}`).
   - In `update_ctx/3`, compute `after_omni = Projection.omniscient(new_state)` before folding chronologically over `events` (reading only through `after_omni` so `%GameState{}` remains opaque to the oracle driver per D16):
     - On `%Events.MoveZone{to: to_zone, new_object_id: new_oid} = ev`:
       - Resolve `eid` from `ev.lki_snapshot.entity_id` or `after_omni.objects[new_oid].entity_id`.
       - If `public_zone?(to_zone)` (`:battlefield`, `:stack`, `:exile`, `{:graveyard, _}`, `:command`) AND `not Events.MoveZone.meta(ev, :face_down?, false)`: add `eid` to `entered_public_face_up`.
       - If `public_zone?(ev.from)` AND `hidden_zone?(to_zone)` (`{:hand, _}`, `{:library, _}`) AND `MapSet.member?(entered_public_face_up, eid)`: union all players (`after_omni.turn_order`) into `shown_to[eid]`.
   - Crucially: a card that entered a public zone face up and moved to another public zone (e.g., cascade `library -> exile -> stack`) does NOT trigger `shown_to`; a card that was already in a public zone before the previous `expect` and then bounced to hand does NOT trigger `shown_to`; and after the next `expect`, both `shown_to` and `entered_public_face_up` reset. Run every existing `shown_to` expectation in the oracle against this reading and report any changed scenario.
3. **Fused split spell `targets`, `new_targets`, and `name` (`Preme.Oracle.Preflight`, `StepExecutor`, `Expectations`):**
   - `Preflight`: accept `face: [1, 2]` with nested `targets: [[...], [...]]` on `cast` and `casts` entries, and accept nested `new_targets: [[...], [...]]` (and `illegal.new_targets: [[...], [...]]`).
   - `StepExecutor`:
     - On `cast` / `casts` with `face: [1, 2]`: enforce that `targets` (when targets are required) is a 2-element list of lists matching `prompt.options.face_slots`, validate each half's target count against its face's slots, and flatten into slot order (`:t1..:t4`); refuse flat `targets` on fused casts or malformed half counts.
     - On `:choose_new_targets` / `:retarget_stack_object` when `is_list(prompt.options[:face_slots])`: handle `[[left...], [right...]]` symmetrically to `mode_slots` (refusing flat `new_targets`, wrong half count, or wrong per-half count, while forwarding illegal target choices like swapped artifact/enchantment to the engine for rejection).
   - `Expectations`: `check_object_key` for `"name"` already accepts list expectations (`names == expected`), so once `CardDefinition.effective_base/3` + `Layers` populate `names: [f1.name, f2.name]` for `:both` on `:stack`, `name: [Turn, Burn]` works directly (and single-string `name` is refused on a fused spell).
4. **Remove `bind` label disambiguation (`Preme.Oracle.Preflight`, `Preme.Oracle.Bind`, `Preme.Oracle.Expectations`):**
   - Remove the Batch W disambiguation (`Bind.bind_entry?/3` and the `known_labels` / `all_map_values?` checks in `Preflight` and `Expectations`): `"bind"` and `"bind_any"` are reserved `expect` directive keys (and `stack-abilities-1` now labels the card `bind_spell`).

---

### 33.11 Template Library (31 Entries), `ScenarioGate`, Pool Coverage, `wave-proposed.yaml`, Pending List, Projection, `LegalActions`, PIE Reference & Unit Test Plan

- **31 templates landed across 5 template families** (bump template library version in `templates/meta.yaml` / `Preme.Templates`):
  - `suspend-and-time-2` (8): `target_permanent_or_suspended_card`, `target_permanent_with_counter_or_suspended_card`, `target_nonland_permanent_or_suspended_card`, `mass_each_permanent_and_suspended_card`, `mass_each_permanent_with_counter_and_suspended_card`, `remove_counters_plural`, `remove_x_counters`, `remove_counters_plural_mass`.
  - `suspend-grant-and-snow-1` (6): `exile_target_with_time_counters_gains_suspend`, `counter_spell_exile_with_time_counters_gains_suspend`, `exile_gy_target_with_time_counters_gains_suspend`, `add_persistent_mana_per_snow_spent`, `scry_x_where_x`, `if_snow_spent_skip_next_untap`.
  - `cost-increases-and-fuse-1` (6): `static_all_players_cost_increase`, `static_opponents_cost_increase`, `static_you_cost_increase`, `static_opponents_targeting_self_cost_increase`, `keyword:fuse`, `each_player_exile_gy_sac_bf_return_exiled`.
  - `manifest-1` (7): `manifest_top_of_library`, `manifest_top_plural_of_library`, `player_manifests_top_of_library`, `manifest_from_hand`, `manifest_top_put_counter_singular`, `manifest_top_put_counters_plural`, `manifest_top_put_x_counters`.
  - `manifest-dread-and-cloak-1` (4): `manifest_dread`, `player_manifests_dread`, `manifest_dread_attach_self`, `cloak_from_hand`.
- **`ScenarioGate`, `wave-proposed.yaml` & `baselines/pool_coverage.tsv`:**
  - `mix preme.templates` passes with zero new exceptions in `baselines/template_scenario_exceptions.txt`.
  - `mix preme.dry_run data/pass/wave-proposed.yaml --pool vintage` passes with zero ambiguity; if any new template collides with a staged entry, narrow the new template unless the staged entry is wrong or duplicated.
  - Regenerate `baselines/pool_coverage.tsv`: purely additive (~102 newly compiling cards across the nine helpers), Foundations unchanged, all Tier 1 and Tier 2 fingerprints preserved.
  - Document `:living_swap_type`, `:spell_cost_filter` / `:dynamic_value` extensions, and `{S}` slot support in `docs/TEMPLATES.md`.
- **`baselines/oracle_pending.tsv`:**
  - Remove every waiting row that now passes (~21 of 25 rows naming the wave's helpers or *Thorn of Amethyst*, plus any newly unblocked rows).
  - Keep rows still blocked on non-wave cards (`Suspended Sentence`, `Mana Matrix`, `Elemental Resonance`, `Blast-Furnace Hellkite`) and add rows for scenarios in the new core files blocked on non-wave cards (`Catch // Release`, `Portcullis`, `Paranormal Analyst`, `Hide in Plain Sight`, `Cryptic Coat`, `Grafdigger's Cage`, `Break Open`, `Moonmist`, `Shields of Velis Vel`, `Mystic Skull // Mystic Monstrosity`, etc.).
- **Projection, `LegalActions` & Plain-Data Checks:**
  - `Preme.Projection`: expose `names: [f1.name, f2.name]` on fused stack spells; redact candidate cards in `:choose_manifest_from_hand`, `:choose_cloak_from_hand`, and `:choose_manifest_dread` from non-acting viewers (D13); project `face_slots` on `:choose_new_targets` / `:retarget_stack_object`; add descriptions for `:cost_increase`, `:suspended_card`, `:snow_mana_spent`, `:fuse`, `:exile_and_suspend`, `:counter_and_suspend`, `:living_swap`, `:manifest`, `:manifest_dread`, `:cloak`, and `:mana_cost` turn-face-up.
  - `Preme.LegalActions`: include fused casts from hand (`face: [1, 2]`), multi-method `:turn_face_up` special actions (`using: ...`), and `{S}` snow-cost payment verification via `PaymentPlanner`.
- **PIE reference (D16):**
  - Reviewed `../pie/docs/ARCHITECTURE.md`, `../pie/docs/FLOW.md`, and `../pie-research/pie-findings/README.md`. Avoids PIE finding #5 (counters in exile — time counters on exiled suspended cards work cleanly), #6 (*Living Death*'s three phases execute simultaneously across all players per CR 101.4 rather than player-by-player), #7 (APNAP replacement choices on *Living Death* Phase 3 return), #8 (structural CR 605.1a excludes library-moving manifest/cloak ops from mana abilities), #10 (LKI retains `snow_mana_spent`, last-known controller for *Unwanted Remake*/*Reality Shift*, and snow supertype of sacrificed mana sources per CR 113.7a / CR 608.2h), and #12/#17 (CR 601.2h / CR 734.1 rollback on `{S}` and `:turn_face_up` payments).
- **Fresh unit tests:**
  - Cost increases (all/opponents/you/targeting-self, colored increases, Stage 2 before Stage 3, unchanged MV, multi-target once, non-targeting/activated unaffected);
  - `:suspended_card` predicate & `:battlefield_and_exile` mass ops (non-suspend exiled card with time counters refused, 0-counter suspend refused, counter removal capping & per-counter/last-counter triggers);
  - Exile/counter-and-suspend (counter prevention on uncounterable spell, no duplicate suspend, token ceasing to exist, Layer 6 granted suspend trigger `from`/`line` provenance, automatic expiry on leaving exile);
  - `{S}` parsing, snow-source tagging (including sacrificed snow mana source via LKI and CR 106.11), exact Hall condition (`{G}{S}` with `{G (snow), R (nonsnow)}` refused!), generic reduction never reducing `{S}`, `{S}` reduction reducing generic (CR 118.7g), `any_type?: true` not waiving `{S}`, `D1Solver` snow-source routing + `StreamData` property test with snow sources and `{S}`;
  - `snow_mana_spent` tracking on stack, transfer to permanent `meta`, reset to `0` on spell copies (CR 707.10) and non-cast entry (*Zombify*), persistent mana EOT expiry, scry 0 no-op;
  - *Living Death* 3-phase simultaneous execution with no intermediate SBAs, sacrificed tokens excluded from card counts, exiled-by-replacement creatures not returning;
  - Fuse (hand-only enforcement, combined stack characteristics & `names: [Left, Right]`, left-then-right resolution, partial vs full target illegality CR 608.2b, single tax/reduction, copying with nested `new_targets`);
  - Manifest, manifest dread (2/1/0 cards, `shown_to` controller only, *Conductive Machete* attach & destroyed-before-resolution), cloak (`ward {2}` & copy keeping `ward {2}`), turning face up (`mana_cost` vs `morph`/`megamorph`/`disguise`, megamorph no-counter on `mana_cost`, losing abilities & type changes ignoring continuous effects for `mana_cost`, noncreature/no-mana-cost/{0}/DFC front face, CR 701.40g/701.58g instant/sorcery reveal, CR 708.9 reveal on leave/game-end/concede);
  - `Replacements.commuting_additive_etb?/3` (auto-ordering *Oath of Gideon* + starting loyalty, still prompting when a multiplier/halver is present or on non-interchangeable effects like *Twinflame Tyrant* + *Fog Bank*);
  - `GameState` v10 binary serialization round-trip (fused split spell on `:stack` with `active_face: :both`, permanent with `snow_mana_spent > 0`, `ManaPool` with `snow_source?: true`, and manifested/cloaked permanent);
  - Adapter (`special.using` validation & ambiguous-method refusal, `shown_to` public-face-up-to-hidden window tracking, fused `targets`/`new_targets`/`name`, removal of `bind` label disambiguation).
