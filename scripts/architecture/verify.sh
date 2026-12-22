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
  # Cycles 44 and 47 changed recorded damage clauses, domain ordering and
  # the time-counter map pattern. See docs/architecture/cycle-47.md.
  # Apply that exact delta to the old expectation, keeping t07 immutable.
  if [[ $label == candidate-boundaries ]]; then
    sed 's/^clauses 2 12e2cef06597aaf46f687b01e96bec3cf2689e773c999866796c32b6ca76fb8d$/clauses 2 f04e72c1933719572bb41632d9c1bc5fc38b3d78baa49a7e96bb2572a1ec2ba7/' \
      "$expected" > "$out/expected-$label.txt"
    expected="$out/expected-$label.txt"
    echo "Comparing $label with the cycle 47 trigger domains"
  elif [[ $label == activation-choices ]]; then
    sed 's/^activate_mana_ability 26 10a4e3c6994db43266cce38daa2dec695ed7be08be1784f30c5871524b861307$/activate_mana_ability 26 132815912e2666f06a914d35f17c29f0b1528cc3599daaa67771ec4dd9a82bdb/' \
      "$expected" > "$out/expected-$label.txt"
    expected="$out/expected-$label.txt"
    echo "Comparing $label with the cycle 54 interactive mana costs"
  elif [[ $label == activation-costs ]]; then
    sed 's/^activate_mana_ability boundaries 41 b2023aaa8511a5f29578208269d90f5a4101ebe54a31134da4d4b3b591e2be59$/activate_mana_ability boundaries 41 ea6ecd2e7a63b189acc3f3206332cc328b1cd17d62f8bc7cb30d90459b70156c/' \
      "$expected" > "$out/expected-$label.txt"
    expected="$out/expected-$label.txt"
    echo "Comparing $label with the cycle 54 interactive mana costs"
  elif [[ $label == cost-assignments ]]; then
    # Cycle 51 reserves competing battlefield departures across spell cost kinds.
    sed 's/^objects 648 826bb1bb331d0b8848b61e67be3aafdeddd5b383d84f84e980ad8c44a9214d33$/objects 648 f7de3c0e4aeb956ebf20cac580d41adb7559aee786992099964b666e4fcfcc55/' \
      "$expected" > "$out/expected-$label.txt"
    expected="$out/expected-$label.txt"
    echo "Comparing $label with the cycle 51 payment witnesses"
  elif [[ $label == special-costs ]]; then
    # The second reveal can use any of the three cards, including the first two.
    sed 's/^reveal_from_hand 16 1B658383D36EBE1F121AF5E174CB1E1865DB2A195AB6EB7BA67D3166E610EDF9$/reveal_from_hand 16 11F4C8B5AEAC6B78A42DDEA13C4F624B07D45C51E37BD26EE807AED2E72263A4/' \
      "$expected" > "$out/expected-$label.txt"
    expected="$out/expected-$label.txt"
    echo "Comparing $label with the cycle 49 reveal rule"
  elif [[ $label == cost-candidates ]]; then
    # Cycle 49 permits spell reveals to reuse selected hand cards (eight cases).
    sed 's/^selection 504 e5eb61ffdce6228bfcb8eeec794e29dcf8b56955bea3b9e46a62d16d4a534afe$/selection 504 2b00cb0a8b7c74a68573f2d67485da007e76c69aa5d7362a461cce6cb87f072a/' \
      "$expected" > "$out/expected-$label.txt"
    expected="$out/expected-$label.txt"
    echo "Comparing $label with the cycle 49 reveal rule"
  fi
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
  compare compiler_pool
  # Run serially so the oracle does not compete with the latency tests.
  mix test --no-compile --seed 1701 --timeout 240000 | tee "$out/tests.log" || failed+=(tests)
  compare oracle "$out/results.etf"
fi

check_failures
