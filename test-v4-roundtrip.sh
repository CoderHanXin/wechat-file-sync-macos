#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
root="$(pwd -P)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/wx-roundtrip.XXXXXXXX")"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$root/build/module-cache"
git archive 135911a Sources/Core | tar -xf - -C "$tmp"
xcrun swiftc -module-cache-path "$root/build/module-cache" -D OLD_READER "$tmp"/Sources/Core/*.swift Tests/VersionRoundTrip/main.swift -lsqlite3 -o "$tmp/v4"
xcrun swiftc -module-cache-path "$root/build/module-cache" Sources/Core/*.swift Sources/App/{ContentCommands,Directories}.swift Tests/VersionRoundTrip/main.swift -lsqlite3 -o "$tmp/v5"
cd "$tmp"
./v4 seed
code=0
./v5 interrupt-upgrade || code=$?
test "$code" = 71
./v4 reject
./v5 resume
./v5 preview
./v5 cancel
code=0
./v5 interrupt-rollback || code=$?
test "$code" = 72
./v4 reject
./v5 rollback
./v4 verify
