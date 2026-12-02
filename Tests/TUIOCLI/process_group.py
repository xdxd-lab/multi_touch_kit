"""Bounded cleanup for subprocess groups whose leader may exit before descendants."""
import os
import signal
import subprocess
import time


def process_group_exists(pgid):
    try:
        os.killpg(pgid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def _wait_for_group_exit(pgid, timeout, interval=0.05):
    deadline = time.monotonic() + timeout
    while True:
        if not process_group_exists(pgid):
            return True
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return not process_group_exists(pgid)
        time.sleep(min(interval, remaining))


def cleanup_process_group(process, term_timeout=2.0, kill_timeout=2.0):
    """Terminate a session/process group and report leader or descendant wait failures."""
    pgid = process.pid
    if not process_group_exists(pgid):
        return []

    failures = []
    try:
        os.killpg(pgid, signal.SIGTERM)
    except ProcessLookupError:
        return failures
    except OSError as error:
        failures.append(f"could not TERM process group {pgid}: {error}")

    if process.poll() is None:
        try:
            process.wait(timeout=term_timeout)
        except subprocess.TimeoutExpired:
            pass
    if _wait_for_group_exit(pgid, term_timeout):
        return failures

    try:
        os.killpg(pgid, signal.SIGKILL)
    except ProcessLookupError:
        return failures
    except OSError as error:
        failures.append(f"could not KILL process group {pgid}: {error}")

    if process.poll() is None:
        try:
            process.wait(timeout=kill_timeout)
        except subprocess.TimeoutExpired:
            failures.append(f"SIGKILL sent to process group {pgid}, but leader wait timed out")
    if not _wait_for_group_exit(pgid, kill_timeout):
        failures.append(f"process group {pgid} remained after SIGKILL")
    return failures
