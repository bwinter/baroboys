#!/usr/bin/env python3
"""Local tests for the admin server's shutdown and restart triggers.

systemctl is mocked: these tests start no service and need no VM.
"""

import os
import sys
import unittest
from subprocess import CompletedProcess
from unittest.mock import patch

APP_DIR = os.path.abspath(
    os.path.join(os.path.dirname(__file__), "../../services/admin_server/src")
)
sys.path.insert(0, APP_DIR)

import admin_server


def shutdown_state(state):
    """What `systemctl is-active game-shutdown.service` returns for a state."""
    return CompletedProcess([], 0 if state == "active" else 3, stdout=f"{state}\n")


class ShutdownTriggerTests(unittest.TestCase):
    def setUp(self):
        self.client = admin_server.app.test_client()

    @patch("admin_server.subprocess.Popen")
    @patch("admin_server.subprocess.run", return_value=shutdown_state("inactive"))
    def test_shutdown_starts_when_none_is_running(self, run, popen):
        response = self.client.post("/api/trigger-shutdown")
        self.assertEqual(response.status_code, 200)
        popen.assert_called_once_with(
            ["sudo", "systemctl", "restart", "game-shutdown.service"]
        )

    @patch("admin_server.subprocess.Popen")
    @patch("admin_server.subprocess.run", return_value=shutdown_state("activating"))
    def test_second_trigger_leaves_running_shutdown_alone(self, run, popen):
        response = self.client.post("/api/trigger-shutdown")
        self.assertEqual(response.status_code, 200)
        self.assertIn("already in progress", response.json["status"])
        popen.assert_not_called()

    @patch("admin_server.subprocess.Popen")
    @patch("admin_server.subprocess.run", return_value=shutdown_state("inactive"))
    def test_game_restart_when_no_shutdown_is_running(self, run, popen):
        response = self.client.post("/api/restart-game")
        self.assertEqual(response.status_code, 200)
        popen.assert_called_once_with(
            ["sudo", "systemctl", "restart", "game-startup.service"]
        )

    @patch("admin_server.subprocess.Popen")
    @patch("admin_server.subprocess.run", return_value=shutdown_state("activating"))
    def test_game_restart_refused_during_shutdown(self, run, popen):
        response = self.client.post("/api/restart-game")
        self.assertEqual(response.status_code, 409)
        self.assertNotIn("time", response.json)
        popen.assert_not_called()


if __name__ == "__main__":
    unittest.main()
