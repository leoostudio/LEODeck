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
        pod["containers"][0]["image"] = state.get(key(kind, ns) + "/image", "fixture/server:1")
        pod["containers"][0]["imagePullPolicy"] = "Always"
        spec = {"replicas": state.get(key(kind, ns) + "/replicas", 2),
                "selector": {"matchLabels": {"app": "demo"}},
                "template": {"metadata": {"labels": {"app": "demo"}}, "spec": {"containers": pod["containers"]}}}
    elif kind == "CronJob":
        spec = {"schedule": "0 0 * * *", "jobTemplate": {"metadata": {"labels": {"kind": "manual"}},
                                                         "spec": {"template": {"spec": pod}}}}
    elif kind == "Pod":
        spec = pod
    elif kind == "Ingress":
        spec = state.get(key(kind, ns) + "/spec", {
            "ingressClassName": "external",
            "rules": [{"host": "shop.example.com", "http": {"paths": [
                {"path": "/api", "pathType": "Prefix", "backend": {
                    "service": {"name": "shop-api", "port": {"number": 8080}}}},
                {"path": "/assets", "pathType": "Exact", "backend": {
                    "resource": {"apiGroup": "example.test", "kind": "Bucket", "name": "assets"}}}
            ]}}, {"http": {"paths": [
                {"pathType": "ImplementationSpecific", "backend": {
                    "service": {"name": "shop-web", "port": {"name": "http"}}}}
            ]}}],
            "tls": [{"secretName": "shop-tls", "hosts": ["shop.example.com"]}, {"secretName": "default-tls"}],
            "fixtureUnrelated": {"enabled": True}
        })
    elif kind == "Node":
        spec = {"unschedulable": False}
    elif kind == "Namespace":
        spec = {"finalizers": ["kubernetes"]}
    elif kind == "ResourceQuota":
        spec = state.get(key(kind, ns) + "/spec", {"hard": {"pods": "8", "requests.cpu": "2"}, "scopes": ["NotBestEffort"]})
    elif kind == "HorizontalPodAutoscaler":
        spec = state.get(key(kind, ns) + "/spec", {
            "minReplicas": 2, "maxReplicas": 7,
            "scaleTargetRef": {"apiVersion": "apps/v1", "kind": "Deployment", "name": "worker"},
            "metrics": [
                {"type": "Resource", "resource": {"name": "cpu", "target": {"type": "Utilization", "averageUtilization": 65}}},
                {"type": "External", "external": {"metric": {"name": "queue-depth", "selector": {"matchLabels": {"queue": "payments"}}},
                                                  "target": {"type": "AverageValue", "averageValue": "150"}}},
            ],
            "behavior": {"scaleDown": {"stabilizationWindowSeconds": 240, "policies": [{"type": "Pods", "value": 2, "periodSeconds": 30}]}},
        })
    else:
        spec = state.get(key(kind, ns) + "/spec", {"payload": ["array", {"safe": True}]})
    result = {"apiVersion": {"Deployment": "apps/v1", "CronJob": "batch/v1", "Pod": "v1",
                           "Widget": "example.test/v1", "Ingress": "networking.k8s.io/v1",
                           "Node": "v1", "Namespace": "v1", "ResourceQuota": "v1", "HorizontalPodAutoscaler": "autoscaling/v2"}[kind],
            "kind": kind, "metadata": {"name": "worker", "namespace": ns, "uid": uid(kind, ns),
                "resourceVersion": str(version), "creationTimestamp": "2026-11-26T00:00:00Z",
                "annotations": {"app.example/note": "fixture",
                                "kubectl.kubernetes.io/last-applied-configuration": "preserve-me"}},
            "spec": spec, "status": {"phase": "Running"}}
    if kind == "Pod":
        result["metadata"]["ownerReferences"] = [{"kind": "ReplicaSet", "name": "worker-75f", "controller": True}]
    if kind in ("Widget", "Node", "Namespace"):
        result["metadata"].update(state.get(key(kind, ns) + "/metadata", {}))
    if kind in ("Node", "Namespace"):
        result["metadata"].setdefault("labels", {"kubernetes.io/metadata.name": "worker", "team": "platform"})
    if kind == "Namespace":
        result["status"] = {"phase": "Active"}
    if kind == "ResourceQuota":
        result["status"] = {"used": {"pods": "3", "requests.cpu": "800m"}, "hard": spec["hard"]}
    if kind == "HorizontalPodAutoscaler":
        result["status"] = {"currentReplicas": 4, "desiredReplicas": 5, "currentMetrics": [
            {"type": "External", "external": {"metric": {"name": "queue-depth", "selector": {"matchLabels": {"queue": "payments"}}},
                                             "current": {"averageValue": "175"}}},
            {"type": "Resource", "resource": {"name": "cpu", "current": {"averageUtilization": 76}}},
        ], "conditions": [{"type": "ScalingActive", "status": "True"}]}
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
    groups = {"deployments": "Deployment", "cronjobs": "CronJob", "pods": "Pod", "widgets": "Widget",
              "ingresses": "Ingress", "nodes": "Node", "namespaces": "Namespace", "resourcequotas": "ResourceQuota",
              "horizontalpodautoscalers": "HorizontalPodAutoscaler"}
    resource_type = operand.split("/", 1)[0].split(".", 1)[0]
    if resource_type == "namespaces" and "/" not in operand:
        print("qa\nother")
    elif resource_type == "jobs" and "/" in operand:
        created = state.get(key("Job/" + operand.split("/", 1)[1]))
        if not created:
            fail("Error from server (NotFound): Job not found")
        emit(created)
    elif resource_type in groups:
        kind = groups[resource_type]
        scope = namespace if kind in ("Node", "Namespace") else namespace or "qa"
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
    assert context == "dev-fixture"
    kind = {"widgets.v1.example.test/worker": "Widget", "deployments.v1.apps/worker": "Deployment",
            "ingresses.v1.networking.k8s.io/worker": "Ingress", "nodes.v1./worker": "Node",
            "namespaces.v1./worker": "Namespace", "resourcequotas.v1./worker": "ResourceQuota",
            "horizontalpodautoscalers.v2.autoscaling/worker": "HorizontalPodAutoscaler"}[operand]
    assert namespace == ("" if kind in ("Node", "Namespace") else "qa")
    assert "--patch-file=/dev/stdin" in args and "--type=json" in args
    obj = object_for(kind)
    assert payload[0] == {"op": "test", "path": "/metadata/uid", "value": uid(kind)}
    assert payload[1]["op"] == "test" and payload[1]["path"] == "/metadata/resourceVersion"
    if payload[1]["value"] != obj["metadata"]["resourceVersion"]:
        fail("Error from server (Conflict): testing value /metadata/resourceVersion failed")
    assert all(item["path"] != "/status" for item in payload)
    if "--dry-run=server" in args:
        if kind == "Deployment" and any(change["path"] == "/spec/replicas" and type(change.get("value")) is not int
                                        for change in payload[2:]):
            fail("Error from server (Invalid): spec.replicas must be an integer")
        if kind == "Widget" and state.get("reject_widget_dry_run"):
            fail("Error from server (Invalid): fixture admission denied the change")
        if kind in ("Deployment", "Widget"):
            assert argument("-o") == "json"
            for change in payload[2:]:
                parent = obj
                parts = [part.replace("~1", "/").replace("~0", "~") for part in change["path"].split("/")[1:]]
                for part in parts[:-1]:
                    parent = parent[part]
                if change["op"] == "remove":
                    del parent[parts[-1]]
                else:
                    parent[parts[-1]] = change["value"]
            if kind == "Deployment":
                containers = obj["spec"]["template"]["spec"]["containers"]
                for entry in containers:
                    entry.setdefault("imagePullPolicy", "IfNotPresent")
                if state.get("dry_run_discard") == "image":
                    del containers[0]["image"]
                if state.get("dry_run_discard") == "replicas":
                    obj["spec"]["replicas"] = 1
                if state.get("dry_run_discard") == "deletion":
                    obj["metadata"]["annotations"]["app.example/note"] = "fixture"
            emit(obj)
        else:
            assert argument("-o") == "name"
            print(operand)
        raise SystemExit()
    reply = state.pop("deployment_reply", None) if kind == "Deployment" else None
    if reply == "conflict":
        state[key(kind) + "/version"] = 12
        state[key(kind) + "/image"] = "fixture/server:2"
        save_state()
        fail("Error from server (Invalid): the server rejected our request due to an error in our request")
    if reply in ("timeout", "server_timeout", "denied", "no_response"):
        save_state()
        if reply == "denied":
            fail("Error from server (Invalid): admission webhook denied the change due to an i/o timeout")
        if reply == "server_timeout":
            fail("Error from server (Timeout): the request did not complete within the allowed time")
        if reply == "no_response":
            fail("")
        fail("Unable to connect to the server: context deadline exceeded")
    for change in payload[2:]:
        if kind == "Deployment":
            assert change["path"] == "/spec/replicas" and change["op"] == "replace"
            if reply != "version_only":
                state[key(kind) + "/replicas"] = change["value"]
        if kind == "Widget" and change["path"] == "/spec/payload":
            state[key(kind) + "/spec"] = {"payload": change["value"]}
        if kind == "Ingress":
            assert change["path"] in ("/spec/ingressClassName", "/spec/rules", "/spec/tls", "/spec/defaultBackend")
            field = change["path"].split("/")[-1]
            if change["op"] == "remove":
                del obj["spec"][field]
            else:
                obj["spec"][field] = change["value"]
            state[key(kind) + "/spec"] = obj["spec"]
        if kind == "Widget" and change["path"].startswith("/metadata/"):
            segments = change["path"].split("/")[2:]
            assert segments[0] in ("labels", "annotations") and len(segments) in (1, 2)
            field = segments[0]
            if len(segments) == 1:
                obj["metadata"][field] = change["value"]
            else:
                field_key = segments[1].replace("~1", "/").replace("~0", "~")
                values = obj["metadata"].setdefault(field, {})
                if change["op"] == "remove":
                    del values[field_key]
                else:
                    values[field_key] = change["value"]
            state[key(kind) + "/metadata"] = {
                field: obj["metadata"][field] for field in ("labels", "annotations") if field in obj["metadata"]
            }
        if kind in ("Node", "Namespace"):
            assert change["path"] == "/metadata/labels" and change["value"]["kubernetes.io/metadata.name"] == "worker"
            state[key(kind) + "/metadata"] = {"labels": change["value"]}
        if kind == "ResourceQuota":
            assert change["path"] == "/spec/hard"
            state[key(kind) + "/spec"] = dict(obj["spec"], hard=change["value"])
        if kind == "HorizontalPodAutoscaler":
            assert change["path"] == "/spec" and change["value"]["scaleTargetRef"] == obj["spec"]["scaleTargetRef"]
            state[key(kind) + "/spec"] = change["value"]
    state[key(kind) + "/version"] = int(obj["metadata"]["resourceVersion"]) + 1
    save_state()
    if reply == "disconnect":
        fail("unexpected EOF")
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
    if payload.get("kind") == "Namespace":
        assert context == "dev-fixture" and namespace == ""
        assert "-f" in args and argument("-f") == "-" and argument("-o") == "json"
        name = payload["metadata"]["name"]
        if state.get(key("created-namespace/" + name)):
            fail("Error from server (AlreadyExists): namespace already exists")
        if "--dry-run=server" not in args:
            state[key("created-namespace/" + name)] = True
            save_state()
            payload["metadata"].update({"uid": "created-" + name, "resourceVersion": "1"})
        emit(payload)
        raise SystemExit()
    assert context == "dev-fixture" and namespace == "qa"
    assert argument("--raw") == "/apis/batch/v1/namespaces/qa/jobs"
    assert payload["metadata"]["namespace"] == "qa"
    assert payload["metadata"]["name"].startswith("worker-manual-")
    assert payload["metadata"]["ownerReferences"][0]["uid"] == uid("CronJob")
    assert payload["spec"] == object_for("CronJob")["spec"]["jobTemplate"]["spec"]
    reply = state.get("job_reply")
    if reply == "denied":
        fail("Error from server (Forbidden): admission webhook rejected the request: unexpected EOF")
    name = payload["metadata"]["name"]
    if key("Job/" + name) in state:
        fail("Error from server (AlreadyExists): Job already exists")
    payload["metadata"].update({"uid": "created-" + name, "resourceVersion": "1"})
    state[key("Job/" + name)] = payload
    save_state()
    if reply in ("unexpected EOF", "connection reset by peer"):
        fail("error: POST /jobs: " + reply)
    if reply == "missing-uid":
        del payload["metadata"]["uid"]
    emit(payload)
else:
    fail("unhandled fixture command")
