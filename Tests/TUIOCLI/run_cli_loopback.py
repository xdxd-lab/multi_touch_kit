#!/usr/bin/env python3
"""Bounded synthetic, release-build, and live CLI loopback verification."""
import argparse
import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

from harness_environment import child_environment
from process_group import cleanup_process_group, process_group_exists
from test_release_server import CheckFailure, run as run_release_cli
import test_harness_environment
import test_process_group_cleanup
import test_snapshot_predicate

BUILD_TIMEOUT = float(os.environ.get("MTK_TUIO_BUILD_TIMEOUT", "300"))
TOTAL_TIMEOUT = float(os.environ.get("MTK_TUIO_TEST_TOTAL_TIMEOUT", "600"))
BUILD_TERM_TIMEOUT = 2.0
BUILD_KILL_WAIT_TIMEOUT = 2.0


def _cleanup_build_group(process):
    return cleanup_process_group(process, BUILD_TERM_TIMEOUT, BUILD_KILL_WAIT_TIMEOUT)


def _check_build_group_after_leader_exit(process):
    if not process_group_exists(process.pid):
        return
    failures = _cleanup_build_group(process)
    cleanup = "; ".join(failures) if failures else "surviving descendants terminated; process group no longer exists"
    raise CheckFailure(f"release build leader exited while its process group still had descendants; {cleanup}")


def _run_synthetic_tests():
    suite = unittest.TestSuite([
        unittest.defaultTestLoader.loadTestsFromModule(test_snapshot_predicate),
        unittest.defaultTestLoader.loadTestsFromModule(test_harness_environment),
        unittest.defaultTestLoader.loadTestsFromModule(test_process_group_cleanup),
    ])
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    return result.wasSuccessful()


def _build_release(root, deadline):
    remaining = deadline - time.monotonic()
    timeout = min(BUILD_TIMEOUT, remaining)
    if timeout <= 0:
        raise CheckFailure("overall test deadline expired before release build")
    command = ["swift", "build", "-c", "release", "--product", "mtk-server", "--disable-sandbox"]
    with tempfile.TemporaryFile() as log:
        process = subprocess.Popen(command, cwd=root, env=child_environment(), stdin=subprocess.DEVNULL,
                                   stdout=log, stderr=subprocess.STDOUT, close_fds=True,
                                   start_new_session=True)
        try:
            process.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            failures = _cleanup_build_group(process)
            log.seek(0)
            output = log.read().decode("utf-8", errors="replace")[-4000:]
            details = "; ".join(failures) if failures else "process group no longer exists after cleanup"
            raise CheckFailure(f"release build exceeded {timeout:.1f}s; {details}\n{output}")
        try:
            _check_build_group_after_leader_exit(process)
        except CheckFailure as cleanup_error:
            if process.returncode == 0:
                raise
            log.seek(0)
            output = log.read().decode("utf-8", errors="replace")[-4000:]
            raise CheckFailure(
                f"release build failed with status {process.returncode}; {cleanup_error}\n{output}"
            ) from cleanup_error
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
    if not _run_synthetic_tests():
        return 1
    try:
        _build_release(root, deadline)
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
