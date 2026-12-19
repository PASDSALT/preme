## 22. Batch A for Drivers: Game Start (CR 103) & Deck Legality (D14)

Design note for starting a full game from decks (CR 103.1–103.6, 103.8a/c) and validating constructed decks against a parameterized card pool (CR 100.2a, 100.5, 108.2a–b, 113.6n, 114.5, D14). The driver (e.g., a `:gen_statem` game server in a separate application) builds directly against these public APIs, so both surfaces are intentionally small, pure, and stable.

### 22.1 Public Game-Start API (`Preme.Engine.new_game/1`, `Preme.GameStart`)

`Preme.Engine` adds a single pure entry point to start a game from player decks while keeping `Engine.from_setup/1` and `Engine.begin_game/1` intact for existing scenarios and unit tests:

```elixir
# Preme.Engine

@type new_game_spec :: %{
        required(:turn_order) => [Player.id()],
        required(:decks) => %{required(Player.id()) => [CardDefinition.t()]},
        required(:seed) => GameState.seed(),
        optional(:chooser) => Player.id() | nil,
        optional(:player_names) => %{optional(Player.id()) => String.t()},
        optional(:predefined_tokens) => %{optional(atom()) => CardDefinition.t()}
      }

@spec new_game(new_game_spec()) :: result()
```

- **Input validation (fail-closed, returning `{:error, reason}`):**
  - `spec` itself must be a plain map (`is_map(spec) and not is_struct(spec)`); structs are rejected with `{:error, :invalid_new_game_spec}`.
  - `turn_order`: must be a proper list with `length(turn_order) >= 2`, all unique player IDs, each `(is_atom(pid) and not is_boolean(pid) and pid not in [nil, :spectator]) or (is_binary(pid) and pid != "")` (rejecting booleans, `""`, `nil`, and `:spectator`).
  - `decks`: must be a plain map (`not is_struct/1`) with exact keys matching `turn_order` (missing player or unknown extra player rejected). Each deck must be a proper list of `%Preme.CardDefinition{}` satisfying the shared `Deck.Pool.eligible_card?/1` predicate: `layout: "normal"`, `supported?: true`, proper lists for `supertypes`, `types`, `subtypes`, and `abilities`, non-empty `types` consisting solely of traditional CR 205.2a card types (`:artifact`, `:battle`, `:creature`, `:enchantment`, `:instant`, `:kindred`, `:land`, `:planeswalker`, `:sorcery`—excluding typeless definitions and nontraditional types `:conspiracy`, `:dungeon`, `:phenomenon`, `:plane`, `:scheme`, `:vanguard`), and no nontraditional artifact subtypes (`"Attraction"`, `"Contraption"`; CR 100.2, 100.2d, 108.2a–b, 205.2a, 718.1). Any deck length `>= 0` is accepted here because constructed deck legality is enforced by `Preme.Deck` before game start (D14), while smaller decks are valid for testing CR 121.4 / 704.5b empty-library draws (`SCENARIOS.md`).
  - `seed`: must be `integer()` or `{integer(), integer(), integer()}` (`GameState.seed()`).
  - `chooser`: optional (`nil` if omitted). When provided, must be a member of `turn_order`; otherwise `{:error, {:invalid_chooser, chooser}}`.
  - `player_names`: optional plain map (`not is_struct/1`) `%{Player.id() => String.t()}` (defaults each player's display name to `to_string(pid)`); validated as a plain map whose keys are in `turn_order` and whose values are non-empty binaries.
  - `predefined_tokens`: optional CR 111.10 plain map (`not is_struct/1`, `CardStore.predefined_tokens(store)`), defaulting to `%{}`; validated as a plain map of non-boolean, non-nil atoms to `%Preme.CardDefinition{}`.
- **Omniscient returned events:** The event lists returned by `Engine.new_game/1` and `Engine.handle_action/4` are omniscient (unredacted—for example, `%Events.MoveZone{}` and `%Events.DrawCard{}` carry full `lki_snapshot` characteristics, `entity_id`, and exact library order). Drivers must not forward returned events directly to players or spectators as they are; per-viewer event filtering is added in batch B.
- **Chooser determination & determinism (CR 103.1):**
  - `new_game/1` initializes `%GameState{}` with `rng: GameState.init_rng(seed)`, `status: :pregame`, `phase: :pregame`, `step: :pregame`, `turn_number: 0`, `turn_order: turn_order`, `active_player_id: nil`, `priority_player_id: nil`, each player at `life: 20, starting_life: 20` (CR 103.4), and each player's deck placed in `{:library, pid}` in exact input list order (not yet shuffled, because CR 103.3 shuffles *after* the starting player is chosen).
  - When `chooser` is omitted or `nil`, the engine selects one player uniformly at random from `turn_order` via `GameState.pick_random/2` using `state.rng` (advancing `state.rng`). When `chooser` is provided (as the oracle adapter always does), `state.rng` is untouched at this step.
  - `new_game/1` immediately returns `{:awaiting_input, chooser_id, %Prompt{kind: :choose_starting_player}, state, []}`. From that point on, the driver interacts exclusively through `Engine.handle_action(state, player_id, action, opts)` (starting with `{:respond, answer}` or `{:respond, prompt_id, answer}`).
  - Given the same `decks`, `turn_order`, `seed`, `chooser`, and sequence of actions, the engine is 100% deterministic.
- **Compatibility with `from_setup/1` and `begin_game/1`:**
  - `Engine.from_setup/1` and `step: :pregame` remain unchanged.
  - `Turn.begin_game/1` adds a guard rejecting `%GameState{status: :pregame, pending_prompt: %Prompt{}}` with `{:error, :prompt_pending}` so a game started via `new_game/1` cannot bypass CR 103.1–103.5.

### 22.2 Game-Start Lifecycle, Turn Structure Integration & Serialization

All CR 103.1–103.5 orchestration lives in a new pure module `Preme.GameStart`.

- **Zero new `GameState` or `Player` struct fields (`format_version` stays `2`):**
  - `GameState.@type t` widens `active_player_id` to `Player.id() | nil` (already handled defensively in `Eval` and `Triggers`), representing the pre-CR 103.1 state before a starting player is chosen.
  - All in-flight mulligan state (`undecided`, `declarations`, `bottom_queue`, `next_undecided`, `mulligans_taken`) lives solely inside the active `%Prompt{continuation: {Preme.GameStart, fun, ctx}}`, mirroring `Turn`'s `:opening_hand` continuation design. Because `ctx` contains only atoms, integers, lists, and maps (zero closures, zero runtime-minted atoms), `GameState.to_binary/1` and `GameState.from_binary/1` round-trip cleanly at every pregame prompt.
  - `GameState` exposes two small pure helpers used by `GameStart`: `GameState.rotate_to_first/2` (already private in `GameState`) and `GameState.pick_random/2` (using `:rand.uniform_s/2` over `state.rng`).
- **Exact CR 103 sequence:**
  1. **CR 103.1 — Starting player (`:choose_starting_player`):** `chooser_id` selects `starting_player_id` from live players in `turn_order`. Emits `%Events.StartingPlayerChosen{chooser_id, starting_player_id, turn_order: rotated}` through `EventPipeline`, whose Stage 2 rotates `state.turn_order` via `GameState.rotate_to_first(state.turn_order, starting_player_id)` (preserving clockwise seating for N players, D17) and sets `state.active_player_id = starting_player_id`.
  2. **CR 103.3 — Shuffling decks into libraries:** Emits `%Events.ShuffleLibrary{player_id: pid}` for each active player in the new `turn_order` through `EventPipeline.apply_all/2`.
  3. **CR 103.4 & CR 103.5 — Initial draw:** Players already start at 20 life. Emits 7 `%Events.DrawCard{player_id: pid}` events per active player in `turn_order` through `EventPipeline.apply_all/2`. No `CardsShown` events are emitted (hands stay private to owners, libraries stay hidden). If a deck has `< 7` cards, `DrawCard` draws what exists and sets `player.drew_from_empty_library?: true` (CR 121.4); since no SBAs run during `:pregame` or `:untap`, that player loses at Turn 1 upkeep's first SBA check (CR 704.5b).
  4. **CR 103.5 — Mulligan rounds:**
     - Initial `undecided` is all active players in `turn_order` for whom `can_mulligan?(state, pid)` is true (`Zones.count(state, {:hand, pid}) > 0`), with `mulligans_taken` initialized to `0` for each player.
     - **Declaration phase:** Prompt each player in `undecided` in `turn_order` (starting with the starting player) with `:mulligan_decision` (`:keep` or `:mulligan`), recording `%Events.MulliganDecision{player_id, decision, mulligans_taken}` via `EventPipeline`. Neither shuffling nor drawing occurs until every player in `undecided` has declared.
     - **Simultaneous mulligan execution:** Players who declared `:keep` lock in their hand and leave `undecided` permanently (never prompted again). If no player declared `:mulligan`, mulligans finish immediately. Otherwise, all players who declared `:mulligan` (`mull_ids`, in `turn_order`) take their mulligan simultaneously before the next declaration round:
       - Move every card in `{:hand, pid}` back to `{:library, pid}` (`%Events.MoveZone{to: {:library, pid}, position: :top, reason: :mulligan_return}`),
       - Increment `mulligans_taken[pid]` by `1`,
       - Emit `%Events.ShuffleLibrary{player_id: pid}`,
       - Emit 7 `%Events.DrawCard{player_id: pid}` events.
     - **Immediate per-mulligan bottoming (CR 103.5 / CR 103.5c):**
       - `bottom_count(state, mulligans_taken)`: in a 2-player game (`length(state.turn_order) == 2`), `mulligans_taken`; in a multiplayer game (`length(state.turn_order) > 2`), `max(0, mulligans_taken - 1)` per CR 103.5c (free first mulligan).
       - `actual_count = min(bottom_count, Zones.count(state, {:hand, pid}))`.
       - For each `pid` in `mull_ids` (in `turn_order`) with `actual_count > 0`, prompt `:mulligan_bottom` for exact `actual_count` distinct cards from `{:hand, pid}` in library order (top to bottom). On valid response, emit `%Events.MoveZone{object_id: oid, to: {:library, pid}, position: :bottom, controller_id: pid, reason: :mulligan_bottom}` in list order (so the first chosen card sits above the second and the last chosen card ends up bottommost, CR 401.4) without emitting `CardsShown`.
     - **Loop termination & zero-card limit:** After `bottom_queue` empties, compute `next_undecided = Enum.filter(mull_ids, &(live_player?(state, &1) and Zones.count(state, {:hand, &1}) > 0))`. A player who took a 7th mulligan in 1v1 (or 8th in multiplayer, or bottomed their entire `< 7`-card hand) now has 0 cards in hand and is automatically excluded from `next_undecided`—they are never asked another mulligan question. If `next_undecided != []`, start the next declaration round; otherwise hand off to CR 103.6.
  5. **CR 103.6 — Opening-hand actions:** `GameStart` calls `Turn.begin_opening_hand_actions(state, events)` (shared with `Turn.begin_game/1`, preserving all accumulated pregame events). Every live player in `turn_order` (starting with the starting player) is prompted with `:opening_hand` (`visibility: :public`), whether or not they hold an opening-hand card (`candidates: []` when none), so game status, step, and prompt IDs reveal nothing about any player's hand (CR 402.3, D13).
  6. **CR 103.8 / CR 103.8a / CR 103.8c — Turn 1:** `Turn.process_opening_hand_players(state, [], events)` transitions `status: :in_progress`, sets `skip_first_draw?: length(state.turn_order) == 2`, calls `Turn.start_turn(next_state, 1, starting_pid, events)` (which clears `turn_history` to `TurnHistory.new()` so pregame draws never count as Turn 1 draws), runs `:untap`, enters `:upkeep`, runs SBAs, and grants priority to the starting player.
- **Engine dispatch & multiplayer concession during `:pregame` (CR 104.3a, CR 800.4a, CR 800.4h, D17):**
  - `Engine.handle_action/4` already accepts `:concede` and `{:respond, ...}` while `status == :pregame` and rejects in-game actions (`:pass_priority`, `:play_land`, `:cast_spell`, `:activate_ability`, `:activate_mana_ability`) with `{:error, :game_not_in_progress}`.
  - `Preme.GameStart` and `Preme.Turn` implement `handle_player_departed/5` and `handle_other_player_departed/5`, and `Engine.maybe_refresh_surviving_prompt/4` plus every `handle_other_player_departed/5` fallback always return `{:awaiting_input, prompt.player_id, prompt, %{state | priority_player_id: nil, pending_prompt: prompt}, events}` whenever a prompt remains pending (preserving the `Engine.handle_action/4` return contract for single-state drivers, D16):
    - In 2-player games, conceding ends the game immediately via `SBA.check_game_end/2`.
    - In 3+ player games: if the chooser departs during `:choose_starting_player`, CR 800.4h passes the choice to the next live player in turn order (`GameState.next_player/2`, using the given `turn_order` before CR 103.1 is settled) without consuming `state.rng`; if a non-chooser departs, prune them from `prompt.options.players` and return `{:awaiting_input, prompt.player_id, updated_prompt, %{state | priority_player_id: nil, pending_prompt: updated_prompt}, events}`. During `:mulligan_decision` or `:mulligan_bottom`, prune the departing player from `undecided`, `declarations`, `bottom_queue`, and `next_undecided`, advancing the state machine if the departing player held the prompt, or updating the surviving prompt's continuation and returning `{:awaiting_input, ...}` otherwise. During `:opening_hand`, if the prompted player departs, advance to the next player in `remaining_players`; if another player departs, prune them from `remaining_players` and return `{:awaiting_input, prompt.player_id, updated_prompt, %{state | priority_player_id: nil, pending_prompt: updated_prompt}, events}`.
- **New events (`Preme.Events`):**
  - `%Events.StartingPlayerChosen{chooser_id: Player.id(), starting_player_id: Player.id(), turn_order: [Player.id()]}`
  - `%Events.MulliganDecision{player_id: Player.id(), decision: :keep | :mulligan, mulligans_taken: non_neg_integer()}`

### 22.3 Prompts, Answers & Per-Viewer Projections (`Preme.Prompt`, `Preme.Projection`)

Three new prompt kinds are added to `Preme.Prompt.@type kind`: `:choose_starting_player`, `:mulligan_decision`, and `:mulligan_bottom` (alongside the existing `:opening_hand`). All four have `allow_mana_abilities?: false` and `visibility: :public`.

| Prompt `kind` | `player_id` | Internal `options` | Accepted `{:respond, answer}` | Error reason(s) on rejection |
| --- | --- | --- | --- | --- |
| `:choose_starting_player` | `chooser_id` | `%{players: [Player.id()]}` | `pid :: Player.id()` (`pid in options.players` and live) | `:invalid_starting_player` |
| `:mulligan_decision` | Declaring player `pid` | `%{choices: [:keep, :mulligan], mulligans_taken: non_neg_integer(), hand_size: non_neg_integer(), bottom_count_if_mulligan: non_neg_integer(), hand: [object_id]}` | `:keep` or `:mulligan` | `:invalid_mulligan_decision`, `:cannot_mulligan` |
| `:mulligan_bottom` | Mulliganing player `pid` | `%{count: pos_integer(), hand: [object_id], order: :top_to_bottom}` | `[object_id]` — proper list of `count` distinct `object_id`s currently in `{:hand, pid}`, ordered top to bottom | `:invalid_mulligan_bottom`, `{:invalid_mulligan_bottom_count, got, expected}`, `:duplicate_mulligan_bottom_object`, `:mulligan_bottom_object_not_in_hand` |
| `:opening_hand` *(existing)* | Acting player `pid` | `%{candidates: [object_id], hand: [object_id]}` | `[object_id]` — proper list of distinct `object_id`s, subset of `candidates` (`[]` is the unique legal answer when `candidates == []`) | `:invalid_opening_hand_choice` |

- **Per-viewer projection (`Preme.Projection.for_player/2`, D13):**
  - **Zones:** Every player's library projects as `%{count: n}` for all viewers (owner, opponents, and `:spectator`). Each player's hand projects as a list of projected card maps (without `entity_id`) only for `viewer_id == owner`, and as `%{count: n}` for all other players and `:spectator`.
  - **`:choose_starting_player`:** Acting viewer (`chooser_id`) receives `%{id, player_id, kind: :choose_starting_player, message, options: %{players: [...]}, allow_mana_abilities?: false}`. Other players and `:spectator` receive `%{waiting_for: chooser_id, kind: :choose_starting_player}`.
  - **`:mulligan_decision`:** Acting viewer (`pid`) receives `options.hand` resolved via `project_object_ids/3` (projected card maps, zero `entity_id`s) alongside `choices`, `mulligans_taken`, `hand_size`, and `bottom_count_if_mulligan`. Other players and `:spectator` receive `%{waiting_for: pid, kind: :mulligan_decision}` with no `options` or hand contents.
  - **`:mulligan_bottom`:** Acting viewer (`pid`) receives `options.hand` resolved via `project_object_ids/3` (projected card maps, zero `entity_id`s) alongside `count` and `order: :top_to_bottom`. Other players and `:spectator` receive `%{waiting_for: pid, kind: :mulligan_bottom}` with no `options` or hand contents.
  - **`:opening_hand`:** Acting viewer (`pid`) receives projected `candidates` (possibly `[]`) and `hand` (no `entity_id`); other players and `:spectator` receive `%{waiting_for: pid, kind: :opening_hand}` with no `options` or hand contents. Because every live player is asked in turn order regardless of hand contents, status, step, and prompt IDs are identical whether or not any player holds an opening-hand card (CR 103.6, CR 402.3, D13).
  - **Returned events are omniscient:** `Engine.new_game/1` and `Engine.handle_action/4` return unredacted events (including `%Events.MoveZone{}` with `lki_snapshot` and `%Events.DrawCard{}`). Drivers must not expose returned events directly to players or spectators; per-viewer event filtering is added in batch B.

### 22.4 Oracle Adapter Support for `step: start` (`Preme.Oracle.*`)

The oracle adapter implements the new `SCENARIOS.md` vocabulary strictly, failing on any unanswered question, unused answer, or accepted illegal choice:

- **`Preflight` & `Setup` checks for `step: start`:**
  - `turn.step` accepts `"start"` as a setup step (never as a `pass_until` target).
  - `turn.chooser` is required when `step == "start"` (must be `"alice"` or `"bob"`) and rejected with any other step.
  - When `step == "start"`: `turn.active` is forbidden; each player's `life` and `counters` are forbidden; each player's `battlefield`, `hand`, `graveyard`, and `exile` must be empty (omitted or `[]`). Only `library` and `filler` (default 20 Plains) are permitted.
  - In `Setup.build/3`, all `step: :start` / `chooser` restrictions (`chooser` required for `:start` and forbidden for other steps; `active`, `life`, `counters`, and non-empty `battlefield`/`hand`/`graveyard`/`exile` forbidden for `:start`) are enforced directly alongside `Preflight` so calling `Setup.build/3` without `Preflight` remains fail-closed. For `step: :start`, `Setup.build/3` expands each player's `library ++ filler`, verifies all entries are cards (`kind == :card`) with unique non-reserved labels, calls `Engine.new_game/1` passing `turn_order: [:alice, :bob]`, `decks`, `seed`, `chooser`, `player_names`, and `predefined_tokens`, and builds the `%{label => entity_id}` map via `Projection.omniscient/1` by zipping each player's ordered deck entries against `view.players[pid].library` (which is still unshuffled prior to CR 103.3).
- **`StepExecutor` entry from `:pregame`:**
  - When `view.status == :pregame` and `view.pending_prompt != nil` (`step: start`), `pass_until` enters `resolve_prompts/6` directly with the pending `:choose_starting_player` prompt (instead of calling `Engine.begin_game/1`) and routes the result directly into existing `continue_to_target_step/4` without any unconditional `status == :finished` shortcut (so an upkeep CR 704.5b loss stops cleanly for `pass_until: upkeep` via `reached_step?/2`, while requesting a later step fails).
  - When `view.status == :pregame` and `view.pending_prompt == nil` (`step: pregame`), `Engine.begin_game/1` runs unchanged.
- **New & updated choice keys (`Preflight`, `ChoicePool`, `StepExecutor`):**
  - **`starting_player`:** Legal value `"alice" | "bob"`; `illegal.starting_player` is forbidden in `Preflight` (matching the frozen oracle schema alongside `illegal.mulligans`; engine rejection of invalid starting players is covered by unit tests). Popped only for `prompt.player_id` (the chooser); if given under the non-chooser, it remains unconsumed and fails `ChoicePool.check_all_used/1`. Missing for the chooser fails as unanswered.
  - **`mulligans`:** Legal value integer `0..7`; `illegal.mulligans` is forbidden (`SCENARIOS.md`). `ChoicePool` maintains per-player round state: for `mulligans: k`, the first `k` `:mulligan_decision` prompts return `:mulligan`; when `k < 7`, the `(k + 1)`-th prompt returns `:keep` and marks `{pid, "mulligans"}` used; when `k == 7`, the 7th `:mulligan` immediately marks `{pid, "mulligans"}` used. Any further `:mulligan_decision` prompt after `{pid, "mulligans"}` is marked used returns `:none` and fails as unanswered; ending the step before all `k` mulligans (and the keep when `k < 7`) were consumed fails as unused.
  - **`bottom`:** Legal value is a list of inner lists (`[[entry, ...], ...]`), one per mulligan round; `illegal.bottom` is a list with one entry per mulligan round, each either `null` (`nil`) or a list of entries. Each entry is a label string or `%{"match" => matcher}` (checked via `Preflight.check_object_expect_spec/1`).
    - On each `:mulligan_bottom` prompt, `ChoicePool` pops the head of `illegal.bottom` (if provided) and `legal.bottom` (if provided), marking the key used only once the list becomes empty. If `illegal.bottom` was provided and runs out early (`:exhausted`), or if a non-`nil` illegal list is accepted by the engine, the scenario fails; `nil` skips the illegal offer for that round.
    - Entry translation (`translate_hand_entries/4`) resolves labels via `ctx.labels` (preserving duplicate labels like `[a2, a2]` and out-of-hand labels like `[b1]` so the engine rejects them) and resolves `{ match }` entries against `prompt.options.hand` *without replacement* (excluding `object_id`s already picked earlier in the same inner list), verifying `interchangeable_unlabeled?/4` whenever multiple unlabeled cards match.
    - If `legal.bottom` was provided and ran out early (`:exhausted`), the scenario fails. Only if `legal.bottom` was omitted (`:none`) may the adapter auto-answer `Enum.take(hand, count)`, and *only* when `length(hand) == 1 and count == 1` or `interchangeable_unlabeled?(view, ctx.labels, hand, ctx.shown_to)` is true; otherwise it fails as unanswered (note that `count == length(hand)` with `length(hand) >= 2` non-interchangeable cards is never auto-answered because bottom order matters).
  - **`opening_hand`:** Extended in `Preflight` and `StepExecutor` to accept `{ match }` entries alongside labels, using the same `translate_hand_entries/4` helper over `prompt.options.hand`. When `prompt.options.candidates == []`, the adapter submits `[]` directly without touching the choice pool (so any spurious `opening_hand` or `illegal.opening_hand` entry for a player with no opening-hand card fails as unused, `SCENARIOS.md`); when a player holds one or more candidates, omitting `opening_hand` fails as an unanswered question.

### 22.5 Deck Legality Validator & Card Pools (`Preme.Deck`, `Preme.Deck.Pool`, `Preme.Oracle.Runner`)

Deck validation lives in two small, pure, format-agnostic engine modules—`Preme.Deck.Pool` and `Preme.Deck`—with zero file I/O and zero hardcoded card names (D14, D18):

```elixir
# Preme.Deck.Pool

defmodule Preme.Deck.Pool do
  @type t :: %__MODULE__{
          cards: %{optional(String.t()) => CardDefinition.t()}
        }

  @spec eligible_card?(CardDefinition.t()) :: boolean()
  @spec from_supported(CardStore.t()) :: t()
  @spec from_oracle_ids(CardStore.t(), Enumerable.t(String.t())) :: t()
  @spec from_definitions([CardDefinition.t()]) :: t()
  @spec member?(t(), String.t()) :: boolean()
  @spec fetch(t(), String.t()) :: {:ok, CardDefinition.t()} | :error
  @spec size(t()) :: non_neg_integer()
end

# Preme.Deck

defmodule Preme.Deck do
  @type entry ::
          {String.t(), pos_integer()}
          | %{required(:card) => String.t(), required(:count) => pos_integer()}
  @type deck_list :: [entry()]
  @type violation_reason :: :not_in_scope | :too_few_cards | :too_many_copies | :invalid_deck
  @type violation ::
          {:not_in_scope, [String.t()]}
          | {:too_few_cards, %{actual: non_neg_integer(), minimum: pos_integer()}}
          | {:too_many_copies, [{String.t(), pos_integer(), pos_integer()}]}
          | {:invalid_deck, term()}

  @spec minimum_deck_size() :: pos_integer()
  @spec max_copies() :: pos_integer()
  @spec validate(deck_list(), Deck.Pool.t()) :: :ok | {:error, [violation()]}
  @spec expand(deck_list(), Deck.Pool.t()) :: {:ok, [CardDefinition.t()]} | {:error, [violation()]}
end
```

- **Pool construction & traditional-card filter (CR 100.2, 100.2d, 108.2a–b, 114.5, 718.1, D18):**
  - Every `Deck.Pool` constructor (`from_supported/1`, `from_oracle_ids/2`, `from_definitions/1`) filters through one shared `Deck.Pool.eligible_card?/1` predicate requiring `defn.layout == "normal"`, `defn.supported? == true` (so cards whose rules text failed template matching and were cleared to `abilities: []` never lose CR 113.6n deck rules or pass `Deck.expand/2` only to be rejected by `Engine.new_game/1`, D18 #6), proper lists for `supertypes`, `types`, `subtypes`, and `abilities`, non-empty `types` drawn exclusively from traditional CR 205.2a card types (`:artifact`, `:battle`, `:creature`, `:enchantment`, `:instant`, `:kindred`, `:land`, `:planeswalker`, `:sorcery`—excluding typeless definitions and nontraditional types `:conspiracy`, `:dungeon`, `:phenomenon`, `:plane`, `:scheme`, `:vanguard`), and no nontraditional artifact subtype (`"Attraction"`, `"Contraption"`). Tokens (`layout: "token"`) and emblems (`layout: "emblem"`) can never enter a pool and always fail validation as `:not_in_scope`.
  - `Deck.Pool.from_supported/1` (for the game-server driver): includes every `eligible_card?/1` in `store.by_name` (and, when `MapSet.size(store.valid_card_names) > 0`, present in `store.valid_card_names` so silver-border/acorn cards are excluded).
  - `Deck.Pool.from_oracle_ids/2` (for format-scoped pools such as Foundations): resolves each `oracle_id` via `CardStore.fetch_by_oracle_id/2` and indexes `eligible_card?/1` definitions by exact English Oracle name.
  - `Deck.Pool.from_definitions/1`: builds a pool directly from `[CardDefinition.t()]` (filtering through `eligible_card?/1`).
- **Validation rules (`Deck.validate/2`):**
  1. **Structural check:** `deck_list` must be a proper list where every entry is `{name, count}` or `%{card: name, count: count}` with `map_size(entry) == 2` (rejecting extra keys), `is_binary(name) and name != ""`, and `is_integer(count) and count >= 1`. Any malformed input returns `{:error, [{:invalid_deck, reason}]}` immediately.
  2. **Name aggregation (CR 201.2):** Sums `count` across all entries sharing the exact English `name` (preserving first-seen order for deterministic violation reporting). Total deck size is the sum of all counts (no maximum, CR 100.5).
  3. **Scope check (`:not_in_scope`, CR 100.2, 108.2b, 113.6n, 114.5):** Collects all distinct names not present in `pool`. If non-empty, appends `{:not_in_scope, missing_names}`.
  4. **Minimum size check (`:too_few_cards`, CR 100.2a, 100.5):** If `total_cards < 60`, appends `{:too_few_cards, %{actual: total_cards, minimum: 60}}`.
  5. **Copy-limit check (`:too_many_copies`, CR 100.2a, 101.1, 113.6n, 205.4c):** Evaluated over in-pool cards present in the deck (out-of-scope names already produced `:not_in_scope` and have no in-pool definition). First collects every `allowed_name` declared by `%{kind: :deck_rule, rule: {:any_number_in_deck, allowed_name}}` on any in-pool card present in the deck. Each in-pool card is exempt from the 4-copy limit iff:
     - `:basic in defn.supertypes and :land in defn.types` (basic land card, CR 100.2a / 205.4c—never by name or subtype, so nonbasic typed lands like Gates remain capped at 4 and legendary cards remain capped at 4), OR
     - `name in any_number_exempt_names` (compiled `:deck_rule` IR, zero card names in `lib/`, D18; applies only to the named card, not deck-wide).
     Any non-exempt card with `count > 4` is reported in `{:too_many_copies, [{name, count, 4}, ...]}`.
  6. Returns `:ok` when no violations were collected, or `{:error, violations}` otherwise.
- **`Deck.expand/2`:** Validates `deck_list` against `pool`; on `:ok`, expands entries in input order (`List.duplicate(defn, count)`) into `[CardDefinition.t()]` ready to pass directly into `Engine.new_game/1`.
- **Oracle runner integration (`Preme.Oracle.Runner`, `Preme.Oracle.TokenIndex`, `mix preme.oracle`):**
  - `TokenIndex.from_fdn/1` also extracts `card_oracle_ids` from `data/derived/fdn.json`'s `"cards"` array (excluding `"tokens"`), so `Runner` constructs the default Foundations pool via `Deck.Pool.from_oracle_ids(store, tidx.card_oracle_ids)` with zero duplicate JSON reads and zero card names in `lib/` (overridable via `deck_pool:` opt for tests).
  - `Runner.discover_files([], root)` discovers `oracle/decks/*.yaml` alongside `oracle/scenarios/{cards,core,interactions}/*.yaml`. Passing explicit paths (e.g., `mix preme.oracle oracle/decks/`) also works directly.
  - `Runner.run_file/5` dispatches YAML documents containing `"deck"` to `Runner.run_deck_case/3` (public for unit tests), reporting a standard `scenario_result` (`file: rel_path, id: Path.basename(rel_path, ".yaml"), status: :pass | :fail, reason: ...`). `run_deck_case/3` strictly validates the deck YAML schema first—exact allowed top-level keys (`~w(deck intent cites cards legal reason)`), non-empty string `deck`, list `cards` whose entries have exact keys `~w(card count)` with non-empty string `card` and integer `count >= 1`, boolean `legal`, absence of `"reason"` when `legal == true`, and `"reason"` in `~w(too_few_cards too_many_copies not_in_scope)` when `legal == false`—failing on any schema violation before running `Deck.validate/2`. A legal case passes iff `Deck.validate/2` returns `:ok`; an illegal case passes iff `Deck.validate/2` returns `{:error, [{^expected_atom, _detail}]}` (exact single-reason match).

### 22.6 PIE Ports, Known PIE Defects Avoided & Unit Test Plan

- **PIE reference (`../pie/lib/pie/setup.ex`):** The CR 103.5 London Mulligan round structure (declaration phase in turn order, simultaneous hand-return/shuffle/redraw, immediate per-mulligan bottoming before the next declaration round, CR 103.5c multiplayer free first mulligan, and 0-card hand termination) adapts `Pie.Setup`'s state machine to PREME's architecture:
  - **Changed:** Stores continuation state inside `Prompt.continuation` instead of adding `state.setup` or `Player` fields; adds CR 103.1 `:choose_starting_player` with optional PRNG chooser selection and cyclic `turn_order` rotation; takes pure `%CardDefinition{}` deck lists instead of reading `state.card_store`; hands off to PREME's CR 103.6 `Turn.begin_opening_hand_actions/2` instead of jumping straight into Turn 1; integrates with PREME's `handle_player_departed/5` and `handle_other_player_departed/5` hooks.
  - `Preme.Deck` and `Preme.Deck.Pool` are written completely fresh.
- **Known PIE findings avoided:** No `CardStore` or anonymous functions inside `%GameState{}` (finding #7 / serialization), explicit PRNG state via `:rand.export_seed_s/1`, no runtime atom minting, no silent no-ops on malformed prompts or deck entries (`List.improper?/1` guarded everywhere), and no card names in `lib/` (D18).
- **Unit tests (beyond the 17 `game-start.yaml` scenarios and 22 `oracle/decks/` cases):**
  - Starting a game without `chooser` (deterministic PRNG selection for a given seed, different seeds vary chooser, identical seed + answers produce identical game states).
  - 3-player game start (D17): cyclic `turn_order` rotation when player 2 or 3 is chosen starting player, CR 103.5c free first mulligan (bottom 0 on 1st mulligan, 1 on 2nd, ..., 0-card limit on 8th), CR 103.8c starting player does *not* skip first draw, and mid-pregame concession during `:choose_starting_player`, `:mulligan_decision`, and `:mulligan_bottom` (both prompted and non-prompted player departing).
  - `Projection.for_player/2` (acting player, opponent, and `:spectator`) at `:choose_starting_player`, `:mulligan_decision`, `:mulligan_bottom`, and `:opening_hand` verifying zero hand/library/entity_id leaks.
  - `GameState.to_binary/1` + `GameState.from_binary/1` round-trip at every pregame prompt.
  - `< 7`-card deck (e.g., 5-card and 0-card decks) drawing out and losing on Turn 1 upkeep SBA (CR 121.4, 704.5b).
  - `Preme.Deck` & `Preme.Deck.Pool`: `from_supported/1` (including non-Foundations supported cards and excluding tokens/emblems/nontraditional cards), `from_definitions/1`, `expand/2` -> `Engine.new_game/1` end-to-end flow, multi-violation decks, empty deck, malformed entries (`count: 0`, negative, improper list), and strict oracle adapter failure tests (extra mulligan prompt, non-chooser `starting_player`, non-interchangeable omitted `bottom`, exhausted `bottom`/`illegal.bottom`, `illegal.mulligans`, invalid `start` setup keys).
