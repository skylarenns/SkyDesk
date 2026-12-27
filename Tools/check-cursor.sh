#!/bin/bash
# Run on macOS. Optionally pass a baseline git revision for paired timing.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
source=Sources/Host/CursorMonitor.swift
run() {
    # Instrument only the standalone test copy. Adapt the old system cursor lookup for fixtures.
    sed -e 's/private func poll() {/func poll(_ current: NSCursor? = NSCursor.currentSystem) {/' \
        -e 's/let cursor = NSCursor.currentSystem/let cursor = current/' \
        -e 's/bitmap.representation(using: .png, properties: \[:\])/encodeFixture(bitmap)/' \
        "$tmp/source.swift" > "$tmp/Monitor.swift"
    sed -n '/^public struct RemoteCursor:/,/^}/p' Sources/Core/Protocol.swift > "$tmp/model.swift"
    { echo 'import Foundation'; cat "$tmp/model.swift"; } > "$tmp/Cursor.swift"
    swiftc -O -parse-as-library "$tmp/Monitor.swift" "$tmp/Cursor.swift" Tools/CursorCheck.swift -o "$tmp/check"
    "$tmp/check" "$1"
}
if [[ $# -gt 0 ]]; then
    git show "$1:$source" > "$tmp/source.swift"
    run baseline
fi
cp "$source" "$tmp/source.swift"
run current
