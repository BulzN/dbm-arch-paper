#!/usr/bin/env bash
set -euo pipefail

# Deploy CAs: org1-ca + orderer-eu1-ca on eu1, org2-ca on eu2
# Pattern: kfsoftware/meetup-k8s-hlf-2024 steps 4.1, 4.2, 5

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/env.sh"

get_dns_base() {
    local ingress_ip
    ingress_ip=$(kubectl get svc -n istio-system istio-ingressgateway \
        -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
    echo "${ingress_ip//./-}.sslip.io"
}

# --- fabric-eu1: org1-ca + orderer-eu1-ca ---
export KUBECONFIG="$KUBECONFIG_EU1"
DNS_BASE_EU1=$(get_dns_base)
echo "=== fabric-eu1 DNS base: $DNS_BASE_EU1 ==="

kubectl hlf ca create --image=$CA_IMAGE --version=$CA_VERSION \
    --storage-class=$SC_NAME --capacity=2Gi --name=org1-ca \
    --enroll-id=enroll --enroll-pw=enrollpw \
    --hosts="org1-ca.${DNS_BASE_EU1}" --istio-port=443

kubectl hlf ca create --image=$CA_IMAGE --version=$CA_VERSION \
    --storage-class=$SC_NAME --capacity=2Gi --name=orderer-eu1-ca \
    --enroll-id=enroll --enroll-pw=enrollpw \
    --hosts="orderer-eu1-ca.${DNS_BASE_EU1}" --istio-port=443

# --- fabric-eu2: org2-ca ---
export KUBECONFIG="$KUBECONFIG_EU2"
DNS_BASE_EU2=$(get_dns_base)
echo "=== fabric-eu2 DNS base: $DNS_BASE_EU2 ==="

kubectl hlf ca create --image=$CA_IMAGE --version=$CA_VERSION \
    --storage-class=$SC_NAME --capacity=2Gi --name=org2-ca \
    --enroll-id=enroll --enroll-pw=enrollpw \
    --hosts="org2-ca.${DNS_BASE_EU2}" --istio-port=443

# --- Wait for all CAs ---
echo "Waiting for CAs..."
export KUBECONFIG="$KUBECONFIG_EU1"
kubectl wait --timeout=180s --for=condition=Running fabriccas.hlf.kungfusoftware.es --all
export KUBECONFIG="$KUBECONFIG_EU2"
kubectl wait --timeout=180s --for=condition=Running fabriccas.hlf.kungfusoftware.es --all

echo "All CAs deployed."
