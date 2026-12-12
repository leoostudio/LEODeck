#!/usr/bin/env python3
"""Isolated two-context Kubernetes fixture. No network or external kubeconfig."""
import json
import os
from pathlib import Path
import signal
import sys
import time
from urllib.parse import parse_qs, urlsplit

args = sys.argv[1:]
root = Path(__file__).resolve().parent
rbac = "rbac.authorization.k8s.io"
context = ""
namespace = ""


def flag(key, default=""):
    return args[args.index(key) + 1] if key in args else default


def emit(value):
    encoded = json.dumps(value)
    if value.get("kind") in ("ConfigMap", "Secret"):
        encoded = encoded.replace("<", "\\u003c").replace(">", "\\u003e").replace("&", "\\u0026")
    print(encoded, flush=True)


def fail(message):
    print(message, file=sys.stderr, flush=True)
    raise SystemExit(1)


def record(operation, **fields):
    with (root / "p3-audit.jsonl").open("a") as log:
        log.write(json.dumps({"pid": os.getpid(), "operation": operation, "context": context,
                              "namespace": namespace, **fields}) + "\n")


def control():
    path = root / "p3-control.json"
    return json.loads(path.read_text()) if path.exists() else {}


if "config" in args:
    names = ("dev-fixture", "prod-fixture")
    emit({"current-context": "dev-fixture",
          "contexts": [{"name": name, "context": {"cluster": name, "user": "test", "namespace": "qa"}} for name in names],
          "clusters": [{"name": name, "cluster": {"server": f"https://{name}.example.invalid"}} for name in names]})
    raise SystemExit()

context = flag("--context")
namespace = flag("--namespace")
dev = context == "dev-fixture"
if context not in ("dev-fixture", "prod-fixture") or namespace not in ("", "qa", "ops"):
    fail("fixture scope mismatch")


def obj(kind, name, group="v1", ns="qa", **contents):
    meta = {"name": name, "uid": f"{context}-{ns}-{kind}-{name}", "resourceVersion": "20",
            "creationTimestamp": "2026-11-26T00:00:00Z"}
    if ns:
        meta["namespace"] = ns
    return {"apiVersion": group, "kind": kind, "metadata": meta, **contents}


def pod(name="web"):
    result = obj("Pod", name, spec={"containers": [{"name": item, "image": "fixture/" + item,
                                                   "resources": {"requests": {"cpu": "200m", "memory": "64Mi"},
                                                                 "limits": {"cpu": "1", "memory": "128Mi"}}}
                                                  for item in ("app", "sidecar")],
                                    "serviceAccountName": "robot",
                                    "volumes": [{"name": "cfg", "configMap": {"name": "config"}},
                                                {"name": "tls", "secret": {"secretName": "tls"}},
                                                {"name": "data", "persistentVolumeClaim": {"claimName": "data"}}]},
                 status={"phase": "Running", "containerStatuses": [
                     {"name": item, "ready": True, "restartCount": 0, "state": {"running": {}}}
                     for item in ("app", "sidecar")]})
    result["metadata"]["ownerReferences"] = [owner("ReplicaSet", "web-rs")]
    return result


def owner(kind, name):
    item = obj(kind, name, "apps/v1")
    return {"kind": kind, "name": name, "uid": item["metadata"]["uid"], "apiVersion": "apps/v1", "controller": True}


def inventory(items):
    return {"metadata": {"resourceVersion": "20"}, "items": items}


def configuration_file(resource, scope):
    return root / f"{context}-{scope}-{resource}.json"


def created_configurations(resource, scope):
    path = configuration_file(resource, scope)
    return json.loads(path.read_text()) if path.exists() else []


def resources(resource, scope=""):
    if resource == "pods":
        return [] if scope == "ops" else [pod(), pod("dev-baseline" if dev else "prod-baseline")]
    if resource == "events":
        uid = pod()["metadata"]["uid"]
        if scope != "qa" or flag("--field-selector") != "involvedObject.uid=" + uid:
            return []
        reference = {"kind": "Pod", "namespace": scope, "name": "web", "uid": uid, "apiVersion": "v1"}
        normal = obj("Event", "web.started", type="Normal", reason="Started", involvedObject=reference,
                     lastTimestamp="2026-11-26T02:00:00Z", message="Started container")
        warning = obj("Event", "web.backoff", type="Warning", reason="BackOff", involvedObject=reference,
                      series={"count": 7, "lastObservedTime": "2026-11-26T03:00:00Z"}, message="Back-off restarting failed container")
        normal["metadata"]["creationTimestamp"] = "2026-11-26T01:00:00Z"
        return [normal, warning]
    if resource == "deployments":
        return [obj("Deployment", "web", "apps/v1", spec={"replicas": 1}, status={"readyReplicas": 1})]
    if resource == "replicasets":
        item = obj("ReplicaSet", "web-rs", "apps/v1", spec={"replicas": 1}, status={"readyReplicas": 1})
        item["metadata"]["ownerReferences"] = [owner("Deployment", "web")]
        return [item]
    if resource == "services":
        return [obj("Service", "web")]
    if resource == "endpointslices":
        if not dev:
            fail("Error from server (Forbidden): endpointslices cannot be read")
        item = obj("EndpointSlice", "web-slice", "discovery.k8s.io/v1", addressType="IPv4", endpoints=[
            {"addresses": ["10.1.2.3"], "targetRef": {"kind": "Pod", "namespace": "qa", "name": "web", "uid": pod()["metadata"]["uid"]}},
            {"addresses": ["10.1.2.4"], "conditions": {"ready": False, "terminating": True}}])
        duplicate = obj("EndpointSlice", "web-slice-duplicate", "discovery.k8s.io/v1", addressType="IPv4", endpoints=[
            {"addresses": ["10.1.2.3"], "conditions": {"ready": False}},
            {"addresses": ["10.1.2.5"], "conditions": {"ready": True, "terminating": True}}])
        item["metadata"]["labels"] = {"kubernetes.io/service-name": "web"}
        duplicate["metadata"]["labels"] = item["metadata"]["labels"]
        return [item, duplicate]
    if resource in ("configmaps", "secrets"):
        items = []
        if scope != "ops":
            items = [obj("ConfigMap", "config")] if resource == "configmaps" else [obj("Secret", "tls", type="Opaque")]
        for name in ((scope,) if scope else ("qa", "ops")):
            items.extend(created_configurations(resource, name))
        return items
    if resource == "persistentvolumeclaims":
        return [obj("PersistentVolumeClaim", "data", status={"phase": "Bound"})]
    if resource == "serviceaccounts":
        return [obj("ServiceAccount", "robot")]
    if resource in ("roles", "clusterroles"):
        kind = "Role" if resource == "roles" else "ClusterRole"
        return [obj(kind, "viewer", rbac + "/v1", ns="qa" if kind == "Role" else "",
                    rules=[{"apiGroups": [""], "resources": ["pods"], "verbs": ["get"]}])]
    if resource in ("rolebindings", "clusterrolebindings"):
        cluster = resource == "clusterrolebindings"
        if not dev and not cluster and not scope:
            fail("Error from server (Forbidden): rolebindings cannot be listed across namespaces")
        if not dev and not cluster and scope == "ops":
            fail("Error from server (Forbidden): rolebindings cannot be listed in namespace ops")
        ns = "" if cluster else "qa"
        return [obj("ClusterRoleBinding" if cluster else "RoleBinding",
                    ("dev" if dev else "prod") + ("-cluster-grant" if cluster else "-local-grant"), rbac + "/v1",
                    ns=ns, roleRef={"kind": "ClusterRole" if cluster else "Role", "apiGroup": rbac, "name": "viewer"},
                    subjects=[{"kind": "User", "name": "analyst", "apiGroup": rbac},
                              {"kind": "Group", "name": "team", "apiGroup": rbac},
                              {"kind": "ServiceAccount", "name": "robot", "namespace": "qa"}])]
    return []


def live(operation):
    def stopped(*_):
        record(operation + "-stop")
        raise SystemExit()
    signal.signal(signal.SIGTERM, stopped)
    signal.signal(signal.SIGHUP, stopped)
    record(operation + "-start")


def raw_get(path):
    parts = path.path.split("/")
    scope = parts[parts.index("namespaces") + 1] if "namespaces" in parts[:-1] else ""
    resource = parts[-1]
    query = parse_qs(path.query)
    if parts[2] == "metrics.k8s.io":
        record("metrics", requestedNamespace=scope)
        if not dev and not control().get("missing_metrics"):
            fail("Error from server (Forbidden): metrics access denied")
        if not dev:
            fail("Error from server (NotFound): metrics API not installed")
        emit(inventory([{"metadata": {"name": "web", "namespace": "qa"}, "timestamp": "2026-11-27T00:00:00Z",
                         "containers": [{"name": "app", "usage": {"cpu": "100m", "memory": "32Mi"}},
                                        {"name": "sidecar", "usage": {"cpu": "25m", "memory": "16Mi"}}]}]))
        return
    if "watch" not in query:
        record("list", requestedNamespace=scope, resource=resource)
        emit(inventory(resources(resource, scope)))
        return
    assert query.get("resourceVersion") == ["20"]
    record("watch-target", requestedNamespace=scope, resource=resource)
    if not dev and resource == "pods":
        fail("Error from server (Forbidden): watch pods denied")
    if resource == "pods" and control().get("expire_watch") and not (root / "watch-expired").exists():
        (root / "watch-expired").touch()
        emit({"type": "ERROR", "object": {"code": 410, "message": "too old resource version"}})
        record("watch-expired")
        return
    live("watch")
    if resource == "pods":
        for event, name in (("ADDED", "dev-stream-event"), ("MODIFIED", "web"), ("DELETED", "dev-baseline")):
            time.sleep(0.2)
            item = pod(name)
            if event == "MODIFIED":
                item["status"]["phase"] = "Pending"
            emit({"type": event, "object": item})
    if control().get("finish_watch"):
        return
    while True:
        time.sleep(1)


op = next((arg for arg in args if arg in {"get", "api-resources", "auth", "top", "logs", "create", "patch", "exec", "attach"}), "")
operand = args[args.index(op) + 1] if op and args.index(op) + 1 < len(args) else ""
if op == "api-resources":
    emit({"kind": "APIResourceList", "resources": []})
elif op == "auth":
    namespace = flag("--namespace")
    record("auth", args=args)
    if operand == "can-i" and "patch" in args and any(arg.startswith("secret/") for arg in args):
        rejection = control().get("configuration_can_i_rejection")
        if rejection == "connection":
            fail("The connection to the server was refused")
        if rejection == "authentication":
            fail("error: You must be logged in to the server (Unauthorized)")
        if rejection == "permission":
            print("no")
            raise SystemExit(1)
    print("yes" if dev else "no")
    raise SystemExit(0 if dev else 1)
elif op == "top":
    print("shared-node 50m 200Mi")
elif op == "get":
    if operand == "--raw":
        raw_get(urlsplit(flag("--raw")))
    elif operand == "namespaces":
        print("qa\nops")
    else:
        plural, _, name = operand.partition("/")
        resource = plural.split(".")[0]
        resource = {"pod": "pods", "configmap": "configmaps", "secret": "secrets"}.get(resource, resource)
        rows = resources(resource, namespace)
        if name:
            row = next((row for row in rows if row["metadata"]["name"] == name), None)
            if row is None:
                if "--ignore-not-found=true" in args:
                    raise SystemExit()
                fail("Error from server (NotFound): resource not found")
            if resource == "pods" and dev and control().get("replace_pod"):
                row["metadata"]["uid"] = "replacement-dev-web"
            if ".metadata.resourceVersion" in flag("-o") and resource in ("configmaps", "secrets"):
                record("configuration-metadata", resource=resource, name=name)
                print("\n".join(row["metadata"][key] for key in ("name", "namespace", "uid", "resourceVersion")), end="")
            elif "jsonpath=" in flag("-o"):
                print(row["metadata"]["uid"])
            else:
                emit(row)
        elif resource == "secrets":
            template = flag("-o")
            assert template.startswith("go-template=") and "{{len .data}}" in template
            exact_name = flag("--field-selector").removeprefix("metadata.name=")
            for row in rows:
                meta = row["metadata"]
                if exact_name and meta["name"] != exact_name:
                    continue
                print("\t".join((meta["uid"], meta["namespace"], meta["name"], row["type"], meta["creationTimestamp"],
                                 meta["resourceVersion"], f"#keys={len(row.get('data', {}))}")))
        else:
            emit(inventory(rows))
elif op == "patch":
    kind, _, name = operand.partition("/")
    assert kind == "secret" and namespace and "--type=json" in args and "--patch-file=/dev/stdin" in args
    record("configuration-patch", name=name)
    rows = created_configurations("secrets", namespace)
    row = next((row for row in rows if row["metadata"]["name"] == name), None)
    if row is None:
        fail("Error from server (NotFound): resource not found")
    patch_input = sys.stdin.read()
    assert r"\/" not in patch_input, "kubectl may reject escaped slashes in a JSON patch"
    patch = json.loads(patch_input)
    ambiguous = "The request is invalid: the server rejected our request due to an error in our request"
    rejection = control().get("configuration_patch_rejection")
    if rejection == "ambiguous":
        fail(ambiguous)
    if rejection == "authentication":
        fail("error: You must be logged in to the server (the server has asked for the client to provide credentials)")
    if rejection == "admission":
        fail('Error from server (Forbidden): admission webhook "fixture.invalid" denied the request')
    if rejection == "immutable":
        fail('The Secret "credentials" is invalid: data: Forbidden: field is immutable when `immutable` is set')
    if rejection == "connection":
        fail("The connection to the server was refused")
    if rejection == "input":
        fail("error: unable to read patch file: open /dev/stdin: no such file or directory")
    if rejection == "parse":
        fail('error: unable to parse "": yaml: found unknown escape character')
    if rejection == "invalid":
        fail('The Secret "credentials" is invalid: data[tls.key]: Required value')
    for step in patch:
        parent, _, key = step["path"].rpartition("/")
        owner = row[parent[1:]] if parent else row
        operation = step["op"]
        if operation == "test":
            if owner.get(key) != step["value"]:
                fail(ambiguous)
        elif operation in ("add", "replace"):
            owner[key] = step["value"]
        elif operation == "remove":
            del owner[key]
        else:
            fail("unsupported fixture patch operation")
    row["metadata"]["resourceVersion"] = str(int(row["metadata"]["resourceVersion"]) + 1)
    configuration_file("secrets", namespace).write_text(json.dumps(rows))
    emit(row)
elif op == "create":
    payload = json.load(sys.stdin)
    path = flag("--raw")
    if payload["kind"] in ("ConfigMap", "Secret"):
        resource = "configmaps" if payload["kind"] == "ConfigMap" else "secrets"
        assert namespace and path == f"/api/v1/namespaces/{namespace}/{resource}"
        target = payload["metadata"]
        assert target["namespace"] == namespace
        if any(row["metadata"]["name"] == target["name"] for row in resources(resource, namespace)):
            fail("Error from server (AlreadyExists): resource already exists")
        fields = {key: payload[key] for key in ("type", "data", "binaryData") if key in payload}
        row = obj(payload["kind"], target["name"], ns=namespace, **fields)
        saved = created_configurations(resource, namespace)
        configuration_file(resource, namespace).write_text(json.dumps([*saved, row]))
        record("configuration-created", resource=resource, name=target["name"])
        emit(row)
        raise SystemExit()
    assert payload["kind"] in ("SubjectAccessReview", "SelfSubjectAccessReview")
    record("access-review", payload=payload, path=path)
    if not dev:
        fail("Error from server (Forbidden): cannot create access review")
    allowed = payload["spec"]["resourceAttributes"]["verb"] == "get"
    emit({"status": {"allowed": allowed, "denied": not allowed, "reason": "fixture verdict"}})
elif op == "logs":
    source = flag("--container")
    all_containers = "--all-containers=true" in args
    if all_containers:
        assert "--prefix=true" in args
    assert namespace == "qa" and operand == "pod/web"
    live("logs")
    for item in ("app", "sidecar") if all_containers else (source,):
        prefix = f"[pod/web/{item}] " if all_containers else ""
        print(f"{prefix}2026-11-27T00:00:01Z INFO {context} {item} connected", flush=True)
        print(f"{prefix}2026-11-27T00:00:02Z WARN {context} {item} needs attention", flush=True)
    if "--previous=true" not in args:
        while True:
            time.sleep(1)
elif op in ("exec", "attach"):
    assert namespace == "qa" and "pods/web" in args and "-i" in args and "-t" in args
    assert flag("--container") in ("app", "sidecar") and dev
    assert os.isatty(0) and os.isatty(1)
    live(op)
    print(f"READY {context}/{namespace} {op} {flag('--container')}", flush=True)
    for line in sys.stdin:
        command = line.strip()
        if command == "exit":
            break
        if command == "size":
            size = os.get_terminal_size(0)
            print(f"SIZE {size.lines}x{size.columns}", flush=True)
        else:
            print(f"REPLY {command}", flush=True)
else:
    fail("fixture operation unsupported")
