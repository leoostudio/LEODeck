#!/bin/bash
set -euo pipefail

project_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
kind_version=v0.30.0
node_image='kindest/node:v1.34.0@sha256:7416a61b42b1662ca6ca89f02028ac133a309a2a30ba309614e8ec94d976dc5a'

for tool in docker kubectl python3 xcrun curl; do
    if ! command -v "$tool" >/dev/null; then
        printf 'Missing required tool %s. See the end-to-end test prerequisites in README.md.\n' "$tool" >&2
        exit 1
    fi
done
docker info --format '{{.ServerVersion}}' >/dev/null
xcrun --sdk macosx --show-sdk-path >/dev/null
kubectl_path="$(command -v kubectl)"

umask 077
run_directory="$(mktemp -d "${TMPDIR:-/tmp}/leodeck-kind-e2e.XXXXXX")"
cluster="leodeck-e2e-$$-$(printf '%s' "${run_directory##*.}" | LC_ALL=C tr '[:upper:]' '[:lower:]')"
context="kind-$cluster"
admin_config="$run_directory/admin.kubeconfig"
reader_config="$run_directory/reader.kubeconfig"
kind="$run_directory/kind"
cluster_attempted=false

export KUBECONFIG="$admin_config"
export KIND_EXPERIMENTAL_PROVIDER=docker

cleanup() {
    local result=$? nodes
    trap - EXIT
    if "$cluster_attempted"; then
        if "$kind" delete cluster --name "$cluster" --kubeconfig "$admin_config" &&
            nodes=$(docker ps -a --filter "label=io.x-k8s.kind.cluster=$cluster" --format '{{.Names}}') &&
            [[ -z "$nodes" ]]; then
            printf 'Removed temporary cluster %s.\n' "$cluster"
        else
            printf 'Could not verify removal of temporary cluster %s.\n' "$cluster" >&2
            [[ "$result" != 0 ]] || result=1
        fi
    fi
    rm -rf -- "$run_directory" || { [[ "$result" != 0 ]] || result=1; }
    exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [[ "$(uname -m)" == arm64 ]]; then
    artifact=kind-darwin-arm64
else
    artifact=kind-darwin-amd64
fi
release="https://github.com/kubernetes-sigs/kind/releases/download/$kind_version"
curl --fail --silent --show-error --location --retry 2 --max-time 120 "$release/$artifact" -o "$kind"
curl --fail --silent --show-error --location --retry 2 --max-time 30 "$release/$artifact.sha256sum" -o "$run_directory/kind.sha256"
expected="$(awk 'NR == 1 { print $1 }' "$run_directory/kind.sha256")"
actual="$(shasum -a 256 "$kind" | awk '{ print $1 }')"
if [[ "$actual" != "$expected" ]]; then
    printf 'Checksum mismatch for %s %s.\n' "$kind_version" "$artifact" >&2
    exit 1
fi
chmod 700 "$kind"

kubectl_admin() {
    "$kubectl_path" --kubeconfig "$admin_config" --context "$context" --cache-dir "$run_directory/admin-cache" "$@"
}

cluster_attempted=true
"$kind" create cluster --name "$cluster" --kubeconfig "$admin_config" --image "$node_image" --wait 150s
kubectl_admin apply -f "$project_root/Tests/Fixtures/kind-e2e.yaml"
kubectl_admin -n e2e-qa wait --for=condition=Ready pod/audit-pod --timeout=120s
kubectl_admin -n e2e-ops wait --for=condition=Ready pod/audit-pod --timeout=120s

kubectl_admin config view --minify --flatten --raw -o json > "$run_directory/cluster.json"
kubectl_admin -n e2e-qa create token deck-reader --duration=1h |
    python3 -c '
import json
from pathlib import Path
import sys

config = json.loads(Path(sys.argv[1]).read_text())
token = sys.stdin.read().strip()
if not token:
    sys.exit("The API server did not issue a test token.")
config["users"] = [{"name": "deck-reader", "user": {"token": token}}]
config["contexts"][0]["context"].update(user="deck-reader", namespace="e2e-qa")
with Path(sys.argv[2]).open("x") as output:
    json.dump(config, output)
' "$run_directory/cluster.json" "$reader_config"
rm -- "$run_directory/cluster.json"

LEODECK_KIND_E2E_CONTEXT="$context" \
LEODECK_KIND_E2E_ADMIN="$admin_config" \
LEODECK_KIND_E2E_READER="$reader_config" \
LEODECK_KIND_E2E_KUBECTL="$kubectl_path" \
    "$project_root/scripts/test-maintenance.command" --kind-e2e
