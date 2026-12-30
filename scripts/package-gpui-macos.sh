#!/usr/bin/env bash
# Build the native macOS bundle and DMG without Node or npm.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

VERSION="$(sed -n 's/^version = "\([^"]*\)".*/\1/p' gpui-app/Cargo.toml | head -n 1)"
[ -n "$VERSION" ] || { echo "cannot read version from gpui-app/Cargo.toml" >&2; exit 1; }

DEBUG=false
[ "${1:-}" = "--debug" ] && DEBUG=true

BUNDLE_ID="${APP_BUNDLE_ID:-com.gpuisvn.desktop}"

# Optional cross-compilation target, for example aarch64-apple-darwin when
# building the Apple Silicon DMG on an Intel runner. Empty builds for the
# current Mac architecture.
TARGET_TRIPLE="${MACOS_TARGET_TRIPLE:-}"
TARGET_ARGS=""
TARGET_DIR=""
if [ -n "$TARGET_TRIPLE" ]; then
  if command -v rustup >/dev/null 2>&1 && ! rustup target list --installed | grep -qx "$TARGET_TRIPLE"; then
    echo "Rust target $TARGET_TRIPLE is not installed; run: rustup target add $TARGET_TRIPLE" >&2
    exit 1
  fi
  TARGET_ARGS="--target $TARGET_TRIPLE"
  TARGET_DIR="$TARGET_TRIPLE/"
fi

if $DEBUG; then
  PROFILE=debug
  cargo build $TARGET_ARGS --manifest-path gpui-app/Cargo.toml
else
  PROFILE=release
  cargo build --release $TARGET_ARGS --manifest-path gpui-app/Cargo.toml
fi

BIN="gpui-app/target/${TARGET_DIR}${PROFILE}/GpuiSVN"
[ -f "$BIN" ] || { echo "missing binary: $BIN" >&2; exit 1; }

# The DMG name follows the built binary, not the host running the script.
if [ -n "$TARGET_TRIPLE" ]; then
  case "$TARGET_TRIPLE" in
    aarch64-apple-darwin) ARCH=aarch64 ;;
    x86_64-apple-darwin) ARCH=x64 ;;
    *) echo "unsupported MACOS_TARGET_TRIPLE: $TARGET_TRIPLE" >&2; exit 1 ;;
  esac
else
  case "$(uname -m)" in
    arm64) ARCH=aarch64 ;;
    *) ARCH=x64 ;;
  esac
fi

# Fail fast if a host binary would be packaged under the wrong architecture name.
EXPECTED_MACHO=arm64
if [ "$ARCH" = x64 ]; then
  EXPECTED_MACHO=x86_64
fi
BIN_ARCHS="$(lipo -archs "$BIN" 2>/dev/null || true)"
case " $BIN_ARCHS " in
  *" $EXPECTED_MACHO "*) ;;
  *) echo "binary architecture is '$BIN_ARCHS', expected $EXPECTED_MACHO: $BIN" >&2; exit 1 ;;
esac

DIST="$ROOT/gpui-app/dist"
APP="$DIST/GpuiSVN.app"
DMG="$DIST/GpuiSVN_${VERSION}_${ARCH}.dmg"
# CI builds both architectures in one job. With MACOS_KEEP_DIST=1 keep the DMGs
# already produced for the other architecture and only replace this run's app
# bundle and DMG; otherwise start from a clean dist directory.
if [ "${MACOS_KEEP_DIST:-}" = "1" ]; then
  rm -rf "$APP"
  rm -f "$DMG"
else
  rm -rf "$DIST"
fi
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
install -m 755 "$BIN" "$APP/Contents/MacOS/GpuiSVN"
if [ -f gpui-app/assets/icons/icon.icns ]; then
  install -m 644 gpui-app/assets/icons/icon.icns "$APP/Contents/Resources/icon.icns"
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
  <key>CFBundleExecutable</key><string>GpuiSVN</string>
  <key>CFBundleIconFile</key><string>icon.icns</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleName</key><string>GpuiSVN</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>11.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSSupportsAutomaticGraphicsSwitching</key><true/>
</dict>
</plist>
PLIST

if [ -n "${APPLE_SIGNING_IDENTITY:-}" ] && ! $DEBUG; then
  echo "[gpui] codesigning with $APPLE_SIGNING_IDENTITY"
  # --identifier fixes the code identity to the bundle id, so codesign derives a
  # designated requirement on the certificate instead of the per-build cdhash.
  # Without it an unsigned/ad-hoc build looks like a new app on every release.
  # Apple requires a secure timestamp for notarization; on a self-signed build it
  # only extends the signature past the certificate expiry, so it stays opt-in.
  CS_TIMESTAMP="--timestamp=none"
  [ "${CODESIGN_TIMESTAMP:-off}" = "on" ] && CS_TIMESTAMP="--timestamp"
  codesign --force --options runtime "$CS_TIMESTAMP" \
    --identifier "$BUNDLE_ID" --sign "$APPLE_SIGNING_IDENTITY" "$APP"
  codesign --verify --verbose=2 "$APP"
  codesign -d --verbose=4 "$APP" 2>&1 | grep -E '^(Identifier|Authority|CDHash|TeamIdentifier)' || true
  codesign -d -r- "$APP" 2>&1 | grep '^designated' || true
else
  echo "[gpui] unsigned build (set APPLE_SIGNING_IDENTITY to sign)"
fi

# Staging lives outside dist/ so the release glob dist/*.dmg never matches the
# intermediate read-write image.
WORK="$ROOT/gpui-app/target/dmg-work"
ASSETS="$ROOT/scripts/macos"
BG="${DMG_BACKGROUND:-$ASSETS/background.tiff}"
GUIDE="${DMG_GUIDE:-$ASSETS/dmg-guide.html}"
GUIDE_NAME="Install Guide.html"
VOLNAME="GpuiSVN"

build_plain_dmg() {
  hdiutil create -volname "$VOLNAME" -srcfolder "$APP" -ov -format UDZO "$DMG" >/dev/null
}

# Finder and Spotlight may still hold the freshly mounted image right after the
# AppleScript layout pass. A single `hdiutil detach` then fails with "Resource
# busy" and the build silently falls back to the plain layout, which is exactly
# what happened for the second architecture in a combined CI job. Retry, asking
# Finder to eject in between, before giving up.
detach_volume() {
  local target="$1" attempt
  [ -e "$target" ] || return 0
  for attempt in 1 2 3 4 5; do
    hdiutil detach "$target" -force >/dev/null 2>&1 && return 0
    osascript -e "tell application \"Finder\" to eject disk \"$VOLNAME\"" >/dev/null 2>&1 || true
    sleep 2
  done
  return 1
}

build_styled_dmg() {
  local staging="$WORK/staging" rw="$WORK/dmg-rw.dmg" mount guide_line=""

  rm -rf "$staging" "$rw"
  mkdir -p "$staging/.background" || return 1
  cp -R "$APP" "$staging/GpuiSVN.app" || return 1
  ln -s /Applications "$staging/Applications" || return 1
  install -m 644 "$BG" "$staging/.background/background.tiff" || return 1

  if [ -f "$GUIDE" ]; then
    sed -e "s/{{APP_NAME}}/$VOLNAME/g" -e "s/{{VOLUME}}/$VOLNAME/g" "$GUIDE" > "$staging/$GUIDE_NAME" || return 1
    # 用 Rez/SetFile 给 Install Guide.html 绑定自定义 Finder 图标。
    # guide.icns 的字形按标准文档图标比例占满 256 画布（约 214x250），
    # 在 72px 图标格子里约 60x70，与 GpuiSVN.app（72x72）视觉同大。
    if [ -f "$ASSETS/guide.icns" ] && command -v Rez >/dev/null 2>&1 && command -v SetFile >/dev/null 2>&1 && command -v xxd >/dev/null 2>&1; then
      guide_icon="$WORK/guide-icon.r"
      {
        echo "data 'icns' (-16455) {"
        xxd -p -u -c 32 "$ASSETS/guide.icns" | sed 's/.*/  $"&"/'
        echo "};"
      } > "$guide_icon"
      if ! Rez -append "$guide_icon" -o "$staging/$GUIDE_NAME" >/dev/null 2>&1 ||
         ! SetFile -a C "$staging/$GUIDE_NAME"; then
        echo "[gpui] WARNING: failed to attach custom Install Guide icon" >&2
      fi
    fi
    guide_line="    set position of item \"$GUIDE_NAME\" of container window to {$GUIDE_X, $ICON_Y}"
  fi

  if [ -d "/Volumes/$VOLNAME" ]; then
    # A leftover mount from an earlier build in the same job (for example the
    # previous architecture) would capture `disk "$VOLNAME"` and apply the
    # layout to the wrong window, so detach it first instead of giving up.
    echo "[gpui] WARNING: /Volumes/$VOLNAME is already mounted, detaching it first" >&2
    if ! detach_volume "/Volumes/$VOLNAME"; then
      echo "[gpui] cannot detach /Volumes/$VOLNAME" >&2
      return 1
    fi
    sleep 1
  fi

  hdiutil create -volname "$VOLNAME" -srcfolder "$staging" -ov -format UDRW "$rw" >/dev/null || return 1

  mount="$(hdiutil attach -readwrite -noverify -noautoopen -nobrowse "$rw" | awk -F'\t' '/\/Volumes\//{print $NF; exit}')"
  [ -d "$mount" ] || return 1

  if ! osascript <<APPLESCRIPT
tell application "Finder"
  tell disk "$VOLNAME"
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set the bounds of container window to {100, 100, $((100 + BG_W)), $((100 + BG_H + 28))}
    set viewOptions to the icon view options of container window
    set arrangement of viewOptions to not arranged
    set icon size of viewOptions to $ICON_SIZE
    set background picture of viewOptions to file ".background:background.tiff"
    set position of item "GpuiSVN.app" of container window to {$APP_X, $ICON_Y}
    set position of item "Applications" of container window to {$APPS_X, $ICON_Y}
$guide_line
    update without registering applications
    delay 2
    close
  end tell
end tell
APPLESCRIPT
  then
    detach_volume "$mount" || true
    return 1
  fi

  sync
  detach_volume "$mount" || return 1
  hdiutil convert "$rw" -format UDZO -imagekey zlib-level=9 -o "$DMG" >/dev/null || return 1
  rm -rf "$staging" "$rw"
}

if [ ! -f "$BG" ]; then
  echo "[gpui] no $BG, using plain DMG layout"
  build_plain_dmg
elif ! command -v osascript >/dev/null 2>&1; then
  echo "[gpui] WARNING: osascript unavailable, using plain DMG layout" >&2
  build_plain_dmg
else
  BG_W="$(sips -g pixelWidth "$BG" 2>/dev/null | awk '/pixelWidth/{print $2}')"
  BG_H="$(sips -g pixelHeight "$BG" 2>/dev/null | awk '/pixelHeight/{print $2}')"
  if ! printf '%s %s\n' "$BG_W" "$BG_H" | grep -Eq '^[0-9]+ [0-9]+$'; then
    echo "[gpui] WARNING: cannot read $BG dimensions, using plain DMG layout" >&2
    build_plain_dmg
  else
    ICON_SIZE=72
    # Positions below are tuned for background.tiff: cream label plates at y 400-426
    # centred on x 130 (app), x 525 (Applications) and x 636 (guide). Finder reports
    # the position as the icon centre, whose label sits ~55px lower.
    APP_X=130
    APPS_X=525
    GUIDE_X=636
    ICON_Y=362
    echo "[gpui] styling DMG with $BG (${BG_W}x${BG_H})"
    if build_styled_dmg; then
      echo "[gpui] styled DMG ready"
    else
      echo "[gpui] WARNING: styled DMG failed, falling back to plain layout" >&2
      detach_volume "/Volumes/$VOLNAME" >/dev/null 2>&1 || true
      build_plain_dmg
    fi
  fi
fi

echo "[gpui] app: $APP"
echo "[gpui] dmg: $DMG"
