## 31. Batch W: Helper Wave 1

Batch W implements the mechanics, **45 new binding templates**, staged mana template (`add_two_mana_any_combo`), and 2026-12-07 scenario format additions planned in `data/pass/helper-1/plan.yaml`, `data/pass/helper-1/plan-add.yaml`, and `data/pass/helper-1/plan-report.md` (oracle pinned at `a346fbc`), enabling nineteen helper cards (*Atarka Beastbreaker*, *Merfolk Trickster*, *Relic's Roar*, *Sphere of Law*, *Tarmogoyf*, *Giant's Ire*, *Mysterious Pathlighter*, *Sudden Shock*, *Blazing Archon*, *Stifle*, *Erdwal Illuminator*, *Graf Mole*, *Gluttonous Guest*, *Manabond*, *Kellan Joins Up*, *Dream Devourer*, *Electrodominance*, *Vorinclex, Monstrous Raider*, and *Clone*) plus ~180 additional Vintage cards, 7 new core scenario files, 8 template scenario files (`mana-choices-1.yaml` included), and the unblocked waiting scenarios.

- **Version bumps:**
  - `templates/manifest.yaml`: bump `library_version` from `"0.24.0"` to `"0.25.0"`.
  - `Preme.GameState`: bump `@format_version` from `8` to `9` (validated in `GameState.from_binary/1`) because persisted structs gain new `:safe`-serializable fields:
    - `Preme.GameObject.Meta`: `copy_base: CardDefinition.t() | nil` (default `nil`; battlefield-only Layer 1a copy values — placed in `Meta` to keep `%GameObject{}` under Credo's 31-field struct limit and cleanly zone-scoped per CR 400.7);
    - `Preme.LKI`: `copy_base: CardDefinition.t() | nil` (default `nil`; captures `obj.meta.copy_base` on zone departure for CR 603.10a / CR 608.2h / CR 707.3 look-back);
    - `Preme.TurnHistory`: `investigate_counts: %{optional(Player.id()) => non_neg_integer()}` (default `%{}`; reset each turn in `TurnHistory.reset_for_turn/1`).
  - Non-persisted event / rule struct additions:
    - `Preme.Events.MoveZone`: stores optional `:copy_base` in `ev.meta` (no new top-level struct field);
    - `Preme.Events.Investigate`: adds `investigate_number: pos_integer() | nil` (default `nil`);
    - `Preme.Events.CardForetold`: new event struct `%Events.CardForetold{player_id, object_id, entity_id}`;
    - `Preme.RuleEffects`: adds `cant_attack_player: %{optional(GameObject.object_id()) => MapSet.t(Player.id())}` and `cant_attack_planeswalkers_of: %{optional(GameObject.object_id()) => MapSet.t(Player.id())}` (default `%{}`).
- **Build order** (matching `plan.yaml` and `plan-add.yaml`):
  1. Atarka Beastbreaker's activation condition (§31.1)
  2. Losing all abilities — *Merfolk Trickster* (§31.2)
  3. The becomes-a-type clauses — *Relic's Roar* (§31.3)
  4. Prevention of part of the damage from a source — *Sphere of Law* (§31.4)
  5. Card types among cards in graveyards — *Tarmogoyf* (§31.5)
  6. The resolution-time `"If ..."` condition — *Giant's Ire* (§31.6)
  7. `"has an Adventure"` and entering with an additional counter — *Mysterious Pathlighter* (§31.7)
  8. Split second — *Sudden Shock* (§31.8)
  9. `"can't attack you"` — *Blazing Archon* (§31.9)
  10. Targeting and countering activated and triggered abilities — *Stifle* (§31.10)
  11. Investigate triggers — *Erdwal Illuminator* (§31.11)
  12. Sacrifice triggers — *Graf Mole*, *Gluttonous Guest* (§31.12)
  13. *Manabond*'s reveal, put onto the battlefield, and discard (§31.13)
  14. Exiling from the hand as plotted, and legendary-enters triggers — *Kellan Joins Up* (§31.14)
  15. Granting foretell in the hand, and foretell triggers — *Dream Devourer* (§31.15)
  16. Casting from the hand without paying the mana cost during resolution — *Electrodominance* (§31.16)
  17. Counters put by a player, doubled or halved — *Vorinclex, Monstrous Raider* (§31.17)
  18. Entering as a copy — *Clone* (§31.18)

---

### 31.1 Atarka Beastbreaker's Activation Condition (CR 107.1b, 207.2c, 602.2, 602.5)

- **State, Actions, Events, Replacements & Prevention:** None. Reuses existing `activation_condition` on `:activated` abilities and existing `{:sum_stat, :power, ...}` evaluation in `Preme.IR.Eval`.
- **Templates & Slots (0 new YAML template IDs; slot-only extension):**
  - Extend `Preme.Templates.Slots` `:activation_condition` parser (`try_ac_control_conditions/2` / `parse_activation_condition/2`) to match `~r/^creatures you control have total power ([a-z]+|[1-9][0-9]*) or greater$/`, parsing `n` via `:pos_number` into:
    `{:cmp, :gte, {:sum_stat, :power, {:objects_in, :battlefield, {:and, [:permanent, {:type, :creature}, {:controller, :you}]}}}, n}`.
  - `Normalizer` already strips the `"Formidable — "` ability word (CR 207.2c), and `Matcher.strip_activation_condition/1` strips `"Activate only if ..."`. Because no new YAML template ID is added, `ScenarioGate` requires no new template-file entry; `oracle/scenarios/core/formidable.yaml` directly tests both activation refusal (including negative power) and post-activation resolution.
- **Where it plugs in:**
  - `Preme.IR.Eval` (`eval_int_checked` `:sum_stat`) sums signed integer powers across live controlled creatures (honoring negative power per CR 107.1b, e.g., a creature shrunk to `-2` reduces total power).
  - `Preme.Stack.check_activation_condition/4` evaluates `activation_condition` strictly at activation time (CR 602.2, 602.5) for both non-mana activated abilities (*Atarka Beastbreaker*) and mana abilities (*Circle of Elders*), never re-checking on resolution (so dropping below total power 8 while the ability is on the stack still lets it resolve).
- **CR rules:** CR 107.1b, CR 207.2c, CR 602.2, CR 602.5.

---

### 31.2 Losing All Abilities (*Merfolk Trickster*, CR 514.2, 611.2a, 611.2c, 613.1, 613.1f, 613.3, 613.7, 702.73a, 702.114a)

- **State, Actions, Events, Replacements & Prevention:** None. Reuses existing `{:layer6, :lose_all_abilities}` modification in `Preme.IR.Op`, `Preme.IR.Validator`, and `Preme.Layers` (`apply_single_mod/5` clearing `abilities: []` and `keywords: MapSet.new()`).
- **Templates (3 — `abilities-and-split-second-1`):**
  1. `lose_all_abilities_duration` (`clauses.yaml`): `"{target:object_subject} loses all abilities {dur:duration}."` -> `{:register_effect, :continuous, %{duration: "$dur", target: "$target", modifications: [{:layer6, :lose_all_abilities}]}}` (*Merfolk Trickster* L2).
  2. `static_plural_lose_all_abilities` (`abilities.yaml`): `"{target:static_plural} lose all abilities."` -> `%{kind: :static, filter: "$target", modifications: [{:layer6, :lose_all_abilities}]}` (*Dress Down* L3).
  3. `static_singular_pt_and_loses_all` (`abilities.yaml`): `"{target:static_singular} gets {pt:pt_mod} and loses all abilities."` -> `%{kind: :static, filter: "$target", modifications: [{:layer7c, {:modify_pt, "$pt"}}, {:layer6, :lose_all_abilities}]}` (*Mystic Subdual* L3).
- **Where it plugs in:**
  - `Preme.Layers`: applies `{:layer6, :lose_all_abilities}` in Layer 6 strictly **after** Layer 4 (`changeling`, CR 613.1d / 702.73a — keeping all creature types) and Layer 5 (`devoid`, CR 613.1e / 702.114a — keeping colorlessness) have already applied (CR 613.1, 613.3).
  - Timestamp order in Layer 6 (CR 613.7): clears printed, intrinsic, and earlier-timestamp granted abilities while preserving abilities granted at a later timestamp; floating `:until_end_of_turn` effects lock affected `object_id`s at resolution (CR 611.2c) and expire in `:cleanup` (CR 514.2), restoring printed abilities.
- **CR rules:** CR 514.2, CR 611.2a, CR 611.2c, CR 613.1, CR 613.1d–f, CR 613.3, CR 613.7, CR 702.73a, CR 702.114a.

---

### 31.3 The Becomes-a-Type Clauses (*Relic's Roar*, CR 205.1a–b, 514.2, 611.2a, 611.2c, 613.1d–f, 613.4b)

- **State, Actions, Events, Replacements & Prevention:** None. Pure YAML clause additions reusing `Preme.Templates.Loader.type_phrase_mods/2`, `{:layer4, {:type_change, ...}}`, `{:layer5, {:set_colors, ...}}`, `{:layer6, :lose_all_abilities}`, `{:layer6, {:grant_keyword, ...}}`, and `{:layer7b, {:set_base_pt, ...}}`.
- **Templates (4 — `abilities-and-split-second-1`):**
  1. `sentence_duration_becomes_type_base_pt_in_addition` (`clauses.yaml`): `"{dur:sentence_duration}, {target:object_subject} becomes {tp:type_phrase} with base power and toughness {pt:pt_set} in addition to its other types."` (*Relic's Roar* L1) — `["type_phrase", "add", "$tp"]`, `["layer7b", ["set_base_pt", "$pt"]]`.
  2. `sentence_duration_becomes_type_base_pt` (`clauses.yaml`): `"{dur:sentence_duration}, {target:object_subject} becomes {tp:type_phrase} with base power and toughness {pt:pt_set}."` (*Mind Transfer Protocol* L1) — `["type_phrase", "set", "$tp"]`, `["layer7b", ["set_base_pt", "$pt"]]`.
  3. `sentence_duration_loses_all_becomes_type_base_pt` (`clauses.yaml`): `"{dur:sentence_duration}, {target:object_subject} loses all abilities and becomes {tp:type_phrase} with base power and toughness {pt:pt_set}."` (*Turn to Frog* L1) — `["type_phrase", "set", "$tp"]`, `["layer6", "lose_all_abilities"]`, `["layer7b", ["set_base_pt", "$pt"]]`.
  4. `sentence_duration_becomes_type_base_pt_loses_all_gains_keywords` (`clauses.yaml`): `"{dur:sentence_duration}, {target:object_subject} becomes {tp:type_phrase} with base power and toughness {pt:pt_set}, loses all abilities, and gains {kws:keyword_list}."` (*Dance of the Skywise* L1) — `["type_phrase", "set", "$tp"]`, `["layer6", "lose_all_abilities"]`, `["layer6_keywords", "$kws"]`, `["layer7b", ["set_base_pt", "$pt"]]`.
- **Where it plugs in:**
  - `Preme.Templates.Loader.type_phrase_mods/2` and `Preme.Layers`:
    - `"add"` emits `{:add, cts}` / `{:add, sts}` (CR 205.1b), so *Relic's Roar* on a Blood token produces `Artifact Creature — Blood Dinosaur` (preserving `"Blood"` and existing colors).
    - `"set"` emits `{:add, [:artifact, :creature]}` for `"an artifact creature"` (CR 205.1b — preserving `"Blood"`/`"Vehicle"` subtypes on *Mind Transfer Protocol* / *Suit Up*), `{:set, sts}` when creature subtypes are named without `"in addition"` (CR 205.1a), and `{:layer5, {:set_colors, colors}}` when colors are named (CR 613.1e).
    - **Intra-effect Layer 6 ordering:** In `sentence_duration_becomes_type_base_pt_loses_all_gains_keywords`, `["layer6", "lose_all_abilities"]` MUST precede `["layer6_keywords", "$kws"]` in the single `ContinuousEffect`'s `modifications` list so prior abilities are stripped before granting flying/hexproof.
    - Layer 7b `set_base_pt` applies before Layer 7c modifiers/counters (CR 613.4b–c), and `:until_end_of_turn` expires in cleanup (CR 514.2).
- **CR rules:** CR 205.1a, CR 205.1b, CR 514.2, CR 611.2a, CR 611.2c, CR 613.1d–f, CR 613.4b–c.

---

### 31.4 Prevention of Part of the Damage from a Source (*Sphere of Law*, CR 105.2, 202.2b, 608.2h, 614.5, 615.1, 615.12, 616.1)

- **State, Actions, Events, Replacements & Prevention:**
  - Add prevention modification `{:prevent_amount, pos_integer()}` to `Preme.IR.Op.replacement_modification()`, `Preme.IR.Validator`, `Preme.Templates.Loader`, and `Preme.Replacements`.
  - Unlike floating finite `{:prevent_up_to, n}` shields, `{:prevent_amount, n}` has **no shared remaining pool**: it applies independently to every matching `DealDamage` event (at most once per event per CR 614.5).
- **Templates & Slots (1 — `counters-and-prevention-1` + 2 new slots):**
  - `prevent_n_damage_from_source` (`abilities.yaml`): `"If {src:prevention_damage_source} would deal damage to {rec:prevention_damage_recipient}, prevent {amount:pos_number} of that damage."` -> `%{kind: :prevention, pattern: {:damage, %{source: "$src", recipient: "$rec", combat: :any}}, modification: {:prevent_amount, "$amount"}}` (*Sphere of Law* L1).
  - `:prevention_damage_source`: `"a source"` (`:any`), `"a {c:color} source"` (`{:color, c}`), `"a source an opponent controls"` (`{:controller, :opponent}`), `"an artifact"` (`{:type, :artifact}`), `"a creature"` (`{:type, :creature}`).
  - `:prevention_damage_recipient`: `"you"` (`:controller`), `"you or a permanent you control"` (`{:or, [:controller, {:and, [:permanent, {:controller, :you}]}]}`), `"you or a creature you control"` (`{:or, [:controller, {:and, [:permanent, {:type, :creature}, {:controller, :you}]}]}`), `"a planeswalker you control"` (`{:and, [:permanent, {:type, :planeswalker}, {:controller, :you}]}`), `"a {st:creature_type} creature you control"` (`{:and, [:permanent, {:type, :creature}, {:subtype, st}, {:controller, :you}]}`), `"equipped creature"` (`{:and, [:attached, :permanent, {:type, :creature}]}`).
- **Where it plugs in:**
  - `Preme.Replacements`:
    - Static `kind: :prevention` candidates are already collected in `build_ctx/1` and matched on `:damage` events via `damage_parties_match?/5` (skipping when `ev.unpreventable? == true` per CR 615.12).
    - Verify `damage_parties_match?/5` reads `ev.source_id` characteristics from live `sctx.chars` with fallback to `state.lki[ev.source_id].characteristics` (CR 608.2h), so a colorless land producing `{R}` (*Karplusan Forest*, CR 105.2 / 202.2b) does **not** match `{:color, :red}`, while a red spell or creature (including the player's own) does.
    - In `modify_one/4` for `{:prevent_amount, n}` on `%Events.DealDamage{amount: amt}`: if `amt <= n`, return `:prevented`; else return `{:event, %{ev | amount: amt - n}}`. Participates normally in CR 616.1 ordering with damage doublers/multipliers (`replacement_order`).
- **CR rules:** CR 105.2, CR 202.2b, CR 608.2h, CR 614.5, CR 615.1, CR 615.12, CR 616.1.

---

### 31.5 Card Types Among Cards in Graveyards (*Tarmogoyf*, CR 205.2a–b, 205.3a, 205.4a, 208.2a, 604.3, 604.3a, 608.2n, 613.4a–c, 704.5f–g)

- **State, Actions, Events, Replacements & Prevention:**
  - Add value expression `{:count_card_types, :all_graveyards | :your_graveyard | :opponents_graveyards}` to `Preme.IR.Op.value_expr()`, `Preme.IR.Validator`, `Preme.Templates.Loader`, and `Preme.IR.Eval`.
  - Add Layer 7a modification `{:layer7a, {:set_pt_cda_pair, value_expr(), value_expr()}}` to `Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Templates.Loader`, `Preme.Characteristics`, `Preme.CardLoader`, and `Preme.Layers`.
- **Templates & Slots (2 — `attack-restrictions-and-cda-1` + 1 new slot):**
  - `:gy_card_types_scope`: `"all graveyards"` (`:all_graveyards`), `"your graveyard"` (`:your_graveyard`), `"your opponents' graveyards"` (`:opponents_graveyards`).
  - `cda_pt_plus_one_card_types_gy` (`abilities.yaml`): `[power from card type count {gy:gy_card_types_scope} {n:pos_number}]` -> `%{kind: :static, filter: :self, modifications: [{:layer7a, {:set_pt_cda_pair, {:count_card_types, "$gy"}, {:add, {:count_card_types, "$gy"}, "$n"}}}]}` (*Tarmogoyf* L1).
  - `cda_power_plus_card_types_gy` (`abilities.yaml`): `"{SELF}'s power is equal to {n:pos_number} plus the number of card types among cards in {gy:gy_card_types_scope}."` -> `%{kind: :static, filter: :self, modifications: [{:layer7a, {:set_cda_power, {:add, "$n", {:count_card_types, "$gy"}}}}]}` (*Nighthawk Scavenger* L2).
- **Where it plugs in:**
  - **`Preme.CardLoader` & `Preme.Templates.PoolCoverage` (`"1+*"` stat blocker — Planner Trap):**
    - Accept `{:dynamic, "1+*"}` (alongside `{:dynamic, "*"}`) in `CardLoader.check_static_stats/3` and `PoolCoverage.maybe_add_stat_blocker/4` for power/toughness (still rejecting other unsupported dynamic stats like `"*+1"` only if uncovered, or `"X"`/`"?"`).
    - In `CardLoader.dynamic_pt_covered?/3` (and `PoolCoverage`'s parity check): treat `{:layer7a, {:set_pt_cda_pair, _, _}}` as covering both `power` and `toughness` (including `{:dynamic, "*"}` and `{:dynamic, "1+*"}`), while `{:layer7a, {:set_cda_power, _}}` covers only `power` (so a card with `"1+*"` toughness compiles ONLY if it has a matching Layer 7a P/T CDA!).
  - **`Preme.Characteristics.source_zones/2`:** Include `{:layer7a, {:set_pt_cda_pair, _, _}}` alongside `{:layer7a, {:set_pt_cda, _}}` and `{:layer7a, {:set_cda_power, _}}` so it returns `@all_zone_kinds` (CR 604.3 — functions in hand, library, graveyard, exile, stack, battlefield, command).
  - **`Preme.IR.Eval.eval_int_checked/4`:** Evaluate `{:count_card_types, scope}` by selecting graveyard zones for `scope` (`:all_graveyards` -> every player in `state.turn_order`, `:your_graveyard` -> `[ctrl]`, `:opponents_graveyards` -> `Enum.reject(state.turn_order, &(&1 == ctrl))`; using `obj.owner_id` as `ctrl` off the battlefield per CR 109.5), filtering strictly to `obj.kind == :card` (CR 111.6: tokens briefly in a graveyard before SBA 704.5d are not cards), and reading each card's types without re-entering `Layers`: when `ctx.chars_map` is present (inside `Layers`), check `Map.get(ctx.chars_map, oid)` first and on miss read `{eff_base, _} = CardDefinition.effective_base(obj.base, obj.zone, obj.active_face)` directly (handling split, Adventure, and MDFC cards in graveyards accurately without infinite `Layers` recursion!); outside `Layers`, use `Characteristics.get/2`. Take the `MapSet` union of `types` and return `MapSet.size/1`. Multi-type cards (e.g., Artifact Creature, Kindred Instant) contribute all their card types (CR 205.2b); supertypes (Basic, Snow, Legendary, CR 205.4a) and subtypes (Plains, Goblin, Aura, CR 205.3a) are never in `types` and never counted.
  - **`Preme.Layers`:**
    - Extend `Layers.normalize_base_pt/1` so `{:dynamic, "1+*"}` normalizes to `1` (and generally `N+*` / `*+N` to `N`, `"*"` to `0`, per CR 208.2a: undetermined `*` inside a calculation is `0`), so if *Tarmogoyf* loses all abilities in Layer 6 (*Merfolk Trickster* / *Dress Down*), its base toughness cleanly resolves to integer `1` (`0/1`, surviving SBA 704.5f) instead of leaving a raw tuple `{:dynamic, "1+*"}`.
    - Resolve `{:layer7a, {:set_pt_cda_pair, p_expr, t_expr}}` into `{:layer7a, {:set_cda_pt, {p, t}}}` in `resolve_layer7a_mod/4` (applying in Layer 7a in all zones, gated on `:creature in acc.types` on `:battlefield` per CR 208.3; overridden by Layer 7b like *Godhead of Awe* per CR 613.4b; stacked under Layer 7c per CR 613.4c). Ensure `Layers.evaluate_single_off_battlefield/3` (and `Layers.evaluate_all/1`) runs Layer 7a CDAs for objects in hand/graveyard/exile/library/stack. Because instant/sorcery resolution moves the spell to its owner's graveyard before SBAs run (CR 608.2n), a 2/3 Tarmogoyf dealt 3 damage by an Instant (with no Instant in graveyards) is already 3/4 when SBA 704.5g checks.
- **CR rules:** CR 205.2a, CR 205.2b, CR 205.3a, CR 205.4a, CR 208.2a, CR 604.3, CR 604.3a, CR 608.2n, CR 613.4a–c, CR 704.5f, CR 704.5g.

---

### 31.6 The Resolution-Time `"If ..."` Condition (*Giant's Ire*, CR 109.2, 603.4, 605.1a, 608.2c)

- **State, Actions, Events, Replacements & Prevention:** None. Reuses existing `{:if, cond_expr, op, nil}`, `{:exists, {:objects_in, :battlefield, pred}}`, `{:draw_cards, ...}`, `{:change_life, ...}`, `{:scry, ...}`, and `{:surveil, ...}` in `Preme.IR.Op`, `Preme.IR.Eval`, `Preme.IR.Validator`, and `Preme.Effects.VM`.
- **Templates & Slots (4 — `copies-and-conditionals-1` + 1 new slot):**
  - `:sentence_if_condition` in `Preme.Templates.Slots`:
    - **Case-sensitivity guard (Planner Trap):** Strictly requires capitalized `"If "` at the start of the matched string (`<<"If ", rest::binary>>`), NEVER matching lowercase `"if "` after a trigger comma (even though `Loader` compiles clauses with `case_insensitive_initial?: true`, placing `{cond:sentence_if_condition}` at position 0 delegates leading-case validation to the slot parser itself!). Guarantees zero ambiguity with CR 603.4 intervening-`if` prefixes such as `trigger_self_enters_if`.
    - Accepts:
      - `"If you control (a|an|another) {st:permanent_subtype}"` -> `{:exists, {:objects_in, :battlefield, {:and, [optional :other, :permanent, {:subtype, st}, {:controller, :you}]}}}` using `Preme.Subtypes.permanent_subtype?/1` (covering creature subtypes like Giant/Wizard/Faerie/Kithkin/Treefolk/Angel/Eldrazi/Hero/Mutant/Rabbit and non-creature subtypes like Equipment/Desert; battlefield-only per CR 109.2 so a Kindred Sorcery — Giant on `:stack` never counts as a Giant you control!).
      - `"If you control (a|an|another) (artifact|creature|enchantment|land|planeswalker|permanent)"`
      - `"If you control {n:pos_number} or more (creatures|lands|artifacts|enchantments|permanents)"`
      - `"If you control (a|another) creature with power {n:pos_number} or greater"`
      - `"If you attacked this turn"`, `"If a creature died this turn"`, `"If an opponent lost life this turn"`, `"If you've gained {n:pos_number} or more life this turn"`, `"If there are {n:pos_number} or more cards in your graveyard"`, `"If there are {n:pos_number} or more creatures on the battlefield"`, `"If creatures you control have total power {n:pos_number} or greater"`, and existing hand-size checks (`"If you have no cards in hand"`, `"If you have {n} or (more|fewer) cards in hand"`).
    - Explicitly excludes `"If it was kicked"` / `"If {SELF} was kicked"` (handled by `if_kicked`).
  - Four clauses (`clauses.yaml`):
    1. `if_cond_draw_card_singular`: `"{cond:sentence_if_condition}, draw {count:singular_one} card."` -> `{:if, "$cond", {:draw_cards, :controller, "$count"}, nil}` (*Giant's Ire* L1).
    2. `if_cond_gain_life`: `"{cond:sentence_if_condition}, {who:player_plural_subject} gain {amount:pos_number} life."` -> `{:if, "$cond", {:change_life, :gain, "$who", "$amount"}, nil}` (*Scroll of Avacyn* L1).
    3. `if_cond_scry`: `"{cond:sentence_if_condition}, scry {amount:pos_number}."` -> `{:if, "$cond", {:scry, :controller, "$amount"}, nil}` (*Rabbit Response* L1).
    4. `if_cond_surveil`: `"{cond:sentence_if_condition}, surveil {amount:pos_number}."` -> `{:if, "$cond", {:surveil, :controller, "$amount"}, nil}` (*Failed Fording* L1).
- **Where it plugs in:**
  - `Preme.Templates.Slots` & `Preme.Templates.Matcher`: resolves `{:if, cond, op, nil}` cleanly during resolution (CR 608.2c).
  - `Preme.Characteristics.mana_ability?/1`: verify `{:seq, [{:add_mana, %{G: 1}, 1}, {:if, ..., {:change_life, :gain, :controller, 1}, nil}]}` (*Black Tom Cassidy*) stays recognized as a CR 605.1a mana ability (adds mana, no targets, not loyalty, no library ops).
- **CR rules:** CR 109.2, CR 603.4, CR 605.1a, CR 608.2c.

---

### 31.7 `"Has an Adventure"` and Entering with an Additional Counter (*Mysterious Pathlighter*, CR 614.1d, 614.12, 707.2, 716.2a–b, 716.3b)

- **State, Actions, Events, Replacements & Prevention:** None new. Reuses existing `:has_adventure` predicate (`lib/preme/predicate.ex`) and existing external ETB replacement pattern `{:enters, pred}` + modification `{:enters_with_counters, kind, count}` in `Preme.Replacements`.
- **Templates (2 — `counters-and-prevention-1`):**
  1. `subj_qual_has_adventure` (`subject_parts.yaml`, subsection `qualifiers`): `"that has an Adventure"` -> `ir: "has_adventure"`, `scope_rule: "shared"`, `allowed_zones: ["battlefield", "graveyard", "stack"]`, `allow_in_static: true` (*Mysterious Pathlighter* L2; also automatically unlocks *Edgewall Inn* L4 via existing `return_from_gy`).
  2. `enters_with_additional_counter` (`abilities.yaml`): `"{who:static_singular} enters with an additional {k:counter_kind} counter on it."` -> `%{kind: :replacement, pattern: {:enters, "$who"}, modification: {:enters_with_counters, "$k", 1}}` (*Mysterious Pathlighter* L2).
- **Where it plugs in:**
  - `Preme.Templates.SubjectGrammar` & `templates/subject_parts.yaml`: wires `subj_qual_has_adventure` in `:static_singular` and targeting domains.
  - `Preme.Replacements`: evaluates external `{:enters, pred}` against `Layers.prospective/2` characteristics (CR 614.12), adding `1` counter of kind `k` to `ev.enters_with_counters` (interacting with CR 616.1c copy replacements so *Clone* copying an adventurer satisfies `:has_adventure`, and with CR 616.1 / Vorinclex / Doubling Season).
  - **CR 716.2b / CR 707.2 verification (`Preme.Predicate`, `Preme.Layers`):** Route `Predicate.context_for_object/2` through the shared `copy_base` helper (§31.18: `obj.meta.copy_base || obj.base` when `obj.zone == :battlefield and not obj.face_down?`, else `obj.base`) so `Predicate.matches_object?(:has_adventure)` (which reads `ctx.base`) sees copied Adventure characteristics on both token copies (*Rite of Replication*) and nontoken copies (*Clone*) of an adventurer permanent (`layout: "adventure"`, `faces: [f1, f2]`), while an Adventure spell on `:stack` (`active_face == 2`) has `layout` flattened without the alternative face and never matches `:permanent` / `:has_adventure` (CR 716.3b).
- **CR rules:** CR 614.1d, CR 614.12, CR 707.2, CR 716.2a, CR 716.2b, CR 716.3b.

---

### 31.8 Split Second (*Sudden Shock*, CR 116.2, 603.2, 603.3, 605.1a, 605.3a, 608.2g, 702.61a–c)

- **State, Actions, Events, Replacements & Prevention:**
  - Add keyword `:split_second` to `templates/keywords.yaml`, `Preme.Templates.Slots`, `Preme.Templates.Loader`, `Preme.Templates.SubjectGrammar`, `Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Characteristics.source_zones/2` (`[:stack, :battlefield]`, matching `:cascade`/`:storm` so it appears on `:stack` and `:battlefield` while functioning only on `:stack`), `Preme.Projection.Descriptions`, `Preme.Oracle.Expectations`, and `Preme.Oracle.PlainDataCheck`.
- **Templates (1 — `abilities-and-split-second-1`):**
  1. `keyword:split_second` (`keywords.yaml`): `"split second"` (*Sudden Shock* L1; also unlocks *Samut, Tyrant of Naktamun* L1 via existing `static_plural_have_keyword`).
- **Where it plugs in:**
  - **`Preme.Stack.split_second_on_stack?(state, chars_map \\ nil)`:** Returns `true` iff any live object on `:stack` with `obj.kind in [:card, :copy]` (never `kind: :ability`, CR 702.61a) has `:split_second in chars.keywords` (computed through `Characteristics`/`Layers` so granted split second like *Samut* and spell copies work; multiple instances are redundant per CR 702.61c; once the spell leaves `:stack` — resolving or countered — split second immediately stops functioning, even if it stays on `:battlefield` like *Sulfur Elemental*).
  - **Enforcement:**
    1. `Preme.Stack.cast_spell/4` (and `Preme.Effects.VM` `:choose_cast_from_exile` / resolution-time casting for *Etali*, *Cascade*, *Madness*, *Electrodominance* per CR 608.2g): immediately return `{:error, :split_second}` when `Stack.split_second_on_stack?(state)` is `true` — covering casts from hand, graveyard, exile, library, or during resolution.
    2. `Preme.Stack.activate_ability/4` (non-mana path only — after routing `Characteristics.mana_ability?(ability)` to `activate_mana_ability`): immediately return `{:error, :split_second}` when `Stack.split_second_on_stack?(state)` is `true` — covering battlefield, hand (cycling, ninjutsu), and graveyard (encore, unearth, *Reassembling Skeleton*).
    3. `Preme.SpecialActions.do_suspend/4` (CR 702.62a, CR 702.62c): suspending a card is only legal if the player could begin to cast it, taking into account casting prohibitions including split second — immediately return `{:error, :split_second}` when `Stack.split_second_on_stack?(state)` is `true`. (`:plot` is already blocked by its empty-stack sorcery-timing requirement per CR 702.170a.)
    4. `Preme.LegalActions`: omit all `:cast_spell`, non-mana `:activate_ability`, and `:suspend` special actions when `Stack.split_second_on_stack?(state)` is `true`.
  - **Explicitly still allowed (CR 702.61b):**
    - Mana abilities (`Preme.Stack.activate_mana_ability/4`, CR 605.1a / 605.3a);
    - Special actions that do not require casting legality or an empty stack: `:turn_face_up` (morph/megamorph/disguise, CR 116.2b) and `:foretell` (CR 116.2h);
    - Triggered abilities (`Preme.Triggers` — still trigger, stack above the split-second spell, choose targets, and resolve normally, including countering the split-second spell via Ward or *Stratus Dancer*).
- **CR rules:** CR 116.2, CR 117.1, CR 603.2, CR 603.3, CR 605.1a, CR 605.3a, CR 608.2g, CR 702.61a–c.

---

### 31.9 `"Can't Attack You"` (*Blazing Archon*, CR 508.1b, 508.1c, 508.1d, 613.11)

- **State, Actions, Events, Replacements & Prevention:**
  - Add rule modifications `{:rule, {:cant_attack_player, :controller}}` and `{:rule, {:cant_attack_player_or_planeswalkers, :controller}}` to `Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Templates.Loader`, and `Preme.Layers`.
  - Add two maps on `%Preme.RuleEffects{}`:
    - `cant_attack_player: %{optional(GameObject.object_id()) => MapSet.t(Player.id())}`
    - `cant_attack_planeswalkers_of: %{optional(GameObject.object_id()) => MapSet.t(Player.id())}`
- **Templates (4 — `attack-restrictions-and-cda-1`):**
  1. `static_plural_cant_attack_you` (`abilities.yaml`): `"{target:static_plural} can't attack you."` -> `%{kind: :static, filter: "$target", modifications: [{:rule, {:cant_attack_player, :controller}}]}` (*Blazing Archon* L2).
  2. `static_plural_cant_attack_you_or_pws` (`abilities.yaml`): `"{target:static_plural} can't attack you or planeswalkers you control."` -> `%{kind: :static, filter: "$target", modifications: [{:rule, {:cant_attack_player_or_planeswalkers, :controller}}]}` (*Sandwurm Convergence* L1).
  3. `static_singular_cant_attack_you_or_pws` (`abilities.yaml`): `"{target:static_singular} can't attack you or planeswalkers you control."` -> `%{kind: :static, filter: "$target", modifications: [{:rule, {:cant_attack_player_or_planeswalkers, :controller}}]}` (*Spectral Grasp* L2).
  4. `static_singular_pt_keywords_cant_attack_you_or_pws` (`abilities.yaml`): `"{target:static_singular} gets {pt:pt_mod}, has {kws:keyword_list}, and can't attack you or planeswalkers you control."` -> `%{kind: :static, filter: "$target", modifications: [{:layer7c, {:modify_pt, "$pt"}}, ["layer6_keywords", "$kws"], {:rule, {:cant_attack_player_or_planeswalkers, :controller}}]}` (*Vow of Duty* L2).
- **Where it plugs in:**
  - `Preme.Layers`: evaluates the static filter dynamically against Layer 1–7 characteristics (so power/flying/chosen-color filters like *Reverence*, *Sandwurm Convergence*, and *Teferi's Moat* reflect current board state at declare-attackers time), resolves `:controller` to the static ability's controller (`ctrl`), and adds `ctrl` to `rules.cant_attack_player[oid]` (and for `:cant_attack_player_or_planeswalkers`, also to `rules.cant_attack_planeswalkers_of[oid]`).
  - `Preme.RuleEffects.can_attack_target?(rules, attacker_id, target, chars_map)`:
    - `{:player, pid}` -> `not MapSet.member?(Map.get(rules.cant_attack_player, attacker_id, MapSet.new()), pid)`;
    - `{:object, pw_oid}` -> `case Map.get(chars_map, pw_oid) do %{controller_id: pw_ctrl} -> not MapSet.member?(Map.get(rules.cant_attack_planeswalkers_of, attacker_id, MapSet.new()), pw_ctrl); _ -> true end`.
    - Therefore `"can't attack you"` leaves planeswalkers that player controls attackable (CR 508.1b), while `"can't attack you or planeswalkers you control"` forbids both.
  - `Preme.Combat`:
    - `validate_each_attacker/5`: checks `RuleEffects.can_attack_target?(rules, aid, target, chars_map)` (returning `{:error, {:illegal_attack_target, aid, target}}` when forbidden, CR 508.1c).
    - `validate_must_attack_requirements/5` (CR 508.1d): computes per-attacker `legal_targets_for_aid = Enum.filter(valid_targets, &RuleEffects.can_attack_target?(rules, aid, &1, chars_map))`:
      - If `aid` has `must_attack_player` (e.g. Encore), keep only required players `pid` where `{:player, pid}` is in `legal_targets_for_aid`; if none remain (e.g. *Blazing Archon* forbids attacking that opponent), the requirement cannot be fulfilled, so `aid` is free to attack a planeswalker or stay back.
      - If `aid` has general `must_attack` (e.g. *Juggernaut*, *Flamewake Phoenix*), `aid` MUST attack one of `legal_targets_for_aid` when `legal_targets_for_aid != []` (e.g., *Juggernaut* must attack *Ajani* when *Blazing Archon* forbids Bob), and is not forced to attack when `legal_targets_for_aid == []` (e.g., *Sandwurm Convergence* forbids both Bob and *Ajani*).
    - Post-declaration characteristic changes (shrinking power or granting flying during `:declare_attackers` after declaration) never remove an already-attacking creature from combat (CR 508.1c applies only when declaring attackers).
- **CR rules:** CR 508.1b, CR 508.1c, CR 508.1d, CR 508.2, CR 613.11.

---

### 31.10 Targeting and Countering Activated and Triggered Abilities (*Stifle*, CR 113.3b–c, 113.7a, 115.1–2, 115.5, 602.2, 603.3, 605.1a, 605.3a–b, 608.2b, 608.2h, 701.6a–b, 701.20b, 702.49b)

- **State, Actions, Events, Replacements & Prevention:**
  - Add three predicates to `Preme.Predicate`, `Preme.Targeting`, `Preme.IR.Op`, `Preme.IR.Validator`, and `Preme.Templates.Loader`:
    1. `:activated_ability` — matches `obj.zone == :stack and obj.kind == :ability and obj.stack_data.kind == :ability` (never matches spells; mana abilities never use the stack per CR 605.3b so they can never be targeted; loyalty, equip, crew, cycling, encore, ninjutsu abilities all have `stack_data.kind == :ability`).
    2. `:triggered_ability` — matches `obj.zone == :stack and obj.kind == :ability and obj.stack_data.kind == :triggered_ability` (includes regular, delayed, reflexive, and keyword triggers such as prowess, ward, storm, rebound, suspend, and cycling triggers).
    3. `{:source_matches, Predicate.t()}` — matches a stack ability whose source object matches `pred`, evaluating live `chars_map[source_object_id]` when the source is still in its zone (so *Eaten by Piranhas* removing Artifact from *Rune-Sealed Wall* makes *Rust* fail to resolve at CR 608.2b!) and falling back to `state.lki[source_object_id].characteristics` / `stack_data.source_lki.characteristics` when the source already left (CR 113.7a / CR 608.2h — e.g. sacrificed *Burnished Hart* or *Chromatic Star*).
- **Templates & Slots (5 — `stack-abilities-1` + 1 new slot):**
  - `:ability_source_filter`: `"an artifact source"` (`{:type, :artifact}`), `"a noncreature source"` (`{:not, {:type, :creature}}`), `"an artifact or enchantment source"` (`{:or, [{:type, :artifact}, {:type, :enchantment}]}`).
  - Subject parts (`templates/subject_parts.yaml`):
    1. `subj_head_activated_ability` (`heads`): `"activated ability"` -> `:activated_ability` (*Bind* L1).
    2. `subj_head_triggered_ability` (`heads`): `"triggered ability"` -> `:triggered_ability` (*Disallow* L1).
    3. `subj_head_activated_or_triggered_ability` (`heads`): `"activated or triggered ability"` -> `{:or, [:activated_ability, :triggered_ability]}` (*Stifle* L1).
    4. `subj_qual_from_source` (`qualifiers`): `"from {src:ability_source_filter}"` -> `{:source_matches, "$src"}` (*Rust* L1).
  - Clause (`templates/clauses.yaml`):
    5. `counter_stack_ability`: `"Counter {target:stack_object_subject}."` -> `{:counter_stack_object, "$target"}` (*Stifle* L1).
- **Where it plugs in:**
  - **`Preme.Templates.SubjectGrammar` (Ambiguity guard — Planner Trap):**
    - Allow `"stack"` in `controllers` (`you_dont_control`, `opponent_controls`, `you_control`, for *Nimble Obstructionist*).
    - Allow mixed `:spell` + `:stack` branch lists (e.g., `"target spell, activated ability, or triggered ability"` [*Disallow*], `"target triggered ability or colorless spell"`, `"target activated ability, triggered ability, or legendary spell"` [*Tale's End*]) to resolve under entity `:stack` **only when at least one branch is `:stack`** (an ability branch), so pure spell phrases stay entity `:spell` and never collide between `counter_stack_ability` and existing `counter_stack_object`!
  - **`Preme.Targeting`:** Ensure `Targeting.candidate_objects/4` includes `:stack` objects whenever a filter contains `:activated_ability`, `:triggered_ability`, or `:spell` (including inside `{:or, ...}` / `{:and, ...}`), enforces CR 115.5 self-targeting exclusion (`oid != stack_object_id`), checks `controller_id` on stack abilities for `"you don't control"`, and evaluates `{:source_matches, pred}` cleanly in both `legal_targets/4` and `revalidate_targets/2`.
  - **`Preme.Effects.VM` & `Preme.EventPipeline`:** Existing `{:counter_stack_object, target}` already counters `kind: :ability` on `:stack` via `CounterStackObject` -> `CeaseToExist` without refunding paid costs (CR 701.6a–b).
  - **Ninjutsu reveal cleanup (CR 702.49b, CR 701.20b — Planner Trap):** Verify that countering a ninjutsu ability removes the ability from `:stack` via `CeaseToExist`, so `Projection.revealed_by_stack_ability?/2` and `Oracle.Expectations.revealed_by_stack_ability_in_projection?/3` (which scan live `:stack` objects) immediately stop revealing the Ninja in hand, reverting `visible_to` from `[alice, bob]` back to `[alice]`.
- **CR rules:** CR 113.3b–c, CR 113.7a, CR 115.1, CR 115.2, CR 115.5, CR 602.2, CR 603.3, CR 605.1a, CR 605.3a–b, CR 608.2b, CR 608.2h, CR 701.6a–b, CR 701.20b, CR 702.49b.

---

### 31.11 Investigate Triggers (*Erdwal Illuminator*, CR 603.2, 701.16a)

- **State, Actions, Events, Replacements & Prevention:**
  - `Preme.TurnHistory`: add `investigate_counts: %{optional(Player.id()) => non_neg_integer()}` (default `%{}`), with helper `record_investigate/2` returning `{new_count, updated_history}` (mirroring `record_cycle/2` and `life_gain_events`; reset on `TurnStarted`).
  - `Preme.Events.Investigate`: add `investigate_number: pos_integer() | nil` (default `nil`).
- **Templates (2 — `sacrifice-and-investigate-1`):**
  1. `trigger_you_investigate_first_time` (`prefixes.yaml`): `"Whenever you investigate for the first time each turn, "` -> `%{kind: :triggered, event: :investigate, filter: :controller, first_time_each_turn?: true}` (*Erdwal Illuminator* L2).
  2. `investigate_additional_time` (`clauses.yaml`): `"Investigate an additional time."` -> `{:investigate, :controller, 1}` (*Erdwal Illuminator* L2).
- **Where it plugs in:**
  - `Preme.EventPipeline`: when executing `%Events.Investigate{player_id: pid}` (emitted by `VM` `{:investigate, subj, count}`, one event per investigate action — never emitted by direct `CreateToken` for Clue tokens like *Forecasting Fortune Teller*!), call `TurnHistory.record_investigate(state.turn_history, pid)` and stamp `investigate_number: n` on the emitted `%Events.Investigate{}`.
  - `Preme.Triggers`:
    - Recognize `%Events.Investigate{player_id: pid}` in `post_triggerable_event?/1`.
    - Add `:investigate` subject extraction returning `[{:player, pid}]` with `filter: :controller`.
    - Add `first_time_ok?/4` clause for `%{first_time_each_turn?: true}` on `%Events.Investigate{investigate_number: n}` checking `n == 1` (so investigating twice triggers only on `n == 1`, and *Erdwal Illuminator*'s own resolving trigger is `n == 2` / `3` and never re-triggers itself).
- **CR rules:** CR 603.2, CR 701.16a.

---

### 31.12 Sacrifice Triggers (*Graf Mole*, *Gluttonous Guest*, CR 111.6–7, 111.10f–g, 602.2, 603.2, 603.2c, 603.10a, 614.6, 701.21a, 704.5d, 704.5j)

- **State, Actions, Events, Replacements & Prevention:**
  - Extend `:triggered` abilities with optional `sacrificer: :controller | :opponent | :any` and batched event `:sacrificed_batch` (alongside existing look-back `:sacrificed`) in `Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Templates.Loader`, and `Preme.Triggers`.
  - No new events: `EventPipeline` already emits `%Events.MoveZone{from: :battlefield, to: to, reason: :sacrifice}` (preserving `reason: :sacrifice` even when a replacement effect redirects `to` from graveyard to `:exile`, CR 614.6; never setting `reason: :sacrifice` for lethal damage, 0 toughness, destroy, exile, or the legend rule CR 704.5j).
- **Templates & Slots (3 — `sacrifice-and-investigate-1` + 3 new slots; *Gluttonous Guest* needs 0 extra templates):**
  - `:sacrifice_player`: `"you sacrifice"` (`:controller`), `"an opponent sacrifices"` (`:opponent`), `"a player sacrifices"` (`:any`).
  - `:sacrifice_trigger_filter` (evaluated via pre-departure LKI, CR 603.10a): optional `"{SELF} or "`, determiner `"a" | "an" | "another"`, optional `"nontoken "`, optional `"noncreature "`, optional `"{c:color} "`, plus permanent noun/type/subtype/predefined-token phrases: `"permanent"`, `"creature"`, `"artifact"`, `"enchantment"`, `"land"`, `"token"`, `"artifact or creature"`, `"creature or artifact"`, `"Clue or Food"`, `"<PredefinedToken>"` (subtype only — matching both tokens and nontokens, e.g. `"Clue"` -> `{:and, [:permanent, {:subtype, "Clue"}]}`), `"<PredefinedToken> token"` (`{:and, [:permanent, :token, {:subtype, kind}]}`, e.g. `"Blood token"`), or `<PermanentSubtype>`.
  - `:sacrifice_plural_filter`: optional `"other "`, optional `"nontoken "`, plus `"permanents"`, `"creatures"`, `"artifacts"`, `"enchantments"`, `"lands"`, `"tokens"`, `"Clues"`, `"Foods"`, `"Treasures"`, `"Blood tokens"`, `"Clue tokens"`, `"Food tokens"`, `"Treasure tokens"`.
  - Prefixes (`prefixes.yaml`):
    1. `trigger_player_sacrifices`: `"Whenever {who:sacrifice_player} {filter:sacrifice_trigger_filter}, "` -> `%{kind: :triggered, event: :sacrificed, sacrificer: "$who", filter: {:predicate, "$filter"}}` (*Graf Mole* L1; also matches *Gluttonous Guest* L2).
    2. `trigger_player_sacrifices_during`: `"Whenever {who:sacrifice_player} {filter:sacrifice_trigger_filter} {turn:turn_timing}, "` -> `%{kind: :triggered, event: :sacrificed, sacrificer: "$who", filter: {:predicate, "$filter"}, during: "$turn"}` (*Tolls of War* L2).
    3. `trigger_player_sacrifices_one_or_more`: `"Whenever {who:sacrifice_player} one or more {filter:sacrifice_plural_filter}, "` -> `%{kind: :triggered, event: :sacrificed_batch, sacrificer: "$who", filter: {:predicate, "$filter"}}` (*Blood Hypnotist* L2).
- **Where it plugs in:**
  - `Preme.Triggers` (look-back pass, CR 603.10a):
    - Mark `:sacrificed_batch` as a look-back matcher alongside `:sacrificed`.
    - For `:sacrificed`: match `%Events.MoveZone{from: :battlefield, to: to, reason: :sacrifice, object_id: old_oid}` (`to != :battlefield`, regardless of post-replacement destination per CR 614.6). Determine `sacrificer_id` from the sacrificed permanent's pre-departure effective `controller_id` in `before_chars_map[old_oid]` (CR 701.21a: only a permanent's controller can sacrifice it). Check `sacrificer_matches?(ab.sacrificer, sacrificer_id, obs_ctrl)`, `during_matches?(ab.during, active_pid, obs_ctrl)`, and evaluate `filter: {:predicate, pred}` against `before_state` / `before_chars_map[old_oid]` (honoring `token?`, dynamic pre-departure types/subtypes like crewed Vehicles or animated Blood tokens, `:other` excluding `source_object_id`, and abilities stripped before sacrifice like *Witness Protection*).
    - For `:sacrificed_batch`: add a batch-aggregation pass in `Triggers.collect/3` (mirroring `aggregate_add_counters/1` and `aggregate_combat_damage/1`) grouping simultaneous `MoveZone{from: :battlefield, reason: :sacrifice}` events in the same batch by `sacrificer_id` into synthetic batch records `%{sacrificer_id: pid, object_ids: [old_oids]}` so each observer with `event: :sacrificed_batch` triggers **at most once** per simultaneous sacrifice batch whenever `sacrificer_matches?` holds and `Enum.any?(object_ids, &matches_pred?)` (CR 603.2c), honoring `"This ability triggers only once each turn."` and CR 603.10a simultaneous self+other sacrifice.
- **CR rules:** CR 111.1, CR 111.6, CR 111.7, CR 111.10f–g, CR 602.2, CR 603.2, CR 603.2c, CR 603.10a, CR 614.6, CR 701.21a, CR 704.5d, CR 704.5j.

---

### 31.13 *Manabond*'s Reveal, Put onto the Battlefield and Discard (CR 614.12a, 701.9a, 701.20a, 701.20c)

- **State, Actions, Events, Replacements & Prevention:**
  - Add general VM primitive `{:reveal_hand, subject_expr()}` to `Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Templates.Decoder.Instructions`, `Preme.Effects.VM`, `Preme.Effects.PlayerBinding`, `Preme.Templates.Matcher`, and `Preme.Projection.Descriptions`.
- **Templates (1 — `hand-cast-and-foretell-1`):**
  1. `reveal_hand_put_all_lands_discard_hand` (`clauses.yaml`): `[reveal hand and deploy lands]` -> `{:may, :controller, {:seq, [{:reveal_hand, :controller}, {:move_zone, {:objects_in, :your_hand, {:and, [:card, {:type, :land}]}}, :battlefield, %{controller: :controller}}, {:discard_hand, :controller}]}}` (*Manabond* L1).
  - Keeps `"You may "` inside the pattern and explicitly wraps in `{:may, :controller, {:seq, ...}}` so the whole optional instruction asks one `:confirm_may` prompt (answered via `may: true | false`, followed by *Necroblossom Snarl*'s `choose: [...]` when accepted — matching `SCENARIOS.md` and `core/etb-optional-costs.yaml`). `OptionalAction.may_option_legal?/6` unwraps the leading op of `:seq` (`{:reveal_hand, :controller}`), which is always legal (even with 0 lands or 0 cards in hand, revealing your hand is a legal action).
- **Where it plugs in:**
  - `Preme.Effects.VM`:
    - When `may: false`: no-op (no reveal, no land entry, no discard).
    - When `may: true`, runs the three general primitives in sequence:
      1. `{:reveal_hand, :controller}`: collects all cards currently in each resolved live player's hand in APNAP order and emits `%Events.CardsShown{entity_ids: hand_eids, viewers: state.turn_order, reason: :reveal}` (CR 701.20a, 701.20c) when `hand_eids != []`.
      2. `{:move_zone, {:objects_in, :your_hand, {:and, [:card, {:type, :land}]}}, :battlefield, %{controller: :controller}}`: resolves all land cards in `{:hand, pid}` and moves ALL of them onto `:battlefield` under `pid`'s control in **one simultaneous** `EventPipeline.apply_all_and_continue/4` batch (`%Events.MoveZone{object_id: oid, to: :battlefield, controller_id: pid, reason: :effect}`). Because Stage 1 `Replacements.plan_batch` evaluates against pre-batch state before any move executes (`Replacements` excludes only `entering_oid` itself), *Necroblossom Snarl*'s `{:optional_reveal_from_hand_or_tapped, ...}` sees other simultaneously entering lands (e.g. Forest) still in `{:hand, pid}` and allows revealing them (CR 614.12a, 701.20c).
      3. `{:discard_hand, :controller}`: after the land-entry batch completes (even if 0 lands were in hand, since the player chose `"may: true"`), discards all remaining cards in `{:hand, pid}` (CR 701.9a).
- **CR rules:** CR 614.12a, CR 701.9a, CR 701.20a, CR 701.20c.

---

### 31.14 Exiling from the Hand as Plotted, and Legendary-Enters Triggers (*Kellan Joins Up*, CR 107.3b, 202.3e, 400.7, 603.6a, 702.170a–d)

- **State, Actions, Events, Replacements & Prevention:**
  - Add VM op `{:choose_exile_from_hand_and_plot, subject_expr(), Predicate.t(), %{up_to: pos_integer()}}` to `Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Templates.Loader`, `Preme.Effects.VM`, and `Preme.Projection.Descriptions`.
  - Reuses `EventPipeline`'s existing plotted-card support (`MoveZone{to: :exile, meta: %{face_down?: false, plotted_turn: state.turn_number}}` recording `plotted_turn` and emitting `%Events.BecamePlotted{}` so *Aloe Alchemist* triggers!), `Stack`'s `using: :plot` permission, and `Triggers`'s `:enters_battlefield` matcher.
- **Templates & Slots (2 — `hand-cast-and-foretell-1` and `sacrifice-and-investigate-1` + 1 new slot):**
  1. `may_exile_nonland_mv_lte_from_hand_plot` (`clauses.yaml`, `hand-cast-and-foretell-1`): `[optional nonland exile by mana value {n:pos_number}]` -> `{:choose_exile_from_hand_and_plot, :controller, {:and, [:card, {:not, {:type, :land}}, {:mana_value_cmp, :lte, "$n"}]}, %{up_to: 1}}` (*Kellan Joins Up* L1).
     - **No spurious `:may` prompt (Planner Trap):** Keeps `"You may "` inside the pattern itself so `Matcher` does NOT wrap it in `{:may, ...}`; declining is answered directly via `choose: []` on `:choose_objects` (`min: 0, max: 1`).
  2. `trigger_legendary_permanent_you_control_enters` (`prefixes.yaml`, `sacrifice-and-investigate-1`): `"Whenever {filter:legendary_trigger_filter} enters, "` -> `%{kind: :triggered, event: :enters_battlefield, filter: {:predicate, "$filter"}}` (*Kellan Joins Up* L2).
  - `:legendary_trigger_filter`: `"(a | another) legendary (creature | permanent | <CreatureType>) you control"` -> `{:and, [[optional :other], :permanent, {:supertype, :legendary}, [optional type/subtype], {:controller, :you}]}`.
- **Where it plugs in:**
  - `Preme.Effects.VM`:
    - Collects all cards in `{:hand, pid}` matching `filter` via `Characteristics.get/2` (CR 202.3e: `{X}` in a card's mana cost in hand is `0`, so *Blaze* `{X}{R}` has MV `1 <= 3`).
    - If `candidates == []`: no-op without prompting.
    - Otherwise prompts `%Prompt{kind: :choose_objects, player_id: pid, options: %{candidates: candidates, min: 0, max: up_to, reason: :choose_exile_plot}}` (answered via `choices.<p>.choose: [card]` or `choose: []`).
    - On selection `[chosen_oid]`: executes `%Events.MoveZone{object_id: chosen_oid, to: :exile, reason: :effect, meta: %{face_down?: false, plotted_turn: state.turn_number}}` through `EventPipeline` — ensure `EventPipeline` emits `%Events.BecamePlotted{object_id: new_oid, player_id: pid}` whenever `to == :exile` and `meta[:plotted_turn] != nil` (both `reason: :plot` and `reason: :effect`, so *Aloe Alchemist* triggers when plotted by *Kellan Joins Up*!).
  - `Preme.Stack`: `using: :plot` already allows casting on a later turn (`state.turn_number > plotted_turn`) at sorcery speed without paying mana cost even for cards without printed Plot, forcing `X = 0` (CR 107.3b).
- **CR rules:** CR 107.3b, CR 202.3e, CR 400.7, CR 603.6a, CR 702.170a–d.

---

### 31.15 Granting Foretell in the Hand, and Foretell Triggers (*Dream Devourer*, CR 116.2h, 118.6a, 118.7a, 603.2, 613.1f, 702.143a–d)

- **State, Actions, Events, Replacements & Prevention:**
  - Add `%Events.CardForetold{player_id, object_id, entity_id}` to `Preme.Events` (and project it cleanly in `Preme.Projection.Events`, keeping hidden identity redacted from opponents under D13!).
  - Add `:foretold` trigger event to `Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Templates.Loader`, and `Preme.Triggers`.
  - Support `{:card_mana_cost_reduced, ManaCost.normalized()}` and `skip_if_has_foretell?: true` on Layer 6 `{:grant_ability, %{kind: :foretell, ...}}` in `Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Templates.Loader`, and `Preme.Layers`.
- **Templates (2 — `hand-cast-and-foretell-1`):**
  1. `static_hand_nonland_have_foretell_reduced` (`abilities.yaml`): `[grant foretell to eligible hand cards {cost:mana_cost}]` -> `%{kind: :static, filter: {:and, [{:in_zone, :your_hand}, :card, {:not, {:type, :land}}]}, modifications: [{:layer6, {:grant_ability, %{kind: :foretell, cost: {:card_mana_cost_reduced, "$cost"}, skip_if_has_foretell?: true}}}]}` (*Dream Devourer* L1).
  2. `trigger_you_foretell_card` (`prefixes.yaml`): `"Whenever you foretell a card, "` -> `%{kind: :triggered, event: :foretold, filter: :controller}` (*Dream Devourer* L2).
- **Where it plugs in:**
  - **`Preme.Layers` (Layer 6 hand-zone grant):**
    - Ensure `Layers.collect_active_object_ids/1` includes `{:hand, ctrl}` cards when an active static grants an ability to `{:in_zone, :your_hand}` (already done for `static_hand_cards_have_cycling`).
    - When applying `{:layer6, {:grant_ability, %{kind: :foretell, cost: {:card_mana_cost_reduced, red_cost}, skip_if_has_foretell?: true} = ab}}`:
      1. If `Enum.any?(acc.abilities, &(&1.kind == :foretell))`, return `acc` unchanged (do not overwrite or duplicate an existing foretell cost!).
      2. Otherwise keep `cost: {:card_mana_cost_reduced, red_cost}` on the granted `:foretell` ability and store it in `GameObject.Meta.foretold_cost` when foretold. When casting from exile via `using: :foretell`, `Stack.foretell_cast_plans/5` resolves the chosen face's `chars.mana_cost` (rejecting land faces / `nil` mana cost per CR 118.6a & Dream Devourer ruling) and applies `CostModifiers.subtract_mana/3` after `ManaCost.substitute_x/2` and before external cost increases/reductions (CR 107.3a, CR 601.2f, CR 702.143a). For printed foretell costs on face 1 of an MDFC or Adventurer, `face != 1` is rejected unless that face itself has foretell (CR 712.8c, CR 716.3a).
      3. Stamp the resolved `:foretell` ability onto `acc.abilities` and add `:foretell` to `acc.keywords`.
  - **`Preme.SpecialActions.do_foretell/4` & `Preme.EventPipeline`:**
    - `SpecialActions` already snapshots `ab.cost` into `meta.foretold_cost` on the exiled card's `MoveZone` (`reason: :foretell`), so the foretold card remains castable on a later turn even if *Dream Devourer* leaves the battlefield (CR 702.143a, 702.143d), and `Stack` rejects casting `using: :foretell` when `foretold_cost == :unpayable` (CR 118.6a).
    - Emit `%Events.CardForetold{player_id: controller_id, object_id: new_oid, entity_id: old_obj.entity_id}` inside `EventPipeline` Stage 2 `MoveZone` execution when `to_zone == :exile and ev.reason == :foretell` (mirroring `BecamePlotted` — so `new_oid` is already minted, a replaced move never falsely triggers, Stage 3 collects *Dream Devourer* triggers in the same batch, and effect-foretelling or casting from exile never emits it per CR 702.143c).
  - **`Preme.Triggers`:** Recognize `%Events.CardForetold{player_id: pid}` in `post_triggerable_event?/1`, extracting `[{:player, pid}]` for `event: :foretold` (`filter: :controller`).
- **CR rules:** CR 116.2h, CR 118.6a, CR 118.7a, CR 603.2, CR 613.1f, CR 702.143a–d.

---

### 31.16 Casting from the Hand Without Paying the Mana Cost During Resolution (*Electrodominance*, CR 107.3b, 118.9a, 118.9d, 601.3e, 608.2g, 709.3a, 716.3)

- **State, Actions, Events, Replacements & Prevention:**
  - Extends existing VM op `{:cast_from_objects, player_subj, obj_subj, opts}` (`Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Templates.Loader`, `Preme.Effects.VM`) with optional opts keys: `from_zone: :exile | :hand` (default `:exile`), `max_casts: pos_integer() | :any` (default `:any`), `spell_filter: Predicate.t() | :any` (default `:any`), and `max_mana_value: nil | non_neg_integer() | :x` (default `nil`).
- **Templates & Slots (3 — `hand-cast-and-foretell-1` + 1 new slot):**
  - `:hand_cast_spell_filter`: `"a spell"` (`:any`), `"an instant or sorcery spell"` (`{:or, [{:type, :instant}, {:type, :sorcery}]}`), `"a noncreature spell"` (`{:not, {:type, :creature}}`).
  - Clauses (`clauses.yaml`) — all three keep `"You may "` inside the pattern so `Matcher` does NOT emit a spurious `:may` prompt (declined via `casts: []`, Planner Trap #3):
    1. `cast_spell_mv_x_from_hand_free`: `[conditional casting from hand {what:hand_cast_spell_filter}]` -> `{:cast_from_objects, :controller, {:objects_in, :your_hand, :card}, %{without_paying?: true, from_zone: :hand, max_casts: 1, spell_filter: "$what", max_mana_value: :x}}` (*Electrodominance* L1, second sentence).
    2. `cast_spell_mv_lte_from_hand_free`: `"You may cast {what:hand_cast_spell_filter} with mana value {n:pos_number} or less from your hand without paying its mana cost."` -> same op with `max_mana_value: "$n"` (*Sram's Expertise* L2).
    3. `cast_spell_from_hand_free`: `"You may cast {what:hand_cast_spell_filter} from your hand without paying its mana cost."` -> same op with `max_mana_value: nil` (*Maelstrom Archangel* L2).
- **Where it plugs in:**
  - `Preme.Effects.VM` (`prompt_cast_from_exile/6`, `handle_choose_cast_from_exile/4`) & `Preme.Stack`:
    1. **Zone & cast limit:** Accept objects in `{:hand, pid}` when `opts.from_zone == :hand` (default `:exile` for all existing callers). Stop prompting and resume resolution as soon as `casts_done >= max_casts` (1) or the player answers `:done` (`casts: []`).
    2. **Per-face spell filter & mana-value check (CR 601.3e, CR 709.3a, CR 716.3):** Resolve `max_mv = if opts.max_mana_value == :x, do: Map.get(ctx, :x_value, 0) || 0, else: opts.max_mana_value`. A hand card is eligible iff at least one castable nonland face (`1` or `2` for split/adventure/MDFC; never a land face) satisfies `spell_filter` AND `(is_nil(max_mv) or face_mv <= max_mv)`. For example, *Assault // Battery* (combined MV 5 in hand, Assault MV 1, Battery MV 4) IS a candidate when `X = 2`, and on `{:cast, oid, %{face: face_idx}}` the handler validates the chosen face against `spell_filter` and `max_mv` — accepting `face: 1` (Assault, MV 1) and rejecting `face: 2` (Battery, MV 4) and `face: [1, 2]` (fuse).
    3. **Casting rules:** Enforces `Stack.split_second_on_stack?` (CR 702.61a), ignores sorcery timing restrictions (CR 608.2g), uses `without_paying?: true` (`X = 0` for `{X}` in the cast spell's mana cost per CR 107.3b; forbids combining with another alternative cost per CR 118.9a; still requires mandatory additional costs, kicker optional payments, and cost increases per CR 118.9d).
    4. **Hidden information (D13):** When `from_zone == :hand`, `:choose_cast_from_exile` prompt options must keep hand candidates visible ONLY to `pid` in `Projection.for_player/2` (never leaking hand card IDs or names to opponents!).
- **CR rules:** CR 107.3b, CR 118.9a, CR 118.9d, CR 601.3e, CR 608.2g, CR 709.3a, CR 716.3.

---

### 31.17 Counters Put by a Player, Doubled or Halved (*Vorinclex, Monstrous Raider*, CR 118.11, 120.3b/d/g, 120.4c, 122.6, 122.6a, 306.5b, 606.4, 614.1a/c/e, 614.5, 614.6, 614.16, 616.1, 616.1e–f, 704.5f, 704.5i)

- **State, Actions, Events, Replacements & Prevention:**
  - Add replacement pattern `{:put_counters_by, actor :: :you | :opponent, recipient :: :permanent_or_player | Predicate.t(), counter_kind :: :any | String.t()}` and replacement modification `:halve_floor` (alongside existing `{:multiply_amount, 2}`) to `Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Templates.Loader`, and `Preme.Replacements`.
- **Templates (3 — `counters-and-prevention-1`):**
  1. `replace_counters_by_you_twice` (`abilities.yaml`): `"<double counters placed by you>"` -> `%{kind: :replacement, pattern: {:put_counters_by, :you, :permanent_or_player, :any}, modification: {:multiply_amount, 2}}` (*Vorinclex, Monstrous Raider* L2).
  2. `replace_counters_by_opponent_half` (`abilities.yaml`): `"<halve counters placed by opponents>"` -> `%{kind: :replacement, pattern: {:put_counters_by, :opponent, :permanent_or_player, :any}, modification: :halve_floor}` (*Vorinclex, Monstrous Raider* L3).
  3. `replace_kind_counters_by_you_on_artifact_twice` (`abilities.yaml`): `"If you would put one or more {k:counter_kind} counters on an artifact you control, put twice that many {=k} counters on that artifact instead."` -> `%{kind: :replacement, pattern: {:put_counters_by, :you, {:and, [:permanent, {:type, :artifact}, {:controller, :you}]}, "$k"}, modification: {:multiply_amount, 2}}` (*Lt. Cmdr. Geordi La Forge* L1).
- **Where it plugs in (5 required engine updates):**
  1. **Classify all positive `AddCounter` events (`Preme.Replacements.classify/3`):**
     - Classify EVERY `%Events.AddCounter{amount: amt}` with `amt > 0` as `:counters` regardless of `from_effect?`.
     - Move the `ev.from_effect? == true` guard into *Doubling Season*'s existing `{:put_counters, pred}` matcher (`matches?/5`), so *Doubling Season* keeps ignoring costs and combat wither/infect (CR 614.16, PIE #20) while `{:put_counters_by, ...}` (*Vorinclex*, *Geordi La Forge*) applies to **every** way a player puts counters: effects, loyalty `+N` activation costs (CR 606.4), entering with counters (planeswalker starting loyalty CR 306.5b, bloodthirst, enters-with), turning face up (megamorph), and damage results (toxic, infect, wither — CR 120.3b/d/g, 120.4c, 122.6).
     - **Cost halved to 0 (CR 118.11, CR 606.4):** When a loyalty `+N` activation cost's `AddCounter` is replaced to `0` (`:prevented`), the cost is still considered paid and the ability stays on the stack and resolves normally.
  2. **Audit every counter emitter for `by_player_id` (CR 122.6, CR 122.6a):**
     - Audit all emitters of `%Events.AddCounter{}`, `%Events.AddPlayerCounter{}`, `%Events.MoveZone{enters_with_counters}` / `%Events.CreateToken{enters_with_counters}`, and `%Events.TurnedFaceUp{counters}` across `Stack`, `Effects.VM`, `EventPipeline`, `SpecialActions`, and `Replacements` so `by_player_id` is never `nil`.
     - On `:enter` (`MoveZone` / `CreateToken`), when no explicit placing player is recorded, default the placing player to the entering permanent's controller (`ctrl = ev.controller_id || obj.owner_id`, CR 122.6a — e.g. Bob's *Valkyrie's Call* returning Alice's Bear Cub under Alice's control with a `+1/+1` counter is put by **Alice**, so Alice's Vorinclex doubles it!).
     - On `:turn_face_up` (`TurnedFaceUp`), the placing player is `ev.player_id` (the player turning the permanent face up).
  3. **Match & modify `{:put_counters_by, actor, recipient, kind}` across all 4 event kinds (`Preme.Replacements`):**
     - Check actor: `:you -> placer == cand.controller_id`, `:opponent -> placer != cand.controller_id`.
     - Check recipient: `:permanent_or_player` matches both `:battlefield` permanents (and entering/turning-face-up permanents) AND players (`:player_counters`); a `Predicate.t()` (e.g., artifact you control on *Geordi La Forge*) matches only permanents (using `sctx.chars` / `prospective` characteristics, never `:player_counters`).
     - Check counter kind: `:any` matches any counter kind (with positive amount in the event); a string `k` matches only `ev.kind == k` (or `Map.get(counters_map, k, 0) > 0` on `:enter` / `:turn_face_up`).
     - In `Replacements.modify/4` for BOTH `{:multiply_amount, n}` AND `:halve_floor`:
       - Add `:player_counters` clauses for both `{:multiply_amount, n}` (`amt * n`) and `:halve_floor` (`div(amt, 2)`, returning `:prevented` when `0`) so *Vorinclex* doubles and halves poison/energy/experience counters on players.
       - On `:enter` (`MoveZone{enters_with_counters}` / `CreateToken{enters_with_counters}`) and `:turn_face_up` (`TurnedFaceUp{counters}`), inspect `cand.pattern`'s `counter_kind` (`:any` vs specific string `k`) so *Lt. Cmdr. Geordi La Forge* (`"charge"`) modifies ONLY matching counter kinds rather than every kind in the map.
       - For `:halve_floor` on `AddCounter` / `AddPlayerCounter`: `new_amt = div(amt, 2)`; if `new_amt == 0`, return `:prevented` (so 0 counters are placed, counter-put triggers do not fire per CR 614.6, and subsequent replacements in `replacement_order` are skipped per CR 616.1f!).
       - For `:halve_floor` on `:enter` / `:turn_face_up`: update each matching kind `k` to `div(v, 2)` and **delete** keys whose new count is `0` (so a planeswalker entering with 1 loyalty halved to 0 has `%{}` loyalty counters and immediately dies to SBA 704.5i, a 0/0 *Wildwood Scourge* with X=1 halved to 0 dies to SBA 704.5f, and a megamorph creature halved to 0 emits no `AddCounter` event and triggers nothing!).
     - Affected player for CR 616.1 ordering: the affected permanent's controller (for permanent counters, `:enter`, `:turn_face_up`) or `ev.player_id` (for `:player_counters`), regardless of who puts the counters.
     - Update `Replacements.has_global_etb_or_counter_replacement?/1` to also detect `match?({:put_counters_by, _, _, _}, c.pattern)`.
  4. **Pauseable sub-event replacement pass for combat/noncombat damage counters (`Preme.EventPipeline` — Planner Trap #2):**
     - Currently `EventPipeline` routes `DealDamage`-generated toxic/infect `AddPlayerCounter` (and wither/infect `AddCounter`) through `execute_sub_event/3` -> `Replacements.replace_one/2`, which raises `ArgumentError` if two non-interchangeable replacements compete (e.g., both Alice and Bob control Vorinclex when *Tyrranax Atrocity* deals combat damage!).
     - Fix at the root: inside `EventPipeline.apply_all_and_continue/4`, instead of calling `replace_one/2` inside `execute/3`, have `DealDamage` execution collect its generated counter sub-events (`%Events.AddPlayerCounter{}` for toxic/infect; `%Events.AddCounter{from_effect?: false}` for wither/infect) into a deferred sub-event list alongside the primary executed events. Before Stage 3, run **only** `Replacements.plan_batch` + Stage 2 execution for those deferred sub-events (pausing cleanly with `:choose_replacement` for the affected player / permanent controller under CR 616.1 when competing replacements apply), then merge `primary_executed ++ sub_executed` and run Stage 3 `Triggers.collect(pre_batch_state, all_executed, final_state)` **once** before invoking the outer continuation (avoiding duplicate trigger collection or split pre-batch LKI!). Preserve synchronous `EventPipeline.apply_all/2` for callers without non-interchangeable sub-event choices, and ensure combat damage and VM `:deal_damage` flow through `apply_all_and_continue/4`.
  5. **Independent per-kind application (CR 614.5):** Confirm multi-kind counter ops (such as *Zimone, Paradox Sculptor*) emit one `AddCounter` event per counter kind (or modify each kind independently on `:enter`/`:turn_face_up`) so `3 +1/+1` and `1 stun` halve independently to `1` and `0` rather than pooling.
- **CR rules:** CR 118.11, CR 120.3b, CR 120.3d, CR 120.3g, CR 120.4c, CR 122.1a/d/e/f, CR 122.6, CR 122.6a, CR 306.5b, CR 606.4, CR 614.1a/c/e, CR 614.5, CR 614.6, CR 614.16, CR 616.1, CR 616.1e–f, CR 704.5f, CR 704.5i.

---

### 31.18 Entering as a Copy (*Clone*, CR 107.3g, 107.3m, 115.10a, 205.1a–b, 205.3d, 208.3, 303.4f–g, 306.5b, 400.7, 603.6a, 603.10a, 613.2a, 614.1c, 614.12, 614.12a, 616.1c, 616.1f, 702.165c, 704.5f, 704.5j, 707.2–3, 707.5–8, 707.9a–b/d, 708.2a, 712.8b, 716.2b)

- **State, Actions, Events, Replacements & Prevention:**
  - **Zone-scoped Layer 1a `copy_base` (CR 400.7, CR 613.2a, CR 707.2–3 — Planner Trap #4):**
    - Add `copy_base: CardDefinition.t() | nil` (default `nil`) to `%Preme.GameObject.Meta{}` and `%Preme.LKI{}`, and carry optional `copy_base` inside `%Events.MoveZone{}.meta`.
    - **Never** overwrite `obj.base` on entry: `GameObject.reset_for_zone/3` preserves `base: old_obj.base` and sets `meta.copy_base = zone_opt(bf?, opts, :copy_base, nil)` (always resetting `copy_base: nil` when moving to graveyard, hand, exile, stack, or library per CR 400.7 so a dead/bounced *Clone* immediately reverts to printed *Clone*, while `LKI` captures `copy_base` for pre-departure look-back per CR 603.10a / CR 608.2h).
  - Add ETB replacement modification `{:enter_as_copy, Predicate.t(), map(), cond_expr() | nil}` to `Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Templates.Loader`, and `Preme.Replacements`.
- **Templates & Slots (3 — `copies-and-conditionals-1` + 1 new slot + `:copy_exceptions` extension):**
  - `:copy_permanent_filter` (non-targeting battlefield permanent filter, CR 115.10a / 707.5):
    - `"any creature on the battlefield"`, `"a creature you control"`, `"a creature an opponent controls"`, `"a creature you control with power {n:pos_number} or greater"`, `"an artifact or creature you control"`, `"any artifact or creature on the battlefield"`, `"any artifact on the battlefield"`, `"any enchantment on the battlefield"`, `"an enchantment you control"`, `"any artifact or enchantment on the battlefield"`, `"any land on the battlefield"`, `"any nonland permanent on the battlefield"`, `"any {st:creature_type} creature on the battlefield"`, `"any {st:permanent_subtype} on the battlefield"`.
  - Extend existing `:copy_exceptions` in `Preme.Templates.Slots` with pure CR 707.9a–b/d copiable-value exceptions (zero leakage onto existing `create_token_copy_except`):
    1. `"it's {tp:type_phrase} in addition to its other [creature ]types."` -> `%{add_types, add_subtypes}` (rejecting colors/P/T/supertypes);
    2. `"it's {tp:type_phrase} in addition to its other types and it has {kws:keyword_list}."` -> `%{add_types, add_subtypes, add_keywords}`;
    3. `"it's {tp:type_phrase} in addition to its other types and it has \"{ab:granted_ability}\""` -> `%{add_types, add_subtypes, add_abilities}`;
    4. `"it's an? (artifact|enchantment|land|creature) and it has \"{ab:granted_ability}\""` -> `%{replace_types: [ct], add_abilities}`;
    5. `"it has {kws:keyword_list}."` -> `%{add_keywords}`;
    6. `"it has \"{ab:granted_ability}\""` -> `%{add_abilities}`;
    7. `"it's {pt:pt_set}."` -> `%{set_pt: pt}`.
  - Abilities (`abilities.yaml`):
    1. `enter_as_copy`: `"You may have {SELF} enter as a copy of {what:copy_permanent_filter}."` -> `%{kind: :replacement, event: :enters_battlefield, applies_to: :self, replace_with: {:enter_as_copy, "$what", %{}, nil}}` (*Clone* L1).
    2. `enter_as_copy_except`: `"You may have {SELF} enter as a copy of {what:copy_permanent_filter}, except {exc:copy_exceptions}"` -> `%{kind: :replacement, event: :enters_battlefield, applies_to: :self, replace_with: {:enter_as_copy, "$what", "$exc", nil}}` (*Deceptive Frostkite* L2).
    3. `if_enter_as_copy`: `"{cond:sentence_if_condition}, you may have {SELF} enter as a copy of {what:copy_permanent_filter}."` -> `%{kind: :replacement, event: :enters_battlefield, applies_to: :self, replace_with: {:enter_as_copy, "$what", %{}, "$cond"}}` (*Protean Raider* L1; reuses `:sentence_if_condition` from §31.6 and `Normalizer`'s `"Raid — "` stripping).
- **Where it plugs in:**
  1. **Unified Layer 1a read path (`Preme.GameObject`, `Preme.Layers`, `Preme.Predicate`):**
     - Define one shared helper `GameObject.effective_copy_base/1` returning `obj.meta.copy_base || obj.base` when `obj.zone == :battlefield and not obj.face_down?` (and `obj.base` otherwise; for `%LKI{zone: :battlefield, face_down?: false}`, `lki.copy_base || lki.base`).
     - Route **every** Layer 1a / base read site through this helper: `Layers.copiable_values_for_object/1`, `Layers.initial_working_entry/1`, `Layers.fast_characteristics/1`, `Layers.fast_path?/1`, `Layers.any_off_board_filter_effect?/1`, and `Predicate.context_for_object/2` (so a *Clone* on a quiet board never evaluates via `fast_characteristics/1` as printed 0/0 *Clone*, a *Clone* copying a static-ability permanent like *Blazing Archon* / *Tarmogoyf* / *Dream Devourer* exits the fast path and includes off-board targets, and `Predicate` `:has_adventure` sees copied Adventure faces!).
     - Preserves CR 708.2a face-down precedence (a face-down morph/disguise permanent's copiable values are the nameless 2/2 — plus `ward {2}` for disguise — producing a **face-up** nameless 2/2 copy that cannot be turned face up!), CR 707.3 copy-of-a-copy (copying a Clone copies `copy_base` + exceptions while ignoring Layer 2–7 effects like *Witness Protection* or *Giant Growth*), CR 707.8 / CR 712.8b MDFC active face (copying only the face currently up), and CR 716.2b Adventure face on `copy_base`.
     - Note: in `EventPipeline` / `Replacements`, when `ev.meta[:copy_base]` is set, pass `copy_base: ev.meta[:copy_base]` into `GameObject.reset_for_zone/3` and into `Replacements.prospective_template/3`.
  2. **CR 616.1c replacement ordering, Aura attachment & planeswalker loyalty (`Preme.Replacements`, `Preme.Stack` — avoiding PIE finding #1 & Planner Trap #5):**
     - `:enter_as_copy` is **NOT** flagged as a CR 614.15 self-replacement (`616.1a`) and runs strictly **after** CR 614.17c `"can't enter"` prohibitions (avoiding PIE finding #1).
     - In `Replacements.applicable/4`, prioritize `:enter_as_copy` candidates at **CR 616.1c** — strictly **before** `{:rule, :aura_attach}` (CR 303.4f–g), planeswalker starting loyalty (CR 306.5b), and general/external ETB replacements (CR 616.1d/e: *Authority of the Consuls*, *Giada*, *Mysterious Pathlighter*).
     - **Stack-spell Aura copy attachment & CR 303.4g graveyard move (`Replacements`, `Stack`):**
       - Update `Replacements.needs_non_spell_aura_attach?/3` to fire whenever `ev.attached_to == nil and "Aura" in subtypes` (removing the `obj.zone == :stack` skip so a resolving spell like *Copy Enchantment* that became an Aura via `:enter_as_copy` runs `{:rule, :aura_attach}` under CR 303.4f!).
       - Update `Stack.after_permanent_spell_enters/3` so when `{:rule, :aura_attach}` returns `:prevented` (no legal host, CR 303.4g) and `stack_oid` is still live on `:stack`, it moves `stack_oid` from `:stack` to `{:graveyard, owner_id}` via `EventPipeline.apply_all_and_continue/4` (matching `finish_resolve_spell/3`) rather than leaving it stuck on `:stack`!
     - **Copied planeswalker starting loyalty (CR 306.5b):** Update `Replacements.entering_info/2` to read `loyalty` from `Layers.copiable_values(state, template)` (computed from the prospective copied `template` returned by `prospective(state, ev)`) rather than the pre-copy `oid` in `state`, so *Clever Impersonator* copying a planeswalker enters with the copied planeswalker's printed loyalty counters!
     - When applying `{:enter_as_copy, filter_pred, exc, cond_expr}`:
       - If `cond_expr != nil`, evaluate it via `IR.Eval` (using `ctrl` and `sctx.chars`); if false, leave `ev` unchanged without prompting (e.g., *Protean Raider* before attacking).
       - Collect live `:battlefield` permanents in pre-batch `state` matching `filter_pred` via `sctx.chars` (automatically excluding simultaneously entering permanents per CR 614.12a and bypassing hexproof/shroud/protection per CR 115.10a / CR 707.5!).
       - If `candidates == []`: leave `ev` unchanged without prompting (Clone enters as printed 0/0 Shapeshifter).
       - Otherwise prompt `%Prompt{kind: :choose_objects, player_id: ctrl, options: %{candidates: candidates, min: 0, max: 1, reason: :choose_copy}}` (answered via `choose: [label]` or `choose: []` to decline).
       - On selection `[chosen_oid]`:
         - Compute `raw_copy = Layers.copiable_values(state, chosen_oid)` (which returns the face-down 2/2 def for morph/disguise, `copy_base` for an existing copy, active face for MDFC, and preserves `faces` for Adventure permanents).
         - Compute `final_copy = apply_copy_exceptions(raw_copy, exc, state, ctx)`.
         - Update `ev` with `meta: Map.put(ev.meta || %{}, :copy_base, final_copy)`, clear `ev.x_value` to `nil` (so copying an `{X}` permanent like *Iceberg* or *Wildwood Scourge* treats X = 0 per CR 107.3g / CR 107.3m), and increment `sub.copy_generation` (keying self-ETB copy candidates by `{:self_copy, copy_generation, ab_id}` so copying an uncopied Clone kept alive by an Anthem allows the newly gained copy ability to apply once under CR 616.1f without violating CR 614.5!).
         - Return `{:event, updated_ev}` so the CR 616.1f loop re-runs `prospective/2` with `copy_base`: copied `"enters tapped"` (*Diregraf Ghoul*), `"enters with counters"` (*Heroes' Bane*), `"as this enters, choose ..."` (*Adaptive Automaton* fresh choice per CR 707.6), planeswalker starting loyalty (CR 306.5b), Aura non-spell attachment (CR 303.4f–g), and external ETB replacements (*Authority of the Consuls*, *Giada*, *Mysterious Pathlighter*) all apply cleanly!
  3. **Shared `apply_copy_exceptions/4` (`Preme.CopyEffects` or shared helper used by `Effects.VM` and `Replacements`):**
     - `add_types` (CR 707.9b, 205.1b): `new_types = Enum.uniq(base.types ++ add_types)` — retains existing types, subtypes, and subtype CDAs (e.g., *Copy Artifact* copying *Three Tree Mascot* keeps `:changeling` per CR 707.9d second sentence!).
     - `replace_types` (CR 707.9b, 707.9d, 205.1a, 205.3d, 208.3): replaces `types` with `replace_types` and prunes uncorrelated subtypes via `Preme.Subtypes.prune_uncorrelated(subtypes, replace_types)`, while retaining copiable `power`/`toughness`, P/T CDAs, and `:changeling` (CR 707.9d only strips CDAs defining a characteristic that the copy exception itself sets, so copying a crewed Vehicle preserves its P/T when crewed again; battlefield layer evaluation already suppresses P/T and Changeling subtypes on noncreature permanents per CR 208.3 / CR 205.3d).
     - `set_pt: {p, t}` (CR 707.9b, 707.9d, 208.3): sets copiable `power: p, toughness: t` and strips P/T-defining Layer 7a CDAs (`{:layer7a, {:set_pt_cda, _}}`, `{:layer7a, {:set_pt_cda_pair, _, _}}`, `{:layer7a, {:set_cda_power, _}}` per CR 707.9d, e.g., *Crusader of Odric*); battlefield evaluation still yields `power: nil, toughness: nil` on noncreature permanents per CR 208.3.
     - `add_subtypes`, `add_keywords`, `add_abilities`: existing logic preserved, stamping `copy_added?: true` for Backup CR 702.165c (*Deceptive Frostkite*).
- **CR rules:** CR 107.3g, CR 107.3m, CR 115.10a, CR 205.1a–b, CR 205.3d, CR 208.3, CR 303.4f–g, CR 306.5b, CR 400.7, CR 603.6a, CR 603.10a, CR 613.2a, CR 614.1c, CR 614.12, CR 614.12a, CR 616.1c, CR 616.1f, CR 702.165c, CR 704.5f, CR 704.5j, CR 707.2–3, CR 707.5–8, CR 707.9a–b/d, CR 708.2a, CR 712.8b, CR 716.2b.

---

### 31.19 Adapter Format Additions (`SCENARIOS.md` 2026-12-07) & Moving `add_two_mana_any_combo` to Main Line

1. **Moving `add_two_mana_any_combo` from `data/pass/wave-proposed.yaml` to `templates/clauses.yaml` (`mana-choices-1`):**
   - Pattern: `"<two mana with independent color choices>"` (*Manamorphose* L1, *Terrarion* L2).
   - **IR change justified by `mana-choices-1.yaml`:** The staged entry in `data/pass/wave-proposed.yaml` used `["seq", [["add_mana_choice", WUBRG, 1], ["add_mana_choice", WUBRG, 1]]]`, which would prompt for two separate single-mana choices and could not atomically refuse `illegal: { mana: [R] }` or `illegal: { mana: [R, G, U] }` or `illegal: { mana: [C, R] }` in `mana-choices-1.yaml`. On the main line, compile it to `{:add_mana_choice, [:W, :U, :B, :R, :G], 2, %{any_combination?: true}}` (zero previously compiling cards in `baselines/pool_coverage.tsv` are affected since it was staged; drop `add_two_mana_any_combo` from `data/pass/wave-proposed.yaml` so `mix preme.dry_run` stays clean).
   - **VM, `LegalActions`, and `PaymentPlanner` support for `any_combination?: true`:**
     - `Preme.IR.Validator`: allow `any_combination?: boolean()` in `add_mana_choice` opts.
     - `Preme.Effects.VM`: when `opts[:any_combination?] == true` and `amount > 1`, `dispatch_add_mana_choice` emits ONE `%Prompt{kind: :choose_mana, options: %{allowed: allowed, count: amount, any_combination?: true}}`. `handle_choose_mana/4` accepts ONLY a list of atoms `choices` with `length(choices) == amount` and `Enum.all?(choices, &(&1 in allowed))` (rejecting non-lists, wrong lengths, or disallowed symbols with `{:error, {:illegal_mana_choice, answer}}`), and executes all `amount` mana additions in one `EventPipeline.apply_all` batch (keeping CR 734.1 `:cancel` rollback intact for mana abilities like *Terrarion*). Single-choice prompts (`any_combination?: false`) keep their exact existing single-atom contract.
     - `Preme.LegalActions`: handle `%Prompt{kind: :choose_mana, options: %{allowed: [first | _], any_combination?: true, count: n}}` by responding with `List.duplicate(first, n)`.
     - `Preme.PaymentPlanner.Prober` & `Preme.PaymentPlanner`: when probing a `:choose_mana` prompt with `any_combination?: true, count: n`, branch over unordered multiset combinations of length `n` from `allowed` (for `WUBRG` and `n = 2`, 15 pairs), record `chosen_mana: combo`, answer `can_complete_second_probe?` with `List.duplicate(first, n)`, and in `PaymentPlanner.continue_planned_activation/4` default to `List.duplicate(List.first(allowed), count)` when `any_combination?: true`.
2. **Adapter format addition 1 — `mana` on `activate` as a list & `choices.<p>.mana` (`Preme.Oracle.Preflight`, `ChoicePool`, `StepExecutor`):**
   - `Preflight.check_optional_mana/1`: accept either a single string in `@supported_mana_choices` (`~w(W U B R G C)`) OR a non-empty list of strings all in `@supported_mana_choices`; refuse empty lists, non-strings, or unknown symbols rather than ignoring them.
   - `Preflight`: add `"mana"` to `@supported_choice_keys`, validating `choices.<p>.mana` and `choices.<p>.illegal.mana` with the exact same single-symbol-or-non-empty-list rule.
   - `StepExecutor`:
     - In `handle_activate_choose_mana/6`: translate `act.spec["mana"]` (string or list). When `prompt.options[:any_combination?] == true`, pass a list of atoms (converting a single string `"G"` -> `[:G]` so `mana: G` on a 2-mana prompt is cleanly rejected by the engine as wrong length!). When `any_combination?: false`, pass a single atom for a string or 1-element list (when `amount == 1`), and pass the raw list for multi-element lists so the engine rejects it.
     - In `answer_prompt` for `%Prompt{kind: :choose_mana}` (resolution-time mana choice, e.g., *Manamorphose*): test `illegal.mana` via `maybe_test_illegal_choice(ctx, pid, pool, "mana", translator)` and pop legal `"mana"` from `ChoicePool`, using the exact same translation rules; fail loudly on unanswered `:choose_mana` or unused `"mana"`.
     - In pay-time `activate_chosen_land_mana` (`step_executor.ex`): when `:choose_mana` has `any_combination?: true, count: n`, pass `count`-length combination lists rather than a single atom.
     - Update `enumerate_prompt_answers` for `:choose_mana` with `any_combination?: true` (for `illegal:` branching when `mana` is omitted).
3. **Adapter format addition 2 — `choices.<p>.choose: { each: [..] }` (`Preme.Oracle.Preflight`, `ChoicePool`, `StepExecutor`):**
   - `Preflight`: for legal `choices.<p>.choose`, accept either the existing flat list of label/`{ match }` entries OR `%{"each" => list}` where `list` is a non-empty list of valid flat choose-entry lists; strictly refuse empty `each: []`, extra map keys alongside `"each"`, malformed inner entries, and **reject `%{"each" => ...}` under `illegal.choose`** (per `SCENARIOS.md`, `illegal` holds at most one answer of each kind).
   - `ChoicePool`: add `pop_legal_choose/2` (mirroring `pop_legal_new_targets/2`):
     - When stored value is `%{"each" => [head | tail]}`, pop `head`, store `%{"each" => tail}`, and mark `{pid, "choose"}` used ONLY when `tail == []` (so any leftover entry fails the scenario as an unused answer, and any extra prompt after exhaustion returns `:exhausted`!).
     - When stored value is a plain list, behave identically to existing `pop_legal/3`.
   - `StepExecutor`: route `:choose_objects`, `:legend_rule`, and `"choose"`-keyed `:pay_cost_objects` through `ChoicePool.pop_legal_choose/2`, explicitly handling `:exhausted` as an immediate `{:fail, ...}` (never falling through to `on_none`'s auto-answer path!), enabling *Clone* copying its controller's own legendary creature (`choose: { each: [[alice_kellan], [clone_b]] }`) and other combined resolution + SBA `choose` pairs within a single step.

---

### 31.20 Batch V Conditional Flash Documentation Update (Item 6)

Batch V's CR 113.6e / CR 601.3d self-conditional flash behavior (`Characteristics.pure_self_flash_static?/1`, `Characteristics.source_zones/2`, `Characteristics.self_flash_granting_static?/1`, `Characteristics.self_conditional_flash_met?/5`, `Stack.timing_variants_for_plan/6`, and `SpecialActions.suspend_timing_ok?/7`) is now documented directly in §15.1 (line 568), §17.5 (line 778), and §30.14 (line 4797) above so cast-timing readers see all five instant-speed paths: `:instant` / keyword `:flash`, self-conditional flash statics (CR 601.3d), external `RuleEffects.conditional_flash` (CR 601.3b), `:conditional_flash_sacrifice`, and `:conditional_flash_cost` (CR 601.3c).

---

### 31.21 Template Library (46 Entries), `ScenarioGate`, `wave-proposed.yaml` Hygiene, Pending List, Projection, `LegalActions`, PIE Reference & Unit Test Plan

- **46 templates landed across 8 template families** (45 new from `plan.yaml` + `plan-add.yaml`, plus 1 staged `add_two_mana_any_combo` moved onto the main line):
  - `abilities-and-split-second-1` (8): `lose_all_abilities_duration`, `static_plural_lose_all_abilities`, `static_singular_pt_and_loses_all`, `keyword:split_second`, `sentence_duration_becomes_type_base_pt_in_addition`, `sentence_duration_becomes_type_base_pt`, `sentence_duration_loses_all_becomes_type_base_pt`, `sentence_duration_becomes_type_base_pt_loses_all_gains_keywords`.
  - `attack-restrictions-and-cda-1` (6): `static_plural_cant_attack_you`, `static_plural_cant_attack_you_or_pws`, `static_singular_cant_attack_you_or_pws`, `static_singular_pt_keywords_cant_attack_you_or_pws`, `cda_pt_plus_one_card_types_gy`, `cda_power_plus_card_types_gy`.
  - `copies-and-conditionals-1` (7): `enter_as_copy`, `enter_as_copy_except`, `if_enter_as_copy`, `if_cond_draw_card_singular`, `if_cond_gain_life`, `if_cond_scry`, `if_cond_surveil`.
  - `counters-and-prevention-1` (6): `subj_qual_has_adventure`, `enters_with_additional_counter`, `replace_counters_by_you_twice`, `replace_counters_by_opponent_half`, `replace_kind_counters_by_you_on_artifact_twice`, `prevent_n_damage_from_source`.
  - `hand-cast-and-foretell-1` (7): `static_hand_nonland_have_foretell_reduced`, `trigger_you_foretell_card`, `may_exile_nonland_mv_lte_from_hand_plot`, `cast_spell_mv_x_from_hand_free`, `cast_spell_mv_lte_from_hand_free`, `cast_spell_from_hand_free`, `reveal_hand_put_all_lands_discard_hand`.
  - `sacrifice-and-investigate-1` (6): `trigger_player_sacrifices`, `trigger_player_sacrifices_during`, `trigger_player_sacrifices_one_or_more`, `trigger_you_investigate_first_time`, `investigate_additional_time`, `trigger_legendary_permanent_you_control_enters`.
  - `stack-abilities-1` (5): `subj_head_activated_ability`, `subj_head_triggered_ability`, `subj_head_activated_or_triggered_ability`, `subj_qual_from_source`, `counter_stack_ability`.
  - `mana-choices-1` (1): `add_two_mana_any_combo` (moved from `data/pass/wave-proposed.yaml`).
- **`ScenarioGate`, `wave-proposed.yaml` & `baselines/pool_coverage.tsv`:**
  - `mix preme.templates` passes with zero new entries in `baselines/template_scenario_exceptions.txt`.
  - Remove `add_two_mana_any_combo` from `data/pass/wave-proposed.yaml` and run `mix preme.dry_run data/pass/wave-proposed.yaml --pool vintage` to verify zero ambiguity, zero lost abilities, and zero IR drift; if any new template collides with a staged entry, narrow the new template unless the staged entry is wrong or duplicated.
  - Regenerate `baselines/pool_coverage.tsv`: purely additive (~180+ newly compiling cards beside the 19 helpers), Foundations unchanged, all Tier 1 and Tier 2 fingerprints preserved.
- **`baselines/oracle_pending.tsv`:**
  - Remove every waiting row that now passes (~32 of 37 waiting rows, plus bonus unblocks in `core/copy-effects.yaml` and `core/backup.yaml`).
  - Keep rows still waiting on another non-compiling card (`Howling Galefang`, `Ethereal Valkyrie`, `Aven Interrupter`, `Wedding Security`), and add rows for any new-file scenarios blocked only on non-compiling cards outside this wave (e.g., `About Face`, `Consign to Memory`, `Mirage Mirror`, `Profit // Loss`, `Wear // Tear`, etc.).
- **Projection, Invariant Checks & `LegalActions`:**
  - `Preme.Projection.Events`: project `%Events.CardForetold{}` redacting face-up card identity from non-owners (D13).
  - `Preme.Projection.Descriptions`, `Preme.Projection.Details`, `Preme.Oracle.PlainDataCheck`: describe `:split_second`, `:cant_attack_player`, `:cant_attack_player_or_planeswalkers`, `{:prevent_amount, n}`, `{:put_counters_by, ...}`, `:halve_floor`, `{:enter_as_copy, ...}`, `{:count_card_types, ...}`, `{:set_pt_cda_pair, ...}`, `:activated_ability`, `:triggered_ability`, `{:source_matches, ...}`, `:reveal_hand`, `:choose_exile_from_hand_and_plot`, `any_combination?: true` on `:choose_mana`; hide hand candidates in `:choose_cast_from_exile` when `from_zone == :hand` from non-acting viewers (D13).
  - `Preme.LegalActions`: filter out casts and non-mana activations under `split_second_on_stack?`, handle `any_combination?: true` on `:choose_mana`, and verify `LegalActions` for *Manabond*, *Terrarion*, *Kellan Joins Up*, *Dream Devourer*, *Stifle*, and *Clone*.
- **PIE reference (D16):**
  - Reviewed `../pie/docs/ARCHITECTURE.md`, `../pie/docs/FLOW.md`, and `../pie-research/pie-findings/README.md`. Avoids PIE finding #1 (`Clone` is strictly CR 616.1c, never a CR 614.15 self-replacement, and never beats `"can't enter"` rules), #2 (Layer 6 `lose_all_abilities` after Layer 4/5; dynamic attack filters), #8 (structural CR 605.1a preserved for *Terrarion* and *Black Tom Cassidy*), #10 (LKI captures `copy_base` and source characteristics for `source_matches` and sacrifice look-back), #12/#17 (CR 601.2h re-validation and CR 734.1 rollback on multi-mana `:choose_mana` like *Terrarion*), and #20 (*Doubling Season* keeps `from_effect?: true` while *Vorinclex* matches all counter placement and pauses cleanly for CR 616.1 ordering on damage sub-events).
- **Fresh unit tests:**
  - Unit tests covering every new mechanic and edge case: Formidable activation condition with negative power & post-activation drop; Layer 6 `lose_all_abilities` after Changeling/Devoid and timestamp ordering; Relic's Roar / Dance of the Skywise type-phrase + Layer 6 ordering; `{:prevent_amount, n}` per-event independence, colorless source LKI, and `unpreventable?`; Tarmogoyf `"1+*"` loading, all-zone CDA, multi-type cards, Layer 7b override, and CR 608.2n pre-SBA graveyard move; `:sentence_if_condition` strict capitalization guard (zero collision with intervening-`if`) and CR 109.2 battlefield-only check; `:has_adventure` on token & nontoken copies and `enters_with_additional_counter`; `:split_second` blocking casts (including Etali/cascade/Electrodominance) and non-mana abilities while permitting mana abilities, special actions, and triggers; `cant_attack_player` vs `cant_attack_planeswalkers_of` with CR 508.1d must-attack requirements; `:activated_ability` / `:triggered_ability` / `{:source_matches, _}` live + LKI recheck, mixed spell/ability grammar disjointness, and ninjutsu reveal cleanup on Stifle; `TurnHistory.investigate_counts` & first-time investigate trigger (ignoring direct Clue creation); single & batched `:sacrificed` / `:sacrificed_batch` triggers (LKI, token vs subtype, exile replacement, legend rule non-sacrifice); *Manabond* reveal + simultaneous land entry (*Snarl*) + discard even with 0 lands; *Kellan Joins Up* hand-plot (`choose: []`, MV with `{X}=0`, `BecamePlotted`) & legendary-enters; *Dream Devourer* hand foretell grant (`skip_if_has_foretell?`, no-mana-cost `:unpayable`, generic-only reduction, surviving departure) & `CardForetold` trigger; *Electrodominance* hand free cast per-face MV (*Assault // Battery*) & `casts: []`; *Vorinclex* / *Geordi La Forge* across effects, loyalty costs (including halved-to-0 CR 118.11), ETB (CR 122.6a controller default), megamorph, toxic/infect/wither pauseable CR 616.1 ordering, and independent counter kinds; *Clone* `copy_base` zone reset (CR 400.7), CR 616.1c priority before Aura attachment/Giada/Authority/Pathlighter, face-down/copy-of-copy/MDFC/X=0, copy exceptions (CR 707.9d Changeling & P/T CDA stripping, CR 208.3 noncreature), and legend-rule `choose: { each: [...] }`; `add_two_mana_any_combo` atomic `:choose_mana` + `PaymentPlanner` + adapter `activate.mana` list & `choices.mana`.
