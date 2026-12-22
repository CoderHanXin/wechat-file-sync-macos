#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
version="${1:-0.8.0}"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][A-Za-z0-9.-]+)?$ ]]
pack="WeChatFileSync-v$version"
zip="$pack-macOS.zip"
(cd dist && shasum -a 256 -c "$zip.sha256")
fixture="$(mktemp -d "$PWD/build/release-check.XXXXXXXX")"
trap 'rm -rf "$fixture"' EXIT
ditto -x -k "dist/$zip" "$fixture"
app="$fixture/$pack/WeChatFileSync.app"
binary="$app/Contents/MacOS/WeChatFileSync"
codesign --verify --strict "$app"
# Account setup uses renamex_np only for its own new directory. No old file swap,
# permission policy or symlink recovery entry points may survive in either slice.
# Organization uses renameatx_np with RENAME_EXCL for an archive-side move.
for arch in arm64 x86_64; do
    nm -arch "$arch" -u "$binary" > "$fixture/$arch.symbols"
    grep -Eq '(^| )_linkat$' "$fixture/$arch.symbols"
    if grep -Eq '(^| )_(f?chmod(at)?|unlink(at)?|symlink(at)?|f?setxattr)$' "$fixture/$arch.symbols"; then exit 1; fi
done
case "$(xcrun lipo -archs "$binary")" in "arm64 x86_64"|"x86_64 arm64") ;; *) exit 1 ;; esac
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")" = 0xRock3.WechatFileSync
codesign -d --xml --entitlements - "$app" >"$fixture/package.plist"
# Execute only the re-signed copy. Never start the shipping bundle ID in tests.
id=local.hxl.WeChatSyncReleaseValidation
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $id" "$app/Contents/Info.plist"
codesign --force --sign - --identifier "$id" --entitlements entitlements.plist "$app"
codesign --verify --strict "$app"
codesign -d --xml --entitlements - "$app" >"$fixture/validation.plist"
cmp "$fixture/package.plist" "$fixture/validation.plist"
test "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.app-sandbox' "$fixture/validation.plist")" = true
codesign -dv "$app" 2>&1 | grep -Fx "Identifier=$id"
"$binary" --help > "$fixture/help"
grep -F -- '--rollback-v5' "$fixture/help"
if grep -Eq -- '--(apply-read-only|set-read-only|restore-links|rollback-hard-links)' "$fixture/help"; then exit 1; fi
"$binary" --self-test
echo "PASS native $(uname -m) --self-test"
if [ "$(uname -m)" = arm64 ] && /usr/bin/arch -x86_64 /usr/bin/true 2>/dev/null; then
    /usr/bin/arch -x86_64 "$binary" --self-test
    echo "PASS Rosetta x86_64 --self-test"
fi
echo "PASS release ZIP, arm64 + x86_64, signature, identical entitlements, isolated entry point"
