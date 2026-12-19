#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"
bundle="$PWD/build/SimpleTxt.app"
contents="$bundle/Contents"
architecture="$(uname -m)"

mkdir -p "$contents/MacOS" "$contents/Resources"
# Keep the development copy out of the installed app's Launch Services record.
if [[ -f "$contents/Info.plist" ]] && [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$contents/Info.plist")" == "local.simpletxt.editor" ]]; then
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$bundle"
fi
cp Info.plist "$contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier local.simpletxt.editor.development' \
    -c 'Set :CFBundleDisplayName SimpleTxt (Development)' "$contents/Info.plist"
cp Resources/AppIcon.icns THIRD_PARTY_NOTICES.md "$contents/Resources/"
cp -R Resources/*.lproj "$contents/Resources/"
xcrun swiftc -swift-version 5 -O -target "$architecture-apple-macos13.0" \
    -framework AppKit -module-name SimpleTxt Sources/*.swift -o "$contents/MacOS/SimpleTxt"
codesign --force --sign - "$bundle"
printf '%s\n' "$bundle"
