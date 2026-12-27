#!/bin/bash
# Explicit release step. Submits only the Developer ID build to Apple's notary
# service. Leaves the archive and appcast locally for review before publication.
set -euo pipefail
cd "$(dirname "$0")/../build/direct"
stage=$(mktemp -d "${TMPDIR:-/tmp}/cytorhytm-notary.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
app="$stage/CytoRhytm.app"
info=$app/Contents/Info.plist
account=org.cytorhytm.desktop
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
[[ $(plutil -extract SUFeedURL raw "$info") == https://labrhytm.com/cytorhytm/appcast.xml ]]
build=$(plutil -extract CFBundleVersion raw "$info")
version=$(plutil -extract CFBundleShortVersionString raw "$info")
[[ $build =~ ^[0-9]+$ && $version =~ ^[0-9]+(\.[0-9]+)*$ ]]
[[ ! -e "$build" ]] || { echo "Build $build already has artifacts. Use a fresh build number." >&2; exit 1; }
ditto -c -k --keepParent "$app" "$stage/submit.zip"
xcrun notarytool submit "$stage/submit.zip" "${auth[@]}" --wait
xcrun stapler staple "$app"
xcrun stapler validate "$app"
spctl --assess --type execute --verbose "$app"
mkdir "$stage/files"
archive="CytoRhytm-$version-$build-arm64.zip"
ditto -c -k --keepParent "$app" "$stage/files/$archive"
./generate_appcast --account "$account" --download-url-prefix "https://downloads.labrhytm.com/cytorhytm/$build/" \
  --link https://labrhytm.com/cytorhytm/ "$stage/files"
./sign_update --account "$account" --verify "$stage/files/appcast.xml"
mv "$stage/files" "$build"
shasum -a 256 "$build/$archive"
printf 'Local release artifacts: %s/%s\n' "$PWD" "$build"
