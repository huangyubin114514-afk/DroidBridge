#!/system/bin/sh
# Keep local loopback :53 DNS relay (droidbridge-gemini-gw) at top of mangle chains, above BOX_LOCAL/TPROXY.
ensure_top() {
  bin="$1"; chain="$2"; shift 2
  # If rule is already at position 1, skip
  top="$($bin -w 5 -t mangle -S "$chain" 1 2>/dev/null)"
  case "$top" in
    *"$*"*) return 0 ;;
  esac
  # Remove any lower-priority duplicates and re-insert at position 1
  while $bin -w 5 -t mangle -D "$chain" "$@" 2>/dev/null; do :; done
  $bin -w 5 -t mangle -I "$chain" 1 "$@" 2>/dev/null
}

apply_rules() {
  for p in udp tcp; do
    ensure_top iptables OUTPUT -d 127.0.0.1/32 -p "$p" --dport 53 -j ACCEPT
    ensure_top iptables PREROUTING -i lo -d 127.0.0.1/32 -p "$p" --dport 53 -j ACCEPT
    ensure_top ip6tables OUTPUT -d ::1/128 -p "$p" --dport 53 -j ACCEPT
    ensure_top ip6tables PREROUTING -i lo -d ::1/128 -p "$p" --dport 53 -j ACCEPT
  done
}

if [ "$1" = "--now" ]; then
  apply_rules
  exit 0
fi

(
  until [ "$(getprop sys.boot_completed 2>/dev/null)" = "1" ]; do sleep 2; done
  sleep 5
  apply_rules
  sleep 20
  apply_rules
  # Periodically keep bypass rules above BOX_LOCAL in case BoxProxy restarts later
  while true; do
    sleep 60
    apply_rules
  done
) </dev/null >/dev/null 2>&1 &
exit 0
