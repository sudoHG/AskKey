#!/usr/bin/env bash
# Builds the Swift tests once and runs them in two processes at the same time (#493): the suites
# whose class name starts with Sync, and all others. Two `swift test` would wait for each other,
# because SwiftPM locks its build folder, so each half runs the built bundles with xctest.
#
# usage: test-halves.sh [<first> <second>]
# Two regular expressions, matched against Module.Class, run two groups of suites instead of all
# tests. What matches both belongs to the first group:
#   bash scripts/test-halves.sh 'VaultTests\.Sync' 'AppTests\.Sync'
# The halves must not write anything in common. That is known of the Sync suites only.
set -euo pipefail
if [ $# -ne 0 ] && [ $# -ne 2 ]; then
  echo "usage: test-halves.sh [<first> <second>]" >&2
  exit 2
fi
cd "$(dirname "$0")/.."

swift build --build-tests
bin="$(swift build --show-bin-path)"
work="$(mktemp -d)"
halves=()
# An interrupted run leaves no xctest behind: each half is a process group, which this ends.
trap '[ ${#halves[@]} -eq 0 ] || kill -KILL -- "${halves[@]/#/-}" 2>/dev/null || true; rm -rf "$work"' EXIT

swift test list --skip-build > "$work/list"
# One line for each test, with its class. grep exits with 1 when nothing matches.
cut -d/ -f1 "$work/list" > "$work/all"
grep -E -- "${1-^[^.]+\.Sync}" "$work/all" > "$work/first" || [ $? -eq 1 ]
grep -vE -- "${1-^[^.]+\.Sync}" "$work/all" > "$work/rest" || [ $? -eq 1 ]
grep -E -- "${2-.}" "$work/rest" > "$work/second" || [ $? -eq 1 ]
lines() { echo "$(($(wc -l < "$work/$1")))"; }
if [ "$(lines first)" -eq 0 ] || [ "$(lines second)" -eq 0 ] ||
  { [ $# -eq 0 ] && [ "$(($(lines first) + $(lines second)))" -ne "$(lines list)" ]; }; then
  echo "Nothing was run: the halves have $(lines first) and $(lines second) of $(lines list) tests."
  exit 1
fi

# Fails unless xctest succeeds and has executed as many tests as the list has.
run_half() {
  local expected executed=0 skipped=0 status=0 bundle module classes counts
  expected="$(lines "$1")"
  for bundle in "$bin"/*.xctest; do
    # One bundle for the package, or since SwiftPM 6.4 one for each test target.
    module="$(basename "$bundle" .xctest)"
    [ "$module" != AskKeyPackageTests ] || module='[^.]+'
    classes="$(grep -E "^$module\." "$work/$1" | sort -u | paste -sd, -)" || continue
    # The alarm ends a test that hangs, so that its output is printed before the job's own timeout.
    perl -e 'alarm shift; exec @ARGV' 1800 xcrun xctest -XCTest "$classes" "$bundle" > "$work/$1.out" 2>&1 || status=$?
    cat "$work/$1.out"
    # "Executed 5 tests, with 1 test skipped and 0 failures": the last such line counts the whole bundle.
    counts="$(awk '/Executed [0-9]+ tests?,/ { n = $2; k = /skipped/ ? $5 : 0 } END { print n + 0, k + 0 }' "$work/$1.out")"
    executed="$((executed + ${counts% *}))" skipped="$((skipped + ${counts#* }))"
  done
  echo "The $1 half executed $executed of $expected tests, $skipped skipped, exit status $status." > "$work/$1.summary"
  [ "$status" -eq 0 ] && [ "$executed" -eq "$expected" ]
}

# With job control each half gets a process group of its own.
set -m
run_half first > "$work/first.log" 2>&1 < /dev/null & halves+=($!)
run_half second > "$work/second.log" 2>&1 < /dev/null & halves+=($!)
set +m
passed='' failed=''
if wait "${halves[0]}"; then passed+=' first'; else failed+=' first'; fi
unset 'halves[0]' # Another process may get the number of one that has ended.
if wait "${halves[1]}"; then passed+=' second'; else failed+=' second'; fi
unset 'halves[1]'
for half in $passed $failed; do echo "=== The $half half ==="; cat "$work/$half.log"; done
cat "$work"/*.summary
[ -z "$failed" ] || { echo "Failed:$failed"; exit 1; }
