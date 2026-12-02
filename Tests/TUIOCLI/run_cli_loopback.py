#!/usr/bin/env python3
"""Bounded synthetic, release-build, and live CLI loopback verification."""
import argparse
import os
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

from test_release_server import CheckFailure, run as run_release_cli
import test_snapshot_predicate

BUILD_TIMEOUT = float(os.environ.get("MTK_TUIO_BUILD_TIMEOUT", "300"))
TOTAL_TIMEOUT = float(os.environ.get("MTK_TUIO_TEST_TOTAL_TIMEOUT", "600"))
BUILD_TERM_TIMEOUT = 2.0
BUILD_KILL_WAIT_TIMEOUT = 2.0


def _kill_group_and_wait(process):
    failures = []
    pgid = process.pid
    try:
        os.killpg(pgid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    except OSError as error:
        failures.append(f"could not TERM build process group {pgid}: {error}")
    try:
        process.wait(timeout=BUILD_TERM_TIMEOUT)
    except subprocess.TimeoutExpired:
        pass
    try:
        # Also kill descendants if the swift build leader exited but a child remained.
        os.killpg(pgid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    except OSError as error:
        failures.append(f"could not KILL build process group {pgid}: {error}")
    try:
        process.wait(timeout=BUILD_KILL_WAIT_TIMEOUT)
    except subprocess.TimeoutExpired:
        failures.append(f"SIGKILL sent to build group {pgid}, but wait timed out")

    group_deadline = time.monotonic() + BUILD_KILL_WAIT_TIMEOUT
    while time.monotonic() < group_deadline:
        try:
            os.killpg(pgid, 0)
        except ProcessLookupError:
            break
        except OSError:
            break
        time.sleep(0.05)
    else:
        failures.append(f"build process group {pgid} remained after SIGKILL")
    return failures


def _run_synthetic_tests():
    suite = unittest.defaultTestLoader.loadTestsFromModule(test_snapshot_predicate)
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    return result.wasSuccessful()


def _build_release(root, env, deadline):
    remaining = deadline - time.monotonic()
    timeout = min(BUILD_TIMEOUT, remaining)
    if timeout <= 0:
        raise CheckFailure("overall test deadline expired before release build")
    command = ["swift", "build", "-c", "release", "--product", "mtk-server", "--disable-sandbox"]
    with tempfile.TemporaryFile() as log:
        process = subprocess.Popen(command, cwd=root, env=env, stdin=subprocess.DEVNULL,
                                   stdout=log, stderr=subprocess.STDOUT, close_fds=True,
                                   start_new_session=True)
        try:
            process.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            failures = _kill_group_and_wait(process)
            log.seek(0)
            output = log.read().decode("utf-8", errors="replace")[-4000:]
            details = "; ".join(failures) if failures else "process group killed and reaped"
            raise CheckFailure(f"release build exceeded {timeout:.1f}s; {details}\n{output}")
        if process.returncode != 0:
            log.seek(0)
            output = log.read().decode("utf-8", errors="replace")[-4000:]
            raise CheckFailure(f"release build failed with status {process.returncode}\n{output}")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", required=True)
    args = parser.parse_args()
    root = Path(args.root).resolve()
    started = time.monotonic()
    deadline = started + TOTAL_TIMEOUT
    env = os.environ.copy()
    env["MTK_CALIBRATION"] = "off"

    if not _run_synthetic_tests():
        return 1
    try:
        _build_release(root, env, deadline)
        binary = root / ".build/release/mtk-server"
        status = run_release_cli(str(binary), total_deadline=deadline)
    except CheckFailure as error:
        print(f"FAIL: {error}", file=sys.stderr)
        return 1
    if status != 0:
        return status
    print(f"PASS: total test time {time.monotonic() - started:.1f}s (limit {TOTAL_TIMEOUT:.1f}s)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
