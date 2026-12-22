#!/bin/zsh
# Build mirror-use CLI + MirrorUse.app (single executable bundle).
#
# Usage:
#   ./scripts/build-app.sh --stage-only  Package in a new /tmp directory without installing or stopping the daemon.
#   ./scripts/build-app.sh            Install to ~/Applications/MirrorUse.app (user-writable: no admin helper).
#   ./scripts/build-app.sh --system   Build and sign a copy, then print the sudo commands that install it to
#                                     /Library/Application Support/MirrorUse/MirrorUse.app (root-owned). Only
#                                     there does MirrorUse register its root helper (admin-protected audit log,
#                                     pause state no program running as you can clear). This script never runs
#                                     sudo itself: run the printed commands yourself, in your own terminal.
#
# Signing behavior:
#   - Set MIRROR_USE_SIGN_ID="<Your Signing Identity>" for a stable TCC permission identity across rebuilds.
#   - Otherwise prefers a "Developer ID Application" certificate, then "Apple Development", then ad-hoc (-).
#   - Whoever can use the signing key without your approval can build a copy macOS treats as MirrorUse
#     (same permissions, same Keychain access, accepted by the admin helper). Set the key's access in
#     Keychain Access to ask every time, or keep it in a separate keychain that is normally locked.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
STAGE_ONLY=0
SYSTEM_INSTALL=0
for arg in "$@"; do
  case "$arg" in
    --stage-only) STAGE_ONLY=1 ;;
    --system) SYSTEM_INSTALL=1 ;;
    -h|--help) sed -n '2,17p' "$0"; exit 0 ;;
    *) echo "Unknown option: $arg" >&2; exit 2 ;;
  esac
done
SYSTEM_APP="/Library/Application Support/MirrorUse/MirrorUse.app"
if [[ $STAGE_ONLY == 1 ]]; then
  [[ $SYSTEM_INSTALL == 0 ]] || exit 2
  stage="$(mktemp -d /tmp/mirror-use.XXXXXXXX)"
  APP_DIR="$stage/MirrorUse.app"
elif [[ $SYSTEM_INSTALL == 1 ]]; then
  APP_DIR="$ROOT/.build/stage/MirrorUse.app"
  rm -rf "$APP_DIR"
else
  APP_DIR="${MIRROR_USE_APP:-$HOME/Applications/MirrorUse.app}"
fi
BIN_LINK_DIR="${MIRROR_USE_BIN_DIR:-$HOME/.local/bin}"

echo "[1/4] Building release binary via SwiftPM..."
cd "$ROOT"
swift build -c release

BINARY="$(swift build -c release --show-bin-path)/mirror-use"
if [[ ! -x "$BINARY" ]]; then
  echo "ERROR: Built binary not found at $BINARY" >&2
  exit 1
fi

if [[ $STAGE_ONLY == 1 || $SYSTEM_INSTALL == 1 ]]; then
  echo "[2/4] Leaving the running daemon alone (it pauses when you replace the installed copy)."
else
  echo "[2/4] Stopping any running MirrorUse daemon..."
  "$BINARY" daemon-stop >/dev/null 2>&1 || true
fi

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
  <string>0.3.2</string>
  <key>CFBundleVersion</key>
  <string>__BUILD_STAMP__</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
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

# Root helper that keeps an audit log no user-level program can delete and decides whether MirrorUse is
# paused. MirrorUse.app registers it with SMAppService only when the app is installed root-owned
# (--system); the person approves it once in System Settings > General > Login Items.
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
  AUTO_CERT="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Developer ID Application:/ {print $2; exit}' || true)"
  if [[ -z "$AUTO_CERT" ]]; then
    AUTO_CERT="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development:/ {print $2; exit}' || true)"
  fi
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

case "$SIGN_ID" in
  "Developer ID Application:"*) ;;
  -) echo "WARNING: ad-hoc signature: permissions reset on every build and the admin helper refuses every connection." >&2 ;;
  *) echo "NOTE: not a Developer ID signature. The admin helper then accepts any code signed with this certificate." >&2 ;;
esac
echo "REMINDER: anyone who can use this signing key without asking you can build a copy macOS treats as MirrorUse." >&2
echo "          In Keychain Access, set the key's access to ask every time (or keep it in a separate, locked keychain)." >&2

if [[ $STAGE_ONLY == 1 ]]; then
  echo "$APP_DIR"
  exit 0
fi
if [[ $SYSTEM_INSTALL == 0 ]]; then
  mkdir -p "$BIN_LINK_DIR"
  ln -sf "$APP_DIR/Contents/MacOS/MirrorUse" "$BIN_LINK_DIR/mirror-use"
fi

# Seed starter ios-system experience pack if user packs dir does not have one yet.
USER_PACKS="$HOME/.config/iphone-mirror-use/packs"
mkdir -p "$USER_PACKS"
if [[ ! -f "$USER_PACKS/ios-system.json" && -f "$ROOT/packs/ios-system.json" ]]; then
  cp "$ROOT/packs/ios-system.json" "$USER_PACKS/ios-system.json"
fi

if [[ $SYSTEM_INSTALL == 1 ]]; then
  STAGED_SHA="$(shasum -a 256 "$APP_DIR/Contents/MacOS/MirrorUse" | awk '{print $1}')"
  echo ""
  echo "Built and signed: $APP_DIR (SHA-256 of the executable: $STAGED_SHA)"
  echo ""
  echo "Run these yourself to install it root-owned (they need your administrator password):"
  echo ""
  echo "  sudo mkdir -p \"/Library/Application Support/MirrorUse\""
  echo "  sudo rm -rf \"$SYSTEM_APP\""
  echo "  sudo ditto \"$APP_DIR\" \"$SYSTEM_APP\""
  echo "  sudo chown -R root:wheel \"$SYSTEM_APP\""
  echo "  sudo chmod -R go-w \"$SYSTEM_APP\""
  echo "  shasum -a 256 \"$SYSTEM_APP/Contents/MacOS/MirrorUse\"   # must print $STAGED_SHA"
  echo ""
  echo "Then point the command at it, delete the user-writable copy (if any) and start the new one:"
  echo ""
  echo "  mkdir -p \"$BIN_LINK_DIR\" && ln -sf \"$SYSTEM_APP/Contents/MacOS/MirrorUse\" \"$BIN_LINK_DIR/mirror-use\""
  echo "  rm -rf ~/Applications/MirrorUse.app"
  echo "  open \"$SYSTEM_APP\""
  echo ""
  echo "Approve MirrorUse in System Settings > General > Login Items, then check: $BIN_LINK_DIR/mirror-use doctor"
  echo "(The staged copy in .build/stage is user-writable: copy it right after building, from your own terminal.)"
  exit 0
fi

echo ""
echo "Built & installed:"
echo "  Daemon app : $APP_DIR"
echo "  CLI binary : $BIN_LINK_DIR/mirror-use"
echo "  Packs dir  : $USER_PACKS"
echo ""
echo "Note: $APP_DIR is writable by your account, so the admin helper stays off. For the admin-protected"
echo "      audit log and a pause no program running as you can clear, use ./scripts/build-app.sh --system."
echo ""
echo "Next: Grant Accessibility + Screen Recording to MirrorUse.app once, then run:"
echo "  $BIN_LINK_DIR/mirror-use doctor"
