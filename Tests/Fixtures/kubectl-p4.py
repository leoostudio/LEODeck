#!/usr/bin/env python3
"""P4 fixture layered over the offline P3 fixture."""
import json
import os
from pathlib import Path
import re
import signal
import sys
import time
from urllib.parse import urlsplit

root = Path(__file__).resolve().parent
args = sys.argv[1:]


def flag(key, default=""):
    return args[args.index(key) + 1] if key in args else default


context = flag("--context")
namespace = flag("--namespace")
dev = context == "dev-fixture"
state_file = root / "p4-state.json"
state = json.loads(state_file.read_text()) if state_file.exists() else {}


def emit(value):
    print(json.dumps(value), flush=True)


def record(operation, **extra):
    with (root / "p4-audit.jsonl").open("a") as audit:
        audit.write(json.dumps({"operation": operation, "context": context, "namespace": namespace, **extra}) + "\n")


def fail(reason):
    print(reason, file=sys.stderr, flush=True)
    raise SystemExit(1)


def cron(name):
    saved = state.get(name, {}) if dev else {}
    result = {"kind": "CronJob", "apiVersion": "batch/v1", "metadata": {
        "name": name, "namespace": "qa", "uid": f"{context}-qa-CronJob-{name}",
        "resourceVersion": str(saved.get("version", 17)), "creationTimestamp": "2026-11-26T00:00:00Z",
        "labels": {"app": "reporting", "tier.level": "batch"}},
        "status": {"lastScheduleTime": "2026-11-26T00:20:00Z"},
        "spec": {"schedule": saved.get("schedule", "*/5 * * * *" if dev else "20 * * * *"), "timeZone": "Etc/UTC",
                 "suspend": saved.get("suspend", False), "jobTemplate": {"spec": {"template": {"spec": {
                     "restartPolicy": "Never", "containers": [{"name": "run", "image": "fixture/report"}]}}}}}}
    if name == "report-z":
        result["spec"].update(suspend=saved.get("suspend", True), successfulJobsHistoryLimit=0,
                              failedJobsHistoryLimit=2, startingDeadlineSeconds=120)
        result["spec"]["jobTemplate"]["spec"]["ttlSecondsAfterFinished"] = 480
    return result

def job(name, owner_uid, hour, manual, start_minute=None):
    return {"kind": "Job", "apiVersion": "batch/v1", "metadata": {
        "name": name, "namespace": "qa", "uid": f"{context}-qa-Job-{name}",
        "creationTimestamp": f"2026-11-26T{hour:02}:00:00Z",
        "annotations": {"cronjob.kubernetes.io/instantiate": "manual"} if manual else {},
        "ownerReferences": [{"apiVersion": "batch/v1", "kind": "CronJob", "name": "nightly",
                             "uid": owner_uid, "controller": True}]},
        "spec": {"template": {f"field{i}": i for i in range(129)}},
        "status": {"startTime": f"2026-11-26T{hour:02}:{start_minute:02}:00Z"} if start_minute is not None else {}}


names = ("nightly", "report-a", "report-z") if dev else ("nightly", "prod-only")
command = next((item for item in args if item in ("get", "patch", "auth", "port-forward")), "")
target = args[args.index(command) + 1] if command and args.index(command) + 1 < len(args) else ""
raw = urlsplit(flag("--raw"))
if command == "get" and (target.startswith("cronjobs") or raw.path.endswith("/cronjobs")):
    if context not in ("dev-fixture", "prod-fixture"):
        fail("invalid fixture Context")
    _, _, name = target.partition("/")
    if name:
        record("cron-get", resource=name)
        if namespace != "qa" or name not in names:
            fail("Error from server (NotFound): CronJob not found")
        if name == "report-a" and state.get(name, {}).get("suspend"):
            fail("Unable to connect to the server: context deadline exceeded")
        row = cron(name)
        if ".metadata.resourceVersion" in flag("-o"):
            metadata = row["metadata"]
            print("\n".join((row["apiVersion"], row["kind"], name, namespace,
                             metadata["uid"], metadata["resourceVersion"])))
        else:
            emit(row)
    else:
        if raw.query:
            emit({"type": "BOOKMARK", "object": {"metadata": {"resourceVersion": "24"}}})
            time.sleep(45)
        else:
            emit({"metadata": {"resourceVersion": "24"},
                  "items": [cron(name) for name in names] if namespace != "ops" and "/namespaces/ops" not in raw.path else []})
elif command == "get" and target == "jobs":
    assert namespace == "qa"
    owner = cron("nightly")["metadata"]["uid"]
    emit({"items": [job("nightly-old-manual", owner, 1, True, 5), job("nightly-new-manual", owner, 2, True),
                    job("nightly-scheduled", owner, 3, False, 15 if not dev else None),
                    job("nightly-stale-manual", "old-uid", 4, True, 5)]})
elif command == "get" and target == "secrets/tls":
    assert namespace == "qa"
    if not dev:
        fail("Error from server (Forbidden): fixture secret cannot be read")
    template = flag("-o")
    identity = r'''go-template={{.metadata.name}}{{"\n"}}{{.metadata.namespace}}{{"\n"}}{{.metadata.uid}}{{"\n"}}'''
    assert template.startswith(identity)
    prefix = f"tls\nqa\n{context}-qa-Secret-tls\n"
    fields = template.removeprefix(identity)
    values = {"token": "Zml4dHVyZS10b2tlbg==", "binary": "/wA=", "empty": ""}
    if fields == r'''{{range $key, $value := .data}}{{$key}}{{"\n"}}{{end}}''':
        print(prefix + "\n".join(values) + "\n", end="", flush=True)
    else:
        opening = '{{range $key, $value := .data}}{{if eq $key "'
        closing = r'''"}}present{{"\n"}}{{$value}}{{end}}{{end}}'''
        assert fields.startswith(opening) and fields.endswith(closing)
        key = fields.removeprefix(opening).removesuffix(closing)
        assert re.fullmatch(r"[a-zA-Z0-9._-]+", key), "the caller must select exactly one key"
        print(prefix + ("present\n" + values[key] if key in values else ""), end="", flush=True)
elif command == "auth" and any("cronjobs.batch/" in item or item == "pods/web" for item in args):
    record("auth", args=args)
    print("yes" if dev else "no", flush=True)
    raise SystemExit(0 if dev else 1)
elif command == "patch" and target.startswith("cronjobs."):
    name = target.split("/")[-1]
    body = sys.stdin.read()
    assert r"\/" not in body, "kubectl's patch-file YAML reader rejects escaped JSON Pointer slashes"
    patch = json.loads(body)
    record("cron-patch", resource=name, patch=patch)
    if not dev or namespace != "qa" or name not in names:
        fail("Error from server (Forbidden): cannot patch cronjobs")
    before = cron(name)["metadata"]
    assert patch[0] == {"op": "test", "path": "/metadata/uid", "value": before["uid"]}
    if patch[1] != {"op": "test", "path": "/metadata/resourceVersion", "value": before["resourceVersion"]}:
        fail("Error from server (Conflict): testing value /metadata/resourceVersion failed")
    assert len(patch) == 3 and patch[2]["op"] == "add" and patch[2]["path"] in ("/spec/suspend", "/spec/schedule")
    field = patch[2]["path"].rsplit("/", 1)[1]
    saved = state.setdefault(name, {})
    saved.update({field: patch[2]["value"], "version": int(before["resourceVersion"]) + 1})
    tmp = state_file.with_suffix(".tmp")
    tmp.write_text(json.dumps(state))
    tmp.replace(state_file)
    if name == "report-a":
        fail("Unable to connect to the server: context deadline exceeded")
    emit(cron(name))
elif command == "port-forward":
    assert dev and namespace == "qa" and target == "pods/web" and "--address=127.0.0.1" in args
    port = args[args.index(target) + 1]
    def stop(*_):
        record("forward-stop", port=port)
        raise SystemExit()
    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGHUP, stop)
    record("forward-start", port=port)
    local, remote = port.split(":")
    print("Forwarding from 127.0.0.1:" + (local or "53080") + " -> " + remote, flush=True)
    while True:
        time.sleep(1)
else:
    fixture = root / "kubectl-p3.py"
    os.execv(sys.executable, [sys.executable, str(fixture)] + args)
