#!/usr/bin/env python3
import json
import os
from pathlib import Path
import sys
import time
from urllib.parse import urlparse, parse_qs

root = Path(os.environ["BATCH_ARCHIVE_FIXTURE"])
args = sys.argv[1:]
created = (root / "created").read_text()
namespace = "batch"
cron = {"kind": "CronJob", "name": "nightly", "uid": "cron-1", "controller": True}


def phase():
    return (root / "phase").read_text().strip()


def meta(name, uid, version, owner=None, stamp=created):
    item = dict(name=name, namespace=namespace, uid=uid, resourceVersion=str(version), creationTimestamp=stamp)
    if owner:
        item["ownerReferences"] = [owner]
    return item


def job(name, uid, version=1, *, failed=False, old=False, source=cron):
    status = {"conditions": [{"type": "Failed", "status": "True"}]} if failed else {"active": 1}
    return {
        "metadata": meta(name, uid, version, source, "2020-01-01T00:00:00Z" if old else created),
        "spec": {"template": {"spec": {"containers": [{"name": "worker", "image": "example/worker"}]}}},
        "status": status,
    }


def pod(name, uid, version, state, job_name="nightly-manual", job_uid="manual-1", restarts=0):
    owner = dict(name=job_name, uid=job_uid, kind="Job", controller=True)
    container = {"name": "worker", "restartCount": restarts, "state": state}
    if restarts:
        container["lastState"] = {"terminated": {"reason": "Error", "exitCode": 1}}
    return {
        "metadata": meta(name, uid, version, owner),
        "spec": {"nodeName": "worker-01", "containers": [{"name": "worker", "image": "example/worker"}]},
        "status": {"phase": "Running", "containerStatuses": [container]},
    }


running = {"running": {"startedAt": created}}
exited = {"terminated": {"reason": "Error", "exitCode": 1}}
first = pod("first-pod", "pod-1", 1, running)
failed = pod("first-pod", "pod-1", 2, exited)
retry = pod("retry-pod", "pod-2", 3, running)
scheduled = job("nightly-scheduled", "scheduled-1", 7)
old = job("nightly-old", "old-1", old=True)
foreign = job("nightly-foreign", "foreign-1", source={**cron, "uid": "cron-other"})
scheduled_pod = pod("scheduled-pod", "pod-3", 7, exited, "nightly-scheduled", "scheduled-1", restarts=1)


def send(value):
    print(json.dumps(value), flush=True)


def event(kind, item):
    send({"type": kind, "object": item})


def pause_until(*values):
    while phase() not in values:
        time.sleep(0.03)


if "logs" in args:
    name = next(arg.split("/", 1)[1] for arg in args if arg.startswith("pod/"))
    if name == "first-pod":
        if not any(arg.startswith("--since-time=") for arg in args):
            for number in range(3100):
                print(f"{created} payload {number:04d} " + "a" * 160)
        print(f"{created} first attempt output", flush=True)
        if "--follow=true" in args:
            pause_until("retry", "loss", "removed")
    elif name == "retry-pod":
        if phase() in ("loss", "removed"):
            print("node is unreachable", file=sys.stderr)
            sys.exit(1)
        print(f"{created} retry output before shutdown", flush=True)
        pause_until("loss", "removed")
        print("node is unreachable", file=sys.stderr)
        sys.exit(1)
    elif name == "scheduled-pod":
        line = "previous instance output" if "--previous=true" in args else "short job already terminated"
        print(f"{created} {line}", flush=True)
    else:
        sys.exit(1)
elif "--raw" in args:
    url = urlparse(args[args.index("--raw") + 1])
    query = parse_qs(url.query)
    is_pods = url.path.endswith("/pods")
    current = phase()
    if "watch" not in query:
        if is_pods:
            items = {"initial": [first], "retry": [failed, retry], "loss": [failed, retry], "removed": [], "scheduled": [scheduled_pod]}
        else:
            manual = job("nightly-manual", "manual-1")
            items = {"initial": [manual], "retry": [manual], "loss": [manual], "removed": [old, foreign],
                     "scheduled": [old, foreign, scheduled]}
        version = {"initial": 1, "retry": 3, "loss": 3, "removed": 6, "scheduled": 7}[current]
        send({"metadata": {"resourceVersion": str(version)}, "items": items[current]})
    else:
        version = int(query["resourceVersion"][0])
        if version < 3:
            pause_until("retry", "loss", "removed", "scheduled")
            if is_pods:
                event("MODIFIED", failed)
                event("ADDED", retry)
        if version < 6:
            pause_until("removed", "scheduled")
            if is_pods:
                for ident, name, v in [("pod-1", "first-pod", 5), ("pod-2", "retry-pod", 6)]:
                    event("DELETED", pod(name, ident, v, exited if ident == "pod-1" else running))
            else:
                event("DELETED", job("nightly-manual", "manual-1", 6, failed=True))
        if version < 7:
            pause_until("scheduled")
            event("ADDED", scheduled_pod if is_pods else scheduled)
        while True:
            time.sleep(0.1)
elif "get" in args:
    name = next((arg.split("/", 1)[1] for arg in args if arg.startswith("pod/") or arg.startswith("pods/")), None)
    if name == "first-pod" and phase() not in ("removed", "scheduled"):
        send(first if phase() == "initial" else failed)
    elif name == "retry-pod" and phase() in ("retry", "loss"):
        send(retry)
    elif name == "scheduled-pod" and phase() == "scheduled":
        send(scheduled_pod)
    else:
        print("Error from server (NotFound)", file=sys.stderr)
        sys.exit(1)
else:
    sys.exit(1)
