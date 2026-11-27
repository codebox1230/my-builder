#!/usr/bin/env python3
"""oc-runner-watch - tail runner OpenCode logs and rotate WARP on rate/abuse limits."""
import glob
import os
import re
import subprocess
import time

LOG = "/tmp/oc-egress/watch.log"
PAT = re.compile(
    r"free usage limit|freeusagelimit|abusive traffic|rate.?limit|too many requests|\b429\b|econnrefused",
    re.I,
)
COOLDOWN = 45
POLL = 1.0


def log_paths():
    paths = [
        os.path.expanduser("~/.local/share/opencode/log/opencode.log"),
        "/tmp/re-job/oc-serve.log",
    ]
    paths += sorted(glob.glob(os.path.expanduser("~/.local/share/opencode/log/*.log")))
    return list(dict.fromkeys(paths))


def note(msg):
    os.makedirs(os.path.dirname(LOG), exist_ok=True)
    stamp = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    try:
        with open(LOG, "a", encoding="utf-8") as fh:
            fh.write("%s %s\n" % (stamp, msg))
    except Exception:
        pass


class Tail:
    def __init__(self, path):
        self.path = path
        self.ino = None
        self.pos = 0

    def open_at_end(self):
        try:
            self.ino = os.stat(self.path).st_ino
            self.pos = os.path.getsize(self.path)
        except OSError:
            self.ino = None
            self.pos = 0

    def read_new(self):
        try:
            st = os.stat(self.path)
        except OSError:
            return []
        if self.ino is None or st.st_ino != self.ino or st.st_size < self.pos:
            self.ino = st.st_ino
            self.pos = st.st_size
            return []
        if st.st_size == self.pos:
            return []
        try:
            with open(self.path, "r", encoding="utf-8", errors="replace") as fh:
                fh.seek(self.pos)
                data = fh.read()
                self.pos = fh.tell()
        except OSError:
            return []
        return data.splitlines()


def rotate():
    try:
        res = subprocess.run(
            ["flock", "-w", "600", "/tmp/oc-unlimit.lock", "/usr/local/bin/oc-runner-unlimit", "--rotate", "6"],
            capture_output=True,
            text=True,
            timeout=660,
        )
        tail = (res.stdout or res.stderr or "").strip().splitlines()
        note("rotation rc=%s %s" % (res.returncode, tail[-1] if tail else ""))
        return res.returncode == 0
    except Exception as exc:
        note("rotation error: %s" % exc)
        return False


def main():
    note("runner watcher started")
    tails = {}
    last = 0.0
    while True:
        for path in log_paths():
            if path not in tails:
                t = Tail(path)
                t.open_at_end()
                tails[path] = t
        hit = None
        for path, t in list(tails.items()):
            for line in t.read_new():
                if PAT.search(line):
                    hit = (path, line)
                    break
            if hit:
                break
        if not hit:
            time.sleep(POLL)
            continue
        now = time.time()
        if now - last < COOLDOWN:
            time.sleep(POLL)
            continue
        last = now
        note("limit seen in %s: %s" % (os.path.basename(hit[0]), hit[1].strip()[:160]))
        ok = rotate()
        for t in tails.values():
            t.open_at_end()
        last = time.time()
        if ok:
            note("WARP fallback active and healthy")


if __name__ == "__main__":
    main()
