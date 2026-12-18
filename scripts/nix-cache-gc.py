"""Retain recent published closures in the file binary cache, independently of the store.

Publication, garbage collection and export must hold /run/lock/nix-cache-publish.lock.
"""

import argparse
import json
import math
import os
from pathlib import Path
import re
import shutil
import tempfile
import time

RETENTION = 14 * 24 * 60 * 60
STORE_NAME = re.compile(r"[0123456789abcdfghijklmnpqrsvwxyz]{32}-[^/\s]+")
NAR_URL = re.compile(r"nar/[A-Za-z0-9][A-Za-z0-9._+-]*")
GROUP_NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")


def publication_group(publication):
    # Records written before multi-repository support belong to the laptop cache.
    group = publication.get("group", "nixos-config")
    if not isinstance(group, str) or not GROUP_NAME.fullmatch(group):
        raise ValueError("Invalid publication group")
    return group


def store_name(path):
    if not path.startswith("/nix/store/") or not STORE_NAME.fullmatch(path[11:]):
        raise ValueError(f"Invalid store path: {path}")
    return path[11:]


def load_state(path, now):
    if not path.exists():
        return {"initialized": now, "publications": []}
    state = json.loads(path.read_text())
    if not isinstance(state["initialized"], (int, float)) or not math.isfinite(state["initialized"]):
        raise ValueError("Invalid cache initialization time")
    for publication in state["publications"]:
        publication_group(publication)
        if (not isinstance(publication["time"], (int, float))
                or not math.isfinite(publication["time"]) or not publication["roots"]):
            raise ValueError("Invalid publication record")
        for root in publication["roots"]:
            store_name(root)
    return state


def save_state(path, state):
    # Replace atomically so an interrupted publication never leaves a partial record.
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as output:
        temporary = Path(output.name)
        try:
            json.dump(state, output)
            output.flush()
            os.fsync(output.fileno())
            os.replace(temporary, path)
            directory = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY)
            try:
                os.fsync(directory)
            finally:
                os.close(directory)
        finally:
            temporary.unlink(missing_ok=True)


def read_fields(path):
    if path.is_symlink():
        raise ValueError(f"Unexpected symlink: {path}")
    return dict((key, value.strip()) for key, value in
                (line.split(":", 1) for line in path.read_text().splitlines() if ":" in line))


def read_info(cache, name):
    path = cache / (name[:32] + ".narinfo")
    fields = read_fields(path)
    if store_name(fields["StorePath"]) != name:
        raise ValueError(f"Store path does not match {path}")
    if not NAR_URL.fullmatch(fields["URL"]):
        raise ValueError(f"Invalid NAR URL in {path}")
    references = fields["References"].split()
    if any(not STORE_NAME.fullmatch(reference) for reference in references):
        raise ValueError(f"Invalid references in {path}")
    return fields["URL"], references


def closure(cache, roots):
    pending = [store_name(root) for root in roots]
    live = set()
    nars = set()
    while pending:
        name = pending.pop()
        if name[:32] in live:
            continue
        url, references = read_info(cache, name)
        nar = cache / url
        if nar.is_symlink() or not nar.is_file():
            raise ValueError(f"Missing or unsafe retained NAR: {nar}")
        live.add(name[:32])
        nars.add(nar)
        pending.extend(references)
    return live, nars


def record(cache, state_path, roots, now, group="nixos-config"):
    publication = {"time": now, "roots": roots, "group": group}
    publication_group(publication)
    if (cache / "nar").is_symlink():
        raise ValueError("The cache NAR directory must not be a symlink")
    closure(cache, roots)
    state = load_state(state_path, now)
    state["publications"].append(publication)
    save_state(state_path, state)


def collect(cache, state_path, now, dry_run=False):
    state = load_state(state_path, now)
    if now - state["initialized"] < RETENTION or not state["publications"]:
        print("Cache GC skipped: initial 14-day grace period or no successful publication")
        if not dry_run:
            save_state(state_path, state)
        return
    # A publication from another repository must not evict its last working closure.
    latest = {publication_group(entry): index for index, entry in enumerate(state["publications"])}
    retained = [entry for index, entry in enumerate(state["publications"])
                if entry["time"] >= now - RETENTION or latest[publication_group(entry)] == index]
    if (cache / "nar").is_symlink():
        raise ValueError("The cache NAR directory must not be a symlink")
    live, nars = closure(cache, [root for entry in retained for root in entry["roots"]])
    obsolete_info = []
    for info in sorted(cache.glob("*.narinfo")):
        # Validate every metadata file before deleting anything, including obsolete entries.
        fields = read_fields(info)
        name = store_name(fields["StorePath"])
        if info.name != name[:32] + ".narinfo":
            raise ValueError(f"Unexpected metadata filename: {info}")
        read_info(cache, name)
        if name[:32] not in live:
            obsolete_info.append(info)
    obsolete_nars = sorted(set((cache / "nar").glob("*.nar*")) - nars)
    for path in obsolete_nars:
        if path.is_symlink() or not path.is_file():
            raise ValueError(f"Unexpected cache entry: {path}")
    # ponytail: scan the whole file cache; use an indexed cache server if it outgrows this host.
    print(f"Cache GC: retain {len(retained)} publications; "
          f"{'would delete' if dry_run else 'delete'} {len(obsolete_info)} narinfos, {len(obsolete_nars)} NARs")
    # Withdraw metadata before removing payloads. Shared NAR URLs remain live.
    for path in obsolete_info + obsolete_nars:
        if dry_run:
            print(f"Would delete {path}")
        else:
            path.unlink()
    if not dry_run:
        state["publications"] = retained
        save_state(state_path, state)


def publish_snapshot(destination, staging):
    (staging / "mirror-generation").write_text(staging.name + "\n")
    previous = (destination / "current").resolve()
    published = staging.with_name(staging.name.replace(".staging-", "generation-", 1))
    staging.rename(published)
    pending = destination / ".next"
    pending.unlink(missing_ok=True)
    pending.symlink_to(published.name)
    pending.replace(destination / "current")
    for generation in destination.glob("generation-*"):
        if generation not in (published, previous):
            shutil.rmtree(generation)


def snapshot(cache, state_path, destination, now, dry_run):
    latest = {publication_group(entry): entry for entry in load_state(state_path, now)["publications"]}
    roots = sorted({root for entry in latest.values() for root in entry["roots"]})
    if not roots:
        raise ValueError("No successful cache publication is available")
    if (cache / "nar").is_symlink():
        raise ValueError("The cache NAR directory must not be a symlink")
    metadata, nars = closure(cache, roots)
    files = {Path("nix-cache-info"), *(Path(f"{name}.narinfo") for name in metadata)}
    files.update(nar.relative_to(cache) for nar in nars)
    size = sum((cache / name).stat().st_size for name in files)
    print(f"Latest cache publications: {len(latest)} groups, {len(files)} files, {size / 2**30:.2f} GiB")
    if dry_run:
        return

    current = destination / "current"
    manifest = "\n".join(roots) + "\n"
    if (
        (current / "mirror-roots").is_file()
        and (current / "mirror-roots").read_text() == manifest
        and all((current / name).exists() and (current / name).samefile(cache / name) for name in files)
    ):
        return
    with tempfile.TemporaryDirectory(dir=destination, prefix=".staging-") as directory:
        staging = Path(directory)
        staging.chmod(0o755)
        (staging / "nar").mkdir()
        for name in files:
            source = cache / name
            if source.is_symlink() or not source.is_file():
                raise ValueError(f"Invalid cache entry: {source}")
            os.link(source, staging / name)
        (staging / "mirror-roots").write_text(manifest)
        publish_snapshot(destination, staging)


def verify_snapshot(cache):
    if not (cache / "nix-cache-info").is_file() or (cache / "nar").is_symlink():
        raise ValueError("Malformed binary cache snapshot")
    roots = (cache / "mirror-roots").read_text().splitlines()
    if not roots:
        raise ValueError("The binary cache snapshot is empty")
    metadata, _ = closure(cache, roots)
    for name in metadata:
        info = read_fields(cache / f"{name}.narinfo")
        if (cache / info["URL"]).stat().st_size != int(info["FileSize"]):
            raise ValueError(f"Incomplete cached NAR: {info['URL']}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    record_parser = commands.add_parser("record")
    record_parser.add_argument("--group", default="nixos-config")
    record_parser.add_argument("roots", nargs="+")
    commands.add_parser("gc").add_argument("--dry-run", action="store_true")
    export_parser = commands.add_parser("snapshot")
    export_parser.add_argument("destination", type=Path)
    export_parser.add_argument("--dry-run", action="store_true")
    commands.add_parser("verify-snapshot").add_argument("directory", type=Path)
    args = parser.parse_args()
    cache = Path("/srv/nix-cache")
    state = Path("/var/lib/nix-cache/publications.json")
    if args.command == "record":
        record(cache, state, args.roots, time.time(), args.group)
    elif args.command == "gc":
        collect(cache, state, time.time(), args.dry_run)
    elif args.command == "snapshot":
        snapshot(cache, state, args.destination, time.time(), args.dry_run)
    else:
        verify_snapshot(args.directory)


if __name__ == "__main__":
    main()
