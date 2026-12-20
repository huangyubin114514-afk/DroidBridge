#!/usr/bin/env bash
# Minimal-invasive custom overlay injector for DroidBridge Magisk module (Cloudflare-only slim build).
# Usage: bash custom-overlay/inject-overlay.sh [STAGING_DIR]
#
# Performs:
#   (a) Removes unused built-in Tailscale helper (bin/droidbridge-tsnet) & upstream update.json
#   (b) Downloads official latest cloudflared-linux-arm64 into <staging>/bin/cloudflared (0755)
#   (c) Cross-compiles custom-overlay/dns53 into <staging>/bin/cf-dns53 (0755, static linux/arm64)
#   (d) Copies system/etc/resolv.conf (0644), 98-droidbridge-dns53-bypass.sh, and cf-tunnel-daemon.sh
#   (e) Injects permissions, /data/adb/service.d sync, and boot auto-start / cleanup hooks into
#       customize.sh, service.sh (before exec), uninstall.sh, and module.prop.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STAGING_DIR="${1:-root-frontend/build/generated/magiskModule/stable}"
CLOUDFLARED_URL="${CLOUDFLARED_URL:-https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-arm64}"
CUSTOM_SUFFIX="${CUSTOM_SUFFIX:-$(tr -d '\r\n[:space:]' < "$SCRIPT_DIR/VERSION" 2>/dev/null || echo "custom-r3")}"

if [ ! -d "$STAGING_DIR" ] || [ ! -f "$STAGING_DIR/module.prop" ]; then
  echo "ERROR: Invalid Magisk staging directory: $STAGING_DIR" >&2
  exit 1
fi

verify_arm64_elf() {
  local bin_path="$1"
  local label="$2"
  local min_bytes="$3"
  local size
  size="$(wc -c < "$bin_path" | tr -d '[:space:]')"
  if [ "$size" -lt "$min_bytes" ]; then
    echo "ERROR: ${label} is unexpectedly small (${size} bytes)" >&2
    exit 1
  fi
  local elf_header
  elf_header="$(od -An -tx1 -N20 "$bin_path" | tr -d ' \n')"
  # Bytes 0..5: 7f 45 4c 46 02 01 (64-bit LE ELF); Bytes 18..19: b7 00 (EM_AARCH64 = 183)
  case "$elf_header" in
    7f454c460201*b700)
      echo "==> Verified ${label} ARM64 ELF (${size} bytes)"
      ;;
    *)
      echo "ERROR: ${label} is not a valid ARM64 ELF binary (header: $elf_header)" >&2
      exit 1
      ;;
  esac
}

echo "==> Injecting custom overlay (${CUSTOM_SUFFIX}) into: $STAGING_DIR"

mkdir -p "$STAGING_DIR/bin"

# ---------------------------------------------------------------------------
# (a) Strip unused embedded Tailscale helper (Cloudflare-only build) & upstream update.json
# ---------------------------------------------------------------------------
if [ -f "$STAGING_DIR/bin/droidbridge-tsnet" ]; then
  TSNET_SIZE="$(wc -c < "$STAGING_DIR/bin/droidbridge-tsnet" | tr -d '[:space:]')"
  rm -f "$STAGING_DIR/bin/droidbridge-tsnet"
  echo "==> Removed unused bin/droidbridge-tsnet (saved ${TSNET_SIZE} bytes on device)"
fi
rm -f "$STAGING_DIR/update.json"

# ---------------------------------------------------------------------------
# (b) Obtain official latest cloudflared-linux-arm64 -> bin/cloudflared (0755)
# ---------------------------------------------------------------------------
CF_DEST="$STAGING_DIR/bin/cloudflared"

if [ -n "${CLOUDFLARED_BIN:-}" ] && [ -f "$CLOUDFLARED_BIN" ]; then
  echo "==> Using pre-supplied cloudflared binary: $CLOUDFLARED_BIN"
  cp -f "$CLOUDFLARED_BIN" "$CF_DEST"
else
  echo "==> Downloading latest cloudflared-linux-arm64 from $CLOUDFLARED_URL"
  curl -fL --retry 3 --retry-delay 2 -o "$CF_DEST" "$CLOUDFLARED_URL"
fi
verify_arm64_elf "$CF_DEST" "cloudflared" 1048576
chmod 0755 "$CF_DEST"

# ---------------------------------------------------------------------------
# (c) Build static Go local DNS53 forwarder -> bin/cf-dns53 (0755)
# ---------------------------------------------------------------------------
DNS53_DEST="$STAGING_DIR/bin/cf-dns53"
DNS53_DEST_ABS="$(cd "$(dirname "$DNS53_DEST")" && pwd)/$(basename "$DNS53_DEST")"

if [ -n "${CF_DNS53_BIN:-}" ] && [ -f "$CF_DNS53_BIN" ]; then
  echo "==> Using pre-supplied cf-dns53 binary: $CF_DNS53_BIN"
  cp -f "$CF_DNS53_BIN" "$DNS53_DEST"
else
  echo "==> Building static linux/arm64 cf-dns53 from custom-overlay/dns53"
  (
    cd "$SCRIPT_DIR/dns53"
    CGO_ENABLED=0 GOOS=linux GOARCH=arm64 \
      go build -trimpath -buildvcs=false -ldflags="-s -w -buildid=" -o "$DNS53_DEST_ABS" .
  )
fi
verify_arm64_elf "$DNS53_DEST" "cf-dns53" 524288
chmod 0755 "$DNS53_DEST"

# ---------------------------------------------------------------------------
# (d) Bundle system/etc/resolv.conf, 98-droidbridge-dns53-bypass.sh & cf-tunnel-daemon.sh
# ---------------------------------------------------------------------------
mkdir -p "$STAGING_DIR/system/etc" "$STAGING_DIR/service.d" "$STAGING_DIR/scripts"

tr -d '\r' < "$SCRIPT_DIR/system/etc/resolv.conf" > "$STAGING_DIR/system/etc/resolv.conf"
chmod 0644 "$STAGING_DIR/system/etc/resolv.conf"

tr -d '\r' < "$SCRIPT_DIR/service.d/98-droidbridge-dns53-bypass.sh" > "$STAGING_DIR/service.d/98-droidbridge-dns53-bypass.sh"
chmod 0755 "$STAGING_DIR/service.d/98-droidbridge-dns53-bypass.sh"

tr -d '\r' < "$SCRIPT_DIR/scripts/cf-tunnel-daemon.sh" > "$STAGING_DIR/scripts/cf-tunnel-daemon.sh"
chmod 0755 "$STAGING_DIR/scripts/cf-tunnel-daemon.sh"

# ---------------------------------------------------------------------------
# (e) Clean up tsnet set_perm & inject install-time permissions into customize.sh
# ---------------------------------------------------------------------------
CUSTOMIZE_SH="$STAGING_DIR/customize.sh"
MARKER="# --- custom-overlay: cf-tunnel & dns53-bypass ---"

TMP_CUSTOMIZE="$(mktemp)"
awk '!/droidbridge-tsnet/ { print }' "$CUSTOMIZE_SH" > "$TMP_CUSTOMIZE"
mv -f "$TMP_CUSTOMIZE" "$CUSTOMIZE_SH"

if ! grep -qF "$MARKER" "$CUSTOMIZE_SH"; then
  cat >> "$CUSTOMIZE_SH" <<'EOF'

# --- custom-overlay: cf-tunnel & dns53-bypass ---
set_perm "$MODPATH/bin/cloudflared" 0 0 0755
set_perm "$MODPATH/bin/cf-dns53" 0 0 0755
set_perm "$MODPATH/scripts/cf-tunnel-daemon.sh" 0 0 0755
set_perm "$MODPATH/service.d/98-droidbridge-dns53-bypass.sh" 0 0 0755
set_perm "$MODPATH/system/etc/resolv.conf" 0 0 0644

ui_print "- Installing custom Cloudflare Tunnel, cf-dns53 & DNS53 bypass overlay"
mkdir -p /data/adb/service.d
cp -f "$MODPATH/service.d/98-droidbridge-dns53-bypass.sh" /data/adb/service.d/98-droidbridge-dns53-bypass.sh
set_perm /data/adb/service.d/98-droidbridge-dns53-bypass.sh 0 0 0755
# --- end custom-overlay ---
EOF
  echo "==> Injected overlay block into customize.sh"
fi

# ---------------------------------------------------------------------------
# (f) Inject boot-time sync & cf-tunnel-daemon launch into service.sh BEFORE exec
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
# (g) Inject cleanup into uninstall.sh so uninstall removes overlay & processes cleanly
# ---------------------------------------------------------------------------
UNINSTALL_SH="$STAGING_DIR/uninstall.sh"
if [ -f "$UNINSTALL_SH" ] && ! grep -qF "$MARKER" "$UNINSTALL_SH"; then
  cat >> "$UNINSTALL_SH" <<'EOF'

# --- custom-overlay: cf-tunnel & dns53-bypass ---
for pidfile in \
    /data/adb/droidbridge/droidbridge/logs/cf-tunnel-daemon.pid \
    /data/adb/droidbridge/droidbridge/logs/cf-dns53.pid \
    /data/adb/droidbridge/droidbridge/logs/dns53-bypass.pid; do
    if [ -f "$pidfile" ]; then
        OVERLAY_PID=$(cat "$pidfile" 2>/dev/null)
        [ -n "$OVERLAY_PID" ] && kill "$OVERLAY_PID" 2>/dev/null || true
        rm -f "$pidfile"
    fi
done
for pid in $(pidof cloudflared cf-dns53 2>/dev/null); do
    exe=$(readlink "/proc/$pid/exe" 2>/dev/null)
    case "$exe" in
        "$MODDIR/bin/cloudflared"|"$MODDIR/bin/cf-dns53") kill "$pid" 2>/dev/null || true ;;
    esac
done
rm -f /data/adb/service.d/98-droidbridge-dns53-bypass.sh
# --- end custom-overlay ---
EOF
  echo "==> Injected cleanup block into uninstall.sh"
fi

# ---------------------------------------------------------------------------
# (h) Mark module.prop as custom-r3 & strip upstream updateJson (keep versionCode!)
# ---------------------------------------------------------------------------
MODULE_PROP="$STAGING_DIR/module.prop"
TMP_PROP="$(mktemp)"
awk -v suffix="$CUSTOM_SUFFIX" '
  /^version=/ {
    sub(/-custom[^[:space:]]*$/, "", $0)
    print $0 "-" suffix
    next
  }
  /^description=/ {
    if ($0 !~ /CF Tunnel/) { print $0 " (+ CF Tunnel slim, cf-dns53 & DNS53 bypass)"; next }
  }
  /^updateJson=/ {
    next
  }
  { print }
' "$MODULE_PROP" > "$TMP_PROP"
mv -f "$TMP_PROP" "$MODULE_PROP"

# Guarantee pure LF endings for every shell script, module.prop, and resolv.conf.
find "$STAGING_DIR" -type f \( -name '*.sh' -o -name 'module.prop' -o -name 'resolv.conf' \) | while IFS= read -r f; do
  tr -d '\r' < "$f" > "${f}.lf"
  mv -f "${f}.lf" "$f"
done

echo "==> Custom overlay (${CUSTOM_SUFFIX}) injection completed successfully."
