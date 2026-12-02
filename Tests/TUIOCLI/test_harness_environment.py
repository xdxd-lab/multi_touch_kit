"""Synthetic regressions for environment passed to build and CLI subprocesses."""
import os
import subprocess
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch

import run_cli_loopback
import test_release_server


class FakeProcess:
    returncode = 0
    pid = 99999999

    def wait(self, timeout=None):
        return 0


class HarnessEnvironmentTests(unittest.TestCase):
    def test_polluted_parent_environment_is_sanitized_for_build_and_cli_children(self):
        calls = []

        def fake_popen(*args, **kwargs):
            calls.append((args, kwargs))
            return FakeProcess()

        with patch.dict(os.environ, {
            "MTK_TEST_SIMULATE_GRANT": "1",
            "MTK_CALIBRATION": "on",
        }):
            with patch.object(subprocess, "Popen", side_effect=fake_popen):
                with patch.object(run_cli_loopback, "process_group_exists", return_value=False):
                    deadline = time.monotonic() + 30
                    run_cli_loopback._build_release(Path("/private/tmp"), deadline)
                    with tempfile.TemporaryFile() as log:
                        test_release_server.launch_server("/fake/mtk-server", 12345, log)
            self.assertEqual(os.environ["MTK_TEST_SIMULATE_GRANT"], "1")

        self.assertEqual(len(calls), 2)
        for _args, kwargs in calls:
            child_env = kwargs["env"]
            self.assertNotIn("MTK_TEST_SIMULATE_GRANT", child_env)
            self.assertEqual(child_env["MTK_CALIBRATION"], "off")


if __name__ == "__main__":
    unittest.main()
