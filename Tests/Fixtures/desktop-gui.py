#!/usr/bin/env python3
"""Prepare isolated preferences and act as an offline kubectl for desktop UI checks."""

import argparse
import json
import os
from pathlib import Path
import shutil
import sys
from urllib.parse import parse_qs, urlsplit


CONTEXT = "desktop-fixture"
CONFIG = "fixture.kubeconfig"
NAMESPACES = ("qa", "ops")
QA_PODS = ("api-01", "api-02", "api-03", "api-02-worker")


def fail(message):
    raise SystemExit(message)


def write_json(path, value):
    with path.open("x") as stream:
        json.dump(value, stream, indent=2)
        stream.write("\n")
    path.chmod(0o600)


def prepare():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--prepare", required=True, type=Path, metavar="EMPTY_DIRECTORY")
    parser.add_argument("--no-kubeconfig", action="store_true", help="Start disconnected with a missing fixture-local path")
    options = parser.parse_args()
    root = options.prepare
    if not root.is_dir() or root.is_symlink() or any(root.iterdir()):
        fail("Use a new empty fixture directory, for example one created by mktemp -d.")
    root = root.resolve()
    kubectl = root / "kubectl"
    with kubectl.open("xb") as stream, Path(__file__).open("rb") as source:
        shutil.copyfileobj(source, stream)
    kubectl.chmod(0o700)
    config = root / CONFIG
    write_json(config, {
        "apiVersion": "v1",
        "kind": "Config",
        "current-context": CONTEXT,
        "contexts": [{"name": CONTEXT, "context": {"cluster": CONTEXT, "namespace": "qa"}}],
        "clusters": [{"name": CONTEXT, "cluster": {"server": "https://desktop-fixture.invalid"}}],
    })
    write_json(root / "environment.json", {
        "awsExecutable": "",
        "contextName": CONTEXT,
        "favorites": [],
        "kubeconfig": str(root / "missing.kubeconfig" if options.no_kubeconfig else config),
        "kubectlExecutable": str(kubectl),
        "namespaces": {},
    })
    print(root)


def emit(value):
    print(json.dumps(value), flush=True)


def metadata(kind, name, namespace):
    values = {
        "name": name,
        "uid": f"desktop-{namespace}-{kind}-{name}",
        "resourceVersion": "20",
        "creationTimestamp": "2026-11-26T00:00:00Z",
        "labels": {"app": "api", "team": namespace},
    }
    if namespace:
        values["namespace"] = namespace
    return values


def pod(name, namespace):
    return {
        "apiVersion": "v1", "kind": "Pod", "metadata": metadata("Pod", name, namespace),
        "spec": {"containers": [{"name": "app", "image": "fixture.invalid/api"}]},
        "status": {"phase": "Running", "containerStatuses": [
            {"name": "app", "ready": True, "restartCount": 0, "state": {"running": {}}},
        ]},
    }


def inventory(items):
    return {"metadata": {"resourceVersion": "20"}, "items": items}


def rows(resource, namespace):
    if resource == "pods":
        return [pod(name, scope) for scope in (NAMESPACES if not namespace else [namespace])
                for name in (QA_PODS if scope == "qa" else ("api-02",))]
    if resource == "deployments" and namespace != "ops":
        return [{"apiVersion": "apps/v1", "kind": "Deployment", "metadata": metadata("Deployment", "api", "qa"),
                 "spec": {"replicas": 1}, "status": {"readyReplicas": 1}}]
    if resource == "services" and namespace != "ops":
        return [{"apiVersion": "v1", "kind": "Service", "metadata": metadata("Service", "api", "qa"),
                 "spec": {"type": "ClusterIP", "clusterIP": "192.0.2.1", "ports": [{"port": 80}]}}]
    return []


def record(root, operation, namespace="", **detail):
    with (root / "gui-audit.jsonl").open("a") as stream:
        stream.write(json.dumps({"operation": operation, "namespace": namespace, **detail}) + "\n")


def kubectl(args):
    root = Path(__file__).resolve().parent

    def flag(key):
        return args[args.index(key) + 1] if key in args and args.index(key) + 1 < len(args) else ""

    if args[:2] == ["config", "view"]:
        # Only this fixture's known file is read, even if the app passes the user's regular config path.
        if os.environ.get("KUBECONFIG") != str(root / CONFIG):
            fail("fixture kubeconfig is unavailable")
        emit(json.loads((root / CONFIG).read_text()))
        return

    namespace = flag("--namespace")
    if flag("--context") != CONTEXT or namespace not in ("", *NAMESPACES):
        fail("fixture scope mismatch")
    op = next((arg for arg in args if arg in {"get", "api-resources", "auth", "describe", "logs", "top"}), "")
    operand = args[args.index(op) + 1] if op and args.index(op) + 1 < len(args) else ""
    if op == "api-resources":
        emit({"kind": "APIResourceList", "resources": []})
    elif op == "auth" and operand == "can-i":
        print("yes")
    elif op == "get" and operand == "namespaces":
        print("\n".join(NAMESPACES))
    elif op == "get" and operand == "--raw":
        path = urlsplit(flag("--raw"))
        parts = path.path.strip("/").split("/")
        scope = parts[parts.index("namespaces") + 1] if "namespaces" in parts[:-1] else ""
        resource = parts[-1]
        if scope and scope not in NAMESPACES:
            fail("fixture raw scope mismatch")
        if "watch" in parse_qs(path.query):
            record(root, "watch", scope, resource=resource)
            # Let the app exercise its polling fallback with a stable, sortable inventory.
            fail("fixture uses polling")
        record(root, "list", scope, resource=resource)
        emit(inventory([] if "metrics.k8s.io" in parts else rows(resource, scope)))
    elif op == "get":
        resource, _, name = operand.partition("/")
        resource = "pods" if resource == "pod" else resource.split(".")[0]
        matches = rows(resource, namespace)
        if not name:
            record(root, "list", namespace, resource=resource)
            if resource != "secrets":
                emit(inventory(matches))
            return
        row = next((item for item in matches if item["metadata"]["name"] == name), None)
        if row is None:
            fail("Error from server (NotFound): fixture resource not found")
        record(root, "detail", namespace, resource=resource, name=name, uid=row["metadata"]["uid"])
        if "jsonpath=" in flag("-o"):
            print(row["metadata"]["uid"])
        else:
            emit(row)
    elif op == "logs":
        record(root, "logs", namespace, resource=operand)
        print("2026-12-03T00:00:00Z desktop fixture ready")
    elif op == "top":
        print("fixture-node 50m 200Mi")
    elif op == "describe":
        print("Name: " + operand.split("/")[-1] + "\nNamespace: " + namespace + "\nStatus: Running")
    else:
        record(root, "unsupported", namespace)
        fail("unsupported fixture command; all writes are disabled")


if __name__ == "__main__":
    if "--prepare" in sys.argv[1:]:
        prepare()
    else:
        kubectl(sys.argv[1:])
