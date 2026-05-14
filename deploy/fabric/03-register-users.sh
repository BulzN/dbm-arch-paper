#!/usr/bin/env bash
set -euo pipefail

# Register users: peer+admin for Org1/Org2, orderer+admin for OrdererEU1
# Pattern: kfsoftware/meetup-k8s-hlf-2024 steps 4.1, 4.2, 5

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/env.sh"

# --- fabric-eu1: Org1 + OrdererEU1 ---
export KUBECONFIG="$KUBECONFIG_EU1"
echo "=== Registering users on fabric-eu1 ==="

kubectl hlf ca register --name=org1-ca --user=peer --secret=peerpw --type=peer \
    --enroll-id enroll --enroll-secret=enrollpw --mspid Org1MSP

kubectl hlf ca register --name=org1-ca --user=admin --secret=adminpw --type=admin \
    --enroll-id enroll --enroll-secret=enrollpw --mspid Org1MSP

kubectl hlf ca register --name=orderer-eu1-ca --user=orderer --secret=ordererpw \
    --type=orderer --enroll-id enroll --enroll-secret=enrollpw --mspid=OrdererEU1MSP

kubectl hlf ca register --name=orderer-eu1-ca --user=admin --secret=adminpw \
    --type=admin --enroll-id enroll --enroll-secret=enrollpw --mspid=OrdererEU1MSP

# --- fabric-eu2: Org2 ---
export KUBECONFIG="$KUBECONFIG_EU2"
echo "=== Registering users on fabric-eu2 ==="

kubectl hlf ca register --name=org2-ca --user=peer --secret=peerpw --type=peer \
    --enroll-id enroll --enroll-secret=enrollpw --mspid Org2MSP

kubectl hlf ca register --name=org2-ca --user=admin --secret=adminpw --type=admin \
    --enroll-id enroll --enroll-secret=enrollpw --mspid Org2MSP

echo "All users registered."
