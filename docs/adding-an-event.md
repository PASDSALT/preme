# Adding an event

Paths below start in `lib/preme/`. See also [Adding a filter](adding-a-filter.md), [Adding an effect shape](adding-an-effect-shape.md), [Adding a condition](adding-a-condition.md), and [Adding an amount](adding-an-amount.md).

1. Define the struct in `events.ex`. Separate a replaceable request from each
   completed occurrence if a replacement can change how many times it happens.
   Emit from the relevant effect or `effects/vm.ex` and implement execution in
   `event_pipeline.ex`. Test zero, one and repeated occurrences across prompts.
2. In `replacements.ex`, decide eligibility, matching (including the controller),
   modification, affected player and event summary. For new patterns update
   `ir/op.ex`, `ir/validator.ex`, `templates/decoder/replacements.ex` and
   `test/preme/replacement_pairs_test.exs`. Exercise two competing replacements
   and inspect the projected choice.
3. Decide post-event eligibility in `triggers/collection.ex`. Check pre-event
   look-back and batch handling. Register triggers in `triggers/definition.ex`
   and their handler module, `ir/trigger_references.ex`, validator compatibility
   and `test/preme/trigger_contract_test.exs`. Preserve intervening “if” conditions
   at trigger time and resolution.
4. Register the event name and any replacement summary kind in
   `projection/descriptions.ex`. Implement per-viewer filtering in
   `projection/events.ex` and the corresponding leak check in `oracle/checks.ex`.
   Explicitly handle internal events in all three dispatchers. Update internal
   and unreplaceable cases in `test/preme/event_dispatch_test.exs`.
5. For new syntax update the instruction types, validator, decoder tables and
   `templates/decoder/instructions.ex`. Check the root `templates/` prefixes,
   subjects, abilities, clauses and manifest. Run the three test files above
   with `mix test` and add a card-level test for the actual effect.

## Card and release checks

From the repository root, edit grammar sources in `templates/*.yaml.in`. Move
stale generated YAML aside and run
`elixir scripts/import_patterns.exs data/scryfall/oracle-cards-*.jsonl.gz`
with the pinned snapshot. Run `mix preme.oracle` after changing compilation,
rules, prompts or event visibility and before accepting new baselines. Review
scenario failures, pending cases and the card support diff first.

```sh
mix preme.coverage --pool vintage --diff
mix preme.coverage --pool vintage --write-baseline
mix preme.manifest --write-snapshot
(cd baselines && sha256sum pool_coverage.tsv > pool_coverage.sha256 && sha256sum compiler_manifest.json > compiler_manifest.sha256)
scripts/architecture/verify.sh --full
```

Update both README coverage figures by hand. For intentional input changes,
review the changed files listed by the verifier, then refresh their hashes with
`awk '{print $2}' docs/architecture/release/inputs.sha256 | xargs sha256sum > /tmp/preme-inputs.sha256`.
Review the diff and copy the result to `docs/architecture/release/inputs.sha256`.
Rerun full verification. It prints the comparison directory on startup.
Inspect each changed fixture and copy only reviewed outputs into
`docs/architecture/release/`, then rerun until clean.
