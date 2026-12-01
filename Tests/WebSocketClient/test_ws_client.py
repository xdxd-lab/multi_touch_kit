"""Run the example client against a disposable IPv4 loopback server."""
from contextlib import contextmanager
import json
from pathlib import Path
import socket
import subprocess
import sys
import time
import unittest


CLIENT = Path(__file__).resolve().parents[2] / "Examples/python/ws_client.py"
UPGRADE = b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade"
HEADER_LIMIT = 16 * 1024


@contextmanager
def connection():
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        listener.listen()
        listener.settimeout(3)
        port = listener.getsockname()[1]
        with subprocess.Popen(
            [sys.executable, "-B", str(CLIENT), f"ws://127.0.0.1:{port}"],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, encoding="utf-8",
        ) as client:
            try:
                peer, _ = listener.accept()
                with peer:
                    peer.settimeout(3)
                    request = b""
                    while b"\r\n\r\n" not in request:
                        chunk = peer.recv(4096)
                        if not chunk:
                            raise AssertionError("Client closed before sending its upgrade request")
                        request += chunk
                    yield peer, client
            finally:
                if client.poll() is None:
                    client.kill()
                    client.communicate()


class WebSocketClientTests(unittest.TestCase):
    def assert_handshake_error(self, client, message, timeout=3):
        stdout, stderr = client.communicate(timeout=timeout)
        self.assertEqual(client.returncode, 1)
        self.assertEqual(stdout, "")
        self.assertIn(message, stderr)
        self.assertNotIn("Traceback", stderr)

    def test_eof_without_response(self):
        with connection() as (peer, client):
            peer.shutdown(socket.SHUT_WR)
            self.assert_handshake_error(client, "握手失敗：伺服器提前關閉連線")

    def test_eof_with_partial_header(self):
        with connection() as (peer, client):
            peer.sendall(UPGRADE + b"\r\n\r")
            peer.shutdown(socket.SHUT_WR)
            self.assert_handshake_error(client, "握手失敗：伺服器提前關閉連線")

    def test_partial_response_does_not_extend_deadline(self):
        with connection() as (peer, client):
            peer.sendall(b"HTTP")
            time.sleep(3)
            peer.sendall(b"/1.1")
            self.assert_handshake_error(client, "握手失敗：等待 HTTP 標頭逾時", timeout=4)

    def test_oversized_header(self):
        for ending in (b"\r\n\r\n", b""):
            with self.subTest(terminated=bool(ending)):
                with connection() as (peer, client):
                    prefix = UPGRADE + b"\r\nX-Padding: "
                    peer.sendall(prefix + b"x" * (HEADER_LIMIT + 1 - len(prefix) - len(ending)) + ending)
                    self.assert_handshake_error(client, "握手失敗：HTTP 標頭超過 16384 bytes")

    def test_first_frame_after_upgrade(self):
        prefix = UPGRADE + b"\r\nX-Padding: "
        ending = b"\r\n\r\n"
        payload = json.dumps({
            "type": "frame", "seq": 42, "touches": [{"id": 7, "phase": "began"}],
        }).encode("utf-8")
        first_frame = bytes((0x81, len(payload))) + payload
        for header_length in (512, 4098, HEADER_LIMIT):
            with self.subTest(header_length=header_length):
                header = prefix + b"x" * (header_length - len(prefix) - len(ending)) + ending
                with connection() as (peer, client):
                    peer.sendall(header + first_frame + b"\x88\x00")
                    stdout, stderr = client.communicate(timeout=3)
                self.assertEqual(client.returncode, 0, stderr)
                self.assertIn("seq 42: 按下 [7]，目前 1 點", stdout)
                self.assertIn("共收到 1 個 frame", stdout)
                self.assertEqual(stderr, "")


if __name__ == "__main__":
    unittest.main()
