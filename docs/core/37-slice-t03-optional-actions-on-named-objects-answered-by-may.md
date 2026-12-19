## 37. Slice t03: Optional Actions on Named Objects Answered by `may` (`Preme.Predicate`, `Preme.Effects.VM`, CR 118.12, 603.5, 608.2c–d, 701.21a, `SCENARIOS.md` 2026-12-10)

Implements the 2026-12-10 `SCENARIOS.md` rule for optional actions on an object the text itself
names:

> An optional action on an object the text itself names picks nothing, and `may` answers it: Mortal
> Obstinacy's "you may sacrifice this Aura. If you do, ..." is `may: true` or `may: false`.

Preserves D16 (pure core, opaque `%GameState{}`, engine never names a driver), D17 (N-player
`turn_order` / APNAP and player-departure handling), D18 (zero card names or card-specific rules in
`lib/`), zero adapter hacks, zero template or IR changes (`mix preme.templates`, `mix preme.coverage
--pool vintage --diff`, and `baselines/compiler_manifest.json` unchanged), and zero edits to
`oracle/`.

### 37.1 Root Cause & Full Optional-Action Audit

Today, `Preme.Templates.Matcher.parse_may_sacrifice_header/2` compiles `"you may sacrifice {SELF} /
it. If you do, <body>"` into:

```elixir
{:may_pay_cost, :controller, [{:sacrifice, :self, 1}], %{if_paid: body_op, if_not_paid: nil}}
```

In `Preme.Effects.VM`, `start_optional_sacrifice_cost/7` does not distinguish between a predicate
that **filters a pool of permanents to pick from** (e.g., `"another creature"`, `"a land"`) and a
predicate that **names a single object** (`:self`, `:attached`, etc.):

1. When the named permanent is on `:battlefield` and controlled by `payer_id`, it unconditionally
   emits `%Prompt{kind: :sacrifice_objects, options: %{candidates: [oid], count: 1, optional?:
   true}}` — asking the driver for an object pick where the Comprehensive Rules give none. The
   oracle adapter routes `:sacrifice_objects` strictly to `sacrifice`, so scenarios answering `may`
   (all four held files in `data/pass/t03/held/`: *Blind Zealot*, *Flamespeaker's Will*, *Mortal
   Obstinacy*, *Throwing Knife*) fail with `"unanswered question: sacrifice for alice"`.
2. When the named permanent is no longer on `:battlefield` or no longer controlled by `payer_id`,
   `start_optional_sacrifice_cost/7` skips silently without emitting `%Events.OptionalActionDeclined{}`
   (unlike `prompt_next_may/7` from Batch Y item 3, §34.3), so explicit `may: false` or
   `illegal: { may: true }` on an impossible named-object sacrifice cannot settle against it.

Audited every optional-action path across the engine (`Preme.Effects.VM`, `Preme.Effects.LibraryActions`,
`Preme.Replacements`, `Preme.Stack`) and all 12,815 compiled Vintage cards:

| Mechanism / Action Kind | Named-object behavior today | Status / Action in t03 |
| --- | --- | --- |
| `{:may, subj, {:sacrifice \| :sacrifice_by \| :move_zone \| :attach \| :destroy \| :tap \| :untap \| :modify_counters \| ...}}` (e.g., `:self`, `:enchanted_object`, `:equipped_creature`, `:triggering_object`, `{:slot, id}`) | Already routes through `prompt_next_may/7` -> `%Prompt{kind: :confirm_may}` (`may`) and guards impossible actions via `may_option_legal?/6` + `OptionalActionDeclined` (§34.3). | Already compliant. |
| `{:may_pay_cost, payer, [{:sacrifice, pred, count}], branch_spec}` (both `"If you do"` and `"When you do"` reflexive branches) | Always emits `:sacrifice_objects` (`optional?: true`) and skips without `OptionalActionDeclined` when impossible. | **Fix in VM:** route named-object `pred` to `:confirm_may` + `OptionalActionDeclined`. |
| `{:may_pay_cost, payer, [{:discard, pred, count}], branch_spec}` | Always emits `:discard` (`optional?: true`) and skips without `OptionalActionDeclined` when impossible. | **Fix in VM:** route named-object `pred` to `:confirm_may` + `OptionalActionDeclined`. |
| `{:may, subj, {:choose_and_move, subj, from_zone, pred, dest, opts}}` and bare `{:choose_and_move, ..., min: 0}` | Collapses unconditionally to `min: 0` `:choose_objects` (answered by `return` / `choose`), and mandatory `:choose_and_move` emits `:choose_objects` even on a named-object predicate. | **Fix in VM:** route named-object `pred` through `:confirm_may` + `OptionalActionDeclined` and skip redundant `:choose_objects` pick prompt. |
| `{:choose_and_sacrifice, subj, pred, count}` (including inside `{:may, ...}`) | Emits `:sacrifice_objects` even when `pred` names a single object. | **Fix in VM:** skip redundant `:sacrifice_objects` pick prompt when `pred` names a single object (`req == 1, candidates == [oid]`), so `{:may, _, {:choose_and_sacrifice, _, :self \| :attached, 1}}` asks only `:confirm_may`. |
| `{:may_pay_cost, ...}` with `{:mana, _}`, `{:pay_life, _}`, `{:pay_energy, _}`, `{:discard_random, _, _}`, `{:add_counters, :self, _, _}` (ward, echo, cumulative upkeep, random discard) | Emits `:pay_optional_cost`, answered by `pay_cost` per `SCENARIOS.md` (`pay_cost` paragraph) and `core/cumulative-upkeep.yaml` / `core/random-card-selection.yaml`. | Unchanged (`pay_cost`, not `may`). |
| `Preme.Replacements` (unleash `:confirm_may`, shock-land `:pay_optional_cost`, reveal/return/enter-as-copy `:choose_objects`) and `LibraryActions` (search, scry, surveil, look-top-and-pick) | Unleash already uses `:confirm_may`; all others either pick objects by filter/zone or use their dedicated key (`pay_cost`, `search`, `scry`, `surveil`). | Unchanged. |

### 37.2 Design Decision: Engine Emits `:confirm_may` (Root Fix), Not an Adapter Mapping

**Decision:** The engine (`Preme.Effects.VM`) emits `%Prompt{kind: :confirm_may}` for any optional
action on a named object, and the oracle adapter (`Preme.Oracle.StepExecutor`) is left strictly
unchanged.

**Why this is preferred over mapping `may` onto `:sacrifice_objects` in the adapter:**

1. **Models the choice the rules actually give (CR 118.12, CR 603.5, CR 608.2d).** For `"you may
   sacrifice this Aura"`, CR gives the player a yes/no choice, not an object-selection choice.
   Emitting `:sacrifice_objects` forces every driver (the oracle adapter, the future `:gen_statem`
   game server, and UI clients) to either render a meaningless 1-object picker or re-implement
   named-object detection outside the engine (violating D16).
2. **Impossible-action parity (CR 608.2d, Batch Y item 3 / §34.3).** When a named permanent has left
   the battlefield or changed controller before resolution, emitting `%Events.OptionalActionDeclined{}`
   in the engine lets `StepExecutor.settle_auto_declined_mays/2` settle omitted `may`, explicit
   `may: false`, and `illegal: { may: true }` while refusing `may: true` and
   `illegal: { may: false }`, and rejecting `true` with `{:error, :illegal_may_choice}` on direct
   engine calls. An adapter-only mapping onto `:sacrifice_objects` would never receive
   `OptionalActionDeclined` when `candidates == []`.
3. **Strictness by construction with zero adapter special cases.** `StepExecutor` already enforces a
   1-to-1 bijection between prompt kind and choice key: `:confirm_may` reads only `"may"`,
   `:sacrifice_objects` reads only `"sacrifice"`, `:discard` reads only `"discard"`, and
   `:choose_objects` reads only `"return"` / `"choose"`. Emitting the right prompt kind in the
   engine makes `"may"` on an object-picking sacrifice and `"sacrifice"` on a named-object sacrifice
   both fail strictly as unanswered/unused, with zero adapter hacks.
4. **Zero IR or template churn.** The existing compiled IR (`{:may_pay_cost, :controller, [{:sacrifice,
   :self, 1}], ...}`) already carries the exact predicate `:self`, so fixing the VM requires no IR
   migration and preserves `mix preme.templates`, `mix preme.coverage --pool vintage --diff`, and
   `baselines/compiler_manifest.json`.

### 37.3 Structural Named-Object Predicate Classifier (`Preme.Predicate`)

Add one pure structural predicate classifier to `Preme.Predicate`:

```elixir
@spec names_single_object?(term()) :: boolean()
def names_single_object?(:self), do: true
def names_single_object?(:attached), do: true
def names_single_object?({:same_object, _}), do: true

def names_single_object?({:and, preds}) when is_list(preds) do
  not List.improper?(preds) and Enum.any?(preds, &names_single_object?/1)
end

def names_single_object?({:or, [single]}), do: names_single_object?(single)
def names_single_object?(_), do: false
```

- **Matches (`true`):** `:self` (this permanent / card / Aura / Equipment / creature, or `"it"`
  referring to it), `:attached` (enchanted creature / equipped creature / enchanted permanent /
  enchanted land, or `"it"` referring to it), `{:same_object, _}` (runtime exact object identity),
  any proper conjunction `{:and, preds}` containing one (e.g., `{:and, [:permanent, {:type,
  :creature}, :attached]}`), and a singleton disjunction `{:or, [single]}`. By construction, any
  predicate for which `names_single_object?/1` is `true` matches at most one live object in any game
  state.
- **Rejects (`false`):** every category/filter predicate (`:permanent`, `:other`, `:card`,
  `{:type, _}`, `{:subtype, _}`, `{:controller, _}`, `{:name, _}`, `{:not, _}`,
  `{:attached_to_slot, _}`, `{:source_matches, _}`, multi-branch `{:or, [_, _]}`).
- **Text-driven, never board-driven:** deciding yes/no vs. object-pick from
  `Predicate.names_single_object?(pred)` — never from `length(candidates) == 1` — ensures that
  `"you may sacrifice another creature"` when the player happens to control only one other creature
  still emits `:sacrifice_objects` and is answered by `sacrifice: [cub]` or `sacrifice: []`.

### 37.4 Engine Changes (`Preme.Effects.VM`)

#### 37.4.1 Optional Named-Object Sacrifice & Discard Costs (`:may_pay_cost`)

1. **Dispatch in `start_optional_sacrifice_cost/7` and `start_optional_discard_cost/7`:**
   - Extract `optional_discard_candidates/4` (the existing hand-filter logic in
     `start_optional_discard_cost/7`).
   - When `Predicate.names_single_object?(pred)` is `true`, delegate to a shared helper
     `start_optional_named_cost(state, payer_id, kind, pred, count, candidates, branch_acc, events,
     cont)` (with `kind :: :sacrifice | :discard`).
   - When `Predicate.names_single_object?(pred)` is `false`, keep the existing `:sacrifice_objects`
     and `:discard` (`optional?: true`) paths completely unchanged.
2. **Prompting vs. CR 608.2d auto-decline in `start_optional_named_cost/9`:**
   - **Legal (`count == 1` and `candidates == [target_oid]`):** allocate a prompt ID and emit:
     ```elixir
     %Prompt{
       id: prompt_id,
       player_id: payer_id,
       kind: :confirm_may,
       message: "#{player.name}: Choose whether to #{named_cost_verb(kind)} it.",
       allow_mana_abilities?: false,
       options: %{
         action: kind,
         object_id: target_oid,
         source_entity_id: Map.get(ctx, :source_entity_id)
       },
       continuation:
         {__MODULE__, :handle_optional_named_cost,
          %{
            kind: kind,
            object_id: target_oid,
            pred: pred,
            branch_acc: branch_acc,
            frames: rest,
            ctx: ctx,
            env: env,
            on_complete: on_complete
          }}
     }
     ```
     Using `"it"` in `message` never leaks face-down card identities (CR 708.2 / D13), and
     `Projection.project_prompt/5` already hides `options` and `message` from non-acting viewers
     while projecting `action: :sacrifice | :discard` via `Descriptions.describe_may_action/1`.
   - **Impossible (`count != 1` or `candidates == []` — e.g., permanent left `:battlefield`,
     controller changed under CR 701.21a, or card left `{:hand, payer_id}`):** do not prompt; append
     `%Events.OptionalActionDeclined{player_id: payer_id, action: kind}` to `events` and call
     `continue_may_pay_branch/7` recording `payer_id` in `unpaid_pids` (so `if_paid` does not run
     and `if_not_paid` runs if non-nil).
3. **Continuation `handle_optional_named_cost/4`:**
   - `false`: clear `pending_prompt: nil`, call `continue_may_pay_branch/7` with
     `[pid | branch_acc.unpaid_pids]`.
   - `true`: re-verify legality right now (`named_cost_still_legal?(state, pid, kind, target_oid,
     pred, ctx)` checking `target_oid in controlled_battlefield_candidates(...)` for `:sacrifice` or
     `target_oid in optional_discard_candidates(...)` for `:discard`).
     - If legal: build `{pid, ev}` (`build_tagged_sacrifice_events(cleared, pid, [target_oid])` for
       `:sacrifice`; `[{pid, %Events.DiscardCard{..., reason: :cost}}]` for `:discard`), append to
       `branch_acc.payment_events`, prepend `pid` to `branch_acc.paid_pids`, and call
       `continue_may_pay_branch/7`.
     - If no longer legal: return `{:error, :illegal_may_choice}` (matching `handle_confirm_may/4`).
   - Any other answer (`[oid]`, `[]`, `:decline`, etc.): return `{:error, :invalid_may_choice}`.
4. **CR 608.2c / CR 118.12 `"If you do"` semantics & simultaneous APNAP (PIE finding #6):**
   - Once all players in `pids` have decided, `{:may_pay_branch_players, [], ...}` validates all
     deferred payment events via `filter_deferred_payment_events/2`, applies `live_payment_events`
     simultaneously via `apply_and_step/7` (capturing LKI for the sacrificed permanent so follow-up
     damage such as *Throwing Knife*'s uses the source's last-known colorless characteristics per
     CR 608.2h), and then executes `paid_op` for `paid_list` and `not_paid_op` for `unpaid_list`.
   - Under CR 118.12, choosing `true` and paying the sacrifice cost still executes `if_paid` even if
     a replacement effect sends the sacrificed permanent to exile instead of the graveyard; choosing
     `false` or being unable to pay skips `if_paid`.
5. **N-player departure handling (D17 / CR 800.4a / CR 800.4f / PIE finding #15):**
   - Add `:handle_optional_named_cost` to `do_handle_player_departed/5`'s branch guard alongside
     `:handle_optional_sacrifice_cost` and `:handle_optional_discard_cost`.
   - **Review fix (CR 800.4f):** that shared clause binds `%Prompt{player_id: pid}` and passes
     `[pid | branch_acc.unpaid_pids]` to `continue_may_pay_branch/7`, so a prompted player who
     concedes mid-prompt counts as unpaid — exactly like a player recorded in `lost_payers` before
     the prompt was ever asked. `unpaid_list` already filters with `include_lost?: false`, so
     payer-bound branches still skip lost players, while `any_lost_unpaid?` now correctly runs a
     non-payer-bound `if_not_paid` branch (`bind_players?: false`, e.g. *"Unless [player]
     sacrifices it, [effect]"*) instead of silently skipping it. The fix applies to all four
     continuations in the shared clause (`:handle_may_pay_branch`,
     `:handle_optional_discard_cost`, `:handle_optional_named_cost`,
     `:handle_optional_sacrifice_cost`) because they share one semantic: a prompted player who
     leaves has not paid. No existing scenario combines a concession with a pending may-pay
     prompt, so the oracle count is unchanged.
   - Add a `handle_other_player_departed/5` clause for `:handle_optional_named_cost`: prune
     `branch_acc.more_pids` and re-check `named_cost_still_legal?/6`. If the named object just
     left the game or the battlefield because its owner departed (CR 800.4a — e.g. an `:attached`
     object owned by the departing player), clear `pending_prompt: nil`, emit
     `%Events.OptionalActionDeclined{player_id: pid, action: kind}`, and continue unpaid;
     otherwise keep the prompt with the pruned `branch_acc`.

#### 37.4.2 Named-Object `:choose_and_move` and `:choose_and_sacrifice`

1. **`step({:may, subj, {:choose_and_move, subj, from_zone, pred, dest, opts}})`:**
   - Guard the `min: 0` collapse clause with `not Predicate.names_single_object?(pred)`.
   - When `Predicate.names_single_object?(pred)` is `true`, normalize the inner op's `opts` to
     `Map.put(opts, :min, 1)` (preventing any double prompt if `opts` already had `min: 0`) and
     route into `prompt_next_may/7`.
   - Add matching clauses in `do_may_option_legal?/6` (verifying `choose_and_move_candidates`
     filtered by `may_move_object_legal?` satisfies `eff_max > 0`, `movable != []`, and
     `length(movable) >= eff.min`; a non-named `pred` keeps the previous unguarded `true`),
     `do_effective_may_guard/1`, and `may_action_tag/1` (returning `:move_zone` when
     `Predicate.names_single_object?(pred)` so `Descriptions.describe_may_action/1` renders
     `"move object"`).
   - **Review fix:** the `do_effective_may_guard/1` clause for `{:choose_and_move, ...}` is gated
     on `Predicate.names_single_object?(pred)` and returns `:unguarded` otherwise. A non-named
     predicate still collapses to `min: 0` `:choose_objects` in `step/6` and never calls
     `may_option_legal?/6` or emits `OptionalActionDeclined`, so an ungated clause would make
     `Preme.Templates.RuntimeSemantics.inspect_op_defaults/1` emit a false `may_option_legal?`
     guard note for every existing non-named optional `:choose_and_move` ability; the guard note
     must reflect the guard actually enforced at runtime.
2. **`gather_choose_and_move_choices/6` when `Predicate.names_single_object?(pred)`:**
   - When `declared_min == 0` (a bare optional named `:choose_and_move` not wrapped in `:may`):
     if `eff_max == 1` and `candidates == [only_oid]` and `may_move_object_legal?(state, only_oid,
     dest, opts, ctx)`, emit `%Prompt{kind: :confirm_may, options: %{action: :move_zone, object_id:
     only_oid, source_entity_id: ...}, continuation: {__MODULE__, :handle_optional_named_move, ...}}`
     (with `handle_optional_named_move/4` plus `do_handle_player_departed` and
     `handle_other_player_departed` clauses mirroring `handle_optional_named_cost/4`); otherwise
     emit `%Events.OptionalActionDeclined{player_id: pid, action: :move_zone}` and continue without
     prompting.
   - When `declared_min >= 1` and `candidates == [only_oid]` and `min_n == 1` and `eff_max == 1`:
     accumulate `{pid, only_oid}` directly without emitting a redundant `:choose_objects` prompt.
3. **`gather_sacrifice_choices/7` when `Predicate.names_single_object?(pred)`:**
   - When `candidates == [only_oid]` and `req == 1`, accumulate `{pid, only_oid}` directly without
     emitting a redundant `:sacrifice_objects` prompt, so `{:may, subj, {:choose_and_sacrifice,
     subj, :self | :attached, 1}}` asks only `:confirm_may` and rejects any `sacrifice` answer as
     unused.
   - **Review fix:** add a `may_action_tag/1` clause mapping a named `{:choose_and_sacrifice,
     _subj, pred, _count}` to `:sacrifice` (a non-named `pred` keeps `:choose_and_sacrifice`, the
     catch-all tag). Without it, `{:may, subj, {:choose_and_sacrifice, subj, :self | :attached, 1}}`
     would fall back to `Descriptions.describe_may_action/1`'s `"perform optional action"` and emit
     `OptionalActionDeclined{action: :choose_and_sacrifice}`, while the sibling named
     `:choose_and_move` op (item 1) maps to `:move_zone`; the two must not drift, and
     `:choose_and_sacrifice` is absent from `Preme.Projection.Descriptions`'
     `@may_action_descriptions` map.

### 37.5 Oracle Adapter, Templates, Compiler & Existing Scenarios Impact

- **Oracle adapter (`lib/preme/oracle/`):** zero changes required. `StepExecutor.answer_confirm_may/6`,
  `settle_auto_declined_mays/2`, `answer_sacrifice_objects/6`, `answer_discard/6`, and
  `answer_choose_objects/6` already enforce strict prompt-kind-to-key matching and
  `OptionalActionDeclined` settlement.
- **Templates, matcher & IR (`templates/`, `lib/preme/templates/`):** zero changes required. All 9
  currently-compiling Vintage cards with named-object optional sacrifice (*Blind Zealot*,
  *Dreamcatcher*, *Flamespeaker's Will*, *Furnace Scamp*, *Haunted Cadaver*, *Impaler Shrike*,
  *Mortal Obstinacy*, *Riptide Entrancer*, *Throwing Knife*) already compile to
  `{:may_pay_cost, :controller, [{:sacrifice, :self, 1}], %{if_paid: ..., if_not_paid: nil}}`.
  `Matcher.resolve_may_sacrifice_pred/2` is deliberately left untouched in this slice: 0 additional
  Vintage cards would compile from expanding it (the only two uncompiled Vintage cards with
  `"Whenever equipped creature ..., you may sacrifice it. If you do, ..."` fail on unrelated
  clauses), and keeping the compiler modules untouched leaves `mix preme.templates`,
  `mix preme.coverage --pool vintage --diff`, and `baselines/compiler_manifest.json` unchanged.
- **Existing oracle scenarios (`oracle/scenarios/`):** audited every scenario referencing
  `"you may sacrifice"` and `"sacrifice:"`. All 5 existing card files with named-object optional
  sacrifice (*Furnace Scamp*, *Impaler Shrike*, *Dreamcatcher*, *Haunted Cadaver*, *Riptide
  Entrancer*) are Tier 1 files with 0 scenarios; every other existing scenario with optional
  sacrifice picks objects (`another creature`, `a land`, `a creature of their choice`). Expected
  regression count: **0**.

### 37.6 Planned Unit Tests & Acceptance Checks

Fresh unit test file `test/preme/slice_t03_may_named_object_test.exs` (no PIE tests ported):

1. **`Predicate.names_single_object?/1`:** `true` for `:self`, `:attached`, `{:same_object, 1}`,
   `{:and, [:permanent, {:type, :creature}, :attached]}`, `{:and, [:self, {:type, :creature}]}`,
   `{:or, [:self]}`; `false` for `:permanent`, `:other`, `:card`, `{:type, :creature}`,
   `{:not, :self}`, `{:or, [:self, :attached]}`, `{:attached_to_slot, :t1}`, `{:name, "Bear Cub"}`,
   `{:source_matches, :self}`, and improper `{:and, [:self | :bad]}`.
2. **Named-object optional sacrifice (`may: true` and `may: false`):**
   - `:self` (and `"it"` referring to `:self`): accepts `may: true` (sacrifices permanent, runs
     `if_paid`), accepts `may: false` (keeps permanent, skips `if_paid`), and executes `if_paid`
     under CR 118.12 even when a replacement effect redirects the sacrificed permanent to exile.
   - `:attached` (`enchanted creature` / `equipped creature` / `{:and, [:permanent, {:type,
     :creature}, :attached]}`): emits `:confirm_may` (`may`), sacrifices the attached creature on
     `may: true` and runs `if_paid`, leaves it on `may: false`, and skips when the controller does
     not control the attached creature (CR 701.21a).
3. **Impossible named-object optional action (CR 608.2d, Batch Y item 3):**
   - When the named permanent left `:battlefield` or changed controller before resolution: no prompt,
     emits `%Events.OptionalActionDeclined{action: :sacrifice}`, skips `if_paid`.
   - Through the adapter: omitted `may`, `may: false`, and `illegal: { may: true }` all pass;
     `may: true`, `illegal: { may: false }`, and `sacrifice: []` all fail as unused.
   - Direct engine call `handle_optional_named_cost` with `true` after the object becomes illegal
     returns `{:error, :illegal_may_choice}`; non-boolean answers (`[oid]`, `[]`, `:decline`) return
     `{:error, :invalid_may_choice}`.
4. **Object-picking optional sacrifice still uses `sacrifice`:**
   - `"you may sacrifice another creature"` (including when the player controls only **1** other
     creature, verifying text-driven classification rather than candidate-count heuristics) still
     emits `:sacrifice_objects` (`optional?: true`), accepts `sacrifice: [cub]` and `sacrifice: []`,
     and runs `if_paid` iff sacrificed.
5. **Strict wrong-key refusal in both directions:**
   - `sacrifice: [obj]` or `sacrifice: []` on a named-object optional sacrifice fails (unanswered
     `may` / unused `sacrifice` when paired with `may`).
   - `may: true` or `may: false` on an object-picking optional sacrifice fails (unanswered
     `sacrifice` / unused `may` when paired with `sacrifice`).
6. **Non-sacrifice named-object optional actions:**
   - `[{:discard, :self, 1}]` emits `:confirm_may` (`may: true` discards + runs `if_paid`,
     `may: false` declines, impossible emits `OptionalActionDeclined`, wrong key `discard` refused),
     while `[{:discard, :card, 1}]` still emits `:discard` (`optional?: true`) and refuses `may`.
   - `{:may, :controller, {:choose_and_move, :controller, :battlefield, :self | :attached, :hand,
     %{min: 1, max: 1, prompt_reason: :return}}}` and bare `min: 0` named `:choose_and_move` emit
     only `:confirm_may` (no `:choose_objects`), auto-decline with `OptionalActionDeclined` when
     absent, and refuse `return`/`choose` as unused.
   - `{:may, :controller, {:choose_and_sacrifice, :controller, :self | :attached, 1}}` emits only
     `:confirm_may` (no `:sacrifice_objects`) and refuses `sacrifice` as unused.
7. **N-player departure & binary serialization:**
   - `handle_player_departed` and `handle_other_player_departed` (owner of a stolen named permanent
     concedes under CR 800.4a -> `OptionalActionDeclined` + unpaid branch).
   - Review-fix case (CR 800.4f): a prompted player concedes mid-`handle_optional_named_cost`
     prompt on an effect whose `if_not_paid` branch is not payer-bound (`bind_players?: false`);
     the branch still executes, and the same for the shared `do_handle_player_departed/5` clause's
     other three continuations.
   - Review-fix case (finding 2): `VM.effective_may_guard({:choose_and_move, _, _, :self, _, _})`
     is `{:guarded, _}` but `VM.effective_may_guard({:choose_and_move, _, _, :card, _, _})` is
     `:unguarded` (matching `step/6`'s `min: 0` collapse).
   - `:erlang.term_to_binary/1` -> `:erlang.binary_to_term(bin, [:safe])` round-trip while paused at
     `handle_optional_named_cost` and `handle_optional_named_move`.

Acceptance & quality commands to run during the build phase:
- `HEX_OFFLINE=1 mix preme.oracle data/pass/t03/held/*.yaml` (all 13 scenarios across all 4 files passing)
- `HEX_OFFLINE=1 mix preme.oracle` (0 failed, 161 pending)
- `HEX_OFFLINE=1 mix preme.templates` and `HEX_OFFLINE=1 mix preme.coverage --pool vintage --diff` (unchanged)
- `HEX_OFFLINE=1 mix format --check-formatted`, `HEX_OFFLINE=1 mix compile --warnings-as-errors` (dev and `MIX_ENV=test`), `HEX_OFFLINE=1 mix test`, `HEX_OFFLINE=1 mix credo --strict`, `HEX_OFFLINE=1 mix dialyzer`


### 37.7 What Was Built (implementation record)

Built exactly as §37.2–§37.4 specify, with the three review fixes folded in; no deviation from
the design. Module by module:

- **`Preme.Predicate`** — added `names_single_object?/1` (§37.3): the structural, text-driven
  classifier (`:self`, `:attached`, `{:same_object, _}`, proper `{:and, preds}` containing one,
  singleton `{:or, [single]}`; everything else `false`). No candidate-count heuristics anywhere.
- **`Preme.Effects.VM`** —
  - `start_optional_sacrifice_cost/7` and `start_optional_discard_cost/7` dispatch to
    `start_optional_named_cost/6` (spec-map bundle, kept under credo's arity limit) when the
    predicate names a single object; non-named predicates keep the `:sacrifice_objects` /
    `:discard` pick prompts untouched.
  - `start_optional_named_cost/6`: `{1, [oid]}` -> `%Prompt{kind: :confirm_may, options:
    %{action:, object_id:, source_entity_id:}}` with the message "Choose whether to
    sacrifice/discard it." (D13: no object identity in the message); any other shape ->
    `OptionalActionDeclined` + unpaid (CR 608.2d).
  - `handle_optional_named_cost/4`: `true` re-verifies via `named_cost_still_legal?/6`
    (`controlled_battlefield_candidates` / `optional_discard_candidates`), defers the payment
    events (`build_tagged_sacrifice_events` / `%Events.DiscardCard{reason: :cost}`) into
    `branch_acc.payment_events` (CR 118.12 + LKI preserved, `filter_deferred_payment_events/2`
    unchanged); `false` -> unpaid; illegal-at-answer -> `{:error, :illegal_may_choice}`;
    anything else -> `{:error, :invalid_may_choice}`.
  - `step({:may, subj, {:choose_and_move, subj, from_zone, pred, dest, opts}})`: named predicate
    routes through `start_may_step/8` with the inner `min` forced to 1; non-named keeps the
    existing `min: 0` collapse. `gather_choose_and_move_choices/6` handles named predicates via
    `route_named_move/7` (optional -> `prompt_optional_named_move/4` `:confirm_may` with
    `handle_optional_named_move/4`; mandatory single -> auto-accumulate, no pick prompt;
    absent/unmovable -> `settle_unavailable_move/5` auto-decline), and the generic pick prompt
    moved to `prompt_choose_and_move/6` (credo complexity/arity; behaviour identical).
  - `gather_sacrifice_choices/7`: named predicate with exactly one candidate auto-accumulates
    (no redundant one-object pick).
  - Review fix 1 (CR 800.4f): the shared `do_handle_player_departed/5` branch-acc clause binds
    `%Prompt{player_id: pid}` and passes `[pid | branch_acc.unpaid_pids]` for all four
    continuations (`:handle_may_pay_branch`, `:handle_optional_discard_cost`,
    `:handle_optional_sacrifice_cost`, `:handle_optional_named_cost`); new
    `handle_other_player_departed/5` clauses re-check the named object for
    `:handle_optional_named_cost` / `:handle_optional_named_move` (CR 800.4a: a departed owner's
    object leaves the game -> `OptionalActionDeclined` + continue).
  - Review fixes 2 & 3 (parity): `may_action_tag/1` maps named `{:choose_and_move, ...}` ->
    `:move_zone` and named `{:choose_and_sacrifice, ...}` -> `:sacrifice` (so
    `Descriptions.describe_may_action/1` renders "move object" / "sacrifice permanent");
    `do_effective_may_guard/1` guards a named `{:choose_and_move, ...}` and returns
    `:unguarded` for a non-named one (matching `step/6`); `do_may_option_legal?/6` re-checks
    named `:choose_and_move` movability.
- **`Preme.Oracle.StepExecutor`, `Preme.Projection`, templates, compiler** — unchanged: the
  adapter already enforced prompt-kind-to-key strictness (`may` answers `:confirm_may`,
  `sacrifice` answers `:sacrifice_objects`), so both wrong-key directions are refused with no
  adapter leniency. `mix preme.templates` and `mix preme.coverage --pool vintage --diff` report
  0 changes / 0 changed IR (no card's IR changed).
- **Tests** — `test/preme/slice_t03_may_named_object_test.exs`, 19 tests, all passing:
  classifier boundaries; named sacrifice yes/no + `if_paid` under CR 118.12; impossible named
  action (auto-decline, `:illegal_may_choice`, `:invalid_may_choice`); object-picking sacrifice
  keeps `:sacrifice_objects` with exactly one candidate; named vs filter discard; named
  `:choose_and_sacrifice` / `:choose_and_move` / bare `min: 0` move; guard/tag parity (findings
  2, 3); three-player concede-mid-prompt (CR 800.4f, finding 1), `handle_player_departed`
  direct, and CR 800.4a stolen-object departure; binary round-trips at both new prompts; and
  adapter strictness in both directions through `Runner.run_scenario` on modified held/oracle
  scenarios (`may` unanswered / `sacrifice` unused, and vice versa).

Results: held files `data/pass/t03/held/*.yaml` 17/17 (13 scenarios + 4 tier2; was 10 passed /
7 failed with "unanswered question: sacrifice for alice"). Full oracle: 27573 passed, 0 failed,
161 pending, 0 blocked — the required baseline. Quality gate: `mix format --check-formatted`,
`mix compile --warnings-as-errors` (dev + test), `mix credo --strict` (0 issues), `mix dialyzer`
all pass.

### 37.8 Post-Review Fixes (second review round)

All five findings accepted; all fixed:

1. **Named-move re-verification (CR 608.2d, CR 701.21a, CR 800.4a).** `handle_optional_named_move/4`
   and the `handle_other_player_departed/5` named-move clause re-checked only
   `may_move_object_legal?/5`, which checks neither the text's predicate nor the controller (the
   Validator forbids `:from` in `:choose_and_move` opts, so `from_zone_matches?/3` is vacuous).
   Added `named_move_still_legal?/6` — `oid in choose_and_move_candidates(state, pid, from_zone,
   pred, opts, ctx, env) and may_move_object_legal?(state, oid, dest, opts, ctx)` — and used it in
   both places, mirroring `handle_optional_named_cost/4` and `do_may_option_legal?/6`.
2. **CR 800.4f for *queued* payers.** The fix for the currently prompted player stopped at the
   named site: queued payers in `more_pids` who left the game were dropped without being recorded
   as unpaid, so `any_lost_unpaid?` stayed `false` and a non-payer-bound `if_not_paid` was silently
   skipped. Fixed in the `step({:may_pay_branch_players, [payer_id | more_pids], ...})` `else`
   branch (`[payer_id | unpaid_pids]`) and in both `handle_other_player_departed/5` cost clauses
   (`Enum.split_with/2` on `more_pids`; dropped departed players appended to `unpaid_pids`).
   Payer-bound branches are unaffected: `unpaid_list` still filters lost players
   (`include_lost?: false`).
3. **Pruned accumulator write-back.** Both new `handle_other_player_departed/5` clauses computed
   `pruned_branch` / `pruned_more` but returned the unmodified prompt when the cost/move stayed
   legal, contradicting §37.4 and the sibling clauses. The kept prompt now carries
   `%{meta | branch_acc: pruned_branch}` (named cost) and `%{meta | remaining_pids: pruned_more}`
   (named move, whose filter also drops `departed_pid` explicitly, as the sacrifice sibling does).
4. **Test independence from `/data/` (D7).** The adapter-strictness test inlined the held
   `mortal-obstinacy.yaml` scenario as a map literal instead of reading the gitignored
   `data/pass/t03/held/` path; the `oracle/scenarios/cards/` read (committed tree) stays.
5. **Serialization round-trip tests strengthened.** They now assert `restored == paused`, the
   expected continuation MFA on `restored.pending_prompt`, and resume through
   `Engine.handle_action(restored, :alice, {:respond, true})`, asserting the prompt clears and the
   sacrifice/move actually happened — a corrupted continuation payload can no longer pass.

New tests: controller-change invalidation of a named move (`:illegal_may_choice`); a queued payer
who concedes mid-prompt making a non-payer-bound `if_not_paid` execute (CR 800.4f, three players);
pruned-accumulator write-back for both `handle_other_player_departed/5` clauses. The file now has
23 tests, all passing; held files 17/17; full oracle 0 failed / 161 pending; `mix credo --strict`
0 issues; `mix dialyzer` 0 errors.

### 37.9 Third-Round Review Fixes

All three findings accepted and fixed:

1. **`:handle_confirm_may` had no `handle_other_player_departed/5` clause.** Slice t03 rerouted
   named `{:may, subj, {:choose_and_move, subj, ...}}` through `start_may_step/8` ->
   `:handle_confirm_may`, a path whose sibling clauses existed for `:handle_choose_and_move`,
   `:handle_optional_named_cost` and `:handle_optional_named_move` but not for `:handle_confirm_may`
   itself: it fell through to the keep-prompt catch-all, so when another player conceded and took
   the named object out of the game (CR 800.4a — e.g. an `:attached` creature owned by the
   departing player), the pending `:confirm_may` kept an option whose "yes" was now illegal
   (CR 608.2d). Added the clause: prune `departed_pid` and non-live players from
   `pending_players`; while `may_option_legal?/6` holds, keep the prompt carrying the pruned
   meta; once impossible, clear `pending_prompt`, append
   `%Events.OptionalActionDeclined{player_id:, action: may_action_tag(inner_op)}`, and continue via
   `prompt_next_may/7` (which auto-declines and settles like its own illegal-option path).
2. **Double `:confirm_may` for named `:choose_and_move` under `:may` (CR 608.2d — one decision,
   not two).** `step/6` forced `min: 1` only for a *direct* child with the *identical* subject,
   while `unwrap_may_guarded_op/1`, `may_option_legal?/6`, `may_action_tag/1` and
   `do_effective_may_guard/1` all match through `:seq`/`:let`/`:let_objects`/`:let_int` and ignore
   the subject. With `effective_choose_and_move_opts/1` defaulting `:min` to 0, valid IR such as
   `{:may, :controller, {:choose_and_move, :may_player, ..., %{}}}` (or the same inside `:seq`)
   emitted a second `:confirm_may` after the first `true`. The generic `{:may, subj, inner_op}`
   clause now normalizes through `maybe_force_may_named_move_min/2` — the same scope as the parity
   helpers (direct child with subject `subj` or `:may_player`, unwrapped through the four wrapper
   forms) — forcing `min: 1` on a named `:choose_and_move` so acceptance performs the move. The
   Validator is unchanged (templates already set `min: 1` explicitly; no IR changed).
3. **`do_may_option_legal?/6` vs §37.4.2 drift.** The dialyzer-driven removal of `eff.max != 0`
   (see §37.7) left the guard not mirroring `gather_choose_and_move_choices/6`'s `eff_max == 0`
   skip, contradicting §37.4.2. The guard now includes
   `resolve_choose_max(eff.max, length(movable)) > 0`, so unvalidated direct-`VM.run` IR such as
   `%{min: 1, max: 0}` (which `IR.Validator` rejects) is auto-declined instead of offered; §37.4.2
   is accurate again.

Tests: three-player concede auto-declining a pending `:may` named-`:attached` move (CR 800.4a,
`Mortal Obstinacy`-shaped source, creature owned by the conceding player); `:may_player`-subject
and `:seq`-wrapped named `:choose_and_move` each asking `:confirm_may` exactly once and completing
on `true`; the `max: 0` guard auto-decline. The file now has 27 tests, all passing.

### 37.10 Fourth-Round Review Fixes

All three findings accepted and fixed (including sibling paths):

1. **`:let` unwrapping in `maybe_force_may_named_move_min/2` (CR 608.2d).** On
   `{:let, var, producer_op, body_op}`, the helper previously recursed into `body_op` instead of
   `producer_op`, leaving a `:let`-produced named `:choose_and_move` at default `min: 0` (emitting
   a second `:confirm_may`) while forcing `min` on an intentionally optional `body_op`. Fixed to
   recurse into `producer_op`, matching `step/6`, `may_option_legal?/6`, `unwrap_may_guarded_op/1`,
   and `may_action_tag/1`.
2. **`:controller` rebinding and `min >= 2` preservation in `maybe_force_may_named_move_min/2`
   (CR 608.2d).** (a) When `not op_references_explicit_payer?(inner_op, subj)`, `bind_may_players/4`
   rebinds `:controller` to the consenting `:may` player(s) even when `subj != :controller` (e.g.
   `{:may, :each_player, {:choose_and_move, :controller, ...}}`); `do_force_may_named_move_min/3`
   now threads `rebind_ctrl?` from the top-level `inner_op` and treats `inner_subj == :controller`
   as the same decider when `rebind_ctrl?` holds. (b) Replaced `Map.put(opts, :min, 1)` with a
   floor at 1 (`max(m, 1)`) so any declared `min >= 2` is preserved for `do_may_option_legal?/6`'s
   `length(movable) >= eff.min` guard, and routed `step/6`'s same-subject named `:choose_and_move`
   branch through `maybe_force_may_named_move_min/2` as the single source of truth.
3. **Affected-player resolution in `do_may_option_legal?/6` (CR 608.2d).** The named
   `:choose_and_move` clause previously ignored `subj` and `bind_spec` and checked the deciding
   player `pid`'s candidates. It now resolves `affected = resolve_may_affected_players(state, pid,
   subj, bind_spec, ctx, env)` and checks `Enum.any?/2` over each affected player's movable
   candidates, matching the `:mill` and `:discard_cards` siblings. Applied the same affected-player
   resolution to the two sibling sacrifice clauses: `:choose_and_sacrifice` (`Enum.any?` for named
   predicates, `affected != [] and Enum.all?` for filter predicates) and `:sacrifice_by` (checking
   `chars.controller_id in affected`, with `:sacrifice` delegating to `:sacrifice_by` `:controller`).

Tests: `:let`-wrapped named `:choose_and_move` producer asks `:confirm_may` once; `:let` body with
an intentionally optional named `:choose_and_move` keeps its own `:confirm_may`; multi-player
`:may` with `:controller`-subject named `:choose_and_move` asks once; `min: 2` auto-declines on
both direct and generic `:may` clauses; single-player `:may` instructing `{:slot, :t1}` checks
that player's candidates for `:choose_and_move`, `:choose_and_sacrifice`, and `:sacrifice_by`.
The file now has 32 tests.
