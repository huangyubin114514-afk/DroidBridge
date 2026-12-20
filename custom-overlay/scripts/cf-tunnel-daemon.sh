#!/system/bin/sh
# Boot auto-start & keep-alive daemon for Cloudflare Tunnel + built-in cf-dns53 forwarder.
# Tuned for mobile reliability, throughput, and low idle power:
# - Dual HA connections (--ha-connections 2 default) for zero-downtime failover & 2x HTTP/2 streams
# - Reduced metrics timer wakeups (--metrics-update-freq 60s, --management-diagnostics=false)
# - Gentle Go GC tuning (GOGC=75 for cloudflared; GOMEMLIMIT=4MiB GOGC=50 for cf-dns53)

MODDIR="/data/adb/modules/droidbridge"
DATA_DIR="/data/adb/droidbridge/droidbridge"
CFG="$DATA_DIR/gemini-bridge.json"
LOG_DIR="$DATA_DIR/logs"
LOG_FILE="$LOG_DIR/cloudflared.log"
PID_FILE="$LOG_DIR/cf-tunnel-daemon.pid"
BIN="$MODDIR/bin/cloudflared"
DNS53_BIN="$MODDIR/bin/cf-dns53"
DNS53_LOG="$LOG_DIR/cf-dns53.log"
DNS53_PID_FILE="$LOG_DIR/cf-dns53.pid"
DNS_BYPASS="/data/adb/service.d/98-droidbridge-dns53-bypass.sh"
MAX_LOG_BYTES=2097152

mkdir -p "$LOG_DIR"

log_msg() {
  printf '%s [cf-tunnel-daemon] %s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo '0000-00-00 00:00:00')" "$1" >>"$LOG_FILE"
}

rotate_file_if_needed() {
  target="$1"
  [ -f "$target" ] || return 0
  size=$(wc -c < "$target" 2>/dev/null | tr -dc '0-9')
  if [ -n "$size" ] && [ "$size" -ge "$MAX_LOG_BYTES" ]; then
    mv -f "$target" "${target}.old" 2>/dev/null || : >"$target"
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
DNS53_WATCHER_PID=""

stop_dns53() {
  if [ -n "$DNS53_WATCHER_PID" ] && kill -0 "$DNS53_WATCHER_PID" 2>/dev/null; then
    kill "$DNS53_WATCHER_PID" 2>/dev/null
  fi
  DNS53_WATCHER_PID=""
  if [ -f "$DNS53_PID_FILE" ]; then
    dns_pid=$(cat "$DNS53_PID_FILE" 2>/dev/null | tr -dc '0-9')
    if [ -n "$dns_pid" ] && kill -0 "$dns_pid" 2>/dev/null; then
      kill "$dns_pid" 2>/dev/null
      sleep 1
      kill -9 "$dns_pid" 2>/dev/null
    fi
    rm -f "$DNS53_PID_FILE"
  fi
}

cleanup() {
  if [ -n "$CHILD_PID" ] && kill -0 "$CHILD_PID" 2>/dev/null; then
    kill "$CHILD_PID" 2>/dev/null
    sleep 1
    kill -9 "$CHILD_PID" 2>/dev/null
  fi
  stop_dns53
  rm -f "$PID_FILE"
  exit 0
}
trap cleanup INT TERM HUP

# Ensure /data/adb/modules/droidbridge/bin/cf-dns53 is kept alive in background.
ensure_dns53_watcher() {
  if [ ! -x "$DNS53_BIN" ]; then
    log_msg "cf-dns53 binary not executable at $DNS53_BIN; continuing without local DNS53 forwarder."
    return 0
  fi

  if [ -n "$DNS53_WATCHER_PID" ] && kill -0 "$DNS53_WATCHER_PID" 2>/dev/null; then
    return 0
  fi

  (
    DNS_CHILD=""
    dns_cleanup() {
      if [ -n "$DNS_CHILD" ] && kill -0 "$DNS_CHILD" 2>/dev/null; then
        kill "$DNS_CHILD" 2>/dev/null
      fi
      rm -f "$DNS53_PID_FILE"
      exit 0
    }
    trap dns_cleanup INT TERM HUP

    DNS_BACKOFF=3
    while true; do
      if [ -f "$MODDIR/disable" ] || [ -f "$MODDIR/remove" ]; then
        dns_cleanup
      fi

      rotate_file_if_needed "$DNS53_LOG"

      # Skip spawning if another cf-dns53 instance is already alive.
      if [ -f "$DNS53_PID_FILE" ]; then
        existing_pid=$(cat "$DNS53_PID_FILE" 2>/dev/null | tr -dc '0-9')
        if [ -n "$existing_pid" ] && kill -0 "$existing_pid" 2>/dev/null; then
          exe=$(readlink "/proc/$existing_pid/exe" 2>/dev/null)
          case "$exe" in
            "$DNS53_BIN")
              sleep 15
              continue
              ;;
          esac
        fi
      fi

      START_DNS_TS=$(date +%s 2>/dev/null || echo 0)
      GOMEMLIMIT=4MiB GOGC=50 "$DNS53_BIN" >>"$DNS53_LOG" 2>&1 &
      DNS_CHILD=$!
      printf '%s\n' "$DNS_CHILD" >"$DNS53_PID_FILE"
      wait "$DNS_CHILD"
      DNS_RC=$?
      DNS_CHILD=""
      rm -f "$DNS53_PID_FILE"

      END_DNS_TS=$(date +%s 2>/dev/null || echo 0)
      DNS_UPTIME=0
      if [ "$END_DNS_TS" -ge "$START_DNS_TS" ] 2>/dev/null; then
        DNS_UPTIME=$((END_DNS_TS - START_DNS_TS))
      fi
      if [ "$DNS_UPTIME" -ge 30 ]; then
        DNS_BACKOFF=3
      else
        DNS_BACKOFF=$((DNS_BACKOFF + 3))
        [ "$DNS_BACKOFF" -gt 15 ] && DNS_BACKOFF=15
      fi

      printf '%s [cf-dns53] exited with code %s after %ss; restarting in %ss.\n' \
        "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo '0000-00-00 00:00:00')" \
        "$DNS_RC" "$DNS_UPTIME" "$DNS_BACKOFF" >>"$DNS53_LOG"
      sleep "$DNS_BACKOFF"
    done
  ) </dev/null >/dev/null 2>&1 &
  DNS53_WATCHER_PID=$!
  log_msg "Started cf-dns53 keep-alive watcher (pid=$DNS53_WATCHER_PID)"
  # Give cf-dns53 a moment to bind 127.0.0.1:53 and [::1]:53 before cloudflared starts.
  sleep 1
}

# Pure POSIX JSON extractors (no jq dependency on Android).
# Flattening on , { } CR LF handles both minified and pretty-printed JSON and picks the first match.
json_get_scalar() {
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

  rotate_file_if_needed "$LOG_FILE"

  if [ ! -x "$BIN" ]; then
    log_msg "cloudflared binary not executable at $BIN; retrying in 30s."
    sleep 30
    continue
  fi

  if [ ! -f "$CFG" ]; then
    sleep 15
    continue
  fi

  ENABLED=$(json_get_scalar "enabled")
  case "$ENABLED" in
    true|TRUE|1)
      ;;
    *)
      stop_dns53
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

  HA_CONNS=$(json_get_scalar "cf_ha_connections")
  case "$HA_CONNS" in
    1|2|3|4) ;;
    *) HA_CONNS=2 ;;
  esac

  # 1. Ensure DNS53 bypass rule is active above BOX_LOCAL/TPROXY.
  if [ -f "$DNS_BYPASS" ]; then
    sh "$DNS_BYPASS" --now >/dev/null 2>&1 || true
  fi

  # 2. Ensure built-in static Go local DNS53 forwarder (127.0.0.1:53 & [::1]:53) is running.
  ensure_dns53_watcher

  START_TS=$(date +%s 2>/dev/null || echo 0)
  log_msg "Starting cloudflared (protocol=$PROTO, ha-connections=$HA_CONNS, edge-ip-version=4)"

  GOGC=75 TUNNEL_TOKEN="$TOKEN" "$BIN" tunnel \
    --no-autoupdate \
    --edge-ip-version 4 \
    --protocol "$PROTO" \
    --ha-connections "$HA_CONNS" \
    --metrics-update-freq 60s \
    --grace-period 10s \
    --management-diagnostics=false \
    run >>"$LOG_FILE" 2>&1 &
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
