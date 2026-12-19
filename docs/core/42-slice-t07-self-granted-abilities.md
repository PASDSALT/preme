## 42. Slice t07: Abilities an Object Grants to Itself (`Preme.Layers`, CR 302.6, 603.6a–b, 604.2, 611.3a–c, 613.1f, 613.6, 613.7a, 613.8a, 702.165c, 722.2a–b, `SCENARIOS.md` 2026-12-10)

Implements the 2026-12-10 `SCENARIOS.md` rule for abilities that a static ability grants to a group
including its own source (e.g., Great Divide Guide's `"Each land and Ally you control has ..."`,
Frondland Felidar's `"Creatures you control with vigilance have ..."`, and Slivers' `"All Slivers
have ..."` / `"Sliver creatures you control have ..."`): every such self-granted ability —
activated, triggered, static or keyword — retains full grant provenance
(`from_object_id`, `from_entity_id`, `from_line`, `granted?: true`) pointing to its own source
object, staying told apart from the object's own printed abilities and from abilities granted by
other copies of the same permanent, while self-only effects (registered with `filter: :self`:
Station striations and Threshold statics, keyword counters, and floating effects whose subject is
their own source) keep omitting `from_*`. A granted replacement ability
is stamped like any other, but `Preme.Replacements` does not yet propagate `from_*` onto its
candidates (§42.3); that belongs to the `replacement_order` slice. Preserves D13 (no hidden-information
leak in `Projection.for_player/2`), D16 (pure core, opaque `%GameState{}` via
`Projection.omniscient/1`, `:safe`-serializable state), D17 (N-player), D18 (zero card names or
card-specific rules in `lib/`), zero template or card-IR changes (`mix preme.templates` and
`mix preme.coverage --pool vintage --diff` unchanged), and zero edits to `oracle/`.

### 42.1 Root Cause Analysis

`Preme.Layers.resolve_effect_targets/4` already evaluates every group-granting static ability's
filter inclusively — a permanent whose static ability says `"All Slivers have ..."`, `"Sliver
creatures you control have ..."`, `"Each land and Ally you control has ..."`, or `"Creatures you
control with vigilance have ..."` already matches its own `object_id` in Layer 6 and receives the
granted ability in `entry.abilities`.

The 12 failures across the seven held files in `data/pass/t07/held/` come from a single overly
broad check in `Preme.Layers`: three places unconditionally strip grant provenance (`from_object_id`,
`from_entity_id`, `from_line`, and in `apply_grant_provenance/5` also `granted?`) whenever
`eff.source_object_id == acc.object_id`:

1. **`Preme.Layers.grant_stamped_ability/4` (lines 1707–1731):** sets
   `self_grant? = from_oid == acc.object_id`, causing `apply_grant_provenance/5` to delete
   `:from_object_id`, `:from_entity_id`, `:from_line`, and `:granted?`, and causing
   `stamp_static_group_children/5` to stamp `from_object_id: nil, from_entity_id: nil`.
2. **`Preme.Layers.granted_trigger_provenance/4` (lines 1786–1792):** checks `from_oid != obj_id`
   and returns `{nil, []}` whenever `from_oid == obj_id`, stripping provenance from keyword or
   suspend triggers synthesized inside a `grant_ability` modification.
3. **`Preme.Layers.apply_single_mod({:layer6, {:grant_keyword, kw}}, ...)` (lines 1410–1452):**
   checks `eff.source_object_id != acc.object_id` and passes `from_oid = nil, from_opts = []`
   whenever `eff.source_object_id == acc.object_id`, stripping provenance from self-granted
   triggered/activated keywords (e.g., Sidewinder Sliver's flanking, First Sliver's Chosen's
   exalted) and never stamping provenance onto granted non-triggered `:keyword` entries.

That `from_oid == acc.object_id` guard was introduced in Batch S (`CORE.md` §29.9) so Station
striations (`CardLoader.build_station_striation_statics/5`, compiled as `kind: :static,
filter: :self, preserve_line?: true`) would present their unlocked abilities as the card's own
printed lines (`activate: { card: crusher, line: 4 }`, no `from:`), and it likewise served
self-conditional statics (`filter: :self`, e.g., Vigilant Sentry, Treacherous Werewolf, Boneshard
Slasher) and floating effects registered as reaching their own source alone (`kind: :floating`,
`filter: :self`, see "Where a floating effect's subject is recorded" in §42.3).
Because it checked only `from_oid == acc.object_id`, it also erased provenance on every
group-granting static ability that matched its own source:

- **Activated self-grants (Great Divide Guide, Frondland Felidar):** the self-granted activated
  ability landed in `obj.abilities` with `from_entity_id: nil`, so `StepExecutor.ability_matches_line?/3`
  could not find an activated ability matching `from: guide` / `from: felidar` and fell back to
  `{:missing_granted_ability, eid, line}`, which `Preme.Stack` refused with
  `{:unknown_ability, {:missing_granted_ability, eid, line}}`.
- **Triggered self-grants (Plague Sliver, Dormant Sliver, Capricious Sliver, Harmonic Sliver,
  Thorncaster Sliver):** the self-granted trigger fired, but `from_object_id`, `from_entity_id`,
  and `from_line` were all `nil`:
  - `stack` expectations `{ trigger: plague, from: plague, line: 1 }` / `{ trigger: dormant, from:
    dormant, line: 2 }` / `{ trigger: sliver, from: sliver, line: 1 }` saw
    `{:trigger, eid, line, nil, nil, nil}` instead of `{:trigger, eid, line, eid, line, nil}`;
  - `trigger_order` entry `{ trigger: thorn_a, from: thorn_a, line: 1 }` matched no pending
    trigger;
  - `trigger_targets` entry `{ trigger: harmonic, from: harmonic, line: 1, targets: [gear] }` went
    unused while Harmonic Sliver's target prompt went unanswered.
- **Static self-grants (e.g., Sedge Sliver line 1):** the granted static ability functioned in
  Layer 7c, but carried `from_object_id: nil, from_entity_id: nil, from_line: nil, granted?: nil`
  instead of recording its grantor and `granted?: true` (also leaving it exposed to CR 702.165c
  Backup eligibility if a future permanent combined Backup with a group-granting static).

### 42.2 Survey of Every Group-Granting Template & Subject Grammar

Every template in `templates/abilities.yaml`, `templates/clauses.yaml`, `templates/subjects.yaml`,
`templates/subject_parts.yaml`, and `lib/preme/templates/subject_grammar.ex` that grants an ability
or keyword to a group was surveyed for whether it excludes its own source:

1. **Quoted ability-granting static templates (`templates/abilities.yaml`):**
   - `static_plural_have_ability` (`"{target:static_plural} have \"{inner:granted_ability}\""`) ->
     `filter: "$target"`. Covers `"All Slivers have ..."`, `"Sliver creatures you control have ..."`,
     `"Creatures you control with vigilance have ..."`, `"Lands you control have ..."`. Includes
     the source whenever it matches `$target`.
   - `static_equipped_has_ability` (`"{target:static_singular} has \"{inner:granted_ability}\""`)
     -> `filter: "$target"`. Covers `"Each land and Ally you control has ..."` (Great Divide Guide),
     as well as attached-object (`"Equipped/Enchanted ..."`) and `{SELF}` forms. Includes the
     source whenever `$target` is a group (`"Each ..."`) it matches.
   - `static_singular_pt_and_ability`, `static_as_long_as_singular_pt_and_ability`,
     `static_singular_has_two_abilities`, `static_is_with_ability_loses_others` -> all use
     `filter: "$target"` with no implicit `:other`.
   - `static_as_long_as_enchanted_is_equipment_has_ability` -> `filter: {:and, [:attached, :permanent]}`
     (an Aura cannot enchant itself under CR 303.4d).
2. **Keyword-granting and protection-granting static templates (`templates/abilities.yaml`):**
   - `static_plural_have_keyword`, `static_plural_pt_keywords`,
     `static_during_your_turn_plural_keywords`, `static_as_long_as_plural_keywords`,
     `static_plural_have_keywords_and_must_attack`,
     `static_in_gy_control_basic_land_type_plural_keywords` -> `filter: "$target"`, no implicit
     `:other`. Covers `"<global Sliver defender grant>"`, `"All Sliver creatures have
     flanking."`, `"Sliver creatures you control have exalted."`, etc.
   - `static_singular_keywords` family (`static_singular_pt_keywords`,
     `static_as_long_as_keywords`, `static_during_your_turn_singular_keywords`, etc.) ->
     `filter: "$target"`, no implicit `:other`.
   - `static_plural_protection_chosen_color`, `static_singular_protection_*` -> `filter: "$target"`,
     no implicit `:other` (already includes self, e.g., Ward Sliver).
3. **Off-battlefield and stack-spell static grants (`templates/abilities.yaml`):**
   - `static_hand_cards_have_cycling`, `static_gy_cards_have_unearth`,
     `static_gy_cards_have_encore_mana_cost`, `static_hand_nonland_have_foretell_reduced`,
     `static_subtype_cards_off_bf_have_madness` (cards in hand/graveyard/off-battlefield while the
     source is on `:battlefield`);
   - `static_spells_have_cascade`, `static_hand_spells_have_cascade`,
     `static_spells_mv_gte_have_cascade`, `static_first_spell_has_cascade`,
     `static_first_spell_from_exile_has_cascade`, `static_spells_have_storm`,
     `static_spells_you_control_have_rebound`, `static_spells_have_convoke`,
     `static_spells_have_improvise` (spells on `:stack` while source is on `:battlefield`).
   - None of these can ever include their own `:battlefield` source in their target group.
4. **Subject grammar & subject parts (`lib/preme/templates/subject_grammar.ex`,
   `templates/subject_parts.yaml`, `templates/subjects.yaml`):**
   - `static_singular` (`allowed_modes: [:mass_each]`, plus `subjects.yaml` `{SELF}` -> `:self` and
     attached phrases) uses `subj_hdr_each` (`other: false`) unless Oracle text literally says
     `"each other"` (`subj_hdr_each_other`, `other: true`).
   - `static_plural` (`allowed_modes: [:bare_plural, :mass_all]`) uses `subj_hdr_bare_plural` /
     `subj_hdr_all` (`other: false`) unless Oracle text literally says `"other"` / `"all other"`
     (`subj_hdr_other_plural`, `subj_hdr_all_other`, `other: true`) or `subjects.yaml`'s explicit
     `subtype_a_and_other_subtype_b_you_control`.

**Survey conclusion:** zero templates leave out their own source unexpectedly. No template and no
card IR needs to change (`mix preme.templates` and `mix preme.coverage --pool vintage --diff` stay
unchanged).

### 42.3 Engine Design (`Preme.Layers`)

#### Single provenance predicate: `omit_grant_provenance?/2`

Replace all three `from_oid == acc.object_id` / `from_oid != obj_id` checks in `Preme.Layers` with
one helper deciding whether a Layer 6 grant omits `from_object_id` / `from_entity_id` / `from_line`
provenance:

```elixir
# CR 604.2 / CR 613.1f / SCENARIOS.md 2026-12-10:
# A group-granting static ability (`kind in [:static, :carryover]`, `filter` neither `nil`
# nor `:self`) that matches its own source grants that ability with full grant provenance
# (`from_object_id`, `from_entity_id`, `from_line`, `granted?: true`), keeping it distinct
# from the source's own printed abilities and from grants by other permanents.
#
# Provenance is omitted only when an effect has no source object or grants to its own source
# alone rather than to a group:
# - self-only static abilities (`filter: :self`, including Station striations in both
#   `:static` and Layer 4->6 `:carryover` form, Threshold / "As long as ..., this creature
#   has ..." statics, and Dash haste);
# - keyword counters (`kind: :kw_counter`);
# - floating effects registered with `filter: :self` (CR 611.2a: `Preme.Effects.VM`
#   records the subject of a continuous effect beside the set it locks).
defp omit_grant_provenance?(eff, target_oid) do
  cond do
    is_nil(eff.source_object_id) -> true
    eff.kind == :kw_counter -> true
    eff.source_object_id != target_oid -> false
    eff.kind in [:static, :carryover] -> eff.filter in [:self, nil]
    true -> eff.filter == :self
  end
end
```

#### Where a floating effect's subject is recorded (`Preme.Effects.VM`)

A floating effect must say, at registration, whether it reaches its own source alone or reaches
a group; the size of the set it locks (CR 611.2c) cannot say it, because a mass effect that
resolves while the source is its only match locks a set of one. So `build_continuous_reg_events/4`
now records the subject on `%ContinuousEffect{}` beside `affected_object_ids`:

- `subj == :self` (a self-targeting effect) registers `filter: :self`, and only when the subject
  resolves to a live object: with no object to affect the effect does only as much as it can
  (CR 609.3) and registers nothing, as every other subject already did;
- `subj == {:objects_in, :battlefield, pred}` (a mass effect) registers `filter: pred` on the
  characteristic-modifying part, as its rules-modifying part already did;
- every other subject (a slot, a target list) keeps `filter: nil`, so its grant is a grant.

The three direct `%ContinuousEffect{}` registrations that grant a keyword to the object they name
register `filter: :self` too, each being a grant to that object alone: the haste Unearth gives the
card it returns (CR 702.84a, `Preme.Effects.VM`), the haste Encore gives each token it makes
(CR 702.141a, `Preme.Effects.VM`), and the haste Suspend gives a creature spell cast from exile
(CR 702.62a, `Preme.Stack.maybe_register_suspend_haste/2`). For the last, the spell's object id
is replaced when the spell becomes a permanent, so both `Preme.EventPipeline.migrate_one_spell_ce/4`
and its CR 614.12 prospective-entry sibling `Preme.Layers.retarget_prospective_effect/4` now move
`source_object_id` along with `affected_object_ids` (CR 400.7a) when the two are the same object:
an effect that modifies the spell and is sourced by it is sourced by the permanent it becomes, and
the haste stays the permanent's own ability during prospective evaluation and on the battlefield
just as it was on the stack. Nothing else in `Preme.Effects.VM` reads `ContinuousEffect.filter`
for an effect with a locked set: `Layers.resolve_effect_targets/4` prefers the locked set, and
`Layers.floating_has_off_board_filter?/1` only looks at `filter` when the set is `nil`.

`filter` is therefore the discriminator, and a group grant never loses provenance however small
its locked set is: a mass effect whose only match is its own source, and a slot grant that
happens to name the source (a "{2}{R}: Until end of turn, target creature gets ... and gains ..."
aimed at its own source), both keep `from_object_id` / `from_entity_id` / `from_line`. Only an
effect registered as reaching the source alone omits them, which is what PREME has done for
`filter: :self` statics since Batch S (`CORE.md` §29.9) and what a Station striation or a
Threshold ability needs so that its unlocked abilities stay the permanent's own printed lines.

`granted?: true` is stamped on every ability an effect grants, whatever happens to
`from_*`: CR 702.165c ("Only abilities printed on the object with backup are granted by its
backup ability. Any abilities gained by a permanent, whether due to a copy effect, an effect
that grants an ability to a permanent, or an effect that creates a token with certain
abilities, are not granted by a backup ability.") and CR 722.2a–b (Station striations are
static abilities that grant abilities) both make a `filter: :self` grant a grant too.
`omit_provenance? == true` therefore deletes only the three `from_*` keys.

Decision matrix across every Layer 6 effect shape:

| Effect source | `eff.kind` | `eff.filter` / locked set | `src == target` | `omit_grant_provenance?` | Result |
| --- | --- | --- | --- | --- | --- |
| Group-granting static (Great Divide Guide, Frondland Felidar, Slivers) on itself | `:static` or `:carryover` | group predicate (`!= :self`, `!= nil`) | `true` | `false` | Keeps `from_object_id`, `from_entity_id`, `from_line`; `granted?: true` |
| Group-granting static on another permanent | `:static` or `:carryover` | group predicate | `false` | `false` | Keeps `from_object_id`, `from_entity_id`, `from_line`; `granted?: true` |
| Equipment / Aura static on attached permanent | `:static` or `:carryover` | `{:and, [:attached, ...]}` | `false` | `false` | Keeps `from_object_id`, `from_entity_id`, `from_line`; `granted?: true` |
| Station striation (CR 722.2a–b: Debris Field Crusher, Kavaron) | `:static` or `:carryover` | `:self` | `true` | `true` | Omits `from_*`; `granted?: true`; preserves printed striation `line` |
| Self-conditional static (Vigilant Sentry, Treacherous Werewolf, Boneshard Slasher) | `:static` or `:carryover` | `:self` | `true` | `true` | Omits `from_*`; `granted?: true`; preserves own `line` |
| Dash haste static | `:static` | `:self` | `true` | `true` | Omits `from_*` |
| Keyword counter | `:kw_counter` | `nil` | `true` | `true` | Omits `from_*` |
| Floating effect registered `filter: :self` (a self-targeting effect; Unearth's, Encore's and Suspend's haste) | `:floating` | `:self` | `true` | `true` | Omits `from_*`; `granted?: true` |
| Mass floating grant (`{:objects_in, :battlefield, pred}`) whose locked set includes its source, however large | `:floating` | the group predicate | `true` | `false` | Keeps `from_object_id`, `from_entity_id`, `from_line`; `granted?: true` |
| Targeted floating grant that names its own source (a slot whose target is the source) | `:floating` | `nil` | `true` | `false` | Keeps `from_object_id`, `from_entity_id`, `from_line`; `granted?: true` |
| Cross-object floating effect (Fake Your Own Death, Undying Malice, Backup) | `:floating` | `nil` | `false` | `false` | Keeps `from_object_id`, `from_entity_id`, `from_line`; `granted?: true` |

Note on `:carryover`: `build_carryover_effect/3` already preserves `filter: record.filter`,
`source_object_id`, `source_entity_id`, and `line`. Including `:carryover` alongside `:static`
ensures both that a Station final striation (which begins in Layer 4 to add `:creature` and enters
Layer 6 as `:carryover` with `filter: :self`) omits provenance, and that any group-granting static
with a Layer 4/5 component entering Layer 6 as `:carryover` preserves provenance on its own source.

#### Layer 6 call sites updated in `Preme.Layers`

1. **`grant_stamped_ability/4` and `stamp_static_group_children/6`:**
   - Replace `self_grant? = from_oid == acc.object_id` with
     `omit_provenance? = omit_grant_provenance?(eff, acc.object_id)`.
   - Pass `omit_provenance?` to `apply_grant_provenance/5`, `stamp_static_group_children/6`, and
     `granted_ability_keywords_and_triggers/6`.
   - Simplify `stamp_static_group_children/6` to take `omit_provenance?` and reuse
     `apply_grant_provenance/5` on each child static, so children get `from_object_id`,
     `from_entity_id`, and `from_line` when `omit_provenance? == false`, and cleanly omit all
     three keys (rather than leaving a stale `from_line` with `from_object_id: nil`) when
     `omit_provenance? == true`. `granted?: true` is stamped either way.

2. **`granted_ability_keywords_and_triggers/6` and `granted_trigger_provenance/4`:**
   - Thread `omit_provenance?` instead of `acc.object_id` into `granted_trigger_provenance/4`:
     - `granted_trigger_provenance(true, _from_oid, _from_eid, _line)` -> `{nil, []}`
     - `granted_trigger_provenance(false, from_oid, from_eid, line)` ->
       `{from_oid, [from_entity_id: from_eid, from_line: line]}`
   - Any `:keyword` or `:suspend` ability inside a group-granted `grant_ability` modification now
     keeps its self-grant provenance on synthesized triggers.

3. **`apply_single_mod({:layer6, {:grant_keyword, kw}}, mod_idx, acc, eff, _state)`:**
   - Compute `omit_provenance? = omit_grant_provenance?(eff, acc.object_id)` and use
     `granted_trigger_provenance(omit_provenance?, eff.source_object_id, Map.get(eff, :source_entity_id), line)`
     when calling `Characteristics.synthesize_single_keyword_trigger/5`. This gives self-granted
     triggered/activated keywords (e.g., Sidewinder Sliver's flanking, First Sliver's Chosen's
     exalted, `{:ward, _}`, `{:crew, _}`, `:prowess`, etc.) full `from_object_id`,
     `from_entity_id`, and `from_line` provenance.
   - When `extra_trigs == []` (non-triggered static keyword such as Dormant Sliver's `defender` or
     Lancer Sliver's `first strike`), run the same `apply_grant_provenance/5` over the
     `%{id: {:granted_keyword, eff.key, mod_idx}, kind: :keyword, keywords: [kw]}` map, so static
     keywords record their grantor uniformly for t09 and always carry `granted?: true`.

4. **`apply_single_mod({:layer6, :grant_madness_equal_mana_cost}, mod_idx, acc, eff, _state)`:**
   - Compute `line = Map.get(eff, :line, 1)` and `omit_provenance? = omit_grant_provenance?(eff, acc.object_id)`
     and pipe `madness_ab` through `apply_grant_provenance/5`, so `:grant_madness_equal_mana_cost`
     follows the same single Layer 6 provenance path (including defaulting `from_line` to `1` and
     omitting `from_*` on `source_object_id: nil` or `filter: :self` effects).

#### Downstream engine behaviour verified (no additional engine edits needed)

- **Ability identity & multiple copies:** `grant_stamped_ability/4` stamps
  `id: {:granted_ability, eff.key, mod_idx}` where `eff.key == {:static, src_oid, ab_id}`. On a
  single permanent, this is distinct from its printed `{:line, n}`. With two Great Divide Guides
  (`guide_a`, `guide_b`) or two Thorncaster Slivers (`thorn_a`, `thorn_b`), each permanent receives
  two distinct granted abilities with distinct `id`, `from_object_id`, and `from_entity_id`.
- **Self-granted ETB triggers (CR 603.6a, 603.6b, 611.3c):** Stage 2 moves the entering permanent
  onto `:battlefield` first; Stage 3 (`Triggers.collect/3`) then runs `Characteristics.all/1`
  (`Layers.evaluate/1`), so Harmonic Sliver and Dormant Sliver immediately receive their
  self-granted ETB triggers with `from_object_id: oid, from_entity_id: eid, from_line: line` and
  `Triggers.build_pending_trigger/4` copies all three fields onto `%PendingTrigger{}`,
  `:order_triggers`, `:choose_modes`, `:choose_targets`, and `stack_data`.
- **Self-granted static abilities (CR 604.2, 613.1f, 613.7a):** a self-granted `:static` or
  `:static_group` (e.g., Sedge Sliver’s conditional stat bonus, a granted Layer 6 static re-collected by `run_layer6_loop/4`, or a granted `:rule`
  static collected by `collect_static_rule_effects/2`) is stored with its own
  `{:granted_ability, eff.key, mod_idx}` ID, `granted_timestamp: eff.timestamp`, `from_*`, and
  `granted?: true`, so `collect_static_effects/4` registers it under a distinct key
  `{:static, oid, {:granted_ability, ...}}` without colliding with the outer granting static or
  looping.
- **Dynamic group membership (CR 604.2, 611.3a, 613.8a):** Layers re-evaluates static filters from
  base state on every read, and `DependencySolver.dependency_free_group?(:layer6, ...)` already
  forces CR 613.8 dependency simulation whenever any Layer 6 effect has a `{:keyword, _}` filter or a
  `{:grant_ability, _}` modification. When Frondland Felidar loses vigilance (e.g., via Eaten by
  Piranhas), or a Sliver loses subtype Sliver (e.g., via Imagecrafter), or Great Divide Guide loses
  Ally/land types, it no longer matches the filter and immediately loses the self-granted ability
  (including from a second Frondland Felidar with a later timestamp).
- **Summoning sickness (CR 302.6):** `Preme.Stack` checks summoning sickness on any `:tap` cost of a
  creature regardless of `from_object_id`, so a summoning-sick Great Divide Guide's self-granted
  `{T}` mana ability is refused while a non-creature Plains can activate it immediately.
- **Activated ability provenance & self-grantor costs (`Preme.Stack`):** `Stack` already propagates
  `from_object_id`, `from_entity_id`, and `from_line` onto `stack_data` and guards against
  double-tapping when `:tap` and `{:tap_object, :grantor}` share the same `from_object_id == src_oid`.
- **Backup (CR 702.165c):** stamping `granted?: true` on every granted ability, including a
  `filter: :self` grant, keeps `Triggers.backup_eligible_ability?/2`
  (`not Map.get(ab, :granted?, false)`) from copying a granted ability onto another creature.
  Before t07 the flag was deleted along with `from_*` on a self-grant, so a Station striation or
  a Threshold ability would have been passed on by Backup; `Preme.Projection.Details.ability_granted?/1`
  already treated every `{:granted_* , _, _}` id as granted, so this only brings the flag in line
  with what the projection and CR 702.165c already require.
- **Replacements (`Preme.Replacements`) — deferred, not done in t07.** `Layers` stamps
  `from_object_id` / `from_entity_id` / `from_line` onto a granted replacement ability map like
  any other granted ability, but `Preme.Replacements` does not copy those fields onto its
  replacement *candidates*: `build_ctx/1`, `self_zone_move_candidates/4` and
  `entering_ability_candidates/3` never read them, and `madness_zone_move_candidates/5` copies
  them only into the `{:redirect_madness, ...}` trigger payload. Propagating `from_*` onto
  replacement candidates, and a `from` on `replacement_order` entries for a self-granted
  replacement, is the `replacement_order` slice's work (the 2026-12-10 `replacement_order`
  addition); no held file in t07 exercises a granted replacement ability, so t07 leaves
  `Preme.Replacements` untouched and says so here rather than claiming it already reads them.

### 42.4 Projection & Hidden-Information Boundary (`Preme.Projection`, `Preme.Projection.Details`, `Preme.Oracle.PlainDataCheck`)

Zero changes are required and D13 / D16 remain intact:

- `Projection.Details.project_ability_for_viewer/6` builds a fixed 7-key viewer map
  (`[:id, :line, :kind, :text, :modes, :from_keyword?, :granted?]`), setting `line: nil` whenever
  `ability_granted?(ab)` is `true` (which `PlainDataCheck` enforces) and never exposing
  `:from_object_id`, `:from_entity_id`, or `:from_line`.
- `Projection.Details.project_keyword_entry/5` likewise emits only the 7 viewer keys for
  non-triggered `:keyword` abilities.
- `Projection.for_player/2` already strips `:from_object_id`, `:from_entity_id`, and `:from_line`
  from `:choose_targets`, `:choose_modes`, `:order_triggers` (explicit 7-key summary), and the
  fallback prompt clause; `PlainDataCheck` guards all three in `@forbidden_keys`.
- `Projection.omniscient/1` passes `abilities`, `stack_data`, and `pending_prompt` through
  unchanged so the oracle adapter reads provenance exclusively through the omniscient view (D16).

### 42.5 Oracle Adapter Verification & Boundary with Slice t09

Every adapter path was audited against `from` naming the object itself (`from_eid == eid`):

| Adapter surface | Module / Function | `from` naming self (`from_eid == eid`) | `from` naming wrong grantor | `from` omitted on self-granted ability |
| --- | --- | --- | --- | --- |
| `activate` | `StepExecutor.ability_matches_line?/3` | Matches `ab.from_entity_id == from_eid` & `from_line == line` | Fails (`{:missing_granted_ability, wrong_eid, line}`) | Fails (`is_nil(ab.from_entity_id)` is `false`; falls back to non-activated `{:line, n}`) |
| `expect: stack` (`ability`) | `Expectations.normalize_expected_stack_item/2` | Matches `{:ability, eid, :any_line, eid, line}` | Fails (`from_eid != exp_from_eid`) | Fails (`exp_from_eid` is `nil`, actual is `eid`) |
| `expect: stack` (`trigger` with `line`) | `Expectations.normalize_trigger_stack_item/6` | Matches `{:trigger, eid, :any_line, eid, line, ...}` | Fails (`from_eid != exp_from_eid`) | Fails (`exp_from_eid` is `nil`, actual is `eid`) |
| `trigger_targets` | `ChoicePool.trigger_origin_matches?/4`, `StepExecutor.tt_from_line_matches?/5` | Matches `from_eid == eid` & `from_line == line` | Fails (unmatched / unused) | Fails with or without `line` (`is_nil(from_eid)` is `false`) |
| `trigger_order` (map entry) | `StepExecutor.trigger_order_origin_predicate/3` | Matches `t.from_entity_id == eid` & `t.from_line == line` | Fails (did not match any pending trigger) | Fails with or without `line` (`is_nil(t.from_entity_id)` is `false`) |
| Stack-object target ref | `StepExecutor.stack_data_origin_matches?/3` | Matches `sd.from_entity_id == eid` & `sd.from_line == line` | Fails (not found on stack) | With `line`: fails (`is_nil(sd.from_entity_id)` is `false`) |
| Interchangeability | `StepExecutor.trigger_interchange_signature/1`, `normalize_ability_grantor/2` | `trigger_interchange_signature` ignores `from_*` (CR / `SCENARIOS.md`); `normalize_ability_grantor` already maps `oid => :self` | N/A | N/A |

**Intentional boundary with slice t09 (strict `from`):** two pre-2026-12-10 fallbacks in the
adapter are deliberately left untouched in t07:

1. Bare `{ trigger: lbl }` (with neither `from` nor `line`) in `Expectations.normalize_trigger_stack_item/6`
   normalizes `exp_from_eid` to `:any_from`, which pre-2026-12-10 scenarios in the pinned oracle
   `fe7e917` (such as `oracle/scenarios/cards/fake-your-own-death.yaml` and
   `oracle/scenarios/cards/undying-malice.yaml`) still rely on.
2. Bare string `lbl` in `StepExecutor.trigger_order_source_candidates/3` falls back to all pending
   triggers of `eid` when `own == []`.

Tightening those two bare forms uniformly for all granted triggers belongs to slice t09 (alongside
the oracle pin bump that updates pre-2026-12-10 granted-trigger entries); t07 does not introduce a
special-case divergence between self-grants and cross-object grants.

### 42.6 Held Files & Verification Plan

#### Held files (`data/pass/t07/held/*.yaml`, 7 files / 18 scenarios)

1. `great-divide-guide.yaml` (2 scenarios): self-granted mana ability as an Ally (`activate: { card:
   guide, from: guide, line: 1, mana: U }`, colorless refused, non-Ally refused) and summoning
   sickness on self-granted `{T}` (CR 302.6).
2. `frondland-felidar.yaml` (4 scenarios): granted ability resolving after Felidar leaves;
   self-grant while having vigilance and losing it under Eaten by Piranhas (including against a
   second Felidar); activating after attacking with vigilance; tapping an attacking creature without
   removing it from combat.
3. `harmonic-sliver.yaml` (3 scenarios): self-granted mandatory ETB trigger on entry with
   `trigger_targets` (`{ trigger: harmonic, from: harmonic, line: 1, targets: [...] }`, `illegal`
   non-artifact/enchantment and empty targets) and opponent's Sliver controlling its own granted
   trigger.
4. `dormant-sliver.yaml` (2 scenarios): self-granted defender + ETB draw trigger on entry
   (`stack: [{ trigger: dormant, from: dormant, line: 2 }]`) and opponent's Sliver drawing for
   opponent.
5. `capricious-sliver.yaml` (4 scenarios): self-granted combat-damage trigger
   (`stack: [{ trigger: sliver, from: sliver, line: 1 }]`) and exile play/cast timing & costs.
6. `thorncaster-sliver.yaml` (2 scenarios): two Thorncaster Slivers granting two distinct attack
   triggers per attacking Sliver, ordered and targeted by `from: thorn_a` vs `from: thorn_b`.
7. `plague-sliver.yaml` (1 scenario): upkeep damage triggers on Bob's Slivers (`from: plague`) and
   on Plague Sliver itself (`{ trigger: plague, from: plague, line: 1 }`).

#### Fresh unit tests (`test/preme/slice_t07_self_granted_abilities_test.exs`, 30 tests)

1. **Self-granted activated, triggered, static and keyword abilities keep provenance**
   (engine level, `Setup.build/2` + `Characteristics.get!/2`):
   - activated self-grant (Great Divide Guide's own `{T}: Add <any color>.`), with the
     printed `{:line, 1}` static beside it carrying no provenance and a non-Ally Bear Cub gaining
     nothing;
   - triggered self-grant (Harmonic Sliver's "When this permanent enters, ..."),
   - static self-grant (Sedge Sliver line 1 `+1/+1` as long as you control a Swamp), checked both
     on the grantor and on another Sliver granted by the same grantor;
   - keyword self-grant (Dormant Sliver line 1's defender), which records its grantor and keeps
     `granted?: true`;
   - triggered-keyword self-grant (Sidewinder Sliver's flanking, CR 702.25a), which synthesizes
     `{:granted_keyword_trigger, {:static, grantor, {:line, 1}}, 0}` on the grantor itself with
     `from_object_id`, `from_entity_id`, `from_line` and `granted?: true`;
   - negative controls: a Station striation (Debris Field Crusher at 8 charge counters) and a
     Threshold ability word (Vigilant Sentry with seven cards in a graveyard; CR 207.2c gives an
     ability word no rules entry of its own) keep omitting `from_*` and carry `granted?: true`
     (CR 702.165c).
2. **What `Preme.Effects.VM` registers** (through `VM.run/4`, so the subject recording is
   covered rather than assumed):
   - `target: :self` with a live source registers `filter: :self` and grants the source its own
     ability, with no `from_*`;
   - `target: :self` with no live object registers nothing at all (CR 609.3), leaving
     `state.continuous_effects` untouched;
   - `target: {:objects_in, :battlefield, pred}` whose only match is its own source registers the
     predicate beside a one-member locked set and keeps provenance on the source;
   - Greater Stone Spirit's `{2}{R}` aimed at itself (a real card ability, resolved through
     `Preme.Engine.handle_action/3`) registers a `filter: nil` effect on itself and the granted
     `{R}` ability keeps `from_object_id`, `from_entity_id`, `from_line: 2` and `granted?: true`.
3. **Suspend's haste** (CR 702.62a, CR 400.7a, CR 614.12): a Durkwood Baloth suspended for `{G}`
   and cast from exile by its last-time-counter trigger registers `filter: :self` on the stack with
   no `from_*` on the granted keyword; `Layers.prospective/2` on the stack spell omits `from_*` on
   its haste entry; and after the spell moves to the battlefield the effect's `source_object_id`
   and locked set follow the permanent while the keyword still records no grantor.
4. **Floating grants** (engine level, a `%ContinuousEffect{}` registered through
   `EventPipeline.apply_event/2`):
   - a group grant whose locked set holds two members keeps provenance on every member;
   - a mass grant registered `{:objects_in, :battlefield, pred}` whose only match is its own
     source still keeps provenance — the locked set's size says nothing about the subject
     (§42.3), so the recorded predicate does;
   - a grant registered `filter: :self` (an effect whose subject is its own source) omits it;
   - `:grant_madness_equal_mana_cost` routes through `omit_grant_provenance?/2` and
     `apply_grant_provenance/5` (omitting `from_*` on `filter: :self` while keeping `granted?: true`,
     and keeping full provenance with default `from_line: 1` on a cross-object grant).
5. **Source leaving the group and losing the ability:**
   - a Layer 4 type change that drops Great Divide Guide A's Ally subtype leaves it with no
     granted ability at all, while Great Divide Guide B keeps both grants (its own and A's, since
     B is still an Ally);
   - the same type change on Harmonic Sliver leaves it with no granted entry, while Plague Sliver
     keeps the trigger it grants itself.
6. **Two Great Divide Guides told apart by `from`:** each carries two distinct granted activated
   abilities with distinct `id` and `from_entity_id`; an adapter run activates `guide_a` through its
   own grant and `guide_b` through `guide_a`'s, then after untapping activates `guide_a` through
   `guide_b`'s grant and `guide_b` through its own, each activation tapping only the creature that
   pays.
7. **Summoning-sick creature's own granted `{T}` ability refused (CR 302.6):** a just-cast Great
   Divide Guide refuses `{ activate: { card: guide, from: guide, line: 1, mana: R } }` and stays
   untapped, then adds `{R}` from the very same self-granted ability on its next turn — so the
   refusal is the summoning-sickness cost and not a missing granted ability.
8. **`from` naming the wrong grantor failing:** `activate` with `from: cub` (a Bear Cub grants
   nothing) fails with `missing_granted_ability`; a `stack` expectation
   `{ trigger: plague, from: cub, line: 1 }` on Plague Sliver's own self-granted upkeep trigger
   fails with `"expected stack"`; a `trigger_targets` answer with `from: cub` fails with
   `"unused choices: alice.trigger_targets"`; a `trigger_order` entry with `from: cub` fails with
   `"did not match any pending trigger"`.
9. **`from` left out of a self-granted ability failing to match:** `activate: { card: guide,
   line: 1, mana: U }` fails with `"{:unknown_ability, {:line, 1}}"`; on Alice's upkeep
   `stack: [{ trigger: plague, line: 1 }]` fails with `"expected stack"` against the self-granted
   trigger; a `trigger_targets` answer with no `from` is left unused and fails with `"unused choices:
   alice.trigger_targets"`; and a `trigger_order` entry with no `from` fails with `"did not match
   any pending trigger"`.
10. **D13:** `Projection.for_player/2` shows the self-granted ability with `granted?: true` and
   `line: nil`, and no `from_object_id`, `from_entity_id` or `from_line` key.

#### Acceptance & quality gates

- `HEX_OFFLINE=1 mix preme.oracle data/pass/t07/held/*.yaml` -> all 18 scenarios across 7 files pass (0 failed).
- `HEX_OFFLINE=1 mix preme.oracle` -> 0 failed, 161 pending (unchanged baseline).
- `HEX_OFFLINE=1 mix test` -> all unit tests pass.
- `HEX_OFFLINE=1 mix preme.templates` and `HEX_OFFLINE=1 mix preme.coverage --pool vintage --diff` -> unchanged.
- `HEX_OFFLINE=1 mix format --check-formatted`, `HEX_OFFLINE=1 mix compile --warnings-as-errors`,
  `MIX_ENV=test HEX_OFFLINE=1 mix compile --warnings-as-errors`, `HEX_OFFLINE=1 mix credo --strict`,
  and `HEX_OFFLINE=1 mix dialyzer` -> all clean.

### 42.7 What Changed

Four engine modules and nothing else: `Preme.Layers`, `Preme.Effects.VM`, `Preme.Stack` and
`Preme.EventPipeline`. No template, clause, subject or card IR changed, so `mix preme.templates`
and `mix preme.coverage --pool vintage --diff` are unchanged; no adapter file changed, because the
adapter already matched `from` against `from_entity_id` / `from_line` on abilities, triggers and
stack objects.

In `Preme.Layers`:

- `omit_grant_provenance?/2` (new): the one rule for when a Layer 6 grant omits its provenance,
  replacing three ad-hoc `from_oid == acc.object_id` checks, and keyed on the effect's recorded
  `filter` rather than on the size of the set it locks (§42.3).
- `apply_grant_provenance/5`: `granted?: true` is stamped on every granted ability; the
  `omit_provenance? == true` branch deletes only the three `from_*` keys (CR 702.165c).
- `grant_stamped_ability/4`: computes `omit_provenance?` once and threads it to the stamping,
  the static-group children and the synthesized triggers.
- `stamp_static_group_children/6`: takes `omit_provenance?` and reuses
  `apply_grant_provenance/5` per child static.
- `granted_ability_keywords_and_triggers/6` and `granted_trigger_provenance/4`: take
  `omit_provenance?` instead of the object id, so a `:keyword` or `:suspend` grant synthesizes
  its triggers with the grantor named.
- `apply_single_mod({:layer6, {:grant_keyword, kw}}, ...)`: computes `omit_provenance?`, names
  the grantor on synthesized keyword triggers, and stamps the grantor onto a non-triggered
  `{:granted_keyword, ...}` entry through `apply_grant_provenance/5`.
- `apply_single_mod({:layer6, :grant_madness_equal_mana_cost}, ...)`: computes `line = Map.get(eff, :line, 1)`
  and `omit_provenance?` and routes `madness_ab` through `apply_grant_provenance/5` like every
  other Layer 6 grant.
- `retarget_prospective_effect/4` and `retarget_prospective_source/3`: mirror
  `EventPipeline.migrate_source_oid/3` during CR 614.12 prospective evaluation, migrating
  `source_object_id` alongside `affected_object_ids` when `ce.source_object_id == old_oid` so
  Suspend's haste stays free of `from_*` provenance on the prospective permanent too.

In `Preme.Effects.VM` (so that `Preme.Layers` can tell a self-only effect from a group grant):

- `build_continuous_reg_events/4`: `subj == :self` registers `filter: :self` and only when the
  subject resolves to a live object (CR 609.3: with no object to affect, nothing is registered,
  as for every other subject); `subj == {:objects_in, :battlefield, pred}` registers `filter: pred`
  on the characteristic-modifying part beside the set it locks; every other subject keeps
  `filter: nil`.
- The direct `%ContinuousEffect{}` keyword grants — Unearth's haste (CR 702.84a) and Encore's
  haste (CR 702.141a) — register `filter: :self`, being grants to the object they name alone.

In `Preme.Stack` and `Preme.EventPipeline`:

- `maybe_register_suspend_haste/2`: Suspend's haste (CR 702.62a) registers `filter: :self`, so it
  is the spell's own ability as Unearth's and Encore's are.
- `migrate_one_spell_ce/4` and the new `migrate_source_oid/3`: a continuous effect that modifies a
  permanent spell and is sourced by it moves its `source_object_id` to the permanent with its
  `affected_object_ids` (CR 400.7a), so the Suspend haste keeps omitting provenance after the
  spell resolves instead of naming the departed spell object.

Results: `data/pass/t07/held/*.yaml` 18 of 18 scenarios pass (12 failed before);
`mix preme.oracle` 0 failed and 161 pending, unchanged; `mix test` passes, including the 30 new
tests in `test/preme/slice_t07_self_granted_abilities_test.exs`.
