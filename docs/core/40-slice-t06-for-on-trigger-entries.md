## 40. Slice t06: `for` on Trigger Entries (`Preme.IR.Eval`, `Preme.PendingTrigger`, `Preme.Triggers`, `Preme.Projection`, `Preme.Oracle.*`, CR 603.2, 603.3b–d, 608.2h, 400.7, `SCENARIOS.md` 2026-12-10)

Implements the 2026-12-10 `SCENARIOS.md` `for` key on `stack`, `trigger_order`, and `trigger_targets`
entries, together with the refined interchangeable-triggers rule: every trigger instance knows the
object its trigger event names (CR 603.2, CR 608.2h) and whether its ability text refers to that
object; instances whose text refers to the event's object and that name different objects are not
interchangeable (so the adapter refuses to order them itself); and the adapter strictly matches `for`
in `stack`, `trigger_order`, and `trigger_targets`, failing loudly whenever `for` names an object no
instance names, appears on an entry that needs none, or is omitted where instances of one ability
naming different event objects must be ordered. Preserves D13 (no hidden-information leak), D16
(pure core, opaque `%GameState{}` via `Projection.omniscient/1`, `:safe`-serializable state), D17
(N-player), D18 (zero card names or card-specific rules in `lib/`), zero template or IR changes
(`mix preme.templates` and `mix preme.coverage --pool vintage --diff` unchanged), and zero edits to
`oracle/`.

### 40.1 Engine Representation (`Preme.IR.Eval`, `Preme.PendingTrigger`, `Preme.Triggers`)

#### Single source of truth for the trigger event's object (`Preme.IR.Eval`)

`Preme.IR.Eval.do_resolve_refs(_state, :triggering_object, ctx, _env)` already resolves "that
creature" / "that permanent" / "that spell" at resolution time (CR 608.2h) by checking
`ctx.triggering_subject` for `{:object, oid}` and falling back to `extract_event_object(ctx.triggering_event)`.
Extract this into a single public helper:

```elixir
@spec triggering_object_id(term(), term()) :: GameObject.object_id() | nil
def triggering_object_id({:object, oid}, _triggering_event) when is_integer(oid), do: oid
def triggering_object_id({:player, _pid}, _triggering_event), do: nil
def triggering_object_id(_triggering_subject, triggering_event), do: extract_event_object(triggering_event)
```

The `{:player, _}` clause must precede the fallback: `:sacrificed_batch` queues
`triggering_subject: {:player, sac_pid}` with the first sacrificed permanent's
`%Events.MoveZone{from: :battlefield}` as `triggering_event`, and `{:attacks_with_count, n}`
queues `{:player, pid}` with a `%Events.DeclareAttackers{}`, so without the clause
`extract_event_object/1` would attribute one event object to batch and player-count triggers
that name none under CR 603.2. The only `{:player, _}`-subjected events that do name a card
(`:discards_card`, `:cycled`) already rewrite `triggering_subject` to `{:object, new_oid}`
in `Triggers.match_extracted_subject/2`, so they are unaffected.

and call `triggering_object_id/2` from both `do_resolve_refs/4` and `Preme.Triggers`, so trigger
metadata and resolution always agree on which CR 400.7 object the trigger event names:

- `:blocks_creature`, `:becomes_blocked_by`, `:deals_combat_damage_to_creature`:
  `Triggers.match_extracted_subject/2` maps `{:combat_pair, actor_oid, other_oid}` to
  `triggering_subject: {:object, other_oid}` -> `other_oid` (e.g., each blocker of Engulfing
  Slagwurm or each attacker it blocks, or each non-flanking blocker of a creature with Flanking).
- `:enters_battlefield` (`MoveZone` / `CreateToken`): `triggering_subject: {:object, new_oid}` ->
  `new_oid` (e.g., each opponent's creature entering for Illusory Gains).
- `:dies`, `:sacrificed`, `:leaves_battlefield`: `triggering_subject: {:object, old_oid}` ->
  `old_oid` (captured in `state.lki` during Stage 2 before Stage 3 `Triggers.collect/3`).
- `:becomes_targeted`: `triggering_subject: {:object, stack_oid}` -> `stack_oid` (the spell or
  ability on the stack, e.g., Ward).
- `:cast_spell`, `:attacks`, `:attacks_alone`, `:blocks`, `:becomes_blocked`, `:becomes_tapped`,
  `:becomes_untapped`, `:counters_put`, `:explores`, `:turned_face_up`, `:became_plotted`,
  `:time_counter_removed`, `:last_time_counter_removed`, `:deals_combat_damage`,
  `:deals_combat_damage_to_player`, `:deals_noncombat_damage_to_opponent`, `:discards_card`,
  `:cycled`: returns the event's `object_id`.
- Player-only / step / reflexive events (`:life_gained`, `:life_lost`, `:draws_card`,
  `{:nth_card_drawn, n}`, `{:attacks_with_count, n}`, `{:step_begins, step}`,
  `:player_counters_added`, `:foretold`, `:investigate`, `:sacrificed_batch`, `:reflexive`):
  returns `nil`.

#### New field on `%Preme.PendingTrigger{}`: `event_object`

One `:safe`-serializable map field carries everything the instance knows about the object its
trigger event names:

```elixir
@type event_object :: %{
        object_id: GameObject.object_id() | nil,
        entity_id: GameObject.entity_id() | nil,
        refers?: boolean()
      }
```

- `object_id` — the CR 400.7 `object_id` returned by `Eval.triggering_object_id/2` at trigger time.
- `entity_id` — the physical card/token/emblem `entity_id` of `object_id`, resolved at
  trigger-creation time via `Map.get(state.objects, oid) || Map.get(state.lki, oid)`. Capturing it
  when the trigger is queued guarantees it stays available even if the object later leaves its zone
  (CR 400.7, `SCENARIOS.md` Rule 3: labels follow the physical card across zones) or was already in
  `state.lki` (as for `:dies` / `:sacrificed` / `:leaves_battlefield`). For an ability on the stack
  (whose `entity_id` is `nil`), this is `nil`.
- `refers?` — whether the ability's IR refers to the object its trigger event names. Computed from
  the full unchosen ability at creation time in `build_pending_trigger/4` and preserved unchanged
  across `handle_trigger_choose_modes/4` (which clears `modes: []` after compiling chosen modes).

The three travel in **one** field, not three: `%Preme.PendingTrigger{}` would otherwise reach 34
struct fields, past Elixir's 32-field struct limit that `mix credo --strict`
(`Credo.Check.Warning.StructFieldAmount`) reports as a warning. Nothing is silenced — the fields are
grouped instead. For the same reason the two pre-existing modal fields `unique_modes_per_object?`
and `prior_chosen_modes` are grouped into one `unique_modes: %{per_object?: boolean(),
prior_chosen: MapSet.t()}` field, which keeps the struct at 31. Both maps are plain `:safe` data and
`Preme.Projection.for_player/2` never shows either.

#### Determining `refers_to_event_object?/1` and `for_entity_id/1` (`Preme.Triggers`)

1. **`Triggers.refers_to_event_object?(ab_or_trigger) :: boolean()`:**
   Inspects `[Map.get(x, :effect), Map.get(x, :condition), Map.get(x, :targets, []), Map.get(x, :modes, [])]`
   with a pure AST walker `ir_references_event_object?/1` that matches the scope boundaries of
   `Preme.IR.Validator.validate_trigger_referents/3`:
   - Returns `true` on `:triggering_object` and on `{:create_delayed_trigger, %{tracked_source: :triggering_move}}`.
   - Walks `%TargetSpec{filter: filter}` and `%ModeSpec{targets: targets, effect: effect}` so target
     restrictions (e.g., `{:same_name_as, :triggering_object}`, `{:controller, {:controller_of, :triggering_object}}`)
     and modal trigger branches are inspected.
   - Respects nested trigger/effect scopes (never falsely attributing a nested trigger's own
     `:triggering_object` to the outer trigger):
     - `{:create_delayed_trigger, %{tracked_subject: subj}}` -> walks `subj` only (not `body`);
       other `{:create_delayed_trigger, _}` -> `false`.
     - `{:layer6, {:grant_ability, _ab}}`, `{:custom, _spec, _kws}`, `{:rule, _}`,
       `{:queue_reflexive_trigger, _body}` -> `false`.
     - `{:copy_of, obj_subj, _exc}` -> walks `obj_subj` only.
     - `{:create_emblem, subj, _inner_ab}` -> walks `subj` only.
     - `{:add_mana, _m, mult, _opts}`, `{:add_mana_choice, _a, mult, _opts}`,
       `{:add_mana_tracked, _m, mult, _spec}` -> walks `mult` only.
     - `{:register_effect, :continuous, spec}` when `is_map(spec)` -> walks `Map.delete(spec, :filter)`.
     - `{:register_effect, :replacement, %{affected: subj}}` -> walks `subj` only.
     - `{:may_pay_cost, payer, cost, {:reflexive_trigger, _body}}` -> walks `payer` and `cost` only.
   - Does **not** inspect `trigger_condition` (checked only at trigger time, never re-checked at
     resolution) or `filter` / `other_filter` (trigger-matching predicates only).
   - Recurses through plain lists, tuples, and non-struct maps.

2. **`Triggers.for_entity_id(trigger_or_map) :: GameObject.entity_id() | nil`:**
   Returns the event object's `entity_id` iff all three hold:
   - the **cached** `refers_to_event_object?` answer is `true` — `%PendingTrigger{}` reads
     `event_object.refers?` and a prompt summary reads its `refers_to_event_object?` key, so a
     modal trigger whose *other* mode refers to the event object keeps its `for` identity after
     `handle_trigger_choose_modes/4` has cleared `modes` and installed the chosen mode's IR
     (CR 603.3 / CR 603.3c: the ability on the stack has the text of the ability that created it).
     A plain map carrying neither key is recomputed with `refers_to_event_object?/1`;
   - `not self_only_event_trigger?(event, filter)`;
   - the cached `entity_id` is an integer (`event_object.entity_id`, or a summary's
     `triggering_object_entity_id`).
   Otherwise returns `nil`.

   `self_only_event_trigger?(event, :self)` is `true` unless `event` is (or `{:any_of, evs}`
   contains) one of the four two-object events in `Triggers` where `filter: :self` matches the
   source while `triggering_subject` is the *other* object:
   `[:blocks_creature, :becomes_blocked_by, :deals_combat_damage_to_creature, :becomes_targeted]`.
   For any `filter != :self` (such as `{:predicate, ...}` on Illusory Gains or Exalted, or `:any` on
   a delayed trigger), `self_only_event_trigger?/2` is `false`.

   This cleanly distinguishes:
   - Triggers that refer to a distinct event object (Engulfing Slagwurm, Illusory Gains, Flanking,
     Ward, Exalted, "Whenever a creature enters, put a +1/+1 counter on that creature", etc.):
     `refers_to_event_object?: true`, `for_entity_id: event_obj_eid`.
   - Non-referring triggers whose event happens to have an object (Landfall token creation on
     Elfsworn Giant, Soul Warden's life gain, Llanowar Visionary's self-ETB draw):
     `refers_to_event_object?: false`, `for_entity_id: nil`.
   - Objectless triggers (upkeep, life gain, draw, reflexive):
     `triggering_object_id: nil`, `refers_to_event_object?: false`, `for_entity_id: nil`.
   - Self-only synthesized triggers whose IR uses `:triggering_object` as a synonym for `:self`
     (Persist, Undying, Cascade, Storm — `filter: :self` on `:dies` / `:cast_spell`):
     `refers_to_event_object?: true` (so two *different* Persist creatures dying simultaneously
     have distinct `triggering_object_id`s and are not treated as interchangeable, while two
     instances of Persist on the *same* creature share `triggering_object_id` and remain
     interchangeable), and `for_entity_id: nil` (a self-only trigger can never trigger for another
     object and needs no `for`).

#### Propagation to prompts and `stack_data`

`build_pending_trigger/4` captures the metadata once, into `event_object`, from
`Eval.triggering_object_id/2`, `resolve_trigger_object_entity_id/2` and `refers_to_event_object?/1`.
The four places that hand a trigger to a driver or to the stack flatten that map into the three
internal keys the adapter reads (`triggering_object_id`, `triggering_object_entity_id`,
`refers_to_event_object?`) plus `for_entity_id` from `Triggers.for_entity_id/1`:

- **`prompt_order_triggers/7`:** each entry in `prompt.options.triggers` carries the four keys.
- **`stack_triggers_one_by_one/6` (`:choose_modes`) and `choose_trigger_targets/6` (`:choose_targets`):**
  `prompt.options` carries the four keys.
- **`push_trigger_to_stack/4`:** `stack_data` carries the four keys.
- **`queue_madness_trigger/7`:** builds its `%PendingTrigger{}` with
  `event_object: %{object_id: exiled_oid, entity_id: eid, refers?: false}` (a madness trigger's
  event names the exiled card, but its text refers to nothing the event names).
- **Reflexive triggers (`Preme.Effects.VM`)** leave `event_object` at its default
  `%{object_id: nil, entity_id: nil, refers?: false}`: a reflexive trigger names no event object.
- **N-player departure (CR 800.4a, D17):** `handle_player_departed/5` and
  `handle_other_player_departed/5` require no special changes — `%PendingTrigger{}` carries these
  immutable fields automatically even if another player leaves the game.

### 40.2 Projection & Hidden-Information Boundary (`Preme.Projection`, `Preme.Oracle.PlainDataCheck`)

- **`Preme.Projection`:**
  - `Details.render_trigger_summary/5` constructs an explicit 7-key viewer-safe map for
    `:order_triggers`, so none of the four internal fields leak into `Projection.for_player/2`.
  - Strip `:for_entity_id`, `:triggering_object_id`, `:triggering_object_entity_id`, and
    `:refers_to_event_object?` in:
    1. `project_prompt_options_with_source` for `:choose_targets` (beside `:source_entity_id`, `:from_entity_id`),
    2. `project_prompt_options` for `:choose_modes`, and
    3. the fallback `project_prompt_options` clause covering `:choose_targets` / `:choose_modes` /
       `:divide_among_targets`.
  - `Projection.omniscient/1` passes `obj.stack_data` and `state.pending_prompt` through unchanged,
    preserving the opaque `%GameState{}` boundary (D16).
- **`Preme.Oracle.PlainDataCheck`:**
  - Add `:for_entity_id`, `:triggering_object_id`, `:triggering_object_entity_id`, and
    `:refers_to_event_object?` to `@forbidden_keys` (beside `:from_entity_id` and
    `:unambiguous_targets?`), enforcing that none of them ever leaks into `Projection.for_player/2`
    or projected events.

### 40.3 Oracle Adapter (`Preme.Oracle.Preflight`, `Preme.Oracle.ChoicePool`, `Preme.Oracle.StepExecutor`, `Preme.Oracle.Expectations`)

#### 40.3.1 `Preme.Oracle.Preflight`

- **`trigger_order` (`check_single_choice_value("trigger_order", ...)`):**
  - Allow keys `["trigger", "from", "line", "for"]` on map entries.
  - Validate `is_binary(entry["for"])` whenever `"for"` is present (blocking otherwise with
    `"unsupported trigger_order.for: #{inspect(entry["for"])}"`). Applies to both legal and
    `illegal.trigger_order`.
- **`trigger_targets` (`@supported_trigger_target_keys`, `check_trigger_target_entry/1`):**
  - Add `"for"` to `@supported_trigger_target_keys`:
    `~w(trigger from line for mode targets divide)`.
  - Add `:ok <- check_optional_string(entry, "for", "trigger_targets.for")` to
    `check_trigger_target_entry/1`.
  - Keep `check_trigger_entry_has_payload/1` requiring `"targets"` or `"mode"`. Applies to both
    legal and `illegal.trigger_targets`.
- **`stack` (`valid_stack_expect_item?/1`):**
  - Replace the four `"trigger"` clauses with a single check for `%{"trigger" => lbl} = m` when
    `is_binary(lbl)`: keys subset of `["trigger", "from", "line", "for"]`, optional `"from"` binary,
    optional `"line"` positive integer (`>= 1`), optional `"for"` binary.
  - Keep `"spell"` and `"ability"` clauses rejecting `"for"` (blocks with
    `"unsupported stack expectation item: ..."`).
- **`valid_target_entry?/1` (targets on `cast` / `activate` / `trigger_targets`):**
  - Unchanged: `oracle/scripts/check_scenarios.exs`'s `one_target_ref/2` accepts only
    `~w(trigger ability line from)`, and the 2026-12-10 change added `for` specifically to `stack`,
    `trigger_order`, and `trigger_targets`.

#### 40.3.2 `Preme.Oracle.ChoicePool`

- Extend `trigger_entry_matches?/5` with `trigger_for_matches?(entry, opts, labels)`:
  ```elixir
  defp trigger_for_matches?(entry, opts, labels) do
    for_eid = Keyword.get(opts, :for_entity_id)

    case Map.fetch(entry, "for") do
      {:ok, for_lbl} ->
        is_binary(for_lbl) and not is_nil(for_eid) and Map.fetch(labels, for_lbl) == {:ok, for_eid}

      :error ->
        true
    end
  end
  ```
- When `Keyword.get(opts, :for_entity_id)` is non-nil, `pop_last_matching_trigger_entry/5`,
  `pop_last_matching_mode_entry/5`, and `pop_last_trigger_mode_entry/5` prefer the last matching
  entry that explicitly carries `"for"` over a matching entry that omits `"for"` (falling back to
  the last matching entry without `"for"` if none carries `"for"`). Thus an explicit
  `{ trigger: src, for: archdruid, ... }` entry is always matched to `archdruid` even in mixed
  lists.
- When `pop_last_trigger_mode_entry/5` strips `"mode"` from a single-integer modal entry that also
  carries `"targets"` (no `"divide"`), `Map.delete(entry, "mode")` automatically preserves `"for"`
  for the immediately following `:choose_targets` prompt.
- An entry carrying `"for"` on a trigger with `for_entity_id == nil`, or naming an object that does
  not match any trigger instance (or an unknown label), fails `trigger_for_matches?/3` and is never
  popped — failing the scenario loudly (either unanswered prompt or unused legal/illegal choice in
  `ChoicePool.check_all_used/1`).

#### 40.3.3 `Preme.Oracle.StepExecutor`

1. **Refined interchangeable-triggers rule (`interchangeable_triggers?/2`, `trigger_interchange_signature/1`):**
   Include `refers_to_event_object?` in `trigger_interchange_signature/1` (comparing text, event,
   filter, condition, modes, targets, effect, and `refers_to_event_object?`) and check event-object
   equivalence in `interchangeable_trigger_event_objects?/2`:
   - When `refers_to_event_object?` is `false` (e.g., Elfsworn Giant's Landfall for two lands, Soul
     Warden for two creatures): **interchangeable**, auto-ordered by the adapter.
   - When `refers_to_event_object?` is `true` and every instance names the **same**
     `triggering_object_id` (e.g., two Exalted triggers on one lone attacker, two instances of
     Flanking on one blocker, two instances of Persist on one dying creature): **interchangeable**.
   - When `refers_to_event_object?` is `true` and every instance names a **distinct** live non-stack
     object (`oid` in `view.objects`, `zone_key != :stack`, non-nil `entity_id`) and
     `interchangeable_unlabeled?(view, ctx.labels, oids, ctx.shown_to)` is `true` (unlabeled, with
     identical characteristics, counters, damage, attachments, combat state, status, visibility,
     and `shown_to`, per `SCENARIOS.md` lines 470–472, settled Option A): **interchangeable**,
     auto-ordered by the adapter and recorded in `auto_ordered_batches` (e.g., Good-Fortune Unicorn
     triggering for two identical unlabeled Goblin tokens created simultaneously by Dragon Fodder).
   - Otherwise — any event object is labeled (even if two labeled creatures have identical
     characteristics), differs in characteristics/counters/damage/attachments/status, is on the
     stack (`zone_key == :stack`, where order and `stack_data` distinguish entries), is LKI-only
     (not in `view.objects`), or has uneven multiplicity (e.g., `[A, A, B]`): **not**
     interchangeable; omitting `trigger_order` fails loudly with
     `"unanswered question: order_triggers for #{pid}"` and labeled `stack` expectations require
     exact order.
   - **Pinned-oracle note:** `oracle/scenarios/core/flanking.yaml`
     (`flanking-triggers-once-per-nonflanking-blocker`) double-blocks Benalish Cavalry with Savannah
     Lions and Bear Cub without giving `trigger_order`, relying on the pre-2026-12-10 rule. Per the
     batch brief, we do **not** weaken the rule; we report every remaining pre-2026-12-10 scenario
     failing under the refined rule for the orchestrator to settle.

2. **Strict `trigger_order` matching (`translate_trigger_order/3`, `match_trigger_order_entry/4`):**
   Unify map-entry matching so every valid combination of `trigger`, `from`, `line`, and `for` is
   handled consistently (while preserving bare string labels and delayed-trigger `nil_line_own`
   behaviour):
   - Validate allowed keys `["trigger", "from", "line", "for"]` and types (`from`/`for` binary,
     `line` positive integer) even if `StepExecutor` is driven without `Preflight`.
   - Resolve `trigger`, optional `from`, and optional `for` labels in `labels` (failing loudly with
     `"unknown label in trigger_order: ..."` on any missing label).
   - Filter `remaining` by origin `(source_entity_id, from_entity_id, from_line / line)` (with the
     existing own-before-granted preference for bare labels and `nil_line_own` tie-breaker).
   - **When `"for"` is present (`for_eid`):**
     - Require `Map.get(t, :for_entity_id) == for_eid`.
     - If no trigger in `remaining` matches: if any origin-matching trigger has `for_entity_id == nil`,
       fail loudly with
       `"trigger_order entry #{inspect(entry)} specifies `for`, but matching trigger does not refer to an event object"`;
       otherwise fail with
       `"trigger_order entry #{inspect(entry)} did not match any pending trigger"`.
     - Resolve the ability signature `{from_entity_id, from_line, line}` from the remaining matches
       (with the delayed-trigger `{nil, nil, nil}` tie-breaker when `from` and `line` are omitted);
       if `line` is omitted and multiple distinct lines remain without a delayed tie-breaker, fail
       as ambiguous.
   - **When `"for"` is omitted (both bare labels and map entries):**
     - First resolve the single ability signature `{from_entity_id, from_line, line}` the entry
       targets from `remaining` (preferring own triggers over granted ones for bare labels, and
       breaking own-without-`line` ties in favor of a remaining delayed `{nil, nil, nil}` trigger;
       otherwise failing as ambiguous on distinct triggered abilities).
     - Then run the multi-event-object ambiguity check (`ambiguous_for_entity_ids?/1`) over **all**
       pending instances of that resolved `(source_entity_id, sig)` in `all_triggers` (not only
       `remaining`, and without conflating distinct abilities such as a printed `line: 1` trigger
       and a delayed `line: nil` trigger, or two granted lines), based on `:for_entity_id` rather
       than raw `:triggering_object_id`:
       - If two or more distinct non-nil `for_entity_id`s exist in that batch, or a non-nil
         `for_entity_id` shares the batch with a `nil` `for_entity_id` (such as a labeled spell
         alongside an unlabelable stack ability/copy targeting a permanent with Ward), an entry
         without `for` may match only a remaining `for_entity_id: nil` instance; when none remains,
         fail loudly with
         `"ambiguous ...: multiple instances naming different event objects pending; specify `for`"`.
       - When every instance in the batch has `for_entity_id: nil` (e.g., two stack abilities or
         spell copies targeting one Ward permanent, or two self-only Persist/Undying incarnations),
         `for` can never match any of them, so omitting `for` is permitted while
         `interchangeable_triggers?/1` still refuses to auto-order distinct `triggering_object_id`s.
     - Single-instance triggers (e.g., `wurm_a` for `cub_a` and `wurm_b` for `cub_b`, where each
       `source_entity_id` has only one pending trigger, or a printed `line: 1` trigger alongside a
       single delayed `line: nil` trigger on the same source) have only 1 distinct event object per
       `(source, sig)` and continue to match without `for`.

3. **`trigger_targets`-derived ordering (`order_from_trigger_targets/4`, replacing `ordered_by_trigger_targets?/4`):**
   When `trigger_order` is omitted and all pending triggers share one `(source_entity_id, line,
   from_entity_id, from_line)` and `ChoicePool.peek_legal(pool, pid, "trigger_targets")` has exactly
   `length(triggers)` origin-matching entries (matched strictly with `not is_nil(first.source_entity_id)`
   and `Map.fetch(labels, lbl) == {:ok, first.source_entity_id}` so unknown labels can never match a
   `nil` `source_entity_id` such as a spell copy):
   - Check `ambiguous_for_entity_ids?(triggers)` (two or more distinct non-nil `for_entity_id`s, or
     a non-nil `for_entity_id` mixed with `nil`).
   - **If ambiguous:**
     - Walk the origin-matching entries **top-of-stack first** and prepend each matched instance's
       id, exactly as `translate_trigger_order/3` does for an explicit `trigger_order`, so the
       result is the bottom-to-top stacking order `Triggers.handle_order_triggers/4` wants
       (prepending already reverses; no second `Enum.reverse/1`). Entries carrying `"for"` match
       their `for_entity_id` (failing on unknown label or unmatched object); entries without `"for"`
       match only a remaining `for_entity_id: nil` instance and otherwise return `false` so
       `answer_order_triggers_default/6` fails with `"unanswered question: order_triggers for #{pid}"`.
   - **If not ambiguous** (all instances share one non-nil `for_entity_id`, or all have `for_entity_id: nil`):
     - Still verify that any `"for"` key present on those entries resolves in `labels` and matches
       `first.for_entity_id` (returning `{:fail, msg}` if an entry specifies `"for"` on a trigger
       with `for_entity_id == nil` or a wrong/unknown label).
     - Otherwise return `{:ok, prompt.options.trigger_ids}` (preserving existing Felidar Retreat
       and multi-instance targeted trigger behaviour).

4. **Threading `for_entity_id` to `ChoicePool`:**
   - Extend `trigger_from_opts/1` (used by `answer_trigger_targets_from_pool/7` and
     `maybe_test_first_slot_illegal_trigger/6`) and `answer_trigger_modes/6` to include
     `for_entity_id: Map.get(opts, :for_entity_id)`.
   - Thus legal and `illegal` `trigger_targets` (targeted, modal, multi-mode, and divided) all match
     `for` strictly against the exact trigger instance being stacked.

#### 40.3.4 `Preme.Oracle.Expectations`

- In `check_top_key(..., "stack", ...)`: represent each `:triggered_ability` stack entry as the
  6-tuple `{:trigger, source_eid, line, from_eid, from_line, for_eid}`, reading
  `for_eid = get_in(obj, [:stack_data, :for_entity_id])` from `Projection.omniscient(state)`.
- In `normalize_expected_stack_item/2`:
  - Replace the four `"trigger"` clauses with a unified clause for `%{"trigger" => lbl} = item`
    checking allowed keys `["trigger", "from", "line", "for"]` and types, preserving exact existing
    `line` / `from` / `from_line` normalization (`nil` vs `:any_from` / `:any_line`), and resolving
    optional `"for"` via `fetch_stack_label/2` (`:any_for` if omitted).
  - Guard the `"spell"` and `"ability"` clauses with exact `map_size` and type checks
    (`map_size(item) == 1 and is_binary(lbl)`; `map_size(item) == 3 and is_binary(lbl) and
    is_binary(from_lbl) and is_integer(line) and line >= 1`; `map_size(item) == 2 and
    is_binary(lbl) and is_integer(line) and line >= 1`). Elixir map patterns match by subset, so
    without the guards `%{"spell" => ..., "for" => ...}` and
    `%{"ability" => ..., "line" => 1, "for" => ...}` would silently match and drop `"for"`
    instead of failing.
  - Add a catch-all returning `{:fail, "unsupported stack expectation item: #{inspect(other)}"}` so
    `"for"` on `"spell"` or `"ability"` (or any malformed item bypassing `Preflight`) fails cleanly
    rather than raising `FunctionClauseError` or being silently ignored.
- In `stack_entry_matches?/2`:
  - Match 6-tuple `:trigger` entries with:
    `for_ok? = exp_for_eid == :any_for or (not is_nil(for_eid) and for_eid == exp_for_eid)`.
  - Single-instance expectations with `for` (as in all five multi-trigger held scenarios after the
    first trigger resolves, e.g. `stack: [{ trigger: wurm, for: archdruid }]` and
    `stack: [{ trigger: gains, for: lions }]`) pass because `for_eid` matches `exp_for_eid`.
  - Single-instance expectations without `for` (`stack: [{ trigger: wurm }]`) pass because
    `exp_for_eid == :any_for`.
  - Any `for` naming a different object, an unknown label, or placed on a trigger with
    `for_eid == nil` (no event object, non-referring text, or self-only) fails loudly.

#### 40.3.5 Strictness Summary

| Case | Where | Result |
| --- | --- | --- |
| `for` on `spell` or `ability` stack entry | `Preflight` / `Expectations` | Blocked / `{:fail, ...}` |
| Non-string `"trigger"` label on a `trigger_order` entry | `Preflight` | Blocked: `unsupported trigger_order entry` |
| Non-string `for` value | `Preflight` / `StepExecutor` / `Expectations` | Blocked / `{:fail, ...}` |
| `for` naming an unknown label | `StepExecutor` / `Expectations` / `ChoicePool` | `{:fail, ...}` (or unused/unanswered) |
| `for` naming an object no instance names (or wrong instance) | `stack`, `trigger_order`, `trigger_targets` (legal & `illegal`) | `{:fail, ...}` (mismatch / unused / unanswered; never accepted as an `illegal` refusal) |
| `for` on a trigger with no event object (upkeep, life gain, draw, reflexive) | `stack`, `trigger_order`, `trigger_targets` | `{:fail, ...}` (`for_entity_id == nil`) |
| `for` on a trigger whose text does not refer to its event object (Landfall, Soul Warden, self-ETB draw) | `stack`, `trigger_order`, `trigger_targets` | `{:fail, ...}` (`refers_to_event_object? == false` -> `for_entity_id == nil`) |
| `for` on a self-only trigger (Persist, Undying, Cascade, Storm) | `stack`, `trigger_order`, `trigger_targets` | `{:fail, ...}` (`self_only_event_trigger? == true` -> `for_entity_id == nil`) |
| Omitted `trigger_order` when 2+ referring instances name different objects | `StepExecutor` (`:order_triggers`) | `{:fail, "unanswered question: order_triggers ..."}` |
| Omitted `for` in `trigger_order` (e.g. `[wurm, wurm]`) when 2+ referring instances of one ability name different objects | `StepExecutor` (`translate_trigger_order`) | `{:fail, "ambiguous trigger_order entry ..."}` |
| Omitted `for` in `trigger_targets` used to infer order when 2+ referring instances name different objects | `StepExecutor` (`order_from_trigger_targets`) | `{:fail, "unanswered question: order_triggers ..."}` |
| `for` on a `trigger_targets` entry that carries neither `targets` nor `mode` | `Preflight` | Blocked: the rules give no question to answer (CR 603.3c–d) |
| `illegal.trigger_targets` entry whose `for` names an object no instance names | `ChoicePool` (`trigger_for_matches?/3`) | Never offered to any `:choose_targets` prompt, so `{:fail, "unused choices: ..."}` |
| `illegal.trigger_targets` entry with a valid `for` | `ChoicePool` / `StepExecutor` | Offered to exactly the instance it names and refused by the game |
| Wrong stack order for two referring instances with `for` | `Expectations` | `{:fail, "expected stack ..."}` |

### 40.4 Tests (`test/preme/slice_t06_for_on_trigger_entries_test.exs`)

A fresh suite (no PIE tests ported, independent of gitignored `data/pass/` paths), driving
`Preme.Oracle.Runner.run_scenario/3` over real Scryfall cards plus the engine functions directly:

1. **Engine metadata:** `Eval.triggering_object_id/2` (object subject, `{:player, _}` batch and
   attacker-count subjects returning `nil`, the event-object fallback); `refers_to_event_object?/1`
   over effect / condition / target filters / modes and over every nested scope boundary
   (`:create_delayed_trigger`, `:layer6`/`:grant_ability`, `:custom`, `:queue_reflexive_trigger`,
   `:triggering_object` in `trigger_condition` and in `filter`); `for_entity_id/1` for a referring
   two-object trigger, a non-referring text, self-only `:self` events and a missing entity.
2. **CR 603.3c across mode selection:** a modal `%PendingTrigger{}` whose *other* mode refers to
   the event object keeps `for_entity_id` after `handle_trigger_choose_modes/4` clears `modes` —
   asserted on the `:choose_modes` prompt options, on the `TriggerStacked` event's `stack_data`, and
   through `for_entity_id/1` again.
3. **`:safe` serialization:** `:erlang.term_to_binary/1` -> `:erlang.binary_to_term(bin, [:safe])`
   round-trips `event_object`.
4. **Both orders with `for`, end to end:** Engulfing Slagwurm blocked by Elvish Archdruid and
   Llanowar Elves in both orders, asserting the 2-entry `stack` with `for`, the 1-entry `stack` with
   `for` after the first trigger resolves, and the life totals (24 / 23).
5. **`trigger_targets` answers the order too** (Stalking Vengeance, damage based on the dying creature’s power — referring to
   the event object *and* targeted, so two instances from one simultaneous death are not
   interchangeable): `trigger_order` omitted and the order taken from `trigger_targets` entries with
   `for`, in both list orders, each asserting the resulting `stack` top-first with `for`; the same
   entries without `for` fail with `unanswered question: order_triggers`; `for` naming an object no
   instance names, and `for` naming an unknown label, both fail; an `illegal.trigger_targets` entry
   whose `for` names no instance is never offered (fails as unused) and one with a valid `for` is
   offered to the instance it names and refused.
6. **`ChoicePool` entry matching:** an entry's `for` matches only the instance whose event names that
   object; an instance with no event object and one whose `for` names another object never match; an
   explicit `for` entry wins over a bare one in a mixed list.
7. **`stack` expectations with `for`:** wrong order fails; `for` on the wrong instance fails; an
   unknown `for` label fails; `from` + `line` + `for` on one entry are all compared; a bare entry
   matches any instance, so order still has to be right.
8. **Strictness:** `for` on a `spell` and on an `ability` stack entry is blocked; non-string `for`
   is blocked in `trigger_order` and in `stack`; `for` on a `trigger_targets` entry with neither
   `targets` nor `mode` is blocked; omitting `trigger_order` when two instances name different
   objects fails loudly; `trigger_order` entries without `for` fail as ambiguous; `for` naming an
   object no instance names and `for` naming an unknown label fail in `trigger_order`; `for` on a
   trigger whose text does not refer to its event object fails.
9. **Interchangeability preserved:** two Soul Warden triggers whose text does not refer to the
   entering creature (the landfall shape) are still auto-ordered by the adapter with no
   `trigger_order` given.
10. **Hidden-information boundary:** the passing `:order_triggers` run proves `PlainDataCheck`'s
    forbidden keys (`:for_entity_id`, `:triggering_object_id`, `:triggering_object_entity_id`,
    `:refers_to_event_object?`) never reach a driver.
11. **Per-ability-signature scoping in `trigger_order`:** granted referring triggers naming two
    different event objects reject bare/un-`for`'d entries even after an earlier entry popped one
    (`[{ trigger: c, from: eq, for: o1 }, c]`, `[{ trigger: c, from: eq, for: o1 }, { trigger: c, from: eq }]`);
    a source with one printed referring trigger (`line: 1`) and one delayed referring trigger
    (`line: nil`) naming different objects (or the same object) passes in both orders (bare and map
    forms) without false rejection, while two delayed referring triggers alongside a printed trigger
    still require `for`; two distinct granted referring lines from one granter are not conflated.
12. **Unlabelable event objects (`for_entity_id: nil`) and nil `source_entity_id`:** two stack
    abilities simultaneously targeting one Ward permanent (distinct `triggering_object_id`s, both
    `for_entity_id: nil`) are orderable via `trigger_order` without `for` (while omitting
    `trigger_order` still fails as non-interchangeable); a mixed batch of one labeled spell and one
    unlabelable stack ability orders in both orders via `trigger_order` and via `trigger_targets`
    while rejecting omitted `for` for the labeled spell; two targeted triggers with `for_entity_id: nil`
    order via `trigger_targets` without `for`; and `tt_origin_entries/3` refuses to match unknown
    labels against a `nil` `source_entity_id`.
13. **Interchangeable unlabeled event objects (Option A):** two Good-Fortune Unicorn triggers naming
    two identical unlabeled Goblin tokens created simultaneously auto-order and pass; two identical
    *labeled* Bear Cubs still fail without `trigger_order`; two unlabeled creatures with different
    characteristics (Bear Cub + Savannah Lions) or different counters (one with a `+1/+1` counter)
    still fail without `trigger_order`.

Acceptance & quality commands to run during the build phase:
- `HEX_OFFLINE=1 mix preme.oracle data/pass/t06/held/*.yaml` (all scenarios in `engulfing-slagwurm.yaml` and `illusory-gains.yaml` passing)
- `HEX_OFFLINE=1 mix preme.oracle` (keep 0 failed and 161 pending, except any pinned-oracle scenarios failing under the refined interchangeable-triggers rule, which are listed with their triggers in the build report without weakening the rule)
- `HEX_OFFLINE=1 mix preme.templates` and `HEX_OFFLINE=1 mix preme.coverage --pool vintage --diff` (unchanged)
- `HEX_OFFLINE=1 mix format --check-formatted`, `HEX_OFFLINE=1 mix compile --warnings-as-errors` (dev and `MIX_ENV=test`), `HEX_OFFLINE=1 mix test`, `HEX_OFFLINE=1 mix credo --strict`, `HEX_OFFLINE=1 mix dialyzer`
