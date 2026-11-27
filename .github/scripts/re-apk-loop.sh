#!/usr/bin/env bash
# re-apk-loop.sh - Headless Android APK reverse-engineering orchestrator for GitHub Actions.
# Runs OpenCode v2 + REA against an uploaded APK from the gateway, pushes structured
# Markdown documentation incrementally into a private GitHub repository, and wipes workspace.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HELPER="python3 ${SCRIPT_DIR}/re-apk-helper.py"
WORK="/tmp/re-work"
LOGS="/tmp/re-logs"
rm -rf "$WORK" "$LOGS"
mkdir -p "$WORK/input" "$WORK/unpacked" "$WORK/facts" "$WORK/apktool_out" "$LOGS"

for var in RE_JOB_TOKEN RE_GATEWAY_URL RE_RUNNER_SECRET RE_REPORTS_TOKEN_FALLBACK; do
  val="${!var:-}"
  if [ -n "$val" ]; then
    echo "::add-mask::$val"
  fi
done

if [ -f /etc/profile.d/oc-opencode.sh ]; then
  # shellcheck disable=SC1091
  source /etc/profile.d/oc-opencode.sh
fi

START_TS=$(date +%s)
RUN_ID="${GITHUB_RUN_ID:-local}"
RUNNER_ID="gh-${RUN_ID}"
GATEWAY_URL="${RE_GATEWAY_URL%/}"
AUTH_TOKEN="${RE_JOB_TOKEN:-${RE_RUNNER_SECRET:-}}"
JOB_ID="${RE_JOB_ID:-}"
WAIT_MINUTES="${RE_WAIT_MINUTES:-0}"
MODEL_PRIMARY="${RE_MODEL:-opencode/beam-free}"
MAX_HOURS="${RE_MAX_HOURS:-5}"
[ "$MAX_HOURS" -gt 5 ] 2>/dev/null && MAX_HOURS=5
[ "$MAX_HOURS" -lt 1 ] 2>/dev/null && MAX_HOURS=1
TIME_BUDGET_MIN=$(( MAX_HOURS * 60 - 20 ))
[ "$TIME_BUDGET_MIN" -lt 25 ] && TIME_BUDGET_MIN=25

PHASE_FILE="$WORK/phase.txt"
MODELS_FILE="$WORK/models.txt"
echo "starting" > "$PHASE_FILE"
/usr/local/bin/opencode models </dev/null 2>/dev/null > "$MODELS_FILE" || true

REPO_TOKEN=""
REPO_TOKEN_FETCHED_AT=0
TARGET_OWNER=""
FINAL_REPO=""
REPO_URL=""
PATH_URL=""
REPORT_REL_DIR=""
PKG_NAME=""
JOB_FINAL_STATUS="failed"
HB_PID=""

set_phase() {
  echo "$1" > "$PHASE_FILE"
}

heartbeat_daemon() {
  while true; do
    now=$(date +%s)
    elapsed_min=$(( (now - START_TS) / 60 ))
    ph=$(cat "$PHASE_FILE" 2>/dev/null || echo "running")
    if [ -n "$GATEWAY_URL" ] && [ -n "$AUTH_TOKEN" ]; then
      $HELPER heartbeat \
        --gateway-url "$GATEWAY_URL" \
        --token "$AUTH_TOKEN" \
        --runner-id "$RUNNER_ID" \
        --run-id "$RUN_ID" \
        --job-id "$JOB_ID" \
        --phase "$ph" \
        --model "$MODEL_PRIMARY" \
        --elapsed-minutes "$elapsed_min" \
        --models-file "$MODELS_FILE" \
        --hostname "$(hostname)" >/dev/null 2>&1 || true
    fi
    sleep 60
  done
}

report_status() {
  local st="$1" ph="$2" msg="$3" extra_flag="${4:-}" err="${5:-}"
  set_phase "$ph"
  [ -z "$GATEWAY_URL" ] || [ -z "$AUTH_TOKEN" ] || [ -z "$JOB_ID" ] && return 0
  $HELPER status \
    --gateway-url "$GATEWAY_URL" \
    --token "$AUTH_TOKEN" \
    --job-id "$JOB_ID" \
    --status "$st" \
    --phase "$ph" \
    --message "$msg" \
    --run-id "$RUN_ID" \
    --package-name "$PKG_NAME" \
    --repo-url "$REPO_URL" \
    --path-url "$PATH_URL" \
    --error "$err" \
    --files-file "$WORK/staged_files.txt" \
    ${extra_flag:+$extra_flag} >/dev/null 2>&1 || true
}

configure_git_auth() {
  cat <<'EOF' > "$WORK/git-askpass.sh"
#!/usr/bin/env bash
case "$1" in
  *Username*) echo "x-access-token" ;;
  *) cat /tmp/re-work/.repo_token ;;
esac
EOF
  chmod 700 "$WORK/git-askpass.sh"
  export GIT_ASKPASS="$WORK/git-askpass.sh"
  export GIT_TERMINAL_PROMPT=0
}

maybe_refresh_repo_token() {
  local now age
  now=$(date +%s)
  age=$(( now - REPO_TOKEN_FETCHED_AT ))
  if [ -n "$REPO_TOKEN" ] && [ "$age" -lt 2400 ]; then
    return 0
  fi
  if [ -n "$GATEWAY_URL" ] && [ -n "$AUTH_TOKEN" ] && [ -n "$JOB_ID" ]; then
    local ref_json new_tok
    ref_json=$($HELPER refresh-token --gateway-url "$GATEWAY_URL" --token "$AUTH_TOKEN" --job-id "$JOB_ID" 2>/dev/null || echo "{}")
    new_tok=$(python3 -c 'import sys,json; d=json.loads(sys.argv[1]); print(d.get("repoToken") or "")' "$ref_json" 2>/dev/null || true)
    if [ -n "$new_tok" ]; then
      REPO_TOKEN="$new_tok"
      echo "::add-mask::$REPO_TOKEN"
      REPO_TOKEN_FETCHED_AT=$(date +%s)
    fi
  fi
  if [ -z "$REPO_TOKEN" ] && [ -n "${RE_REPORTS_TOKEN_FALLBACK:-}" ]; then
    REPO_TOKEN="$RE_REPORTS_TOKEN_FALLBACK"
    REPO_TOKEN_FETCHED_AT=$(date +%s)
  fi
  if [ -n "$REPO_TOKEN" ]; then
    printf '%s' "$REPO_TOKEN" > "$WORK/.repo_token"
    chmod 600 "$WORK/.repo_token"
  fi
}

push_reports_checkpoint() {
  local commit_msg="$1"
  [ ! -d "$WORK/out-repo/.git" ] && return 0
  [ -z "$REPORT_REL_DIR" ] && return 0
  maybe_refresh_repo_token
  configure_git_auth
  local cur_branch
  cur_branch=$(git -C "$WORK/out-repo" symbolic-ref --short HEAD 2>/dev/null || echo "main")
  $HELPER stage-reports --repo-dir "$WORK/out-repo" --rel-dir "$REPORT_REL_DIR" > "$WORK/staged_files.txt"
  if ! git -C "$WORK/out-repo" diff --cached --quiet; then
    git -C "$WORK/out-repo" -c user.name="codebox1230" -c user.email="codebox1230@users.noreply.github.com" \
      commit -m "$commit_msg" >/dev/null 2>&1 || true
    if ! git -C "$WORK/out-repo" push origin "HEAD:${cur_branch}" >/dev/null 2>&1; then
      git -C "$WORK/out-repo" pull --rebase --autostash origin "$cur_branch" >/dev/null 2>&1 || true
      git -C "$WORK/out-repo" push origin "HEAD:${cur_branch}" >/dev/null 2>&1 || true
    fi
  fi
}

cleanup() {
  if [ -n "$HB_PID" ]; then
    kill "$HB_PID" 2>/dev/null || true
  fi
  if [ -d "$WORK/out-repo/.git" ]; then
    push_reports_checkpoint "re-apk final checkpoint ($JOB_FINAL_STATUS)" || true
  fi
  if [ -n "$GATEWAY_URL" ] && [ -n "$AUTH_TOKEN" ] && [ -n "$JOB_ID" ]; then
    $HELPER heartbeat \
      --gateway-url "$GATEWAY_URL" \
      --token "$AUTH_TOKEN" \
      --runner-id "$RUNNER_ID" \
      --run-id "$RUN_ID" \
      --job-id "$JOB_ID" \
      --phase "$JOB_FINAL_STATUS" \
      --model "$MODEL_PRIMARY" \
      --offline >/dev/null 2>&1 || true
  fi
  rm -rf "$WORK" "$LOGS"
}
trap cleanup EXIT

if [ -z "$GATEWAY_URL" ] || [ -z "$AUTH_TOKEN" ]; then
  echo "ERROR: RE_GATEWAY_URL and runner token must be configured"
  exit 1
fi

heartbeat_daemon &
HB_PID=$!

# 1. Fetch assigned job or poll queue if launched without explicit job_id
set_phase "fetching_job"
if [ -n "$JOB_ID" ]; then
  JOB_ID=$($HELPER fetch-job --gateway-url "$GATEWAY_URL" --token "$AUTH_TOKEN" --job-id "$JOB_ID" --runner-id "$RUNNER_ID" --out-json "$WORK/job_envelope.json")
else
  deadline=$(( $(date +%s) + WAIT_MINUTES * 60 ))
  while true; do
    JOB_ID=$($HELPER fetch-job --gateway-url "$GATEWAY_URL" --token "$AUTH_TOKEN" --runner-id "$RUNNER_ID" --out-json "$WORK/job_envelope.json" || true)
    if [ -n "$JOB_ID" ] && [ "$JOB_ID" != "NO_JOB" ]; then
      break
    fi
    [ "$(date +%s)" -ge "$deadline" ] && { echo "No queued APK jobs within wait window."; JOB_FINAL_STATUS="idle"; exit 0; }
    sleep 5
  done
fi

echo "Job claimed (id=${JOB_ID})"
python3 - <<'PY' "$WORK/job_envelope.json" "$WORK"
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text())
w = pathlib.Path(sys.argv[2])
j = d["job"]
(w / "prompt.md").write_text(j.get("prompt", ""), encoding="utf-8")
meta = {
    "filename": j.get("filename", "app.apk"),
    "model": j.get("model") or "opencode/beam-free",
    "targetRepoMode": j.get("targetRepoMode") or "create_if_missing",
    "targetOwner": j.get("targetOwner") or "codebox1230",
    "targetRepo": j.get("targetRepo") or "android-re-docs",
    "targetSubfolder": j.get("targetSubfolder") or "",
    "maxHours": int(j.get("maxHours") or 5),
    "apkSha256": j.get("apkSha256") or "",
    "repoToken": d.get("repoToken") or "",
}
(w / "meta.json").write_text(json.dumps(meta), encoding="utf-8")
PY

read_meta() {
  python3 -c 'import json,sys; print(json.load(open("/tmp/re-work/meta.json")).get(sys.argv[1], ""))' "$1"
}

IN_FILENAME=$(read_meta filename)
JOB_MODEL=$(read_meta model)
[ -n "$JOB_MODEL" ] && MODEL_PRIMARY="$JOB_MODEL"
TARGET_MODE=$(read_meta targetRepoMode)
TARGET_OWNER=$(read_meta targetOwner)
TARGET_REPO_BASE=$(read_meta targetRepo)
CUSTOM_SUBFOLDER=$(read_meta targetSubfolder)
JOB_HOURS=$(read_meta maxHours)
[ -n "$JOB_HOURS" ] && TIME_BUDGET_MIN=$(( JOB_HOURS * 60 - 20 ))
[ "$TIME_BUDGET_MIN" -lt 25 ] && TIME_BUDGET_MIN=25
REPO_TOKEN=$(read_meta repoToken)
if [ -n "$REPO_TOKEN" ]; then
  echo "::add-mask::$REPO_TOKEN"
  REPO_TOKEN_FETCHED_AT=$(date +%s)
else
  maybe_refresh_repo_token
fi
if [ -z "$REPO_TOKEN" ]; then
  report_status "failed" "token_error" "No GitHub repository creation/push token available" "" "Missing repo token"
  exit 1
fi
printf '%s' "$REPO_TOKEN" > "$WORK/.repo_token"
chmod 600 "$WORK/.repo_token"

# 2. Download APK + verify SHA-256 -> notifies gateway to delete staged copy
report_status "running" "downloading_apk" "Downloading APK from gateway"
APK_DOWNLOAD="$WORK/input/$IN_FILENAME"
ACTUAL_SHA=$($HELPER download-apk --gateway-url "$GATEWAY_URL" --token "$AUTH_TOKEN" --job-id "$JOB_ID" --out-file "$APK_DOWNLOAD")
report_status "running" "apk_fetched" "APK verified on runner" "--apk-verified"

# 3. Unpack split/single APK & run deterministic pre-extraction into facts/
report_status "running" "pre_extracting" "Unpacking APK and running REA + Apktool static pre-extraction"
UNPACK_JSON=$($HELPER unpack --input "$APK_DOWNLOAD" --out-dir "$WORK/unpacked")
PRIMARY_APK=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["primary"])' "$UNPACK_JSON")

rea inspect-android-package "$PRIMARY_APK" --json > "$WORK/facts/android_package.json" </dev/null 2>"$LOGS/rea_pkg.err" || true
rea inspect-apk-signature "$PRIMARY_APK" --json > "$WORK/facts/signature.json" </dev/null 2>/dev/null || true
rea identify-flutter-build "$PRIMARY_APK" --json > "$WORK/facts/flutter.json" </dev/null 2>/dev/null || true
rea audit-release-exposure "$PRIMARY_APK" --json > "$WORK/facts/exposure.json" </dev/null 2>/dev/null || true
rea inspect-android-jni-bindings "$PRIMARY_APK" --json > "$WORK/facts/jni.json" </dev/null 2>/dev/null || true
apktool d -f "$PRIMARY_APK" -o "$WORK/apktool_out" </dev/null >"$LOGS/apktool.log" 2>&1 || true

# Native ELF inventory across all unpacked APKs
python3 - <<'PY' "$UNPACK_JSON" "$WORK/unpacked/native" "$WORK/facts/native_libs.txt"
import json, pathlib, subprocess, sys, zipfile
u = json.loads(sys.argv[1])
nat_dir = pathlib.Path(sys.argv[2])
nat_dir.mkdir(parents=True, exist_ok=True)
lines = []
for apk in u.get("apks", []):
    with zipfile.ZipFile(apk, "r") as zf:
        for m in zf.infolist():
            if m.filename.endswith(".so"):
                out = nat_dir / pathlib.Path(apk).stem / m.filename
                out.parent.mkdir(parents=True, exist_ok=True)
                with zf.open(m) as src, open(out, "wb") as dst:
                    dst.write(src.read())
                rc = subprocess.run(["readelf", "-h", "-d", str(out)], capture_output=True, text=True)
                lines.append(f"=== {pathlib.Path(apk).name}:{m.filename} ({out.stat().st_size} bytes) ===")
                lines.extend((rc.stdout or rc.stderr).splitlines()[:35])
pathlib.Path(sys.argv[3]).write_text("\n".join(lines), encoding="utf-8")
PY

IDENT_JSON=$($HELPER identity --pkg-json "$WORK/facts/android_package.json" --apktool-dir "$WORK/apktool_out" --sha256 "$ACTUAL_SHA")
PKG_NAME=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["package"])' "$IDENT_JSON")
VER_SLUG=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["version_slug"])' "$IDENT_JSON")

# 4. Create or open destination private repository
if [ "$TARGET_MODE" = "create_per_app" ]; then
  PREFIX="${TARGET_REPO_BASE:-re}"
  SAFE_PKG_REPO=$(python3 -c 'import re,sys; s=re.sub(r"[^a-zA-Z0-9._-]+","-",sys.argv[1]).strip("-"); print(s[:65])' "$PKG_NAME")
  FINAL_REPO="${PREFIX}-${SAFE_PKG_REPO}"
  FINAL_REPO="${FINAL_REPO:0:95}"
else
  FINAL_REPO="${TARGET_REPO_BASE:-android-re-docs}"
fi

report_status "running" "preparing_repo" "Preparing private destination repository"
REPO_INFO=$($HELPER ensure-repo --token "$REPO_TOKEN" --owner "$TARGET_OWNER" --repo "$FINAL_REPO" --mode "$TARGET_MODE")
REPO_URL=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["url"])' "$REPO_INFO")

configure_git_auth
git clone --depth 1 "https://github.com/${TARGET_OWNER}/${FINAL_REPO}.git" "$WORK/out-repo" >/dev/null 2>&1
if [ ! -f "$WORK/out-repo/.gitignore" ]; then
  cat <<'EOF' > "$WORK/out-repo/.gitignore"
*.apk
*.apks
*.xapk
*.apkm
*.dex
*.so
*.jar
*.zip
apktool_out/
EOF
fi

if [ -n "$CUSTOM_SUBFOLDER" ]; then
  REPORT_REL_DIR="apps/${CUSTOM_SUBFOLDER#/}"
else
  REPORT_REL_DIR="apps/${PKG_NAME}/${VER_SLUG}"
fi
REPORT_ABS_DIR="$WORK/out-repo/$REPORT_REL_DIR"
mkdir -p "$REPORT_ABS_DIR"
BRANCH=$(git -C "$WORK/out-repo" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "main")
PATH_URL="${REPO_URL}/tree/${BRANCH}/${REPORT_REL_DIR}"

# 5. Build OpenCode RE prompt + run iterative goal-completion loop
cat <<EOF > "$WORK/task-prompt.md"
You are an automated Android reverse-engineering agent running OpenCode + REA (rea-agents) on Linux.
Analyze the target APK thoroughly using ONLY observed tool output (REA MCP JADX/Apktool/ELF tools and shell inspection).

Target Artifacts:
- Primary APK: ${PRIMARY_APK}
- All unpacked APKs directory: ${WORK}/unpacked
- Pre-extracted static facts directory (read these first!): ${WORK}/facts
- Decoded Apktool output (AndroidManifest.xml, res/, smali): ${WORK}/apktool_out
- Extracted native .so files (if any): ${WORK}/unpacked/native

Output Requirements:
- Write well-structured, comprehensive Markdown documentation ONLY inside:
  ${REPORT_ABS_DIR}
- NEVER copy binaries (.apk, .dex, .so, .jar) into ${WORK}/out-repo.
- Always create and keep updated:
  1. ${REPORT_ABS_DIR}/README.md (executive summary, app identity, framework, index of generated files)
  2. ${REPORT_ABS_DIR}/PROGRESS.md (checklist of completed sections and open items)
  3. Clean topical .md documents covering every part requested in the User Instructions below.
- Ground every claim in exact observed class names, method signatures, manifest lines, URLs, or REA Evidence fields.
- ONLY once all sections in the User Instructions and README.md + PROGRESS.md are complete with no TODO stubs left, write:
  ${WORK}/re_done.json
  with contents: {"complete": true}

User Instructions:
$(cat "$WORK/prompt.md")
EOF

MODELS_FALLBACK=("$MODEL_PRIMARY" "opencode/beam-free" "opencode/hy4-flash-free" "opencode/nemotron-3.5-super-vl-free")
MARKER_PATH="$WORK/re_done.json"
MAX_PASSES=25
SESSION_FLAG=""

cd "$WORK/out-repo"
for pass in $(seq 1 "$MAX_PASSES"); do
  now=$(date +%s)
  elapsed_min=$(( (now - START_TS) / 60 ))
  if [ "$elapsed_min" -ge "$TIME_BUDGET_MIN" ]; then
    echo "Approaching time budget (${elapsed_min}m >= ${TIME_BUDGET_MIN}m); pushing partial checkpoint."
    JOB_FINAL_STATUS="partial"
    report_status "partial" "time_budget_reached" "Reached time budget at pass ${pass}; partial reports saved to private repo."
    exit 0
  fi

  report_status "running" "analyzing_pass_${pass}" "Running OpenCode + REA pass ${pass}"
  if [ "$pass" -eq 1 ]; then
    PASS_PROMPT="Follow the instructions in ${WORK}/task-prompt.md completely. Inspect ${WORK}/facts first, then use REA MCP tools and ${WORK}/apktool_out to write comprehensive Markdown files under ${REPORT_ABS_DIR}. Write ${MARKER_PATH} when everything is complete."
  else
    GOAL_REASON=$($HELPER check-goal --report-dir "$REPORT_ABS_DIR" --marker "$MARKER_PATH" 2>&1 || true)
    PASS_PROMPT="Continue the reverse-engineering task in ${REPORT_ABS_DIR}. Remaining status check: ${GOAL_REASON}. Read ${REPORT_ABS_DIR}/PROGRESS.md and ${WORK}/task-prompt.md, finish every incomplete section cleanly, update PROGRESS.md, and write ${MARKER_PATH} ({\"complete\": true}) when complete."
  fi

  pass_ok=0
  for try_model in "${MODELS_FALLBACK[@]}"; do
    [ -z "$try_model" ] && continue
    echo "Pass ${pass}: invoking ${try_model} (elapsed ${elapsed_min}m)"
    timeout 1800 /usr/local/bin/opencode run --auto $SESSION_FLAG -m "$try_model" "$PASS_PROMPT" </dev/null >"$LOGS/pass_${pass}.log" 2>&1
    rc=$?
    if [ "$rc" -eq 0 ]; then
      pass_ok=1
      SESSION_FLAG="--continue"
      break
    fi
    if grep -qiE 'usage limit|FreeUsageLimit|overloaded|unavailable|rate limit|429' "$LOGS/pass_${pass}.log" 2>/dev/null; then
      echo "Model ${try_model} throttled/unavailable on pass ${pass}; trying next model after backoff"
      SESSION_FLAG=""
      sleep 10
      continue
    fi
    # Non-rate-limit exit; retry cleanly without --continue if session errored
    SESSION_FLAG=""
    sleep 5
  done

  push_reports_checkpoint "re-apk pass ${pass} checkpoint"
  if $HELPER check-goal --report-dir "$REPORT_ABS_DIR" --marker "$MARKER_PATH" >/dev/null 2>&1; then
    JOB_FINAL_STATUS="completed"
    report_status "completed" "completed" "Reverse engineering complete; reports pushed after pass ${pass}."
    echo "Goal achieved cleanly on pass ${pass}."
    exit 0
  fi

  if [ "$pass_ok" -eq 0 ]; then
    echo "Pass ${pass} failed across candidate models; backing off before retry."
    sleep 20
  fi
done

JOB_FINAL_STATUS="partial"
report_status "partial" "max_passes_reached" "Reached max passes (${MAX_PASSES}); pushed available reports."
exit 0
