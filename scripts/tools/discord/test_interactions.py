#!/usr/bin/env python3
"""Local smoke tests for the VM-control service.

These tests use a temporary signing key and mocked Compute Engine and Google
token responses. They do not contact Discord or GCP.
"""

import json
import os
import subprocess
import sys
import unittest
from unittest.mock import patch

from nacl.signing import SigningKey

APP_DIR = os.path.abspath(os.path.join(os.path.dirname(__file__), "../../../cloud_run/vm_control"))
sys.path.insert(0, APP_DIR)

signing_key = SigningKey.generate()
os.environ["DISCORD_PUBLIC_KEY"] = signing_key.verify_key.encode().hex()
os.environ["DISCORD_ALLOWED_LOCATIONS"] = "test-guild:test-channel"
os.environ["GCP_PROJECT"] = "test-project"
os.environ["TASK_SERVICE_ACCOUNT"] = "vm-control@test-project.iam.gserviceaccount.com"
os.environ["DISCORD_APPLICATION_ID"] = "test-application"
os.environ["VM_ADMIN_URL"] = "http://baroboys.duckdns.org:8080/"
os.environ["VM_CONTROL_OPERATOR_EMAILS"] = "operator@example.com"

from app import app

OPERATOR_CLAIMS = {"email": "operator@example.com", "email_verified": True}
BEARER = {"Authorization": "Bearer test-token"}


class DiscordInteractionTests(unittest.TestCase):
    def setUp(self):
        self.client = app.test_client()

    def post_interaction(self, payload, key=signing_key):
        body = json.dumps(payload, separators=(",", ":")).encode()
        timestamp = "1727123456"
        signature = key.sign(timestamp.encode() + body).signature.hex()
        return self.client.post(
            "/discord/interactions",
            data=body,
            content_type="application/json",
            headers={
                "X-Signature-Ed25519": signature,
                "X-Signature-Timestamp": timestamp,
            },
        )

    def test_rejects_unsigned_request(self):
        response = self.client.post("/discord/interactions", json={"type": 1})
        self.assertEqual(response.status_code, 401)

    def test_health(self):
        response = self.client.get("/health")
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json, {"status": "ok"})

    def test_handles_ping(self):
        response = self.post_interaction({"type": 1})
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json, {"type": 1})

    def test_help_response(self):
        response = self.post_interaction({
            "type": 2,
            "guild_id": "test-guild",
            "channel_id": "test-channel",
            "data": {"name": "help", "options": []},
        })
        self.assertEqual(response.status_code, 200)
        self.assertIn("/status", response.json["data"]["content"])
        self.assertIn("baroboys.duckdns.org", response.json["data"]["content"])

    def test_rejects_wrong_channel(self):
        response = self.post_interaction({
            "type": 2,
            "guild_id": "test-guild",
            "channel_id": "wrong-channel",
            "data": {"name": "help", "options": []},
        })
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json["data"]["flags"], 64)

    @patch("app.edit_original_response")
    @patch("app.enqueue_discord_task")
    def test_dispatch_thread_queues_the_task(self, enqueue_task, edit_response):
        import app as vm_control

        vm_control.run_discord_dispatch("https://svc", "start", "id-1", "token-1", "app-1")
        enqueue_task.assert_called_once_with("https://svc", "start", "id-1", "token-1", "app-1")
        edit_response.assert_not_called()

    @patch("app.edit_original_response")
    @patch("app.enqueue_discord_task", side_effect=RuntimeError("queue unavailable"))
    def test_dispatch_thread_tells_discord_when_queueing_fails(self, enqueue_task, edit_response):
        import app as vm_control

        vm_control.run_discord_dispatch("https://svc", "start", "id-1", "token-1", "app-1")
        edit_response.assert_called_once()
        self.assertEqual(edit_response.call_args.args[:2], ("app-1", "token-1"))
        self.assertIn("try again", edit_response.call_args.args[2])

    @patch("app.dispatch_discord_task")
    def test_status_is_deferred(self, enqueue_task):
        response = self.post_interaction({
            "type": 2,
            "id": "interaction-id",
            "token": "interaction-token",
            "application_id": "test-application",
            "guild_id": "test-guild",
            "channel_id": "test-channel",
            "data": {"name": "status", "options": []},
        })
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json, {"type": 5})
        enqueue_task.assert_called_once_with(
            "https://localhost", "status", "interaction-id", "interaction-token", "test-application"
        )

    @patch("app.edit_original_response")
    @patch("app.verify_task_request", return_value=True)
    @patch("app.compute_client")
    @patch("app.load_instances")
    @patch("app.configured_states")
    def test_status_worker_response(
        self, configured_states, load_instances, compute_client, verify_task, edit_response
    ):
        load_instances.return_value = {
            "valheim": {"instance": "valheim", "zone": "us-west1-b", "game_port": 2456}
        }
        compute_client.return_value = object()
        configured_states.return_value = {"valheim": {"state": "RUNNING"}}
        response = self.client.post("/discord/tasks", json={
            "command": "status",
            "interaction_token": "interaction-token",
            "application_id": "test-application",
        })
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json, {"status": "completed"})
        edit_response.assert_called_once()
        self.assertIn("Valheim", edit_response.call_args.args[2])
        self.assertIn("baroboys.duckdns.org:2456", edit_response.call_args.args[2])

    def run_status_task(self, states):
        """Run the /status worker against the given instance states; return its reply."""
        with patch("app.edit_original_response") as edit_response, \
                patch("app.verify_task_request", return_value=True), \
                patch("app.compute_client"), \
                patch("app.configured_states", return_value=states):
            response = self.client.post("/discord/tasks", json={
                "command": "status",
                "interaction_token": "interaction-token",
                "application_id": "test-application",
            })
        self.assertEqual(response.status_code, 200)
        return edit_response.call_args.args[2]

    def test_status_when_nothing_is_deployed(self):
        message = self.run_status_task({
            "valheim": {"state": "NOT_DEPLOYED"},
            "vrising": {"state": "NOT_DEPLOYED"},
        })
        self.assertIn("No game server is set up right now", message)
        self.assertIn("the server admin", message)

    def test_status_when_two_are_deployed(self):
        message = self.run_status_task({
            "valheim": {"state": "TERMINATED"},
            "vrising": {"state": "TERMINATED"},
        })
        self.assertIn("More than one game server", message)

    @patch("app.task_client")
    def test_enqueue_builds_the_cloud_task(self, task_client):
        import app as vm_control

        client = task_client.return_value
        client.queue_path.return_value = "projects/p/locations/l/queues/q"
        vm_control.enqueue_discord_task("https://svc", "status", "id-1", "token-1", "app-1")
        task = client.create_task.call_args.kwargs["task"]
        self.assertEqual(task["name"], "projects/p/locations/l/queues/q/tasks/discord-id-1")
        self.assertEqual(task["http_request"]["url"], "https://svc/discord/tasks")
        self.assertEqual(task["http_request"]["oidc_token"]["audience"], "https://svc")
        self.assertEqual(json.loads(task["http_request"]["body"])["command"], "status")

    @patch("app.edit_original_response")
    @patch("app.configured_states", return_value={"valheim": {"state": "NOT_DEPLOYED"}})
    @patch("app.compute_client")
    @patch("google.oauth2.id_token.verify_oauth2_token")
    def test_worker_accepts_the_task_service_account(
        self, verify, compute_client, states, edit_response
    ):
        verify.return_value = {
            "email": "vm-control@test-project.iam.gserviceaccount.com",
            "email_verified": True,
        }
        response = self.client.post("/discord/tasks", headers=BEARER, json={
            "command": "status",
            "interaction_token": "interaction-token",
            "application_id": "test-application",
        })
        self.assertEqual(response.status_code, 200)
        self.assertEqual(verify.call_args.kwargs["audience"], "https://localhost")
        self.assertIn("No game server is set up right now", edit_response.call_args.args[2])

    @patch("google.oauth2.id_token.verify_oauth2_token")
    def test_worker_rejects_another_identity(self, verify):
        verify.return_value = {"email": "someone@example.com", "email_verified": True}
        response = self.client.post("/discord/tasks", headers=BEARER, json={
            "command": "status",
            "interaction_token": "interaction-token",
            "application_id": "test-application",
        })
        self.assertEqual(response.status_code, 401)

    def test_unknown_path_is_not_found(self):
        response = self.client.get("/no-such-route")
        self.assertEqual(response.status_code, 404)
        self.assertEqual(response.json, {"error": "not_found"})


class ColdStartImportTests(unittest.TestCase):
    """Discord allows 3 seconds for the first reply to a command. A cold start
    must not pay for imports that answering does not need."""

    def test_importing_app_leaves_heavy_libraries_unloaded(self):
        code = (
            "import sys; sys.path.insert(0, sys.argv[1]); import app; "
            "heavy = ('grpc', 'requests', 'google.cloud.tasks_v2', 'google.api_core', "
            "'googleapiclient.discovery', 'google.auth.transport.requests'); "
            "print(','.join(name for name in heavy if name in sys.modules))"
        )
        result = subprocess.run(
            [sys.executable, "-c", code, APP_DIR], capture_output=True, text=True, check=True
        )
        self.assertEqual(result.stdout.strip(), "")


class ManualRouteAuthTests(unittest.TestCase):
    """The /v1 routes sit on a public service, so they check the caller themselves."""

    def setUp(self):
        self.client = app.test_client()

    @patch("app.compute_client")
    def test_status_without_token_is_rejected(self, compute_client):
        response = self.client.get("/v1/instances")
        self.assertEqual(response.status_code, 401)
        compute_client.assert_not_called()

    @patch("app.start_instance_result")
    def test_start_without_token_is_rejected(self, start):
        response = self.client.post("/v1/instances/valheim/start")
        self.assertEqual(response.status_code, 401)
        start.assert_not_called()

    @patch("app.start_instance_result")
    @patch("google.oauth2.id_token.verify_oauth2_token", side_effect=ValueError("bad token"))
    def test_start_with_invalid_token_is_rejected(self, verify, start):
        response = self.client.post("/v1/instances/valheim/start", headers=BEARER)
        self.assertEqual(response.status_code, 401)
        start.assert_not_called()

    @patch("app.start_instance_result")
    @patch("google.oauth2.id_token.verify_oauth2_token")
    def test_start_from_another_account_is_rejected(self, verify, start):
        verify.return_value = {"email": "stranger@example.com", "email_verified": True}
        response = self.client.post("/v1/instances/valheim/start", headers=BEARER)
        self.assertEqual(response.status_code, 401)
        start.assert_not_called()

    @patch("app.start_instance_result")
    @patch("google.oauth2.id_token.verify_oauth2_token")
    def test_start_with_unverified_email_is_rejected(self, verify, start):
        verify.return_value = {"email": "operator@example.com", "email_verified": False}
        response = self.client.post("/v1/instances/valheim/start", headers=BEARER)
        self.assertEqual(response.status_code, 401)
        start.assert_not_called()

    @patch("app.start_instance_result")
    @patch("google.oauth2.id_token.verify_oauth2_token", return_value=dict(OPERATOR_CLAIMS))
    def test_start_from_operator_is_accepted(self, verify, start):
        start.return_value = ({"instance": "valheim", "state": "starting"}, 202)
        response = self.client.post("/v1/instances/Valheim/start", headers=BEARER)
        self.assertEqual(response.status_code, 202)
        start.assert_called_once_with("valheim")
        self.assertEqual(verify.call_args.args[0], "test-token")
        self.assertEqual(
            verify.call_args.kwargs["audience"], "32555940559.apps.googleusercontent.com"
        )

    @patch("app.configured_states", return_value={"valheim": {"state": "TERMINATED"}})
    @patch("app.compute_client")
    @patch("google.oauth2.id_token.verify_oauth2_token", return_value=dict(OPERATOR_CLAIMS))
    def test_status_from_operator_is_accepted(self, verify, compute_client, states):
        response = self.client.get("/v1/instances", headers=BEARER)
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json["instances"]["valheim"]["state"], "TERMINATED")

    @patch("app.start_instance_result")
    @patch("google.oauth2.id_token.verify_oauth2_token", return_value=dict(OPERATOR_CLAIMS))
    def test_no_configured_operator_rejects_everyone(self, verify, start):
        with patch("app.OPERATOR_EMAILS", set()):
            response = self.client.post("/v1/instances/valheim/start", headers=BEARER)
        self.assertEqual(response.status_code, 401)
        start.assert_not_called()


if __name__ == "__main__":
    unittest.main()
