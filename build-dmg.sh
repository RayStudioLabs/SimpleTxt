#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"
./build-mac.sh

app="build/SimpleTxt.app"
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")
architecture=$(/usr/bin/lipo -archs "$app/Contents/MacOS/SimpleTxt")
name="SimpleTxt-$version-$architecture.dmg"
work=$(mktemp -d "$PWD/build/.dmg.XXXXXX")
trap '/bin/rm -R -- "$work"' EXIT

stage="$work/stage"
mkdir "$stage"
codesign --verify --strict "$app"
/usr/bin/ditto "$app" "$stage/SimpleTxt.app"
# Only the copy staged for installation uses the release identifier.
cp Info.plist "$stage/SimpleTxt.app/Contents/Info.plist"
codesign --force --sign - "$stage/SimpleTxt.app"
codesign --verify --deep --strict "$stage/SimpleTxt.app"
ln -s /Applications "$stage/Applications"

cat > "$stage/Read Me.txt" <<EOF
SimpleTxt $version
macOS 13+ · $architecture

将 SimpleTxt.app 拖入 Applications，推出镜像后从「应用程序」打开。
Drag SimpleTxt.app into Applications. Eject the disk image, then open the app from Applications.

此版本使用 ad-hoc 签名，未经 Apple 公证。
This build is ad-hoc signed and has not been notarized by Apple.
EOF

hdiutil create -quiet -srcfolder "$stage" -fs HFS+ -format UDZO -volname "SimpleTxt $version" "$work/$name"
hdiutil verify -quiet "$work/$name"
mv "$work/$name" "build/$name"
(cd build && shasum -a 256 "$name" > SHA256SUMS.txt)
printf '%s\n' "$PWD/build/$name" "$PWD/build/SHA256SUMS.txt"
