#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

output=build/long-document
mkdir -p "$output"
binary="$output/SimpleTxtTests"
xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macos13.0" -framework AppKit \
    -O -whole-module-optimization -warnings-as-errors -D SIMPLETXT_TESTS \
    -module-name SimpleTxt Sources/*.swift Tests/*.swift -o "$binary"
cp -R Resources/*.lproj "$output/"
for suite in snapshot codec workspace find editor viewport session tabs; do
    "$binary" "$suite" 2>&1 | tee "$output/$suite.log"
done
/bin/bash -c 'trap "" XFSZ; ulimit -f 16; exec "$1" snapshot --limited-file' _ "$binary" | tee "$output/disk-error.log"

if [[ "${1:-}" == "--stress" ]]; then
    for suite in snapshot codec find baseline paste open single migration; do
        /usr/bin/time -l "$binary" "$suite" --stress 2>&1 | tee "$output/$suite-stress.log"
    done
fi
