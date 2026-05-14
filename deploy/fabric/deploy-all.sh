#!/usr/bin/env bash
set -euo pipefail

# Orchestrator: deploys the full Fabric network using the topology config.
# Usage: TOPOLOGY=minimal ./deploy-all.sh
#        TOPOLOGY=medium ./deploy-all.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/env.sh"
source "$SCRIPT_DIR/topology.sh"

echo ""
echo "=========================================="
echo "  Deploying Fabric with topology: $TOPOLOGY"
echo "=========================================="

# ============================================================
# Step 1: Deploy CAs
# ============================================================
echo ""
echo "=== Step 1: Deploying CAs ==="

for cluster in "${CLUSTERS[@]}"; do
    export KUBECONFIG="${CLUSTER_KUBECONFIG[$cluster]}"
    DNS_BASE=$(get_dns_base "$cluster")

    for org in ${CLUSTER_ORGS[$cluster]}; do
        echo "  Creating ${org}-ca on $cluster ($DNS_BASE)"
        kubectl hlf ca create --image=$CA_IMAGE --version=$CA_VERSION \
            --storage-class=$SC_NAME --capacity=2Gi --name="${org}-ca" \
            --enroll-id=enroll --enroll-pw=enrollpw \
            --hosts="${org}-ca.${DNS_BASE}" --istio-port=443
    done
done

# Orderer CA (on orderer cluster)
export KUBECONFIG="${CLUSTER_KUBECONFIG[$ORDERER_CLUSTER]}"
DNS_BASE=$(get_dns_base "$ORDERER_CLUSTER")
echo "  Creating ${ORDERER_ORG}-ca on $ORDERER_CLUSTER ($DNS_BASE)"
kubectl hlf ca create --image=$CA_IMAGE --version=$CA_VERSION \
    --storage-class=$SC_NAME --capacity=2Gi --name="${ORDERER_ORG}-ca" \
    --enroll-id=enroll --enroll-pw=enrollpw \
    --hosts="${ORDERER_ORG}-ca.${DNS_BASE}" --istio-port=443

echo "  Waiting for all CAs..."
for cluster in "${CLUSTERS[@]}"; do
    export KUBECONFIG="${CLUSTER_KUBECONFIG[$cluster]}"
    kubectl wait --timeout=180s --for=condition=Running fabriccas.hlf.kungfusoftware.es --all
done
echo "  CAs running. Waiting 15s for TLS readiness..."
sleep 15

# ============================================================
# Step 2: Register users
# ============================================================
echo ""
echo "=== Step 2: Registering users ==="

for cluster in "${CLUSTERS[@]}"; do
    export KUBECONFIG="${CLUSTER_KUBECONFIG[$cluster]}"
    for org in ${CLUSTER_ORGS[$cluster]}; do
        MSP=$(get_msp_id "$org")
        echo "  Registering peer+admin for $org ($MSP) on $cluster"
        kubectl hlf ca register --name="${org}-ca" --user=peer --secret=peerpw --type=peer \
            --enroll-id enroll --enroll-secret=enrollpw --mspid "$MSP"
        kubectl hlf ca register --name="${org}-ca" --user=admin --secret=adminpw --type=admin \
            --enroll-id enroll --enroll-secret=enrollpw --mspid "$MSP"
    done
done

# Orderer users
export KUBECONFIG="${CLUSTER_KUBECONFIG[$ORDERER_CLUSTER]}"
echo "  Registering orderer+admin for $ORDERER_ORG ($ORDERER_MSP)"
kubectl hlf ca register --name="${ORDERER_ORG}-ca" --user=orderer --secret=ordererpw \
    --type=orderer --enroll-id enroll --enroll-secret=enrollpw --mspid="$ORDERER_MSP"
kubectl hlf ca register --name="${ORDERER_ORG}-ca" --user=admin --secret=adminpw \
    --type=admin --enroll-id enroll --enroll-secret=enrollpw --mspid="$ORDERER_MSP"

# ============================================================
# Step 3: Deploy peers
# ============================================================
echo ""
echo "=== Step 3: Deploying peers ==="

for cluster in "${CLUSTERS[@]}"; do
    export KUBECONFIG="${CLUSTER_KUBECONFIG[$cluster]}"
    DNS_BASE=$(get_dns_base "$cluster")
    for org in ${CLUSTER_ORGS[$cluster]}; do
        MSP=$(get_msp_id "$org")
        echo "  Deploying ${org}-peer0 on $cluster"
        kubectl hlf peer create --statedb=leveldb \
            --image=$PEER_IMAGE --version=$PEER_VERSION \
            --storage-class=$SC_NAME --enroll-id=peer --mspid="$MSP" \
            --enroll-pw=peerpw --capacity=5Gi --name="${org}-peer0" \
            --ca-name="${org}-ca.default" \
            --hosts="peer0-${org}.${DNS_BASE}" --istio-port=443
    done
done

echo "  Waiting for all peers..."
for cluster in "${CLUSTERS[@]}"; do
    export KUBECONFIG="${CLUSTER_KUBECONFIG[$cluster]}"
    kubectl wait --timeout=180s --for=condition=Running fabricpeers.hlf.kungfusoftware.es --all
done

# ============================================================
# Step 4: Deploy orderers
# ============================================================
echo ""
echo "=== Step 4: Deploying orderers ==="

export KUBECONFIG="${CLUSTER_KUBECONFIG[$ORDERER_CLUSTER]}"
DNS_BASE=$(get_dns_base "$ORDERER_CLUSTER")

for i in $(seq 1 "$ORDERER_COUNT"); do
    IDX=$((i - 1))
    echo "  Deploying ${ORDERER_ORG}-node${i} on $ORDERER_CLUSTER"
    kubectl hlf ordnode create --image=$ORDERER_IMAGE --version=$ORDERER_VERSION \
        --storage-class=$SC_NAME --enroll-id=orderer --mspid="$ORDERER_MSP" \
        --enroll-pw=ordererpw --capacity=2Gi --name="${ORDERER_ORG}-node${i}" \
        --ca-name="${ORDERER_ORG}-ca.default" \
        --hosts="orderer${IDX}-ord.${DNS_BASE}" \
        --admin-hosts="admin-orderer${IDX}-ord.${DNS_BASE}" \
        --istio-port=443
done

kubectl wait --timeout=180s --for=condition=Running fabricorderernodes.hlf.kungfusoftware.es --all

# ============================================================
# Step 5: Create channel (reuses 06-create-channels.sh logic)
# ============================================================
echo ""
echo "=== Step 5: Creating channel -- run 06-create-channels-v2.sh ==="
bash "$SCRIPT_DIR/06-create-channels-v2.sh"

# ============================================================
# Step 6: Deploy chaincode (v2 is topology-aware)
# ============================================================
echo ""
echo "=== Step 6: Deploying chaincode -- run 07-deploy-chaincode-v2.sh ==="
bash "$SCRIPT_DIR/07-deploy-chaincode-v2.sh"

echo ""
echo "=========================================="
echo "  Deployment complete: $TOPOLOGY topology"
echo "=========================================="
