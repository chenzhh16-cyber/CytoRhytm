#!/bin/bash
# Explicit release step. Submits only the Developer ID build to Apple's notary
# service. Leaves the DMG and checksum locally for review before publication.
set -euo pipefail
cd "$(dirname "$0")/../build/direct"
identity="${DEVELOPER_ID_APPLICATION:?Set DEVELOPER_ID_APPLICATION to the app signing identity}"
stage=$(mktemp -d "${TMPDIR:-/tmp}/cytorhytm-notary.XXXXXXXX")
# Keep failed submissions available for inspection and resumption.
cleanup() {
    if [[ $? == 0 ]]; then rm -rf "$stage"; else echo "Notary staging retained at $stage" >&2; fi
}
trap cleanup EXIT
app="$stage/CytoRhytm.app"
info=$app/Contents/Info.plist
account=org.cytorhytm.desktop
# Install macos/requirements-dmg.txt in a packaging-only environment.
dmg_python="${DMG_PYTHON:-python3}"
"$dmg_python" -c 'import dmgbuild'
swift ../../macos/Installer.swift "$stage"
if [[ -n "${NOTARY_PROFILE:-}" ]]; then
    auth=(--keychain-profile "$NOTARY_PROFILE")
else
    auth=(--key "${NOTARY_KEY_PATH:?Set a Keychain profile or a team API key path}" \
          --key-id "${NOTARY_KEY_ID:?Missing API key ID}" --issuer "${NOTARY_ISSUER:?Missing team issuer}")
fi
# Synced folders may add Finder metadata after signing. Work on a clean copy.
ditto --noextattr --norsrc CytoRhytm.app "$app"
codesign --verify --deep --strict -R='anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists' "$app"
[[ $(plutil -extract CFBundleIdentifier raw "$info") == "$account" ]]
python3 ../../macos/check-compatibility.py "$app"
build=$(plutil -extract CFBundleVersion raw "$info")
version=$(plutil -extract CFBundleShortVersionString raw "$info")
[[ $build =~ ^[0-9]+$ && $version =~ ^[0-9]+(\.[0-9]+)*$ ]]
[[ ! -e "$build" ]] || { echo "Build $build already has artifacts. Use a fresh build number." >&2; exit 1; }
# Staple the app separately so it remains verifiable after a drag install.
# Only the disk image and its digest are published.
# Repackaging can reuse Apple's ticket for the exact same signed executable.
# Stapling, ticket validation and Gatekeeper checks are always required.
if [[ "${CYTORHYTM_REUSE_APP_TICKET:-0}" != 1 ]]; then
    ditto -c -k --norsrc --noextattr --noacl --keepParent "$app" "$stage/submit.zip"
    xcrun notarytool submit "$stage/submit.zip" "${auth[@]}" --wait
fi
xcrun stapler staple "$app"
xcrun stapler validate "$app"
spctl --assess --type execute --verbose "$app"
mkdir "$stage/files"
archive="CytoRhytm-$version-$build-arm64.dmg"
image="$stage/files/$archive"
"$dmg_python" ../../macos/installer.py "$app" "$image" "$stage/Install.png"
codesign --force --sign "$identity" --timestamp "$image"
codesign --verify --strict "$image"
xcrun notarytool submit "$image" "${auth[@]}" --wait
xcrun stapler staple "$image"
bash ../../macos/Tests/Distribution.sh "$image"
(cd "$stage/files" && shasum -a 256 "$archive" > SHA256SUMS.txt)
mv "$stage/files" "$build"
(cd "$build" && shasum -a 256 -c SHA256SUMS.txt)
printf 'Local release artifacts: %s/%s\n' "$PWD" "$build"
