#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
# Supply a source checkout of 0.7.1, never a production app or live database.
old="${1:?需要 0.7.1 Sources/Core 路径}"
dir="$(mktemp -d "$PWD/build/roundtrip-v6.XXXXXXXX")"
trap 'rm -rf "$dir"' EXIT
mkdir -p build/module-cache
xcrun swiftc -module-cache-path build/module-cache -D PREVIOUS "$old"/*.swift Tests/ArchiveRoundTrip/main.swift -lsqlite3 -o "$dir/v5"
xcrun swiftc -module-cache-path build/module-cache -D ARCHIVE_ONLY Sources/Core/*.swift Tests/ArchiveRoundTrip/main.swift -lsqlite3 -o "$dir/v6"
cd "$dir"
./v5 seed
./v6 upgrade
./v5 reject
./v6 rollback
./v5 verify
