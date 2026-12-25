import argparse
import fcntl
import json
import os
import shlex
import signal
import stat
import subprocess
import sys
import tempfile
import time
import uuid
from contextlib import ExitStack
from pathlib import Path
from urllib.parse import quote


class Halt(Exception):
    pass


class Unreachable(Halt):
    pass


HOME = (
    Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local/state") / "ha-deploy"
)
AGENT = "/run/current-system/sw/bin/ha-deploy-agent"
HTTP_TIMEOUT = 4
USE_LAN = False
USE_SUDO_PASSWORD = False
SUDO_AGENT_SOCKET = None
SUDO_AGENT_FORWARDING = ("-o", "ForwardAgent=$HA_SUDO_AGENT_SOCK")


def execute(args, **kwargs):
    result = subprocess.run(args, text=True, check=False, **kwargs)
    if result.returncode:
        raise Halt(f"{args[0]} exited with status {result.returncode}")
    return result.stdout


def ssh_host(node, *, mesh=False):
    return NODES[node] if USE_LAN and not mesh else f"{node}.home.arpa"


def stop_sudo_agent(agent):
    agent.terminate()
    try:
        agent.wait(timeout=2)
    except subprocess.TimeoutExpired:
        agent.kill()
        agent.wait()


def start_sudo_agent(resources, key):
    directory = resources.enter_context(tempfile.TemporaryDirectory(prefix="ha-sudo-"))
    socket = Path(directory) / "agent"
    agent = subprocess.Popen(
        ["ssh-agent", "-D", "-a", str(socket)], stdout=subprocess.DEVNULL
    )
    resources.callback(stop_sudo_agent, agent)
    for _ in range(50):
        if socket.is_socket():
            execute(
                ["ssh-add", str(key)], env={**os.environ, "SSH_AUTH_SOCK": str(socket)}
            )
            return str(socket)
        if agent.poll() is not None:
            break
        time.sleep(0.1)
    raise Halt("Could not start the dedicated sudo SSH agent")


def sudo_agent_environment():
    global SUDO_AGENT_SOCKET
    if USE_SUDO_PASSWORD:
        return None
    socket = os.environ.get("HA_SUDO_AGENT_SOCK")
    if socket is None:
        if SUDO_AGENT_SOCKET is None:
            key = Path.home() / ".ssh/id_ed25519_ha_sudo"
            if not key.is_file():
                return None
            SUDO_AGENT_SOCKET = start_sudo_agent(SUDO_AGENT_RESOURCES, key)
        socket = SUDO_AGENT_SOCKET
    try:
        if socket and stat.S_ISSOCK(Path(socket).stat().st_mode):
            # OpenSSH requires a local agent socket even with ForwardAgent set.
            env = os.environ.copy()
            env["HA_SUDO_AGENT_SOCK"] = socket
            env["SSH_AUTH_SOCK"] = env.get("SSH_AUTH_SOCK") or socket
            return env
    except OSError:
        pass
    raise Halt("Start a dedicated sudo SSH agent and set HA_SUDO_AGENT_SOCK")


def ssh_options(node, *, mesh=False):
    options = [
        "-o",
        "BatchMode=yes",
        "-o",
        "ConnectTimeout=5",
        "-o",
        "StrictHostKeyChecking=yes",
        "-o",
        "ControlPath=none",
        "-o",
        "ServerAliveInterval=5",
        "-o",
        "ServerAliveCountMax=2",
    ]
    if USE_LAN and not mesh and node in HOST_KEY_ALIASES:
        options += ["-o", f"HostKeyAlias={HOST_KEY_ALIASES[node]}"]
    return options


def ssh(node, *args, privileged=False, mesh=False):
    env = sudo_agent_environment() if privileged else None
    terminal = ["-tt"] if privileged and env is None else ["-n", "-T"]
    forwarding = SUDO_AGENT_FORWARDING if env is not None else ["-o", "ForwardAgent=no"]
    command = ["ssh", *terminal, *ssh_options(node, mesh=mesh), *forwarding]
    host = ssh_host(node, mesh=mesh)
    result = subprocess.run(
        command + [f"jinji@{host}", shlex.join(args)],
        text=True,
        check=False,
        env=env,
        stdout=None if privileged else subprocess.PIPE,
    )
    if result.returncode == 255:
        raise Unreachable(f"{node}: SSH connection unavailable")
    if result.returncode:
        raise Halt(f"{node}: remote command exited with status {result.returncode}")
    return result.stdout


def observe(node, action="inspect", **kwargs):
    # sudoers authorizes the installed store path with each read-only action.
    return json.loads(
        ssh(
            node,
            "sh",
            "-c",
            'agent=$(readlink -e -- "$1") || exit; exec sudo -n "$agent" "$2"',
            "ha-deploy",
            AGENT,
            action,
            **kwargs,
        )
    )


def print_drbd_status(node):
    try:
        resources = observe(node, "drbd")
    except (Halt, ValueError) as error:
        print(f"  {node}  unavailable ({error})")
        return
    if not resources:
        print(f"  {node}  no Forgejo resource reported")
        return
    resource = resources[0]
    disks = ", ".join(
        f"{disk['disk-state']} (quorum {'yes' if disk['quorum'] else 'no'})"
        for disk in resource.get("devices", [])
    )
    print(f"  {node}  {resource['role']}  {disks or 'no local device reported'}")
    for peer in resource.get("connections", []):
        name = peer.get("name") or f"peer {peer['peer-node-id']}"
        states = [peer["connection-state"]]
        for disk in peer.get("peer_devices", []):
            states.extend((disk["replication-state"], disk["peer-disk-state"]))
        print(f"    {name}  {', '.join(states)}")


def cluster_status():
    errors = []
    for observer_node in NODES:
        try:
            snapshot = observe(observer_node, "cluster")
            break
        except (Halt, ValueError) as error:
            errors.append(f"{observer_node} ({error})")
    else:
        raise Halt(f"Pacemaker status unavailable from {', '.join(errors)}")

    print(f"Pacemaker (via {observer_node})")
    print(f"  Quorum       {'yes' if snapshot['quorum'] else 'no'}")
    print(f"  Maintenance  {'yes' if snapshot['maintenance'] else 'no'}")
    print(f"  Failures     {'yes' if snapshot['failures'] else 'no'}")

    print("\nNodes")
    by_name = {node["name"]: node for node in snapshot["nodes"]}
    for name in sorted(NODES.keys() | by_name.keys()):
        node = by_name.get(name)
        if node is None:
            print(f"  {name}  unreported")
            continue
        states = [{"true": "online", "false": "offline"}.get(node.get("online"), "unknown")]
        states.extend(
            flag
            for flag in ("standby", "maintenance", "unclean", "pending", "shutdown")
            if node.get(flag) == "true"
        )
        print(f"  {name}  {', '.join(states)}")

    print("\nResources")
    if not snapshot["resources"]:
        print("  none reported")
    for resource in snapshot["resources"]:
        placement = ", ".join(resource["nodes"])
        print(f"  {resource['id']}  {resource['role']}  {placement}".rstrip())

    print("\nForgejo DRBD", flush=True)
    for node in sorted(NODES):
        print_drbd_status(node)


def mutate(node, *args):
    ssh(node, "sudo", "-k", "--", AGENT, *args, privileged=True)


def save(plan):
    dst = HOME / f"{plan['id']}.json"
    tmp = dst.with_suffix(".tmp")
    tmp.write_text(json.dumps(plan, indent=2) + "\n")
    tmp.replace(dst)


def wait_for(description, check, timeout, interval=4):
    deadline = time.monotonic() + timeout
    detail = "condition not met"
    while True:
        try:
            result = check()
            if result:
                return result
        except Unreachable as error:
            detail = str(error)
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise Halt(f"{description}: {detail}")
        time.sleep(min(remaining, interval))


def status_of(info, plan):
    state = info["update"]
    return state if state and state["id"] == plan["id"] else None


def expect_phase(plan, phase, timeout):
    def check():
        info = observe(plan["node"])
        state = status_of(info, plan)
        if state and state["phase"] in ("rolled-back", "failed"):
            raise Halt(f"Update ended in {state['phase']}: {state.get('error', '')}")
        return info if state and state["phase"] == phase else None

    return wait_for(f"Waiting for {phase}", check, timeout)


def observer(node):
    return next(peer for peer in NODES if peer != node)


def require_cluster(cluster, healthy_peers=False, target=None):
    nodes = {node["name"]: node for node in cluster["nodes"]}
    if (
        not cluster["quorum"]
        or cluster["failures"]
        or cluster["maintenance"]
        or set(nodes) != set(NODES)
    ):
        raise Halt("Cluster membership, quorum, or resource health failed")
    for name, state in nodes.items():
        if healthy_peers and name == target:
            continue
        if (
            state.get("online") != "true"
            or state.get("standby") != "false"
            or state.get("unclean") != "false"
            or state.get("maintenance") == "true"
            or state.get("pending") == "true"
            or state.get("shutdown") == "true"
        ):
            raise Halt(f"{name} is not available for cluster service")


def drbd(node, role=None, synchronized=False):
    resources = observe(node, "drbd")
    if len(resources) != 1 or resources[0]["name"] != "forgejo":
        return False
    resource = resources[0]
    if role and resource["role"] != role:
        return False
    healthy = len(resource["devices"]) == 1 and all(
        device["disk-state"] == "UpToDate" and device["quorum"]
        for device in resource["devices"]
    )
    if not healthy or not synchronized:
        return healthy
    connections = resource["connections"]
    return (
        len(connections) == 2
        and all(peer["connection-state"] == "Connected" for peer in connections)
        and any(
            disk["peer-disk-state"] == "UpToDate"
            and disk["replication-state"] == "Established"
            for peer in connections
            for disk in peer["peer_devices"]
        )
    )


def active(resource):
    return resource.get("active") == "true" and resource.get("role") != "Stopped"


def http(node, url):
    return (
        ssh(
            node,
            "sh",
            "-c",
            'command -v curl >/dev/null || exit 127; if curl "$@"; then printf "ok\\n"; fi',
            "ha-deploy",
            "--silent",
            "--fail",
            "--output",
            "/dev/null",
            "--noproxy",
            "*",
            "--max-time",
            str(HTTP_TIMEOUT),
            "--",
            url,
        ).strip()
        == "ok"
    )


def resources_healthy(plan, cluster, both_replicas=False):
    peers = [node for node in NODES if node != plan["node"]]
    by_id = {}
    for resource in cluster["resources"]:
        if active(resource):
            by_id.setdefault(resource["id"], set()).update(resource["nodes"])
    for resource_id in plan["resources"]:
        if not by_id.get(resource_id):
            return False
    vip = by_id.get("forgejo-vip")
    if vip:
        if len(vip) != 1 or vip != by_id.get("forgejo-web"):
            return False
        owner = next(iter(vip))
        if owner not in ("rock3b", "cubiea5e") or not drbd(owner, "Primary"):
            return False
        other = "cubiea5e" if owner == "rock3b" else "rock3b"
        if (both_replicas or other != plan["node"]) and not drbd(other, "Secondary"):
            return False
        if not any(http(peer, plan["health"]["forgejo-app"]) for peer in peers):
            return False
    return not by_id.get("blog-vip") or any(
        http(peer, plan["health"]["blog-origin"]) for peer in peers
    )


def drain_confirmed(plan):
    snapshot = observe(observer(plan["node"]), "cluster")
    if snapshot["cib"] != plan["cib"]:
        raise Halt("CIB configuration changed during evacuation")
    require_cluster(snapshot, healthy_peers=True, target=plan["node"])
    target = next(node for node in snapshot["nodes"] if node["name"] == plan["node"])
    return (
        target.get("standby") == "true"
        and target.get("online") == "true"
        and target.get("unclean") == "false"
        and not any(
            plan["node"] in item["nodes"] and active(item)
            for item in snapshot["resources"]
        )
        and resources_healthy(plan, snapshot)
    )


def preflight(plan):
    node = plan["node"]
    if sudo_agent_environment() is not None:
        for host in (node, observer(node)):
            ssh(host, "sudo", "-k", "--", "true", privileged=True)
    info = observe(node)
    if (
        info["current"] != plan["current"]
        or info["boot_id"] != plan["boot_id"]
        or info["profile"] != plan["profile"]
        or info["stage"] != plan["stage"]
    ):
        raise Halt("Running or staged system changed since planning")
    for peer in NODES:
        state = (info if peer == node else observe(peer))["update"]
        if state and state["phase"] not in ("committed", "rolled-back"):
            raise Halt(f"{peer}: resolve outstanding update {state['id']}")
    snapshot = observe(observer(node), "cluster")
    if snapshot["cib"] != plan["cib"]:
        raise Halt("CIB configuration changed since planning")
    require_cluster(snapshot, healthy_peers=True)
    disks = [drbd(disk, synchronized=True) for disk in ("rock3b", "cubiea5e")]
    if not all(disks) or not resources_healthy(plan, snapshot):
        raise Halt("Cluster resources or Forgejo DRBD are unhealthy")


def revision_source(revision):
    repo = Path(
        execute(["git", "rev-parse", "--show-toplevel"], stdout=subprocess.PIPE).strip()
    )
    rev = execute(
        ["git", "rev-parse", "--verify", "--end-of-options", f"{revision}^{{commit}}"],
        stdout=subprocess.PIPE,
    ).strip()
    return rev, f"git+file://{quote(str(repo))}?rev={rev}"


def stage_candidate(node, revision, source):
    command = ["deploy", "--hostname", ssh_host(node), f"{source}#{node}-stage"]
    if (env := sudo_agent_environment()) is not None:
        ssh(node, "sudo", "-k", "--", "true", privileged=True)
        options = [*ssh_options(node), *SUDO_AGENT_FORWARDING, "-T"]
        command += ["--ssh-opts", " ".join(options), "--interactive-sudo", "false"]
        execute(command, env=env)
    else:
        execute(command)
    info = observe(node)
    staged = info["stage"]
    if not staged or staged["revision"] != revision:
        raise Halt("Staged revision differs from the requested revision")
    return info


def stage(node, revision):
    rev, source = revision_source(revision)
    print(stage_candidate(node, rev, source)["stage"]["system"])


def build_plan(node, info, snapshot=None):
    stage_info = info["stage"]
    if not stage_info:
        raise Halt("Stage a candidate system first")
    if stage_info["system"] == info["current"] and not stage_info["reboot_reasons"]:
        raise Halt("The staged system is already running")
    if snapshot is None:
        snapshot = observe(observer(node), "cluster")
        require_cluster(snapshot)
    review = stage_info["review_reasons"]
    reboot = stage_info["reboot_reasons"]
    return {
        "id": uuid.uuid4().hex,
        "node": node,
        "stage": stage_info,
        "phase": "planned",
        "mode": "review" if review else ("reboot" if reboot else "live"),
        "current": info["current"],
        "boot_id": info["boot_id"],
        "profile": info["profile"],
        "cib": snapshot["cib"],
        "health": info["inventory"]["health"],
        "resources": sorted(
            {
                resource["id"]
                for resource in snapshot["resources"]
                if active(resource) and not resource["id"].startswith("forgejo-drbd")
            }
        ),
    }


def make_plan(node):
    plan = build_plan(node, observe(node))
    save(plan)
    print(json.dumps(plan, indent=2))


def apply(plan, allow_reboot, review_reason):
    if plan["mode"] == "review":
        if not review_reason:
            raise Halt(
                "Review required. Check rolling compatibility or use separate maintenance"
            )
        plan["review_reason"] = review_reason
        plan["mode"] = "reboot" if plan["stage"]["reboot_reasons"] else "live"
    elif review_reason:
        raise Halt("Rolling review approval is only accepted for a review plan")
    if plan["mode"] == "reboot" and not allow_reboot:
        raise Halt("This plan requires explicit --allow-reboot")
    if plan["phase"] != "planned":
        raise Halt("This plan has already started. Use resume")
    preflight(plan)
    # Persist intent before the SSH request so a lost acknowledgement can be reconciled.
    plan.update(phase="draining", allow_reboot=allow_reboot)
    save(plan)
    resume(plan)


def resume(plan):
    node = plan["node"]
    update_id = plan["id"]
    if plan["phase"] == "done":
        return
    if plan["phase"] == "draining":
        cluster_state = observe(observer(node), "cluster")
        require_cluster(cluster_state, healthy_peers=True, target=node)
        if cluster_state["cib"] != plan["cib"]:
            raise Halt("CIB configuration changed before evacuation")
        target = next(item for item in cluster_state["nodes"] if item["name"] == node)
        if target["standby"] != "true":
            mutate(observer(node), "standby", node, "on")
        wait_for(
            "Waiting for Pacemaker to evacuate the node",
            lambda: drain_confirmed(plan),
            300,
        )
        plan["phase"] = "starting"
        save(plan)
    if plan["phase"] == "starting":
        info = observe(node)
        if not status_of(info, plan):
            if not drain_confirmed(plan):
                raise Halt("Node evacuation is no longer complete")
            if info["profile"] != plan["profile"] or info["boot_id"] != plan["boot_id"]:
                raise Halt("System profile or boot ID changed after evacuation")
            mode = plan["mode"] + ("-reviewed" if plan.get("review_reason") else "")
            try:
                mutate(
                    node,
                    "start",
                    update_id,
                    mode,
                    plan["stage"]["system"],
                    plan["current"],
                )
            except Unreachable:
                # Activation can cut the management link before SSH acknowledges start.
                wait_for(
                    "Waiting for the node to acknowledge the update",
                    lambda: status_of(observe(node), plan),
                    300,
                )
        plan["phase"] = "updating"
        save(plan)
    if plan["phase"] == "updating":
        if plan["mode"] == "live":
            finish_live(plan)
        else:
            finish_boot(plan)
        plan["phase"] = "rejoining"
        save(plan)
    if plan["phase"] != "rejoining":
        raise Halt("Apply the plan before trying to resume it")
    info = observe(node)
    if not status_of(info, plan) or info["update"]["phase"] != "committed":
        raise Halt("Expected a committed system before releasing standby")
    peer = observer(node)
    snapshot = observe(peer, "cluster")
    require_cluster(snapshot, healthy_peers=True, target=node)
    if snapshot["cib"] != plan["cib"] or not resources_healthy(plan, snapshot):
        raise Halt("Cluster state changed before releasing standby")
    target = next(item for item in snapshot["nodes"] if item["name"] == node)
    if target.get("online") != "true":
        raise Halt("Updated node has not rejoined Corosync")
    if target["standby"] == "true":
        mutate(peer, "standby", node, "off")

    def rejoined():
        summary = observe(peer, "cluster")
        if summary["cib"] != plan["cib"]:
            raise Halt("CIB configuration changed while rejoining")
        if any(
            item.get("standby") == "true" or item.get("online") != "true"
            for item in summary["nodes"]
        ):
            return False
        require_cluster(summary, healthy_peers=True)
        return all(
            drbd(disk, synchronized=True) for disk in ("rock3b", "cubiea5e")
        ) and (resources_healthy(plan, summary, both_replicas=True))

    wait_for("Waiting for cluster and DRBD recovery", rejoined, 600)
    plan["phase"] = "done"
    save(plan)
    print(f"{node}: {update_id} committed and rejoined")


def finish_live(plan):
    node = plan["node"]

    def ready():
        info = observe(node)
        state = status_of(info, plan)
        if state and state["phase"] in ("rolled-back", "failed"):
            raise Halt(
                f"Live update ended in {state['phase']}: {state.get('error', '')}"
            )
        return (
            info
            if state
            and state["phase"] in ("awaiting-confirmation", "committing", "committed")
            else None
        )

    info = wait_for("Waiting for the trial and SSH reconnect", ready, 300)
    if info["update"]["phase"] == "awaiting-confirmation":
        if USE_LAN and node == "ryzen":

            def mesh_ready():
                candidate = observe(node, mesh=True)
                return candidate["current"] == plan["stage"]["system"] and status_of(
                    candidate, plan
                )

            wait_for("Waiting for a new Ryzen Mesh SSH connection", mesh_ready, 120)
        wait_for(
            "Checking cluster health before confirmation",
            lambda: drain_confirmed(plan),
            40,
        )
        mutate(node, "confirm", plan["id"])
    expect_phase(plan, "committed", 190)


def finish_boot(plan):
    node = plan["node"]

    def registered():
        info = observe(node)
        state = status_of(info, plan)
        if state and state["phase"] in ("rolled-back", "failed"):
            raise Halt(
                f"Boot update ended in {state['phase']}: {state.get('error', '')}"
            )
        return (
            info
            if state and state["phase"] in ("awaiting-reboot", "committed")
            else None
        )

    info = wait_for("Waiting for boot registration", registered, 200)
    if info["update"]["phase"] == "committed":
        return
    if info["boot_id"] == plan["boot_id"]:
        if not plan["allow_reboot"] or not drain_confirmed(plan):
            raise Halt("Reboot is not permitted in the current cluster state")
        try:
            mutate(node, "reboot", plan["id"])
        except Unreachable:
            pass

    def booted():
        info = observe(node)
        if info["boot_id"] == plan["boot_id"]:
            return False
        if (
            info["booted"] != plan["stage"]["system"]
            or info["current"] != plan["stage"]["system"]
        ):
            raise Halt(
                "Node rebooted into a different system. Keep it in standby for recovery"
            )
        return True

    wait_for("Waiting for the expected generation to boot", booted, 300)
    if USE_LAN and node == "ryzen":
        wait_for(
            "Waiting for Ryzen Mesh after reboot", lambda: observe(node, mesh=True), 120
        )
    mutate(node, "finish-reboot", plan["id"])
    expect_phase(plan, "committed", 15)


def rollout_order(nodes, snapshot):
    primaries = {
        node
        for resource in snapshot["resources"]
        if resource["id"] == "forgejo-drbd"
        and active(resource)
        and resource["role"] == "Promoted"
        for node in resource["nodes"]
    }
    if len(primaries) > 1 or primaries - set(NODES):
        raise Halt("Forgejo DRBD primary placement is ambiguous")
    return sorted(nodes, key=lambda node: (node in primaries, node == "ryzen", node))


def candidate_systems(source):
    names = " ".join(json.dumps(node) for node in NODES)
    return json.loads(
        execute(
            [
                "nix",
                "eval",
                "--json",
                f"{source}#nixosConfigurations",
                "--apply",
                (
                    "hosts: builtins.listToAttrs (map (name: { inherit name; "
                    "value = hosts.${name}.config.system.build.toplevel.outPath; }) "
                    f"[ {names} ])"
                ),
            ],
            stdout=subprocess.PIPE,
        )
    )


def rollout_status(info, candidate, revision):
    staged = info["stage"]
    if info["current"] == candidate and info["booted"] == candidate:
        return "current"
    if not staged or staged["system"] != candidate or staged["revision"] != revision:
        return "needs-stage"
    if staged["review_reasons"]:
        return "review"
    if staged["reboot_reasons"]:
        return "reboot"
    return "current" if info["current"] == candidate else "live"


def auto(revision, preview, allow_reboot):
    rev, source = revision_source(revision)
    candidates = candidate_systems(source)
    snapshot = observe(next(iter(NODES)), "cluster")
    require_cluster(snapshot, healthy_peers=True)
    order = rollout_order(NODES, snapshot)
    plans = {}
    statuses = {}
    print(f"Rollout revision: {rev}", flush=True)
    for node in order:
        info = observe(node)
        update = info["update"]
        if update and update["phase"] not in ("committed", "rolled-back"):
            raise Halt(f"{node}: resolve outstanding update {update['id']}")
        state = rollout_status(info, candidates[node], rev)
        if state == "needs-stage" and not preview:
            try:
                info = stage_candidate(node, rev, source)
            except (Halt, OSError, subprocess.SubprocessError) as error:
                raise Halt(f"{node}: staging failed: {error}") from error
            state = rollout_status(info, candidates[node], rev)
            if state == "needs-stage":
                raise Halt(f"{node}: staged system differs from the pinned candidate")
        statuses[node] = state
        if state in ("live", "reboot", "review"):
            plans[node] = build_plan(node, info, snapshot)
        detail = {
            "current": "already current",
            "needs-stage": "stage required to determine activation mode",
        }.get(state, state)
        if state in ("reboot", "review"):
            detail += (
                " ("
                + ", ".join(
                    info["stage"]["review_reasons"] + info["stage"]["reboot_reasons"]
                )
                + ")"
            )
        print(f"{node}: {detail}", flush=True)
    if all(state == "current" for state in statuses.values()):
        print("All nodes are already current.")
    if preview:
        return

    blocked = [
        node
        for node, plan in plans.items()
        if plan["mode"] == "review" or (plan["mode"] == "reboot" and not allow_reboot)
    ]
    if blocked:
        raise Halt(f"Rollout approval required before standby: {', '.join(blocked)}")
    # Check every plan before the first standby; apply rechecks each target.
    for plan in plans.values():
        preflight(plan)
        save(plan)
    while plans:
        snapshot = observe(next(iter(NODES)), "cluster")
        require_cluster(snapshot, healthy_peers=True)
        node = rollout_order(plans, snapshot)[0]
        plan = plans.pop(node)
        update_id = plan["id"]
        print(f"{node}: applying {update_id} ({plan['mode']})", flush=True)
        try:
            apply(plan, allow_reboot, None)
        except (
            Halt,
            OSError,
            ValueError,
            KeyError,
            subprocess.SubprocessError,
            KeyboardInterrupt,
        ) as error:
            cli = "ha-ctl --lan" if USE_LAN else "ha-ctl"
            if USE_SUDO_PASSWORD:
                cli += " --sudo-password"
            cli += " deploy"
            if plan["phase"] == "planned":
                retry = f"{cli} auto --rev {rev}"
                if allow_reboot:
                    retry += " --allow-reboot"
            else:
                retry = f"{cli} resume {update_id}"
            detail = str(error) or "interrupted"
            raise Halt(
                f"{node}: rollout stopped at {update_id}: {detail}. "
                f"Check {cli} status {update_id}. Continue with {retry}"
            ) from error


def add_connection_options(parser, *, default=False):
    parser.add_argument(
        "--lan",
        action="store_true",
        default=default,
        help="Use LAN addresses instead of Mesh hostnames",
    )
    parser.add_argument(
        "--sudo-password",
        action="store_true",
        default=default,
        help="Use sudo password prompts for deployment",
    )


def add_deploy_commands(parser):
    # ha-deploy forwards its arguments here, including any connection options.
    add_connection_options(parser, default=argparse.SUPPRESS)
    actions = parser.add_subparsers(dest="deploy_action", required=True)
    stage_options = actions.add_parser("stage")
    stage_options.add_argument("node", choices=NODES)
    stage_options.add_argument(
        "--rev", default="HEAD", help="Git commit or ref to stage (default: HEAD)"
    )
    auto_options = actions.add_parser("auto", help="Update all HA nodes one at a time")
    auto_options.add_argument(
        "--rev", default="HEAD", help="Git commit or ref (default: HEAD)"
    )
    auto_options.add_argument(
        "--plan",
        action="store_true",
        help="Compare candidates without staging or applying",
    )
    auto_options.add_argument("--allow-reboot", action="store_true")
    actions.add_parser("plan").add_argument("node", choices=NODES)
    for action in ("status", "apply", "resume", "recover"):
        options = actions.add_parser(action)
        options.add_argument("id", type=uuid.UUID)
        if action == "apply":
            options.add_argument("--allow-reboot", action="store_true")
            options.add_argument("--approve-rolling-review", metavar="REASON")


def deploy(args):
    HOME.mkdir(mode=0o700, parents=True, exist_ok=True)
    if args.deploy_action == "status":
        plan = json.loads((HOME / f"{args.id.hex}.json").read_text())
        print(json.dumps({"plan": plan, "remote": observe(plan["node"])}, indent=2))
        return
    with (HOME / "lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if args.deploy_action == "stage":
            stage(args.node, args.rev)
        elif args.deploy_action == "auto":
            auto(args.rev, args.plan, args.allow_reboot)
        elif args.deploy_action == "plan":
            make_plan(args.node)
        else:
            plan = json.loads((HOME / f"{args.id.hex}.json").read_text())
            if args.deploy_action == "apply":
                apply(plan, args.allow_reboot, args.approve_rolling_review)
            elif args.deploy_action == "recover":
                mutate(plan["node"], "recover", plan["id"])
            else:
                resume(plan)


def main(resources):
    global NODES, HOST_KEY_ALIASES, USE_LAN, USE_SUDO_PASSWORD, SUDO_AGENT_RESOURCES
    SUDO_AGENT_RESOURCES = resources
    NODES = json.loads(os.environ["HA_DEPLOY_NODES"])
    HOST_KEY_ALIASES = json.loads(os.environ["HA_DEPLOY_HOST_KEY_ALIASES"])
    parser = argparse.ArgumentParser(prog="ha-ctl", description="Manage NixOS HA nodes")
    add_connection_options(parser)
    commands = parser.add_subparsers(dest="command", required=True)
    add_deploy_commands(commands.add_parser("deploy", help="Deploy NixOS HA nodes"))
    commands.add_parser("status", help="Show cluster and Forgejo DRBD status")
    args = parser.parse_args()
    USE_LAN = args.lan
    USE_SUDO_PASSWORD = args.sudo_password
    if args.command == "status":
        cluster_status()
    else:
        deploy(args)


def terminate(signum, _frame):
    raise SystemExit(128 + signum)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, terminate)
    try:
        with ExitStack() as resources:
            main(resources)
    except (Halt, OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        sys.exit(f"ha-ctl: {error}")
