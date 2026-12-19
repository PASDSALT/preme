## 1. Architecture & Boundaries

- **Pure functional core (`lib/preme/`):** Deterministic pure functions over an immutable, serializable `%Preme.GameState{}` with an explicit PRNG and zero OTP processes, ETS tables, or process-dictionary state.
- **Opaque state & driver boundary (D16):** Drivers (the oracle adapter in Batch 1, a `:gen_statem` game server later) hold `%Preme.GameState{}`, pass it to `Preme.Engine`, and read views through `Preme.Projection` (plus a dedicated setup constructor `Engine.from_setup/2`). No module under `Preme.*` may reference `Preme.Oracle.*` or any other driver.
- **No card data in `lib/` (D18):** Zero card names and zero card-specific rules appear in code or data under `lib/`. Only rules-defined intrinsics exist in the engine: basic land type mana abilities (CR 305.6) and, in later batches, predefined tokens (CR 111.10).
- **N players in the model (D17):** Seating is `turn_order: [Player.id()]`; priority passing and APNAP ordering iterate over `turn_order`. Only 1v1 is tested by the oracle (D1).
