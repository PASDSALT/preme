## 29. Batch S: Mechanics Wave 4

Batch S implements the **thirteen** gap-free runtime building blocks and **31 binding templates** planned in `data/pass/mech-4/plan.yaml` (oracle pinned at `2ffa4fc`, ~426 newly compiling Vintage cards across 6 template families, 10 new core scenario files, and extensions to `core/counters.yaml`, `core/costs.yaml`, and `core/turn-structure.yaml`), plus the adapter readings logged in `oracle/docs/SCENARIOS.md` ("from the mechanics wave 4 planner" and "from the mechanics wave 4 writers").

- **Version bumps:**
  - `templates/manifest.yaml`: bump `library_version` from `"0.20.0"` to `"0.21.0"`.
  - `Preme.GameState`: bump `@format_version` from `6` to `7` because persisted structs gain new fields:
    - `Preme.CardDefinition`: `station_pt: {integer(), integer()} | nil` (default `nil`) — stores printed P/T of Station cards with a P/T box (Spacecraft) while keeping `power: nil, toughness: nil` so they have no P/T off-battlefield or below threshold (CR 722.2c), and preserving `station_pt` across CR 707.2 copy effects.
    - `Preme.TurnHistory`: `cards_discarded: %{optional(Player.id()) => non_neg_integer()}` (default `%{}`), incremented on executed `%Events.DiscardCard{}` for `"an opponent discarded a card this turn"`, validated in `GameState.from_binary/1`.
    - `Preme.ContinuousEffect`: extend `duration` type with `{:until_next_untap_step, :any_controller | {:player, Player.id()}}`, validated in `GameState.from_binary/1`.
    - `Preme.Events.AddPlayerCounter`: add optional `by_player_id: Player.id() | nil` (default `nil`) so counter-replacement effects on players (CR 120.4c / CR 120.3b / CR 120.3g) know which player gives the counters.
    All new fields use plain `:safe`-serializable terms (D18) with zero closures or runtime-minted atoms.
- **Explicit differences from `data/pass/mech-4/plan.yaml`:**
  1. **Held back (do not build):** `combat_block_additional_creatures` (`multi-block-1`) and `look_top_rest_destinations` (`look-top-library-1`) are deferred until the scenario format expresses multi-blocking and arbitrary library ordering.
  2. **Already on main line:** `sentence_duration_plural_pt_and_keywords` already exists in `templates/clauses.yaml` (`line 1497`); *Triumph of the Hordes* needs only `:infect` in the keyword table.
  3. **`skip_next_untap_mass_player` pattern:** Matches `"…don't untap during their next untap step."` (*Mana Vapors*); the `"that player's"` wording is left for later.
  4. **CR 611.2c rule-modifying mass untap skips (oracle decides over plan):** Per CR 611.2c and `skip-next-untap-1.yaml` / `core/turn-structure.yaml` (*Bontu's Last Reckoning* ruling `13c8456f`, *Mana Vapors* ruling `9570b1d6`), `[skip friendly land untap]` and `[skip targeted player's land untap]` modify the rules of the game rather than characteristics or control, so they dynamically apply to lands entering **after** resolution as well (stored as predicate-filtered `%ContinuousEffect{affected_object_ids: nil}`, NOT locked `object_id`s).
  5. **Plan `changes` honored:** `kw:persist` includes `:undying` and *Cauldron of Souls*'s grant; `kw:toxic` includes Phyrexian Mite tokens (`create_creature_token_*_with_keywords_and_ability`); narrowings in the plan's `omitted` lists remain out of scope.
- **Build order** follows `plan.yaml`'s `order` (less the two held-back blocks):
  1. `-1/-1` Counters (`counter_minus_one_minus_one`)
  2. Wither (`kw:wither`)
  3. Infect & Poison Counters (`kw:infect`)
  4. Persist & Undying (`kw:persist`)
  5. Toxic (`kw:toxic`)
  6. Intimidate (`kw:intimidate`)
  7. Unleash (`kw:unleash`)
  8. Backup (`kw:backup`)
  9. Station (`kw:station`)
  10. Optional ETB Costs, Reveals & Returns (`etb_optional_cost_or_tapped`)
  11. Spell Additional Costs Paid Directly (`plumbing:loader_additional_cost_direct`)
  12. Existential Opponent & Any-Player Conditions (`cond_any_opponent_has`)
  13. One-Shot Skip-Next-Untap Effects (`skip_next_untap_one_shot`)

---

### 29.1 Block 1 — `-1/-1` Counters (`counter_minus_one_minus_one`, CR 122.1a, 122.2, 122.3, 400.7, 609.3, 613.4c, 704.3, 704.5f, 704.5g, 704.5q, 704.8)

- **State / Actions / Events / Replacements:** None added. `GameObject.counters` (`%{String.t() => pos_integer()}`) already stores `"-1/-1"`, `Preme.Layers` Layer 7c already evaluates `"-1/-1"` via `Characteristics.parse_pt_counter/1` (including off-battlefield creature cards per CR 122.1a), and `Preme.SBA` already detects CR 704.5q counter cancellation (`check_plus_minus_counter_sba/3`) and emits paired `%Events.RemoveCounter{kind: "+1/+1", amount: n}` and `%Events.RemoveCounter{kind: "-1/-1", amount: n}` in the same simultaneous `EventPipeline.apply_all_and_continue/4` batch as `704.5f` (zero toughness) and `704.5g` (lethal damage).
- **Templates & Slots (1 — `persist-and-counters-1`):**
  - `remove_counter_singular` (`templates/clauses.yaml`): `"Remove {count:singular_one} {counter:counter_kind} counter from {target:object_subject}."` -> `["modify_counters", "remove", "$target", "$counter", "$count"]` (compiles to existing `{:modify_counters, :remove, "$target", "$counter", "$count"}`, a clean no-op when 0 matching counters exist per CR 609.3).
  - Verify `:singular_one` accepts both `"a"` and `"an"` so vowel-initial counter kinds compose cleanly without duplicating any existing remove-counter template.
- **Where it plugs in:**
  - `Preme.Characteristics`: remove the stale `def valid_nonstandard_pt_counter?("-1/-1"), do: false` exclusion clause (`characteristics.ex:1170`); `"-1/-1"` is already present in `@builtin_permanent_counters`, `Preme.Templates.Slots`, `Preme.Templates.Loader`, and `Preme.IR.Validator`.
  - `Preme.SBA` & `Preme.EventPipeline` (Planner Trap — Simultaneous CR 704.5f/704.5g + 704.5q LKI per CR 704.3 / CR 704.8):
    - Verify `SBA.execute_batch/4` continues placing `put_in_graveyard` (`704.5f`) and `dedup_destroy` (`704.5g`) in the **same** `EventPipeline` batch as `cancel_counters` (`704.5q`). Because `EventPipeline.execute_and_collect/2` captures `pre_lki` **before** executing any event in the batch (and `Triggers.collect/3`'s CR 603.10a look-back pass reads `before_state` / `after_state.lki[oid]`), a creature dying simultaneously with both `+1/+1` and `-1/-1` counters retains **both** counter types in LKI (so neither persist nor undying triggers).
    - Verify `EventPipeline.execute(%Events.RemoveCounter{}, ...)` is a silent no-op on objects already moved to graveyard earlier in the same SBA batch, and that SBA 704.5q does not trigger `"counter removed"` events or touch unrelated counters (such as `"stun"` or `"charge"`).
  - Cost vs effect counter placement (`Doubling Season`): activation/spell costs placing `"-1/-1"` counters (e.g., *Devoted Druid*, *Lethal Sting*, *Scarscale Ritual*) emit `%Events.AddCounter{from_effect?: false}` so *Doubling Season* does NOT double them (CR 614.16), whereas spells/abilities/ETB replacements (*Belligerent Hatchling*, *Scar*, *Skinrender*) emit `from_effect?: true` and ARE doubled.
- **CR rules:** CR 122.1a, CR 122.2, CR 122.3, CR 122.6, CR 400.7, CR 609.3, CR 613.4c, CR 614.16, CR 704.3, CR 704.5f, CR 704.5g, CR 704.5q, CR 704.8.

---

### 29.2 Block 2 — Wither (`kw:wither`, CR 702.80a–d, 120.3a, 120.3c, 120.3d, 120.3f, 120.4c, 615.6–7, 702.2b, 702.12b, 702.15b, 704.5f, 704.5h, 704.5q)

- **State / Actions / Events / Replacements:** None added. `:wither` is a static keyword atom in `Characteristics.keywords`.
- **Templates (1 — `poison-and-wither-1`):**
  - `keyword:wither` (`templates/keywords.yaml`, atom `:wither`, `cr: "702.80"`).
- **Where it plugs in:**
  - `Preme.IR.Op` / `Preme.IR.Validator` / `Preme.Templates.Slots` / `Preme.Templates.Loader` / `Preme.Templates.SubjectGrammar`: add `:wither` to `keyword_atom()` and keyword lookup maps.
  - `Preme.EventPipeline.apply_permanent_damage/4` (CR 702.80a–d / CR 120.3d / CR 120.4c):
    - Resolve `{src_kws, src_ctrl}` via `source_damage_info(state, src_id, pre_lki)` (which checks live `Characteristics.get(state, src_id)` in **any** zone — including `:stack` for instants like *Puncture Blast* per CR 702.80c — and falls back to `pre_lki[src_id]` / `state.lki[src_id]` per CR 702.80b when the source left before noncombat damage resolved, e.g. sacrificed *Heartfire Immolator* equipped with *Blight Sickle*).
    - When `is_creature?` and `amt > 0` and `(MapSet.member?(src_kws, :wither) or MapSet.member?(src_kws, :infect))`:
      - Do **NOT** increment `obj.damage_marked`.
      - Still mark `damaged_by_deathtouch?: true` if `deathtouch?` is true (CR 702.2b: wither damage is still damage dealt!).
      - Emit `%Events.AddCounter{object_id: oid, kind: "-1/-1", amount: amt, by_player_id: src_ctrl, from_effect?: true}` via `execute_sub_event/3` so:
        1. `by_player_id: src_ctrl` attributes counter placement to the damage source's controller (CR 120.3d, ruling `09167070` for *Nest of Scarabs*);
        2. `Replacements.replace_one/2` runs counter-placement replacements (CR 120.4c, e.g., *Doubling Season* on damaged controlled creatures);
        3. The `%Events.DealDamage{}` event itself is still returned in `emitted` so `apply_batch_lifelink/3` (CR 702.15b), `TurnHistory.record_event/2`, and `"deals damage"` triggers all observe the damage!
      - Prevention shields (CR 615.6–7) already run in Stage 1 **before** Stage 2, so prevented damage reduces `amt` (or drops the event at `amt == 0`), placing 0 or reduced `-1/-1` counters.
      - Planeswalker damage still removes loyalty counters independently (CR 120.3c — including creature-planeswalkers); player damage is unaffected by `:wither` (CR 120.3a).
      - Because `:wither` and `:infect` share this exact `or` branch (and `src_kws` is a `MapSet`), multiple instances of wither (CR 702.80d) and wither + infect together place **one** set of `amt` `-1/-1` counters, never two.
- **CR rules:** CR 702.80a–d, CR 120.3a, CR 120.3c, CR 120.3d, CR 120.3f, CR 120.4c, CR 615.6–7, CR 702.2b, CR 702.12b, CR 702.15b, CR 704.5f, CR 704.5h, CR 704.5q.

---

### 29.3 Block 3 — Infect & Poison Counters (`kw:infect`, CR 702.90a–f, 104.3d, 120.3b–d, 120.3f, 120.4c, 122.1a, 122.1f, 615.6–7, 702.12b, 702.15b, 704.5c, 704.5f, 704.5q)

- **State / Actions / Events / Replacements:**
  - `Preme.Events.AddPlayerCounter`: add optional `by_player_id: Player.id() | nil` (default `nil`).
  - `:infect` is a static keyword atom in `Characteristics.keywords`.
  - `Preme.SBA` already enforces CR 704.5c (`Map.get(player.counters, "poison", 0) >= 10 -> :poison_counters`).
- **Templates (2 new — `poison-and-wither-1`; `sentence_duration_plural_pt_and_keywords` already on main line):**
  1. `keyword:infect` (`templates/keywords.yaml`, atom `:infect`, `cr: "702.90"`).
  2. `becomes_type_with_keywords_duration_still_land` (`templates/clauses.yaml`): `"{target:object_subject} becomes {tp:type_phrase} with {kws:keyword_list} {dur:duration}. It's still a land."` -> `["register_effect", "continuous", {"duration": "$dur", "modifications": [["type_phrase", "add", "$tp"], ["layer6_keywords", "$kws"]], "target": "$target"}]` (reusing the existing `["type_phrase", "add", "$tp"]` macro matching `sentence_duration_becomes_type_with_keywords_still_land`, so *Inkmoth Nexus* retains `:land`, its mana ability, and any land subtypes per CR 205.1b, leaves color untouched when `tp.colors == nil`, gains the artifact and creature types, Phyrexian and Blinkmoth subtypes, flying, infect and base stats of `1/1` for the turn, and reverts at cleanup).
- **Where it plugs in:**
  - `Preme.IR.Op` / `Preme.IR.Validator` / `Preme.Templates.Slots` / `Preme.Templates.Loader` / `Preme.Templates.SubjectGrammar`: add `:infect` (automatically enabling `sentence_duration_plural_pt_and_keywords` for *Triumph of the Hordes* and existing keyword-grant templates for *Phyresis*, *Glistening Oil*, *Tainted Strike*, *Vector Asp*, *Carrion Call*, etc.).
  - `Preme.EventPipeline.execute(%Events.DealDamage{source_id: src_id, target: {:player, pid}, amount: amt}, pre_lki)` (CR 702.90b / CR 120.3b / CR 120.4c):
    - Resolve `{src_kws, src_ctrl}` via `source_damage_info(state, src_id, pre_lki)` (live characteristics in any zone with `pre_lki` / `state.lki` fallback per CR 702.90d–e).
    - When `MapSet.member?(src_kws, :infect)`:
      - Do **NOT** reduce `player.life` and do **NOT** emit `%Events.LifeChange{}` (so `"Whenever an opponent loses life"` triggers such as *Bloodthirsty Conqueror* do NOT fire!).
      - Record `TurnHistory.record_event(state.turn_history, ev)` (so bloodthirst's `damage_dealt_to_players` and `combat_damage_to_players` STILL see the damage dealt to `pid`!).
      - Emit a single combined `%Events.AddPlayerCounter{player_id: pid, kind: "poison", amount: total_poison, by_player_id: src_ctrl}` via `execute_sub_event/3` summing `infect_poison + toxic_poison` (see §29.5, CR 120.3b / 120.3g / 120.4c — so player counter replacements such as rounding down apply once to the combined result and SBA 704.5c triggers at `>= 10` poison counters).
      - Return `[ev | poison_evs]` so `apply_batch_lifelink/3` (CR 702.15b, e.g., *Flensermite*) and combat-damage triggers (e.g., *Goldvein Pick*) still see the dealt damage!
    - Damage to creatures shares the exact `:wither or :infect` branch in `apply_permanent_damage/4` (CR 702.90c / CR 120.3d — placing one set of `-1/-1` counters, never doubled when combined with wither).
    - Damage to planeswalkers still removes loyalty counters normally (CR 120.3c).
    - Multiple instances of `:infect` are redundant via `MapSet` (CR 702.90f).
- **CR rules:** CR 702.90a–f, CR 104.3d, CR 120.3b–d, CR 120.3f, CR 120.4c, CR 122.1a, CR 122.1f, CR 205.1b, CR 615.6–7, CR 702.12b, CR 702.15b, CR 704.5c, CR 704.5f, CR 704.5q.

---

### 29.4 Block 4 — Persist & Undying (`kw:persist`, CR 702.79a, 702.93a, 111.7–8, 113.2c, 122.2, 400.7, 400.7e, 603.3a–b, 603.4, 603.6c, 603.10a, 700.4, 704.5d, 704.5f–g, 704.5q, 704.8)

- **State / Actions / Events / Replacements:** None added. `:persist` and `:undying` are triggered keyword atoms synthesized in `Preme.Characteristics`.
- **Templates (3 — `persist-and-counters-1`):**
  1. `keyword:persist` (`templates/keywords.yaml`, atom `:persist`, `cr: "702.79"`).
  2. `keyword:undying` (`templates/keywords.yaml`, atom `:undying`, `cr: "702.93"`).
  3. `choose_any_number_gain_keywords_duration` (`templates/clauses.yaml`): `[variable creature target count {kws:keyword_list} {dur:duration}]` -> `targets: [%TargetSpec{id: :t1, filter: {:and, [:permanent, {:type, :creature}]}, count: {:range, 0, :infinity}}]` (`"any number"` allows `0` targets per CR 115.6, refuses noncreatures/players/duplicates per CR 115.3, and handles partial illegality per CR 608.2b), `effect: {:register_effect, :continuous, %{duration: "$dur", target: {:slot, :t1}, modifications: [["layer6_keywords", "$kws"]]}}` (*Cauldron of Souls*).
- **Where it plugs in:**
  - `Preme.IR.Op` / `Preme.IR.Validator` / `Preme.Templates.Slots` / `Preme.Templates.Loader` / `Preme.Templates.SubjectGrammar`: add `:persist` and `:undying`.
  - `Preme.Characteristics.synthesize_single_keyword_trigger/5` (mirroring `:soulshift` and `:flanking` so printed and Layer 6 granted instances work, Layer 6 `:lose_all_abilities` strips them, and multiple instances — e.g. printed persist + *Cauldron of Souls*'s granted persist — trigger separately with accurate `from` provenance per CR 113.2c):
    - `:persist` synthesizes `%{kind: :triggered, event: :dies, filter: :self, source_zones: [:battlefield], condition: {:not, {:lki_matches, :self, {:has_counter, "-1/-1"}}}, effect: {:move_zone, :triggering_object, :battlefield, %{controller: :owner, counters: [{"-1/-1", 1}]}}, text: "Persist"}` (stamped with `stamp_keyword_provenance/3`).
    - `:undying` synthesizes the exact mirror checking `"+1/+1"` and returning with `counters: [{"+1/+1", 1}]`, `text: "Undying"`.
  - **Key semantics verified against CR & scenarios:**
    - `:dies` matches `MoveZone{from: :battlefield, to: {:graveyard, _}}` on **any permanent** (not restricted to `:creature` — ruling `810f0da3` when *One with the Stars* removes the creature type), never matching exile/bounce/discard (CR 700.4).
    - **CR 603.10a / CR 704.8 LKI:** `condition` evaluates `{:lki_matches, :self, {:has_counter, ...}}` against the departing permanent's pre-SBA battlefield LKI both at trigger time and at resolution (CR 603.4). When SBA `704.5f`/`704.5g` and `704.5q` run in the same simultaneous pass, LKI retains both `+1/+1` and `-1/-1` counters, so neither persist nor undying triggers.
    - **CR 400.7e tracked return:** `:triggering_object` resolves the `new_object_id` created in the graveyard by the dying `MoveZone` event. If the card was exiled from the graveyard before resolution, or already returned by an earlier persist/undying trigger, or was a token ceased by SBA `704.5d` (CR 111.7–8), `:triggering_object` is no longer live in `state.objects` and `:move_zone` is a clean no-op!
    - **Owner's control & counters as-entering:** Verify `Preme.Effects.VM` `:move_zone` to `:battlefield` supports `%{controller: :owner, counters: [{kind, n}]}` (setting `controller_id: obj.owner_id` — returning stolen permanents to their owner's control even though the dying controller controlled the trigger per CR 603.3a — and seeding `enters_with_counters: %{kind => n}` on `%Events.MoveZone{}` so returning enters WITH the counter, passes through ETB replacements like *Geralf's Messenger*'s enters-tapped and *Doubling Season*, and triggers ETB abilities like *Kitchen Finks*!).
- **CR rules:** CR 702.79a, CR 702.93a, CR 111.7–8, CR 113.2c, CR 115.3, CR 115.6, CR 122.2, CR 400.7, CR 400.7e, CR 603.3a–b, CR 603.4, CR 603.6a, CR 603.6c, CR 603.10a, CR 608.2b, CR 614.1d, CR 700.4, CR 704.5d, CR 704.5f–g, CR 704.5q, CR 704.8.

---

### 29.5 Block 5 — Toxic (`kw:toxic`, CR 702.164a–c, 104.3d, 111.1–4, 120.3a–b, 120.3f–g, 120.4c, 122.1f, 510.4, 615.6–7, 702.4b, 702.15b, 704.5c)

- **State / Actions / Events / Replacements:**
  - Add parameterized keyword `{:toxic, pos_integer()}` to `Preme.IR.Op.keyword_entry()`.
  - Reuses `%Events.AddPlayerCounter{player_id: pid, kind: "poison", amount: total_toxic, by_player_id: src_ctrl}` and `Preme.SBA` CR 704.5c.
  - Extend `Preme.Replacements` to classify `%Events.AddPlayerCounter{}` strictly under `:player_counters` (never `:counters`, since `:counters` handlers read `ev.object_id`), with dedicated `affected_player/4` (`ev.player_id`), `event_summary/1`, and `matches?/5` clauses so permanent-only counter replacements (*Doubling Season*) never match player counters while player-counter replacements (CR 120.4c) apply cleanly through `execute_sub_event/3`.
- **Templates & Slots (4 — `poison-and-wither-1`):**
  1. `keyword:toxic` (`Matcher` Stage 1 parameterized keyword `"toxic {n:pos_number}"`, listed in `Matcher.parameterized_keyword_ids/0` and supported inside compound keyword lines such as `"Flying, vigilance, toxic 7"`).
  2. `create_creature_token_singular_with_keywords_and_ability` (`templates/clauses.yaml`): `'Create {count:singular_one} {spec:creature_token_spec} creature token with {kws:keyword_list} and "{inner:granted_ability}"'` -> `{:create_token, :controller, {:custom, spec_with_abilities, "$kws"}, "$count"}` (*Crawling Chorus*).
  3. `create_creature_token_plural_with_keywords_and_ability` (`templates/clauses.yaml`): `'Create {count:plural_number} {spec:creature_token_spec} creature tokens with {kws:keyword_list} and "{inner:granted_ability}"'` -> `{:create_token, :controller, {:custom, spec_with_abilities, "$kws"}, "$count"}` (*Basilica Shepherd*).
  4. `sentence_duration_singular_pt_and_keywords` (`templates/clauses.yaml`): `"{dur:sentence_duration}, {target:object_subject} gets {pt:pt_mod} and gains {kws:keyword_list}."` -> `{:register_effect, :continuous, %{duration: "$dur", target: "$target", modifications: [{:layer7c, {:modify_pt, "$pt"}}, ["layer6_keywords", "$kws"]]}}` (*Aspirant's Ascent*).
  - **Slots (`Preme.Templates.Slots`):**
    - Extend `:keyword_list` (`lookup_unique_keyword/4`) to parse parameterized `"toxic {n:pos_number}"` -> `{:toxic, n}` so it composes inside `gains flying and toxic 1`, `has toxic 2`, `with toxic 1`, etc., emitting `"keyword:toxic"` into `trace_tags` for `ScenarioGate` provenance.
    - Accept bare `"toxic"` in `:keyword` / `subj_qual_with_keyword` -> `:toxic` (matching any `{:toxic, _}` via `Characteristics.keyword_in_set?/2`, for *Skrelv's Hive*'s `"creatures you control with toxic"`).
- **Where it plugs in:**
  - **Multiplicity preservation without breaking `MapSet` (`Preme.Characteristics`, `Preme.Layers` — Planner Trap #4, CR 702.164b):**
    - `chars.keywords` remains a `MapSet` (containing `{:toxic, n}` entries; `Characteristics.keyword_in_set?(kw_set, :toxic)` returns `Enum.any?(kw_set, &match?({:toxic, _}, &1))` for predicates and `has: [toxic]`).
    - Meanwhile, `chars.abilities` is a **list** that ALREADY retains every printed `%{kind: :keyword, keywords: kws}` entry AND every Layer 6 granted `%{id: {:granted_keyword, ...}, kind: :keyword, keywords: [{:toxic, n}], granted?: true}` entry (and is cleared cleanly by Layer 6 `:lose_all_abilities`!).
    - Add `Characteristics.total_toxic_value(chars)` summing `n` across all `{:toxic, n}` entries in `for %{kind: :keyword, keywords: kws} <- chars.abilities, {:toxic, n} <- kws, do: n`. Two `toxic 1` instances (e.g., *Crawling Chorus* + *Prosthetic Injector* + *Aspirant's Ascent*) sum to `3`, and *Eaten by Piranhas* drops it to `0`.
  - **Combat-damage-only player hook (`Preme.EventPipeline.execute(%Events.DealDamage{combat?: true, target: {:player, pid}, amount: amt}, pre_lki)` — CR 702.164c / CR 120.3g):**
    - Resolve `{src_chars, src_ctrl}` from live state (fallback `pre_lki` / `state.lki`).
    - Only when `ev.combat? == true` and `amt > 0` and `(toxic_val = Characteristics.total_toxic_value(src_chars)) > 0`:
      - Compute `total_poison = infect_poison + toxic_val` (where `infect_poison = if(infect?, do: amt, else: 0)`) and execute a **single** `%Events.AddPlayerCounter{player_id: pid, kind: "poison", amount: total_poison, by_player_id: src_ctrl}` via `execute_sub_event/3` (CR 120.3b, CR 120.3g, CR 120.4c — in addition to normal life loss when not `:infect`, or combined with infect's `amt` poison counters and 0 life loss when both `:infect` and `:toxic`, so rounding replacements apply once to the combined poison counters!).
      - Never fires on noncombat damage (`combat?: false`), damage to creatures/planeswalkers, or fully prevented damage (`amt == 0`); fires once per combat damage step for double strike (CR 510.4 / 702.4b); unaffected by damage doubling (*Gratuitous Violence*) or partial prevention (`amt >= 1` still gives full `toxic_val`).
  - **Custom tokens with both keywords and granted abilities (`Preme.Templates.Loader`, `Preme.IR.Validator`, `Preme.Effects.VM`):**
    - `IR.Op.custom_token_spec` already has `optional(:abilities) => [ability()]`. Ensure `Templates.Loader.decode_custom_token_spec/1`, `IR.Validator`, and `VM.build_custom_token_def/2` support `keywords` and `abilities` together on `{:custom, spec, keywords}`, normalizing `"<token blocking restriction>"` into a `:static` `{:rule, :cant_block}` ability on the token's `%CardDefinition{}` (CR 111.1–4).
- **CR rules:** CR 702.164a–c, CR 104.3d, CR 111.1–4, CR 120.3a–b, CR 120.3f–g, CR 120.4c, CR 122.1f, CR 510.4, CR 615.6–7, CR 702.4b, CR 702.15b, CR 704.5c.

---

### 29.6 Block 6 — Intimidate (`kw:intimidate`, CR 702.13a–c, 105.2a–c, 105.4, 506.4a, 509.1b, 613.1d–f)

- **State / Actions / Events / Replacements:** None added. `:intimidate` is a static evasion keyword atom in `Characteristics.keywords`.
- **Templates (1 — `creature-keywords-1`):**
  - `keyword:intimidate` (`templates/keywords.yaml`, atom `:intimidate`, `cr: "702.13"`).
- **Where it plugs in:**
  - `Preme.IR.Op` / `Preme.IR.Validator` / `Preme.Templates.Slots` / `Preme.Templates.Loader` / `Preme.Templates.SubjectGrammar`: add `:intimidate`.
  - `Preme.Combat.check_keyword_evasion/6` (mirroring `fear_unblockable?/2`):
    - Add `intimidate_unblockable?(attacker_chars, blocker_chars)` returning `true` when `MapSet.member?(attacker_chars.keywords, :intimidate)` and **neither**:
      1. `:artifact in blocker_chars.types`, **nor**
      2. `Enum.any?(attacker_chars.colors, &(&1 in blocker_chars.colors))` (using effective Layer 4/5 characteristics!).
    - Reject with `{:error, {:cannot_block_intimidate, bid, aid}}`.
    - **Edge cases guaranteed automatically:**
      - Colorless attacker (`attacker_chars.colors == []`, including devoid): `Enum.any?([], ...)` is `false`, so colorless shares no color with anything (even another colorless creature, CR 105.4) and can be blocked **only** by artifact creatures.
      - Multicolored attacker (e.g., `[:black, :red]`): blocked by any creature sharing at least one color or any artifact creature.
      - One-way evasion only (does not restrict what the intimidate creature can block); checked only at declare blockers (changing color or gaining intimidate after blockers are declared never undoes a block, CR 506.4a); composes conjunctively with flying, menace, and must-be-blocked requirements via `can_legally_block_pair?/5`; multiple instances redundant via `MapSet` (CR 702.13c).
- **CR rules:** CR 702.13a–c, CR 105.2a–c, CR 105.4, CR 506.4a, CR 509.1b, CR 613.1d–f.

---

### 29.7 Block 7 — Unleash (`kw:unleash`, CR 702.98a, 122.1a, 122.6, 506.4a, 509.1b, 613.1f, 613.4c, 614.1c, 614.12a, 614.16, 704.5q)

- **State / Actions / Events / Replacements:**
  - `:unleash` is a keyword atom representing two static abilities (CR 702.98a):
    1. Optional ETB replacement `{:unleash_optional_counter}` (`"You may have this permanent enter with an additional +1/+1 counter on it"` — CR 614.1c / CR 614.12a).
    2. Static blocking restriction (`[counter-dependent blocking restriction]` — CR 509.1b).
  - Add `:unleash_optional_counter` to `Preme.IR.Op.replacement_transform()`, `Preme.IR.Validator`, and `Preme.Replacements`.
- **Templates (1 — `creature-keywords-1`):**
  - `keyword:unleash` (`templates/keywords.yaml`, atom `:unleash`, `cr: "702.98"`).
- **Where it plugs in:**
  - `Preme.IR.Op` / `Preme.IR.Validator` / `Preme.Templates.Slots` / `Preme.Templates.Loader` / `Preme.Templates.SubjectGrammar`: add `:unleash`.
  - **ETB optional counter (`Preme.Characteristics`, `Preme.Replacements`, `Preme.EventPipeline`):**
    - In `Characteristics.synthesize_single_keyword_trigger(:unleash, ...)`, synthesize `%{id: trig_id, line: line, kind: :replacement, event: :enters_battlefield, applies_to: :self, replace_with: :unleash_optional_counter, text: "Unleash"}` (preserving multiplicity if multiple `:unleash` instances exist, automatically stripped by Layer 6 `:lose_all_abilities`, and applying on entry from **any** zone — cast, *Zombify*, etc., ruling `d56b23ce`).
    - In `Replacements.modify(state, :enter, ev, %{modification: :unleash_optional_counter, controller_id: pid})`: return `{:choose_may, pid, :unleash_optional_counter}` pausing via `%Prompt{kind: :confirm_may, player_id: pid, allow_mana_abilities?: false, ...}` (answered by `choices.<p>.may: true | false` BEFORE the permanent enters, never using the stack!).
      - If `true`: add `1` `"+1/+1"` counter to `ev.enters_with_counters` (so *Doubling Season* doubles it to `2` via CR 614.16 / CR 616.1!).
      - If `false`: leave `ev.enters_with_counters` unchanged (so *Doubling Season* does not apply and the permanent enters with `0` counters).
    - **Replacement ordering with *Doubling Season*:** Because *Doubling Season* only applies to an entering event once `enters_with_counters` is non-empty (CR 616.1), `:unleash_optional_counter` runs first, and only on `may: true` does *Doubling Season* become applicable (and applies without a spurious `:choose_replacement` prompt!). Mark `:unleash_optional_counter` commuting with other independent self-ETB choices (like `:enters_tapped` / `:choose`) when no global ETB replacement is present.
  - **Static `cant_block` restriction (`Preme.Layers`):**
    - **CRITICAL fast-path check:** Update `Layers.fast_path?/1` (`layers.ex:324`) to return `false` whenever any `:battlefield` object has `:unleash` in its base keywords (otherwise a vanilla board with *Bloodfray Giant* + `+1/+1` counter would take the O(1) fast path and return `RuleEffects.empty()`!).
    - In `Layers` post-Layer 6 rule-effect pass: for every `:battlefield` permanent `oid` with `MapSet.member?(entry.keywords, :unleash)` AND `Map.get(obj.counters, "+1/+1", 0) > 0`, add `oid` to `rules.cant_block`!
    - Checks **any** `"+1/+1"` counter (whether from unleash or *Snakeskin Veil*, ignoring `"stun"` or other counters); removing all `"+1/+1"` counters (e.g., via SBA 704.5q `-1/-1` annihilation) restores blocking; adding a `"+1/+1"` counter while already blocking does not remove it from combat (CR 506.4a); losing all abilities in Layer 6 (*Eaten by Piranhas*) removes `:unleash` from `entry.keywords` and restores blocking without removing the `"+1/+1"` counter.
- **CR rules:** CR 702.98a, CR 122.1a, CR 122.6, CR 506.4a, CR 509.1b, CR 613.1f, CR 613.4c, CR 614.1c, CR 614.12a, CR 614.16, CR 704.5q.

---

### 29.8 Block 8 — Backup (`kw:backup`, CR 702.165a–d, 122.1a, 514.2, 603.2, 603.3b, 603.3d, 608.2b, 613.1f, 613.4c, 707.2, 707.9a)

- **State / Actions / Events / Replacements:**
  - Add parameterized keyword `{:backup, pos_integer()}` to `Preme.IR.Op.keyword_entry()` and VM op `{:backup_resolve, pos_integer(), subject_expr()}` to `Preme.IR.Op.atomic_op()`.
  - Store `backup_granted_mods: [ContinuousEffect.modification()]` (snapshotted when the backup trigger is put onto `:stack` per CR 702.165d!) on the stacked trigger's `stack_data`.
- **Templates (1 — `creature-keywords-1`):**
  - `keyword:backup` (`Matcher` Stage 1 parameterized keyword `"backup {n:pos_number}"`, listed in `Matcher.parameterized_keyword_ids/0`).
  - **Repeated instances on one line:** Extend `Matcher.parse_keyword_line/3` to preserve repeated instances of `{:backup, n}` (such as *Conclave Sledge-Captain*'s `"Backup 1, backup 1, backup 1"`) in the compiled `:keyword` ability's `keywords` list rather than deduplicating them!
- **Where it plugs in:**
  - `Preme.IR.Op` / `Preme.IR.Validator` / `Preme.Templates.Loader` / `Preme.Projection.Descriptions` / `Preme.Oracle.Expectations`: support `{:backup, n}` (`keyword_to_string({:backup, _}) -> "backup"`, `Characteristics.keyword_in_set?(kw_set, :backup)` matching `{:backup, _}`).
  - **Trigger synthesis (`Preme.Characteristics.synthesize_single_keyword_trigger/5`):**
    - For each `{:backup, n}` in a `:keyword` ability's `keywords` list (iterating by index so `"Backup 1, backup 1, backup 1"` produces three distinct trigger IDs `{:keyword_trigger, line, idx}` all keeping `line: line`!), synthesize:
      - `kind: :triggered`, `backup_line: line`, `event: :enters_battlefield`, `filter: :self`, `source_zones: [:battlefield]`,
      - `targets: [%TargetSpec{id: :t1, filter: {:and, [:permanent, {:type, :creature}]}, count: 1}]` (required single creature target — can target self or opponent's creature; respects hexproof/shroud),
      - `effect: {:backup_resolve, n, {:slot, :t1}}`, `text: "Backup #{n}"`.
  - **CR 702.165a–d snapshot when put on the stack (`Preme.Triggers`):**
    - When stacking a trigger whose `effect` is `{:backup_resolve, _n, _target}` (inside `Triggers.stack_trigger/4`, right as the ability is placed onto `:stack` per CR 702.165d):
      - Read `source_chars` from live `Characteristics.get(state, trigger.source_object_id)` (fallback `trigger.source_lki.characteristics` if the backup permanent already left the battlefield before its ETB trigger stacked).
      - Filter `source_chars.abilities` to **only** abilities satisfying ALL of:
        1. `not Map.get(ab, :granted?, false)` and `not Map.get(ab, :copy_added?, false)` (CR 702.165c: never Aura/Equipment/spell-granted abilities and never abilities added by a copy effect's exception such as *Deceptive Frostkite*'s `"except it has flying"`!);
        2. `is_integer(ab.line) and ab.line > backup_line` (CR 702.165a: strictly printed BELOW the backup line — excludes *Saiba Cryptomancer*'s `Flash` and *Cragsmasher Yeti*'s `Mountaincycling {2}`);
        3. Non-backup abilities only (skip any `{:backup, _}` keywords or synthesized backup triggers; also skip redundant synthesized keyword triggers whose parent `:keyword` ability is already below `backup_line` so keywords like `Flying` / `Lifelink` / `Trample` are converted via `{:layer6, {:grant_keyword, kw}}` once without duplicating their synthesized triggers!).
      - Convert each snapshotted printed-below ability into Layer 6 modifications preserving its original Oracle `line`:
        - `%{kind: :keyword, keywords: kws}` -> one `{:layer6, {:grant_keyword, kw}}` per non-backup `kw` in `kws`;
        - non-keyword abilities (`:triggered`, `:activated`, `:static`, `:static_group`, `:replacement`) -> `{:layer6, {:grant_ability, Map.put(ab, :preserve_line?, true)}}` keeping `ab.line` so `from: <backup_card>, line: ab.line` works on activated abilities (*Scorn-Blade Berserker* L2) and triggered abilities (*Bola Slinger* L2, *Conclave Sledge-Captain* L3)!
      - Store `backup_granted_mods` on `stack_data` — permanently locked in even if the backup creature subsequently dies or loses all abilities via *Eaten by Piranhas* before resolution (CR 702.165d)!
  - **Copy-effect provenance (`Preme.Layers` / `Preme.Effects.VM` — CR 702.165b–c):**
    - When a copy effect copies a permanent's `base`, copied abilities keep their original `line` numbers (preserving printed order per CR 702.165b), while any ability or keyword added by a copy exception (`add_abilities` / `add_keywords`) is tagged `copy_added?: true` so backup ignores it (CR 702.165c).
  - **Resolution (`Preme.Effects.VM`):**
    - On `{:backup_resolve, n, target_subj}`: resolve live target `target_oid` (if illegal, CR 608.2b already fizzled the trigger before VM ran).
    - Emit `%Events.AddCounter{object_id: target_oid, kind: "+1/+1", amount: n, by_player_id: ctx.controller_id, from_effect?: true}`.
    - **If and only if** `target_oid != ctx.source_object_id` and `ctx.backup_granted_mods != []`: emit `%Events.RegisterContinuousEffect{effect: %ContinuousEffect{duration: :until_end_of_turn, controller_id: ctx.controller_id, source_object_id: ctx.source_object_id, source_entity_id: ctx.source_entity_id, source_name: ctx.source_name, affected_object_ids: MapSet.new([target_oid]), modifications: ctx.backup_granted_mods}}`! (Targeting self puts `n` `+1/+1` counters without duplicating abilities per CR 702.165a.)
  - **Layer 6 granted `:static` abilities & `preserve_line?` provenance (`Preme.Layers`):**
    - Verify `Preme.Layers` evaluates `:static` / `:static_group` abilities granted in Layer 6 (such as *Chomping Kavu*'s line 2 `"<exclude blockers with power at most two>"`) during the rule-effect pass, rewriting `:self` to `target_oid`.
    - In `grant_stamped_ability/4`, prefer `ab.line` over `eff.line` **only** when `Map.get(ab, :preserve_line?, false) == true` (so quoted Equipment/Aura grants on lines 2+ such as *Fishing Pole* continue using `eff.line` instead of `Slots.match_granted_ability_text/2`'s `line: 1`, while Backup's snapshotted abilities keep their original `ab.line` for `from: slinger, line: 2` / `from: berserker, line: 2` / `from: captain, line: 3`), and omit `from_object_id` / `from_entity_id` / `from_line` when self-granted (`from_oid == acc.object_id`).
- **CR rules:** CR 702.165a–d, CR 122.1a, CR 514.2, CR 603.2, CR 603.3b, CR 603.3d, CR 608.2b, CR 613.1f, CR 613.4c, CR 707.2, CR 707.9a.

---

### 29.9 Block 9 — Station & Station Cards (`kw:station`, CR 702.184a–b, 722.1–4, 107.1b, 205.3g, 205.3i, 208.3, 302.6, 307.5, 602.2, 602.5a, 602.5d, 608.2h, 613.1d, 613.4b, 707.2)

- **State / Actions / Events / Replacements:**
  - `Preme.CardDefinition`: add `station_pt: {integer(), integer()} | nil` (default `nil`).
  - Add cost element `{:tap_other_creature, pos_integer()}` (or generalize `{:tap_objects, Predicate.t(), pos_integer()}` recording `tapped_cost_oids` on `stack_data`) and VM op `{:station_add_charge_counters}` to `Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Templates.Loader`, `Preme.Stack`, and `Preme.Effects.VM`.
- **Templates & Slots (2 — `creature-keywords-1` + `:station_body` slot + Normalizer `"Planet"`):**
  1. `station_ability` (`templates/abilities.yaml`): `"Station"` -> `%{kind: :activated, station?: true, timing: :sorcery, source_zones: [:battlefield], cost: [{:tap_objects, {:and, [:other, :permanent, {:type, :creature}, {:controller, :you}, {:not, :tapped}]}, 1}], effect: {:station_add_charge_counters}}`.
  2. `station_threshold_ability` (`templates/abilities.yaml`): `"{n:pos_number}+ | {inner:station_body}"` -> `%{kind: :station_striation, threshold: "$n", abilities: "$inner"}` (intermediate compiled marker folded during card assembly — see below!).
  - **Normalizer (`Preme.Templates.Normalizer`):** Add `"Planet"` to `@self_ref_nouns` (and `@generic_self_ref_nouns` / subtype self-reference resolution alongside `"Spacecraft"`).
  - **D20 collision gate (`Preme.Templates`, `Preme.Templates.Matcher` — Planner Trap #1):**
    - In `Preme.Templates.compile/3`, scan `norm_abilities` upfront for `station_card? = Enum.any?(norm_abilities, &(&1.text == "Station"))` and pass `station_card?: station_card?` to `Matcher.match/3`.
    - Gate `station_threshold_ability` strictly on `station_card? == true` so D20 roll-table lines (`"15+ | ..."`, `"20+ | ..."` on *Druid of the Emerald Grove* / *Wyll's Reversal*) **never** match `station_threshold_ability`!
  - **`:station_body` slot (`Preme.Templates.Slots`):** Recursively matches the text after `"{n}+ | "` via `Matcher.match/3` (`spell_card?: false`), accepting keyword lines (`Flying`, `Flying, haste`), static abilities (`<+1/+1 to other friendly creatures>`), triggered abilities (`Whenever you cast an artifact spell, ...`), and activated abilities (`{1}{R}, {T}, Sacrifice a land: ...`), returning the compiled inner ability (and propagating its `trace_tags`).
- **Where it plugs in:**
  - **Card assembly & multi-line striation folding (`Preme.CardLoader` / `Preme.Templates` — CR 722.1–4, Planner Trap #1):**
    - When `abilities` on a card contains a `station?: true` ability:
      1. **Move printed P/T to `station_pt` (CR 722.2c):** If `is_integer(populated.power) and is_integer(populated.toughness)`, set `station_pt: {populated.power, populated.toughness}, power: nil, toughness: nil`! Off the battlefield (hand, graveyard, library, stack, exile) and below threshold on `:battlefield`, the Spacecraft is a noncreature Artifact with `power: nil, toughness: nil` (refused by *Zombify*, *Essence Scatter*, *Squad Rallier*; legal for *Duress*, *Negate*, *Gravkill*; animated by *Alloy Animist* uses 4/4 instead of printed P/T!).
      2. **Fold trailing abilities into their preceding striation (CR 722.2a–b, 722.3):** Walk the card's ordered abilities:
         - Every ability appearing **before** the first `%{kind: :station_striation}` (ETB triggers, mana abilities, `Station` itself) stays unconditional (CR 722.4).
         - Each `%{kind: :station_striation, threshold: n, line: strat_line, abilities: first_ab}` absorbs every subsequent ability up to the next `:station_striation` or end of card (covering all 17 multi-line Spacecraft such as *Debris Field Crusher* L4, *Class-4 Tactical Cube* L4, *Uthros Research Craft* L4, and *Sledge-Class Seedship* L3!), preserving each inner ability's original Oracle `line` number!
         - Convert each striation into a `:static` ability on `:battlefield` with `condition: {:cmp, :gte, {:object_stat, {:counters, "charge"}, :self}, n}` and `filter: :self`, granting:
           - all inner keywords (`{:layer6, {:grant_keyword, kw}}`) and non-keyword abilities (`{:layer6, {:grant_ability, Map.put(inner_ab, :preserve_line?, true)}}` keeping `inner_ab.line`; `grant_stamped_ability/4` omits `from_object_id`/`from_entity_id`/`from_line` on self-grants where `from_oid == acc.object_id`, so `{ ability: crusher, line: 4 }` and `{ ability: kavaron, line: 4 }` have `from_eid == nil`!),
           - plus, on the **last** striation whenever `station_pt != nil` (CR 722.2b), `{:layer4, {:type_change, %{card_types: {:add, [:creature]}, subtypes: :keep}}}` and `{:layer7b, {:set_base_pt, station_pt}}`! (Planets like *Kavaron, Memorial World* have `station_pt: nil`, so they unlock their striation abilities without becoming creatures per CR 722.2a!)
         - Because `station_pt` and the folded `:static` abilities live on `%CardDefinition{}` (`base`), CR 707.2 copy effects (*Rite of Replication*, *Mirage Mirror*) automatically copy the striations and `station_pt` without copying charge counters or animated creature status!
  - **Station activation & resolution (`Preme.Stack`, `Preme.LegalActions`, `Preme.Effects.VM` — CR 702.184a, 302.6, 602.5a, 608.2h):**
    - `timing: :sorcery` enforces `Turn.sorcery_timing_check/2` (refused on opponent's turn, combat, or non-empty stack).
    - Cost `{:tap_objects, {:and, [:other, :permanent, {:type, :creature}, {:controller, :you}, {:not, :tapped}]}, 1}`:
      - Requires another untapped creature controlled by `player_id` (refuses `:self` even once animated, tapped creatures, noncreatures, opponents' creatures; **allows** summoning-sick creatures because tapping via cost is NOT `{T}` per CR 302.6 / 602.5a!).
      - Uses existing `activate.tap` (`:tap_objects` cost prompt in `Preme.Stack` / `Preme.Oracle.StepExecutor`, mirroring Crew).
      - Records `tapped_cost_oids: [tapped_oid]` on `stack_data` and taps `tapped_oid` via `%Events.TapPermanent{}` before priority passes.
    - Resolution (`{:station_add_charge_counters}` in `VM`):
      - Read `tapped_oid`'s power at resolution time from live `Characteristics.get(state, tapped_oid)` (falling back to `state.lki[tapped_oid].characteristics` if it left the battlefield before resolution per CR 608.2h / ruling `4cd72165`).
      - Clamp `n = max(power || 0, 0)` (CR 107.1b / ruling `8186dbbd`: 0 or negative power adds 0 counters and never removes existing charge counters).
      - If `n > 0` and `ctx.source_object_id` is still live on `:battlefield`, emit `%Events.AddCounter{object_id: ctx.source_object_id, kind: "charge", amount: n, by_player_id: ctx.controller_id, from_effect?: true}`.
    - Station remains activatable even at or above the highest threshold (CR 722.4). Reaching threshold changes types of an existing permanent (never emitting `MoveZone`, so creature-ETB triggers like *Dazzling Angel* do not fire, and summoning sickness checks `controlled_since_turn_start` per CR 302.6).
- **CR rules:** CR 702.184a–b, CR 722.1–4, CR 107.1b, CR 205.3g, CR 205.3i, CR 208.3, CR 302.6, CR 307.5, CR 508.1a, CR 509.1a, CR 602.2, CR 602.5a, CR 602.5d, CR 603.6a, CR 608.2h, CR 613.1d, CR 613.4b, CR 707.2.

---

### 29.10 Block 10 — Optional ETB Costs, Reveals & Returns (`etb_optional_cost_or_tapped`, CR 614.1c–d, 614.12, 614.12a–b, 614.13, 614.13a, 118.3, 119.4, 400.3, 616.1, 701.20a–c, 704.5a, 704.5m)

- **State / Actions / Events / Replacements:**
  - Add three self-ETB replacement transforms to `Preme.IR.Op.replacement_transform()`, `Preme.IR.Validator`, `Preme.Templates.Loader`, and `Preme.Replacements`:
    1. `{:optional_pay_life_or_tapped, pos_integer()}`
    2. `{:optional_reveal_from_hand_or_tapped, Predicate.t(), Predicate.t() | nil}`
    3. `{:optional_return_permanent_for_counters, Predicate.t(), String.t(), value_expr()}`
  - Keep `side_events: [Events.event()]` separate from the primary entering `%Events.MoveZone{}` inside `Preme.Replacements`'s sub-event plan entries (pre-entry side effects emitted by an ETB replacement — `%Events.LifeChange{delta: -n, reason: :cost}`, `%Events.CardsShown{viewers: all_players, reason: :reveal}`, or `%Events.MoveZone{to: {:hand, owner_id}, reason: :replacement}`). During `Replacements.finalize/1`, re-wrap the primary entering event via `attach_move(original, primary_done)` FIRST so `%Events.PlayLand{move: move}` is preserved (incrementing `lands_played_this_turn` per CR 305.2!), and route `MoveZone` / `LifeChange` side effects through Stage 1 replacement handling (e.g., via `EventPipeline.execute_sub_event/3` before executing the entering `MoveZone` / `PlayLand`) so returning an Unearthed creature with *Rescuer Sphinx* still exiles it per CR 702.84a and life-loss replacements still apply!
  - Track `reserved_life_paid: %{Player.id() => non_neg_integer()}` and `reserved_return_oids: MapSet.t(GameObject.object_id())` inside `Preme.Replacements`'s batch planner to enforce CR 614.12b on simultaneous entries.
- **Templates & Slots (4 — `etb-optional-costs-1` + `:hand_reveal_card` slot):**
  1. `as_enters_pay_life_or_tapped` (`templates/abilities.yaml`): `"As {SELF} enters, you may pay {n:pos_number} life. If you don't, it enters tapped."` -> `%{kind: :replacement, event: :enters_battlefield, applies_to: :self, replace_with: {:optional_pay_life_or_tapped, "$n"}}` (*Breeding Pool* + all 10 Shocklands).
  2. `as_enters_reveal_card_or_tapped` (`templates/abilities.yaml`): `"As {SELF} enters, you may reveal {filter:hand_reveal_card} card from your hand. If you don't, {SELF} enters tapped."` -> `replace_with: {:optional_reveal_from_hand_or_tapped, "$filter", nil}` (*Flamekin Village*, all 10 Snarls, Lorwyn tribal reveal lands).
  3. `as_enters_reveal_or_control_tapped` (`templates/abilities.yaml`): `"As {SELF} enters, you may reveal a {st:permanent_subtype} card from your hand. {SELF} enters tapped unless you revealed a {=st} card this way or you control a {=st}."` -> `replace_with: {:optional_reveal_from_hand_or_tapped, {:subtype, "$st"}, {:and, [:permanent, {:controller, :you}, {:subtype, "$st"}]}}` (*Fortified Beachhead*, *Temple of the Dragon Queen*). Note backreference `{=st}` validated in `Preme.Templates.Matcher` so both subtype positions match identically.
  4. `as_enters_return_perm_with_counter` (`templates/abilities.yaml`): `"As {SELF} enters, you may return {filter:choose_own_permanent} you control to its owner's hand. If you do, {SELF} enters with {count:singular_one} {k:counter_kind} counter on it."` -> `replace_with: {:optional_return_permanent_for_counters, "$filter", "$k", "$count"}` (*Rescuer Sphinx*).
  - **New slot `:hand_reveal_card` (`Preme.Templates.Slots`):** accepts `"a/an {st:permanent_subtype}"` (`"an Elemental"`, `"a Goblin"`, `"a Faerie"`, `"a Giant"`, `"an Elf"`, `"a Merfolk"`, `"a Treefolk"`, `"a Soldier"`, `"a Dragon"`, `"a Kithkin"`) -> `{:subtype, st}` OR `"a/an {st1:basic_land_type} or {st2:basic_land_type}"` (`"an Island or Swamp"`, `"a Swamp or Forest"`, etc.) -> `{:or, [{:subtype, st1}, {:subtype, st2}]}`.
- **Where it plugs in (`Preme.Replacements`, `Preme.EventPipeline`):**
  1. **`{:optional_pay_life_or_tapped, n}` (CR 614.1c / 614.12a / 119.4):**
     - Check available life `player.life - Map.get(plan.reserved_life_paid, pid, 0) >= n` (CR 119.4 / 614.12b).
     - If insufficient (e.g., at 1 life): do **not** prompt; set `enters_tapped?: true` directly.
     - If sufficient: **always** prompt `%Prompt{kind: :pay_optional_cost, options: %{allow_mana_abilities?: false, has_x?: false, mana_cost: %{}, life_cost: n, energy_cost: 0, cost: [{:pay_life, n}], non_mana_payable?: true, pool: %{}, usable_pool: %{}}}` (matching `VM`'s option shape so `StepExecutor.execute_pay_optional_cost/6` and `verify_optional_pool_rejection/6` work uniformly, answered via `choices.<p>.pay_cost: true | false`) — even if `ev.enters_tapped?` is already `true` (e.g., put onto battlefield tapped by *Ulvenwald Hydra* per ruling `1063a796`, or after *Root Maze*!).
     - On `true | {:auto_pay, _} | %{pay: %{}}`: reserve `n` life in `plan.reserved_life_paid`, append `%Events.LifeChange{player_id: pid, delta: -n, reason: :cost}` to `sub.side_events` (reducing life and triggering SBA `704.5a` if life hits 0!), and leave `ev.enters_tapped?` unchanged (does NOT clear `enters_tapped?: true` set by *Root Maze* or *Ulvenwald Hydra*).
     - On `false | :decline`: set `ev.enters_tapped?: true`.
  2. **`{:optional_reveal_from_hand_or_tapped, reveal_pred, or_control_pred}` (CR 614.1c / 614.12a / 701.20a–c):**
     - Collect legal reveal candidates in `Zones.ids(state, {:hand, pid})` matching `reveal_pred` and excluding `ev.object_id` (the entering card itself; note simultaneously entering cards from hand such as *Manabond*'s *Forest* ARE still in `{:hand, pid}` during Stage 1 planning and remain legal candidates per ruling `5de6014e`!).
     - If `candidates != []`: prompt `%Prompt{kind: :choose_objects, options: %{candidates: candidates, min: 0, max: 1, reason: :reveal}}` (answered via `choices.<p>.choose: [card]` or `[]`, even if `or_control_pred` is already satisfied on *Fortified Beachhead* / *Temple of the Dragon Queen* or `ev.enters_tapped?` is already `true` per ruling `affa2b2d`!).
       - If `[chosen_oid]`: append `%Events.CardsShown{entity_ids: [chosen_obj.entity_id], viewers: state.turn_order, reason: :reveal, from_library?: false}` to `sub.side_events` (D13 `shown_to: [alice, bob]`, stays `visible_to: [owner]`) and do NOT set `enters_tapped?: true`.
       - If `[]`: set `ev.enters_tapped?: true` **unless** `or_control_pred != nil` and `pid` currently controls a matching permanent on `:battlefield` in `state` (excluding simultaneously entering objects not yet on `:battlefield`, CR 614.12).
     - If `candidates == []`: do not prompt; set `ev.enters_tapped?: true` unless `or_control_pred != nil` and `pid` currently controls a matching permanent on `:battlefield`.
  3. **`{:optional_return_permanent_for_counters, perm_pred, kind, count_expr}` (CR 614.1c / 614.12a / 614.13 / 614.13a / 400.3):**
     - Collect legal return candidates from `Zones.ids(state, :battlefield)` (inherently excluding `{SELF}` and any simultaneously entering permanents per CR 614.13a!) matching `{:and, [:permanent, {:controller, :you}, perm_pred]}` and not in `plan.reserved_return_oids`.
     - If `candidates == []`: do not prompt; enter with no extra counters.
     - If `candidates != []`: prompt `%Prompt{kind: :choose_objects, options: %{candidates: candidates, min: 0, max: 1, reason: :return}}` (answered via `choices.<p>.return: [perm]` or `[]` — `StepExecutor` line 4987 already routes `reason: :return` to `"return"`!).
       - If `[ret_oid]`: mark `ret_oid` in `plan.reserved_return_oids`, append `%Events.MoveZone{object_id: ret_oid, to: {:hand, ret_obj.owner_id}, controller_id: ret_obj.owner_id, reason: :replacement}` to `sub.side_events` (returning stolen permanents to their **owner's** hand per CR 400.3, and executing BEFORE the entering permanent enters so *Dazzling Angel* is already in hand in `after_state` and never triggers for *Rescuer Sphinx*'s entry!), and add `count` counters of `kind` to `ev.enters_with_counters` (interacting naturally with *Doubling Season*).
       - If `[]`: leave `ev` unchanged.
  4. **CR 616.1 replacement ordering (`commuting_self_etb_mod?/1`):**
     - Mark `{:optional_reveal_from_hand_or_tapped, _, _}` commuting with `{:choose, :color}` / `{:choose, :creature_type}` on the **same** entering permanent when `not has_global_etb_or_counter_replacement?(sctx)` (so *Temple of the Dragon Queen*'s line 1 reveal and line 2 choose-a-color do not emit a spurious `:choose_replacement` prompt!).
     - External replacements such as *Root Maze* (`global` `:enters` replacement) set `has_global_etb_or_counter_replacement?(sctx) == true` and DO prompt `:choose_replacement` with `replacement_order: [pool, maze]` / `[maze, crypt]`.
- **CR rules:** CR 614.1c–d, CR 614.12, CR 614.12a–b, CR 614.13, CR 614.13a, CR 616.1, CR 118.3, CR 119.4, CR 400.3, CR 701.20a–c, CR 704.5a, CR 704.5m.

---

### 29.11 Block 11 — Spell Additional Costs Paid Directly (`plumbing:loader_additional_cost_direct`, CR 118.3, 118.8, 118.8d, 118.9d, 202.3, 400.3, 601.2a–b, 601.2f–i, 701.6b, 701.9a, 701.13a, 701.20a–b, 701.21a, 734.1)

- **State / Actions / Events / Replacements:**
  - Add 5 cost elements to `Preme.IR.Op.cost_element()`, `Preme.IR.Validator`, `Preme.Templates.Loader`:
    1. `{:return_to_hand, Predicate.t(), pos_integer()}`
    2. `{:exile_from_graveyard, Predicate.t(), pos_integer()}`
    3. `{:exile_permanent, Predicate.t(), pos_integer()}`
    4. `{:add_counters_other, Predicate.t(), String.t(), pos_integer()}`
    5. `{:reveal_from_hand, Predicate.t(), pos_integer()}`
  - Record `revealed_cost_object_ids: [GameObject.object_id()]` on `stack_data` when `{:reveal_from_hand, _, _}` is paid on a spell (CR 701.20a–b: cards revealed from hand as an additional cost remain continuously revealed while the spell is on `:stack`, reverting when it leaves `:stack`!).
- **Templates & Slots (0 new YAML template IDs; pure runtime & slot widening):**
  - Existing `additional_cost_single` and `additional_cost_choice` in `templates/abilities.yaml` automatically match all ~59 newly compiling cards once `Slots` and `Loader` are widened.
  - Extend `Preme.Templates.Loader.@additional_cost_choice_ids` (`loader.ex:5391`) with `"pay_life" => :pay_life`, `"exile" => :exile`, `"reveal" => :reveal`, `"return" => :return`, and `"put_counter" => :put_counter`.
  - Widen `Preme.Templates.Slots.parse_value(:additional_cost, ...)` (`slots.ex:1400`) to accept:
    - `"sacrifice a/an <filter>"` (`artifact or creature`, `artifact`, `land`, `creature or enchantment`, `creature or land`, `creature or planeswalker`, `permanent`, `nonland permanent`, `<color> permanent`, `<CreatureType>`) -> `%{id: :sacrifice, cost: [{:sacrifice, pred, 1}]}`;
    - `"sacrifice {n:plural_number} creatures"` -> `%{id: :sacrifice, cost: [{:sacrifice, {:and, [:permanent, {:type, :creature}]}, n}]}`;
    - `"return a/an (permanent | land | creature) you control to its owner's hand"` -> `%{id: :return, cost: [{:return_to_hand, pred, 1}]}`;
    - `"exile (a creature card | {n:plural_number} [creature ]cards) from your graveyard"` -> `%{id: :exile, cost: [{:exile_from_graveyard, pred, n}]}`;
    - `"exile a creature you control"` -> `%{id: :exile, cost: [{:exile_permanent, {:and, [:permanent, {:type, :creature}]}, 1}]}`;
    - `"discard a land card"` / `"discard {n:plural_number} cards"` -> `%{id: :discard, cost: [{:discard, pred, n}]}`;
    - `"pay {n:pos_number} life"` -> `%{id: :pay_life, cost: [{:pay_life, n}]}`;
    - `"put a/an {k:counter_kind} counter on a creature you control"` -> `%{id: :put_counter, cost: [{:add_counters_other, {:and, [:permanent, {:type, :creature}]}, k, 1}]}`;
    - `"reveal a/an {st:creature_type} card from your hand"` -> `%{id: :reveal, cost: [{:reveal_from_hand, {:and, [:card, {:subtype, st}]}, 1}]}`.
- **Where it plugs in:**
  - **`Preme.Stack`, `Preme.CostSolver`, `Preme.LegalActions` (CR 601.2a–i, CR 118.8):**
    - **Upfront & post-`:pay_mana` (CR 601.2h) affordability checks:**
      - Because the spell moves from `{:hand, pid}` to `:stack` at CR 601.2a before additional costs are checked/paid, `{:discard, pred, n}` and `{:reveal_from_hand, pred, n}` naturally exclude the cast spell itself (so *Bitter Triumph*, *Cathartic Reunion*, and *Silvergill Adept* can never discard or reveal themselves!).
      - At CR 601.2b, keep each currently affordable additional-cost choice. For a shortfall, try the remaining announcement with the legal-action driver. Its payment search can find mana abilities that supply life or other resources before CR 601.2h. Keep unresolved branches and reject only proven failures. Emit `:choose_additional_cost` even for one remaining option and reject the cast if none remain.
      - Before showing targets when a non-mana resource is missing, the driver tries the target choices through cost locking. Reaching a mana prompt suffices to keep the selection open. This avoids offering a target prompt that rejects every answer when a free cast cannot meet a mandatory cost.
      - Only the locked total after increases and reductions determines whether the mana window opens (CR 118.9d, 601.2f–g). With a zero total, check joint non-mana costs at once after locking. Otherwise check them against the live state after mana abilities (CR 119.4, 601.2h).
      - Enforce exact distinct-object counts (`count: n`, rejecting duplicates like `[cub_a, cub_a]` or wrong counts `[cub_c]` / `[cub_b, cub_c]`).
    - **Interactive cost prompts & execution (`Preme.Stack`):**
      - `{:return_to_hand, pred, n}` -> `:pay_cost_objects` (`cost_kind: :return`, answered via `choices.<p>.return`), moving each chosen controlled permanent to `{:hand, obj.owner_id}` (`reason: :cost`, CR 400.3 — returns stolen permanents to owner's hand before priority passes!).
      - `{:exile_from_graveyard, pred, n}` -> `:pay_cost_objects` (`cost_kind: :exile_from_graveyard`, answered via `choices.<p>.choose`), moving matching cards from `{:graveyard, pid}` to `:exile` (`reason: :cost`).
      - `{:exile_permanent, pred, n}` -> `:pay_cost_objects` (`cost_kind: :exile_permanent`, answered via `choices.<p>.choose`), moving matching controlled `:battlefield` permanents to `:exile` (`reason: :cost`, never triggering `:dies`).
      - `{:add_counters_other, pred, kind, n}` -> `:pay_cost_objects` (`cost_kind: :add_counters_other`, answered via `choices.<p>.choose`), emitting `%Events.AddCounter{object_id: chosen_oid, kind: kind, amount: n, by_player_id: pid, from_effect?: false}` (kills at 0 toughness via SBA `704.5f` before priority passes; not doubled by *Doubling Season*; not refunded if spell is countered!).
      - `{:reveal_from_hand, pred, n}` -> `:pay_cost_objects` (`cost_kind: :reveal_from_hand`, answered via `choices.<p>.choose`), emitting `%Events.CardsShown{entity_ids: eids, viewers: state.turn_order, reason: :reveal, from_library?: false}` and storing `revealed_cost_object_ids: chosen_oids` on the spell's `stack_data` (reversible under CR 734.1, which restricts non-reversibility to cards revealed from a library).
    - **CR 701.20a–b continuous reveal on `:stack` (`Preme.Projection`, `Preme.Oracle.Expectations`):**
      - Extend `Projection.revealed_by_stack_ability?/2` (`projection.ex:94`) to also return `true` when any `:stack` spell (`kind: :card`) has `object_id in Map.get(sd, :revealed_cost_object_ids, [])` (and mirror the same check in `Expectations.revealed_by_stack_ability_in_projection?/3` + `Projection.Events` / `project_stack_entry` exposing `revealed_cost_cards` so `visible_to: [alice, bob]` passes while *Silvergill Adept* is on `:stack` and drops back to `[alice]` as soon as it resolves or leaves `:stack`!).
- **CR rules:** CR 118.3, CR 118.8, CR 118.8d, CR 118.9d, CR 202.3, CR 400.3, CR 601.2a–b, CR 601.2f–i, CR 701.6b, CR 701.9a, CR 701.13a, CR 701.20a–b, CR 701.21a, CR 704.5f, CR 734.1.

---

### 29.12 Block 12 — Existential Opponent & Any-Player Conditions (`cond_any_opponent_has`, CR 102.2, 122.1f, 202.2b, 202.3, 508.1c, 509.1b, 601.2f, 602.5, 603.4, 604.2, 608.2b, 608.2h, 613.1f, 613.4c, 614.1d, 614.12)

- **State / Actions / Events / Replacements:**
  - `Preme.TurnHistory`: add `cards_discarded: %{optional(Player.id()) => non_neg_integer()}` (default `%{}`), incremented in `TurnHistory.record_event/2` on `%Events.DiscardCard{player_id: pid}` (reset each turn on `TurnStarted`), plus helper `TurnHistory.cards_discarded(history, pid)`.
  - Add general N-player existential condition `{:any_player_satisfies, :opponent | :any_player, player_cond()}` to `Preme.IR.Op.cond_expr()`, `Preme.IR.Validator`, `Preme.Templates.Loader`, and `Preme.IR.Eval`, where `player_cond()` supports:
    - `{:life_cmp, cmp_op(), non_neg_integer()}`
    - `{:player_counter_cmp, String.t(), cmp_op(), non_neg_integer()}` (`"is poisoned"` -> `{:player_counter_cmp, "poison", :gte, 1}` per CR 122.1f)
    - `{:zone_count_cmp, :hand | :graveyard, cmp_op(), non_neg_integer()}`
    - `{:controls_count_cmp, Predicate.t(), cmp_op(), non_neg_integer()}`
    - `{:controls_more_than_controller, Predicate.t()}`
    - `:more_life_than_controller`
    - `:more_cards_in_hand_than_controller`
    - `:discarded_card_this_turn`
    - `:lost_life_this_turn`
    - `:dealt_damage_this_turn` (reusing Batch R's `TurnHistory.damage_dealt_to_players`)
  - Add conditional Layer 7c modifier `{:layer7c, {:modify_pt_conditional, cond_expr(), {integer(), integer()}, {integer(), integer()}}}` (or compile `static_pt_instead_as_long_as` into a `:static_group` of two mutually exclusive statics: `condition: {:not, "$cond"}` -> `base`, and `condition: "$cond"` -> `alt`! Using `:static_group` reuses existing `Preme.Layers` conditional statics with ZERO new modification variants and guarantees `base` and `alt` never stack!).
- **Templates & Slots (5 — `opponent-conditions-1` + existential slot widenings):**
  1. `self_enters_tapped_unless_cond` (`templates/abilities.yaml`): `"{SELF} enters tapped unless {cond:unless_condition}."` -> `%{kind: :replacement, event: :enters_battlefield, applies_to: :self, condition: {:not, "$cond"}, replace_with: :enters_tapped}` (*Raucous Carnival* + 9 Verge/Check-life lands).
  2. `static_cant_attack_or_block_unless` (`templates/abilities.yaml`): `"{target:static_singular} can't attack or block unless {cond:static_condition}."` -> `:static` (`filter: "$target", condition: {:not, "$cond"}, modifications: [{:rule, :cant_attack}, {:rule, :cant_block}]`) (*Lupine Prototype*, *Drownyard Behemoth*-style).
  3. `static_pt_instead_as_long_as` (`templates/abilities.yaml`): `"{target:static_singular} gets {base:pt_mod}. It gets {alt:pt_mod} instead as long as {cond:static_condition}."` -> `:static_group` with two `:static` entries (`condition: {:not, "$cond"}` -> `base`, `condition: "$cond"` -> `alt`, never stacking!) (*Mind Carver*).
  4. `static_as_long_as_additional_pt_keywords` (`templates/abilities.yaml`): `"As long as {cond:static_condition}, {target:static_singular} gets an additional {pt:pt_mod} and has {kws:keyword_list}."` -> `:static` (`filter: "$target", condition: "$cond", modifications: [{:layer7c, {:modify_pt, "$pt"}}, ["layer6_keywords", "$kws"]]`) (*Zealot's Conviction*).
  5. `static_as_long_as_plural_keywords` (`templates/abilities.yaml`): `"As long as {cond:static_condition}, {target:static_plural} have {kws:keyword_list}."` -> `:static` (`filter: "$target", condition: "$cond", modifications: [["layer6_keywords", "$kws"]]`) (*Skrelv's Hive*).
  - **Slots (`Preme.Templates.Slots`):**
    - Extend `:static_condition`, `:if_condition`, and `:activation_condition` with all 12 existential opponent/any-player phrases from `plan.yaml` (`(a player | an opponent) has {n} or less life`, `(a player | an opponent) has no cards in hand`, `an opponent has {n} or more cards in their graveyard`, `an opponent has {n} or more poison counters`, `an opponent is poisoned`, `an opponent controls {n} or more (creatures | lands | artifacts | enchantments | permanents)`, `an opponent controls a ({c:color} | multicolored) permanent`, `an opponent controls more (lands | creatures) than you`, `an opponent has more (life | cards in hand) than you`, `an opponent discarded a card this turn`, `an opponent lost life this turn`, `an opponent was dealt damage this turn`).
    - **Staged `wave-proposed.yaml` hygiene for `:unless_condition`:** Scope `:unless_condition` strictly to existential player/opponent conditions (e.g., `a player has {n} or less life`) — **never** `"you control a ..."` — so `self_enters_tapped_unless_cond` has ZERO overlap or ambiguity with the three staged `self_enters_tapped_unless_*subtype*` entries in `data/pass/wave-proposed.yaml`!
- **Where it plugs in:**
  - `Preme.IR.Eval.eval_bool_checked/4`: evaluate `{:any_player_satisfies, scope, pcond}` by enumerating candidate live non-lost players in `state.turn_order` (D17 N-player: all non-lost players for `:any_player`, or all non-lost `pid != ctrl` for `:opponent`), returning `Enum.any?(candidates, &eval_player_cond(state, &1, ctrl, pcond, ctx))`.
    - For `:controls_count_cmp` / `:controls_more_than_controller`: evaluate permanent types/colors via effective `Characteristics` (using `ctx.chars_map` when called inside `Preme.Layers` to avoid re-entrant Layer recursion — and verify `eval_player_cond` uses `Characteristics.all(state)` outside Layers, so *Oakhame Adversary* recognizes colored creatures while ignoring colorless Forests per CR 202.2b!).
    - Inside `Preme.Layers`, ensure Layer 4/5 characteristics are already applied when evaluating `:static` Layer 6 / 7c / Rule conditions (already true in PREME's ordered layer pipeline!), and `Layers.fast_path?/1` already returns `false` whenever any `:battlefield` object has a `:static` / `:static_group` ability.
  - `Preme.Triggers`: intervening-`if` triggers (*Loyal Warhound*, *Tinybones, Trinket Thief*) already check `condition` at both trigger time and resolution (CR 603.4).
  - `Preme.CostModifiers`: `self_cost_reduction_if` (*Into the Story*, *Distorted Curiosity*, *Oakhame Adversary*) already evaluates `condition` via `IR.Eval` during CR 601.2f while keeping `mana_value` unchanged (CR 202.3).
  - `Preme.Stack`: `Activate only if` (*Merfolk Windrobber*, *Tectonic Edge*, *Sinew Dancer*) already evaluates `activation_condition` at activation time only (CR 602.5, not rechecked on resolution per CR 608.2b).
- **CR rules:** CR 102.2, CR 122.1f, CR 202.2b, CR 202.3, CR 508.1c, CR 509.1b, CR 601.2f, CR 602.5, CR 603.4, CR 604.2, CR 608.2b, CR 608.2h, CR 613.1f, CR 613.4c, CR 614.1d, CR 614.12.

---

### 29.13 Block 13 — One-Shot Skip-Next-Untap Effects (`skip_next_untap_one_shot`, CR 502.3, 605.1a, 610.1, 611.1, 611.2a, 611.2c, 613.11, 400.7, 614.7)

- **State / Actions / Events / Replacements:**
  - `Preme.ContinuousEffect`: add duration `{:until_next_untap_step, :any_controller | {:player, Player.id()}}`.
  - Add `{:controller, {:player, Player.id()}}` to `Preme.Predicate` so dynamic CR 611.2c mass filters can name a target player while keeping `ContinuousEffect.controller_id` accurately equal to the effect's caster (`ctx.controller_id`, CR 109.5 / CR 800.4a / D17).
  - Add IR ops `{:skip_next_untap, subject_expr(), :controllers_next | :your_next}` and `{:skip_next_untap_mass, Predicate.t(), :your_next | {:player_next, subject_expr()}}` (reusing the engine's existing `{:rule, :doesnt_untap_in_untap_step}` modification!) to `Preme.IR.Op`, `Preme.IR.Validator`, `Preme.Templates.Loader`, and `Preme.Effects.VM`.
  - Extend `%Events.ExpireContinuousEffects{}` to accept `duration: {:until_next_untap_step, Player.id()}` (and optional `controlled_oids: MapSet.t(GameObject.object_id())`).
- **Templates & Slots (6 — `skip-next-untap-1` + 2 new slots):**
  1. `skip_next_untap_controller` (`templates/clauses.yaml`): `"{target:object_subject} doesn't untap during its controller's next untap step."` -> `{:skip_next_untap, "$target", :controllers_next}` (*Press for Answers*).
  2. `skip_next_untap_your` (`templates/clauses.yaml`): `"{target:object_subject} doesn't untap during your next untap step."` -> `{:skip_next_untap, "$target", :your_next}` (*Cinder Marsh* + Tempest/Kamigawa tap-duals).
  3. `and_self_skip_next_untap_your` (`templates/clauses.yaml`, `continuation_mode: :and_self_only`): `"Doesn't untap during your next untap step."` -> `{:skip_next_untap, :self, :your_next}` (*Reveka, Wizard Savant*, *Homarid Warrior*).
  4. `skip_next_untap_plural_controller` (`templates/clauses.yaml`): `"{target:plural_anaphoric_subject} don't untap during their controller's next untap step."` (plus `alt_patterns`: `"{target:plural_anaphoric_subject} don't untap during their controllers' next untap steps."`) -> `{:skip_next_untap, "$target", :controllers_next}` (*Decision Paralysis*).
  5. `skip_next_untap_mass_your` (`templates/clauses.yaml`): `"{target:plural_object_subject} don't untap during your next untap step."` -> `{:skip_next_untap_mass, "$target", :your_next}` (*Bontu's Last Reckoning*).
  6. `skip_next_untap_mass_player` (`templates/clauses.yaml`): `"{target:player_controlled_mass_subject} don't untap during their next untap step."` -> `{:skip_next_untap_mass_player, "$target"}` (where `"$target"` carries `{pred, {:slot, sid}}` with `sid` allocated dynamically via `Matcher.alloc_target_slot/6`, never hardcoded to `:t1`!) (*Mana Vapors*).
  - **New slots (`Preme.Templates.Slots` & `Preme.Templates.Matcher`):**
    - `:plural_anaphoric_subject`: preserves typed plural anaphora — `"Those creatures"` -> `{:anaphoric, :those_creatures}`, `"Those permanents"` -> `{:anaphoric, :those_permanents}`, `"They"` -> `{:anaphoric, :they}` — validated by `Matcher` against the preceding multi-target slot's filter (or a `:let`-bound mass object set so mutations like tapping in an earlier clause cannot drop affected objects!).
    - `:player_controlled_mass_subject`: accepts `"Lands target player controls"` and `"Creatures target player controls"`, returning a typed descriptor that `Matcher` expands via `Matcher.alloc_target_slot/6` into a `%TargetSpec{id: sid, filter: :player, count: 1}` plus `{type_pred, {:slot, sid}}` (so composing after an earlier target allocates `:t2` cleanly!).
    - Add `:and_self_only` continuation mode in `Matcher` (mirroring `:and_controller_only`) so `[tap for two damage with untap restriction]` composes cleanly via the `" and "` connector.
- **Where it plugs in:**
  - **CR 605.1a Mana Ability preservation (`Preme.Characteristics.mana_ability?/1` — Planner Trap #6):**
    - `:skip_next_untap` does **not** move library cards, does **not** require a target, and is not a loyalty ability — so `{T}: Add <color A> or <color B>. {SELF} doesn't untap during your next untap step.` (*Cinder Marsh*, *Cloudcrest Lake*, and all 10 Tempest/Kamigawa tap-duals) remains a true CR 605.1a mana ability that resolves immediately without using the stack!
  - **Registration (`Preme.Effects.VM`):**
    - **Object-specific (`{:skip_next_untap, subj, mode}`):** Resolve live battlefield `object_id`s from `subj` (skipping illegal/missing targets per CR 608.2b):
      - When `mode == :controllers_next`: register **one** `%ContinuousEffect{}` **per** resolved `oid` with `controller_id: ctx.controller_id`, `affected_object_ids: MapSet.new([oid])`, `duration: {:until_next_untap_step, :any_controller}`, `modifications: [{:rule, :doesnt_untap_in_untap_step}]`. Because each permanent gets its own effect, *Decision Paralysis* targeting one creature of Alice's and one of Bob's expires independently on each creature's own controller's next untap step, follows control changes (*Confiscate*), and resets on zone change (CR 400.7)!
      - When `mode == :your_next`: register `%ContinuousEffect{controller_id: ctx.controller_id, affected_object_ids: MapSet.new(oids), duration: {:until_next_untap_step, {:player, ctx.controller_id}}, modifications: [{:rule, :doesnt_untap_in_untap_step}]}`. Bound to the activator's next untap step (`{:player, ctx.controller_id}`), NOT following control change (*Cinder Marsh*, *Reveka* ruling `b7cae3ff`)!
    - **Mass rule-modifying (`{:skip_next_untap_mass, pred, mode}` / `{:skip_next_untap_mass_player, {type_pred, player_subj}}` — CR 611.2c / CR 613.11 / CR 109.5):**
      - Resolve `target_pid` (`ctx.controller_id` for `:your_next`, or the live target player for `player_subj`).
      - Register a **rule-modifying** `%ContinuousEffect{controller_id: ctx.controller_id, affected_object_ids: nil, filter: {:and, [:permanent, type_pred, {:controller, {:player, target_pid}}]}, duration: {:until_next_untap_step, {:player, target_pid}}, modifications: [{:rule, :doesnt_untap_in_untap_step}]}` (preserving `controller_id: ctx.controller_id` per CR 109.5 / CR 800.4a / D17!).
      - Because `affected_object_ids` is `nil`, `Preme.Layers` dynamically evaluates `filter` against ALL permanents `target_pid` controls during `target_pid`'s next untap step — including lands tapped or entering the battlefield **after** *Bontu's Last Reckoning* or *Mana Vapors* resolved (CR 611.2c)!
  - **Layer evaluation (`Preme.Layers`):**
    - Include `duration: eff.duration` in `Layers.floating_rule_effect_entry/1` so rule-effect evaluation sees the effect's untap scope.
    - For any floating rule effect entry with `duration: {:until_next_untap_step, untap_scope}` and `{:rule, :doesnt_untap_in_untap_step}`:
      - Apply to `rules.doesnt_untap_in_untap_step` **only** when `untap_scope == :any_controller` or `untap_scope == {:player, state.active_player_id}` (so an activator-bound `{:player, alice}` lock on a permanent Bob stole never blocks Bob's untap step, and never affects spells/abilities that untap permanents outside the untap step such as *Burst of Energy*!).
  - **Untap-step consumption (`Preme.Turn.start_turn/4`, `Preme.Turn.after_untap/3`, `Preme.EventPipeline`):**
    - During `Turn.start_turn/4`: `rules = Characteristics.rule_effects(state)` already excludes every permanent in `rules.doesnt_untap_in_untap_step` from `untap_events` (so locked permanents stay tapped and do not emit `UntapPermanent` or consume stun counters per CR 614.7). Capture `active_controlled_oids = MapSet.new(Characteristics.battlefield_for(state, active_pid), & &1.object_id)` into `after_untap`'s continuation ctx.
    - Inside `Turn.after_untap/3` (before `enter_step(:beginning, :upkeep)`): emit `%Events.ExpireContinuousEffects{duration: {:until_next_untap_step, active_pid}, controlled_oids: active_controlled_oids}` via `EventPipeline.apply_all/2`:
      - Removes **every** `%ContinuousEffect{duration: {:until_next_untap_step, {:player, ^active_pid}}}` (consuming even if the permanent was already untapped, stolen, or targeted twice — never stacking across two turns!).
      - Removes **every** `%ContinuousEffect{duration: {:until_next_untap_step, :any_controller}, affected_object_ids: oids}` where its sole `oid` is in `active_controlled_oids` **or** is no longer on `:battlefield` (consuming on its current controller's untap step even if already untapped via *Burst of Energy*, while keeping it intact if another player currently controls it!).
- **CR rules:** CR 502.3, CR 605.1a, CR 608.2b, CR 610.1, CR 611.1, CR 611.2a, CR 611.2c, CR 613.11, CR 614.7, CR 400.7.

---

### 29.14 Template Library, Provenance, `ScenarioGate`, & Staged `wave-proposed.yaml` Hygiene

- **31 binding templates** across 6 template families matching `oracle/scenarios/templates/*.yaml`:
  - `poison-and-wither-1` (7): `keyword:wither`, `keyword:infect`, `becomes_type_with_keywords_duration_still_land`, `keyword:toxic`, `create_creature_token_singular_with_keywords_and_ability`, `create_creature_token_plural_with_keywords_and_ability`, `sentence_duration_singular_pt_and_keywords`.
  - `persist-and-counters-1` (4): `remove_counter_singular`, `keyword:persist`, `keyword:undying`, `choose_any_number_gain_keywords_duration`.
  - `creature-keywords-1` (5): `keyword:intimidate`, `keyword:unleash`, `keyword:backup`, `station_ability`, `station_threshold_ability`.
  - `etb-optional-costs-1` (4): `as_enters_pay_life_or_tapped`, `as_enters_reveal_card_or_tapped`, `as_enters_reveal_or_control_tapped`, `as_enters_return_perm_with_counter`.
  - `opponent-conditions-1` (5): `self_enters_tapped_unless_cond`, `static_cant_attack_or_block_unless`, `static_pt_instead_as_long_as`, `static_as_long_as_additional_pt_keywords`, `static_as_long_as_plural_keywords`.
  - `skip-next-untap-1` (6): `skip_next_untap_controller`, `skip_next_untap_your`, `and_self_skip_next_untap_your`, `skip_next_untap_plural_controller`, `skip_next_untap_mass_your`, `skip_next_untap_mass_player`.
- **`ScenarioGate` (D5):**
  - Add `:wither`, `:infect`, `:persist`, `:undying`, `:intimidate`, `:unleash` to `templates/keywords.yaml` (auto-checked as `"keyword:<atom>"`).
  - Add `"keyword:toxic"` and `"keyword:backup"` to `Preme.Templates.Matcher.parameterized_keyword_ids/0` (`@builtin_template_tags`), emitting their tags into `meta.nested_template_ids` on both Stage 1 keyword lines and `:keyword` / `:keyword_list` slot parses so `ScenarioGate` passes with zero new entries in `baselines/template_scenario_exceptions.txt`.
- **Dry-run & pool baseline hygiene:**
  - Scope `:unless_condition` strictly away from `"you control ..."` so `self_enters_tapped_unless_cond` does not collide with staged `self_enters_tapped_unless_*subtype*` entries in `data/pass/wave-proposed.yaml`.
  - Verify `mix preme.dry_run data/pass/wave-proposed.yaml --pool vintage` passes cleanly; regenerate `baselines/pool_coverage.tsv` (purely additive ~426 cards, Foundations unchanged, all Tier 1 / Tier 2 fingerprints preserved).

---

### 29.15 Oracle Adapter Updates (`SCENARIOS.md` 2026-12-05 Wave 4 Entries)

1. **Spell additional cost returning a permanent & `"choose"` matching (`choices.return`, `choices.choose` — "from the mechanics wave 4 planner"):**
   - Ensure `Preme.Oracle.StepExecutor` routes `:pay_cost_objects` prompts with `cost_kind: :return` on `cast` steps (as well as `activate`) to `ChoicePool.pop_legal(pool, pid, "return")` / `illegal.return`, and routes `cost_kind: :exile_from_graveyard | :exile_permanent | :add_counters_other | :reveal_from_hand` to `"choose"` / `illegal.choose` via `translate_choose_entries/4` (so `{ match: ... }` filters work alongside card labels!).
2. **Typecycling counts as `cycling` and exposes variant names in `has` and `lacks` (CR 702.29f — "from the mechanics wave 4 writers"):**
   - `templates/abilities.yaml` `typecycling_ability` stays untouched (zero `pool_coverage.tsv` IR churn); `Layers.ability_keywords/1` derives both `:cycling` AND `{:typecycling, variant}` directly from `%{kind: :activated, cycling?: true, effect: {:search_library, :controller, filter, _}}` (`{:and, [:card, {:subtype, st}]} -> String.downcase(st)`, `{:and, [:card, {:type, ct}]} -> Atom.to_string(ct)`, `{:and, [:card, {:supertype, :basic}, {:type, :land}]} -> "basic land"`), and `Expectations.keyword_to_string({:typecycling, v})` returns `v <> "cycling"` (so both `has: [cycling]` and `has: [mountaincycling]` / `has: [basic landcycling]` work cleanly with no runtime-minted atoms!).
3. **`option: pay_life` and `"put_counter"` for additional-cost choices ("from the mechanics wave 4 writers"):**
   - `Preme.Templates.Loader.@additional_cost_choice_ids` maps `"pay_life" => :pay_life` and `"put_counter" => :put_counter`, `Preme.Templates.Slots` emits `id: :pay_life` / `:put_counter`, and `StepExecutor.translate_additional_cost_opt/1` / `ChoicePool` match `"pay_life"` and `"put_counter"` alongside `"sacrifice"`, `"discard"`, `"pay"`, `"reveal"`, `"exile"`, `"return"`.
4. **Player poison counters (`counters: { poison: n }`):**
   - Already supported in `Preme.Oracle.Setup`, `Preme.Oracle.Expectations`, and `Preme.Oracle.Preflight.@supported_player_counters`.
5. **Keyword expectation strings (`Preme.Oracle.Expectations.keyword_to_string/1`):**
   - Map `:wither -> "wither"`, `:infect -> "infect"`, `:persist -> "persist"`, `:undying -> "undying"`, `:intimidate -> "intimidate"`, `:unleash -> "unleash"`, `{:toxic, _} -> "toxic"`, `{:backup, _} -> "backup"`, `{:typecycling, v} -> v <> "cycling"`.
6. **Stack continuous reveal visibility (`Preme.Oracle.Expectations`):**
   - Extend `revealed_by_stack_ability_in_projection?/3` so a hand card revealed to pay a spell's `:reveal_from_hand` additional cost (*Silvergill Adept*) satisfies `visible_to: [alice, bob]` while the spell is on `:stack` and reverts to `[alice]` once the spell leaves `:stack`.

---

### 29.16 Projection, Invariant Checks, `LegalActions`, PIE Reference & Unit Test Plan

- **Projection & Checks (`Preme.Projection`, `Preme.Projection.Events`, `Preme.Projection.Descriptions`, `Preme.Projection.Details`, `Preme.Oracle.Checks`, `Preme.Oracle.PlainDataCheck`):**
  - Project `%Events.AddPlayerCounter{}` cleanly; expose `revealed_cost_cards` on projected `:stack` spell entries so `Projection.visible_to_with_rules/3` and `Checks` L2 stay consistent for CR 701.20a–b hand-reveal costs without leaking unrevealed hand cards.
  - Describe all new keywords (`:wither`, `:infect`, `:persist`, `:undying`, `{:toxic, n}`, `:intimidate`, `:unleash`, `{:backup, n}`), new cost elements (`:return_to_hand`, `:exile_from_graveyard`, `:exile_permanent`, `:add_counters_other`, `:reveal_from_hand`, `:tap_objects`), and `{:until_next_untap_step, _}` durations in `Descriptions` / `Details`; update `PlainDataCheck` allowlists (`valid_projected_keyword?/1`, `allowed_tuple?/2`, `plain_replacement_id?/1`).
- **`Preme.LegalActions`:**
  - Enumerate Station activations (sorcery speed, another untapped controlled creature, excluding self); enforce upfront affordability for all 5 new spell additional cost elements (and choice additional costs where at least one branch is affordable).
- **PIE reference (D16):**
  - Reviewed `../pie/docs/ARCHITECTURE.md`, `../pie/docs/FLOW.md`, and `../pie-research/pie-findings/README.md`. PREME retains its pure, event-pipelined architecture and avoids all documented PIE defects: simultaneous SBA `704.5f`/`704.5g` + `704.5q` with pre-SBA CR 704.8 LKI, structural CR 605.1a mana-ability recognition for *Cinder Marsh*-style tap-duals (#8), CR 601.2h post-`:pay_mana` re-validation for new spell additional costs (#12), CR 734.1 rollback preserving reversibility of hand reveals while keeping library reveals non-reversible (#17), and full Layer evaluation without fast-path leaks on `:unleash` or opponent-condition statics (#2, #4).
- **Fresh unit tests:**
  - Dedicated unit tests for:
    - `-1/-1` counters (Layer 7c P/T reduction, SBA 704.5f bypassing indestructible, SBA 704.5q cancellation preserving unrelated counters, simultaneous 704.5f/704.5g + 704.5q retaining both counters in LKI, `remove_counter_singular` no-op at 0, cost vs effect *Doubling Season*);
    - Wither (combat & noncombat `-1/-1` counters, LKI after source leaves, instant on stack, player/planeswalker unchanged, lifelink/deathtouch/prevention, redundancy);
    - Infect (player poison without `LifeChange` yet recorded in `TurnHistory.damage_dealt_to_players`, SBA 704.5c at 10 poison, creature `-1/-1` counters, planeswalker loyalty, infect + wither single set of counters, *Inkmoth Nexus* animation retaining `:land`);
    - Persist & Undying (returns under owner's control with counter, stops with counter, ignores other counter kinds, simultaneous SBA annihilation LKI blocks trigger, noncreature permanent via *One with the Stars*, graveyard exile / token cease / both persist+undying on same creature CR 400.7e, *Cauldron of Souls* 0 targets & partial illegality);
    - Toxic (`total_toxic_value` summing multiple `{:toxic, 1}` instances + Layer 6 ability loss, combat-player-only, double strike twice, damage doubling / partial vs full prevention, toxic + infect sum, Phyrexian Mite tokens with toxic + cant-block);
    - Intimidate (monocolored, multicolored, colorless/devoid blocked only by artifact creatures, Layer 4/5 changes, post-block color/keyword change does not undo block);
    - Unleash (optional ETB `may: true/false` from any zone, *Doubling Season*, any `+1/+1` counter blocks, `-1/-1` annihilation restores blocking, `fast_path?` safety, Layer 6 ability loss restores blocking without removing counter);
    - Backup (self vs other creature, printed-below only, printed-above & Aura/Equipment/copy-exception excluded, CR 702.165d lock-in at trigger stacking surviving death/ability loss, multiple backup instances on one line stacking granted triggers);
    - Station (sorcery speed, tap another including summoning sick, power at resolution / LKI / negative power clamp, `station_pt` nil off-battlefield and below threshold, multi-tier & multi-line striation folding, D20 lines never matching, Planets without P/T box, CR 707.2 copying striations without counters);
    - Optional ETB costs (Shockland pay/decline/1 life/2 life/Root Maze ordering/Ulvenwald Hydra tapped, Reveal land & Snarl simultaneous hand reveal + `shown_to`, *Fortified Beachhead* & *Temple of the Dragon Queen* reveal-or-control + commuting color choice, *Rescuer Sphinx* pre-entry return preventing ETB triggers & CR 614.13a excluding simultaneously entering permanents & CR 400.3 owner's hand);
    - Spell additional costs (all 5 new cost elements + choice additional costs + `pay_life` + *Silvergill Adept* CR 701.20a–b continuous stack reveal + cannot discard/reveal self + mandatory with *Omniscience* + not refunded on counter);
    - Existential opponent/any-player conditions (N-player `:any_player` vs `:opponent`, poison/corrupted, graveyard/hand/land/colored-permanent counts, `TurnHistory.cards_discarded`, intervening-`if` rechecked on resolution, `static_pt_instead_as_long_as` not stacking, cost reductions preserving `mana_value`);
    - Skip-next-untap one-shot effects (`:any_controller` vs `{:player, pid}` control-change divergence, consumption when already untapped or applied twice, external untap unaffected, CR 611.2c mass rule-modifying *Bontu's Last Reckoning* / *Mana Vapors* catching post-resolution lands, CR 605.1a *Cinder Marsh* mana ability, CR 400.7 zone change clearing lock).
