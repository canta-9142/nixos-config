import fcntl
import io
import json
import os
import runpy
import shlex
import socket
import subprocess
import tempfile
import threading
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest.mock import Mock, call, patch

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/ha-deploy.py"
AGENT_SCRIPT = Path(__file__).resolve().parents[1] / "scripts/ha-deploy-agent.py"
NODES = {"cubiea5e": "cubie", "rock3b": "rock", "ryzen": "ryzen"}
REV = "a" * 40
SOURCE = f"git+file:///repo?rev={REV}"


class AutoRollout(unittest.TestCase):
    def setUp(self):
        self.cli = runpy.run_path(os.environ.get("HA_DEPLOY_TEST_SCRIPT", SCRIPT))[
            "main"
        ].__globals__
        self.stage_candidate = self.cli["stage_candidate"]
        self.apply = self.cli["apply"]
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

    def run_auto(
        self,
        preview=False,
        allow_reboot=False,
        allow_review=False,
        review_reason=None,
    ):
        self.cli["auto"](
            "HEAD", preview, allow_reboot, allow_review, review_reason
        )

    def test_preview_does_not_stage_or_apply(self):
        with redirect_stdout(io.StringIO()) as output:
            self.run_auto(preview=True)
        self.assertIn("Preview complete. No changes applied.", output.getvalue())
        self.assertNotIn("Rollout succeeded", output.getvalue())
        self.cli["stage_candidate"].assert_not_called()
        self.cli["save"].assert_not_called()
        self.cli["apply"].assert_not_called()

    def test_unchanged_nodes_are_skipped(self):
        for node, info in self.info.items():
            info["current"] = info["booted"] = self.candidates[node]
        with redirect_stdout(io.StringIO()) as output:
            self.run_auto()
        self.assertIn("Rollout succeeded. All nodes are already current.", output.getvalue())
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
        with redirect_stderr(io.StringIO()) as errors, self.assertRaisesRegex(
            self.cli["Halt"],
            rf"approval required.*rock3b.*ha-ctl deploy auto --rev {REV} --allow-review",
        ):
            self.run_auto()
        self.assertIn("rock3b: approval required", errors.getvalue())
        self.assertIn("cubiea5e: not applied", errors.getvalue())
        self.cli["apply"].assert_not_called()

    def test_review_allows_rollout_with_allow_review_or_reason(self):
        for kwargs, expected_reason in (
            ({"allow_review": True}, "approved"),
            ({"review_reason": "checked forgejo changelog"}, "checked forgejo changelog"),
        ):
            with self.subTest(kwargs=kwargs):
                self.cli["apply"].reset_mock()
                self.stage("rock3b", REV, SOURCE)["stage"]["review_reasons"] = [
                    "forgejoVersion"
                ]
                with redirect_stdout(io.StringIO()) as output:
                    self.run_auto(**kwargs)
                self.assertEqual(
                    [
                        (call.args[0]["node"], call.args[2])
                        for call in self.cli["apply"].call_args_list
                    ],
                    [
                        ("cubiea5e", None),
                        ("ryzen", None),
                        ("rock3b", expected_reason),
                    ],
                )
                self.assertIn("rock3b: updated (live, reviewed)", output.getvalue())
                self.assertIn("cubiea5e: updated (live)", output.getvalue())

    def test_review_and_reboot_require_both_approvals(self):
        stage = self.stage("rock3b", REV, SOURCE)["stage"]
        stage["review_reasons"] = ["forgejoVersion"]
        stage["reboot_reasons"] = ["kernel"]
        with self.assertRaisesRegex(
            self.cli["Halt"],
            rf"approval required.*rock3b.*ha-ctl deploy auto --rev {REV} --allow-reboot --allow-review",
        ):
            self.run_auto(allow_review=True)
        self.cli["apply"].assert_not_called()
        with self.assertRaisesRegex(
            self.cli["Halt"],
            rf"approval required.*rock3b.*ha-ctl deploy auto --rev {REV} --allow-reboot --approve-rolling-review 'checked changelog'",
        ):
            self.run_auto(review_reason="checked changelog")
        self.cli["apply"].assert_not_called()
        with redirect_stdout(io.StringIO()) as output:
            self.run_auto(allow_reboot=True, allow_review=True)
        self.assertIn("rock3b: updated (reboot, reviewed)", output.getvalue())

    def test_empty_review_reason_is_rejected(self):
        with self.assertRaisesRegex(self.cli["Halt"], "must not be empty"):
            self.run_auto(review_reason="   ")
        self.cli["observe"].assert_not_called()
        self.cli["stage_candidate"].assert_not_called()

    def test_planned_failure_hint_preserves_review_flags(self):
        self.cli["apply"].side_effect = self.cli["Halt"]("preflight failed")
        with self.assertRaisesRegex(
            self.cli["Halt"],
            rf"Continue with ha-ctl deploy auto --rev {REV} --allow-review",
        ):
            self.run_auto(allow_review=True)
        with self.assertRaisesRegex(
            self.cli["Halt"],
            rf"Continue with ha-ctl deploy auto --rev {REV} --approve-rolling-review 'checked changelog'",
        ):
            self.run_auto(review_reason="checked changelog")

    def test_cli_parses_review_approval_flags_for_auto_and_apply(self):
        update_id = "a" * 32
        plan = {"id": update_id, "node": "rock3b", "phase": "planned", "mode": "review"}
        with tempfile.TemporaryDirectory() as directory:
            state_dir = Path(directory)
            self.cli.update(HOME=state_dir, auto=Mock(), apply=Mock())
            (state_dir / f"{update_id}.json").write_text(json.dumps(plan))
            self.run_cli("deploy", "auto", "--allow-review")
            self.cli["auto"].assert_called_once_with("HEAD", False, False, True, None)
            self.cli["auto"].reset_mock()
            self.run_cli(
                "deploy", "auto", "--approve-rolling-review", "checked changelog"
            )
            self.cli["auto"].assert_called_once_with(
                "HEAD", False, False, False, "checked changelog"
            )
            self.run_cli("deploy", "apply", update_id, "--allow-review")
            self.cli["apply"].assert_called_once_with(plan, False, "approved")
            self.cli["apply"].reset_mock()
            self.run_cli(
                "deploy", "apply", update_id, "--approve-rolling-review", "checked"
            )
            self.cli["apply"].assert_called_once_with(plan, False, "checked")

    def test_reboot_needs_explicit_permission(self):
        self.stage("rock3b", REV, SOURCE)["stage"]["reboot_reasons"] = ["kernel"]
        with self.assertRaisesRegex(self.cli["Halt"], "approval required.*rock3b"):
            self.run_auto()
        self.cli["apply"].assert_not_called()
        with redirect_stdout(io.StringIO()) as output:
            self.run_auto(allow_reboot=True)
        self.assertEqual(self.cli["apply"].call_args.args[0]["mode"], "reboot")
        self.assertIn("rock3b: updated (reboot)", output.getvalue())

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

    def test_partial_rollout_reports_completed_stopped_and_unapplied_nodes(self):
        self.cli["apply"].side_effect = [None, self.cli["Halt"]("preflight failed")]
        with redirect_stderr(io.StringIO()) as errors, self.assertRaisesRegex(
            self.cli["Halt"], "preflight failed"
        ):
            self.run_auto()
        summary = errors.getvalue()
        self.assertIn("Rollout stopped", summary)
        self.assertIn("cubiea5e: updated (live)", summary)
        self.assertIn("ryzen: stopped (phase: planned)", summary)
        self.assertIn("rock3b: not applied", summary)

    def test_lost_confirm_reply_resumes_same_update_and_rolls_out_next_nodes(self):
        members = {member["name"]: member for member in self.snapshot["nodes"]}
        confirmed = []

        def mutate(node, action, *args):
            if action == "standby":
                target, value = args
                members[target]["standby"] = "true" if value == "on" else "false"
            elif action == "start":
                self.info[node]["update"] = {
                    "id": args[0],
                    "phase": "awaiting-confirmation",
                }
            else:
                self.assertEqual(action, "confirm")
                update = self.info[node]["update"]
                self.assertEqual(update["id"], args[0])
                update["phase"] = "committed"
                confirmed.append(node)
                if len(confirmed) == 1:
                    raise self.cli["Unreachable"]("lost confirm reply")

        self.cli.update(
            apply=self.apply,
            mutate=mutate,
            drbd=Mock(return_value=True),
            drain_confirmed=Mock(return_value=True),
        )
        with (
            patch("time.sleep") as sleep,
            redirect_stdout(io.StringIO()) as output,
            redirect_stderr(io.StringIO()) as errors,
        ):
            self.run_auto()
        sleep.assert_called_once_with(5)
        self.assertEqual(confirmed, ["cubiea5e", "ryzen", "rock3b"])
        self.assertIn("SSH retry 1/3 succeeded", errors.getvalue())
        self.assertIn("Rollout succeeded", output.getvalue())
        for node in NODES:
            self.assertIn(f"{node}: draining cluster resources", output.getvalue())
            self.assertIn(f"{node}: activating live update", output.getvalue())
            self.assertIn(f"{node}: committing boot configuration", output.getvalue())
            self.assertIn(f"{node}: releasing standby", output.getvalue())
            self.assertIn(
                f"{node}: waiting for cluster resources and DRBD recovery",
                output.getvalue(),
            )
            self.assertIn(f"  {node}: updated (live)", output.getvalue())

    def test_persistent_disconnect_stops_after_three_retries_with_resume_id(self):
        self.cli.update(
            apply=self.apply,
            mutate=Mock(side_effect=self.cli["Unreachable"]("SSH unavailable")),
        )
        with patch("time.sleep") as sleep, self.assertRaises(self.cli["Halt"]) as error:
            self.run_auto()
        self.assertEqual(sleep.call_args_list, [call(5), call(10), call(20)])
        self.assertEqual(self.cli["mutate"].call_count, 4)
        plan = self.cli["save"].call_args.args[0]
        self.assertEqual(plan["phase"], "draining")
        self.assertIn("SSH unavailable after 3 retries", str(error.exception))
        self.assertIn(f"ha-ctl deploy resume {plan['id']}", str(error.exception))

    def test_resume_rechecks_cluster_after_disconnect(self):
        node = "cubiea5e"
        plan = self.cli["build_plan"](node, self.stage(node, REV, SOURCE), self.snapshot)
        plan["phase"] = "draining"
        self.snapshot["quorum"] = False
        self.cli["observe"].side_effect = [
            self.cli["Unreachable"]("SSH unavailable"),
            self.snapshot,
        ]
        with tempfile.TemporaryDirectory() as directory, patch("time.sleep") as sleep:
            self.cli["HOME"] = Path(directory)
            (Path(directory) / f"{plan['id']}.json").write_text(json.dumps(plan))
            with self.assertRaisesRegex(self.cli["Halt"], "quorum"):
                self.run_cli("deploy", "resume", plan["id"])
        sleep.assert_called_once_with(5)

    def test_rejoin_retries_cib_disconnect_and_reconciles_lost_standby_reply(self):
        node = "ryzen"
        info = self.stage(node, REV, SOURCE)
        plan = self.cli["build_plan"](node, info, self.snapshot)
        plan.update(phase="updating", mode="reboot")
        info["update"] = {"id": plan["id"], "phase": "committed"}
        target = next(item for item in self.snapshot["nodes"] if item["name"] == node)
        target["standby"] = "true"
        local_cib = Mock(
            side_effect=[
                self.cli["CIBUnavailable"]("local CIB unavailable"),
                self.snapshot,
                self.snapshot,
            ]
        )

        def observe(host, action="inspect"):
            if action == "inspect":
                return self.info[host]
            return local_cib() if host == node else self.snapshot

        def standby(*_):
            if self.cli["mutate"].call_count == 1:
                self.assertEqual(local_cib.call_count, 2)
                raise self.cli["CIBUnavailable"]("CIB disconnected during write")
            target["standby"] = "false"
            raise self.cli["Unreachable"]("SSH dropped after releasing standby")

        self.cli.update(
            observe=Mock(side_effect=observe),
            mutate=Mock(side_effect=standby),
            finish_boot=Mock(),
            drbd=Mock(return_value=True),
        )
        with (
            patch("time.sleep") as sleep,
            redirect_stdout(io.StringIO()) as output,
        ):
            self.cli["resume"](plan)
        self.assertEqual(plan["phase"], "done")
        self.assertEqual(
            output.getvalue().splitlines(),
            [
                f"{node}: releasing standby",
                f"{node}: waiting for cluster resources and DRBD recovery",
                f"{node}: {plan['id']} committed and rejoined",
            ],
        )
        self.assertEqual(sleep.call_args_list, [call(1), call(2), call(4)])
        self.cli["finish_boot"].assert_called_once_with(plan)
        self.assertEqual(
            self.cli["mutate"].call_args_list, [call(node, "standby", node, "off")] * 2
        )

    def test_rejoin_stops_if_cib_configuration_changes_while_waiting(self):
        node = "ryzen"
        info = self.stage(node, REV, SOURCE)
        plan = self.cli["build_plan"](node, info, self.snapshot)
        plan["phase"] = "rejoining"
        info["update"] = {"id": plan["id"], "phase": "committed"}
        target = next(item for item in self.snapshot["nodes"] if item["name"] == node)
        target["standby"] = "true"
        self.cli["mutate"] = Mock()
        self.cli["observe"].side_effect = [
            info,
            self.snapshot,
            self.cli["CIBUnavailable"]("local CIB unavailable"),
            self.snapshot | {"cib": "changed"},
        ]
        with patch("time.sleep") as sleep, self.assertRaisesRegex(
            self.cli["Halt"], "Cluster state changed before releasing standby"
        ):
            self.cli["resume"](plan)
        sleep.assert_called_once_with(1)
        self.cli["mutate"].assert_not_called()
        self.assertEqual(plan["phase"], "rejoining")

    def test_rejoin_reuses_drbd_and_defers_health_checks_until_local_cib_is_ready(self):
        node = "ryzen"
        info = self.stage(node, REV, SOURCE)
        info["inventory"]["health"] = {
            "forgejo-app": "http://192.168.11.240:3000/api/healthz",
            "blog-origin": "http://192.168.11.241:8082/",
        }
        info["update"] = {"id": "unused", "phase": "committed"}
        self.snapshot["resources"].extend(
            [
                {
                    "id": "forgejo-web",
                    "role": "Started",
                    "active": "true",
                    "nodes": ["rock3b"],
                },
                {
                    "id": "forgejo-vip",
                    "role": "Started",
                    "active": "true",
                    "nodes": ["rock3b"],
                },
                {
                    "id": "blog-vip",
                    "role": "Started",
                    "active": "true",
                    "nodes": ["cubiea5e"],
                },
            ]
        )
        plan = self.cli["build_plan"](node, info, self.snapshot)
        plan["phase"] = "rejoining"
        info["update"] = {"id": plan["id"], "phase": "committed"}
        target = next(item for item in self.snapshot["nodes"] if item["name"] == node)
        target["standby"] = "true"

        def drbd_state(role, peer_names):
            return [
                {
                    "name": "forgejo",
                    "role": role,
                    "devices": [{"disk-state": "UpToDate", "quorum": True}],
                    "connections": [
                        {
                            "name": peer,
                            "connection-state": "Connected",
                            "peer_devices": [
                                {
                                    "peer-disk-state": "Diskless"
                                    if peer == "ryzen"
                                    else "UpToDate",
                                    "replication-state": "Established",
                                }
                            ],
                        }
                        for peer in peer_names
                    ],
                }
            ]

        drbd_payloads = {
            "rock3b": drbd_state("Primary", ("cubiea5e", "ryzen")),
            "cubiea5e": drbd_state("Secondary", ("rock3b", "ryzen")),
        }
        local_cib = Mock(
            side_effect=[
                self.cli["CIBUnavailable"]("local CIB unavailable"),
                self.snapshot,
            ]
        )
        drbd_calls = []

        def observe(host, action="inspect"):
            if action == "inspect":
                return self.info[host]
            if action == "drbd":
                drbd_calls.append(host)
                return drbd_payloads[host]
            return local_cib() if host == node else self.snapshot

        def standby(*_):
            # Health checks only ran once after the local CIB became ready.
            self.assertEqual(sorted(drbd_calls), ["cubiea5e", "rock3b"])
            self.assertEqual(
                http.call_args_list,
                [
                    call(
                        "cubiea5e",
                        [
                            "http://192.168.11.240:3000/api/healthz",
                            "http://192.168.11.241:8082/",
                        ],
                    )
                ],
            )
            target["standby"] = "false"

        http = Mock(side_effect=lambda _peer, urls: set(urls))
        self.cli.update(
            observe=Mock(side_effect=observe),
            mutate=Mock(side_effect=standby),
            http=http,
        )
        with (
            patch("time.sleep") as sleep,
            redirect_stdout(io.StringIO()) as output,
        ):
            self.cli["resume"](plan)
        self.assertEqual(plan["phase"], "done")
        self.assertEqual(
            output.getvalue().splitlines(),
            [
                f"{node}: releasing standby",
                f"{node}: waiting for cluster resources and DRBD recovery",
                f"{node}: {plan['id']} committed and rejoined",
            ],
        )
        sleep.assert_called_once_with(1)
        # Rejoining inspects once for committed, then DRBD twice for release and twice for rejoined.
        inspect_calls = [
            entry
            for entry in self.cli["observe"].call_args_list
            if len(entry.args) == 1
        ]
        self.assertEqual(inspect_calls, [call(node)])
        self.assertEqual(
            sorted(drbd_calls), ["cubiea5e", "cubiea5e", "rock3b", "rock3b"]
        )
        self.assertEqual(http.call_count, 2)

    def test_resources_healthy_batches_http_and_falls_back_only_for_failed_urls(self):
        node = "cubiea5e"
        info = self.stage(node, REV, SOURCE)
        forgejo_url = "http://192.168.11.240:3000/api/healthz"
        blog_url = "http://192.168.11.241:8082/"
        info["inventory"]["health"] = {
            "forgejo-app": forgejo_url,
            "blog-origin": blog_url,
        }
        self.snapshot["resources"].extend(
            [
                {
                    "id": "forgejo-web",
                    "role": "Started",
                    "active": "true",
                    "nodes": ["rock3b"],
                },
                {
                    "id": "forgejo-vip",
                    "role": "Started",
                    "active": "true",
                    "nodes": ["rock3b"],
                },
                {
                    "id": "blog-vip",
                    "role": "Started",
                    "active": "true",
                    "nodes": ["ryzen"],
                },
            ]
        )
        plan = self.cli["build_plan"](node, info, self.snapshot)
        ssh_mock = Mock(side_effect=["0\n", "0\n"])
        self.cli.update(
            drbd=Mock(return_value=True),
            ssh=ssh_mock,
        )
        self.assertTrue(self.cli["resources_healthy"](plan, self.snapshot))
        self.assertEqual(ssh_mock.call_count, 2)
        first_call, second_call = ssh_mock.call_args_list
        self.assertEqual(first_call.args[0], "rock3b")
        self.assertEqual(first_call.args[-2:], (forgejo_url, blog_url))
        self.assertEqual(second_call.args[0], "ryzen")
        self.assertEqual(second_call.args[-1:], (blog_url,))

    def test_wait_for_backs_off_gradually_and_accepts_scalar_interval(self):
        attempts = iter([False, False, False, False, "ready"])
        with patch("time.sleep") as sleep:
            result = self.cli["wait_for"]("test", lambda: next(attempts), 60)
        self.assertEqual(result, "ready")
        self.assertEqual(
            sleep.call_args_list, [call(1), call(2), call(4), call(4)]
        )

        scalar_attempts = iter([False, False, "done"])
        with patch("time.sleep") as sleep:
            result = self.cli["wait_for"](
                "scalar", lambda: next(scalar_attempts), 60, interval=2
            )
        self.assertEqual(result, "done")
        self.assertEqual(sleep.call_args_list, [call(2), call(2)])

    def test_resources_healthy_and_drbd_all_run_checks_in_parallel(self):
        node = "ryzen"
        info = self.stage(node, REV, SOURCE)
        info["inventory"]["health"] = {
            "forgejo-app": "http://192.168.11.240:3000/api/healthz",
            "blog-origin": "http://192.168.11.241:8082/",
        }
        self.snapshot["resources"].extend(
            [
                {
                    "id": "forgejo-web",
                    "role": "Started",
                    "active": "true",
                    "nodes": ["rock3b"],
                },
                {
                    "id": "forgejo-vip",
                    "role": "Started",
                    "active": "true",
                    "nodes": ["rock3b"],
                },
                {
                    "id": "blog-vip",
                    "role": "Started",
                    "active": "true",
                    "nodes": ["cubiea5e"],
                },
            ]
        )
        plan = self.cli["build_plan"](node, info, self.snapshot)

        # resources_healthy should execute both DRBD checks and HTTP concurrently.
        three_way = threading.Barrier(3, timeout=2)

        def parallel_drbd(*_args, **_kwargs):
            three_way.wait()
            return True

        def parallel_http(_peer, urls):
            three_way.wait()
            return set(urls)

        self.cli.update(drbd=parallel_drbd, http=parallel_http)
        self.assertTrue(self.cli["resources_healthy"](plan, self.snapshot))

        # drbd_all should query both DRBD replicas concurrently.
        two_way = threading.Barrier(2, timeout=2)
        seen = []

        def parallel_drbd_pair(disk, **_kwargs):
            seen.append(disk)
            two_way.wait()
            return True

        self.cli["drbd"] = parallel_drbd_pair
        self.assertTrue(
            self.cli["drbd_all"](("rock3b", "cubiea5e"), synchronized=True)
        )
        self.assertEqual(sorted(seen), ["cubiea5e", "rock3b"])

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

    def test_state_lock_blocks_operations_but_allows_deploy_status(self):
        update_id = "a" * 32
        node = "rock3b"
        plan = {"id": update_id, "node": node, "phase": "draining"}
        with tempfile.TemporaryDirectory() as directory:
            state_dir = Path(directory)
            self.cli.update(HOME=state_dir, operate_node=Mock(), make_plan=Mock())
            (state_dir / f"{update_id}.json").write_text(json.dumps(plan))

            with (state_dir / "lock").open("a") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                for args in (("node", "standby", node), ("deploy", "plan", node)):
                    with self.subTest(args=args), self.assertRaisesRegex(
                        self.cli["Halt"],
                        "^Another deployment or node operation is running from this state directory$",
                    ):
                        self.run_cli(*args)

                output = self.run_cli("deploy", "status", update_id)
                self.assertEqual(
                    json.loads(output), {"plan": plan, "remote": self.info[node]}
                )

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
                [
                    "deploy",
                    "--skip-checks",
                    "--hostname",
                    host,
                    f"{SOURCE}#{node}-stage",
                ]
            )
            self.assertEqual(self.cli["ssh_host"](node), host)
            self.assertEqual(
                self.cli["ssh_host"](node, mesh=True), "cubiea5e.home.arpa"
            )

    def test_ssh_recognizes_pacemaker_disconnects_from_old_and_new_agents(self):
        self.cli["sudo_agent_environment"] = Mock(return_value=None)
        legacy_error = (
            "ha-deploy-agent: Command '('crm_mon', '--one-shot', '--output-as=xml')'"
            " returned non-zero exit status 102.\n"
        )
        with patch("subprocess.run") as run, redirect_stderr(io.StringIO()):
            run.return_value = subprocess.CompletedProcess([], 1, stderr=legacy_error)
            with self.assertRaises(self.cli["CIBUnavailable"]):
                self.cli["ssh"]("ryzen", "observe", cib=True)
            run.return_value = subprocess.CompletedProcess([], 102)
            with self.assertRaises(self.cli["CIBUnavailable"]):
                self.cli["mutate"]("ryzen", "standby", "ryzen", "off")
            self.assertIn("-tt", run.call_args.args[0])
            run.return_value = subprocess.CompletedProcess([], 1)
            with self.assertRaises(self.cli["Halt"]) as error:
                self.cli["mutate"]("ryzen", "standby", "ryzen", "off")
            self.assertNotIsInstance(error.exception, self.cli["CIBUnavailable"])

    def test_stage_checks_key_auth_before_running_deploy(self):
        node = "cubiea5e"
        self.stage(node, REV, SOURCE)
        self.cli.update(
            HOST_KEY_ALIASES={},
            sudo_agent_environment=Mock(
                return_value={
                    "HA_SUDO_AGENT_SOCK": "/sudo agent/socket",
                    "SSH_AUTH_SOCK": "/test",
                }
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
        self.assertIn("--skip-checks", command)
        self.assertIn(
            'ForwardAgent="/sudo agent/socket"',
            shlex.split(command[command.index("--ssh-opts") + 1]),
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
            secret_key = home / "secrets/ha_sudo_private_key"
            secret_key.parent.mkdir()
            secret_key.touch()
            legacy_key = home / ".ssh/id_ed25519_ha_sudo"
            legacy_key.parent.mkdir()
            legacy_key.touch()
            path = str(home / "sudo-agent")
            agent.bind(path)
            resources = Mock()
            start = Mock(return_value=path)
            self.cli.update(
                SUDO_AGENT_RESOURCES=resources,
                SUDO_KEY_PATH=secret_key,
                start_sudo_agent=start,
            )
            with patch.object(Path, "home", return_value=home):
                for _ in range(2):
                    env = self.cli["sudo_agent_environment"]()
                    self.assertEqual(env["HA_SUDO_AGENT_SOCK"], path)
                    self.assertEqual(env["SSH_AUTH_SOCK"], "/login-agent")
                self.cli["USE_SUDO_PASSWORD"] = True
                self.assertIsNone(self.cli["sudo_agent_environment"]())
            start.assert_called_once_with(resources, secret_key)
            self.assertNotIn("HA_SUDO_AGENT_SOCK", os.environ)

    def test_sudo_key_falls_back_to_ssh_dir_and_respects_override(self):
        with (
            tempfile.TemporaryDirectory() as directory,
            patch.dict(os.environ, {}, clear=True),
        ):
            home = Path(directory)
            missing_secret = home / "secrets/ha_sudo_private_key"
            legacy_key = home / ".ssh/id_ed25519_ha_sudo"
            legacy_key.parent.mkdir()
            legacy_key.touch()
            override_key = home / "custom-key"
            override_key.touch()
            self.cli.update(SUDO_KEY_PATH=missing_secret)
            with patch.object(Path, "home", return_value=home):
                self.assertEqual(self.cli["default_sudo_key"](), legacy_key)
                with patch.dict(os.environ, {"HA_SUDO_SSH_KEY": str(override_key)}):
                    self.assertEqual(self.cli["default_sudo_key"](), override_key)
                with (
                    patch.dict(
                        os.environ, {"HA_SUDO_SSH_KEY": str(home / "missing-key")}
                    ),
                    self.assertRaisesRegex(self.cli["Halt"], "HA_SUDO_SSH_KEY"),
                ):
                    self.cli["default_sudo_key"]()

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

    def test_start_request_lost_before_delivery_rechecks_evacuation(self):
        node = "cubiea5e"
        plan = self.cli["build_plan"](node, self.stage(node, REV, SOURCE), self.snapshot)
        self.cli.update(
            drain_confirmed=Mock(return_value=True),
            mutate=Mock(side_effect=[None, self.cli["Unreachable"]("lost start"), None]),
            finish_live=Mock(side_effect=self.cli["Halt"]("trial reached")),
        )
        with patch("time.sleep") as sleep, self.assertRaisesRegex(
            self.cli["Halt"], "trial reached"
        ):
            self.apply(plan, False, None)
        sleep.assert_called_once_with(5)
        standby, first, retry = self.cli["mutate"].call_args_list
        self.assertEqual(standby, call(min(NODES), "standby", node, "on"))
        self.assertEqual(first.args[:3], (node, "start", plan["id"]))
        self.assertEqual(retry, first)
        self.assertEqual(self.cli["drain_confirmed"].call_count, 3)


class NodeOperations(unittest.TestCase):
    run_cli = AutoRollout.run_cli

    def setUp(self):
        self.cli = runpy.run_path(os.environ.get("HA_DEPLOY_TEST_SCRIPT", SCRIPT))[
            "main"
        ].__globals__
        self.target = "rock3b"
        self.nodes = {
            node: {
                "name": node,
                "online": "true",
                "standby": "false",
                "unclean": "false",
            }
            for node in NODES
        }
        self.info = {
            node: {
                "node": node,
                "node_operations": True,
                "boot_id": "before-reboot",
                "current": f"/system/{node}",
                "booted": f"/system/{node}",
                "profile": f"/system/{node}",
                "inventory": {"health": {}},
                "update": None,
            }
            for node in NODES
        }
        self.service_node = self.target
        self.peer_link_ok = True
        directory = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.state = directory / f"node-{self.target}.json"
        self.cli.update(
            HOME=directory,
            observe=self.observe,
            mutate=Mock(side_effect=self.mutate),
            wait_for=self.wait_for,
        )

    def wait_for(self, description, check, _timeout):
        result = check()
        if not result:
            raise self.cli["Halt"](description)
        return result

    def observe(self, node, action="inspect"):
        if self.nodes[node]["online"] == "false":
            raise self.cli["Unreachable"](node)
        if action == "inspect":
            return self.info[node]
        if action == "cluster":
            return {
                "cib": "cib",
                "quorum": True,
                "maintenance": False,
                "failures": False,
                "nodes": list(self.nodes.values()),
                "resources": [
                    {
                        "id": "forgejo-drbd",
                        "active": "true",
                        "nodes": [self.service_node],
                    },
                    {"id": "service", "active": "true", "nodes": [self.service_node]},
                ],
            }
        self.assertEqual(action, "drbd")
        if self.nodes[node]["standby"] == "true":
            return []

        def disk_state(name):
            return "Diskless" if name == "ryzen" else "UpToDate"

        return [
            {
                "name": "forgejo",
                "devices": [{"disk-state": disk_state(node), "quorum": True}],
                "connections": [
                    {
                        "name": peer,
                        "connection-state": "Connected"
                        if self.peer_link_ok
                        else "Connecting",
                        "peer_devices": [
                            {
                                "peer-disk-state": disk_state(peer),
                                "replication-state": "Established",
                            }
                        ],
                    }
                    for peer in NODES.keys() - {node}
                    if self.nodes[peer]["standby"] == "false"
                ],
            }
        ]

    def mutate(self, host, action, *args):
        if action == "standby":
            node, value = args
            self.assertEqual(host, min(NODES) if value == "on" else node)
            self.nodes[node]["standby"] = "true" if value == "on" else "false"
            if value == "on":
                self.service_node = "cubiea5e"
            return
        self.assertEqual((host, action), (self.target, "node-power"))
        verb, boot_id, cib, system = args
        self.assertEqual(
            (boot_id, cib, system), ("before-reboot", "cib", "/system/rock3b")
        )
        if verb == "poweroff":
            self.nodes[host]["online"] = "false"
        else:
            self.info[host]["boot_id"] = "after-reboot"
        raise self.cli["Unreachable"](
            "SSH closed before the power request was acknowledged"
        )

    def test_standby_then_reboot_with_ssh_disconnect(self):
        self.assertIn("standby", self.run_cli("node", "standby", self.target))
        self.assertTrue(self.state.is_file())
        self.assertIn("online", self.run_cli("node", "reboot", self.target))
        self.assertFalse(self.state.exists())
        self.assertEqual(self.nodes[self.target]["standby"], "false")
        self.assertEqual(self.info[self.target]["boot_id"], "after-reboot")

    def test_shutdown_stays_in_standby_until_online(self):
        self.assertIn("left Pacemaker", self.run_cli("node", "shutdown", self.target))
        self.assertEqual(self.nodes[self.target]["standby"], "true")
        self.assertTrue(self.state.is_file())
        self.cli["mutate"].reset_mock()
        self.run_cli("node", "shutdown", self.target)
        self.cli["mutate"].assert_not_called()
        self.nodes[self.target]["online"] = "true"
        self.run_cli("node", "online", self.target)
        self.assertEqual(self.nodes[self.target]["standby"], "false")
        self.assertFalse(self.state.exists())

    def test_power_is_refused_if_surviving_drbd_peers_are_disconnected(self):
        def lose_link(*args):
            self.mutate(*args)
            self.peer_link_ok = False

        self.cli["mutate"].side_effect = lose_link
        with self.assertRaisesRegex(self.cli["Halt"], "remaining DRBD peers"):
            self.run_cli("node", "shutdown", self.target)
        self.cli["mutate"].assert_called_once_with(
            min(NODES), "standby", self.target, "on"
        )
        self.assertNotIn("power", json.loads(self.state.read_text()))

    def test_pending_deployment_blocks_standby(self):
        self.info["ryzen"]["update"] = {"id": "another-update", "phase": "applying"}
        with self.assertRaisesRegex(
            self.cli["Halt"], "outstanding deployment another-update"
        ):
            self.run_cli("node", "standby", self.target)
        self.cli["mutate"].assert_not_called()
        self.assertFalse(self.state.exists())

    def test_retry_after_reboot_does_not_send_second_reboot(self):
        self.run_cli("node", "standby", self.target)
        plan = json.loads(self.state.read_text())
        self.state.write_text(json.dumps({**plan, "power": "reboot"}))
        self.info[self.target]["boot_id"] = "after-reboot"
        self.cli["mutate"].reset_mock()
        self.run_cli("node", "reboot", self.target)
        self.cli["mutate"].assert_called_once_with(
            self.target, "standby", self.target, "off"
        )


class AgentPower(unittest.TestCase):
    def setUp(self):
        self.agent = runpy.run_path(
            os.environ.get("HA_DEPLOY_TEST_AGENT", AGENT_SCRIPT)
        )["main"].__globals__
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        boot_id = root / "boot_id"
        boot_id.write_text("old-boot\n")
        self.snapshot = {
            "cib": "cib",
            "quorum": True,
            "maintenance": False,
            "failures": False,
            "nodes": [
                {
                    "name": node,
                    "online": "true",
                    "unclean": "false",
                    "standby": "true" if node == "rock3b" else "false",
                }
                for node in NODES
            ],
            "resources": [],
        }
        self.votes = (
            "Quorum:           2\n"
            "Nodeid      Votes    Qdevice Name\n"
            "     1          1         NR rock3b (local)\n"
            "     2          1         NR cubiea5e\n"
            "     3          1         NR ryzen\n"
        )
        self.agent.update(
            BOOT_ID=boot_id,
            STATE=root / "update.json",
            cluster=Mock(return_value=self.snapshot),
            forgejo_drbd=Mock(return_value=[]),
            path_at=Mock(return_value="/system"),
            power_jobs=Mock(return_value=set()),
            run=Mock(
                side_effect=lambda *_args, **kwargs: (
                    self.votes if kwargs.get("capture") else None
                )
            ),
        )

    def power(self, action):
        with patch("os.uname", return_value=Mock(nodename="rock3b")):
            self.agent["node_power"](action, "old-boot", "cib", "/system", set(NODES))

    def test_power_checks_remaining_votes_and_executes_systemctl(self):
        self.power("poweroff")
        self.agent["run"].assert_has_calls(
            [
                call(
                    "env", "LC_ALL=C", "corosync-quorumtool", "-s", "-p", capture=True
                ),
                call("systemctl", "--no-block", "poweroff"),
            ]
        )

    def test_agent_rejects_inadequate_remaining_votes(self):
        self.votes = self.votes.replace("     2          1", "     2          0")
        with self.assertRaisesRegex(ValueError, "would lose quorum"):
            self.power("reboot")
        self.agent["run"].assert_called_once()

    def test_agent_refuses_power_while_a_resource_remains_active(self):
        self.snapshot["resources"].append({"active": "true", "nodes": ["rock3b"]})
        with self.assertRaisesRegex(ValueError, "Active resources remain"):
            self.power("reboot")
        self.agent["run"].assert_not_called()

    def test_agent_refuses_power_while_target_is_a_drbd_primary(self):
        self.agent["forgejo_drbd"].return_value = [{"role": "Primary"}]
        with self.assertRaisesRegex(ValueError, "holds the Forgejo DRBD Primary role"):
            self.power("poweroff")
        self.agent["run"].assert_not_called()

    def test_agent_refuses_standby_if_another_node_is_already_in_standby(self):
        with self.assertRaisesRegex(ValueError, "rock3b is unavailable"):
            self.agent["set_standby"]("ryzen", "on", set(NODES))
        self.agent["run"].assert_not_called()

    def test_agent_preserves_pacemaker_disconnect_exit_status(self):
        script = os.environ.get("HA_DEPLOY_TEST_AGENT", AGENT_SCRIPT)
        with patch("sys.argv", [str(script), "cluster"]), redirect_stderr(io.StringIO()):
            for command, expected_status in (("crm_mon", 102), ("systemctl", 1)):
                failure = subprocess.CalledProcessError(102, (command,))
                with (
                    self.subTest(command=command),
                    patch("subprocess.run", side_effect=failure),
                    self.assertRaises(SystemExit) as error,
                ):
                    runpy.run_path(script, run_name="__main__")
                self.assertEqual(error.exception.code, expected_status)


if __name__ == "__main__":
    unittest.main()
