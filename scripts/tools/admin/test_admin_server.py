#!/usr/bin/env python3
"""Local tests for the admin server's shutdown and restart triggers.

systemctl is mocked: these tests start no service and need no VM.
"""

import os
import sys
import tempfile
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


class JoinCodeTests(unittest.TestCase):
    """/api/join-code reads the crossplay join code out of the game log."""

    def setUp(self):
        self.client = admin_server.app.test_client()
        self.log_dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.log_dir.cleanup)
        patcher = patch("admin_server.LOG_DIR", self.log_dir.name)
        patcher.start()
        self.addCleanup(patcher.stop)

    def write_log(self, text):
        with open(os.path.join(self.log_dir.name, "game.log"), "w", encoding="utf-8") as f:
            f.write(text)

    def join_code(self):
        response = self.client.get("/api/join-code")
        self.assertEqual(response.status_code, 200)
        return response.json["join_code"]

    def test_latest_code_of_the_current_session(self):
        self.write_log(
            '🚀 Launching: ./valheim_server.x86_64 -crossplay\n'
            'Session "S" registered with join code 111111\n'
            '🚀 Launching: ./valheim_server.x86_64 -crossplay\n'
            'New session server "S" that has join code , now 0 player(s)\n'
            'Session "S" registered with join code 700517\n'
            'Player joined server "S" that has join code 700517, now 1 player(s)\n'
        )
        self.assertEqual(self.join_code(), "700517")

    def test_code_of_an_earlier_session_is_not_shown(self):
        self.write_log(
            '🚀 Launching: ./valheim_server.x86_64 -crossplay\n'
            'Session "S" registered with join code 111111\n'
            '🚀 Launching: ./valheim_server.x86_64 -crossplay\n'
            'Loading world\n'
        )
        self.assertIsNone(self.join_code())

    def test_log_without_a_code(self):
        self.write_log("DedicatedServer started\n")
        self.assertIsNone(self.join_code())

    def test_missing_log(self):
        self.assertIsNone(self.join_code())


if __name__ == "__main__":
    unittest.main()
