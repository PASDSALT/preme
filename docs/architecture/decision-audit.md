# Cycle 55 • Decision ownership across PREME

**Follow-up.** [Cycles 56–60](cycle-60.md) addressed the 12 overlaps.
The tables below describe the original audit. Use the [module guide](OWNERSHIP.md)
for current ownership.

**Keep card expansion paused.** The clearest risk is a rule that must be
edited in two places to keep the game consistent. For example, a new
target filter could work during casting and silently skip a required
recheck during retargeting. The clearest measured difference is between
template and IR cost acceptance. The two problems call for different fixes.

| Reviewed questions | Duplicated policy | Shared owner | Different contracts |
| ---: | ---: | ---: | ---: |
| 44 | 12 | 19 | 13 |

Counts describe the questions below. Several involve the same code.
They do not estimate a defect rate or the fraction of the engine left
to refactor. The [next steps](#refactoring-order-and-acceptance-checks)
prioritize consequences of drift and the cost of verifying a change.

## Scope and method

Reviewed library code at `ad42b2a`. The [module guide](OWNERSHIP.md)
is the entry point for each path. The tables below follow decisions
across producers, consumers and tests in all ten domains. Read each row
as a question about a particular set of inputs. Tests named in the last
column are evidence for the behavior they exercise. A gap marks a
comparison still needed, even if there are tests on either side.

- **Duplicate** means multiple places implement a policy. Extract just
  the common decision and keep caller-specific errors and timing.
- **Shared** means callers already use a common owner. Some must sample
  the world again after a pause, replacement, departure or zone change.
- **Distinct** means the inputs, purpose or contract differ. This includes
  independent expected results in Oracle. Preserve that independence.

Reproduce from the project root with Elixir and the test dependencies.

```sh
elixir scripts/architecture/decision_scan.exs > /tmp/preme-decisions.tsv
MIX_ENV=test mix run scripts/architecture/cost_overlap.exs
MIX_ENV=test mix run scripts/architecture/copy_overlap.exs
MIX_ENV=test mix run scripts/architecture/hybrid_overlap.exs
MIX_ENV=test mix run scripts/architecture/mana_action_overlap.exs
```

The [scanner](../../scripts/architecture/decision_scan.exs) read all 273
Elixir files under `lib`, including tooling. It found 15,424 explicit
clauses, 237 groups with matching printed arguments, guards and bodies
across files, and 229 names occurring in multiple files. Groups overlap.
For example, two zone helpers have different names but the same body.
Conversely, two copy helpers with the same name delegate to one owner.

These are search results, **not a count of duplicated rules**. The scan
keeps variable names, ignores the enclosing function name for body
comparison, does not expand macros or resolve aliases, and misses inline
or differently expressed checks. The name pass groups across arities.
Neither pass measures agreement. I also traced callers, related event
and cost tags, and separate branches within large modules. This is a
domain-wide review of selected contracts. There is no claim that every
clause or interaction was classified. Do not use group counts as a gate.

Paths below are relative to [lib/preme](../../lib/preme). Test stems refer
to [test/preme](../../test/preme) with the suffix `_test.exs`.

## 1. Card compilation and IR validation

| Decision | Class | Implementations and consumers | Evidence or missing check |
| --- | --- | --- | --- |
| Which repeated cost kinds are rejected in both routes? | Duplicate | [Slots.check_unique_costs](../../lib/preme/templates/slots.ex) and [Validator.validate_unique_cost_kinds](../../lib/preme/ir/validator.ex) each maintain an ordered list. The validator also serves spells and optional costs. | [Pair probe](../../scripts/architecture/cost_overlap.exs) below. Preserve first-error order for lists with several violations. |
| Does a parsed phrase have to express every executable IR combination? | Distinct | Slots recognizes a text subset. Validator admits structured costs. ActivationCost and CostFeasibility check the actual board. | Seven divergent pairs below. A broader grammar is a separate support decision. |
| Can a turn-face-up action pay this kind of cost? | Shared | Validator checks spell syntax then TurnFaceUpCost. CostDemands and SpecialActions use its categories. | `stack/turn_face_up_cost`, `turn_face_up_validation` |
| Is this permanent counter name supported? | Shared | Validator's local predicate forwards binary names to Characteristics.valid_permanent_counter_kind?. | Keep type guards at the boundary. Gap for a generated name corpus across text and IR. |

### What the cost discrepancy means

The probe parses 18 individual activated cost phrases, validates their
IR and compares all 324 ordered pairs. Both routes accepted 306 pairs
and rejected 11 with the same error tag. The parser rejected seven
pairs accepted by the IR validator. All seven repeated the same phrase.
Each also passed validation as a complete synthetic activated ability.

| Repeated cost | Direct activation with two counters, two other creatures and one red card in hand |
| --- | --- |
| Exile self, exile self from graveyard, return self | Each failed with `:unpayable_cost`. The graveyard case starts there. A source cannot leave twice. |
| Return a controlled creature | Payment committed. Hand size rose from one to three. |
| Reveal a red card | Payment committed with the single card still in hand. |
| Add a +1/+1 counter to self | Payment committed. Two counters became four. |
| Remove a +1/+1 counter from self | Payment committed. Two counters became zero. |

The probe follows payment prompts through activation, without resolving
the stack. It establishes no published-card reachability. Unifying by
taking the union of prohibitions would lose four working cases. Taking
the intersection would silently expand the grammar. Preserve both sets
of accepted inputs during extraction. Keep the one-random-discard
restriction at combined spell lock even when every line passes alone.

## 2. Casting, activation and payment

| Decision | Class | Implementations and consumers | Evidence or missing check |
| --- | --- | --- | --- |
| How many random discard demands are supported? | Duplicate | Slots and Validator count within a list. HandPlan.check_random_limit counts the locked spell and is called by Stack and CostFeasibility. Share the predicate, retain both observation points. | `payment_witness`, pair probe |
| Which cards may be reused for a reveal? | Duplicate | CostCandidates.spell, special_action and activation each clear exclusions for reveals. HandPlan gives each reveal a separate pool. Candidate filtering can invalidate a legal plan before matching. | `hand_payment`, `stack/hand_plan`. Gap for identical reveal and discard permutations on all routes. |
| Can a choice leave a complete assignment? | Shared | CostDemands supplies pools to DeparturePlan, TapPlan and CounterPlan through CostAssignment and feasibility checks. Each resource has its own sharing rules. | `payment_witness`, `stack/departure_plan`, `stack/tap_plan`, `stack/counter_plan` |
| Is the remaining life sufficient? | Duplicate | ActivationCost.check_element, Effects.OptionalPayment.check_optional_life_cost and CostFeasibility.check_spell_life_costs implement comparisons also covered by CostFeasibility.can_pay_life?. SpecialActions uses the helper. | `optional_payment`, `planner_review_fixes`. Gap across negative, zero and exact balances with prior payments. Keep route-specific errors. |
| Which concrete payments does a hybrid symbol allow? | Duplicate | ManaCost.expand_hybrid_entry and ManaPool.expand_hybrid_symbol implement both splits. Stack offers choices. ManaPool normalizes and rejects unsubstituted X before testing availability. Keep Oracle.ManaPlanning independent. | [Hybrid probe](../../scripts/architecture/hybrid_overlap.exs) checked 18 costs against enumeration and 1,440 pool decisions. No differences. Order, tags, restrictions and snow remain separate checks. |
| Which mana permissions survive a refresh? | Distinct | CastCost.lock combines live effects with the cast plan. Stack keeps the original plan permission for resumed prompts. | [Nested payments](../../scripts/architecture/nested_payments.exs) and [cycle 54 regression](cycle-54.md#verification) |
| Can a retained activation still be paid after undo? | Distinct | ManaRollback supplies history to RollbackPlan, ResourcePlan and ObjectDependencies. Current feasibility lacks that history. | `mana_prerequisite`, `stack/rollback_plan`, `stack/resource_plan`, `stack/object_dependencies` |

## 3. Targeting and object eligibility

| Decision | Class | Implementations and consumers | Evidence or missing check |
| --- | --- | --- | --- |
| Does a filter depend on one of these slots? | Duplicate | [Stack](../../lib/preme/stack.ex) prunes deferred specs transitively. [Targeting](../../lib/preme/targeting.ex) checks later choices and unchanged targets after retargeting. Both traverse attachment, exclusion and controller references through AND, OR and NOT. | `target_announcement`, `batch_g_retarget_projection`. Gap for the same nested filters against all three consumers. |
| Which target keys can coexist? | Shared | TargetGroup.maximum, advance and survives? express distinct stages of the constraint. Targeting.valid_combinations supplies legal combinations to LegalActions. | `stack/target_group`, `stack/target_plan` |
| What division is retained? | Shared | Projection.Details.slot_kept_division reads saved shares or calls Targeting.slot_kept_division. The projection must use the prompt's saved selection. | `batch_g_retarget_projection`, `stack/division` |
| Can a filter ever match a player versus does it match this player now? | Distinct | IR.TriggerReferences checks static reference availability. Targeting and Predicate use actual objects, restrictions and chosen slots. | `trigger_contract`, `target_announcement`. Keep static checks independent of game state. |

## 4. Continuous effects and characteristics

| Decision | Class | Implementations and consumers | Evidence or missing check |
| --- | --- | --- | --- |
| Does a copy base override the printed base? | Duplicate | [GameObject](../../lib/preme/game_object.ex) and [LKI](../../lib/preme/lki.ex) test battlefield, face up and a CardDefinition. One reads metadata and one reads a saved field. | [Copy probe](../../scripts/architecture/copy_overlap.exs) compared all eight combinations of zone, orientation and override. Both adapters matched. Never replace a saved value with a fresh lookup. |
| Which copy exceptions apply? | Shared | Effects.Copy supplies source identity to Layers.apply_copy_exceptions. The empty exception shortcut needs no second transformer. | `vintage_entry_identity` checks related copy behavior. Add direct exception parity if editing this path. |
| Which basic land abilities exist? | Shared | Layers and Templates.RuntimeSemantics use Characteristics.intrinsic_land_abilities. The latter annotates for display. | Gap for comparing displayed and live subtype combinations. |
| May a layer skip dependency analysis? | Shared | Layers.Dependency.apply_group and next ask DependencySolver.dependency_free_group?. The solver chooses sink components on the dependency path. | `layers/dependency_solver`, `layer_dependency` |

## 5. Events, replacements and prevention

| Decision | Class | Implementations and consumers | Evidence or missing check |
| --- | --- | --- | --- |
| Can a proposed card enter, should it go to the graveyard, or should it stay put? | Duplicate | [Replacements.lower_move_zone](../../lib/preme/replacements.ex) and [EventPipeline.execute_move_zone](../../lib/preme/event_pipeline.ex) both check face-down state, chosen face, card types, origin and lost controller. Each needs its own snapshot. | `quality_gate_review_fixes`, `quality_gate_run4_review_fixes`. Gap for paired decisions on the same and changed facts. |
| How much of a finite shield can each hit use? | Shared | Replacements gathers unfinished subevents and other applicable replacements. PreventionSplit decides whether to ask and checks the answer. Plan tracks consumption across pauses. | `replacements/prevention_split`, `prevention_overlap`, `replacements_plan` |
| Are alternative replacements interchangeable versus are separate damage hits interchangeable? | Distinct | Replacements.interchangeable? compares candidate modifications or commuting effects. PreventionSplit considers damage items and what survives. An identical effect does not imply identical surviving hits. | `prevention_overlap`, [cycle 49](cycle-49.md) |
| Which counters match a requirement? | Distinct | Replacements.counter_kind_matches? accepts an explicit wildcard or equality. Triggers.Subjects also treats an omitted requirement as unrestricted. | Gap for nil versus explicit wildcard at each decoder. Preserve omission semantics until verified. |

## 6. Triggers and collection

| Decision | Class | Implementations and consumers | Evidence or missing check |
| --- | --- | --- | --- |
| Which alternatives can describe one observation? | Shared | Validator calls Triggers.Definition.validate. Collection asks Definition.units. Occurrences.select uses the same domain lookup and unions by occurrence identity. | `triggers/definition`, `triggers/occurrences`, `trigger_contract` |
| When and how much damage did this source deal? | Shared | Collection.prepare_damage indexes executed hits once in DamageBatch. Candidates, totals and scheduling read the batch. | `triggers/damage_batch`, `trigger_collection`, `trigger_order` |
| Which observer and last known information apply? | Shared | Observer.identify and last_known select by pass. Collection supplies before and after information. Queue checks live losses and limits separately. | `triggers/observer`, `trigger_snapshot` |
| Is the requested amount available versus is a subject reference available? | Distinct | IR.TriggerAmounts and TriggerReferences both require support across alternatives. Numeric payloads and player or object identities have different availability. Queue.resolve_triggering_player_id already delegates to IR.Eval. | `trigger_contract`. For a new event, exercise both the validator and actual queued payload. |

## 7. Combat

| Decision | Class | Implementations and consumers | Evidence or missing check |
| --- | --- | --- | --- |
| Which attacks satisfy restrictions and obligations? | Shared | Attacks.prepare supplies facts. AttackDeclaration.new and validate use one plan for options and the complete answer. | `combat/declarations` compares legal declarations against an independent scorer. |
| Can this blocker block this attacker? | Shared | Blocks.options, validation and mandatory block search use BlockPair.legal? or validate. Legal pairs alone cannot establish declaration legality. | `combat/declarations`, `combat/block_company` |
| How many blockers does menace require once blocked? | Duplicate | [Blocks.validate_menace_requirements](../../lib/preme/combat/blocks.ex) rejects exactly one. [Blocks.groups](../../lib/preme/combat/blocks.ex) separately assigns a minimum of two for BlockRequirements. | `batch2_rules`, `combat/block_requirements`. Gap for a shared minimum tested with zero, one, two blockers and a maximum of one. |
| Which creatures strike and how much must they assign? | Shared | DamageStep owns first and regular step eligibility. DamageAssignment supplies attacker offers, answer checks and trample checks to Damage. | `combat/damage`, `combat/trample` |
| Is assigned damage lethal versus should a creature be destroyed? | Distinct | DamageAssignment uses assignment facts and other attackers' contributions. SBA uses damage actually marked, deathtouch history, current toughness and indestructibility. | `batch2_rules`, `combat/trample`. Do not reuse an assignment threshold to decide destruction. |

## 8. Zone changes and object identity

| Decision | Class | Implementations and consumers | Evidence or missing check |
| --- | --- | --- | --- |
| Whose hand, library or graveyard receives the object? | Duplicate | [Replacements.normalize_private_zone](../../lib/preme/replacements.ex) and [EventPipeline.normalize_owner_zone](../../lib/preme/event_pipeline.ex) both substitute the owner. Effects.Movement additionally sets position. | `quality_gate_review_fixes`. Include foreign destinations and replacement redirects in the first extraction. |
| Who controls entry and who selects an ordering? | Shared | Effects.ZoneMove uses ZonePlan.controller and owner_order. EventPipeline.GraveyardOrder handles actual simultaneous moves and checks surviving cards again. | `effects/zone_plan`, `batch_g_departure_refresh`. Keep chooser, owner and controller distinct. |
| Should a move be offered versus how is it executed? | Distinct | ZonePlan.offer? filters choices including departed tokens. EventPipeline.execute_move_zone also handles same-zone repositioning and token restrictions. A suppressed offer cannot define all event behavior. | `effects/zone_plan`, `engine_core` |
| Does an object retain its ID? | Shared | EventPipeline preserves it on repositioning. A real zone change uses GameObject.reset_for_zone. LKI keeps the old observation. Predicates choose the live or saved adapter. | `engine_core`, [copy probe](../../scripts/architecture/copy_overlap.exs). Add paired redirect and reposition cases before changing entry logic. |

## 9. State-based actions and game progression

| Decision | Class | Implementations and consumers | Evidence or missing check |
| --- | --- | --- | --- |
| Is this player still present and playing? | Duplicate | GameStart, EventPipeline, EventPipeline.GraveyardOrder, Layers and multiple Effects modules match an existing player with lost? false. Replacements and Triggers.Queue separately check an existing loss. | `game_start`, `batch_g_departure_refresh`. Test present, lost and missing explicitly. For missing IDs both positive predicates are false. |
| Who is subject to the legend rule after a departure? | Shared | SBA.player_legend_groups and live_legend_candidates call legendary_permanent_for?. The latter also checks current zone and name. | `batch_g_departure_refresh` |
| Should a player lose versus should a lost player be skipped? | Distinct | SBA.detect_player_losses checks reasons and RuleEffects.cant_lose?. GameState.apnap_order and next_player use recorded status and ordering. | `engine_core`, `game_start`. Keep eligibility separate from player rotation. |
| When should pending triggers or another state-based check run? | Shared | Turn.pass_priority and both priority grant paths enter SBA.check_and_continue. Their callbacks have different obligations for preserving passes. | `engine_core`, `trigger_order`. Gap for comparing interrupted cleanup and priority with the same state change. |

## 10. Legal actions, projections and automated play

| Decision | Class | Implementations and consumers | Evidence or missing check |
| --- | --- | --- | --- |
| Does an activation pass the common entry checks? | Duplicate | [Stack.quick_mana_ability_eligible?](../../lib/preme/stack.ex) and [activate_mana_ability](../../lib/preme/stack.ex) assemble similar checks from shared helpers. LegalActions skips constructive execution for simple battlefield mana costs. The non-mana prefilter also repeats gates before execution. | [Mana action probe](../../scripts/architecture/mana_action_overlap.exs) below. Keep partial search distinct from definitive rejection. |
| Is a candidate actually completable? | Distinct | LegalActions builds candidates and tries Engine.handle_action. PaymentPlanner probes may be inconclusive. Heuristic.can_likely_block? uses a player's view to rank options. | `search_review`, `legal_actions_timing`, `mana_ability_lock`. Never supply hidden state to make a heuristic exact. |
| Who can see a card or event? | Distinct | Projection.Events implements visibility. Oracle.Checks independently reconstructs authorized viewers and zones. Its similar predicates are deliberate test independence. | `vintage_event_filter`, `batch_d_projection`, `vintage_private_search`. Keep expected results independent. |
| Which mode combinations should be tried? | Distinct | LegalActions enumerates subsets for search. Oracle.StepExecutor enumerates explicit scenario answers. ModeSpec validates actual choices in Stack and Triggers. | `stack/mode_spec`, `driver_api`. Keep answer ordering in drivers and admissibility in the engine. |

The mana action probe compares action membership with a committed mana
gain across tap, sacrifice self and their combination, two permanent
types, tapped status, control duration and controller. All 48 agreed
with 14 accepted and 34 rejected. This bounds the ordinary priority
window only. It does not cover nested payments, locks or changes during
a prompt. The quick path is a maintenance risk with no divergence
demonstrated by these cases.

## Refactoring order and acceptance checks

1. **Zone entry and owner normalization.** Extract the common choice
   between allowing, redirecting and dropping a move. Preserve separate
   reads at replacement planning and execution. Enumerate owner, origin,
   destination, face, controller status and card type. Test a changed
   destination between stages and unchanged IDs on repositioning.
2. **Slot dependencies.** Give the filter traversal one home near
   TargetSpec. Enumerate nested boolean expressions and slot sets.
   Keep Stack's transitive deferral and Targeting's revalidation separate.
3. **Cost vocabulary.** Share repeated-kind predicates with explicit
   context and error order. Preserve the 324 pair results and seven
   engine traces. Cover multiple simultaneous errors and combined
   spell lines. Follow with reveal eligibility and life balance checks.
4. **Activation and mana.** Share the common eligibility checks while
   retaining full validation and error order. Test both windows and
   failed locks. Extract hybrid arithmetic with explicit order and
   deduplication tests before changing what prompts display.
5. **Smaller policies.** Centralize menace minimum, copy-base selection
   and player status independently. Use local truth tables and a live
   consumer test for each. Do not introduce a general rules registry.

Before expansion, revisit remaining gaps with a fresh review, check
each changed path against its consumers and rerun the full comparison.
A shared helper alone is insufficient if callers can bypass it. Extend
this inventory when a failure reveals an unlisted decision. Keep the
Oracle and independent enumerators separate from production helpers.
