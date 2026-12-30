import argparse
import fcntl
import hashlib
import json
import os
import re
import subprocess
import sys
import time
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path("/var/lib/ha-deploy")
STATE = ROOT / "update.json"
PROFILE = Path("/nix/var/nix/profiles/system")
STAGE = Path("/nix/var/nix/profiles/ha-stage")
CURRENT = Path("/run/current-system")
BOOTED = Path("/run/booted-system")
BOOT_ID = Path("/proc/sys/kernel/random/boot_id")
CONFIG = Path("etc/ha-deploy.json")
CRM_EX_DISCONNECT = 102
BOOT_FILES = ("kernel", "initrd", "kernel-params", "kernel-modules")
HA_FILES = (
    "corosync/corosync.conf",
    "drbd.conf",
    "pacemaker/forgejo.xml",
    "pacemaker/blog.xml",
    "pacemaker/grafana.xml",
    "pacemaker/nix-cache.xml",
    "pacemaker/prometheus.xml",
)
PENDING = (
    "prepared",
    "applying",
    "awaiting-confirmation",
    "committing",
    "rolling-back",
    "registering-boot",
    "awaiting-reboot",
    "failed",
)


def run(*args, timeout=15, capture=False):
    return subprocess.run(
        args,
        timeout=timeout,
        check=True,
        text=True,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE if capture else None,
    ).stdout


def read(path):
    return json.loads(path.read_text())


def save(state, phase, **fields):
    state.update(fields, phase=phase)
    temp = STATE.with_suffix(".tmp")
    with temp.open("w") as stream:
        json.dump(state, stream)
        stream.flush()
        os.fsync(stream.fileno())
    temp.replace(STATE)
    directory = os.open(ROOT, os.O_DIRECTORY)
    try:
        os.fsync(directory)
    finally:
        os.close(directory)


def path_at(path):
    return str(path.resolve(strict=True))


def fingerprint(path):
    if not path.exists():
        return None
    if path.is_symlink() or path.is_dir():
        return path_at(path)
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def read_stage():
    record = read(STAGE / "manifest.json")
    raw_path = record["system"]
    if not re.fullmatch(r"/nix/store/[a-z0-9]{32}-[^/]+", raw_path):
        raise ValueError("Invalid staged system path")
    system = Path(raw_path).resolve(strict=True)
    if (
        str(system) != raw_path
        or not (system / "bin/switch-to-configuration").is_file()
    ):
        raise ValueError("Staged object is not a NixOS system")
    if record["node"] != os.uname().nodename:
        raise ValueError("Staged system is for a different node")
    return record


def inspect():
    current = Path(path_at(CURRENT))
    result = {
        "node": os.uname().nodename,
        "current": str(current),
        "booted": path_at(BOOTED),
        "boot_id": BOOT_ID.read_text().strip(),
        "profile": path_at(PROFILE),
        "node_operations": True,
        "inventory": read(current / CONFIG),
        "update": read(STATE) if STATE.exists() else None,
        "stage": None,
    }
    if STAGE.exists():
        stage = read_stage()
        candidate = Path(stage["system"])
        stage["reboot_reasons"] = [
            name
            for name in BOOT_FILES
            if fingerprint(BOOTED / name) != fingerprint(candidate / name)
        ]
        stage["review_reasons"] = [
            name
            for name in HA_FILES
            if fingerprint(current / "etc" / name)
            != fingerprint(candidate / "etc" / name)
        ]
        candidate_config = read(candidate / CONFIG)
        for key in ("sbd", "forgejoVersion", "nodes", "forgejoVip", "health"):
            if result["inventory"][key] != candidate_config[key]:
                stage["review_reasons"].append(key)
        result["stage"] = stage
    return result


def cluster():
    xml = ET.fromstring(run("crm_mon", "--one-shot", "--output-as=xml", capture=True))
    config = run("cibadmin", "--query", "--scope", "configuration", capture=True)
    root = ET.fromstring(config)
    if root.tag != "configuration":
        raise ValueError("Expected the configuration section of the CIB")
    # Standby is checked separately as a live node state.
    for attributes in root.findall("./nodes/node/instance_attributes"):
        for pair in list(attributes):
            if pair.tag == "nvpair" and pair.get("name") == "standby":
                attributes.remove(pair)
    for node in root.findall("./nodes/node"):
        for attributes in node.findall("instance_attributes"):
            if not list(attributes):
                node.remove(attributes)
    root_text = ET.canonicalize(ET.tostring(root, encoding="unicode"), strip_text=True)
    return {
        "cib": hashlib.sha256(root_text.encode()).hexdigest(),
        "quorum": xml.find("./summary/current_dc").get("with_quorum") == "true",
        "maintenance": any(
            pair.get("name") in ("maintenance-mode", "stop-all-resources")
            and pair.get("value", "").lower() in ("true", "on", "yes", "1")
            for pair in root.findall("./crm_config/cluster_property_set/nvpair")
        ),
        "nodes": [node.attrib for node in xml.findall("./nodes/node")],
        "resources": [
            {
                **item.attrib,
                "nodes": [node.get("name") for node in item.findall("node")],
            }
            for item in xml.findall("./resources//resource")
        ],
        "failures": bool(xml.findall("./failures/failure")),
    }


def check_member(state, standby=None):
    if (
        state.get("online") != "true"
        or state.get("unclean") != "false"
        or any(
            state.get(flag) == "true" for flag in ("maintenance", "pending", "shutdown")
        )
        or (standby is not None and state.get("standby") != standby)
    ):
        raise ValueError(f"{state['name']} is unavailable for this operation")


def check_members(snapshot, known):
    nodes = {item["name"]: item for item in snapshot["nodes"]}
    if (
        set(nodes) != known
        or not snapshot["quorum"]
        or snapshot["maintenance"]
        or snapshot["failures"]
    ):
        raise ValueError("Cluster membership, quorum, or resource health failed")
    return nodes


def power_jobs():
    jobs = run(
        "systemctl", "list-jobs", "--no-legend", "--plain", "--no-pager", capture=True
    )
    units = {
        fields[1] for line in jobs.splitlines() if len(fields := line.split()) >= 2
    }
    return units & {"reboot.target", "poweroff.target", "halt.target", "kexec.target"}


def set_standby(node, value, known):
    if node not in known or value not in ("on", "off"):
        raise ValueError("Unknown cluster node or standby value")
    if value == "on":
        for name, state in check_members(cluster(), known).items():
            check_member(state, standby=None if name == node else "false")
    elif node == os.uname().nodename:
        if power_jobs():
            raise ValueError(
                "Wait for the pending power operation before releasing standby"
            )
        require_no_pending_update()
    run("crm_standby", "--node", node, "--lifetime", "forever", "--update", value)


def check_remaining_votes(known, target):
    status = run("env", "LC_ALL=C", "corosync-quorumtool", "-s", "-p", capture=True)
    quorum = re.search(r"^Quorum:[ \t]+(\d+)", status, re.MULTILINE)
    # The parsable membership table labels nodes with no QDevice registration NR.
    votes = {
        name: int(count)
        for count, name in re.findall(
            r"^[ \t]*(?:\d+|0x[0-9a-f]+)[ \t]+(\d+)[ \t]+NR[ \t]+(\S+)(?:[ \t]+\(local\))?[ \t]*$",
            status,
            re.MULTILINE,
        )
    }
    if len(known) != 3 or votes.keys() != known or not quorum:
        raise ValueError("Expected vote information for all three Corosync members")
    if sum(votes.values()) - votes[target] < int(quorum[1]):
        raise ValueError("The remaining Corosync votes would lose quorum")


def require_no_pending_update():
    if STATE.exists() and read(STATE)["phase"] in PENDING:
        raise ValueError(
            "Resolve the outstanding deployment before operating this node"
        )


def forgejo_drbd():
    resources = json.loads(
        run("drbdsetup", "status", "--verbose", "--json", capture=True)
    )
    return [resource for resource in resources if resource["name"] == "forgejo"]


def node_power(action, expected_boot, expected_cib, expected_system, known):
    if action not in ("reboot", "poweroff"):
        raise ValueError("Unknown node power action")
    node = os.uname().nodename
    if node not in known or BOOT_ID.read_text().strip() != expected_boot:
        raise ValueError("The target node or boot ID changed")
    require_no_pending_update()
    if action == "reboot" and any(
        path_at(path) != expected_system for path in (CURRENT, PROFILE)
    ):
        raise ValueError("The running system or boot profile changed before reboot")

    pending = power_jobs()
    if pending:
        if pending == {f"{action}.target"}:
            return
        raise ValueError("A different power operation is already queued")
    snapshot = cluster()
    if snapshot["cib"] != expected_cib:
        raise ValueError("CIB configuration changed before the power operation")
    for name, state in check_members(snapshot, known).items():
        check_member(state, standby="true" if name == node else "false")
    if any(
        item.get("active") == "true" and node in item["nodes"]
        for item in snapshot["resources"]
    ):
        raise ValueError("Active resources remain on the target node")
    if any(resource["role"] == "Primary" for resource in forgejo_drbd()):
        raise ValueError("The target still holds the Forgejo DRBD Primary role")
    check_remaining_votes(known, node)
    run("systemctl", "--no-block", action)


def unit(update_id, action):
    return f"ha-deploy-{update_id}-{action}"


def queue(update_id, action, *, timer=False):
    args = [
        "systemd-run",
        "--quiet",
        "--collect",
        "--unit",
        unit(update_id, action),
        "--property=Type=oneshot",
        "--property=TimeoutStartSec=13min",
        "--setenv",
        f"PATH={os.environ['PATH']}",
    ]
    args += (
        ["--on-active=8min", "--timer-property=AccuracySec=1s"]
        if timer
        else ["--no-block"]
    )
    # Keep the exact installed worker available if activation changes /run/current-system.
    run(*args, sys.executable, str(Path(__file__).resolve()), action, update_id)


def activate(system, action):
    run(f"{system}/bin/switch-to-configuration", action, timeout=180)


def set_profile(system):
    run("nix-env", "--profile", str(PROFILE), "--set", system, timeout=45)


def pin(state):
    for key in ("old", "old_profile", "new"):
        link = Path("/nix/var/nix/gcroots") / f"ha-deploy-{state['id']}-{key}"
        link.symlink_to(state[key])


def unpin(state):
    for key in ("old", "old_profile", "new"):
        (Path("/nix/var/nix/gcroots") / f"ha-deploy-{state['id']}-{key}").unlink(
            missing_ok=True
        )


def rollback(state):
    save(state, "rolling-back")
    try:
        if path_at(PROFILE) != state["old_profile"] or state.get("boot_touched"):
            if path_at(PROFILE) not in (state["old_profile"], state["new"]):
                raise ValueError("The system profile was changed by another operation")
            set_profile(state["old_profile"])
            activate(state["old_profile"], "boot")
        activate(state["old"], "test")
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        save(state, "failed", error=str(error))
        raise
    save(state, "rolled-back")
    unpin(state)


def start(update_id, mode, expected_stage, expected_current):
    if STATE.exists():
        previous = read(STATE)
        if previous["id"] == update_id:
            return
        if previous["phase"] in PENDING:
            raise ValueError(f"Resolve update {previous['id']} before starting another")
    info = inspect()
    stage = info["stage"]
    if (
        not stage
        or stage["system"] != expected_stage
        or info["current"] != expected_current
    ):
        raise ValueError("The staged or running system changed after planning")
    if stage["review_reasons"] and not mode.endswith("-reviewed"):
        raise ValueError("This candidate requires a separate HA maintenance procedure")
    mode = mode.removesuffix("-reviewed")
    if mode == "live" and stage["reboot_reasons"]:
        raise ValueError("This candidate requires a reboot")
    snapshot = cluster()
    if not snapshot["quorum"] or snapshot["maintenance"] or snapshot["failures"]:
        raise ValueError("The cluster is not healthy enough to start activation")
    own = [node for node in snapshot["nodes"] if node["name"] == info["node"]]
    if len(own) != 1 or own[0].get("standby") != "true":
        raise ValueError(
            "Set this node to standby and verify evacuation before starting"
        )
    if any(
        resource.get("active") == "true" and info["node"] in resource["nodes"]
        for resource in snapshot["resources"]
    ):
        raise ValueError("Active resources remain on the update target")
    state = {
        "id": update_id,
        "mode": mode,
        "old": info["current"],
        "new": expected_stage,
        "old_profile": info["profile"],
        "boot_id": info["boot_id"],
        "deadline": time.monotonic() + 480,
        "boot_touched": False,
    }
    save(state, "prepared")
    try:
        pin(state)
        if mode == "live":
            queue(update_id, "expire", timer=True)
        queue(update_id, "apply")
    except (OSError, subprocess.SubprocessError) as error:
        save(state, "failed", error=str(error))
        raise


def change(state):
    if state["phase"] != "prepared":
        return
    try:
        if state["mode"] == "live":
            if time.monotonic() >= state["deadline"]:
                raise ValueError("Apply deadline elapsed before activation")
            save(state, "applying")
            activate(state["new"], "test")
            if path_at(CURRENT) != state["new"]:
                raise ValueError("Trial did not activate the expected system")
            save(state, "awaiting-confirmation")
        else:
            save(state, "registering-boot", boot_touched=True)
            set_profile(state["new"])
            activate(state["new"], "boot")
            save(state, "awaiting-reboot")
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        save(state, state["phase"], error=str(error))
        rollback(state)
        raise


def confirm(state):
    if state["phase"] == "committed":
        return
    if (
        state["phase"] != "awaiting-confirmation"
        or time.monotonic() >= state["deadline"]
        or BOOT_ID.read_text().strip() != state["boot_id"]
        or path_at(CURRENT) != state["new"]
        or path_at(PROFILE) != state["old_profile"]
    ):
        raise ValueError("Trial is no longer eligible for confirmation")
    save(state, "committing", boot_touched=True)
    try:
        set_profile(state["new"])
        activate(state["new"], "boot")
        if time.monotonic() >= state["deadline"]:
            raise ValueError(
                "Confirmation deadline elapsed before the boot update finished"
            )
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        save(state, "committing", error=str(error))
        rollback(state)
        raise
    save(state, "committed")
    unpin(state)
    subprocess.run(
        ["systemctl", "stop", unit(state["id"], "expire") + ".timer"], check=False
    )


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "action",
        choices=(
            "inspect",
            "cluster",
            "drbd",
            "standby",
            "node-power",
            "start",
            "apply",
            "confirm",
            "commit",
            "expire",
            "reboot",
            "finish-reboot",
            "recover",
            "rollback",
        ),
    )
    parser.add_argument("args", nargs="*")
    options = parser.parse_args()
    action, args = options.action, options.args
    if action == "inspect" and not args:
        print(json.dumps(inspect()))
        return
    if action == "cluster" and not args:
        print(json.dumps(cluster()))
        return
    if action == "drbd" and not args:
        print(json.dumps(forgejo_drbd()))
        return
    if action in ("standby", "node-power"):
        known = {item["name"] for item in read(CURRENT / CONFIG)["nodes"]}
        ROOT.mkdir(mode=0o700, parents=True, exist_ok=True)
        with (ROOT / "lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            if action == "standby" and len(args) == 2:
                set_standby(*args, known)
            elif action == "node-power" and len(args) == 4:
                node_power(*args, known)
            else:
                raise ValueError("Invalid node operation arguments")
        return
    if not args or not re.fullmatch(r"[a-f0-9]{32}", args[0]):
        raise ValueError("Expected a 32-digit update ID")
    update_id = args[0]
    ROOT.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (ROOT / "lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if (
            action == "start"
            and len(args) == 4
            and args[1] in ("live", "reboot", "live-reviewed", "reboot-reviewed")
        ):
            start(*args)
            return
        state = read(STATE)
        if len(args) != 1 or state["id"] != update_id:
            raise ValueError("No matching update")
        if action == "apply":
            change(state)
        elif action == "confirm":
            if state["phase"] == "awaiting-confirmation":
                queue(update_id, "commit")
            elif state["phase"] not in ("committing", "committed"):
                raise ValueError("This update is not awaiting confirmation")
        elif action == "commit":
            confirm(state)
        elif action == "expire":
            if (
                state["mode"] == "live"
                and state["phase"] in PENDING
                and state["phase"] != "failed"
            ):
                rollback(state)
        elif action == "recover":
            if state["phase"] not in PENDING:
                raise ValueError("This update is already complete")
            queue(update_id, "rollback")
        elif action == "rollback":
            if state["phase"] not in PENDING:
                raise ValueError("This update is already complete")
            rollback(state)
        elif action == "reboot":
            if state["phase"] != "awaiting-reboot" or path_at(PROFILE) != state["new"]:
                raise ValueError("The expected system has not been registered for boot")
            if BOOT_ID.read_text().strip() == state["boot_id"]:
                run("systemctl", "--no-block", "reboot")
        elif action == "finish-reboot":
            if state["phase"] == "committed":
                return
            if (
                state["phase"] != "awaiting-reboot"
                or BOOT_ID.read_text().strip() == state["boot_id"]
                or path_at(BOOTED) != state["new"]
                or path_at(CURRENT) != state["new"]
            ):
                raise ValueError("The expected system has not booted")
            save(state, "committed")
            unpin(state)
        else:
            raise ValueError("Invalid action or arguments")


if __name__ == "__main__":
    try:
        main()
    except subprocess.CalledProcessError as error:
        print(f"ha-deploy-agent: {error}", file=sys.stderr)
        if error.cmd[0] in ("crm_mon", "cibadmin", "crm_standby") and (
            error.returncode == CRM_EX_DISCONNECT
        ):
            sys.exit(CRM_EX_DISCONNECT)
        sys.exit(1)
    except (
        OSError,
        ValueError,
        KeyError,
        AttributeError,
        subprocess.SubprocessError,
    ) as error:
        sys.exit(f"ha-deploy-agent: {error}")
