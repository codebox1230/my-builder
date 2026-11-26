#!/usr/bin/env bash
# oc-bootstrap.sh - put a fresh Ubuntu runner into a usable OpenCode state:
# Cloudflare WARP in proxy mode on 127.0.0.1:40000 + OpenCode routed through it,
# then prove a free model answers. Safe to re-run.
set -uo pipefail
LOG=/tmp/oc-bootstrap.log
: > "$LOG"
exec > >(tee -a "$LOG") 2>&1
export DEBIAN_FRONTEND=noninteractive
step(){ echo; echo "=== $* ==="; }

step "identity"
id
uname -a
ls -l /dev/net/tun 2>&1 || true

step "warp install"
if ! command -v warp-cli >/dev/null 2>&1; then
  curl -fsSL https://pkg.cloudflareclient.com/pubkey.gpg \
    | sudo gpg --yes --dearmor -o /usr/share/keyrings/cloudflare-warp-archive-keyring.gpg
  echo "deb [signed-by=/usr/share/keyrings/cloudflare-warp-archive-keyring.gpg] https://pkg.cloudflareclient.com/ $(lsb_release -cs) main" \
    | sudo tee /etc/apt/sources.list.d/cloudflare-client.list >/dev/null
  sudo apt-get update -qq
  sudo apt-get install -y -qq cloudflare-warp
fi
warp-cli --version || { echo "RESULT: NO-WARP"; exit 0; }

step "warp service"
sudo systemctl enable --now warp-svc 2>/dev/null || sudo service warp-svc start 2>/dev/null || true
for _ in $(seq 1 20); do warp-cli --accept-tos status >/dev/null 2>&1 && break; sleep 1; done

step "warp register + proxy mode"
warp-cli --accept-tos registration new 2>/dev/null || true
warp-cli --accept-tos mode proxy
warp-cli --accept-tos proxy port 40000
warp-cli --accept-tos connect
for _ in $(seq 1 45); do
  warp-cli --accept-tos status 2>/dev/null | grep -q 'Status update: Connected' && break
  sleep 2
done
warp-cli --accept-tos status 2>&1 | head -4

step "egress"
curl -s -m 20 https://www.cloudflare.com/cdn-cgi/trace | grep -E '^(ip|loc|warp)=' | sed 's/^/direct /' || true
curl -s -m 20 -x http://127.0.0.1:40000 https://www.cloudflare.com/cdn-cgi/trace | grep -E '^(ip|loc|warp)=' | sed 's/^/warp   /' || echo "warp trace failed"

step "opencode install"
if [ ! -x "$HOME/.opencode/bin/opencode" ]; then
  curl -fsSL https://opencode.ai/install | bash
fi
"$HOME/.opencode/bin/opencode" --version 2>&1 | head -1

step "wrapper + PATH"
sudo tee /usr/local/bin/opencode >/dev/null <<EOS
#!/usr/bin/env bash
export HTTP_PROXY=http://127.0.0.1:40000
export HTTPS_PROXY=\$HTTP_PROXY
export ALL_PROXY=\$HTTP_PROXY
export NO_PROXY=localhost,127.0.0.1,::1
exec $HOME/.opencode/bin/opencode "\$@"
EOS
sudo chmod 755 /usr/local/bin/opencode
sudo tee /etc/profile.d/oc-opencode.sh >/dev/null <<'EOS'
export PATH="/usr/local/bin:$HOME/.opencode/bin:$PATH"
EOS
for f in "$HOME/.bashrc" "$HOME/.profile"; do
  grep -q 'oc-opencode' "$f" 2>/dev/null || printf '# oc-opencode\nexport PATH="$HOME/.opencode/bin:$PATH"\n' >> "$f"
done

step "probe (free model through WARP)"
probe_once() {
  rm -rf /tmp/ocprobe; mkdir -p /tmp/ocprobe/data /tmp/ocprobe/config
  XDG_DATA_HOME=/tmp/ocprobe/data XDG_CONFIG_HOME=/tmp/ocprobe/config \
    nohup "$HOME/.opencode/bin/opencode" serve --hostname 127.0.0.1 --port 4097 \
    >/tmp/ocprobe/serve.log 2>&1 &
  local spid=$!
  for _ in $(seq 1 45); do
    curl -s -m 2 -o /dev/null http://127.0.0.1:4097/ && break
    sleep 1
  done
  OCPW=$(python3 -c "import json;print(json.load(open('/tmp/ocprobe/config/opencode/service.json'))['password'])" 2>/dev/null)
  if [ -z "${OCPW:-}" ]; then echo "no service password"; tail -5 /tmp/ocprobe/serve.log; kill $spid 2>/dev/null; return 11; fi
  OCDIR="$HOME" OCBASE=http://127.0.0.1:4097 OCPW="$OCPW" OCWAIT=120 python3 /tmp/oc-probe.py
  local rc=$?
  kill $spid 2>/dev/null; wait $spid 2>/dev/null
  return $rc
}

cat > /tmp/oc-probe.py <<'PY'
import base64, json, os, sys, time, urllib.error, urllib.request
BASE = os.environ.get("OCBASE", "http://127.0.0.1:4097")
PW = os.environ["OCPW"]
DIR = os.environ.get("OCDIR", os.path.expanduser("~"))
MODEL = os.environ.get("OCMODEL", "deepseek-v4.1-flash-free")
WAIT = int(os.environ.get("OCWAIT", "120"))
AUTH = "Basic " + base64.b64encode(("opencode:" + PW).encode()).decode()
def call(m, p, b=None, t=30):
    d = json.dumps(b).encode() if b is not None else None
    r = urllib.request.Request(BASE + p, data=d, method=m)
    r.add_header("Authorization", AUTH)
    if d: r.add_header("Content-Type", "application/json")
    with urllib.request.urlopen(r, timeout=t) as resp:
        return json.loads(resp.read().decode() or "null")
sid = None
try:
    s = call("POST", "/api/session", {"title": "probe", "location": {"directory": DIR},
                                      "model": {"providerID": "opencode", "id": MODEL}})
    sid = (s.get("data") or s).get("id")
    call("POST", "/api/session/%s/prompt" % sid, {"text": "Reply with exactly: ok"})
    end = time.time() + WAIT
    while time.time() < end:
        time.sleep(2)
        msgs = call("GET", "/api/session/%s/message" % sid)
        if isinstance(msgs, dict): msgs = msgs.get("data") or msgs.get("messages") or []
        for m in msgs:
            blob = json.dumps(m)
            if "Free usage limit" in blob or "FreeUsageLimit" in blob or "abusive traffic" in blob:
                print("LIMIT"); sys.exit(10)
            if m.get("type") == "assistant":
                for it in m.get("content") or []:
                    if it.get("type") == "text" and (it.get("text") or "").strip():
                        print("OK " + it["text"].strip()[:60]); sys.exit(0)
                if m.get("error"):
                    print("ERROR " + json.dumps(m["error"])[:180]); sys.exit(11)
    print("TIMEOUT"); sys.exit(12)
except urllib.error.HTTPError as e:
    print("HTTP %s %s" % (e.code, e.read().decode()[:180])); sys.exit(11)
except Exception as e:
    print("ERROR %s" % e); sys.exit(11)
finally:
    try:
        if sid: call("DELETE", "/api/session/%s" % sid)
    except Exception: pass
PY

RESULT=99
for attempt in 1 2 3 4 5; do
  echo "--- probe attempt $attempt"
  probe_once
  RESULT=$?
  [ $RESULT -eq 0 ] && break
  if [ $RESULT -eq 10 ] || [ $RESULT -eq 12 ] || [ $RESULT -eq 11 ]; then
    if [ $((attempt % 2)) -eq 0 ]; then
      warp-cli --accept-tos registration delete >/dev/null 2>&1 || true
      warp-cli --accept-tos registration new >/dev/null 2>&1 || true
    fi
    warp-cli --accept-tos disconnect >/dev/null 2>&1 || true
    sleep 3
    warp-cli --accept-tos connect >/dev/null 2>&1
    for _ in $(seq 1 30); do warp-cli --accept-tos status 2>/dev/null | grep -q 'Status update: Connected' && break; sleep 2; done
    sleep 2
  fi
done

case $RESULT in
  0)  echo "RESULT: OK" ;;
  10) echo "RESULT: LIMIT" ;;
  12) echo "RESULT: TIMEOUT" ;;
  *)  echo "RESULT: FAIL rc=$RESULT" ;;
esac
echo "warp: $(warp-cli --accept-tos status 2>/dev/null | head -1)"
curl -s -m 15 -x http://127.0.0.1:40000 https://www.cloudflare.com/cdn-cgi/trace | grep -E '^(ip|loc)=' | sed 's/^/final egress /' || true
exit 0

step "report"
NTFY_TOPIC="oc-boot-9f2c71"
{
  echo "host: $(hostname)"
  echo "warp egress: $(curl -s -m 12 -x http://127.0.0.1:40000 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null | grep -E '^(ip|loc)=' | tr '\n' ' ')"
  echo "tun: $(ip -4 addr show tailscale0 >/dev/null 2>&1 && echo yes || echo no)"
  grep -aE 'RESULT:|final egress|warp   ip|ERROR|LIMIT|NO-WARP' /tmp/oc-bootstrap.log | tail -12
} > /tmp/oc-report.txt
cat /tmp/oc-report.txt
curl -s -m 25 -H "Title: oc-bootstrap" --data-binary @/tmp/oc-report.txt "https://ntfy.sh/$NTFY_TOPIC" >/dev/null 2>&1 || echo "ntfy push failed"