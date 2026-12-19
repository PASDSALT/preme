## 23. Batch B for Drivers: Legal Actions, Automatic Payment & Per-Viewer Events

Design note for the three driver-facing pure APIs needed by an external game server (`sup_preme`, D16): querying legal actions (`Engine.legal_actions/2` / `Preme.LegalActions`), automatic mana payment (`Preme.PaymentPlanner` and payment-prompt auto-pay responses), and per-viewer event filtering (`Projection.filter_events/4`), together with three oracle-wide checks in `Preme.Oracle.StepExecutor`. Zero card names or card-specific rules appear in `lib/` (D18), N-player turn order holds throughout (D17), and no rules change.

### 23.1 Public API & Types

#### 1. Legal Actions (`Preme.Engine.legal_actions/2`, `Preme.LegalActions`)

```elixir
# Preme.Engine

@type legal_action ::
        :pass_priority
        | :concede
        | {:play_land, GameObject.object_id()}
        | {:play_land, GameObject.object_id(), %{optional(:with) => GameObject.object_id()}}
        | {:cast_spell, GameObject.object_id(), cast_action_opts()}
        | {:activate_ability, GameObject.object_id(), term()}
        | {:activate_mana_ability, GameObject.object_id(), term()}
        | {:respond_prompt, pos_integer(), Prompt.kind()}

@type cast_action_opts :: %{
        required(:using) => :normal | :flashback | :without_paying | :alternative,
        optional(:with) => GameObject.object_id(),
        optional(:as) => :artifact | :battle | :creature | :enchantment | :planeswalker
      }

@spec legal_actions(GameState.t(), Player.id()) :: [legal_action()]
@spec legal_actions_with_stats(GameState.t(), Player.id()) ::
  {[legal_action()], Preme.LegalActions.stats()}
```

- **Contract:**
  - `Engine.legal_actions/2` returns possible actions. For confirmed actions use `{actions, stats} = Engine.legal_actions_with_stats(state, player_id)` and remove `stats.unsure_actions`. A confirmed announcement has a path through the engine to commitment, including subsequent costs. A prompt entry advertises the need to respond. It does not supply an answer.
  - The two APIs list the same actions. `stats.unsure_count` counts each unresolved action once after trying alternatives. `stats.payment_attempts` counts planner calls from the announcement driver. Uncertainty preserves a possible play for a human. It can never justify automatic execution or pass an oracle assertion that an action was absent.
  - When `state.status == :finished`, `player_id` is unknown (`:spectator` or absent from `state.players`), or `player.lost? == true`, returns `[]`.
  - While `state.status != :finished` and `player.lost? == false`, `:concede` is always included (CR 104.3a), including during `:pregame`, when another player holds priority, and while any prompt is pending.
  - While `state.pending_prompt` is `%Prompt{id: id, kind: kind, player_id: pid, allow_mana_abilities?: allow?}`:
    - If `pid == player_id`: returns `[{:respond_prompt, id, kind}] ++ mana_abilities ++ [:concede]`, where `mana_abilities` is the list of possible `{:activate_mana_ability, oid, ab_id}` actions when `allow?` is `true` and `[]` otherwise. The driver renders the prompt's own projected options from `Projection.for_player(state, player_id).pending_prompt` and submits `{:respond, id, answer}` (never combinatorially exploding prompt answer spaces such as 2^N combat declarations or all valid card names).
    - If `pid != player_id`: returns `[:concede]`.
  - When no prompt is pending and `state.status == :in_progress`:
    - If `state.priority_player_id != player_id`: returns `[:concede]`.
    - If `state.priority_player_id == player_id`: returns `[:pass_priority] ++ land_plays ++ spell_casts ++ activated_abilities ++ mana_abilities ++ [:concede]` in deterministic order. A player who can only pass receives `[:pass_priority, :concede]`.
  - **Distinct ways to play/cast:**
    - Playing a land from hand is `{:play_land, oid}`. Playing a land from another zone via a play permission with a `source_object_id` emits `{:play_land, oid, %{with: perm_oid}}` (one entry per distinct available permission source; `{:play_land, oid}` if `source_object_id` is `nil`).
    - Every distinct cast plan for a card emits its own `{:cast_spell, oid, opts}` with `using: :normal | :flashback | :without_paying | :alternative`, `with: perm_oid` whenever `permission_source.object_id` is present, and `as: ptype` whenever a per-permanent-type permission (e.g., `per_permanent_type_per_turn?: true`) specifies `as_type`. Each listed action uniquely identifies that cast method/permission/type so a driver can present them separately and pass the term directly to `Engine.handle_action/3,4`.
  - **D13 hidden-information guarantee:** `legal_actions/2` inspects only `player_id`'s own hand, public zones (`:battlefield`, `:stack`, `:graveyard`, `:exile`, `:command`), and any non-hand card explicitly matched by an active play/cast permission for `player_id` (such as a top-of-library play permission). It never exposes cards in opponents' hands or unpermitted library cards.

#### 2. Automatic Payment (`Preme.PaymentPlanner` & Prompt Answers)

The full `Preme.PaymentPlanner` API (`plan/3`, `plan_and_verify/3`, `can_pay?/3`, `execute_plan/4`, `max_payable_x/4`, `step_details`, and `{:unsure, :set_aside_sources}`) is specified in §23.3.

- `opts` for `PaymentPlanner.plan/3` / `plan_and_verify/3`:
  - `sources: :auto | :lands_only | :all_sources` (default `:auto`)
  - `mode: :optimal | :witness` (default `:optimal`; `:witness` stops at the first feasible combination using max-flow for `LegalActions`)
  - `probes: probe_catalog()` (optional shared catalog from a real payment window)
  - `source_filter` optionally restricts the inventory by object, effective characteristics and ability at every activation, including nested payments.
  - `fixed_helpers` specifies the exact list of `{keyword, object_id}` payments under any source policy. An empty list forbids helpers. Only `:all_sources` selects helpers when this option is omitted. Before flow, the planner subtracts the named contributions and reserves those objects. For convoke it tries matching colors and generic mana. The helper solver uses `prefer_pool` to prioritize mana usable when payment began.
  - `search_budget: non_neg_integer()` (default 128 interaction attempts)
  - `x_value: non_neg_integer()` (optional; required for `:pay_optional_cost` prompts with `has_x?: true`)
  - `snapshot: Layers.snapshot()` (optional precomputed layer snapshot)
- **Payment prompt answers in `Engine.handle_action/3,4`:**
  - On `:pay_mana` (spells, non-mana activated abilities, and mana abilities with a mana cost) and `:pay_optional_cost` (`has_x?: false`, including Ward and `"you may pay"`):
    - `:auto_pay` (and `{:auto_pay, :auto}`): asks the engine to run `PaymentPlanner.plan_and_verify(state, player_id, sources: :auto)` against the continuation's actual mana cost, spend context, `mana_of_any_type?` status, and CR 605.3c locks, reusing the verified post-payment result directly (with all real `TapPermanent`, `ActivateAbility`, `AddMana`, and `SpendMana` events in order) without executing the plan a second time.
    - `{:auto_pay, :lands_only}`: identical, restricted to `:lands_only` (used by the oracle adapter for steps omitting `pay`).
    - On `:pay_optional_cost` with `has_x?: true`: `{:auto_pay_x, x_val}` (uses `:auto`) and `{:auto_pay_x, x_val, :lands_only}` (uses `:lands_only`).
    - On `:pay_optional_cost` with `has_x?: false`, `true` continues to mean `:auto_pay` (spending pool first, then safe `:auto` sources if needed; when mana is already in the pool, zero sources are tapped).
  - **Existing and unit-addressed payment answers:**
    - `%{pay: allocation}` (with optional `tags: [...]`) spends **only** from `player.mana_pool` and never activates any mana ability (so `pay: []` in a scenario still spends only the pool). `allocation` accepts plain `mana_type()` keys (`%{W: 1, G: 1}`), 2-tuple `{mana_type(), restriction | nil}` keys (`%{{:W, restriction} => 1, {:W, nil} => 1}`), and 3-tuple `{mana_type(), restriction | nil, snow?}` unit-class keys (`%{{:W, restriction, true} => 1, {:W, nil, false} => 1}`) so the player or planner can choose exactly which restricted/unrestricted and snow/non-snow pool mana to spend (CR 106.6, CR 107.4h, CR 118.3a, CR 601.2h); `D1Solver` emits 3-tuple `{type, restriction | nil, snow?}` keys in `plan.unit_allocation` and `step_detail.inner_pay`, and `Events.SpendMana` records the normalized plain `allocation` alongside optional `prefer_units`.
    - `{:pay_x, x_val, allocation}` spends only from `player.mana_pool`.
    - Manual `{:activate_mana_ability, oid, ab_id}` / `{:activate_ability, oid, ab_id}` followed by `%{pay: allocation}` works unchanged.
    - `:cancel` on `:pay_mana` performs CR 734.1 rollback; `false` / `:decline` on `:pay_optional_cost` declines.
  - An invalid prompt or a proved failure returns an error. Unresolved interactions and verification failures return `{:error, {:unsure, reason}}`. All automatic payment handlers use `PaymentPlanner.auto_pay/3`. It returns the verified result directly, translates `:cannot_pay` to `:insufficient_mana` and preserves uncertainty. Failed planning leaves the original prompt, state and events intact.

#### 3. Per-Viewer Event Filtering (`Preme.Projection.filter_events/4`)

```elixir
# Preme.Projection

@type viewer :: Player.id() | :spectator

@type card_ref :: %{
        object_id: GameObject.object_id() | nil,
        name: String.t()
      }

@type target_ref ::
        %{kind: :object, object_id: GameObject.object_id() | nil, name: String.t() | nil}
        | %{kind: :player, player_id: Player.id()}

@type filtered_event :: %{required(:type) => atom(), optional(atom()) => term()}

@spec filter_events([Events.event()], GameState.t(), GameState.t(), viewer()) ::
        [filtered_event()]
```

- Pure function taking the raw event list returned by one `Engine.handle_action/3,4` (or `Engine.new_game/1` / `Engine.begin_game/1`) call along with `before_state`, `after_state`, and `viewer` (`player_id` or `:spectator`).
- Returns a list of plain maps (`%{type: atom(), ...}`) with **zero structs** and **zero internal IDs** (`entity_id`, `source_entity_id`, `from_entity_id`, `aura_entity_id`, `lki_snapshot`, `stack_data`, `definition_id`, `continuation` never appear anywhere in the output).

---

### 23.2 How Legal Actions Agree with `handle_action`

The driver enumerates permissions and effective abilities for the player and starts each candidate through the engine on a private immutable branch. It follows announcement prompts until commitment, including the return to the original outer payment prompt after a nested mana ability. It never commits that branch to the game.

`PaymentPlanner.Result` distinguishes a witness, a scoped rejection and an unknown. A witness ends the search. An unknown survives later failures. Each candidate action has one allowance of 96 choices shared across announcement answers, interaction search and post-payment answers. The driver limits depth to 32. Exhaustion leaves uncertainty only if an alternative remains to be tried. A flow rejection, a supply proof or an empty set of alternatives stays conclusive at zero budget.

- Target preferences order the candidates. Targeting lazily constructs combinations of each permitted cardinality, enforcing a common zone or distinct controllers while choosing each member. The engine checks cross-slot constraints. Mode choices include repetition when permitted.
- A proven shortage can end a target or mode loop for an activated ability with fixed mana cost or a spell whose modifiers and self reductions do not read targets. With additional non-mana costs, the driver requires an independent proof that mana supply is short. Other failures stay local to the attempted answer.
- Finite X ranges are tried lazily. For an unbounded prompt the driver tries the minimum, relevant visible mana values and their neighbors, division minima and thresholds from cost modifiers and mana spending restrictions. Only target filters that reference X contribute visible mana values. Division by X contributes the minimum number of targets. The driver walks reachable production operations, including conditional, optional and bound effects. An unsupported effect or dynamic reduction can leave a negative search unresolved. Each trial follows Stack through substitution, alternative cost reductions, cycling and final cost locking (CR 601.2b–f). The driver never excludes a play based on an estimated mana ceiling.
- At a payment prompt the planner calls back into the announcement driver after successful explicit payment. A failed later cost allows further payments. The callback and source catalog exist only for this query.

### 23.3 Payment Planner

`Prompt.PaymentSpec` reads the actual continuation. The mana demand stays locked under CR 601.2f. After each activation the planner refreshes available mana, spending permissions, helper keywords, life, locks, self-tap and self-leave exclusions, counters and conflicts with remaining costs. The engine checks life on payment under CR 119.4. Optional prompts describe current non-mana availability. When mana abilities are permitted, the oracle consults all-source feasibility before inferring a mandatory decline.

#### 1. Public API

```elixir
# Preme.PaymentPlanner

@type source_policy :: :auto | :lands_only | :all_sources
@type solve_mode :: :optimal | :witness
@type activation :: {GameObject.object_id(), term(), ManaCost.mana_type() | [ManaCost.mana_type()] | nil}

@type step_detail :: %{
        optional(:answers) => [term()],
        optional(:inner_pay) => ManaPool.payment_allocation() | nil,
        optional(:inner_tags) => [term()] | nil,
        optional(:hybrid_choice) => ManaCost.normalized() | nil
      }

@type plan :: %{
        optional(:convoke) => [integer()],
        optional(:improvise) => [integer()],
        optional(:delve) => [integer()],
        optional(:unit_allocation) => ManaPool.unit_allocation(),
        optional(:tags) => [term()],
        activations: [activation()],
        allocation: ManaPool.allocation(),
        step_details: [step_detail()]
      }

@type unsure_reason :: :set_aside_sources | :verification_failed

@type plan_error ::
        :no_pending_payment
        | :wrong_prompt_player
        | :cannot_pay
        | {:unsure, unsure_reason()}
        | term()

@spec probe_sources(GameState.t(), Player.id(), keyword()) :: probe_catalog()
@spec probe_missing(probe_catalog(), GameState.t(), Player.id(), keyword()) :: probe_catalog()
@spec probes_complete_for_state?(probe_catalog(), GameState.t(), Player.id(), keyword()) ::
        boolean()
@spec plan(GameState.t(), Player.id(), keyword()) :: {:ok, plan()} | {:error, plan_error()}
@spec plan_and_verify(GameState.t(), Player.id(), keyword()) ::
        {:ok, plan(), term()} | {:error, plan_error()}
@spec can_pay?(GameState.t(), Player.id(), keyword()) :: boolean()
@spec execute_plan(GameState.t(), Player.id(), plan(), [term()]) ::
        {:ok, GameState.t(), [term()]} | {:error, term()}
@spec max_payable_x(
        GameState.t(),
        Player.id(),
        ManaCost.t() | (non_neg_integer() -> ManaCost.t()),
        keyword()
      ) ::
        {:ok, non_neg_integer(), %{exact?: boolean()}}
        | {:error, :cannot_pay | {:unsure, unsure_reason()}}
@spec prepend_events([term()], term()) :: term()
```

`plan/3` drops the verified engine result returned by `plan_and_verify/3`. `execute_plan/4` replays activations only, using the parallel `step_details` for ordered inner answers or exact filter payments. The final explicit answer uses the unit allocation when available and includes selected helpers. With tagged mana in the live pool, the plan also carries `tags`. Replay that preference in the payment map, including inside `:pay_x`. The planner checks the delayed trigger's spell predicate after activations and prefers matching triggers and applicable on-spend effects. An empty preference lets an untagged unit pay first and still permits a tagged unit when needed (CR 106.6). Manual answers without a tag preference keep their usual order. `can_pay?/3` defaults to `:all_sources` and returns true for a witness or uncertainty under the requested policy.

#### 2. Discovery and automatic safety

The planner first looks for a pool-only solution and submits it if found. Success requires no source discovery. Otherwise `Prober` reconciles a player-specific catalog keyed by object and effective ability ID in supported zones. It checks the current key set, object, effective characteristics, definition, activation history and shared dependency values. Ordinary battlefield conditions can reuse observations across unrelated hand-to-stack movements. General dependencies use a broader state comparison. A locked entry may remain pending until the lock expires (CR 605.3c). Measured siblings remain available. Completeness describes freshness, including unresolved entries.

Stack checks eligibility. The VM describes supported pure self-tap production using its mana calculations, including restrictions and snow. Other sources run in a real payment window. Failed branches, incomplete object assignments and zero output may still require search. Tap as an effect alone gives no evidence of single use. The final tap state determines whether a source remains available for a later tap cost. An activation that can change the inventory of effective abilities leaves a flow shortage unresolved even when the catalog contains only one source.

`:auto` admits battlefield self-tap costs with no extra costs or side effects. The planner checks actual events again during verification. A trigger queued by the source itself, identified by object or entity, excludes automatic use. An external queued trigger alone is allowed. If probing a potentially eligible tap stops early, the planner cannot use that tap automatically or infer a shortage from its absence. `:lands_only` further requires a land. `:all_sources` permits manual choices and helpers. Flow can propose fixed tap production accompanied by life changes or damage for manual payment. Verification applies the actual events and checks remaining costs.

#### 3. D1 Plain Flow Graph (`Preme.PaymentPlanner.D1Solver`)

Before building the graph for a pending payment `(cost, spend_context, any_type?, locked_abilities)`:
- Probes are filtered to live `state.objects`, live `object_costs` candidates, outside `locked_abilities` (CR 605.3c; `Prompt.ActionFacts.locked_abilities/1` is the one reader of a prompt's locks, for the catalog too, which marks a locked ability as pending and measures it again later), admitted by `policy`, and excluding impossible `:self` action conflicts (outcomes tapping or leaving `src_oid` when the action itself requires `src_oid` untapped or on battlefield).
- D1 uses single-use, self-contained outcomes compatible with the remaining costs. A direct subset can still propose a witness when the permanent has more complex abilities. Unrepresented alternatives and unstable dependencies prevent a flow shortage alone from proving rejection.
  1. **Single-use 1-mana direct source (`U_p`):** `mana_cost == nil`, every outcome has `total_yield == 1`, and either `oid` has one admitted ability or all share `taps_self? == true` or all share `leaves_self? == true`.
  2. **Single-use fixed-bundle direct source (`B_p`):** `mana_cost == nil`, one admitted ability, one outcome with `total_yield >= 2`.
  3. **Single-use choice of bundles (`:bundle_choice`):** `mana_cost == nil` for every outcome, at least one outcome has `total_yield >= 2`, and outcomes exclude each other (one ability, or all share `taps_self?`, or all share `leaves_self?`). Before combination enumeration, each `:bundle_choice` source records its source flexibility `flex(p)` (distinct mana types across **all** admitted outcomes, invariant under pruning) and collapses outcomes that are policy-equivalent: same `total_yield`, `independent_colors`, `outcome_flex`, `non_auto_outcome_tier`, tag presence (`ManaPool.tags(mana_added) != []`), and canonical `(canon_type, restricted?, snow?, outer_usable?, filter_mask, count)` multiset (derived from `ManaPool.unit_class_counts/1`, with `filter_mask` checking `not f.requires_snow_input? or snow?` alongside `accepted_types` and `ManaPool.restriction_allows?/2`), where `canon_type` keeps `:C` distinct from unnamed colors (`:C -> :C`, named cost types including both halves of hybrids and `{2/c}` colors -> `type`, all other colors -> `:other_color`) so collapsing never conflates colorless `{C}` with colored mana (which differ in unit spend cost below). Let $N_{\text{choice}} = \prod_c r_c$ be the product of pruned outcome counts across `:bundle_choice` sources. Beyond 64 combinations the solver switches to a lazy stream of grouped choices. If a single group is interchangeable, a required color with only one possible outcome can force copies of that outcome even after allowing for all other supply.
  4. **Single-use 1-for-1 filter (`F_j`):** one admitted ability, `mana_value(mana_cost) == 1`, every outcome has `total_yield == 1`.

An independent choice of N colors uses a single capacity-N supply with outgoing color edges. Extraction fills unused positions deterministically and replays the complete choice list. A same-color bundle must choose one color for the whole activation. Large products group interchangeable sources and enumerate outcome counts lazily, using at most one activated bundle per demand unit in each group. The planner scans at most 4096 grouped combinations. Before solving a combination it checks named colors against the chosen yields, allowing flexible mana and the pool to cover any color. Filters and as-though spending disable this color check. At most 64 surviving grouped combinations go to flow. If either limit truncates coverage and no witness succeeds, the planner reports uncertainty and stops the action search.

**Stable source identity across branches and subsets:** All admitted D1 sources `S` (before any active-bundle subset omission) are sorted once by ascending `oid`, assigning each source `p ∈ S` a fixed 0-based `oid_rank(p) ∈ 0..(|S| - 1)` and source flexibility `flex(p) ∈ 1..6` (number of distinct mana types in `:W, :U, :B, :R, :G, :C` producible across all admitted outcomes of `p`). Every `{:hybrid_2, c}` branch, `:bundle_choice` combination, and active-bundle subset reuses the same `oid_rank(p)` and `flex(p)` so policy costs are directly comparable everywhere.

**`{:hybrid_2, c}` branch expansion:** Because `{2/c}` has variable mana demand (`1` for `{c}` vs. `2` for `{2}`), `D1Solver` expands `{:hybrid_2, c}` symbols via `ManaCost.expand_hybrid_2_costs/1` into concrete non-`hybrid_2` cost branches (leaving two-color `{:hybrid, a, b}` symbols native to the flow graph), ordered by ascending `ManaCost.mana_value/1`.

**Unit classes and usability edges:** Pool mana and every D1 outcome's `mana_added` are partitioned by `ManaPool.unit_class_counts/1` into deterministic 3-tuple `{{type, restriction | nil, snow?}, count}` classes (CR 106.6, CR 107.4h), while `ManaPool.restriction_counts/1` returns 2-tuple `{{type, restriction | nil}, count}` aggregates when snow status is not needed (such as `flex` and `outcome_unrestricted`). Each mana unit class `(type, restriction, snow?)` is tested via `ManaPool.restriction_allows?(restriction, ctx)` for `S_outer` (adding an edge to `M_outer(type, snow?)` **iff** allowed) and for each filter `S_{F_j}` (adding an edge to `F_j_in` **iff** `not f.requires_snow_input? or snow?`, `type ∈ f.accepted_types`, and `ManaPool.restriction_allows?(restriction, S_{F_j})`).

**Vertices and capacities (`G = (V, E, cap, w)` with `S` and `T`) for a concrete non-`hybrid_2` branch `cost'` (`R = mana_value(cost')`, `S_need = cost'[:S] || 0`):**
1. **Pool (`P_{t,r,s}`):** Each pool class splits into units earning a bonus, ordinary units and units whose bonus would go unused. Matching units have zero supply cost. Ordinary units cost `@ordinary_unit_weight` if a matching bonus exists and zero otherwise. Unused bonuses cost `@unused_bonus_weight`. Destination edges charge `unit_spend_cost(t, r, s)`. Routing a matching unit into a filter adds `@tagged_filter_weight` since that payment would miss the spell bonus.
2. **Single-mana (`U_p`):** `S -> U_p` (`cap = 1`, `cost = perm_tier(p) + flex(p)·W_flex + 1·W_yield + oid_rank(p)·W_oid + made_mana_cost`, the last being `@made_mana_weight` when the pool held any mana and 0 otherwise); per-outcome edges to `M_outer(t, s)` and compatible `F_j_in` (`cap = 1`, deduplicated per `{dest, type, snow?}` keeping the minimum edge cost, carrying `non_auto_outcome_tier(o) + outcome_unrestricted(o)·W_unres + tagged_filter_cost(o, dest) + unit_spend_cost(t, r, s)`).
3. **Fixed-bundle (`B_p`, including chosen `:bundle_choice` outcomes):** Per `(type, restriction, snow?)` group node `B_{p,t,r,s}` with `S -> B_{p,t,r,s}` (`cap = q_i`) and edges to `M_outer(t, s)` and compatible `F_j_in` (`cap = q_i`, `cost = tagged_filter_cost(o, dest) + unit_spend_cost(t, r, s)`).
   - **In feasibility/witness mode (`max_flow`):** Every bundle is present in the graph; any positive flow activates `B_p` once.
   - **In exact `:optimal` mode ($N_{\text{exact}} \le 64$):** Only bundles in the currently enumerated active set `S_active` are present in `G`, with `cost = made_mana_cost` on `S -> B_{p,t,r,s}`; each active bundle's fixed activation charge `bundle_fixed_cost(B_p)` is added **once outside the flow**.
   - **In fallback mode** every bundle is available with its fixed cost charged per unit in the graph (followed by a single re-solve with already-used bundles at `cost = 0` when any activated bundle has leftover capacity, keeping the lower true `policy_cost`).
4. **1-for-1 filters (`F_j_in -> F_j_out`, `cap = 1`):** `F_j_in -> F_j_out` carries `@tier_filter + flex(f)·W_flex + 1·W_yield + oid_rank(f)·W_oid`. Incoming edges arrive from matching pool, direct sources, and other filters (matching `accepted_types`, `requires_snow_input?`, and `restriction_allows?`); outgoing edges go to `M_outer(t, s)` and other compatible `F_k_in` (`k != j`, `cap = 1`, deduplicated per `{dest, type, snow?}` keeping minimum cost, carrying `non_auto_outcome_tier(o) + outcome_unrestricted(o)·W_unres + tagged_filter_cost(o, dest) + unit_spend_cost(t, r, s)`).
5. **Outer hubs (`M_outer(t, snow?)`) and Demands (`D_k -> T`, `cost = 0`):** Every mana type `t` has two outer hubs, `M_outer(t, false)` (non-snow) and `M_outer(t, true)` (snow, CR 107.4h). When `any_type? == true` (CR 118.14 / CR 107.4h), non-snow demand collapses to `D(:generic)` of capacity `R - S_need` (fed by both `M_outer(t, false)` and `M_outer(t, true)` for all `t`), while any `{S}` demand (`S_need > 0`) is strictly preserved as `D(:S)` fed **only** by `M_outer(t, true)`. When `any_type? == false`: `D(t)` (fed by `M_outer(t, false)` and `M_outer(t, true)`), native hybrid `D({:hybrid, a, b})` (CR 107.4e, fed by both snow and non-snow hubs of `a` and `b`), `D(:S)` (fed **only** by `M_outer(t, true)` for all `t`), and `D(:generic)` (fed by all `M_outer(t, false)` and `M_outer(t, true)`).

#### 4. Flow Algorithms, Plan Policy Cost & Policy Tiers (`Preme.PaymentPlanner.Flow`, `D1Solver`)

##### Plan Policy Cost (Function of the Plan Alone)

Let `P` be any valid D1 payment plan for `(pool, S, cost, spend_context, any_type?)`: a chosen `{2/X}` concrete branch `cost'` (demand `R`), a set of activated permanents `A ⊆ S` with chosen probed outcome `o_p` for each `p ∈ A`, and an acyclic routing of spent mana units paying `cost'` (`U_outer`, size `R`, extracted as 3-tuple `{type, restriction | nil, snow?}` counts in `plan.unit_allocation`) and each active filter `f ∈ A`'s `{1}` / `{S}` input cost (`u_in(f)`, extracted as 3-tuple `step_detail.inner_pay`, recording `tagged_in?(f)` when the feeding unit carried a matching pool bonus or came from a source outcome with `ManaPool.tags(o.mana_added) != []`). Any units in `pool ⊎ ⊎_{p ∈ A} mana_added(o_p)` not spent into a filter or `U_outer` remain floating in the player's mana pool (CR 106.4).

Let `U_spent = U_outer ⊎ {u_in(f) : f ∈ A, f.kind == :filter}` be the multiset of all mana units spent by `P`. For each mana unit `u = (type, restriction | nil, snow?)`, define its 8-valued `unit_spend_cost(type, restriction, snow?)`:
- restricted colorless: non-snow `10`, snow `11`; restricted colored: non-snow `12`, snow `13` (`10, 11, 12, 13`)
- unrestricted colorless: non-snow `100`, snow `101`; unrestricted colored: non-snow `102`, snow `103` (`100, 101, 102, 103`)

For fixed `A` and `{o_p}`, `pool ⊎ ⊎_{p ∈ A} mana_added(o_p)` is fixed, so every unit is either spent or left floating; minimizing `Σ_{u ∈ U_spent} unit_spend_cost(u)` is algebraically equivalent to maximizing the value of mana left floating (retaining unrestricted mana over restricted mana, colored mana over colorless `{C}`, and snow mana over non-snow mana), while across `{2/X}` branches it also prefers spending fewer mana units (`13 < 20`, `103 < 200`, leaving more mana floating).

Define `outcome_unrestricted(o)` as `0` if every mana unit in `o.mana_added` carries a non-nil restriction, and `1` if at least one unit is unrestricted. Define `non_auto_outcome_tier(o)` as `@tier_sacrifice` if `o.leaves_self?`, `@tier_counter` if `not o.leaves_self? and o.removes_self_counters?`, and `0` otherwise. Define `perm_tier(p)` as `@tier_filter` for `:filter`, `@tier_creature` for non-filter creatures (including animated land creatures), `@tier_artifact` for non-filter non-land non-creatures, and `@tier_land` for non-filter non-creature lands. Define `tagged_filter_cost(o, dest)` as `@tagged_filter_weight` (`10^11`) when `dest` is a filter input `F_j_in` and `ManaPool.tags(o.mana_added) != []`, and `0` otherwise.

The **policy cost** `policy_cost(P)` is the exact lexicographic tuple (encoded as an exact non-negative arbitrary-precision integer sum whose radices strictly separate every level so no lower level can ever overflow into a higher level):

| Priority | Component | Charged on plan `P` (once per activated permanent, or per spent unit) | Integer weight |
| --- | --- | --- | --- |
| 1 | Self-sacrifice activations | `count(p ∈ A : o_p.leaves_self?)` | `10^60` (`@tier_sacrifice`) |
| 2 | Counter-removal activations | `count(p ∈ A : not o_p.leaves_self? and o_p.removes_self_counters?)` | `10^56` (`@tier_counter`) |
| 3 | 1-for-1 filter activations | `count(p ∈ A : p.kind == :filter)` | `10^52` (`@tier_filter`) |
| 4 | Creature activations | `count(p ∈ A : p.kind != :filter and p.creature?)` | `10^48` (`@tier_creature`) |
| 5 | Artifact / other activations | `count(p ∈ A : p.kind != :filter and not p.creature? and not p.land?)` | `10^44` (`@tier_artifact`) |
| 6 | Non-creature land activations | `count(p ∈ A : p.kind != :filter and not p.creature? and p.land?)` | `10^40` (`@tier_land`) |
| 7 | Restricted before unrestricted | `Σ_{p ∈ A} outcome_unrestricted(o_p)` | `10^36` (`@unrestricted_weight`) |
| 8 | Fewer colors (`flex`) | `Σ_{p ∈ A} flex(p)` | `10^32` (`@flex_weight`) |
| 9 | Smaller yield | `Σ_{p ∈ A} o_p.total_yield` | `10^26` (`@yield_weight`) |
| 10 | Ascending OID | `Σ_{p ∈ A} oid_rank(p)` | `10^20` (`@oid_weight`) |
| 11 | Pool mana before newly made mana | Units of the final payment made by `A`, when the pool held any mana (else 0) | `10^15` (`@made_mana_weight`) |
| 12 | Avoid tagged mana into filters | `count(f ∈ A, f.kind == :filter : tagged_in?(f))` | `10^11` (`@tagged_filter_weight`) |
| 13 | Preserve pool units with an inapplicable bonus | Number of such units used | `10^7` (`@unused_bonus_weight`) |
| 14 | Prefer applicable pool bonuses | Ordinary pool units spent when a matching bonus exists | `10^5` (`@ordinary_unit_weight`) |
| 15 | Spent mana / floating mana (CR 106.4) | `Σ_{u ∈ U_spent} unit_spend_cost(u)` | `1` |

Key invariants of `policy_cost(P)`:
- **The permanents are chosen first (levels 1–10), then where the mana comes from (level 11).** `SCENARIOS.md` (`cast`) has mana already in the pool spent first. It does not ask for a permanent to be used so that it can be: with `{G}` floating, a Plains alone pays `{W}`, and no filter turns the `{G}` into `{W}`. The charge stands on the supply edges of direct sources, so it follows a unit's origin through filters. It counts the mana made, not the pool mana left, so that `{2/W}` paid with one new `{W}` is not worse than `{2}` paid with that `{W}` and a floating `{G}`. With an empty pool there is nothing to prefer, and the level is 0. A verified pool-only payment uses no permanent and ends planning immediately.
- **Once-per-activation charge:** Every permanent `p ∈ A` — including fixed bundles (`B_p`) and `:bundle_choice` sources — pays its tier, `non_auto_outcome_tier`, `outcome_unrestricted`, `flex(p)`, `o_p.total_yield`, and `oid_rank(p)` **exactly once**, regardless of how many mana units are drawn from it.
- **No outcome or group index in policy cost:** Neither `o_idx` nor `g_idx` enters `policy_cost(P)` or any graph edge weight. Ascending `oid_rank` strictly dominates routing and spent-unit tie-breaks, and `:bundle_choice` pruning preserves both `flex(p)` and `oid_rank(p)` so pruning never alters which of two equal permanents is chosen.

##### Solving Algorithms

- Edmonds–Karp max-flow checks feasibility for each expanded combination without enumerating active subsets. The low-level boolean API can exhaust the full stream. The bounded planner marks a truncated product as unresolved if no verified witness has been found. Witness mode extracts a plan from the flow, with min-cost flow available to break a filter cycle.
- **Policy-optimal payment (`:auto_pay` / `mode: :optimal`):**
  - **Why fixed-charge enumeration is required:** A once-per-activation charge on a multi-mana bundle (`total_yield >= 2`) is a fixed charge, which per-unit edge costs cannot express. Therefore, the Successive Shortest Path Theorem (`Flow.min_cost_max_flow/4` with Johnson potentials and Dijkstra) guarantees a globally minimum-cost integral plan **only once the `{2/X}` branch and the set of activated bundles (and `:bundle_choice` outcomes) are fixed**.
  - **Unified bundle-activation enumeration (cap = 64):** Each fixed `:bundle` has `2` states (`:inactive` or active) and each `:bundle_choice` with `r_c` pruned outcomes has `r_c + 1` states (`:inactive` or one of its `r_c` pruned outcomes, avoiding duplicate `:inactive` combinations). Total states:
    $$N_{\text{exact}} = 2^{|\text{fixed bundles}|} \times \prod_{c} (r_c + 1)$$
    When $N_{\text{choice}} \le 64$ and $N_{\text{exact}} \le 64$:
    1. For each state `S_active`, compute `fixed_cost(S_active) = Σ_{b ∈ S_active} bundle_fixed_cost(b)` where `bundle_fixed_cost(b) = perm_tier(b) + non_auto_outcome_tier(b.outcome) + outcome_unrestricted(b.outcome)·W_unres + flex(b)·W_flex + b.outcome.total_yield·W_yield + oid_rank(b)·W_oid`.
    2. Build the flow graph with only `S_active` bundles (no activation charge on the supply edges; `unit_spend_cost` + `tagged_filter_cost` on outgoing edges) alongside pool, `:single`, and `:filter` nodes. For any flow `f` of value `R` that uses every bundle in `S_active`, `fixed_cost(S_active) + flow_cost(f) == policy_cost(plan)` identically (and if any bundle in `S_active` has 0 outgoing flow, the smaller subset `S_used ⊂ S_active` is also enumerated with strictly lower `fixed_cost`, so `S_active` can never be optimal).
    3. Branch-and-bound skips states whose total supply cannot meet demand. The pruning bound is the state's fixed cost plus the least that its mana can cost. States are visited by ascending fixed cost, so the first one that cannot beat the best plan ends the branch.
    4. Compare concrete hybrid branches by the same policy cost. Ranked retries discard unused active bundles and deduplicate extracted plans before ordering them.
  - Above 64 fixed-charge states, per-unit bundle pricing guides optimization. Feasibility still includes the sources. A verified fallback payment need not be globally policy-optimal, so the search stops 64 attempts (`@fallback_attempts`) after the first valid plan. An attempt is one combination on one `{2/X}` branch, and every branch is tried on a combination before the next. The scan and solve limits above apply even when no plan succeeds. A truncated search consumes the remaining action budget. Executable fallback plans go through the same deletion and replay checks as searched plans.

#### 5. Interaction search and verification

D1 schedules filter inputs in dependency order. For searched filters with bonuses in the pool, search tries the flow solver’s preferred input first and retains the other allocations. When the outer payment resumes, executable plans price the remaining bonuses again. The planner executes each proposal and submits its explicit answer through the engine, retaining the resulting state and ordered events. A failed proposal excludes that attempt only.

`PaymentPlanner.Search` explores real activations, repeat uses, object assignments, choices and alternative orders on immutable branches. At each return to the outer prompt it refreshes facts and retries flow. It remembers visited states and locks and limits activation depth to 32 and inner answers to 16. Ordered replay includes further mana activations during an inner payment. Unsupported continuations, incomplete exploration and exhausted budgets can yield uncertainty. `Result.alternatives/3` passes the remaining work and visited states between branches. Search prioritizes sources and color choices that supply colors still needed by the outer payment. It tries tap-limited producers before repeatable consumers competing for the same cards. When the leading choice needs a nested payment it moves a currently payable input ahead of it, retaining the nested order as an alternative. It tries distinct sacrifice and discard candidates first and keeps individual identities as fallbacks. Before returning an executable searched plan, the planner removes one activation and its answers at a time and replays from the original window. Replay reallocates mana from the remaining pool when possible. A successful deletion replaces the plan, resulting state and events. Feasibility queries for legal actions and `can_pay?/3` end after engine verification and the requested continuation. They return no plan and skip the deletion trials.

For `:all_sources`, disjoint convoke, improvise and delve assignments come from the current battlefield and graveyard. `CostSolver.solve_pool_with_helpers/6` proposes payments. Only actual proposals consume verification attempts. For fixed helpers, flow tries up to 64 distinct residual costs at each step of helper assignment. The pool solver can still check the full assignment after activations. The supply bound counts only named helpers when a list is fixed. Stack validates creature colors, generic-only contributions and resource use. Automatic policies never volunteer these helpers. `Capacity` bounds production by available taps, one-shot departures and groups of identical sacrifice or discard demands. A card spent individually counts once at its largest yield across all its uses, including its own ability. A tap consuming such a card contributes at most the excess over the least valuable eligible card. The bound allows all possible colors and subtracts required input mana only from total production. It ignores competition between different multi-card groups. The bound requires known production and a stable inventory. In particular, a linked exile can return immediately when its source leaves (CR 610.3). Tokens, untaps, changes in control or abilities and new delve candidates can also invalidate the bound.

Even nested filters need a first completed activation. Search checks whether any activation can meet its initial mana demand from the live pool, including restrictions and snow. If one can, all possible starting orders remain available. If none can, only payments without further activations remain.

For a failed plan, `Resources` rechecks non-mana costs under the spell, activation, optional payment or special action rules. When only pure mana taps remain, it can reject a failed joint payment even for costs outside the resource groups. Predicates that look for tapped objects need separate consideration. Otherwise it checks individual groups. If a resource is short, it tries producers that could change that resource and keeps possible enablers for dependent sources. A confirmed shortage preserves the engine’s original error. Exhaustive rejection or a proved shortage yields a definite failure.

#### 6. X bounds

`max_payable_x/4` describes mana feasibility for the supplied cost. It validates shared probes and applies live source constraints. At a spell’s `:choose_x` prompt it reads the same spending permissions and helper keywords as at payment. Helpers outside flow leave an all-source bound inexact or uncertain unless a hard maximum is reached. Direct costs and callback results use `ManaCost.normalize/1`, including nil. A constant cost uses zero by convention unless a maximum is supplied. Static X uses a supply bound and binary search when feasibility is monotone. For a spell with X and restricted mana, the planner tries values in descending order and recomputes the spell’s mana value from the printed cost at each trial (CR 106.6, 202.3e). Arbitrary callbacks with a finite maximum are tried in descending order, so holes are allowed. A limited scan of an unbounded callback cannot establish a maximum. A life cost of 0 can be paid at any life total (CR 119.4b). An inexact answer must never be used to exclude a larger announcement.

#### 7. Work bounds

Flow runs on compact mana classes and source capacities. Discovery shares snapshot dependencies across a query. Each payment still requires validation and each accepted plan requires engine replay. Interacting activations, bundle outcomes, helpers and announcements can grow exponentially. The driver threads unused work back to the next alternative. A cutoff preserves uncertainty.

### 23.4 Filtered Events & Shapes (`Preme.Projection.filter_events/4`)

To build a followable game log while leaking zero hidden cards and zero internal IDs, `Projection.filter_events(events, before_state, after_state, viewer)` steps **chronologically** through `events` (CR 400.7, CR 401.2, CR 701.24a, D13; extended in Batch I, §24.11):
- `ceased_oids`: precomputed set of every `object_id` removed by `%Events.CeaseToExist{object_id: oid}` in `events` (CR 111.7 / 704.5d tokens off `:battlefield`, CR 704.5e / 707.10a spell copies off `:stack`, CR 608.2n / 701.6a stack abilities and countered spell copies, CR 800.4a departing players' objects). A `MoveZone` destination `new_object_id` in `ceased_oids` does not survive to `after_state` and is never emitted as `new_object_id` or admitted to `transient_before_oids` / `allowed_oids`.
- `before_visible_oids`: initialized from every `object_id` visible to `viewer` in `Projection.for_player(before_state, viewer)` (public zones, `viewer`'s own hand, visible library tops, and objects in `pending_prompt.options` and `pending_prompt.source` — including CR 400.6 entering-battlefield objects exposed on non-acting waiting prompts, §24.8.1).
- `after_public_oids`: every live `object_id` visible to `viewer` in `Projection.for_player(after_state, viewer)` whose live zone is directly visible to `viewer` (public zones, `viewer`'s own hand, and objects publicly entering `:battlefield` under CR 400.6; non-live LKI IDs from `after_state.pending_prompt` are never admitted to `after_public_oids`). Hidden-zone `object_id`s visible only in `after_state.pending_prompt` that already existed in `before_state.objects` (e.g., library cards exposed by a trailing `:scry`/`:surveil`/`:search_library` prompt or opponent-hand cards in a trailing `looked_hand`/`revealed_hand` prompt) are held aside in `after_hidden_by_eid` and only enter `shown_after_oids` chronologically when an authorized `%Events.CardsShown{}` exposes their `entity_id` (post-move `library.top` OIDs are never indexed into `after_hidden_by_eid`, so pre-shuffle `:cards_shown` can never leak a post-shuffle library OID).
- `transient_before_oids` (objects visible **before** the current event): starts empty and is updated **after** each event executes (in `advance_ctx_after`) with OIDs created in visible zones (`CreateToken`, `CreateSpellCopy`, `CreateEmblem`, `PutAbilityOnStack`, `TriggerStacked`) or landed in a viewer-visible zone via `MoveZone` when `new_object_id not in ceased_oids` (so multi-hop moves such as Flicker `battlefield -> exile -> battlefield` chain `prev -> mid` then `mid -> new`, while a hidden intermediate hop breaks the chain; `CastSpell`, `ActivateAbility`, `DrawCard`, and unmoved `PlayLand` do not add to `transient_before_oids`, relying on their preceding `MoveZone` or `PutAbilityOnStack`). At each event `ev`, `prev_allowed_oids = before_visible_oids ∪ transient_before_oids` (never containing `after_public_oids` or `ev`'s own `new_object_id` when `from != to`), while `ctx.allowed_oids` during `filter_one(ev, ctx)` also includes `current_event_created_oids(ev)` (and `visible_new_oid` for `MoveZone`) so objects created and removed later in the same transition still emit their creation OID.
- `visible_new_oid(ctx, to_zone, new_oid)` (destination ID visible **after** a `MoveZone`): returns `new_oid` **iff** `is_integer(new_oid)`, `new_oid not in ceased_oids`, and `zone_visible_to?(to_zone, viewer)`; otherwise `nil` (so hidden destinations — opponent hands, all libraries — and same-transition ceased tokens/copies always produce `new_object_id: nil`).
- `shown_eids` and `authorized_eids`: updated chronologically as events are processed:
  - `authorized_eids` starts from the `entity_id`s of `before_visible_oids` and grows chronologically as events expose cards (authorized `%Events.CardsShown{}`, visible-zone `%Events.MoveZone{}`, viewer's `%Events.DrawCard{}`, non-library/non-shuffled `%Events.DiscardCard{}`, `%Events.PlayLand{}`, `%Events.CastSpell{}`, `%Events.CreateToken{}`, `%Events.CreateEmblem{}`, `%Events.CreateSpellCopy{}`).
  - on `%Events.CardsShown{entity_ids: eids, viewers: viewers}`: adds `eids` to `shown_eids` and `authorized_eids` (and exposes any matching `after_hidden_by_eid` `object_id`s into `shown_after_oids`) when `viewer` is authorized (`viewer in viewers`, or `viewer == :spectator` and every player in `after_state.turn_order` is in `viewers`). `CardsShown` never adds unprojected hidden-zone source IDs to `prev_allowed_oids`.
  - on `%Events.ShuffleLibrary{player_id: pid}`: removes every `entity_id` currently in `{:library, pid}` (tracked chronologically across zone moves from `before_state`) from `shown_eids` and `authorized_eids`, and removes affected library `object_id`s from `before_visible_oids`, `transient_before_oids`, and `shown_after_oids`.
  - on `%Events.LibraryBottomPut{}`, `%Events.LibraryTopPut{}`, `%Events.ScryCompleted{}`, `%Events.SurveilCompleted{}`, and same-zone library `%Events.MoveZone{from: {:library, _}, to: {:library, _}}` (CR 701.20d): removes the reordered library `object_id`s from `before_visible_oids`, `transient_before_oids`, and `shown_after_oids` (updating `allowed_oids`) and their `entity_id`s from `shown_eids` and `authorized_eids`, so revealing/looking at library cards, reordering them, and drawing/referencing them in the same transition **never** leaks card identities to opponents or `:spectator`.

Every object reference is emitted as `card_ref :: %{object_id: oid | nil, name: String.t()}` (or `nil` when hidden to `viewer`), where `object_id` is non-nil **only** if that specific `object_id` is in `allowed_oids` at that chronological point (never exposing an `object_id` from a hidden zone or a `MoveZone` destination ID in `ceased_oids`). **Single zone-change record (Batch I, §24.11):** `:move_zone` is the sole canonical record of every zone-to-zone move (carrying both `previous_object_id` and `new_object_id`); semantic events (`:draw_card`, `:discard_card`, `:play_land`, `:cast_spell`, `:resolve_spell`, `:destroy_permanent`, `:counter_stack_object` for card spells, `:surveil_completed`) keep their meaning as domain annotations without duplicating motion.

| Filtered `type` | Key fields | Hidden-information rule |
| --- | --- | --- |
| `:starting_player_chosen` | `chooser_id`, `starting_player_id`, `turn_order` | Always public. |
| `:mulligan_decision` | `player_id`, `decision`, `mulligans_taken` | Always public. |
| `:turn_started` | `turn_number`, `active_player_id` | Always public. |
| `:phase_changed`, `:step_changed` | `phase` (, `step`) | Always public. |
| `:draw_card` | `player_id`, `card: card_ref \| nil`, `failed?` | Semantic annotation (preceded by `:move_zone` with `reason: :draw` whenever `failed?: false`); `card` shown iff `player_id == viewer` or drawn card was visible in `before_state` (e.g., revealed library top, with `object_id: nil` for non-owners) or in `shown_eids`; otherwise `card: nil`. |
| `:move_zone` | `card: card_ref \| nil`, `from`, `to`, `previous_object_id: object_id \| nil`, `new_object_id: object_id \| nil`, `position`, `owner_id`, `controller_id`, `reason` | **Single canonical record of every zone-to-zone move (§24.11).** `previous_object_id` is `ev.object_id` iff in `prev_allowed_oids` (visible before this event), else `nil`; `new_object_id` is `ev.new_object_id` iff `to` is visible to `viewer` and `ev.new_object_id not in ceased_oids`, else `nil`. `card` shown iff `from` visible, `previous_object_id != nil`, `to` visible, `new_object_id != nil`, or `entity_id in shown_eids`, with `card.object_id = new_object_id \|\| previous_object_id`; else `card: nil`. |
| `:play_land` | `player_id`, `card: card_ref \| nil` | Semantic annotation (preceded by `:move_zone` with `reason: :play_land`). Battlefield destination is public; `card` carries new battlefield `object_id` (falling back to visible `previous_object_id` if redirected to a hidden zone) and `name`. |
| `:discard_card` | `player_id`, `card: card_ref \| nil`, `reason` | Semantic annotation (preceded by `:move_zone`). Shown iff `player_id == viewer`, `ev.move.reveal?` is `true` (e.g., Progenitus reveal-and-shuffle replacement), destination is public (graveyard/exile/battlefield), or in `shown_eids`; else `card: nil`. |
| `:cast_spell` | `player_id`, `card: card_ref`, `targets: [target_ref]` | Semantic annotation emitted at CR 601.2i (the CR 601.2a `:move_zone` to `:stack` was already emitted when casting began; `CastSpell` creates no object and never overrides `ceased_oids`, so in a 3+ player game where casting a zero-prompt spell causes the caster to lose in the same transition under CR 800.4a, `card.object_id` is `nil`). Stack is public; resolves targets from stack object (live or LKI). |
| `:activate_ability` | `player_id`, `source: card_ref \| nil`, `ability_id`, `line`, `mana_ability?`, `stack_object_id: object_id \| nil`, `targets: [target_ref]` | `source` resolved via `Projection.Details` (same visibility rules as `for_player/2`): abilities activated from hidden zones emit `%Events.CardsShown{reason: :reveal}` on announcement (CR 602.2a / 605.3b / 701.20a) so their name is public (with `object_id: nil` for non-owners); `stack_object_id` is the public stack OID (`nil` for mana abilities, §24.1); targets included for stack abilities (each target projected per viewer). |
| `:resolve_spell` | `player_id`, `card: card_ref` | Semantic annotation (preceded by `:move_zone` from `:stack`). Stack is public; `card.object_id` uses the surviving visible `new_object_id`, falling back to `ev.object_id` (stack OID) when the spell moved to a hidden zone or was a copy that ceased to exist under CR 707.10a / 704.5e. |
| `:resolve_ability` | `player_id`, `card: card_ref \| nil`, `stack_object_id: object_id \| nil`, `ability_id`, `line`, `fizzled?` | Stack ability leaving `:stack` and ceasing to exist (CR 608.2n; emits no `:move_zone`). `stack_object_id` is always the public stack OID in `prev_allowed_oids` (even when `card` is `nil` for an unrevealed hidden-source triggered ability); `card` name resolved via `Projection.Details`. Emitted for both normal resolutions (`fizzled?: false`) and fizzles (`fizzled?: true`). |
| `:counter_stack_object` | `card: card_ref \| nil`, `stack_object_id: object_id \| nil` | Stack is public; `stack_object_id` is always the countered stack object's public OID in `prev_allowed_oids` (even when `card` is `nil` for an unrevealed hidden-source triggered ability). For a countered card spell, a preceding `:move_zone` (`reason: :countered`) carries the zone move; for a countered spell copy or stack ability (CR 701.6a / 707.10a), no `:move_zone` is emitted and `:counter_stack_object` reports the direct removal from `:stack`. |
| `:create_spell_copy` | `player_id`, `card: card_ref`, `targets: [target_ref]` | Stack is public; targets resolved via `Projection.Details` (ability targets with hidden sources have `name: nil`). |
| `:retarget_stack_object` | `card: card_ref \| nil`, `new_targets: [target_ref]` | Stack is public; ability name and targets resolved via `Projection.Details` (`card: nil` / target `name: nil` for unrevealed hidden-source triggered abilities). |
| `:trigger_queued`, `:trigger_stacked`, `:trigger_removed` | `controller_id`, `source: card_ref \| nil`, `line` (, `stack_object_id: object_id \| nil`, `targets`, `reason`) | `source` resolved via `Projection.Details` (visible live object, public/own-hand LKI such as copied spells on `:stack`, or chronologically authorized `entity_id`; `nil` for unrevealed hidden-zone triggers); `stack_object_id` included on `:trigger_stacked` (§24.1); zero `trigger_id`/`entity_id`. |
| `:cards_shown` | `reason`, `viewers`, `count`, `cards: [card_ref] \| nil` | `cards` populated iff `viewer` is authorized for `viewers`; otherwise `cards: nil` (still reports `count` and `viewers`). |
| `:scry_completed` | `player_id`, `looked_count`, `top_count`, `bottom_count` | Counts only — never leaks card identities or order to opponents/spectators. |
| `:surveil_completed` | `player_id`, `looked_count`, `top_count`, `graveyard_count` | Counts only (graveyard moves themselves appear as public `:move_zone` events before `:surveil_completed`). |
| `:library_bottom_put`, `:library_top_put` | `player_id`, `count` (, `random?`) | Counts only (never reveals hidden library order; `random?: true` hides order from everyone per CR 701.20d). |
| `:shuffle_library` | `player_id` | Always public. |
| `:declare_attackers` | `player_id`, `attackers: [%{attacker: card_ref, target: target_ref}]` | Battlefield is public. |
| `:declare_blockers` | `player_id`, `blockers: [%{blocker: card_ref, attacker: card_ref}]` | Battlefield is public (new `%Events.DeclareBlockers{}` routed through `EventPipeline.apply_all/2` by `Combat.handle_declare_blockers/4`). |
| `:deal_damage` | `source: card_ref`, `target: target_ref`, `amount`, `combat?`, `excess` | Always public. |
| `:life_change` | `player_id`, `delta`, `new_life`, `reason` | Always public. |
| `:tap_permanent`, `:untap_permanent` | `player_id`, `card: card_ref`, `changed?` | Battlefield is public (only emitted when `changed?` or tapped/untapped). |
| `:destroy_permanent`, `:control_changed`, `:attach_permanent`, `:unattach_permanent` | `card: card_ref`, relevant `from`/`to`/`target`/`reason` | Battlefield is public (`:destroy_permanent` is a semantic annotation preceded by `:move_zone`; for a destroyed token that ceased to exist under CR 704.5d, `card.object_id` falls back to the battlefield `object_id`). |
| `:create_token`, `:create_emblem` | `controller_id`, `name`, `count` / `cards: [card_ref]` | Public zones (`:battlefield`, `:command`). |
| `:add_counter`, `:remove_counter`, `:add_player_counter`, `:remove_player_counter` | `card: card_ref \| nil` / `player_id`, `kind`, `amount` | `card` redacted if counter modified on hidden-zone object not visible to `viewer`. |
| `:add_mana`, `:spend_mana`, `:empty_mana_pool` | `player_id`, mana counts (`mana_type`, `amount` / `allocation` / `removed`) | Public (mana pools are public per CR 400.2; omits internal tags/effects). |
| `:action_cancelled` | `player_id`, `reason` | Omits `entity_id` and internal rollback diff. |
| `:player_lost`, `:player_won`, `:player_conceded`, `:game_ended` | `player_id`, `reason` / `outcome` | Always public. |

Pure internal plumbing events (`PutAbilityOnStack`, `BecomesTargeted`, `CeaseToExist`, `ClearDamage`, `RegisterContinuousEffect`, `ExpireContinuousEffects`, `RegisterReplacementEffect`, `CreateDelayedTrigger`, `ReplacementsOrdered`, `ScheduleExtraPhase`, `RecordAbilityResolution`) are omitted from the player-facing event stream (their observable effects — stack objects, targets, damage, moves, triggers — already appear in the events above).

---

### 23.5 Oracle-Wide Checks (`Preme.Oracle.StepExecutor`, `Preme.Oracle.Checks`)

All checks run automatically on every scenario executed by `Preme.Oracle.StepExecutor` and fail the scenario immediately on any breach (using independent visibility predicates written directly from CR 400.2, 401.2, 402.3, 405.1, 406.3, 602.2a, 603.3, and 701.20 — never calling `Projection.Details` or `Projection.Events`):

1. **Legal-step inclusion check:**
   - Whenever any normal (non-`illegal`) `"play_land"`, `"cast"`, or `"activate"` step succeeds, calls `actions = Engine.legal_actions(before_state, pid)` on the state immediately before that step and asserts:
     - `"play_land"` (`oid`): for a land in `{:hand, pid}`, `actions` contains the exact tuple `{:play_land, ^oid}`; for a non-hand land, `actions` contains `{:play_land, ^oid}` or `{:play_land, ^oid, %{with: src_oid}}` with a valid known `src_oid` accepted by `Engine.handle_action/3`.
     - `"cast"` (`oid`, `using_method`, optional `with_oid`, optional `as_type`): `actions` contains `{:cast_spell, ^oid, opts}` with only known keys (`[:using, :with, :as]`), `opts.using == using_method`, matching `with: with_oid` and `as: as_type` (when `with` or `as` is omitted by the scenario but supplied in `opts`, verifies `opts` has a valid `:as` permanent type / known `:with` source and is accepted by `Engine.handle_action/3`).
     - `"activate"` (`oid`, `ab_id`): `actions` contains the exact tag matching the ability kind — `{:activate_mana_ability, ^oid, ^ab_id}` for mana abilities and `{:activate_ability, ^oid, ^ab_id}` for non-mana abilities.

2. **Bare-illegal-step exclusion check:**
   - Whenever any `"illegal"` step of kind `"play_land"`, `"cast"`, or `"activate"` (or `"special"`) whose step has no `choices` (absent or empty) and names no extra step keys beyond the action itself (no `"targets"`, `"divide"`, `"x"`, `"mode"`, `"kicked"`, `"pay"`, `"mana"`, `"sacrifice"`, `"tap"`) is rejected by `Engine.handle_action`:
     - Calls `actions = Engine.legal_actions(before_state, pid)` (when a player holds priority and the label/ability resolves) and asserts the matching action is **not** in `actions`. A `special` step that names no `using` claims that the action can't be taken at all, so any way to take it counts as listed, also where there are two (CR 701.40c). A `special` step that is meant to work must still name one of two.
     - Running the check after `Engine.handle_action` confirms both `handle_action/3,4` and `legal_actions/2` agree while preserving `"illegal step was accepted"` errors when an illegal step is erroneously accepted.

3. **Mechanical per-viewer event leak check (`:alice`, `:bob`, `:spectator`):**
   - On every `Engine.begin_game/1` and `Engine.handle_action/3,4` call that succeeds or pauses with non-empty `raw_events` (propagating any recorded `event_leak_error` immediately out of every retry, cancel, and illegal-branch helper), runs `filtered = Projection.filter_events(raw_events, before_state, after_state, viewer)` for each `viewer` in `[:alice, :bob, :spectator]`. In `Setup.build/3`, `Engine.new_game/1` is asserted to emit `[]` (start-of-game events — `StartingPlayerChosen`, `ShuffleLibrary`, and opening-hand `DrawCard`s — are emitted by `Engine.handle_action/3` when answering `:choose_starting_player` and checked there).
   - `Preme.Oracle.Checks` implements its own independent visibility predicates directly from CR 400.2, 401.2, 401.5, 402.3, 406.3, and 701.20 (never calling `Preme.Projection.Events`) and walks `raw_events` **chronologically event by event**:
     - Computes per-state visible `object_id`s from `Projection.omniscient/1` and `Characteristics.rule_effects/1` (public zones, viewer's own hand, live CR 400.6 entering-battlefield objects, a library card **only** when it is the top card of `{:library, owner_id}`, not frozen under CR 401.5, and `viewer` is authorized by `RuleEffects.top_of_library_viewers/2`—never admitting library cards merely because `obj.visible_to` was set for a stack ability's source name—and viewer's own `pending_prompt.options` restricted by prompt `kind` strictly to option fields that project cards to the acting player: `:cards`, `:revealed_hand`, `:looked_hand`, `:library`, `:face_up`, own-hand `:hand`, and `:candidates` on card-selection prompts, never `:source_object_id`, `:from_object_id`, `:triggers`, `:choose_replacement` `:candidates`, `:plans`, or `:permissions`).
     - Tracks `ceased_oids`, `before_oids`, `transient_before_oids` (updated strictly after each event; `CastSpell` and `DrawCard` do not add to `transient_before_oids`), `shown_after_oids`, `shown_eids`, `auth_eids`, and `lib_eids` event by event, pruning reordered library cards on `%Events.ShuffleLibrary{}`, `%Events.LibraryBottomPut{}`, `%Events.LibraryTopPut{}`, `%Events.ScryCompleted{}`, and `%Events.SurveilCompleted{}` (CR 701.20d). For `kind: :ability` moves (`Turn.end_turn_now/2`, CR 725.1b) and `CeaseToExist` snapshots, source names are gated through `event_ability_source_allowed?/3` rather than unconditionally indexed onto the ability's `object_id`.
     - Builds one expected spec per projected raw event (exact `type`, chronological `prev_allowed_oids`, `new_allowed_oids`, `allowed_oids`, `allowed?`, `expected_move` for `:move_zone`, `expected_stack_object_id` for stack events, and per-event `allowed_names`), then asserts exact event count and per-position type equality before pairing.
   - **Mechanical definition of a leak or link failure (any one fails the scenario immediately):**
     - **L1 (Internal ID / struct leak):** any term inside `filtered` (maps including keys and values, lists, tuples) is a struct, or any map contains a forbidden internal key (`:entity_id`, `:source_entity_id`, `:from_entity_id`, `:aura_entity_id`, `:entity_ids`, `:lki_snapshot`, `:stack_data`, `:definition_id`, `:continuation`).
     - **L2 (Unauthorized `object_id` leak & role-specific before/after check L2b, §24.11.3):**
       - any object-ID key (`:object_id`, `:previous_object_id`, `:new_object_id`, `:source_object_id`, `:stack_object_id`, `:from_object_id`, `:source_id`, `:target_id`, `:object_ids`, etc.) or `{:object, oid}` tuple anywhere in maps, lists, or tuples of a filtered event holds a non-nil `oid` outside that event's chronological `allowed_oids` (which excludes `MoveZone` destination IDs in `ceased_oids`);
       - **L2b (Role-specific before/after authorization):** any non-nil `:previous_object_id` (or `"previous_object_id"`) anywhere in a filtered event must lie in `spec.prev_allowed_oids` (an ID visible to `viewer` **before** that event — never a post-transition ID or the event's `new_object_id` on a cross-zone move), and any non-nil `:new_object_id` (or `"new_object_id"`) must lie in `spec.new_allowed_oids` (an ID visible to `viewer` **after** that event and not in `ceased_oids` — never a pre-move ID or a hidden/ceased destination ID).
     - **L3 (Hidden-event identity & count leak):**
       - filtered event count differs from expected projected raw event count, or any paired event has a mismatched `:type`;
       - any `:draw_card`, `:move_zone`, `:discard_card`, `:add_counter`, or `:remove_counter` exposes `card != nil` when not authorized at that point in the chronological stream;
       - any `:activate_ability`, `:trigger_queued`, `:trigger_stacked`, or `:trigger_removed` exposes `source != nil` when not authorized at that point in the chronological stream;
       - any `:cards_shown` exposes `cards != nil` when `viewer` is not authorized for `ev.viewers`;
       - any `:scry_completed`, `:surveil_completed`, `:library_bottom_put`, or `:library_top_put` exposes any `:card`, `:cards`, `:object_id`, or `:object_ids` key.
     - **L4 (Per-event chronological name leak):** any card/object name under a name key (`:name`, `:source_name`, `:card_name`, `:emblem_name`, `:token_name`) or matching a known object name anywhere in maps, lists, or tuples of a filtered event is not in that specific event's chronological `allowed_names` (preventing duplicate-name masking).
     - **L5 (Visible-move link completeness, §24.11.3):** for every paired `%Events.MoveZone{}` / `:move_zone`, `fev` must carry `:previous_object_id`, `:new_object_id`, `:from`, and `:to` with exact equality `fev.from == raw_ev.from`, `fev.to == raw_ev.to`, `fev.previous_object_id == expected_prev_oid`, and `fev.new_object_id == expected_new_oid` — guaranteeing that every object moving between two zones visible to `viewer` (and not ceasing to exist in the same transition) names both IDs, and every hidden or ceased end is `nil`.

4. **Omitted-`pay` lands-only & pool-rejection check:**
   - For conservative `:lands_only` payments, including those with named helpers, `Checks.verify_lands_only_payment_events/3` inspects the returned mana-activation events before the payment's own `SpendMana` and fails if any non-`:land` permanent was tapped/activated for mana or any permanent/card/counter/life was sacrificed, moved, discarded, removed, or paid for mana. An ability that costs mana, such as a filter land's, spends some for itself first, so the payment's is the last one. The check includes effects after the last mana production, with an exception for the activated action’s own tap costs just before spending. Where the next prompt asks for more costs and mana was made after the last `SpendMana`, the payment is still open and all events count.
   - If conservative payment fails, the adapter asks the planner for a verified `:all_sources` payment with a live `:source_filter` requiring an untapped battlefield land with a self-tap cost. This applies to nested activations too. The oracle permits costs and effects such as spending mana or paying life here. The adapter pins `:fixed_helpers` to the named convoke, improvise and delve objects, or to an empty list. Named helpers remain reserved during both the conservative attempt and the fallback. Both attempts prefer the pool available before the first activation. Inconclusive search fails the scenario, including an illegal trial.
   - When an `illegal` omitted-`pay` step (or `illegal.pay_cost`) is rejected with `:insufficient_mana`, `StepExecutor` also submits the current pool via `%{pay: ...}` (or `{:pay_x, x_val, ...}`) to confirm `ManaPool.validate_payment/4` rejects paying from the pool directly.

5. **Batch D & E transition, projection & plain-data invariants (`Checks.check_transition/4`, §24.7, §24.8.3):**
   - Run on every `update_ctx/3` transition (even when `events == []`):
     - **Projection visibility, internal-key, non-acting prompt & placeholder invariant:** for `:alice`, `:bob`, and `:spectator`, every non-nil object ID in `proj.entering_battlefield`, `proj.stack[*].stack_info`, `proj.combat`, and `proj.pending_prompt.source` must be live and visible to that viewer (independently recognizing live CR 400.6 entering-battlefield objects — excluding redirected or prevented land plays/moves — and verifying both `omni.objects[oid].visible_to == omni.turn_order` and exact OID agreement with `proj.entering_battlefield`); zero structs or forbidden internal keys may appear there; zero raw `{SELF}`/`{GRANTOR}` template placeholders may appear anywhere in `proj`; stack abilities follow CR 400.2 / 405.1 / 602.2a / 603.3 / 701.20a; and a non-acting viewer's `pending_prompt` has exact keys `[:kind, :source, :waiting_for]` with no unauthorized card name.
     - **Plain-data driver-boundary invariant (Batches E, F & G, §24.8.3, §24.9, §24.10):** for `:alice`, `:bob`, and `:spectator`, the entire output of `Projection.for_player/2` (all zones, `entering_battlefield`, projected objects' `abilities` and `keywords`, `stack`, `combat`, `players`, and `pending_prompt`), `Projection.filter_events/4`, and `Engine.legal_actions/2` (evaluated on every transition, prompt states included, for every player in `turn_order` with placeholder checks enabled) must contain zero engine structs, zero `Elixir.*` module atoms, zero functions/PIDs/ports/refs, zero compiled ability/predicate/cost/IR keys (including `:action`) or AST tuples, and conform to the exact plain-data schemas for `projected_ability()` (7 keys including `granted?`), `projected_mode()` (everywhere `:modes` appears), `projected_keyword()`, `:cost` / `:kicker_cost` mana maps, and `projected_target_spec()`. In addition (Batch F, §24.9.1–§24.9.2): for every projected object shown to a viewer, `:keywords` and the `from_keyword?: true` entries of `:abilities` must agree in both directions (with at most one projected ability per redundant static keyword); and any projected `pending_prompt.message` must contain zero internal terms (slot IDs such as `(t1)`/`(enchant)`, Elixir ranges `1..3`, raw atom/snake_case/struct-inspect/arrow syntax, or unreplaced placeholders). In addition (Batch G, §24.10): every projected target slot's `:description` must parse to a count range agreeing with `min`/`max` and `divide` (and must have `constraint == nil` whenever the parsed phrase holds at most 1 target); on `:choose_targets`, `options.spec.min` and `options.spec.max` must equal `options.min_targets` and `options.max_targets`; every `:choose_new_targets` / `:retarget_stack_object` prompt must have a non-empty `options.slots` list matching the non-empty slots of `stack_data.targets` in `stack_data.target_specs` order (slot IDs and `current` order), where each slot has `length(current) >= 1`, `spec.min == spec.max == length(current)`, an exact-count `spec.description` matching `length(current)`, `spec.divide == nil`, `spec.constraint == nil` when `length(current) <= 1`, and `kept_division` matching the exact shares from `copy.stack_data.divisions` or `omni.objects[target_stack_oid].stack_data.divisions` in `slot.current` order (`nil` with no `stack_data.divisions` entry on undivided slots; summing to the resolved `divide` total on divided slots).
     - **Prompt `cancellable?` soundness:** whenever `state.pending_prompt` is non-nil, `proj_acting.pending_prompt.cancellable?` must equal `not match?({:error, _}, Engine.handle_action(state, pid, {:respond, id, :cancel}))`.
     - **`:choose_targets` behavioral bounds soundness:** whenever `state.pending_prompt.kind == :choose_targets`, `min_targets` and `max_targets` must be concrete integers `0 <= min_targets <= max_targets <= length(legal_targets)` agreeing with the acting player's projected `options.min_targets`/`options.max_targets` and `options.spec.min`/`options.spec.max`, selections of size `min_targets - 1` (when `min_targets > 0`) and `max_targets + 1` (when `length(legal_targets) > max_targets`) must be rejected by `Engine.handle_action/3`, and valid selections at `min_targets` and `max_targets` must be accepted.
     - **Filtered stack-event `stack_object_id` exactness:** inside the aligned event check, `:activate_ability`, `:trigger_stacked`, `:resolve_ability`, and `:counter_stack_object` must carry exact `fev.stack_object_id` (`raw_ev.stack_object_id` for `:activate_ability` and `:trigger_stacked`; `raw_ev.object_id` in `prev_allowed_oids` for `:resolve_ability` and `:counter_stack_object`; `nil` for mana abilities).

### 23.6 PIE Reference & Unit Test Plan

- **PIE reference (`../pie/lib/pie/engine.ex`, `../pie/lib/pie/projection.ex`):**
  - Studied `Pie.Engine.legal_actions/3` and `Pie.Projection.project_events/2`.
  - **Not ported verbatim:** PIE's `legal_actions` did not check full mana+cost completability across mana abilities, did not list `:concede`, and returned concrete answers for a few prompt kinds; PREME's `LegalActions` drives `Engine.handle_action` + `PaymentPlanner` for constructive completability, includes `:concede`, uses `{:respond_prompt, id, kind}` for pending prompts, and separates `{using, with, as}` cast actions. PIE's `project_events/2` mutated raw `%Events.*{}` structs and required a separate `EventFormatter` + projection lookup; PREME's `Projection.filter_events/4` emits clean allowlisted plain maps with resolved visible `card_ref`/`target_ref` and zero internal IDs. `Preme.PaymentPlanner` is built fresh in the engine (superseding `StepExecutor`'s land planner).
- **Unit tests (beyond the 4,349 oracle cases with all three checks enabled):**
  - `LegalActions`: during prompts (own prompt with and without `allow_mana_abilities?: true`, opponent's prompt), without priority, during `:pregame`, when game is finished, when a player has lost, with several ways to cast one card (`:normal`, `:alternative`, `:without_paying`, `:flashback`, multiple `with:` permissions, Muldrotha `as:` types), target-conditioned cost reductions (`Luminous Rebuke`), X-dependent targets, sacrificial/counter/filter mana sources, and a performance test on a full board (40+ permanents, 7-card hand, graveyard).
  - `PaymentPlanner`: dual lands, 5-color choice lands, dynamic-yield mana abilities, restricted mana (`only_for` spell / ability source / optional cost), `:auto` refusing to sacrifice Treasures or pay life while `:all_sources` uses them, `:lands_only` refusing mana dorks/rocks, unpayable cost leaving prompt pending with state untouched, pool-first ordering, and `pay: []` still spending pool-only.
  - `Projection.filter_events/4`: opponent draws, own draws, revealed top-of-library draws, hidden-to-hidden zone moves, unrevealed vs. revealed library searches, scry/surveil/mulligan-bottom/random-bottom, Curator of Destinies face-down vs. face-up piles, combat attackers & blockers, stack targets & damage, and zero internal IDs for `:alice`, `:bob`, and `:spectator`.
