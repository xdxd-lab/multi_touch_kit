#!/usr/bin/env python3
"""Exercise the release mtk-server CLI and its periodic TUIO snapshots on loopback only."""
import argparse
import os
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time

STARTUP_TIMEOUT = 3.0
SNAPSHOT_WINDOW = 3.3
TERMINATE_TIMEOUT = 2.0
KILL_WAIT_TIMEOUT = 2.0


class CheckFailure(Exception):
    pass


def require(condition, message):
    if not condition:
        raise CheckFailure(message)


def read_osc_string(message, offset):
    end = message.find(b"\0", offset)
    if end < 0:
        raise CheckFailure("OSC string is missing NUL terminator")
    value = message[offset:end].decode("utf-8")
    return value, (end + 4) & ~3


def parse_message(message):
    address, offset = read_osc_string(message, 0)
    tags, offset = read_osc_string(message, offset)
    if not tags.startswith(","):
        raise CheckFailure("invalid OSC type tags")
    args = []
    for tag in tags[1:]:
        if tag == "s":
            value, offset = read_osc_string(message, offset)
        elif tag == "i":
            value = struct.unpack_from(">i", message, offset)[0]
            offset += 4
        elif tag == "f":
            value = struct.unpack_from(">f", message, offset)[0]
            offset += 4
        else:
            raise CheckFailure(f"unsupported OSC argument type {tag!r}")
        args.append(value)
    return address, args


def parse_bundle(data, arrived_at):
    require(data.startswith(b"#bundle\0") and len(data) >= 16, "received a non-OSC-bundle datagram")
    offset = 16
    commands = set()
    source = None
    alive = None
    sets = []
    fseq = None
    while offset < len(data):
        if offset + 4 > len(data):
            raise CheckFailure("truncated OSC element length")
        size = struct.unpack_from(">I", data, offset)[0]
        offset += 4
        if size == 0 or offset + size > len(data):
            raise CheckFailure("invalid OSC bundle element size")
        address, args = parse_message(data[offset:offset + size])
        offset += size
        if address != "/tuio/2Dcur" or not args:
            continue
        command = args[0]
        commands.add(command)
        if command == "source" and len(args) >= 2:
            source = args[1]
        elif command == "alive":
            alive = args[1:]
        elif command == "set" and len(args) >= 7:
            sets.append(args[1:])
        elif command == "fseq" and len(args) >= 2:
            fseq = args[1]
    return {"at": arrived_at, "commands": commands, "source": source,
            "alive": alive, "sets": sets, "fseq": fseq}


def is_idle_periodic_snapshot(packets, index, first_at):
    packet = packets[index]
    if packet["source"] is None or packet["alive"] != [] or packet["sets"] or packet["fseq"] is None:
        return False
    offset = packet["at"] - first_at
    nearest_second = round(offset)
    if nearest_second < 1 or abs(offset - nearest_second) > 0.15:
        return False
    if index == 0 or index + 1 == len(packets):
        return False
    previous, following = packets[index - 1], packets[index + 1]
    # Calibration simulation emits ordinary frames every 8 ms only while a contact is present.
    # An idle timer packet is isolated between touch transitions, with both gaps well above 125 Hz.
    if packet["at"] - previous["at"] <= 0.04 or following["at"] - packet["at"] <= 0.04:
        return False
    return previous["alive"] == [] and previous["sets"] == []


def stop_and_wait(process):
    if process.poll() is None:
        process.send_signal(signal.SIGTERM)
        try:
            process.wait(timeout=TERMINATE_TIMEOUT)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait(timeout=KILL_WAIT_TIMEOUT)
    return process.returncode


def run(binary):
    require(os.path.isfile(binary) and os.access(binary, os.X_OK), f"not an executable: {binary}")
    receiver = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    receiver.bind(("127.0.0.1", 0))
    receiver.settimeout(0.1)
    port = receiver.getsockname()[1]
    env = os.environ.copy()
    env["MTK_CALIBRATION"] = "off"
    log = tempfile.TemporaryFile()
    process = None
    packets = []
    failure = None
    returncode = None
    try:
        started = time.monotonic()
        process = subprocess.Popen(
            [binary, "--simulate-pattern", "calibration", "--no-udp", "--no-ws",
             "--tuio", f"127.0.0.1:{port}"],
            stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT,
            env=env, close_fds=True,
        )
        first_deadline = started + STARTUP_TIMEOUT
        while time.monotonic() < first_deadline and not packets:
            if process.poll() is not None:
                raise CheckFailure(f"mtk-server exited before the first TUIO packet (status {process.returncode})")
            try:
                data, peer = receiver.recvfrom(65535)
            except socket.timeout:
                continue
            require(peer[0] == "127.0.0.1", f"unexpected UDP peer {peer[0]}")
            packets.append(parse_bundle(data, time.monotonic()))
        require(bool(packets), f"no TUIO packet within {STARTUP_TIMEOUT:.1f}s; possible startup stall in hostname lookup")

        first_at = packets[0]["at"]
        deadline = first_at + SNAPSHOT_WINDOW
        while time.monotonic() < deadline:
            if process.poll() is not None:
                raise CheckFailure(f"mtk-server exited during capture (status {process.returncode})")
            try:
                data, peer = receiver.recvfrom(65535)
            except socket.timeout:
                continue
            require(peer[0] == "127.0.0.1", f"unexpected UDP peer {peer[0]}")
            packets.append(parse_bundle(data, time.monotonic()))

        required = {"source", "alive", "set", "fseq"}
        complete = [p for p in packets if required.issubset(p["commands"]) and p["source"] and p["sets"]]
        require(bool(complete), "no CLI bundle contained source/alive/set/fseq together")
        require(complete[0]["source"].startswith("MultiTouchKit@"),
                f"unexpected TUIO source name {complete[0]['source']!r}")
        idle_snapshots = [p for i, p in enumerate(packets) if is_idle_periodic_snapshot(packets, i, first_at)]
        pairs = [(a, b) for i, a in enumerate(idle_snapshots) for b in idle_snapshots[i + 1:]
                 if 1.7 <= b["at"] - a["at"] <= 2.3]
        require(bool(pairs),
                "did not observe two empty-alive snapshots about 2 seconds apart in touch-idle gaps; "
                "ordinary 125 Hz frames do not satisfy the isolation checks")
    except Exception as error:
        failure = str(error)
    finally:
        if process is not None:
            returncode = stop_and_wait(process)
        receiver.close()
        log.seek(0)
        output = log.read().decode("utf-8", errors="replace")
        log.close()

    if failure is None and (returncode != 0 or "已停止" not in output):
        failure = f"SIGTERM did not produce normal server shutdown (status={returncode})"
    if failure:
        print(f"FAIL: {failure}", file=sys.stderr)
        if output:
            print("--- mtk-server output ---", file=sys.stderr)
            print(output[-4000:], file=sys.stderr)
        return 1

    quiet = [round(p["at"] - packets[0]["at"], 3) for p in idle_snapshots]
    print(f"PASS: release mtk-server CLI; {len(packets)} loopback TUIO bundles")
    print(f"PASS: source/alive/set/fseq and source {complete[0]['source']}")
    print(f"PASS: isolated empty-alive periodic snapshots at +{quiet}s (no ordinary 125 Hz frames)")
    print("PASS: SIGTERM graceful exit, status 0")
    return 0


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--binary", required=True)
    args = parser.parse_args()
    return run(os.path.abspath(args.binary))


if __name__ == "__main__":
    raise SystemExit(main())
