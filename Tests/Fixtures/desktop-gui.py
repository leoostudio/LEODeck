#!/usr/bin/env python3
"""Prepare isolated preferences and act as offline Kubernetes tools for desktop UI checks."""

import argparse
import json
import os
from pathlib import Path
import shutil
import sys
import time
from urllib.parse import parse_qs, urlsplit


CONTEXT = "desktop-fixture"
RESTRICTED_CONTEXT = "desktop-restricted"
CONFIG = "fixture.kubeconfig"
NAMESPACES = ("qa", "ops")
QA_PODS = ("api-01", "api-02", "api-03", "api-02-worker")
CERT_GROUP = "cert-manager.io"
CRD_GROUP = "apiextensions.k8s.io"
GATEWAY_GROUP = "gateway.networking.k8s.io"
FLUX_GROUP = "helm.toolkit.fluxcd.io"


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
    parser.add_argument("--custom-resources", action="store_true", help="Include an isolated CRD and a restricted Context")
    parser.add_argument("--cluster-edits", action="store_true", help="Include editable test nodes, quotas, and autoscalers")
    parser.add_argument("--trace-kubectl", type=Path, help="Run Pod reads through kubectl against a fixture-only local API")
    options = parser.parse_args()
    root = options.prepare
    if not root.is_dir() or root.is_symlink() or any(root.iterdir()):
        fail("Use a new empty fixture directory, for example one created by mktemp -d.")
    root = root.resolve()
    if options.trace_kubectl:
        if not options.trace_kubectl.is_absolute() or not os.access(options.trace_kubectl, os.X_OK):
            fail("Expected an absolute kubectl executable path")
        write_json(root / "trace-kubectl.json", str(options.trace_kubectl.resolve()))
    kubectl = root / "kubectl"
    with kubectl.open("xb") as stream, Path(__file__).open("rb") as source:
        shutil.copyfileobj(source, stream)
    kubectl.chmod(0o700)
    os.link(kubectl, root / "helm")
    config = root / CONFIG
    document = {
        "apiVersion": "v1",
        "kind": "Config",
        "current-context": CONTEXT,
        "contexts": [{"name": CONTEXT, "context": {"cluster": CONTEXT, "namespace": "qa"}}],
        "clusters": [{"name": CONTEXT, "cluster": {"server": "https://desktop-fixture.invalid"}}],
    }
    if options.custom_resources:
        (root / "custom-resources").touch()
        document["contexts"][0]["context"]["user"] = "fixture"
        document["contexts"].append({"name": RESTRICTED_CONTEXT, "context": {
            "cluster": CONTEXT, "namespace": "qa", "user": "fixture",
        }})
        document["users"] = [{"name": "fixture", "user": {"token": "desktop-fixture-only"}}]
    if options.cluster_edits:
        (root / "cluster-edits").touch()
    write_json(config, document)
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


def certificate_definition():
    field = '.status.conditions[?(@.type=="Ready")].status'
    schema = {"openAPIV3Schema": {"type": "object", "description": "A certificate request managed by the fixture controller.",
                                 "properties": {"spec": {
        "type": "object", "required": ["secretName"], "properties": {"secretName": {
            "type": "string", "description": "Name of the fixture Secret",
        }},
    }}}}
    return {
        "apiVersion": f"{CRD_GROUP}/v1", "kind": "CustomResourceDefinition",
        "metadata": metadata("CustomResourceDefinition", f"certificates.{CERT_GROUP}", ""),
        "spec": {
            "group": CERT_GROUP, "scope": "Namespaced",
            "names": {"kind": "Certificate", "plural": "certificates", "singular": "certificate", "shortNames": ["cert"]},
            "versions": [
                {"name": "v1", "served": True, "storage": True, "schema": schema, "additionalPrinterColumns": [
                    {"name": "Ready", "type": "string", "jsonPath": field},
                    {"name": "Secret", "type": "string", "jsonPath": ".spec.secretName"},
                ]},
                {"name": "v1beta1", "served": True, "storage": False, "schema": schema, "additionalPrinterColumns": [
                    {"name": "Legacy Secret", "type": "string", "jsonPath": ".spec.secretName"},
                ]},
                {"name": "v1alpha1", "served": False, "storage": False, "schema": schema},
            ],
        },
        "status": {"conditions": [{"type": "Established", "status": "True", "reason": "InitialNamesAccepted"}]},
    }


def fixture_api_resources():
    values = [
        ("pods", "pod", "Pod", "", "v1", True),
        ("certificates", "certificate", "Certificate", CERT_GROUP, "v1", True),
        ("certificates", "certificate", "Certificate", CERT_GROUP, "v1beta1", True),
        ("httproutes", "httproute", "HTTPRoute", GATEWAY_GROUP, "v1", True),
        ("helmreleases", "helmrelease", "HelmRelease", FLUX_GROUP, "v2", True),
        ("customresourcedefinitions", "customresourcedefinition", "CustomResourceDefinition", CRD_GROUP, "v1", False),
    ]
    return [{"name": name, "singularName": singular, "kind": kind, "group": group,
             "version": version, "namespaced": namespaced, "verbs": ["get", "list", "patch"]}
            for name, singular, kind, group, version, namespaced in values]


def certificates(root, version, namespace):
    saved = root / "certificate-edit.json"
    items = []
    for scope in (NAMESPACES if not namespace else [namespace]):
        examples = [("checkout-tls", "True", "Issued", "The fixture certificate is ready")]
        if scope == "qa":
            examples += [
                ("preview-tls", "False", "Issuing", "Waiting for the ACME challenge to complete"),
                ("edge-tls", "False", "Failed", "The issuer could not verify the DNS record"),
                ("sandbox-tls", "Unknown", "", ""),
            ]
        for name, status, reason, message in examples:
            item = {
                "apiVersion": f"{CERT_GROUP}/{version}", "kind": "Certificate",
                "metadata": metadata("Certificate", name, scope),
                "spec": {"secretName": name},
                "status": {"conditions": [{"type": "Ready", "status": status, "reason": reason,
                                           "message": message}] if reason else []},
            }
            if saved.is_file() and (scope, name) == ("qa", "checkout-tls"):
                previous = json.loads(saved.read_text())
                item.update({key: previous[key] for key in ("metadata", "spec")})
            items.append(item)
    return items


def additional_custom_resources():
    return {
        GATEWAY_GROUP: ("httproutes", "HTTPRoute", "v1", "checkout-route", "hostname", "checkout.example.test", {
            "parents": [{"parentRef": {"name": "public-gateway"}, "conditions": [
                {"type": "Accepted", "status": "True", "reason": "Accepted", "observedGeneration": 2},
                {"type": "ResolvedRefs", "status": "False", "reason": "BackendNotFound", "observedGeneration": 2},
            ]}],
        }),
        FLUX_GROUP: ("helmreleases", "HelmRelease", "v2", "checkout", "interval", "10m", {
            "conditions": [{"type": "Ready", "status": "True", "reason": "UpgradeSucceeded"}],
        }),
    }


def additional_definition(group, example):
    plural, kind, version, _, field, _, _ = example
    return {
        "apiVersion": f"{CRD_GROUP}/v1", "kind": "CustomResourceDefinition",
        "metadata": metadata("CustomResourceDefinition", f"{plural}.{group}", ""),
        "spec": {"group": group, "scope": "Namespaced", "names": {"kind": kind, "plural": plural}, "versions": [
            {"name": version, "served": True, "storage": True, "additionalPrinterColumns": [
                {"name": field.title(), "type": "string", "jsonPath": f".spec.{field}"},
            ]},
        ]},
    }


def custom_get(root, context, group, version, namespace, resource, name="", output=""):
    examples = additional_custom_resources()
    if group == CRD_GROUP and resource == "customresourcedefinitions":
        if not name and (root / "crd-list-unavailable").is_file():
            record(root, "crd-list-unavailable", resource=resource, version=version)
            detail = "Error from server (ServiceUnavailable): HTTP 503 while reading CRD definitions."
            for attempt in range(12):
                detail += f"\nDiscovery attempt {attempt + 1} could not reach the fixture storage endpoint."
            fail(detail)
        if context == RESTRICTED_CONTEXT:
            fail("Error from server (Forbidden): fixture CRD definitions are restricted")
        definitions = [certificate_definition(), *(additional_definition(group, example) for group, example in examples.items())]
        record(root, "crd-get" if name else "crd-list", resource=resource, version=version)
        if name:
            definition = next((item for item in definitions if item["metadata"]["name"] == name), None)
            if not definition:
                fail("Error from server (NotFound): unknown fixture definition")
            emit(definition)
        else:
            emit({"apiVersion": f"{CRD_GROUP}/v1", "kind": "CustomResourceDefinitionList", **inventory(definitions)})
        return True
    if group in examples:
        plural, kind, served, instance, field, value, state = examples[group]
        if version != served or resource != plural or (name and name != instance):
            fail("Error from server (NotFound): unknown fixture resource")
        api = f"{group}/{version}"
        item = {"apiVersion": api, "kind": kind, "metadata": {**metadata(kind, instance, "qa"), "generation": 2},
                "spec": {field: value}, "status": state}
        emit(item if name else {"apiVersion": api, "kind": f"{kind}List", **inventory([item] if namespace != "ops" else [])})
        return True
    if group != CERT_GROUP or resource != "certificates":
        return False
    if version not in ("v1", "v1beta1"):
        fail("Error from server (NotFound): fixture API version is not served")
    if context == RESTRICTED_CONTEXT and namespace != "qa":
        fail("Error from server (Forbidden): fixture Certificates are only readable in qa")
    matches = certificates(root, version, namespace)
    record(root, "certificate-get" if name else "certificate-list", namespace, name=name, version=version, context=context)
    if name:
        item = next((item for item in matches if item["metadata"]["name"] == name), None)
        if item is None:
            fail("Error from server (NotFound): fixture Certificate not found")
        if output.startswith("jsonpath="):
            fields = item["metadata"]
            print("\n".join([item["apiVersion"], item["kind"], fields["name"], fields["namespace"],
                             fields["uid"], fields["resourceVersion"]]))
        else:
            emit(item)
    else:
        emit({"apiVersion": f"{CERT_GROUP}/{version}", "kind": "CertificateList", **inventory(matches)})
    return True


def apply_patch(item, operations):
    for operation in operations:
        parts = [part.replace("~1", "/").replace("~0", "~") for part in operation["path"].split("/")[1:]]
        leaf = item
        for part in parts[:-1]:
            leaf = leaf[part]
        key = parts[-1]
        kind = operation["op"]
        if kind == "test":
            if leaf.get(key) != operation["value"]:
                fail("Error from server (Conflict): fixture resourceVersion changed")
        elif kind in ("replace", "add"):
            leaf[key] = operation["value"]
        elif kind == "remove":
            leaf.pop(key)
        else:
            fail("unsupported fixture patch")


def fixture_patch(root, context, args, namespace, operand):
    qualified = {f"certificates.{version}.{CERT_GROUP}/checkout-tls": version for version in ("v1", "v1beta1")}
    if context != CONTEXT or namespace != "qa" or operand not in qualified:
        fail("Error from server (Forbidden): fixture patch target is restricted")
    version = qualified[operand]
    dry_run = "--dry-run=server" in args
    record(root, "certificate-dry-run" if dry_run else "certificate-patch", namespace, version=version)
    item = certificates(root, version, namespace)[0]
    if dry_run and (root / "deny-certificate-dry-run").is_file():
        fail("Error from server (Invalid): fixture admission denied the edit")
    apply_patch(item, json.load(sys.stdin))
    if not dry_run:
        item["metadata"]["resourceVersion"] = str(int(item["metadata"]["resourceVersion"]) + 1)
        (root / "certificate-edit.json").write_text(json.dumps(item))
    if dry_run and "-o" in args and args[args.index("-o") + 1] == "json":
        emit(item)
    else:
        print(f"certificate.{CERT_GROUP}/checkout-tls")


PULSE_NODES = ["control-01"] + [f"worker-{index:02}" for index in range(1, 6)]
PULSE_IMAGES = ["Ubuntu 24.04.2 LTS", "Debian GNU/Linux 12 (bookworm)", "Ubuntu 22.04.5 LTS",
                "Rocky Linux 9.5", "Container-Optimized OS from Google 121-18867.90.52", "Ubuntu 24.04.2 LTS"]


def cluster_edit_rows(root, resource, namespace):
    if not (root / "cluster-edits").is_file():
        return []

    def item(kind, name, api_version="v1", **values):
        return {"apiVersion": api_version, "kind": kind, "metadata": metadata(kind, name, namespace), **values}

    if resource == "namespaces":
        return [item("Namespace", name, status={"phase": "Active"}) for name in NAMESPACES]
    if resource == "nodes" and not namespace and (root / "pulse-fixture").exists():
        output = []
        names = PULSE_NODES
        if (root / "pulse-fixture").read_bytes() == b"extended":
            names = names + ["worker-06", "worker-production-eu-central-1-pool-007"]
        for index, name in enumerate(names):
            conditions = [{"type": "Ready", "status": "False" if index == 3 else "True",
                           "lastTransitionTime": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() - 420))}]
            if index == 5:
                conditions.append({"type": "DiskPressure", "status": "True",
                                   "lastTransitionTime": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() - 1020))})
            node = item("Node", name, status={"conditions": conditions,
                        "addresses": [{"type": "InternalIP", "address": f"10.24.0.{index + 20}"}],
                        "nodeInfo": {"osImage": PULSE_IMAGES[index % len(PULSE_IMAGES)], "kubeletVersion": "v1.34.2"},
                        "allocatable": {"cpu": "8", "memory": "32Gi", "pods": "110"}})
            if not index:
                node["metadata"]["labels"]["node-role.kubernetes.io/control-plane"] = ""
            output.append(node)
        return output
    if resource == "nodes" and not namespace:
        node = item("Node", "worker-ui-01", status={"conditions": [{"type": "Ready", "status": "True"}]})
        node["metadata"]["labels"] = {"nodepool": "general", "team": "platform", "kubernetes.io/hostname": "worker-ui-01"}
        return [node]
    if resource == "resourcequotas" and namespace in ("", "qa"):
        quota = item("ResourceQuota", "team-budget", spec={"hard": {"pods": "40", "requests.cpu": "16"}},
                     status={"used": {"pods": "31", "requests.cpu": "8"}})
        quota["metadata"] = metadata("ResourceQuota", "team-budget", "qa")
        return [quota]
    if resource == "horizontalpodautoscalers" and namespace == "qa":
        saved = root / "checkout-hpa.json"
        if saved.is_file():
            return [json.loads(saved.read_text())]
        return [item("HorizontalPodAutoscaler", "checkout-api", "autoscaling/v2",
                     spec={"minReplicas": 2, "maxReplicas": 8,
                           "scaleTargetRef": {"apiVersion": "apps/v1", "kind": "Deployment", "name": "api"},
                           "metrics": [{"type": "Resource", "resource": {"name": "cpu",
                               "target": {"type": "Utilization", "averageUtilization": 65}}}]},
                     status={"currentReplicas": 4, "desiredReplicas": 5})]
    return []


def cluster_fixture_patch(root, context, args, namespace, operand):
    targets = {
        ("", "nodes.v1./worker-ui-01"): "nodes",
        ("qa", "resourcequotas.v1./team-budget"): "resourcequotas",
        ("qa", "horizontalpodautoscalers.v2.autoscaling/checkout-api"): "horizontalpodautoscalers",
    }
    resource = targets.get((namespace, operand))
    if context != CONTEXT or resource is None or not (root / "cluster-edits").is_file():
        return False
    dry_run = "--dry-run=server" in args
    if not dry_run and resource != "horizontalpodautoscalers":
        fail("Error from server (Forbidden): this fixture only saves the HPA policy")
    item = cluster_edit_rows(root, resource, namespace)[0]
    apply_patch(item, json.load(sys.stdin))
    if not dry_run:
        item["metadata"]["resourceVersion"] = str(int(item["metadata"]["resourceVersion"]) + 1)
        (root / "checkout-hpa.json").write_text(json.dumps(item))
    record(root, "cluster-dry-run" if dry_run else "cluster-patch", namespace, resource=resource)
    if dry_run and "-o" in args and args[args.index("-o") + 1] == "json":
        emit(item)
    else:
        print(f"{resource}/{item['metadata']['name']}")
    return True


def investigation(root):
    try:
        return (root / "crash-loop").read_text().strip() or "crash"
    except FileNotFoundError:
        return None


def guided_container(mode, revision):
    item = {"name": "app", "image": "fixture.invalid/api"}
    if mode == "goal-oom":
        item["resources"] = {"limits": {"memory": "256Mi" if revision == 2 else "512Mi"}}
    elif mode == "goal-probe":
        item["livenessProbe"] = {"httpGet": {"path": "/live", "port": 8080},
                                 "failureThreshold": 3, "timeoutSeconds": 1 if revision == 2 else 3}
    elif mode == "goal-image":
        item["image"] += ":missing" if revision == 2 else "@sha256:" + "a" * 64
    return item


def guided_time(root):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime((root / "crash-loop").stat().st_mtime))


def rows(resource, namespace):
    root = Path(__file__).resolve().parent
    grouped = (root / "group-logs").exists()
    failure = investigation(root)

    def owner(kind, name):
        return {"apiVersion": "apps/v1", "kind": kind, "name": name,
                "uid": metadata(kind, name, "qa")["uid"], "controller": True}

    if resource == "events" and namespace == "qa" and (root / "pulse-fixture").exists():
        return [{"apiVersion": "v1", "kind": "Event", "metadata": metadata("Event", "api-03.unhealthy", namespace),
                 "involvedObject": {"kind": "Pod", "uid": "desktop-qa-Pod-api-03", "namespace": "qa", "name": "api-03"},
                 "type": "Warning", "reason": "Unhealthy", "message": "Readiness probe failed",
                 "lastTimestamp": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() - 300)), "count": 1}]
    if resource == "pods":
        items = [pod(name, scope) for scope in (NAMESPACES if not namespace else [namespace])
                 for name in (QA_PODS if scope == "qa" else ("api-02",))]
        gate = root / "hold-qa-pods"
        if namespace == "qa" and gate.exists():
            (root / "qa-pods-started").touch()
            deadline = time.monotonic() + 8
            while gate.exists() and time.monotonic() < deadline:
                time.sleep(0.025)
        if (root / "recreate-ops-pod").exists():
            for item in items:
                if item["metadata"]["namespace"] == "ops":
                    item["metadata"]["uid"] += "-replacement"
        if (root / "pulse-fixture").exists():
            for index, item in enumerate(items):
                item["spec"]["nodeName"] = PULSE_NODES[1 + index % 5]
                if index in (1, 2):
                    item["status"]["containerStatuses"][0]["ready"] = False
        if (not namespace or namespace == "qa") and (root / "context-browsing").exists():
            items.extend(pod(f"browse-{index:02}", "qa") for index in range(10))
        if failure:
            for item in items:
                if item["metadata"]["name"] == "api-01":
                    item["metadata"]["ownerReferences"] = [owner("ReplicaSet", "api-2")]
                    if failure.startswith("goal-"):
                        item["spec"]["containers"] = [guided_container(failure, 2)]
                    if failure in ("image", "goal-image"):
                        item["status"] = {"phase": "Pending", "containerStatuses": [{
                            "name": "app", "ready": False, "restartCount": 0,
                            "state": {"waiting": {"reason": "ImagePullBackOff"}},
                        }]}
                        continue
                    oom = failure in ("memory", "goal-oom")
                    if oom:
                        item["spec"]["containers"][0]["resources"] = {"limits": {"memory": "256Mi"}}
                    item["status"]["containerStatuses"] = [{
                        "name": "app", "ready": False, "restartCount": 5 if oom else 4,
                        "state": {"waiting": {"reason": "CrashLoopBackOff"}},
                        "lastState": {"terminated": {"exitCode": 137 if oom else 1, "reason": "OOMKilled" if oom else "Error",
                                                     "finishedAt": "2026-12-01T00:01:00Z" if oom else "2026-12-01T00:00:00Z"}},
                    }]
                    if failure.startswith("goal-"):
                        last = item["status"]["containerStatuses"][0]["lastState"]["terminated"]
                        last["finishedAt"] = guided_time(root)
        if grouped:
            for item in items:
                meta = item["metadata"]
                if meta["namespace"] == "qa" and meta["name"] in QA_PODS[:3]:
                    replica = "api-green" if meta["name"] in QA_PODS[:2] else "api-blue"
                    meta["ownerReferences"] = [owner("ReplicaSet", replica)]
                    if (Path(__file__).resolve().parent / "log-sidecars").exists():
                        item["spec"]["containers"].append({"name": "sidecar", "image": "fixture.invalid/sidecar"})
                        item["status"]["containerStatuses"].append({
                            "name": "sidecar", "ready": True, "restartCount": 0, "state": {"running": {}},
                        })
        return items
    if failure and namespace != "ops" and resource in ("deployments", "replicasets"):
        def revision(number, deployment=False):
            kind, name = ("Deployment", "api") if deployment else ("ReplicaSet", f"api-{number}")
            meta = {**metadata(kind, name, "qa"), "generation": number,
                    "annotations": {"deployment.kubernetes.io/revision": str(number)}}
            if not deployment:
                meta["ownerReferences"] = [owner("Deployment", "api")]
            container = {"name": "app", "image": "fixture.invalid/api"}
            if failure == "memory" and number == 2:
                container["resources"] = {"limits": {"memory": "256Mi"}}
            if failure.startswith("goal-"):
                container = guided_container(failure, number)
            elif number == 1:
                container["env"] = [{"name": "REDIS_URL", "valueFrom": {"secretKeyRef": {"name": "redis", "key": "url"}}}]
            template = {"metadata": {"labels": {"app": "api"}}, "spec": {"containers": [container]}}
            return {"apiVersion": "apps/v1", "kind": kind, "metadata": meta,
                    "spec": {"replicas": 1, "template": template, "selector": {"matchLabels": {"app": "api"}}},
                    "status": {"replicas": 1, "observedGeneration": number}}
        return [revision(2, True)] if resource == "deployments" else [revision(2), revision(1)]
    if grouped and resource == "replicasets" and namespace != "ops":
        return [{"apiVersion": "apps/v1", "kind": "ReplicaSet",
                 "metadata": {**metadata("ReplicaSet", name, "qa"), "ownerReferences": [owner("Deployment", "api")],
                              "annotations": {"deployment.kubernetes.io/revision": str(revision)}},
                 "spec": {"replicas": revision}, "status": {"replicas": revision, "readyReplicas": revision}}
                for name, revision in (("api-green", 2), ("api-blue", 1))]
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


def trace_pod_read(root, name):
    """Exercise the actual kubectl binary without accessing a user's cluster or credentials."""
    from http.server import BaseHTTPRequestHandler, HTTPServer
    import subprocess
    import threading

    endpoint = "/api/v1/namespaces/qa/pods/" + name

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_GET(self):
            if urlsplit(self.path).path != endpoint:
                self.send_error(404)
                return
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(json.dumps(pod(name, "qa")).encode())
            with (root / "trace-reads").open("a") as audit:
                audit.write("GET pod\n")

    executable = json.loads((root / "trace-kubectl.json").read_text())
    with HTTPServer(("127.0.0.1", 0), Handler) as server:
        threading.Thread(target=server.serve_forever, args=(0.02,), daemon=True).start()
        try:
            result = subprocess.run([executable, "--kubeconfig=/dev/null",
                                     f"--server=http://127.0.0.1:{server.server_port}", "get", "--raw", endpoint],
                                    env={"HOME": str(root), "PATH": "/usr/bin:/bin"}, timeout=8)
        finally:
            server.shutdown()
        sys.exit(result.returncode)


def kubectl(args):
    root = Path(__file__).resolve().parent

    def flag(key):
        return args[args.index(key) + 1] if key in args and args.index(key) + 1 < len(args) else ""

    if args[:2] == ["config", "view"]:
        # Only this fixture's known file is read, even if the app passes the user's regular config path.
        supplied = os.environ.get("KUBECONFIG")
        if not supplied or Path(supplied).resolve() != root / CONFIG:
            fail("fixture kubeconfig is unavailable")
        emit(json.loads((root / CONFIG).read_text()))
        return

    namespace = flag("--namespace")
    context = flag("--context")
    custom = (root / "custom-resources").is_file()
    if context not in ((CONTEXT, RESTRICTED_CONTEXT) if custom else (CONTEXT,)) or namespace not in ("", *NAMESPACES):
        fail("fixture scope mismatch")
    op = next((arg for arg in args if arg in {"get", "create", "api-resources", "auth", "describe", "logs", "top", "patch"}), "")
    operand = args[args.index(op) + 1] if op and args.index(op) + 1 < len(args) else ""
    if (op == "get" and operand in ("pods/api-01", "pod/api-01") and namespace == "qa"
            and flag("-o") == "json" and (root / "trace-kubectl.json").is_file()):
        trace_pod_read(root, "api-01")
    if op == "api-resources":
        emit({"kind": "APIResourceList", "resources": fixture_api_resources() if custom else []})
    elif op == "auth" and operand == "can-i":
        print("no" if custom and context == RESTRICTED_CONTEXT and "patch" in args else "yes")
    elif op == "get" and operand == "namespaces" and flag("-o") != "json":
        print("\n".join(NAMESPACES))
    elif op == "create":
        item = json.load(sys.stdin)
        name = item.get("metadata", {}).get("name")
        allowed = ["ui-probe"] + [f"ui-batch-{i}" for i in range(1, 6)]
        if namespace != "qa" or item.get("kind") != "ConfigMap" or name not in allowed:
            fail("unexpected manifest")
        dry = "--dry-run=server" in args
        record(root, "manifest-dry-run" if dry else "manifest-write", namespace, resource=name)
        if name == "ui-batch-5":
            fail("Forbidden")
        if not dry:
            if name == "ui-batch-3":
                marker = root / "manifest-first-conflict"
                if not marker.exists():
                    marker.touch()
                    fail("Conflict")
                time.sleep(1.5)
            item["metadata"].update(uid="desktop-" + name, resourceVersion="1")
            (root / (name + ".json")).write_text(json.dumps(item))
        emit(item)
    elif op == "get" and operand == "configmap/menu-probe" and flag("-o").startswith("jsonpath="):
        print("menu-probe", namespace, "menu-uid", "1", sep="\n", end="")
    elif op == "get" and operand == "configmaps" and namespace == "qa" and (root / "ui-batch-3.json").exists():
        emit(inventory([json.loads((root / "ui-batch-3.json").read_text())]))
    elif op == "get" and operand in [f"configmaps/ui-batch-{i}" for i in range(1, 6)]:
        emit(json.loads((root / (operand.split("/")[1] + ".json")).read_text()))
    elif op == "get" and operand == "--raw":
        if flag("--raw") == "/api/v1":
            emit({"groupVersion": "v1", "resources": [{"name": "configmaps", "kind": "ConfigMap",
                  "namespaced": True, "verbs": ["get", "create"]}]})
            return
        path = urlsplit(flag("--raw"))
        if (root / "pulse-fixture").exists() and path.path.startswith("/api/v1/nodes/"):
            node, _, endpoint = path.path.removeprefix("/api/v1/nodes/").partition("/proxy/")
            if node not in PULSE_NODES or node == "worker-03":
                fail("Error from server (Forbidden): nodes/proxy is forbidden")
            index = PULSE_NODES.index(node)
            if endpoint == "stats/summary":
                boot = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(1735732800 + index * 123456))
                emit({"node": {"nodeName": node, "startTime": boot}, "pods": []})
                return
            if endpoint == "metrics/cadvisor":
                if node == "worker-04":
                    print("# no root IO counters")
                    return
                stamp = int(time.time())
                for operation, rate in [("reads", index + 1), ("writes", 1)]:
                    metric = f"container_fs_{operation}_bytes_total"
                    print(f'{metric}{{device="sda",id="/",pod=""}} {stamp * rate * 1048576} {stamp * 1000}')
                    print(f'{metric}{{device="sda",id="/kubepods",pod="api"}} {stamp * 1048576} {stamp * 1000}')
                return
            fail("unexpected kubelet endpoint")
        if (root / "pulse-fixture").exists() and path.path == "/api/v1/namespaces/qa/services/fixture-metrics:9090/proxy/api/v1/query":
            timestamp = time.time()
            results = []
            for index, name in enumerate(PULSE_NODES):
                if name == "worker-03":
                    continue
                for key, value in [("boot", 1735732800 + index * 123456), ("read", 1048576 * (index + 1)), ("write", 524288)]:
                    results.append({"metric": {"node": name, "pulse": key}, "value": [timestamp, str(value)]})
            emit({"status": "success", "data": {"resultType": "vector", "result": results}})
            return
        parts = path.path.strip("/").split("/")
        scope = parts[parts.index("namespaces") + 1] if "namespaces" in parts[:-1] else ""
        resource = parts[-1]
        if scope and scope not in NAMESPACES:
            fail("fixture raw scope mismatch")
        if "watch" in parse_qs(path.query):
            record(root, "watch", scope, resource=resource)
            if custom and parts[:2] == ["apis", CERT_GROUP] and resource == "certificates" \
                    and (root / "watch-certificate-event").is_file():
                item = certificates(root, parts[2], scope)[0]
                emit({"type": "MODIFIED", "object": item})
                return
            # Let the app exercise its polling fallback with a stable, sortable inventory.
            fail("fixture uses polling")
        if custom and parts[:1] == ["apis"] and len(parts) >= 4:
            group, version = parts[1:3]
            rest = parts[5:] if scope else parts[3:]
            if custom_get(root, context, group, version, scope, *rest):
                return
        record(root, "list", scope, resource=resource)
        if (root / "pulse-fixture").exists() and "metrics.k8s.io" in parts and resource == "nodes":
            timestamp = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
            emit(inventory([{"metadata": {"name": name}, "timestamp": timestamp,
                             "usage": {"cpu": str(index + 1), "memory": f"{7 + 4 * index}Gi"}}
                            for index, name in enumerate(PULSE_NODES) if index != 3]))
            return
        emit(inventory([] if "metrics.k8s.io" in parts else rows(resource, scope) + cluster_edit_rows(root, resource, scope)))
    elif op == "get":
        resource, _, name = operand.partition("/")
        if resource == "events" and flag("--field-selector").startswith(f"involvedObject.uid=desktop-{namespace}-Pod-"):
            uid = flag("--field-selector").split("=", 1)[1]
            record(root, "pod-events", namespace, resource=uid)
            if investigation(root) in ("goal-image", "goal-probe") and uid == "desktop-qa-Pod-api-01":
                probe = investigation(root) == "goal-probe"
                event = "replaced-check" if (root / "goal-event-replaced").exists() else "check"
                emit(inventory([{
                    "apiVersion": "v1", "kind": "Event", "metadata": metadata("Event", event, namespace),
                    "involvedObject": {"kind": "Pod", "uid": uid, "namespace": namespace, "name": "api-01",
                                       "fieldPath": "spec.containers{app}"},
                    "type": "Warning", "reason": "Unhealthy" if probe else "Failed",
                    "message": ("Liveness probe failed: timeout" if probe else
                                'Failed to pull image "fixture.invalid/api:missing": manifest unknown'),
                    "source": {"component": "kubelet"}, "lastTimestamp": guided_time(root), "count": 2,
                }]))
                return
            if investigation(root) == "image" and uid == "desktop-qa-Pod-api-01":
                emit(inventory([{
                    "apiVersion": "v1", "kind": "Event", "metadata": metadata("Event", "pull-failed", namespace),
                    "involvedObject": {"kind": "Pod", "uid": uid, "namespace": namespace, "name": "api-01",
                                       "fieldPath": "spec.containers{app}"},
                    "type": "Warning", "reason": "Failed", "message": "Failed to pull image fixture.invalid/api: unauthorized",
                    "lastTimestamp": "2026-12-01T00:02:00Z", "count": 2,
                }]))
                return
            emit(inventory([]))
            return
        if custom and resource == "events" and flag("--field-selector").startswith(
            f"involvedObject.uid=desktop-{namespace}-Certificate-"
        ):
            uid = flag("--field-selector").split("=", 1)[1]
            record(root, "certificate-events", namespace, uid=uid)
            emit(inventory([{
                "apiVersion": "v1", "kind": "Event", "metadata": metadata("Event", "certificate-issued", namespace),
                "involvedObject": {"kind": "Certificate", "uid": uid, "namespace": namespace, "name": "checkout-tls"},
                "type": "Normal", "reason": "Issued", "message": "Fixture certificate issued",
                "lastTimestamp": "2026-12-01T00:00:00Z", "count": 1,
            }]))
            return
        if custom:
            qualified = resource.split(".", 2)
            if len(qualified) == 3:
                plural, version, group = qualified
                if group in (CERT_GROUP, CRD_GROUP) and custom_get(
                    root, context, group, version, namespace, plural, name, flag("-o"),
                ):
                    return
        resource = "pods" if resource == "pod" else resource.split(".")[0]
        if namespace == "qa" and name in QA_PODS and (root / "context-same-name").exists():
            if resource == "secrets" and flag("-o").startswith("go-template="):
                if "{{$value}}" in flag("-o"):
                    record(root, "context-secret-value", namespace)
                    fail("Context preview cannot read Secret values")
                record(root, "context-secret-keys", namespace)
                print(name, namespace, "same-name-secrets", "fixture-key", sep="\n")
                return
            if resource == "configmaps":
                emit({"apiVersion": "v1", "kind": "ConfigMap",
                      "metadata": {**metadata("ConfigMap", name, namespace), "uid": "same-name-configmaps"},
                      "data": {"fixture-key": "local-only"}})
                return
        matches = rows(resource, namespace) + cluster_edit_rows(root, resource, namespace)
        if not name:
            record(root, "list", namespace, resource=resource)
            if resource != "secrets":
                emit(inventory(matches))
            return
        row = next((item for item in matches if item["metadata"]["name"] == name), None)
        if row is None:
            fail("Error from server (NotFound): fixture resource not found")
        record(root, "detail", namespace, resource=resource, name=name, uid=row["metadata"]["uid"])
        if flag("-o").startswith("jsonpath={.apiVersion}"):
            identity = row["metadata"]
            print("\n".join([row["apiVersion"], row["kind"], identity["name"], identity.get("namespace", ""),
                             identity["uid"], identity["resourceVersion"]]))
        elif "jsonpath=" in flag("-o"):
            print(row["metadata"]["uid"])
        else:
            emit(row)
    elif op == "logs":
        record(root, "logs", namespace, resource=operand)
        if (root / "deny-log-api-01").exists() and operand == "pod/api-01":
            fail("Forbidden: fixture log access denied")
        if "--previous=true" in args:
            record(root, "previous-log", namespace, resource=f"{namespace}/{operand}/{flag('--container')}")
            if investigation(root) == "goal-probe":
                print(guided_time(root), "Stopping")
                return
            if investigation(root) == "crash" and operand in ("api-01", "pod/api-01"):
                print("2026-12-01T00:00:00Z token=private-fixture")
                print("2026-12-01T00:00:00Z Missing required environment variable REDIS_URL", flush=True)
                return
        print("2026-12-03T00:00:00Z desktop fixture ready", flush=True)
        if (root / "group-logs").exists() and "--follow=true" in args:
            time.sleep(45)
    elif op == "top":
        print("fixture-node 50m 200Mi")
    elif op == "describe":
        print("Name: " + operand.split("/")[-1] + "\nNamespace: " + namespace + "\nStatus: Running")
    elif (op == "patch" and operand == "deployments.v1.apps/api" and namespace == "qa"
          and context == CONTEXT and investigation(root) in ("crash", "goal-oom", "goal-probe", "goal-image")):
        if "--dry-run=server" not in args or "--type=json" not in args or flag("-o") != "json":
            record(root, "goal-write-blocked", namespace)
            fail("fixture only allows a server dry-run")
        item = rows("deployments", namespace)[0]
        apply_patch(item, json.load(sys.stdin))
        record(root, "goal-dry-run", namespace)
        emit(item)
    elif op == "patch" and cluster_fixture_patch(root, context, args, namespace, operand):
        return
    elif op == "patch" and custom:
        fixture_patch(root, context, args, namespace, operand)
    else:
        record(root, "unsupported", namespace)
        fail("unsupported fixture command; all writes are disabled")


def helm(args):
    if args[:1] != ["list"] or "--kube-context" not in args or "--namespace" not in args:
        fail("unsupported fixture Helm command")
    context = args[args.index("--kube-context") + 1]
    namespace = args[args.index("--namespace") + 1]
    if context != CONTEXT or namespace not in NAMESPACES:
        fail("fixture Helm scope mismatch")
    emit([{"name": "checkout", "namespace": "qa", "chart": "checkout-1.0", "status": "deployed"}]
         if namespace == "qa" else [])


if __name__ == "__main__":
    if "--prepare" in sys.argv[1:]:
        prepare()
    elif Path(__file__).name == "helm":
        helm(sys.argv[1:])
    else:
        kubectl(sys.argv[1:])
