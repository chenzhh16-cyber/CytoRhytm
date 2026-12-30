#!/bin/bash
# Run on an Apple silicon Mac. Only the full test requires Metal.
set -euo pipefail
archive="${1:?Usage: bash macos/Tests/Distribution.sh path/to/CytoRhytm.dmg [--archive-only]}"
case "$archive" in /*) ;; *) archive="$PWD/$archive" ;; esac
cd "$(dirname "$0")/../.."
stage=$(mktemp -d "${TMPDIR:-/tmp}/cytorhytm-distribution.XXXXXXXX")
mount="$stage/mount"
cleanup() {
    # Never remove the mount point while a disk image is still attached.
    if [[ -n "${mounted:-}" ]]; then hdiutil detach -quiet "$mount" || return 1; fi
    rm -rf "$stage"
}
trap cleanup EXIT
verify() {
    codesign --verify --deep --strict -R='anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists' "$1"
    xcrun stapler validate "$1"
}
if [[ "$archive" == *.dmg ]]; then
    verify "$archive"
    spctl --assess --type open --context context:primary-signature --verbose "$archive"
    hdiutil verify -quiet "$archive"
    mkdir "$mount"
    hdiutil attach -quiet -readonly -nobrowse -noautoopen -mountpoint "$mount" "$archive"
    mounted=1
    [[ $(readlink "$mount/Applications") == /Applications ]]
    [[ -d "$mount/CytoRhytm.app" && ! -L "$mount/CytoRhytm.app" ]]
    app="$stage/CytoRhytm.app"
    ditto "$mount/CytoRhytm.app" "$app"
    hdiutil detach -quiet "$mount"
    unset mounted
else
    # Retain compatibility checks for historical ZIP releases.
    /usr/bin/unzip -Z1 "$archive" > "$stage/entries"
    if grep -E '(^|/)(\._|__MACOSX(/|$))' "$stage/entries" > /dev/null; then
        echo "Release ZIP contains AppleDouble metadata" >&2
        exit 1
    fi
    /usr/bin/unzip -qq "$archive" -d "$stage/unzip"
    verify "$stage/unzip/CytoRhytm.app"
    spctl --assess --type execute --verbose "$stage/unzip/CytoRhytm.app"
    ditto -x -k "$archive" "$stage/ditto"
    app="$stage/ditto/CytoRhytm.app"
fi
verify "$app"
spctl --assess --type execute --verbose "$app"
if [[ ${2:-} == --archive-only ]]; then exit 0; fi
info="$app/Contents/Info.plist"
for key in CFBundleIdentifier CFBundleShortVersionString CFBundleVersion LSMinimumSystemVersion; do
    [[ $(plutil -extract "$key" raw "$info") == "$(plutil -extract "$key" raw macos/Info.plist)" ]]
done
for notice in LICENSE NOTICE TRADEMARKS.md; do
    cmp "$notice" "$app/Contents/Resources/$notice"
done
python3 macos/check-compatibility.py "$app"
python=.cytorhytm/bundle-env/bin/python
"$python" examples/make_workbench.py "$stage/tubes"
# Exercise LLVM in the signed worker without reading or populating a user's cache.
mkdir "$stage/test-home"
HOME="$stage/test-home" "$python" -m tests.check_umap "$app/Contents/Resources/CytoEngine/CytoEngine" already 100000 "$stage"/tubes/*.fcs
