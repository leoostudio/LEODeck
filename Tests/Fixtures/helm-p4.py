#!/usr/bin/env python3
"""Offline Helm read-only fixture for two contexts with a same-name release."""
import json
import os
from pathlib import Path
import sys

args = sys.argv[1:]


def flag(name, default=""):
    return args[args.index(name) + 1] if name in args else default


context = flag("--kube-context")
namespace = flag("--namespace")
dev = context == "dev-fixture"
assert context in ("dev-fixture", "prod-fixture")
assert namespace == "qa" or "--all-namespaces" in args
expected_kubeconfig = os.environ.get("LEODECK_EXPECTED_HELM_KUBECONFIG")
if expected_kubeconfig is not None:
    assert os.environ.get("KUBECONFIG") == expected_kubeconfig
    assert "HELM_KUBEAPISERVER" not in os.environ
op = args[0]
with (Path(__file__).resolve().parent / "p4-audit.jsonl").open("a") as audit:
    audit.write(json.dumps({"operation": "helm-" + op, "context": context, "namespace": namespace, "args": args}) + "\n")
if op == "list":
    print(json.dumps([{"name": "web", "namespace": "qa", "status": "deployed",
                       "chart": "dev-service-2.0" if dev else "prod-service-9.0"}]))
elif not dev:
    print("Error: release history: Forbidden to read release storage", file=sys.stderr)
    raise SystemExit(1)
elif op == "status":
    assert args[1] == "web"
    print("NAME: web\nNAMESPACE: qa\nSTATUS: deployed\nDESCRIPTION: dev fixture release")
elif op == "history":
    assert args[1] == "web"
    print(json.dumps([{"revision": 2, "status": "deployed", "chart": "dev-service-2.0", "description": "dev history"},
                      {"revision": 1, "status": "superseded", "chart": "dev-service-1.0"}]))
elif op == "get":
    assert args[2] == "web"
    print(("fixtureValues: dev\n" if args[1] == "values" else "kind: Service\nmetadata:\n  name: web-dev\n"))
else:
    raise AssertionError("fixture supports Helm reads only")
