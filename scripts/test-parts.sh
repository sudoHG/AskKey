#!/usr/bin/env bash
# Builds the Swift tests once and runs them in three processes at the same time (#493): the suites
# whose class name starts with Sync in two parts, and all others. Several `swift test` would wait for
# each other, because SwiftPM locks its build folder, so each part runs the built bundles with xctest.
#
# usage: test-parts.sh [<regular expression> <regular expression>...]
# Regular expressions, matched against Module.Class, run one group of suites each instead of all
# tests. What several match belongs to the first of them:
#   bash scripts/test-parts.sh 'VaultTests\.Sync' 'AppTests\.Sync'
# The parts must not write anything in common. That is known of the Sync suites only.
set -euo pipefail
if [ $# -eq 1 ]; then
  echo "usage: test-parts.sh [<regular expression> <regular expression>...]" >&2
  exit 2
fi
cd "$(dirname "$0")/.."

swift build --build-tests
bin="$(swift build --show-bin-path)"
work="$(mktemp -d)"
runs=()
# An interrupted run leaves no xctest behind: each part is a process group, which this ends.
trap '[ ${#runs[@]} -eq 0 ] || kill -KILL -- "${runs[@]/#/-}" 2>/dev/null || true; rm -rf "$work"' EXIT

swift test list --skip-build > "$work/list"
# One line for each test, with its class. grep exits with 1 when nothing matches.
cut -d/ -f1 "$work/list" > "$work/left"
lines() { echo "$(($(wc -l < "$work/$1")))"; }
# Moves the tests of the classes that match from what is left into a part.
take() {
  local part="$1"
  shift
  grep "$@" "$work/left" > "$work/$part" || [ $? -eq 1 ]
  grep -v "$@" "$work/left" > "$work/rest" || [ $? -eq 1 ]
  mv "$work/rest" "$work/left"
}
if [ $# -eq 0 ]; then
  # The classes of each module go to the two parts by turns, the largest first, so that both get about as many tests.
  { grep -E '^[^.]+\.Sync' "$work/left" || [ $? -eq 1 ]; } | sort | uniq -c | sed -E 's/^ *([0-9]+) ([^.]+)\./\1 \2 /' |
    sort -k2,2 -k1,1rn -k3,3 | awk '$2 != module { module = $2; a = b = 0 }
      { if (a <= b) { a += $1; print $2 "." $3 } else b += $1 }' > "$work/classes"
  parts=(sync-1 sync-2 others)
  take sync-1 -Fxf "$work/classes"
  take sync-2 -E '^[^.]+\.Sync'
  take others .
else
  parts=()
  for expression in "$@"; do
    parts+=("group-$((${#parts[@]} + 1))")
    take "${parts[${#parts[@]}-1]}" -E -- "$expression"
  done
fi
for part in "${parts[@]}"; do
  [ "$(lines "$part")" -gt 0 ] || { echo "Nothing was run: $part has no tests of the $(lines list) in the list."; exit 1; }
done
[ $# -gt 0 ] || [ "$(lines left)" -eq 0 ] || { echo "Nothing was run: $(lines left) tests are in no part."; exit 1; }

# Fails unless xctest succeeds and has executed as many tests as the list has.
run_part() {
  local expected executed=0 skipped=0 status=0 bundle module classes counts
  expected="$(lines "$1")"
  for bundle in "$bin"/*.xctest; do
    # One bundle for the package, or since SwiftPM 6.4 one for each test target.
    module="$(basename "$bundle" .xctest)"
    [ "$module" != AskKeyPackageTests ] || module='[^.]+'
    classes="$(grep -E "^$module\." "$work/$1" | sort -u | paste -sd, -)" || continue
    # The alarm ends a test that hangs, so that its output is printed before the job's own timeout.
    perl -e 'alarm shift; exec @ARGV' 2700 xcrun xctest -XCTest "$classes" "$bundle" > "$work/$1.out" 2>&1 || status=$?
    cat "$work/$1.out"
    # "Executed 5 tests, with 1 test skipped and 0 failures": the last such line counts the whole bundle.
    counts="$(awk '/Executed [0-9]+ tests?,/ { n = $2; k = /skipped/ ? $5 : 0 } END { print n + 0, k + 0 }' "$work/$1.out")"
    executed="$((executed + ${counts% *}))" skipped="$((skipped + ${counts#* }))"
  done
  # A bundle that the alarm has ended counts only its last whole suite.
  echo "$1 executed $executed of $expected tests, $skipped skipped, exit status $status, in $SECONDS s." > "$work/$1.summary"
  [ "$status" -eq 0 ] && [ "$executed" -eq "$expected" ]
}

SECONDS=0
# With job control each part gets a process group of its own.
set -m
for part in "${parts[@]}"; do
  run_part "$part" > "$work/$part.log" 2>&1 < /dev/null & runs+=($!)
done
set +m
passed='' failed=''
for i in "${!parts[@]}"; do
  if wait "${runs[$i]}"; then passed+=" ${parts[$i]}"; else failed+=" ${parts[$i]}"; fi
  unset "runs[$i]" # Another process may get the number of one that has ended.
done
for part in $passed $failed; do echo "=== $part ==="; cat "$work/$part.log"; done
cat "$work"/*.summary
[ -z "$failed" ] || { echo "Failed:$failed"; exit 1; }
