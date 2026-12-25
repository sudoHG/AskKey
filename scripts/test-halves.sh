#!/usr/bin/env bash
# Builds the Swift tests once and runs them in two processes at the same time (#493): the suites
# whose class name starts with Sync, and all others. Two `swift test` would wait for each other,
# because SwiftPM locks its build folder, so each half runs the built bundles with xctest.
#
# usage: test-halves.sh [<first> [<second>]]
# <first> is the regular expression for the first half, matched against Module.Class. The second half
# is every other class, or those of them that match <second>:
#   bash scripts/test-halves.sh 'VaultTests\.Sync' 'AppTests\.Sync'
# The halves must not write anything in common. That is known of the Sync suites only.
set -euo pipefail
cd "$(dirname "$0")/.."

first="${1:-^[^.]+\.Sync}"
swift build --build-tests
bin="$(swift build --show-bin-path)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
swift test list --skip-build > "$work/list"
# One line for each test, with its class. A half without a line fails below.
cut -d/ -f1 "$work/list" | grep -E -- "$first" > "$work/first" || true
cut -d/ -f1 "$work/list" | grep -vE -- "$first" | grep -E -- "${2:-.}" > "$work/second" || true

# Fails unless xctest succeeds and has executed as many tests as the list has.
run_half() {
  local expected executed=0 status=0 bundle module classes
  expected="$(($(wc -l < "$work/$1")))"
  for bundle in "$bin"/*.xctest; do
    # One bundle for the package, or since SwiftPM 6.4 one for each test target.
    module="$(basename "$bundle" .xctest)"
    [ "$module" != AskKeyPackageTests ] || module='[^.]+'
    classes="$(grep -E "^$module\." "$work/$1" | sort -u | paste -sd, -)" || continue
    # The alarm ends a test that hangs, so that its output is printed before the job's own timeout.
    perl -e 'alarm shift; exec @ARGV' 1800 xcrun xctest -XCTest "$classes" "$bundle" > "$work/$1.out" 2>&1 || status=$?
    cat "$work/$1.out"
    executed="$((executed + $(awk '/Executed [0-9]+ tests?,/ { count = $2 } END { print count + 0 }' "$work/$1.out")))"
  done
  echo "The $1 half executed $executed of $expected tests, exit status $status."
  [ "$status" -eq 0 ] && [ "$expected" -gt 0 ] && [ "$executed" -eq "$expected" ]
}

run_half first > "$work/first.log" 2>&1 & first_pid=$!
run_half second > "$work/second.log" 2>&1 & second_pid=$!
passed='' failed=''
if wait "$first_pid"; then passed+=' first'; else failed+=' first'; fi
if wait "$second_pid"; then passed+=' second'; else failed+=' second'; fi
for half in $passed $failed; do cat "$work/$half.log"; done
[ -z "$failed" ] || { echo "Failed:$failed" >&2; exit 1; }
