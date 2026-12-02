#!/bin/zsh
# Build mirror-use CLI + MirrorUse.app (LSUIElement background daemon bundle).
#
# Signing behavior:
#   - Set MIRROR_USE_SIGN_ID="<Your Signing Identity>" for a stable TCC permission identity across rebuilds.
#   - Otherwise auto-detects an installed "Apple Development" certificate if available, falling back to ad-hoc (-).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="${MIRROR_USE_APP:-$HOME/Applications/MirrorUse.app}"
BIN_LINK_DIR="${MIRROR_USE_BIN_DIR:-$HOME/.local/bin}"

echo "[1/4] Building release binary via SwiftPM..."
cd "$ROOT"
swift build -c release

BINARY="$ROOT/.build/release/mirror-use"
if [[ ! -x "$BINARY" ]]; then
  echo "ERROR: Built binary not found at $BINARY" >&2
  exit 1
fi

echo "[2/4] Stopping any running MirrorUse daemon..."
"$BINARY" daemon-stop >/dev/null 2>&1 || true

echo "[3/4] Packaging $APP_DIR ..."
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
cp "$BINARY" "$APP_DIR/Contents/MacOS/MirrorUse"
chmod +x "$APP_DIR/Contents/MacOS/MirrorUse"
if [[ -f "$ROOT/assets/AppIcon.icns" ]]; then
  cp "$ROOT/assets/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
fi

cat > "$APP_DIR/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key>
  <string>io.github.leizikang.iphonemirroruse</string>
  <key>CFBundleName</key>
  <string>MirrorUse</string>
  <key>CFBundleDisplayName</key>
  <string>MirrorUse</string>
  <key>CFBundleExecutable</key>
  <string>MirrorUse</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.2.0</string>
  <key>CFBundleVersion</key>
  <string>__BUILD_STAMP__</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
</dict>
</plist>
PLIST

# Stamp the build so `mirror-use --version` / `doctor` show exactly which code is installed.
BUILD_COMMIT="$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)"
if [[ -n "$(git -C "$ROOT" status --porcelain --untracked-files=no 2>/dev/null)" ]]; then BUILD_COMMIT="${BUILD_COMMIT}+changes"; fi
BUILD_STAMP="${BUILD_COMMIT} $(date '+%Y-%m-%d %H:%M')"
/usr/bin/sed -i '' "s|__BUILD_STAMP__|${BUILD_STAMP}|" "$APP_DIR/Contents/Info.plist"

# Root helper that keeps an audit log no user-level program can delete. MirrorUse.app registers it with
# SMAppService; the person approves it once in System Settings > General > Login Items.
HELPER_LABEL="io.github.leizikang.iphonemirroruse.audithelper"
mkdir -p "$APP_DIR/Contents/Library/LaunchDaemons"
cat > "$APP_DIR/Contents/Library/LaunchDaemons/$HELPER_LABEL.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$HELPER_LABEL</string>
  <key>BundleProgram</key><string>Contents/MacOS/MirrorUse</string>
  <key>ProgramArguments</key>
  <array><string>Contents/MacOS/MirrorUse</string><string>audit-helper</string></array>
  <key>MachServices</key>
  <dict><key>$HELPER_LABEL</key><true/></dict>
  <key>AssociatedBundleIdentifiers</key>
  <array><string>io.github.leizikang.iphonemirroruse</string></array>
</dict>
</plist>
PLIST

SIGN_ID="${MIRROR_USE_SIGN_ID:-}"
if [[ -z "$SIGN_ID" ]]; then
  AUTO_CERT="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development:/ {print $2; exit}' || true)"
  if [[ -n "$AUTO_CERT" ]]; then
    SIGN_ID="$AUTO_CERT"
  else
    SIGN_ID="-"
  fi
fi

echo "[4/4] Signing $APP_DIR with identity: $SIGN_ID"
# Hardened runtime: the CLI in ~/.local/bin is this same signed binary, so without it anyone could inject
# code into it (DYLD_INSERT_LIBRARIES) and act as MirrorUse, including reading the audit log's key.
codesign --force --deep --options runtime --sign "$SIGN_ID" "$APP_DIR"

mkdir -p "$BIN_LINK_DIR"
ln -sf "$APP_DIR/Contents/MacOS/MirrorUse" "$BIN_LINK_DIR/mirror-use"

# Seed starter ios-system experience pack if user packs dir does not have one yet.
USER_PACKS="$HOME/.config/iphone-mirror-use/packs"
mkdir -p "$USER_PACKS"
if [[ ! -f "$USER_PACKS/ios-system.json" && -f "$ROOT/packs/ios-system.json" ]]; then
  cp "$ROOT/packs/ios-system.json" "$USER_PACKS/ios-system.json"
fi

echo ""
echo "Built & installed:"
echo "  Daemon app : $APP_DIR"
echo "  CLI binary : $BIN_LINK_DIR/mirror-use"
echo "  Packs dir  : $USER_PACKS"
echo ""
echo "Next: Grant Accessibility + Screen Recording to MirrorUse.app once, then run:"
echo "  $BIN_LINK_DIR/mirror-use doctor"
