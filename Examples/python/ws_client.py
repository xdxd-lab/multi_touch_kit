#!/usr/bin/env python3
"""連線 mtk-server 的 WebSocket 並印出訊息（只用標準函式庫）。

用法：python3 ws_client.py [ws://127.0.0.1:7778] [秒數]
"""
import base64
import json
import os
import socket
import sys
import time
from urllib.parse import urlparse

HANDSHAKE_TIMEOUT = 5.0
MAX_HEADER_BYTES = 16 * 1024
HEADER_END = b"\r\n\r\n"


def upgrade(sock, request):
    deadline = time.monotonic() + HANDSHAKE_TIMEOUT
    sock.sendall(request)
    response = b""
    while HEADER_END not in response:
        remaining_bytes = MAX_HEADER_BYTES - len(response)
        if remaining_bytes == 0:
            raise ConnectionError(f"HTTP 標頭超過 {MAX_HEADER_BYTES} bytes")
        remaining_time = deadline - time.monotonic()
        if remaining_time <= 0:
            raise socket.timeout()
        sock.settimeout(remaining_time)
        chunk = sock.recv(min(4096, remaining_bytes))
        if not chunk:
            raise ConnectionError("伺服器提前關閉連線")
        response += chunk
    return response.split(HEADER_END, 1)


# 每行立即輸出：被 timeout／管線強制結束時才不會遺失緩衝中的輸出
sys.stdout.reconfigure(line_buffering=True)

url = urlparse(sys.argv[1] if len(sys.argv) > 1 else "ws://127.0.0.1:7778")
duration = float(sys.argv[2]) if len(sys.argv) > 2 else 0
# 網址沒寫埠時是 ws 的預設 80（Host 標頭也要用同一個值，不能寫成 None）
port = url.port or 80
key = base64.b64encode(os.urandom(16)).decode()
request = (f"GET {url.path or '/'} HTTP/1.1\r\nHost: {url.hostname}:{port}\r\n"
           f"Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {key}\r\n"
           "Sec-WebSocket-Version: 13\r\n\r\n").encode()
try:
    sock = socket.create_connection((url.hostname, port), timeout=HANDSHAKE_TIMEOUT)
except OSError as error:
    sys.exit(f"連線失敗：{error}")
try:
    header, buffer = upgrade(sock, request)
except socket.timeout:
    sys.exit("握手失敗：等待 HTTP 標頭逾時")
except OSError as error:
    sys.exit(f"握手失敗：{error}")
if b" 101 " not in header.split(b"\r\n")[0]:
    sys.exit(f"握手失敗：{header.decode(errors='replace')}")
sock.settimeout(None)


def read(n):
    global buffer
    while len(buffer) < n:
        chunk = sock.recv(65536)
        if not chunk:
            raise ConnectionError("連線已關閉")
        buffer += chunk
    data, buffer = buffer[:n], buffer[n:]
    return data


end = time.time() + duration if duration else None
frames = 0
while end is None or time.time() < end:
    b0, b1 = read(2)
    length = b1 & 0x7F
    if length == 126:
        length = int.from_bytes(read(2), "big")
    elif length == 127:
        length = int.from_bytes(read(8), "big")
    payload = read(length)
    if b0 & 0x0F == 0x8:
        break
    if b0 & 0x0F != 0x1:
        continue
    msg = json.loads(payload)
    if msg["type"] == "frame":
        frames += 1
        began = [t["id"] for t in msg["touches"] if t["phase"] == "began"]
        if began:
            print(f'seq {msg["seq"]}: 按下 {began}，目前 {sum(t["phase"] not in ("ended", "cancelled") for t in msg["touches"])} 點')
    else:
        print(msg)
print(f"共收到 {frames} 個 frame")
