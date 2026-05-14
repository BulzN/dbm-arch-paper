#!/opt/homebrew/bin/bash
# Create FabricMainChannel iam-full-v2 with per-org anchorPeers (using the
# new anchorPeers support we just added to the bevel operator). This is the
# channel for the 20-org benchmark with working cross-cluster discovery.
set -eo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT/deploy/fabric"
export TOPOLOGY=full
source ./env.sh
source ./topology.sh

CHANNEL=iam-v5
export KUBECONFIG="${CLUSTER_KUBECONFIG[$ORDERER_CLUSTER]}"

log() { echo "[$(date +%H:%M:%S)] $*"; }

EU1_IP=$(KUBECONFIG="${CLUSTER_KUBECONFIG[eu1]}" kubectl get svc -n istio-system istio-ingressgateway -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
US1_IP=$(KUBECONFIG="${CLUSTER_KUBECONFIG[us1]}" kubectl get svc -n istio-system istio-ingressgateway -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
EU1_DNS="${EU1_IP//./-}.sslip.io"
US1_DNS="${US1_IP//./-}.sslip.io"

IDENT_8=$(printf "%8s" "")
ORDERER_DNS_BASE=$(get_dns_base "$ORDERER_CLUSTER")

log "=== Step 0: ensure admin identities + mirror remote secrets to orderer cluster ==="

ensure_admin_identity() {
    local cluster=$1 org=$2
    export KUBECONFIG="${CLUSTER_KUBECONFIG[$cluster]}"
    local mspid=$(get_msp_id "$org")
    if kubectl get fabricidentities.hlf.kungfusoftware.es "${org}-admin" >/dev/null 2>&1; then
        return
    fi
    kubectl hlf identity create --name "${org}-admin" --namespace default \
        --ca-name "${org}-ca" --ca-namespace default \
        --ca ca --mspid "$mspid" --enroll-id admin --enroll-secret adminpw 2>&1 \
        | grep -vE "^W|^$" || true
}

mirror_admin_secret() {
    local org=$1 src=$2 dst=$3
    KUBECONFIG="$src" kubectl get secret "${org}-admin" -o yaml 2>/dev/null \
        | python3 -c "
import yaml, sys
d = yaml.safe_load(sys.stdin)
md = d['metadata']
for k in list(md.keys()):
    if k not in ('name','namespace','labels'):
        del md[k]
md.pop('ownerReferences', None)
d.pop('status', None)
print(yaml.safe_dump(d))
" | KUBECONFIG="$dst" kubectl apply -f - 2>&1 | head -1 || true
}

for cluster in "${CLUSTERS[@]}"; do
    for org in ${CLUSTER_ORGS[$cluster]}; do
        ensure_admin_identity "$cluster" "$org" &
    done
    wait
done
sleep 12

for cluster in "${CLUSTERS[@]}"; do
    [ "$cluster" = "$ORDERER_CLUSTER" ] && continue
    for org in ${CLUSTER_ORGS[$cluster]}; do
        mirror_admin_secret "$org" "${CLUSTER_KUBECONFIG[$cluster]}" "${CLUSTER_KUBECONFIG[$ORDERER_CLUSTER]}" &
    done
    wait
done

log "=== Step 1: build FabricMainChannel iam-full-v2 with anchorPeers ==="

export KUBECONFIG="${CLUSTER_KUBECONFIG[$ORDERER_CLUSTER]}"
ORDERER_TLS_CERTS=()
for i in $(seq 1 "$ORDERER_COUNT"); do
    C=$(kubectl get fabricorderernodes "${ORDERER_ORG}-node${i}" -o=jsonpath='{.status.tlsCert}' | sed -e "s/^/${IDENT_8}/")
    ORDERER_TLS_CERTS+=("$C")
done

declare -A EXT_SIGN_CERT
declare -A EXT_TLS_CERT
for cluster in "${CLUSTERS[@]}"; do
    [ "$cluster" = "$ORDERER_CLUSTER" ] && continue
    export KUBECONFIG="${CLUSTER_KUBECONFIG[$cluster]}"
    for org in ${CLUSTER_ORGS[$cluster]}; do
        EXT_SIGN_CERT[$org]=$(kubectl get fabriccas "${org}-ca" -o=jsonpath='{.status.ca_cert}' | sed -e "s/^/${IDENT_8}/")
        EXT_TLS_CERT[$org]=$(kubectl get fabriccas "${org}-ca" -o=jsonpath='{.status.tlsca_cert}' | sed -e "s/^/${IDENT_8}/")
    done
done

export KUBECONFIG="${CLUSTER_KUBECONFIG[$ORDERER_CLUSTER]}"

# Anchor peer host for org X is peer0-orgX.<cluster-ingress>.sslip.io:443
anchor_block() {
    local org=$1 dns=$2
    printf "      anchorPeers:\n        - host: peer0-%s.%s\n          port: 443\n" "$org" "$dns"
}

ADMIN_PEER_ORGS_BLOCK=""
PEER_ORGS_BLOCK=""
EXTERNAL_PEER_ORGS_BLOCK=""
IDENTITIES_BLOCK=""
ORDERERS_BLOCK=""
EXT_ORDERERS_TO_JOIN_BLOCK=""
ORDERER_ENDPOINTS_BLOCK=""

for cluster in "${CLUSTERS[@]}"; do
    dns=""
    if [ "$cluster" = "eu1" ]; then dns="$EU1_DNS"; else dns="$US1_DNS"; fi
    for org in ${CLUSTER_ORGS[$cluster]}; do
        MSP=$(get_msp_id "$org")
        ADMIN_PEER_ORGS_BLOCK+="    - mspID: ${MSP}
"
        IDENTITIES_BLOCK+="    ${MSP}:
      secretKey: user.yaml
      secretName: ${org}-admin
      secretNamespace: default
"
        ap="$(anchor_block "$org" "$dns")"
        if [ "$cluster" = "$ORDERER_CLUSTER" ]; then
            PEER_ORGS_BLOCK+="    - mspID: ${MSP}
      caName: \"${org}-ca\"
      caNamespace: \"default\"
${ap}
"
        else
            EXTERNAL_PEER_ORGS_BLOCK+="    - mspID: ${MSP}
      signRootCert: |-
${EXT_SIGN_CERT[$org]}
      tlsRootCert: |-
${EXT_TLS_CERT[$org]}
${ap}
"
        fi
    done
done

for i in $(seq 1 "$ORDERER_COUNT"); do
    EXT_ORDERERS_TO_JOIN_BLOCK+="        - host: ${ORDERER_ORG}-node${i}.default
          port: 7053
"
    IDX=$((i - 1))
    ORDERER_ENDPOINTS_BLOCK+="        - orderer${IDX}-ord.${ORDERER_DNS_BASE}:443
"
    ORDERERS_BLOCK+="    - host: orderer${IDX}-ord.${ORDERER_DNS_BASE}
      port: 443
      tlsCert: |-
${ORDERER_TLS_CERTS[$IDX]}
"
done

cat <<EOF | kubectl apply -f -
apiVersion: hlf.kungfusoftware.es/v1alpha1
kind: FabricMainChannel
metadata:
  name: ${CHANNEL}
spec:
  name: ${CHANNEL}
  adminOrdererOrganizations:
    - mspID: ${ORDERER_MSP}
  adminPeerOrganizations:
${ADMIN_PEER_ORGS_BLOCK}  channelConfig:
    application:
      acls: null
      capabilities: [V2_0]
      policies:
        Readers: {modPolicy: Admins, rule: "ANY Readers", type: ImplicitMeta}
        Writers: {modPolicy: Admins, rule: "ANY Writers", type: ImplicitMeta}
        Admins:  {modPolicy: Admins, rule: "MAJORITY Admins", type: ImplicitMeta}
        Endorsement: {modPolicy: Admins, rule: "ANY Endorsement", type: ImplicitMeta}
        LifecycleEndorsement: {modPolicy: Admins, rule: "ANY Endorsement", type: ImplicitMeta}
    capabilities: [V2_0]
    orderer:
      batchSize: {absoluteMaxBytes: 10485760, maxMessageCount: 100, preferredMaxBytes: 2097152}
      batchTimeout: 250ms
      capabilities: [V2_0]
      etcdRaft:
        options: {electionTick: 10, heartbeatTick: 1, maxInflightBlocks: 5, snapshotIntervalSize: 16777216, tickInterval: 500ms}
      ordererType: etcdraft
      policies: null
      state: STATE_NORMAL
    policies: null
  externalOrdererOrganizations: []
  peerOrganizations:
${PEER_ORGS_BLOCK}  externalPeerOrganizations:
${EXTERNAL_PEER_ORGS_BLOCK}  identities:
    ${ORDERER_MSP}:
      secretKey: user.yaml
      secretName: ${ORDERER_ORG}-admin-tls
      secretNamespace: default
    ${ORDERER_MSP}-sign:
      secretKey: user.yaml
      secretName: ${ORDERER_ORG}-admin-sign
      secretNamespace: default
${IDENTITIES_BLOCK}  ordererOrganizations:
    - caName: "${ORDERER_ORG}-ca"
      caNamespace: "default"
      externalOrderersToJoin:
${EXT_ORDERERS_TO_JOIN_BLOCK}      mspID: ${ORDERER_MSP}
      ordererEndpoints:
${ORDERER_ENDPOINTS_BLOCK}      orderersToJoin: []
  orderers:
${ORDERERS_BLOCK}
EOF

log "=== wait for iam-full-v2 RUNNING ==="
for attempt in $(seq 1 30); do
    s=$(kubectl get fabricmainchannels.hlf.kungfusoftware.es "$CHANNEL" -o jsonpath='{.status.status}' 2>/dev/null)
    echo "  $attempt: $s"
    [ "$s" = "RUNNING" ] && break
    sleep 10
done

log "=== channel created; next: follower joins + chaincode ==="
