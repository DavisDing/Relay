#!/usr/bin/env bash
set -euo pipefail
root_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
app_icon="$root_dir/Resources/AppIcon.icns"
work="$(mktemp -d "${TMPDIR:-/tmp}/relay-dmg-icon-check.XXXXXX")"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/source"
printf 'Relay disk image icon fixture\n' > "$work/source/fixture.txt"
bash "$root_dir/scripts/create-dmg.sh" \
    "$work/source" 'Relay icon check' "$work/original.dmg" >/dev/null
swift -module-cache-path "$work/module-cache" "$root_dir/scripts/set-dmg-icon.swift" \
    "$app_icon" "$work/original.dmg"

# Reproduce an upload/download: copy data bytes only, without Finder metadata.
cat "$work/original.dmg" > "$work/downloaded.dmg"
hdiutil udifderez -xml "$work/downloaded.dmg" > "$work/resources.plist"
[[ "$(plutil -extract icns.0.ID raw "$work/resources.plist")" == '-16455' ]]
plutil -extract icns.0.Data raw "$work/resources.plist" | base64 -D > "$work/embedded.icns"
[[ "$(stat -f %z "$work/embedded.icns")" -lt "$(stat -f %z "$app_icon")" ]]
iconutil -c iconset -o "$work/app.iconset" "$app_icon"
iconutil -c iconset -o "$work/embedded.iconset" "$work/embedded.icns"
for size in 16 32 128 256; do
    name="icon_${size}x${size}"
    [[ -s "$work/embedded.iconset/$name.png" ]]
    cmp "$work/app.iconset/$name@2x.png" "$work/embedded.iconset/$name@2x.png"
done
[[ ! -e "$work/embedded.iconset/icon_512x512@2x.png" ]]
hdiutil verify "$work/downloaded.dmg" >/dev/null

# Reject bad input before modifying a valid image.
shasum -a 256 "$work/downloaded.dmg" > "$work/before.sha"
printf 'invalid icon\n' > "$work/invalid.icns"
if swift -module-cache-path "$work/module-cache" "$root_dir/scripts/set-dmg-icon.swift" \
    "$work/invalid.icns" "$work/downloaded.dmg" > "$work/rejected.log" 2>&1; then
    echo 'FAILED: invalid ICNS was accepted' >&2
    exit 1
fi
shasum -a 256 --check "$work/before.sha" >/dev/null
echo 'PASSED: DMG icon survives a data-only download, image checksums remain valid, invalid icons leave the image intact. Finder display was NOT tested.'
