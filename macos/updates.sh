# Sourced by build.sh only for direct distribution and isolated updater tests.
sparkle_version=2.11.1
sparkle_hash=d1ab0b72bb04127d1bc3c530a65521a69399149c772d18937e4b5a18a73ade98
sparkle_archive=".cytorhytm/Sparkle-$sparkle_version.tar.xz"
sparkle="$stage/Sparkle"
mkdir -p "$sparkle"
if [[ ! -f "$sparkle_archive" ]]; then
    curl -fsSL --proto '=https' --retry 2 -o "$stage/sparkle.tar.xz" \
        "https://github.com/sparkle-project/Sparkle/releases/download/$sparkle_version/Sparkle-$sparkle_version.tar.xz"
    mv "$stage/sparkle.tar.xz" "$sparkle_archive"
fi
echo "$sparkle_hash  $sparkle_archive" | shasum -a 256 -c -
tar -xf "$sparkle_archive" -C "$sparkle"
account=org.cytorhytm.desktop
if [[ "$mode" == --release ]]; then
    identity="${DEVELOPER_ID_APPLICATION:?Set DEVELOPER_ID_APPLICATION to the full Developer ID Application identity}"
    [[ "$identity" == "Developer ID Application: "* ]] || { echo 'Developer ID Application required' >&2; exit 1; }
    security find-identity -v -p codesigning | grep -Fq "\"$identity\"" || { echo 'Missing Developer ID Application identity' >&2; exit 1; }
    signing=(--sign "$identity" --timestamp --options runtime)
    key=$("$sparkle/bin/generate_keys" --account "$account" -p)
    feed="https://labrhytm.com/cytorhytm/appcast.xml"
    # Only the macOS 27 arm64 MLX build is validated for distribution.
    plutil -replace LSMinimumSystemVersion -string 27.0 "$out/Info.plist"
    bash macos/build-worker.sh
else
    signing=(--sign -)
    key="${CYTO_TEST_PUBLIC_KEY:?Test build requires a disposable Sparkle public key}"
    feed="http://127.0.0.1:18764/appcast.xml"
    plutil -insert SUEnableAutomaticChecks -bool false "$out/Info.plist"
fi
[[ $(printf '%s' "$key" | base64 -D | wc -c) -eq 32 ]] || { echo 'Invalid Sparkle public key' >&2; exit 1; }
plutil -insert SUFeedURL -string "$feed" "$out/Info.plist"
plutil -insert SUPublicEDKey -string "$key" "$out/Info.plist"
plutil -insert SUScheduledCheckInterval -integer 86400 "$out/Info.plist"
for flag in SUVerifyUpdateBeforeExtraction SURequireSignedFeed SURequireFeedBundleIdentifier; do
    plutil -insert "$flag" -bool true "$out/Info.plist"
done
for flag in SUAllowsAutomaticUpdates SUEnableSystemProfiling SUAllowsPackageUpdates; do
    plutil -insert "$flag" -bool false "$out/Info.plist"
done
plutil -insert SUSignedFeedFailureExpirationInterval -integer 0 "$out/Info.plist"
mkdir -p "$out/Frameworks"
framework="$out/Frameworks/Sparkle.framework"
ditto "$sparkle/Sparkle.framework" "$framework"
cp "$sparkle/LICENSE" "$out/Resources/Sparkle-LICENSE.txt"
sources+=(-D CYTO_UPDATES -F "$out/Frameworks" -framework Sparkle -Xlinker -rpath -Xlinker @executable_path/../Frameworks)

sign_update_build() {
    # Sign nested code from the inside out. The embedded Python worker is under
    # Resources, where deep signing alone would miss its extension modules.
    local part binary
    while IFS= read -r -d '' binary; do
        codesign --force "${signing[@]}" "$binary"
    done < <(find "$out/Resources/CytoEngine" -type f \( -name '*.dylib' -o -name '*.so' -o -name CytoEngine \) -print0)
    for part in "$framework"/Versions/B/XPCServices/*.xpc "$framework"/Versions/B/{Updater.app,Autoupdate} "$framework" "$stage/$name.app"; do
        codesign --force "${signing[@]}" "$part"
    done
    codesign --verify --deep --strict "$stage/$name.app"
}
