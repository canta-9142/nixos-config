"""Trace the cache workflow without changing command stdout or exit status."""

import json
import os
import re
import secrets
import signal
import subprocess
import sys
import threading
import time
import urllib.request
from pathlib import Path


# Nix and Lix ActivityType values. A substitution goal and its transfer can overlap.
ACTIVITY_TYPES = {
    100: "copy",
    101: "transfer",
    105: "build",
    108: "substitution",
}
SERVICE = "nix-cache-ci"
OTLP_BATCH_SIZE = 128
HEARTBEAT_SECONDS = 5


def warn(message):
    print(f"nix-ci-trace: {message}", file=sys.stderr, flush=True)


def otlp_attributes(attributes):
    return [
        {"key": key, "value": {"stringValue": value}}
        for key, value in attributes.items()
        if value
    ]


def export_spans(endpoint, spans):
    if not endpoint:
        return
    try:
        for offset in range(0, len(spans), OTLP_BATCH_SIZE):
            envelope = {
                "resourceSpans": [{
                    "resource": {"attributes": otlp_attributes({"service.name": SERVICE})},
                    "scopeSpans": [{
                        "scope": {"name": SERVICE},
                        "spans": spans[offset:offset + OTLP_BATCH_SIZE],
                    }],
                }],
            }
            request = urllib.request.Request(
                endpoint,
                data=json.dumps(envelope).encode(),
                headers={"Content-Type": "application/json"},
            )
            with urllib.request.urlopen(request, timeout=2) as response:
                body = response.read()
            result = json.loads(body) if body else {}
            if result.get("partialSuccess", {}).get("rejectedSpans", "0") not in ("0", 0):
                warn("Collector rejected some spans")
    except (OSError, ValueError) as error:
        warn(f"could not send spans: {error}")


def metric_labels(labels):
    # Prometheus label escaping supports backslash, double quote and newline.
    def quote(value):
        return '"' + value.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n") + '"'

    return "{" + ",".join(f"{key}={quote(value)}" for key, value in labels.items()) + "}"


class Scope:
    def __init__(self, kind, name):
        parent = re.fullmatch(r"00-([0-9a-f]{32})-([0-9a-f]{16})-[0-9a-f]{2}", os.environ.get("TRACEPARENT", ""))
        self.trace_id, self.parent_id = secrets.token_hex(16), ""
        if parent and kind != "job" and int(parent[1], 16) and int(parent[2], 16):
            self.trace_id, self.parent_id = parent[1], parent[2]
        self.span_id = secrets.token_hex(8)
        self.name = name
        self.kind = kind
        self.started = time.time_ns()
        self.fields = {
            "repository": os.environ.get("GITHUB_REPOSITORY", ""),
            "run_id": os.environ.get("GITHUB_RUN_ID", ""),
            "run_number": os.environ.get("GITHUB_RUN_NUMBER", ""),
            "ci_job": name if kind == "job" else os.environ.get("NIX_CI_JOB", ""),
            "attempt": os.environ.get("GITHUB_RUN_ATTEMPT") or "1",
            "commit": os.environ.get("GITHUB_SHA", ""),
        }
        self.attributes = {
            "ci.repository": self.fields["repository"],
            "ci.run_id": self.fields["run_id"],
            "ci.run_number": self.fields["run_number"],
            "ci.job": self.fields["ci_job"],
            "ci.attempt": self.fields["attempt"],
            "ci.commit": self.fields["commit"],
            "ci.scope": kind,
        }
        directory = os.environ.get("NIX_CI_METRICS_DIR")
        self.metrics = Path(directory) / f"{self.span_id}.prom" if directory else None
        self.active = {}
        self.spans = []
        self.lock = threading.Lock()
        self.done = threading.Event()

    def labels(self, **extra):
        return metric_labels({
            **self.fields,
            "trace_id": self.trace_id,
            "scope_id": self.span_id,
            **extra,
        })

    def write_metrics(self):
        if self.metrics is None:
            return
        with self.lock:
            lines = [
                f"nix_ci_scope_heartbeat_seconds{self.labels()} {time.time():.6f}\n",
                "nix_ci_activity_started_seconds"
                f"{self.labels(kind=self.kind, activity=self.name, activity_id=self.span_id)} "
                f"{self.started / 1e9:.6f}\n",
            ]
            for span_id, kind, name, started in self.active.values():
                labels = self.labels(kind=kind, activity=name, activity_id=span_id)
                lines.append(f"nix_ci_activity_started_seconds{labels} {started / 1e9:.6f}\n")
            temporary = self.metrics.with_suffix(".tmp")
            try:
                with temporary.open("w", encoding="utf-8") as stream:
                    stream.write("".join(lines))
                    os.fchmod(stream.fileno(), 0o644)
                temporary.replace(self.metrics)
            except OSError as error:
                warn(f"could not write live metrics: {error}")
                self.remove_metrics()
                self.metrics = None

    def remove_metrics(self):
        try:
            self.metrics.unlink(missing_ok=True)
            self.metrics.with_suffix(".tmp").unlink(missing_ok=True)
        except OSError as error:
            warn(f"could not remove live metrics: {error}")

    def heartbeat(self):
        while not self.done.wait(HEARTBEAT_SECONDS):
            self.write_metrics()

    def span(self, span_id, parent_id, name, started, ended, attributes, status=0):
        span = {
            "traceId": self.trace_id,
            "spanId": span_id,
            "name": name,
            "kind": 1,
            "startTimeUnixNano": str(started),
            "endTimeUnixNano": str(max(ended, started)),
            "attributes": otlp_attributes(attributes),
            "status": {"code": status},
        }
        if parent_id:
            span["parentSpanId"] = parent_id
        return span

    def end_activity(self, activity, ended, incomplete=False):
        span_id, kind, name, started = activity
        self.spans.append(self.span(
            span_id, self.span_id, f"Nix {kind}: {name}", started, ended,
            {"nix.activity": kind, "nix.target": name, "nix.incomplete": "true" if incomplete else ""},
        ))

    def record(self, line):
        if not line.startswith("@nix "):
            sys.stderr.write(line)
            return
        try:
            event = json.loads(line[5:])
        except ValueError:
            sys.stderr.write(line)
            return
        if not isinstance(event, dict):
            return
        action, activity_id = event.get("action"), event.get("id")
        fields = event.get("fields")
        if not isinstance(fields, list):
            fields = []
        if action == "msg" and isinstance(event.get("msg"), str):
            print(event["msg"], file=sys.stderr, flush=True)
        elif action == "result" and event.get("type") in (101, 107) and fields:
            print(fields[0], file=sys.stderr, flush=True)
        elif isinstance(activity_id, int):
            self.record_activity(action, activity_id, event.get("type"), fields)

    def record_activity(self, action, activity_id, activity_type, fields):
        now = time.time_ns()
        with self.lock:
            if action == "start" and isinstance(activity_type, int) and activity_type in ACTIVITY_TYPES:
                kind = ACTIVITY_TYPES[activity_type]
                target = fields[0] if fields and isinstance(fields[0], str) else kind
                # URLs and builder output can contain credentials. Retain the activity type only.
                if kind == "transfer" or not target.startswith("/nix/store/"):
                    target = kind
                self.active[activity_id] = (secrets.token_hex(8), kind, target, now)
            elif action == "stop" and activity_id in self.active:
                self.end_activity(self.active.pop(activity_id), now)

    def run(self, command):
        env = {**os.environ, "TRACEPARENT": f"00-{self.trace_id}-{self.span_id}-01"}
        if self.kind == "job":
            env["NIX_CI_JOB"] = self.fields["ci_job"]
        if self.kind == "nix":
            command = [command[0], "--log-format", "internal-json", *command[1:]]
        self.write_metrics()
        heartbeat = threading.Thread(target=self.heartbeat)
        heartbeat.start()
        code = 127
        try:
            process = subprocess.Popen(
                command, env=env,
                stderr=subprocess.PIPE if self.kind == "nix" else None,
                text=True, errors="replace",
            )
            previous_handlers = {
                sig: signal.signal(sig, lambda received, _frame: process.send_signal(received))
                for sig in (signal.SIGINT, signal.SIGTERM)
            }
            try:
                if process.stderr is not None:
                    with process.stderr:
                        for line in process.stderr:
                            self.record(line)
                code = process.wait()
            finally:
                for sig, handler in previous_handlers.items():
                    signal.signal(sig, handler)
        except FileNotFoundError as error:
            warn(str(error))
        except PermissionError as error:
            warn(str(error))
            code = 126
        finally:
            self.done.set()
            heartbeat.join()
            self.finish(code)
        return code if code >= 0 else 128 - code

    def finish(self, code):
        ended = time.time_ns()
        if self.metrics is not None:
            self.remove_metrics()
        for activity in self.active.values():
            self.end_activity(activity, ended, incomplete=True)
        result = "success" if code == 0 else "cancelled" if code < 0 else "failure"
        self.spans.append(self.span(
            self.span_id, self.parent_id, self.name, self.started, ended,
            {**self.attributes, "ci.result": result, "process.exit_code": str(code)},
            status=1 if code == 0 else 2,
        ))
        export_spans(os.environ.get("NIX_CI_OTLP_ENDPOINT"), self.spans)


def main():
    if len(sys.argv) < 4 or sys.argv[1] not in ("job", "step", "nix"):
        raise SystemExit("usage: nix-ci-trace {job|step|nix} NAME COMMAND [ARG ...]")
    kind, name, *command = sys.argv[1:]
    return Scope(kind, name).run(command)


if __name__ == "__main__":
    sys.exit(main())
