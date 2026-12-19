## 34. Batch Y: Engine Fixes (Tier 2 Held Files)

Six root-cause engine and adapter fixes discovered by the Tier 2 held card files. All changes preserve D16 (pure functional core, opaque `%GameState{}`, engine never names a driver), D17 (N-player `turn_order` / APNAP), D18 (zero card names or card-specific rules in `lib/`), and zero template or IR drift (`mix preme.templates` and `mix preme.coverage --pool vintage --diff` remain unchanged).

---

### 34.1 Item 1: Last Known Information for Public-Zone Moves (`Preme.IR.Eval`, CR 400.7, 608.2h)

- **Root Cause:** `Eval.follow_info_object_id/3` previously checked only `match?(%LKI{zone: :battlefield}, Map.get(state.lki, oid))` before following `env[:"$moved_objects"]` to the new object in the destination zone. When an effect moved a card from another public zone (e.g., graveyard -> battlefield as a copy, exile -> battlefield as a copy, or stack -> graveyard for a countered `{X}` spell) and then read `"that card"` / `"it"` (`{:object_stat, :mana_value, ...}`), it followed `$moved_objects` into the destination zone and read the new object's copied/destination characteristics instead of the card's LKI from its prior public zone (CR 608.2h).
- **Root Fix (`Preme.IR.Eval`):** Updated `follow_info_object_id/3` to return `oid` (reading `state.lki[oid]`) whenever `Map.get(state.lki, oid)` is `%LKI{zone: z}` and `Zones.public?(z)` (battlefield, graveyard, stack, exile, command), continuing to follow `$moved_objects` only when the prior zone was hidden (`:hand` / `:library`) or no public-zone LKI was captured.

---

### 34.2 Item 2: Untargeted Modal Casts / Activations / Triggers (`Preme.Oracle.StepExecutor`, `SCENARIOS.md`)

- **Root Cause:** `SCENARIOS.md` (`cast` row) specifies that when `mode` is a list, `targets` has one list per chosen mode, using `[]` for a mode with no targets (e.g., `mode: [3, 4], targets: [[], []]`). `StepExecutor.maybe_put_targets_provided/2` set `targets_provided?: true` whenever `targets != []`, so `[[], []]` triggered `Stack`'s `active_specs == [] and targets_provided?` rejection (`:unexpected_targets`). The same applied to `casts` entries and untargeted fused spells (`face: [1, 2], targets: [[], []]`). (`activate` with modes and `trigger_targets` already routed per-mode target queues cleanly through `build_mode_target_queues/3`.)
- **Root Fix (`Preme.Oracle.StepExecutor`):** Added `explicit_targets_provided?/1` (used by `maybe_put_targets_provided/2` for both `cast` and `casts`) and `empty_fused_targets?/1` (used by `check_unused_action_keys/1`): when `mode` or `face` is a list and `targets` is a list of lists, `targets_provided?` is `true` only if at least one per-mode/per-face list is non-empty (so non-empty targets for untargeted modes are still rejected, while all-empty nested lists like `[[], []]` succeed).

---

### 34.3 Item 3: Guarding Impossible Optional (`:may`) Actions (`Preme.Effects.VM`, `Preme.EventPipeline`, CR 111.8, 115.6, 301.5b–c, 303.4d, 400.7, 603.5, 608.2d, 701.3a–b)

- **Root Cause:**
  - `Preme.Effects.VM.may_option_legal?/6` (delegating to `do_may_option_legal?/6`) currently guards only `:mill`, `:discard_cards`, `:sacrifice`/`:sacrifice_by`, `:choose_and_sacrifice`, and `{:modify_counters, :add, :self, ...}` and falls through to `true` for every other op. Separately, `VM.step` has an ad-hoc `skip_empty_linked?` bypass for `{:move_zone, {:linked_exiled, :self}, ...}` that skips without emitting `%Events.OptionalActionDeclined{}`.
  - As a result, `VM.prompt_next_may/7` still prompts `%Prompt{kind: :confirm_may}` in cases where the optional action has become impossible under CR 608.2d:
    1. **Attach (`{:attach, src_subj, target_subj}` / `{:attach_self, target_subj}`):** e.g., `"you may attach this Equipment to it"` when the entering legendary creature left the battlefield before the trigger resolved (CR 400.7), stopped being a legal attachment host, or `{SELF}` left the battlefield / became a creature (CR 301.5c, CR 701.3a).
    2. **Zone move (`{:move_zone, obj_subj, dest, opts}`):** e.g., `[optional graveyard creature return]` when 0 targets were chosen for the `"up to one"` slot (CR 115.6, ruling `38db297e`) or when every resolved object is no longer movable from its current zone.
    3. **Other targeted optional ops with an empty target slot (`{:slot, id}`):** e.g., `"you may destroy/tap/untap/counter/damage/buff up to one target ..."` when 0 targets were chosen (or all targets in that slot became illegal on resolution while another slot kept the spell/ability from fizzling).
- **Root Fix (`Preme.Effects.VM`, `Preme.EventPipeline`):**
  1. **Single attachment-legality predicate (`Preme.EventPipeline.legal_attachment?/3`):**
     - Promote `EventPipeline.legal_attachment?/3` from `defp` to `@doc false def legal_attachment?/3` so `VM` and `EventPipeline` share one source of truth for CR 301.5c (Equipment: non-creature source, creature target, no protection) and CR 303.4d (Aura: non-creature source, all enchant filters satisfied, no protection).
     - Note: `legal_attachment?/3` deliberately does **not** reject `src_obj.attached_to == host_oid` (checked only in `execute(AttachPermanent)` for CR 701.3b timestamp preservation), because re-attaching an Equipment or Aura to the permanent it is already attached to is a legal no-op under CR 701.3b, not an impossible action.
  2. **Extend `VM.unwrap_may_guarded_op/1` and `VM.may_option_legal?/6`:**
     - Unwrap `{:attach_self, target_subj}` -> `{:attach, :self, target_subj}` alongside existing `{:seq, [first | _]}`, `{:let, _, producer, _}`, `{:let_int, ...}`, `{:let_objects, ...}`, and `{:sacrifice_by, _, obj_subj}` unwrappers.
     - **`{:attach, src_subj, target_subj}`:** Resolve `src_oids = filter_live_battlefield(state, Eval.resolve_objects(state, src_subj, ctx, env))` and `host_oids = filter_live_battlefield(state, Eval.resolve_objects(state, target_subj, ctx, env))`. Return `true` iff `Enum.any?(src_oids, fn s -> Enum.any?(host_oids, fn h -> s != h and EventPipeline.legal_attachment?(state, s, h) end) end)`.
     - **`{:move_zone, obj_subj, dest, opts}` (when `is_map(opts)`):** Resolve `oids = Eval.resolve_objects_tracking_zone_change(state, obj_subj, ctx, env)`. Return `true` iff at least one `oid` is actually movable under `VM`'s move rules (rejecting `obj.kind == :token and z != :battlefield` per CR 111.8 since a token already off the battlefield cannot change zones):
       - `dest == :battlefield`: `Map.get(state.objects, oid)` is `%GameObject{zone: z, owner_id: owner, kind: kind}` with `z != :battlefield`, `kind != :token`, `from_zone_matches?(z, Map.get(opts, :from))`, and the entering controller (per `effective_move_zone_opts(:battlefield, opts)`) is a live player.
       - `dest in [:hand, :graveyard, :exile, :library]`: `Map.get(state.objects, oid)` is `%GameObject{zone: z, owner_id: owner, kind: kind}` with `not (kind == :token and z != :battlefield)`, `from_zone_matches?(z, Map.get(opts, :from))`, `z != elem(non_bf_zone_dest(dest, owner, opts), 0)` when `dest in [:hand, :graveyard, :exile]` (`:library` allows top/bottom repositioning within `{:library, owner}`), and `live_player?(state, owner)` when `dest == :library and Map.get(opts, :position) == :owner_choice`.
       - Remove the ad-hoc `skip_empty_linked?` special case in `VM.step({:may, ...})` so empty `{:linked_exiled, :self}` moves flow through the same `may_option_legal?/6` + `%Events.OptionalActionDeclined{}` path.
     - **Empty target-slot guard for other targeted optional ops:** For `{:destroy, {:slot, id}}`, `{:destroy, {:slot, id}, _opts}`, `{:tap, {:slot, id}}`, `{:untap, {:slot, id}}`, `{:counter_stack_object, {:slot, id}}`, `{:exile_until, {:slot, id}, _}`, `{:double_counters, {:slot, id}, _}`, `{:skip_next_untap, {:slot, id}, _}`, `{:double_power, {:slot, id}, _}`, `{:exile_and_suspend, {:slot, id}, _}`, `{:counter_and_suspend, {:slot, id}, _}`, `{:explore, {:slot, id}, amt}`, `{:regenerate, {:slot, id}}`, `{:modify_counters, :add | :remove, {:slot, id}, _kind, amt}`, `{:register_effect, :continuous, %{target: {:slot, id}}}`, `{:deal_damage, {:slot, id}, amt}`, and `{:deal_damage_from, src, subj, amt}` (when either `src` or `subj` is `{:slot, _}`): return `false` when the target slot resolves to `[]` (`Eval.resolve_refs/4` for `:deal_damage`/`:deal_damage_from` recipient, `Eval.resolve_objects/4` for object-only ops and `{:slot, _}` `:deal_damage_from` source), or when a non-divided amount expression evaluates to `:no_information` via `Eval.eval_int_checked/4` (skipping `eval_int_checked/4` when `amt` is `{:divided, _}` in `:modify_counters` / `:deal_damage`).
     - **Preserved unguarded / exempt cases:** `:draw_cards` (explicit CR 608.2d / CR 121.3 exception), `:search_library` (CR 701.23a), mass subjects (e.g., `"Ally creatures you control"`), and `:fight` when `:self` left while its target is still live (preserving `affectionate-indrik.yaml#indrik-gone-before-resolution-no-damage`, CR 701.14b, ruling `f45cb371`).
  3. **Auto-decline, refusal & meaning-dump parity:**
     - When `may_option_legal?/6` returns `false`, `prompt_next_may/7` automatically declines without prompting and emits `%Events.OptionalActionDeclined{player_id: pid, action: may_action_tag(inner_op)}`, and `handle_confirm_may/4` continues to reject `true` with `{:error, :illegal_may_choice}`. `StepExecutor.settle_auto_declined_mays/2` already settles omitted `may`, explicit `may: false`, and `illegal: { may: true }` against that event while failing loudly on `may: true` or `illegal: { may: false }`; no adapter change is needed.
     - Add matching clauses to `VM.effective_may_guard/1` (sharing `unwrap_may_guarded_op/1`) so `Preme.Templates.RuntimeSemantics` and meaning dumps accurately report the new guards (without altering any compiled IR or `baselines/pool_coverage.tsv`).
- **Unit Tests:**
  - `{:may, :controller, {:attach, :self, :triggering_object}}` and `{:attach_self, ...}` auto-decline with `OptionalActionDeclined` (and `handle_confirm_may(..., true)` returns `{:error, :illegal_may_choice}`) when the host left the battlefield, stopped being a creature, has protection from the source, or when the source left the battlefield or became a creature; still prompts `:confirm_may` when legal (including re-attaching to the already-equipped creature per CR 701.3b).
  - `{:may, :controller, {:move_zone, {:slot, :t1}, :hand, %{from: :graveyard}}}` auto-declines when `:t1` is empty (0 targets chosen for `"up to one"`), when the target left the graveyard, or when the object is already in its owner's hand; still prompts when movable.
  - `{:may, :controller, {:move_zone, {:linked_exiled, :self}, :hand, %{}}}` auto-declines with `OptionalActionDeclined` when linked exile is empty.
  - Empty target slot on `{:may, :controller, {:destroy | :tap | :deal_damage, {:slot, :t1}, ...}}` auto-declines; `:draw_cards` and `:search_library` on empty libraries still prompt.
  - `VM.effective_may_guard/1` returns `{:guarded, _}` for `:attach`, `:attach_self`, `:move_zone`, and empty-slot targeted ops.

---

### 34.4 Item 4: Activation Costs Returning Permanents (and Validator/Runtime Cost Parity) (`Preme.Stack`, `Preme.LegalActions`, `Preme.PaymentPlanner`, `Preme.PaymentPlanner.Prober`, `Preme.Projection`, `Preme.Projection.Details`, `Preme.Oracle.Expectations`, CR 113.7a, 117.3c, 118.3, 601.2g–h, 602.2, 602.2b, 701.20a–b, 734.1)

- **Root Cause:**
  - `Preme.IR.Validator.validate_cost_element/1` (called exclusively by `validate_cost_list/1` for `:activated` abilities) accepts 28 cost element shapes. Five interactive object-selection cost shapes that spells already pay in `Stack.continue_cast_non_mana_costs/5` are missing from `Preme.Stack`'s activated-ability cost checking, joint-feasibility checking, prompting, and payment paths (failing with `{:error, {:unsupported_cost_element, ...}}`):
    1. `{:return_to_hand, pred, count}` (blocking 14+ already-compiling cards including those with `"Return an artifact/land/Forest/Elf you control to its owner's hand"`),
    2. `{:exile_from_graveyard, pred, count}`,
    3. `{:exile_permanent, pred, count}`,
    4. `{:reveal_from_hand, pred, count}` (already produced by `Slots.parse_cost_element/1`),
    5. `{:add_counters_other, pred, kind, count}`.
  - In addition, `{:mana, :card_mana_cost}` is accepted by `validate_cost_element/1` and resolved by `Layers` when granted via Layer 6, but `Stack.extract_mana_cost/1` returns the raw atom `:card_mana_cost` if an activated ability carries it directly.
- **Root Fix (`Preme.Stack`, `Preme.PaymentPlanner.Prober`):**
  1. **Unified activation candidate helpers (`Preme.Stack`):**
     - Generalize `activation_sacrifice_candidates/6` into `activation_controlled_permanent_candidates/6` (filtering live `:battlefield` permanents controlled by `player_id` against `pred` with `base_ctx = %{controller_id: player_id, source_object_id: src_obj.object_id, source_entity_id: src_obj.entity_id}`):
       - Excludes `excluded_oids` for leaving costs (`:sacrifice`, `:return_to_hand`, `:exile_permanent`), and passes `MapSet.new()` for `:add_counters_other` (matching spell casting at `stack.ex:3046` so putting a counter on a permanent does not consume it as a zone-leave).
       - Because `base_ctx.source_object_id` is `src_obj.object_id`, predicates with `:other` automatically exclude the ability's source while unfiltered predicates (e.g., `"an artifact you control"`) legally include the source itself (CR 602.2b).
     - Add `activation_graveyard_candidates/6` (live cards in `{:graveyard, player_id}` matching `pred` with `base_ctx`, excluding `excluded_oids`).
     - Reuse `activation_discard_candidates/6` for `{:reveal_from_hand, pred, count}` (live cards in `{:hand, player_id}` matching `pred`, passing `MapSet.new()` because revealing does not move a card out of hand per CR 701.20b).
  2. **Self-exclusion & joint feasibility (`Preme.Stack`):**
     - Extend `initial_excluded_leave_oids/2` to also include `src_oid` when `{:exile_from_graveyard, :self}` is in `cost` (so a graveyard ability with both `{:exile_from_graveyard, :self}` and `{:exile_from_graveyard, pred, n}` cannot count itself twice). Keep `:tap` **out** of `excluded_leave` so `{T}, Return an artifact you control` can legally both tap and return the source permanent itself.
     - Add `check_non_mana_cost_element/2` clauses for `{:return_to_hand, pred, count}`, `{:exile_permanent, pred, count}`, `{:exile_from_graveyard, pred, count}`, `{:reveal_from_hand, pred, count}`, and `{:add_counters_other, pred, kind, count}` (requiring `length(candidates) >= count`), plus `{:mana, :card_mana_cost}` placed **above** the `{:mana, _}` catch-all (requiring `is_map(chars.mana_cost)`, else `{:error, :unpayable_cost}`).
     - Unify `check_joint_activation_sacrifices/6` + `check_joint_activation_returns/5` into **`check_joint_activation_battlefield_leaves/6`**, passing all `{:sacrifice, pred, count}`, `{:return_to_hand, pred, count}`, `{:exile_permanent, pred, count}`, and `{:return_unblocked_attacker, count}` demands into one `CostSolver.disjoint_assignable?/1` call so a single permanent can never pay two battlefield-leaving costs simultaneously.
     - Extend `check_joint_activation_discards/6` -> `check_joint_activation_hand_costs/6`: keep `{:discard, ...}` and `{:discard_random, ...}` disjoint via `CostSolver.disjoint_assignable?/1`, while checking `{:reveal_from_hand, pred, count}` independently against live hand cards (`MapSet.new()` excluded) per CR 701.20b / CR 601.2h (a single card in hand can be revealed and then discarded).
     - Add `check_joint_activation_graveyard_exiles/6` (via `CostSolver.disjoint_assignable?/1`) and `check_joint_activation_add_counters_other/6`.
     - Wire all four into `check_joint_activation_non_mana_costs/6`, `check_remaining_activation_interactive_costs/4`, and `check_pre_mana_battlefield_costs/4` (including `check_joint_activation_hand_costs/6` and `check_joint_activation_graveyard_exiles/6` so CR 601.2g mana abilities that discard/exile cards cannot make hand or graveyard activation costs unpayable, avoiding PIE finding #12).
     - In `add_cost_conflict/7` (`non_mana_cost_conflict_oids/5`): branch on `src_obj` (using `activation_controlled_permanent_candidates/6` when `src_obj` is `%GameObject{} | %LKI{}`, preserving `source_entity_id`) for `:return_to_hand`, `:exile_permanent`, and `:add_counters_other` into `acc.leave` (all three stay in `leave`, **not** `tap_or_leave`, so tapping a land for mana in CR 601.2g and then returning that tapped land in CR 601.2h remains legal!), and add `{:reveal_from_hand, pred, n}` and `{:exile_from_graveyard, pred, n}` to `acc.leave` (using activation candidates when `src_obj` is present, else `cost_object_candidates`).
  3. **Interactive prompting & payment (non-mana and mana abilities alike):**
     - Include `{:return_to_hand, pred, count}`, `{:exile_permanent, pred, count}`, `{:exile_from_graveyard, pred, count}`, `{:reveal_from_hand, pred, count}`, and `{:add_counters_other, pred, kind, count}` in both `start_activate_object_costs/4` and `start_mana_ability_object_costs/3`.
     - Add `continue_activate_object_costs/5` and `continue_mana_ability_object_costs/4` clauses emitting `%Prompt{kind: :pay_cost_objects, allow_mana_abilities?: false, options: %{source_kind: :activated_ability, cost_kind: prompt_cost_kind, filter: pred, count: count, min: count, max: count, candidates: candidates, ...}}`:
       - Map `{:return_to_hand, pred, count}` to `cost_kind: :return` (so `StepExecutor.pay_cost_objects_choice_key(:return)` maps directly to `"return"` in `choices`, and `illegal: { return: [...] }` is refused when not in `candidates`).
       - Keep `:exile_permanent`, `:exile_from_graveyard`, `:reveal_from_hand`, and `:add_counters_other` (with `counter_kind: kind` in continuation metadata) as their own `cost_kind` atoms (all already mapped to `"choose"` by `StepExecutor` and viewer-sanitized by `Projection.project_prompt_options/7` under D13).
     - In `handle_activate_pay_cost_objects/4` and `handle_mana_ability_pay_cost_objects/4`:
       - For `:add_counters_other`, build events with `build_add_counter_cost_events(player_id, oids, meta.counter_kind)` and keep `selected_cost_oids` unchanged in `update_selected_cost_oids/3`.
       - For `:reveal_from_hand`, keep `selected_cost_oids` unchanged in `update_selected_cost_oids/3` (CR 701.20b) and call `maybe_record_revealed_cost_objects/3` without marking `non_reversible?: true` (CR 734.1: revealing from hand is reversible).
       - For `:return`, `:exile_permanent`, `:exile_from_graveyard`, reuse existing `build_cost_object_events/5` (which moves `:return` to `{:hand, obj.owner_id}` with `reason: :cost`, and exiles to `:exile` with `reason: :cost`).
     - In `finish_non_mana_activation/4` and `execute_mana_ability/4`:
       - `split_tap_cost_events/1` + `order_cost_events/1` applies `:tap` events first, then in-place events (`AddCounter`, `CardsShown`), then zone-leaving events (`MoveZone` and `DiscardCard`), and finally `%Events.ActivateAbility{}` (recording activation limits such as `max_per_turn: 1`) — all during CR 601.2h before any player receives priority (CR 117.3c, CR 602.2b), while the ability remains on `:stack` even if its source was returned to hand (CR 113.7a). Record `revealed_cost_object_ids` on `stack_data` when non-empty; `Projection.revealed_by_stack_ability?/2`, `Projection.Details.enrich_stack_object/7` (`kind: :ability`), and `Expectations.revealed_by_stack_ability_in_projection?/3` keep those revealed hand cards `visible_to` opponents while the ability stays on the stack (CR 701.20a).
     - Add explicit `[]` clauses in `non_mana_cost_element_events/5` for all five interactive cost elements.
  4. **Direct `{:mana, :card_mana_cost}` resolution (`Preme.Stack`, `Preme.LegalActions`):**
     - Add `resolve_ability_mana_cost(cost, chars)` returning `{:ok, ManaCost.normalized() | nil} | {:error, :unpayable_cost}`, invoked **inside** the `with` blocks of both `activate_non_mana_ability/5` and `activate_mana_ability/4` before `has_mana_cost?` / `ManaCost.zero?/1`, and mirror the resolution in `Preme.LegalActions` (`legal_actions.ex` ability-cost extraction) so `{:mana, :card_mana_cost}` resolves to `chars.mana_cost` when present and `{:error, :unpayable_cost}` when `nil`, matching `Layers`'s Layer 6 Encore resolution.
  5. **`solve_activation_cost_prompt/6`, `PaymentPlanner.Prober` & `PaymentPlanner`:**
     - Extend `Stack.solve_activation_cost_prompt/6` cleanly by resource group (preferring non-self via `reorder_candidates_prefer_non_self/2`):
       - `:sacrifice | :return | :exile_permanent`: collect **all** remaining battlefield-leaving demands from `rest` (`:sacrifice`, `:return_to_hand`, `:exile_permanent`, `:return_unblocked_attacker`) and solve jointly via `CostSolver.find_disjoint_assignment/1`.
       - `:discard`: collect remaining `{:discard, _, _}` demands from `rest` plus any `{:discard_random, _, _}` from `pay_ctx.ability.cost` and solve jointly via `CostSolver.find_disjoint_assignment/1`.
       - `:reveal_from_hand`: pick `count` distinct candidates from `ordered` directly (non-disjoint from `:discard` / `:discard_random` per CR 701.20b).
       - `:exile_from_graveyard`: collect remaining `{:exile_from_graveyard, _, _}` demands from `rest` and solve via `CostSolver.find_disjoint_assignment/1`.
       - `:add_counters_other`: pick `count` distinct candidates from `ordered` directly (no disjointness against `rest`, matching `stack.ex:3046` / `2566`).
     - Extend `Prober.record_probe_picked/3` to record `:return`, `:exile_permanent`, and `:exile_from_graveyard` in `trace.picked_moves` alongside `:sacrifice`, `:discard`, and `:exile`.
     - Update `PaymentPlanner.live_object_costs_available?/2` to group battlefield-leaving kinds (`:sacrifice`, `:return`, `:exile_permanent`) into one disjointness group, keep `:discard` in `:hand_discard`, check zone-appropriate liveness for `:return` / `:exile_permanent` (controlled `:battlefield`), `:exile_from_graveyard` (`{:graveyard, pid}`), and `:reveal_from_hand` (`{:hand, pid}`), and check `:add_counters_other` and `:reveal_from_hand` independently per spec.
- **Unit Tests:**
  - **Validator/Runtime Enumeration Test:** Parses `lib/preme/ir/validator.ex` via `Code.string_to_quoted!/1` to extract every `def validate_cost_element(...)` head (excluding only the final catch-all error clause) and asserts 1-to-1 coverage against a table of all 28 accepted cost element shapes:
    1. `:tap`
    2. `{:sacrifice, :self}`
    3. `{:exile, :self}`
    4. `{:exile_from_graveyard, :self}`
    5. `{:return_to_hand, :self}`
    6. `{:tap_object, :grantor}`
    7. `{:tap_objects, pred, n}`
    8. `{:tap_creatures_total_power, n}`
    9. `{:remove_counters, :self, kind, n}`
    10. `{:add_counters, :self, kind, n}`
    11. `{:sacrifice, pred, n}`
    12. `{:discard, :self}`
    13. `:discard_hand`
    14. `{:discard, pred, n}`
    15. `{:discard_random, pred, n}`
    16. `{:return_to_hand, pred, n}`
    17. `{:exile_from_graveyard, pred, n}`
    18. `{:exile_permanent, pred, n}`
    19. `{:reveal_from_hand, pred, n}`
    20. `{:add_counters_other, pred, kind, n}`
    21. `{:loyalty, delta}`
    22. `{:pay_life, n}`
    23. `{:pay_energy, n}`
    24. `:reveal_self_from_hand`
    25. `{:return_unblocked_attacker, n}`
    26. `:unpayable`
    27. `{:mana, :card_mana_cost}`
    28. `{:mana, cost}`
    For each element: asserts `Validator.validate_cost_element(elem) == :ok`, builds a minimal valid `%GameState{}`, activates the ability via `Engine.handle_action/3`, answers any prompts, and verifies all 27 payable elements succeed onto `:stack` with the expected zone/counter/life/reveal result while `:unpayable` returns `{:error, :unpayable_cost}` (never `{:error, {:unsupported_cost_element, _}}`).
  - Targeted unit tests for `{:return_to_hand, pred, n}`: returning the source itself alongside `:tap` (tapping before moving to hand, ability stays on `:stack`), returning a tapped land after paying mana in CR 601.2g, rejecting non-matching subtypes / opponent-controlled permanents, joint disjointness with `:sacrifice` or a second `{:return_to_hand, ...}`, CR 734.1 `:cancel` rollback from `:pay_cost_objects`, and a mana ability with `{:return_to_hand, pred, n}`.

---

### 34.5 Item 5: Partitioning Flat `targets` Across an Unbounded Non-Final Target Phrase (`Preme.Stack`, `Preme.Triggers`, `Preme.Oracle.StepExecutor`, `SCENARIOS.md`)

- **Root Cause:** When a spell or ability has an unbounded target phrase (`count: {:range, 0, :infinity}`, e.g. `[divide four damage across targets]`) followed by a fixed-count target phrase (`"Tap two target permanents"`), `StepExecutor.partition_target_slot/4` refused with `"cannot partition flat targets list on cast: non-final slot t1 (1/2) has unbounded max count :infinity"` because `:choose_targets` prompts exposed only `slot_index` / `slot_count` and not the bounds of the remaining target slots.
- **Root Fix (`Preme.Stack`, `Preme.Triggers`, `Preme.Oracle.StepExecutor`):**
  1. Added `remaining_slot_bounds: [%{min: mn, max: mx}, ...]` to all three `:choose_targets` prompt builders (`Stack` spell casts, `Stack` activated abilities, `Triggers` triggered abilities).
  2. Unified flat target partitioning across `partition_target_slot/4`, `pop_mode_target_slot/4`, `slice_trigger_target_slot/5`, and `slice_illegal_trigger_target_slot/5` via `partition_targets_for_slot/5`:
     - First checks `match_divide_prefix/3` whenever `opts.divide != nil` and `divide` is provided in the scenario (so a divided unbounded slot splits unambiguously even when a trailing slot is non-fixed).
     - Otherwise, when the current slot is non-fixed (including `max == :infinity`) and every remaining slot in `remaining_slot_bounds` has a fixed count (`min == max` and `is_integer(max)`), assigns `max(length(rem_targets) - sum_rest_fixed, 0)` targets to the current slot (leaving the exact fixed suffix for the remaining slots).
     - Still refuses loudly when an unbounded slot is followed by a non-fixed or second unbounded slot without an unambiguous `divide` prefix.

---

### 34.6 Item 6: Any-Color / Multi-Choice Explicit `pay:` Alongside Convoke, Improvise, or Delve (`Preme.Oracle.StepExecutor`, CR 601.2g–h, 605.3a, 702.51a, 702.66a, 702.126a, `SCENARIOS.md`)

- **Root Cause (confirmed):**
  - The engine itself (`Preme.Stack.handle_pay_mana_with_helpers/4` and `Preme.CostSolver.validate_cost_helpers/6`) is sound. The bug lives in `Preme.Oracle.StepExecutor`:
    1. `handle_mana_payment_with_helpers/7` (line 2230) invokes `activate_explicit_pay(ctx, pid, pay_req.explicit_pay, pay_req.cost, pool, mode, finish)` passing the **unreduced** `pay_req.cost` (`%{generic: 4, B: 1}`) without `helpers` (`convoke`, `improvise`, `delve`), `any_type?`, or `usable_snow`.
    2. `plan_all_explicit_pay_choices/3` calls `compute_deficit(pool_map, concrete_cost)` against the full 5-mana cost and runs `solve_all_choices_for_fixed_sources/4` over only `[Wild Cantor]` (1 mana), returning `[]`.
    3. The empty-plan fallback `[default_pay_choices(items)]` blindly chooses Wild Cantor's first allowed color **`:W`** instead of **`:B`**.
    4. When `finish_mana_payment_with_helpers/7` runs `CostSolver.solve_pool_with_helpers/6` with `{W}` in the pool and 4 green Bear Cubs, no valid payment for `{4}{B}` exists, so it submits `pay: %{}`, and `Stack` / `CostSolver.validate_cost_helpers/6` rejects with `{:error, :invalid_cost_helper_payment}`. (Fixed-color *Blood Vassal* in `core/convoke` passed only because its sole outcome is `{nil, %{B: 1}}`.)
  - The same root cause affects `improvise` and `delve` with explicit `pay:`, multicolor `convoke` creatures sharing colored symbols with choice-mana `pay:` sources, `any_combination?: true` mana abilities alongside helpers, multi-ability permanents in `pay:` alongside helpers, and `casts` entries with helpers + `pay:`.
- **Root Fix (`Preme.Oracle.StepExecutor` — D16 boundary preserved, zero engine changes):**
  1. **Thread helper context into `activate_explicit_pay`:**
     - Add an optional `plan_opts \\ %{}` parameter to `activate_explicit_pay/8` (default `%{}` for the non-helper caller).
     - From `handle_mana_payment_with_helpers/7`, pass `%{helpers: helpers, convoke_colors: convoke_color_lists_from_view(view, helpers.convoke), any_type?: pay_req.any_type?}`.
  2. **Helper-aware explicit-`pay:` planner (`plan_all_explicit_pay_choices/4`):**
     - When `plan_opts` carries non-empty `helpers` (`convoke`, `improvise`, or `delve`):
       - Read both `pool_map = Map.get(initial_prompt.options, :usable_pool, initial_prompt.options.pool)` and `usable_snow = Map.get(initial_prompt.options, :usable_snow_pool, %{})`.
       - Compute `relevant_colors`: `MapSet.new()` when `any_type?` is `true`; otherwise all non-generic, non-snow mana types (`:W | :U | :B | :R | :G | :C`) with positive count in any hybrid expansion of `cost`.
       - For each item's candidate abilities, deduplicate outcomes **within each candidate ability** — keying by `{cand.ab_id, relevant_projection(produced, relevant_colors), total_mana(produced)}` — ordering relevant-producing outcomes first and keeping at most one generic-only representative *per candidate ability* (never collapsing distinct mana abilities on the same permanent, which may differ in spend restrictions, activation costs, or conditions per `SCENARIOS.md`).
       - Precompute `expanded_costs = expand_hybrid_costs(cost)`, per-color `convoke_color_caps` (count of convoke creatures carrying each color), and `helper_total = length(convoke) + length(improvise) + length(delve)`. Backtrack across `items`, accumulating `acc_pool` and `acc_snow_pool` (adding `produced` into `acc_snow_pool` whenever `:snow in item.obj.supertypes`), and prune only when **no** `concrete` in `expanded_costs` satisfies:
         1. total reachability: `acc_total + suffix_max_total + helper_total >= concrete_total` (treating dynamic/unknown `produced == %{}` outcomes as `:unbounded`),
         2. snow reachability: `acc_snow_total + suffix_max_snow >= Map.get(concrete, :S, 0)`, and
         3. per-color reachability (checked **only** when `not any_type?`): for every non-generic/non-snow mana type `c`, `Map.get(acc_pool, c, 0) + suffix_max[c] + Map.get(convoke_color_caps, c, 0) >= Map.get(concrete, c, 0)`.
       - Validate leaves directly through **`Preme.CostSolver.solve_pool_with_helpers/6`** (`cost, convoke_colors, length(helpers.improvise), length(helpers.delve), acc_pool, any_type?: any_type?, snow_pool: acc_snow_pool`) — reusing the engine's exact solver for convoke, improvise, delve, hybrids, `{S}`, and `any_type?` without duplicating flow logic. Deduplicate and cap at 64 plans.
       - **Fallback when exact static plans are `[]`:** Instead of trying only `[default_pay_choices(items)]`, return up to 64 unique plans from the relevant-deduplicated outcomes (including `default_pay_choices(items)`). `try_explicit_pay_plans/6` tests each candidate plan against the real engine (rolling back cleanly via CR 734.1 on rejection), so:
         - dynamic mana abilities or mana doublers that make a choice work at runtime still succeed, and
         - `illegal:` steps verify that every relevant choice is refused with zero state change (per `SCENARIOS.md`).
  3. **Verification on both `wild-cantor.yaml` cases:**
     - **Illegal (`convoke: [cantor, cub1, cub2, cub3], pay: [{ ability: cantor, line: 2 }]`):** planner selects `:B`, activates Wild Cantor (sacrificing it in CR 601.2g for `{B}`), and submits convoke including `cantor`; `Stack.validate_convoke_objects/4` rejects `{:error, :invalid_convoke_creature}` because `cantor` is already in the graveyard; `cancel_action_in_engine/3` rolls back via CR 734.1 leaving state untouched.
     - **Legal (`convoke: [cub1, cub2, cub3, cub4], pay: [{ ability: cantor, line: 2 }]`):** planner selects `:B`, activates Wild Cantor for `{B}`, `finish_mana_payment_with_helpers/7` solves `{pay: %{B: 1}, convoke: [cub1, cub2, cub3, cub4]}`, and `Stack` taps the 4 Bear Cubs and spends `{B}`.
- **Unit Tests:**
  - `StepExecutor` tests covering: any-color mana ability + convoke (legal cast and illegal self-sacrifice-plus-convoke with exact CR 734.1 rollback), any-color mana ability + improvise and delve, multicolor convoke creature + any-color `pay:` (convoke paying one color while `pay:` must choose the remaining color), hybrid cost + convoke + any-color `pay:`, `any_combination?: true` mana ability + convoke, and an illegal cast where no color choice can satisfy the cost alongside convoke (all choices rejected, state unchanged).
