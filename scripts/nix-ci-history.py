"""Serve CI duration comparisons from the spans already stored in Tempo."""

import argparse
from collections import defaultdict
from dataclasses import dataclass
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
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
PHASES = (
    "nix flake update",
    "nix flake check",
    "nix build",
    "Publish signed closures",
    "nix store verify",
)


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
    durations = {"Job 全体": end - start}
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


def comparison_rows(runs, start_ms, end_ms):
    successful = defaultdict(list)
    for run in sorted(runs, key=lambda run: run.end, reverse=True):
        if run.result == "success":
            successful[run.repository, run.job].append(run)

    visible = sorted(
        (run for run in runs if start_ms <= run.start // 1_000_000 <= end_ms),
        key=lambda run: run.start, reverse=True,
    )
    rows = []
    for run in visible[:DISPLAY_LIMIT]:
        previous = next(
            (candidate for candidate in successful[run.repository, run.job]
             if candidate.start < run.start and candidate.end <= run.start),
            None,
        )
        current_link = explore_link(run)
        comparison_link = explore_link(run, previous) if previous else None
        for phase, duration in run.durations.items():
            baseline = previous.durations.get(phase) if previous else None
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
            })
    return rows


class History:
    def __init__(self, tempo_url, retention_days):
        self.tempo_url = tempo_url
        self.retention_seconds = retention_days * 86400
        self.cache_until = 0
        self.runs = []

    def rows(self, start_ms, end_ms):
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
        return comparison_rows(self.runs, start_ms, end_ms)


class HistoryHandler(BaseHTTPRequestHandler):
    def do_GET(self):
        url = urlsplit(self.path)
        if url.path != "/api/ci-history":
            self.send_error(404)
            return
        try:
            query = parse_qs(url.query)
            start_ms, end_ms = int(query["from"][0]), int(query["to"][0])
            if not 0 <= start_ms <= end_ms:
                raise ValueError
        except (KeyError, ValueError):
            self.send_error(400, "Expected an ordered from/to range in epoch milliseconds")
            return

        try:
            body = json.dumps({"rows": self.server.history.rows(start_ms, end_ms)}).encode()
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
