#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")" && pwd -P)"
mode="${1:-}"
case "$mode" in ""|--manual|--manual-settings|--capture|--historical) ;; *) echo "用法：bash test-desktop.sh [--manual|--manual-settings|--capture|--historical]" >&2; exit 1 ;; esac
mkdir -p "$root/build/module-cache"
sources=("$root"/Sources/Core/*.swift)
for file in "$root"/Sources/App/*.swift; do
    [[ "$file" == */main.swift ]] || sources+=("$file")
done
if [[ "$mode" == --manual* ]]; then
    echo "正在编译临时预览，请等窗口打开。"
fi
xcrun swiftc -D DESKTOP_TESTING -D ARCHIVE_ONLY -module-cache-path "$root/build/module-cache" \
    "${sources[@]}" "$root/Tests/DesktopPreview/main.swift" -lsqlite3 -o "$root/build/desktop-preview-test"
if [[ "$mode" == --manual* ]]; then
    "$root/build/desktop-preview-test" "$root/build/settings-preview.png" "$mode"
    exit 0
fi
if [ "$mode" = --historical ]; then
    "$root/build/desktop-preview-test" "$root/build/historical-archive" --historical
    exit 0
fi
rm -f "$root/build/settings-preview.png" "$root/build/settings-preview.pdf"
if [ -n "${1:-}" ]; then
    "$root/build/desktop-preview-test" "$root/build/settings-preview.png" "$1"
else
    "$root/build/desktop-preview-test" "$root/build/settings-preview.png"
fi
test -s "$root/build/settings-preview.pdf"
if [ "${1:-}" = --capture ]; then
    test -s "$root/build/settings-preview.png"
    test -s "$root/build/settings-preview.general.png"
fi
