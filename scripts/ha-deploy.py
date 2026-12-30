import argparse
import fcntl
import json
import os
import re
import shlex
import signal
import stat
import subprocess
import sys
import tempfile
import time
import uuid
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, contextmanager
from pathlib import Path
from urllib.parse import quote


class Halt(Exception):
    pass


class Unreachable(Halt):
    pass


class CIBUnavailable(Halt):
    pass


HOME = (
    Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local/state") / "ha-deploy"
)
AGENT = "/run/current-system/sw/bin/ha-deploy-agent"
CRM_EX_DISCONNECT = 102
# Older agents wrap a Pacemaker disconnect in their generic exit status 1.
LEGACY_CIB_DISCONNECT = re.compile(
    r"^ha-deploy-agent: Command '\('(?:crm_mon|cibadmin|crm_standby)', .*\)'"
    rf" returned non-zero exit status {CRM_EX_DISCONNECT}\.$",
    re.MULTILINE,
)
HTTP_TIMEOUT = 4
USE_LAN = False
USE_SUDO_PASSWORD = False
SUDO_AGENT_SOCKET = None
SUDO_KEY_PATH = Path("/run/secrets/ha_sudo_private_key")
DRBD_DISKS = {"rock3b", "cubiea5e"}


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


def default_sudo_key():
    configured = os.environ.get("HA_SUDO_SSH_KEY")
    if configured:
        key = Path(configured).expanduser()
        if not key.is_file():
            raise Halt(f"HA_SUDO_SSH_KEY does not exist: {key}")
        return key
    for key in (SUDO_KEY_PATH, Path.home() / ".ssh/id_ed25519_ha_sudo"):
        if key.is_file():
            return key
    return None


def sudo_agent_environment():
    global SUDO_AGENT_SOCKET
    if USE_SUDO_PASSWORD:
        return None
    socket = os.environ.get("HA_SUDO_AGENT_SOCK")
    if socket is None:
        if SUDO_AGENT_SOCKET is None:
            key = default_sudo_key()
            if key is None:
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


def agent_forwarding(env):
    if env is None:
        return ("-o", "ForwardAgent=no")
    socket = json.dumps(env["HA_SUDO_AGENT_SOCK"], ensure_ascii=False)
    return ("-o", f"ForwardAgent={socket}")


def ssh(node, *args, privileged=False, mesh=False, cib=False):
    env = sudo_agent_environment() if privileged else None
    use_tty = privileged and env is None
    terminal = ["-tt"] if use_tty else ["-n", "-T"]
    command = ["ssh", *terminal, *ssh_options(node, mesh=mesh), *agent_forwarding(env)]
    host = ssh_host(node, mesh=mesh)
    result = subprocess.run(
        command + [f"jinji@{host}", shlex.join(args)],
        text=True,
        check=False,
        env=env,
        stdout=None if privileged else subprocess.PIPE,
        stderr=subprocess.PIPE if cib and not use_tty else None,
    )
    if result.stderr:
        print(result.stderr, file=sys.stderr, end="", flush=True)
    if result.returncode == 255:
        raise Unreachable(f"{node}: SSH connection unavailable")
    if cib and (
        result.returncode == CRM_EX_DISCONNECT
        or (
            result.returncode == 1
            and LEGACY_CIB_DISCONNECT.search(result.stderr or "")
        )
    ):
        raise CIBUnavailable(f"{node}: Pacemaker CIB is temporarily unavailable")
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
            cib=action == "cluster",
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
    ssh(
        node, "sudo", "-k", "--", AGENT, *args, privileged=True, cib=args[0] == "standby"
    )


def write_state(dst, state):
    tmp = dst.with_suffix(".tmp")
    tmp.write_text(json.dumps(state, indent=2) + "\n")
    tmp.replace(dst)


def save(plan):
    write_state(HOME / f"{plan['id']}.json", plan)


@contextmanager
def operation_lock():
    with (HOME / "lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise Halt(
                "Another deployment or node operation is running from this state directory"
            ) from error
        yield


def retry_ssh(operation, *args, **kwargs):
    """Retry reads or resume from a checkpoint, never replay a mutation directly."""
    delays = (5, 10, 20)
    for attempt in range(len(delays) + 1):
        try:
            result = operation(*args, **kwargs)
        except Unreachable as error:
            if attempt == len(delays):
                raise Unreachable(f"{error} after {attempt} retries") from error
            delay = delays[attempt]
            print(
                f"{error}. Retrying in {delay}s ({attempt + 1}/{len(delays)})",
                file=sys.stderr,
                flush=True,
            )
            time.sleep(delay)
        else:
            if attempt:
                print(f"SSH retry {attempt}/{len(delays)} succeeded.", file=sys.stderr)
            return result


def run_parallel(calls):
    calls = list(calls)
    if len(calls) <= 1:
        return [fn(*args, **kwargs) for fn, args, kwargs in calls]
    with ThreadPoolExecutor(max_workers=len(calls)) as executor:
        futures = [
            executor.submit(fn, *args, **kwargs) for fn, args, kwargs in calls
        ]
        return [future.result() for future in futures]


def wait_for(
    description, check, timeout, interval=(1, 2, 4), *, retry_on=(Unreachable,)
):
    deadline = time.monotonic() + timeout
    detail = "condition not met"
    delays = (interval,) if isinstance(interval, (int, float)) else tuple(interval)
    attempt = 0
    while True:
        try:
            result = check()
            if result:
                return result
        except retry_on as error:
            detail = str(error)
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise Halt(f"{description}: {detail}")
        delay = delays[min(attempt, len(delays) - 1)]
        attempt += 1
        time.sleep(min(remaining, delay))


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


def standby_host():
    # Serialize new standby requests on the same member for node and deploy commands.
    return min(NODES)


def member_available(state, standby=None):
    return (
        state.get("online") == "true"
        and state.get("unclean") == "false"
        and not any(
            state.get(flag) == "true" for flag in ("maintenance", "pending", "shutdown")
        )
        and (standby is None or state.get("standby") == standby)
    )


def cluster_members(cluster, *, allow_failures=False):
    nodes = {node["name"]: node for node in cluster["nodes"]}
    if (
        not cluster["quorum"]
        or (cluster["failures"] and not allow_failures)
        or cluster["maintenance"]
        or set(nodes) != set(NODES)
    ):
        raise Halt("Cluster membership, quorum, or resource health failed")
    return nodes


def require_cluster(cluster, healthy_peers=False, target=None):
    nodes = cluster_members(cluster)
    for name, state in nodes.items():
        if healthy_peers and name == target:
            continue
        if not member_available(state, standby="false"):
            raise Halt(f"{name} is not available for cluster service")
    return nodes


def drbd_healthy(resources, role=None, synchronized=False):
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


def drbd(node, role=None, synchronized=False, *, cache=None):
    if cache is not None:
        if node not in cache:
            cache[node] = observe(node, "drbd")
        resources = cache[node]
    else:
        resources = observe(node, "drbd")
    return drbd_healthy(resources, role=role, synchronized=synchronized)


def drbd_all(nodes, *, synchronized=False, cache=None):
    unique_nodes = list(dict.fromkeys(nodes))
    return all(
        run_parallel(
            [
                (drbd, (name,), {"synchronized": synchronized, "cache": cache})
                for name in unique_nodes
            ]
        )
    )


def active(resource):
    return resource.get("active") == "true" and resource.get("role") != "Stopped"


def http(node, urls):
    urls = list(urls)
    if not urls:
        return set()
    output = ssh(
        node,
        "sh",
        "-c",
        (
            'command -v curl >/dev/null || exit 127; '
            'timeout="$1"; shift; i=0; '
            'for url in "$@"; do '
            'if curl --silent --fail --output /dev/null --noproxy "*" '
            '--max-time "$timeout" -- "$url"; then '
            'printf "%d\\n" "$i"; fi; '
            'i=$((i + 1)); done'
        ),
        "ha-deploy",
        str(HTTP_TIMEOUT),
        *urls,
    )
    return {urls[int(index)] for index in output.splitlines()}


def http_healthy(peers, urls):
    remaining = set(urls)
    for peer in peers:
        if not remaining:
            break
        remaining -= http(peer, [url for url in urls if url in remaining])
    return not remaining


def resources_healthy(plan, cluster, both_replicas=False, *, drbd_cache=None):
    peers = [node for node in NODES if node != plan["node"]]
    by_id = {}
    for resource in cluster["resources"]:
        if active(resource):
            by_id.setdefault(resource["id"], set()).update(resource["nodes"])
    for resource_id in plan["resources"]:
        if not by_id.get(resource_id):
            return False
    drbd_checks = []
    urls = []
    vip = by_id.get("forgejo-vip")
    if vip:
        if len(vip) != 1 or vip != by_id.get("forgejo-web"):
            return False
        owner = next(iter(vip))
        if owner not in DRBD_DISKS:
            return False
        drbd_checks.append((owner, "Primary"))
        other = next(iter(DRBD_DISKS - {owner}))
        if both_replicas or other != plan["node"]:
            drbd_checks.append((other, "Secondary"))
        urls.append(plan["health"]["forgejo-app"])
    if by_id.get("blog-vip"):
        urls.append(plan["health"]["blog-origin"])
    cached_drbd = []
    remote_checks = []
    for disk, role in drbd_checks:
        if drbd_cache is not None and disk in drbd_cache:
            cached_drbd.append((disk, role))
        else:
            remote_checks.append((drbd, (disk, role), {"cache": drbd_cache}))
    if any(not drbd(disk, role, cache=drbd_cache) for disk, role in cached_drbd):
        return False
    if urls:
        remote_checks.append((http_healthy, (peers, urls), {}))
    return all(run_parallel(remote_checks))


def drain_confirmed(plan):
    snapshot = observe(observer(plan["node"]), "cluster")
    if snapshot["cib"] != plan["cib"]:
        raise Halt("CIB configuration changed during evacuation")
    nodes = require_cluster(snapshot, healthy_peers=True, target=plan["node"])
    return (
        member_available(nodes[plan["node"]], standby="true")
        and not any(
            plan["node"] in item["nodes"] and active(item)
            for item in snapshot["resources"]
        )
        and resources_healthy(plan, snapshot)
    )


def preflight(plan):
    node = plan["node"]
    if sudo_agent_environment() is not None:
        for host in dict.fromkeys((node, standby_host())):
            ssh(host, "sudo", "-k", "--", "true", privileged=True)
    info = observe(node)
    if (
        info["current"] != plan["current"]
        or info["boot_id"] != plan["boot_id"]
        or info["profile"] != plan["profile"]
        or info["stage"] != plan["stage"]
    ):
        raise Halt("Running or staged system changed since planning")
    other_peers = [peer for peer in NODES if peer != node]
    *peer_infos, snapshot = run_parallel(
        [(observe, (peer,), {}) for peer in other_peers]
        + [(observe, (observer(node), "cluster"), {})]
    )
    for peer, peer_info in [(node, info), *zip(other_peers, peer_infos)]:
        state = peer_info["update"]
        if state and state["phase"] not in ("committed", "rolled-back"):
            raise Halt(f"{peer}: resolve outstanding update {state['id']}")
    if snapshot["cib"] != plan["cib"]:
        raise Halt("CIB configuration changed since planning")
    require_cluster(snapshot, healthy_peers=True)
    drbd_cache = {}
    if not drbd_all(
        ("rock3b", "cubiea5e"), synchronized=True, cache=drbd_cache
    ) or not resources_healthy(plan, snapshot, drbd_cache=drbd_cache):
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
    command = [
        "deploy",
        "--skip-checks",
        "--hostname",
        ssh_host(node),
        f"{source}#{node}-stage",
    ]
    if (env := sudo_agent_environment()) is not None:
        retry_ssh(ssh, node, "sudo", "-k", "--", "true", privileged=True)
        options = [*ssh_options(node), *agent_forwarding(env), "-T"]
        command += ["--ssh-opts", shlex.join(options), "--interactive-sudo", "false"]
        execute(command, env=env)
    else:
        execute(command)
    info = retry_ssh(observe, node)
    staged = info["stage"]
    if not staged or staged["revision"] != revision:
        raise Halt("Staged revision differs from the requested revision")
    return info


def stage(node, revision):
    rev, source = revision_source(revision)
    print(stage_candidate(node, rev, source)["stage"]["system"])


def evacuation_plan(node, info, snapshot):
    return {
        "node": node,
        "boot_id": info["boot_id"],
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
        **evacuation_plan(node, info, snapshot),
        "id": uuid.uuid4().hex,
        "stage": stage_info,
        "phase": "planned",
        "mode": "review" if review else ("reboot" if reboot else "live"),
        "current": info["current"],
        "profile": info["profile"],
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
    retry_ssh(preflight, plan)
    # Persist intent before the SSH request so a lost acknowledgement can be reconciled.
    plan.update(phase="draining", allow_reboot=allow_reboot)
    save(plan)
    retry_ssh(resume, plan)


def resume(plan):
    node = plan["node"]
    update_id = plan["id"]
    if plan["phase"] == "done":
        print(f"{node}: {update_id} already committed and rejoined")
        return
    if plan["phase"] == "draining":
        print(f"{node}: draining cluster resources", flush=True)
        cluster_state = observe(observer(node), "cluster")
        nodes = require_cluster(cluster_state, healthy_peers=True, target=node)
        if cluster_state["cib"] != plan["cib"]:
            raise Halt("CIB configuration changed before evacuation")
        if nodes[node]["standby"] != "true":
            mutate(standby_host(), "standby", node, "on")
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
                info = wait_for(
                    "Waiting for SSH after starting the update",
                    lambda: observe(node),
                    300,
                )
                if not status_of(info, plan):
                    # The request may never have arrived. Recheck evacuation on retry.
                    raise
        plan["phase"] = "updating"
        save(plan)
    committed = False
    if plan["phase"] == "updating":
        if plan["mode"] == "live":
            finish_live(plan)
        else:
            finish_boot(plan)
        committed = True
        plan["phase"] = "rejoining"
        save(plan)
    if plan["phase"] != "rejoining":
        raise Halt("Apply the plan before trying to resume it")
    peer = observer(node)
    retry_on = (Unreachable, CIBUnavailable)

    def release_standby():
        nonlocal committed
        if not committed:
            info = observe(node)
            if not status_of(info, plan) or info["update"]["phase"] != "committed":
                raise Halt("Expected a committed system before releasing standby")
            committed = True
        snapshot = observe(peer, "cluster")
        target = require_cluster(snapshot, healthy_peers=True, target=node)[node]
        if snapshot["cib"] != plan["cib"]:
            raise Halt("Cluster state changed before releasing standby")
        if not member_available(target):
            return False
        if target["standby"] == "false":
            return True

        # Peer membership may be visible before the updated node can use its local CIB.
        local = observe(node, "cluster")
        if local["cib"] != plan["cib"]:
            raise Halt("Local CIB configuration changed before releasing standby")
        if not local["quorum"]:
            return False
        local_target = require_cluster(local, healthy_peers=True, target=node)[node]
        if not member_available(local_target, standby="true"):
            return False
        if not resources_healthy(plan, snapshot):
            raise Halt("Cluster state changed before releasing standby")
        mutate(node, "standby", node, "off")
        return True

    print(f"{node}: releasing standby", flush=True)
    wait_for(
        f"Waiting to release standby on {node}", release_standby, 300, retry_on=retry_on
    )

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
        drbd_cache = {}
        return drbd_all(
            ("rock3b", "cubiea5e"), synchronized=True, cache=drbd_cache
        ) and resources_healthy(
            plan, summary, both_replicas=True, drbd_cache=drbd_cache
        )

    print(f"{node}: waiting for cluster resources and DRBD recovery", flush=True)
    wait_for("Waiting for cluster and DRBD recovery", rejoined, 600, retry_on=retry_on)
    plan["phase"] = "done"
    save(plan)
    print(f"{node}: {update_id} committed and rejoined", flush=True)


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

    print(f"{node}: activating live update", flush=True)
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
        print(f"{node}: committing boot configuration", flush=True)
        mutate(node, "confirm", plan["id"])
    elif info["update"]["phase"] == "committing":
        print(f"{node}: committing boot configuration", flush=True)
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

    print(f"{node}: registering boot configuration", flush=True)
    info = wait_for("Waiting for boot registration", registered, 200)
    if info["update"]["phase"] == "committed":
        return
    if info["boot_id"] == plan["boot_id"]:
        if not plan["allow_reboot"] or not drain_confirmed(plan):
            raise Halt("Reboot is not permitted in the current cluster state")
        print(f"{node}: rebooting into new generation", flush=True)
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


def node_operation_info(node, info=None):
    if info is None:
        info = observe(node)
    if info.get("node") != node or not info.get("node_operations"):
        raise Halt(f"{node}: deploy a system with node operations support first")
    update = info["update"]
    if update and update["phase"] not in ("committed", "rolled-back"):
        raise Halt(f"{node}: resolve outstanding deployment {update['id']}")
    return info


def node_snapshot(node, plan=None, *, recovery=False):
    snapshot = observe(node if recovery else observer(node), "cluster")
    if plan and snapshot["cib"] != plan["cib"]:
        raise Halt("CIB configuration changed during the node operation")
    if recovery:
        nodes = cluster_members(snapshot, allow_failures=True)
    else:
        nodes = require_cluster(snapshot, healthy_peers=True, target=node)
    return snapshot, nodes


def new_node_plan(node, info, snapshot):
    return {
        **evacuation_plan(node, info, snapshot),
        "system": info["current"],
        "drbd": any(
            active(resource) and resource["id"] in ("forgejo-drbd", "forgejo-vip")
            for resource in snapshot["resources"]
        ),
    }


def surviving_drbd_ready(plan):
    if not plan["drbd"]:
        return True
    survivors = set(NODES) - {plan["node"]}
    if len(survivors) != 2 or not survivors & DRBD_DISKS:
        return False
    survivor_names = sorted(survivors)
    by_name = dict(
        zip(
            survivor_names,
            run_parallel([(observe, (name, "drbd"), {}) for name in survivor_names]),
        )
    )
    for name in survivor_names:
        other = next(iter(survivors - {name}))
        disk_state = "UpToDate" if name in DRBD_DISKS else "Diskless"
        peer_state = "UpToDate" if other in DRBD_DISKS else "Diskless"
        resources = by_name[name]
        if len(resources) != 1 or resources[0]["name"] != "forgejo":
            return False
        resource = resources[0]
        devices = resource["devices"]
        if (
            len(devices) != 1
            or devices[0]["disk-state"] != disk_state
            or (name in DRBD_DISKS and devices[0]["quorum"] is not True)
        ):
            return False
        if not any(
            peer.get("name") == other
            and peer["connection-state"] == "Connected"
            and any(
                disk["replication-state"] == "Established"
                and disk["peer-disk-state"] == peer_state
                for disk in peer["peer_devices"]
            )
            for peer in resource["connections"]
        ):
            return False
    return True


def node_online(node, path, plan, *, after_reboot=False):
    def ready():
        snapshot, nodes = node_snapshot(
            node, plan if after_reboot else None, recovery=not after_reboot
        )
        if not member_available(nodes[node]):
            return None
        info = node_operation_info(node)
        if after_reboot:
            if info["boot_id"] == plan["boot_id"]:
                return None
            if info["booted"] != plan["system"] or info["current"] != plan["system"]:
                raise Halt(f"{node}: booted a different system from {plan['system']}")
            if USE_LAN and node == "ryzen":
                observe(node, mesh=True)
        return snapshot, nodes, info

    snapshot, nodes, info = wait_for(
        f"Waiting for {node} to join Pacemaker", ready, 300
    )
    for peer, state in nodes.items():
        if peer != node and state.get("online") == "true":
            node_operation_info(peer)
    if not plan or plan["cib"] != snapshot["cib"]:
        plan = new_node_plan(node, info, snapshot)
    write_state(path, plan)
    if nodes[node].get("standby") == "true":
        mutate(node, "standby", node, "off")
    print(f"{node}: waiting for cluster resources and DRBD recovery", flush=True)

    def recovered():
        snapshot, nodes = node_snapshot(node, plan, recovery=True)
        drbd_cache = {}
        return (
            not snapshot["failures"]
            and all(
                member_available(state, standby="false") for state in nodes.values()
            )
            and (
                not plan["drbd"]
                or drbd_all(sorted(DRBD_DISKS), synchronized=True, cache=drbd_cache)
            )
            and resources_healthy(
                plan, snapshot, both_replicas=True, drbd_cache=drbd_cache
            )
        )

    wait_for(f"Waiting for {node} and its resources to recover", recovered, 600)
    path.unlink(missing_ok=True)
    print(f"{node}: online and cluster resources healthy")


def node_power_operation(node, action, path, plan):
    _, nodes = node_snapshot(node, plan)
    if nodes[node].get("online") == "true":
        try:
            info = node_operation_info(node)
        except Unreachable:
            if not plan.get("power"):
                raise
        else:
            if info["boot_id"] != plan["boot_id"]:
                if plan.get("power") == "reboot":
                    node_online(node, path, plan, after_reboot=True)
                    return
                raise Halt(
                    f"{node}: boot ID changed. Bring the node online before starting another operation"
                )
            if action == "reboot" and (
                info["current"] != plan["system"] or info["profile"] != plan["system"]
            ):
                raise Halt(
                    f"{node}: the running system and boot profile must match the maintenance plan"
                )
            for peer in NODES.keys() - {node}:
                node_operation_info(peer)
            if not drain_confirmed(plan) or not surviving_drbd_ready(plan):
                raise Halt("Recheck failed for evacuation or surviving DRBD quorum")
            plan["power"] = action
            write_state(path, plan)
            print(f"{node}: requesting {action}", flush=True)
            try:
                mutate(
                    node,
                    "node-power",
                    "reboot" if action == "reboot" else "poweroff",
                    plan["boot_id"],
                    plan["cib"],
                    plan["system"],
                )
            except Unreachable:
                pass  # The request can close SSH before it is acknowledged.
    if plan.get("power") != action:
        raise Halt(f"{node}: the node left Pacemaker before the power request")
    if action == "reboot":
        node_online(node, path, plan, after_reboot=True)
        return

    def departed():
        snapshot, nodes = node_snapshot(node, plan)
        target = nodes[node]
        return (
            target.get("online") == "false"
            and target.get("unclean") == "false"
            and resources_healthy(plan, snapshot)
            and surviving_drbd_ready(plan)
        )

    wait_for(f"Waiting for {node} to leave Pacemaker cleanly", departed, 300)
    print(
        f"{node}: left Pacemaker in standby. After power-on, run {node_command_hint('online', node)}"
    )


def node_command_hint(action, node):
    options = (" --lan" if USE_LAN else "") + (
        " --sudo-password" if USE_SUDO_PASSWORD else ""
    )
    return f"ha-ctl{options} node {action} {node}"


def operate_node(action, node, path):
    plan = json.loads(path.read_text()) if path.exists() else None
    if action == "online":
        node_online(node, path, plan)
        return
    if plan and plan.get("power"):
        if plan["power"] != action:
            raise Halt(
                f"{node}: finish the pending {plan['power']} before requesting {action}"
            )
        node_power_operation(node, action, path, plan)
        return

    snapshot, nodes = node_snapshot(node, plan)
    target = nodes[node]
    if not member_available(target):
        raise Halt(f"{node}: the node must be online and healthy to enter standby")
    info = node_operation_info(node)
    if action == "reboot" and info["current"] != info["profile"]:
        raise Halt(f"{node}: the boot profile differs from the running system")
    if plan and info["boot_id"] != plan["boot_id"]:
        raise Halt(f"{node}: boot ID changed since the maintenance plan was saved")
    for peer in NODES.keys() - {node}:
        node_operation_info(peer)
    if not plan:
        if target.get("standby") != "false":
            raise Halt(
                f"{node}: standby is already set and no evacuation plan is saved. "
                f"Run {node_command_hint('online', node)} before starting a new evacuation"
            )
        plan = new_node_plan(node, info, snapshot)
        drbd_cache = {}
        if (
            plan["drbd"]
            and not drbd_all(sorted(DRBD_DISKS), synchronized=True, cache=drbd_cache)
        ) or not resources_healthy(plan, snapshot, drbd_cache=drbd_cache):
            raise Halt("Cluster resources or Forgejo DRBD are unhealthy before standby")
        write_state(path, plan)
    if target.get("standby") != "true":
        print(f"{node}: requesting standby", flush=True)
        mutate(standby_host(), "standby", node, "on")
    wait_for(
        f"Waiting for {node} to evacuate and the remaining DRBD peers to settle",
        lambda: drain_confirmed(plan) and surviving_drbd_ready(plan),
        300,
    )
    if action == "standby":
        print(f"{node}: standby and cluster resources healthy")
    else:
        node_power_operation(node, action, path, plan)


def node_operation(action, node):
    HOME.mkdir(mode=0o700, parents=True, exist_ok=True)
    path = HOME / f"node-{node}.json"
    with operation_lock():
        try:
            operate_node(action, node, path)
        except (
            Halt,
            OSError,
            ValueError,
            KeyError,
            subprocess.SubprocessError,
            KeyboardInterrupt,
        ) as error:
            if not path.exists():
                raise
            detail = str(error) or "interrupted"
            status = "ha-ctl --lan status" if USE_LAN else "ha-ctl status"
            raise Halt(
                f"{detail}. Check {status}. Retry {node_command_hint(action, node)} "
                f"or resume service with {node_command_hint('online', node)} once the node has joined"
            ) from error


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


def print_rollout_result(outcome, results, stream):
    print(f"Rollout {outcome}", file=stream)
    for node, result in results.items():
        print(f"  {node}: {result}", file=stream)


def resolve_review_approval(allow_review, review_reason):
    if review_reason is not None:
        reason = review_reason.strip()
        if not reason:
            raise Halt("Rolling review approval reason must not be empty")
        return reason
    if allow_review:
        return "approved"
    return None


def deploy_cli():
    cli = "ha-ctl --lan" if USE_LAN else "ha-ctl"
    if USE_SUDO_PASSWORD:
        cli += " --sudo-password"
    return f"{cli} deploy"


def auto_command_hint(
    rev, *, allow_reboot=False, allow_review=False, review_reason=None
):
    command = f"{deploy_cli()} auto --rev {rev}"
    if allow_reboot:
        command += " --allow-reboot"
    if review_reason is not None:
        command += f" --approve-rolling-review {shlex.quote(review_reason)}"
    elif allow_review:
        command += " --allow-review"
    return command


def auto(revision, preview, allow_reboot, allow_review=False, review_reason=None):
    resolve_review_approval(allow_review, review_reason)
    results = dict.fromkeys(NODES, "not applied")
    try:
        run_rollout(
            revision,
            preview,
            allow_reboot,
            results,
            allow_review=allow_review,
            review_reason=review_reason,
        )
    except (Exception, KeyboardInterrupt):
        if not preview:
            print_rollout_result("stopped", results, sys.stderr)
        raise
    if preview:
        print("Preview complete. No changes applied.")
    elif all(result == "already current" for result in results.values()):
        print("Rollout succeeded. All nodes are already current.")
    else:
        print_rollout_result("succeeded", results, sys.stdout)


def run_rollout(
    revision, preview, allow_reboot, results, *, allow_review=False, review_reason=None
):
    approval = resolve_review_approval(allow_review, review_reason)
    rev, source = revision_source(revision)
    candidates = candidate_systems(source)
    snapshot = retry_ssh(observe, next(iter(NODES)), "cluster")
    require_cluster(snapshot, healthy_peers=True)
    order = rollout_order(NODES, snapshot)
    plans = {}
    print(f"Rollout revision: {rev}", flush=True)
    for node in order:
        results[node] = "stopped during inspection"
        info = retry_ssh(observe, node)
        update = info["update"]
        if update and update["phase"] not in ("committed", "rolled-back"):
            raise Halt(f"{node}: resolve outstanding update {update['id']}")
        state = rollout_status(info, candidates[node], rev)
        if state == "needs-stage" and not preview:
            results[node] = "stopped during staging"
            try:
                info = stage_candidate(node, rev, source)
            except (Halt, OSError, subprocess.SubprocessError) as error:
                raise Halt(f"{node}: staging failed: {error}") from error
            state = rollout_status(info, candidates[node], rev)
            if state == "needs-stage":
                raise Halt(f"{node}: staged system differs from the pinned candidate")
        results[node] = "already current" if state == "current" else "not applied"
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
    if preview:
        return

    needs_review = any(plan["mode"] == "review" for plan in plans.values())
    needs_reboot = any(
        plan["mode"] == "reboot" or plan["stage"]["reboot_reasons"]
        for plan in plans.values()
    )
    blocked = [
        node
        for node, plan in plans.items()
        if (plan["mode"] == "review" and not approval)
        or (
            (plan["mode"] == "reboot" or plan["stage"]["reboot_reasons"])
            and not allow_reboot
        )
    ]
    if blocked:
        for node in blocked:
            results[node] = "approval required"
        hint = auto_command_hint(
            rev,
            allow_reboot=allow_reboot or needs_reboot,
            allow_review=allow_review or needs_review,
            review_reason=approval if review_reason is not None else None,
        )
        raise Halt(
            f"Rollout approval required before standby: {', '.join(blocked)}. "
            f"Continue with {hint}"
        )
    # Check every plan before the first standby; apply rechecks each target.
    for node, plan in plans.items():
        results[node] = "stopped during preflight"
        retry_ssh(preflight, plan)
        save(plan)
        results[node] = "not applied"
    while plans:
        snapshot = retry_ssh(observe, next(iter(NODES)), "cluster")
        require_cluster(snapshot, healthy_peers=True)
        node = rollout_order(plans, snapshot)[0]
        plan = plans.pop(node)
        update_id = plan["id"]
        node_review = approval if plan["mode"] == "review" else None
        effective_mode = (
            "reboot"
            if plan["mode"] == "reboot" or plan["stage"]["reboot_reasons"]
            else "live"
        )
        mode_label = f"{effective_mode}, reviewed" if node_review else effective_mode
        print(f"{node}: applying {update_id} ({mode_label})", flush=True)
        try:
            apply(plan, allow_reboot, node_review)
        except (
            Halt,
            OSError,
            ValueError,
            KeyError,
            subprocess.SubprocessError,
            KeyboardInterrupt,
        ) as error:
            results[node] = f"stopped (phase: {plan['phase']})"
            cli = deploy_cli()
            if plan["phase"] == "planned":
                retry = auto_command_hint(
                    rev,
                    allow_reboot=allow_reboot,
                    allow_review=allow_review,
                    review_reason=approval if review_reason is not None else None,
                )
            else:
                retry = f"{cli} resume {update_id}"
            detail = str(error) or "interrupted"
            raise Halt(
                f"{node}: rollout stopped at {update_id}: {detail}. "
                f"Check {cli} status {update_id}. Continue with {retry}"
            ) from error
        results[node] = f"updated ({mode_label})"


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
    auto_options.add_argument("--allow-review", action="store_true")
    auto_options.add_argument("--approve-rolling-review", metavar="REASON")
    actions.add_parser("plan").add_argument("node", choices=NODES)
    for action in ("status", "apply", "resume", "recover"):
        options = actions.add_parser(action)
        options.add_argument("id", type=uuid.UUID)
        if action == "apply":
            options.add_argument("--allow-reboot", action="store_true")
            options.add_argument("--allow-review", action="store_true")
            options.add_argument("--approve-rolling-review", metavar="REASON")


def deploy(args):
    HOME.mkdir(mode=0o700, parents=True, exist_ok=True)
    if args.deploy_action == "status":
        plan = json.loads((HOME / f"{args.id.hex}.json").read_text())
        print(json.dumps({"plan": plan, "remote": observe(plan["node"])}, indent=2))
        return
    with operation_lock():
        if args.deploy_action == "stage":
            stage(args.node, args.rev)
        elif args.deploy_action == "auto":
            auto(
                args.rev,
                args.plan,
                args.allow_reboot,
                args.allow_review,
                args.approve_rolling_review,
            )
        elif args.deploy_action == "plan":
            make_plan(args.node)
        else:
            plan = json.loads((HOME / f"{args.id.hex}.json").read_text())
            if args.deploy_action == "apply":
                apply(
                    plan,
                    args.allow_reboot,
                    resolve_review_approval(
                        args.allow_review, args.approve_rolling_review
                    ),
                )
            elif args.deploy_action == "recover":
                mutate(plan["node"], "recover", plan["id"])
            else:
                retry_ssh(resume, plan)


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
    nodes = commands.add_parser("node", help="Operate a single HA node")
    node_actions = nodes.add_subparsers(dest="node_action", required=True)
    for action, help_text in (
        ("standby", "Evacuate resources and keep the node in standby"),
        ("reboot", "Evacuate, reboot, and return the node to service"),
        ("shutdown", "Evacuate and power off the node"),
        ("online", "Return a running node to cluster service"),
    ):
        node_actions.add_parser(action, help=help_text).add_argument(
            "node", choices=NODES
        )
    args = parser.parse_args()
    USE_LAN = args.lan
    USE_SUDO_PASSWORD = args.sudo_password
    if args.command == "status":
        cluster_status()
    elif args.command == "node":
        node_operation(args.node_action, args.node)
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
