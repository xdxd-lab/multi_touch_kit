"""Synthetic process-group tests for early leader exit and bounded cleanup."""
import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

from process_group import cleanup_process_group, process_group_exists


class ProcessGroupCleanupTests(unittest.TestCase):
    def test_nonzero_build_keeps_status_log_and_descendant_cleanup_result(self):
        import run_cli_loopback
        from test_release_server import CheckFailure

        with tempfile.TemporaryDirectory(prefix="mtk-tuio-build-diagnostic-") as temporary:
            root = Path(temporary)
            ready = root / "child-ready"
            terminated = root / "child-terminated"
            child_code = "\n".join([
                "import signal, sys, time",
                "ready, terminated = sys.argv[1:]",
                "def stop(_sig, _frame):",
                "    with open(terminated, 'w', encoding='utf-8') as marker:",
                "        marker.write('term')",
                "    raise SystemExit(0)",
                "signal.signal(signal.SIGTERM, stop)",
                "with open(ready, 'w', encoding='utf-8') as marker:",
                "    marker.write('ready')",
                "time.sleep(30)",
            ])
            leader_code = "\n".join([
                "import os, subprocess, sys, time",
                "ready, terminated = sys.argv[1:3]",
                "subprocess.Popen([sys.executable, '-c', sys.argv[3], ready, terminated], close_fds=True)",
                "deadline = time.monotonic() + 2",
                "while time.monotonic() < deadline and not os.path.exists(ready):",
                "    time.sleep(0.01)",
                "print('synthetic compiler diagnostic: source rejected', flush=True)",
                "raise SystemExit(23 if os.path.exists(ready) else 24)",
            ])
            real_popen = subprocess.Popen
            process_ids = []

            def controlled_build(_command, **kwargs):
                process = real_popen(
                    [sys.executable, "-c", leader_code, str(ready), str(terminated), child_code],
                    **kwargs,
                )
                process_ids.append(process.pid)
                return process

            with mock.patch.object(run_cli_loopback.subprocess, "Popen", side_effect=controlled_build):
                with self.assertRaises(CheckFailure) as raised:
                    run_cli_loopback._build_release(root, time.monotonic() + 5)

            message = str(raised.exception)
            self.assertIn("release build failed with status 23", message)
            self.assertIn("synthetic compiler diagnostic: source rejected", message)
            self.assertIn("leader exited while its process group still had descendants", message)
            self.assertIn("surviving descendants terminated", message)
            self.assertNotIn("reaped", message)
            self.assertTrue(terminated.exists(), "SIGTERM did not reach surviving build child")
            self.assertEqual(len(process_ids), 1)
            self.assertFalse(process_group_exists(process_ids[0]), "build process group remained after cleanup")

    def test_cleanup_finds_child_after_leader_exits_first(self):
        with tempfile.TemporaryDirectory(prefix="mtk-tuio-group-") as temporary:
            root = Path(temporary)
            ready = root / "child-ready"
            terminated = root / "child-terminated"
            child_code = "\n".join([
                "import os, signal, sys, time",
                "ready, terminated = sys.argv[1:]",
                "def stop(_sig, _frame):",
                "    with open(terminated, 'w', encoding='utf-8') as marker:",
                "        marker.write('term')",
                "    raise SystemExit(0)",
                "signal.signal(signal.SIGTERM, stop)",
                "with open(ready, 'w', encoding='utf-8') as marker:",
                "    marker.write(str(os.getpid()))",
                "time.sleep(30)",
            ])
            leader_code = "\n".join([
                "import os, subprocess, sys, time",
                "ready, terminated = sys.argv[1:3]",
                "subprocess.Popen([sys.executable, '-c', sys.argv[3], ready, terminated], close_fds=True)",
                "deadline = time.monotonic() + 2",
                "while time.monotonic() < deadline and not os.path.exists(ready):",
                "    time.sleep(0.01)",
                "if not os.path.exists(ready):",
                "    raise SystemExit(4)",
            ])
            leader = subprocess.Popen(
                [sys.executable, "-c", leader_code, str(ready), str(terminated), child_code],
                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                close_fds=True, start_new_session=True,
            )
            try:
                self.assertEqual(leader.wait(timeout=3), 0)
                self.assertTrue(ready.exists(), "controlled child did not start")
                # Reproduces the harness gap: waiting the leader does not wait its child group.
                self.assertTrue(process_group_exists(leader.pid), "no surviving child group to exercise cleanup")
                from run_cli_loopback import CheckFailure, _check_build_group_after_leader_exit
                with self.assertRaisesRegex(CheckFailure, "leader exited while its process group"):
                    _check_build_group_after_leader_exit(leader)
                self.assertTrue(terminated.exists(), "SIGTERM did not reach surviving child")
                self.assertFalse(process_group_exists(leader.pid), "process group remained after cleanup")
            finally:
                if process_group_exists(leader.pid):
                    cleanup_process_group(leader, term_timeout=0.5, kill_timeout=1)


if __name__ == "__main__":
    unittest.main()
