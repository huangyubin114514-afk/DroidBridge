#!/system/bin/sh
# Boot auto-start & keep-alive daemon for Cloudflare Tunnel (custom overlay for DroidBridge).
# Reads enabled / cf_tunnel_token / cf_protocol from /data/adb/droidbridge/droidbridge/gemini-bridge.json
# and keeps /data/adb/modules/droidbridge/bin/cloudflared running with automatic reconnect.

MODDIR="/data/adb/modules/droidbridge"
DATA_DIR="/data/adb/droidbridge/droidbridge"
CFG="$DATA_DIR/gemini-bridge.json"
LOG_DIR="$DATA_DIR/logs"
LOG_FILE="$LOG_DIR/cloudflared.log"
PID_FILE="$LOG_DIR/cf-tunnel-daemon.pid"
BIN="$MODDIR/bin/cloudflared"
DNS_BYPASS="/data/adb/service.d/98-droidbridge-dns53-bypass.sh"
MAX_LOG_BYTES=2097152

mkdir -p "$LOG_DIR"

log_msg() {
  printf '%s [cf-tunnel-daemon] %s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo '0000-00-00 00:00:00')" "$1" >>"$LOG_FILE"
}

rotate_log_if_needed() {
  [ -f "$LOG_FILE" ] || return 0
  size=$(wc -c < "$LOG_FILE" 2>/dev/null | tr -dc '0-9')
  if [ -n "$size" ] && [ "$size" -ge "$MAX_LOG_BYTES" ]; then
    mv -f "$LOG_FILE" "${LOG_FILE}.old" 2>/dev/null || : >"$LOG_FILE"
  fi
}

# Singleton guard: avoid duplicate daemon loops if invoked multiple times.
if [ -f "$PID_FILE" ]; then
  old_pid=$(cat "$PID_FILE" 2>/dev/null | tr -dc '0-9')
  if [ -n "$old_pid" ] && [ "$old_pid" != "$$" ] && kill -0 "$old_pid" 2>/dev/null; then
    if grep -a -q "cf-tunnel-daemon" "/proc/$old_pid/cmdline" 2>/dev/null; then
      exit 0
    fi
  fi
fi
printf '%s\n' "$$" >"$PID_FILE"

CHILD_PID=""
cleanup() {
  if [ -n "$CHILD_PID" ] && kill -0 "$CHILD_PID" 2>/dev/null; then
    kill "$CHILD_PID" 2>/dev/null
    sleep 1
    kill -9 "$CHILD_PID" 2>/dev/null
  fi
  rm -f "$PID_FILE"
  exit 0
}
trap cleanup INT TERM HUP

# Pure POSIX JSON extractors (no jq dependency on Android).
# Flattening on , { } CR LF handles both minified and pretty-printed JSON and picks the first match.
json_get_bool() {
  key="$1"
  tr ',{}\015\012' '\012\012\012\012\012' < "$CFG" 2>/dev/null \
    | grep "\"$key\"[[:space:]]*:" \
    | head -n 1 \
    | sed -n "s/.*\"$key\"[[:space:]]*:[[:space:]]*\"\{0,1\}\([A-Za-z0-9]*\)\"\{0,1\}.*/\1/p"
}

json_get_str() {
  key="$1"
  tr ',{}\015\012' '\012\012\012\012\012' < "$CFG" 2>/dev/null \
    | grep "\"$key\"[[:space:]]*:" \
    | head -n 1 \
    | sed -n "s/.*\"$key\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p"
}

# Wait for Android boot completion.
until [ "$(getprop sys.boot_completed 2>/dev/null)" = "1" ]; do
  sleep 2
done
sleep 5

BACKOFF=5

while true; do
  # Respect Magisk module disable/remove flags.
  if [ -f "$MODDIR/disable" ] || [ -f "$MODDIR/remove" ]; then
    log_msg "Module disabled or scheduled for removal; stopping daemon."
    cleanup
  fi

  rotate_log_if_needed

  if [ ! -x "$BIN" ]; then
    log_msg "cloudflared binary not executable at $BIN; retrying in 30s."
    sleep 30
    continue
  fi

  if [ ! -f "$CFG" ]; then
    sleep 15
    continue
  fi

  ENABLED=$(json_get_bool "enabled")
  case "$ENABLED" in
    true|TRUE|1)
      ;;
    *)
      sleep 15
      continue
      ;;
  esac

  TOKEN=$(json_get_str "cf_tunnel_token")
  if [ -z "$TOKEN" ]; then
    log_msg "enabled=true but cf_tunnel_token is empty in $CFG; retrying in 20s."
    sleep 20
    continue
  fi

  PROTO=$(json_get_str "cf_protocol")
  if [ -z "$PROTO" ]; then
    PROTO="http2"
  fi

  # Ensure DNS53 bypass rule is active above BOX_LOCAL/TPROXY before cloudflared resolves argotunnel.com.
  if [ -f "$DNS_BYPASS" ]; then
    sh "$DNS_BYPASS" --now >/dev/null 2>&1 || true
  fi

  START_TS=$(date +%s 2>/dev/null || echo 0)
  log_msg "Starting cloudflared (protocol=$PROTO, edge-ip-version=4)"

  "$BIN" tunnel --no-autoupdate --edge-ip-version 4 --protocol "$PROTO" run --token "$TOKEN" >>"$LOG_FILE" 2>&1 &
  CHILD_PID=$!
  wait "$CHILD_PID"
  RC=$?
  CHILD_PID=""

  END_TS=$(date +%s 2>/dev/null || echo 0)
  UPTIME=0
  if [ "$END_TS" -ge "$START_TS" ] 2>/dev/null; then
    UPTIME=$((END_TS - START_TS))
  fi

  if [ "$UPTIME" -ge 60 ]; then
    BACKOFF=5
  else
    BACKOFF=$((BACKOFF + 5))
    [ "$BACKOFF" -gt 30 ] && BACKOFF=30
  fi

  log_msg "cloudflared exited with code $RC after ${UPTIME}s; restarting in ${BACKOFF}s."
  sleep "$BACKOFF"
done
