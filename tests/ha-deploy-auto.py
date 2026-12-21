import os
import runpy
import unittest
from pathlib import Path
from unittest.mock import Mock

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/ha-deploy.py"
NODES = {"cubiea5e": "cubie", "rock3b": "rock", "ryzen": "ryzen"}
REV = "a" * 40
SOURCE = f"git+file:///repo?rev={REV}"


class AutoRollout(unittest.TestCase):
    def setUp(self):
        self.cli = runpy.run_path(os.environ.get("HA_DEPLOY_TEST_SCRIPT", SCRIPT))[
            "main"
        ].__globals__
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
            self.cli["Halt"], r"cubiea5e:.*ha-deploy resume [a-f0-9]{32}"
        ):
            self.run_auto()
        self.cli["apply"].assert_called_once()


if __name__ == "__main__":
    unittest.main()
