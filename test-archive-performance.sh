#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build/module-cache
dir="$(mktemp -d "$PWD/build/perf-v6.XXXXXXXX")"
trap 'rm -rf "$dir"' EXIT
args=(-O -whole-module-optimization -module-cache-path build/module-cache)
if [[ -n "${1:-}" ]]; then
    xcrun swiftc "${args[@]}" -D PREVIOUS "$1"/*.swift Tests/ArchivePerformance/main.swift -lsqlite3 -o "$dir/previous"
    "$dir/previous" 1000 10000 50000 100000
fi
xcrun swiftc "${args[@]}" -D ARCHIVE_ONLY Sources/Core/*.swift Tests/ArchivePerformance/main.swift -lsqlite3 -o "$dir/current"
"$dir/current" 1000 10000 50000 100000
