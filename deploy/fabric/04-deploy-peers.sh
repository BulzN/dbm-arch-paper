#!/usr/bin/env bash
set -euo pipefail

# Deploy peers: org1-peer0 on eu1, org2-peer0 on eu2
# After creation, patch each FabricPeer with:
#   - sidecar.istio.io/inject=false   (Fabric already does mTLS peer-to-peer,
#                                       Envoy sidecar is pure overhead)
#   - podAntiAffinity topologyKey=kubernetes.io/hostname for app=fabric-peer
#     (keeps peer pods on separate VMs so commit-stage I/O parallelises)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/env.sh"

get_dns_base() {
    local ingress_ip
    ingress_ip=$(kubectl get svc -n istio-system istio-ingressgateway \
        -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
    echo "${ingress_ip//./-}.sslip.io"
}

# Build the JSON patch once; reuse for each peer.
peer_tuning_patch() {
    cat <<'EOF'
{
  "spec": {
    "podAnnotations": {
      "sidecar.istio.io/inject": "false"
    },
    "affinity": {
      "podAntiAffinity": {
        "requiredDuringSchedulingIgnoredDuringExecution": [
          {
            "labelSelector": {
              "matchLabels": {
                "app": "hlf-peer"
              }
            },
            "topologyKey": "kubernetes.io/hostname"
          }
        ]
      }
    }
  }
}
EOF
}

patch_peer() {
    local name="$1"
    echo "  patching $name with sidecar-off + anti-affinity"
    kubectl patch fabricpeer "$name" -n "$NS" --type merge \
        -p "$(peer_tuning_patch)"
}

# --- fabric-eu1: org1-peer0 ---
export KUBECONFIG="$KUBECONFIG_EU1"
DNS_BASE=$(get_dns_base)
echo "=== Deploying org1-peer0 on fabric-eu1 ==="

kubectl hlf peer create --statedb=leveldb \
    --image=$PEER_IMAGE --version=$PEER_VERSION \
    --storage-class=$SC_NAME --enroll-id=peer --mspid=Org1MSP \
    --enroll-pw=peerpw --capacity=5Gi --name=org1-peer0 \
    --ca-name=org1-ca.default \
    --hosts="peer0-org1.${DNS_BASE}" --istio-port=443
patch_peer org1-peer0

# --- fabric-eu2: org2-peer0 ---
export KUBECONFIG="$KUBECONFIG_EU2"
DNS_BASE=$(get_dns_base)
echo "=== Deploying org2-peer0 on fabric-eu2 ==="

kubectl hlf peer create --statedb=leveldb \
    --image=$PEER_IMAGE --version=$PEER_VERSION \
    --storage-class=$SC_NAME --enroll-id=peer --mspid=Org2MSP \
    --enroll-pw=peerpw --capacity=5Gi --name=org2-peer0 \
    --ca-name=org2-ca.default \
    --hosts="peer0-org2.${DNS_BASE}" --istio-port=443
patch_peer org2-peer0

# --- Wait ---
echo "Waiting for peers..."
export KUBECONFIG="$KUBECONFIG_EU1"
kubectl wait --timeout=180s --for=condition=Running fabricpeers.hlf.kungfusoftware.es --all
export KUBECONFIG="$KUBECONFIG_EU2"
kubectl wait --timeout=180s --for=condition=Running fabricpeers.hlf.kungfusoftware.es --all

echo "All peers deployed (sidecar injection disabled, host anti-affinity applied)."
