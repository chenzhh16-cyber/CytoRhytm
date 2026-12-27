#!/bin/bash
# Build the application and BridgeTest before running this script.
set -eu
cd "$(dirname "$0")/.."
if [[ $# -lt 2 ]]; then
    echo "Usage: bash macos/check.sh mode files.fcs ..." >&2
    exit 2
fi
mode=$1
shift
out=$(mktemp -d "$PWD/.cytorhytm/check.XXXXXXXX")
echo "Output: $out"
build/BridgeTest.app/Contents/MacOS/CytoRhytm "$out/native" "$mode" "$@"
.cytorhytm/bundle-env/bin/python -m engine analyze "$@" --plan "$out/native/CSV/plan.json" --out "$out/cli"
for file in statistics.csv events.csv channels.csv; do
    cmp "$out/native/CSV/$file" "$out/cli/$file"
    echo "$file matches"
done
