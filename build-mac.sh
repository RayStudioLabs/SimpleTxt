#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"
bundle="$PWD/build/SimpleTxt.app"
contents="$bundle/Contents"
architecture="$(uname -m)"

mkdir -p "$contents/MacOS" "$contents/Resources"
cp Info.plist "$contents/Info.plist"
cp Resources/AppIcon.icns THIRD_PARTY_NOTICES.md "$contents/Resources/"
cp -R Resources/*.lproj "$contents/Resources/"
xcrun swiftc -swift-version 5 -O -target "$architecture-apple-macos13.0" \
    -framework AppKit -module-name SimpleTxt Sources/*.swift -o "$contents/MacOS/SimpleTxt"
codesign --force --sign - "$bundle"
printf '%s\n' "$bundle"
