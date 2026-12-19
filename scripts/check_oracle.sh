#!/usr/bin/env bash
# Check the oracle submodule (D19): oracle/ has no local changes, and the pin moves only in a
# commit that changes nothing else and whose subject starts "Bump oracle to ".
set -euo pipefail
cd "$(dirname "$0")/.."

range=HEAD
status=0
if [[ ! -f oracle/.git && ! -d oracle/.git ]]; then
  echo "Initialize the pinned oracle submodule first" >&2
  exit 1
fi
if [[ -L data/oracle/current && $(readlink data/oracle/current) != "$(git rev-parse HEAD:oracle)" ]]; then
  echo "Stale oracle build. Run scripts/data.sh" >&2
  status=1
fi
if [[ -n $(git -C oracle status --porcelain) ]]; then
  echo "oracle/ has local changes: the engine never edits the oracle" >&2
  status=1
fi
if ! git diff --quiet HEAD -- oracle; then
  echo "the oracle pin differs from HEAD: commit the move alone, as \"Bump oracle to <sha>\"" >&2
  status=1
fi

root=$(git rev-list --max-parents=0 HEAD)
for c in $(git log --format=%H "$range" -- oracle); do
  [[ $c == "$root" ]] && continue   # the commit that added the submodule
  files=$(git show --format= --name-only "$c")
  subject=$(git log -1 --format=%s "$c")
  if [[ $files != "oracle" || $subject != "Bump oracle to "* ]]; then
    echo "commit ${c:0:7} moves the oracle pin together with other changes, or without a bump subject" >&2
    status=1
  fi
done
exit $status
