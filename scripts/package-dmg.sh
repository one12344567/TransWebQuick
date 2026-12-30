#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

APP="${SPOTTRANS_APP_PATH:-$PWD/native/build/SpotTrans.app}"
if [[ ! -d "$APP" ]]; then
  echo "App bundle not found: $APP" >&2
  exit 1
fi

version="$(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist")"
test -s "$APP/Contents/Resources/dictionary.sqlite"
codesign --verify --deep --strict "$APP"

if [[ "${SPOTTRANS_RELEASE:-0}" == 1 ]]; then
  arches=" $(lipo -archs "$APP/Contents/MacOS/SpotTrans") "
  [[ "$arches" == *" arm64 "* && "$arches" == *" x86_64 "* ]]
fi

OUT_DMG="${1:-$PWD/dist/SpotTrans-v${version}-macOS-universal.dmg}"
mkdir -p "$(dirname "$OUT_DMG")"

stage_dir="$(mktemp -d "${TMPDIR:-/tmp}/spottrans-dmg-stage.XXXXXX")"
mount_dir="$(mktemp -d "${TMPDIR:-/tmp}/spottrans-dmg-mount.XXXXXX")"
cleanup() {
  if [[ -d "$mount_dir" ]]; then
    hdiutil detach "$mount_dir" -force >/dev/null 2>&1 || true
  fi
  rm -rf "$stage_dir" "$mount_dir"
}
trap cleanup EXIT

ditto "$APP" "$stage_dir/SpotTrans.app"
ln -s /Applications "$stage_dir/Applications"

rm -f "$OUT_DMG"
created=0
for attempt in 1 2 3 4; do
  if hdiutil create \
    -volname "SpotTrans" \
    -srcfolder "$stage_dir" \
    -fs HFS+ \
    -nospotlight \
    -ov \
    -format UDZO \
    -imagekey zlib-level=9 \
    "$OUT_DMG"; then
    created=1
    break
  fi
  echo "hdiutil create attempt $attempt failed; retrying..." >&2
  rm -f "$OUT_DMG"
  sleep 2
done
[[ "$created" -eq 1 ]]

hdiutil verify "$OUT_DMG"
hdiutil attach "$OUT_DMG" -readonly -nobrowse -noautoopen -mountpoint "$mount_dir"
test -d "$mount_dir/SpotTrans.app"
test -L "$mount_dir/Applications"
test "$(readlink "$mount_dir/Applications")" = "/Applications"
test -s "$mount_dir/SpotTrans.app/Contents/Resources/dictionary.sqlite"
codesign --verify --deep --strict "$mount_dir/SpotTrans.app"
if [[ "${SPOTTRANS_RELEASE:-0}" == 1 ]]; then
  mounted_arches=" $(lipo -archs "$mount_dir/SpotTrans.app/Contents/MacOS/SpotTrans") "
  [[ "$mounted_arches" == *" arm64 "* && "$mounted_arches" == *" x86_64 "* ]]
fi
hdiutil detach "$mount_dir" || { sleep 1; hdiutil detach "$mount_dir" -force; }

printf 'Packaged & verified DMG: %s\n' "$OUT_DMG"
