"""Serve CI duration comparisons from the spans already stored in Tempo."""

import argparse
from collections import defaultdict
from dataclasses import dataclass, field
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import re
import sys
import time
from urllib.parse import parse_qs, urlencode, urlsplit
from urllib.request import urlopen

NANOSECONDS = 1_000_000_000
SEARCH_LIMIT = 1000
DISPLAY_LIMIT = 50
QUERY = """
{ resource.service.name = "nix-cache-ci"
  && (span.ci.scope = "job" || span.ci.scope = "nix" || span.ci.scope = "step") }
| select(span:name, span.ci.scope, span.ci.repository, span.ci.job,
         span.ci.run_number, span.ci.attempt, span.ci.commit, span.ci.result)
with (most_recent=true)
"""
JOB_TOTAL = "Job 全体"
DERIVATION_PHASES = {
    "all": JOB_TOTAL,
    "update": "nix flake update",
    "kernels": "Build kernels",
    "check": "nix flake check",
    "build": "nix build",
    "verify": "nix store verify",
}
PHASES = (
    "nix flake update",
    "Build kernels",
    "nix flake check",
    "nix build",
    "Publish signed closures",
    "nix store verify",
)
DERIVATION_PHASE_IDS = {name: key for key, name in DERIVATION_PHASES.items()}
TRACE_ID = re.compile(r"[0-9a-f]{1,32}")
STORE_PATH = re.compile(r"/nix/store/[0-9abcdfghijklmnpqrsvwxyz]{32}-([a-zA-Z0-9+._?=-]+)")


@dataclass
class Run:
    trace_id: str
    repository: str
    job: str
    number: str
    attempt: str
    commit: str
    result: str
    start: int
    end: int
    durations: dict

    @property
    def label(self):
        return f"#{self.number} / {self.attempt}"


def interval_duration(intervals):
    """Count overlapping attempts once and exclude gaps between retries."""
    duration, covered_until = 0, 0
    for start, end in sorted(intervals):
        duration += max(0, end - max(start, covered_until))
        covered_until = max(end, covered_until)
    return duration


def read_run(trace):
    roots = []
    phases = defaultdict(list)
    spans = {
        span["spanID"]: span
        for span_set in trace.get("spanSets", [])
        for span in span_set.get("spans", [])
    }
    for span in spans.values():
        attrs = {
            attr["key"].removeprefix("span."): attr["value"].get("stringValue", "")
            for attr in span.get("attributes", [])
        }
        scope = attrs.get("ci.scope")
        start = int(span["startTimeUnixNano"])
        end = start + int(span.get("durationNanos", 0))
        if scope == "job":
            roots.append((start, end, attrs))
        elif scope in ("nix", "step") and span.get("name") in PHASES:
            phases[span["name"]].append((start, end))

    # Tempo may find child spans while a job is still running.
    if len(roots) != 1:
        return None
    start, end, root = roots[0]
    if not all(root.get(key) for key in ("ci.repository", "ci.job", "ci.run_number")):
        return None
    durations = {JOB_TOTAL: end - start}
    durations.update((name, interval_duration(phases[name])) for name in PHASES if name in phases)
    return Run(
        trace["traceID"], root["ci.repository"], root["ci.job"], root["ci.run_number"],
        root.get("ci.attempt") or "1", root.get("ci.commit", ""), root.get("ci.result", ""),
        start, end, durations,
    )


def explore_link(*runs):
    panes = {
        str(index): {
            "datasource": "tempo",
            "queries": [{"refId": "A", "query": run.trace_id, "queryType": "traceId"}],
            "range": {
                "from": str(run.start // 1_000_000 - 1000),
                "to": str(run.end // 1_000_000 + 1000),
            },
        }
        for index, run in enumerate(runs)
    }
    return "/explore?" + urlencode({"schemaVersion": 1, "panes": json.dumps(panes, separators=(",", ":"))})


def successful_runs(runs):
    successful = defaultdict(list)
    for run in sorted(runs, key=lambda run: run.end, reverse=True):
        if run.result == "success":
            successful[run.repository, run.job].append(run)
    return successful


def previous_success(run, successful):
    return next(
        (candidate for candidate in successful.get((run.repository, run.job), ())
         if candidate.start < run.start and candidate.end <= run.start),
        None,
    )


def comparison_rows(runs, start_ms, end_ms):
    successful = successful_runs(runs)

    visible = sorted(
        (run for run in runs if start_ms <= run.start // 1_000_000 <= end_ms),
        key=lambda run: run.start, reverse=True,
    )
    rows = []
    for run in visible[:DISPLAY_LIMIT]:
        previous = previous_success(run, successful)
        current_link = explore_link(run)
        comparison_link = explore_link(run, previous) if previous else None
        for phase, duration in run.durations.items():
            baseline = previous.durations.get(phase) if previous else None
            phase_id = DERIVATION_PHASE_IDS.get(phase)
            detail_url = None
            if phase_id:
                params = urlencode({"var-trace": run.trace_id, "var-phase": phase_id})
                detail_url = f"/d/nix-ci-derivations/nix-ci-derivations?{params}"
            rows.append({
                "started": run.start // 1_000_000,
                "run": run.label,
                "job": run.job,
                "commit": run.commit[:12],
                "result": run.result,
                "phase": phase,
                "seconds": duration / NANOSECONDS,
                "previous_run": previous.label if previous else None,
                "previous_seconds": baseline / NANOSECONDS if baseline is not None else None,
                "delta_seconds": (duration - baseline) / NANOSECONDS if baseline is not None else None,
                "trace_url": current_link,
                "comparison_url": comparison_link,
                "derivations": "差分を開く" if detail_url else None,
                "derivation_url": detail_url,
            })
    return rows


@dataclass
class Derivation:
    builds: dict = field(default_factory=lambda: defaultdict(list))
    substitutions: set = field(default_factory=set)

    @property
    def build_seconds(self):
        intervals = [interval for spans in self.builds.values() for interval in spans]
        return interval_duration(intervals) / NANOSECONDS

    @property
    def observation(self):
        if self.builds and self.substitutions:
            return "実ビルド・キャッシュ取得"
        return "実ビルド" if self.builds else "キャッシュ取得"


def span_attributes(span):
    return {
        attr["key"]: attr["value"].get("stringValue", "")
        for attr in span.get("attributes", [])
    }


def read_derivations(trace, phase):
    spans = {
        span["spanId"]: span
        for batch in trace.get("batches", trace.get("resourceSpans", []))
        for scope in batch.get("scopeSpans", [])
        for span in scope.get("spans", [])
    }
    commands = {
        span_id for span_id, span in spans.items()
        if (phase == JOB_TOTAL or span["name"] == phase)
        and span_attributes(span).get("ci.scope") == "nix"
    }
    derivations = defaultdict(Derivation)
    for span in spans.values():
        if span.get("parentSpanId") not in commands:
            continue
        attrs = span_attributes(span)
        activity = attrs.get("nix.activity")
        if activity not in ("build", "substitution") or attrs.get("nix.incomplete") == "true":
            continue
        path = attrs.get("nix.target", "")
        match = STORE_PATH.fullmatch(path)
        if not match or (activity == "build") != path.endswith(".drv"):
            continue
        store_name = match[1]
        if activity == "build":
            derivations[store_name.removesuffix(".drv")].builds[path].append(
                (int(span["startTimeUnixNano"]), int(span["endTimeUnixNano"]))
            )
        else:
            derivations[store_name].substitutions.add(path)
    return derivations


def describe_change(current, previous, can_compare):
    if not can_compare:
        return "比較データなし"
    if current is None:
        return "前回のみ観測"
    if previous is None:
        return "今回のみ観測"
    # A cache observation references the output path, so a name is the strongest link available.
    if current.builds and not current.substitutions and previous.substitutions and not previous.builds:
        return "同名のキャッシュ取得 → 実ビルド"
    if previous.builds and not previous.substitutions and current.substitutions and not current.builds:
        return "同名の実ビルド → キャッシュ取得"
    if current.builds and previous.builds and current.builds.keys() != previous.builds.keys():
        if len(current.builds) == len(previous.builds) == 1:
            return "Derivation ハッシュ変更"
        return "同名の実ビルドパスに差分"
    if current.builds.keys() == previous.builds.keys() and current.substitutions == previous.substitutions:
        return "同じパス"
    return "同名の別パス"


def derivation_rows(run, previous, phase, current, baseline):
    context = {"run": run.label, "previous_run": previous.label if previous else None, "phase": phase}
    can_compare = baseline is not None
    baseline = baseline or {}
    rows = []
    for name in current.keys() | baseline.keys():
        now, before = current.get(name), baseline.get(name)
        row = {**context, "name": name, "change": describe_change(now, before, can_compare)}
        for prefix, entry in (("current", now), ("previous", before)):
            row[f"{prefix}_observation"] = entry.observation if entry else None
            row[f"{prefix}_paths"] = ", ".join(sorted(entry.builds.keys() | entry.substitutions)) if entry else None
            row[f"{prefix}_seconds"] = entry.build_seconds if entry else None
        row["delta_seconds"] = row["current_seconds"] - row["previous_seconds"] if now and before else None
        rows.append(row)
    rows.sort(key=lambda row: (
        -(row["delta_seconds"] if row["delta_seconds"] is not None else row["current_seconds"] or 0),
        row["name"],
    ))
    return rows or [{**context, "change": "実ビルド・キャッシュ取得の記録なし"}]


class History:
    def __init__(self, tempo_url, retention_days):
        self.tempo_url = tempo_url
        self.retention_seconds = retention_days * 86400
        self.cache_until = 0
        self.runs = []

    def runs_in_retention(self):
        if time.monotonic() >= self.cache_until:
            end = int(time.time()) + 1
            params = urlencode({
                "q": QUERY, "start": end - self.retention_seconds, "end": end,
                "limit": SEARCH_LIMIT, "spss": 100,
            })
            with urlopen(f"{self.tempo_url}/api/search?{params}", timeout=8) as response:
                traces = json.load(response).get("traces", [])
            self.runs = [run for trace in traces if (run := read_run(trace)) is not None]
            self.cache_until = time.monotonic() + 30
        return self.runs

    def rows(self, start_ms, end_ms):
        return comparison_rows(self.runs_in_retention(), start_ms, end_ms)

    def derivations(self, trace_id, phase):
        runs = self.runs_in_retention()
        run = next((run for run in runs if run.trace_id == trace_id), None)
        if run is None or phase not in run.durations:
            return None
        previous = previous_success(run, successful_runs(runs))
        current = self.trace_derivations(run, phase)
        baseline = self.trace_derivations(previous, phase) if previous and phase in previous.durations else None
        return derivation_rows(run, previous, phase, current, baseline)

    def trace_derivations(self, run, phase):
        with urlopen(f"{self.tempo_url}/api/v2/traces/{run.trace_id}?span_pruning=false", timeout=8) as response:
            data = json.load(response)
        if data.get("status") in ("PARTIAL", 1):
            raise ValueError(f"Tempo returned a partial trace for {run.trace_id}")
        return read_derivations(data["trace"], phase)


class HistoryHandler(BaseHTTPRequestHandler):
    def do_GET(self):
        url = urlsplit(self.path)
        if url.path not in ("/api/ci-history", "/api/ci-derivations"):
            self.send_error(404)
            return
        try:
            query = parse_qs(url.query)
            if url.path == "/api/ci-history":
                start_ms, end_ms = int(query["from"][0]), int(query["to"][0])
                if not 0 <= start_ms <= end_ms:
                    raise ValueError
            else:
                trace_id = query["trace"][0]
                phase = DERIVATION_PHASES[query["phase"][0]]
                if trace_id != "none" and not TRACE_ID.fullmatch(trace_id):
                    raise ValueError
        except (KeyError, ValueError):
            self.send_error(400, "Missing or invalid CI query parameters")
            return

        try:
            if url.path == "/api/ci-history":
                rows = self.server.history.rows(start_ms, end_ms)
            elif trace_id == "none":
                rows = [{"change": "Nix CI の履歴から Run と工程を選択してください"}]
            else:
                rows = self.server.history.derivations(trace_id, phase)
            if rows is None:
                self.send_error(404, "Run or phase not available in Tempo")
                return
            body = json.dumps({"rows": rows}).encode()
        except (OSError, KeyError, ValueError, TypeError) as error:
            print(f"Could not get CI history from Tempo: {error}", file=sys.stderr, flush=True)
            self.send_error(502, "Could not get CI history from Tempo")
            return
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_request(self, code="-", size="-"):
        pass


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--tempo-url", required=True)
    parser.add_argument("--retention-days", type=int, required=True)
    args = parser.parse_args()
    with HTTPServer(("127.0.0.1", args.port), HistoryHandler) as server:
        server.history = History(args.tempo_url, args.retention_days)
        server.serve_forever()
