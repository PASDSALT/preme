# Decision-Model Playtest Harness & Initial Campaign Findings

**Date:** 2026-12-16\
**Baseline commit:** `b7ba2fa` (`master`)\
**Harness modules:** `lib/preme/playtest/` + `scripts/playtest.exs`

This document records the reusable decision-model playtesting harness built for PREME and the complete results and engine findings from the initial Vintage / Foundations playtest campaigns (1,275+ games, 11,734 / 12,900 playable Vintage cards decked, 7,391 played, 43 / 48 `Preme.Prompt` kinds hit).

---

## 1. Harness Architecture & Reuse

### Modules
- `Preme.Playtest.DeckBuilder` — Coverage-weighted 60-card 2- and 3-color deck builder (including nonbasic lands, MV 7+ / alt-cost / suspend / multi-face spells, and 10 mechanic stress clusters) plus `build_deck_from_list/4` for constructed torture gauntlets. Caches compiled `CardStore` to `_build/playtest_card_store_v1.etf` (~0.6s reload vs ~41s cold load).
- `Preme.Playtest.StateFormatter` — Compact, token-efficient `Projection.for_player/2` serializer (grouped basic lands, untapped mana count, compact Changeling subtypes, recent events, legal action descriptions).
- `Preme.Playtest.Policy` + backends:
  - `Heuristic` (`--policy heuristic`) — $0 deterministic baseline and fallback across all 48 `Preme.Prompt` kinds.
  - `GeminiDecision` (`--policy jev | jev-preview | gemini2 | gemini1`) — Pure-Elixir `:httpc`/`:ssl`/`:JSON` client for both **TypeSafe Jev** (`POST https://api.typesafe.ai/v1/systemone`, `JEV_KEY`, `$0.042 / 1M` input tokens, `$0` output) and **Google Gemini Decisions** (`POST https://generativelanguage.googleapis.com/v1beta/decisions`, `GEMINI_API_KEY`, `$0.10 / 1M` input tokens). Supports priority actions + all 6 prompt families via `noul`/`choice`/`score`, shuffled neutral option keys, temperature sampling, sliding-window TPM pacing (`--tpm`), `Retry-After` backoff, and Oracle-enriched turn auditing (`--audit`).
  - `LocalQwen` (`--policy qwen`) — Anthropic Messages client for local OpenAI/Anthropic-compatible endpoints (`OMLX_KEY` / `OMLX_URL`, e.g. `Qwen4-35B-A3B`).
- `Preme.Playtest.Invariants` — Zero-false-positive per-step and sampled checks:
  - Zone-object bijection & `obj.zone` consistency
  - All-viewer (`turn_order ++ [:spectator]`) `Projection.for_player/2` & `Projection.filter_events/4` contract checks (no structs, no `:entity_id`, no `{SELF}`/`{GRANTOR}` placeholders)
  - `Projection.omniscient/1` crash check, `GameState.to_binary/from_binary` round-trip equality, `Layers.evaluate_snapshot/1` determinism
  - CR 734.1 shadow `:cancel` + exact `before_state` restoration diff (`:rollback_state_leak`) + mana-then-`:cancel` / `{:cancel, keep: :all}` probes
  - CR 104.3a / CR 800.4a shadow departure probes in `N >= 3` live-player games (verifying concessions are never rolled back across `:cancel`)
  - Sampled shadow-probing of all confirmed-legal non-pass actions (`check_shadow_legal_actions/6`)
  - Single-step duplicate event detection (`:duplicate_move_zone_event`, `:duplicate_counter_event`, `:duplicate_cast_spell_event`, `:duplicate_resolve_spell_event`, `:duplicate_resolve_ability_event`)
  - Life-total vs `%Events.LifeChange{}` delta consistency (`:life_change_event_mismatch`)
  - Post-SBA live-player priority/prompt/game-end and dangling-attachment invariants
- `Preme.Playtest.Runner` — N-player game loop (`2..4+` seats), `AutoPass`, optional Arena-style `--smart-pass` vs full-control `--no-smart-pass`, `PaymentPlanner.auto_pay/3` (`:auto` then `:all_sources`), cancel-loop guards, optional live mid-game concession fuzzing (`--concede-prob`, `--concede-min-turn`), per-step engine timing telemetry (`max_engine_call_ms`), per-turn `--live` ticker, and Oracle-enriched complex-turn auditing (`--audit`).
- `Preme.Playtest.Coverage` & `Preme.Playtest.Reproducer` — Persistent `coverage.json`, `games.jsonl`, and zero-API deterministic `.etf`/`.json` reproducer bundles + `--verify`.

### Example Commands

```bash
# Local $0 heuristic 4-player torture gauntlet with live departures
mix run scripts/playtest.exs \
  --policy heuristic --pool vintage --players 4 \
  --cluster gauntlet --concede-prob 0.008 --concede-min-turn 5 \
  --no-smart-pass --games 8 --seed 11000 --concurrency 4

# Jev full-control Vintage stress sweep with Oracle-enriched auditing (requires JEV_KEY)
mix run scripts/playtest.exs \
  --p1 jev --p2 jev --pool vintage --cluster stress \
  --no-smart-pass --games 200 --seed 15000 --concurrency 16 \
  --max-turns 22 --max-steps 850 --audit --audit-backend jev \
  --out-dir _build/playtest_runs/vintage-follow-up

# Jev 3p/4p multiplayer + mid-game departure fuzzing
mix run scripts/playtest.exs \
  --policy jev --pool vintage --players 4 --cluster gauntlet \
  --concede-prob 0.006 --concede-min-turn 5 --no-smart-pass \
  --games 60 --seed 16000 --concurrency 16 --audit --audit-backend jev \
  --out-dir _build/playtest_runs/gauntlet-follow-up

# Zero-API deterministic replay & verification of a saved reproducer bundle
mix run scripts/playtest.exs --pool vintage --verify path/to/bundle.etf
```

---

## 2. Model Comparison & Campaign Summary

### Model Benchmarks (Head-to-Head & Throughput)
- **`gemini-decision-2` vs local `Qwen4-35B-A3B`:** `gemini2` won **6–0** (1 Foundations + 5 Vintage; `p50 ~290ms`, 0 errors).
- **`gemini-decision-1` vs local `Qwen4-35B-A3B`:** `gemini1` won **3–1–1** (5 Vintage; `p50 ~288–353ms`).
- **`jev-latest` (`jev-1.14.0`) vs `gemini-decision-2` (seat-swapped Vintage):** **`jev` 2 — `gemini2` 1 — 1 draw** (`jev` swept both legs of seed 3000; `gemini2` won Leg 1 and led 20–4 at turn cap in Leg 2 of seed 3001).
- **Throughput & cost:** Jev averaged **100–125ms p50** at `concurrency=15–16` with **0 API errors / 0 429s** across ~187,000 calls (**~$0.009–$0.011 per full-control audited Vintage game** at `$0.042 / 1M` input tokens). Gemini free tier is capped at 50k input TPM (`--tpm 45000`).

### Vintage Coverage Reached (Union of 1,275 Games)

| Campaign | Mode | Games | Decked / Played | Prompts | Est. Jev Cost |
|---|---|---:|---:|---:|---:|
| `vintage-stress-01` | 2p broad Vintage (10 stress clusters, `--no-smart-pass`) | 820 | 11,430 / 6,697 | 42 | ~$7.90 |
| `vintage-mp-01` | 3p (100) + 4p (60), `--no-smart-pass`, live departures | 160 | 6,730 / 1,956 | 36 | ~$1.50 |
| `gauntlet-2p` | 2p 4x-playset (`layer_hell`, `stack_storm_cascade`, `replacement_gy_exile`) | 120 | 68 / 66 | 24 | ~$1.36 |
| `gauntlet-4p` | 4p all-4-archetype (`+ exotic_mechanics`) + live departures | 133 | 84 / 81 | 26 | ~$1.42 |
| Early Vintage (`vintage-01`, `vintage-jev`, `jev-vs-gemini2`) | 2p mixed | 42 | 1,000+ / 380+ | 29 | ~$0.05 |
| **Union Total** | | **1,275** | **11,734 / 12,900 (91.0%) · 7,391 (57.3%) played** | **43 / 48** | **~$12.23** |

**5 unhit `Preme.Prompt` kinds:** `:choose_card_name`, `:choose_cast_plan`, `:choose_play_permission`, `:choose_player`, `:remove_counters`.\
*(Static IR scan of the 12,900 playable cards showed 0 compiled emitters for `:choose_card_name` and `:choose_player` at `b7ba2fa`.)*

---

## 3. Confirmed `preme` Engine Findings

### Finding 1 — Systemic Event Duplication in `apply_all_with_batch_events/4` Continuations (9 sites)
- **Severity:** Correctness (event stream contract; D16 / `Projection.filter_events/4` / downstream trigger/driver consumers).
- **Discovery path:** Jev's turn auditor flagged Turn 15 of `seed=10067` (`gauntlet-2p`); inspecting the Turn 6–15 `Delay` → `Humility` → `Shardless Agent` → `Clone` log showed Step 136 (`Delay` resolving against `Shardless Agent` `#164`) emitting both `%Events.MoveZone{object_id: 164, new_object_id: 168, to: :exile, reason: :countered}` and `%Events.CounterStackObject{object_id: 164, new_object_id: 168}` **twice** in the same `Engine.handle_action/4` call. Adding `check_duplicate_events/4` to `Preme.Playtest.Invariants` subsequently caught **129 verified-reproducible occurrences** across `gauntlet-4p` and `vintage-stress-01`.
- **Root cause:** `Preme.EventPipeline.finish_batch_and_continue/5` (`lib/preme/event_pipeline.ex:620`) calls `batch_tail(state, new_events, k, prior_events ++ new_events, with_batch?)`, which invokes `apply(mod, fun, [next_state, kctx, caller_events, new_events])` (`lib/preme/event_pipeline.ex:721`). Thus `caller_events` **already includes `batch_events`** (matching how `resume_after_batch`, `resume_after_investigate`, and `resume_after_explore_event` pass `caller_events` directly). Nine continuations instead concatenate `caller_events ++ batch_events`, duplicating every event in `batch_events`:
  1. `lib/preme/effects/vm.ex:7954` — `resume_after_exile_and_suspend/4` (`Delay`, `Suspend`, `Doom's Time Platform`, `:exile_and_suspend`, `:counter_and_suspend`)
  2. `lib/preme/effects/vm.ex:7812` — `resume_after_living_swap_exile/4` (`Living End` / `Living Death` phase 1)
  3. `lib/preme/effects/vm.ex:7861` — `resume_after_living_swap_sacrifice/4` (`Living End` / `Living Death` phase 2)
  4. `lib/preme/effects/face_down.ex:121` — `resume_after_manifest_or_cloak_top/4` (`Reality Shift`, etc.)
  5. `lib/preme/effects/face_down.ex:161` — `resume_after_manifest_counters/4`
  6. `lib/preme/effects/face_down.ex:298` — `resume_after_manifest_or_cloak_hand/4` (`Scroll of Fate`, `Vannifar, Evolved Enigma`, etc.)
  7. `lib/preme/effects/face_down.ex:464` — `resume_after_manifest_dread_entry/4` (`Conductive Machete`, `Break Down the Door`, `Cursed Windbreaker`, etc.)
  8. `lib/preme/effects/face_down.ex:494` — `resume_after_manifest_dread_gy/4`
  9. `lib/preme/effects/face_down.ex:559` — `resume_after_manifest_dread_attach/4`
- **Minimal reproduction recipes (independent of `_build/` bundles):**
  - Cast `Delay` targeting any spell on the stack and let `Delay` resolve → single `Engine.handle_action/4` emits 2× `%Events.MoveZone{to: :exile, reason: :countered}` + 2× `%Events.CounterStackObject{}` with identical `object_id`/`new_object_id`.
  - Resolve `Suspend` targeting a creature → single transition emits 2× `%Events.MoveZone{to: :exile, reason: :effect}`.
  - Resolve `Reality Shift`, `Scroll of Fate`, `Vannifar, Evolved Enigma`, or any Manifest Dread card (`Conductive Machete`, `Cursed Windbreaker`, `Break Down the Door`) → single transition emits 2× `%Events.MoveZone{to: :battlefield, reason: :effect}` (and 2× graveyard move for Manifest Dread).
  - Resolve `Living End` with creatures in graveyard / on battlefield → phase 1 exile and phase 2 sacrifice `MoveZone` events are duplicated.
- **Fix summary:** Pass `caller_events` directly (instead of `caller_events ++ batch_events`) at all 9 sites.

### Finding 2 — `Preme.PaymentPlanner` Combinatorial Stall (2s–11.9s Single-Step) on Painlands & Filterlands
- **Severity:** Performance / usability (single `Engine.legal_actions_with_stats/2` calls stalling 2–12s on idle single-core CPU and returning false-`unsure` cutoffs on trivially uncastable spells; drove several 2p/4p games to 6–9 minute wall times).
- **Root cause:** Nonbasic painlands (mana abilities with damage or life-payment side effects such as `Karplusan Forest`, `Ifnir Deadlands`, `Brushland`, `Waterlogged Grove`, `Tarnished Citadel`, `Nurturing Peatland`, `Scabland`) and filterlands / filter rocks (`Captivating Cave`, `Skycloud Expanse`, `Golgari Signet`) trigger non-independent / nested search in `PaymentPlanner` without a fast upper-bound total-mana or color-reachability prune. Even when total available untapped sources are strictly less than the spell's mana value (or zero sources can produce a required color), `feasibility_with_budget/3` runs expensive engine-simulated search for every uncastable spell in hand.
- **Measured idle single-core reproductions (at `b7ba2fa`):**
  - **2× `Captivating Cave` + `Island` + `The Autonomous Furnace` (4 untapped lands, `seed=14188` step 421):** **`11,897 ms` idle single-core** (`12` payment attempts, **`unsure=6`**), timing out while failing to rule out `{7}{B}{B}` `Rise of the Dark Realms`, `{1}{B}{R}` `Demonic Dread`, and `{3}{B}` `Scavenging Scarab` on 4 lands.
  - **`Tarnished Citadel` + `Nurturing Peatland` + `Skycloud Expanse` + Convoke (`seed=14148` step 398):** **`4,988 ms` idle single-core** (`8` attempts, `unsure=4`; full game 9.2 min wall).
  - **`Brushland` + `Waterlogged Grove` + `Sprout Swarm` (`seed=14013` step 275):** **`3,575 ms` idle single-core** for just 3 payment attempts (`unsure=1`).
  - **`Island` + `Eroded Canyon` + `Karplusan Forest` (3 untapped lands, 0 castable spells, `seed=8213` step 313):** **`2,078 ms` idle single-core** (`7` attempts, `unsure=0`) — spent `230 ms` proving 3 lands can't pay `{6}{R}{R}` (`Utvara Hellkite`), `182–689 ms` proving lands with no `{B}` source can't pay `{3}{B}` (`Lurking Chupacabra`) or `{B}{B}` (`Yarok's Fenlurker`), and `191 ms` proving 3 lands can't pay `{3}{U}` (`Windscouter`).
  - **`Ifnir Deadlands` + `Ancient Amphitheater` + sacrifice-cost spells (`seed=8207` step 646):** **`2,369 ms` idle single-core** (`unsure=1`).

---

## 4. What Held Up Cleanly (0 Violations Across 1,275 Games)

- **0** `Engine.handle_action/4` or `PaymentPlanner.auto_pay/3` crashes.
- **0** zone-object bijection, projection/event-filter leak, `GameState.to_binary/from_binary` round-trip, or `Layers.evaluate_snapshot/1` determinism failures.
- **0** CR 734.1 `:rollback_state_leak` or `:shadow_confirmed_legal_*` failures.
- **0** `:life_change_event_mismatch`, `:dead_player_*`, `:single_survivor_not_finished`, `:concession_rolled_back`, or `:dangling_attachment_at_priority` failures across 3p/4p live and shadow departure testing.
- **Notable rules wins verified in transcripts:** CR 614.12 (`Humility` suppressing `Clone`'s copy replacement effect while keeping `Clone` alive as a 1/1), CR 613.7 (Layer 6 timestamp ordering where `Delay`-suspended `Shardless Agent` resolving after `Humility` retained Suspend's `Haste`), `Doubling Season` + `Liliana, Dreadhorde General` immediate ultimate (`:choose_keep_per_type`), `Aura Finesse` moving `Witness Protection` off `Snapcaster Mage` onto `Clone`, and 4-player mid-combat / mid-stack concessions.
- **Known harness limitation (non-engine):** 1 stall across the last 1,100 games (`seed=14110` on `:declare_blockers`, `{:all_prompt_answers_rejected, :declare_blockers}`), where `Runner.build_fallback_answers/4` only tried `%{}` and single-blocker maps rather than enumerating 2-blocker assignments for simultaneous menace + must-block constraints.
