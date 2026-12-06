#!/usr/bin/env python3
"""Deterministic kubectl process fixture. This script performs no network IO."""
import json
import os
from pathlib import Path
import sys
import time

args = sys.argv[1:]
root = Path(__file__).resolve().parent
state_path = root / "state.json"
state = json.loads(state_path.read_text()) if state_path.exists() else {}

def value(flag, default=""):
    if flag in args:
        return args[args.index(flag) + 1]
    return next((argument.split("=", 1)[1] for argument in args if argument.startswith(flag + "=")), default)

context = value("--context")
namespace = value("--namespace")
command = next((arg for arg in args if arg in ("get", "auth", "patch", "replace", "port-forward", "exec")), "")
operand = args[args.index(command) + 1] if command else ""

def output(obj):
    print(json.dumps(obj), flush=True)

def fail(message, code=1):
    print(message, file=sys.stderr, flush=True)
    raise SystemExit(code)

patch = json.load(sys.stdin) if command in ("patch", "replace") else None
with (root / "commands.jsonl").open("a") as log:
    log.write(json.dumps({"context": context, "namespace": namespace, "command": command, "args": args, "patch": patch}) + "\n")

if context not in ("dev-fixture", "prod-fixture", "limited-fixture") or namespace not in ("dev", "prod", "restricted"):
    fail("fixture scope mismatch")

def key(name):
    return f"{context}-{namespace}-{name}"

def target(kind, name, version):
    meta = {"name": name, "namespace": namespace, "uid": key(name), "resourceVersion": str(version),
            "annotations": {"deployment.kubernetes.io/revision": "5", "kubectl.kubernetes.io/last-applied-configuration": "retained",
                            "fixture.example/change": "before"}}
    if state.get("replacement"):
        meta["uid"] += "-replacement"
    if state.get("wrong_namespace"):
        meta["namespace"] = "wrong"
    spec = {"replicas": 3, "selector": {"matchLabels": {"app": "fixture"}, "matchExpressions": [
        {"key": "env", "operator": "NotIn", "values": ["test", "old"]}, {"key": "zone", "operator": "Exists"}]},
        "template": {"metadata": {"labels": {"keep": "value"}, "annotations": {"keep": "value"}},
                                      "spec": {"containers": [{"name": "api", "image": "fixture/current:5",
                                                               "ports": [{"name": "template-web", "containerPort": 7070}]}]}}}
    if kind == "services":
        spec["selector"] = {} if state.get("selectorless_service") else {"app": "fixture"}
        spec["clusterIP"] = "None" if state.get("headless_service") else "10.96.0.10"
        spec["ports"] = [{"name": "http", "port": 80, "targetPort": "web"},
                         {"port": 8443, "targetPort": 9443, "protocol": "TCP", "appProtocol": "https"}, {"port": 9900},
                         {"name": "metrics-udp", "port": 9000, "protocol": "UDP"}]
        if state.get("numeric_port_name"):
            spec["ports"][0]["name"] = "8443"
        if state.get("mixed_protocol_ports"):
            spec["ports"].extend([
                {"name": "dns-udp", "port": 53, "targetPort": 5353, "protocol": "UDP"},
                {"name": "dns-tcp", "port": 53, "targetPort": 8053, "protocol": "TCP"},
                {"name": "same-udp", "port": 54, "protocol": "UDP"},
                {"name": "same-tcp", "port": 54, "targetPort": 54, "protocol": "TCP"},
                {"name": "tcp-first", "port": 55, "targetPort": 8055, "protocol": "TCP"},
                {"name": "udp-after", "port": 55, "targetPort": 5355, "protocol": "UDP"},
            ])
    if kind == "pods" and not state.get("no_pod_ports"):
        spec["containers"] = [
            {"name": "api", "ports": [{"name": "web", "containerPort": 8079 if name == "worker-canary" else 8080},
                                       {"name": "stats-udp", "containerPort": 9000, "protocol": "UDP"}]},
            {"name": "metrics", "ports": [{"containerPort": 9100, "protocol": "TCP"}]},
        ]
        if state.get("duplicate_pod_port_names"):
            spec["containers"][1]["ports"][0]["name"] = "web"
        spec["initContainers"] = [
            {"name": "migration", "ports": [{"containerPort": 9200}]},
            {"name": "proxy", "restartPolicy": "Always", "ports": [{"name": "proxy", "containerPort": 9300}]},
        ]
    if state.get("paused"):
        spec["paused"] = True
    status = {"phase": "Running"} if kind == "pods" else {"updateRevision": name + "-active"}
    if kind == "pods" and "terminal_environment" in state:
        spec = {"containers": [{"name": "worker", "image": "fixture/shell"}]}
        status["containerStatuses"] = [{"name": "worker", "ready": True, "restartCount": 0, "state": {"running": {}}}]
    return {"metadata": meta, "spec": spec, "status": status}

if command == "auth":
    if state.get("authorization_failure"):
        fail("Error from server (Forbidden): cannot create selfsubjectaccessreviews")
    verb = args[args.index("can-i") + 1]
    if verb in state.get("denied_verbs", []):
        print("no", flush=True)
        raise SystemExit(1)
    print("yes", flush=True)
elif command == "get":
    if operand == "--raw":
        path = value("--raw").split("/")
        assert path[:5] == ["", "apis", "apps", "v1", "namespaces"] and path[5] == namespace and path[-1] == "scale"
        item = target(path[6], path[7], state.get("version", 88))
        output({"apiVersion": "autoscaling/v1", "kind": "Scale", "metadata": item["metadata"], "spec": {"replicas": 3}})
    elif operand in ("replicasets.apps", "controllerrevisions.apps"):
        assert value("--selector") == "app=fixture,env notin (test,old),zone"
        deployment = operand == "replicasets.apps"
        owner = "worker" if deployment else state.get("history_owner", "db")
        items = []
        for rev, suffix, actual_owner in [(2, "known", key(owner)), (5, "active", key(owner)),
                                         (999, "other-owner", key("other"))]:
            template = {"metadata": {"labels": {"pod-template-hash": "old", "label": "fixture"}},
                        "spec": {"containers": [{"image": f"fixture/worker:{rev}"}]}}
            metadata = {"name": owner + "-" + suffix, "namespace": namespace,
                        "annotations": {"deployment.kubernetes.io/revision": str(rev), "fixture.example/change": "restored"},
                        "ownerReferences": [{"uid": actual_owner, "controller": True}]}
            if deployment:
                items.append({"metadata": metadata, "spec": {"template": template}})
            else:
                template["$patch"] = "replace"
                items.append({"metadata": metadata, "revision": rev, "data": {"spec": {"template": template}}})
        output({"items": items})
    elif operand == "pods":
        assert value("--selector") == "app=fixture,env notin (test,old),zone"
        assert value("--field-selector") == "status.phase=Running"
        names = [] if state.get("no_running_pod") else ["worker-canary", "worker-blue"]
        output({"items": [target("pods", name, 88) for name in names]})
    else:
        kind, name = operand.split("/", 1)
        output(target(kind, name, state.get("version", 88)))
elif command in ("patch", "replace"):
    if state.get("deny_write"):
        fail("Error from server (Forbidden): resource update is forbidden")
    if state.get("conflict"):
        fail("Error from server (Conflict): the object has been modified")
    if state.get("stale_scale") and command == "replace":
        fail("Error from server (Conflict): the object has been modified")
    if state.get("replaced_scale") and command == "replace":
        fail("Error from server (Conflict): Precondition failed: UID in precondition does not match")
    if command == "patch":
        kind, name = operand.split("/", 1)
        assert patch[:2] == [{"op": "test", "path": "/metadata/uid", "value": key(name)},
                            {"op": "test", "path": "/metadata/resourceVersion", "value": "88"}]
        assert "--type=json" in args and "--patch-file=/dev/stdin" in args
    else:
        assert value("--raw") == f"/apis/apps/v1/namespaces/{namespace}/deployments/worker/scale"
        assert value("-f") == "-"
        assert patch["apiVersion"] == "autoscaling/v1" and patch["kind"] == "Scale"
        assert patch["metadata"] == {"name": "worker", "namespace": namespace, "uid": key("worker"), "resourceVersion": "88"}
        assert isinstance(patch["spec"]["replicas"], int)
    print(operand + " updated", flush=True)
elif command == "exec":
    remote = args[args.index("--") + 1:]
    if "terminal_environment" in state:
        terminal_env = state["terminal_environment"]
        if remote == ["printenv", "PS1"]:
            assert "-i" not in args and "-t" not in args
            if state.get("terminal_probe_fails"):
                fail("unable to upgrade connection")
            if "PS1" not in terminal_env:
                fail("command terminated with exit code 1")
            print(terminal_env["PS1"])
            sys.exit(0)
        assert value("--container") == "worker" and "-i" in args and "-t" in args
        assert remote[0] == "/bin/sh"
        if len(remote) > 1:
            assert remote[1] == "-c" and remote[3:] == ["leo-deck", "worker"]
        os.execve(remote[0], remote, {"PATH": "/usr/bin:/bin", "HOME": str(root), "TERM": "vt100", **terminal_env})
    assert remote == ["/bin/sh"], "kubectl flags reached the remote shell"
    assert value("--container") == "worker" and "-i" in args and "-t" in args
    print("fixture-shell-ready", flush=True)
    print("fixture-received:" + sys.stdin.readline().strip(), flush=True)
elif command == "port-forward":
    if state.get("deny_stream"):
        fail("Error from server (Forbidden): pods/portforward is forbidden")
    if state.get("port_conflict"):
        fail("Unable to listen on port: address already in use")
    if state.get("no_running_pod"):
        fail("error: timed out waiting for the condition")
    assert "--address=127.0.0.1" in args
    assert "--request-timeout=0" in args
    local, remote = args[args.index(operand) + 1].split(":")
    local = local or "52643"
    remote = {"http": "8080", "web": "8079" if operand == "pods/worker-canary" else "8080",
              "8443": "9443" if operand.startswith("services/") else "8443", "proxy": "9300"}.get(remote, remote)
    (root / "stream.pid").write_text(str(os.getpid()))
    print(f"Forwarding from 127.0.0.1:{local} -> {remote}", flush=True)
    time.sleep(30)
else:
    fail("unhandled fixture invocation")
