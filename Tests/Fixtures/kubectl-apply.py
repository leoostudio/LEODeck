#!/usr/bin/env python3
"""Discovery, server preview and revision-aware writes for the isolated Apply suite."""
import copy
import json
import os
import pathlib
import sys

args = sys.argv[1:]
assert args[0:2] == ["--context", "apply-fixture"]
assert args.pop(2).startswith("--request-timeout=")
args = args[2:]
ns = ""
if args[0] == "--namespace":
    ns = args[1]
    assert ns in ("qa", "ops")
    args = args[2:]
verb = args[0]
root = pathlib.Path(os.environ["APPLY_STATE"])
store = root / "objects.json"
objects = json.loads(store.read_text()) if store.exists() else {}
dry = "--dry-run=server" in args
resources = {
    "v1": [("configmaps", "ConfigMap"), ("secrets", "Secret"), ("services", "Service"), ("namespaces", "Namespace")],
    "apps/v1": [("deployments", "Deployment")],
    "networking.k8s.io/v1": [("ingresses", "Ingress")],
    "fixture.test/v1": [("widgets", "Widget")],
    "fixture.test/v2": [("widgets", "Widget")],
}


def reject(reason):
    print("Error from server (" + reason + ")", file=sys.stderr)
    sys.exit(1)


if verb == "auth":
    assert args[1] == "can-i" and args[2] in ("create", "patch")
    allowed = not (root / "deny").exists()
    print("yes" if allowed else "no")
    sys.exit(0 if allowed else 1)
if verb == "get" and args[1] == "--raw":
    version = args[2].split("/", 2)[2]
    if version not in resources:
        reject("NotFound")
    print(json.dumps({"groupVersion": version, "resources": [
        {"name": name, "kind": kind, "namespaced": name != "namespaces", "verbs": ["get", "create", "patch"]}
        for name, kind in resources[version]]}))
    sys.exit()
if verb == "get":
    assert "--ignore-not-found=true" in args
    resource, _, name = args[1].partition("/")
    key = "/".join((ns, resource.split(".")[0], name))
    if key in objects:
        if name == "unreadable":
            reject("Forbidden")
        if resource.startswith("deployments."):
            assert "--show-managed-fields" in args
            if (root / "shared").exists():
                owners = objects[key]["metadata"]["managedFields"]
                owners.append(dict(owners[0], manager="another-controller", operation="Apply"))
        print(json.dumps(objects[key]))
    sys.exit()

assert verb in ("apply", "create", "patch")
assert "--field-manager=leo-deck" in args and "--force-conflicts" not in args
assert "--server-side" in args if verb == "apply" else "--server-side" not in args
data = json.load(sys.stdin)
if verb == "patch":
    assert args[1].startswith(("secrets/", "deployments.apps/")) and "--type=json" in args
    key = ns + "/" + args[1].replace("deployments.apps/", "deployments/")
    if args[1].startswith("deployments."):
        assert not (root / "shared").exists()
        assert [op["op"] for op in data] == ["test", "test", "test", "test", "replace"]
        assert data[-1]["path"] == "/spec/template/spec/containers/0/image"
    obj = copy.deepcopy(objects[key])
    meta = obj["metadata"]
    for op in data:
        parent = obj
        *parts, field = op["path"].split("/")[1:]
        for part in parts:
            parent = parent[int(part)] if isinstance(parent, list) else parent[part]
        if op["op"] == "test":
            assert parent[field] == op["value"]
        else:
            assert op["op"] in ("add", "replace")
            parent[field] = op["value"]
else:
    obj = data
    meta = obj["metadata"]
    assert meta.get("namespace", "") == ns
    plural = next(name for name, kind in resources[obj["apiVersion"]] if kind == obj["kind"])
    key = "/".join((ns, plural, meta["name"]))
    if verb == "create":
        if key in objects:
            reject("AlreadyExists")
        if obj["kind"] == "Deployment":
            containers = {'k:{"name":"api"}': {"f:image": {}}}
            spec = {"f:template": {"f:spec": {"f:containers": containers}}}
            meta["managedFields"] = [{"manager": "leo-deck", "operation": "Update", "apiVersion": "apps/v1",
                                      "fieldsType": "FieldsV1", "fieldsV1": {"f:spec": spec}}]
        assert "uid" not in meta and "resourceVersion" not in meta
    else:
        assert obj["kind"] != "Secret"
        if obj["kind"] == "Deployment" and obj["spec"] != objects[key]["spec"]:
            print('Apply failed with 1 conflict: conflict with "other": .spec.template.spec.containers[name="api"].image', file=sys.stderr)
            sys.exit(1)
        assert key in objects
        for field in ("uid", "resourceVersion"):
            if meta[field] != objects[key]["metadata"][field]:
                reject("Conflict")

if meta["name"] == "bad":
    reject("Invalid: SECRET-MARKER")
if meta["name"] == "pruned":
    obj.pop("spec", None)
if meta["name"] == "lost-reply" and not dry:
    reject("Timeout")
if meta["name"] == "newer" and not dry:
    reject("Conflict")
if not dry:
    meta["resourceVersion"] = str(1 + int(meta.get("resourceVersion", "0")))
    meta.setdefault("uid", "uid-" + key)
    objects[key] = obj
    store.write_text(json.dumps(objects))
    with (root / "writes").open("a") as audit:
        audit.write(key + "\n")
print(json.dumps(obj))
