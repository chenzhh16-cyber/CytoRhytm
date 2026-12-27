#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
mode="${1:-}"
dest=build
optimization=(-O -whole-module-optimization)
case "$mode" in
  --test) name="BridgeTest"; sources=(macos/Sources/Model.swift macos/Sources/Bridge.swift macos/Tests/Smoke.swift) ;;
  --swift) name=CytoRhytm; sources=(macos/Sources/*.swift) ;;
  --release) name=CytoRhytm; dest=build/direct; sources=(macos/Sources/*.swift) ;;
  --update-test) name=UpdateTest; sources=(macos/Sources/*.swift); optimization=(-Onone) ;;
  --ui-test) name=WorkspaceTest; sources=(-D UITEST macos/Sources/*.swift macos/Tests/Window.swift) ;;
  "") bash macos/build-worker.sh; name=CytoRhytm; sources=(macos/Sources/*.swift) ;;
  *) echo "Usage: bash macos/build.sh [--swift|--test|--ui-test|--release|--update-test]" >&2; exit 2 ;;
esac
stage=$(mktemp -d "${TMPDIR:-/tmp}/cytorhytm-build.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
out="$stage/$name.app/Contents"
mkdir -p "$out/MacOS" "$out/Resources" .cytorhytm/swiftmodule
cp macos/Info.plist "$out/Info.plist"
if [[ "$name" != CytoRhytm ]]; then
  plutil -replace CFBundleIdentifier -string "org.cytorhytm.$name" "$out/Info.plist"
  plutil -remove CFBundleDocumentTypes "$out/Info.plist"
  plutil -remove UTExportedTypeDeclarations "$out/Info.plist"
fi
if [[ "$mode" = --release || "$mode" = --update-test ]]; then
  source macos/updates.sh
fi
cp LICENSE NOTICE TRADEMARKS.md "$out/Resources/"
cp third_party/FlowKit-LICENSE.txt "$out/Resources/FlowKit-LICENSE.txt"
tar -xf .cytorhytm/worker.tar -C "$out/Resources"
if [[ -f macos/Icon.swift && "$name" = CytoRhytm ]]; then
  swift -module-cache-path "$PWD/.cytorhytm/swiftmodule" macos/Icon.swift "$out/Resources/CytoRhytm.icns"
fi
swiftc -swift-version 5 -target arm64-apple-macos14.0 -parse-as-library -module-cache-path "$PWD/.cytorhytm/swiftmodule" "${optimization[@]}" "${sources[@]}" -o "$out/MacOS/CytoRhytm"
if [[ "$mode" = --release || "$mode" = --update-test ]]; then
  sign_update_build
  mkdir -p "$dest"
  cp "$sparkle/bin/"{generate_appcast,sign_update} "$dest/"
else
  codesign --force --deep -s - "$stage/$name.app"
fi
codesign --verify --deep --strict "$stage/$name.app"
mkdir -p "$dest"
# Replace the generated bundle, so removed or duplicated resources cannot survive a build.
if [[ -e "$dest/$name.app" ]]; then mv "$dest/$name.app" "$stage/previous.app"; fi
if ! mv "$stage/$name.app" "$dest/$name.app"; then
  if [[ -e "$stage/previous.app" ]]; then mv "$stage/previous.app" "$dest/$name.app"; fi
  exit 1
fi
codesign --verify --deep "$dest/$name.app"
