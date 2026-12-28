#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
git show aab1119bcbdd5eb2a6e529e464c29a8871b4164a:Sources/Core/DatagramVideo.swift > "$work/base.swift"
{ echo 'import Foundation'; sed -n '/^extension Data {/,/^}/p' Sources/Core/Protocol.swift; } > "$work/Data.swift"
for version in base current; do
    sourceFile=Sources/Core/DatagramVideo.swift
    if [[ "$version" == base ]]; then sourceFile="$work/base.swift"; fi
    swiftc -O "$work/Data.swift" "$sourceFile" Tools/UDPComparison/main.swift -o "$work/$version"
    "$work/$version" > "$work/$version.log"
done
diff -u "$work/base.log" "$work/current.log" | head -60
wc -l "$work/current.log"
for version in base current; do
    echo "$version"
    "$work/$version" bench
done
