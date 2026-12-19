## 39. Slice t05: Graveyard Order (`Preme.EventPipeline`, `Preme.Prompt`, `Preme.Projection`, `Preme.Oracle.*`, CR 404.1–404.3, `SCENARIOS.md` 2026-12-10)

Implements the 2026-12-10 `SCENARIOS.md` graveyard-order contract: every graveyard is maintained in
exact top-first order (CR 404.1–404.2), when multiple cards enter one graveyard
simultaneously, their owner chooses their relative top-first order (CR 404.3) in
APNAP order across owners (CR 101.4, D17), and the oracle adapter answers that question from
`graveyard_order` when given or auto-answers it when omitted while rejecting every invalid or
unused `graveyard_order`. Preserves D13 (no hidden-information leak, no spurious `CardsShown` on
milled cards), D16 (pure core, opaque `%GameState{}`, serializable MFA continuations), D17
(N-player APNAP + departure handling), D18 (zero card names or card-specific rules in `lib/`), zero
template or IR changes (`mix preme.templates` and `mix preme.coverage --pool vintage --diff`
unchanged), and zero edits to `oracle/`.

### 39.1 Graveyard Order Invariant (CR 404.1–404.2), Setup & Expectations Audit

- **Zone representation (`Preme.Zones`, §2.3):** `{:graveyard, pid}` is already stored head = top,
  tail = bottom (identical to `{:library, pid}`).
- **Setup (`Preme.Oracle.Setup`, `Preme.Engine.from_setup/1`):** `Setup.build_player/5` expands
  `graveyard` in YAML list order and `Engine.place_zone_entry/4` appends `zones ++ [oid]`, so
  setup already places a listed graveyard in exact top-first order (index 0 = top, last = bottom).
- **Expectations (`Preme.Oracle.Expectations`, `Preme.Oracle.Preflight`):** `Preflight` already
  allows `top` and `bottom` on `graveyard` (`@supported_zone_expect_keys`), and
  `Expectations.check_zone_key/5` already checks `top` as `Enum.take(objs, length(expected))`
  (head-first) and `bottom` as `Enum.take(objs, -length(expected))` (top-to-bottom suffix, last
  entry bottommost) against `player.graveyard` (`Zones.ids(state, {:graveyard, pid})`).
- **Single-card CR 404.1 entry enforcement (`Preme.EventPipeline` only):** Every card entering a
  graveyard goes on top (`position: :top`, `[new_oid | existing]`). Today nearly every graveyard
  `MoveZone` already passes `position: :top`, except the two CR 304.4 / 307.4 instant/sorcery
  from-stack redirects (`Replacements.lower_move_zone/6` and `EventPipeline.execute_move_zone/5`)
  and `Replacements.modify/4`'s `{:redirect, :graveyard}` (replacements.ex line 3452), which
  rewrite `to:` without resetting a `:battlefield` move's `position: :bottom`.

  *(Review finding 3, accepted.)* Enforcing the position only inside `insert_in_zone/3` would leave
  `done_ev.position` — and so the `MoveZone` event the drivers and `TurnHistory` see
  (`Preme.Projection.Events.MoveZone`) — reporting `:bottom` for a card that landed on top, and
  `TurnHistory.record_event/2` would record a pile order that never happened. So
  `EventPipeline.do_execute_move_zone/6` computes one

      effective_position = if Zones.zone_kind(to_zone) == :graveyard, do: :top, else: ev.position

  and uses it for **both** `insert_in_zone(to_ids, new_oid, effective_position)` and
  `done_ev = %{ev | position: effective_position, ...}`, so the pile, the emitted event and the
  turn history agree on every graveyard entry (CR 404.1).

  One enforcement point covers all three redirect paths: `Replacements.lower_move_zone/6`,
  `EventPipeline.execute_move_zone/5` and `Replacements.modify/4`'s `{:redirect, :graveyard}` all
  reach `do_execute_move_zone/6`, so **`Preme.Replacements` is not touched** — resetting
  `position: :top` there too would only duplicate the invariant and add a second place to keep in
  step.

### 39.2 Engine: CR 404.3 Simultaneous Graveyard Ordering (`Preme.EventPipeline`, `Preme.Prompt`, `Preme.Stack`, `Preme.PaymentPlanner.Prober`)

#### Prompt kind (`Preme.Prompt`)

Add `:order_graveyard_cards` to `@type kind` in `Preme.Prompt`.

#### Where CR 404.3 fires — `EventPipeline.finish_batch_and_continue/5`

Every game action that can move cards to a graveyard (mill, board wipes / `DestroyPermanent`,
combat deaths / `SBA`, cleanup and effect `DiscardCard`, multi-sacrifice, `SurveilCompleted`,
multi-counter `CounterStackObject`, look-and-pick / piles / reveal-until, and spell/ability cost
payments) converges on the pausable `EventPipeline` entry points (`apply_all_and_continue/5` and
`apply_all_with_batch_events/4`), and therefore on `EventPipeline.finish_batch_and_continue/5`.
(The synchronous `EventPipeline.apply_all/2` is used in `lib/` only for non-graveyard batches such
as `TapPermanent`, `AddMana`, `CardsShown`, `ClearDamage`, `StepChanged`, and `ShuffleLibrary`,
and in internal unit tests without continuations; it keeps its synchronous `{state, emitted}`
contract.)

We run CR 404.3 **at the entry of `finish_batch_and_continue/5`** — i.e., **after** Stage 1
(`Replacements.plan_batch`), Stage 2 (`execute_primary_stage` + any deferred damage-counter
sub-batch), and Stage 3 (`finalize_after_primary`), and **before** `extract_exile_link_returns`
and invoking the caller's continuation `k`. Placing it *post-Stage 2* rather than *pre-Stage 2*
solves three rules and invariant constraints at once:

1. **D13 hidden information:** Milled cards move from hidden `{:library, owner_id}` into public
   `{:graveyard, owner_id}` (CR 400.2 / CR 404.2) before `:order_graveyard_cards` is presented, so
   no hidden-zone library card is projected into prompt options and no spurious `CardsShown` event
   is emitted (`shown_to: []` on milled cards stays intact, and `Oracle.Checks` hidden-info
   assertions pass without special cases).
2. **Exact post-replacement card set (CR 614.6 / CR 404.3):** Replacement effects (e.g., Dryad
   Militant, Rest in Peace, Darksteel Colossus, Unearth, regeneration shields) have already run in
   Stage 1. If two cards would be milled or destroyed and one is replaced to exile or library, only
   one card actually enters the graveyard and no `:order_graveyard_cards` prompt is emitted.
3. **Game-end short-circuit (CR 104):** If `state.status == :finished` (e.g., an SBA batch caused
   a player loss that ended the game at the same time creatures died), `finish_batch_and_continue/5`
   returns `{:ok, state, prior_events ++ new_events}` immediately without prompting.

Concretely, `finish_batch_and_continue/5` keeps its two existing heads (the `:finished` short
circuit, and the batch tail: `extract_exile_link_returns/2` then invoking `k`) and grows a third
clause between them that scans the batch for a CR 404.3 group. The tail moves verbatim into a
private `batch_tail/5` (`state, new_events, k, caller_events, with_batch?`) that both the
0/1-card fast path and the last `:order_graveyard_cards` answer call, so the batch tail's
behaviour — including the CR 610.3 exile-link returns and their own ETB choices — is unchanged
when no graveyard order is at stake.

#### Card collection & APNAP grouping

When `state.status != :finished`, compute `order_plans = graveyard_order_plans(state, new_events)`:

1. Scan `new_events` in order for every `%Events.MoveZone{from: from_zone, to: {:graveyard,
   owner_id}, new_object_id: new_oid}` (note: `DiscardCard`, `DestroyPermanent`,
   `CounterStackObject`, and `SurveilCompleted` all emit `%Events.MoveZone{}` for every card they
   move into a graveyard) where `from_zone != {:graveyard, owner_id}` (excludes same-zone no-ops)
   and `is_integer(new_oid)`, collecting the `new_oid`s into a `MapSet` per `owner_id`.
2. Read each owner's set back out of the pile itself:
   `cards = state |> Zones.ids({:graveyard, owner_id}) |> Enum.filter(&in_set?)` and keep only the
   entries whose `Map.get(state.objects, oid)` is `%GameObject{kind: :card, zone: {:graveyard,
   ^owner_id}, owner_id: ^owner_id}`.
   Filtering `kind == :card` enforces CR 404.3 ("two or more **cards**") and CR 111.6 ("A token
   isn't a card"): 1 card + 1 token dying together yields 1 card (no prompt); 2 tokens yield 0
   cards (no prompt); 2 cards + 1 token yield only the 2 cards. Reading through the zone also
   drops any card a replacement effect moved elsewhere in Stage 1 or 2 (CR 614.6) and any card a
   later event in the same batch moved on out again.
3. **Presented order (CR 404.1–404.3).** The zone read in step 2 returns the cards in *pile* order,
   top first, which for a `:top` batch is the reverse of the event order (each `MoveZone` prepends,
   so mill `[c1, c2]` leaves the pile `[c2, c1, ...old]`). That is the order the prompt shows, and
   the order the adapter answers with when the scenario gives no `graveyard_order`
   (`StepExecutor.answer_order_graveyard_cards/6`, §39.4): the adapter's own answer is therefore a
   no-op reorder, and every scenario and unit test that mills, wipes or kills two or more cards at
   once keeps the pile order it has today. Presenting the event order instead would silently
   reverse every existing graveyard pile in the oracle and in `test/`.
4. Iterate `GameState.apnap_order(state, include_lost?: false)` (CR 101.4, D17), keeping each
   `owner_id` whose list has `length(cards) >= 2` as `%{player_id: owner_id, cards: cards}`.
   - If `order_plans == []`: fast-path straight into the unchanged batch tail
     (`extract_exile_link_returns` + invoking `k`), so 0- and 1-card graveyard moves pay nothing.
   - If `order_plans != []`: enter `gather_graveyard_order_choices/4` with
     `prior_events ++ new_events` as the events to emit on the **first** `{:awaiting_input, ...}`
     pause and `%{k:, with_batch?:, batch_events: new_events}` as the continuation carried through
     the pauses (below).

#### Prompt shape, event isolation & `handle_graveyard_order/4`

For each `%{player_id: pid, cards: cards}` in `order_plans` (re-checking `live_player?(state, pid)`
and filtering `cards` to still-live cards in `{:graveyard, pid}` with `length >= 2`, skipping to
`rest_plans` otherwise):

```elixir
%Prompt{
  id: prompt_id,
  player_id: pid,
  kind: :order_graveyard_cards,
  message: "#{player.name}: Order #{length(cards)} cards put into your graveyard (top first).",
  options: %{cards: cards, owner_id: pid},
  continuation: {
    __MODULE__,
    :handle_graveyard_order,
    Map.merge(cont, %{cards: cards, pending_plans: rest_plans})
  },
  allow_mana_abilities?: false,
  visibility: :public
}
```

- **Owner answers (CR 404.3):** `player_id` is `owner_id`, never the effect's controller (e.g.,
  Alice activates Millstone targeting Bob -> Bob is prompted).
- **Event emission and the continuation's `caller_events` (one call, one transition).** D16 and
  PIE's FLOW.md ("events flow out of the same call as the state ... the runtime re-broadcasts them")
  make each call's returned list *that* transition's events, and
  `Preme.Oracle.Checks.check_transition/4` authorizes every oid an event names against that
  transition's before-state. `finish_batch_and_continue/5` runs after Stages 2 and 3 have already
  mutated `state`, so the batch's moves belong to the pause that raises the question:
  - the **first** `:order_graveyard_cards` pause returns `prior_events ++ new_events` — the whole
    list, byte for byte what the unpaused batch tail would have returned;
  - every later transition returns only what it produced itself: `[]` on an answer, the concession's
    events on a departure, and `cont` carries nothing event-related but `k`, `with_batch?` and
    `batch_events`;
  - the settling transition goes through the unchanged batch tail (`batch_tail/5`) with
    `caller_events = emit_events`.

  So each event is delivered exactly once, on the transition where the mutation it describes
  happened, and `Projection.filter_events/4` on that transition still finds the pre-move
  `object_id` in its before-state. Three measurements fixed this, in three directions:
  - emitting `prior_events ++ new_events` at the pause **and** again at the settle broadcast the
    whole batch twice (a `{:discard_hand, :each_player}` batch returned the same six
    `MoveZone`/`DiscardCard` events twice) and crashed `check_transition/4` when a batch also
    counters two spells of one owner (`stack_object_id check (4) for alice on
    :counter_stack_object: raw stack object_id 3 is not in prev_allowed_oids`);
  - emitting `[]` at the pause and the whole list at the settle delivered each event once but
    described moves whose objects had already left, so `previous_object_id` projected to `nil` and
    the pre-batch events were replayed past the point where their stack objects had left, failing
    `cards/drakuseth-maw-of-flames`, `cards/flowstone-embrace`, `cards/massacre-wurm` and
    `templates/subjects-and-headers-2`;
  - splitting as above passes all of them.

  The price is that `k` sees `emit_events` rather than `prior_events ++ new_events` when a pause
  intervened — the contract `handle_replacement_choice/4` already keeps after a CR 616.1 pause
  (`resume_planned_events/4` passes `[]`). `Stack.after_mana_ability_costs/4` (replacing the
  former 3-arity callback) is the one caller that reads its events for analysis
  (`non_reversible_events?/1`, `extract_mana_spend_record/2`), and a cost that discards or
  sacrifices two or more cards (a mill cost cannot be a mana ability under CR 605.1a) reaches it
  through `apply_all_and_continue/5` with `with_batch?: true` (which keeps
  `on_illegal_filtered_discard:`) so it reads `batch_events` while forwarding `caller_events`.
- **`PaymentPlanner.Prober.drive_probe`:** Add a clause for `%Prompt{kind: :order_graveyard_cards,
  options: %{cards: cards}}` that marks `extra_choice?: true` and resumes `pr.continuation` with
  `cards`, matching the sibling `:choose_replacement` clause.
- **Validation & reorder (`EventPipeline.handle_graveyard_order/4`):**
  - Accepts `ordered_ids` iff `is_list(ordered_ids) and not List.improper?(ordered_ids)` and
    `ordered_ids` is an exact permutation of `prompt.options.cards` (`length(ordered_ids) ==
    length(expected_cards)`, `length(Enum.uniq(ordered_ids)) == length(expected_cards)`,
    `MapSet.new(ordered_ids) == MapSet.new(expected_cards)`).
  - Any other answer (naming a card not put into that graveyard in this batch, omitting a card,
    duplicating a card, non-list / improper list) returns `{:error, :invalid_graveyard_order}`
    with `pending_prompt` untouched.
  - On valid answer: clears `pending_prompt: nil`, computes
    `remaining = Enum.reject(Zones.ids(cleared, {:graveyard, pid}), &MapSet.member?(MapSet.new(ordered_ids), &1))`,
    stores `ordered_ids ++ remaining` at `zones[{:graveyard, pid}]` (putting `ordered_ids` on top
    in exact top-first order above all pre-existing graveyard cards per CR 404.1–404.3 while
    preserving pre-existing graveyard order per CR 404.2 and leaving any same-batch tokens to
    cease to exist on the next SBA pass per CR 704.5d), and recurses into
    `gather_graveyard_order_choices(next_state, rest_plans, cont, [])`.
- **N-player departure (CR 800.4a / D17, D16 prompt invariant).**
  - `EventPipeline.handle_player_departed/5`, a clause for `:handle_graveyard_order`: the departed
    owner's cards have already left the game with them, so advance to
    `gather_graveyard_order_choices(state, rest_plans, cont, events)` — the concession's own events
    belong to this transition and are handed out here, never stored for a second delivery. `Engine` clears
    `pending_prompt` before calling this, both for a conceded player's own prompt
    (`Engine.finish_concede/3`) and for a surviving player whose turn it becomes to resume
    (`Engine.restore_or_resume_surviving_prompt/4`).
  - Export `EventPipeline.handle_other_player_departed/5`, called by
    `Engine.maybe_refresh_surviving_prompt/4` with `{departed_pid, ctx}`. *(Review finding 2,
    accepted.)* `Engine` restores `state.pending_prompt` to the surviving prompt *before* invoking
    the handler, so a handler that advances past that prompt must clear it itself, exactly as
    `LibraryActions.handle_other_player_departed/5` does (`%{state | pending_prompt: nil}`) —
    otherwise `pruned_plans` reaching the batch tail directly would leave a stale
    `:order_graveyard_cards` in `state.pending_prompt`, and `Engine.dispatch_action/3` would then
    answer `{:error, :prompt_pending}` to every later action (CR 800.4a). So:
    - re-verify the prompted owner's `cards` against `Zones.ids(state, {:graveyard, pid})` and
      rebuild the plan's list from the pile;
    - when fewer than 2 of them are left, clear `pending_prompt: nil` **and** `priority_player_id: nil`
      and advance to `gather_graveyard_order_choices/4` with the pruned `pending_plans`;
    - when 2 or more are left, keep the prompt but write the rebuilt `cards` back into
      `prompt.options.cards`, into the continuation's `cards`/`pending_plans`, and into
      `state.pending_prompt`, so the prompt a driver holds and the prompt the continuation validates
      against are the same list;
    - a catch-all clause returning today's default
      (`{:awaiting_input, prompt.player_id, prompt, %{state | priority_player_id: nil,
      pending_prompt: prompt}, events}`), needed because exporting the function makes
      `function_exported?(mod, :handle_other_player_departed, 5)` true for `:choose_replacement`
      and `:choose_creature_type` prompts too, which would otherwise raise `FunctionClauseError`.

### 39.3 Projection & Hidden-Information Checks (`Preme.Projection`, `Preme.Oracle.Checks`)

- **`Preme.Projection`:** Add `:order_graveyard_cards` to `project_prompt_options/7`'s `cards`
  list (alongside `:order_library_cards`), so `Projection.for_player(state, pid)` projects
  `options.cards` into plain card maps without `entity_id`, while other players and spectators see
  the standard `%{waiting_for: pid, kind: :order_graveyard_cards, source: nil}` view.
  `Projection.Details.project_prompt_source/5` falls through to `nil` (CR 404.3 is a game rule,
  matching `:order_triggers` and `:cleanup_discard`).
- **`Preme.Oracle.Checks`:** Add `:order_graveyard_cards` to `collect_prompt_visible_oids/4`'s
  `cards` list (alongside `:order_library_cards`). Because every card in `options.cards` is
  already in public `{:graveyard, pid}`, `zone_visible_to?/2` holds for all viewers with zero
  hidden-information exceptions.

### 39.4 Oracle Adapter (`Preme.Oracle.Preflight`, `Preme.Oracle.ChoicePool`, `Preme.Oracle.StepExecutor`)

- **`Preme.Oracle.Preflight`:**
  - Add `"graveyard_order"` to `@supported_choice_keys`.
  - Add `check_single_choice_value("graveyard_order", list)` accepting any flat list of strings
    (`is_list(list) and Enum.all?(list, &is_binary/1)`), matching `oracle/scripts/check_scenarios.exs`
    (`refs_list(c["graveyard_order"], labels)`). Lists of length 0 or 1 pass `Preflight` so
    `illegal: { graveyard_order: [c1] }` and omitted-card strictness tests reach the engine and
    fail/refuse properly rather than blocking. Any non-list or non-string element (including maps
    such as `%{"each" => ...}` or `%{"top" => ...}`) returns
    `{:blocked, "unsupported graveyard_order choice value: #{inspect(other)}"}` (for both legal
    and `illegal` choices).
- **`Preme.Oracle.ChoicePool`:** No new fields or helpers needed — `graveyard_order` is a single
  flat label list per player per step, so `ChoicePool.pop_legal(pool, pid, "graveyard_order")`,
  `ChoicePool.pop_illegal(pool, pid, "graveyard_order")`, and `ChoicePool.check_all_used/1`
  already track legal and illegal usage per `{pid, "graveyard_order"}` and report any unused entry
  as `"unused choices: #{pid}.graveyard_order"` / `"unused illegal choices: #{pid}.graveyard_order"`.
- **`Preme.Oracle.StepExecutor`:**
  - Dispatch `%Prompt{kind: :order_graveyard_cards}` in `resolve_prompts/6` to
    `answer_order_graveyard_cards/6`:
    1. Project fresh `view = Projection.omniscient(ctx.state)` (mapping each card's `entity_id` to
       its fresh post-move graveyard `object_id`) and read `cards = Map.get(prompt.options, :cards,
       [])`.
    2. **Test `illegal: { graveyard_order: bad_labels }` first** via `ChoicePool.pop_illegal(pool,
       pid, "graveyard_order")`:
       - Guard `is_list(bad_labels)` (non-list bypassing `Preflight` fails loudly with
         `{:fail, "invalid graveyard_order choice: ..."}`, never read as an engine refusal).
       - Resolve via `translate_label_list(view, ctx.labels, bad_labels)` (unknown label fails
         loudly) and submit `{:respond, bad_oids}` to `Engine.handle_action/3`; require
         `{:error, _}`, failing with `"illegal graveyard_order choice was accepted for #{pid}"`
         otherwise.
    3. **Pop legal `graveyard_order`** via `ChoicePool.pop_legal(pool, pid, "graveyard_order")`:
       - `{:ok, labels_list, next_pool}`: guard `is_list(labels_list)`, resolve via
         `translate_label_list(view, ctx.labels, labels_list)`, and forward `oids` directly to
         `submit_prompt_answer/6` (engine as single source of truth — rejecting any wrong card,
         omitted card, or duplicate with `:invalid_graveyard_order`).
       - `:none`: per `SCENARIOS.md` ("The adapter answers these kinds of questions itself: ... the
         order of cards put into a graveyard at the same time (CR 404.3), unless the scenario gives
         `graveyard_order`"), auto-answer with `cards` via `submit_prompt_answer/6`. Thus all
         existing scenarios that move 2+ cards to a graveyard at once (mill, board wipes, combat
         deaths, cleanup/effect discards, multi-sacrifices, surveil) keep passing without an
         answer.
- **Strictness summary (every case fails loudly):**
  1. Naming a card not put into that graveyard at that time (an existing graveyard card, a card in
     library/hand/battlefield, an opponent's card put into their graveyard in the same batch, or a
     card whose move was replaced to exile/library) -> engine returns
     `{:error, :invalid_graveyard_order}` -> scenario fails.
  2. Leaving a card out (e.g., `[c1]` or `[]` when `[c1, c2]` entered) -> engine returns
     `{:error, :invalid_graveyard_order}` -> scenario fails.
  3. Duplicating a card (e.g., `[c1, c1]`) -> engine returns `{:error, :invalid_graveyard_order}`
     -> scenario fails.
  4. Naming an unknown label -> adapter fails (`"label ... not found in live state"`).
  5. Providing `graveyard_order` when no CR 404.3 question is asked (0 cards moved, only 1 card
     moved, 1 card + 1 token died, 2 cards milled with 1 replaced elsewhere, or the wrong player
     gave `graveyard_order` — e.g., Alice answering for Bob's milled cards) -> `ChoicePool` fails
     with `"unused choices: #{pid}.graveyard_order"` (or `"unused illegal choices: ..."`).
  6. Malformed non-list `graveyard_order` bypassing `Preflight` (legal or `illegal`) ->
     `{:fail, "invalid graveyard_order choice: ..."}`.

**The two prompt loops that sit outside `resolve_prompts/6`.** A mana ability's cost is paid before
its mana-choice effect runs (CR 605.3b), so a cost that discards or sacrifices two or more cards
raises the question while an activation is still open, and two loops in `StepExecutor` never reach
`resolve_prompts/6`: `handle_action_result/6` (reached by `activate: { card, line, mana }`) and
`continue_explicit_mana_source/6` (reached by `pay: [{ ability, line }]`). Both get a clause: the
former keeps the action's own answers live and recurses into `handle_action_result/6` (falling into
`finish_action_to_prompt/6` once done), and the latter answers and recurses into
`continue_explicit_mana_source/6`. Neither may leave the scenario's `graveyard_order` answer
unused, so both consult `ChoicePool` (illegal first, then legal) and fall back to the order the
engine presented.

### 39.5 Test & Verification Plan

Add a dedicated test suite `test/preme/slice_t05_graveyard_order_test.exs` (independent of
gitignored `data/pass/` paths per D7; using committed Scryfall cards / inlined scenarios only):

1. **Setup order & graveyard `top` / `bottom` expectations (CR 404.1–404.2):**
   - Setup with a multi-card graveyard puts the listed cards in exact top-first order (`Zones.ids`,
     `top`, and `bottom` expectations pass; mismatched `top` and mismatched `bottom` each fail).
   - Single card subsequently put into that graveyard (spell resolving / single mill / destroy)
     goes on top above the setup graveyard while preserving the relative order of existing cards.
2. **Two cards milled at once in both orders (CR 404.3):**
   - Direct engine test and full `Runner.run_scenario` adapter test: milling `[c1, c2]` above
     `existing`, ordering `[c2, c1]` yields `top: [c2, c1], bottom: [existing]`; ordering `[c1, c2]`
     yields `top: [c1, c2], bottom: [existing]`; owner (not controller of the mill effect) is
     prompted; `shown_to: []` on milled cards (D13); `Projection.for_player` projects `cards`
     without `entity_id` for the owner and redacts for opponents/spectators.
   - Simultaneous both-players mill (Whetstone-shaped): APNAP prompt order (`active` first, then
     nonactive), each player independently ordering their own two cards in both orders.
   - With no `graveyard_order` the adapter's own answer leaves the pile as the batch executed it
     (each `MoveZone` prepends, so the first milled card ends up under the second), which is the
     order every scenario and unit test that mills 2+ cards at once has had all along.
3. **Board wipe & combat deaths with no `graveyard_order` answer:**
   - Board wipe destroying 2+ creatures per player passes with no `graveyard_order` in `choices`
     (and also works when `graveyard_order` IS provided for one or both players).
   - Simultaneous combat deaths (2+ creatures dying in one SBA pass) pass with no `graveyard_order`
     in `choices`.
4. **Tokens & replacements interaction (CR 111.6, CR 404.3, CR 614.6):**
   - 1 card + 1 token dying simultaneously does NOT emit `:order_graveyard_cards` (and giving
     `graveyard_order` fails as unused); 2 cards + 1 token dying prompts only the 2 cards and
     preserves chosen card order once the token ceases to exist in SBAs.
   - 2 cards milled where a replacement effect exiles 1 (e.g., Dryad Militant) does NOT emit
     `:order_graveyard_cards` (giving `graveyard_order` fails as unused).
5. **Every strictness case (Preflight, Engine, StepExecutor / Runner):**
   - `Preflight`: accepts valid label lists (legal and `illegal`); blocks non-lists, non-string
     entries, and maps (`%{"each" => ...}`, `%{"top" => ...}`).
   - Engine `handle_graveyard_order/4`: rejects card not put there at that time (existing graveyard
     card, library card, opponent's card), omitted card, duplicate card, improper list, and
     non-list with `{:error, :invalid_graveyard_order}` leaving `pending_prompt` unchanged.
   - Adapter strictness through `Runner.run_scenario` / `StepExecutor`:
     - naming an existing graveyard card or library/opponent card fails (`:invalid_graveyard_order`);
     - leaving a card out or duplicating a card fails (`:invalid_graveyard_order`);
     - `graveyard_order` on a 1-card mill, 0-card mill, 1-card + 1-token death, or 2-card mill
       with 1 replaced fails (`unused choices`);
     - wrong player giving `graveyard_order` fails (`unused choices`);
     - `illegal: { graveyard_order: [...] }`: passes when refused and paired with valid (or
       auto-answered) legal order, fails when accepted by engine, fails as unused when no prompt
       occurs;
     - malformed non-list `graveyard_order` bypassing `Preflight` fails cleanly (both legal and
       `illegal`).
6. **Event delivery (D16) and the two out-of-band loops:**
   - A batch that mills or discards 2+ cards hands the whole list out on the pause that raises the
     question and nothing on the settling transition
     (`length(evs) == length(Enum.uniq(evs))` across the pause and the settle), because emitting the
     batch twice broadcasts every event twice, and withholding it from the pause projects
     `previous_object_id` to `nil` and replays the pre-batch events past their objects.
   - An activated mana ability with a 2+-card graveyard cost completes through
     `activate: { card, line, mana }` and through `pay: [{ ability, line }]` without an
     "unused answer(s)" or "unexpected prompt while activating mana source" failure.
7. **N-player departure (CR 800.4a, D17) & binary serialization (`:safe`):**
   - 3-player simultaneous mill: prompted player concedes (`handle_player_departed`) -> remaining
     players still order their graveyards and resolution completes; queued player concedes
     (`handle_other_player_departed`) -> pruned from `pending_plans` while prompted player's prompt
     remains valid and completes cleanly.
   - `:erlang.term_to_binary/1` -> `:erlang.binary_to_term(bin, [:safe])` round-trip while paused
     at `:order_graveyard_cards` asserts equality and resumes cleanly via `Engine.handle_action/3`.
   - Note for build phase: if any existing direct-engine test helper (e.g., `default_prompt_answer`
     in `batch_f_drivers_test.exs`) hits a 2+-card simultaneous graveyard move through
     `Engine.handle_action`, add a clause answering `:order_graveyard_cards` with `opts.cards`.

Acceptance & quality commands to run during the build phase:
- `HEX_OFFLINE=1 mix preme.oracle data/pass/t05/held/*.yaml` (all scenarios in `millstone.yaml`, `whetstone.yaml`, and `surreal-memoir.yaml` passing)
- `HEX_OFFLINE=1 mix preme.oracle` (0 failed, 161 pending)
- `HEX_OFFLINE=1 mix preme.templates` and `HEX_OFFLINE=1 mix preme.coverage --pool vintage --diff` (unchanged)
- `HEX_OFFLINE=1 mix format --check-formatted`, `HEX_OFFLINE=1 mix compile --warnings-as-errors` (dev and `MIX_ENV=test`), `HEX_OFFLINE=1 mix test`, `HEX_OFFLINE=1 mix credo --strict`, `HEX_OFFLINE=1 mix dialyzer`
