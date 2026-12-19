## 24. Batch D for Drivers: Stack, Priority, Combat & Prompt Projections

Design note for the six driver-facing projection and prompt additions needed by `sup_preme` (D16) to render a full board, stack, combat, and prompt UI solely from `Projection.for_player/2`, `Projection.filter_events/4`, `Engine.legal_actions/2`, and prompts. This batch adds no cards and changes no rules; every added field is either public under the Comprehensive Rules or belongs solely to the viewer, preserving CR 400.2 and D13 hidden-information guarantees and N-player generality (D17) with zero card names in `lib/` (D18).

### 24.1 The Stack & Filtered Stack Events (CR 400.2, 400.7, 601.2b–d, 602, 603, 707.10)

#### 1. Shared Visibility-Filtered Reference Shapes

Every object reference embedded inside `Projection.for_player/2` (stack sources, stack targets, stack divisions, and prompt sources) flows through one visibility-checked helper, `project_object_ref(state, chars_map, rules, oid, viewer_id, opts)`:

```elixir
@type projected_object_ref :: %{
        object_id: GameObject.object_id() | nil,
        name: String.t() | nil,
        zone: Zones.zone_kind() | nil,
        zone_key: Zones.zone_key() | nil,
        owner_id: Player.id() | nil,
        hidden?: boolean()
      }

@type projected_target_ref ::
        %{kind: :player, player_id: Player.id()}
        | %{
            kind: :object,
            object_id: GameObject.object_id() | nil,
            name: String.t() | nil,
            zone: Zones.zone_kind() | nil,
            zone_key: Zones.zone_key() | nil,
            owner_id: Player.id() | nil,
            hidden?: boolean()
          }

@type projected_division_entry :: %{
        target: projected_target_ref(),
        amount: pos_integer()
      }
```

Exact CR 400.2 / CR 400.7 / CR 602.2a / CR 701.20a visibility rule for an object ID `oid` (shared by both `Projection.for_player/2` and `Projection.filter_events/4` through `Preme.Projection.Details`):
1. **Live in `state.objects` (`%GameObject{kind: kind, zone: zone, owner_id: owner_id} = obj`):**
   - **Stack abilities (`kind == :ability` on `:stack`):** Because `EventPipeline` creates stack abilities with `base: nil` (`chars_map[oid].name == ""`), resolve source visibility through `project_ability_source_ref/7` (using `stack_data`'s `source_object_id`, `source_lki`, `source_zone`, `source_name`, `kind`, and `source_revealed?`), keeping `zone: :stack`, `zone_key: :stack`, `owner_id: obj.owner_id`, and `object_id: oid` (live on the public stack):
     - a source live and visible to `viewer_id`: `source` gets `object_id: src_oid, name: live_name, hidden?: false`;
     - a source that left a public zone (or `viewer_id`'s own hand): `source` gets `object_id: nil, name: lki_name, hidden?: false`;
     - an **activated** ability from a hidden zone (`sd.kind == :ability`, or `source_revealed?: true` / chronologically shown via `CardsShown`): per CR 602.2a and CR 701.20a, the card is revealed from announcement until the ability leaves the stack (and `Stack.put_ability_on_stack/5` / `Stack.activate_mana_ability/4` emit `%Events.CardsShown{reason: :reveal}` at announcement), so `source` gets `object_id: nil` (never leaking a hidden-zone object ID to non-owners), `name: revealed_name, hidden?: false`;
     - only an unrevealed **triggered** ability (`sd.kind == :triggered_ability`) whose source is in a hidden zone not visible to `viewer_id` has `source` redacted to `object_id: nil, name: nil, zone: ..., zone_key: ..., owner_id: ..., hidden?: true` (and the stack ability ref gets `name: nil, hidden?: true`).
   - **All other live objects:** Check `object_visible_to_viewer?(state, rules, oid, viewer_id, opts)`:
     - Objects currently entering `:battlefield` face up during a pending Stage 1 replacement choice (`entering_battlefield?(state, oid)`, CR 400.6, §24.8.1) -> `true` for every viewer (players and `:spectator`), regardless of the object's source zone.
     - Public zones (`:battlefield`, `:stack`, `:exile`, `:command`, `{:graveyard, _}`) -> `true` for every viewer (players and `:spectator`).
     - `{:hand, owner_id}` -> `true` iff `viewer_id == owner_id`.
     - `{:library, owner_id}` -> `true` iff `oid == Zones.top(state, {:library, owner_id})` and `viewer_id` is authorized by `visible_to_with_rules(state, oid, rules)` (for `:spectator`, iff every player in `state.turn_order` is authorized).
   - If visible: `%{object_id: oid, name: chars_map[oid].name, zone: Zones.zone_kind(zone), zone_key: zone, owner_id: owner_id, hidden?: false}`.
   - If not directly visible but chronologically authorized via `shown_eids` (in `filter_events/4`): `%{object_id: nil, name: chars_map[oid].name, zone: ..., zone_key: zone, owner_id: owner_id, hidden?: false}`.
   - Otherwise (e.g., a card in Bob's hand or library viewed by Alice or `:spectator`): `%{object_id: nil, name: nil, zone: Zones.zone_kind(zone), zone_key: zone, owner_id: owner_id, hidden?: true}`. The viewer learns only the public CR 400.2 zone/owner ("a card in Bob's hand"), never its `object_id` or `name`.
2. **Not live in `state.objects` (object left its zone; consult `state.lki[oid]` or caller's `fallback_lki` / `fallback_zone` / `fallback_name`):**
   - **Ceased stack abilities (`lki.kind == :ability` and `lki.zone == :stack`):** Resolve name and `hidden?` through `project_ability_source_ref/7` (identical to live stack abilities above), with `object_id: nil`, `zone: :stack`, `zone_key: :stack`, `owner_id: lki.owner_id`.
   - **All other non-live objects:** Resolve `zone = (lki && lki.zone) || fallback_zone` and `owner_id = (lki && lki.owner_id) || zone_owner(zone)`.
   - Determine whether `zone` is visible to `viewer_id` (public zone, `{:hand, viewer_id}`, or chronologically authorized via `shown_eids`; `{:library, _}` and `nil` fail closed to `false`).
   - If visible: `%{object_id: nil, name: lki_name || fallback_name, zone: zone && Zones.zone_kind(zone), zone_key: zone, owner_id: owner_id, hidden?: false}` (`object_id` is `nil` because the object is no longer live in that zone; its name is known from LKI).
   - If **not** visible (hidden zone or unknown `nil`): `%{object_id: nil, name: nil, zone: zone && Zones.zone_kind(zone), zone_key: zone, owner_id: owner_id, hidden?: true}`.

This single path handles stack sources, stack targets (including spells/abilities targeting abilities on `:stack`), stack divisions, §24.5 prompt sources, and `Projection.Events` stack-ability/source resolution uniformly.

#### 2. Projected Stack Objects in `Projection.for_player/2`

Every object in `proj.stack` keeps the standard projected object fields (`object_id`, `kind`, `name`, `zone`, `zone_key`, `owner_id`, `controller_id`, ...) and adds `stack_info` (plain map; zero internal IDs, zero `MapSet`s, zero raw IR `effect` or `source_lki`, zero tuple-keyed maps):

- **For spells (`obj.kind in [:card, :copy]`):**
  - Top-level `name`: `chars.name` (unchanged).
  - `stack_info`:
    ```elixir
    %{
      kind: :spell,
      copy?: boolean(),                                           # obj.kind == :copy or sd[:copy?]
      targets: [projected_target_ref()],                          # flat list in canonical slot order (:enchant, :t1..:t4)
      targets_by_slot: %{optional(TargetSpec.slot_id()) => [projected_target_ref()]},
      divisions: %{optional(TargetSpec.slot_id()) => [projected_division_entry()]}, # entries emitted in `sd.targets[slot_id]` order
      modes: [%{id: pos_integer(), label: String.t() | nil}],     # CR 601.2b / 700.2 announced modes (`{SELF}` substituted)
      x_value: non_neg_integer() | nil,                           # CR 601.2b / 107.3 announced X
      kicked?: boolean(),                                         # CR 601.2b / 702.33d
      cast_method: :normal | :flashback | :without_paying | :alternative | nil, # CR 601.2b / 118.9
      additional_cost_choices: [atom()],                          # CR 601.2b chosen additional cost option IDs
      hybrid_choice: ManaCost.normalized() | nil,                 # CR 601.2b / 107.4e chosen nonhybrid equivalent
      total_cost: ManaCost.normalized() | nil                     # CR 601.2f locked-in mana cost (`nil` before lock-in)
    }
    ```
- **For abilities (`obj.kind == :ability`):**
  - `source = project_ability_source_ref(state, chars_map, rules, sd, viewer_id, obj.object_id)`.
  - Top-level `name`: `if source.hidden?, do: "", else: source.name || ""` (hides only an unrevealed hidden-zone triggered ability's card identity, while visible, public-LKI, and CR 602.2a/701.20a revealed hidden-zone activated abilities show their source name).
  - **Public stack text, modes & choices (CR 400.2, 405.1, 602.2a, 603.3):** An ability on `:stack` always exposes its `ability_id`, `line`, `rules_text`, `modes` (with rendered labels), `x_value`, `hybrid_choice`, `targets` (each target projected per viewer), and `divisions`, even when `source.hidden?` is `true`.
  - **Template placeholder rendering (zero raw `{SELF}` / `{GRANTOR}`):** `rules_text` and `modes[*].label` render `"{SELF}"` as `source.name` when visible/revealed or `"this card"` when `source.hidden?`, and render `"{GRANTOR}"` as the grantor's visible/LKI name or what the viewer may know of a hidden grantor (e.g., `"a card in Bob's hand"` / `"a card in Bob's library"`). Projected object `abilities` and acting-player prompt options (`:choose_modes`, `:order_triggers`, `:choose_replacement`) likewise render all `{SELF}` and `{GRANTOR}` placeholders so no raw template placeholder ever reaches a projection or an event.
  - **Mode-lookup short-circuit:** Both `project_spell_modes/2` and `project_ability_modes/5` return `[]` immediately when `chosen_modes == []`, skipping fallback ability/LKI scans on non-modal stack objects. When modes were chosen, `label` reads from `sd[:mode_labels]` first, falling back to `sd[:source_lki]` or effective `Characteristics` abilities only (never `obj.base` directly, CR 113.7a).
  - `stack_info`:
    ```elixir
    %{
      kind: :activated | :triggered,                              # :ability -> :activated, :triggered_ability -> :triggered
      source: projected_object_ref(),
      ability_id: term() | nil,
      line: pos_integer() | nil,
      rules_text: String.t() | nil,
      targets: [projected_target_ref()],                          # flat list in canonical slot order
      targets_by_slot: %{optional(TargetSpec.slot_id()) => [projected_target_ref()]},
      divisions: %{optional(TargetSpec.slot_id()) => [projected_division_entry()]}, # entries emitted in `sd.targets[slot_id]` order
      modes: [%{id: pos_integer(), label: String.t() | nil}],
      x_value: non_neg_integer() | nil,
      hybrid_choice: ManaCost.normalized() | nil
    }
    ```

- **Small `stack_data` recordings needed in `Preme.Stack` and `Preme.Triggers`:**
  1. `move_spell_to_stack/4`: initialize `total_cost: nil` (locked in at CR 601.2f in `lock_and_pay_cast_costs/4`, distinguishing mid-cast spells from `{0}` locked-in costs), `additional_cost_choices: []`, `hybrid_choice: nil`, and `mode_labels: %{}`. Update them in `handle_cast_choose_modes/4`, `handle_choose_additional_cost/4`, and `handle_cast_choose_hybrid/4` (automatically inherited by spell copies in `VM.build_spell_copy_template/3`).
  2. `put_ability_on_stack/5`: initialize `source_zone: source_obj.zone` (matching `Triggers.push_trigger_to_stack`, so activated abilities always retain their source zone for fail-closed visibility checks even if LKI is absent) and `hybrid_choice: nil` (updated in `handle_activate_choose_hybrid/4`).
  3. `PendingTrigger` / `Triggers.handle_trigger_choose_modes/4` / `Triggers.push_trigger_to_stack/4`: record `mode_labels: %{mode_id => label}` on `PendingTrigger` and copy it into `stack_data` so modal trigger labels survive source ability loss or zone departure (CR 113.7a).
  4. Non-stack objects (`battlefield`, `hand`, `graveyard`, `exile`, `command`, `library.top`) do **not** gain `stack_info`, preserving their existing shape.

#### 3. `stack_object_id` on Filtered `:activate_ability` and `:trigger_stacked` Events

In `Preme.Projection.Events`:
- `:activate_ability` adds `stack_object_id: visible_oid(ctx, ev.stack_object_id)` (`nil` for mana abilities where `ev.stack_object_id == nil`, or if hidden; the stack object's ID for non-mana activated abilities on `:stack`).
- `:trigger_stacked` adds `stack_object_id: visible_oid(ctx, ev.stack_object_id)` (the stacked trigger's object ID on `:stack` when visible to `viewer`, else `nil`).
- `add_event_public_oids/3` (and `Preme.Oracle.Checks.advance_before/2`) also admits `ev.stack_object_id` when `%Events.ActivateAbility{stack_object_id: oid}` has `is_integer(oid)` (matching `PutAbilityOnStack` and `TriggerStacked`), so `stack_object_id` is always authorized on `:stack` even when the ability was placed on `:stack` in a prior transition and resolved/left in the same transition.

---

### 24.2 Priority (`passed_priority`, CR 117.3d, 117.4, D17)

`Projection.for_player/2` (and `Projection.omniscient/1`) adds a top-level field:

```elixir
passed_priority: [Player.id()]
```

- Computed as `[]` when `state.status == :finished`, otherwise `Enum.filter(state.turn_order, fn pid -> MapSet.member?(state.passed_priority, pid) and not lost?(pid) end)` — deterministic N-player order (`turn_order`), plain list with no `MapSet` struct.
- Public under CR 117.3d (identical for every player and `:spectator`).
- Reset to `[]` whenever a step begins, an object is put on or leaves the stack (including when a departing player's objects leave `:stack` under CR 800.4a in `EventPipeline.apply_departure_cleanup/3`), a player takes a priority action, SBAs/triggers fire, or the game ends (`EventPipeline.execute(%Events.GameEnded{})`).
- When a player leaves/concedes in a 3+ player game without any objects leaving `:stack` and without SBAs/triggers firing, `Engine.finish_concede/3` calls `Turn.grant_priority_preserving_passes/3`, keeping the remaining players' passes (removing the departing player and, if priority wraps to an already-passed player under CR 800.4a, removing the new priority holder so the holder is never also in `passed_priority`).
- A driver can determine whether passing priority now hands priority on vs. resolves the top of `:stack` (when `stack != []`) or ends the current step (when `stack == []`) by checking whether every non-lost player other than `priority_player_id` is already in `passed_priority`.

---

### 24.3 Combat (`combat`, CR 506–511)

`Projection.for_player/2` adds a top-level field `combat: nil | projected_combat()`:

- `nil` when `state.combat == nil` (outside the combat phase, and after `:end_of_combat` clears `state.combat` per CR 511.3).
- During `:combat`, a plain map (zero `MapSet` structs, identical for all viewers since all combatants and attack targets are public under CR 400.2):

```elixir
@type projected_attack_target ::
        %{kind: :player, player_id: Player.id()}
        | %{
            kind: :planeswalker | :battle | :object,
            object_id: GameObject.object_id(),
            name: String.t()
          }
        | nil

@type projected_combat :: %{
        damage_step: :none | :first_strike | :regular,
        attackers_declared?: boolean(),
        blockers_declared?: boolean(),
        attackers: [
          %{
            attacker_id: GameObject.object_id(),
            target: projected_attack_target(),
            defending_player_id: Player.id() | nil,
            blocked?: boolean(),
            unblocked?: boolean(),
            blocked_by: [GameObject.object_id()],
            damage_assignment_order: nil
          }
        ],
        blockers: [
          %{
            blocker_id: GameObject.object_id(),
            blocking: [GameObject.object_id()]
          }
        ]
      }
```

Rules and edge cases:
- **Attack targets (CR 508.1b, 506.4c):** `{:player, pid}` projects to `%{kind: :player, player_id: pid}`; `{:object, oid}` live on `:battlefield` projects with `kind: :planeswalker` if `:planeswalker in chars.types`, `:battle` if `:battle in chars.types`, else `:object`, carrying `object_id` and `name`; if the attacked permanent or player left combat (`nil` per CR 506.4c), `target` is `nil`.
- **Blocked vs. unblocked (CR 508.8, 509.1, 509.1h, D17):** `CombatState` adds a single boolean `blockers_declared?: false`, set to `true` in `Combat.prompt_next_defender(state, [], prior_events)` — the single exit of the `:declare_blockers` turn-based action (never set when `:declare_blockers` is skipped under CR 508.8 after 0 attackers, never set prematurely while any defender in a 3+ player game is still declaring blockers, and unaffected when attackers leave combat or an attacked defender departs under `CombatState.remove_player/2`).
  - `blocked? = MapSet.member?(combat.blocked_attackers, aid)` (stays `true` even if all blockers later leave combat per CR 509.1h, while `blocked_by` lists only live remaining blockers).
  - `unblocked? = combat.blockers_declared? and not blocked?` (so during `:declare_attackers` and while `:declare_blockers` is in progress, attacking creatures are neither blocked nor unblocked; once `:declare_blockers` completes, every attacker without blockers is `unblocked?: true`).
  - Top-level `blockers_declared?` projects `combat.blockers_declared?` directly.
  - **Serialization (`GameState` format version):** Because `%CombatState{}` (and `%PendingTrigger{}`) gain a struct field persisted inside `%GameState{}`, bump `@format_version` from `2` to `3` in `Preme.GameState` and validate `combat` in `GameState.from_binary/1` (rejecting stale v1/v2 envelopes cleanly, PIE finding #7).
- **Damage assignment order (CR 510.1c–d, Glossary "Damage Assignment Order (Obsolete)"):** Under the 2026-11-06 Comprehensive Rules (post-*Foundations*), damage assignment order was abolished — controllers divide combat damage freely among all blocking/blocked creatures without ordering them. Each attacker entry therefore carries `damage_assignment_order: nil` alongside its live `blocked_by` list.
- **First-strike vs. regular damage step (CR 510.4):** `damage_step` directly projects `combat.damage_step` (`:none | :first_strike | :regular`).
- **Live-object hygiene & ordering:** Only live `:battlefield` objects appear in `attackers`, `blockers`, `blocked_by`, `blocking`, and object `target`s. `attackers` is sorted by `attacker_id`, `blockers` by `blocker_id`. A blocking creature whose blocked attacker(s) later left combat remains in `blockers` with `blocking: []` per CR 506.4 / 509.1g.

---

### 24.4 Cancelling a Prompt (`cancellable?`, CR 734.1)

Each prompt projected for its **acting player** (`prompt.player_id == viewer_id`) adds:

```elixir
cancellable?: boolean()
```

telling the driver whether `Engine.handle_action(state, prompt.player_id, {:respond, prompt.id, :cancel})` will now be accepted by the engine (returning `{:ok, ...}` or `{:awaiting_input, ...}` via CR 734.1 rollback) rather than rejected with `{:error, _}`.

**Single-source-of-truth derivation from `prompt.continuation`:**
- Add `Preme.Prompt.cancellable?(Prompt.t()) :: boolean()`, which inspects `prompt.continuation = {mod, fun, ctx}` and delegates to `mod.cancellable_continuation?(fun, ctx)` when exported (defaulting to `false` for all other modules, mirroring `Engine`'s `handle_player_departed/5` dispatch).
- In `Projection.for_player/2`, `cancellable?` is `state.status != :finished and match?(%Player{lost?: false}, Map.get(state.players, prompt.player_id)) and Prompt.cancellable?(prompt)`.
- The **only three** modules implementing `:cancel` export `@doc false @spec cancellable_continuation?(atom(), map()) :: boolean()` right beside their `:cancel` clauses:
  1. `Preme.Engine`:
     - `:handle_choose_play_permission` with `%{pre_action_state: %GameState{}}` -> `true`.
  2. `Preme.Stack`:
     - Spell-casting continuations (`:handle_cast_choose_modes`, `:handle_choose_cast_plan`, `:handle_choose_additional_cost`, `:handle_choose_kicker`, `:handle_cast_choose_x`, `:handle_cast_choose_hybrid`, `:handle_cast_choose_targets`, `:handle_cast_divide_among_targets`, `:handle_pay_mana`, `:handle_pay_remove_counters`, `:handle_pay_cost_objects`) when their `cast_ctx` / `ctx` holds `pre_action_state: %GameState{}` -> `true` (all execute full or CR 734.1 partial rollback, never `{:error, _}`).
     - Non-mana activated-ability continuations (`:handle_activate_choose_x`, `:handle_activate_choose_hybrid`, `:handle_activate_choose_targets`, `:handle_activate_divide_among_targets`, `:handle_activate_pay_mana`, `:handle_activate_pay_cost_objects`) when their `act_ctx` / `pay_ctx` / `ctx` holds `pre_action_state: %GameState{}` -> `true`.
     - Mana-ability continuations (`:handle_mana_ability_choose_x`, `:handle_mana_ability_choose_hybrid`, `:handle_mana_ability_pay_mana`, `:handle_mana_ability_pay_cost_objects`) when their `mana_ctx` / `pay_ctx` / `ctx` holds `pre_action_state: %GameState{}` -> `true`.
  3. `Preme.Effects.VM`:
     - `:handle_choose_mana` -> `true` **iff** `meta` matches `%{pre_action_state: %GameState{}, ctx: %{} = inner_ctx}` **and** `not Map.get(meta, :non_reversible?, false)` **and** `not Map.get(inner_ctx, :non_reversible?, false)`.
     - A reversible mana ability's color choice is cancellable, even if a nested payment involved an irreversible activation. The engine retains that activation. An irreversible cost or effect of the choosing ability itself makes the choice non-cancellable and `VM.handle_choose_mana/4` returns `{:error, :cannot_cancel_non_reversible}`. Choices from resolving spells and triggered abilities without a `pre_action_state` are also non-cancellable.
- All other prompts (`Triggers`, `Combat`, `Turn`, `GameStart`, `SBA`, `EventPipeline`, `LibraryActions`, and all non-`:handle_choose_mana` `VM` prompts including `:pay_optional_cost`, `:confirm_may`, `:scry`, `:search_library`, `:retarget_stack_object`) return `cancellable?: false`.

---

### 24.5 Other Player's View of a Prompt & Prompt `source` (CR 400.2, D13)

`Projection.project_prompt/5` now projects `state.pending_prompt` as:

- **When `state.pending_prompt == nil`:** `nil`.
- **For the acting player (`prompt.player_id == viewer_id`):**
  ```elixir
  %{
    id: prompt.id,
    player_id: prompt.player_id,
    kind: prompt.kind,
    message: prompt.message,
    options: project_prompt_options(state, chars_map, prompt.kind, prompt.options),
    allow_mana_abilities?: prompt.allow_mana_abilities?,
    cancellable?: cancellable_prompt?(state, prompt),
    source: project_prompt_source(state, chars_map, rules, prompt, viewer_id)
  }
  ```
- **For any other viewer (`prompt.player_id != viewer_id` — opponent or `:spectator`), regardless of whether `prompt.visibility` is `:public` or `:acting_player_only`:**
  ```elixir
  %{
    waiting_for: prompt.player_id,
    kind: prompt.kind,
    source: project_prompt_source(state, chars_map, rules, prompt, viewer_id)
  }
  ```
  - **Never `nil`** when a prompt is pending (even for `visibility: :acting_player_only`), so the other player always knows who is choosing, what kind of choice it is, and which visible spell or ability is asking.
  - **Never exposes `options`, `message`, `id`, `allow_mana_abilities?`, or `cancellable?`** to non-acting viewers, so acting-player-only options (scry/surveil cards, library search cards, hand cards, looked-at hand cards, modal/payment options) and card names interpolated into `message` can never leak.

#### How `source` Is Resolved (`project_prompt_source/5`)

`source` is `nil` or a `projected_object_ref()` resolved through the same CR 400.2 visibility rules as §24.1:

| Prompt Producer | Source Resolution |
| --- | --- |
| `Stack` spell-casting prompts (`:choose_modes`, `:choose_cast_plan`, `:choose_additional_cost`, `:choose_kicker`, `:choose_x`, `:choose_hybrid`, `:choose_targets`, `:divide_among_targets`, `:pay_mana`, `:pay_cost_objects`, `:remove_counters`) | `spell_id` (live on `:stack` per CR 601.2a -> visible `object_id` and `name`). |
| `Stack` non-mana activated-ability prompts (`:choose_x`, `:choose_hybrid`, `:choose_targets`, `:divide_among_targets`, `:pay_mana`, `:pay_cost_objects`) | `stack_oid` (`ability_stack_id` on `:stack` per CR 602.2a): `object_id: stack_oid`, `zone: :stack`, `name` and `hidden?` governed by the underlying source's CR 400.2 visibility (never leaking a hidden source's name). |
| `Stack` mana-ability prompts (`:choose_x`, `:choose_hybrid`, `:pay_mana`, `:pay_cost_objects`) | `source_oid` via `project_object_ref` (live permanent on `:battlefield`, LKI name if sacrificed, or hidden-zone redaction if in a hidden zone). |
| `Triggers` per-trigger prompts (`:choose_modes`, `:choose_targets`, `:divide_among_targets`) | `ctx.trigger` (`source_object_id`, `source_zone`, `source_lki`, `source_name`) via `project_object_ref` (trigger is not on `:stack` yet). |
| `Effects.VM` and `Effects.LibraryActions` prompts (`:scry`, `:surveil`, `:search_library`, `:discard`, `:choose_objects`, `:separate_piles`, `:choose_player`, `:choose_pile`, `:pay_optional_cost`, `:retarget_stack_object`, `:choose_mana`, `:sacrifice_objects`, `:choose_cast_from_exile`, `:choose_new_targets`, `:confirm_may`, `:choose_option`, `:choose_keep_per_type`) | `Stack.resolve_spell/3` and `Stack.resolve_ability/3` include `stack_object_id: top_oid` in `vm_ctx`. If `vm_ctx[:stack_object_id]` is live on `:stack`, project that stack object (respecting ability source visibility); otherwise (mana abilities via `VM.run` or direct VM invocations), project `vm_ctx[:source_object_id]` with `vm_ctx[:source_lki]` / `vm_ctx[:source_name]` via `project_object_ref`. |
| `EventPipeline` / `Replacements` per-card prompts (`:choose_creature_type`, `:choose_color`, `:choose_card_name`, `:choose_player`, `:choose_attach`) and battlefield-entry `:choose_replacement` | When `options[:object_id]` or `options[:aura_object_id]` is a non-nil integer (or for `:choose_replacement`, when the pending `plan` sub-event is `%Events.MoveZone{object_id: oid, to: :battlefield}` or `%Events.PlayLand{object_id: oid}` moving to `:battlefield`), resolve via `project_object_ref` — public (with `object_id`, `name`, `hidden?: false`) for **every** object entering `:battlefield` face up under CR 400.6 (whether played as a land from hand/another hidden zone, cast from `:stack`, or put onto `:battlefield` from a hidden zone by an effect, §24.8.1), public when moving from a public zone, and redacted only for non-battlefield replacements on hidden-zone objects not visible to `viewer_id`. When the pending sub-event is `%Events.CreateToken{token_def: defn, controller_id: ctrl}` entering `:battlefield`, project `%{object_id: nil, name: defn.name, zone: :battlefield, zone_key: :battlefield, owner_id: ctrl, hidden?: false}` (public token creation) rather than falling through to a hidden-object map; non-battlefield `:choose_replacement` (damage, draw, etc.) and any other `nil` object ID with no fallback short-circuit to `source: nil`. |
| Rule-driven / multi-source prompts (`:choose_starting_player`, `:mulligan_decision`, `:mulligan_bottom`, `:opening_hand`, `:cleanup_discard`, `:declare_attackers`, `:declare_blockers`, `:assign_combat_damage`, `:legend_rule`, `:order_triggers`, non-battlefield `:choose_replacement`, `:choose_play_permission`) | `nil` (no single spell or ability is asking). |

---

### 24.6 Target Bounds on `:choose_targets` (CR 115.3, 601.2c–d, 602.2b, 603.3d)

Every `:choose_targets` prompt adds two resolved concrete-integer fields to `prompt.options`, computed directly via `Targeting.prompt_count_bounds(state, spec, legal, target_ctx, rest_specs, chars_map)`:

```elixir
min_targets: non_neg_integer(),
max_targets: non_neg_integer()
```

Populated at all three `:choose_targets` creation sites:
1. `Preme.Stack.continue_cast_targets/5` (spells, using `cast_ctx.x_value`, `rest_specs`, and already-resolved kicker count specs).
2. `Preme.Stack.continue_activate_targets/5` (activated abilities, using `act_ctx.x_value` and `rest_specs` — e.g., a loyalty ability dividing 8 damage among any number of target creatures/planeswalkers yields `min_targets: 1, max_targets: 8` with 9+ legal targets, or `min_targets: 1, max_targets: 2` when only 2 legal targets exist).
3. `Preme.Triggers.choose_trigger_targets/6` (triggered abilities, using `trigger_target_ctx(trigger)` and `rest_specs`).

`Targeting.prompt_count_bounds/6` starts from `Targeting.effective_count_bounds/2` and clamps `max_targets` (never `:infinity`) to the maximum legal subset size accepted by `Targeting.validate_slot_selection/5` under CR 115.3 (`length(legal)`, distinct non-nil controller count for `:different_controllers`, or largest single-zone count for `:same_zone`), and tightens `{min_targets, max_targets}` against cross-slot satisfiability whenever a later slot in `rest_specs` references `spec.id`. Thus `min_targets` and `max_targets` always equal the exact integer count range `Engine.handle_action/3` accepts now. In `Projection.for_player/2`, raw `%Preme.TargetSpec{}` values in `options.spec` (on `:choose_targets`) and `options.slots[*].spec` (on `:choose_new_targets` and `:retarget_stack_object`) are projected to plain `projected_target_spec()` maps (§24.8.2), while `min_targets` and `max_targets` remain on `:choose_targets` options as concrete integers.

---

### 24.7 Implementation Plan, Compatibility, Tests & Oracle-Wide Checks

- **Modules modified during implementation:**
  - `lib/preme/projection.ex` and `lib/preme/projection/details.ex` — `project_object_ref/6`, `stack_info` and stack-ability `name`, `passed_priority`, `combat`, `cancellable?`, `source` on prompts, non-`nil` waiting stub for `:acting_player_only` prompts.
  - `lib/preme/projection/events.ex` — `stack_object_id` on filtered `:activate_ability` and `:trigger_stacked` events, plus `add_event_public_oids` for `%Events.ActivateAbility{}`.
  - `lib/preme/prompt.ex` — `Prompt.cancellable?/1`.
  - `lib/preme/engine.ex` — `Engine.cancellable_continuation?/2`.
  - `lib/preme/stack.ex` — `Stack.cancellable_continuation?/2`, `total_cost: nil`, `additional_cost_choices: []`, `hybrid_choice: nil`, `mode_labels: %{}` in `move_spell_to_stack/4` (updated as CR 601.2b choices are made), `source_zone` and `hybrid_choice: nil` in `put_ability_on_stack/5`, `stack_object_id` in `vm_ctx` for resolving spells/abilities, `min_targets`/`max_targets` on `:choose_targets`.
  - `lib/preme/effects/vm.ex` — `VM.cancellable_continuation?/2`.
  - `lib/preme/pending_trigger.ex` and `lib/preme/triggers.ex` — `mode_labels: %{}` on `PendingTrigger` / `stack_data`, `min_targets`/`max_targets` on `:choose_targets`.
  - `lib/preme/combat_state.ex`, `lib/preme/combat.ex`, and `lib/preme/game_state.ex` — `blockers_declared?: false` on `CombatState` (set in `Combat.prompt_next_defender(state, [], prior_events)`), `@format_version 3` and `CombatState` validation in `GameState.from_binary/1`.
  - `lib/preme/oracle/checks.ex` — admit `%Events.ActivateAbility{stack_object_id: oid}` in `advance_before/2` (no edits to `oracle/`).
- **Existing test updates:** The four unit test files asserting exact equality on the old redacted prompt shape (`test/preme/engine_core_test.exs`, `test/preme/batch3_triggers_test.exs`, `test/preme/batch5_test.exs`, `test/preme/game_start_test.exs`) will be updated to match `%{waiting_for: pid, kind: kind, source: ...}`, and `test/preme/quality_gate_review_fixes_test.exs` will be updated for `@format_version 3`.
- **PIE reference (`../pie/lib/pie/projection.ex`):** Inspected `Pie.Projection` (`passed_priority`, `project_combat`, `project_stack_data`, `project_prompt`). Not ported verbatim: PIE kept `MapSet`/raw structs or hardcoded per-kind `cancellable?`, returned `nil` for hidden-origin prompts to opponents without a waiting stub, and did not expose `source` on waiting prompts or `effective_count_bounds` on `:choose_targets`. PREME builds all six cleanly over plain maps/lists with single-source-of-truth continuation dispatch.
- **Unit test plan (fresh suite `test/preme/batch_d_projection_test.exs`):**
  1. Stack spells (targets, `targets_by_slot`, divisions in deterministic target order, modes with substituted labels, `x_value`, `kicked?`, `cast_method` including alternative/flashback/without paying, `additional_cost_choices`, `hybrid_choice`, `total_cost` `nil` mid-cast vs. locked-in, spell copies) and stack abilities (activated and triggered: live visible source with `object_id` + `name`, left-battlefield LKI source with `object_id: nil` + `name`, `rules_text` with `{SELF}`/`{GRANTOR}` resolved, preserved modal trigger labels even after source loses abilities, targets including targeting another stack ability, and choices).
  2. Hidden-information redaction tests for every boundary: target in opponent's hand/library, unrevealed triggered ability from opponent's hand/library (redacting `name` and `stack_info.source` while keeping public `rules_text`/`modes[*].label`/`ability_id`/`line` visible with `{SELF}` rendered as `"this card"`), hidden-zone activated ability (revealing the source card's name per CR 602.2a / 605.3b / 701.20a while omitting its hidden `object_id`), `:acting_player_only` prompt viewed by opponent and `:spectator` (non-`nil` waiting stub, zero `options`/`message`), public prompt viewed by opponent/spectator (zero `options`/`message`), hidden-source prompt (`object_id: nil, name: nil, hidden?: true`), and token as-enters prompt (`source` non-hidden).
  3. Filtered `:activate_ability` (non-mana -> visible `stack_object_id`; mana -> `nil`) and `:trigger_stacked` (visible `stack_object_id`).
  4. Priority: `passed_priority` empty before pass, `[active_player]` after first pass (next pass resolves/advances), cleared on spell/ability/step transition, N-player `turn_order` ordering.
  5. Combat: `nil` outside combat; attackers targeting player and planeswalker (and `nil` after planeswalker leaves per CR 506.4c); `blocked?: false, unblocked?: false, blockers_declared?: false` before blockers declared (and in `:end_of_combat` when 0 attackers skipped `:declare_blockers`); `blocked?: true` / `unblocked?: true` after blockers declared (and staying `blocked?: true` when blocker leaves per CR 509.1h); multiple blockers with `damage_assignment_order: nil`; first-strike (`damage_step: :first_strike`) and regular (`damage_step: :regular`) combat damage steps.
  6. Cancellation (`cancellable?`): cancellable vs. non-cancellable prompts of the **same kind** — `:choose_mana` from reversible mana ability (`true`) vs. resolving triggered ability / spell (`false`) vs. post-non-reversible mana ability (`false`); `:choose_targets` and `:choose_modes` from spell/activated ability (`true`) vs. triggered ability (`false`); confirming `Engine.handle_action(..., {:respond, id, :cancel})` agrees in every case.
  7. Target bounds (`min_targets` / `max_targets`): divided activated ability (e.g., divide 8 among any number of targets with 9+ legal targets -> `{1, 8}`), divided `:x` spell with announced `X = 3` (`{1, 3}`), `"up to N"` (`{0, N}`), fixed count (`{n, n}`), kicked vs. unkicked `{:if_kicked, ...}`.
- **Oracle-wide checks (implemented in `Preme.Oracle.Checks` and executed on every scenario transition via `Checks.check_transition/4`, without editing `oracle/`):**
  1. *Projection visibility, internal-key, non-acting prompt & placeholder invariant:* across every transition and every viewer (`:alice`, `:bob`, `:spectator`), every non-nil object ID in `proj.stack[*].stack_info`, `proj.combat`, and `proj.pending_prompt.source` must be live and visible to that viewer; zero forbidden internal keys or structs (`MapSet`) may appear there; zero raw `{SELF}`/`{GRANTOR}` template placeholders may appear anywhere in `proj`; stack abilities follow CR 400.2 / 405.1 / 602.2a / 603.3 / 701.20a; and a non-acting viewer's `pending_prompt` has exact keys `[:kind, :source, :waiting_for]` with no unauthorized card name.
  2. *Prompt `cancellable?` soundness:* whenever `state.pending_prompt` is non-nil, `proj_acting.pending_prompt.cancellable?` must equal `not match?({:error, _}, Engine.handle_action(state, pid, {:respond, id, :cancel}))`.
  3. *`:choose_targets` behavioral bounds soundness:* whenever `state.pending_prompt.kind == :choose_targets`, `min_targets` and `max_targets` must be concrete integers `0 <= min_targets <= max_targets <= length(legal_targets)`, selections of size `min_targets - 1` (when `min_targets > 0`) and `max_targets + 1` (when `length(legal_targets) > max_targets`) must be rejected by `Engine.handle_action/3`, and valid selections at `min_targets` and `max_targets` must be accepted.
  4. *Filtered stack-event `stack_object_id`:* asserts exact equality `fev.stack_object_id == raw_ev.stack_object_id` for `:activate_ability` (non-nil stack OID for non-mana abilities, `nil` for mana abilities) and `:trigger_stacked` (non-nil stack OID) inside the aligned event check.

---

### 24.8 Batch E for Drivers: Entering-Battlefield Visibility, Plain Driver Data & `:lands_only` Tests

Design note for the three Batch E driver-facing fixes and test additions found while running full games in `sup_preme` (D16) and auditing the payment planner. Adds no cards and changes no rules of play; preserves D13 hidden-information boundaries, N-player generality (D17), and zero card data in `lib/` (D18).

#### 24.8.1 Public Visibility of Entering-Battlefield Objects (CR 305.1, 116.2a, 400.2, 400.6, 614.12, 614.12a, 303.4f)

**Problem.** When a player plays a land from hand (or another hidden zone) that has an `"as this land enters"` replacement choice (CR 614.12, 614.12a — e.g., Uncharted Haven or Secluded Courtyard), `Replacements.plan_batch/2` lowers `%Events.PlayLand{object_id: oid}` into `%Events.MoveZone{object_id: oid, to: :battlefield, reason: :play_land}` and pauses Stage 1 with a replacement prompt (`:choose_color`, `:choose_creature_type`, etc.) *before* Stage 2 moves `oid` out of `{:hand, owner_id}`. Because `oid` is still in `{:hand, owner_id}` in `state.objects`, `Projection.visible_to/2` and `Projection.Details.object_visible_to_viewer?/5` treat it as a hidden hand card, redacting `pending_prompt.source` for opponents and `:spectator` to `%{object_id: nil, name: nil, hidden?: true}`.

**Rules basis — played lands and effect-driven battlefield entries alike (CR 400.6).**
- **Played lands (CR 305.1, 116.2a, 400.2, 400.6, 614.12a):** Playing a land is a public special action that puts the land face up onto the battlefield (a public zone). Its `"as this land enters"` choice is part of entering the battlefield, made after all players see the land being played.
- **Cards put onto the battlefield from a hidden zone by an effect (CR 400.6, 614.12a, 303.4f):** CR 400.6 governs *every* zone move before replacement effects apply:
  > *"If an object would move from one zone to another, determine what event is moving the object. If the object is moving to a public zone and its owner will be able to look at it in that zone, its owner looks at it to see if it has any abilities that would affect the move. **If the object is moving to the battlefield, each other player who will be able to look at it in that zone does so. Then any appropriate replacement effects, whether they come from that object or from elsewhere, are applied to that event.**"*

  Accordingly, the engine gives **the exact same answer** whether the object is played as a land from hand or any other hidden zone, or put onto `:battlefield` face up from a hidden zone by an effect: while any Stage 1 replacement choice is pending for an object moving face up to `:battlefield`, that object is visible to every player (and `:spectator`). (CR 400.6's sole carve-out is a permanent entering the battlefield face down so other players will not be able to look at it there; no Foundations card puts any permanent onto the battlefield face down. By contrast, a replacement choice for a move to a *non-battlefield* zone — such as a discard replacement — only allows the owner to look per CR 400.6 and stays hidden from other viewers.)
- **Foundations card-pool check (`data/derived/fdn.json`, all 517 cards):** Contrary to the assumption that no Foundations card reaches effect-driven hidden-zone battlefield entry with an `"as enters"` choice, **two Foundations cards can reach it** directly from `{:library, owner_id}` via `%Events.MoveZone{to: :battlefield}`:
  1. **Genesis Wave**  — can put any of the seven Foundations `"As ... enters"` cards (Uncharted Haven, Secluded Courtyard, Heraldic Banner, Banner of Kinship, Diamond Mare, Sorcerous Spyglass, Adaptive Automaton) or any Foundations Aura (CR 303.4f `:choose_attach`) directly from `{:library, owner_id}` onto `:battlefield`.
  2. **Loot, Exuberant Explorer**  — can put Diamond Mare or Adaptive Automaton directly from `{:library, owner_id}` onto `:battlefield`.
  (Both cards also reveal the chosen card(s) first under CR 701.20a, and the CR 400.6 rule keeps the entering object live-visible with its `object_id` and `name` while Stage 1 pauses before Stage 2 executes the move.)

**Design & cross-module agreement:**
1. **Single entering-battlefield helper (`Details.entering_battlefield_oid_list/1` / `entering_battlefield_oids/1`):** Inspects `state.pending_prompt`. When `continuation` is `{Preme.EventPipeline, :handle_replacement_choice, %{plan: %{items: items}}}` (`is_map(items)`), walks items in deterministic plan order and collects every **live** (`Map.has_key?(state.objects, oid)`) integer `object_id` from any item's pending `subs` (`%{event: ev}`) or already-planned `done` events where `ev` is `%Events.MoveZone{object_id: oid, to: :battlefield}`, `%Events.PlayLand{object_id: oid, move: nil}`, or `%Events.PlayLand{object_id: oid, move: %Events.MoveZone{to: :battlefield}}`. A land play or move redirected away from `:battlefield` or prevented by a replacement makes nothing public under this rule. Returns `[]` / `MapSet.new()` for all other states (zero overhead outside Stage 1 replacement prompts).
2. **`Projection.for_player/2` (`entering_battlefield` + `:choose_replacement` `source`):**
   - `Projection.for_player/2` includes top-level `entering_battlefield: [projected_object()]` projecting every OID in `Details.entering_battlefield_oid_list(state)` in one uniform shape whether 0, 1, or several objects enter simultaneously, identical for every player and `:spectator`.
   - `Details.project_prompt_source/5` also projects the affected entering object (or created token) as `pending_prompt.source` for `:choose_replacement` whenever the pending sub-event is moving face up to `:battlefield` or creating a token (returning `nil` for non-battlefield `:choose_replacement` such as damage or draw).
3. **`Projection.visible_to/2`:** In `visible_to_with_rules/3`, if `revealed_by_stack_ability?(state, object_id)` **or** `Details.entering_battlefield?(state, object_id)`, returns `state.turn_order` (every player, D17).
4. **`Projection.Details.object_visible_to_viewer?/5`:** After verifying `oid` is live via `Map.fetch(state.objects, oid)` (so non-live IDs never return `true`), returns `true` for every viewer (players and `:spectator`) when `entering_battlefield?(state, oid)` is `true` — regardless of whether the object currently sits in `{:hand, _}`, `{:library, _}`, or a public zone.
5. **Rest of hidden zones & library order stay redacted (CR 401.2):** `players[owner].hand` remains `%{count: n}` for non-owners, and `players[owner].library.top` is populated **exclusively** from top-of-library rules (`zone_visible_players(state, top_oid, {:library, pid}, rules)`), never because an object at index 0 is entering the battlefield (CR 400.6) or revealed by a stack ability (CR 701.20a). For Sorcerous Spyglass entering from a hidden zone, `entering_battlefield_oids` contains only Spyglass's `oid` — never the opponent's `looked_hand` cards.
6. **Filtered events (`Projection.Events`) & D13 `shown_to`:**
   - **No `%Events.CardsShown{}` is emitted for playing a land:** Playing a land is not a CR 701.20a reveal, so `shown_to` expectations in D13 scenarios are unaffected.
   - `Projection.Events.collect_projected_oids/1` walks `entering_battlefield`, `pending_prompt.options`, and `pending_prompt.source`, and `Projection.Events.build_context/4` unions `Details.entering_battlefield_oids(before_state)` into `before_visible_oids` and `Details.entering_battlefield_oids(after_state)` into `after_visible_oids` / `after_public_oids`, guaranteeing exact agreement across `visible_to/2`, `for_player/2`, `filter_events/4`, and `Checks` even on simultaneous multi-card entries and `:choose_replacement`.
7. **Independent verification in `Preme.Oracle.Checks`:** `Checks` implements its own independent CR 400.6 helper (`entering_battlefield_oids_from_prompt(omni.pending_prompt, omni.objects)`) — matching only live moves to `:battlefield` and non-redirected `PlayLand`s — in `collect_live_visible_oids/3`, `collect_state_visible_oids/2`, and `partition_after_oids/4`, and asserts in Check 1 that every such `oid` has `omni.objects[oid].visible_to == omni.turn_order` and that `proj.entering_battlefield` carries the exact same OID set.

---

#### 24.8.2 Plain Data Across `for_player/2`, `filter_events/4`, and Projected Prompts (D16, D18)

Everything returned to a driver by `Projection.for_player/2` (including `pending_prompt`), `Projection.filter_events/4`, and `Engine.legal_actions/2` must be **plain data** (maps, lists, strings, numbers, atoms, and plain tuples of these), containing **zero engine structs** (`%Preme.*{}`, `%MapSet{}`) and **zero compiled rules terms** (IR effects, predicates, compiled cost lists, layer modifications, `%ModeSpec{}`, `%TargetSpec{}`). `Projection.omniscient/1` (`include_internal?: true`) retains compiled terms for internal tests and the oracle adapter.

##### 1. Projected Abilities (`projected_ability()`)

Every projected object's `:abilities` list in `Projection.for_player/2` replaces raw compiled ability maps with exact 7-key plain maps (extended in Batch F, §24.9.1, to include `granted?` and unify all printed and gained CR 702 keywords under `from_keyword?: true`):

```elixir
@type projected_ability_kind :: :activated | :triggered | :static | :mana | :spell

@type projected_ability :: %{
        id: term(),
        line: pos_integer() | nil,
        kind: projected_ability_kind(),
        text: String.t() | nil,
        modes: [projected_mode()],
        from_keyword?: boolean(),
        granted?: boolean()
      }
```

- **`id`**: Exact `ab.id` used by `Engine.legal_actions/2` and prompts (`{:line, n}`, `{:line, n, kw_idx}` / `{:keyword_entry, ab_id, kw_idx}` for split multi-keyword static lines, `{:intrinsic_mana, subtype}`, `{:keyword_trigger, ab_id, idx}`, `{:granted_keyword, eff_key, idx}`, `{:granted_ability, eff_key, idx}`, `{:granted_keyword_trigger, eff_key, idx}`, `{:granted_ability_keyword_trigger, ab_id, idx}`).
- **`line`**: 1-based Oracle line (`pos_integer() | nil`; `1` for CR 305.6 intrinsic mana abilities; `nil` whenever `granted?: true`, §24.9.1).
- **`kind`** (CR 113.3a–d, CR 113.4, CR 605.1a, CR 702 — derived structurally, never from a trusted flag, avoiding PIE finding #8):
  - `:mana` when `Characteristics.mana_ability?(ab)` is `true` (covering both explicit mana abilities and CR 305.6 intrinsic basic-land mana abilities);
  - `:activated` for all other `ab.kind == :activated` abilities (including loyalty, Equip per CR 702.6a, and Crew per CR 702.122a);
  - `:triggered` for `ab.kind == :triggered` (including Prowess per CR 702.108a, Ward per CR 702.21a, and Exalted per CR 702.83a);
  - `:spell` for `ab.kind == :spell` (instant/sorcery spell abilities);
  - `:static` for all other compiled kinds (`:static`, `:static_group`, `:replacement`, static keyword abilities such as Flying/Vigilance/Hexproof/Protection/Changeling, `:kicker` per CR 702.33a, `:flashback` per CR 702.34a, `:enchant` per CR 702.5a, `:cost_reduction` including Affinity per CR 702.41a, `:additional_cost`, `:alternative_cost`, `:cast_permission`, `:conditional_flash_cost`, `:opening_hand`, `:deck_rule`).
- **One entry per ability (no duplicates, multi-keyword lines split, CR 702 multiple-instance rules):** `Details.project_abilities_for_viewer/6` splits every `:keyword` line with multiple keywords into one `projected_ability()` per keyword, emits each synthesized keyword ability (Ward, Prowess, Crew) **in place** of its parent `:keyword` entry (skipping the trailing duplicate), projects every Layer 6 granted keyword and CR 122.1b keyword counter as a `projected_ability()`, deduplicates redundant static keywords while keeping every distinct instance of non-redundant keywords (§24.9.1).
- **`text`**:
  - Rendered through `Details.render_text/3` so `{SELF}` becomes the object's effective name (CR 201.5) and `{GRANTOR}` becomes the grantor's visible/LKI name or hidden-zone description.
  - **CR 305.6 intrinsic basic-land mana abilities:** `Characteristics.intrinsic_land_abilities/3` grants `"{T}: Add {W/U/B/R/G}."` to any object with `:land` and a basic land type in **every zone** (functioning only on `:battlefield` per CR 113.6 via `source_zones: [:battlefield]`). The old `source: :intrinsic` and compiled `effect: {:add_mana, type, 1}` fields are dropped in `for_player/2`.
  - **Ward & granted Flashback:** `Characteristics.synthesize_single_keyword_trigger({:ward, costs}, ...)` populates `text` with the formatted Ward cost (`"Ward {2}"`, `"Ward—Pay 7 life."`, `"Ward—{5}, Pay 7 life."`) so both the permanent and the triggered ability on `:stack` carry the full Ward text. Granted Flashback abilities without printed `:text` synthesize `"Flashback #{ManaCost.format(mc)}"` (or `"Flashback—#{describe_cost_list}."` / `"Flashback"` when `:unpayable`).
  - **`:keyword` entries** (printed or granted): each split keyword is formatted via `Projection.Descriptions.format_keywords([kw])` (e.g., `"Flying"`, `"Vigilance"`, `"Trample"`, `"Hexproof from black"`, `"Protection from <all>"`).
- **`modes`**: `[%{id: pos_integer(), label: String.t() | nil}]` (identical to `stack_info.modes`), rendered with `{SELF}`/`{GRANTOR}` substituted; `[]` for non-modal abilities. Zero `%ModeSpec{}` structs, zero `:effect`, zero `:targets`.
- **`from_keyword?`**: `true` for **every** CR 702 keyword ability — printed or gained — including `:keyword` entries, keyword-synthesized abilities (Prowess, Ward, Crew), and all five structured keyword abilities (`Equip`, `Enchant`, `Kicker`, `Flashback`, `Affinity`) (§24.9.1). `false` for all non-keyword abilities (including CR 305.6 intrinsic basic-land mana abilities).
- **`granted?`**: `true` iff the ability was gained in Layer 6 (continuous effect, Aura/Equipment static grant, floating effect, or CR 122.1b keyword counter); `false` for printed abilities, Layer 1 copy-exception abilities (CR 707.9a), and CR 305.6 intrinsic mana abilities (§24.9.1).

##### 2. Projected Keywords (`projected_keyword()`)

In `Projection.for_player/2` (while `Projection.omniscient/1` retains raw `MapSet.to_list(chars.keywords)`):
- Plain keyword atoms (`:flying`, `:vigilance`, `:haste`, ...) stay plain atoms.
- `{:crew, n}` and `{:protection, :everything}` stay plain tuples of atoms/integers.
- `{:hexproof_from, pred}` (which embeds a general CR 122.1b `Predicate.t()` node — single color/type, `"colorless"` / `"colored"` / `"monocolored"` / `"multicolored"`, string subtype `{:subtype, "Goblin"}`, or compound `{:or, [...]}`) projects uniformly to `{:hexproof_from, String.t()}` via `Descriptions.describe_hexproof_quality/1` (matching CR 702.11d with zero runtime-minted atoms, §6 — e.g., `{:hexproof_from, "black"}`, `{:hexproof_from, "instants"}`, `{:hexproof_from, "colorless"}`, `{:hexproof_from, "Goblins"}`).
- `{:ward, costs}` (which embeds a compiled cost list `[{:mana, mc} | {:pay_life, n}, ...]`) projects to `{:ward, String.t()}` formatted via `Descriptions.describe_cost_list/1` (e.g., `{:ward, "{2}"}`, `{:ward, "Pay 7 life"}`, `{:ward, "{3}, Pay 3 life"}`).

##### 3. Plain Target Slot Descriptions (`projected_target_spec()`)

Every target prompt slot — `options.spec` on `:choose_targets`, and `options.slots[*].spec` on `:choose_new_targets` and `:retarget_stack_object` — replaces raw `%Preme.TargetSpec{}` with:

```elixir
@type projected_target_spec :: %{
        id: TargetSpec.slot_id(),
        description: String.t(),
        min: non_neg_integer(),
        max: non_neg_integer(),
        constraint: TargetSpec.constraint(),
        divide: pos_integer() | nil
      }
```

- **`id`**: `:t1 | :t2 | :t3 | :t4 | :enchant`.
- **`description`**: Complete player-facing English target phrase rendered by `Preme.Projection.Descriptions.describe_target_spec/3` from `spec.filter`, `spec.constraint`, and count (including count, article, `"target"`, and singular/plural agreement, substituting concrete `x_value`, `kicked?`, `source_power`, `choices`, and `self_label` when known):
  - On `:choose_targets`: rendered from the card's resolved `spec.count` (e.g., `"any target"`, `"target creature"`, `"another target creature you control"`, `"two target creatures controlled by different players"`, `"up to two target creatures"`, `"any number of target creatures and/or planeswalkers"`, `"one, two, or three target creatures"`, §24.9.3; tightened if `min_targets` exceeds `spec`'s minimum or if a `divide: :x` slot resolves to `0`, §24.10).
  - On `:choose_new_targets` and `:retarget_stack_object`: rendered with `retarget?: true` from the exact fixed count `length(slot.current)` (e.g., `"two target creatures"`, `"target creature"`, `"target creature card in your graveyard"`, `"any target"`, §24.10).
- **`min`, `max`**: Concrete `non_neg_integer()` bounds (`min_targets`/`max_targets` on `:choose_targets`; `length(slot.current)` `>= 1` for both `min` and `max` on `:choose_new_targets` and `:retarget_stack_object` per CR 115.7a / CR 707.10c, with empty slots omitted). Top-level `min_targets` and `max_targets` on `:choose_targets` options stay as in §24.6.
- **`constraint`**: `nil | :different_controllers | :same_zone`.
- **`divide`**: Concrete `pos_integer() | nil` — on `:choose_targets`, the resolved amount to divide for a divided slot (integer `spec.divide` as-is; `:x` resolved from `x_value` — e.g., `8` for Chandra, Flameshaper's loyalty ability, `3` for Biogenic Upgrade, or the announced `X` value for an X-divided spell; `nil` for non-divided slots); on `:choose_new_targets` and `:retarget_stack_object`, **always `nil`** because the original division cannot be changed (CR 115.7f, §24.10). Instead, each slot map in `options.slots` on `:choose_new_targets` and `:retarget_stack_object` carries `kept_division: [pos_integer()] | nil` giving the fixed share for each target in `slot.current` in order (§24.10).
- **Context data path (`target_description_ctx/6`) & live/hidden prompt hygiene:** `project_prompt_options_with_source` receives the full `%Prompt{}` and projected `source`. `Details.target_description_ctx/6` extracts `x_value`, `source_power`, `choices`, and `self_label` across all five target-prompt sites only when the source is visible to `viewer_id` (skipping `source_power` and `choices` whenever `source.hidden?` or the referenced object is hidden from `viewer_id`). `Triggers` builds trigger prompt messages (`:choose_modes`, `:choose_targets`, `:divide_among_targets`) with `{SELF}` so `Details.render_text/3` substitutes `"this card"` when hidden and the live/LKI name when visible; `Projection` sanitizes `options.source_object_id` / `options.source_name`, `render_trigger_summary`, `render_replacement_candidate`, and `:choose_replacement` `options.event` IDs through `project_object_ref` so dead OIDs become `nil` (keeping LKI names) and hidden sources redact both OID and name.

##### 4. Complete Audit of All Other Structs & Compiled Terms Across Prompts, Views & Events

An audit of `Projection.for_player/2`, `Projection.filter_events/4`, `Engine.legal_actions/2`, and all 33 `%Prompt{}` construction sites found every remaining engine struct or compiled rules term and replaces each with plain data in `Projection`:

| Surface / Prompt Kind | Current Struct or Compiled Term | Batch E Plain-Data Replacement |
| --- | --- | --- |
| Projected object `abilities` (`for_player/2`) | Raw compiled ability map (`:effect`, `:trigger`, `:event`, `:filter`, `:condition`, `:cost`, `:targets` `[%TargetSpec{}]`, `:modes` `[%ModeSpec{}]`, `:statics`, `:modifications`, `:replace_with`, `:pattern`, `:choice`, `:keywords`, `:source_zones`, `:source`, `:from_object_id`, `:from_line`), missing `:text` on CR 305.6 intrinsic mana | `projected_ability()` plain map (`%{id, line, kind, text, modes, from_keyword?, granted?}`), with CR 305.6 `"{T}: Add {W/U/B/R/G}."` text |
| Projected object `keywords` (`for_player/2`) | `{:ward, compiled_cost_list}` and `{:hexproof_from, compiled_predicate}` | `{:ward, String.t()}` and `{:hexproof_from, String.t()}` alongside plain atoms, `{:crew, n}`, `{:protection, :everything}` |
| `:choose_targets` (`options.spec`, `:from_object_id`, `:from_line`) | Raw `%Preme.TargetSpec{}` struct (with compiled `Predicate`, `count` AST, raw `:x` divide) plus trigger grantor metadata `:from_object_id` / `:from_line` | `projected_target_spec()` plain map (`%{id, description, min, max, constraint, divide}`), keeping top-level `min_targets`/`max_targets`, and stripping `:from_object_id` / `:from_line` after `{GRANTOR}` rendering |
| `:choose_new_targets` & `:retarget_stack_object` (`options.slots[*]`) | Raw `%Preme.TargetSpec{}` struct per slot | `projected_target_spec()` plain map per non-empty slot (`description` formatted for exact `count = length(slot.current)`, `min = max = count >= 1`, `divide: nil`), plus slot-level `kept_division: [pos_integer()] \| nil` in `slot.current` order (CR 115.7f, §24.10); empty `"up to"` slots are omitted |
| `:choose_modes` (`options.modes`, `:from_object_id`, `:from_line`) | List of raw `%Preme.ModeSpec{}` structs (carrying compiled `:effect` and `:targets`) plus trigger grantor metadata `:from_object_id` / `:from_line` | `[%{id: pos_integer(), label: String.t() | nil}]` (`projected_mode()` with `{SELF}`/`{GRANTOR}` rendered), stripping `:from_object_id` / `:from_line` after `{GRANTOR}` rendering |
| `:order_triggers` (`options.triggers[*]`) | Compiled `:event`, `:filter`, `:condition`, `:modes` (`[%ModeSpec{}]`), `:targets` (`[%TargetSpec{}]`), `:effect`, plus internal `:unambiguous_targets?`, `:tracked_object_ids`, `:from_object_id`, `:from_line` | Plain trigger summary `%{id, source_object_id, source_name, ability_id, line, text, modes}` with `modes` projected via `project_mode_list/3` to plain `[%{id, label}]` maps (redacting hidden sources and rendering `{SELF}`/`{GRANTOR}`) |
| `:search_library`, `:sacrifice_objects`, `:pay_cost_objects` (`options.filter`, when present) | Raw compiled `Preme.Predicate` AST in `options.filter` (omitted on Crew `:pay_cost_objects` and optional `:sacrifice_objects`) | When `:filter` is present, replace it with `description: String.t()` via `Descriptions.describe_predicate/2` and delete `:filter`; pass options without `:filter` through cleanly |
| `:choose_additional_cost` (`options.choices[*].cost`) | Raw compiled cost list (containing `{:mana, ...}`, `{:sacrifice, pred, n}`, `{:discard, ...}`) | `%{index, id, label: String.t()}` via `Descriptions.describe_cost_list/2`; delete `:cost` |
| `:choose_cast_plan` (`options.plans[*].non_mana`) | Raw compiled non-mana cost list | `non_mana_costs: [String.t()]` via `Descriptions.describe_cost_element/2`; delete `:non_mana` |
| `:pay_optional_cost` (`options.cost`) | Raw compiled cost list | `cost_text: String.t()` via `Descriptions.describe_cost_list/2`; delete `:cost` (retaining plain `mana_cost`, `life_cost`, `has_x?`, `non_mana_payable?`, `pool`, `usable_pool`, `reason`, `stack_object_ids`) |
| `:choose_kicker` (`options.kicker_cost`) | Compiled cost list (e.g., `[{:mana, mc}]`) when a kicker cost is stored as a list rather than a plain mana map | Extract plain `ManaCost.normalized() \| nil` for `kicker_cost` and add `kicker_cost_text: String.t()` via `Descriptions.describe_cost_list/2` / `ManaCost.format/1` |
| `:choose_replacement` (`options.event.kind`) | Fallback `other.__struct__` emits an `Elixir.Preme.Events.*` module atom | Normalize any module atom to a plain snake_case atom (never emitting `Preme.*` module atoms) |
| `:confirm_may` | `options.action` identifies the leading action. A compound choice also carries ordered `action_steps`. | `Descriptions.describe_may_action/1` describes the full sequence in order. The projection removes both internal fields. |
| `Projection.filter_events/4` & `Engine.legal_actions/2` | Audited across all 35 filtered event clauses and all `legal_actions/2` tuples | Already plain data (zero structs, zero compiled terms); enforced by Check 5 across every transition (`filter_events/4`) and inside `Checks.assert_legal_listed/4` / `assert_bare_illegal_unlisted/6` (`legal_actions/2`) |

**New helper modules / functions:**
- `Preme.ManaCost.format/1` — formats any `ManaCost.normalized()` map to standard mana notation (`"{3}{B}"`, `"{X}{R}"`, `"{W/U}"`, `"{0}"`).
- `Preme.Projection.Descriptions` — pure, card-name-free (D18) strict formatter over the closed `Preme.Predicate`, `Preme.TargetSpec`, cost-element, keyword, and may-action grammars (`format_predicate/3` / `describe_predicate/2` / `describe_predicate_plural/2`, `format_target_spec/3` / `describe_target_spec/3`, `format_cost_list/2` / `describe_cost_list/2`, `format_cost_element/2` / `describe_cost_element/2`, `project_keyword/1`, `format_keywords/1`, `describe_may_action/1`). Returns `{:error, _}` (raising on `describe_*`) rather than silently dropping or guessing any predicate node or cost element (including `{:tap_object, :grantor}` when `:grantor_label` is absent or empty); pluralizes head nouns before trailing clauses and promotes subtype-only conjunctions to head nouns; replaces `"in a graveyard"` without duplication under `:same_zone`; pluralizes subtypes in `describe_hexproof_quality/1`; and matches pure-mana regex before omitting the Ward em-dash.

---

#### 24.8.3 Oracle-Wide Plain-Data Check (`Preme.Oracle.Checks`)

Add a 5th transition-level check in `Preme.Oracle.Checks`, executed on every scenario transition inside `Checks.check_transition/4` for every viewer in `[:alice, :bob, :spectator]` across the full `Projection.for_player(state, viewer)` map (which includes all zone objects, `entering_battlefield`, `abilities`, `keywords`, `stack`, `combat`, `players`, and `pending_prompt`), the full `Projection.filter_events(raw_events, before_state, after_state, viewer)` list, and `Engine.legal_actions(state, pid)` for every player in `turn_order` (on every transition, prompt states included, with placeholder checks enabled, in addition to `Checks.assert_legal_listed/4` / `assert_bare_illegal_unlisted/6`):

1. **Zero structs & non-plain primitives anywhere:** rejects any struct (`is_struct/1` — `%Preme.*{}`, `%MapSet{}`, etc.), any function, PID, port, or reference, any improper list, and any `Elixir.*` module atom (`String.starts_with?(Atom.to_string(atom), "Elixir.")`).
2. **Zero forbidden internal or compiled keys anywhere:** rejects all existing `@forbidden_keys` (`:entity_id`, `:source_entity_id`, `:from_entity_id`, `:aura_entity_id`, `:entity_ids`, `:lki_snapshot`, `:stack_data`, `:definition_id`, `:continuation`) plus all compiled ability/rules-AST keys (`:effect`, `:trigger`, `:condition`, `:statics`, `:modifications`, `:replace_with`, `:pattern`, `:filter`, `:non_mana`, `:source_zones`, `:tracked_object_ids`, `:unambiguous_targets?`, `:from_object_id`, `:from_line`, `:granted_timestamp`, `:presence_id`, `:action`), and rejects any `:cost` or `:kicker_cost` value that is not `nil` or a plain `ManaCost.normalized()` map.
3. **Exact plain-data schemas at key boundaries:**
   - Every projected ability map in any projected object's `:abilities` has exact keys `[:from_keyword?, :granted?, :id, :kind, :line, :modes, :text]`, `kind in [:activated, :triggered, :static, :mana, :spell]`, boolean `from_keyword?` and `granted?` (with `line == nil` when `granted? == true`), and `modes` as a list of exact `[:id, :label]` plain maps (§24.9.1).
   - Every `:modes` field outside `:events` (abilities, `stack_info.modes`, `:choose_modes` `options.modes`, `:order_triggers` `triggers[*].modes`) is validated against exact `[:id, :label]` plain maps.
   - Every projected keyword entry is a plain atom or one of `{:crew, pos_integer()}`, `{:protection, :everything}`, `{:hexproof_from, String.t()}`, `{:ward, String.t()}`, and every projected object's `:keywords` agrees bidirectionally with the `from_keyword?: true` entries of its `:abilities` (§24.9.1).
   - Every projected target slot `spec` (`:choose_targets` `options.spec`, `:choose_new_targets` / `:retarget_stack_object` `options.slots[*].spec`) has exact keys `[:constraint, :description, :divide, :id, :max, :min]` with non-empty string `description`, concrete integer `0 <= min <= max`, `constraint in [nil, :different_controllers, :same_zone]`, `divide` either `nil` or a positive integer, and a parsed count phrase in `description` agreeing with `{min, max}` and `divide` (§24.10). For `:choose_new_targets` and `:retarget_stack_object`, `options.slots` must be a non-empty list, every slot must satisfy `length(current) >= 1`, `spec.min == spec.max == length(current)`, exact-count phrase `{length(current), length(current)}`, `spec.divide == nil`, `spec.constraint == nil` when `length(current) <= 1`, and `kept_division` either `nil` or a list of `pos_integer()` of length `length(current)`, cross-checked in `Checks.check_state_invariants/2` against the stack object's or copy's `stack_data.divisions` (§24.10).
   - Any projected `pending_prompt.message` contains zero internal slot IDs, Elixir range syntax, raw atoms/snake_case identifiers, inspect syntax, arrow syntax, or unreplaced placeholders (§24.9.2).
4. **Allowlisted plain tuple shapes only:** Every tuple encountered anywhere in `proj`, `filtered_events`, or `legal_actions` must match an explicitly permitted plain driver tuple shape: zone keys `{:hand | :library | :graveyard, pid}`, target/attack refs `{:object, int}` / `{:player, pid}`, game outcome `{:win, pid}`, hybrid mana keys `{:hybrid, c1, c2}`, projected keywords, recursive plain ability IDs (`{:line, n}`, `{:line, n, sub_idx}`, `{:intrinsic_mana, subtype}`, `{:delayed, id}`, `{:reflexive, ab_id, idx}`, `{:copy_exception, src_oid, idx}` / `{:copy_exception, src_oid, idx, tag}`, `{:keyword_trigger, ab_id, idx}`, `{:keyword_entry, ab_id, idx}`, `{:granted_keyword, eff_key, idx}`, `{:granted_ability, eff_key, idx}`, `{:granted_keyword_trigger, eff_key, idx}`, `{:granted_ability_keyword_trigger, ab_id, idx}`, where `eff_key` is `{:static, oid, ab_id_or_pair}` / `{:static, oid, ab_id, idx}` / `{:floating, id}` / `{:kw_counter, oid, ckind}` / `{:carryover, ...}`), immediate `:choose_replacement` candidate `:id`s (`{:static, oid, ab_id}`, `{:floating, id}`, `{:etb, ab_id}`, `{:self_zone_move, oid, ab_id}`, `{:rule, atom | {:protection, oid}}` — with `:candidates` context resetting to `:root` for non-`:id` keys so replacement tuples never leak under nested maps), and `legal_actions/2` action tuples (`{:play_land, ...}`, `{:cast_spell, ...}`, `{:activate_ability, ...}`, `{:activate_mana_ability, ...}`, `{:respond_prompt, ...}`, with `check_placeholders?: true`) — mechanically guaranteeing that no compiled IR op, predicate, cost element, or layer modification tuple can ever leak through any field.
5. **Runner cost:** `check_state_invariants/2` computes `projs` once per transition for `[:alice, :bob, :spectator]`, combines the plain-data walk with raw-placeholder checking into a single recursive pass over each `proj` and `filtered_events`, and evaluates `Engine.legal_actions/2` + `PlainDataCheck.check_legal_actions/2` for every player in `turn_order` on every transition (prompt states included). Measured on all 4,358 oracle scenarios: **55.5s wall-clock (6m30s user)** with Check 5 enabled vs. **50.0s wall-clock (5m39s user)** without Check 5 (**+5.5s / +11% wall-clock**).

---

#### 24.8.4 `:lands_only` Payment Policy Tests & Foundations Unit Test Plan

1. **`:lands_only` payment policy unit tests (`test/preme/payment_planner_flow_test.exs` or `test/preme/batch_e_drivers_test.exs`):**
   - *Only a non-land mana source can pay:*
     - `{:auto_pay, :lands_only}` on a `:pay_mana` spell cast (e.g., Llanowar Elves untapped on battlefield, zero untapped lands, casting Giant Growth `{G}`): `:auto_pay` succeeds by tapping Llanowar Elves, while `{:auto_pay, :lands_only}` returns `{:error, :insufficient_mana}`, keeps the prompt pending, and leaves Llanowar Elves untapped.
     - `{:auto_pay_x, 1, :lands_only}` on a `:pay_optional_cost` X prompt (Wildborn Preserver's trigger when another non-Human creature enters, with only Llanowar Elves untapped): `{:auto_pay_x, 1, :auto}` succeeds by tapping Llanowar Elves, while `{:auto_pay_x, 1, :lands_only}` returns `{:error, :insufficient_mana}` and leaves Llanowar Elves untapped.
   - *Lands suffice, and `:auto` prefers a non-land source:*
     - Board with a non-summoning-sick **Soulstone Sanctuary** animated into a 3/3 land creature (still a `:land` AND a `:creature`, so `D1Solver` places it in `@tier_creature` while `lands_only_eligible?: true`) plus an untapped uncrewed **Cultivator's Caravan** (non-creature mana artifact in Foundations, `@tier_artifact`, `lands_only_eligible?: false`), paying `{1}` (casting Adventuring Gear or paying `{:auto_pay_x, 1, ...}` for Wildborn Preserver):
       - `:auto_pay` / `{:auto_pay_x, 1, :auto}` prefers Cultivator's Caravan (`@tier_artifact < @tier_creature`, see §23.3) and leaves Soulstone Sanctuary untapped;
       - `{:auto_pay, :lands_only}` / `{:auto_pay_x, 1, :lands_only}` refuses Cultivator's Caravan and taps only Soulstone Sanctuary, leaving Cultivator's Caravan untapped.
   - *Mutation verification (during implementation):* Temporarily change `PaymentPlanner.policy_admits?(o, :lands_only)` to admit non-land sources (`o.auto_eligible?`), run the new tests and confirm they fail, then undo the mutation and re-run to confirm green.
2. **Real-game Foundations unit tests (`test/preme/batch_e_drivers_test.exs`):**
   - **Uncharted Haven** and **Secluded Courtyard** played from hand: check `:alice`, `:bob`, and `:spectator` views at the `"as this land enters"` prompt (`pending_prompt.source` has `object_id`, `name`, `hidden?: false`; `Projection.visible_to/2` returns `[:alice, :bob]`; Alice's other hand cards stay hidden to Bob/spectator; `Checks.check_transition/4` passes) and after answering the choice (projected battlefield permanent, filtered `:move_zone` / `:play_land` events agreeing across all viewers, and `shown_to` clean).
   - **Effect-driven hidden-zone battlefield entry (CR 400.6):** **Genesis Wave** / **Loot, Exuberant Explorer** putting an `"as this enters"` permanent (e.g., Uncharted Haven / Diamond Mare) from `{:library, :alice}` onto `:battlefield`, verifying the same public visibility at the prompt and after entry for `:alice`, `:bob`, and `:spectator`.
   - **Projected abilities of every kind as plain data** (through real Foundations cards):
     - `:activated` (e.g., Shivan Dragon / Soulstone Sanctuary's animation ability),
     - `:triggered` (e.g., Ajani's Pridemate),
     - `:static` (e.g., Heraldic Banner / Anthem),
     - `:mana` (e.g., Llanowar Elves / Uncharted Haven),
     - modal ability (`modes: [%{id, label}, ...]` with `{SELF}` rendered, e.g., Apothecary Stomper / Abrade),
     - keyword & keyword-synthesized abilities (`from_keyword?: true`, e.g., Serra Angel, Monastery Swiftspear Prowess, Sire of Seven Deaths Ward, Cultivator's Caravan Crew — plus plain projected `keywords`),
     - basic land's CR 305.6 intrinsic mana ability (e.g., Forest -> `%{id: {:intrinsic_mana, "Forest"}, line: 1, kind: :mana, text: "{T}: Add {G}.", modes: [], from_keyword?: false}`, and Plains/Island/Swamp/Mountain).
   - **Plain-data target prompts including a divided slot:** casting **Biogenic Upgrade** (divided `3` counters) and activating **Chandra, Flameshaper** (divided `8` damage) — verifying `options.spec` is a plain `projected_target_spec()` map with player-readable `description`, concrete integer `min`/`max` matching `min_targets`/`max_targets`, and `divide: 3` / `divide: 8` — plus `:choose_modes`, `:order_triggers`, `:search_library`, `:choose_additional_cost`, `:pay_optional_cost`, `:choose_new_targets`, and `:retarget_stack_object` verified plain under Check 5.
3. **Batch E audit-fix suite (`test/preme/batch_e_audit_fixes_test.exs`):** Regression coverage for all 8 audit findings (F1–F8), including *Loot, Exuberant Explorer* top-of-library entry (CR 401.2), *Genesis Wave* + *Authority of the Consuls* `:choose_replacement` and simultaneous multi-card entry (CR 400.6), redirected `PlayLand`, per-ability CR 702 kinds / Ward stack text / granted Flashback text, real-game `:order_triggers` (simultaneous `:dies` triggers), `:retarget_stack_object` (*Bolt Bend*), `:choose_new_targets` (*Teach by Example*), hidden-source trigger redaction, Check 5 strictness and `check_legal_actions/2`, exhaustive supported-Foundations card description validation, and CR 305.6 intrinsic basic-land mana abilities across all zones.
4. **Existing unit test updates:** Update `test/preme/batch_d_projection_test.exs`'s Finding 5 test (which previously asserted placeholder rendering inside raw `%ModeSpec{}.effect` on `:choose_modes`) and any other test asserting the old raw ability/prompt shapes to assert the new Batch E plain-data shapes.
5. **PIE reference:** Inspected `../pie/lib/pie/projection.ex` and `../pie-research/pie-findings/README.md`. No PIE code is ported: PIE did not model CR 400.6 entering-battlefield visibility on replacement prompts and exposed internal structs/compiled fields in projections; PREME derives `:mana` structurally (avoiding PIE finding #8) and enforces the plain-data boundary mechanically across every oracle transition.

---

### 24.9 Batch F for Drivers: Keyword Abilities, Clean Prompt Messages & Complete Target Slot Phrases

Design note for the three driver-wording gaps found when `sup_preme` (D16) built its board and prompt UI over Batch E's plain-data projection. Adds no cards and changes no rules of play; preserves D13 hidden-information guarantees, N-player generality (D17), and zero card data in `lib/` (D18). `Projection.omniscient/1` (`include_internal?: true`) retains compiled terms for internal tests and the oracle adapter.

#### 24.9.1 Every Keyword Is One Projected Ability, With Its Full Text (CR 702, CR 113.2c, CR 122.1b, CR 613.1f)

**Problem.** After Batch E, a driver still could not render an object's complete rules text from `obj.abilities` alone:
1. Keywords granted in Layer 6 (`{:layer6, {:grant_keyword, kw}}` from a floating continuous effect like Crash Through, an Equipment/Aura static like Short Bow, or a CR 122.1b keyword counter) were only added to `chars.keywords` (except `:prowess`, `{:ward, _}`, and `{:crew, _}`, which synthesized abilities), so Monastery Swiftspear affected by Crash Through had `:trample` in `:keywords` and no Trample in `:abilities`.
2. Five structured keyword abilities (`:enchant`, `:equip`, `:kicker`, `:flashback`, `:affinity`) appeared as bare atoms in `:keywords` while their full abilities (`"Enchant creature"`, `"Equip {1}"`, `"Kicker {4}"`, `"Flashback {2}{U}"`, `"Affinity for Cats"`) projected with `from_keyword?: false`.
3. `projected_ability()` carried no driver-facing indicator distinguishing a gained keyword/ability from a printed one (granted abilities copied the grantor's `line` integer, so drivers could not tell gained from printed without inspecting opaque `ab.id` tuples).

**1. Layer 6 & fast-path keyword ability synthesis (`Preme.Layers`, `Preme.Characteristics`):**
- In `Layers.apply_single_mod({:layer6, {:grant_keyword, kw}}, mod_idx, acc, eff, _state)`:
  - Triggered/activated keywords (`:prowess`, `{:ward, costs}`, `{:crew, n}`) continue to synthesize via `Characteristics.synthesize_single_keyword_trigger/5` with `id: {:granted_keyword_trigger, eff.key, mod_idx}` and `granted?: true`.
  - Every other granted keyword (`:trample`, `:reach`, `:vigilance`, `:flying`, `:haste`, `:hexproof`, `{:hexproof_from, pred}`, `:indestructible`, `:lifelink`, `:deathtouch`, `:menace`, `:defender`, `:flash`, `:first_strike`, `:double_strike`, `:changeling`, `{:protection, :everything}`, `:shadow`, `:exalted`, `:decayed`) appends a lightweight keyword ability `%{id: {:granted_keyword, eff.key, mod_idx}, kind: :keyword, keywords: [kw], granted?: true}` to `acc.abilities`.
- In `Layers.grant_stamped_ability/4` (`{:layer6, {:grant_ability, ab}}`, e.g., Sphinx of Forgotten Lore granting Flashback or Fishing Pole granting an activated ability), stamp `granted?: true` on both `stamped_ab` and any synthesized `extra_trigs` (`{:granted_ability_keyword_trigger, ab_id, kw_idx}`).
- In `Layers.fast_characteristics/1`, `apply_keyword_counters_fast/2` returns `{keywords, kw_counter_abilities}`, sorting positive CR 122.1b keyword counters by `{Map.get(obj.counter_timestamps || %{}, ckind, obj.timestamp), ckind}` so the O(1) fast path matches Layer 6's CR 613.7c timestamp + tie-breaker order identically. For redundant keyword counters (`"flying"`, `"trample"`, etc.) both paths emit one `%{id: {:granted_keyword, {:kw_counter, oid, ckind}, 0}, kind: :keyword, keywords: [kw], granted?: true}` ability; for non-redundant keyword counters (`"exalted"`, `"decayed"`, CR 122.1b + CR 113.2c) both paths emit `count` entries (`mod_idx` `0..(count - 1)`).
- Because Layer 6 granted keywords live in `acc.abilities`, `:lose_all_abilities` (CR 613.1f) wipes both `acc.keywords` and `acc.abilities` at its timestamp, later-timestamp grants survive in both, expiring floating effects (Crash Through at cleanup, CR 514.2) and unattaching Equipment/Auras (Short Bow / Swiftfoot Boots) cleanly remove both, and Layer 1 copy effects (CR 707.2) never copy Layer 6 grants.
- **Oracle adapter interchangeability (`Preme.Oracle.StepExecutor`):** Because `chars.abilities` now includes `{:granted_keyword, eff.key, mod_idx}` (where `eff.key` may embed the object's own `oid` via `{:static, oid, ...}` for self-granting statics or `{:kw_counter, oid, ckind}` for keyword counters, or an unlabeled attachment's `oid`), `StepExecutor.interchangeable_signature/6` normalizes self-`oid` (`oid -> :self`), parent-`oid` (`parent_oid -> :parent`), and unlabeled incoming-attachment `oid`s inside ability IDs and `from_object_id` fields before comparing `obj.abilities`, so identical unlabeled permanents with active self-granted static keywords, keyword counters, or unlabeled attachments remain interchangeable under `SCENARIOS.md`.

**2. Unified `projected_ability()` shape & distinguishing gained from printed (`Preme.Projection.Details`):**
```elixir
@type projected_ability :: %{
        id: term(),
        line: pos_integer() | nil,
        kind: projected_ability_kind(),
        text: String.t() | nil,
        modes: [projected_mode()],
        from_keyword?: boolean(),
        granted?: boolean()
      }
```
- **How a driver tells a gained keyword (or ability) from a printed one:**
  - `granted?: true` iff the ability was gained in Layer 6 (continuous effect, Aura/Equipment static grant, floating `"gains ..."` effect, or CR 122.1b keyword counter — i.e., `Map.get(ab, :granted?, false)` or `ab.id` tagged `:granted_keyword`, `:granted_keyword_trigger`, `:granted_ability`, `:granted_ability_keyword_trigger`, or `{:keyword_entry, inner_id, _}` where `inner_id` is granted). Its `line` is projected as **`nil`** because a granted ability does not belong to an Oracle text line printed on this object. When `Details.project_one_effective_ability/8` splits a multi-keyword `:keyword` ability, it computes `granted? = ability_granted?(ab)` on the parent ability and propagates `granted?` and `line: if(granted?, do: nil, else: line)` to every split entry.
  - `granted?: false` for all printed abilities, Layer 1 copy-exception abilities (CR 707.9a, part of the object's copiable values), and CR 305.6 intrinsic basic-land mana abilities. Their `line` remains their 1-based Oracle line (`1` for CR 305.6 intrinsic mana).
  - Drivers never inspect opaque `ab.id` tuples to determine provenance.
- **`from_keyword?: true` for every CR 702 keyword ability:**
  - All `:keyword` entries (printed, copy-exception, or granted via `{:granted_keyword, ...}` / `{:granted_ability, ...}`),
  - All synthesized keyword abilities (`:keyword_trigger`, `:granted_keyword_trigger`, `:granted_ability_keyword_trigger` — Prowess, Ward, Crew),
  - All five structured keyword abilities: `%{kind: :enchant}` (CR 702.5a), `%{kind: :activated, equip?: true}` (CR 702.6a), `%{kind: :kicker}` (CR 702.33a), `%{kind: :flashback}` (CR 702.34a), and `%{kind: :cost_reduction, affinity?: true}` (CR 702.41a).
  - Never a second projected ability for the same keyword: synthesized Ward/Prowess/Crew abilities replace their parent `:keyword` slot in place with their exact `legal_actions/2` / prompt IDs, and Equip keeps its real activated ability `id` used by `legal_actions/2`.
- **Full Oracle text (reminder text stripped) & CR 702 kinds:**
  - Plain keywords: title-cased words (`"Flying"`, `"First strike"`, `"Double strike"`, `"Trample"`, `"Reach"`, `"Vigilance"`, `"Haste"`, `"Prowess"`, `"Hexproof"`, `"Indestructible"`, `"Lifelink"`, `"Deathtouch"`, `"Menace"`, `"Defender"`, `"Flash"`, `"Changeling"`, `"Shadow"`, `"Exalted"`, `"Decayed"`).
  - Parameterized keywords follow CR 702's `"[Keyword] [cost]"` (pure mana or number/quality) or `"[Keyword]—[cost]."` (non-mana or compound cost) forms:
    - `Crew N` -> `"Crew 3"` (`:activated`, CR 702.122a)
    - `Protection from [quality]` -> `"Protection from <all>"` (`:static`, CR 702.16a)
    - `Hexproof from [quality]` -> `"Hexproof from black"`, `"Hexproof from instants"` (`:static`, CR 702.11d)
    - `Ward` -> `"Ward {2}"` (pure mana) or `"Ward—Pay 7 life."` / `"Ward—{5}, Pay 7 life."` (non-mana / compound, `:triggered`, CR 702.21a)
    - `Enchant` -> `"Enchant creature"`, `"Enchant permanent"`, `"Enchant land"`, `"Enchant <type A>, <type B>, or <type C>"` (`:static`, CR 702.5a; fallback synthesis from `filter` if `:text` is absent)
    - `Equip` -> `"Equip {1}"` (`:activated`, CR 702.6a; fallback synthesis from `cost` if `:text` is absent)
    - `Kicker` -> `"Kicker {4}"` (`:static`, CR 702.33a; fallback synthesis from `cost` if `:text` is absent)
    - `Flashback` -> `"Flashback {2}{U}"` / `"Flashback—[cost]."` / `"Flashback"` if `:unpayable` (`:static`, CR 702.34a)
    - `Affinity` -> `"Affinity for Cats"`, `"Affinity for Gates"` (`:static`, CR 702.41a; fallback synthesis from `amount` if `:text` is absent)
  - Note on CR 702 kinds: `:activated` for Equip (702.6a) and Crew (702.122a); `:triggered` for Prowess (702.108a), Ward (702.21a), and Exalted (702.83a); `:static` for all remaining static/CDA keywords (including Decayed, which under CR 702.147a represents both a static can't-block ability and a triggered sacrifice ability and is only reachable via CR 122.1b keyword counters as no Foundations card prints it).

**3. Multiple instances of the same keyword (CR 113.2c & CR 702):**
Projection follows CR 702's exact redundancy rules for every keyword:

| Category | Keywords & CR Citations | Projection When Present More Than Once |
| --- | --- | --- |
| **Redundant static keywords** | `deathtouch` (702.2f), `defender` (702.3c), `double_strike` (702.4e), `first_strike` (702.7d), `flash` (702.8b), `flying` (702.9c), `haste` (702.10d), `hexproof` and identical `hexproof from [quality]` (702.11h), `indestructible` (702.12c), `lifelink` (702.15f), `menace` (702.111c), identical `protection from [quality]` (702.16m), `reach` (702.17c), `shadow` (702.28c), `trample` (702.19g), `vigilance` (702.20c), `changeling` (702.73a, idempotent CDA) | **Collapsed to 1 `projected_ability()`** per distinct projected keyword key. If the object has a **printed** instance (`granted?: false`), keep the printed instance (preserving its `id` and `line`) and suppress redundant later/granted copies (e.g., Crash Through on a creature with printed Trample keeps printed Trample with `granted?: false`). If only granted instances exist (e.g., two Crash Throughs or two flying counters), keep the first in Layer 6 timestamp order (`granted?: true, line: nil`). Distinct variants remain separate abilities per CR 702.11h / 702.16m (e.g., `:hexproof` + `{:hexproof_from, "black"}`, or `hexproof from black` + `hexproof from white`). |
| **Non-redundant triggered keywords** | `prowess` (702.108b: *"each triggers separately"*), `ward` (702.21a / 113.2c), `exalted` (702.83a / 113.2c), `decayed` (702.147a / 113.2c) | **Every instance is projected** as its own `projected_ability()` with `from_keyword?: true`, its own `id`, `text`, and `granted?` flag (even when two Ward abilities share the same cost). |
| **Non-redundant activated keywords** | `equip` (702.6d: *"any of its equip abilities may be activated"*), `crew` (702.122a / 113.2c) | **Every instance is projected** as its own `projected_ability()` with `from_keyword?: true`, `kind: :activated`, and its own `legal_actions/2` `id`. |
| **Non-redundant cumulative / independent static keywords** | `enchant` (702.5c: *"all of them apply"*), `kicker` (702.33b, 702.33d), `flashback` (702.34a / 113.2c — e.g., Think Twice with printed `Flashback {2}{U}` plus Sphinx of Forgotten Lore granting `Flashback {1}{U}`), `affinity` (702.41b: *"each of them applies"*) | **Every instance is projected** as its own `projected_ability()` with `from_keyword?: true`, `kind: :static`, its own `id`, `text`, and `granted?` flag. |

**4. `:keywords` & Check 5 agreement (`Preme.Oracle.PlainDataCheck`):**
- `:keywords` stays plain data (`atom() | {:crew, pos_integer()} | {:protection, :everything} | {:hexproof_from, String.t()} | {:ward, String.t()}`).
- Check 5 (`PlainDataCheck`) is updated to:
  1. Expect the exact 7-key `projected_ability()` schema `[:from_keyword?, :granted?, :id, :kind, :line, :modes, :text]` (with boolean `granted?`, `line == nil` whenever `granted? == true`, and `{:granted_keyword, eff_key, idx}` allowed in `plain_ability_id?/1`).
  2. For every projected object map (any map carrying both `:abilities` and `:keywords` anywhere in `Projection.for_player/2` — all zones, `entering_battlefield`, `stack`, `library.top`, and prompt card maps):
     - Parse every `from_keyword?: true` ability's `text` through a fixed closed table back into its `projected_keyword()` (zero runtime atom minting; rejecting Ward's em-dash form `"Ward—..."` for pure-mana costs), assert `ab.kind` matches that keyword's CR 702 kind (`:activated` for Equip/Crew, `:triggered` for Prowess/Ward/Exalted, `:static` for all others), and assert that keyword is in `obj.keywords`.
     - Assert every keyword in `obj.keywords` has at least one matching `from_keyword?: true` ability in `obj.abilities`.
     - Assert every redundant static keyword appears at most once (hence exactly once) among `obj.abilities`'s `from_keyword?: true` entries.

---

#### 24.9.2 Clean Prompt Messages & Prompt-Message Hygiene Check (`Preme.Stack`, `Preme.Triggers`, `Preme.Effects.*`, `Preme.Oracle.PlainDataCheck`)

**Complete audit of all 72 `message:` sites across `lib/preme/`.** Every prompt built by the engine was inspected for internal identifiers, atoms, Elixir range syntax, inspect syntax, or unrendered placeholders. Keeping every other message and all player-name prefixes intact, the following 9 sites contain internal terms and are replaced with plain English:

| File & Line | Prompt Kind | Current Message | Batch F Plain-English Message | Internal Term Removed |
| --- | --- | --- | --- | --- |
| `lib/preme/stack.ex:1153` | `:choose_targets` (spell) | `"#{player.name}: Choose target for #{cast_ctx.spell_name} (#{spec.id})."` | `"#{player.name}: Choose target for #{cast_ctx.spell_name}."` | Slot ID `(t1)`..`(t4)` / `(enchant)` |
| `lib/preme/stack.ex:2691` | `:choose_targets` (activated ability) | `"#{player.name}: Choose target for #{act_ctx.source_name}'s ability (#{spec.id})."` | `"#{player.name}: Choose target for #{act_ctx.source_name}'s ability."` | Slot ID `(t1)`..`(t4)` |
| `lib/preme/triggers.ex:2083` | `:choose_targets` (triggered ability) | `"#{player.name}: Choose target for {SELF}'s trigger (#{spec.id})."` | `"#{player.name}: Choose target for {SELF}'s trigger."` | Slot ID `(t1)`..`(t4)` |
| `lib/preme/effects/library_actions.ex:908` | `:search_library` | `"#{player.name}: Search your library (choose #{plan.min}..#{plan.max} card(s))."` | `"#{player.name}: Search your library (choose #{format_card_range(plan.min, plan.max)})."` | Elixir range `0..1` / `1..3` |
| `lib/preme/effects/library_actions.ex:1314` | `:choose_objects` (look top & pick) | `"#{player.name}: Choose #{plan.min}..#{plan.max} card(s) to put #{dest_label}."` | `"#{player.name}: Choose #{format_card_range(plan.min, plan.max)} to put #{dest_label}."` | Elixir range `0..1` / `1..3` |
| `lib/preme/effects/vm.ex:724` | `:choose_objects` (choose-and-move refresh) | `"#{player.name}: Choose #{min_n}..#{eff_max} card(s) to #{reason}."` | `"#{player.name}: Choose #{format_card_range(min_n, eff_max)}#{format_move_reason_suffix(reason)}."` | Elixir range `min..max` and raw atom `#{reason}` (`:return` -> `" to return"`, `:choose` -> `""`) |
| `lib/preme/effects/vm.ex:4991` | `:choose_objects` (choose-and-move) | `"#{player.name}: Choose #{min_n}..#{eff_max} card(s) to #{reason}."` | Same as `vm.ex:724` | Elixir range `min..max` and raw atom `#{reason}` |
| `lib/preme/stack.ex:1650` | `:pay_cost_objects` | `"#{player.name}: Choose #{count} object(s) to #{cost_kind} for #{cast_ctx.spell_name}."` | Explicit atom-to-word helper (`:sacrifice -> "sacrifice"`, `:discard -> "discard"`) | Raw atom interpolation `#{cost_kind}` |
| `lib/preme/triggers.ex:1863` | `:order_triggers` | `"#{player.name}: Order #{length(triggers)} triggered abilities onto the stack (bottom -> top; last resolves first)."` | `"#{player.name}: Order #{length(triggers)} triggered abilities onto the stack (bottom to top; last resolves first)."` | Arrow syntax `->` |

*(Count-range helper `format_card_range(min, max)` matches `{n, n}` before `{0, n}` so it renders: `{0, 0}` -> `"0 cards"`, `{1, 1}` -> `"1 card"`, `{n, n}` -> `"#{n} cards"`, `{0, 1}` -> `"up to 1 card"`, `{0, n}` -> `"up to #{n} cards"`, `{m, n}` -> `"#{m} to #{n} cards"`. Note: `{SELF}` in `Preme.Triggers` lines 1915, 2083, and 2174 is intentionally rendered to the visible name or `"this card"` inside `Projection.project_prompt/5` via `Details.render_text/3`, so no viewer ever sees `{SELF}`.)*

**Check 5 prompt-message invariant (`Preme.Oracle.PlainDataCheck`):**
Whenever `proj.pending_prompt` carries a string `:message` (the acting player's prompt view), Check 5 strips any leading `"#{player_name}: "` prefix (using `proj.players[prompt.player_id].name`, so snake_case default player names such as `"player_1: ..."` from `Engine.new_game/1` never false-positive) and fails the scenario if the message body matches any of:
- parenthesized or standalone target slot IDs (`~r/\((?:t\d+|enchant)\)/`, `~r/\bt[1-9]\d*\b/`, or the prompt's own `options.spec.id` / `options.slot_id` inside parentheses);
- Elixir range syntax (`~r/\d+\.\.\d+/`);
- raw atom syntax (`~r/(?<!\w):[a-z][a-z0-9_]*\??/`);
- snake_case internal identifiers (`~r/\b[a-z][a-z0-9]*_[a-z0-9_]+\b/`);
- Elixir inspect / module syntax (`~r/%[A-Z][A-Za-z0-9.]*\{/`, `~r/%\{/`, `#MapSet<`, `~r/\bElixir\.[A-Z]/`);
- arrow syntax (`" -> "`);
- unrendered template placeholders (`"{SELF}"`, `"{GRANTOR}"`, already enforced on every string).
*(Verified zero false positives across all 517 Foundations card names.)*

---

#### 24.9.3 Complete Target Slot Phrases (`Preme.Projection.Descriptions`, `Preme.Projection.Details`)

**Design decision — replace `:description` in place.** On `projected_target_spec()` (`%{id, description, min, max, constraint, divide}`), `:description` becomes the complete target phrase a player reads on the card, rather than adding a parallel field. `sup_preme` already reads `spec.description`, `spec.min`/`spec.max`, and `spec.divide`, so replacing `:description` in place eliminates all driver-side phrase assembly (`target_slot_phrase/1`) with no redundant field.

**1. Count, article, `"target"`, and number grammar (`Descriptions.format_target_spec/3`):**
`format_target_spec(%TargetSpec{} = spec, {min_n, max_n}, ctx)` formats either in **`:choose_targets` mode** (default, `retarget?: false`) or in **retarget mode** (`retarget?: true`, used by `:choose_new_targets` and `:retarget_stack_object`, §24.10):
- In **retarget mode** (`Map.get(ctx, :retarget?, false) == true`, §24.10): ignores `spec.count`, uses the exact fixed count `min_n` (when `min_n == max_n`, or `{:range, min_n, max_n}` defensively if `min_n < max_n`), and forces `divide: nil` (CR 115.7f).
- In **`:choose_targets` mode** (`retarget?: false`): first resolves any cast-time dynamic count from `ctx`:
  - `{:if_kicked, kicked_c, base_c}` resolves via `Map.get(ctx, :kicked?, false)` (already resolved before `:choose_targets` by `Stack`, and also populated in `Details.target_description_ctx/6` from `cast_ctx`/`stack_data`).
  - Note on X: `TargetSpec.@type target_count` supports `non_neg_integer() | {:up_to, pos_integer()} | {:range, non_neg_integer(), pos_integer() | :infinity} | {:if_kicked, _, _}` (zero Foundations cards have an X-count target slot; X is supported in `spec.divide` and predicate `{:mana_value_*, ..., :x}`, both of which substitute concrete `ctx[:x_value]`). X-count target slots (`:x`, `{:up_to, :x}`) are deferred until `TargetSpec` and `Targeting` add X-count support, avoiding dead/unreachable Dialyzer clauses.
  - Bounds-agreement hardening (§24.10): if `spec.divide != nil` and resolved `divide == nil` (e.g., `divide: :x` with `X = 0`), effective count becomes `0`; if `min_n` differs from the resolved count's own minimum (e.g., cross-slot lower-bound tightening), the phrase's lower bound is tightened to `min_n` (`min_n` when `min_n == max_n`, `{:range, min_n, :infinity}` when `spec_max == :infinity`, else `{:range, min_n, max(spec_max, max_n)}`, guaranteeing `m < n`). Whenever the resulting effective count holds at most 1 target (`0`, `1`, `{:up_to, 1}`, or `{:range, _, max}` with `max <= 1`), vacuous pairwise constraints (`:different_controllers`, `:same_zone`) are suppressed (`constraint: nil`) just as in retarget mode. Board-clamped upper bounds (`max_n <= spec_max`) and divide-clamped upper bounds (`max_n <= divide`) intentionally keep the card's count phrase and constraint whenever the effective count can still hold two or more targets (e.g., `{:up_to, 2}` board-clamped to `{0, 1}` on *Soul-Shackled Zombie*).

Before formatting, `format_target_spec/3` extracts a unified `other?: boolean()` flag from both `:other` and `{:not_in_slot, _}` conjuncts (threaded through **every** count branch) and detects normalized `:any_target` (CR 115.4) so `"target"` is never doubled in any count branch. Using English number words `"zero"`, `"one"`..`"ten"` for `0..10` and digits for `> 10`:
- **`:any_target` (with `other?` from `:other` / `{:not_in_slot, _}`):**
  - `count == 1`, `other?: false` -> `"any target"`; `other?: true` -> `"another target"`.
  - `count == 0` -> `"zero #{if other?, do: "other ", else: ""}targets"`.
  - `count == n` (`n >= 2`) -> `"#{count_word(n)} #{if other?, do: "other ", else: ""}targets"`.
  - `{:up_to, 1}` / `{:range, 0, 1}` -> `"up to one #{if other?, do: "other ", else: ""}target"`.
  - `{:up_to, n}` / `{:range, 0, n}` (`n >= 2`) -> `"up to #{count_word(n)} #{if other?, do: "other ", else: ""}targets"` (Drakuseth: `"up to two other targets"`).
  - `{:range, 0, :infinity}` or (`{:range, 1, :infinity}` with `divide != nil`) -> `"any number of #{if other?, do: "other ", else: ""}targets"`.
  - `{:range, min_c, :infinity}` (`min_c >= 1`, `divide == nil` or `min_c >= 2`) -> `"#{count_word(min_c)} or more #{if other?, do: "other ", else: ""}targets"`.
  - `{:range, m, n}` (`1 <= m < n`) -> `"#{range_words(m, n)} #{if other?, do: "other ", else: ""}targets"`.
- **All other filters (`other_prefix = if other?, do: "other ", else: ""`):**
  - **Singular (`count == 1`, including Aura `:enchant` per CR 303.4a):**
    - `other?: true` -> `"another target #{singular_without_other}"` (e.g., Sterling Supplier / Ashroot Animist: `"another target creature you control"`, Goblin Smuggler: `"another target creature with power 2 or less"`, Extravagant Replication: `"another target nonland permanent you control"`).
    - `other?: false` -> `"target #{singular}"` (e.g., `"target creature"`, `"target creature you control"`, `"target spell or ability with a single target"`).
  - **Zero (`count == 0`):** `"zero #{other_prefix}target #{plural}"`.
  - **Exact plural (`count == n`, `n >= 2`):** `"#{count_word(n)} #{other_prefix}target #{plural}"` (with `:different_controllers` applied after pluralization: Run Away Together -> `"two target creatures controlled by different players"`).
  - **Up to `n` (`{:up_to, n}` or `{:range, 0, n}`):**
    - `n == 1` -> `"up to one #{other_prefix}target #{singular}"` (Mischievous Pup: `"up to one other target permanent you control"`, Ajani: `"up to one target creature"`, Prayer of Binding: `"up to one target nonland permanent an opponent controls"`).
    - `n >= 2` -> `"up to #{count_word(n)} #{other_prefix}target #{plural}"` (Felidar Savior: `"up to two other target creatures you control"`, Zimone: `"up to two target creatures you control"`, Macabre Waltz: `"up to two target creature cards in your graveyard"`).
  - **Ranges (`{:range, min_c, max_c}`):**
    - `{:range, 0, :infinity}` or (`{:range, 1, :infinity}` with `divide != nil`, CR 601.2d) -> `"any number of #{other_prefix}target #{plural}"` (Divine Resilience kicked: `"any number of target creatures you control"`; Chandra, Flameshaper `-4` with `divide: 8`: `"any number of target creatures and/or planeswalkers"`).
    - `{:range, min_c, :infinity}` (`min_c >= 1` when `divide == nil`, or `min_c >= 2`) -> `"#{count_word(min_c)} or more #{other_prefix}target #{plural}"`.
    - `{:range, m, n}` (`1 <= m < n`) -> `"#{range_words(m, n)} #{other_prefix}target #{plural}"`, where `range_words(m, n)` yields `"#{count_word(m)} or #{count_word(n)}"` for `n - m == 1`, `"#{count_word(m)}, #{count_word(m + 1)}, or #{count_word(n)}"` for `n - m == 2` (Biogenic Upgrade with `divide: 3`: `"one, two, or three target creatures"`), and `"#{count_word(m)} to #{count_word(n)}"` for `n - m >= 3`.

**2. Predicate-formatting improvements from the 517-card Foundations survey (`Preme.Projection.Descriptions`):**
- **Plural multi-type head nouns in target specs:** join plural head-noun disjunctions with `" and/or "` (Chandra: `"any number of target creatures and/or planeswalkers"`, Zimone: `"up to two target creatures and/or artifacts you control"`), while keeping `" or "` for singular multi-type nouns (`"target creature or planeswalker"`) and modifier disjunctions (`"target instant or sorcery cards"`).
- **Color disjunctions (`{:or, [{:color, c1}, {:color, c2}]}`):** format as pre-modifiers (`"target green or white creature"` on Deathmark, `"target red or green spell"` on Flashfreeze) when modifying a single noun, and as `"that's #{c1} or #{c2}"` post-modifiers when modifying a compound `:or` noun (`"target creature or planeswalker that's black or red"` on Devout Decree), eliminating parenthesized `"(green or white)"`.
- **Compound noun disjunctions (`{:or, [{:type, :artifact}, {:type, :enchantment}, {:and, [{:type, :creature}, ...]}]}`):** treat any `:or` whose branches are all noun phrases as a head noun rather than a parenthesized post-modifier on `"permanent"` (`"target artifact, enchantment, or creature with flying"`, `"target artifact, enchantment, or creature with power 4 or greater"`).
- **`:any_target` + `{:not_in_slot, _}` / `:other`:** extract both `:other` and `{:not_in_slot, _}` into `other?` and recognize `:any_target` inside `:and` conjunctions so Drakuseth's `t2` formats cleanly as `"up to two other targets"` and general `{:not_in_slot, _}` filters never produce `"target another ..."`.
- **`:in_zone` + `:put_in_graveyard_this_turn`:** combine into `"in a graveyard that was put there this turn"` without repeating `"graveyard"` twice (Abyssal Harvester).
- **`{:mana_value_cmp, :lte, {:source_stat, :power}}`:** format as `"with mana value less than or equal to #{self_label}'s power"` when `source_power` is not concrete (matching Alesha and Fiendish Panda's Oracle text) and `"with mana value #{p} or less"` when concrete at prompt time.
- **`:other` / `{:not_in_slot, _}` positioning:** extract both out of generic `pre` modifiers into `other?` so `"other"`/`"another"` always precedes `"target"`, while all other pre-modifiers (`attacking`, `tapped`, `nonland`, `nonbasic`, `non-Bear`, colors, subtypes) follow `"target"`.

**3. Foundations Oracle-text verification & test plan:**
- **Exhaustive card test (extending `test/preme/batch_e_audit_fixes_test.exs:1089`):** extend `"every supported Foundations card's target specs, costs, and filters describe cleanly in words"` to check, for every supported Foundations card with a target (including both kicker branches for `{:if_kicked, _, _}`), that `projected_target_spec.description` appears in the card's reminder-stripped Oracle text (ignoring case) — or falls into an explicitly asserted, audited list of rule-defined / normalized exceptions. Templates for `"you don't control"` compile faithfully to `{:not, {:controller, :you}}` (CR 102.2–102.3, D17), so *Affectionate Indrik*, *Bite Down*, *Bushwhack*, and *Primal Might* match their Oracle text directly with zero `"an opponent controls"` normalization. Across all 517 Foundations cards (**196** target slot branches), **153 / 196** match reminder-stripped Oracle text directly and **43** fall into the audited exception categories: **13** rule-defined Aura `:enchant` slots (CR 303.4a / 702.5a), **9** rule-defined Equipment `Equip` slots (CR 702.6a), and **21** normalized semantic exceptions (**20** verb-governed graveyard prepositions `"in your/a/the same graveyard"` vs `"from your/a/a single graveyard"` — including self-name shortening on Alesha and Fiendish Panda — plus **1** cross-slot anaphoric `"attached to that permanent"` vs `"attached to that creature"` on Fiery Annihilation). Every non-matching card and its reason is reported.
- **Real-game unit test suite (`test/preme/batch_f_drivers_test.exs`), checked as both players see it and under `Checks.check_state_invariants/1`:** covers every `sup_preme` regression card named in the Batch F brief (*Monastery Swiftspear*, *Short Bow*, *Sterling Supplier* — all `supported?: true` in `CardStore`) alongside Foundations (`fdn`) equivalents:
  1. **Crash Through on Monastery Swiftspear (and Foundations *Elementalist Adept*):** before Crash Through (Haste + Prowess, both `from_keyword?: true, granted?: false`); after Crash Through resolves (Trample appears in `abilities` with `from_keyword?: true, granted?: true, kind: :static, line: nil, text: "Trample"`, and in `keywords`); after cleanup (Trample gone from both `abilities` and `keywords`); plus Crash Through on a creature with printed Trample (still exactly one Trample, keeping `granted?: false`).
  2. **Short Bow (and Foundations *Swiftfoot Boots*) attached and unattached:** `Equip {1}` has `from_keyword?: true, granted?: false, kind: :activated, text: "Equip {1}"` and matches `legal_actions/2`'s `{:activate_ability, oid, ab.id}`; while attached, equipped creature has Reach and Vigilance (Hexproof and Haste for Swiftfoot Boots) in `abilities` (`from_keyword?: true, granted?: true, kind: :static, line: nil`) and in `keywords`; when unattached (re-equipped elsewhere or destroyed), both disappear from `abilities` and `keywords`.
  3. **Think Twice in hand and graveyard (+ Sphinx of Forgotten Lore):** `Flashback {2}{U}` has `from_keyword?: true, granted?: false, kind: :static, text: "Flashback {2}{U}"` in both hand and graveyard; when Sphinx of Forgotten Lore grants a second Flashback (`{1}{U}`), both Flashback abilities appear (`granted?: false` and `granted?: true`) per CR 702.34a / CR 113.2c.
  4. **Pacifism (`Enchant creature`), Burst Lightning (`Kicker {4}`), Claws Out (`Affinity for Cats`):** each is a single `from_keyword?: true, granted?: false, kind: :static` projected ability with its full text and no duplicate.
  5. **Ward paid in mana & paid otherwise:** Tolarian Terror (`"Ward {2}"`, `kind: :triggered, from_keyword?: true`), Sire of Seven Deaths (`"Ward—Pay 7 life."`, `kind: :triggered, from_keyword?: true`), and Ovika (`"Ward—{5}, Pay 7 life."`), verifying trigger IDs and both players' views.
  6. **Crew & keyword counters:** Cultivator's Caravan (`"Crew 3"`, `kind: :activated, from_keyword?: true, granted?: false`, matching `legal_actions/2` ID). **Keyword counter note:** a survey of all 517 Foundations cards (`data/derived/fdn.json`) confirms **zero Foundations cards create keyword counters**, so CR 122.1b keyword counters (`"flying"` and `"hexproof from black"` counters, out-of-order counter timestamps matching fast-path vs. Layer 6 order, duplicate flying counters for CR 702.9c redundancy, and two `"exalted"` counters for CR 122.1b + CR 113.2c multiplicity) are tested via `Engine.from_setup/1` on a Foundations creature in both the fast path and the full Layer 6 path.
  7. **Prompt messages:** Unsummon's `:choose_targets` prompt message is `"Bob: Choose target for Unsummon."` (no `(t1)`), plus activated/triggered `:choose_targets`, `:search_library` (including empty library `0 cards`), `:choose_objects`, `:order_triggers`, and snake_case player names verified clean under Check 5.
  8. **Target slot phrases:** Sterling Supplier and Foundations *Ashroot Animist* (`"another target creature you control"`), Run Away Together (`"two target creatures controlled by different players"`), divided slots on Chandra, Flameshaper (`"any number of target creatures and/or planeswalkers"`, `divide: 8`) and Biogenic Upgrade (`"one, two, or three target creatures"`, `divide: 3`), Divine Resilience unkicked (`"target creature you control"`) vs. kicked (`"any number of target creatures you control"`), and edge cases (non-divided `{:range, 1, :infinity}`, `{:not_in_slot, _}` on non-`:any_target`, multi-target `:any_target`, `:other` on ranges).
  9. **Adapter interchangeability (`StepExecutor`):** two unlabeled identical Foundations permanents with an active self-granted static keyword (e.g., *Dreadwing Scavenger* with threshold) compare as interchangeable in `StepExecutor`.
  10. **Batch F audit regressions (`test/preme/batch_f_drivers_test.exs`):** CR 613.1f ability removal (*Witness Protection*) + earlier/later *Crash Through* in timestamp order as both players see it; CR 707.2 / CR 707.9a copy effect (*Electroduplicate* copying *Elementalist Adept* with printed keywords and Layer 6 granted Trample); `"you don't control"` IR and projection (*Affectionate Indrik*, *Bite Down*, *Bushwhack*, *Primal Might*); Affinity fallback text synthesis and `{:tap_object, :grantor}` missing-label failure; and Check 5 positive/negative cases for `"Elixir."` card names, CR 702 keyword kinds, pure-mana Ward em-dash rejection, and `%{...}` map inspect rejection.
- **Modules to modify during implementation:** `lib/preme/layers.ex`, `lib/preme/projection/details.ex`, `lib/preme/projection/descriptions.ex`, `lib/preme/stack.ex`, `lib/preme/triggers.ex`, `lib/preme/effects/library_actions.ex`, `lib/preme/effects/vm.ex`, `lib/preme/oracle/plain_data_check.ex`, `lib/preme/oracle/step_executor.ex`, plus unit tests (`test/preme/batch_f_drivers_test.exs`, extending `test/preme/batch_e_audit_fixes_test.exs`, and updating Batch E test expectations for `granted?`, structured-keyword `from_keyword?: true`, and full target-slot `description`).
- **PIE reference:** Inspected `../pie/lib/pie/projection.ex` and `../pie-research/pie-findings/README.md`. No PIE code is ported: PIE did not project Layer 6 granted keywords into `abilities`, did not track printed-vs-granted provenance, and did not synthesize complete card-style target slot phrases.

---

### 24.10 Batch G for Drivers: Retarget Slot Phrases, Kept Divisions & Phrase-vs-Bounds Agreement

Design note for fixing the target-slot phrase and division disagreement found by `sup_preme` (D16) on retarget prompts (`:choose_new_targets` and `:retarget_stack_object`). Adds no cards and changes no rules of play; preserves CR 400.2 / D13 hidden-information guarantees, N-player generality (D17), and zero card data in `lib/` (D18). `Projection.omniscient/1` (`include_internal?: true`) retains compiled `%TargetSpec{}` terms for internal tests and the oracle adapter.

**Problem.** When *Teach by Example* copies a *Biogenic Upgrade* (or *Forked Lightning*) cast with two targets, `Preme.Projection` (`lib/preme/projection.ex:696`) calls `Details.project_target_spec(spec, {count, count}, desc_ctx)` with `{2, 2}`, but `Descriptions.format_target_spec/3` ignores the bounds and builds `description` from the original `TargetSpec`'s `count` (`{:range, 1, 3}`) and passes `spec.divide` (`3` / `4`) straight through, producing `%{description: "one, two, or three target creatures", min: 2, max: 2, divide: 3}`. The rules execution is already right — a copy keeps the original's target count per slot (CR 707.10, CR 707.10c, CR 115.7d) and keeps the original division (CR 115.7f) via `Targeting.remap_divisions/3` — only what the projected prompt tells a driver disagrees with the choice it accepts. The exact same bug occurs on `:retarget_stack_object` (CR 115.7a) whenever *Bolt Bend* targets a single-target spell or ability whose `TargetSpec` had a variable count or `divide` (e.g., *Macabre Waltz* or *Prayer of Binding* chosen with 1 target, *Biogenic Upgrade* cast with 1 target, *Chandra, Flameshaper* `-4` activated with 1 target, or kicked *Divine Resilience* cast with 1 target).

#### 24.10.1 Retarget Slots Name the Targets They Hold (CR 707.10c, CR 115.7a, CR 115.7d)

1. **Exact-count phrase in retarget mode (`Descriptions.format_target_spec/3`):**
   - `Projection.project_prompt_options_with_source` for `kind in [:choose_new_targets, :retarget_stack_object]` sets `retarget?: true` in `desc_ctx` when calling `Details.project_target_spec(spec, {count, count}, retarget_ctx)`, where `count = length(slot.current)`.
   - When `Map.get(ctx, :retarget?, false)` is `true`, `Descriptions.format_target_spec(%TargetSpec{} = spec, {min_n, max_n}, ctx)` bypasses `spec.count` (whether fixed, `{:up_to, n}`, `{:range, m, n}`, `{:range, _, :infinity}`, `{:if_kicked, _, _}`, or any future X-derived count) and formats `spec.filter` with exact count `min_n` (or `{:range, min_n, max_n}` defensively if `min_n < max_n`), preserving `"another"` / `"other"` (`:other` and `{:not_in_slot, _}`), `:any_target`, concrete `ctx` values (`x_value`, `source_power`, `choices`, `self_label` — keeping hidden-source redaction intact), and singular/plural agreement. Pairwise multi-target constraints (`:same_zone`, `:different_controllers`) apply only when `max_n >= 2`: when `retarget?: true` and `max_n <= 1`, the vacuous pairwise constraint is suppressed (`constraint: nil` in `projected_target_spec()` and `nil` passed to `format_target_phrase/6`), because under CR 115.7a / CR 115.7d a single target is not constrained against a nonexistent second target (e.g., *Soul-Shackled Zombie*'s 1-target trigger retargeted by *Bolt Bend* can move to a card in *any* graveyard, not only the same graveyard):
     - *Biogenic Upgrade* / *Forked Lightning* cast with 2 targets -> `"two target creatures"` (`min: 2, max: 2`); with 1 target -> `"target creature"` (`min: 1, max: 1`); with 3 targets -> `"three target creatures"` (`min: 3, max: 3`).
     - *Macabre Waltz* cast with 1 target -> `"target creature card in your graveyard"` (`min: 1, max: 1`); with 2 targets -> `"two target creature cards in your graveyard"` (`min: 2, max: 2`).
     - *Burst Lightning* / *Shock* -> `"any target"` (`min: 1, max: 1`).
     - *Divine Resilience* kicked, cast with 2 targets -> `"two target creatures you control"` (`min: 2, max: 2`); with 1 target -> `"target creature you control"` (`min: 1, max: 1`).
     - *Chandra, Flameshaper* `-4` activated with 1 target -> `"target creature or planeswalker"` (`min: 1, max: 1`).
     - *Prayer of Binding* ETB trigger chosen with 1 target -> `"target nonland permanent an opponent controls"` (`min: 1, max: 1`).
     - *Soul-Shackled Zombie* ETB trigger chosen with 1 target -> `"target card in a graveyard"` (`min: 1, max: 1, constraint: nil`); with 2 targets -> `"two target cards in the same graveyard"` (`min: 2, max: 2, constraint: :same_zone`).
     - *Run Away Together* -> `"two target creatures controlled by different players"` (`min: 2, max: 2, constraint: :different_controllers`).
     - *Drakuseth* `t2` with 1 target -> `"another target"`; with 2 targets -> `"two other targets"`.
2. **Slots with no current targets (empty `"up to"` / `"any number"` slots) are not projected:**
   - Under CR 707.10c / CR 115.7d / CR 115.7a, a copy or retarget keeps the exact number of targets chosen for the original spell/ability in each slot; a player cannot add targets to a slot that was chosen with zero targets.
   - Both `VM.copy_target_slots/3` (`lib/preme/effects/vm.ex:5561`) and `Targeting.active_target_slots/2` (`lib/preme/targeting.ex:1057`) already omit every slot whose `current` list is `[]`:
     - When every slot of a spell has 0 targets (e.g., *Macabre Waltz* or kicked *Divine Resilience* cast with 0 targets), `slots == []`, so no `:choose_new_targets` / `:retarget_stack_object` prompt is created at all (the copy goes straight onto `:stack` with 0 targets; `:retarget` leaves targets unchanged).
     - When a multi-slot spell has a non-empty slot and an empty `"up to"` slot (e.g., *Primal Might* or *Fiery Annihilation* cast with `t1: [c1], t2: []`), only the non-empty slot(s) enter `options.slots`; the empty slot is **not projected** (`VM.handle_new_targets` and `Targeting.validate_retarget` preserve `t2: []` untouched via `Map.merge`).
   - Consequently, every projected slot on `:choose_new_targets` and `:retarget_stack_object` has `length(slot.current) >= 1` (`min == max == count >= 1`), enforced by Check 5 (§24.10.4). (Defensive direct calls to `Descriptions.format_target_spec/3` with `retarget?: true` and `{0, 0}` still format cleanly as `"zero [other ]target <plural>"` / `"zero [other ]targets"` without crashing.)

#### 24.10.2 No Offered Division & Plain `kept_division` on Retarget Slots (CR 115.7f)

1. **`spec.divide` is always `nil` on retarget slots (and vacuous pairwise `constraint` is `nil` when `max <= 1`):**
   - Because CR 115.7f forbids changing a spell or ability's division when choosing new targets or changing targets, `Descriptions.format_target_spec/3` with `retarget?: true` always sets `divide: nil` on `projected_target_spec()` (`%{id, description, min, max, constraint, divide: nil}`), and sets `constraint: nil` whenever `max_n <= 1`.
   - `:choose_targets` slots keep `spec.divide` (`pos_integer() | nil`) as Batch F defined it, and suppress vacuous pairwise `spec.constraint` (`nil`) only when the effective target count holds at most 1 target (keeping card phrases and constraints for multi-target slots clamped only by board size).
2. **Kept division carried as plain data on the slot (`kept_division`):**
   - Each slot map in `options.slots` on both `:choose_new_targets` and `:retarget_stack_object` carries:
     ```elixir
     kept_division: [pos_integer()] | nil
     ```
     - **`nil`** when the slot has no division (`sd.divisions` has no entry for `slot_id` — e.g., *Burst Lightning*, *Shock*, *Macabre Waltz*, *Run Away Together*).
     - **`[pos_integer()]`** of exact length `length(slot.current)`, in the exact positional order of `slot.current`, when the slot is divided (e.g., `[2, 1]` for *Biogenic Upgrade* cast dividing 2 counters to `current[0]` and 1 to `current[1]`; `[3]` for single-target *Biogenic Upgrade*; `[8]` for single-target *Chandra, Flameshaper* `-4`).
   - **Single computation path (`Targeting.slot_kept_division/3`):** Guarded on `is_list(current) and current != [] and not List.improper?(current)` (returning `nil` for empty/non-list `current`). Looks up `slot_div = Map.get(divisions || %{}, slot_id)`. If `slot_div` is a non-empty map and every `ref` in `current` maps to a positive integer, returns `Enum.map(current, &Map.fetch!(slot_div, &1))`; otherwise returns `nil`. Populated directly when building slots in `VM.copy_target_slots/3` (and included in `VM.prompt_new_targets/7`) and `Targeting.do_build_retarget_options/4`, and normalized in `Projection.project_prompt_options_with_source` (falling back to `Details.slot_kept_division(state, prompt, slot)` from `copy.stack_data.divisions` or `state.objects[target_stack_oid].stack_data.divisions` for any synthetic prompt that omitted `:kept_division`).
   - **Projected slot shapes (`sup_preme` follows these directly; no old fields or shims kept):**
     ```elixir
     # :choose_new_targets options.slots[*]
     %{
       slot_id: TargetSpec.slot_id(),
       spec: projected_target_spec(),            # description = exact count, min == max == length(current), divide: nil
       current: [TargetSpec.target_ref()],
       legal_targets: [TargetSpec.target_ref()],
       kept_division: [pos_integer()] | nil
     }

     # :retarget_stack_object options.slots[*]
     %{
       slot_id: TargetSpec.slot_id(),
       spec: projected_target_spec(),            # description = exact count, min == max == length(current), divide: nil
       current: [TargetSpec.target_ref()],
       legal_targets: [TargetSpec.target_ref()],
       other_legal_targets: [TargetSpec.target_ref()],
       kept_division: [pos_integer()] | nil
     }
     ```
   - **How a driver renders `kept_division`:**
     - When `slot.kept_division == nil`: the driver renders the slot as an ordinary target replacement (choosing `slot.spec.min` targets described by `slot.spec.description`, with no division UI).
     - When `slot.kept_division` is `[a_0, a_1, ...]`: `slot.spec.divide` is `nil`, so the driver never offers a division editor or expects a `:divide_among_targets` step. Instead, it zips `slot.current` with `slot.kept_division` position-by-position — showing each slot position `i` alongside its current target `Enum.at(slot.current, i)` and its fixed share `a_i` (for example, `"Target 1 (share: 2): Bear Cub"` and `"Target 2 (share: 1): Grizzly Bears"`) — so the player knows that the `i`-th target submitted in the answer replaces `current[i]` and inherits share `a_i` via `Targeting.remap_divisions/3` (CR 115.7f).
   - **Hidden-information & LKI safety (D13, CR 400.2, CR 707.10):**
     - `kept_division` contains only plain positive integers from the stack object's public CR 400.2 division (zero `object_id`s, zero card names, zero tuple-keyed maps).
     - It stays exact even if a current target has left the battlefield before the copy resolves (CR 707.10c — `sd.divisions[slot_id]` is keyed by the same `ref` as `slot.current`) or if the original spell left `:stack` before the copy was created (CR 707.10 — `copy.stack_data` carries the LKI `divisions`).
     - Non-acting viewers (`opponent` and `:spectator`) still receive only `%{waiting_for, kind, source}` with zero `options`, `message`, `slots`, or `kept_division` (§24.5).

#### 24.10.3 Audit of Every `project_target_spec/3` and `format_target_spec/3` Caller

Every caller in `lib/` and `test/` was audited for phrase-vs-bounds disagreement:

| Call Site | Prompt / Purpose | Disagreement Found? | Resolution |
| --- | --- | --- | --- |
| `lib/preme/projection.ex:706` (`:choose_new_targets`, produced by `VM.prompt_new_targets/7` and refreshed by `VM.handle_other_player_departed`) | Copy's new targets (`{count, count}`) | **Yes (primary bug):** formatted from `spec.count` and passed `spec.divide` through instead of `{count, count}` and `divide: nil`. Also needed CR 800.4a departure refresh (`handle_other_player_departed` for `:handle_new_targets`, keeping `copy`, `current`, and `kept_division` intact). | Pass `retarget?: true` with `{count, count}`, force `divide: nil`, include `kept_division` on each slot, and refresh `legal_targets` in `VM.handle_other_player_departed/5` for `:handle_new_targets`. |
| `lib/preme/projection.ex:706` (`:retarget_stack_object`, produced by `VM.step({:retarget, _, :change_all})` and refreshed by `VM.handle_other_player_departed`) | Changing targets of a stack object (`{count, count}`) | **Yes (same clause):** variable-count or divided single-target stack objects (e.g., *Bolt Bend* on 1-target *Macabre Waltz*, *Prayer of Binding* trigger, *Biogenic Upgrade*, *Chandra `-4`*, kicked *Divine Resilience*) showed the card's original range/up-to phrase and `divide` for `{1, 1}`. | Fixed by the same `retarget?: true`, `divide: nil`, and `kept_division` projection path. |
| `lib/preme/projection.ex:681` (`:choose_targets`, produced by `Stack.continue_cast_targets/5`, `Stack.continue_activate_targets/5`, `Triggers.choose_trigger_targets/6`) | Initial target selection (`{min_t, max_t}` from `Targeting.prompt_count_bounds/6`) | **Board/divide upper-bound clamping is intentional** (card text stays `"up to two ..."`, `"any number of ..."`, `"one, two, or three ..."` per Batch F when fewer legal targets exist). **Three edge disagreements found:** (a) a `divide: :x` spec with `X = 0` (`divide == nil`, `{0, 0}`) formatted `"one or more ..."` / `"one, two, or three ..."`; (b) cross-slot lower-bound tightening raising `min_n > spec_min` (e.g., `{:up_to, 2}` tightened to `{1, 2}` or `{1, 1}`) would still say `"up to ..."`; (c) pairwise constraints (`:different_controllers`, `:same_zone`) stayed non-nil when effective count collapsed to `0` or `1`. | Keep card-style phrases for normal & upper-clamped `:choose_targets` (`divide` preserved); harden `Descriptions.format_target_spec/3` to use count `0` when `spec.divide != nil and divide == nil`, tighten the lower bound to `min_n` whenever `min_n != phrase_min`, and suppress vacuous pairwise constraints (`constraint: nil`) whenever the effective count holds at most 1 target. |
| `lib/preme/projection/details.ex:1404` & `lib/preme/projection/descriptions.ex:284` | Wrapper pass-throughs (`Details.project_target_spec/3`, `Descriptions.describe_target_spec/3`) | No independent bounds override. | Unchanged (thread `ctx` including `:retarget?`). |
| `test/preme/batch_e_audit_fixes_test.exs:1490, 1592` & `test/preme/batch_f_drivers_test.exs:1731` | Exhaustive Foundations card test & unit test helpers | **Yes (masked the bug):** passed hardcoded `{0, 1}` bounds for every card regardless of `ts.count`. | Compute realistic concrete bounds per `ts` and validate through Check 5's phrase-vs-bounds check (§24.10.4). |

#### 24.10.4 Check 5 Phrase-vs-Bounds Agreement & Foundations Test Extension

1. **Runtime invariant in Check 5 (`Preme.Oracle.PlainDataCheck`) & `Checks.check_state_invariants/2` (running on every transition of all 4,358 oracle scenarios and every `Checks.check_state_invariants/1` / `check_transition/3` call):**
   - **Closed count-phrase parser (`parse_target_phrase_bounds/2`):** Parses the leading quantifier of `spec.description` into `{phrase_min, phrase_max}` (`phrase_max :: non_neg_integer() | :infinity`) matching every form emitted by `Descriptions.format_target_spec/3`:
     - exact `"any target"` / `"any target ..."` (with constraint), exact `"another target"` / `"another target ..."`, or `"target ..."` -> `{1, 1}`;
     - `"zero ..."` -> `{0, 0}`;
     - `"up to <N> ..."` (`N >= 1`) -> `{0, N}`;
     - `"any number of ..."` -> `{1, :infinity}` when `is_integer(spec.divide)` else `{0, :infinity}`;
     - `"<M> or more ..."` (`M >= 1`) -> `{M, :infinity}`;
     - `"<M>, <M+1>, or <M+2> ..."` / `"<M> or <M+1> ..."` / `"<M> to <N> ..."` (`1 <= M < N`) -> `{M, N}`;
     - `"<N> [other ]target..."` (`N >= 2`, explicitly rejecting `"one target ..."`) -> `{N, N}`.
     Any unrecognized leading phrase fails loudly.
   - **Every `projected_target_spec()` (`check_target_spec/2`):** Asserts:
     - `spec.min == phrase_min`,
     - `phrase_max == :infinity or spec.max <= phrase_max`,
     - when `is_integer(spec.divide)`: `spec.min >= 1 and spec.max <= spec.divide`, and
     - when `is_integer(phrase_max) and phrase_max <= 1`: `spec.constraint == nil` (vacuous pairwise constraint suppressed on both `:choose_targets` and retarget specs).
   - **Every `:choose_targets` prompt (`check_projected_choose_targets_bounds/1` and `Checks.check_choose_targets_bounds/3`):** Asserts `options.spec.min == options.min_targets` and `options.spec.max == options.max_targets` (and in `Checks`, that the acting player's projected bounds equal the raw prompt's bounds).
   - **Every retarget prompt (`check_projected_retarget_slots/1`, when `pending_prompt.kind in [:choose_new_targets, :retarget_stack_object]` with acting-player `options`):** Asserts `options.slots` is a **non-empty** proper list (`is_list(slots) and slots != []`), and for every `slot` in `options.slots` additionally asserts:
     - `slot.current` is a non-empty list (`count = length(slot.current) >= 1`),
     - `slot.spec.min == count and slot.spec.max == count`,
     - `slot.spec.divide == nil`,
     - when `count <= 1`: `slot.spec.constraint == nil`,
     - `parse_target_phrase_bounds(slot.spec.description, nil) == {:ok, {count, count}}` (exact-count phrase matching `count` — rejecting any range, `"up to"`, or `"any number"` phrase even when `count == 1`), and
     - `Map.has_key?(slot, :kept_division)` with `slot.kept_division` either `nil` or a proper list of `pos_integer()` of length `count`.
   - **Exact `kept_division` & slot-alignment cross-check in `Checks.check_state_invariants/2`:** Independently reads `target_specs`, `targets`, `divisions`, and `x_value` from `copy.stack_data` (on `:choose_new_targets`) or `omni.objects[target_stack_oid].stack_data` (on `:retarget_stack_object`) and asserts:
     - projected `slots` match the non-empty slots of `sd.targets` in `sd.target_specs` order (exact `slot_id` and `slot.current` order),
     - undivided slots (`raw_spec.divide == nil`) have no non-empty `sd.divisions[slot_id]` entry and `slot.kept_division == nil`, and
     - divided slots (`raw_spec.divide` resolving to a positive integer `total`) have a complete positive `sd.divisions[slot_id]` entry whose shares in `slot.current` order equal `slot.kept_division` and satisfy `Enum.sum(shares) == total` (CR 601.2d / CR 115.7f).
   - **Cost:** Runs only on transitions with a projected target spec (acting player only), performing O(1) binary prefix matches. Measured on all 4,358 oracle scenarios: **56.5s wall-clock (6m38.6s user)** vs. Batch E's **55.5s wall-clock (6m30s user)** baseline (**~+1.0s / +1.8% wall-clock**).
2. **Extending the existing Foundations card test (`test/preme/batch_e_audit_fixes_test.exs`, `"every supported Foundations card's target specs, costs, and filters describe cleanly in words"` — no second test added):**
   - Replaces hardcoded `{0, 1}` with concrete resolved bounds derived from each card's `TargetSpec` and asserts `PlainDataCheck` passes on every slot's `:choose_targets` projection.
   - For every supported Foundations card's target slot (across both kicker branches), also projects the slot with `retarget?: true` at each reachable positive count (`1`, and `2`/`3` where within the slot's count range) and asserts `spec.divide == nil`, `spec.min == count`, `spec.max == count`, and exact-count agreement under Check 5.
3. **Pre-fix failure verification:** During implementation, add Check 5's phrase-vs-bounds check first (before fixing `Projection`/`Descriptions`) and run it against the unmodified code — verifying it fails on existing oracle scenarios (`oracle/scenarios/cards/thousand-year-storm.yaml` copying *Biogenic Upgrade* with 2 targets, and `oracle/scenarios/interactions/target-legality-and-partial-resolution.yaml` *Bolt Bend* targeting *Prayer of Binding*'s `"up to one"` trigger) as well as the extended Foundations card test — then apply the fix and verify all tests, oracle scenarios, and quality gates pass.

#### 24.10.5 Real-Game Unit Test Plan & Implementation Modules

- **Fresh real-game unit tests (`test/preme/batch_g_retarget_projection_test.exs`), checking both the chooser's view and the non-acting opponent/`:spectator` view plus `Checks.check_transition/3` / `Checks.check_state_invariants/1`:**
  1. ***Teach by Example* copying *Biogenic Upgrade* cast with two targets** (2 counters on Cub A, 1 counter on Cub B):
     - Normal case: chooser sees `spec == %{id: :t1, description: "two target creatures", min: 2, max: 2, constraint: nil, divide: nil}`, `current: [{:object, cub_a}, {:object, cub_b}]`, `kept_division: [2, 1]`; Bob and `:spectator` see `%{waiting_for: :alice, kind: :choose_new_targets, source: ...}` with no `options`/`kept_division`; Alice retargets to `[lions, bears]` (in order) and after the copy resolves Lions gained 2 counters doubled to 4 (`+1/+1`) and Bears gained 1 counter doubled to 2 (`+1/+1`), confirming each new target received its positional share.
     - Departed target & countered original (LKI, CR 707.10 / CR 115.7d / CR 115.7f): after Bob kills Cub A with *Burst Lightning* and counters the original *Biogenic Upgrade* with *Negate* before *Teach by Example*'s delayed trigger resolves, Alice still sees `current: [{:object, cub_a}, {:object, cub_b}]`, `kept_division: [2, 1]`, `cub_a` excluded from `legal_targets`, and can leave dead `cub_a` unchanged at position 0 while moving position 1 (share 1) to `bears` (receiving 1 counter doubled to 2).
  2. ***Teach by Example* copying a single-target spell (*Burst Lightning*):** chooser sees `description: "any target", min: 1, max: 1, divide: nil`, `kept_division: nil`; Bob sees the waiting stub.
  3. ***Teach by Example* copying *Macabre Waltz* cast with 1 target (an `"up to"` slot), 0 targets (empty `"up to"` slot), and multi-slot *Primal Might* with empty `t2`:**
     - 1 target: chooser sees `description: "target creature card in your graveyard", min: 1, max: 1, divide: nil`, `kept_division: nil`; Bob sees the waiting stub.
     - 0 targets: copy goes straight onto `:stack` with no `:choose_new_targets` prompt.
     - *Primal Might* (`t1: [cub], t2: []`): only `:t1` appears in `options.slots` (`description: "target creature you control", min: 1, max: 1, divide: nil, kept_division: nil`); empty `:t2` is omitted.
  4. ***Bolt Bend* changing the target of stack objects (including spells, triggered abilities, activated loyalty abilities, and spell copies):**
     - *Burst Lightning*: chooser sees `description: "any target", min: 1, max: 1, divide: nil`, `kept_division: nil`; non-acting viewer sees waiting stub.
     - 1-target *Biogenic Upgrade*: chooser sees `description: "target creature", min: 1, max: 1, divide: nil`, `kept_division: [3]` (and after resolving, the new creature receives all 3 counters doubled to 6).
     - 1-target *Macabre Waltz*: chooser sees `description: "target creature card in your graveyard", min: 1, max: 1, divide: nil`, `kept_division: nil` (and after retargeting, Alice returns the redirected creature card to hand).
     - 1-target *Chandra, Flameshaper* `-4`: chooser sees `description: "target creature or planeswalker", min: 1, max: 1, divide: nil`, `kept_division: [8]` (and after redirecting to Chandra, Chandra takes 8 damage and dies).
     - 1-target copy of *Biogenic Upgrade* (created by *Teach by Example*): chooser sees `description: "target creature", min: 1, max: 1, divide: nil`, `kept_division: [3]` (and after redirecting the copy to Bob's Bears, the copy gives Bears 6 counters while the original still gives Alice's Cub 6 counters).
     - 1-target *Soul-Shackled Zombie* ETB trigger (`constraint: :same_zone` on `{:up_to, 2}`): chooser sees `description: "target card in a graveyard", min: 1, max: 1, constraint: nil, divide: nil`, `kept_division: nil`, and can retarget to a card in the other player's graveyard.
  5. ***Thousand-Year Storm* vs. *Pyromancer's Goggles*:**
     - ***Thousand-Year Storm* reaches a distinct case** — multiple sequential copies (`remaining_copies > 0`) of *Biogenic Upgrade* cast with 2 targets (`[2, 1]`): retargeting Copy 1 leaves Copy 2's `:choose_new_targets` prompt with the unmutated original `current`, `description: "two target creatures"`, `divide: nil`, and `kept_division: [2, 1]`, verified for both players.
     - ***Pyromancer's Goggles* does not reach a distinct case:** its delayed trigger runs the identical single-copy `{:copy_spell, :triggering_object, %{new_targets?: true}}` VM path as *Teach by Example*, and no red instant or sorcery in Foundations has a divided target slot.
  6. **Unit tests & Batch G audit fixes (`test/preme/batch_g_retarget_projection_test.exs`):**
     - Formatter edge cases (`divide: :x` with `X = 0`, cross-slot lower-bound tightening, pairwise constraint suppression on `:choose_targets` when effective count holds at most 1 target while preserving Batch F's card phrase for board-clamped multi-target slots), `Targeting.slot_kept_division/3`, and Check 5 / `Checks` negative & positive cases (`:choose_targets` spec-vs-prompt bounds alignment, mismatched phrases, non-nil `divide` on retarget slots, empty `current`, missing/malformed/misordered `kept_division`, slot ID / `current` order vs `stack_data.targets`, stray `stack_data.divisions` on undivided slots, and division share sums vs resolved `divide`).
     - 3-player concession during `:choose_new_targets` (CR 800.4a / D17): refreshing `legal_targets` to drop departed permanents and add targets newly freed from departed continuous effects (*Witness Protection* + *Destroy Evil*), and preserving `current` and `kept_division: [2, 1]` on divided *Biogenic Upgrade*.
     - CR 115.7d–f multi-target slot permutation validation (`Targeting.validate_changed_targets/5`, `Targeting.slot_targets_changed?/3`, and `VM.handle_new_targets/4`): consistent `{changed, unchanged}` partitioning for undivided (unordered set) and divided (positional) slots so reordering an undivided multi-target slot neither lets an illegal cross-slot final set through nor falsely rejects an unchanged already-illegal downstream target.
- **Modules modified:** `lib/preme/targeting.ex` (`slot_kept_division/3`, `do_build_retarget_options/4`, `slot_targets_changed?/3`, and unified `partition_changed_targets/3` in `validate_changed_targets/5`), `lib/preme/effects/vm.ex` (`copy_target_slots/3`, `prompt_new_targets/7`, `validate_new_target_slots/5`, and `handle_other_player_departed/5` for `:handle_new_targets`, `:handle_choose_cast_from_exile`, `:handle_choose_objects_to_play`), `lib/preme/effects/library_actions.ex` (`handle_other_player_departed/5` for `:handle_choose_pile`), `lib/preme/sba.ex` (`handle_other_player_departed/5` for `:handle_legend_rule`), `lib/preme/triggers.ex` (`handle_other_player_departed/5` for `:handle_trigger_choose_targets`, `:handle_trigger_choose_modes`, `:handle_order_triggers`, `:handle_trigger_divide_among_targets`), `lib/preme/projection/descriptions.ex` (`format_target_spec/3` retarget mode, bounds hardening, and `<= 1` pairwise constraint suppression), `lib/preme/projection/details.ex` (`slot_kept_division/3` fallback), `lib/preme/projection.ex` (`project_prompt_options_with_source` for `:choose_new_targets` / `:retarget_stack_object`), `lib/preme/oracle/plain_data_check.ex` (Check 5 phrase-vs-bounds, `:choose_targets` bounds alignment, `<= 1` pairwise constraint check, and retarget slot invariants), `lib/preme/oracle/checks.ex` (`:choose_targets` projected bounds check and strict `kept_division` / slot-order / undivided-nil / division-sum cross-checks in `check_state_invariants/2`), plus tests (`test/preme/batch_e_audit_fixes_test.exs`, `test/preme/batch_f_drivers_test.exs` line 1731, `test/preme/batch_g_retarget_projection_test.exs`, and `test/preme/batch_g_departure_refresh_test.exs`).
- **PIE reference:** Inspected `../pie/lib/pie/projection.ex` and `../pie-research/pie-findings/README.md`. No PIE code is ported: PIE did not project target slot phrases or kept divisions on retarget prompts.

---

### 24.11 Batch I for Drivers: Zone-Change Object Links (CR 400.7, 111.7, 704.5d–e, 707.10a, 701.20)

Design note for giving drivers (`sup_preme`, D16) an unambiguous per-viewer link between an object's pre-move `object_id` and post-move `object_id` across every zone change, without leaking hidden information (CR 400.2, D13), adding cards (D18), or changing rules of play. Preserves N-player generality (D17) and `Projection.omniscient/1` (`include_internal?: true`).

**Problem.** Under CR 400.7, every zone change mints a fresh `object_id`. Today `Preme.Projection.Events` emits only one ID per filtered event (`move_zone_visible_oid/4` on `:move_zone`, and `visible_oid(ctx, new) || visible_oid(ctx, old)` on `:play_land`, `:discard_card`, `:resolve_spell`, and `:destroy_permanent`), preferring the new ID whenever visible. A driver that saw *Grizzly Bears* as object `12` on `:battlefield` and now sees *Grizzly Bears* as object `37` in `{:graveyard, :alice}` cannot tell that `12` became `37`—nor which of two *Grizzly Bears* died—and therefore cannot animate zone-to-zone motion. In addition, `Preme.Oracle.Checks` Check 3 (L2) currently checks all object IDs against one flat union of before-state, transient, and after-state IDs, so it neither enforces before/after role separation nor requires visible-to-visible moves to name both IDs.

#### 24.11.1 Survey of Every Event That Moves or Removes an Object & the Single-Record Rule

Every one of the 55 event structs in `Preme.Events` was audited against `Preme.EventPipeline`, `Preme.Stack`, `Preme.SBA`, `Preme.GameStart`, `Preme.Turn`, `Preme.Effects.VM`, and `Preme.Effects.LibraryActions`. Every event that moves an object between zones, removes an object from a zone, creates an object, reorders in place, or rolls back is classified below:

| Raw event(s) | What moves or leaves | Emits `%Events.MoveZone{}` today? | What `Projection.Events` emits today |
| --- | --- | --- | --- |
| `%Events.MoveZone{}` (direct: mill, bounce, exile, reanimate, sacrifice, tuck into library, SBA 704.5f/i/j/m, fizzled spell, mulligan return/bottom, search-to-zone, flicker, CR 800.4a exile) | Card, token, or spell copy moves `from -> to` (`old_oid -> new_oid`; same-zone reposition keeps `new_oid == old_oid`) | Yes (itself) | `:move_zone` with `card: %{object_id: new_or_old_or_nil, name} \| nil`, `from`, `to`, `position`, `owner_id`, `controller_id`, `reason` |
| `%Events.DrawCard{}` (`failed?: false`) | Card moves `{:library, pid} -> {:hand, pid}` (`top_oid -> new_oid`, `reason: :draw`) | **Yes** (`execute_live_draw_card` runs `MoveZone`, emits `[MoveZone, DrawCard]`). When `failed?: true`, no move occurs. | **Both** `:move_zone` and `:draw_card` (`card: %{object_id: new_oid_if_owner, name} \| nil`, `failed?`) |
| `%Events.DiscardCard{}` | Card moves `{:hand, pid} -> {:graveyard, pid}` (or replaced zone e.g. `:exile`, `{:library, pid}`) | **Yes** (`execute_decided_move`, emits `[MoveZone, DiscardCard]`, plus optional `CardsShown` before / `ShuffleLibrary` after `MoveZone`) | **Both** `:move_zone` and `:discard_card` (`card: %{object_id: new_or_old, name} \| nil`, `reason`) |
| `%Events.PlayLand{}` | Land card moves `{:hand, pid}` (or graveyard/exile/library via permission) `-> :battlefield` (or replaced zone) | **Yes** (`execute_decided_move`, emits `[MoveZone, PlayLand]`) | **Both** `:move_zone` and `:play_land` (`card: %{object_id: new_or_old, name}`) |
| `%Events.CastSpell{}` | Card moved `origin -> :stack` earlier at CR 601.2a (`Stack.move_spell_to_stack/4`, possibly in an earlier transition before prompts); `CastSpell` at CR 601.2i records turn history only | **Yes, at 601.2a** (`MoveZone{reason: :cast_spell}`); `CastSpell` itself moves nothing | `:move_zone` (at 601.2a) and `:cast_spell` (at 601.2i, `card: %{object_id: stack_oid, name}`, `targets`) |
| `%Events.ResolveSpell{}` | Permanent spell (card or copy): `:stack -> :battlefield`; instant/sorcery (card or copy) or unattachable Aura: `:stack -> {:graveyard, owner}` (or replaced e.g. flashback `:exile`); fizzled spell: `:stack -> {:graveyard, owner}` (no `ResolveSpell`); self-moved spell: moved during VM, then `ResolveSpell{new_object_id: nil}` | **Yes** (`MoveZone{from: :stack, to: dest, reason: :resolve_spell \| :fizzled}` precedes `ResolveSpell`; `ResolveSpell` itself moves nothing) | `:move_zone` and `:resolve_spell` (`card: %{object_id: new_or_old, name}`) |
| `%Events.DestroyPermanent{}` | Permanent (card or token) on `:battlefield -> {:graveyard, owner}` (or replaced zone); indestructible emits `[]` | **Yes** (`execute_decided_move`, emits `[MoveZone, DestroyPermanent]`) | **Both** `:move_zone` and `:destroy_permanent` (`card: %{object_id: new_or_old, name}`, `reason`) |
| `%Events.SurveilCompleted{}` | Cards chosen for graveyard move `{:library, pid} -> {:graveyard, pid}` (or replaced); kept top cards reorder in place | **Yes** (one `MoveZone{reason: :surveil}` per graveyard card before `SurveilCompleted`) | One `:move_zone` per moved card and `:surveil_completed` (counts only) |
| `%Events.CounterStackObject{}` — **card spell (`kind: :card`)** | Spell card moves `:stack -> {:graveyard, owner}` (or replaced zone) | **Yes** (`execute_decided_move`, emits `[MoveZone{reason: :countered}, CounterStackObject]`) | **Both** `:move_zone` and `:counter_stack_object` (`card: %{object_id: stack_oid, name}`) |
| `%Events.CounterStackObject{}` — **spell copy (`kind: :copy`) or stack ability (`kind: :ability`)** | Object leaves `:stack` and ceases to exist directly (CR 701.6a / 707.10a) | **No** (`[CeaseToExist{object_id: oid}, CounterStackObject{object_id: oid, new_object_id: nil}]`) | Only `:counter_stack_object` (`card: %{object_id: oid, name}` or `nil` for unrevealed hidden-source trigger); `CeaseToExist` omitted |
| `%Events.ResolveAbility{}` | Activated or triggered ability leaves `:stack` and ceases to exist (CR 608.2n; normal or fizzled) | **No** (`[CeaseToExist{object_id: stack_oid}, ResolveAbility{object_id: stack_oid, ...}]`) | Only `:resolve_ability` (`card: %{object_id: stack_oid, name}` or `nil` for unrevealed hidden-source trigger, `ability_id`, `line`, `fizzled?`); `CeaseToExist` omitted |
| `%Events.CeaseToExist{}` — **SBA 704.5d (token) / SBA 704.5e (spell copy)** | Token off `:battlefield` or spell copy off `:stack` ceases to exist after its `MoveZone` | **Preceded by `MoveZone`** (`:battlefield -> dest` or `:stack -> dest`), then `CeaseToExist{object_id: new_oid}` | `:move_zone` (currently emitting ghost `new_oid`!), `CeaseToExist` omitted |
| `%Events.CeaseToExist{}` — **CR 800.4a departure** (3+ players) | Departing player's owned objects and controlled non-card stack objects leave the game | **No** (`CeaseToExist` only; opponents' cards they controlled emit `MoveZone` to `:exile`) | `CeaseToExist` omitted; `:player_lost` / `:player_conceded` and `:move_zone` exiles emitted |
| Object creation (`CreateToken`, `CreateEmblem`, `CreateSpellCopy`, `PutAbilityOnStack`+`ActivateAbility`, `TriggerStacked`) | New object created in `:battlefield`, `:command`, or `:stack` (no prior zone) | No (not a zone change) | `:create_token`, `:create_emblem`, `:create_spell_copy`, `:activate_ability` (`stack_object_id`), `:trigger_stacked` (`stack_object_id`) |
| Same-zone reorders (`ShuffleLibrary`, `ScryCompleted`, `LibraryBottomPut`, `LibraryTopPut`, `MoveZone{from: z, to: z}`) | Object stays in same zone (no CR 400.7 new ID) | Only `MoveZone{from: z, to: z}` (`new_object_id == object_id`) | `:shuffle_library`, counts-only library events, or `:move_zone` with `from == to` |
| CR 734.1 rollback (`%Events.ActionCancelled{}`) | Uncommitted cast/activation undone to pre-action state with original `object_id` | No (undo, not a game zone change) | `:action_cancelled` |

**Decision: Option A — `:move_zone` is the single canonical record of every zone-to-zone change.**

- **Why Option A instead of folding full move records into each semantic event:**
  1. PREME's `EventPipeline` **already** executes every single zone-to-zone move of a card, token, or resolving/fizzling/bounced/exiled spell copy through `%Events.MoveZone{}` and emits `%Events.MoveZone{}` in the raw stream—including `DrawCard`, `DiscardCard`, `PlayLand`, `DestroyPermanent`, `CounterStackObject` (for card spells), `SurveilCompleted` (for graveyard cards), `CastSpell` (at CR 601.2a), and `ResolveSpell` (at CR 608.2n / 608.3a).
  2. Putting full move records on folded events would force every driver to handle 8+ event types *and* guess how to deduplicate them against the `:move_zone` already emitted beside them. Worse, `CastSpell` often arrives in a *later transition* than its CR 601.2a `MoveZone` (after `:choose_targets` / `:pay_mana` prompts), and `ResolveSpell` carries `new_object_id: nil` when a spell moves itself during resolution.
  3. Under Option A, every existing semantic event keeps its exact meaning and fields for game logs, while board motion has one single source of truth.
- **Fields on `:move_zone` (extending the existing shape, zero breaking removals):**
  ```elixir
  %{
    type: :move_zone,
    from: Zones.zone_key() | nil,
    to: Zones.zone_key(),
    previous_object_id: GameObject.object_id() | nil,
    new_object_id: GameObject.object_id() | nil,
    card: %{object_id: GameObject.object_id() | nil, name: String.t()} | nil,
    position: :top | :bottom,
    owner_id: Player.id() | nil,
    controller_id: Player.id() | nil,
    reason: atom() | nil
  }
  ```
  - `previous_object_id` and `new_object_id` are **always present** on every `:move_zone` map (possibly `nil` per §24.11.2). Both names match PREME's existing CR 400.7 vocabulary (`GameObject.previous_object_id`, `Events.MoveZone.new_object_id`) and avoid the internal grantor key `:from_object_id` (forbidden by `PlainDataCheck`).
  - `card` keeps its existing shape `%{object_id: new_object_id || previous_object_id, name: name}` when the viewer may know the card's name, else `nil`. Using `new_object_id || previous_object_id` preserves backwards compatibility with `sup_preme`'s log reader while ensuring a dying token or resolving spell copy (whose `new_object_id` is `nil` because it ceased to exist) points to its real pre-move ID rather than a ghost ID.
- **Fields added to `:resolve_ability` and `:counter_stack_object` (objects leaving `:stack` without a `:move_zone`):**
  - `:resolve_ability` adds `stack_object_id: GameObject.object_id() | nil` (always the resolved/fizzled ability's public `:stack` OID in `prev_allowed_oids`, matching `:activate_ability` and `:trigger_stacked` in §24.1.3—so even an unrevealed hidden-source triggered ability with `card: nil` still identifies which stack object left `:stack`).
  - `:counter_stack_object` adds `stack_object_id: GameObject.object_id() | nil` (always the countered stack object's public `:stack` OID in `prev_allowed_oids`).
  - `CeaseToExist` remains omitted as internal plumbing: emitting `:cease_to_exist` would either expose ghost nonexistent IDs for same-transition dying tokens/copies or flood multiplayer CR 800.4a departures with 60 hidden library/hand removals.
- **How a driver avoids counting any move twice (exact driver rule):**
  1. **Zone-to-zone travel (including spells reaching `:stack`):** consume **only** `:move_zone` (skipping `from == to` same-zone repositions for cross-zone motion). Never animate a move from `:draw_card`, `:discard_card`, `:play_land`, `:cast_spell`, `:resolve_spell`, `:destroy_permanent`, or `:surveil_completed`—they are semantic annotations for the log. In particular, a spell card enters `:stack` at CR 601.2a via `:move_zone` (`to: :stack, reason: :cast_spell`), possibly on an earlier transition before prompts complete; `:cast_spell` (CR 601.2i) creates no stack entry and only annotates commitment on the spell already on `:stack`.
  2. **Entering a zone from nowhere (tokens, emblems, spell copies, and stack abilities):**
     - `:create_token` (enters `:battlefield`), `:create_emblem` (enters `:command`), `:create_spell_copy` (enters `:stack`), and `:trigger_stacked` (enters `:stack`, emitted in the exact transition the triggered ability is placed on `:stack` under CR 603.3b).
     - **Activated abilities (CR 602.2a–b):** internal `%Events.PutAbilityOnStack{}` (CR 602.2a) is omitted from filtered events, while `:activate_ability` (`stack_object_id != nil`) is emitted only at CR 602.2b commitment (mana abilities have `mana_ability?: true, stack_object_id: nil` and never use `:stack`).
       - For a **zero-prompt activation**, `PutAbilityOnStack` and `ActivateAbility` happen in the same transition, so `:activate_ability` (`stack_object_id != nil`) announces the new stack entry in the transition where it appears.
       - For a **prompted activation** (pausing for modes, X, hybrid, targets, mana, or other costs), `PutAbilityOnStack` puts `stack_object_id` onto `after_proj.stack` on the *earlier* announcement transition with **no** filtered creation event, and `:activate_ability` arrives on a *later* transition when `stack_object_id` is already on `:stack`.
       - **Exact rule:** treat `:activate_ability` (`stack_object_id != nil`) as creating the stack entry **only if** `stack_object_id` is not already present on `:stack` (otherwise treat it as the CR 602.2b commitment annotation and refresh finalized fields such as targets from `after_proj.stack`), and read any newly appearing `:kind == :ability` stack entry in `after_proj.stack` that has no `:trigger_stacked` or `:activate_ability` event in the transition directly from `after_proj.stack`.
  3. **Leaving `:stack` directly without entering another zone:** `:resolve_ability` (always removes `stack_object_id` from `:stack`), and `:counter_stack_object` **iff** no `:move_zone` in the same transition had `previous_object_id == ev.stack_object_id` (distinguishing a countered spell copy or stack ability—which ceased directly—from a countered card spell, whose `:move_zone` with `previous_object_id == ev.stack_object_id` already animated `:stack -> graveyard/exile`).
  4. **Projection-reconciled stack & board changes (no move/removal event):**
     - **Prompted CR 602.2a ability announcement:** read the newly added `:kind == :ability` entry directly from `after_proj.stack` (see Rule 2).
     - **CR 734.1 rollback (`:action_cancelled`):** takes an uncommitted spell off `:stack` (restoring the card to its origin zone with its original `object_id`) or takes an uncommitted activated ability off `:stack` with no `:move_zone` / `:resolve_ability` / `:counter_stack_object`—reconcile `:stack` (and the restored origin zone) against `after_proj`.
     - **CR 800.4a departure (`:player_lost` / `:player_conceded`):** departing player's owned objects and controlled non-card stack objects cease to exist with no removal event (opponents' cards they controlled emit `:move_zone` to `:exile`)—reconcile removed objects against `after_proj`.
     - **Delayed SBA 704.5d–e cessation:** a token off `:battlefield` or spell copy off `:stack` that survived a transition due to a mid-resolution prompt and ceases in a *later* transition—reconcile removed objects against `after_proj`.

#### 24.11.2 Visibility Rules for Both IDs & Edge Cases

In `Preme.Projection.Events.filter/4`:
1. **`ceased_oids`:** precomputed from all `%Events.CeaseToExist{object_id: oid}` in `events`.
2. **`prev_allowed_oids` at event `ev`:** `before_visible_oids ∪ transient_before_oids`, where `transient_before_oids` starts empty and is updated **strictly after** each event (`advance_ctx_after`) with OIDs created in visible zones (`CreateToken`, `CreateSpellCopy`, `CreateEmblem`, `PutAbilityOnStack`, `TriggerStacked`) or landed in a viewer-visible zone by an earlier `MoveZone` whose `new_object_id not in ceased_oids` (`CastSpell`, `ActivateAbility`, `DrawCard`, and unmoved `PlayLand` do not add to `transient_before_oids`, relying on their preceding `MoveZone` or `PutAbilityOnStack`). Library shuffle/reorder events (`ShuffleLibrary`, `LibraryBottomPut`, `LibraryTopPut`, `ScryCompleted`, `SurveilCompleted`, and same-zone library `MoveZone{from: {:library, _}, to: {:library, _}}`) prune affected library OIDs from `before_visible_oids`, `transient_before_oids`, and `shown_after_oids` (alongside `shown_eids` and `authorized_eids`) before any subsequent move (CR 701.20d / 701.24a). `prev_allowed_oids` **never** includes `after_public_oids` and **never** includes `ev`'s own `new_object_id` on a cross-zone move (`from != to`). During `filter_one(ev, ctx)`, `ctx.allowed_oids` also includes `current_event_created_oids(ev)` (`CreateToken`, `CreateSpellCopy`, `CreateEmblem`, `PutAbilityOnStack`, `TriggerStacked`) and `visible_new_oid` (for `MoveZone`) so an object created and removed later in the same transition (e.g., a 0/0 token dying to SBA 704.5f) still emits its creation OID while `prev_allowed_oids` stays strictly pre-event; `CastSpell` and `ActivateAbility` create nothing and never override `ceased_oids`.
   - `previous_object_id = if is_integer(ev.object_id) and ev.object_id in prev_allowed_oids, do: ev.object_id, else: nil`.
3. **`visible_new_oid(ctx, to_zone, new_oid)` at a `MoveZone`:**
   - `new_object_id = if is_integer(ev.new_object_id) and ev.new_object_id not in ceased_oids and zone_visible_to?(ev.to, viewer), do: ev.new_object_id, else: nil`. (No `after_entering_bf` override: on a Stage 1 CR 400.6 pause, no `:battlefield` `MoveZone` has executed yet, and on resume the object is already in `before_visible_oids` with `to: :battlefield`; gating strictly on `zone_visible_to?(ev.to, viewer)` guarantees hidden destinations like `{:library, _}` and `{:hand, opponent}` always yield `new_object_id: nil`.)
   - Multi-hop moves in one transition chain cleanly when every intermediate zone is visible (e.g., Flicker `battlefield (10) -> exile (25) -> battlefield (26)` emits `10 -> 25` then `25 -> 26`, because `25 not in ceased_oids` enters `transient_before_oids` after Event 1). A hidden intermediate zone (e.g., `hand -> library -> graveyard`) breaks the chain (`10 -> nil`, then `nil -> 26`).
   - On accompanying semantic events (`:play_land`, `:discard_card`, `:resolve_spell`, `:destroy_permanent`), `allowed_oids` likewise excludes `MoveZone` destination IDs in `ceased_oids`, so `card.object_id` falls back to the visible pre-move ID rather than emitting a ghost ceased ID.

**Per-viewer behavior on every edge case:**

| Edge case | Acting / Owner viewer | Opponent viewer | `:spectator` |
| --- | --- | --- | --- |
| **Card cast from owner's hand** (`{:hand, owner} -> :stack`, CR 601.2a) | `prev: hand_oid`, `new: stack_oid`, `card: %{object_id: stack_oid, name}` | `prev: nil`, `new: stack_oid`, `card: %{object_id: stack_oid, name}` | `prev: nil`, `new: stack_oid`, `card: %{object_id: stack_oid, name}` |
| **Permanent bounced to owner's hand** (`:battlefield -> {:hand, owner}`) | `prev: bf_oid`, `new: hand_oid`, `card: %{object_id: hand_oid, name}` | `prev: bf_oid`, `new: nil`, `card: %{object_id: bf_oid, name}` | `prev: bf_oid`, `new: nil`, `card: %{object_id: bf_oid, name}` |
| **Card milled** (`{:library, owner} -> {:graveyard, owner}`, hidden top) | `prev: nil`, `new: gy_oid`, `card: %{object_id: gy_oid, name}` | `prev: nil`, `new: gy_oid`, `card: %{object_id: gy_oid, name}` | `prev: nil`, `new: gy_oid`, `card: %{object_id: gy_oid, name}` |
| **Card milled from visible top of library** (CR 401.2 e.g. *Vizier of the Menagerie*, **no** prior shuffle) | `prev: top_oid`, `new: gy_oid` (for authorized looker; `prev: nil` if `ShuffleLibrary` preceded the mill) | `prev: nil`, `new: gy_oid` | `prev: nil`, `new: gy_oid` |
| **Card put into library** (top, bottom, or shuffled; e.g., *Uncharted Voyage* from `:battlefield`, or mulligan from `{:hand, owner}`) | From `:battlefield`: `prev: bf_oid, new: nil`. From own hand: `prev: hand_oid, new: nil`. Destination `{:library, _}` **always** yields `new: nil` so shuffled or reordered libraries never become trackable. | From `:battlefield`: `prev: bf_oid, new: nil`. From opp hand: `prev: nil, new: nil, card: nil`. | Same as opponent. |
| **Revealed card (CR 701.20) & cards shown by an effect** | `CardsShown` exposes `name` (`shown_eids`), **never** hidden source OIDs. Search-to-hand with reveal: searcher saw `lib_oid` in `:search_library` prompt (`before_visible_oids`) -> `prev: lib_oid, new: hand_oid`. *Pilfer* look-at-hand then discard: both looker (saw `hand_oid` in prompt) and hand owner get `prev: hand_oid, new: gy_oid`. *Progenitus* reveal-and-shuffle discard: owner gets `prev: hand_oid, new: nil, card: %{object_id: hand_oid, name: "Progenitus"}`. CR 400.6 *Uncharted Haven* (after `:choose_color` prompt): all viewers saw `entering_oid` in `before_state`'s `entering_battlefield` -> `prev: entering_oid, new: bf_oid`. | Search-to-hand with reveal: `prev: nil, new: nil, card: %{object_id: nil, name}`. *Pilfer* discard: looker gets `prev: hand_oid, new: gy_oid`. *Progenitus* discard: `prev: nil, new: nil, card: %{object_id: nil, name: "Progenitus"}` (then `ShuffleLibrary` clears `shown_eids`). CR 400.6 *Uncharted Haven*: `prev: entering_oid, new: bf_oid`. | Search-to-hand with reveal: `prev: nil, new: nil, card: %{object_id: nil, name}`. *Pilfer* discard: `prev: nil, new: gy_oid`. *Progenitus*: `prev: nil, new: nil, card: %{object_id: nil, name: "Progenitus"}`. CR 400.6 *Uncharted Haven*: `prev: entering_oid, new: bf_oid`. |
| **Token leaving `:battlefield` and ceasing to exist (CR 111.7, 704.5d)** | Same-transition SBA (normal death, destroy, exile, bounce, tuck): `from: :battlefield, to: dest, prev: token_oid, new: nil, card: %{object_id: token_oid, name}` (`temp_oid in ceased_oids`, zero ghost ID). If a mid-resolution prompt pauses *before* SBA runs, `temp_oid` is live in `after_state`: `new: temp_oid` iff `dest` is visible to viewer, else `nil`. | Same (`prev: token_oid, new: nil` on same-transition SBA; if paused before SBA, `new: temp_oid` for public `dest`, `nil` for opp hand / library). | Same as opponent. |
| **Spell copy leaving `:stack` (CR 707.10a, 704.5e, 608.3f)** | Instant/sorcery copy resolving, fizzling, bounced, or exiled (same-transition SBA 704.5e): `:move_zone` with `from: :stack, to: dest, prev: copy_oid, new: nil, card: %{object_id: copy_oid, name}`. Permanent spell copy resolving to `:battlefield` (promoted to `:token`, stays live): `:move_zone` with `prev: copy_oid, new: bf_oid`. Countered spell copy (direct `CeaseToExist` + `CounterStackObject`, no `MoveZone`): `:counter_stack_object` with `stack_object_id: copy_oid, card: %{object_id: copy_oid, name}`. | Same (all stack objects and public destinations are public). | Same. |
| **Face-down objects** | **No path exists in the engine today** for face-down permanents, spells, or exiled cards (no `face_down?` flag, morph, disguise, manifest, cloak, foretell, or face-down exile in `lib/preme/`). The only face-down construct today is the `:face_down` pile of `:separate_piles` / `:choose_pile` (*Curator of Destinies* in `LibraryActions`), whose cards stay in hidden `{:library, owner}` until moved: when the face-down pile moves to `{:hand, owner}`, owner gets `prev: nil, new: hand_oid, card: %{object_id: hand_oid, name}`; when it moves to `{:graveyard, owner}`, everyone gets `prev: nil, new: gy_oid`. (Future CR 708 / CR 406.3 face-down objects in public zones will expose public `object_id` links while keeping hidden names/characteristics redacted.) | Face-down pile to opp hand: `prev: nil, new: nil, card: nil`. Face-up pile to opp hand: chooser saw `face_up` OIDs in `:choose_pile` prompt -> `prev: lib_oid, new: nil, card: %{object_id: lib_oid, name}`. Face-down pile to graveyard: `prev: nil, new: gy_oid`. | Face-down or face-up pile to opp hand: `prev: nil, new: nil, card: nil`. To graveyard: `prev: nil, new: gy_oid`. |

#### 24.11.3 Extending Check 3 in `Preme.Oracle.Checks` (L2b + L5), Pre-Fix Failure & Cost

`Preme.Oracle.Checks` keeps its own independent CR visibility predicates (CR 400.2, 401.2, 402.3, 406.3, 701.20 — never reusing `Preme.Projection.Events` or `Preme.Projection.Details`):

1. **Independent chronological tracking:**
   - Computes per-state visible OIDs from `Projection.omniscient/1` (including `frozen_library_tops`) and `Characteristics.rule_effects/1` (`before_rules`, `after_rules`): public zones, own hand, CR 400.6 entering-battlefield objects, a library card **only** when it is the top card of `{:library, owner_id}`, not frozen under CR 401.5, and `viewer` is authorized by `RuleEffects.top_of_library_viewers/2` (CR 401.2, 401.5 — never trusting `obj.visible_to`), and acting player's `pending_prompt.options` restricted by prompt `kind` strictly to card-projecting fields (`:cards`, `:revealed_hand`, `:looked_hand`, `:library`, `:face_up`, own-hand `:hand`, and `:candidates` on card-selection prompts — never `:source_object_id`, `:from_object_id`, `:triggers`, `:choose_replacement` `:candidates`, `:plans`, or `:permissions`).
   - Precomputes `ceased_oids` from `%Events.CeaseToExist{object_id: oid}` in `raw_events`.
   - Splits `transient_oids` into `transient_before_oids` (updated **only** in `advance_after` for created visible OIDs and non-ceased visible `MoveZone` destinations — never `CastSpell`, `ActivateAbility`, `DrawCard`, or unmoved `PlayLand` — and pruned on library shuffle/reorder events including same-zone library `MoveZone`) and `shown_after_oids` (hidden `after_omni` OIDs exposed chronologically by authorized `CardsShown`, pruned on library shuffle/reorder).
   - For `kind: :ability` `MoveZone` (e.g., CR 725.1b `Turn.end_turn_now/2`) and `CeaseToExist` events, ability source names are recorded only in `all_known_names` and gated through `add_stack_object_names/5` (`event_ability_source_allowed?/3`), preventing unrevealed hidden-source ability names from passing L4.
   - At each raw event `ev`:
     - `prev_allowed_oids = before_oids ∪ transient_before_oids`.
     - For `%Events.MoveZone{to: to, object_id: old_oid, new_object_id: new_oid}`: `expected_prev_oid = if is_integer(old_oid) and old_oid in prev_allowed_oids, do: old_oid, else: nil`; `expected_new_oid = if is_integer(new_oid) and new_oid not in ceased_oids and zone_visible_to?(to, viewer), do: new_oid, else: nil`; `new_allowed_oids = if expected_new_oid, do: MapSet.new([expected_new_oid]), else: MapSet.new()`.
     - For every non-`MoveZone` event: `new_allowed_oids = MapSet.new()` (never admitting `shown_after_oids`, `after_entering_bf`, or unrelated `after_public_oids` into `:new_object_id`).
     - General `allowed_oids` for non-role object-ID keys is `prev_allowed_oids ∪ new_allowed_oids ∪ after_public_oids ∪ shown_after_oids ∪ current_event_created_oids` (excluding `MoveZone` destination IDs in `ceased_oids`, and with `CastSpell` and `ActivateAbility` contributing no `current_event_created_oids`).
2. **Two new rules inside Check 3 (plus `stack_object_id` on stack removals):**
   - **Rule 1 (L2b — Role-specific before/after authorization):** walks every filtered event; any non-nil `:previous_object_id` / `"previous_object_id"` must be in `spec.prev_allowed_oids`, and any non-nil `:new_object_id` / `"new_object_id"` must be in `spec.new_allowed_oids`. Also adds `:previous_object_id` / `"previous_object_id"` to `@object_id_keys`.
   - **Rule 2 (L5 — Visible-move link completeness):** for every paired `:move_zone`, asserts `Map.has_key?(fev, :previous_object_id)`, `Map.has_key?(fev, :new_object_id)`, `fev.from == raw_ev.from`, `fev.to == raw_ev.to`, `fev.previous_object_id == spec.expected_prev_oid`, and `fev.new_object_id == spec.expected_new_oid`. Thus every object moving between two viewer-visible zones (and not ceasing to exist in the same transition) must name both IDs, and every hidden or ceased end must be `nil`.
   - **Stack-removal `stack_object_id`:** extends `check_stack_event_oid` to `:resolve_ability` and `:counter_stack_object`, asserting `fev.stack_object_id == raw_ev.object_id` and `raw_ev.object_id in spec.prev_allowed_oids`.
3. **Pre-fix failure verification:** Verified before modifying `Preme.Projection.Events`: running `mix preme.oracle oracle/scenarios/core/combat.yaml` with L2b + L5 enabled failed immediately on 13 of 16 scenarios (11 on L5 missing `:previous_object_id` on `:move_zone`, 2 on Check 4 missing `:stack_object_id` on `:resolve_ability`). After implementing `Preme.Projection.Events`, all 16/16 `combat.yaml` scenarios and all 4,358/4,358 oracle scenarios pass.
4. **Measured cost to the oracle run:** One linear scan of `raw_events` for `ceased_oids` plus O(1) `MapSet` lookups per event, with **zero** additional `Projection.for_player` or `Layers` evaluations. Measured on all 4,358 oracle scenarios: **56.6s wall-clock (6m42.7s user)** vs. Batch G's **56.5s wall-clock (6m38.6s user)** baseline (**~+0.1s / +0.2% wall-clock, +4.1s / +1.0% user**).

#### 24.11.4 Implementation Modules, PIE Reference & Unit Test Plan

- **Modules to modify during implementation:**
  - `lib/preme/projection/events.ex` — precompute `ceased_oids`, track `transient_before_oids` in `advance_ctx_after` and `shown_after_oids` on `CardsShown` (pruning `before_visible_oids`, `transient_before_oids`, and `shown_after_oids` in `invalidate_library_cards`), include `current_event_created_oids(ev)` and `visible_new_oid` in `ctx.allowed_oids` during `filter_one`, compute `prev_allowed_oids`, emit `previous_object_id` and `new_object_id` on `:move_zone`, emit `stack_object_id` on `:resolve_ability` and `:counter_stack_object`, and exclude ceased `MoveZone` destination IDs from `allowed_oids`.
  - `lib/preme/oracle/checks.ex` — independent `ceased_oids` / `transient_before_oids` / `prev_allowed_oids` / `new_allowed_oids` tracking, L2b role-specific check, L5 `:move_zone` link completeness check, `:previous_object_id` in `@object_id_keys`, and `stack_object_id` exactness on `:resolve_ability` and `:counter_stack_object`.
  - `test/preme/batch_b_drivers_test.exs` — update any synthetic `:move_zone` / `:resolve_ability` / `:counter_stack_object` fixture passed directly to `Checks.check_filtered_events_no_leak/5` if it omits the new required keys.
- **PIE reference (`../pie/lib/pie/projection.ex`):** Inspected `Pie.Projection.project_event/2`. PIE kept raw `%Pie.Events.MoveZone{}` structs and gated `object_id`/`new_object_id` solely by static `zone_visible_to?(from/to, viewer_id)` without chronological reveal, prompt, CR 400.6, library-shuffle, or ceased-token handling. No PIE code is ported.
- **Fresh real-game unit tests (`test/preme/batch_i_zone_links_test.exs`), checking both players (acting player and opponent, plus `:spectator`) and running `Checks.check_transition/3`:**
  1. Creature dying to damage (*Burst Lightning* killing *Grizzly Bears*, `:battlefield -> {:graveyard, _}`) and creature destroyed by a destroy effect (*Hero's Downfall* on *Grizzly Bears*): both players see `previous_object_id` and `new_object_id` on `:move_zone` (and `:destroy_permanent` is only a semantic annotation, never a second move).
  2. Two creatures with the same name (*Grizzly Bears* A and B), one dying: `previous_object_id` matches the exact dying creature's ID, not the survivor's.
  3. Creature spell cast from hand and resolving (*Grizzly Bears*, `{:hand, :alice} -> :stack -> :battlefield`): caster sees both IDs on cast and resolution; opponent sees `nil -> stack_oid` on cast and `stack_oid -> bf_oid` on resolution.
  4. Spell countered (*Essence Scatter* / *Negate* countering *Grizzly Bears* / *Burst Lightning*, `:stack -> {:graveyard, _}`): both see `stack_oid -> gy_oid` on `:move_zone` and `stack_object_id: stack_oid` on `:counter_stack_object`.
  5. Permanent returned to owner's hand (*Unsummon* on Bob's *Grizzly Bears*): Bob sees `bf_oid -> hand_oid`; Alice and `:spectator` see `bf_oid -> nil`.
  6. Land played (*Forest* from hand; plus *Uncharted Haven* CR 400.6 entering-battlefield choice), card discarded (*Burglar Rat*, plus *Pilfer* looked-hand discard where both looker and owner see `hand_oid -> gy_oid` while `:spectator` sees `nil -> gy_oid`), and card drawn (*Opt* / draw step; plus *Vizier of the Menagerie* visible top-of-library draw).
  7. Card milled (*Crow of Dark Tidings*, normal hidden library vs. *Vizier of the Menagerie* visible top vs. after shuffle) and card put on top of library (*Uncharted Voyage* from `:battlefield -> {:library, _}`, both see `bf_oid -> nil`; plus *Progenitus* reveal-and-shuffle discard replacement).
  8. Creature card returned from graveyard to battlefield (*Zombify* returning *Grizzly Bears*, `{:graveyard, :alice} -> :battlefield`): both see `gy_oid -> bf_oid`.
  9. Card exiled from battlefield (*Banishing Light* exiling Bob's *Grizzly Bears*, `:battlefield -> :exile`, and returning `:exile -> :battlefield` when *Banishing Light* leaves): both see both IDs on both moves.
  10. Token dying (*Cat Collector* / *Hare Apparent* token killed by *Burst Lightning* / *Hero's Downfall*, plus bounced by *Unsummon*): both see `previous_object_id: token_oid, new_object_id: nil` and `card.object_id == token_oid` (no ghost ID).
  11. Spell copy resolving or leaving the stack (*Teach by Example* copying *Burst Lightning*): resolving copy emits `:move_zone` `from: :stack, to: {:graveyard, :alice}, previous_object_id: copy_oid, new_object_id: nil`; countered copy (*Negate*) emits `:counter_stack_object` with `stack_object_id: copy_oid` and no `:move_zone`; stack ability resolving/fizzling emits `:resolve_ability` with `stack_object_id`.
  12. Check 3 (L2b + L5) negative tests: swapped `previous_object_id`/`new_object_id`, hidden `previous_object_id`, hidden `new_object_id`, ghost ceased `new_object_id`, missing `:previous_object_id` or `:new_object_id` on a visible-to-visible `:move_zone`, and missing/wrong `stack_object_id` on `:resolve_ability` / `:counter_stack_object`.
