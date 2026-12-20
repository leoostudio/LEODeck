#!/usr/bin/env python3
"""Two isolated Kubernetes contexts for Pulse, RBAC, batching and node maintenance."""
import json
import os
from pathlib import Path
import sys
import time

args = sys.argv[1:]
root = Path(__file__).resolve().parent
state_file = root / "p2-state.json"
state = json.loads(state_file.read_text()) if state_file.exists() else {}


def value(flag, default=""):
    return args[args.index(flag) + 1] if flag in args else default


def emit(obj):
    print(json.dumps(obj))


def fail(message):
    print(message, file=sys.stderr)
    raise SystemExit(1)


def inventory(items):
    emit({"items": items})


def persist():
    stage = state_file.with_suffix(".tmp")
    stage.write_text(json.dumps(state))
    stage.replace(state_file)


if "config" in args:
    emit({"current-context": "dev-fixture", "contexts": [
        {"name": name, "context": {"cluster": name, "user": "test", "namespace": "qa"}}
        for name in ("dev-fixture", "prod-fixture")
    ], "clusters": [
        {"name": name, "cluster": {"server": f"https://{name}.example.invalid"}}
        for name in ("dev-fixture", "prod-fixture")
    ]})
    raise SystemExit()

context = value("--context")
namespace = value("--namespace")
cmd = next((a for a in args if a in ("get", "api-resources", "auth", "patch", "delete", "create", "top", "port-forward")), "")
operand = args[args.index(cmd) + 1] if cmd and args.index(cmd) + 1 < len(args) else ""
body = sys.stdin.read() if cmd in ("patch", "delete", "create") else None
payload = json.loads(body) if body is not None else None
with (root / "p2-commands.jsonl").open("a") as log:
    log.write(json.dumps({"context": context, "namespace": namespace, "command": cmd, "args": args,
                          "payload": payload}) + "\n")

if context not in ("dev-fixture", "prod-fixture") or namespace not in ("", "qa", "ops"):
    fail("fixture scope mismatch")

dev = context == "dev-fixture"
rbac = "rbac.authorization.k8s.io"


def metadata(kind, name, ns="", version=11):
    result = {"name": name, "uid": f"{context}-{ns}-{kind}-{name}",
              "resourceVersion": str(version), "creationTimestamp": "2026-11-26T00:00:00Z"}
    if ns:
        result["namespace"] = ns
    return result


def node():
    info = metadata("Node", "shared-node", version=state.get("node_version", 11) if dev else 11)
    if dev and state.get("node_replaced"):
        info["uid"] = "replacement-node-uid"
    return {"kind": "Node", "apiVersion": "v1",
            "metadata": info,
            "spec": {"unschedulable": dev and state.get("cordoned", False)},
            "status": {"conditions": [{"type": "Ready", "status": "True"}]}}


def pod(name, ns, node_name=None, owner="ReplicaSet"):
    spec = {"containers": [{"name": "server", "image": "fixture/server:1"}]}
    if node_name:
        spec["nodeName"] = node_name
    meta = metadata("Pod", name, ns)
    if owner:
        meta["ownerReferences"] = [{"name": "controller", "kind": owner, "controller": True}]
    if name == "local":
        spec["volumes"] = [{"name": "cache", "emptyDir": {}}]
    return {"kind": "Pod", "apiVersion": "v1", "metadata": meta, "spec": spec,
            "status": {"phase": "Running"}}


def namespaced_pods(ns):
    if ns == "qa":
        names = ["alpha", "bravo", "charlie", "delta"] if dev else ["alpha", "bravo"]
        return [pod(name, ns) for name in names if not (dev and ("delete/" + name) in state)]
    rows = [pod("agent", "ops", "shared-node", "DaemonSet")]
    if not (dev and state.get("evicted")):
        rows.append(pod("work", "ops", "shared-node", "ReplicaSet"))
    if dev and state.get("two_pods") and not state.get("evicted_two"):
        rows.append(pod("work-two", "ops", "shared-node", "ReplicaSet"))
    if dev and state.get("empty_dir"):
        rows.append(pod("local", "ops", "shared-node", "ReplicaSet"))
    return rows


def rebuild_pod():
    mode = state["pod_rebuild"]
    if mode == "deployment" and state.get("pod_rebuild_evicted"):
        return None
    kind = {"stateful": "StatefulSet", "job": "Job", "bare": None}.get(mode, "ReplicaSet")
    item = pod("rebuildable", "qa", owner=kind)
    meta = item["metadata"]
    if kind:
        owner = meta["ownerReferences"][0]
        owner["uid"] = metadata(kind, "controller", "qa")["uid"]
        owner["apiVersion"] = "batch/v1" if kind == "Job" else "apps/v1"
    if mode == "empty_dir":
        item["spec"]["volumes"] = [{"name": "cache", "emptyDir": {}}]
    if state.get("pod_rebuild_replaced") or state.get("pod_rebuild_evicted"):
        meta["uid"] = "new-pod-uid"
        item["status"]["conditions"] = [{"type": "Ready", "status": "True"}]
    return item


def role(kind, name, ns):
    return {"kind": kind, "apiVersion": rbac + "/v1", "metadata": metadata(kind, name, ns),
            "rules": [{"apiGroups": [""], "resources": ["pods"], "verbs": ["get", "list"] if dev else ["get"]}]}


def binding(kind, name, ns, role_kind, role_name):
    return {"kind": kind, "apiVersion": rbac + "/v1", "metadata": metadata(kind, name, ns),
            "roleRef": {"apiGroup": rbac, "kind": role_kind, "name": role_name},
            "subjects": [{"kind": "ServiceAccount", "name": "robot", "namespace": "qa"},
                         {"kind": "Group", "name": context + "-team", "apiGroup": rbac}]}


def emit_object(obj):
    if ".metadata.resourceVersion" in value("-o"):
        m = obj["metadata"]
        print("\n".join((obj["apiVersion"], obj["kind"], m["name"], m.get("namespace", ""),
                         m["uid"], m["resourceVersion"])))
    else:
        emit(obj)


if cmd == "api-resources":
    emit({"kind": "APIResourceList", "resources": []})
elif cmd == "auth":
    verb = args[args.index("can-i") + 1]
    resource = args[args.index("can-i") + 2]
    if not dev or (verb == "delete" and resource == "pods/delta") or (
        resource == "pods/rebuildable" and state.get("pod_eviction_denied")
    ):
        print("no")
        raise SystemExit(1)
    print("yes")
elif cmd == "get":
    base, _, name = operand.partition("/")
    resource = base.split(".", 1)[0]
    if resource == "namespaces":
        print("qa\nops")
    elif resource == "nodes":
        assert not namespace
        emit_object(node()) if name else inventory([node()])
    elif resource == "pods":
        if name == "rebuildable" and dev and namespace == "qa" and "pod_rebuild" in state:
            found = rebuild_pod()
            if found:
                emit_object(found)
            elif "--ignore-not-found" not in args:
                fail("Error from server (NotFound): pod not found")
        elif value("--field-selector"):
            assert value("--field-selector") == "spec.nodeName=shared-node" and "--all-namespaces" in args
            inventory(namespaced_pods("ops"))
            if dev and (change := state.pop("change_after_pod_read", None)):
                if change == "uncordon":
                    state["cordoned"] = False
                elif change == "replace":
                    state["node_replaced"] = True
                state["node_version"] = state.get("node_version", 11) + 1
                persist()
        else:
            items = (namespaced_pods("qa") + namespaced_pods("ops") if not namespace
                     else namespaced_pods(namespace))
            if name:
                found = next((x for x in items if x["metadata"]["name"] == name), None)
                if not found:
                    fail("Error from server (NotFound): pod not found")
                if os.environ.get("P2_PAUSE_FORWARD_IDENTITY") == "1":
                    (root / "p2-forward-identity-started").write_text(str(os.getpid()))
                    while not (root / "p2-forward-identity-proceed").exists():
                        time.sleep(0.02)
                emit_object(found)
            else:
                inventory(items)
    elif state.get("pod_rebuild") and dev and namespace == "qa" and resource in ("deployments", "replicasets", "statefulsets"):
        kind = {"deployments": "Deployment", "replicasets": "ReplicaSet", "statefulsets": "StatefulSet"}[resource]
        meta = metadata(kind, name, namespace)
        if kind == "ReplicaSet":
            meta["ownerReferences"] = [{"name": "app", "kind": "Deployment", "controller": True,
                                        "apiVersion": "apps/v1", "uid": metadata("Deployment", "app", "qa")["uid"]}]
        spec = {"replicas": 1, "template": {"metadata": {"annotations": {"preserve": "yes"}}}}
        if kind == "StatefulSet":
            spec["updateStrategy"] = {"type": "OnDelete"}
        else:
            spec["strategy"] = {"type": "RollingUpdate"}
        replicas = int(not state.get("pod_rebuild_pending"))
        emit_object({"kind": kind, "apiVersion": "apps/v1", "metadata": meta, "spec": spec,
                     "status": {"readyReplicas": replicas, "availableReplicas": replicas}})
    elif resource == "serviceaccounts":
        sa = {"kind": "ServiceAccount", "apiVersion": "v1", "metadata": metadata("ServiceAccount", "robot", "qa")}
        inventory([sa] if not namespace or namespace == "qa" else [])
    elif resource == "roles":
        inventory([role("Role", "viewer", namespace)] if namespace else [])
    elif resource == "clusterroles":
        assert not namespace
        inventory([role("ClusterRole", "basic", "")])
    elif resource == "rolebindings":
        if not dev and not namespace:
            fail("Error from server (Forbidden): rolebindings cannot be listed across namespaces")
        items = [binding("RoleBinding", "shared-binding", "qa", "Role", "viewer")]
        if dev:
            items.append(binding("RoleBinding", "cross-binding", "ops", "ClusterRole", "basic"))
        inventory([b for b in items if not namespace or b["metadata"]["namespace"] == namespace])
    elif resource == "clusterrolebindings":
        assert not namespace
        inventory([binding("ClusterRoleBinding", "global-link", "", "ClusterRole", "basic")])
    else:
        inventory([])
elif cmd == "top":
    if not dev:
        fail("Error from server (Forbidden): metrics access denied")
    print("shared-node 50m 200Mi")
elif cmd == "delete":
    assert dev and namespace == "qa"
    path = value("--raw")
    name = path.rsplit("/", 1)[1]
    assert path == "/api/v1/namespaces/qa/pods/" + name
    assert name in ("alpha", "bravo", "charlie")
    assert payload["preconditions"] == {"uid": metadata("Pod", name, "qa")["uid"], "resourceVersion": "11"}
    if name == "bravo":
        fail("Error from server (Conflict): object has been modified")
    state["delete/" + name] = True
    persist()
    emit({"status": "Success"})
elif cmd == "patch" and operand == "deployments/app":
    assert dev and namespace == "qa"
    assert r"\/" not in body, "kubectl's YAML parser rejects escaped slashes in JSON Patch arrays"
    record = metadata("Deployment", "app", "qa")
    assert payload[:2] == [{"op": "test", "path": "/metadata/uid", "value": record["uid"]},
                           {"op": "test", "path": "/metadata/resourceVersion", "value": record["resourceVersion"]}]
    assert payload[2]["path"] == "/spec/template/metadata"
    annotations = payload[2]["value"]["annotations"]
    assert annotations["preserve"] == "yes" and "kubectl.kubernetes.io/restartedAt" in annotations
    state["pod_workload_restarted"] = True
    persist()
    emit({"status": "Success"})
elif cmd == "patch":
    assert dev and not namespace and operand == "nodes/shared-node"
    assert r"\/" not in body, "Node JSON Patch must preserve literal JSON Pointer slashes"
    record = node()["metadata"]
    assert payload[:2] == [{"op": "test", "path": "/metadata/uid", "value": record["uid"]},
                           {"op": "test", "path": "/metadata/resourceVersion", "value": record["resourceVersion"]}]
    assert payload[2]["path"] == "/spec/unschedulable"
    state["cordoned"] = payload[2]["value"]
    state["node_version"] = int(record["resourceVersion"]) + 1
    persist()
    emit(node())
elif cmd == "create" and namespace == "qa" and "pod_rebuild" in state:
    name = "rebuildable"
    assert dev and value("--raw") == f"/api/v1/namespaces/qa/pods/{name}/eviction"
    assert payload == {"apiVersion": "policy/v1", "kind": "Eviction", "metadata": {"name": name, "namespace": "qa"},
                       "deleteOptions": {"preconditions": {"uid": metadata("Pod", name, "qa")["uid"]}}}
    if state.get("pod_rebuild_pdb"):
        fail("Error from server (TooManyRequests): Cannot evict pod as it would violate the pod disruption budget.")
    state["pod_rebuild_evicted"] = True
    persist()
    emit({"status": "Success"})
elif cmd == "create":
    assert dev and namespace == "ops"
    name = payload["metadata"]["name"]
    assert name == "work" or (name == "work-two" and state.get("two_pods"))
    assert value("--raw") == f"/api/v1/namespaces/ops/pods/{name}/eviction"
    assert payload["kind"] == "Eviction" and payload["apiVersion"] == "policy/v1"
    assert payload["deleteOptions"]["preconditions"]["uid"] == metadata("Pod", name, "ops")["uid"]
    assert state.get("cordoned")
    if state.pop("pdb_once", False):
        persist()
        fail("Error from server (TooManyRequests): Cannot evict pod as it would violate the pod disruption budget.")
    state["evicted" if name == "work" else "evicted_two"] = True
    if state.pop("uncordon_after_eviction", False):
        state["cordoned"] = False
        state["node_version"] = state.get("node_version", 11) + 1
    persist()
    emit({"status": "Success"})
elif cmd == "port-forward":
    local, remote = args[args.index(operand) + 1].split(":")
    print(f"Forwarding from 127.0.0.1:{local} -> {remote}", flush=True)
    while True:
        time.sleep(0.02)
else:
    fail("unhandled fixture operation")
