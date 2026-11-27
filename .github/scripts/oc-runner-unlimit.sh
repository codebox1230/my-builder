#!/usr/bin/env bash
# oc-runner-unlimit - verify direct egress or rotate Cloudflare WARP exits until
# opencode/deepseek-v4.1-flash-free replies cleanly via HTTP proxy 127.0.0.1:40001.
#
#   oc-runner-unlimit              test current egress; rotate WARP if limited
#   oc-runner-unlimit --rotate 6   skip current check and rotate WARP immediately
set -uo pipefail

RUN_DIR=/tmp/oc-egress
MODE_FILE="$RUN_DIR/mode"
LOG="$RUN_DIR/unlimit.log"
PW_FILE="$RUN_DIR/serve.pw"
PROBE_PW_FILE="$RUN_DIR/probe.pw"
PROBE_PORT=4098
PROBE_DATA=/tmp/ocprobe
WARP_PORT=40000
RELAY_PORT=40001
PROBE_PID=""

FORCE_ROTATE=0
if [ "${1:-}" = "--rotate" ] || [ "${1:-}" = "--force-warp" ]; then
  FORCE_ROTATE=1
  shift
fi
MAX="${1:-6}"

mkdir -p "$RUN_DIR" "$PROBE_DATA"
touch "$LOG"
log() { printf '%s %s\n' "$(date -u +%H:%M:%SZ)" "$*" | tee -a "$LOG" >&2; }

cleanup() {
  if [ -n "$PROBE_PID" ]; then
    kill "$PROBE_PID" 2>/dev/null || true
    wait "$PROBE_PID" 2>/dev/null || true
  fi
}
trap cleanup EXIT

relay_running() { ss -ltn 2>/dev/null | grep -q "127.0.0.1:$RELAY_PORT"; }

ensure_relay() {
  relay_running && return 0
  [ -f "$MODE_FILE" ] || printf 'DIRECT\n' > "$MODE_FILE"
  setsid nohup python3 /usr/local/bin/oc-runner-relay </dev/null >>"$LOG" 2>&1 &
  for _ in $(seq 1 10); do relay_running && return 0; sleep 1; done
  log "relay failed to bind $RELAY_PORT"
  return 1
}

ensure_warp_svc() {
  command -v warp-cli >/dev/null 2>&1 || return 1
  if pgrep -x warp-svc >/dev/null 2>&1; then
    return 0
  fi
  sudo systemctl start warp-svc >/dev/null 2>&1 || sudo nohup /bin/warp-svc >/tmp/warp-svc.log 2>&1 &
  for _ in $(seq 1 15); do
    pgrep -x warp-svc >/dev/null 2>&1 && sleep 1 && return 0
    sleep 1
  done
  return 1
}

warp_connected() {
  warp-cli --accept-tos status 2>/dev/null | grep -q 'Status update: Connected'
}

warp_up() {
  ensure_warp_svc || return 1
  if ! warp-cli --accept-tos registration show >/dev/null 2>&1; then
    warp-cli --accept-tos registration new >/dev/null 2>&1 || true
  fi
  warp-cli --accept-tos mode proxy >/dev/null 2>&1
  warp-cli --accept-tos proxy port "$WARP_PORT" >/dev/null 2>&1
  warp_connected && return 0
  warp-cli --accept-tos connect >/dev/null 2>&1 || true
  for _ in $(seq 1 25); do
    warp_connected && { sleep 2; return 0; }
    sleep 1
  done
  return 1
}

warp_reconnect() {
  warp-cli --accept-tos disconnect >/dev/null 2>&1 || true
  sleep 1
  warp_up
}

warp_new_identity() {
  warp-cli --accept-tos disconnect >/dev/null 2>&1 || true
  warp-cli --accept-tos registration delete >/dev/null 2>&1 || true
  warp-cli --accept-tos registration new >/dev/null 2>&1 || return 1
  warp_up
}

warp_trace() {
  curl -s -m 12 -x "http://127.0.0.1:$WARP_PORT" https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null \
    | awk -F= '/^ip=/{ip=$2} /^loc=/{loc=$2} /^warp=/{w=$2} END{if(ip) printf "%s %s warp=%s", ip, loc, w}'
}

stop_probe_srv() {
  pkill -f "opencode serve --hostname 127.0.0.1 --port $PROBE_PORT" 2>/dev/null || true
  PROBE_PID=""
}

probe_via_proxy() {
  local proxy_url="$1"
  stop_probe_srv
  rm -rf "$PROBE_DATA"
  mkdir -p "$PROBE_DATA"
  local pw
  pw=$(tr -dc 'A-Za-z0-9' </dev/urandom | head -c 24)
  printf '%s\n' "$pw" > "$PROBE_PW_FILE"
  chmod 600 "$PROBE_PW_FILE"

  XDG_DATA_HOME="$PROBE_DATA" \
  OPENCODE_SERVER_PASSWORD="$pw" \
  HTTP_PROXY="$proxy_url" HTTPS_PROXY="$proxy_url" ALL_PROXY="$proxy_url" \
  http_proxy="$proxy_url" https_proxy="$proxy_url" all_proxy="$proxy_url" \
  NO_PROXY="localhost,127.0.0.1,::1" no_proxy="localhost,127.0.0.1,::1" \
    setsid nohup "$HOME/.opencode/bin/opencode" serve --hostname 127.0.0.1 --port "$PROBE_PORT" \
      </dev/null >>"$LOG" 2>&1 &
  PROBE_PID=$!

  local ok=0
  for _ in $(seq 1 35); do
    local code
    code=$(curl -s -m 2 -o /dev/null -w '%{http_code}' -u "opencode:$pw" \
      "http://127.0.0.1:$PROBE_PORT/api/info" 2>/dev/null || true)
    if [ "$code" = "200" ]; then
      ok=1
      break
    fi
    sleep 1
  done
  if [ "$ok" -ne 1 ]; then
    log "probe server on :$PROBE_PORT did not become ready"
    stop_probe_srv
    return 11
  fi

  local out rc
  out=$(OCBASE="http://127.0.0.1:$PROBE_PORT" OCPW="$pw" OCDIR="/tmp" OCWAIT="${PROBE_WAIT:-75}" \
    python3 /usr/local/bin/oc-runner-probe)
  rc=$?
  stop_probe_srv
  log "probe($proxy_url) rc=$rc -> $out"
  return $rc
}

ensure_relay || exit 1

if [ "$FORCE_ROTATE" -eq 0 ] && [ -s "$PW_FILE" ] && ss -ltn 2>/dev/null | grep -q "127.0.0.1:4097"; then
  out=$(OCBASE="http://127.0.0.1:4097" OCPW_FILE="$PW_FILE" OCDIR="/tmp/re-job" OCWAIT="${PROBE_WAIT:-75}" \
    python3 /usr/local/bin/oc-runner-probe)
  rc=$?
  log "current egress probe(:4097) rc=$rc -> $out"
  [ "$rc" -eq 0 ] && exit 0
fi

attempt=0
while [ "$attempt" -lt "$MAX" ]; do
  attempt=$((attempt + 1))
  if [ "$attempt" -eq 1 ]; then
    warp_up || { log "warp#$attempt could not connect"; continue; }
  elif [ "$attempt" -eq 2 ] || [ $((attempt % 2)) -eq 0 ]; then
    warp_reconnect || { log "warp#$attempt reconnect failed"; continue; }
  else
    warp_new_identity || { log "warp#$attempt new identity failed"; continue; }
  fi

  info=$(warp_trace || true)
  log "warp#$attempt connected ($info)"
  if [ -z "$info" ]; then
    continue
  fi
  if probe_via_proxy "http://127.0.0.1:$WARP_PORT"; then
    printf 'WARP:127.0.0.1:%s\n' "$WARP_PORT" > "$MODE_FILE.tmp"
    mv "$MODE_FILE.tmp" "$MODE_FILE"
    log "SUCCESS switched relay to WARP:127.0.0.1:$WARP_PORT ($info)"
    echo "OK - switched to WARP ($info)"
    exit 0
  fi
done

log "FAILED after $attempt WARP attempts"
exit 1
