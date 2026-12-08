#!/usr/bin/env python3
"""List every app profile Portmaster knows about, one SOURCE/ID per line.

Portmaster has no HTTP endpoint for this: its UI reads profiles from the
database API, a websocket at /api/database/v1. This is a minimal stdlib-only
websocket client for that one query, so portmaster-export.sh can find
profiles that have had no recent connections.

Usage: portmaster-list-profiles.py [--all] [API_URL]   (default http://127.0.0.1:817)

By default only profiles with customized settings (a non-empty Config) are
listed; --all lists every profile.
An API key, if needed, is read from the PM_API_KEY environment variable.
Exits non-zero on any failure; the caller falls back to netquery discovery.
"""
import base64
import json
import os
import socket
import struct
import sys
from urllib.parse import urlparse

QUERY = "query core:profiles/"


def main():
    args = sys.argv[1:]
    list_all = "--all" in args
    args = [a for a in args if a != "--all"]
    url = urlparse(args[0] if args else "http://127.0.0.1:817")
    if url.scheme != "http":
        sys.exit("only http:// API URLs are supported")
    host, port = url.hostname or "127.0.0.1", url.port or 80
    sock = socket.create_connection((host, port), timeout=15)

    headers = [
        "GET /api/database/v1 HTTP/1.1",
        f"Host: {host}:{port}",
        "Upgrade: websocket",
        "Connection: Upgrade",
        "Sec-WebSocket-Key: " + base64.b64encode(os.urandom(16)).decode(),
        "Sec-WebSocket-Version: 13",
    ]
    if os.environ.get("PM_API_KEY"):
        headers.append("Authorization: Bearer " + os.environ["PM_API_KEY"])
    sock.sendall(("\r\n".join(headers) + "\r\n\r\n").encode())

    buf = b""
    while b"\r\n\r\n" not in buf:
        chunk = sock.recv(4096)
        if not chunk:
            sys.exit("connection closed during websocket handshake")
        buf += chunk
    head, buf = buf.split(b"\r\n\r\n", 1)
    status = head.split(b"\r\n", 1)[0].decode(errors="replace")
    if " 101 " not in status + " ":
        sys.exit(f"websocket upgrade refused: {status}")

    def recv_exact(n):
        nonlocal buf
        while len(buf) < n:
            chunk = sock.recv(65536)
            if not chunk:
                raise EOFError("connection closed")
            buf += chunk
        out, buf = buf[:n], buf[n:]
        return out

    def send(text):
        data, mask = text.encode(), os.urandom(4)
        n = len(data)
        if n < 126:
            hdr = bytes([0x82, 0x80 | n])
        else:
            hdr = bytes([0x82, 0xFE]) + struct.pack(">H", n)
        sock.sendall(hdr + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(data)))

    def recv():
        # Reassembles fragmented messages; ignores control frames.
        payload = b""
        while True:
            b1, b2 = recv_exact(2)
            n = b2 & 0x7F
            if n == 126:
                n = struct.unpack(">H", recv_exact(2))[0]
            elif n == 127:
                n = struct.unpack(">Q", recv_exact(8))[0]
            data = recv_exact(n)
            opcode = b1 & 0x0F
            if opcode == 0x8:
                raise EOFError("server closed the websocket")
            if opcode in (0x9, 0xA):
                continue
            payload += data
            if b1 & 0x80:
                return payload

    # Message format: <opID>|<type>|<data>. Replies: <opID>|ok|<key>|<record>,
    # then <opID>|done, or <opID>|error|<message>.
    send("1|query|" + QUERY)
    prefix = "core:profiles/"
    found = []
    while True:
        parts = recv().split(b"|", 3)
        kind = parts[1].decode() if len(parts) > 1 else ""
        if kind == "ok" and len(parts) >= 3:
            key = parts[2].decode()
            if key.startswith(prefix):
                pid = key[len(prefix):]
                if pid.startswith("special/"):  # e.g. special/global-config
                    continue
                if not list_all:
                    record = parts[3] if len(parts) > 3 else b""
                    if not record.startswith(b"J"):  # J = JSON-encoded record
                        found.append(pid)  # can't tell: let the caller check it
                        continue
                    if not json.loads(record[1:]).get("Config"):
                        continue
                found.append(pid)
        elif kind == "done":
            break
        elif kind == "error":
            sys.exit("database query failed: " + b"|".join(parts[2:]).decode(errors="replace"))
        # anything else (e.g. warnings) is ignored
    sock.close()
    if not found and list_all:
        sys.exit("database query returned no profiles")
    print("\n".join(sorted(set(found))))


if __name__ == "__main__":
    try:
        main()
    except (OSError, EOFError, ValueError) as e:
        sys.exit(f"portmaster-list-profiles: {e}")
