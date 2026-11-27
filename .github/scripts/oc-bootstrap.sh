#!/usr/bin/env bash
# oc-bootstrap.sh - install OpenCode v2, REA (rea-agents), and Android RE tools
# on a fresh Ubuntu runner, let OpenCode configure and verify REA using a
# ~1M-context non-DeepSeek free model (opencode/beam-free), and configure PATH.
# Safe to re-run.
set -uo pipefail
LOG=/tmp/oc-bootstrap.log
: > "$LOG"
exec > >(tee -a "$LOG") 2>&1
export DEBIAN_FRONTEND=noninteractive
OC_MODEL="${OC_MODEL:-opencode/beam-free}"
JADX_URL="https://github.com/1013503897/jadx-headless-mcp/releases/download/v0.7.1/jadx-headless-mcp-0.7.1-all.jar"
JADX_SHA256="6e5eacf500b64292bfb73c49797c1958f6ee44646e43e868039ae7feb573ff75"
JADX_JAR="/usr/local/share/rea/jadx-headless-mcp-0.7.1-all.jar"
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

step "Android RE tools (adb, apktool, jadx-headless-mcp)"
if [ -x /usr/local/lib/android/sdk/platform-tools/adb ]; then
  sudo ln -sf /usr/local/lib/android/sdk/platform-tools/adb /usr/local/bin/adb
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

sudo mkdir -p /usr/local/share/rea
if [ ! -f "$JADX_JAR" ] || ! printf '%s  %s\n' "$JADX_SHA256" "$JADX_JAR" | sha256sum -c - >/dev/null 2>&1; then
  sudo curl -fsSL "$JADX_URL" -o "$JADX_JAR.tmp" \
    && printf '%s  %s\n' "$JADX_SHA256" "$JADX_JAR.tmp" | sha256sum -c - \
    && sudo chmod 644 "$JADX_JAR.tmp" \
    && sudo mv "$JADX_JAR.tmp" "$JADX_JAR" \
    || { sudo rm -f "$JADX_JAR.tmp"; echo "WARN: jadx-headless-mcp download failed"; }
fi

step "PATH, environment, and global entrypoints"
JAVA_HOME_DETECTED="${JAVA_HOME:-/usr/lib/jvm/temurin-17-jdk-amd64}"
if [ ! -d "$JAVA_HOME_DETECTED" ] && command -v java >/dev/null 2>&1; then
  JAVA_HOME_DETECTED=$(dirname "$(dirname "$(readlink -f "$(command -v java)")")")
fi
export JAVA_HOME="$JAVA_HOME_DETECTED"
export REA_JADX_MCP_JAR="$JADX_JAR"
export PATH="/usr/local/bin:$HOME/.opencode/bin:/usr/local/lib/android/sdk/platform-tools:$PATH"

sudo rm -f /usr/local/bin/opencode
sudo tee /usr/local/bin/opencode >/dev/null <<EOS
#!/usr/bin/env bash
exec "$OC_BIN" "\$@"
EOS
sudo chmod 755 /usr/local/bin/opencode

ENV_BLOCK=$(cat <<EOS
export PATH="/usr/local/bin:$HOME/.opencode/bin:/usr/local/lib/android/sdk/platform-tools:\$PATH"
export JAVA_HOME="$JAVA_HOME"
export REA_JADX_MCP_JAR="$JADX_JAR"
EOS
)
printf '%s\n' "$ENV_BLOCK" | sudo tee /etc/profile.d/oc-opencode.sh >/dev/null
for f in "$HOME/.bashrc" "$HOME/.profile"; do
  grep -q 'oc-opencode-rea' "$f" 2>/dev/null || printf '\n# oc-opencode-rea\n%s\n' "$ENV_BLOCK" >> "$f"
done

step "REA install (rea-agents)"
if ! command -v rea >/dev/null 2>&1; then
  if [ -w /usr/local/lib/node_modules ] && [ -w /usr/local/bin ]; then
    npm install -g rea-agents </dev/null
  else
    sudo npm install -g rea-agents </dev/null
  fi
fi
which rea || true
rea --version 2>&1 || true

step "OpenCode configures itself with REA ($OC_MODEL)"
cd "$HOME"
oc_setup_out=$(timeout 120 /usr/local/bin/opencode run --auto -m "$OC_MODEL" \
  "Run 'rea setup --yes --client opencode </dev/null' to configure OpenCode with REA, inspect ~/.config/opencode/opencode.json, verify 'rea doctor --client opencode --provider jadx --skill --json </dev/null' and 'rea mcp doctor --json </dev/null', and briefly summarize the result." </dev/null 2>&1 || true)
printf '%s\n' "$oc_setup_out" | tail -n 25
if ! grep -q '"rea"' "$HOME/.config/opencode/opencode.json" 2>/dev/null; then
  echo "fallback: running rea setup directly"
  rea setup --yes --client opencode </dev/null
fi
pkill -f "/.opencode/bin/opencode serve" 2>/dev/null || true
sleep 1

step "verify OpenCode + live REA MCP ($OC_MODEL)"
if [ "${SKIP_OC_SELF_VERIFY:-0}" = "1" ]; then
  echo "SKIP_OC_SELF_VERIFY=1: skipping smoke prompt verify"
  echo "RESULT: OK"
  exit 0
fi
out=$(timeout 90 /usr/local/bin/opencode run --auto -m "$OC_MODEL" \
  "Using your execute tool (NOT bash), call tools.rea.binary_session({detail:'summary'}), tools.rea.inspect_adb_client({}), and tools.rea.inspect_apktool_client({}). Verify all three succeed and reply concisely with REA_MCP_OK followed by the rea server version, adb version, and apktool version." </dev/null 2>&1)
rc=$?
echo "$out" | tail -n 25
echo "verify rc=$rc"
doc_rc=0
rea doctor --client opencode --provider jadx --skill --json >/tmp/rea-doctor.json </dev/null || doc_rc=$?
rea mcp doctor --json >/tmp/rea-mcp-doctor.json </dev/null || doc_rc=$?
echo "rea doctor rc=$doc_rc $(python3 -c 'import json; d=json.load(open("/tmp/rea-doctor.json")); m=json.load(open("/tmp/rea-mcp-doctor.json")); print("doctor_healthy=" + str(d.get("healthy")) + " env_healthy=" + str(d.get("environment_healthy")) + " mcp_healthy=" + str(m.get("healthy")) + " tools=" + str(m.get("inventory",{}).get("tools",{}).get("observed")))' 2>/dev/null || echo 'summary_err')"
if [ "$rc" -eq 0 ] && [ "$doc_rc" -eq 0 ] && printf '%s\n' "$out" | grep -qi 'REA_MCP_OK'; then
  echo "RESULT: OK"
elif printf '%s\n' "$out" | grep -qiE 'usage limit|FreeUsageLimit|abusive traffic'; then
  echo "RESULT: LIMITED rc=$rc doc_rc=$doc_rc"
else
  echo "RESULT: FAIL rc=$rc doc_rc=$doc_rc"
fi
exit 0
