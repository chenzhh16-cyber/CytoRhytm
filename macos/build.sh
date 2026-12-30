#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
mode="${1:-}"
dest=build
optimization=(-O -whole-module-optimization)
case "$mode" in
  --test) name="BridgeTest"; sources=(-D BRIDGETEST macos/Sources/Model.swift macos/Sources/ProjectStorage.swift macos/Sources/DataInventory.swift macos/Sources/Bridge.swift macos/Sources/ReopenCache.swift macos/Tests/Smoke.swift) ;;
  --mcp-test) name="MCPTest"; sources=(-D MAPTEST macos/Sources/*.swift macos/Tests/MCP.swift); optimization=(-Onone -whole-module-optimization) ;;
  --map-test) name="MapTest"; sources=(-D MAPTEST macos/Sources/*.swift macos/Tests/Maps.swift); optimization=(-Onone -whole-module-optimization) ;;
  --swift) name=CytoRhytm; sources=(macos/Sources/*.swift) ;;
  --release) name=CytoRhytm; dest=build/direct; sources=(macos/Sources/*.swift) ;;
  --ui-test) name=WorkspaceTest; sources=(-D UITEST macos/Sources/*.swift macos/Tests/Window.swift) ;;
  "") bash macos/build-worker.sh; name=CytoRhytm; sources=(macos/Sources/*.swift) ;;
  *) echo "Usage: bash macos/build.sh [--swift|--test|--map-test|--mcp-test|--ui-test|--release]" >&2; exit 2 ;;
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
if [[ "$mode" = --release ]]; then
  identity="${DEVELOPER_ID_APPLICATION:?Set DEVELOPER_ID_APPLICATION to the full Developer ID Application identity}"
  [[ "$identity" == "Developer ID Application: "* ]] || { echo 'Developer ID Application required' >&2; exit 1; }
  security find-identity -v -p codesigning | grep -Fq "\"$identity\"" || { echo 'Missing Developer ID Application identity' >&2; exit 1; }
  bash macos/build-worker.sh
fi
cp LICENSE NOTICE TRADEMARKS.md "$out/Resources/"
cp third_party/FlowKit-LICENSE.txt "$out/Resources/FlowKit-LICENSE.txt"
tar -xf .cytorhytm/worker.tar -C "$out/Resources"
if [[ -f macos/Icon.swift && "$name" = CytoRhytm ]]; then
  swift -module-cache-path "$PWD/.cytorhytm/swiftmodule" macos/Icon.swift "$out/Resources/CytoRhytm.icns"
fi
swiftc -swift-version 5 -target arm64-apple-macos14.0 -parse-as-library -module-cache-path "$PWD/.cytorhytm/swiftmodule" "${optimization[@]}" "${sources[@]}" -o "$out/MacOS/CytoRhytm"
python3 macos/check-compatibility.py "$stage/$name.app"
if [[ "$mode" = --release ]]; then
  signing=(--force --sign "$identity" --timestamp --options runtime)
  # Sign the embedded Python extensions before signing the enclosing app.
  while IFS= read -r -d '' binary; do
    codesign "${signing[@]}" "$binary"
  done < <(find "$out/Resources/CytoEngine" -type f \( -name '*.dylib' -o -name '*.so' \) -print0)
  # llvmlite changes the protection of anonymous memory without MAP_JIT.
  # Only the external UMAP worker needs this exception, never the GUI or libraries.
  codesign "${signing[@]}" --entitlements macos/CytoEngine.entitlements "$out/Resources/CytoEngine/CytoEngine"
  codesign "${signing[@]}" "$stage/$name.app"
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
