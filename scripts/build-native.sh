#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ ! -f native/Resources/dictionary.sqlite ]]; then
 python3 scripts/build-dictionary.py
fi
export CLANG_MODULE_CACHE_PATH="$PWD/native/.build/module-cache"
if [[ ! -f native/Resources/SpotTrans.icns || "${SPOTTRANS_REBUILD_ICON:-0}" == 1 ]]; then
 swift scripts/make-native-icon.swift native/.build/SpotTrans.iconset
 iconutil -c icns native/.build/SpotTrans.iconset -o native/Resources/SpotTrans.icns
fi
build_flags=(--package-path native --build-system native --disable-sandbox --cache-path "$PWD/native/.build/cache" -c release --product SpotTrans)
if [[ "${SPOTTRANS_CAPTURE_ACCEPTANCE:-${PRESSTRANS_CAPTURE_ACCEPTANCE:-0}}" == 1 ]]; then
 swift build "${build_flags[@]}" -Xswiftc -D -Xswiftc CAPTURE_ACCEPTANCE
else
 swift build "${build_flags[@]}"
fi
bin_dir="$(swift build "${build_flags[@]}" --show-bin-path)"
APP="$PWD/native/build/SpotTrans.app"
rm -rf "$APP" "$PWD/native/build/PressTrans.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$bin_dir/SpotTrans" "$APP/Contents/MacOS/SpotTrans"
cp native/Resources/* "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>SpotTrans</string>
<key>CFBundleIdentifier</key><string>com.spottrans.mac</string>
<key>CFBundleName</key><string>SpotTrans</string>
<key>CFBundleDisplayName</key><string>SpotTrans</string>
<key>CFBundleVersion</key><string>12</string>
<key>CFBundleIconFile</key><string>SpotTrans</string>
<key>CFBundleShortVersionString</key><string>0.7.0</string>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>CFBundleLocalizations</key><array><string>en</string><string>zh-Hans</string><string>zh-Hant</string></array>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
if [[ "${SPOTTRANS_RELEASE:-${PRESSTRANS_RELEASE:-0}}" == 1 ]]; then
 # Build each slice independently so both arm64 and x86_64 macOS 26 runners produce a Universal binary.
 host_arch="$(uname -m)"
 if [[ "$host_arch" == "arm64" ]]; then
  other_arch="x86_64"
 elif [[ "$host_arch" == "x86_64" ]]; then
  other_arch="arm64"
 else
  echo "Unsupported host architecture: $host_arch" >&2
  exit 1
 fi
 other_flags=(--package-path native --build-system native --disable-sandbox --cache-path "$PWD/native/.build/cache" --scratch-path "native/.build/$other_arch" --arch "$other_arch" -c release)
 swift build "${other_flags[@]}" --product SpotTrans
 BIN="$APP/Contents/MacOS/SpotTrans"
 lipo -create "$bin_dir/SpotTrans" "$(swift build "${other_flags[@]}" --show-bin-path)/SpotTrans" -output "$BIN"
 arches=" $(lipo -archs "$BIN") "
 [[ "$arches" == *" arm64 "* && "$arches" == *" x86_64 "* ]]
 codesign --force --timestamp=none --sign - "$APP"
 codesign --verify --strict "$APP"
else
 python3 scripts/sign-native.py "$APP"
fi
printf 'Built: %s\n' "$APP"
if [[ "${SPOTTRANS_SKIP_INSTALL:-${PRESSTRANS_SKIP_INSTALL:-0}}" != 1 && "${SPOTTRANS_RELEASE:-${PRESSTRANS_RELEASE:-0}}" != 1 ]]; then
 pkill -x SpotTrans 2>/dev/null || true
 pkill -x PressTrans 2>/dev/null || true
 sleep 0.5
 LSREG="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
 if [[ -x "$LSREG" ]]; then
  "$LSREG" -u "$APP" 2>/dev/null || true
  "$LSREG" -u "/Volumes/macOS-dev/Applications/PressTrans.app" 2>/dev/null || true
  "$LSREG" -u "/Volumes/macOS-dev/Users/yc-dev/Projects/翻译插件/native/build/PressTrans.app" 2>/dev/null || true
  "$LSREG" -u "$HOME/Applications/PressTrans.app" 2>/dev/null || true
  "$LSREG" -u "/Applications/PressTrans.app" 2>/dev/null || true
  "$LSREG" -u "$HOME/Applications/SpotTrans.app" 2>/dev/null || true
 fi
 rm -rf "/Volumes/macOS-dev/Applications/PressTrans.app" "/Volumes/macOS-dev/Users/yc-dev/Projects/翻译插件/native/build/PressTrans.app" "$HOME/Applications/PressTrans.app" "/Applications/PressTrans.app" "$HOME/Applications/SpotTrans.app" "/Applications/SpotTrans.app"
 ditto "$APP" "/Applications/SpotTrans.app"
 codesign --verify --deep --strict "/Applications/SpotTrans.app"
 if [[ -x "$LSREG" ]]; then
  "$LSREG" -f "/Applications/SpotTrans.app" 2>/dev/null || true
 fi
 open "/Applications/SpotTrans.app"
 printf 'Uninstalled old copies, installed & launched: /Applications/SpotTrans.app\n'
fi
