#!/bin/bash
set -euo pipefail

project_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
if [[ $# -gt 1 || ( $# -eq 1 && "$1" != --crashloop && "$1" != --two-clusters ) ]]; then
    printf 'Usage: %s [--crashloop | --two-clusters]\n' "$0" >&2
    exit 2
fi
export LEODECK_CRASHLOOP_KIND_ONLY=0
if [[ "${1:-}" == --crashloop ]]; then
    export LEODECK_CRASHLOOP_KIND_ONLY=1
fi
unset LEODECK_ARCHIVE_KIND_CONFIG LEODECK_KIND_E2E_PEER
kind_version=v0.30.0
node_image='kindest/node:v1.34.0@sha256:7416a61b42b1662ca6ca89f02028ac133a309a2a30ba309614e8ec94d976dc5a'

for tool in docker kubectl python3 xcrun curl; do
    if ! command -v "$tool" >/dev/null; then
        printf 'Missing required tool %s. See docs/development.md#kubernetes-end-to-end-tests for prerequisites.\n' "$tool" >&2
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
peer_attempted=false
peer="$cluster-peer"
peer_config="$run_directory/peer.kubeconfig"

export KUBECONFIG="$admin_config"
export KIND_EXPERIMENTAL_PROVIDER=docker

remove_test_cluster() {
    local name="$1" config="$2" nodes
    if "$kind" delete cluster --name "$name" --kubeconfig "$config" &&
        nodes=$(docker ps -a --filter "label=io.x-k8s.kind.cluster=$name" --format '{{.Names}}') &&
        [[ -z "$nodes" ]]; then
        printf 'Removed temporary cluster %s.\n' "$name"
    else
        printf 'Could not verify removal of temporary cluster %s.\n' "$name" >&2
        return 1
    fi
}

cleanup() {
    local result=$?
    trap - EXIT
    if "$peer_attempted"; then
        remove_test_cluster "$peer" "$peer_config" || result=1
    fi
    if "$cluster_attempted"; then
        remove_test_cluster "$cluster" "$admin_config" || result=1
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
curl -q --fail --silent --show-error --location --retry 2 --max-time 120 "$release/$artifact" -o "$kind"
curl -q --fail --silent --show-error --location --retry 2 --max-time 30 "$release/$artifact.sha256sum" -o "$run_directory/kind.sha256"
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

# Only claim an unused name. Never remove nodes that preceded this run.
existing=$(docker ps -aq --filter "label=io.x-k8s.kind.cluster=$cluster")
[[ -z "$existing" ]] || { echo 'Temporary cluster name already in use.' >&2; exit 1; }
cluster_attempted=true
"$kind" create cluster --name "$cluster" --kubeconfig "$admin_config" --image "$node_image" --wait 150s
if [[ "${1:-}" == --two-clusters ]]; then
    existing=$(docker ps -aq --filter "label=io.x-k8s.kind.cluster=$peer")
    [[ -z "$existing" ]] || { echo 'Temporary peer name already in use.' >&2; exit 1; }
    peer_attempted=true
    "$kind" create cluster --name "$peer" --kubeconfig "$peer_config" --image "$node_image" --wait 150s
    KUBECONFIG="$admin_config:$peer_config" "$kubectl_path" config view --flatten --raw > "$reader_config"
    LEODECK_KIND_E2E_CONTEXT="$context" LEODECK_KIND_E2E_PEER="kind-$peer" \
    LEODECK_KIND_E2E_ADMIN="$admin_config" LEODECK_KIND_E2E_READER="$reader_config" \
    LEODECK_KIND_E2E_KUBECTL="$kubectl_path" "$project_root/scripts/test-maintenance.command" --kind-e2e
    exit 0
fi
if [[ "$LEODECK_CRASHLOOP_KIND_ONLY" == 1 ]]; then
    # No unrelated workloads or Secret access. The scenario grants one named patch permission later.
    kubectl_admin create namespace e2e-qa
    kubectl_admin create namespace e2e-ops
    kubectl_admin -n e2e-qa create serviceaccount deck-reader
    kubectl_admin -n e2e-qa create role read --verb=get,list,watch --resource=pods,pods/log,deployments.apps,replicasets.apps
    kubectl_admin -n e2e-qa create rolebinding read --role=read --serviceaccount=e2e-qa:deck-reader
    # Preload the pinned test image when cached, without retagging the host's image.
    expected_image='sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec'
    if [[ "$(docker image inspect busybox:1.37.0 --format '{{.Id}}' 2>/dev/null || true)" == "$expected_image" ]]; then
        # Docker Desktop may cache only the native layers under a multi-platform index.
        # Import just that platform on this run's single node, never all manifest entries.
        arch=$(docker image inspect busybox:1.37.0 --format '{{.Architecture}}')
        docker image save busybox:1.37.0 |
            docker exec -i "$cluster-control-plane" ctr --namespace=k8s.io images import --platform "linux/$arch" -
        docker exec "$cluster-control-plane" crictl inspecti docker.io/library/busybox:1.37.0 >/dev/null
        export LEODECK_CRASHLOOP_TEST_IMAGE=docker.io/library/busybox:1.37.0
    else
        unset LEODECK_CRASHLOOP_TEST_IMAGE
    fi
else
    kubectl_admin apply -f "$project_root/Tests/Fixtures/kind-e2e.yaml"
    kubectl_admin -n e2e-qa wait --for=condition=Ready pod/audit-pod --timeout=120s
    kubectl_admin -n e2e-ops wait --for=condition=Ready pod/audit-pod --timeout=120s
fi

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
