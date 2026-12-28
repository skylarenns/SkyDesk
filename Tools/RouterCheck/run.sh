#!/bin/bash
set -eu
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# Compile the host router and receiver without opening any network connections.
{ echo 'import Foundation'; sed -n '/^extension Data {/,/^}/p' Sources/Core/Protocol.swift; } > "$tmp/Data.swift"
swiftc -O Sources/Host/VideoRouter.swift Sources/Core/DatagramVideo.swift \
    "$tmp/Data.swift" Tools/RouterCheck/main.swift -o "$tmp/check"
"$tmp/check"
