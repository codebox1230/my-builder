#!/usr/bin/env bash
# oc-bootstrap.sh - install OpenCode v2 on a fresh Ubuntu runner, put it on
# PATH for interactive and non-interactive shells, and verify a free model runs.
# Safe to re-run.
set -uo pipefail
LOG=/tmp/oc-bootstrap.log
: > "$LOG"
exec > >(tee -a "$LOG") 2>&1
export DEBIAN_FRONTEND=noninteractive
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

step "PATH and global entrypoint"
sudo rm -f /usr/local/bin/opencode
sudo tee /usr/local/bin/opencode >/dev/null <<EOS
#!/usr/bin/env bash
exec "$OC_BIN" "\$@"
EOS
sudo chmod 755 /usr/local/bin/opencode
sudo tee /etc/profile.d/oc-opencode.sh >/dev/null <<EOS
export PATH="/usr/local/bin:$HOME/.opencode/bin:\$PATH"
EOS
for f in "$HOME/.bashrc" "$HOME/.profile"; do
  grep -q 'oc-opencode' "$f" 2>/dev/null || printf '# oc-opencode\nexport PATH="/usr/local/bin:%s/.opencode/bin:$PATH"\n' "$HOME" >> "$f"
done

step "verify free model"
mkdir -p /tmp/oc-verify
cd /tmp/oc-verify
out=$(timeout 60 /usr/local/bin/opencode run -m opencode/deepseek-v4.1-flash-free "Reply with exactly: ok" </dev/null 2>&1)
rc=$?
echo "$out" | tail -n 15
echo "verify rc=$rc"
if [ "$rc" -eq 0 ] && printf '%s\n' "$out" | grep -qi 'ok'; then
  echo "RESULT: OK"
elif printf '%s\n' "$out" | grep -qiE 'usage limit|FreeUsageLimit|abusive traffic'; then
  echo "RESULT: LIMITED rc=$rc"
else
  echo "RESULT: FAIL rc=$rc"
fi
rm -rf /tmp/oc-verify
exit 0
