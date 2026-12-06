#!/usr/bin/env python3
"""Isolated resource operations fixture. No kubectl install or network is used."""
import json
from pathlib import Path
import sys

args = sys.argv[1:]
root = Path(__file__).resolve().parent
state_file = root / "mutation-state.json"
state = json.loads(state_file.read_text()) if state_file.exists() else {}


def argument(flag, default=""):
    return args[args.index(flag) + 1] if flag in args else default


def emit(value):
    print(json.dumps(value))


def fail(message):
    print(message, file=sys.stderr)
    raise SystemExit(1)


def save_state():
    staged = state_file.with_suffix(".tmp")
    staged.write_text(json.dumps(state))
    staged.replace(state_file)


if "config" in args:
    emit({"current-context": "dev-fixture", "contexts": [
        {"name": name, "context": {"cluster": name, "namespace": "qa", "user": "fixture"}}
        for name in ("dev-fixture", "prod-fixture")
    ]})
    raise SystemExit()

context = argument("--context")
namespace = argument("--namespace")
command = next((item for item in args if item in (
    "api-resources", "get", "describe", "top", "auth", "patch", "delete", "create"
)), "")
operand = args[args.index(command) + 1] if command and args.index(command) + 1 < len(args) and command != "api-resources" else ""
payload = json.load(sys.stdin) if command in ("patch", "delete", "create") else None
with (root / "mutation-calls.jsonl").open("a") as log:
    log.write(json.dumps({"context": context, "namespace": namespace, "command": command, "args": args,
                          "payload": payload}) + "\n")

if context not in ("dev-fixture", "prod-fixture") or namespace not in ("", "qa", "other"):
    fail("fixture scope mismatch")


def key(kind, ns=namespace):
    return f"{context}/{ns}/{kind}"


def uid(kind, ns=namespace):
    return f"{context}-{ns}-{kind}-worker"


def object_for(kind, ns=namespace):
    version = state.get(key(kind, ns) + "/version", 11)
    pod = {"containers": [{"name": "server", "image": "fixture/server:1"}], "restartPolicy": "Never"}
    if kind == "Deployment":
        spec = {"replicas": state.get(key(kind, ns) + "/replicas", 2),
                "selector": {"matchLabels": {"app": "demo"}},
                "template": {"metadata": {"labels": {"app": "demo"}}, "spec": {"containers": pod["containers"]}}}
    elif kind == "CronJob":
        spec = {"schedule": "0 0 * * *", "jobTemplate": {"metadata": {"labels": {"kind": "manual"}},
                                                         "spec": {"template": {"spec": pod}}}}
    elif kind == "Pod":
        spec = pod
    else:
        spec = {"payload": ["array", {"safe": True}]}
    result = {"apiVersion": {"Deployment": "apps/v1", "CronJob": "batch/v1", "Pod": "v1",
                           "Widget": "example.test/v1"}[kind],
            "kind": kind, "metadata": {"name": "worker", "namespace": ns, "uid": uid(kind, ns),
                "resourceVersion": str(version), "creationTimestamp": "2026-11-26T00:00:00Z",
                "annotations": {"app.example/note": "fixture",
                                "kubectl.kubernetes.io/last-applied-configuration": "preserve-me"}},
            "spec": spec, "status": {"phase": "Running"}}
    if kind == "Pod":
        result["metadata"]["ownerReferences"] = [{"kind": "ReplicaSet", "name": "worker-75f", "controller": True}]
    return result


if command == "api-resources":
    emit({"kind": "APIResourceList", "resources": [
        {"name": "widgets", "group": "example.test", "version": "v1", "kind": "Widget", "namespaced": True}
    ]})
elif command == "auth":
    if context == "prod-fixture":
        print("no")
        raise SystemExit(1)
    print("yes")
elif command == "get":
    groups = {"deployments": "Deployment", "cronjobs": "CronJob", "pods": "Pod", "widgets": "Widget"}
    resource_type = operand.split("/", 1)[0].split(".", 1)[0]
    if resource_type == "namespaces":
        print("qa\nother")
    elif resource_type in groups:
        kind = groups[resource_type]
        scope = namespace or "qa"
        if state.get(key(kind, scope) + "/deleted"):
            if "/" in operand:
                fail("Error from server (NotFound): worker not found")
            emit({"items": []})
            raise SystemExit()
        obj = object_for(kind, scope)
        if "/" not in operand:
            emit({"items": [obj]})
        elif ".metadata.resourceVersion" in argument("-o"):
            print("\n".join((obj["apiVersion"], kind, "worker", scope, obj["metadata"]["uid"],
                             obj["metadata"]["resourceVersion"])))
        else:
            emit(obj)
    else:
        emit({"items": []})
elif command == "top":
    print("worker 1m 2Mi")
elif command == "patch":
    assert context == "dev-fixture" and namespace == "qa"
    kind = "Widget" if operand == "widgets.v1.example.test/worker" else "Deployment"
    assert operand in ("deployments.v1.apps/worker", "widgets.v1.example.test/worker")
    assert "--patch-file=/dev/stdin" in args and "--type=json" in args
    if state.pop("conflict_patch_once", False):
        state[key(kind) + "/version"] = 12
        save_state()
        fail("Error from server (Conflict): testing value /metadata/resourceVersion failed")
    obj = object_for(kind)
    assert payload[:2] == [{"op": "test", "path": "/metadata/uid", "value": uid(kind)},
                           {"op": "test", "path": "/metadata/resourceVersion", "value": obj["metadata"]["resourceVersion"]}]
    assert all(item["path"] != "/status" for item in payload)
    for change in payload[2:]:
        if change["path"] == "/spec" and kind == "Deployment":
            state[key(kind) + "/replicas"] = change["value"]["replicas"]
    state[key(kind) + "/version"] = int(obj["metadata"]["resourceVersion"]) + 1
    save_state()
    emit(object_for(kind))
elif command == "delete":
    assert context == "dev-fixture" and namespace == "qa"
    assert argument("--raw") == "/api/v1/namespaces/qa/pods/worker"
    obj = object_for("Pod")
    assert payload == {"apiVersion": "v1", "kind": "DeleteOptions", "propagationPolicy": "Background",
                       "preconditions": {"uid": uid("Pod"), "resourceVersion": obj["metadata"]["resourceVersion"]}}
    state[key("Pod") + "/deleted"] = True
    save_state()
    emit({"kind": "Status", "status": "Success"})
elif command == "create":
    assert context == "dev-fixture" and namespace == "qa"
    assert argument("--raw") == "/apis/batch/v1/namespaces/qa/jobs"
    assert payload["metadata"]["namespace"] == "qa"
    assert payload["metadata"]["name"].startswith("worker-manual-")
    assert payload["metadata"]["ownerReferences"][0]["uid"] == uid("CronJob")
    assert payload["spec"] == object_for("CronJob")["spec"]["jobTemplate"]["spec"]
    emit(payload)
else:
    fail("unhandled fixture command")
