#!/bin/bash
# Test the direct build and Sparkle's signed feed without touching a signing
# identity, a production URL or the developer's own app bundle.
set -euo pipefail
cd "$(dirname "$0")/../.."
stage=$(mktemp -d "${TMPDIR:-/tmp}/cytorhytm-updates.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage"/{macos,third_party,.cytorhytm,archives}
cp -R macos/Sources macos/Info.plist macos/{build,updates}.sh "$stage/macos/"
cp LICENSE NOTICE TRADEMARKS.md "$stage/"
cp macos/Tests/UpdateProbe.swift "$stage/"
cp third_party/FlowKit-LICENSE.txt "$stage/third_party/"
cp .cytorhytm/worker.tar "$stage/.cytorhytm/"
for cached in .cytorhytm/Sparkle-*.tar.xz; do
    if [[ -f "$cached" ]]; then cp "$cached" "$stage/.cytorhytm/"; fi
done
cd "$stage"
cat > key.swift <<'SWIFT'
import CryptoKit
import Foundation
let key = Curve25519.Signing.PrivateKey()
try key.rawRepresentation.base64EncodedString().write(toFile: "test.key", atomically:true, encoding:.utf8)
print(key.publicKey.rawRepresentation.base64EncodedString())
SWIFT
CYTO_TEST_PUBLIC_KEY=$(swift -module-cache-path "$stage/.cytorhytm/swiftmodule" key.swift)
export CYTO_TEST_PUBLIC_KEY
bash macos/build.sh --update-test
app=build/UpdateTest.app
for notice in LICENSE NOTICE TRADEMARKS.md; do
    cmp "$notice" "$app/Contents/Resources/$notice"
done
codesign --verify --deep --strict "$app"
otool -L "$app/Contents/MacOS/CytoRhytm" | grep '@rpath/Sparkle.framework'
ditto -c -k --keepParent "$app" archives/UpdateTest.zip
build/generate_appcast --ed-key-file test.key --download-url-prefix http://127.0.0.1:18764/ archives
build/sign_update --verify --ed-key-file test.key archives/appcast.xml
swiftc -swift-version 5 -parse-as-library -module-cache-path "$stage/.cytorhytm/swiftmodule" \
    -F "$app/Contents/Frameworks" -framework Sparkle -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    -D CYTO_UPDATES macos/Sources/ManualUpdates.swift UpdateProbe.swift -o "$app/Contents/MacOS/CytoRhytm"
python3 - <<'PY'
import os, plistlib, subprocess, threading, xml.etree.ElementTree as et
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
info = plistlib.loads(Path('build/UpdateTest.app/Contents/Info.plist').read_bytes())
assert info['SUPublicEDKey'] == os.environ['CYTO_TEST_PUBLIC_KEY']
assert info['SUFeedURL'] == 'http://127.0.0.1:18764/appcast.xml'
assert info['SURequireSignedFeed'] and info['SUVerifyUpdateBeforeExtraction'] and info['SURequireFeedBundleIdentifier']
assert not info['SUAllowsAutomaticUpdates'] and not info['SUEnableAutomaticChecks']
assert 'SUScheduledCheckInterval' not in info
feed = Path('archives/appcast.xml').read_text()
channel = et.fromstring(feed).find('channel')
assert channel.findtext('{*}bundleIdentifier') == info['CFBundleIdentifier']
assert channel.findtext('item/{*}version') == info['CFBundleVersion']
item = channel.find('item/enclosure')
assert item.attrib['url'] == 'http://127.0.0.1:18764/UpdateTest.zip'
signature = next(v for k, v in item.attrib.items() if k.endswith('}edSignature'))
subprocess.run(['build/sign_update', '--verify', '--ed-key-file', 'test.key', 'archives/UpdateTest.zip', signature], check=True)

requests = []
class Feed(BaseHTTPRequestHandler):
    def do_GET(self):
        requests.append(self.path)
        if self.path != '/appcast.xml':
            return self.send_error(404)
        self.send_response(200)
        self.send_header('Content-Type', 'application/xml')
        self.send_header('Cache-Control', 'no-store')
        self.end_headers()
        self.wfile.write(feed.encode())

with HTTPServer(('127.0.0.1', 0), Feed) as server:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    info['SUFeedURL'] = f'http://127.0.0.1:{server.server_port}/appcast.xml'
    client = Path('build/UpdateTest.app')
    latest = info['CFBundleVersion']
    for build, expected in [(str(int(latest)-1), latest), (latest, 'current')]:
        info['CFBundleVersion'] = build
        (client / 'Contents/Info.plist').write_bytes(plistlib.dumps(info))
        subprocess.run(['codesign', '-fs', '-', client], check=True)
        requests.clear()
        options = ['--previously-enabled'] if build != latest else []
        subprocess.run([client / 'Contents/MacOS/CytoRhytm', expected, *options], check=True, timeout=16)
        assert requests == ['/appcast.xml'], requests
    server.shutdown()
print('Sparkle test build, bundle, feed and archive checks passed.')
PY
