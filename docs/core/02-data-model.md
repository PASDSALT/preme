## 2. Data Model

### 2.1 Game State (`Preme.GameState`)

Root immutable struct (`format_version: 1`). Serializable via `:erlang.term_to_binary/1` and decodable with `:safe` (no anonymous functions, no runtime-minted atoms, and no full Scryfall catalog embedded inside state).

| Field | Type / Purpose |
| --- | --- |
| `format_version` | `pos_integer()` (versioned binary serialization) |
| `seed`, `rng` | Initial seed (`integer() \| {int, int, int}`) and exported `:rand.export_state()` (`:exsss`); re-imported via `:rand.seed_s/1` only at draw/shuffle boundaries so no local functions live in state |
| `status`, `outcome` | `:pregame \| :in_progress \| :finished`; `nil \| {:win, Player.id()} \| :draw` |
| `turn_number`, `turn_order` | `non_neg_integer()`; `[Player.id()]` |
| `active_player_id`, `priority_player_id` | Current active player; player holding priority (`nil` during prompts/TBAs/finished) |
| `passed_priority` | `MapSet.t(Player.id())` — cleared on any priority action or stack resolution |
| `phase`, `step` | `phase :: :pregame \| :beginning \| :precombat_main \| :combat \| :postcombat_main \| :ending`; `step :: :pregame \| :untap \| :upkeep \| :draw \| :beginning_of_combat \| :declare_attackers \| :declare_blockers \| :combat_damage \| :end_of_combat \| :end_step \| :cleanup \| nil` |
| `skip_first_draw?` | `boolean()` — `true` only when starting from `:pregame` in a 2-player game (CR 103.8a), cleared after Turn 1's draw step is skipped; `false` for mid-game scenario setups |
| `extra_cleanup?` | `boolean()` — set when an SBA or trigger occurs during `:cleanup`, scheduling another cleanup step (CR 514.3a) |
| `combat` | `%Preme.CombatState{} \| nil` — active during `:combat`, cleared at end of `:end_of_combat` (CR 511.3) |
| `players` | `%{Player.id() => %Preme.Player{}}` |
| `zones` | `%{Zones.zone_key() => [object_id]}` |
| `objects` | Flat live-only map `%{object_id => %Preme.GameObject{}}` (each object carries its own `base: %CardDefinition{}`) |
| `lki` | `%{old_object_id => %Preme.LKI{}}` — computed snapshots of objects that left a zone |
| `next_object_id`, `next_entity_id`, `next_timestamp`, `next_prompt_id`, `next_trigger_id`, `next_effect_id` | Monotonic `pos_integer()` counters |
| `pending_prompt`, `suspended_prompts` | Active `%Preme.Prompt{} \| nil`; LIFO stack of `%Preme.ContinuationFrame{}` |
| `pending_triggers`, `delayed_triggers`, `replacement_effects`, `continuous_effects` | `%Preme.PendingTrigger{}` queue (CR 603); `%Preme.ContinuousEffect{}` list (CR 611/613); seams initialized to `[]` for delayed triggers / CR 614 |
| `predefined_tokens` | `%{optional(atom()) => %CardDefinition{}}` — compact CR 111.10 rules-defined token map (`:treasure`, `:food`, ...) copied from `CardStore` at setup time (never the full Scryfall catalog) |

### 2.2 Objects, Identity & LKI (`Preme.GameObject`, `Preme.LKI`)

`Preme.ObjectInfo.fetch/2` takes an object id. It returns the live object in its
original zone, its departure record, or `nil` if neither exists. Moving creates
a new id even when the card immediately returns (CR 400.7). Identity, choices
and counters use the same rule. Only battlefield objects have attachments.
`attached_to/2` includes player attachments and `host_id/2` selects object ids.
Phased-out objects remain in the phasing table and yield no current or last
known information. Callers supply defaults for missing information.

Use `record/2` only for a question specifically about departure. The pipeline
captures simultaneous departures before applying the batch. Cleanup retains
records reachable from game state, including indirect references. Integer
matches may conservatively retain extra records.

- **CR 400.7 identity:** `object_id` identifies a zone-scoped object; `entity_id` (always non-nil for cards, tokens, and emblems; `nil` only for stack abilities/copies) tracks the physical card/token/emblem across zone changes while `kind` (`:card | :token | :emblem | :ability | :copy`) distinguishes cards from tokens under CR 108.2b / 111.6. Every `MoveZone` to a different zone:
  1. Captures `%Preme.LKI{}` from the live object and its **computed** `%Preme.Characteristics{}` (CR 608.2h), storing it in `state.lki[old_oid]`.
  2. Deletes `old_oid` from `state.objects` and removes it from the source zone.
  3. Mints a fresh `new_oid` and `timestamp`, resets zone-scoped fields via `GameObject.reset_for_zone/3`, and inserts into `state.objects` and the destination zone.
- **LKI retention (avoiding PIE finding #10):** PREME retains `lki` across steps and prunes unreferenced entries only at turn cleanup against all live GC roots: stack objects, pending/delayed triggers, continuous effects, `pending_prompt`, and `suspended_prompts`.
- **Fields on `GameObject`:** `object_id`, `entity_id`, `kind`, `definition_id` (`oracle_id`), `owner_id`, `controller_id`, `zone`, `base` (`%CardDefinition{}`), `stack_data`, `attached_to` (`object_id | nil`, battlefield only, CR 303.4b), `tapped?`, `controlled_since_turn_start: Player.id() | nil`, `damage_marked`, `damaged_by_deathtouch?: boolean()` (CR 704.5h, reset after each SBA check), `counters: %{String.t() => pos_integer()}`, `counter_timestamps: %{String.t() => pos_integer()}` (updated whenever counters of a kind are added per CR 613.7c), `timestamp`, `entered_turn`.
- **Summoning sickness via continuous control (CR 302.6 / 602.5a / 702.10):** Rather than a zone-entry boolean, each permanent stores `controlled_since_turn_start: Player.id() | nil`. Entering `:battlefield` sets it to `nil`; at turn start (`TurnStarted`) every permanent currently controlled by `active_player_id` sets `controlled_since_turn_start: active_player_id`; any control change clears it to `nil`. A creature is summoning sick iff `:creature in chars.types and not MapSet.member?(chars.keywords, :haste) and obj.controlled_since_turn_start != chars.controller_id` (shared helper `Characteristics.summoning_sick_for?/2`, used for both attacking and `{T}` costs). (Scenario setup initializes battlefield permanents to `controlled_since_turn_start: controller_id`, or `nil` when `sick: true`.)

### 2.3 Zones (`Preme.Zones`)

Unified zone keys (CR 400.1):
- Per-player: `{:library, pid}` (hidden, head = top), `{:hand, pid}` (hidden, owner-visible), `{:graveyard, pid}` (public, head = top).
- Shared public: `:battlefield` (entry/timestamp order), `:stack` (head = top of stack), `:exile`, `:command`.

### 2.4 Players (`Preme.Player`)

`%Preme.Player{id, name, life: 20, counters: %{}, drew_from_empty_library?: false, mana_pool: %ManaPool{}, lands_played_this_turn: 0, max_lands_per_turn: 1, max_hand_size: 7, lost?: false, conceded?: false}` where `max_hand_size :: non_neg_integer() | :infinity` (CR 402.2). Player counters (`"poison"`, etc.) live in a general string-keyed map (CR 122.1f). APNAP ordering is `turn_order` rotated to start at `active_player_id`, filtering out `lost?` players where rules dictate.
