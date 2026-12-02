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
SNAPSHOT_WINDOW = 8.5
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


def next_fseq(value):
    return 1 if value == 0x7FFFFFFF else value + 1


def is_idle_periodic_snapshot(packets, index):
    """Accept empty snapshots only when the prior received bundle proves no touch change."""
    if index <= 0 or index >= len(packets):
        return False
    previous, packet = packets[index - 1], packets[index]
    if (not packet["source"] or packet["source"] != previous["source"]
            or packet["alive"] != [] or packet["sets"] or packet["fseq"] is None):
        return False
    if (previous["alive"] != [] or previous["sets"] or previous["fseq"] is None):
        return False
    return packet["fseq"] == next_fseq(previous["fseq"])


def has_repeated_idle_snapshots(packets):
    candidates = [packet for index, packet in enumerate(packets)
                  if is_idle_periodic_snapshot(packets, index)]
    for index, first in enumerate(candidates):
        for second in candidates[index + 1:]:
            gap = second["at"] - first["at"]
            # The calibration pattern is active at alternate one-second timer ticks.
            # A single dropped empty snapshot can therefore leave a four-second gap.
            if 1.7 <= gap <= 2.3 or 3.7 <= gap <= 4.3:
                return True
    return False


def stop_and_wait(process):
    cleanup_failure = None
    if process.poll() is None:
        try:
            os.killpg(process.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        try:
            process.wait(timeout=TERMINATE_TIMEOUT)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            except OSError as error:
                cleanup_failure = f"could not SIGKILL mtk-server process group: {error}"
            try:
                process.wait(timeout=KILL_WAIT_TIMEOUT)
            except subprocess.TimeoutExpired:
                timeout_failure = f"SIGKILL sent, but wait still timed out after {KILL_WAIT_TIMEOUT:.1f}s"
                cleanup_failure = f"{cleanup_failure}; {timeout_failure}" if cleanup_failure else timeout_failure
    return process.returncode, cleanup_failure


def run(binary, total_deadline=None):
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
            env=env, close_fds=True, start_new_session=True,
        )
        first_deadline = started + STARTUP_TIMEOUT
        if total_deadline is not None:
            first_deadline = min(first_deadline, total_deadline)
        while time.monotonic() < first_deadline and not packets:
            if process.poll() is not None:
                raise CheckFailure(f"mtk-server exited before the first TUIO packet (status {process.returncode})")
            try:
                data, peer = receiver.recvfrom(65535)
            except socket.timeout:
                continue
            require(peer[0] == "127.0.0.1", f"unexpected UDP peer {peer[0]}")
            packets.append(parse_bundle(data, time.monotonic()))
        require(bool(packets), f"no TUIO packet within {STARTUP_TIMEOUT:.1f}s; possible startup stall in hostname lookup or total deadline")

        first_at = packets[0]["at"]
        deadline = first_at + SNAPSHOT_WINDOW
        if total_deadline is not None:
            deadline = min(deadline, total_deadline)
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
        idle_snapshots = [p for i, p in enumerate(packets) if is_idle_periodic_snapshot(packets, i)]
        require(has_repeated_idle_snapshots(packets),
                "did not observe repeated fseq-contiguous empty-alive snapshots; "
                "ordinary 125 Hz frames and release packets do not satisfy this check")
    except Exception as error:
        failure = str(error)
    finally:
        cleanup_failure = None
        try:
            if process is not None:
                returncode, cleanup_failure = stop_and_wait(process)
        except Exception as error:
            cleanup_failure = f"mtk-server cleanup raised {type(error).__name__}: {error}"
        finally:
            receiver.close()
            log.seek(0)
            output = log.read().decode("utf-8", errors="replace")
            log.close()
        if cleanup_failure:
            failure = f"{failure}; {cleanup_failure}" if failure else cleanup_failure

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
