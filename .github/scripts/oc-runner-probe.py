#!/usr/bin/env python3
"""oc-runner-probe - verify one free-model reply through an OpenCode v2 server.

Exit codes:
  0  = model replied (egress healthy)
  10 = rate limit / free usage limit / abuse gate
  11 = API or transport error
  12 = timeout waiting for assistant text
"""
import base64
import json
import os
import re
import sys
import time
import urllib.error
import urllib.request

BASE = os.environ.get("OCBASE", "http://127.0.0.1:4097").rstrip("/")
PW_FILE = os.environ.get("OCPW_FILE", "/tmp/oc-egress/serve.pw")
MODEL_ID = os.environ.get("OCMODEL", "deepseek-v4.1-flash-free")
PROVIDER = os.environ.get("OCPROVIDER", "opencode")
LOC_DIR = os.environ.get("OCDIR", "/tmp/re-job")
WAIT = int(os.environ.get("OCWAIT", "75"))
LIMIT_RE = re.compile(
    r"free usage limit|freeusagelimit|abusive traffic|rate limit|too many requests|\b429\b",
    re.I,
)


def read_pw():
    pw = os.environ.get("OCPW", "")
    if not pw and os.path.exists(PW_FILE):
        with open(PW_FILE, "r", encoding="utf-8") as fh:
            pw = fh.read().strip()
    return pw


def call(method, path, body=None, timeout=30, auth=None):
    data = json.dumps(body).encode("utf-8") if body is not None else None
    req = urllib.request.Request(BASE + path, data=data, method=method)
    if auth:
        req.add_header("Authorization", auth)
    if data is not None:
        req.add_header("Content-Type", "application/json")
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        raw = resp.read().decode("utf-8") or "null"
        return json.loads(raw)


def main():
    pw = read_pw()
    auth = "Basic " + base64.b64encode(("opencode:" + pw).encode("utf-8")).decode("ascii") if pw else None
    sid = None
    try:
        sess = call(
            "POST",
            "/api/session",
            {
                "title": "oc-runner-probe",
                "location": {"directory": LOC_DIR},
                "model": {"providerID": PROVIDER, "id": MODEL_ID},
            },
            auth=auth,
        )
        sid = (sess.get("data") or sess).get("id")
        if not sid:
            print("ERROR no session id")
            return 11
        call(
            "POST",
            "/api/session/%s/prompt" % sid,
            {"text": "Reply with exactly: READY"},
            auth=auth,
        )
        deadline = time.time() + WAIT
        while time.time() < deadline:
            time.sleep(2)
            msgs = call("GET", "/api/session/%s/message" % sid, auth=auth)
            if isinstance(msgs, dict):
                msgs = msgs.get("data") or msgs.get("messages") or []
            for msg in msgs:
                blob = json.dumps(msg)
                if LIMIT_RE.search(blob):
                    print("LIMIT")
                    return 10
                if msg.get("type") == "assistant":
                    for item in msg.get("content") or []:
                        text = (item.get("text") or "").strip() if isinstance(item, dict) else ""
                        if isinstance(item, dict) and item.get("type") == "text" and text:
                            print("OK " + text[:60])
                            return 0
                    if msg.get("error"):
                        print("ERROR " + json.dumps(msg["error"])[:200])
                        return 11
        print("TIMEOUT")
        return 12
    except urllib.error.HTTPError as exc:
        body = exc.read().decode("utf-8", errors="replace")[:200]
        if exc.code == 429 or LIMIT_RE.search(body):
            print("LIMIT HTTP %s %s" % (exc.code, body))
            return 10
        print("HTTP %s %s" % (exc.code, body))
        return 11
    except Exception as exc:
        print("ERROR %s" % exc)
        return 11
    finally:
        if sid:
            try:
                call("DELETE", "/api/session/%s" % sid, auth=auth)
            except Exception:
                pass


if __name__ == "__main__":
    sys.exit(main())
