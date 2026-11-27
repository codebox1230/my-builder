#!/usr/bin/env python3
"""Helper utilities for unattended Android APK reverse engineering on Cloud Builder.

Handles authenticated communication with the gateway (job fetch, APK download,
heartbeat, status updates, 1h repo token refresh), split-APK unpacking, private
repo creation/checkout, deterministic pre-extraction metadata parsing, safe
Markdown-only staging, and goal-completion verification.
"""
import argparse
import hashlib
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import urllib.error
import urllib.request
import zipfile
from datetime import datetime, timezone


BINARY_EXTS = {
    ".apk", ".apks", ".xapk", ".apkm", ".aab", ".dex", ".odex", ".vdex",
    ".art", ".so", ".a", ".o", ".jar", ".class", ".zip", ".7z", ".tar", ".gz",
    ".bin", ".exe", ".dll", ".dylib",
}


def api_request(base_url, path, token, method="GET", payload=None, out_file=None, timeout=60):
    url = base_url.rstrip("/") + path
    headers = {"User-Agent": "re-apk-runner/1.0"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    data = None
    if payload is not None:
        data = json.dumps(payload).encode("utf-8")
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        if out_file:
            h = hashlib.sha256()
            with open(out_file, "wb") as f:
                while True:
                    chunk = resp.read(1024 * 256)
                    if not chunk:
                        break
                    f.write(chunk)
                    h.update(chunk)
            return resp.status, h.hexdigest(), resp.headers.get("X-Apk-Sha256", "")
        raw = resp.read().decode("utf-8", errors="replace")
        return resp.status, (json.loads(raw) if raw else {}), ""


def github_api(token, method, api_path, payload=None):
    url = "https://api.github.com" + api_path
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    headers = {
        "Authorization": f"Bearer {token}",
        "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": "re-apk-runner/1.0",
    }
    if data is not None:
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            raw = resp.read().decode("utf-8", errors="replace")
            return resp.status, (json.loads(raw) if raw else {})
    except urllib.error.HTTPError as e:
        raw = e.read().decode("utf-8", errors="replace")
        return e.code, {"error": raw[:400]}


def ensure_private_repo(token, owner, repo_name, mode="create_if_missing"):
    """Ensure destination private repo exists using scoped repo creation token."""
    status, data = github_api(token, "GET", f"/repos/{owner}/{repo_name}")
    if status == 200:
        return data.get("html_url") or f"https://github.com/{owner}/{repo_name}", False

    if mode == "existing" or status not in (404, 403):
        raise RuntimeError(f"Repository check failed for target repo (HTTP {status})")

    # Try creating under authenticated user (matches repository_creation: write without delete)
    c_status, c_data = github_api(token, "POST", "/user/repos", {
        "name": repo_name,
        "private": True,
        "auto_init": True,
        "description": "Automated Android reverse-engineering Markdown reports",
    })
    if c_status not in (200, 201):
        # Retry org endpoint cleanly if owner is an org
        o_status, o_data = github_api(token, "POST", f"/orgs/{owner}/repos", {
            "name": repo_name,
            "private": True,
            "auto_init": True,
            "description": "Automated Android reverse-engineering Markdown reports",
        })
        if o_status not in (200, 201):
            raise RuntimeError(f"Could not create private repository (HTTP {c_status}/{o_status})")
        c_data = o_data
    return c_data.get("html_url") or f"https://github.com/{owner}/{repo_name}", True


def sanitize_slug(value, fallback="app"):
    cleaned = re.sub(r"[^a-zA-Z0-9._-]+", "-", str(value or "").strip()).strip("-.")
    return (cleaned or fallback)[:80]


def _recover_truncated_zip(in_p, out_p):
    """Salvage intact local ZIP entries when a downloaded APK lacks its trailing EOCD."""
    import struct
    data = in_p.read_bytes()
    if data[:4] != b"PK\x03\x04":
        raise RuntimeError(f"Not a ZIP/APK archive: {in_p.name}")
    repaired_path = out_p / f"{in_p.stem}.recovered.apk"
    pos = 0
    kept = 0
    nz = len(data.rstrip(b"\x00"))
    with zipfile.ZipFile(repaired_path, "w") as out_zf:
        while pos + 30 <= nz and data[pos:pos + 4] == b"PK\x03\x04":
            ver, flags, comp, mtime, mdate, crc, csize, usize, nlen, elen = struct.unpack("<HHHHHIIIHH", data[pos + 4:pos + 30])
            name = data[pos + 30:pos + 30 + nlen].decode("utf-8", errors="replace")
            data_start = pos + 30 + nlen + elen
            nxt = data_start + csize
            if (flags & 0x08) and csize == 0:
                break
            if nxt > nz:
                break
            raw_entry = data[data_start:nxt]
            try:
                if comp == 0:
                    payload = raw_entry
                elif comp == 8:
                    import zlib
                    payload = zlib.decompress(raw_entry, -zlib.MAX_WBITS)
                else:
                    payload = None
                if payload is not None and not name.endswith("/"):
                    out_zf.writestr(name, payload, compress_type=zipfile.ZIP_DEFLATED)
                    kept += 1
            except Exception:
                pass
            pos = nxt
    if kept == 0:
        raise RuntimeError(f"Could not recover any ZIP entries from {in_p.name}")
    return str(repaired_path)


def unpack_input(input_path, unpack_dir):
    """Handle single .apk (with truncated-ZIP recovery) or split archive (.apks, .xapk, .apkm, .zip)."""
    in_p = pathlib.Path(input_path)
    out_p = pathlib.Path(unpack_dir)
    out_p.mkdir(parents=True, exist_ok=True)
    ext = in_p.suffix.lower()
    if ext == ".apk":
        try:
            with zipfile.ZipFile(in_p, "r") as zf:
                zf.namelist()
            dest = out_p / in_p.name
            if dest != in_p:
                shutil.copy2(in_p, dest)
            return str(dest), [str(dest)]
        except zipfile.BadZipFile:
            recovered = _recover_truncated_zip(in_p, out_p)
            return recovered, [recovered]

    apks_dir = out_p / "splits"
    apks_dir.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(in_p, "r") as zf:
        for member in zf.infolist():
            if member.is_dir():
                continue
            target = (apks_dir / member.filename).resolve()
            if not str(target).startswith(str(apks_dir.resolve())):
                continue
            if target.suffix.lower() == ".apk" or member.filename.lower().endswith("manifest.json"):
                target.parent.mkdir(parents=True, exist_ok=True)
                with zf.open(member) as src, open(target, "wb") as dst:
                    shutil.copyfileobj(src, dst)

    found = sorted(str(p) for p in apks_dir.rglob("*.apk"))
    if not found:
        raise RuntimeError(f"No .apk files found inside {in_p.name}")

    # Prefer base.apk if present, else non-split/largest APK
    primary = None
    for f in found:
        if pathlib.Path(f).name.lower() == "base.apk":
            primary = f
            break
    if not primary:
        non_config = [f for f in found if not pathlib.Path(f).name.lower().startswith("split_config.")]
        pool = non_config or found
        primary = max(pool, key=lambda p: pathlib.Path(p).stat().st_size)
    return primary, found


def extract_identity(pkg_json_path, apktool_dir, apk_sha256):
    pkg = "unknown.app"
    ver = "v0"
    vcode = "0"
    if pkg_json_path and os.path.exists(pkg_json_path):
        try:
            d = json.loads(pathlib.Path(pkg_json_path).read_text(encoding="utf-8", errors="replace"))
            nr = d.get("normalized_result") or d.get("result") or d
            for container in (nr, nr.get("package", {}), nr.get("manifest", {})):
                if isinstance(container, dict):
                    pkg = container.get("package_name") or container.get("packageName") or container.get("package") or pkg
                    ver = container.get("version_name") or container.get("versionName") or ver
                    vcode = str(container.get("version_code") or container.get("versionCode") or vcode)
        except Exception:
            pass

    manifest = pathlib.Path(apktool_dir) / "AndroidManifest.xml"
    if manifest.exists() and pkg == "unknown.app":
        txt = manifest.read_text(encoding="utf-8", errors="replace")
        m = re.search(r'package="([^"]+)"', txt)
        if m:
            pkg = m.group(1)
    yml = pathlib.Path(apktool_dir) / "apktool.yml"
    if yml.exists() and (ver == "v0" or vcode == "0"):
        txt = yml.read_text(encoding="utf-8", errors="replace")
        m1 = re.search(r"versionName:\s*['\"]?([^\r\n'\"]+)", txt)
        m2 = re.search(r"versionCode:\s*['\"]?([^\r\n'\"]+)", txt)
        if m1 and ver == "v0":
            ver = m1.group(1).strip()
        if m2 and vcode == "0":
            vcode = m2.group(1).strip()

    safe_pkg = sanitize_slug(pkg, "unknown.app")
    safe_ver = sanitize_slug(f"{ver}-{vcode}-{apk_sha256[:8]}", apk_sha256[:8])
    return safe_pkg, safe_ver


def safe_git_stage_reports(repo_dir, rel_dir):
    """Stage ONLY safe documentation files (never binaries or oversized artifacts)."""
    root = pathlib.Path(repo_dir).resolve()
    target = (root / rel_dir).resolve()
    staged = []
    if not target.exists():
        return staged

    # Ensure root .gitignore always exists and is staged
    gi = root / ".gitignore"
    if gi.exists():
        subprocess.run(["git", "-C", str(root), "add", ".gitignore"], check=False)

    for p in sorted(target.rglob("*")):
        if not p.is_file():
            continue
        ext = p.suffix.lower()
        if ext in BINARY_EXTS:
            continue
        if ext not in {".md", ".txt", ".mmd", ".csv"} and p.name != "README":
            continue
        if p.stat().st_size > 2 * 1024 * 1024:
            continue
        rel = str(p.relative_to(root)).replace("\\", "/")
        subprocess.run(["git", "-C", str(root), "add", "--", rel], check=False)
        staged.append(rel)
    return staged


def check_goal_complete(report_dir, marker_path):
    rdir = pathlib.Path(report_dir)
    if not os.path.exists(marker_path):
        return False, "completion marker missing"
    try:
        marker = json.loads(pathlib.Path(marker_path).read_text(encoding="utf-8"))
        if marker.get("complete") is not True:
            return False, "completion marker complete!=true"
    except Exception as e:
        return False, f"invalid completion marker: {e}"

    readme = rdir / "README.md"
    if not readme.exists() or readme.stat().st_size < 250:
        return False, "README.md missing or too short"

    md_files = [
        p for p in rdir.rglob("*.md")
        if p.is_file() and p.name not in ("README.md", "PROGRESS.md") and p.stat().st_size >= 250
    ]
    if len(md_files) < 1:
        return False, "no detailed topic .md files written yet"

    return True, f"complete ({len(md_files) + 1} reports ready)"


def cmd_claim_or_fetch(args):
    base = args.gateway_url
    token = args.token
    job_id = args.job_id
    if not job_id:
        _, res, _ = api_request(base, f"/api/runner/next?runner_id={args.runner_id}", token, method="GET")
        if not res.get("available"):
            print("NO_JOB")
            return 2
        job_id = res["job"]["id"]

    _, data, _ = api_request(base, f"/api/runner/jobs/{job_id}", token, method="GET")
    pathlib.Path(args.out_json).write_text(json.dumps(data, indent=2), encoding="utf-8")
    print(job_id)
    return 0


def cmd_download_apk(args):
    _, actual_sha, expected_sha = api_request(
        args.gateway_url, f"/api/runner/jobs/{args.job_id}/apk", args.token, method="GET", out_file=args.out_file, timeout=300
    )
    if expected_sha and actual_sha != expected_sha:
        raise RuntimeError(f"APK SHA-256 mismatch: expected {expected_sha}, got {actual_sha}")
    print(actual_sha)


def cmd_status(args):
    payload = {
        "status": args.status,
        "phase": args.phase,
        "message": args.message,
        "githubRunId": args.run_id,
        "apkVerified": args.apk_verified,
    }
    if args.package_name:
        payload["packageName"] = args.package_name
    if args.repo_url:
        payload["outputRepoUrl"] = args.repo_url
    if args.path_url:
        payload["outputPathUrl"] = args.path_url
    if args.error:
        payload["error"] = args.error
    if args.files_file and os.path.exists(args.files_file):
        files = [line.strip() for line in pathlib.Path(args.files_file).read_text().splitlines() if line.strip()]
        payload["filesWritten"] = files
    api_request(args.gateway_url, f"/api/runner/jobs/{args.job_id}/status", args.token, method="POST", payload=payload)


def cmd_heartbeat(args):
    models = []
    if args.models_file and os.path.exists(args.models_file):
        models = [m.strip() for m in pathlib.Path(args.models_file).read_text().splitlines() if m.strip()]
    payload = {
        "runnerId": args.runner_id,
        "runId": args.run_id,
        "jobId": args.job_id or None,
        "live": not args.offline,
        "phase": args.phase,
        "activeModel": args.model,
        "elapsedMinutes": int(args.elapsed_minutes),
        "availableModels": models,
        "hostname": args.hostname,
    }
    api_request(args.gateway_url, "/api/runner/heartbeat", args.token, method="POST", payload=payload, timeout=15)


def main():
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)

    s1 = sub.add_parser("fetch-job")
    s1.add_argument("--gateway-url", required=True)
    s1.add_argument("--token", required=True)
    s1.add_argument("--job-id", default="")
    s1.add_argument("--runner-id", required=True)
    s1.add_argument("--out-json", required=True)

    s2 = sub.add_parser("download-apk")
    s2.add_argument("--gateway-url", required=True)
    s2.add_argument("--token", required=True)
    s2.add_argument("--job-id", required=True)
    s2.add_argument("--out-file", required=True)

    s3 = sub.add_parser("unpack")
    s3.add_argument("--input", required=True)
    s3.add_argument("--out-dir", required=True)

    s4 = sub.add_parser("identity")
    s4.add_argument("--pkg-json", default="")
    s4.add_argument("--apktool-dir", required=True)
    s4.add_argument("--sha256", required=True)

    s5 = sub.add_parser("ensure-repo")
    s5.add_argument("--token", required=True)
    s5.add_argument("--owner", required=True)
    s5.add_argument("--repo", required=True)
    s5.add_argument("--mode", default="create_if_missing")

    s6 = sub.add_parser("refresh-token")
    s6.add_argument("--gateway-url", required=True)
    s6.add_argument("--token", required=True)
    s6.add_argument("--job-id", required=True)

    s7 = sub.add_parser("stage-reports")
    s7.add_argument("--repo-dir", required=True)
    s7.add_argument("--rel-dir", required=True)

    s8 = sub.add_parser("check-goal")
    s8.add_argument("--report-dir", required=True)
    s8.add_argument("--marker", required=True)

    s9 = sub.add_parser("status")
    s9.add_argument("--gateway-url", required=True)
    s9.add_argument("--token", required=True)
    s9.add_argument("--job-id", required=True)
    s9.add_argument("--status", default="running")
    s9.add_argument("--phase", default="running")
    s9.add_argument("--message", default="")
    s9.add_argument("--run-id", default="")
    s9.add_argument("--apk-verified", action="store_true")
    s9.add_argument("--package-name", default="")
    s9.add_argument("--repo-url", default="")
    s9.add_argument("--path-url", default="")
    s9.add_argument("--error", default="")
    s9.add_argument("--files-file", default="")

    s10 = sub.add_parser("heartbeat")
    s10.add_argument("--gateway-url", required=True)
    s10.add_argument("--token", required=True)
    s10.add_argument("--runner-id", required=True)
    s10.add_argument("--run-id", default="")
    s10.add_argument("--job-id", default="")
    s10.add_argument("--phase", default="running")
    s10.add_argument("--model", default="")
    s10.add_argument("--elapsed-minutes", default="0")
    s10.add_argument("--models-file", default="")
    s10.add_argument("--hostname", default="")
    s10.add_argument("--offline", action="store_true")

    args = p.parse_args()
    if args.cmd == "fetch-job":
        sys.exit(cmd_claim_or_fetch(args))
    elif args.cmd == "download-apk":
        cmd_download_apk(args)
    elif args.cmd == "unpack":
        primary, all_apks = unpack_input(args.input, args.out_dir)
        print(json.dumps({"primary": primary, "apks": all_apks}))
    elif args.cmd == "identity":
        pkg, ver = extract_identity(args.pkg_json, args.apktool_dir, args.sha256)
        print(json.dumps({"package": pkg, "version_slug": ver}))
    elif args.cmd == "ensure-repo":
        url, created = ensure_private_repo(args.token, args.owner, args.repo, args.mode)
        print(json.dumps({"url": url, "created": created}))
    elif args.cmd == "refresh-token":
        _, data, _ = api_request(args.gateway_url, f"/api/runner/jobs/{args.job_id}/refresh-token", args.token, method="POST", payload={})
        print(json.dumps(data))
    elif args.cmd == "stage-reports":
        staged = safe_git_stage_reports(args.repo_dir, args.rel_dir)
        print("\n".join(staged))
    elif args.cmd == "check-goal":
        ok, reason = check_goal_complete(args.report_dir, args.marker)
        print(reason)
        sys.exit(0 if ok else 1)
    elif args.cmd == "status":
        cmd_status(args)
    elif args.cmd == "heartbeat":
        cmd_heartbeat(args)


if __name__ == "__main__":
    main()
