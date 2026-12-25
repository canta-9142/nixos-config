import io
import json
import os
import runpy
import socket
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import Mock, call, patch

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/ha-deploy.py"
NODES = {"cubiea5e": "cubie", "rock3b": "rock", "ryzen": "ryzen"}
REV = "a" * 40
SOURCE = f"git+file:///repo?rev={REV}"


class AutoRollout(unittest.TestCase):
    def setUp(self):
        self.cli = runpy.run_path(os.environ.get("HA_DEPLOY_TEST_SCRIPT", SCRIPT))[
            "main"
        ].__globals__
        self.stage_candidate = self.cli["stage_candidate"]
        self.candidates = {node: f"/candidate/{node}" for node in NODES}
        self.snapshot = {
            "quorum": True,
            "failures": False,
            "maintenance": False,
            "cib": "current-cib",
            "nodes": [
                {"name": node, "online": "true", "standby": "false", "unclean": "false"}
                for node in NODES
            ],
            "resources": [
                {
                    "id": "forgejo-drbd",
                    "role": "Promoted",
                    "active": "true",
                    "nodes": ["rock3b"],
                }
            ],
        }
        self.info = {
            node: {
                "current": f"/old/{node}",
                "booted": f"/old/{node}",
                "boot_id": node,
                "profile": f"/old/{node}",
                "inventory": {"health": {}},
                "stage": None,
                "update": None,
            }
            for node in NODES
        }
        self.cli.update(
            NODES=NODES,
            revision_source=Mock(return_value=(REV, SOURCE)),
            candidate_systems=Mock(return_value=self.candidates),
            observe=Mock(
                side_effect=lambda node, action="inspect": (
                    self.snapshot if action == "cluster" else self.info[node]
                )
            ),
            stage_candidate=Mock(side_effect=self.stage),
            preflight=Mock(),
            save=Mock(),
            apply=Mock(),
        )

    def stage(self, node, revision, source):
        self.assertEqual((revision, source), (REV, SOURCE))
        staged = self.info[node].copy()
        staged["stage"] = {
            "system": self.candidates[node],
            "revision": revision,
            "reboot_reasons": [],
            "review_reasons": [],
        }
        self.info[node] = staged
        return staged

    def run_auto(self, preview=False, allow_reboot=False):
        self.cli["auto"]("HEAD", preview, allow_reboot)

    def test_preview_does_not_stage_or_apply(self):
        self.run_auto(preview=True)
        self.cli["stage_candidate"].assert_not_called()
        self.cli["save"].assert_not_called()
        self.cli["apply"].assert_not_called()

    def test_unchanged_nodes_are_skipped(self):
        for node, info in self.info.items():
            info["current"] = info["booted"] = self.candidates[node]
        self.run_auto()
        self.cli["stage_candidate"].assert_not_called()
        self.cli["apply"].assert_not_called()

    def test_pin_revision_and_update_primary_last(self):
        original_apply = self.cli["apply"]
        original_apply.side_effect = lambda *_: self.assertEqual(
            self.cli["preflight"].call_count, 3
        )
        self.run_auto()
        self.cli["revision_source"].assert_called_once_with("HEAD")
        self.cli["candidate_systems"].assert_called_once_with(SOURCE)
        self.assertEqual(
            [call.args[0]["node"] for call in original_apply.call_args_list],
            ["cubiea5e", "ryzen", "rock3b"],
        )

    def test_review_blocks_the_entire_rollout(self):
        self.stage("rock3b", REV, SOURCE)["stage"]["review_reasons"] = ["drbd.conf"]
        with self.assertRaisesRegex(self.cli["Halt"], "approval required.*rock3b"):
            self.run_auto()
        self.cli["apply"].assert_not_called()

    def test_reboot_needs_explicit_permission(self):
        self.stage("rock3b", REV, SOURCE)["stage"]["reboot_reasons"] = ["kernel"]
        with self.assertRaisesRegex(self.cli["Halt"], "approval required.*rock3b"):
            self.run_auto()
        self.cli["apply"].assert_not_called()
        self.run_auto(allow_reboot=True)
        self.assertEqual(self.cli["apply"].call_args.args[0]["mode"], "reboot")

    def test_apply_failure_stops_and_reports_resume_id(self):
        def fail(plan, *_):
            plan["phase"] = "draining"
            raise self.cli["Halt"]("test evacuation failure")

        self.cli["apply"].side_effect = fail
        with self.assertRaisesRegex(
            self.cli["Halt"], r"cubiea5e:.*ha-ctl deploy resume [a-f0-9]{32}"
        ):
            self.run_auto()
        self.cli["apply"].assert_called_once()

    def run_cli(self, *args):
        environment = {
            "HA_DEPLOY_NODES": json.dumps(NODES),
            "HA_DEPLOY_HOST_KEY_ALIASES": "{}",
        }
        with (
            patch.dict(os.environ, environment),
            patch("sys.argv", ["ha-ctl", *args]),
            redirect_stdout(io.StringIO()) as output,
        ):
            self.cli["main"](Mock())
        return output.getvalue()

    def test_deploy_can_read_and_resume_an_existing_plan_with_both_flag_positions(self):
        update_id = "a" * 32
        node = "cubiea5e"
        plan = {"id": update_id, "node": node, "phase": "draining"}
        with tempfile.TemporaryDirectory() as directory:
            self.cli.update(HOME=Path(directory) / "ha-deploy", resume=Mock())
            self.cli["HOME"].mkdir()
            (self.cli["HOME"] / f"{update_id}.json").write_text(json.dumps(plan))
            output = self.run_cli("--lan", "deploy", "status", update_id)
            self.assertEqual(json.loads(output), {"plan": plan, "remote": self.info[node]})
            self.assertTrue(self.cli["USE_LAN"])

            # The compatibility wrapper inserts "deploy" before the original flags.
            self.run_cli("deploy", "--lan", "--sudo-password", "resume", update_id)
            self.cli["resume"].assert_called_once_with(plan)
            self.assertTrue(self.cli["USE_LAN"])
            self.assertTrue(self.cli["USE_SUDO_PASSWORD"])

    def test_cluster_status_falls_back_and_shows_degraded_cluster_and_replication(self):
        self.snapshot["quorum"] = False
        self.snapshot["nodes"][0]["online"] = "false"
        self.snapshot["nodes"][1]["standby"] = "true"
        self.snapshot["nodes"].pop()
        drbd = {
            "name": "forgejo",
            "role": "Primary",
            "devices": [{"disk-state": "UpToDate", "quorum": True}],
            "connections": [
                {
                    "name": "ryzen",
                    "connection-state": "Connected",
                    "peer_devices": [
                        {
                            "replication-state": "SyncSource",
                            "peer-disk-state": "Inconsistent",
                        }
                    ],
                }
            ],
        }
        self.cli["observe"].side_effect = [
            self.cli["Unreachable"]("SSH connection unavailable"),
            self.snapshot,
            self.cli["Unreachable"]("SSH connection unavailable"),
            [drbd],
            [],
        ]
        with tempfile.TemporaryDirectory() as directory:
            self.cli["HOME"] = Path(directory) / "ha-deploy"
            output = self.run_cli("--lan", "status")
            self.assertFalse(self.cli["HOME"].exists())
        self.assertEqual(
            self.cli["observe"].call_args_list,
            [
                call("cubiea5e", "cluster"),
                call("rock3b", "cluster"),
                call("cubiea5e", "drbd"),
                call("rock3b", "drbd"),
                call("ryzen", "drbd"),
            ],
        )
        for detail in (
            "Pacemaker (via rock3b)",
            "Quorum       no",
            "cubiea5e  offline",
            "rock3b  online, standby",
            "ryzen  unreported",
            "forgejo-drbd  Promoted  rock3b",
            "cubiea5e  unavailable",
            "UpToDate (quorum yes)",
            "Connected, SyncSource, Inconsistent",
            "ryzen  no Forgejo resource reported",
        ):
            self.assertIn(detail, output)

    def test_ssh_and_stage_use_the_selected_transport(self):
        self.cli["HOST_KEY_ALIASES"] = {"cubiea5e": "cubiea5e.home.arpa"}
        self.cli["sudo_agent_environment"] = Mock(return_value=None)
        self.cli["execute"] = Mock()
        node = "cubiea5e"
        self.stage(node, REV, SOURCE)
        for lan, host in ((False, "cubiea5e.home.arpa"), (True, NODES[node])):
            self.cli["USE_LAN"] = lan
            self.stage_candidate(node, REV, SOURCE)
            self.cli["execute"].assert_called_with(
                ["deploy", "--hostname", host, f"{SOURCE}#{node}-stage"]
            )
            self.assertEqual(self.cli["ssh_host"](node), host)
            self.assertEqual(
                self.cli["ssh_host"](node, mesh=True), "cubiea5e.home.arpa"
            )

    def test_stage_checks_key_auth_before_running_deploy(self):
        node = "cubiea5e"
        self.stage(node, REV, SOURCE)
        self.cli.update(
            HOST_KEY_ALIASES={},
            sudo_agent_environment=Mock(
                return_value={"HA_SUDO_AGENT_SOCK": "/test", "SSH_AUTH_SOCK": "/test"}
            ),
            execute=Mock(),
            ssh=Mock(side_effect=self.cli["Halt"]("authentication failed")),
        )
        with self.assertRaisesRegex(self.cli["Halt"], "authentication failed"):
            self.stage_candidate(node, REV, SOURCE)
        self.cli["execute"].assert_not_called()
        self.cli["ssh"].side_effect = None
        self.stage_candidate(node, REV, SOURCE)
        command = self.cli["execute"].call_args.args[0]
        self.assertIn(
            "ForwardAgent=$HA_SUDO_AGENT_SOCK", command[command.index("--ssh-opts") + 1]
        )
        self.assertEqual(command[command.index("--interactive-sudo") + 1], "false")
        self.assertEqual(
            self.cli["execute"].call_args.kwargs["env"]["SSH_AUTH_SOCK"], "/test"
        )

    def test_empty_login_agent_uses_the_sudo_socket_for_openssh(self):
        with (
            tempfile.TemporaryDirectory() as directory,
            socket.socket(socket.AF_UNIX) as agent,
        ):
            path = str(Path(directory) / "agent")
            agent.bind(path)
            for login, expected in (("", path), ("/login-agent", "/login-agent")):
                with patch.dict(
                    os.environ, HA_SUDO_AGENT_SOCK=path, SSH_AUTH_SOCK=login
                ):
                    env = self.cli["sudo_agent_environment"]()
                    self.assertEqual(env["SSH_AUTH_SOCK"], expected)
                    self.assertEqual(os.environ["SSH_AUTH_SOCK"], login)

    def test_default_key_is_loaded_once_and_kept_separate_from_login(self):
        with (
            tempfile.TemporaryDirectory() as directory,
            socket.socket(socket.AF_UNIX) as agent,
            patch.dict(os.environ, {"SSH_AUTH_SOCK": "/login-agent"}, clear=True),
        ):
            home = Path(directory)
            key = home / ".ssh/id_ed25519_ha_sudo"
            key.parent.mkdir()
            key.touch()
            path = str(home / "sudo-agent")
            agent.bind(path)
            resources = Mock()
            start = Mock(return_value=path)
            self.cli.update(SUDO_AGENT_RESOURCES=resources, start_sudo_agent=start)
            with patch.object(Path, "home", return_value=home):
                for _ in range(2):
                    env = self.cli["sudo_agent_environment"]()
                    self.assertEqual(env["HA_SUDO_AGENT_SOCK"], path)
                    self.assertEqual(env["SSH_AUTH_SOCK"], "/login-agent")
                self.cli["USE_SUDO_PASSWORD"] = True
                self.assertIsNone(self.cli["sudo_agent_environment"]())
            start.assert_called_once_with(resources, key)
            self.assertNotIn("HA_SUDO_AGENT_SOCK", os.environ)

    def test_start_disconnect_waits_for_the_same_update(self):
        node = "cubiea5e"
        info = self.stage(node, REV, SOURCE)
        plan = self.cli["build_plan"](node, info, self.snapshot)
        plan["phase"] = "starting"

        def start_then_disconnect(*_):
            info["update"] = {"id": plan["id"], "phase": "applying"}
            raise self.cli["Unreachable"]("Mesh dropped during start")

        self.cli.update(
            drain_confirmed=Mock(return_value=True),
            mutate=Mock(side_effect=start_then_disconnect),
            finish_live=Mock(side_effect=self.cli["Halt"]("trial reached")),
        )
        with self.assertRaisesRegex(self.cli["Halt"], "trial reached"):
            self.cli["resume"](plan)
        self.cli["mutate"].assert_called_once()
        self.assertEqual(plan["phase"], "updating")


if __name__ == "__main__":
    unittest.main()
