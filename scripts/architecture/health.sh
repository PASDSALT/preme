#!/usr/bin/env bash
# stdout contains only the report, ready to save or diff.
set -euo pipefail
cd "$(dirname "$0")/../.."
export MIX_ENV=test
mix compile --warnings-as-errors >&2
elixir scripts/architecture/health.exs
