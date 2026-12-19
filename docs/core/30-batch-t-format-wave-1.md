## 30. Batch T: Format Wave 1

Batch T implements the **sixteen** building blocks and **53 binding templates** planned in `data/pass/fmt-1/plan.yaml` (with `data/pass/fmt-1/plan-report.md`, oracle pinned at `e42fc46`, ~601 newly compiling Vintage cards across 9 template families, 15 new core scenario files, extended `core/combat.yaml`, and 4 format-gap core files: `core/storm.yaml`, `core/explore.yaml`, `core/cascade.yaml`, `core/flashback.yaml`), the full 2026-12-05 format-round and post-planner adapter vocabulary (`oracle/docs/SCENARIOS.md`), and five targeted engine fixes (world rule CR 704.5k, CR 107.1b negative-X floor in `modify_pt_dynamic_where_x`, general `"it"` anaphora after a named triggering object, stale `docs/TEMPLATES.md` `-1/-1` notes, and *Bishop of Binding*'s pending row).

- **Version bumps:**
  - `templates/manifest.yaml`: bump `library_version` from `"0.21.0"` to `"0.22.0"`.
  - `Preme.GameState`: bump `@format_version` from `7` to `8` (validated in `GameState.from_binary/1`) because persisted structs gain new `:safe`-serializable fields:
    - `Preme.CardDefinition`: `faces: [face_def()]` (default `[]` for single-faced cards; 2-element list of plain face maps for `layout in ["adventure", "modal_dfc", "split"]`, each holding `name`, `mana_cost`, `mana_value`, `supertypes`, `types`, `subtypes`, `colors`, `power`, `toughness`, `loyalty`, `oracle_text`, `stripped_text`, `abilities`, `line_offset`, `raw_line_count`).
    - `Preme.GameObject`:
      - `active_face: 1 | 2` (default `1`; preserved `:stack -> :battlefield` for modal DFCs and on `play_land`, reset to `1` on all other zone changes per CR 400.7);
      - `on_adventure_for: Player.id() | nil` (default `nil`; preserved only in `:exile`, cleared on leaving `:exile` per CR 716.3d);
      - `convoked_by: [GameObject.object_id()]` (default `[]`; copied from `stack_data` to entering permanent, reset on leaving `:battlefield`, never copied onto token copies per CR 702.51c / CR 707.2);
      - `dashed?: boolean()` (default `false`; copied from `stack_data` to entering permanent, reset on leaving `:battlefield`, never copied onto token copies per CR 702.109a / CR 707.2);
      - `face_down_kind: :morph | :megamorph | :disguise | :foretold | :exile | nil` (default `nil`; accompanies existing `face_down?: boolean()`, preserved `:stack -> :battlefield` for face-down spells and only in `:exile` for foretold/exile, reset on other zone changes per CR 400.7);
      - `foretold_turn: non_neg_integer() | nil` and `foretold_cost: ManaCost.normalized() | nil` (default `nil`; preserved only in `:exile`, cleared on zone change per CR 702.143a);
      - `plotted_turn: non_neg_integer() | nil` (default `nil`; preserved only in `:exile`, cleared on zone change per CR 702.170a).
    - `Preme.ContinuousEffect`: extend `duration` with `{:until_control_changes, Player.id()}` (CR 702.62a suspend haste, actively removed when control changes rather than merely gated on current controller so regaining control never restores haste).
    - `Preme.Characteristics`: add `names: [String.t()] | nil` (default `nil`; populated as `[f1.name, f2.name]` for off-stack split cards per CR 709.4a, `[]` for nameless face-down objects per CR 708.2, and `nil` otherwise so single-name callers keep reading `chars.name`).
    - `Preme.Events.PlayLand`: add `active_face: 1` (default `1`), propagated into the lowered `%Events.MoveZone{}` by `Replacements.lower/3`.
    - `Preme.Events.MoveZone`: add `active_face: 1 | 2` (default `1`), `on_adventure_for: Player.id() | nil`, `convoked_by: [GameObject.object_id()]` (default `[]`), `dashed?: boolean()` (default `false`), `face_down_kind: atom() | nil`, `foretold_turn: non_neg_integer() | nil`, `foretold_cost: ManaCost.normalized() | nil`, `plotted_turn: non_neg_integer() | nil`.
    - `Preme.GameState`: add `madness_graveyard_links: %{optional(GameObject.object_id()) => GameObject.object_id()}` (default `%{}`; pruned alongside LKI at cleanup — maps a madness-discarded / madness-exiled object ID to the new graveyard `object_id` created when madness is declined, implementing CR 400.7k / CR 702.35c!).
  - All new fields use plain `:safe`-serializable terms (D18) with zero closures or runtime-minted atoms.
- **Scope guards & explicit non-goals (per `plan.yaml` `changes` and `plan-report.md`):**
  - **Omen cards** (CR 721; Scryfall stores them under `layout: "adventure"` with face-2 subtype `"Omen"`): explicitly rejected in BOTH `CardLoader` and `PoolCoverage` with `{:unsupported_layout, :omen}` so none compiles as an Adventure.
  - **Room cards** (CR 709.5; Scryfall stores them under `layout: "split"` with subtype `"Room"`): explicitly rejected in BOTH `CardLoader` and `PoolCoverage` with `{:unsupported_layout, :room}`.
  - **Fuse & Aftermath** (CR 702.102, 702.127): remain unmatched; `cast`/`casts` with `face: [1, 2]` is explicitly refused as illegal (scenarios checking that refusal under `illegal` pass; scenarios using Fuse cards such as *Profit // Loss* remain pending with `card Profit // Loss`).
  - **Other multi-face layouts** (`transform`, `flip`, `meld`, `saga`, `class`, `prototype`, `planar`, `case`, `mutate`, etc.): remain unsupported and must not compile.
- **Build order** (matching `plan.yaml`'s `order`):
  1. Adventurer cards (`layout:adventure`)
  2. Modal double-faced cards (`layout:modal_dfc`)
  3. Split cards (`layout:split`)
  4. One creature blocking several attackers (`combat_block_additional_creatures`)
  5. Cards put back on a library in any order (`look_top_rest_destinations`)
  6. Convoke (`kw:convoke`)
  7. Improvise (`kw:improvise`)
  8. Delve (`kw:delve`)
  9. Buyback (`kw:buyback`)
  10. Dash (`kw:dash`)
  11. Morph and Megamorph (`kw:morph`)
  12. Disguise (`kw:disguise`)
  13. Madness (`kw:madness`)
  14. Suspend (`kw:suspend`)
  15. Foretell (`kw:foretell`)
  16. Plot (`kw:plot`)

---

### 30.1 Block 1 — Adventurer Cards (`layout:adventure`, CR 716.1, 716.2a–c, 716.3a–d, 716.4, 716.5, 400.7, 702.85a, 707.10a/c)

- **State, Actions, Events & Replacements:**
  - **Shared multi-face card model (`Preme.CardDefinition`, `Preme.CardLoader`, `Preme.CardStore`):**
    - Add `faces: [face_def()]` on `%CardDefinition{}` (empty list for single-faced cards; 2 face maps in printed order `[face1, face2]` for `layout in ["adventure", "modal_dfc", "split"]`). Top-level `CardDefinition` fields (`name`, `oracle_id`, `layout`) keep Scryfall's canonical `"Face1 // Face2"` name for lookup, while `faces` holds each face's printed characteristics (`name`, `mana_cost`, `mana_value`, `supertypes`, `types`, `subtypes`, `colors`, `power`, `toughness`, `loyalty`, `oracle_text`, `stripped_text`, `abilities`, `line_offset`, `raw_line_count`) and top-level `oracle_text` joins both faces' non-empty lines in face order for line-range checks.
    - **Per-face `mana_value` and `colors` derivation (CR 202.2, CR 202.3d):** Because Scryfall stores `null` for `card_faces[*]["cmc"]` on every `split`/`adventure`/`modal_dfc` face and `null` for `card_faces[*]["colors"]` on every `split`/`adventure` face, `CardLoader` computes `face.mana_value = ManaCost.mana_value(face.mana_cost)` (never `face["cmc"]` or top-level `cmc`), and computes `face.colors` from `parse_colors(face["colors"])` when `is_list(face["colors"])`, otherwise the WUBRG-ordered union of `parse_colors(face["color_indicator"])` and `ManaCost.colors(face.mana_cost)`.
    - **Global 1-based line numbering across faces:** `CardLoader` compiles face 1 with `line_offset = 0`, counts face 1's raw non-empty Oracle lines (`n1 = length(String.split(face1_oracle_text, ~r/\r?\n/, trim: true))`), and compiles face 2 independently using face 2's own `name`, `types`, `supertypes`, `subtypes` for `{SELF}` normalization while shifting every compiled ability's `line` and `id` (`{:line, k}` -> `{:line, k + n1}`, nested station/group/mode IDs likewise) by `n1` so line numbers run globally across faces in face order (matching `data/derived/pool.json` and `SCENARIOS.md`, unlike `data/pass/fmt-1/abilities.jsonl` which numbers each face from 1).
    - **Omen guard (high-risk Scryfall collision):** In `CardLoader.parse_card/2` AND `PoolCoverage.analyze_card/4`, after parsing face 2's type line for `layout == "adventure"`, immediately reject with `{:unsupported_layout, :omen}` whenever `"Omen" in face2.subtypes` (CR 721).
    - **CardStore indexing & valid names:** Extend `CardStore.put/2` to index `defn.name` in `by_name` for `defn.layout in ["normal", "adventure", "modal_dfc", "split"]` (never tokens/emblems). `CardLoader.extract_valid_card_names/1` already registers each face's individual name from `"card_faces"` (never `"A // B"`, CR 716.5).
    - **Parity with `PoolCoverage` and `Oracle.FileChecks`:** Update `PoolCoverage.@supported_layouts` to `["normal", "token", "emblem", "adventure", "modal_dfc", "split"]` with the exact same Omen/Room guards, per-face dynamic-P/T / sacrifice / target-budget checks, and global line offsets; update `Oracle.FileChecks` so `verify_cited_lines_in_range/2`, `verify_card_uses_template/4`, `check_tier1_lines/2`, and `ir_fingerprint` compile face-by-face with the same `line_offset` and match `PoolCoverage`'s `Fingerprint.ir_hash(face_compiled_lists)`.
  - **Object state:** Add `active_face: 1 | 2` (default `1`) and `on_adventure_for: Player.id() | nil` (default `nil`) to `%Preme.GameObject{}` and `%Events.MoveZone{}`. In `GameObject.reset_for_zone/3`, preserve `active_face` when `to_zone in [:stack, :battlefield]` (passed explicitly in `opts`, defaulting to `1`) and `on_adventure_for` ONLY when `to_zone == :exile` (clearing on all other zone changes per CR 400.7 / CR 716.3d).
  - **Actions:** Extend `Preme.Engine` `{:cast_spell, oid, opts}` (and `cast_action_opts` / `LegalActions`) with optional `face: 1 | 2` (default `1`; reject invalid face indices or `face: [1, 2]` with `{:error, :unsupported_face}` / `{:error, :illegal_face}`).
  - **Resolution replacement (CR 716.3d, CR 616.1):** Keep `Stack.finish_resolve_spell/3` emitting `%Events.MoveZone{to: {:graveyard, owner_id}, reason: :resolve_spell}` and register Adventure resolution exile as a `:zone_move` candidate in `Preme.Replacements.own_candidates/3` (matching `reason == :resolve_spell`, `base.layout == "adventure"`, `active_face == 2`) alongside Flashback, Rebound, Buyback, and *Rest in Peace* so competing CR 616.1 replacements work uniformly:
    - For `obj.kind == :card` (real card, NOT a copy), redirects the move to `:exile` with `reason: :adventure, on_adventure_for: spell_controller_id` (if cast via Flashback, Flashback's replacement competes / supersedes; countered or fizzled Adventures have `reason != :resolve_spell` and go to graveyard normally!).
    - For `obj.kind == :copy` (Adventure spell copy, CR 716.3c / 707.10a), exiles it and SBA CR 704.5e removes it (never setting `on_adventure_for`).
- **Templates & Slots (3 — `madness-and-adventure-1` + `:cast_spell_filter` extension):**
  - Extend `Preme.Templates.Slots` `:cast_spell_filter`:
    - `"a creature spell that has an Adventure"` -> `{:and, [:spell, {:type, :creature}, :has_adventure]}`
    - `"an Adventure spell"` -> `{:and, [:spell, {:subtype, "Adventure"}]}`
    - `"an Adventure instant or sorcery spell"` -> `{:and, [:spell, {:subtype, "Adventure"}, {:or, [{:type, :instant}, {:type, :sorcery}]}]}`
  - 3 clauses (`templates/clauses.yaml`):
    1. `cast_self_from_gy_as_adventure_next_turn`: `[Adventure casting from graveyard]` -> `{:grant_cast_from_graveyard_adventure, :self, :until_end_of_your_next_turn}` (registers a floating `%ContinuousEffect{duration: :until_end_of_your_next_turn, affected_object_ids: MapSet.new([gy_oid]), modifications: [{:rule, {:play_permission, %{from: :your_graveyard, filter: :affected, only_face: 2, cast_only?: true}}}]}` — tracking the card in graveyard via CR 400.7c/e when triggered by `When {SELF} dies` on *Mosswood Dreadknight* / *Hildibrand Manderville*!).
    2. `copy_it_new_targets`: `"Copy it. You may choose new targets for the copy."` -> `{:copy_spell, :triggering_object, %{choose_new_targets?: true}}`.
    3. `may_copy_it_new_targets`: `[optional copy and retarget]` -> `{:may, :controller, {:copy_spell, :triggering_object, %{choose_new_targets?: true}}}`.
- **Where it plugs in:**
  - `Preme.Layers` (`fast_characteristics/1`, `init_entry/1`, `copiable_values/2`): select printed face via `CardDefinition.face_for(base, zone, active_face)`:
    - For `layout: "adventure"`: `:stack` with `active_face == 2` uses `face 2` ONLY (CR 716.3b); every other zone and `:stack` with `active_face == 1` uses `face 1` ONLY (CR 716.4).
    - `Preme.Predicate`: add `:has_adventure` (true when `obj.base.layout == "adventure"` and `"Adventure" in face2.subtypes` — preserved on copies per CR 716.2b, even when currently using face 1 characteristics per CR 716.2a!).
  - `Preme.Stack` / `Preme.Engine` / `Preme.LegalActions`:
    - When `face == 2` on an adventurer card, construct prospective stack characteristics from `face 2` BEFORE checking castability, timing (Instant vs Sorcery), targets, permissions (so *Vizier* / *Muldrotha* creature/permanent permissions refuse face 2, while instant/sorcery permissions like *Kess* / *Snapcaster* accept face 2 and refuse face 1!), and cascade resulting-spell MV (`cascade` stops using off-stack face-1 MV per CR 716.4, then validates the chosen face's MV against the cascading spell's MV per CR 702.85a!).
    - Casting as an Adventure is NOT an alternative cost (CR 716.3), so `using: :without_paying` (*Omniscience*, *Etali*) combines freely with `face: 2`.
    - Built-in exile permission (CR 716.3d): while `obj.zone == :exile and obj.on_adventure_for == player_id`, allow `player_id` (and NOT the owner if an opponent cast the Adventure!) to cast `face: 1` (or `play_land` `face: 1` for Land // Adventure cards like *Lindblum* / *Ishgard*, respecting land-play limits and timing!), and FORBID `face: 2` under this permission (while still allowing another exile permission like *Chandra, Flameshaper*'s +2 to cast `face: 2`, which then exiles itself as a fresh object under Adventure's permission!).
  - `Preme.Effects.VM`: spell copying (`:copy_spell`) preserves `active_face: 2` and face-2 base characteristics on Adventure spell copies (CR 716.3c).
- **CR rules:** CR 716.1, CR 716.2a–c, CR 716.3a–d, CR 716.4, CR 716.5, CR 400.7, CR 608.2b, CR 608.2n, CR 702.85a, CR 707.10a/c.

---

### 30.2 Block 2 — Modal Double-Faced Cards (`layout:modal_dfc`, CR 712.3a–b, 712.6a, 712.6e, 712.7, 712.8b–c, 712.9, 712.11, 712.11b, 707.8, 707.10g)

- **State, Actions, Events & Replacements:**
  - Reuses Block 1's `CardDefinition.faces`, `GameObject.active_face`, and `CardLoader` / `PoolCoverage` / `FileChecks` multi-face global line numbering (registering both faces' individual names in `CardStore.valid_card_names`, never `"A // B"`).
  - **Actions:**
    - Extend `{:play_land, oid, opts}` in `Preme.Engine` and `Preme.LegalActions` with optional `face: 1 | 2` (default `1`, CR 712.9).
    - `{:cast_spell, oid, %{face: 1 | 2}}` (CR 712.8b–c) evaluates castability strictly on the chosen non-land face, rejecting land faces (`:land in face.types`).
- **Templates:** 0 new templates (all 36 compiling modal DFCs already match main-line `templates/`, including Batch S's `as_enters_pay_life_or_tapped` on bolt-lands).
- **Where it plugs in:**
  - `Preme.Layers` (`fast_characteristics/1`, `init_entry/1`, `copiable_values/2`):
    - In any zone other than `:stack` and `:battlefield` (hand, graveyard, library, exile), a `modal_dfc` has ONLY face 1's characteristics (CR 712.6a).
    - On `:stack` or `:battlefield`, it has ONLY `obj.active_face`'s characteristics — including `active_face`'s own `mana_value` (CR 712.6e, distinct from transforming DFCs).
    - Copying a modal DFC permanent (`Tokens.copy_card_def/2`) or spell (`VM` `:copy_spell`) preserves `faces` and `active_face` (CR 707.8 / 707.8a / 707.10g).
  - `Preme.Engine.play_land/4` & `Preme.Stack`:
    - Playing a land with `face: f` checks `:land in face_f.types`, checks play permissions (rejecting `cast_only?` permissions such as *Flashback* / *Etali* per CR 712.9; accepting `"play"` permissions such as *Chandra* +2 and group permissions such as *Muldrotha* even when face 1 is an Instant!), consumes a land drop, and emits `%Events.PlayLand{active_face: f}` — which `Replacements.lower/3` propagates to `%Events.MoveZone{to: :battlefield, active_face: f}` — and `Replacements.prospective/2` copies `active_face`, `convoked_by`, `dashed?`, `face_down?`, and `face_down_kind` from `ev` onto `template` so `Preme.Replacements` evaluates **face `f`'s** ETB replacements (e.g., *Fell Mire*'s pay 3 life or enter tapped, *Pathway*'s untapped entry, taplands entering tapped)!
    - Casting a spell with `face: f` checks `not (:land in face_f.types)`, evaluates permissions (*Vizier*, *Muldrotha*, *Chandra*, cascade resulting-spell MV), timing, costs, and targets strictly on `face_f`, and preserves `active_face: f` on resolution from `:stack` to `:battlefield` (`Stack.finish_resolve_spell/3`).
    - Chosen-name restrictions (*Sorcerous Spyglass*, cast/play prohibitions): check the chosen face's `name` on `:stack`/`:battlefield` (so naming *Fell the Profane* does not block playing *Fell Mire*, and vice versa!).
  - **CR 712.11 / 712.11b battlefield-entry guard (`Preme.Replacements`, `Preme.EventPipeline`, `Preme.Effects.VM`):**
    - Any effect putting a `modal_dfc` onto `:battlefield` without playing/casting (reanimation like *Zombify*, blink like *Cloudshift*, *Genesis Wave*) ALWAYS uses `active_face: 1`.
    - Both `Replacements.lower_move_zone/3` and `EventPipeline.execute_move_zone/3` inspect the **entering** face (`ev.active_face`, never off-stack face 1!) so playing *Fell Mire* (`active_face: 2`) succeeds while putting *Fell the Profane // Fell Mire* onto `:battlefield` (`active_face: 1`, `:instant`) stays in its current zone (or redirects to `{:graveyard, owner_id}` if `from == :stack`, CR 712.11b).
    - Any effect attempting to transform a `modal_dfc` is a no-op (CR 712.7).
- **CR rules:** CR 712.3a–b, CR 712.6a, CR 712.6e, CR 712.7, CR 712.8b–c, CR 712.9, CR 712.11, CR 712.11b, CR 601.3e, CR 707.8, CR 707.10g.

---

### 30.3 Block 3 — Split Cards (`layout:split`, CR 709.1, 709.2, 709.3, 709.3a–c, 709.4, 709.4a–c, 709.5, 202.3d)

- **State, Actions, Events & Replacements:**
  - Reuses Block 1's `CardDefinition.faces`, `GameObject.active_face`, and `CardLoader` / `PoolCoverage` / `FileChecks` global line numbering.
  - **Room guard (high-risk Scryfall collision):** In `CardLoader.parse_card/2` AND `PoolCoverage.analyze_card/4`, reject any `layout == "split"` card where either face carries subtype `"Room"` with `{:unsupported_layout, :room}` (CR 709.5). Fuse and Aftermath lines remain unmatched, keeping all Fuse/Aftermath cards unsupported.
  - **Dual names off the stack (`Preme.Characteristics.names`):** Add `names: [String.t()] | nil` on `%Preme.Characteristics{}` (default `nil`; `[f1.name, f2.name]` for off-stack split cards; `[]` for nameless face-down objects). `CardLoader.extract_valid_card_names/1` registers each half's individual name (never `"A // B"` as a single legal card name, CR 709.4a).
- **Templates:** 0 new templates (all 21 compiling classic split cards match main-line `templates/`).
- **Where it plugs in:**
  - `Preme.Layers` (`fast_characteristics/1`, `init_entry/1`, `copiable_values/2`):
    - **Off `:stack`** (hand, library, graveyard, exile — CR 709.4a–c): synthesize combined characteristics from `f1` and `f2`:
      - `name: base.name` (internal display fallback), `names: [f1.name, f2.name]`;
      - `mana_cost: ManaCost.merge(f1.mana_cost, f2.mana_cost)`, `mana_value: f1.mana_value + f2.mana_value` (CR 202.3d, CR 709.4b);
      - `colors: union_ordered(f1.colors, f2.colors)` (`[:white, :blue, :black, :red, :green]` order);
      - `supertypes: Enum.uniq(f1.supertypes ++ f2.supertypes)`, `types: Enum.uniq(f1.types ++ f2.types)` (e.g., *Fast // Furious* is BOTH `:instant` and `:sorcery`!), `subtypes: Enum.uniq(f1.subtypes ++ f2.subtypes)`;
      - `abilities: f1.abilities ++ f2.abilities` (with global line numbers).
    - **On `:stack`** (CR 709.3b): has ONLY `obj.active_face`'s characteristics (`name: face.name`, `names: nil`, single half's mana cost/MV/colors/types/abilities).
  - `Preme.Predicate`: update `{:named, target_name}` / `:same_name_as` so an object matches `target_name` iff `chars.names` is a list containing `target_name` (for off-stack split cards, CR 709.4a) or `chars.names == nil and chars.name == target_name` (and NEVER matches when `chars.names == []` for nameless face-down objects per CR 201.2a!).
  - `Preme.Stack` / `Preme.LegalActions` / `Preme.Effects.VM`:
    - `{:cast_spell, oid, %{face: 1 | 2}}` evaluates timing (e.g., Instant *Fast* vs Sorcery *Furious*), cost, targets, MV restrictions (e.g., *Cascade*, *Isochron*-style MV checks), Flashback cost (single chosen half), and effects strictly from the chosen half (CR 709.3a). Reject `face: [1, 2]` with `{:error, :fuse_not_supported}` (Fuse is not in this wave).
    - Cascade (CR 709.4b + CR 702.85a): checks the split card's **combined** MV off the stack to decide whether to stop exiling, then checks the **chosen half's** MV when casting via `casts: [{ card, face: 1 | 2 }]`.
    - Copying a split spell on `:stack` copies ONLY the cast half (CR 709.3b, CR 707.10). Drawing/discarding/counting a split card counts as one physical card (CR 709.2); resolving or countering either half moves the single card to its owner's graveyard.
- **CR rules:** CR 709.1, CR 709.2, CR 709.3, CR 709.3a–c, CR 709.4, CR 709.4a–c, CR 709.5, CR 202.3d, CR 702.85a.

---

### 30.4 Block 4 — One Creature Blocking Several Attackers (`combat_block_additional_creatures`, CR 506.4, 509.1a–c, 509.1g, 510.1a, 510.1d–e, 510.2, 613.11)

- **State, Actions, Events & Replacements:**
  - Extend `%Preme.RuleEffects{}` (`lib/preme/rule_effects.ex`) with `extra_blocks: %{optional(GameObject.object_id()) => non_neg_integer() | :infinity}` (default `%{}`), plus helper `RuleEffects.max_blocks(rules, blocker_oid) :: pos_integer() | :infinity` (returning `1` by default, `1 + n` for integer `n`, or `:infinity`).
  - Add `{:rule, {:block_additional, pos_integer()}}` (stacks additively: `1 + 1 + 1 = 3`, with `:infinity` absorbing any finite addition) and `{:rule, :block_any_number}` (sets `:infinity`) to `Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Templates.Loader`, and `Preme.Layers`.
  - Note: `%Preme.CombatState{}` already stores `blockers: %{optional(blocker_oid) => [attacker_oid]}` and `blocked_by: %{optional(attacker_oid) => [blocker_oid]}`! No combat-state schema break is required.
- **Templates (7 — `multi-block-1`):**
  1. `static_singular_block_additional_one` (`abilities.yaml`): `"{target:static_singular} can block an additional creature each combat."` -> `modifications: [{:rule, {:block_additional, 1}}]`.
  2. `static_singular_block_additional_plural` (`abilities.yaml`): `"{target:static_singular} can block an additional {n:plural_number} creatures each combat."` -> `modifications: [{:rule, {:block_additional, "$n"}}]`.
  3. `static_singular_block_any_number` (`abilities.yaml`): `"{target:static_singular} can block any number of creatures."` -> `modifications: [{:rule, :block_any_number}]`.
  4. `static_each_block_additional_one` (`abilities.yaml`): `"{target:mass_singular_subject} can block an additional creature each combat."` -> `modifications: [{:rule, {:block_additional, 1}}]`.
  5. `block_additional_one_duration` (`clauses.yaml`): `"{target:object_subject} can block an additional creature {dur:duration}."` -> `{:register_effect, :continuous, %{duration: "$dur", target: "$target", modifications: [{:rule, {:block_additional, 1}}]}}`.
  6. `block_any_number_duration` (`clauses.yaml`): `"{target:object_subject} can block any number of creatures {dur:duration}."` -> `{:register_effect, :continuous, %{duration: "$dur", target: "$target", modifications: [{:rule, :block_any_number}]}}`.
  7. `static_singular_pt_and_block_additional` (`abilities.yaml`): `"{target:static_singular} gets {pt:pt_mod} and can block an additional creature each combat."` -> `modifications: [{:layer7c, {:modify_pt, "$pt"}}, {:rule, {:block_additional, 1}}]`.
- **Where it plugs in:**
  - **`Preme.Combat` (`:declare_blockers`, CR 509.1a–c, 509.1g):**
    - Accept `%{blocker_oid => attacker_oid | [attacker_oid]}` in `handle_declare_blockers/4`, normalizing each entry to a list of attacker IDs.
    - Reject duplicate attacker IDs for the same blocker (`length(Enum.uniq(aids)) != length(aids)`), reject `length(aids) > RuleEffects.max_blocks(rules, bid)`, and validate EVERY `{bid, aid}` pair independently against all evasion and blocking restrictions (`flying`, `reach`, `shadow`, `horsemanship`, `fear`, `intimidate`, `landwalk`, `cant_block_attackers`, `can_block_only`, `cant_be_blocked_by`).
    - Menace (`CR 702.111b`) counts distinct blockers blocking an attacker (`length(blocked_by[aid]) != 1`), so a single multi-blocker alone still cannot satisfy menace on an attacker.
    - **CR 509.1c requirement maximization solver:** Update the blocker-assignment search so each legal blocker `b` may be assigned up to `RuleEffects.max_blocks(rules, b)` distinct legal attackers (clamped to the number of legal attackers for `b`), ensuring e.g. *Foriysian Brigade* (capacity 2) facing three *Joraga Invocation* attackers MUST block two of them (refusing 0 or 1)!
  - **`Preme.Combat` (`:combat_damage`, CR 510.1a, 510.1d–e, 510.2):**
    - When building damage assignments for the current damage step (`:first_strike` or `:regular`), for each eligible live blocker `b` with `power > 0`:
      - Let `live_attackers = combat.blockers[b]` filtered to attackers still in `combat.attackers` and on `:battlefield`.
      - If `live_attackers == []`: assigns 0 combat damage.
      - If `length(live_attackers) == 1`: auto-assigns all `power` to that sole remaining attacker with NO prompt (CR 510.1d, e.g., when one of two blocked attackers was bounced before combat damage!).
      - If `length(live_attackers) >= 2`: include `b` in the defending player's `:assign_combat_damage` prompt (`allowed_recipients: live_attackers`, `required_power: power`, `trample?: false`). Under CR 510.1d, defending player may divide `b`'s exact `power` freely across `live_attackers` in any non-negative integer split summing to `power` (including `0` to one attacker and `1` to each without assigning lethal to either; rejecting totals `!= power`, negative values, or non-blocked recipients).
    - **Shared multi-blocker trample prompt gate & CR 510.1e / CR 702.19b validation:** Update `attackers_requiring_damage_assignment` in `Preme.Combat` so any trample attacker sharing a live blocker with another eligible attacker in the same combat damage step is prompted (along with co-attackers on that blocker when their split affects lethal coverage) whenever combined co-attacker damage or a deathtouch co-attacker can exceed lethal on the shared blocker; validate trample lethal minimums across the attacking player's combined damage assignment map (CR 510.1e, CR 702.19b).
    - All attacker and blocker combat damage is dealt simultaneously in CR 510.2 (active player assigns first, then defending player(s) in APNAP order, then all `%Events.DealDamage{combat?: true}` execute in one `EventPipeline.apply_all_and_continue/4` batch).
- **CR rules:** CR 506.4, CR 509.1a–c, CR 509.1g, CR 510.1a, CR 510.1d–e, CR 510.2, CR 613.11, CR 702.9b, CR 702.111b.

---

### 30.5 Block 5 — Cards Put Back on a Library in Any Order (`look_top_rest_destinations`, CR 401.2, 401.4, 608.2d, 701.20a, 701.20e)

- **State, Actions, Events & Replacements:**
  - Add prompt kind `:order_library_cards` to `Preme.Prompt` (`options: %{cards: [GameObject.object_id()], destination: :top | :bottom, owner_id: Player.id(), reason: atom()}`, `allow_mana_abilities?: false`).
  - Reuse existing `%Events.LibraryTopPut{player_id, object_ids}` and `%Events.LibraryBottomPut{player_id, object_ids, random?: false}` (both already marked non-reversible under CR 734.1 in `Events.non_reversible?/1`, and already executed in `EventPipeline` without changing zones!).
  - Extend `:look_top_and_pick` in `Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Templates.Loader`, and `Preme.Effects.LibraryActions` with:
    - `library_owner: subject_expr()` (default `:controller`; e.g., `{:slot, :t1}` for *Elemental Augury*);
    - `max: 0` pure-reorder mode (no hand pick; goes straight to ordering all looked cards);
    - `rest_destination: :top_any_order | :bottom_any_order` (alongside existing `:bottom_random` and `:graveyard`).
- **Templates & Slots (5 — `look-top-library-1` + `:look_reveal_card_filter` slot):**
  - New slot `:look_reveal_card_filter` in `Preme.Templates.Slots`: accepts `"an artifact"`, `"a creature"`, `"a creature or land"`, `"an instant or sorcery"`, `"a permanent"`, `"a colorless"`, and `"a {st:creature_type} or land"` (returning `Predicate.t()`).
  - 5 clauses (`templates/clauses.yaml`):
    1. `look_top_reorder_top`: `[library inspection and selection {count:plural_number}]` -> `:look_top_and_pick` (`count: "$count", max: 0, rest_destination: :top_any_order`).
    2. `look_top_player_reorder_top`: `"Look at the top {count:plural_number} cards of {who:single_player_singular_subject}'s library, then put them back in any order."` -> `:look_top_and_pick` (`library_owner: "$who", count: "$count", max: 0, rest_destination: :top_any_order`).
    3. `look_top_pick_rest_bottom_any` (plus `alt_patterns` with `"of those cards"`): `[library inspection and selection {count:plural_number} {pick:pos_number}]` -> `:look_top_and_pick` (`count: "$count", max: "$pick", up_to?: false, destination: :hand, rest_destination: :bottom_any_order`).
    4. `look_top_reveal_pick_rest_bottom_any` (plus `alt_patterns` with `"Then put the rest..."`): `[library inspection and selection {count:plural_number} {filter:look_reveal_card_filter}]` -> `:look_top_and_pick` (`count: "$count", filter: "$filter", max: 1, up_to?: true, reveal_picked?: true, destination: :hand, rest_destination: :bottom_any_order`).
    5. `reveal_top_all_subtype_rest_bottom_any`: `[library reveal and selection {count:plural_number} {st:permanent_subtype}]` -> `:look_top_and_pick` (`count: "$count", filter: {:and, [:card, {:subtype, "$st"}]}, max: :all, up_to?: false, reveal_all?: true, destination: :hand, rest_destination: :bottom_any_order`). (Uses `:permanent_subtype` so *Merfolk Wayfinder* ["Island"] compiles alongside creature-subtype cards!)
- **Where it plugs in:**
  - **`Preme.Effects.LibraryActions` (`run_look_top_and_pick`, `after_look_pick_chosen_moves`):**
    - Resolve `owner_pid` from `library_owner` (skipping cleanly if `owner_pid` is nil/lost; looking player is always `ctx.controller_id`).
    - Clamp `k = min(n, length(library_ids))`; if `k <= 0`, clean no-op (no draw, no loss, no prompt).
    - **D13 visibility (`%Events.CardsShown{}`):**
      - `reveal_all?: true` (*Kavu Howler*): emit `CardsShown{viewers: state.turn_order, reason: :reveal, from_library?: true}` for all `k` cards; move all matching cards to `{:hand, ctx.controller_id}` automatically (no pick prompt!).
      - `reveal_all?: false`: emit `CardsShown{viewers: [ctx.controller_id], reason: :look, from_library?: true}` for all `k` cards (never leaking to opponent, even when looking at an opponent's library via *Elemental Augury*!). If `max > 0`, prompt `:choose_objects` (or auto-take all when `not up_to?` and `length(candidates) <= max`); if `reveal_picked?: true` and a card is chosen, emit `CardsShown{viewers: state.turn_order, reason: :reveal, from_library?: true}` for ONLY the picked card before moving it to hand (declining or finding 0 matches reveals nothing!).
    - **Ordering `rest` (`:top_any_order` / `:bottom_any_order`):**
      - If `rest == []`: done.
      - If `length(rest) == 1`: apply `LibraryTopPut` / `LibraryBottomPut{random?: false}` directly without prompting (for `:top_any_order` with 1 card it stays on top; for `:bottom_any_order` it moves to bottom).
      - If `length(rest) >= 2`: pause with `%Prompt{kind: :order_library_cards, player_id: ctx.controller_id, options: %{cards: rest, destination: :top | :bottom, owner_id: owner_pid}}`. `handle_order_library_cards/4` validates that the answer is an exact permutation of `rest` (rejecting missing, duplicate, or non-looked IDs), then applies `%Events.LibraryTopPut{player_id: owner_pid, object_ids: ordered}` or `%Events.LibraryBottomPut{player_id: owner_pid, object_ids: ordered, random?: false}` (top-to-bottom order: last element becomes bottommost per CR 401.4 / `SCENARIOS.md`!) through `EventPipeline`.
- **CR rules:** CR 401.2, CR 401.4, CR 608.2d, CR 701.20a, CR 701.20e, CR 734.1.

---

### 30.6 Block 6 — Convoke (`kw:convoke`, CR 702.51a–d, 601.2f–h, 614.1c, 707.2)

- **State, Actions, Events & Replacements:**
  - Add `:convoke` to `templates/keywords.yaml`, `Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Templates.Loader`, and `Preme.Characteristics`.
  - Add `convoked_by: [GameObject.object_id()]` on `stack_data`, `%Events.MoveZone{}`, and `%Preme.GameObject{}` (preserved `:stack -> :battlefield` for CR 702.51c; reset on leaving `:battlefield`; never copied onto token copies per CR 707.2).
  - Add `convoked_count` value expr (`{:convoked_count}` -> `length(obj.convoked_by)` on battlefield or `length(ev.convoked_by)` during CR 614.1c ETB replacement) and `:convoking_creatures` subject expr (resolving live `:battlefield` objects from `obj.convoked_by`, skipping any that left the battlefield before the ETB trigger resolves!).
  - Support static and next-spell `:convoke` grants via `Preme.Layers` / `Preme.RuleEffects` (`{:layer6, {:grant_keyword, :convoke}}` on `:stack` spells matching filter). For `next_spell_has_convoke` (*Flockchaser Phantom*), claim/bind matching `unclaimed_next_spell_filter` effects onto `stack_oid` as soon as the spell is placed on `:stack` in CR 601.2a–b (before CR 601.2f–h cost determination and `:pay_mana`!) rather than waiting for CR 601.2i `%Events.CastSpell{}`, relying on `pre_action_state` CR 734.1 rollback to unclaim cleanly if the cast is cancelled or rejected.
- **Templates & Slots (5 — `cost-helpers-1` + `:spell_cost_filter` extension):**
  - Extend `Preme.Templates.Slots` `:spell_cost_filter` with `"Artifact spells"`, `"Creature spells"`, `"Noncreature spells"`, `"Nonartifact spells"`, `"Legendary creature spells"`, and `"Multicolored spells"`.
  - 5 templates:
    1. `keyword:convoke` (`keywords.yaml`).
    2. `static_spells_have_convoke` (`abilities.yaml`): `"{spells:spell_cost_filter} you cast have convoke."` -> `:static` granting `:convoke` to matching `:stack` spells you control.
    3. `next_spell_has_convoke` (`clauses.yaml`): `"The next spell you cast this turn has convoke."` -> `{:register_effect, :continuous, %{duration: :until_end_of_turn, next_spell_filter: :any, modifications: [{:layer6, {:grant_keyword, :convoke}}]}}`.
    4. `self_enters_with_counters_for_each_convoked` (`abilities.yaml`): `"{SELF} enters with {count:plural_number} {counter:counter_kind} counters on it for each creature that convoked it."` -> `:replacement` (`event: :enters_battlefield, applies_to: :self, replace_with: {:enters_with_counters_dynamic, "$counter", {:mul, "$count", :convoked_count}}`).
    5. `put_counter_on_each_convoked` (`clauses.yaml`): `"Put {count:singular_one} {counter:counter_kind} counter on each creature that convoked it."` -> `{:modify_counters, :add, :convoking_creatures, "$counter", "$count"}`.
- **Where it plugs in:**
  - **Shared CR 601.2h cost-helper payment seam (`Preme.Stack`, `Preme.CostSolver`, `Preme.PaymentPlanner`, `Preme.LegalActions`):**
    - Built once here and reused directly by Blocks 7 (`improvise`) and 8 (`delve`)!
    - At CR 601.2f, compute `total_mana_cost` first (including alternative cost, kicker, buyback, X, cost increases, cost reductions, Trinisphere). Convoke never changes `mana_value` (CR 702.51b).
    - Whenever the spell has `:convoke` (or `:improvise` / `:delve`) in its effective Layer 6 keywords on `:stack` (multiple instances redundant per CR 702.51d) and `total_mana_cost` is non-empty, pause at `:pay_mana` (`allow_mana_abilities?: true` per CR 601.2g; exposing `convoke_candidates`, `improvise_candidates`, `delve_candidates` on `prompt.options`). Each candidate list contains eligible object IDs in zone order and is empty when the spell lacks the keyword. Refresh these lists and the usable mana pools when mana abilities resolve. At payment, evaluate spending restrictions against live spell characteristics, including snow mana used alongside helpers (CR 106.6, 107.4h, 601.2g–h).
    - Answering `:pay_mana` with `%{pay: mana_alloc, convoke: convoke_oids, improvise: imp_oids, delve: delve_oids}` (each helper list defaulting to `[]`):
      1. Validate `convoke_oids` are distinct live untapped `:creature` permanents currently controlled by caster on `:battlefield` (summoning-sick creatures ARE legal! Attacking/blocking creatures ARE legal and stay in combat when tapped! Already-tapped creatures — including a mana dork just tapped in 601.2g — opponent's creatures, noncreatures, and duplicates are REJECTED). Reject any non-empty `convoke_oids` if the spell lacks `:convoke`.
      2. Expand `total_mana_cost` via `ManaCost.expand_hybrid_costs/1` and `ManaCost.expand_hybrid_2_costs/1`, then validate a legal bipartite matching (`CostSolver.validate_cost_helpers/5`) across any legal nonhybrid equivalent assigning each convoke creature to either `{1}` generic mana OR 1 mana of ONE of its effective Layer 5 colors (`:W/:U/:B/:R/:G` corresponding to `:white/:blue/:black/:red/:green`; colorless creatures match ONLY `:generic`, NEVER `:C` colorless mana or colored mana!), leaving a residual mana cost paid strictly by `mana_alloc` from `player.mana_pool` (with `0` excess creatures: every tapped convoke creature must pay an actual mana symbol in `total_mana_cost`!).
      3. Execute helper costs atomically in CR 601.2h via `EventPipeline`: emit `%Events.TapPermanent{object_id: oid, player_id: caster}` for each convoke creature (triggering `"becomes tapped"` abilities!), spend `mana_alloc`, and record `convoked_by: convoke_oids` on `stack_data`.
      4. Rollback on `{:respond, :cancel}` restores everything cleanly via `pre_action_state` (CR 734.1).
    - On permanent spell resolution (`Stack.finish_resolve_spell/3`), pass `convoked_by: sd.convoked_by` on `%Events.MoveZone{to: :battlefield}` so CR 614.1c ETB replacements (*Ancient Imperiosaur*) and ETB triggers (*Venerated Loxodon*) see the exact convoking creatures.
- **CR rules:** CR 702.51a–d, CR 601.2f–h, CR 614.1c, CR 707.2, CR 734.1.

---

### 30.7 Block 7 — Improvise (`kw:improvise`, CR 702.126a–c, 601.2f–h)

- **State, Actions, Events & Replacements:**
  - Add `:improvise` to `templates/keywords.yaml`, `Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Templates.Loader`, and `Preme.Characteristics`.
- **Templates (2 — `cost-helpers-1`):**
  1. `keyword:improvise` (`keywords.yaml`).
  2. `static_spells_have_improvise` (`abilities.yaml`): `"{spells:spell_cost_filter} you cast have improvise."` -> `:static` granting `:improvise` to matching `:stack` spells you control (*Inspiring Statuary*, *Ironheart, Clever Champion*).
- **Where it plugs in:**
  - Plugs directly into Block 6's CR 601.2h cost-helper seam in `Preme.Stack` / `Preme.CostSolver` / `Preme.PaymentPlanner` / `Preme.LegalActions`:
    - When `:improvise` is in the spell's Layer 6 keywords (multiple instances redundant per CR 702.126c), validate `improvise_oids` are distinct live untapped `:artifact` permanents currently controlled by caster on `:battlefield` (including summoning-sick artifact creatures, Equipment, Treasure/Food tokens; disjoint from any creature already tapped in `convoke_oids` or in 601.2g).
    - Each artifact pays `{1}` **generic mana only** (never colored mana even if the artifact is colored, never `{C}`, and `length(improvise_oids) <= remaining_generic` after accounting for convoke/delve generic assignments).
    - Emits `%Events.TapPermanent{}` for each tapped artifact (leaving Equipment attached and static abilities intact!). Applies after total cost (CR 702.126b; works with alternative costs, kicker, X, taxes; never changes `mana_value`; never applies to non-casting mana payments like ward or activated abilities).
- **CR rules:** CR 702.126a–c, CR 601.2f–h.

---

### 30.8 Block 8 — Delve (`kw:delve`, CR 702.66a–c, 601.2f–h, 734.1)

- **State, Actions, Events & Replacements:**
  - Add `:delve` to `templates/keywords.yaml`, `Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Templates.Loader`, and `Preme.Characteristics`.
- **Templates (1 — `cost-helpers-1`):**
  1. `keyword:delve` (`keywords.yaml`).
- **Where it plugs in:**
  - Plugs directly into Block 6's CR 601.2h cost-helper seam in `Preme.Stack` / `Preme.CostSolver` / `Preme.PaymentPlanner` / `Preme.LegalActions`:
    - When `:delve` is in the spell's Layer 6 keywords (multiple instances redundant per CR 702.66c), validate `delve_oids` are distinct cards currently in `{:graveyard, caster_id}` (rejecting opponent's graveyard, other zones, or duplicates).
    - Each exiled card pays `{1}` **generic mana only** (never colored mana, never `{C}`, and `length(delve_oids) <= remaining_generic`).
    - Executes `%Events.MoveZone{object_id: oid, to: :exile, reason: :delve}` through `EventPipeline` during CR 601.2h (exiled cards stay exiled even if the delve spell is countered; CR 734.1 `:cancel` restores them via `pre_action_state`; exiling a card targeted by the delve spell in 601.2c makes that target illegal at CR 608.2b). Applies after total cost (CR 702.66b; never changes `mana_value`).
- **CR rules:** CR 702.66a–c, CR 601.2f–h, CR 608.2b, CR 734.1.

---

### 30.9 Block 9 — Buyback (`kw:buyback`, CR 702.27a, 118.8, 118.8d, 202.3, 601.2b, 601.2f–h, 608.2b, 608.2n, 614.1a, 702.34a)

- **State, Actions, Events & Replacements:**
  - Add `:buyback` ability kind (`%{kind: :buyback, cost: [cost_element()]}`) to `Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Templates.Loader`, and `Preme.Characteristics`.
  - Extend `Preme.RuleEffects.ability_cost_reductions` with key `{:buyback, :all}` (for *Memory Crystal*: `"<generic buyback discount>"`, affecting all players' buyback costs!).
  - Record `buyback_paid?: boolean()` on `stack_data` (copied onto spell copies per CR 707.10; copies still cease to exist per CR 707.10a).
  - Extend `Preme.Engine` `{:cast_spell, oid, opts}` with optional `extra: [atom()]` (accepting `[:buyback]`; rejecting duplicates like `[:buyback, :buyback]` or unknown/missing extra keywords).
- **Templates (3 — `buyback-and-dash-1`):**
  1. `buyback_ability` (`abilities.yaml`): `"Buyback {cost:cycling_mana_cost}"` -> `%{kind: :buyback, cost: [{:mana, "$cost"}]}`.
  2. `buyback_cost_ability` (`abilities.yaml`): `"Buyback—{costs:cost_list}."` -> `%{kind: :buyback, cost: "$costs"}`.
  3. `static_buyback_cost_reduction` (`abilities.yaml`): `"Buyback costs cost {cost:mana_cost} less."` -> `:static` (`modifications: [{:rule, {:buyback_cost_reduction, "$cost"}}]`).
- **Where it plugs in:**
  - **`Preme.Stack` (CR 601.2b, 601.2f–h):**
    - At CR 601.2b (alongside `:kicker`), check `extra`: if `:buyback` is requested on a spell without a `:buyback` ability, or requested more than once, reject. (If `extra` is omitted on an interactive driver call, prompt `:choose_buyback` or treat as unpaid per `extra_provided?`.)
    - When `buyback_paid?: true`: reduce ONLY the buyback cost's mana portion by `RuleEffects.apply_buyback_cost_reductions(rules, buyback_mana)` (generic reduction floored at `{0}` — NEVER spilling over into the spell's base mana cost!), add the reduced buyback mana into `total_mana_cost` (so *Sprout Swarm*'s Convoke CAN pay buyback `{3}`!), and append buyback's non-mana cost elements (`:sacrifice`, `:discard`, `:pay_life`, `:discard_random`) into the spell's CR 601.2h cost list (reusing Batch S's upfront check + post-`:pay_mana` re-check + interactive `:pay_cost_objects` executors!). `mana_value` remains printed (CR 202.3).
  - **`Preme.Replacements.own_candidates/3` (CR 608.2n / CR 702.27a / CR 616.1):**
    - Keep `Stack.finish_resolve_spell/3` emitting `%Events.MoveZone{to: {:graveyard, owner_id}, reason: :resolve_spell}`. Register Buyback as a `:zone_move` candidate in `Replacements.own_candidates/3` (matching `reason == :resolve_spell`, `sd.buyback_paid? == true`, `obj.kind == :card` — never on counter or CR 608.2b fizzle!) redirecting to `{:hand, owner_id}` (`reason: :buyback`), so it competes properly under CR 616.1 with Flashback (CR 702.34a exile supersedes any non-exile destination) and *Rest in Peace*!
- **CR rules:** CR 702.27a, CR 118.8, CR 118.8d, CR 202.3, CR 601.2b, CR 601.2f–h, CR 608.2b, CR 608.2n, CR 614.1a, CR 702.34a, CR 707.10a.

---

### 30.10 Block 10 — Dash (`kw:dash`, CR 702.109a, 118.9, 118.9c, 202.3, 302.1, 302.6, 400.7, 513.1, 601.2b, 601.2f, 603.7a, 608.3g, 613.1f, 707.2)

- **State, Actions, Events & Replacements:**
  - Add `:dash` ability kind (`%{kind: :dash, cost: ManaCost.normalized()}`) to `Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Templates.Loader`, and `Preme.Characteristics`.
  - Add `dashed?: boolean()` on `%Preme.GameObject{}` and `%Events.MoveZone{}` (copied from `stack_data` onto entering permanent, reset on leaving `:battlefield` per CR 400.7, NEVER copied onto token copies per CR 707.2!).
  - Extend `Preme.RuleEffects.ability_cost_reductions` with key `{:dash, player_id}` for *Warbringer* (`"Dash costs you pay cost {2} less."`).
  - Extend `Preme.Engine` `cast_action_opts.using` with `:dash`.
- **Templates (2 — `buyback-and-dash-1`):**
  1. `dash_ability` (`abilities.yaml`): `"Dash {cost:cycling_mana_cost}"` -> `%{kind: :dash, cost: "$cost"}`.
  2. `static_dash_cost_reduction` (`abilities.yaml`): `"Dash costs you pay cost {cost:mana_cost} less."` -> `:static` (`modifications: [{:rule, {:dash_cost_reduction, "$cost"}}]`).
- **Where it plugs in:**
  - **`Preme.Stack` / `Preme.LegalActions` (CR 702.109a, CR 118.9):**
    - Accept `using: :dash` on a card with a `:dash` ability; obey normal creature timing (sorcery speed unless `:flash`), reject combining with another alternative cost (CR 118.9a), substitute `RuleEffects.apply_dash_cost_reductions(rules, caster_id, dash_cost)` (generic floored at `{0}`; *Warbringer* on stack/hand is not on `:battlefield` so it never reduces its own dash cost!), apply spell-wide cost increases/reductions, keep printed `mana_value` (CR 118.9c / 202.3), and record `dashed?: true` on `stack_data`.
  - **Resolution (`Preme.Stack.finish_resolve_spell/3`):**
    - Pass `dashed?: true` on `%Events.MoveZone{to: :battlefield}` (CR 608.3g).
    - Immediately after the permanent enters `:battlefield` as `new_oid`, register a CR 603.7a delayed triggered ability via `%Events.CreateDelayedTrigger{}`: `event: {:step_begins, :end_step}, filter: :any, source_object_id: new_oid, source_entity_id: obj.entity_id, controller_id: caster_id, line: nil, once?: true, effect: {:move_zone, {:exact_object, new_oid}, :hand, %{reason: :dash}}`. Because it targets `{:exact_object, new_oid}`, it returns the permanent to its **owner's** hand even if stolen or if it lost all abilities, and does nothing if it left `:battlefield` (died/blinked) before the next end step (CR 400.7)!
  - **`Preme.Layers` (Layer 6 static haste, CR 613.8a):**
    - Model Dash's haste as a standard Layer 6 static entry on any `:battlefield` permanent with `obj.dashed? == true` and a `:dash` ability (participating in `DependencySolver`, so an earlier-timestamp *Dress Down* / *Humility* removes Dash and prevents it from granting haste under CR 613.8a!). In `fast_characteristics/1`, grant `:haste` only when `obj.zone == :battlefield and obj.dashed?` AND `:dash` is present in `base.abilities`. Surface `:dash` (and all other new keyword ability kinds: `:buyback`, `:morph`/`:megamorph`, `:disguise`, `:madness`, `:suspend`, `:foretell`, `:plot`) into `chars.keywords`.
- **CR rules:** CR 702.109a, CR 118.9, CR 118.9a/c, CR 202.3, CR 302.1, CR 302.6, CR 400.7, CR 513.1, CR 601.2b, CR 601.2f, CR 603.7a, CR 608.3g, CR 613.1f, CR 707.2.

---

### 30.11 Block 11 — Morph, Megamorph & Face-Down Spells/Permanents (`kw:morph`, CR 116.2b, 201.2a, 702.37a–g, 707.2, 708.1–708.11)

- **State, Actions, Events & Replacements:**
  - **Shared CR 708 face-down subsystem** (reused by Block 12 `kw:disguise` and Block 15 `kw:foretell`):
    - Extend `%Preme.GameObject{}` and `%Events.MoveZone{}` with `face_down_kind: :morph | :megamorph | :disguise | :foretold | :exile | nil` alongside existing `face_down?: boolean()` (preserved `:stack -> :battlefield` for `:morph | :megamorph | :disguise`; preserved only in `:exile` for `:foretold | :exile`; reset to `face_down?: false, face_down_kind: nil` on all other zone changes per CR 400.7).
    - Add `%Events.TurnedFaceUp{object_id, player_id, method: :morph | :megamorph | :disguise | :effect, x_value: non_neg_integer() | nil}` to `Preme.Events`.
    - Add `:morph` ability kind (`%{kind: :morph, variant: :morph | :megamorph, cost: [cost_element()]}`), `:turned_face_up` trigger event, `:as_turned_face_up` replacement event (`%{kind: :replacement, event: :turned_face_up, applies_to: :self, replace_with: {:add_counters, kind, count}}`), and `:face_down` predicate (`obj.face_down? == true`) to `Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Templates.Loader`, and `Preme.Predicate`.
    - Add `morph_cost_increases: [ManaCost.normalized()]` to `%Preme.RuleEffects{}` (for *Exiled Doomsayer*: applies to `:morph` AND `:megamorph` costs per CR 702.37b, NEVER to the `{3}` face-down casting cost and NEVER to `:disguise`!).
    - Add `Preme.Engine` action `{:special_action, GameObject.object_id(), :turn_face_up | :suspend | :foretell | :plot, map()}` (CR 116.2; shared across Blocks 11, 12, 14, 15, 16) and extend `cast_action_opts.using` with `:morph | :megamorph | :disguise`.
- **Templates & Slots (10 — `face-down-1` [5] & `face-down-triggers-1` [5] + `:cost_list` extension):**
  - Extend `Preme.Templates.Slots` `:cost_list` (`parse_cost_element/1`) with:
    - `"Reveal a/an {c:color} card in your hand"` -> `{:reveal_from_hand, {:and, [:card, {:color, c}]}, 1}`;
    - `"Return {n:singular_one|plural_number} {st:permanent_subtype} you control to its/their owner's hand"` -> `{:return_to_hand, {:and, [:permanent, {:subtype, st}, {:controller, :you}]}, n}`.
  - 5 entries in `face-down-1` (`templates/abilities.yaml`):
    1. `morph_ability`: `"Morph {cost:cycling_mana_cost}"` -> `%{kind: :morph, variant: :morph, cost: [{:mana, "$cost"}]}`.
    2. `morph_cost_ability`: `"Morph—{costs:cost_list}."` -> `%{kind: :morph, variant: :morph, cost: "$costs"}`.
    3. `megamorph_ability`: `"Megamorph {cost:cycling_mana_cost}"` -> `%{kind: :morph, variant: :megamorph, cost: [{:mana, "$cost"}]}`.
    4. `static_morph_cost_increase`: `"All morph costs cost {cost:mana_cost} more."` -> `:static` (`modifications: [{:rule, {:morph_cost_increase, "$cost"}}]`).
    5. `static_self_pt_for_each_face_down_creature`: `"{SELF} gets {pt:pt_mod} for each face-down creature on the battlefield."` -> `:static` (`filter: :self, modifications: [{:layer7c, {:modify_pt_scaled, "$pt", {:count, {:objects_in, :battlefield, {:and, [:permanent, {:type, :creature}, :face_down]}}}}}]`).
  - 5 entries in `face-down-triggers-1` (`templates/prefixes.yaml` + `templates/abilities.yaml`):
    6. `trigger_self_turned_face_up` (`prefixes.yaml`): `"When {SELF} is turned face up, "` -> `event: :turned_face_up, filter: :self`.
    7. `trigger_self_enters_or_turned_face_up` (`prefixes.yaml`): `"When {SELF} enters or is turned face up, "` -> `event: {:any_of, [:enters_battlefield, :turned_face_up]}, filter: :self`.
    8. `trigger_self_or_other_creature_turned_face_up` (`prefixes.yaml`): `"Whenever {SELF} or another creature you control is turned face up, "` -> `event: :turned_face_up, filter: {:predicate, {:or, [:self, {:and, [:permanent, {:type, :creature}, {:controller, :you}]}]}}`.
    9. `trigger_self_or_other_permanent_turned_face_up` (`prefixes.yaml`): `"Whenever {SELF} or another permanent is turned face up, "` -> `event: :turned_face_up, filter: {:predicate, {:or, [:self, :permanent]}}`.
    10. `as_turned_face_up_counters_plural` (`abilities.yaml`): `"As {SELF} is turned face up, put {count:plural_number} {counter:counter_kind} counters on it."` -> `%{kind: :replacement, event: :turned_face_up, applies_to: :self, replace_with: {:add_counters, "$counter", "$count"}}`.
- **Where it plugs in:**
  - **Layer 1 face-down characteristics & copiable values (`Preme.Layers`, `Preme.Characteristics`, `Preme.Tokens`, CR 708.2, CR 707.2, CR 201.2a):**
    - In both `fast_characteristics/1` and `init_entry/1`: whenever `obj.face_down? == true` and `obj.zone in [:stack, :battlefield]`, replace Layer 1 base characteristics with CR 708.2 values: `name: ""`, `names: []` (nameless! Never shares a name with any other object including another face-down creature per CR 201.2a!), `mana_cost: nil`, `mana_value: 0`, `supertypes: []`, `types: [:creature]`, `subtypes: []`, `colors: []`, `power: 2`, `toughness: 2`, `loyalty: nil`, `abilities: []`, `keywords: MapSet.new()` (plus `ward {2}` for `face_down_kind == :disguise` in Block 12).
    - Layers 2–7 run normally on top of Layer 1 so counters, Auras, pumps, control changes, and `lose_all_abilities` apply while face down and persist across turning face up (CR 708.8).
    - **Copying a face-down permanent (`Tokens.copy_card_def/2`, `Layers.copiable_values/2`):** copies the Layer 1 face-down copiable values (2/2 colorless nameless Creature with no abilities, or with `ward {2}` for disguise) onto a **face-up** copy (`face_down?: false, face_down_kind: nil`) that has no morph ability and does not change if the original is later turned face up (CR 707.2, CR 708.2)!
  - **Casting face down (`Preme.Stack`, `Preme.LegalActions`, CR 702.37a–d, 708.3–708.4):**
    - Accept `using: :morph | :megamorph` on `{:cast_spell, oid, opts}` when the card's face-up characteristics include a matching `:morph` (`:morph` / `:megamorph`) ability.
    - Turn the card face down (`face_down?: true, face_down_kind: :morph | :megamorph`) **before** evaluating castability, permissions, timing, and cost (CR 702.37c / CR 708.4): so *Vizier of the Menagerie* CAN cast a noncreature morph card (like *Zoetic Cavern*, a Land!) face down as a creature spell from the top of your library; alternative cost is `{3}` (forbidding *Omniscience* / other alternative costs and face-up-only reductions, while applying creature-spell/global cost modifiers); sorcery timing unless `:flash` is granted; zero targets; `mana_value: 0`; enters `:battlefield` face down with NO face-up ETB triggers or ETB replacements (CR 708.3).
  - **Turning face up special action (`Preme.Engine`, `Preme.Stack`, `Preme.LegalActions`, CR 116.2b, 702.37e, 708.7–708.8, 708.11):**
    - `{:special_action, oid, :turn_face_up, opts}`: requires `priority_player_id == player_id`, `obj.zone == :battlefield`, `obj.face_down? == true`, and effective `controller_id == player_id`. Does NOT use the stack (cannot be responded to, allowed even during combat, with spells on stack, or under split second!), clears `passed_priority`, runs SBAs/triggers, and retains priority!
    - **Face-up ability check (CR 702.37e):** Evaluate `Layers.evaluate_object` on a hypothetical state with `%{obj | face_down?: false, face_down_kind: nil}` to find what `:morph` (or `:disguise`) ability `oid` would have if face up (honoring `lose_all_abilities` such as *Eaten by Piranhas* / *Witness Protection* — if none exists, reject with `{:error, :no_turn_face_up_ability}`!).
    - Compute turn-face-up cost (adding `rules.morph_cost_increases` to `:morph`/`:megamorph` mana costs only!), lock that cost, check non-mana resources after the mana window or immediately if no mana is required (CR 116.2b, 601.2f–h, 702.37e), and pause for `:pay_mana` / `:pay_cost_objects` if needed (with CR 734.1 cancel rollback; supporting mana, `pay_life`, `discard`, `sacrifice`, `reveal_from_hand`, `return_to_hand`), then execute atomically via `EventPipeline.apply_all_and_continue/4`:
      - Submit `%Events.TurnedFaceUp{object_id: oid, player_id: player_id, method: method}` together with explicit `%Events.AddCounter{object_id: oid, kind: "+1/+1", amount: 1, by_player_id: player_id, from_effect?: true}` (when `method == :megamorph`, CR 702.37b) and any `%Events.AddCounter{from_effect?: true}` from `"As {SELF} is turned face up"` replacements (`as_turned_face_up_counters_plural`, CR 708.11) in the **same** `EventPipeline` batch so **Stage 1 (`Preme.Replacements`)** applies counter-modifying replacements (*Doubling Season*, *Hardened Scales*, *Solemnity*, CR 614.16 — avoiding PIE finding #20!) before Stage 2 simultaneously clears `face_down?: false, face_down_kind: nil` and places counters before SBAs check, and Stage 3 (`Preme.Triggers`) evaluates `:turned_face_up` triggers against `after_state` (post-turn-face-up characteristics: e.g., *Zoetic Cavern* turning face up is a Land, triggering *Unblinking Bleb*'s permanent trigger and NOT *Pine Walker*'s creature trigger; NEVER triggering `:enters_battlefield` per CR 708.8!).
  - **Hidden information (D13, CR 708.5, 708.9):**
    - `Projection.visible_to_with_rules/3`: for `obj.face_down? == true` on `:stack` or `:battlefield`, return `[effective_controller_id]` (follows control changes like *Confiscate* — controller, NOT owner!).
    - `Projection.for_player` & `Projection.Events`: redact face-up identity of face-down spells/permanents from non-controllers and spectators (exposing only Layer 1 face-down characteristics, `face_down?: true`, `name: nil`).
    - CR 708.9 reveal (D17 N-player): in `EventPipeline`, emit `%Events.CardsShown{entity_ids: [...], viewers: state.turn_order, reason: :face_down_reveal}` on any `MoveZone` where `old_obj.face_down? == true` and `(from == :battlefield and to != :battlefield)` or `(from == :stack and to != :battlefield)`, inside `apply_departure_cleanup` **before** `cease_objects` (covering both `PlayerLost` and `PlayerConceded` in N-player games!), and inside `execute(%Events.GameEnded{})` for all remaining face-down spells/permanents! (Keep reveal emission out of `Engine.concede`; do NOT fire `:turned_face_up` on reveal or zone leave; do NOT reveal *Curator of Destinies* face-down piles put into hand.)
- **CR rules:** CR 116.2b, CR 201.2a, CR 702.37a–g, CR 707.2, CR 708.1–708.11.

---

### 30.12 Block 12 — Disguise (`kw:disguise`, CR 116.2b, 702.168a–f, 708.2, 708.5, 708.8, 708.9, 708.11)

- **State, Actions, Events & Replacements:**
  - Add `:disguise` ability kind (`%{kind: :disguise, cost: ManaCost.normalized()}`) to `Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Templates.Loader`, and `Preme.Characteristics`.
- **Templates (1 — `face-down-1`):**
  1. `disguise_ability` (`abilities.yaml`): `"Disguise {cost:cycling_mana_cost}"` -> `%{kind: :disguise, cost: "$cost"}` (reusing `:cycling_mana_cost` for hybrid disguise costs like `{R/W}{R/W}` and Block 11's turned-face-up trigger/replacement templates!).
- **Where it plugs in:**
  - Plugs directly into Block 11's CR 708 face-down subsystem (`Preme.Stack`, `Preme.Engine`, `Preme.Layers`, `Preme.Characteristics`, `Preme.Projection`, `Preme.Tokens`) with two CR 702.168 specifics:
    1. `using: :disguise` sets `face_down?: true, face_down_kind: :disguise` (cost `{3}`). In Layer 1 (`fast_characteristics/1`, `init_entry/1`, `copiable_values/2`), `face_down_kind == :disguise` includes `%{id: :disguise_ward, line: 1, kind: :keyword, keywords: [{:ward, [{:mana, %{generic: 2}}]}]}` in `copiable_values.abilities` (generating `keywords: MapSet.new([{:ward, [{:mana, %{generic: 2}}]}])` plus the synthesized Ward trigger!) — so a face-up copy (`face_down?: false, face_down_kind: nil`) built from `copiable_values` retains `ward {2}` per CR 702.168b / CR 708.2, Layer 6 `lose_all_abilities` removes it cleanly, and turning face up reverts to printed abilities without `ward {2}`!
    2. `{:special_action, oid, :turn_face_up, opts}` reads the face-up `:disguise` cost (CR 702.168d — explicitly unaffected by *Exiled Doomsayer*'s `morph_cost_increases`!), pays hybrid/colored/generic mana, clears `face_down?`/`face_down_kind`, applies any `as_turned_face_up` replacement (*Bubble Smuggler*), and emits `%Events.TurnedFaceUp{method: :disguise}`.
- **CR rules:** CR 116.2b, CR 702.168a–f, CR 707.2, CR 708.2, CR 708.5, CR 708.8, CR 708.9, CR 708.11.

---

### 30.13 Block 13 — Madness (`kw:madness`, CR 702.35a–c, 400.7, 400.7k, 514.3a, 601.2b, 601.2f–h, 608.2g)

- **State, Actions, Events & Replacements:**
  - Add `:madness` ability kind (`%{kind: :madness, cost: ManaCost.normalized() | :mana_cost}`) to `Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Templates.Loader`, and `Preme.Characteristics`, plus Layer 6 off-battlefield static grant `{:layer6, {:grant_madness_equal_mana_cost}}` for *Falkenrath Gorger* (evaluates on cards owned by controller in non-battlefield zones — ensure `Layers.collect_active_object_ids/1` includes `{:hand, ctrl}` cards when such a static is active!).
  - Add `madness_graveyard_links: %{optional(GameObject.object_id()) => GameObject.object_id()}` on `%Preme.GameState{}` (pruned at cleanup alongside LKI) for CR 400.7k / CR 702.35c tracking.
  - Extend `Preme.Engine` `cast_action_opts.using` with `:madness`.
- **Templates (3 — `madness-and-adventure-1`):**
  1. `madness_ability` (`abilities.yaml`): `"Madness {cost:cycling_mana_cost}"` -> `%{kind: :madness, cost: "$cost"}`.
  2. `trigger_you_discard_if_madness` (`prefixes.yaml`): `"Whenever you discard a card, if it has madness, "` -> `event: :discards_card, filter: :controller, condition: {:matches, :triggering_object, {:keyword, :madness}}` (checking LKI/discarded card's effective characteristics!).
  3. `static_subtype_cards_off_bf_have_madness` (`abilities.yaml`): `[grant by creature type and zone {st:creature_type}]` -> `:static` (`filter: {:and, [:card, {:owner, :you}, {:type, :creature}, {:subtype, "$st"}, {:not, {:in_zone, :battlefield}}]}, modifications: [{:layer6, :grant_madness_equal_mana_cost}]`).
- **Where it plugs in:**
  - **Mandatory discard-to-exile replacement (`Preme.Replacements.own_candidates/3`, CR 702.35a, CR 616.1):**
    - Keep `Replacements.lower(%Events.DiscardCard{})` lowering to `%Events.MoveZone{to: {:graveyard, pid}, discard?: true}`, and register Madness as a `:zone_move` candidate in `Replacements.own_candidates/3` whenever `ev.discard? == true` and the card's effective characteristics in `{:hand, pid}` include `%{kind: :madness, cost: raw_cost}` (resolving `:mana_cost` to `chars.mana_cost`; if `nil` mana cost, still exiles via madness replacement and is uncastable!), competing cleanly under CR 616.1 with *Rest in Peace* or other discard replacements! When applied, it redirects the move to `:exile` with `reason: :madness_exile` (recording `madness_cost`).
    - The `%Events.DiscardCard{}` event STILL executes as a discard (so *Anje Falkenrath* and *Tinybones, Bauble Burglar* still trigger, spell/ability discard costs are satisfied, and cleanup hand-size discard works!).
  - **Madness triggered ability (`Preme.Triggers`, CR 702.35a, CR 514.3a):**
    - When `%Events.MoveZone{to: :exile, reason: :madness_exile, object_id: old_hand_oid, new_object_id: exiled_oid}` executes, queue the synthesized madness trigger (`source_object_id: exiled_oid, source_zone: :exile, controller_id: owner_id, line: nil, effect: {:madness_trigger, exiled_oid, old_hand_oid, madness_cost}`).
    - Discarding a madness card during `:cleanup` queues this trigger, which causes `SBA` / `Turn` to grant priority and set `extra_cleanup?: true` automatically via the existing CR 514.3a loop!
  - **Madness trigger resolution & CR 400.7k (`Preme.Effects.VM`, `Preme.IR.Eval`):**
    - If `exiled_oid` is no longer live in `:exile` (e.g., moved by *Pull from Eternity*), do nothing (CR 400.7).
    - Otherwise **always** emit `:choose_cast_from_exile` (`any_number?: false`, `allowed_using: [:madness]`) while `exiled_oid` is live in `:exile` (never pre-filtering on mana affordability, so scenarios can test `choices.<p>.illegal.casts` + `casts: []` on an unpayable madness cost without unused-answer failures; `StepExecutor` auto-answers `:done` only when `casts` is omitted and zero legal casts exist). Also update `VM.prompt_cast_from_exile` to keep multi-face cards (`adventure`/`modal_dfc`/`split`) that have at least one non-land castable face (such as Land // Adventure *Lindblum*).
      - If cast: `Stack.cast_spell_during_resolution/5` casts it with `using: :madness` (paying `madness_cost` as an alternative cost under CR 601.2b / 601.2f–h, ignoring sorcery/creature timing per CR 608.2g, applying taxes/reductions, keeping printed `mana_value`, and supporting `convoke`/`improvise`/`delve`/`pay`/`extra` on `casts`!).
      - If declined (`casts: []` / `:done`): move `exiled_oid` to `{:graveyard, owner_id}` via `%Events.MoveZone{to: {:graveyard, owner_id}, reason: :madness_decline}` -> `gy_oid`, and record `madness_graveyard_links[old_hand_oid] = gy_oid` and `madness_graveyard_links[exiled_oid] = gy_oid`!
    - **CR 400.7k lookup (`Preme.IR.Eval` / `Preme.Effects.VM`):** When a discard trigger (*Tinybones, Bauble Burglar*) resolves and tries to find the discarded card (`triggering_object` / `moved_object_id`) in a graveyard: if `exiled_oid` is still in `:exile`, it is NOT in a graveyard (so *Tinybones* resolving BEFORE madness misses it!); once madness declines and moves it to `{:graveyard, owner_id}`, `madness_graveyard_links` resolves the discarded reference to `gy_oid` in `{:graveyard, owner_id}` (so *Tinybones* resolving AFTER declined madness finds and exiles it with a stash counter per CR 702.35c / CR 400.7k!).
- **CR rules:** CR 702.35a–c, CR 400.7, CR 400.7k, CR 514.3a, CR 601.2b, CR 601.2f–h, CR 608.2g.

---

### 30.14 Block 14 — Suspend (`kw:suspend`, CR 116.2f, 601.2b, 601.2f–h, 603.4, 608.2n, 702.62a–d)

- **State, Actions, Events & Replacements:**
  - Add `:suspend` ability kind (`%{kind: :suspend, count: pos_integer() | :x_nonzero, cost: ManaCost.normalized()}`) to `Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Templates.Loader`, and `Preme.Characteristics`.
  - Add `ContinuousEffect` duration `{:until_control_changes, Player.id()}` (validated in `GameState.from_binary/1`) for CR 702.62a's `"it gains haste until you lose control of the spell or the permanent it becomes"`.
  - Add `:time_counter_removed` and `:last_time_counter_removed` trigger events (with `source_zones: [:exile]`) and `:is_suspended` condition (`Characteristics.suspended?(obj, chars)`) to `Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Templates.Loader`, `Preme.IR.Eval`, and `Preme.Triggers`.
  - Use Block 11's `{:special_action, oid, :suspend, opts}` action (`opts` carrying `x: pos_integer()` for `Suspend X`).
- **Templates & Slots (5 — `suspend-1` + `:x_mana_cost` slot):**
  - New slot `:x_mana_cost` in `Preme.Templates.Slots`: valid `ManaCost.parse/1` cost with `x_count >= 1` (`{X}{3}{U}`, `{X}{W}{W}`, etc.).
  - 5 templates:
    1. `suspend_ability` (`abilities.yaml`): `"Suspend {n:pos_number}—{cost:cycling_mana_cost}"` -> `%{kind: :suspend, count: "$n", cost: "$cost"}`.
    2. `suspend_x_nonzero_ability` (`abilities.yaml`): `"Suspend X—{cost:x_mana_cost}. X can't be 0."` -> `%{kind: :suspend, count: :x_nonzero, cost: "$cost"}`.
    3. `exile_self_with_counters_plural` (`clauses.yaml`): `"Exile {SELF} with {count:plural_number} {counter:counter_kind} counters on it."` -> `{:move_zone, :self, :exile, %{counters: [{"$counter", "$count"}]}}` (used by *Reality Strobe*, *Inspiring Refrain*, *Arc Blade*, *Festering March*, *Cyclical Evolution*).
    4. `trigger_self_time_counter_removed_exiled` (`prefixes.yaml`): `"Whenever a time counter is removed from {SELF} while it's exiled, "` -> `event: :time_counter_removed, filter: :self, source_zones: [:exile]`.
    5. `trigger_self_last_time_counter_removed_exiled` (`prefixes.yaml`): `"When the last time counter is removed from {SELF} while it's exiled, "` -> `event: :last_time_counter_removed, filter: :self, source_zones: [:exile]`.
- **Where it plugs in:**
  - **Suspending from hand (`Preme.Engine`, `Preme.Stack`, `Preme.LegalActions`, CR 116.2f, 702.62a, 702.62c):**
    - `{:special_action, oid, :suspend, opts}` requires `priority_player_id == player_id`, `obj.zone == {:hand, player_id}`, a `:suspend` ability on `chars`, and that `player_id` **could begin to cast `oid` by putting it onto `:stack`** (`SpecialActions.suspend_timing_ok?/7`: `:instant in chars.types`, `:flash in chars.keywords`, sorcery timing, `Characteristics.self_conditional_flash_met?/5` per CR 601.3d, external `RuleEffects.conditional_flash`, `:conditional_flash_sacrifice`, or `:conditional_flash_cost`; obeying casting prohibitions like *Rule of Law* / *Teferi*, while ALLOWING no-mana-cost cards like *Lotus Bloom* / *Ancestral Vision* / *Wheel of Fate*!).
    - For `count == :x_nonzero`, require `x >= 1` (rejecting `x == 0` or missing `x`); substitute `x` into `cost`.
    - Pause at `:pay_mana` if cost is non-zero (supporting CR 734.1 rollback), then move `oid` directly to `:exile` face up via `%Events.MoveZone{to: :exile, enters_with_counters: %{"time" => count}, reason: :suspend}` without using the stack (never emitting `CastSpell` or firing cast triggers!), run SBAs, and retain priority.
  - **Exile-zone Suspend triggers (`Preme.Triggers`, CR 702.62a–b):**
    - `Characteristics.suspended?(obj, chars)` is `obj.zone == :exile and Enum.any?(chars.abilities, &(&1.kind == :suspend)) and Map.get(obj.counters, "time", 0) > 0`.
    - Synthesize Suspend's two exile triggers on any card with `:suspend`:
      1. Upkeep trigger: `event: {:step_begins, :upkeep}, filter: :owner, source_zones: [:exile], condition: :is_suspended` (intervening-`if` CR 603.4!) -> `{:modify_counters, :remove, :self, "time", 1}`.
      2. Last-time-counter cast trigger: `event: :last_time_counter_removed, filter: :self, source_zones: [:exile]` -> `{:suspend_cast_trigger, :self}`.
    - On `%Events.RemoveCounter{object_id: oid, kind: "time"}` where `before_obj.zone == :exile` and `after_obj.zone == :exile` and `before_time > 0`:
      - Emit `:time_counter_removed` matches (firing *Aeon Chronicler* / *Dinosaurs on a Spaceship* once per counter removed);
      - If `after_time == 0`, ALSO emit `:last_time_counter_removed` matches (firing both Suspend's cast trigger and *Riftmarked Knight* simultaneously, ordered by owner via `:order_triggers` so *Aeon Chronicler*'s draw trigger can be ordered above or below the cast trigger!).
  - **Last-time-counter optional cast & permanent control-loss haste (`Preme.Effects.VM`, `Preme.Layers`, `Preme.EventPipeline`):**
    - **Optional under 2026 CR 702.62a:** Always emit `:choose_cast_from_exile` (`any_number?: false`) while `oid` is live in `:exile` (so scenarios can test `illegal.casts` + `casts: []` on unpayable mandatory costs/taxes; `StepExecutor` auto-answers `:done` only when `casts` is omitted and zero legal casts exist) to cast `oid` without paying its mana cost (`using: :without_paying` — ignoring sorcery timing, requiring legal targets and mandatory additional costs/taxes, forbidding other alternative costs, forcing `X = 0` for `{X}` in mana cost) OR decline (`casts: []`), leaving the card exiled if declined or uncastable.
    - When a creature spell is cast this way, attach `suspend_haste_controller: caster_id` on `stack_data` and register a `%ContinuousEffect{duration: {:until_control_changes, caster_id}, affected_object_ids: MapSet.new([stack_oid]), modifications: [{:layer6, {:grant_keyword, :haste}}]}` (migrating `affected_object_ids` from `stack_oid` to `bf_oid` on resolution ONLY if `spell.controller_id == caster_id`, and **deleting** the effect immediately on `%Events.ControlChanged{object_id: oid, to: new_ctrl}` whenever `new_ctrl != caster_id` — so a stolen spell enters without haste and a stolen creature loses haste permanently even if later returned!).
  - **Self-resuspending spells (`exile_self_with_counters_plural`):** Executing `{:move_zone, :self, :exile, %{counters: [{"time", n}]}}` during spell resolution moves the spell from `:stack` to `:exile` with `n` `"time"` counters, so `Stack.finish_resolve_spell/3` sees it already left `:stack` and does not put it into the graveyard (while countered or fizzled spells never run their effect and go to graveyard normally!).
- **CR rules:** CR 116.2f, CR 601.2b, CR 601.2f–h, CR 603.4, CR 608.2n, CR 702.62a–d.

---

### 30.15 Block 15 — Foretell (`kw:foretell`, CR 116.2h, 601.2b, 601.2f–h, 702.143a–f)

- **State, Actions, Events & Replacements:**
  - Add `:foretell` ability kind (`%{kind: :foretell, cost: ManaCost.normalized()}`) to `Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Templates.Loader`, and `Preme.Characteristics`.
  - Add `foretold_turn: non_neg_integer() | nil` and `foretold_cost: ManaCost.normalized() | nil` on `%Preme.GameObject{}` and `%Events.MoveZone{}` (preserved only in `:exile`, cleared on zone change per CR 400.7), plus `was_foretold?: boolean()` and `cast_from_zone: atom() | nil` on `stack_data` (CR 702.143c).
  - Add `foretell_cost_reductions: %{optional(Player.id()) => [ManaCost.normalized()]}` and `foretell_any_turn: MapSet.t(Player.id())` to `%Preme.RuleEffects{}` (for *Cosmos Charger*).
  - Add `:was_foretold?` and `{:cast_from_zone, :exile}` conditions to `Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Templates.Loader`, and `Preme.IR.Eval`.
  - Extend `Preme.Engine` `cast_action_opts.using` with `:foretell`, and use Block 11's `{:special_action, oid, :foretell, opts}`.
- **Templates (4 — `foretell-and-plot-1`):**
  1. `foretell_ability` (`abilities.yaml`): `"Foretell {cost:cycling_mana_cost}"` -> `%{kind: :foretell, cost: "$cost"}`.
  2. `if_self_was_foretold_clause` (`clauses.yaml`): `"<destroy a creature target> If {SELF} was foretold, scry {amount:pos_number}."` -> `{:seq, [{:destroy, {:slot, :t1}}, {:if, :was_foretold?, {:scry, :controller, "$amount"}, nil}]}`.
  3. `deal_damage_each_opponent_and_creatures_exile` (`clauses.yaml`): `"{SELF} deals {base:pos_number} damage to each opponent and each creature they control. If {SELF} was cast from exile, it deals {alt:pos_number} damage to each opponent and each creature they control instead."` -> `{:deal_damage, {:union, [:each_opponent, {:objects_in, :battlefield, {:and, [:permanent, {:type, :creature}, {:controller, :opponent}]}}]}, {:if, {:cast_from_zone, :exile}, "$alt", "$base"}}`.
  4. `static_foretell_cost_reduction_any_turn` (`abilities.yaml`): `"Foretelling cards from your hand costs {cost:mana_cost} less and can be done on any player's turn."` -> `:static` (`modifications: [{:rule, {:foretell_cost_reduction, "$cost"}}, {:rule, :foretell_any_turn}]`).
- **Where it plugs in:**
  - **Foretelling special action (`Preme.Engine`, `Preme.LegalActions`, CR 116.2h, 702.143a–b):**
    - `{:special_action, oid, :foretell, opts}` requires `priority_player_id == player_id`, `obj.zone == {:hand, player_id}`, a `:foretell` ability on `chars`, and `(state.active_player_id == player_id or RuleEffects.can_foretell_any_turn?(rules, player_id))` (allowed with spells on stack!).
    - Cost is `{2}` reduced by `RuleEffects.apply_foretell_cost_reductions(rules, player_id, %{generic: 2})` (floored at `{0}`, so *Cosmos Charger* reduces `{2}` -> `{1}`!).
    - Pause at `:pay_mana` if cost `> {0}` (CR 734.1 rollback), then exile face down via `%Events.MoveZone{to: :exile, face_down?: true, face_down_kind: :foretold, foretold_turn: state.turn_number, foretold_cost: foretell_cost, reason: :foretell}` without using the stack, run SBAs, and retain priority.
  - **Later-turn casting (`Preme.Stack`, `Preme.LegalActions`, CR 702.143a, 702.143c):**
    - Allow `{:cast_spell, oid, %{using: :foretell}}` from `:exile` ONLY when `obj.foretold_turn != nil`, `state.turn_number > obj.foretold_turn` (strictly a later turn — including opponent's turn for instants/flash!), and `player_id == obj.owner_id`.
    - Evaluate card-type timing, targets, and face-up characteristics (using `obj.base` / face-up values as it moves to `:stack` face up!), pay `obj.foretold_cost` as an alternative cost (forbidding other alternative costs; applying taxes, reductions, kicker, mandatory additional costs; keeping printed `mana_value`), and record `was_foretold?: true` and `cast_from_zone: :exile` on `stack_data` (CR 702.143c: also stamp `was_foretold?: obj.foretold_turn != nil` and `cast_from_zone: Zones.zone_kind(from_zone)` for ANY cast from `:exile`!).
  - **Hidden information (D13, CR 702.143a, 702.143f):**
    - `Projection.visible_to_with_rules/3`: for `%GameObject{zone: :exile, face_down?: true, face_down_kind: :foretold, owner_id: owner_id}`, return `[owner_id]` (while generic face-down exile keeps returning `[]`!).
    - `Projection.for_player` & `Projection.Events`: non-owners see a nameless face-down exiled card (`face_down?: true, name: nil`, blank CR 406.3a characteristics); owner sees it as face down with its hidden identity.
    - CR 702.143f reveal (D17 N-player): inside `EventPipeline`'s `apply_departure_cleanup` (before `cease_objects`, covering both `PlayerLost` and `PlayerConceded`) and inside `execute(%Events.GameEnded{})`, emit `%Events.CardsShown{entity_ids: [...], viewers: state.turn_order, reason: :foretold_reveal}` for all face-down foretold cards owned by the leaving player / all players!
- **CR rules:** CR 116.2h, CR 406.3, CR 406.3a, CR 601.2b, CR 601.2f–h, CR 702.143a–f.

---

### 30.16 Block 16 — Plot (`kw:plot`, CR 116.2k, 107.3b, 118.9a, 400.7, 601.2b, 601.2f–h, 702.170a–f)

- **State, Actions, Events & Replacements:**
  - Add `:plot` ability kind (`%{kind: :plot, cost: ManaCost.normalized()}`) to `Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Templates.Loader`, and `Preme.Characteristics`.
  - Add `plotted_turn: non_neg_integer() | nil` on `%Preme.GameObject{}` and `%Events.MoveZone{}` (preserved only in `:exile`, cleared on leaving `:exile` per CR 400.7).
  - Add `%Events.BecamePlotted{object_id, player_id}` to `Preme.Events` and `:became_plotted` trigger event (`source_zones: [:exile]`) to `Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Templates.Loader`, and `Preme.Triggers`.
  - Extend `Preme.Engine` `cast_action_opts.using` with `:plot`, and use Block 11's `{:special_action, oid, :plot, opts}`.
- **Templates (2 — `foretell-and-plot-1`):**
  1. `plot_ability` (`abilities.yaml`): `"Plot {cost:cycling_mana_cost}"` -> `%{kind: :plot, cost: "$cost"}`.
  2. `trigger_self_becomes_plotted` (`prefixes.yaml`): `"When {SELF} becomes plotted, "` -> `event: :became_plotted, filter: :self, source_zones: [:exile]`.
- **Where it plugs in:**
  - **Plotting special action (`Preme.Engine`, `Preme.LegalActions`, CR 116.2k, 702.170a–b):**
    - `{:special_action, oid, :plot, opts}` requires `priority_player_id == player_id`, `obj.zone == {:hand, player_id}`, a `:plot` ability on `chars`, AND `Turn.sorcery_timing_check(state, player_id)` (active player's main phase with empty stack — even for Instants or cards with `:flash`!).
    - Pause at `:pay_mana` if plot cost is non-zero (CR 734.1 rollback), then execute `%Events.MoveZone{to: :exile, face_down?: false, plotted_turn: state.turn_number, reason: :plot}` — from inside `EventPipeline.execute(%Events.MoveZone{to: :exile, reason: :plot})`, after allocating `new_exile_oid`, emit `%Events.BecamePlotted{object_id: new_exile_oid, player_id: player_id}` in the same batch without using the stack (never emitting `CastSpell`!), triggering `When {SELF} becomes plotted` (*Aloe Alchemist*, *Longhorn Sharpshooter*) from `:exile` onto the stack during the subsequent SBA/trigger flush, and retaining priority!
  - **Later-turn casting (`Preme.Stack`, `Preme.LegalActions`, CR 702.170d):**
    - Allow `{:cast_spell, oid, %{using: :plot}}` from `:exile` ONLY when `obj.plotted_turn != nil`, `state.turn_number > obj.plotted_turn`, `player_id == obj.owner_id`, AND `Turn.sorcery_timing_check(state, player_id)` (strictly sorcery speed even for Instants or cards with `:flash`!).
    - Casts without paying its mana cost as an alternative cost (CR 118.9a: forbids other alternative costs; `X = 0` for `{X}` in mana cost per CR 107.3b; taxes, kicker, and mandatory additional costs still apply; printed `mana_value` unchanged; fires cast triggers normally!). Leaving `:exile` clears `plotted_turn: nil` (CR 400.7).
- **CR rules:** CR 116.2k, CR 107.3b, CR 118.9a, CR 400.7, CR 601.2b, CR 601.2f–h, CR 702.170a–f.

---

### 30.17 Five Engine Fixes (Item 4)

Each fixed at its root with a dedicated unit test:

1. **The world rule (CR 704.5k, ruling `1552ddd5`):**
   - **Root cause:** `Preme.CardLoader` and `Preme.Characteristics` already represent `:world` in `supertypes`, and `Preme.EventPipeline.stamp_move_batch_id/3` already stamps a shared `move_batch_id` (sourced from `state.counters.next_timestamp` at the start of each simultaneous batch) on simultaneously entering `MoveZone` permanents, but `Preme.SBA` has no CR 704.5k check.
   - **Fix:**
     - Extend `EventPipeline.stamp_move_batch_id/3` to also stamp `move_batch_id: batch_id` on tokens created by `%Events.CreateToken{object_ids: oids}` so simultaneous world tokens tie properly too.
     - Add `detect_world_rule/3` in `Preme.SBA.detect/1`: collect all `:battlefield` permanents with `:world in chars.supertypes`. When `length(worlds) >= 2`, compute each permanent's world-acquired time key (`obj.move_batch_id || obj.timestamp`, monotonic across turns/batches and equal for simultaneous entries!). Find `max_key`; if strictly one permanent has `max_key`, add all older world permanents to `put_in_graveyard` (`{oid, obj.owner_id, :world_rule}`); if 2+ tie at `max_key`, add **all** world permanents to `put_in_graveyard` (`{oid, obj.owner_id, :world_rule}`). Runs without player choice, across all controllers (D17 N-player), bypassing `:indestructible`, in the same simultaneous SBA batch (CR 704.3 / CR 704.8).
   - **Fixes:** `oracle/scenarios/core/state-based-actions.yaml#world-rule-replaces-older-and-clears-simultaneous-world-permanents`.

2. **`"+X/+X where X is its power"` negative-value floor (CR 107.1b):**
   - **Root cause:** `templates/clauses.yaml` `modify_pt_dynamic_where_x` (`line 2025`) expands via `Preme.Templates.Loader` `{:expand_signed_x_pt, pt_ref, val_expr}` (`loader.ex:1186`) without flooring values that can be negative, so negative power shrinks the target instead of giving `+0/+0` (CR 107.1b's *Chameleon Colossus* example).
   - **Fix:** In `Loader.expand_signed_x_pt` (`loader.ex:1186`), wrap `val_expr` in `{:max, val_expr, 0}` via `maybe_floor_signed_x_val/1` **only when `val_expr` can evaluate to a negative number** (`{:object_stat, stat, _}`, `{:max_stat, stat, _}`, `{:sum_stat, stat, _}`, `{:lki_stat, stat, _}`, `{:sum_moved_stat, _, stat}` for `stat in [:power, :toughness]`, `{:life_total, _}`, `{:sub, _, _}`, `{:neg, _}`, recursive `{:if, _, then_expr, else_expr}`, or compound arithmetic containing a possibly-negative sub-expression). Provably non-negative expressions (`{:count, _}`, `{:distinct_count, _}`, `{:object_stat, {:counters, _}, _}`, `{:object_stat, :mana_value, _}`, non-negative integers, `{:max, _, 0}`) remain **completely untouched**, preserving exact IR fingerprints for Tier 1 files (*Basilisk Gate*, *Inner Calm, Outer Strength*, *Jazal Goldmane*, *Sokenzan Spellblade*) while fixing *Auriok Bladewarden*, *War Machine, Legacy of Iron*, *Brambleguard Captain*, *Hemosymbic Mite*, *Picard, Leading by Example*, *Syr Faren, the Hengehammer*, and *Tuya Bearclaw*.

3. **Anaphoric `"it"` after a named triggering object (`"Tap that creature and it doesn't untap..."`, CR 608.2c):**
   - **Root cause:** In `Preme.Templates.Matcher.resolve_contextual_object_anaphora/4` (`matcher.ex:3332`), when Clause 1 explicitly names `:triggering_object` (e.g., `"tap that creature"` -> `prior_trig? == true, prior_self? == false`) under a `trigger_filter: :self` combat trigger (`"Whenever {SELF} deals combat damage to a creature, ..."`), `self_anaphora?(:it, m_ctx, false, false)` ran **before** checking `prior_trig?`, saw `m_ctx.trigger_filter == :self`, and misbound `"it"` in Clause 2 to `:self` instead of `:triggering_object`! (Meanwhile, *Quiet Contemplation*'s `[tap opposing creature and skip untap]` has a single preceding object `TargetSpec`, routed through `resolve_single_object_anaphora/5` to `{:slot, :t1}`, which we also verify with a unit test.)
   - **Fix:** In `Matcher.resolve_contextual_object_anaphora/4`, add an explicit clause directly after the `prior_self? and prior_trig?` ambiguity guard and **before** `self_anaphora?`: whenever `pron == :it and prior_trig? and not prior_self? and not introduced_obj?`, resolve `{:ok, :triggering_object}` (general rule: after a prior clause has named `:triggering_object` and not `:self`, a subsequent `"it"` refers to that named object rather than falling back to the trigger prefix's `:self`!). Fixes *Kashi-Tribe Elite*, *Kashi-Tribe Reaver*, *Kashi-Tribe Warriors*, *Matsu-Tribe Birdstalker*, and *Orochi Ranger* (and any other card with the same structure).

4. **`docs/TEMPLATES.md` `-1/-1` counter documentation:**
   - Update the stale `"-1/-1"` rejection notes in `docs/TEMPLATES.md` (slot table near line 113, and §20.3 near lines 1122, 1204, 1219, 1247) so the documentation accurately reflects Batch S's CR 704.5q implementation.

5. **Pending row for *Bishop of Binding*:**
   - Add `oracle/scenarios/core/station.yaml#exiled-station-card-has-no-power-for-effects-reading-exiled-power\tcard Bishop of Binding` to `baselines/oracle_pending.tsv`.

---

### 30.18 Oracle Adapter Updates (`oracle/docs/SCENARIOS.md` 2026-12-05 Format Round & Post-Planner Additions)

Update `Preme.Oracle.Preflight`, `Preme.Oracle.StepExecutor`, `Preme.Oracle.ChoicePool`, `Preme.Oracle.Expectations`, and `Preme.Oracle.Setup` to read every new key and **strictly refuse** any key or value the engine cannot honor:

1. **`face` on `cast`, `casts`, and `play_land` (map form `{ card, face }`):**
   - Accept integer `1 | 2` (default `1`) on `cast`, `casts`, and `play_land: { card, face }` (keeping string `play_land: label` working as `face: 1`).
   - Accept `face: [1, 2]` (with per-face nested `targets: [[...], [...]]`) in `Preflight` and forward to `Engine` so scenarios testing illegal Fuse casts (`core/split-cards.yaml`, `core/cascade.yaml`, `core/flashback.yaml`) receive a clean `{:error, :fuse_not_supported}` refusal under `illegal`!
2. **`convoke`, `improvise`, `delve` on `cast` and `casts`:**
   - Translate label lists to `object_id`s and pass into the `:pay_mana` solver; where a convoke creature can pay either a color or `{1}` generic, `StepExecutor` / `PaymentPlanner` chooses the assignment (combined with `pay` / pool mana / automatic land tapping) that pays the total cost, failing an `illegal` step only when every legal assignment fails. Track `convoke`/`improvise`/`delve` as consumed ONLY when passed to `:pay_mana` — failing/rejecting if any non-empty helper list is unconsumed (e.g., when `{0}` total cost skips `:pay_mana` under `using: without_paying`), and never auto-populating helpers when omitted!
3. **`ability` (1-based) on `activate`:**
   - When a single Oracle `line` compiles to multiple activated abilities (e.g. `"Swampcycling {2}, mountaincycling {2}"`), pick the `ability`-th compiled activated ability on that line in printed order (default `1`; fail if out of range).
4. **`using` keyword names (`cast` and `casts`):**
   - Extend `@supported_cast_using` to `~w(flashback without_paying alternative bestow madness dash foretell plot morph megamorph disguise)`.
   - Honor `using` on `casts` entries both legally (e.g., `using: madness`) and under `illegal` (e.g., `using: flashback` refused during Etali / Suspend).
5. **`special` step (`{ card, action, pay, x }` + `choices`):**
   - Add `special` to `Preflight` and `StepExecutor` dispatching `{:special_action, oid, action_atom, opts}` for `action in ~w(suspend foretell plot turn_face_up)`, handling `pay`, `x`, and non-mana `turn_face_up` costs via `choices` (`discard`, `sacrifice`, `return`, `choose` for reveal-from-hand).
6. **`extra` on `cast` and `casts`:**
   - Accept list of snake-case keyword names (`~w(buyback)`); reject unsupported extra keywords rather than ignoring them, and pass duplicate entries (e.g., `[buyback, buyback]`) to the engine so `illegal` steps fail cleanly.
7. **`casts` payment keys:**
   - Extend `@supported_casts_entry_keys` with `face`, `extra`, `convoke`, `improvise`, `delve`, `pay` (matching `cast`).
8. **`new_targets: { each: [..] }`:**
   - In `ChoicePool` and `StepExecutor`, support `%{"each" => list}` by queuing one `new_targets` answer per copy in the exact order copies are created (resolving `core/storm.yaml`'s blocked scenario; enforcing that every entry is consumed with zero unused answers!).
9. **`may` as a list:**
   - In `ChoicePool` and `StepExecutor`, accept `may: [bool, ...]` as a FIFO queue of boolean answers consumed in the exact order `:confirm_may` prompts are asked (resolving `core/explore.yaml`'s blocked scenario; failing if any element is unused or a further prompt is unanswered!).
10. **`block` naming a list of attackers + blocker `damage` division:**
    - Accept `block: { guard: [a1, a2] }` alongside `block: { guard: a1 }` in `Preflight` and `StepExecutor`, normalizing to `%{blocker_oid => [attacker_oid, ...]}` and answering defending player's `:assign_combat_damage` prompts from `choices.<defender>.damage` (`{ guard: { a1: 2, a2: 1 } }`, including `illegal.damage`).
11. **`library_order` choice:**
    - Add `"library_order"` to `@supported_choice_keys`, accepting a label list `[a, b, c]` or `%{"top" => [...], "bottom" => [...]}` to answer `:order_library_cards` (auto-answering only when all cards are interchangeable or `length(cards) <= 1`).
12. **Expectations (`face_down`, `name: null`, `name: [A, B]`, new keywords):**
    - Add `"face_down"` (`boolean()`) to `@supported_object_expect_keys` and `Expectations`, comparing against `projected_obj.face_down?`.
    - Use `Map.fetch(expect, "name")` in `Preflight` and `Expectations` (never `Map.get`, which conflates explicit `null` with omitted!): `nil` (`name: null`) matches ONLY `projected_obj.name == nil` (nameless CR 708.2 objects); a list `name: [n1, n2]` matches ONLY off-stack split cards' `projected_obj.names` (CR 709.4a, exact pair); a single string matches ONLY single-named objects (explicitly rejecting a single string on an off-stack split card with two names!).
    - Map new keywords in `Expectations.keyword_to_string/1`: `:convoke`, `:improvise`, `:delve`, `:buyback`, `:dash`, `:morph`, `:megamorph`, `:disguise`, `:madness`, `:suspend`, `:foretell`, `:plot`.

---

### 30.19 Template Library, `ScenarioGate`, Projection, `LegalActions`, PIE Reference & Unit Test Plan

- **53 binding templates across 9 families** matching `oracle/scenarios/templates/*.yaml`:
  - `cost-helpers-1` (8): `keyword:convoke`, `static_spells_have_convoke`, `next_spell_has_convoke`, `self_enters_with_counters_for_each_convoked`, `put_counter_on_each_convoked`, `keyword:improvise`, `static_spells_have_improvise`, `keyword:delve`.
  - `face-down-1` (6): `morph_ability`, `morph_cost_ability`, `megamorph_ability`, `disguise_ability`, `static_morph_cost_increase`, `static_self_pt_for_each_face_down_creature`.
  - `face-down-triggers-1` (5): `trigger_self_turned_face_up`, `trigger_self_enters_or_turned_face_up`, `trigger_self_or_other_creature_turned_face_up`, `trigger_self_or_other_permanent_turned_face_up`, `as_turned_face_up_counters_plural`.
  - `madness-and-adventure-1` (6): `madness_ability`, `trigger_you_discard_if_madness`, `static_subtype_cards_off_bf_have_madness`, `cast_self_from_gy_as_adventure_next_turn`, `copy_it_new_targets`, `may_copy_it_new_targets`.
  - `suspend-1` (5): `suspend_ability`, `suspend_x_nonzero_ability`, `exile_self_with_counters_plural`, `trigger_self_time_counter_removed_exiled`, `trigger_self_last_time_counter_removed_exiled`.
  - `foretell-and-plot-1` (6): `foretell_ability`, `if_self_was_foretold_clause`, `deal_damage_each_opponent_and_creatures_exile`, `static_foretell_cost_reduction_any_turn`, `plot_ability`, `trigger_self_becomes_plotted`.
  - `buyback-and-dash-1` (5): `buyback_ability`, `buyback_cost_ability`, `static_buyback_cost_reduction`, `dash_ability`, `static_dash_cost_reduction`.
  - `multi-block-1` (7): `static_singular_block_additional_one`, `static_singular_block_additional_plural`, `static_singular_block_any_number`, `static_each_block_additional_one`, `block_additional_one_duration`, `block_any_number_duration`, `static_singular_pt_and_block_additional`.
  - `look-top-library-1` (5): `look_top_reorder_top`, `look_top_player_reorder_top`, `look_top_pick_rest_bottom_any`, `look_top_reveal_pick_rest_bottom_any`, `reveal_top_all_subtype_rest_bottom_any`.
- **`ScenarioGate` & `wave-proposed.yaml` hygiene:**
  - Add `:convoke`, `:improvise`, `:delve` to `templates/keywords.yaml` (auto-checked as `"keyword:<atom>"`); emit `"keyword:convoke"` / `"keyword:improvise"` / `"keyword:delve"` provenance tags where applicable. `ScenarioGate` passes with zero new exceptions in `baselines/template_scenario_exceptions.txt`.
  - Verify `mix preme.dry_run data/pass/wave-proposed.yaml --pool vintage` passes cleanly; check for any ambiguity with staged entries and narrow new templates if needed.
  - Regenerate `baselines/pool_coverage.tsv`: verify only added rows (~601 cards) plus the documented Item 4 IR changes (*modify_pt_dynamic_where_x* negative-capable cards and the 5 Kamigawa snakes), Foundations completely unchanged, every Tier 1 and Tier 2 fingerprint passing, and zero unsupported multi-face layouts (`omen`, `room`, `transform`, `flip`, `meld`, `saga`, `class`, `prototype`, fuse/aftermath) compiling.
- **Hidden information, Projection & Invariant Checks (`Preme.Projection`, `Preme.Projection.Events`, `Preme.Projection.Descriptions`, `Preme.Projection.Details`, `Preme.Oracle.Checks`, `Preme.Oracle.PlainDataCheck`):**
  - Expose `face_down?: boolean()`, `name: String.t() | nil` (`nil` for nameless CR 708.2 objects), and `names: [String.t()] | nil` (for off-stack split cards) on projected objects.
  - Enforce D13 strict redaction: face-down spells/permanents visible ONLY to controller (`visible_to: [controller_id]`), foretold exiled cards visible ONLY to owner (`visible_to: [owner_id]`), generic face-down exiled cards visible to `[]`; never leak hidden face-up identity in `Projection.for_player` or `Projection.Events` until CR 708.9 / CR 702.143f reveals emit `%Events.CardsShown{}`.
  - Project `%Events.TurnedFaceUp{}` and `%Events.BecamePlotted{}` cleanly; describe all new keywords, ability kinds, prompts (`:order_library_cards`, `:choose_buyback`), special actions, and rule modifications in `Descriptions`/`Details`; update `PlainDataCheck` allowlists.
- **`Preme.LegalActions`:**
  - Enumerate multi-face `{:cast_spell, oid, %{face: 1 | 2}}` and `{:play_land, oid, %{face: 1 | 2}}` (including Adventure exile face-1 plays), `{:special_action, oid, :turn_face_up | :suspend | :foretell | :plot, opts}`, convoke/improvise/delve affordability, and `using: :dash | :morph | :megamorph | :disguise | :foretell | :plot`.
- **PIE reference (D16):**
  - Reviewed `../pie/docs/ARCHITECTURE.md`, `../pie/docs/FLOW.md`, and `../pie-research/pie-findings/README.md`. PREME keeps its pure, immutable, event-pipelined core, applies PIE's carried-forward CR 510.1e multi-block trample validation note, and avoids every documented PIE defect: structural CR 605.1a mana-ability classification (#8), full CR 613 layer evaluation for face-down Layer 1 + face-up ability-loss checks + off-battlefield madness grants (#2), cross-step LKI retention and CR 400.7k madness links (#10), CR 601.2h post-`:pay_mana` re-validation for convoke/improvise/delve/buyback/morph costs (#12), clean CR 734.1 rollback (#17), and non-reversible library reordering (#19).
- **Fresh unit tests:**
  - Dedicated unit tests for each of the 16 blocks and all 5 fixes:
    - Multi-face loading & global line numbering (Omen/Room rejection, `CardLoader`/`PoolCoverage`/`FileChecks` parity, Adventures off-stack vs on-stack vs exile/copy/countered/fizzled/Land-Adventure/Omniscience/cascade);
    - Modal DFCs (off-stack front-only, back-face land play + ETB replacement, back-face spell cast + MV, CR 712.11b blink of Instant front staying in exile, play vs cast-only permissions, chosen name);
    - Split cards (combined off-stack MV/colors/types/dual names, single-half on-stack, cascade combined-then-half, flashback single half, `face: [1, 2]` refused);
    - Multi-blocking (capacity 2/8/any, additive stacking, temporary expiration, CR 509.1c requirement maximization, per-attacker evasion/menace, CR 510.1d blocker damage division + single remaining attacker auto-assign);
    - Library reordering (`:top_any_order` / `:bottom_any_order`, opponent's library, clamping/empty no-op, D13 look vs partial-reveal vs reveal-all visibility);
    - Convoke / Improvise / Delve (summoning-sick creatures/artifacts, colored vs generic vs `{C}` refusal, 601.2g-vs-601.2h lock, post-total-cost taxes/buyback/X/MV preservation, `convoked_by` tracking on *Ancient Imperiosaur* / *Venerated Loxodon*, delve rollback & counter persistence);
    - Buyback (mana & non-mana costs, *Memory Crystal* buyback-only reduction, *Sprout Swarm* convoke + buyback, countered/fizzled -> graveyard, Flashback supersedes buyback, duplicate refusal);
    - Dash (alternative cost, *Warbringer* reduction excluding self, static haste removed on ability loss while delayed trigger still returns to owner's hand, non-dash normal cast, zone change before end step);
    - Morph / Megamorph / Disguise (Layer 1 2/2 nameless MV 0 + `ward {2}` for disguise, copiable values producing face-up copies, CR 201.2a no shared name, casting noncreature land face down via *Vizier*, special action non-stack + ability-loss refusal + non-mana costs + *Exiled Doomsayer* morph/megamorph-only increase, megamorph `+1/+1` & `as_turned_face_up` before SBAs, CR 708.5 controller-only visibility & CR 708.9 zone-leave/concede/game-end reveals);
    - Madness (mandatory discard-to-exile replacement still counting as discard, exile trigger ignoring sorcery timing, decline -> graveyard + CR 400.7k *Tinybones* ordering both ways, cleanup extra step, *Falkenrath Gorger* granted madness);
    - Suspend (special action timing + no-mana-cost cards + `Suspend X` refusing `X=0`, upkeep & last-counter triggers ordered with *Aeon Chronicler*, optional cast / decline, `:until_control_changes` haste permanently lost on control change, self-resuspending spells);
    - Foretell (special action own-turn vs *Cosmos Charger* any-turn & cost reduction, face-down owner-only visibility & CR 702.143f end-of-game/concede reveal, later-turn-only cast, `was_foretold?` & `cast_from_zone: :exile`);
    - Plot (sorcery-speed special action face-up + `BecamePlotted` exile trigger, later-turn sorcery-speed free cast with `X=0`, leaving exile clears plotted status);
    - Five fixes: CR 704.5k world rule (older replaced, simultaneous tie clears all, indestructible bypassed, cross-controller); CR 107.1b negative power clamped to `+0/+0` while non-negative counts keep exact IR; general `"it"` after `:triggering_object` (*Kashi-Tribe Elite* + *Quiet Contemplation*); `docs/TEMPLATES.md` updated; *Bishop of Binding* pending row.
