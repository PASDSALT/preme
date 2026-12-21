# PREME

**PREME** (Pat's Really Excellent Magic Engine) is a pure functional *Magic: The Gathering* rules engine written in Elixir. Given a game state and a player's action, it enforces Magic's rules, asks for player decisions when the rules require one, and returns the updated state along with a log of everything that happened.

It is paired with [PREME Oracle](https://github.com/PASDSALT/preme-oracle), an independent test specification of **15,840 game scenarios** and **23 deck-building checks**, pinned here as a read-only Git submodule so the engine and its test suite evolve separately.

> **Note:** PREME is a rules engine library, not a playable game client. It includes no UI, no card art, and no bundled card database. Card support is still a work in progress (all 517 *Foundations* cards and 41.98% of *Vintage* cards compile today).

Card expansion is paused while we [isolate rule decisions and verify their interactions](docs/architecture/local-reasoning.md).
The [engine API roadmap](docs/architecture/engine-api.md) covers recording, agent decisions and hidden-information-safe search.

## Why this exists

*Magic: The Gathering* has one of the largest and most intricate rulebooks of any game: hundreds of pages of numbered rules, tens of thousands of cards that bend or override those rules, and complex interactions between timing, hidden information, continuous effects, and player choices. PREME is part of an experiment in building complex, specification-driven software with AI coding agents—testing what engineering and verification practices actually hold up when a plain-English spec alone is not enough.

Two failure modes make rules engines especially hard to build and maintain:

1. **Hardcoding cards into engine code** turns tens of thousands of cards into an unmaintainable tangle of special cases.
2. **Letting the engine grade its own homework** hides subtle bugs behind tests written to match what the code happens to do rather than what the rules require.

PREME is built around the opposite principles:

- **No card data in engine code.** The core engine (`lib/preme/`) implements Magic's general machinery—turns, priority, the spell and ability stack, combat, mana payment, continuous-effect layers, triggers, replacement effects, and state-based actions—with zero hardcoded card names or card-specific rules. Instead, a declarative YAML grammar (`templates/`) compiles card rules text into executable instructions at load time. If any line on a card isn't recognized, the whole card fails loudly as unsupported rather than silently running half-implemented.
- **Independent verification.** Gameplay behavior is tested against [PREME Oracle](https://github.com/PASDSALT/preme-oracle), whose scenarios cite Magic's official *Comprehensive Rules* and card rulings. Alongside the engine itself, this repository includes the design chapters, 25 card-expansion cycle reports, architecture studies, and mutation-testing plans used to verify each mechanic independently.

## How it works

PREME is a deterministic, immutable state machine with no background processes or hidden global state. Set the random seed during setup to make a game reproducible. Each player action goes through `Preme.Engine.handle_action/3` and returns one of three results:

- `{:ok, next_state, events}` — the action completed; `next_state` is the new immutable game state and `events` logs what happened.
- `{:awaiting_input, player, prompt, next_state, events}` — the rules require a decision mid-action (such as choosing a target, picking blockers, ordering simultaneous triggers, or paying a cost). Send the answer back with `Engine.handle_action(next_state, player, {:respond, answer})`.
- `{:error, reason}` — the action is illegal; keep the prior state unchanged.

Because Magic involves hidden information (hands, libraries, and face-down cards), callers do not inspect internal state directly. `Preme.Projection.for_player/2` (and `filter_events/4`) returns a redacted view showing only what that player—or a spectator—is allowed to see.

You can try a minimal state transition in `iex -S mix` right away with no card files:

```elixir
alias Preme.{Engine, Projection}

{:ok, state, _labels} = Engine.from_setup(%{
  turn_order: [:alice, :bob],
  active_player_id: :alice,
  step: :precombat_main,
  seed: 42,
  players: %{alice: %{name: "Alice"}, bob: %{name: "Bob"}}
})

Engine.legal_actions(state, :alice)
#=> [:pass_priority, :concede]

{:ok, finished, events} = Engine.handle_action(state, :alice, :concede)
#=> events: [%Preme.Events.PlayerConceded{player_id: :alice},
#=>          %Preme.Events.GameEnded{outcome: {:win, :bob}}]

Projection.for_player(finished, :bob) |> Map.take([:status, :outcome])
#=> %{status: :finished, outcome: {:win, :bob}}
```

When local card data is loaded, `Preme.CardLoader` normalizes each card's text and runs it through `Preme.Templates`, compiling supported abilities into an intermediate representation (`Preme.IR`) executed by the engine's effect VM.

## What it covers

PREME targets Magic's broadest classic card pool—the *Vintage* format, covering nearly every regular tournament card ever printed (excluding joke cards and digital-only cards)—starting with the 517-card *Foundations* introductory set as a complete baseline.

On the reference snapshot (November 27, 2026 card and ruling data and November 6, 2026 *Comprehensive Rules*, template library `0.69.0`, pinned oracle `e5c82a5`):

| Area | Status | Notes |
| --- | --- | --- |
| *Foundations* card compilation | 517 / 517 (100%) | Complete introductory set baseline |
| *Vintage* card compilation | 13,623 / 32,454 (41.98%) | 18,831 cards remain unsupported (unmatched abilities, layouts, or symbols) |
| [PREME Oracle](https://github.com/PASDSALT/preme-oracle) (default run) | 18,687 passed, 160 pending, 0 failed, 0 blocked | Covers 15,840 gameplay scenarios, 23 deck checks, and 2,984 per-card compilation checks (Tier 2); known gaps are tracked in [oracle_pending.tsv](baselines/oracle_pending.tsv) |
| Engine test suite (`test/`) | 3,710 checks (259 files) | 3,701 unit, integration, and simulation tests plus 9 property-based tests; 45 files (381 checks) run offline with no card data |

**Compilation is not the same as behavioral verification.** A compiling card has all of its rules text matched by the template grammar and translated into valid instructions, which does not by itself prove every card interaction is bug-free in gameplay. Behavioral evidence comes from the oracle scenarios, per-mechanic review suites, bounded reference models, mutation tests, and automated games tracked in the [coverage scorecard](docs/vintage-scorecard.md).

While [PREME Oracle](https://github.com/PASDSALT/preme-oracle) focuses on two-player games, PREME's internal state model supports N players and is exercised in two-, three-, and four-player automated games during expansion cycles.

## Try it

Requires Elixir 1.20 and Erlang/OTP 29. The setup and verification scripts target Linux with Bash, Git, `tar`, and GNU coreutils.

### Quick check (no external data needed)

From the repository root, install the locked dependencies and run the offline test suite:

```sh
mix deps.get --check-locked
scripts/test_offline.sh
```

This copies the engine and 45 offline test files into a temporary directory and runs 381 checks against the standalone portion of the template grammar (the rules that do not depend on local card files). It needs no card database, rulebook, or oracle checkout. You can also run the `iex -S mix` example above without downloading any card data.

### Full setup (with your own local rules and card data)

Like PREME Oracle, this repository does not include or redistribute Wizards of the Coast's official rulebook, card text, or Scryfall's card database. Instead, a subset of template rules (`templates/*.yaml.in`) and test fixtures (`test/fixtures/line_digests.tsv`) store SHA-256 digests that setup resolves against copies you download locally.

```sh
git submodule update --init -- oracle
scripts/data.sh
scripts/check_oracle.sh
mix test
mix preme.templates
mix preme.oracle
```

Here is what each step does:

- **`scripts/data.sh`** downloads the [pinned reference inputs](https://github.com/PASDSALT/preme-oracle/blob/e5c82a55b95b406daa27ee3219a59e91c2aa24f7/data/README.md) (~113 MB) from their providers through the oracle importer, expands the oracle scenarios, resolves the local-digest entries in `templates/*.yaml.in`, and regenerates the local card coverage table and compiler manifest—checking both against reviewed SHA-256 digests. If you already have the reference files locally, pass their parent directory instead: `scripts/data.sh /absolute/path/to/inputs` (containing `rules/` and `scryfall/`). Input checksums must match, and provider links can expire over time. Git ignores the downloaded inputs, expanded files and generated baselines in their default locations. Save test logs under `tmp/` or outside the repository. If setup flags a conflicting older snapshot, move it aside before rebuilding.
- **`scripts/check_oracle.sh`** confirms the pinned `oracle/` submodule is clean and matches `HEAD`.
- **`mix test`** runs the complete ExUnit suite, including card compilation, automated game simulations, property-based tests, and the [payment planner specification](docs/core/23-batch-b-for-drivers-legal-actions-automatic-payment.md) regression. It uses local inputs only, needs no model or API credentials, and takes several minutes. Test output can include imported card details, so keep logs local.
- **`mix preme.templates`** validates the locally expanded template grammar, checks template scenario coverage, and prints the *Foundations* coverage report.
- **`mix preme.oracle`** executes the independent oracle suite against the engine (18,847 default checks: authored scenarios, template scenarios, Tier 2 card checks, and deck checks; pending cases mark known gaps). Pass a path to run a single file, such as `mix preme.oracle oracle/scenarios/core/flying.yaml`. Optional Tier 1 checks validate reviewed cards that rely purely on already-tested templates and require a separate selection file (see the [oracle import guide](https://github.com/PASDSALT/preme-oracle/blob/main/data/IMPORT.md)); set `PREME_TIER1=/path/to/selection` before the first setup to include them.

## Where to start

### Code

- [Engine](lib/preme/engine.ex) — main entry point for setup, legal actions, state transitions, and decision prompts.
- [Projection](lib/preme/projection.ex) — per-player and spectator views that redact hidden information.
- [Templates](lib/preme/templates.ex) and [CardLoader](lib/preme/card_loader.ex) — local card loading, text normalization, and ability compilation.
- [Oracle runner](lib/preme/oracle/runner.ex) — executes PREME Oracle scenarios and deck checks through the engine adapter. Propose scenario or rule-expectation changes in [PREME Oracle](https://github.com/PASDSALT/preme-oracle), and advance the submodule pin in a standalone commit titled `Bump oracle to <sha>`.
- [Module ownership guide](docs/architecture/OWNERSHIP.md) — quick map of where each subsystem lives across `lib/preme/`.

### Design and engineering record

- [Core engine design](docs/CORE.md) — index of the 42 design chapters under `docs/core/`.
- [Template grammar and IR](docs/TEMPLATES.md) — how rules text is normalized, matched, and compiled into executable operations.
- [Coverage scorecard](docs/vintage-scorecard.md) — summary and links for the Vintage card-expansion cycles.
- [Real defect detection](docs/vintage-detection.md) — how `mix preme.detection` tracks routine test catches and later discoveries separately from injected faults.
- [Testing standard](docs/testing-vintage.md) — how each batch is verified through independent review, mutation testing, reference models, and gameplay checks.
- [Architecture study](docs/architecture/README.md) — refactoring measurements comparing internal engine revisions.

## Engineering and regression checks

Run the [bounded rule checks](docs/architecture/local-reasoning.md) with only Elixir installed.

```sh
elixir scripts/architecture/local_rules.exs
```

After completing the full setup, you can compare your checkout against the saved release snapshots using Elixir 1.20.4, and Erlang/OTP 29 (the versions used to record them):

```sh
scripts/architecture/verify.sh --quick
scripts/architecture/verify.sh --full
```

- `--quick` verifies the pinned inputs, validates the mutation plans and reports which historical mutation targets remain available without running the mutants, and replays 25 focused subsystem comparisons against saved snapshots.
- `--full` also compares compiler output across the card pool, runs the full ExUnit suite, and compares default oracle results against the release baseline. Use the default oracle selection (without `PREME_TIER1`) for the release comparison.

The [cycle 36 notes](docs/architecture/cycle-36.md) explain the reference version, the branching test helper, and the original three interaction failures. [Cycle 37](docs/architecture/cycle-37.md) fixed the payment rollback case. [Cycle 38](docs/architecture/cycle-38.md) fixed the filtered counter trigger. [Cycle 39](docs/architecture/cycle-39.md) fixed lexical bindings across nested and paused effects. The regular suite now covers all three cases. [Cycle 40](docs/architecture/cycle-40.md) compares detection by older and newer tests and records the interaction failures from independent review. [Cycle 41](docs/architecture/cycle-41.md) addresses partial cancellation with phasing, extra combat and repeated damage. [Cycle 42](docs/architecture/cycle-42.md) checks which players and objects a trigger can refer to through resolution. [Cycle 43](docs/architecture/cycle-43.md) checks event capture, object identity and variable names across effect instructions. [Cycle 44](docs/architecture/cycle-44.md) groups simultaneous damage by source while preserving individual recipient hits. [Cycle 45](docs/architecture/cycle-45.md) compares new and existing tests and records a second blind review.

### Card expansion and mutation testing

After setup, rank missing ability families or run a mutation plan with the built-in Mix tasks.

```sh
mkdir -p tmp
mix preme.coverage --pool vintage --jsonl tmp/pool.jsonl
mix preme.candidates tmp/pool.jsonl --top 30
mix preme.candidates tmp/pool.jsonl --structural --kind restriction --top 10
mix preme.mutations --check-plans
mix preme.mutations tmp/blockers --plan scripts/vintage_blocker_faults.json
mix preme.mutate --check
mix preme.mutate tmp/oracle-report --workers 1 --only flying-off
```

Use the [structural planner](docs/testing-vintage.md#rank-reusable-components) to find components shared by different paragraphs. It shows which surrounding templates matched and where a predicate already parses. With a candidate YAML file, `mix preme.candidates --proposed PATH.yaml` runs the Vintage dry run and counts newly compiling cards by template dependency.

Run only trusted plans. Each changes source code in an isolated VM. The [Vintage scorer](lib/mix/tasks/preme.mutations.ex) runs ExUnit against one edit at a time and records the assertions that caught it. The [oracle runner for mutations](lib/mix/tasks/preme.mutate.ex) loads a card store per worker and checks each edit against previously passing cases. It defaults to four workers. Pass a previous report with `--hints` to try known failures first. Avoid simultaneous builds in that checkout. See `mix help preme.mutate` for details.

The [architecture study](docs/architecture/README.md) and development notes preserve historical records from earlier work. Older commit IDs, workspace paths, and internal reports referenced there may not exist in this fresh repository history, and some grammar examples in prose use descriptions or placeholders—inspect the locally generated `templates/*.yaml` files after setup for exact patterns.

To run a local automated game between built-in heuristic bots (no external APIs), run:

```sh
mix run scripts/playtest.exs --policy heuristic --games 1
```

Keep game logs local. Selecting an optional hosted LLM policy can send game state to that provider.

## Unofficial notice, license, and dependencies

PREME is an unofficial, independent project. Wizards of the Coast and Scryfall do not sponsor or endorse it. *Magic: The Gathering* and associated materials belong to their respective owners. See [PREME Oracle's external inputs guide](https://github.com/PASDSALT/preme-oracle/blob/e5c82a55b95b406daa27ee3219a59e91c2aa24f7/data/README.md) for the data providers.

The [MIT License](LICENSE) covers PREME's original code, template grammar, tests, and documentation in this repository. It grants no rights to third-party material, including the card text, rulings, and official rules you import locally. Card names and rule numbers identify what the engine and tests cover.

Mix fetches dependencies separately from Hex, each under its own license: [yaml_elixir](https://hex.pm/packages/yaml_elixir) (MIT) and [yamerl](https://hex.pm/packages/yamerl) (BSD 2-Clause) at runtime, plus [stream_data](https://hex.pm/packages/stream_data) (Apache 2.0), [credo](https://hex.pm/packages/credo) (MIT, with `bunt`, `file_system`, and `jason`), and [dialyxir](https://hex.pm/packages/dialyxir) (Apache 2.0, with `erlex`) for development and testing.
