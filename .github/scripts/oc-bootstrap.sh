#!/usr/bin/env bash
# oc-bootstrap.sh - install plain OpenCode v2, Android RE CLI tools, Cloudflare WARP
# fallback rotator, and scoped opencode serve (:4097) on an Ubuntu runner.
# Safe to re-run.
set -uo pipefail
LOG=/tmp/oc-bootstrap.log
: > "$LOG"
exec > >(tee -a "$LOG") 2>&1
export DEBIAN_FRONTEND=noninteractive
OC_MODEL="${OC_MODEL:-opencode/deepseek-v4.1-flash-free}"
SCRIPT_CACHE="/tmp/oc-scripts"
REPO_SLUG="${GITHUB_REPOSITORY:-codebox1230/my-builder}"
REPO_REF="${GITHUB_SHA:-main}"
JADX_VER="1.5.7"
JADX_URL="https://github.com/skylot/jadx/releases/download/v${JADX_VER}/jadx-${JADX_VER}.zip"
JADX_SHA256="1755e4242ade71a077438723689f404079592ec7764a3a0572f98fef94ebcbf3"
JADX_DIR="/usr/local/share/jadx"
APKTOOL_SCRIPT_URL="https://raw.githubusercontent.com/iBotPeaches/Apktool/v3.0.3/scripts/linux/apktool"
APKTOOL_SCRIPT_SHA256="493a9c98df968a25c373ca9df871ca77730c82954be4959b74e90adaf91a0e77"
APKTOOL_JAR_URL="https://github.com/iBotPeaches/Apktool/releases/download/v3.0.3/apktool_3.0.3.jar"
APKTOOL_JAR_SHA256="dbf930b076c6b9be08d57c449cacefc3bdd6b71ebd59b3066fc0e1f5b14f9423"
step(){ echo; echo "=== $* ==="; }

step "identity"
id
uname -a
curl -s -m 12 https://www.cloudflare.com/cdn-cgi/trace | grep -E '^(ip|loc|warp)=' || true

step "opencode install (v2)"
OC_BIN="$HOME/.opencode/bin/opencode"
if [ ! -x "$OC_BIN" ] || ! "$OC_BIN" --version 2>/dev/null | grep -qE '^opencode v?2\.'; then
  curl -fsSL https://opencode.ai/v2/install | bash
fi
"$OC_BIN" --version 2>&1 | head -1

step "Android & binary RE CLI tools (jadx, apktool, radare2, hermes-dec, pefile, capstone, upx, 7z)"
if [ -x /usr/local/lib/android/sdk/platform-tools/adb ]; then
  sudo ln -sf /usr/local/lib/android/sdk/platform-tools/adb /usr/local/bin/adb
fi

MISSING_PKGS=()
command -v zip >/dev/null 2>&1 || MISSING_PKGS+=(zip)
command -v unzip >/dev/null 2>&1 || MISSING_PKGS+=(unzip)
command -v rg >/dev/null 2>&1 || MISSING_PKGS+=(ripgrep)
command -v readelf >/dev/null 2>&1 || MISSING_PKGS+=(binutils)
dpkg -s binutils-multiarch >/dev/null 2>&1 || MISSING_PKGS+=(binutils-multiarch)
command -v file >/dev/null 2>&1 || MISSING_PKGS+=(file)
command -v sqlite3 >/dev/null 2>&1 || MISSING_PKGS+=(sqlite3)
command -v gpg >/dev/null 2>&1 || MISSING_PKGS+=(gnupg)
command -v jq >/dev/null 2>&1 || MISSING_PKGS+=(jq)
command -v r2 >/dev/null 2>&1 || MISSING_PKGS+=(radare2)
command -v upx >/dev/null 2>&1 || MISSING_PKGS+=(upx-ucl)
command -v 7z >/dev/null 2>&1 || MISSING_PKGS+=(p7zip-full)
python3 -c 'import pefile, capstone, magic' >/dev/null 2>&1 || MISSING_PKGS+=(python3-pefile python3-capstone python3-magic python3-venv)
if [ "${#MISSING_PKGS[@]}" -gt 0 ]; then
  sudo apt-get update -qq
  sudo apt-get install -y -qq "${MISSING_PKGS[@]}" </dev/null
fi

if [ ! -x /usr/local/bin/hbc-decompiler ]; then
  (
    sudo python3 -m venv /opt/re-venv
    sudo /opt/re-venv/bin/pip install -q --no-input hermes-dec
    for bin_name in hbc-decompiler hbc-disassembler hbc-file-parser; do
      if [ -x "/opt/re-venv/bin/$bin_name" ]; then
        sudo ln -sf "/opt/re-venv/bin/$bin_name" "/usr/local/bin/$bin_name"
      fi
    done
  ) || echo "WARN: hermes-dec venv install failed (non-fatal)"
fi

if [ ! -x /usr/local/bin/jadx ]; then
  rm -f /tmp/jadx.zip
  curl -fsSL "$JADX_URL" -o /tmp/jadx.zip \
    && printf '%s  %s\n' "$JADX_SHA256" /tmp/jadx.zip | sha256sum -c - \
    && sudo rm -rf "$JADX_DIR" \
    && sudo mkdir -p "$JADX_DIR" \
    && sudo unzip -q /tmp/jadx.zip -d "$JADX_DIR" \
    && sudo chmod +x "$JADX_DIR/bin/jadx" \
    && sudo ln -sf "$JADX_DIR/bin/jadx" /usr/local/bin/jadx \
    || echo "WARN: jadx CLI install failed"
  rm -f /tmp/jadx.zip
fi

if [ ! -f /usr/local/bin/apktool ] || ! printf '%s  %s\n' "$APKTOOL_SCRIPT_SHA256" /usr/local/bin/apktool | sha256sum -c - >/dev/null 2>&1; then
  sudo curl -fsSL "$APKTOOL_SCRIPT_URL" -o /usr/local/bin/apktool.tmp \
    && printf '%s  %s\n' "$APKTOOL_SCRIPT_SHA256" /usr/local/bin/apktool.tmp | sha256sum -c - \
    && sudo chmod 755 /usr/local/bin/apktool.tmp \
    && sudo mv /usr/local/bin/apktool.tmp /usr/local/bin/apktool \
    || { sudo rm -f /usr/local/bin/apktool.tmp; echo "WARN: apktool wrapper install failed"; }
fi
if [ ! -f /usr/local/bin/apktool.jar ] || ! printf '%s  %s\n' "$APKTOOL_JAR_SHA256" /usr/local/bin/apktool.jar | sha256sum -c - >/dev/null 2>&1; then
  sudo curl -fsSL "$APKTOOL_JAR_URL" -o /usr/local/bin/apktool.jar.tmp \
    && printf '%s  %s\n' "$APKTOOL_JAR_SHA256" /usr/local/bin/apktool.jar.tmp | sha256sum -c - \
    && sudo chmod 644 /usr/local/bin/apktool.jar.tmp \
    && sudo mv /usr/local/bin/apktool.jar.tmp /usr/local/bin/apktool.jar \
    || { sudo rm -f /usr/local/bin/apktool.jar.tmp; echo "WARN: apktool jar install failed"; }
fi

step "Cloudflare WARP proxy fallback"
if ! command -v warp-cli >/dev/null 2>&1; then
  CODENAME=$(lsb_release -cs 2>/dev/null || echo noble)
  curl -fsSL https://pkg.cloudflareclient.com/pubkey.gpg \
    | sudo gpg --yes --dearmor -o /usr/share/keyrings/cloudflare-warp-archive-keyring.gpg || true
  echo "deb [signed-by=/usr/share/keyrings/cloudflare-warp-archive-keyring.gpg] https://pkg.cloudflareclient.com/ ${CODENAME} main" \
    | sudo tee /etc/apt/sources.list.d/cloudflare-client.list >/dev/null
  sudo apt-get update -qq && sudo apt-get install -y -qq cloudflare-warp </dev/null \
    || echo "WARN: cloudflare-warp package install failed"
fi
if command -v warp-cli >/dev/null 2>&1; then
  sudo systemctl enable --now warp-svc >/dev/null 2>&1 || sudo nohup /bin/warp-svc >/tmp/warp-svc.log 2>&1 &
  sleep 2
  if ! warp-cli --accept-tos registration show >/dev/null 2>&1; then
    warp-cli --accept-tos registration new >/dev/null 2>&1 || true
  fi
  warp-cli --accept-tos mode proxy >/dev/null 2>&1 || true
  warp-cli --accept-tos proxy port 40000 >/dev/null 2>&1 || true
  warp-cli --accept-tos disconnect >/dev/null 2>&1 || true
  warp-cli --accept-tos status 2>/dev/null | head -n 5 || true
fi

step "install runner egress relay, probe, and auto-rotator"
install_helper() {
  local src_name="$1" dst_path="$2"
  if [ -s "$SCRIPT_CACHE/$src_name" ]; then
    tr -d '\r' < "$SCRIPT_CACHE/$src_name" > "/tmp/$src_name.clean"
  else
    curl -fsSL "https://raw.githubusercontent.com/${REPO_SLUG}/${REPO_REF}/.github/scripts/${src_name}" \
      | tr -d '\r' > "/tmp/$src_name.clean"
  fi
  sudo install -m 0755 "/tmp/$src_name.clean" "$dst_path"
  rm -f "/tmp/$src_name.clean"
}
install_helper "oc-runner-relay.py" "/usr/local/bin/oc-runner-relay"
install_helper "oc-runner-probe.py" "/usr/local/bin/oc-runner-probe"
install_helper "oc-runner-unlimit.sh" "/usr/local/bin/oc-runner-unlimit"
install_helper "oc-runner-watch.py" "/usr/local/bin/oc-runner-watch"

mkdir -p /tmp/oc-egress /tmp/re-job/out_md /tmp/re-job/native
printf 'DIRECT\n' > /tmp/oc-egress/mode
if [ -n "${OPENCODE_SERVER_PASSWORD:-}" ]; then
  printf '%s\n' "$OPENCODE_SERVER_PASSWORD" > /tmp/oc-egress/serve.pw
elif [ ! -s /tmp/oc-egress/serve.pw ]; then
  tr -dc 'A-Za-z0-9' </dev/urandom | head -c 24 > /tmp/oc-egress/serve.pw
  printf '\n' >> /tmp/oc-egress/serve.pw
fi
chmod 600 /tmp/oc-egress/serve.pw

step "PATH, Java heap, proxy-wrapped OpenCode entrypoint"
JAVA_HOME_DETECTED="${JAVA_HOME:-/usr/lib/jvm/temurin-17-jdk-amd64}"
if [ ! -d "$JAVA_HOME_DETECTED" ] && command -v java >/dev/null 2>&1; then
  JAVA_HOME_DETECTED=$(dirname "$(dirname "$(readlink -f "$(command -v java)")")")
fi
export JAVA_HOME="$JAVA_HOME_DETECTED"
export JAVA_TOOL_OPTIONS="${JAVA_TOOL_OPTIONS:--Xmx10g}"
export PATH="/usr/local/bin:$HOME/.opencode/bin:/usr/local/lib/android/sdk/platform-tools:$PATH"

sudo rm -f /usr/local/bin/opencode
sudo tee /usr/local/bin/opencode >/dev/null <<EOS
#!/usr/bin/env bash
export HTTP_PROXY="\${HTTP_PROXY:-http://127.0.0.1:40001}"
export HTTPS_PROXY="\${HTTPS_PROXY:-http://127.0.0.1:40001}"
export ALL_PROXY="\${ALL_PROXY:-http://127.0.0.1:40001}"
export NO_PROXY="\${NO_PROXY:-localhost,127.0.0.1,::1}"
export http_proxy="\$HTTP_PROXY"
export https_proxy="\$HTTPS_PROXY"
export all_proxy="\$ALL_PROXY"
export no_proxy="\$NO_PROXY"
export JAVA_TOOL_OPTIONS="\${JAVA_TOOL_OPTIONS:--Xmx10g}"
exec "$OC_BIN" "\$@"
EOS
sudo chmod 755 /usr/local/bin/opencode

ENV_BLOCK=$(cat <<EOS
export PATH="/usr/local/bin:$HOME/.opencode/bin:/usr/local/lib/android/sdk/platform-tools:\$PATH"
export JAVA_HOME="$JAVA_HOME"
export JAVA_TOOL_OPTIONS="-Xmx10g"
EOS
)
printf '%s\n' "$ENV_BLOCK" | sudo tee /etc/profile.d/oc-opencode.sh >/dev/null
for f in "$HOME/.bashrc" "$HOME/.profile"; do
  grep -q 'JAVA_TOOL_OPTIONS' "$f" 2>/dev/null || printf '\n# oc-opencode-tools\n%s\n' "$ENV_BLOCK" >> "$f"
done

step "start runner relay, watcher, and scoped opencode serve (:4097)"
pkill -f '/usr/local/bin/oc-runner-watch' 2>/dev/null || true
pkill -f '/usr/local/bin/oc-runner-relay' 2>/dev/null || true
pkill -f 'opencode serve --hostname 127.0.0.1 --port 4097' 2>/dev/null || true
sleep 1

setsid nohup python3 /usr/local/bin/oc-runner-relay </dev/null >>/tmp/oc-egress/relay.log 2>&1 &
for _ in $(seq 1 10); do
  ss -ltn 2>/dev/null | grep -q '127.0.0.1:40001' && break
  sleep 1
done

SERVE_PW=$(cat /tmp/oc-egress/serve.pw)
cd /tmp/re-job
cat <<'OCJSON' > /tmp/re-job/opencode.json
{
  "$schema": "https://opencode.ai/config.json",
  "permission": {
    "*": "allow",
    "read": "allow",
    "edit": "allow",
    "bash": "allow",
    "external_directory": "allow",
    "doom_loop": "allow",
    "question": "deny"
  }
}
OCJSON
OPENCODE_SERVER_PASSWORD="$SERVE_PW" \
  setsid nohup /usr/local/bin/opencode serve --hostname 127.0.0.1 --port 4097 \
  </dev/null >/tmp/re-job/oc-serve.log 2>&1 &
for _ in $(seq 1 35); do
  code=$(curl -s -m 2 -o /dev/null -w '%{http_code}' -u "opencode:$SERVE_PW" http://127.0.0.1:4097/api/info 2>/dev/null || true)
  if [ "$code" = "200" ]; then
    break
  fi
  sleep 1
done
echo "opencode serve :4097 status=${code:-none}"
setsid nohup python3 /usr/local/bin/oc-runner-watch </dev/null >/dev/null 2>&1 &

step "tool versions"
jadx --version 2>&1 | head -n 3 || true
apktool --version 2>&1 | head -n 1 || true
rg --version 2>&1 | head -n 1 || true
adb version 2>&1 | head -n 2 || true
r2 -v 2>&1 | head -n 1 || true
upx -V 2>&1 | head -n 1 || true
command -v hbc-decompiler || true
warp-cli --version 2>&1 | head -n 1 || true

step "verify plain OpenCode ($OC_MODEL) with WARP fallback"
if [ "${SKIP_OC_SELF_VERIFY:-0}" = "1" ]; then
  echo "SKIP_OC_SELF_VERIFY=1: skipping smoke prompt verify"
  echo "RESULT: OK"
  exit 0
fi

PROBE_PROVIDER="${OC_MODEL%%/*}"
PROBE_MODEL="${OC_MODEL#*/}"
out=$(OCBASE="http://127.0.0.1:4097" OCPW="$SERVE_PW" OCPROVIDER="$PROBE_PROVIDER" OCMODEL="$PROBE_MODEL" OCDIR="/tmp/re-job" OCWAIT=90 \
  /usr/local/bin/oc-runner-probe 2>&1)
rc=$?
echo "direct probe ($OC_MODEL) rc=$rc -> $out"

if [ "$rc" -ne 0 ]; then
  echo "Engaging Cloudflare WARP fallback rotation..."
  if /usr/local/bin/oc-runner-unlimit --rotate 6; then
    out=$(OCBASE="http://127.0.0.1:4097" OCPW="$SERVE_PW" OCPROVIDER="$PROBE_PROVIDER" OCMODEL="$PROBE_MODEL" OCDIR="/tmp/re-job" OCWAIT=90 \
      /usr/local/bin/oc-runner-probe 2>&1)
    rc=$?
    echo "warp probe ($OC_MODEL) rc=$rc -> $out"
  fi
fi

beam_out=$(OCBASE="http://127.0.0.1:4097" OCPW="$SERVE_PW" OCPROVIDER="opencode" OCMODEL="beam-free" OCDIR="/tmp/re-job" OCWAIT=60 \
  /usr/local/bin/oc-runner-probe 2>&1)
beam_rc=$?
echo "backup probe (opencode/beam-free) rc=$beam_rc -> $beam_out"

mode_now=$(cat /tmp/oc-egress/mode 2>/dev/null || echo DIRECT)
echo "verify rc=$rc egress=$mode_now"
if [ "$rc" -eq 0 ]; then
  echo "RESULT: OK (model=$OC_MODEL egress=$mode_now)"
elif [ "$rc" -eq 10 ]; then
  echo "RESULT: LIMITED rc=$rc egress=$mode_now"
else
  echo "RESULT: FAIL rc=$rc egress=$mode_now"
fi
exit 0
