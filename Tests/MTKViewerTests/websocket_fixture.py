#!/usr/bin/env python3
"""Loopback WebSocket fixture: hello, began frame, and orderly close."""
import base64
import hashlib
import json
import socket
import sys

GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
listener = socket.socket()
listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
listener.bind(("127.0.0.1", 0))
listener.listen(1)
print(listener.getsockname()[1], flush=True)
conn, _ = listener.accept()
request = b""
while b"\r\n\r\n" not in request:
    request += conn.recv(4096)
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

send_json({"type": "hello", "server": "test", "devices": [{"id": 7, "product": "fixture"}]})
sys.stdin.readline()
send_json({"type": "frame", "device": 7, "seq": 1, "t": 1, "touches": [
    {"id": 42, "cid": 1, "phase": "began", "x": 0.25, "y": 0.5, "rx": 1, "ry": 2},
    {"id": 43, "cid": 2, "phase": "began", "x": 0.75, "y": 0.5, "rx": 3, "ry": 4},
]})
# 等待測試控制連線中斷時機，以覆蓋 stop 與傳輸失敗競爭。
sys.stdin.readline()
conn.shutdown(socket.SHUT_RDWR)
conn.close()
listener.close()
