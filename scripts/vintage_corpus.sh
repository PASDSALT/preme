#!/usr/bin/env bash
# Re-run the named interaction regressions and the seat-swapped game probes.
set -euo pipefail
cd "$(dirname "$0")/.."
export MIX_ENV=test VINTAGE_REPORT=1 PREME_PRELOAD_CARDS=1
mix test --seed 17 \
  test/preme/vintage_*_test.exs \
  test/preme/tv_*_test.exs \
  test/preme/effect_delivery_test.exs \
  test/preme/mana_rollback{,_history}_test.exs \
  test/preme/partial_undo_test.exs
