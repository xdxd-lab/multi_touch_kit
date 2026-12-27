#!/usr/bin/env python3
"""Check the example receiver's OSC subset and UDP handling on loopback."""
import importlib.util
from pathlib import Path
import selectors
import socket
import struct
import subprocess
import sys
import unittest


EXAMPLE = Path(__file__).resolve().parents[2] / "Examples/python/tuio_receiver.py"
spec = importlib.util.spec_from_file_location("tuio_receiver", EXAMPLE)
receiver = importlib.util.module_from_spec(spec)
spec.loader.exec_module(receiver)


def string(value):
    return value + b"\0" * (4 - len(value) % 4)


def cursor(tags, payload):
    return string(b"/tuio/2Dcur") + string(tags) + payload


def bundle(*elements):
    return b"#bundle\0" + struct.pack(">Q", 1) + b"".join(
        struct.pack(">I", len(element)) + element for element in elements
    )


ALIVE = cursor(b",si", string(b"alive") + struct.pack(">i", 12))
SET = cursor(b",sifffff", string(b"set") + struct.pack(">ifffff", 12, .25, .75, 0, 0, 0))
SOURCE = cursor(b",ss", string(b"source") + string("MultiTouchKit@觸控".encode()))
FSEQ = cursor(b",si", string(b"fseq") + struct.pack(">i", 1))
VALID = bundle(SOURCE, ALIVE, SET, FSEQ)


class DecoderTests(unittest.TestCase):
    def test_valid_single_message_and_nested_bundle(self):
        self.assertEqual(receiver.osc_packet(ALIVE), [("/tuio/2Dcur", ["alive", 12])])
        commands = [args[0] for _, args in receiver.osc_packet(bundle(VALID))]
        self.assertEqual(commands, ["source", "alive", "set", "fseq"])
        self.assertEqual(receiver.osc_packet(SET)[0][1], ["set", 12, .25, .75, 0, 0, 0])

    def test_set_fields_and_element_boundaries(self):
        values = (-2147483648, .125, .875, -2.5, 3.25, -.5)
        second = cursor(b",sifffff", string(b"set") + struct.pack(">ifffff", *values))
        messages = receiver.osc_packet(bundle(SET, bundle(second), FSEQ))
        self.assertEqual(messages[1], ("/tuio/2Dcur", ["set", *values]))
        self.assertEqual(messages[2][1], ["fseq", 1])
        for invalid, error in ((SET[:-4], "truncated"), (SET + bytes(4), "trailing"),
                               (SET.replace(b",sifffff\0\0", b",sifffff\0X"), "padding")):
            with self.subTest(error=error):
                with self.assertRaisesRegex(receiver.OSCDecodeError, error):
                    receiver.osc_packet(bundle(invalid, SET))

    def test_same_size_non_set_messages(self):
        for packet in (SET.replace(b"set", b"alt"), SET.replace(b"2Dcur", b"other")):
            self.assertEqual(receiver.osc_packet(packet), [receiver.osc_message(packet, 0, len(packet))])

    def test_truncation(self):
        for data in (VALID[:15], VALID[:18], VALID[:-1], SET[:-1]):
            with self.subTest(length=len(data)):
                with self.assertRaises(receiver.OSCDecodeError):
                    receiver.osc_packet(data)

    def test_invalid_element_lengths(self):
        for size in (0, 3, len(ALIVE) + 4, 0xFFFFFFFF):
            with self.subTest(size=size):
                with self.assertRaisesRegex(receiver.OSCDecodeError, "element length"):
                    receiver.osc_packet(bundle() + struct.pack(">I", size) + ALIVE)

    def test_invalid_message_fields(self):
        cases = (
            (cursor(b",ss", string(b"source") + string(b"\xff")), "encoding"),
            (cursor(b"s", string(b"alive")), "type tags"),
            (cursor(b",sb", string(b"alive")), "unsupported"),
            (ALIVE + b"\0" * 4, "trailing"),
            (cursor(b",s", b"alive\0X\0"), "padding"),
            (cursor(b",s", string(b"set")), "set arguments"),
            (cursor(b",siiffff", string(b"set") + struct.pack(">iiffff", 12, 0, .75, 0, 0, 0)),
             "set arguments"),
            (cursor(b",ss", string(b"alive") + string(b"12")), "alive arguments"),
        )
        for packet, error in cases:
            with self.subTest(error=error):
                with self.assertRaisesRegex(receiver.OSCDecodeError, error):
                    receiver.osc_packet(packet)

    def test_nesting_is_bounded(self):
        data = ALIVE
        for _ in range(receiver.MAX_BUNDLE_DEPTH):
            data = bundle(data)
        self.assertEqual(receiver.osc_packet(data), receiver.osc_packet(ALIVE))
        with self.assertRaisesRegex(receiver.OSCDecodeError, "nesting depth"):
            receiver.osc_packet(bundle(data))


class LoopbackTests(unittest.TestCase):
    def test_receiver_skips_empty_datagrams_and_counts_the_next_bundle(self):
        with subprocess.Popen(
            [sys.executable, "-B", str(EXAMPLE), "0", "2"],
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        ) as process:
            try:
                with selectors.DefaultSelector() as selector:
                    selector.register(process.stdout, selectors.EVENT_READ)
                    self.assertTrue(selector.select(timeout=3), "receiver did not announce its port")
                first = process.stdout.readline().decode("utf-8")
                self.assertRegex(first, r"^等待 TUIO 127\.0\.0\.1:\d+ …")
                port = int(first.split(":")[1].split()[0])
                with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sender:
                    sender.sendto(b"", ("127.0.0.1", port))
                    sender.sendto(VALID, ("127.0.0.1", port))
                out, _ = process.communicate(timeout=5)
                self.assertEqual(process.returncode, 0, out)
                self.assertEqual(out.decode("utf-8"), "共收到 1 個 bundle，最多同時 1 個 cursor\n")
            finally:
                if process.poll() is None:
                    process.kill()
                    process.wait(timeout=3)


if __name__ == "__main__":
    unittest.main()
