"""Exercise subprocess timeout logs and process-exit races without vendor tools."""

import concurrent.futures
import os
import signal
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

from tools.hardware_build.common import run_command, terminate_process_tree, tool_workers


class CommandTests(unittest.TestCase):
    def test_timeout_keeps_output_once_in_result_and_log(self):
        """Output read before a timeout must not be repeated when communicate resumes."""
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            log = root / "command.log"
            code, output, _ = run_command(
                [sys.executable, "-c", "import time; print('before timeout', flush=True); time.sleep(60)"],
                root, log, timeout_seconds=1,
            )
            self.assertEqual(code, 124)
            self.assertEqual(output.count("before timeout"), 1)
            self.assertIn("Command timed out", output)
            self.assertEqual(log.read_text(encoding="utf-8"), output)

    def test_interrupt_cancels_running_and_queued_tools(self):
        """The executor must signal the worker before joining it on interruption."""
        started = threading.Event()
        process = mock.Mock()

        def wait_for_cancel(timeout):
            """Simulate a command which stays busy until its timeout expires."""
            started.set()
            if timeout > 1:
                self.fail("Parallel workers need a short cancellation interval")
            raise subprocess.TimeoutExpired("bench", timeout)

        process.communicate.side_effect = wait_for_cancel
        with mock.patch("tools.hardware_build.common.subprocess.Popen", return_value=process), \
                mock.patch("tools.hardware_build.common.stop_process_tree") as stop:
            with self.assertRaises(KeyboardInterrupt), tool_workers(1) as workers:
                active = workers.submit(run_command, ["bench"], Path.cwd(), timeout_seconds=3)
                queued = workers.submit(run_command, ["later"], Path.cwd())
                self.assertTrue(started.wait(1))
                raise KeyboardInterrupt
            self.assertIsInstance(active.exception(), concurrent.futures.CancelledError)
            self.assertTrue(queued.cancelled())
            stop.assert_called_once_with(process)

    @unittest.skipIf(os.name == "nt", "POSIX process-group race")
    def test_workers_can_outlive_their_launcher(self):
        """Timeout cleanup must still signal the group after the launcher exits."""
        process = mock.Mock()
        process.poll.return_value = 0
        with mock.patch("tools.hardware_build.common.os.killpg", side_effect=ProcessLookupError) as kill:
            terminate_process_tree(process, force=True)
            kill.assert_called_once_with(process.pid, signal.SIGKILL)


if __name__ == "__main__":
    unittest.main()
