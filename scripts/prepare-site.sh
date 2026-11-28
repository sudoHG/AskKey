#!/usr/bin/env bash
# Prepares the website for a deploy (#304, ADR 0013 → Build and release):
# copies site/ into a new or empty output directory and writes the universal
# links association file, .well-known/apple-app-site-association, from
# site-src/apple-app-site-association.json with the Apple Developer team ID.
# No committed file holds the team ID, so deploy the output directory, never
# site/ itself (site-src/README.md).
#
#   ASKKEY_APPLE_TEAM_ID=<team> bash scripts/prepare-site.sh <output directory>
set -euo pipefail
export LC_ALL=C

ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
USAGE='Usage: ASKKEY_APPLE_TEAM_ID=<team> bash scripts/prepare-site.sh <output directory>'
[[ $# -eq 1 && -n "$1" ]] || { echo "$USAGE" >&2; exit 2; }
OUTPUT="$1"
TEAM="${ASKKEY_APPLE_TEAM_ID:-}"
[[ "$TEAM" =~ ^[A-Z0-9]{10}$ ]] \
  || { echo 'Set ASKKEY_APPLE_TEAM_ID to the ten-character Apple Developer team ID (uppercase letters and digits).' >&2; exit 1; }
TEMPLATE="$ROOT/site-src/apple-app-site-association.json"
[[ -f "$TEMPLATE" ]] || { echo "No association template at site-src/apple-app-site-association.json." >&2; exit 1; }
[[ ! -e "$ROOT/site/.well-known" ]] \
  || { echo 'site/.well-known must not exist: the association file is generated into the output directory.' >&2; exit 1; }
if [[ -e "$OUTPUT" && ( ! -d "$OUTPUT" || -n "$(ls -A "$OUTPUT")" ) ]]; then
  echo "$OUTPUT exists and is not an empty directory; choose a new one." >&2
  exit 1
fi

mkdir -p "$OUTPUT"
OUTPUT_ABS="$(cd "$OUTPUT" && pwd -P)"
case "$OUTPUT_ABS/" in
  "$ROOT/site/"*)
    rmdir "$OUTPUT_ABS"
    echo 'The output directory must be outside site/.' >&2
    exit 1
    ;;
esac

cp -R "$ROOT/site/." "$OUTPUT_ABS/"
find "$OUTPUT_ABS" -name .DS_Store -delete
mkdir "$OUTPUT_ABS/.well-known"
python3 -I - "$TEMPLATE" "$OUTPUT_ABS/.well-known/apple-app-site-association" "$TEAM" <<'PY'
import json, sys

template, output, team = sys.argv[1:]
placeholder = '{{ASKKEY_APPLE_TEAM_ID}}'
text = open(template, encoding='utf-8').read()
if text.count(placeholder) != 1:
    sys.exit('The association template must hold the team ID placeholder exactly once.')
data = json.loads(text.replace(placeholder, team))
details = data.get('applinks', {}).get('details', [])
app_ids = [app_id for detail in details for app_id in detail.get('appIDs', [])]
paths = [component.get('/') for detail in details for component in detail.get('components', [])]
# Only the iPhone app, and only /pair (ADR 0013 → iPhone app).
if set(data) != {'applinks'} or app_ids != [f'{team}.com.sudohg.askkey.ios'] or paths != ['/pair']:
    sys.exit('The association file must name only the iPhone app and match only /pair.')
written = json.dumps(data, indent=2) + '\n'
if '{{' in written:
    sys.exit('A placeholder is left in the association file.')
with open(output, 'w', encoding='utf-8') as file:
    file.write(written)
PY
echo "Prepared the site in $OUTPUT_ABS with .well-known/apple-app-site-association for the iPhone app."
