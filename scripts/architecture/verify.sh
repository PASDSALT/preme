#!/usr/bin/env bash
# Compare this checkout to the public release snapshots.
set -euo pipefail
cd "$(dirname "$0")/../.."
export MIX_ENV=test

case "${1:---full}" in
  --quick|--full) mode=${1:---full} ;;
  *) echo "usage: $0 [--quick|--full]" >&2; exit 2 ;;
esac
if (( $# > 1 )); then echo "usage: $0 [--quick|--full]" >&2; exit 2; fi

reference=docs/architecture/release
out=$(mktemp -d)
echo "Saving comparison to $out"
scripts/check_oracle.sh
scripts/architecture/check.sh
failed=()
mix format --check-formatted || failed+=(format)
mix preme.manifest --write-snapshot --snapshot "$out/compiler_manifest.json"
(cd "$out" && sha256sum -c "$OLDPWD/baselines/compiler_manifest.sha256") || failed+=(compiler-manifest)
# Coverage checks the live cards against this same header and per-card baseline below.
read -r _ _ _ size count foundations < baselines/pool_coverage.tsv
LC_ALL=C awk -v total="${size#*=}" -v count="${count#*=}" -v fdn="${foundations#*=}" '
  function pretty(n) {return int(n/1000) "," sprintf("%03d", n%1000)}
  BEGIN { row = pretty(count) " / " pretty(total) " (" sprintf("%.2f",count*100/total) "%)" }
  /Vintage.*card compilation/ && index($0,row) && index($0,pretty(total-count) " cards remain") {v=1}
  index($0,"all " fdn " *Foundations* cards and " sprintf("%.2f",count*100/total) "%") {f=1}
  END {if (!v || !f) {print "README.md expected " row ", Foundations " fdn; exit 1}}
' README.md || failed+=(readme)
mix preme.mutate --check || failed+=(oracle-mutations)
mix preme.mutations --check-plans || failed+=(mutation-plans)
sha256sum -c "$reference/inputs.sha256" || failed+=(inputs)
pin=$(git rev-parse HEAD:oracle)
expected=$(cat "$reference/oracle.rev")
if [[ $pin != "$expected" ]]; then
  echo "Oracle pin differs: expected $expected, found $pin" >&2
  failed+=(oracle-pin)
fi

check_failures() {
  if (( ${#failed[@]} )); then
    echo "Architecture checks failed: ${failed[*]}. See $out" >&2
    exit 1
  fi
}

# A fixture comparison needs matching inputs.
check_failures
scripts/architecture/inventory.sh > "$out/inventory.txt"

compare() {
  local script=$1
  local label=${script//_/-}
  shift
  local expected="$reference/$label.txt"
  if ! mix run --no-compile "scripts/architecture/$script.exs" "$@" > "$out/$label.txt"; then
    failed+=("$label:execution")
  elif ! diff -u "$expected" "$out/$label.txt"; then
    failed+=("$label:comparison")
  else
    echo "Matched $label"
  fi
}

for fixture in revision_e face_down layer_vm oracle_targets departure_choices candidate_boundaries special_costs meaning_reports activation_mana activation_choices nested_payments mana_rollback payment_constraints cost_events activation_costs spell_payments trigger_orders card_orders cost_assignments cost_candidates object_costs x_payments migration library_choices manifest; do
  compare "$fixture"
done

if [[ $mode == --full ]]; then
  mix preme.coverage --pool vintage --fail-on-diff || failed+=(pool-coverage)
  compare compiler_pool
  # Run serially so the oracle does not compete with the latency tests.
  mix test --no-compile --seed 1701 --timeout 240000 | tee "$out/tests.log" || failed+=(tests)
  compare oracle "$out/results.etf"
fi

check_failures
