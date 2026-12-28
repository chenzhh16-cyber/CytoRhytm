#!/bin/bash
# Run on an Apple silicon Mac with Metal. Test only the contents of the ZIP.
set -euo pipefail
archive="${1:?Usage: bash macos/Tests/Distribution.sh path/to/CytoRhytm.zip}"
case "$archive" in /*) ;; *) archive="$PWD/$archive" ;; esac
cd "$(dirname "$0")/../.."
stage=$(mktemp -d "${TMPDIR:-/tmp}/cytorhytm-distribution.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
ditto -x -k "$archive" "$stage"
app="$stage/CytoRhytm.app"
info="$app/Contents/Info.plist"
codesign --verify --deep --strict -R='anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists' "$app"
for key in CFBundleIdentifier CFBundleShortVersionString CFBundleVersion LSMinimumSystemVersion; do
    [[ $(plutil -extract "$key" raw "$info") == "$(plutil -extract "$key" raw macos/Info.plist)" ]]
done
for notice in LICENSE NOTICE TRADEMARKS.md; do
    cmp "$notice" "$app/Contents/Resources/$notice"
done
python3 macos/check-compatibility.py "$app"
python=.cytorhytm/bundle-env/bin/python
"$python" examples/make_workbench.py "$stage/tubes"
"$python" -m tests.check_umap "$app/Contents/Resources/CytoEngine/CytoEngine" already 100000 "$stage"/tubes/*.fcs
