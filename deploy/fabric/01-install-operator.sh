#!/usr/bin/env bash
set -euo pipefail

# Install the vendored bevel-operator-fabric on all 3 clusters.
# We use the chart that ships with ../../bevel-operator-fabric/chart/hlf-operator
# rather than kfs/hlf-operator from the public helm repo, because:
#   - the vendored tree is v1.14.0 + 28 commits, with PR #307-310 namespace/Gateway
#     API fixes that fix the peer/orderer/CA service construction bugs we hit.
#   - the published chart (v1.13.0) still has the removed kube-rbac-proxy sidecar,
#     requiring a gcr.io image patch. Vendored chart templates already drop it.
# Reference: https://hyperledger-bevel.github.io/bevel-operator-fabric/

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/env.sh"

REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
CHART_PATH="$REPO_ROOT/bevel-operator-fabric/chart/hlf-operator"

: "${OPERATOR_IMAGE:=ttl.sh/redledger-hlf-operator}"
: "${OPERATOR_TAG:=24h}"

if [[ ! -d "$CHART_PATH" ]]; then
    echo "FATAL: vendored chart not found at $CHART_PATH" >&2
    exit 1
fi

KUBECONFIGS=("$KUBECONFIG_EU1" "$KUBECONFIG_US1")
CLUSTER_NAMES=("fabric-eu1" "fabric-us1")

for i in "${!KUBECONFIGS[@]}"; do
    export KUBECONFIG="${KUBECONFIGS[$i]}"
    cluster="${CLUSTER_NAMES[$i]}"
    echo "=== Installing hlf-operator on $cluster ==="

    istioctl install --set profile=default -y
    kubectl apply -f - <<EOF
apiVersion: networking.istio.io/v1beta1
kind: Gateway
metadata:
  name: hlf-gateway
  namespace: istio-system
spec:
  selector:
    istio: ingressgateway
  servers:
    - port:
        number: 443
        name: https
        protocol: HTTPS
      tls:
        mode: PASSTHROUGH
      hosts:
        - "*.sslip.io"
EOF

    if helm status hlf-operator -n hlf-operator 2>/dev/null | grep -q "pending-install"; then
        echo "  Cleaning broken helm release..."
        helm uninstall hlf-operator -n hlf-operator || true
        sleep 5
    fi

    helm upgrade --install hlf-operator "$CHART_PATH" \
        --namespace=hlf-operator \
        --create-namespace \
        --set image.repository="$OPERATOR_IMAGE" \
        --set image.tag="$OPERATOR_TAG" \
        --set image.pullPolicy=Always

    echo "  Waiting for hlf-operator to be ready..."
    kubectl rollout status deployment/hlf-operator-controller-manager \
        -n hlf-operator --timeout=180s

    # Sanity check: CRDs must be present (the whole point of vendoring).
    for crd in fabriccas.hlf.kungfusoftware.es \
               fabricpeers.hlf.kungfusoftware.es \
               fabricorderernodes.hlf.kungfusoftware.es \
               fabricmainchannels.hlf.kungfusoftware.es \
               fabricfollowerchannels.hlf.kungfusoftware.es; do
        if ! kubectl get crd "$crd" >/dev/null 2>&1; then
            echo "FATAL: CRD $crd missing on $cluster" >&2
            exit 1
        fi
    done

    echo "=== hlf-operator installed on $cluster ==="
done

echo "All operators installed (vendored $OPERATOR_IMAGE:$OPERATOR_TAG). Proceeding to CA deployment."
