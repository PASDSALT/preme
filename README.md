# PREME

Pat’s Really Excellent Magic Engine is a two-player *Magic: The Gathering* rules engine in Elixir. It accepts actions, resolves rules and returns a new game state with an event log. The engine can pause for decisions such as choosing a target, ordering triggers or paying a cost.

Card support is incomplete. The independent [PREME Oracle](https://github.com/PASDSALT/preme-oracle) describes expected behavior in scenarios and deck checks. This repository pins a specific revision so the engine and its tests can evolve independently.

## Try it without downloading cards

Use Elixir 1.20 with Erlang/OTP 29. The setup scripts target Linux with Bash, Git, tar and GNU coreutils. From the root of this checkout, install the locked dependencies and run the offline suite.

```sh
mix deps.get --check-locked
scripts/test_offline.sh
```

The script runs the tests in a temporary directory with the standalone portion of the grammar. It needs no card database, rulebook or oracle checkout. This is a fast subset of the test suite. To run every test, follow the import steps below.

You can also try a transition in `iex -S mix` with no card files.

```elixir
alias Preme.{Engine, Projection}

{:ok, state, _labels} = Engine.from_setup(%{
  turn_order: [:alice, :bob],
  active_player_id: :alice,
  step: :precombat_main,
  seed: 42,
  players: %{alice: %{name: "Alice"}, bob: %{name: "Bob"}}
})

{:ok, finished, events} = Engine.handle_action(state, :alice, :concede)
Projection.for_player(finished, :bob)
```

The original state is immutable. When an action returns `{:awaiting_input, player, prompt, next, events}`, send the response to `Engine.handle_action/3` using `next`, the requested player and `{:respond, answer}`. On an error, keep the prior state.

## Compile cards and run the oracle

```sh
git submodule update --init -- oracle
scripts/data.sh
scripts/check_oracle.sh
mix test
mix preme.templates
mix preme.oracle
```

Setup downloads the [pinned inputs](https://github.com/PASDSALT/preme-oracle/blob/285c2475713b14c137a3c90e43d5c4cd511742e5/data/README.md) from their providers through the oracle importer. If you already have these files, run `scripts/data.sh /absolute/path/to/inputs` with a directory containing `rules/` and `scryfall/`. Input checksums must match. Provider links can expire.

The full suite includes all 208 test files, including card compilation, game simulations, property checks and the [payment planner specification](docs/core/23-batch-b-for-drivers-legal-actions-automatic-payment.md) regression. The tests use local inputs and require no model credentials. A full run takes several minutes. Test output can include imported card details, so keep logs local.

The importer expands the oracle cases and fills in exact text references in `templates/*.yaml.in` from your local card file. Setup regenerates the card coverage table and compiler manifest and checks both against reviewed SHA-256 digests. Tests resolve named text fixtures from the same local file using line digests. Keep the downloaded inputs, expanded YAML and coverage table local. Git ignores these files. If setup reports a conflicting file, preserve it elsewhere before rebuilding.

For a single case file, run `mix preme.oracle oracle/scenarios/core/flying.yaml`. The default run includes authored scenarios, template scenarios, Tier 2 checks and decks. Pending cases identify known gaps in support. Optional Tier 1 checks require a separate reviewed selection as described in the [oracle import guide](https://github.com/PASDSALT/preme-oracle/blob/main/data/IMPORT.md). Set `PREME_TIER1` to the path of the verified selection before the first setup to include them.

## Where to start

- [Engine](lib/preme/engine.ex) handles actions and prompts. [Projection](lib/preme/projection.ex) exposes each player's view.
- [Templates](lib/preme/templates.ex) compile supported text into instructions. [CardLoader](lib/preme/card_loader.ex) builds definitions from local inputs.
- [Oracle runner](lib/preme/oracle/runner.ex) runs the independent cases through the engine adapter. Propose scenario changes in the oracle repository. Advance the submodule in a standalone commit named `Bump oracle to <sha>`.

## Engineering and regression checks

Start with the [engine design](docs/CORE.md) and [template grammar](docs/TEMPLATES.md).
The [coverage scorecard](docs/vintage-scorecard.md) links the twenty expansion cycles.
The [testing guide](docs/testing-vintage.md) describes how the tests exercise those changes.

After setup, run these checks with Python 3, Elixir 1.20.4 and OTP 29, the versions
used to record the snapshots.

```sh
scripts/architecture/verify.sh --quick
scripts/architecture/verify.sh --full
```

The quick run checks the inputs, mutation targets and 25 focused replays. The full
run also checks the compiler output, runs ExUnit and compares oracle results.
Use the default oracle selection for the release comparison. Mutation plan validation
checks that edits still apply. It does not execute the mutants.

The [architecture study](docs/architecture/README.md) and development notes preserve
historical results. Earlier commit IDs, workspace paths and internal reports may be
unavailable in this fresh history. Some grammar examples use placeholders or
descriptions. Use the locally built templates for exact patterns.

For a local playtest, run `mix run scripts/playtest.exs --policy heuristic --games 1`.
Keep game logs local. Selecting a hosted model can send game information to its provider.

## License

The [MIT License](LICENSE) covers PREME’s original code, grammar, tests and documentation. Card names and rule numbers identify the behavior under test. Third-party material you import locally, including card text, rulings and the official rules, remains subject to its own terms. PREME is an independent project unaffiliated with Wizards of the Coast or Scryfall.
