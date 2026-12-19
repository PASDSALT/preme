## 4. Event Pipeline (`Preme.EventPipeline`, `Preme.Events`)

Every state mutation flows through a 3-stage pipeline:

```
event(s) ──► 1. apply_replacements (CR 614/616) ──► 2. execute ──► 3. collect_triggers (CR 603)
```

- **Replacements, execution hooks & trigger collection (CR 603, 614, 120.3f, 702.2b, 702.12b):** `Preme.Replacements.apply/2` handles CR 122.1d stun counters on `UntapPermanent` and compiled CR 614.1d ETB replacement abilities (`event: :enters_battlefield, applies_to: :self, replace_with: :enters_tapped`—continuous ETB replacements, *not* CR 614.15 self-replacements, avoiding PIE finding #1) on `MoveZone{to: :battlefield}`. Executing `DealDamage` with `amount > 0` looks up source characteristics (controller, `:lifelink`, `:deathtouch`) via `Characteristics.get(state, source_id)` with fallback to `state.lki[source_id].characteristics` (CR 113.7a / 608.2h), aggregates lifelink per `{source_id, beneficiary}` across the simultaneous batch (CR 119.9, 702.15b/e) into separate `LifeChange` events, and marks `damaged_by_deathtouch?: true` on damaged creatures (CR 702.2b). Executing `DestroyPermanent` is a no-op on `:indestructible` permanents (CR 702.12b). Stage 3 calls `Preme.Triggers.collect(before_state, all_emitted, after_state)` to queue `%Preme.PendingTrigger{}` entries (CR 603.2; replaced/prevented events never reach Stage 3 per CR 603.2g). Batches 3–4 add `%Preme.Events.{AddCounter, CreateToken, ScryCompleted, TriggerQueued, TriggerStacked, TriggerRemoved, CounterStackObject, RegisterContinuousEffect, ExpireContinuousEffects}` to the existing event structs.
- **Simultaneous batch primitive (avoiding PIE findings #6, #7, #18):** `EventPipeline.apply_all_and_continue/4` snapshots pre-batch LKI once before mutating, applies all events simultaneously, collects triggers across the batch, and invokes the serializable continuation. Later batches plug APNAP choice gathering into this seam.
