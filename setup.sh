#!/usr/bin/env bash
# One-command setup: kind cluster "demo" + ingress-nginx + local image + Helm release "demo".
# Safe to re-run: every step either reuses what exists or converges to the same state.
set -Eeuo pipefail
cd "$(dirname "$0")"

CLUSTER=demo
CTX=kind-demo
NS=demo
RELEASE=demo
HOST=demo.local
INGRESS_URL=https://raw.githubusercontent.com/kubernetes/ingress-nginx/controller-v1.15.1/deploy/static/provider/kind/deploy.yaml
INGRESS_SHA256=2a3ae008c8786431115502644e77ab398fdebfb721a5d1195ed3089cde3299df

log() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
# retry <attempts> <cmd...>: run cmd every 2s until it succeeds or attempts run out.
retry() {
  local n=$1 i; shift
  for ((i = 1; i <= n; i++)); do "$@" && return 0; sleep 2; done
  return 1
}
on_error() {
  printf '\nsetup.sh failed at line %s. Recent state of namespace %s:\n' "$1" "$NS" >&2
  kubectl --context "$CTX" -n "$NS" get pods -o wide 2>/dev/null >&2 || true
  kubectl --context "$CTX" -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 >&2 || true
}
trap 'on_error $LINENO' ERR
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# ---------------------------------------------------------------- prerequisites
log "Checking prerequisites"
for tool in docker kind kubectl helm curl sha256sum; do
  command -v "$tool" >/dev/null || die "'$tool' is not on PATH"
done
docker info >/dev/null 2>&1 || die "cannot reach the Docker daemon (is it running? is your user in the docker group?)"

# ---------------------------------------------------------------- kind cluster
if kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then
  log "Reusing kind cluster '$CLUSTER'"
  docker start "$CLUSTER-control-plane" >/dev/null 2>&1 || true   # node is stopped after a host reboot
  docker port "$CLUSTER-control-plane" 80/tcp >/dev/null 2>&1 \
    || die "cluster '$CLUSTER' has no host port 80 mapping; delete it with: kind delete cluster --name $CLUSTER"
  kind export kubeconfig --name "$CLUSTER" >/dev/null
  retry 60 kubectl --context "$CTX" get --raw /readyz >/dev/null 2>&1 || die "API server did not become ready"
  kubectl --context "$CTX" get nodes -l ingress-ready=true -o name | grep -q . \
    || die "cluster '$CLUSTER' was created without the ingress config; run: kind delete cluster --name $CLUSTER"
  if [[ -n "${KIND_NODE_IMAGE:-}" ]]; then
    echo "note: KIND_NODE_IMAGE is ignored because the cluster already exists"
  fi
else
  # The node binds host ports 80/443; fail early with a clear message instead of a docker error.
  if command -v ss >/dev/null; then
    for port in 80 443; do
      [[ -z "$(ss -ltnH "sport = :$port")" ]] || die "host port $port is already in use; free it before running setup.sh"
    done
  fi
  log "Creating kind cluster '$CLUSTER' (ports 80/443 on 127.0.0.1)"
  # syncFrequency 10s: kubelet refreshes ConfigMap volumes faster (default 1m), so live config edits land in ~10-20s.
  kind create cluster --name "$CLUSTER" ${KIND_NODE_IMAGE:+--image "$KIND_NODE_IMAGE"} --wait 120s --config - <<'EOF'
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
kubeadmConfigPatches:
- |
  kind: KubeletConfiguration
  syncFrequency: 10s
nodes:
- role: control-plane
  kubeadmConfigPatches:
  - |
    kind: InitConfiguration
    nodeRegistration:
      kubeletExtraArgs:
        node-labels: "ingress-ready=true"
  extraPortMappings:
  - {containerPort: 80, hostPort: 80, listenAddress: "127.0.0.1", protocol: TCP}
  - {containerPort: 443, hostPort: 443, listenAddress: "127.0.0.1", protocol: TCP}
EOF
fi
kubectl --context "$CTX" wait --for=condition=Ready nodes --all --timeout=120s

# ---------------------------------------------------------------- ingress-nginx
log "Installing ingress-nginx controller-v1.15.1 (pinned manifest, sha256 checked)"
curl -fsSL --retry 3 -o "$TMP/ingress-nginx.yaml" "$INGRESS_URL"
echo "$INGRESS_SHA256  $TMP/ingress-nginx.yaml" | sha256sum -c --quiet - || die "ingress-nginx manifest checksum mismatch"
want_image=$(grep -m1 -oE 'registry\.k8s\.io/ingress-nginx/controller:[^[:space:]]+' "$TMP/ingress-nginx.yaml")
have_image=$(kubectl --context "$CTX" -n ingress-nginx get deploy ingress-nginx-controller \
  -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true)
if [[ "$have_image" == "$want_image" ]]; then
  echo "ingress-nginx already installed at the pinned version, skipping apply"
else
  kubectl --context "$CTX" apply -f "$TMP/ingress-nginx.yaml"
fi
log "Waiting for the ingress-nginx controller and its admission webhook"
kubectl --context "$CTX" -n ingress-nginx wait --for=condition=Ready pod \
  -l app.kubernetes.io/component=controller --timeout=300s
# The webhook rejects Ingresses until its certificate is patched in; probe the exact path Helm will use.
retry 30 kubectl --context "$CTX" -n default create ingress webhook-probe \
  --rule="probe.local/=probe:80" --dry-run=server -o name >/dev/null 2>&1 \
  || die "ingress-nginx admission webhook is not accepting requests"

# ---------------------------------------------------------------- image
# image_value <key>: read image.<key> from chart/values.yaml (block or flow style), no yq needed.
image_value() {
  sed -n '/^image:/,/^[^[:space:]#]/p' chart/values.yaml \
    | grep -oE "(^|[{,[:space:]])$1:[[:space:]]*[^,}#[:space:]]+" \
    | sed -nE "1{s/.*:[[:space:]]*//; s/[\"']//g; p}"
}
REPO=$(image_value repository)
TAG=$(image_value tag)
[[ -n "$REPO" && -n "$TAG" ]] || die "could not read image.repository/image.tag from chart/values.yaml"
IMAGE="$REPO:$TAG"

log "Building image $IMAGE"
docker build --provenance=false --sbom=false -t "$IMAGE" service/

log "Loading $IMAGE into the kind node"
if ! kind load docker-image "$IMAGE" --name "$CLUSTER"; then
  # Docker's containerd image store can break 'kind load docker-image' (kind#3795); load a single-platform archive instead.
  echo "kind load docker-image failed, falling back to an image archive"
  docker save --platform "$(docker version -f '{{.Server.Os}}/{{.Server.Arch}}')" -o "$TMP/image.tar" "$IMAGE"
  kind load image-archive "$TMP/image.tar" --name "$CLUSTER"
fi
IMAGE_ID=$(docker image inspect -f '{{.Id}}' "$IMAGE")
IMAGE_ID=${IMAGE_ID#sha256:}

# ---------------------------------------------------------------- helm release
if helm list --kube-context "$CTX" -n "$NS" --pending -q 2>/dev/null | grep -qx "$RELEASE"; then
  log "Release '$RELEASE' is stuck in a pending state from an interrupted run; recovering"
  helm rollback "$RELEASE" --kube-context "$CTX" -n "$NS" --wait \
    || helm uninstall "$RELEASE" --kube-context "$CTX" -n "$NS" --wait
fi

log "Installing chart as release '$RELEASE' in namespace '$NS'"
# Helm 4 defaults to server-side apply. After a `kubectl patch` of the ConfigMap, kubectl
# co-owns those fields and every later upgrade fails with a field-manager conflict.
# Client-side apply (Helm 3 behaviour) lets the chart win again; later `--server-side=auto`
# upgrades inherit this mode from the release. Helm 3 has no such flag, so add it only on v4.
helm_apply=()
[[ "$(helm version --template '{{.Version}}')" == v4* ]] && helm_apply=(--server-side=false)

# The image-id annotation rolls the pods when the image content changes under the same tag.
helm upgrade --install "$RELEASE" ./chart --kube-context "$CTX" -n "$NS" --create-namespace \
  "${helm_apply[@]}" \
  --set-string "podAnnotations.image-id=${IMAGE_ID:0:12}" --wait --timeout 5m

# ---------------------------------------------------------------- smoke test
log "Smoke test: GET http://127.0.0.1/ with Host: $HOST"
retry 30 curl -fsS -H "Host: $HOST" http://127.0.0.1/ 2>/dev/null || die "service not reachable through the Ingress"
echo

log "Done. Verify with:"
cat <<EOF
  curl -s -H 'Host: $HOST' http://127.0.0.1/
  curl -s -o /dev/null -w '%{http_code}\n' -H 'Host: $HOST' http://127.0.0.1/healthz
  kubectl --context $CTX -n $NS get pods,svc,ingress
EOF
