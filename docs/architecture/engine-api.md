# Engine API roadmap for agents, ML and replay

PREME now provides the P0 and P1 entry points below. The [local reasoning roadmap](local-reasoning.md) tracks follow-up work. Card expansion stays paused.

A driver may hold a game state and pass it back to PREME. It should be
able to choose a move, simulate a branch and record what happened without
reading a field of that state. The same rule owners that accept a move
should supply the choices. Keep policy, scoring, learning and sampling
preferences outside those rules.

## Driver guide

Keep a [Session](../../lib/preme/playtest/session.ex) per game, including
across pauses. Branches can fork the immutable session with the game.
Use separate sinks or namespace their indices when recording branches.

```elixir
alias Preme.{Determinize, Projection}
alias Preme.Playtest.{Attempt, Auto, Session}

session = Session.new(on_attempt: persist_record)
opts = [card_store: store, smart_pass?: false, max_steps: 900]
{stop, session} = Auto.advance(state, session, opts)
```

[Auto](../../lib/preme/playtest/auto.ex) returns one of the following
values as `stop`. The two-argument form takes options and starts a fresh
session. Use it for a standalone rollout segment.

* `{:decision_needed, d, state, attempts, events}`
* `{:finished, state, attempts, events}`
* `{:stalled, reason, state, attempts, events}`
* `{:crashed, reason, state, attempts, events}`

Only send the decision, `Projection.for_player(state, d.player_id)` and
viewer-filtered events to the policy. A driver needing per-transition
views can set `max_steps: 1`, consume the automatic step and continue on
`:step_limit`. Payment retries count against the limit as one transition.
Options include `auto_pay?: false`, `manland_exclude_oid: oid` and
`cancelled_actions: actions`. Use `Projection.for_players/2` for multiple
viewers and `Engine.quiescent?/1` for a quiet rollout boundary.

```elixir
{:decision_needed, d, state, _records, _events} = stop
action = if d.kind == :prompt, do: {:respond, d.prompt_spec.id, answer}, else: answer
confirmed = if d.kind == :priority, do: Attempt.confirmed?(action, d.legal_actions, d)

{result, record, session} =
  Session.run(session, state, d.player_id, action,
    card_store: store, decision_ref: decision_id, confirmed_legal?: confirmed)
```

On error keep the same state and the returned session. Submit a substitute
with `source: :fallback` and the same decision reference. The previous
rejection supplies `recovery_of` by default. The sink must synchronously
persist the start and final records for timeout evidence. Keep only final
records in the completed attempt list. An unmatched start is incomplete.
Check cancellation indices before accepting search or training examples.

`Runner.play_game/3` uses the same payment, forced-answer, pass and session
functions while retaining its per-transition audits. It returns structured
attempts. `Reproducer.save_bundle/4` writes v4 for these, v3 for tuples and
v2 for completed logs alone. Pass `preme_rev`, `caller_rev`,
`discovery_source` and `card_store_digest` in the metadata map. The
playtest script computes the digest once per campaign. Replay verifies a
supplied digest. Treat ETF bundles as trusted private inputs.

### Observations and decisions

* `Projection.describe_prompt(state, viewer)` returns nil unless the viewer owns the
  active question. Its [choice specification](../../lib/preme/prompt/choices.ex)
  uses exact reply values. Subsets take lists, partitions take maps,
  integer ranges with a nil maximum have no fixed upper bound (announcement
  `:choose_x` and `:choose_squad`), and resolution-time `:pay_optional_cost`
  prompts with `has_x?: true` emit `{:optional_amount, map}` describing both
  declining (`false` / `:decline`) and paying a non-negative integer amount
  (`X = 0` distinct from declining, `stage: :payment`, `cancellable?: false`)
  while fixed `:pay_optional_cost` prompts remain `{:boolean, ...}`. Custom
  questions carry the projected options for context-specific formats such
  as payment, damage allocation, counter removal, naming and retargeting.
  Proliferate subsets distinguish permanent (`:object`) and player (`:player`)
  recipients.
* For `:choose_prevention_split`, map each projected entry's `index` to an
  integer from zero through its `amount`. Missing entries receive zero.
  Use exactly `total_to_prevent` across all entries. Two hits of two with
  three points to prevent accept `%{0 => 2, 1 => 1}` or `%{0 => 1, 1 => 2}`.
  The entry index is local to this question. A source may appear twice.
* Submit the advertised plan ID, even when it differs from the plan's
  current list position. An open casting question can lose options after
  a departure. The surviving answers keep their IDs and gaps are valid.
* For combat, feed the offer, a prefix and an unassigned ID to
  `Combat.legal_next_assignments/3`. Record `:skip` in the prefix and omit
  those keys on submission. Block assignments are lists in attacker order.
  `Combat.repair_partial_plan/2` prefers the proposed assignments and finds
  a legal completion by backtracking. It makes no minimum-edit guarantee.
  Both searches can be exponential. Building an offer never enumerates
  complete plans.
* Battlefield `keyword_spec` stores plain protection predicates and ward
  costs with nested `op` and `args` maps. The existing `keywords` field
  retains display values. [Mana supply](../../lib/preme/projection/facts.ex)
  counts live tap-only activated sources with recognizable mana outputs.
  A five-color choice contributes to each color and to `:any`. Triggered
  bonuses, conditional outputs and spending limits require the planner.
* `Projection.mana_summary(view, player_id)` exposes a single projection-only
  view combining `player.mana_pool` (`:floating`, `:floating_total`) with
  `player.mana_supply` (`:untapped_sources`, `:untapped_lands`, `:total_lands`,
  `:sources_by_mana`) and `:floating_plus_untapped_sources` (counting floating
  mana once, marked `estimate_only?: true`). The legacy
  `Playtest.StateFormatter.count_untapped_mana_sources/2` is preserved for
  existing callers and **already adds** floating pool mana; do not add
  `mana_pool` again. Neither projection helper proves payability or gives an
  exact mana maximum (multi-mana sources, external discounts and alternate
  faces can allow more; restricted mana and color requirements can allow less).
* For engine-verified payment feasibility while preserving unknown verdicts:
  * During priority, `Engine.legal_actions_with_stats/2` separates confirmed
    offers from `stats.unsure_actions`.
  * During `:pay_mana` or `:pay_optional_cost` (`allow_mana_abilities?: true`),
    use `PaymentPlanner.feasibility/3` (`:ok | {:unsure, reason} | {:error, reason}`),
    `PaymentPlanner.plan/3` (for activation previews, e.g. `sources: :auto`),
    and `PaymentPlanner.auto_pay/3` (which fails closed on `{:unsure, reason}`).
    For `has_x?: true` optional payments, `PaymentPlanner.max_payable_x/4`
    probes live battlefield sources directly and `feasibility/3` / `plan/3`
    accept `x_value: x`. For replayable driver execution through
    `Playtest.Attempt` / `Session` / `Reproducer`, submit
    `{:auto_pay_optional_x, x, policy}` with an explicit source policy
    (`:auto`, `:lands_only`, or opt-in `:all_sources`): it reuses
    `PaymentSpec` and `PaymentPlanner.auto_pay/3`, honors
    `:manland_exclude_oid`, keeps `x = 0` distinct from declining, fails closed
    on `{:error, {:unsure, reason}}`, and never widens source permissions,
    substitutes another `x`, or declines on error. Direct `Engine.handle_action`
    `{:respond, {:auto_pay_x, x, policy}}` remains restricted to safe policies
    (`:auto | :lands_only`), and `:auto_pay_optional` remains for fixed-cost
    optional payments.
  * Before payment (at `:choose_x` or `:choose_squad`, where
    `allow_mana_abilities?: false`), use `LegalActions.choice_bounds/3`
    (`{:ok, bounds} | {:error, reason}`) for one bounded `:commit` reachability
    query over the active prompt. It validates actor, prompt kind, optional
    `:prompt_id`, `:sources` (`:all_sources` default, `:auto`, or `:lands_only`),
    window bounds (`:min`, `:max`), and total work `:budget`, reuses engine
    transitions and payment-planner probes, and returns strictly plain data
    separating per-value verdicts (`:reachable | :unreachable | {:unknown, reason}`),
    `highest_witnessed`, `exact_max` (`exact_max?`), `proven_unique?`
    (`unique_value`), `proven_impossible?`, and sound range closure
    (`upper_bound`, `upper_bound_proof`, `unexamined_above?`). Only an explicit
    prompt bound (`:prompt_bound`) or a sound engine payment-capacity proof
    (`:payment_bound`) closes a range above `examined_max`; a failed next value
    or projected mana estimate never does. Single-candidate probing remains
    available via
    `Engine.handle_action(state, pid, {:respond, n}) |> LegalActions.reachability(pid, :commit)`,
    and `PaymentPlanner.max_payable_x/4` remains exact for pool-only states.
* `Playtest.StateFormatter.describe_legal_action/2` renders offered faces,
  `:as` choices, `:with` sources, casting methods and `:turn_face_up` methods
  using only the viewer's projection (keeping private face names hidden from
  other viewers). Keep the original `Engine.legal_action()` term as action
  identity and submission payload.
* `Prompt.Choices.trivial_answer/1` (and `Projection.describe_prompt/2`'s
  `:trivial_answer`) is the single forced-answer contract for both `%Prompt{}`
  structs and projected prompt maps, including repeatable `:choose_modes`.
* [Determinize.sample/4](../../lib/preme/determinize.ex) supports open
  decklists. Always handle an error, including another seat's private
  choice, earlier private answers, incompatible
  saved states or a changed observation. Discard the branch on error. Never
  substitute the true hidden state. Each prompt continuation owner implements
  `determinize_prompt/3` so unknown handlers or batched private choices fail
  closed (including `SpecialActions`, multi-seat `Effects.VM` optional-cost
  prompts, nested enclosing prompts beneath callbacks, and `EventPipeline`
  replacement plans with prior choices, prevention splits or moved OIDs).
  Search options use canonical ID order. Scry and surveil
  preserve known top positions. The first answering seat can sample a
  simultaneous scry or surveil. Empty libraries do not count as private
  answers. Pending seats receive the corresponding
  top slots from the sample. Reply to each prompt in that branch. After a
  private answer, starting another sample from a later seat returns
  `{:error, :batched_private_choices}`. Reusing that answer would disclose
  information about another player's decision.
  The sampler uses current engine knowledge
  and does not reconstruct a player's memory of earlier reveals.
* `CardStore.fetch_face_abilities/2` prefers an exact name, then a unique
  face alias. A combined definition with no top-level abilities uses the
  faces in order. Pass the result to `IR.mechanical_abilities/1` for a
  lossy feature tree. Digest the original store before extracting features.

### Verification and measurement

The [driver](../../test/preme/driver_api_test.exs), [engine API](../../test/preme/engine_api_test.exs)
and [legacy replay](../../test/preme/replay_identity_test.exs) tests cover
the main integration paths. The re-baselined release comparisons exercise
the full `Preme.Projection` output directly (including additive driver fields)
without any projection-stripping shim. The Oracle still checks the full public projection.

Run `MIX_ENV=test mix run scripts/architecture/rollout.exs` to compare
two passes with separate and shared seat projections. The script checks
equality first and times optional event filtering independently. A caller
can already avoid filtering when no presentation is needed. This workload
does not establish a need to suppress engine events.

## Delivery order

The original design and acceptance targets follow. They also guide downstream adoption and additional coverage.

| Order | Priority | Deliverable | First consumer check |
| --- | --- | --- | --- |
| 1 | P0 | Attempt identity, durable failure evidence and exact reproduction | A recorder can distinguish a rejected proposal, its fallback and a later rollback without aligning logs after play. |
| 2 | P0 | Viewer facts and prompt visibility | A policy can discard its sickness tracker, printed mana walker and per-prompt reveal switches. |
| 3 | P0 | Prompt descriptors and legal combat completions | A decoder can submit decisions without reconstructing rules or guessing reply formats. |
| 4 | P0 | Shared automatic advancement | Runner, recorders, rollouts and matches pause at the same decisions under the same options. |
| 5 | P0 | Seeded sampling from a viewer's information | Search and recording use one sampler. This can begin after step 2 establishes visibility. |
| 6 | P1 | Card identity, face lookup and mechanical IR | Datasets can pin the compiled store and extract mechanics without parsing prose. Pull the digest forward into step 1. |
| 7 | P1 | Shared projections and rollout stopping | Search can obtain seat views and stop at a quiet position without inspecting game state. |
| 8 | P2 | Optional reduction in presentation work | Only pursue after measuring end-to-end rollout cost and proving transition parity. |

### 1. Start with attempted actions

[Attempt](../../lib/preme/playtest/attempt.ex) already executes one operation.
[Runner](../../lib/preme/playtest/runner.ex) records attempts and checks
confirmed actions. [Reproducer](../../lib/preme/playtest/reproducer.ex)
reads v2 completed logs, v3 tuples and v4 structured attempts.

1. First, round-trip atom and string seats through game creation, summary
   and replay. Preserve typed IDs in the bundle. Avoid collisions between
   seats with the same display string. Retain v2 and v3 readers and fixtures.
2. Introduce a structured attempt alongside the completed action log.
   Record a monotonic attempt index, steps before and after, seat, exact
   command, prompt ID and kind, source, caller's opaque `decision_ref`,
   `recovery_of`, confirmation status and outcome. Distinguish policy,
   fallback, automatic pass, payment, prompt answer and cancellation.
   Errors and crashes consume an index but no completed step.
3. Use an `on_attempt` sink owned by the private driver. Emit a start
   before entering the engine or planner, then the outcome under the same index.
   Flush a failure before trying recovery. Kill a worker mid-call and
   verify the recorded prefix ends in an incomplete attempt. Never infer
   success or a particular crash from a missing outcome.
4. Attribute cancellation to the root attempt and the exact rolled-back
   indices. Use the engine's retained activations. A nested cancellation
   may preserve mana, a concession or the enclosing payment. Test a cast
   through modes, targets and failed payment. A cancelled root cannot
   become a successful search leaf. Training can exclude substituted and
   undone decisions without discarding a retained action.
5. Carry engine and caller revisions, discovery source and the compiled
   store digest in bundle metadata. Detect a mismatched store on replay.
   Expose `Reproducer.classify_finding/1`. Version incompatible additions. Preserve incomplete and divergent
   outcomes when evidence is missing or differs.

**Acceptance.** Force an invalid prompt answer and a successful fallback,
then a confirmed priority rejection and a fallback pass. Verify order,
links, player, command, failure kind, attempt index and completed step.
Use `Engine.legal_actions_with_stats/2` before priority choices. Keep
uncertain actions distinct from confirmed ones. Test classification of
engine and planner crashes, invariant failures and confirmed rejection or
cancellation separately from invalid policy replies. An uncertain rejection
alone establishes neither a policy error nor an engine defect.

### 2. Define what each viewer knows

Use [Projection.View](../../lib/preme/projection/view.ex) for visibility
and live characteristics. The internal projection already computes
summoning sickness. The player view already projects passed priority in
turn order. Test that list as player IDs, including departures.

- Expose public `summoning_sick?`, `repeatable_mana_colors` and per-player
  `mana_supply`. Count lands, untapped lands, available repeatable sources
  and source counts for W, U, B, R, G, C and flexible colors. Exclude
  one-shot, sacrifice and mana-spending abilities. State how flexible
  sources are counted. Color counts can overlap and do not prove a
  payment is legal. Use the payment planner for that question.
- Add structured protection predicates and ward costs alongside display
  strings. Normalize event `actor_player_id` where the event identifies
  one, leaving it nil when no actor can be inferred.
- Give the viewer a single `pending_prompt.revealed_cards` collection for
  newly visible cards. Share visibility with the sampler. Preserve known
  order for an ordered look and withhold hidden order for library search.

**Acceptance.** Check haste, changed control, animation, ability loss and
land-type overrides on the next view. Vary unrevealed identities and order
while holding public facts and viewer knowledge fixed. Compare complete
views, including prompt choices, event redaction and mana summaries for
each seat and spectators. A raw prompt, continuation, internal object or
private attempt log must never be part of a policy observation.

### 3. Make prompt offers authoritative

Add a viewer-safe `Projection.describe_prompt/2` through the projection boundary.
Preserve callback names and saved contexts. Expose ID, owner, stage
(pregame, announcement, payment, resolution, combat or state-based action),
cancellation and mana permissions, projected source, any forced answer,
and a tagged choice description. Use one-of, bounded subset with ordering
and repetition, partition, boolean, integer range, combat or an explicitly
documented custom form. Each entry carries its exact reply value, role,
public object, player or ability reference and applicable cost. Offer
private values only to the seat allowed to answer. Test every supported
kind through `Engine.handle_action`, including restored prompts, changes
of owner, nested payments and bystander departure.

[Attacks](../../lib/preme/combat/attacks.ex) and
[Blocks](../../lib/preme/combat/blocks.ex) should derive offers and
validation from the same predicates. Include target and blocker matrices,
requirements, capacities, minimum blockers, company and group constraints.
A pair can be eligible without forming a complete legal declaration.
For `Combat.legal_next_assignments/3`, compare every prefix on small
boards with **all valid completions**. Cover flight and reach, shadow,
fear, intimidate, horsemanship, protection predicates, landwalk, menace,
extra blocks and static restrictions. If `Combat.repair_partial_plan/2` is offered,
make it explicit, validate the result and record the substitution.

### 4. Advance to the next decision

Extract `Playtest.Auto.advance/2` from Runner after the attempt and prompt
contracts exist. Return decision needed, finished, stalled or crashed,
with opaque state and ordered attempts and events for the trusted driver.
Expose only projected facts and legal or uncertain actions to the policy.
Keep automatic payment, source exclusions, cancellation tracking and
smart passing configurable. Reuse the planner's ordinary then all-source
paths. Cancel only when permitted. Cover forced passes, empty combat,
opening hands and forced replies. A stalled driver must return control.

**Acceptance.** Replay one seeded game through Runner and the shared
stepper with matching options. Compare each decision, attempt, emitted
event, cancellation and final state. Migrate each downstream loop against
this trace before deleting its copy. Keep smart passes distinct from
forced moves.

### 5. Sample worlds without revealing hidden order

`Determinize.sample/4` takes opaque state, viewer, seed and options.
Start with open decklists. Canonicalize each player's unpinned hand and
library together before sampling. Use independent seeded randomness for
the sample and its future play. Preserve zone counts, visible identities,
known positions, frozen tops, prompt reveals and face-down visibility.
A known card in a search need not have a known library position. Reject
unsupported contexts explicitly until sampling and subsequent replies
are safe, including references in pending choices and saved rollback
states. Reserve belief-weighted or caller-supplied pools for later.

**Acceptance.** Require identical viewer projections before and after
sampling. For a fixed seed, permuting the unknown cards or exchanging
them between hidden hand and library must produce the same sampled
world. Also verify variation across seeds where alternatives exist.
Exercise priority, combat, scry, surveil, library and opponent-hand
choices, morph and foretell. Resume choices, draw and cancel in sampled
branches to detect references back to the original hidden arrangement.

### 6. Identify the compiled store and expose mechanics

Define `CardStore.snapshot_digest/1` over a deterministic, versioned
ordering of compiled definitions including oracle IDs, faces, abilities
and support flags. Use SHA-256 over the canonical encoding. Verify insertion-order independence and sensitivity
to changed mechanics. Index combined and individual face names for
`fetch_face_abilities/2`, including split cards, Adventures and modal
double-faced cards. Test both faces and define ambiguity handling.

`IR.mechanical_abilities/1` should return a separate feature representation.
Remove prose and name-specific values, preserve structural IDs, subtype
and counter strings, and normalize equivalent opcode forms. A rename
must leave these features unchanged. Keep executable IR intact.

### 7–8. Support search and measure it

Implement `Projection.for_players/2` with one characteristics snapshot
and the existing per-viewer projector. Require exact equality with separate
calls for each viewer. Define `Engine.quiescent?/1` for rollout stopping
as in progress, no pending prompt, empty stack and outside combat.
Test each condition separately. Measure throughput and layer evaluations
on fixed workloads before considering any fast path. Skipping presentation
work must preserve state, prompt IDs, rule events, replay and randomness.
