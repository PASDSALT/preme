# PREME module guide

For decisions that cross these modules, see the [ten-domain audit](decision-audit.md).
The [follow-up](cycle-60.md) maps all 12 overlaps to current owners and
identifies checks that still need a fresh observation.

This guide started at revision E. See the [local rule contracts](local-reasoning.md) for current decision boundaries. Names omit the `Preme.` prefix.
For examples of missing inputs and stale answers see the [independent review](decision-review.md#independent-review-of-1035a71).
For rule decisions and history see [Core Design](../CORE.md).
For comparison commands and frozen inputs see [the experiment](README.md).

| Task | Start here | Follow the decision |
| --- | --- | --- |
| Read an object after a zone change | `ObjectInfo` | Call `fetch/2` with the original object id. Pass the working map to `characteristics/3` during layers. The event pipeline captures departure records. Projection owns visibility. |
| Submit a game action | `Engine` | `LegalActions` enumerates options. `Stack` coordinates casts and activations. Keep saved prompt callbacks callable under their original names. |
| Check player status | `Player.status/2` | Use `live?/2` for a recipient and `lost?/2` when only a recorded loss prohibits an action. Missing players satisfy neither predicate. |
| Select the effective copy base | `GameObject.effective_copy_base/2` | GameObject supplies the current override. LKI supplies the captured one. |
| Assign combat damage | `Combat.Damage` | `DamageStep` checks strike timing. `DamageAssignment` checks choices and calls `Trample` for lethal damage. `Combat` owns the prompts. |
| Declare attackers | `Combat.Attacks` | `AttackDeclaration` uses the same legal targets, obligations and company restrictions for prompts and answers. Combat commits enlist payments and taps. |
| Declare blockers | `Combat.Blocks` | `BlockRequirements.minimum/1` supplies the menace threshold for scoring and validation. `BlockPair` checks protection, keyword evasion and continuous restrictions. `Company` counts distinct creatures across the declaration. `BlockRequirements` checks whether another legal declaration could satisfy greater weight. |
| Resolve noncombat damage | `Effects.NoncombatDamage` | `Effects.DamagePlan` orders hits. VM runs the resulting batch through the event pipeline. |
| Change counters or proliferate | `Effects.Counters` | `CounterPlan` selects kinds and amounts. `Division` preserves assigned shares for counters and damage. VM owns the reply and continuation. |
| Move objects | `Effects.ZoneMove` | `ZonePlan` decides which moves to offer, entry control and owner order. `Movement` interprets options. The event pipeline applies replacements and changes object identity. |
| Allow or redirect a proposed move | `ZoneEntry` | Replacements and EventPipeline each normalize owner zones. EventPipeline.Entry observes the proposed face and controller at each stage. |
| Test target slot dependencies | `TargetSpec.find_reference/2` | Validator checks earlier slots in order. Stack and Targeting use `references_slot?/2` for deferral, feasibility and retargeting. |
| Check repeated costs | `CostLimits.check/2` | Use `:text` in Slots, `:ir` in Validator and `:locked` for combined spell costs. |
| Check life available for payment | `LifePayment.payable?/2` | Subtract pending payments in the caller. CostFeasibility delegates here. |
| Rank mana and recognize typed reductions | `ManaTypes` | ManaCost applies the reduction. Each caller decides whether the effect specifies a policy explicitly. |
| Reserve life during payment | `Stack.CostEvents.reserve_life/4` | Stack.CostFeasibility subtracts earlier cost losses. Spell and special action handlers resume their own continuations. |
| Expand hybrid symbols | `HybridMana.expand/2` | ManaCost orders display choices. ManaPool normalizes payment and removes duplicates at each step. |
| List and execute activations | `Stack` | Both paths use `check_ordinary_activation` or `check_mana_activation`. ActivationCost checks payment in printed order. |
| Choose face-down base stats | `FaceDown` | `Stack` applies `:cast` (ward `{2}` on `:disguise` only). `Layers.Base` applies `:permanent` (ward `{2}` on `:disguise` and `:cloak`). |
| Parse auto-payment answers | `Stack.PaymentAnswer` | `Stack`, `SpecialActions` and `Effects.VM` share `:auto_pay` / `{:auto_pay, :auto \| :lands_only}` and `:auto_pay_x`; optional costs additionally accept `true`. |
| Check how to cast | `Stack.CastPlans` | Look up permissions and routes here. Follow `Stack.CastCost` and `Stack.SpellPayment` for payment. |
| Offer or validate modes | `ModeSpec` | Stack and Triggers supply targetable modes. Use `offer/4` to check availability and `validate_selection/5` for the submitted IDs. |
| Answer a cast plan or additional cost | `Stack.CastChoice` | Stack saves candidates and handles cancellation. Plans keep stable slots across refreshes. Payable options retain their original indices. |
| Choose targets and divide amounts | `Stack.TargetAnnouncement` | `Stack.TargetPlan` supplies source identity, prior slots to recheck and division order for spells, activated abilities and triggers. `Targeting` evaluates legality and delegates share validation to `Division`. `Stack` and `Triggers` retain serialized callbacks. |
| Select cost objects | `Stack.CostFeasibility` | `CostDemands` and `CostCandidates` under `Stack` describe requirements and options. `Stack.CostAssignment` asks the relevant plan for an answer. `Stack.CostEvents` builds events. |
| Resume or undo a payment | `Prompt.PaymentSpec` and `Prompt.PaymentResume` | Follow `PaymentPlanner` for proposed actions and `Stack.ManaRollback` for reversal history. `Stack.UndoDiff` restores state (including phased-in permanents, surviving replacement effects, and full `GameObject`/`Meta` fields guarded by the field-partition ratchet) and transfers shared damage and field changes to retained activations. See [cycle 41](cycle-41.md) and [cycle 66](cycle-66.md). |
| Decide which mana activations to retain | `Stack.RollbackPlan` | `Stack.ManaRollback` supplies board facts to `Stack.ObjectDependencies`. `Stack.ResourcePlan` verifies life and energy. `Stack.ManaReplay` replays gains and spends through `ManaPool` and `ManaUnits`. |
| Cancel an action | `Stack.Cancellation` | Casts restore their origin and claimed effects, interrupting any enclosing mana-ability prompt before partial rollback so prefix and suffix stay atomic. Ordinary abilities remove their stack object. Nested mana actions return retained entries to the interrupted prompt. Special actions return priority after partial reversal. |
| Admit a morph, megamorph or disguise cost | [TurnFaceUpCost](cycle-50.md) | IR.Validator checks syntax. CostDemands and SpecialActions share the hand and departure categories. |
| Reserve battlefield departures | [Stack.DeparturePlan](cycle-54.md#51--departures) | Match all departures together. CostDemands supplies live candidates. |
| Allocate counter removal | [Stack.CounterPlan](cycle-54.md#52--counter-inventory) | CounterRemoval subtracts prior selections. CostSolver.Capacity solves the remaining demands. |
| Pay costs in hand | [Stack.HandPlan](cycle-49.md#hand-costs) | CostDemands collects eligibility. Reveals are independent. Discards share one pool. CostCandidates.reserve applies the same reuse policy to selections. CostLimits checks the random discard limit at spell cost lock. CostEvents orders reveals before departures. |
| Check a target group | [Stack.TargetGroup](cycle-49.md#target-groups) | Targeting supplies current group keys and looks up last known keys for peers at resolution. |
| Allocate a prevention shield | [Replacements.PreventionSplit](cycle-49.md#prevention) | Replacements supplies live subevents and competing effects. The decision and reply validation run in isolation. |
| Combine tap and crew costs | [Stack.TapPlan](cycle-48.md#tap-and-crew) | CostDemands gathers candidates. CostSolver.Matching finds a disjoint assignment. Stack checks the unpaid costs again after the player chooses. |
| Check payment after departure | `Prompt.Announcement` | `Stack.PaymentSource` classifies self costs. `Stack.ActivationCost.fetch_source/4` checks the board. `Stack.PaymentRecovery` distinguishes an existing mana shortage from a newly impossible action. `Prompt.StackContext.action_id/1`, `StackContext.announcement_open?/1` and `Events.cancelled?/2` keep an enclosing cancellation separate from the active announcement's commit and preserve open driver frames across nested prompts. |
| Process a simultaneous batch | `EventPipeline` | `EventPipeline.CompoundMove` unifies Stage-1 and Stage-2 compound `MoveZone` construction. `Replacements.Plan` tracks reservations and finite prevention splits (re-splitting when unfinished items depart). `EventPipeline.Batch` holds in-flight derived sub-batches (damage counters, planeswalker/battle counter removal, lazy per-player draws, and aggregated lifelink) with shared `batch_id` stamping across CR 616.1 pauses so Stage 3 finalizes once. `EventPipeline.GraveyardOrder` plans owner choices. |
| Classify nested IR scopes | `IR.EffectScope` | `TargetSpec.remap_slots/2` stops at `:nested_ability` (remapping outer `tracked_subject`). `IR.TriggerReferences`, `Triggers.EventObject`, `Templates.Matcher` and `Characteristics` each apply their explicit policy over `classify/1`. Guarded by the IR op ratchet in `architecture_ratchets_test.exs`. |
| Describe effect IR shapes | `IR.EffectShape` | Single executable description per `{tag, arity}` and variant (immediate children, separate abilities, non-effect data, bindable players, object introduction, optional-action legality). Drives `IR.Op.reachable_ops/1`, `Effects.PlayerBinding`, `Effects.OptionalAction`, `Characteristics` hand/graveyard zone walks, `Templates.RuntimeSemantics`, and `Templates.Matcher`. Gated by `IR.Validator` and `effect_shape_integration_test.exs`. See [Adding an effect shape](../adding-an-effect-shape.md). |
| Identify an observer | `Triggers.Observer` | Collection selects the board and checks losses on the live state. See the [observation table](decision-review.md#trigger-observers-and-overlapping-events). |
| Choose an occurrence unit | [Triggers.Definition](cycle-47.md) | Register the domain and unit. Reject incompatible alternatives in IR validation. |
| Count trigger occurrences | `Triggers.Occurrences` | Merge alternatives within one observation by unit, subject and ordinal. Domains supply the matching facts. |
| Select and order damage observations | [Triggers.DamageBatch](cycle-46.md) | Index positive hits once. Damage checks hit predicates. Subjects checks filters. Queue enforces live limits. |
| Queue and resolve a trigger | `Triggers.Queue` and `Triggers` | Collection coordinates scans and scheduling. Register atom events in `IR.TriggerReferences`. Check identities in `IR.Eval` and the [cycle 42 tests](../../test/preme/trigger_contract_test.exs). `IR.TriggerAmounts` defines amount validation and evaluation. `Triggers.CounterBatch` selects a placement per watcher and retains its origin. See [cycle 38](cycle-38.md). |
| Execute an effect | `Effects.VM` | See [cycle 43](cycle-43.md) for synchronous event capture and recipient identity. Under `Effects`, see `Bindings` for [lexical variables and event capture](cycle-39.md), `PlayerBinding` for player scope, `OptionalAction` for may decisions, `Movement` for movement options, `LibraryChoice` for partitions and `Departure` for interrupted choices. |
| Compute characteristics | `Characteristics` and `Layers` | `Layers.Base` builds initial values. `Layers.Dependency` and `Layers.DependencySolver` determine ordering. `Predicate.Facts` supplies live, partial-layer, last-known, stack-preview, and payment facts (and shared zone matching/counting with snapshot reuse). `Predicate.Match` evaluates prepared values purely. |
| Render player information | `Projection` | `Projection.describe_prompt/2` owns viewer-safe prompt descriptors (`Prompt` stays a pure low-level struct). Check `Projection.View` and `Projection.Details` for visibility. `RulesText` supplies wording shared with synthesized abilities. |
| Sample hidden worlds | `Determinize` | Recursively validates/rewrites enclosing prompts across `:mode`, context keys and callbacks (`:on_complete`, `:k`, `:on_illegal_filtered_discard`), and delegates to each continuation module's `determinize_prompt/3` (including `SpecialActions`, `Effects.LibraryChoice`, `Effects.LibraryActions`, `Effects.VM`, `EventPipeline`). Guarded by the prompt-owner/handler ratchet in `architecture_ratchets_test.exs`. |
| Represent color and type qualities | `QualityPredicates` | Matcher uses the printed vocabulary. Layers.Base extends counter parsing with subtypes and compounds. Slots adds protection phrases. |
| Read a template report record | `Templates.Normalizer.record/1` | Matcher.card_options sets the whole-card flags. Checker runs its own ambiguity diagnostics. |
| Compile a template | `Templates.Loader` | Follow `Templates.Decoder` submodules for fields and expressions, `Templates.SubjectGrammar` for subjects, `Templates.ConditionGrammar` for all ten condition slots (see [Adding a condition](../adding-a-condition.md)), `Templates.AmountGrammar` for amount slots (see [Adding an amount](../adding-an-amount.md)), `Templates.PermanentNouns` for shared battlefield permanent noun meanings, `Templates.CardPredicates` for shared card-zone predicate meanings, `Templates.NounPositions` for single-source hand and permanent noun wording/boundary regexes/parsers, and `Templates.Slots` for remaining slot positions and pattern compilation (see [Adding a filter](../adding-a-filter.md)), and `Templates.Instantiator` for bindings. `IR.Validator` checks the result. |
| Drive an oracle scenario | `Oracle.StepExecutor` | `Oracle.ManaPlanning` searches explicit payment choices. `Oracle.TriggerAnswers` consumes queued answers and tests illegal choices. `Oracle.TargetSlots` and `Oracle.TargetDivision` handle target shapes. |

Before moving a function, search for its saved callbacks, clause recording
and mutation strings. Run `mix preme.mutate --check` to find
displaced targets and `scripts/architecture/verify.sh --quick` to replay
the focused comparisons. A matching digest covers the exercised inputs only.

For a public action that can pause, resume or be cancelled, see
[cycle 36](cycle-36.md) and the [branch helper](../../test/support/branch_helper.exs).
Keep saved prompt IDs and compare the next observable result as well
as the state immediately after the choice.
