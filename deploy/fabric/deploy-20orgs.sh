#!/opt/homebrew/bin/bash
# Deploy 20 orgs on existing eu1+us1 infra, create channel iam-full.
# Idempotent: skips CAs/peers/identities that already exist.
set -eo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT/deploy/fabric"

export TOPOLOGY=full
source ./env.sh
source ./topology.sh

CHANNEL=iam-full  # Override topology.sh CHANNEL
export KUBECONFIG="${CLUSTER_KUBECONFIG[$ORDERER_CLUSTER]}"

log() { echo "[$(date +%H:%M:%S)] $*"; }
IDENT_8=$(printf "%8s" "")

# ============================================================
# Step 1: create CAs for all orgs (skip existing)
# ============================================================
log "=== Step 1: create CAs for 20 orgs (parallel per cluster, skip existing) ==="

create_ca_if_missing() {
    local cluster=$1 org=$2 dns_base=$3
    export KUBECONFIG="${CLUSTER_KUBECONFIG[$cluster]}"
    if kubectl get fabriccas.hlf.kungfusoftware.es "${org}-ca" >/dev/null 2>&1; then
        echo "  [$cluster] ${org}-ca exists, skip"
        return
    fi
    echo "  [$cluster] creating ${org}-ca"
    kubectl hlf ca create --image=$CA_IMAGE --version=$CA_VERSION \
        --storage-class=$SC_NAME --capacity=2Gi --name="${org}-ca" \
        --enroll-id=enroll --enroll-pw=enrollpw \
        --hosts="${org}-ca.${dns_base}" --istio-port=443 >/dev/null 2>&1
}

for cluster in "${CLUSTERS[@]}"; do
    export KUBECONFIG="${CLUSTER_KUBECONFIG[$cluster]}"
    dns_base=$(get_dns_base "$cluster")
    echo "  Cluster $cluster DNS=$dns_base"
    for org in ${CLUSTER_ORGS[$cluster]}; do
        create_ca_if_missing "$cluster" "$org" "$dns_base" &
    done
    wait
done

log "  waiting for all CAs RUNNING..."
for cluster in "${CLUSTERS[@]}"; do
    export KUBECONFIG="${CLUSTER_KUBECONFIG[$cluster]}"
    kubectl wait --timeout=300s --for=condition=Running fabriccas.hlf.kungfusoftware.es --all
done

# ============================================================
# Step 2: register peer+admin per org (idempotent via try/catch)
# ============================================================
log "=== Step 2: register peer+admin users per org ==="

register_if_missing() {
    local ca=$1 user=$2 secret=$3 type=$4 mspid=$5
    kubectl hlf ca register --name="$ca" --user="$user" --secret="$secret" --type="$type" \
        --enroll-id enroll --enroll-secret=enrollpw --mspid "$mspid" 2>&1 \
        | grep -vE "already|^$" || true
}

for cluster in "${CLUSTERS[@]}"; do
    export KUBECONFIG="${CLUSTER_KUBECONFIG[$cluster]}"
    for org in ${CLUSTER_ORGS[$cluster]}; do
        MSP=$(get_msp_id "$org")
        register_if_missing "${org}-ca" peer peerpw peer "$MSP"  &
        register_if_missing "${org}-ca" admin adminpw admin "$MSP" &
    done
    wait
done

# ============================================================
# Step 3: create 20 peers (skip existing)
# ============================================================
log "=== Step 3: create 20 peers ==="

create_peer_if_missing() {
    local cluster=$1 org=$2 dns_base=$3
    export KUBECONFIG="${CLUSTER_KUBECONFIG[$cluster]}"
    local mspid=$(get_msp_id "$org")
    if kubectl get fabricpeers.hlf.kungfusoftware.es "${org}-peer0" >/dev/null 2>&1; then
        echo "  [$cluster] ${org}-peer0 exists, ensuring DBM env"
        kubectl patch fabricpeers.hlf.kungfusoftware.es "${org}-peer0" --type=merge -p '{"spec":{"env":[{"name":"CORE_LEDGER_BLOCKMATRIX_ENABLED","value":"true"}]}}' >/dev/null 2>&1 || true
        return
    fi
    echo "  [$cluster] creating ${org}-peer0"
    kubectl hlf peer create --statedb=leveldb \
        --image=$PEER_IMAGE --version=$PEER_VERSION \
        --storage-class=$SC_NAME --enroll-id=peer --mspid="$mspid" \
        --enroll-pw=peerpw --capacity=5Gi --name="${org}-peer0" \
        --ca-name="${org}-ca.default" \
        --hosts="peer0-${org}.${dns_base}" --istio-port=443 >/dev/null 2>&1
    sleep 2
    kubectl patch fabricpeers.hlf.kungfusoftware.es "${org}-peer0" \
        --type=merge -p '{"spec":{"env":[{"name":"CORE_LEDGER_BLOCKMATRIX_ENABLED","value":"true"}]}}' >/dev/null
}

for cluster in "${CLUSTERS[@]}"; do
    export KUBECONFIG="${CLUSTER_KUBECONFIG[$cluster]}"
    dns_base=$(get_dns_base "$cluster")
    for org in ${CLUSTER_ORGS[$cluster]}; do
        create_peer_if_missing "$cluster" "$org" "$dns_base" &
    done
    wait
done

log "  waiting for all peers RUNNING..."
for attempt in $(seq 1 60); do
    pending=0
    for cluster in "${CLUSTERS[@]}"; do
        export KUBECONFIG="${CLUSTER_KUBECONFIG[$cluster]}"
        for org in ${CLUSTER_ORGS[$cluster]}; do
            s=$(kubectl get fabricpeers.hlf.kungfusoftware.es "${org}-peer0" -o jsonpath='{.status.status}' 2>/dev/null)
            [ "$s" != "RUNNING" ] && pending=$((pending+1))
        done
    done
    echo "  attempt $attempt: $pending pending"
    [ "$pending" -eq 0 ] && break
    sleep 10
done

log "=== 20-org infrastructure deployed. Next: channel + chaincode ==="
echo "CHANNEL=$CHANNEL"
