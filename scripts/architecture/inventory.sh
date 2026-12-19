#!/usr/bin/env bash
# Use the same Elixir/OTP release and MIX_ENV for both snapshots.
set -euo pipefail
cd "$(dirname "$0")/../.."
export MIX_ENV=test
mix compile >&2
elixir --version
git rev-parse HEAD:templates HEAD:baselines HEAD:oracle
sha256sum mix.lock data/derived/{fdn,pool}.json
mix xref graph --no-compile --format stats
mix xref graph --no-compile --format cycles
find lib -type f -name '*.ex' -print0 | xargs -0 wc -l | LC_ALL=C sort -rn
