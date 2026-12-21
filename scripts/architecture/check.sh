#!/usr/bin/env bash
# Uses the caller's Mix environment. No card data or Oracle checkout needed.
set -euo pipefail
cd "$(dirname "$0")/../.."
elixir scripts/architecture/local_rules.exs
elixir scripts/architecture/structure_test.exs
mix compile --warnings-as-errors
elixir scripts/architecture/check_structure.exs
