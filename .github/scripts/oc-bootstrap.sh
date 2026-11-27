#!/usr/bin/env bash
# oc-bootstrap.sh - install plain OpenCode v2 and Android reverse-engineering CLI tools
# (JADX CLI, Apktool, ADB, binutils, ripgrep, zip recovery) on a fresh Ubuntu runner,
# set PATH and Java heap options, and verify OpenCode with a 1M-context non-DeepSeek model.
# Safe to re-run.
set -uo pipefail
LOG=/tmp/oc-bootstrap.log
: > "$LOG"
exec > >(tee -a "$LOG") 2>&1
export DEBIAN_FRONTEND=noninteractive
OC_MODEL="${OC_MODEL:-opencode/beam-free}"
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

step "Android RE CLI tools (jadx, apktool, adb, ripgrep, zip, binutils)"
if [ -x /usr/local/lib/android/sdk/platform-tools/adb ]; then
  sudo ln -sf /usr/local/lib/android/sdk/platform-tools/adb /usr/local/bin/adb
fi

MISSING_PKGS=()
command -v zip >/dev/null 2>&1 || MISSING_PKGS+=(zip)
command -v unzip >/dev/null 2>&1 || MISSING_PKGS+=(unzip)
command -v rg >/dev/null 2>&1 || MISSING_PKGS+=(ripgrep)
command -v readelf >/dev/null 2>&1 || MISSING_PKGS+=(binutils)
command -v file >/dev/null 2>&1 || MISSING_PKGS+=(file)
command -v sqlite3 >/dev/null 2>&1 || MISSING_PKGS+=(sqlite3)
if [ "${#MISSING_PKGS[@]}" -gt 0 ]; then
  sudo apt-get update -qq
  sudo apt-get install -y -qq "${MISSING_PKGS[@]}" </dev/null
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

step "PATH, Java heap, and global entrypoint"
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

step "tool versions"
jadx --version 2>&1 | head -n 3 || true
apktool --version 2>&1 | head -n 1 || true
rg --version 2>&1 | head -n 1 || true
adb version 2>&1 | head -n 2 || true

step "verify plain OpenCode ($OC_MODEL)"
if [ "${SKIP_OC_SELF_VERIFY:-0}" = "1" ]; then
  echo "SKIP_OC_SELF_VERIFY=1: skipping smoke prompt verify"
  echo "RESULT: OK"
  exit 0
fi
cd "$HOME"
out=$(timeout 90 /usr/local/bin/opencode run --auto -m "$OC_MODEL" \
  "Run 'jadx --version' and 'apktool --version' using bash and reply with READY followed by those versions." </dev/null 2>&1)
rc=$?
echo "$out" | tail -n 15
echo "verify rc=$rc"
if [ "$rc" -eq 0 ] && printf '%s\n' "$out" | grep -qi 'READY'; then
  echo "RESULT: OK"
elif printf '%s\n' "$out" | grep -qiE 'usage limit|FreeUsageLimit|abusive traffic'; then
  echo "RESULT: LIMITED rc=$rc"
else
  echo "RESULT: FAIL rc=$rc"
fi
exit 0
