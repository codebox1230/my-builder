#!/usr/bin/env python3
"""oc-runner-relay - HTTP/HTTPS CONNECT proxy on 127.0.0.1:40001 with hot-swappable egress.

Reads /tmp/oc-egress/mode on every connection so oc-runner-unlimit can swap between
DIRECT (default Azure NIC) and WARP:127.0.0.1:40000 without restarting OpenCode.
"""
import os
import socket
import threading
import time
import urllib.parse

LISTEN = ("127.0.0.1", int(os.environ.get("OC_RELAY_PORT", "40001")))
MODE_FILE = os.environ.get("OC_EGRESS_MODE", "/tmp/oc-egress/mode")


def current_mode():
    try:
        with open(MODE_FILE, "r", encoding="utf-8") as fh:
            val = fh.read().strip()
        if val.startswith("WARP:"):
            parts = val.split(":")
            if len(parts) == 3:
                return ("WARP", parts[1], int(parts[2]))
    except Exception:
        pass
    return ("DIRECT", None, None)


def pipe(src, dst):
    try:
        while True:
            chunk = src.recv(65536)
            if not chunk:
                break
            dst.sendall(chunk)
    except Exception:
        pass
    finally:
        try:
            dst.shutdown(socket.SHUT_WR)
        except Exception:
            pass


def relay_pair(client, upstream, initial=b""):
    if initial:
        upstream.sendall(initial)
    t1 = threading.Thread(target=pipe, args=(client, upstream), daemon=True)
    t2 = threading.Thread(target=pipe, args=(upstream, client), daemon=True)
    t1.start()
    t2.start()
    t1.join()
    t2.join()


def read_head(client):
    buf = b""
    client.settimeout(30)
    while b"\r\n\r\n" not in buf and len(buf) < 65536:
        chunk = client.recv(4096)
        if not chunk:
            break
        buf += chunk
    client.settimeout(None)
    return buf


def parse_host_port(authority, default_port):
    if authority.startswith("["):
        end = authority.find("]")
        host = authority[1:end]
        rest = authority[end + 1 :]
        port = int(rest[1:]) if rest.startswith(":") else default_port
        return host, port
    if ":" in authority:
        host, port_s = authority.rsplit(":", 1)
        return host, int(port_s)
    return authority, default_port


def handle_direct(client):
    buf = read_head(client)
    if b"\r\n\r\n" not in buf:
        return
    head_bytes, rest = buf.split(b"\r\n\r\n", 1)
    lines = head_bytes.decode("latin-1").split("\r\n")
    parts = lines[0].split(" ", 2)
    if len(parts) < 3:
        client.sendall(b"HTTP/1.1 400 Bad Request\r\n\r\n")
        return
    method, target, version = parts

    if method.upper() == "CONNECT":
        host, port = parse_host_port(target, 443)
        upstream = socket.create_connection((host, port), timeout=30)
        client.sendall(b"HTTP/1.1 200 Connection Established\r\n\r\n")
        relay_pair(client, upstream, rest)
        return

    parsed = urllib.parse.urlsplit(target)
    host = parsed.hostname
    if host:
        port = parsed.port or (443 if parsed.scheme == "https" else 80)
    else:
        for hdr in lines[1:]:
            if hdr.lower().startswith("host:"):
                host, port = parse_host_port(hdr.split(":", 1)[1].strip(), 80)
                break
        else:
            client.sendall(b"HTTP/1.1 400 Bad Request\r\n\r\n")
            return

    path = parsed.path or "/"
    if parsed.query:
        path = "%s?%s" % (path, parsed.query)
    out_lines = ["%s %s %s" % (method, path, version)]
    for hdr in lines[1:]:
        if hdr.lower().startswith("proxy-connection:"):
            continue
        out_lines.append(hdr)
    payload = ("\r\n".join(out_lines) + "\r\n\r\n").encode("latin-1") + rest
    upstream = socket.create_connection((host, port), timeout=30)
    relay_pair(client, upstream, payload)


def connect_warp(host, port):
    last_err = None
    for _ in range(8):
        try:
            return socket.create_connection((host, port), timeout=15)
        except OSError as exc:
            last_err = exc
            time.sleep(0.5)
    raise last_err or OSError("WARP proxy unreachable")


def handle(client):
    try:
        mode, host, port = current_mode()
        if mode == "WARP" and host and port:
            upstream = connect_warp(host, port)
            relay_pair(client, upstream)
        else:
            handle_direct(client)
    except Exception:
        try:
            client.sendall(b"HTTP/1.1 502 Bad Gateway\r\n\r\n")
        except Exception:
            pass
    finally:
        for sock in (client,):
            try:
                sock.close()
            except Exception:
                pass


def main():
    os.makedirs(os.path.dirname(MODE_FILE), exist_ok=True)
    if not os.path.exists(MODE_FILE):
        with open(MODE_FILE, "w", encoding="utf-8") as fh:
            fh.write("DIRECT\n")
    srv = socket.socket()
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(LISTEN)
    srv.listen(256)
    while True:
        conn, _ = srv.accept()
        threading.Thread(target=handle, args=(conn,), daemon=True).start()


if __name__ == "__main__":
    main()
