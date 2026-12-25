#!/usr/bin/env python3
"""Loopback WebSocket fixture: hello, began frame, and orderly close."""
import sys
import time

started = time.monotonic()

def stage(name):
    print(f"{name} +{time.monotonic() - started:.3f}s", file=sys.stderr, flush=True)

stage("importing")
import base64
import hashlib
import json
import os
import select
import socket

GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

def read_command():
    ready, _, _ = select.select([sys.stdin], [], [], 5)
    if not ready:
        raise TimeoutError("control pipe deadline expired")
    return os.read(sys.stdin.fileno(), 32)

stage("binding")
listener = socket.socket()
listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
listener.bind(("127.0.0.1", 0))
listener.listen(1)
listener.settimeout(5)
print(listener.getsockname()[1], flush=True)
stage("port flushed")
conn, _ = listener.accept()
conn.settimeout(5)
request = b""
while b"\r\n\r\n" not in request:
    chunk = conn.recv(4096)
    if not chunk:
        raise ConnectionError("client closed during handshake")
    request += chunk
headers = {}
for line in request.decode("ascii").split("\r\n")[1:]:
    if ":" in line:
        key, value = line.split(":", 1)
        headers[key.lower()] = value.strip()
accept = base64.b64encode(hashlib.sha1((headers["sec-websocket-key"] + GUID).encode()).digest()).decode()
conn.sendall(("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " + accept + "\r\n\r\n").encode())

def send_json(value):
    payload = json.dumps(value, separators=(",", ":")).encode()
    size = len(payload)
    header = bytes([0x81, size]) if size < 126 else bytes([0x81, 126, size >> 8, size & 0xff])
    conn.sendall(header + payload)

try:
    if "--empty-hello" in sys.argv:
        devices = []
    elif "--zero-zero-device" in sys.argv:
        devices = [{"id": 0, "vendorId": 0, "productId": 0, "product": "simulation"}]
    else:
        devices = [{"id": 7, "vendorId": 8746, "productId": 1, "product": "fixture"}]
    send_json({"type": "hello", "server": "test", "devices": devices})
    if "--close-after-hello" in sys.argv:
        raise SystemExit(0)
    read_command()
    send_json({"type": "frame", "device": 7, "seq": 1, "t": 1, "touches": [
        {"id": 42, "cid": 1, "phase": "began", "x": 0.25, "y": 0.5, "rx": 1, "ry": 2},
        {"id": 43, "cid": 2, "phase": "began", "x": 0.75, "y": 0.5, "rx": 3, "ry": 4},
    ]})
    # 等待測試控制連線中斷時機。
    read_command()
except (BrokenPipeError, ConnectionError, OSError, TimeoutError):
    pass
finally:
    conn.close()
    listener.close()
