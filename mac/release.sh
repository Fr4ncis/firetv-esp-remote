#!/bin/sh
# Publishes the version in build.sh: builds the app, uploads its zip to the public release bucket,
# then a signed latest.json, from which running copies update (Update.swift), and last a GitHub release.
# The Ed25519 release key lives in this Mac's Keychain (service firetv-remote-release-key).
#   DRY_RUN=1 BASE_URL=file:///some/dir mac/release.sh   writes build/ only, for a local test
set -eu
cd "$(dirname "$0")"
BUCKET=firetv-esp-remote-releases
BASE="${BASE_URL:-https://$BUCKET.s3.eu-west-1.amazonaws.com}"
NAME=FireTVRemote-macos-arm64.zip
if [ "${DRY_RUN:-0}" != 1 ]; then
  git fetch -q origin main
  git diff --quiet HEAD && [ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] || {
    echo "commit and push to main first: the release is tagged there" >&2
    exit 1
  }
fi
sh build.sh
VERSION=$(plutil -extract CFBundleShortVersionString raw "build/Fire TV ESP Remote.app/Contents/Info.plist")
if [ "${DRY_RUN:-0}" != 1 ] && [ -n "$(aws s3api list-objects-v2 --bucket $BUCKET --prefix "v$VERSION/" --query 'Contents[].Key' --output text | grep -v None)" ]; then
  echo "v$VERSION is already released; raise VERSION in build.sh" >&2
  exit 1
fi
rm -f build/$NAME
ditto -c -k --keepParent "build/Fire TV ESP Remote.app" build/$NAME
SHA=$(shasum -a 256 build/$NAME | cut -d' ' -f1)
URL="$BASE/v$VERSION/$NAME"
KEY=$(security find-generic-password -s firetv-remote-release-key -w)
cat > build/sign.swift <<'EOF'
import CryptoKit
import Foundation
let env = ProcessInfo.processInfo.environment
let key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(base64Encoded: env["KEY"]!)!)
print(try key.signature(for: Data(env["MESSAGE"]!.utf8)).base64EncodedString())
EOF
SIG=$(KEY="$KEY" MESSAGE="firetv-remote $VERSION $SHA $URL" swift build/sign.swift)
printf '{"version":"%s","sha256":"%s","url":"%s","signature":"%s"}\n' "$VERSION" "$SHA" "$URL" "$SIG" > build/latest.json
[ "${DRY_RUN:-0}" = 1 ] && exit 0
# The archive first, so the manifest never names a file that is not there yet
aws s3 cp --no-progress build/$NAME "s3://$BUCKET/v$VERSION/$NAME" --content-type application/zip
aws s3 cp --no-progress build/latest.json "s3://$BUCKET/latest.json" --content-type application/json --cache-control no-cache
gh release create "v$VERSION" build/$NAME --target "$(git rev-parse HEAD)" --title "Fire TV ESP Remote $VERSION" --generate-notes
echo "released v$VERSION: $URL"
