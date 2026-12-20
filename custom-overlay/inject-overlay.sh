#!/usr/bin/env bash
# Minimal-invasive custom overlay injector for DroidBridge Magisk module.
# Usage: bash custom-overlay/inject-overlay.sh [STAGING_DIR]
#
# Performs:
#   (a) Downloads official latest cloudflared-linux-arm64 into <staging>/bin/cloudflared (0755)
#   (b) Copies 98-droidbridge-dns53-bypass.sh and cf-tunnel-daemon.sh into the staged module
#   (c) Injects permissions, /data/adb/service.d sync, and boot auto-start hooks into
#       customize.sh, service.sh (before exec), uninstall.sh, and module.prop.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STAGING_DIR="${1:-root-frontend/build/generated/magiskModule/stable}"
CLOUDFLARED_URL="${CLOUDFLARED_URL:-https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-arm64}"

if [ ! -d "$STAGING_DIR" ] || [ ! -f "$STAGING_DIR/module.prop" ]; then
  echo "ERROR: Invalid Magisk staging directory: $STAGING_DIR" >&2
  exit 1
fi

echo "==> Injecting custom overlay into: $STAGING_DIR"

# ---------------------------------------------------------------------------
# (a) Obtain official latest cloudflared-linux-arm64 -> bin/cloudflared (0755)
# ---------------------------------------------------------------------------
mkdir -p "$STAGING_DIR/bin"
CF_DEST="$STAGING_DIR/bin/cloudflared"

if [ -n "${CLOUDFLARED_BIN:-}" ] && [ -f "$CLOUDFLARED_BIN" ]; then
  echo "==> Using pre-supplied cloudflared binary: $CLOUDFLARED_BIN"
  cp -f "$CLOUDFLARED_BIN" "$CF_DEST"
else
  echo "==> Downloading latest cloudflared-linux-arm64 from $CLOUDFLARED_URL"
  curl -fL --retry 3 --retry-delay 2 -o "$CF_DEST" "$CLOUDFLARED_URL"
fi

# Verify the binary is a valid 64-bit little-endian ARM64 ELF executable (> 1 MB).
CF_SIZE="$(wc -c < "$CF_DEST" | tr -d '[:space:]')"
if [ "$CF_SIZE" -lt 1048576 ]; then
  echo "ERROR: Downloaded cloudflared is unexpectedly small (${CF_SIZE} bytes)" >&2
  exit 1
fi

ELF_HEADER="$(od -An -tx1 -N20 "$CF_DEST" | tr -d ' \n')"
# Bytes 0..5: 7f 45 4c 46 02 01 (64-bit LE ELF); Bytes 18..19: b7 00 (EM_AARCH64 = 183)
case "$ELF_HEADER" in
  7f454c460201*b700)
    echo "==> Verified cloudflared ARM64 ELF (${CF_SIZE} bytes)"
    ;;
  *)
    echo "ERROR: cloudflared is not a valid ARM64 ELF binary (header: $ELF_HEADER)" >&2
    exit 1
    ;;
esac
chmod 0755 "$CF_DEST"

# ---------------------------------------------------------------------------
# (b) Bundle 98-droidbridge-dns53-bypass.sh and cf-tunnel-daemon.sh (LF-only)
# ---------------------------------------------------------------------------
mkdir -p "$STAGING_DIR/service.d" "$STAGING_DIR/scripts"

tr -d '\r' < "$SCRIPT_DIR/service.d/98-droidbridge-dns53-bypass.sh" > "$STAGING_DIR/service.d/98-droidbridge-dns53-bypass.sh"
chmod 0755 "$STAGING_DIR/service.d/98-droidbridge-dns53-bypass.sh"

tr -d '\r' < "$SCRIPT_DIR/scripts/cf-tunnel-daemon.sh" > "$STAGING_DIR/scripts/cf-tunnel-daemon.sh"
chmod 0755 "$STAGING_DIR/scripts/cf-tunnel-daemon.sh"

# ---------------------------------------------------------------------------
# (c) Inject install-time permissions & service.d sync into customize.sh
# ---------------------------------------------------------------------------
CUSTOMIZE_SH="$STAGING_DIR/customize.sh"
MARKER="# --- custom-overlay: cf-tunnel & dns53-bypass ---"

if ! grep -qF "$MARKER" "$CUSTOMIZE_SH"; then
  cat >> "$CUSTOMIZE_SH" <<'EOF'

# --- custom-overlay: cf-tunnel & dns53-bypass ---
set_perm "$MODPATH/bin/cloudflared" 0 0 0755
set_perm "$MODPATH/scripts/cf-tunnel-daemon.sh" 0 0 0755
set_perm "$MODPATH/service.d/98-droidbridge-dns53-bypass.sh" 0 0 0755

ui_print "- Installing custom Cloudflare Tunnel & DNS53 bypass overlay"
mkdir -p /data/adb/service.d
cp -f "$MODPATH/service.d/98-droidbridge-dns53-bypass.sh" /data/adb/service.d/98-droidbridge-dns53-bypass.sh
set_perm /data/adb/service.d/98-droidbridge-dns53-bypass.sh 0 0 0755
# --- end custom-overlay ---
EOF
  echo "==> Injected overlay block into customize.sh"
fi

# ---------------------------------------------------------------------------
# (d) Inject boot-time sync & cf-tunnel-daemon launch into service.sh BEFORE exec
# ---------------------------------------------------------------------------
SERVICE_SH="$STAGING_DIR/service.sh"
if ! grep -qF "$MARKER" "$SERVICE_SH"; then
  OVERLAY_SNIPPET="$(cat <<'EOF'
# --- custom-overlay: cf-tunnel & dns53-bypass ---
if [ -f "$MODDIR/service.d/98-droidbridge-dns53-bypass.sh" ]; then
    mkdir -p /data/adb/service.d
    cp -f "$MODDIR/service.d/98-droidbridge-dns53-bypass.sh" /data/adb/service.d/98-droidbridge-dns53-bypass.sh
    chmod 0755 /data/adb/service.d/98-droidbridge-dns53-bypass.sh
    sh /data/adb/service.d/98-droidbridge-dns53-bypass.sh --now >/dev/null 2>&1 || true
fi
if [ -f "$MODDIR/scripts/cf-tunnel-daemon.sh" ]; then
    chmod 0755 "$MODDIR/scripts/cf-tunnel-daemon.sh"
    sh "$MODDIR/scripts/cf-tunnel-daemon.sh" >/dev/null 2>&1 &
fi
# --- end custom-overlay ---
EOF
)"
  TMP_SERVICE="$(mktemp)"
  awk -v snippet="$OVERLAY_SNIPPET" '
    !inserted && /^[[:space:]]*exec[[:space:]]/ {
      print snippet
      inserted = 1
    }
    { print }
    END {
      if (!inserted) {
        print snippet
      }
    }
  ' "$SERVICE_SH" > "$TMP_SERVICE"
  mv -f "$TMP_SERVICE" "$SERVICE_SH"
  chmod 0755 "$SERVICE_SH"
  echo "==> Injected overlay block into service.sh (before exec)"
fi

# ---------------------------------------------------------------------------
# (e) Inject cleanup into uninstall.sh so uninstall removes overlay cleanly
# ---------------------------------------------------------------------------
UNINSTALL_SH="$STAGING_DIR/uninstall.sh"
if [ -f "$UNINSTALL_SH" ] && ! grep -qF "$MARKER" "$UNINSTALL_SH"; then
  cat >> "$UNINSTALL_SH" <<'EOF'

# --- custom-overlay: cf-tunnel & dns53-bypass ---
if [ -f /data/adb/droidbridge/droidbridge/logs/cf-tunnel-daemon.pid ]; then
    CF_DAEMON_PID=$(cat /data/adb/droidbridge/droidbridge/logs/cf-tunnel-daemon.pid 2>/dev/null)
    [ -n "$CF_DAEMON_PID" ] && kill "$CF_DAEMON_PID" 2>/dev/null || true
fi
for pid in $(pidof cloudflared 2>/dev/null); do
    exe=$(readlink "/proc/$pid/exe" 2>/dev/null)
    case "$exe" in
        "$MODDIR/bin/cloudflared") kill "$pid" 2>/dev/null || true ;;
    esac
done
rm -f /data/adb/service.d/98-droidbridge-dns53-bypass.sh
# --- end custom-overlay ---
EOF
  echo "==> Injected cleanup block into uninstall.sh"
fi

# ---------------------------------------------------------------------------
# (f) Mark module.prop as custom & strip upstream updateJson (keep versionCode!)
# ---------------------------------------------------------------------------
MODULE_PROP="$STAGING_DIR/module.prop"
TMP_PROP="$(mktemp)"
awk '
  /^version=/ {
    if ($0 !~ /-custom$/) { print $0 "-custom"; next }
  }
  /^description=/ {
    if ($0 !~ /CF Tunnel/) { print $0 " (+ CF Tunnel & DNS53 bypass)"; next }
  }
  /^updateJson=/ {
    next
  }
  { print }
' "$MODULE_PROP" > "$TMP_PROP"
mv -f "$TMP_PROP" "$MODULE_PROP"

# Guarantee pure LF endings for every shell script and module.prop (required by Android & ReleaseTool).
find "$STAGING_DIR" -type f \( -name '*.sh' -o -name 'module.prop' \) | while IFS= read -r f; do
  tr -d '\r' < "$f" > "${f}.lf"
  mv -f "${f}.lf" "$f"
done

echo "==> Custom overlay injection completed successfully."
