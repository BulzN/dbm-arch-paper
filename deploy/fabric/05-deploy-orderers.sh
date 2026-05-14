#!/usr/bin/env bash
set -euo pipefail

# Deploy 3 orderer nodes on eu1 only.
# Post-create: patch with sidecar-off + hostname anti-affinity.
# Pattern: kfsoftware/meetup-k8s-hlf-2024 step 5.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/env.sh"

export KUBECONFIG="$KUBECONFIG_EU1"

INGRESS_IP=$(kubectl get svc -n istio-system istio-ingressgateway \
    -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
DNS_BASE="${INGRESS_IP//./-}.sslip.io"
echo "=== Deploying orderers on fabric-eu1 (DNS: $DNS_BASE) ==="

orderer_tuning_patch() {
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
                "app": "hlf-ordnode"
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

patch_orderer() {
    local name="$1"
    echo "  patching $name with sidecar-off + anti-affinity"
    kubectl patch fabricorderernode "$name" -n "$NS" --type merge \
        -p "$(orderer_tuning_patch)"
}

kubectl hlf ordnode create --image=$ORDERER_IMAGE --version=$ORDERER_VERSION \
    --storage-class=$SC_NAME --enroll-id=orderer --mspid=OrdererEU1MSP \
    --enroll-pw=ordererpw --capacity=2Gi --name=orderer-eu1-node1 \
    --ca-name=orderer-eu1-ca.default \
    --hosts="orderer0-ord.${DNS_BASE}" \
    --admin-hosts="admin-orderer0-ord.${DNS_BASE}" \
    --istio-port=443
patch_orderer orderer-eu1-node1

kubectl hlf ordnode create --image=$ORDERER_IMAGE --version=$ORDERER_VERSION \
    --storage-class=$SC_NAME --enroll-id=orderer --mspid=OrdererEU1MSP \
    --enroll-pw=ordererpw --capacity=2Gi --name=orderer-eu1-node2 \
    --ca-name=orderer-eu1-ca.default \
    --hosts="orderer1-ord.${DNS_BASE}" \
    --admin-hosts="admin-orderer1-ord.${DNS_BASE}" \
    --istio-port=443
patch_orderer orderer-eu1-node2

kubectl hlf ordnode create --image=$ORDERER_IMAGE --version=$ORDERER_VERSION \
    --storage-class=$SC_NAME --enroll-id=orderer --mspid=OrdererEU1MSP \
    --enroll-pw=ordererpw --capacity=2Gi --name=orderer-eu1-node3 \
    --ca-name=orderer-eu1-ca.default \
    --hosts="orderer2-ord.${DNS_BASE}" \
    --admin-hosts="admin-orderer2-ord.${DNS_BASE}" \
    --istio-port=443
patch_orderer orderer-eu1-node3

echo "Waiting for orderers..."
kubectl wait --timeout=180s --for=condition=Running fabricorderernodes.hlf.kungfusoftware.es --all

echo "All 3 orderer nodes deployed (sidecar injection disabled, host anti-affinity applied)."
