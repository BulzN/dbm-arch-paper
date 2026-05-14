#!/usr/bin/env bash
set -euo pipefail

# Generalized multi-cluster channel creation.
# Iterates over topology.sh CLUSTER_ORGS and:
#   - creates identities on each cluster for each org + orderer admin
#   - constructs FabricMainChannel with peer orgs on orderer cluster as
#     peerOrganizations and all others as externalPeerOrganizations
#   - applies the CR on the orderer cluster and waits for RUNNING
#   - creates FabricFollowerChannel per org on its home cluster

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/env.sh"
source "$SCRIPT_DIR/topology.sh"

ensure_identity() {
    local id_name=$1 id_ns=$2; shift 2
    if kubectl get fabricidentities.hlf.kungfusoftware.es "$id_name" -n "$id_ns" &>/dev/null; then
        echo "  Identity $id_name exists"
    else
        kubectl hlf identity create --name "$id_name" --namespace "$id_ns" "$@"
    fi
}

echo "=========================================="
echo "  Channel creation for topology: $TOPOLOGY"
echo "=========================================="

# ------------------------------------------------------------
# Step 1: Create channel-management identities on every cluster
# ------------------------------------------------------------
echo ""
echo "=== Step 1: Creating channel management identities ==="

# Orderer admin identities (sign + tls) on the orderer cluster
export KUBECONFIG="${CLUSTER_KUBECONFIG[$ORDERER_CLUSTER]}"
ensure_identity "${ORDERER_ORG}-admin-sign" default \
    --ca-name "${ORDERER_ORG}-ca" --ca-namespace default \
    --ca ca --mspid "$ORDERER_MSP" --enroll-id admin --enroll-secret adminpw
ensure_identity "${ORDERER_ORG}-admin-tls" default \
    --ca-name "${ORDERER_ORG}-ca" --ca-namespace default \
    --ca tlsca --mspid "$ORDERER_MSP" --enroll-id admin --enroll-secret adminpw

# Per-org admin identity (sign) on each org's home cluster
for cluster in "${CLUSTERS[@]}"; do
    export KUBECONFIG="${CLUSTER_KUBECONFIG[$cluster]}"
    for org in ${CLUSTER_ORGS[$cluster]}; do
        MSP=$(get_msp_id "$org")
        ensure_identity "${org}-admin" default \
            --ca-name "${org}-ca" --ca-namespace default \
            --ca ca --mspid "$MSP" --enroll-id admin --enroll-secret adminpw
    done
done

# The operator on the orderer cluster signs the FabricMainChannel config
# update with ALL peer-org admins to satisfy `MAJORITY Admins` on the
# Application group. Admin Secrets of orgs NOT on the orderer cluster must
# therefore be mirrored into the orderer cluster's namespace. Without this,
# config updates touching /Channel/Application/ACLs fail with
# `1 sub-policies satisfied, requires 2 of Admins`.
mirror_admin_secret() {
    local org=$1
    local src_kubeconfig=$2
    local dst_kubeconfig=$3

    KUBECONFIG="$src_kubeconfig" kubectl get secret "${org}-admin" -o yaml \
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
" | KUBECONFIG="$dst_kubeconfig" kubectl apply -f -
}

for cluster in "${CLUSTERS[@]}"; do
    if [ "$cluster" = "$ORDERER_CLUSTER" ]; then continue; fi
    for org in ${CLUSTER_ORGS[$cluster]}; do
        echo "  Mirroring ${org}-admin secret from $cluster to $ORDERER_CLUSTER"
        mirror_admin_secret "$org" \
            "${CLUSTER_KUBECONFIG[$cluster]}" \
            "${CLUSTER_KUBECONFIG[$ORDERER_CLUSTER]}"
    done
done

# ------------------------------------------------------------
# Step 2: Fetch orderer TLS certs + root certs for external orgs
# ------------------------------------------------------------
echo ""
echo "=== Step 2: Fetching TLS / root certs ==="

export KUBECONFIG="${CLUSTER_KUBECONFIG[$ORDERER_CLUSTER]}"
ORDERER_DNS_BASE=$(get_dns_base "$ORDERER_CLUSTER")

IDENT_8=$(printf "%8s" "")
ORDERER_TLS_CERTS=()
for i in $(seq 1 "$ORDERER_COUNT"); do
    CERT=$(kubectl get fabricorderernodes "${ORDERER_ORG}-node${i}" \
        -o=jsonpath='{.status.tlsCert}' | sed -e "s/^/${IDENT_8}/")
    if [ -z "$CERT" ]; then
        echo "ERROR: orderer ${ORDERER_ORG}-node${i} TLS cert missing"
        exit 1
    fi
    ORDERER_TLS_CERTS+=("$CERT")
done
echo "  Fetched $ORDERER_COUNT orderer TLS certs"

# Build per-org cert map (sign + tls root) for every org not on orderer cluster
declare -A EXT_SIGN_CERT
declare -A EXT_TLS_CERT
for cluster in "${CLUSTERS[@]}"; do
    if [ "$cluster" = "$ORDERER_CLUSTER" ]; then continue; fi
    export KUBECONFIG="${CLUSTER_KUBECONFIG[$cluster]}"
    for org in ${CLUSTER_ORGS[$cluster]}; do
        SIGN_CERT=$(kubectl get fabriccas "${org}-ca" -o=jsonpath='{.status.ca_cert}' | sed -e "s/^/${IDENT_8}/")
        TLS_CERT=$(kubectl get fabriccas "${org}-ca" -o=jsonpath='{.status.tlsca_cert}' | sed -e "s/^/${IDENT_8}/")
        if [ -z "$SIGN_CERT" ] || [ -z "$TLS_CERT" ]; then
            echo "ERROR: couldn't fetch root certs for $org on $cluster"
            exit 1
        fi
        EXT_SIGN_CERT[$org]="$SIGN_CERT"
        EXT_TLS_CERT[$org]="$TLS_CERT"
        echo "  Fetched root certs for external org $org (cluster=$cluster)"
    done
done

# ------------------------------------------------------------
# Step 3: Build FabricMainChannel CR
# ------------------------------------------------------------
echo ""
echo "=== Step 3: Building FabricMainChannel ==="

export KUBECONFIG="${CLUSTER_KUBECONFIG[$ORDERER_CLUSTER]}"

# Compose blocks
ADMIN_PEER_ORGS_BLOCK=""
PEER_ORGS_BLOCK=""
EXTERNAL_PEER_ORGS_BLOCK=""
IDENTITIES_BLOCK=""
ORDERERS_BLOCK=""
EXT_ORDERERS_TO_JOIN_BLOCK=""
ORDERER_ENDPOINTS_BLOCK=""

for cluster in "${CLUSTERS[@]}"; do
    for org in ${CLUSTER_ORGS[$cluster]}; do
        MSP=$(get_msp_id "$org")
        # EVERY application org contributes an adminPeerOrganizations entry
        # and an identity in the operator's `identities:` map. For orgs on
        # remote clusters the admin secret is mirrored to the orderer
        # cluster earlier in this script so the operator can sign with it.
        ADMIN_PEER_ORGS_BLOCK+="    - mspID: ${MSP}
"
        IDENTITIES_BLOCK+="    ${MSP}:
      secretKey: user.yaml
      secretName: ${org}-admin
      secretNamespace: default
"
        if [ "$cluster" = "$ORDERER_CLUSTER" ]; then
            PEER_ORGS_BLOCK+="    - mspID: ${MSP}
      caName: \"${org}-ca\"
      caNamespace: \"default\"
"
        else
            EXTERNAL_PEER_ORGS_BLOCK+="    - mspID: ${MSP}
      signRootCert: |-
${EXT_SIGN_CERT[$org]}
      tlsRootCert: |-
${EXT_TLS_CERT[$org]}
"
        fi
    done
done

# Orderer internal + external URLs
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

MAIN_CHANNEL_YAML=$(cat <<EOF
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
      capabilities:
        - V2_0
      policies:
        Readers:
          modPolicy: Admins
          rule: "ANY Readers"
          type: ImplicitMeta
        Writers:
          modPolicy: Admins
          rule: "ANY Writers"
          type: ImplicitMeta
        Admins:
          modPolicy: Admins
          rule: "MAJORITY Admins"
          type: ImplicitMeta
        Endorsement:
          modPolicy: Admins
          rule: "ANY Endorsement"
          type: ImplicitMeta
        LifecycleEndorsement:
          modPolicy: Admins
          rule: "ANY Endorsement"
          type: ImplicitMeta
    capabilities:
      - V2_0
    orderer:
      batchSize:
        absoluteMaxBytes: 1048576
        maxMessageCount: 10
        preferredMaxBytes: 524288
      batchTimeout: 2s
      capabilities:
        - V2_0
      etcdRaft:
        options:
          electionTick: 10
          heartbeatTick: 1
          maxInflightBlocks: 5
          snapshotIntervalSize: 16777216
          tickInterval: 500ms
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
)

echo "$MAIN_CHANNEL_YAML" | kubectl apply -f -

echo "  FabricMainChannel applied. Waiting for RUNNING..."
for attempt in $(seq 1 24); do
    sleep 10
    STATE=$(kubectl get fabricmainchannels.hlf.kungfusoftware.es "${CHANNEL}" \
        -o jsonpath='{.status.status}' 2>/dev/null || echo "PENDING")
    echo "  Attempt $attempt (${attempt}0s): state = $STATE"
    if [ "$STATE" = "RUNNING" ]; then
        echo "  Channel is ready."
        break
    fi
    if [ "$attempt" -eq 24 ]; then
        echo "  ERROR: Channel not ready after 4 minutes."
        kubectl get fabricmainchannels.hlf.kungfusoftware.es "${CHANNEL}" -o yaml 2>&1 | tail -40
        exit 1
    fi
done

# ------------------------------------------------------------
# Step 4: Create FabricFollowerChannel per org on its home cluster
# ------------------------------------------------------------
echo ""
echo "=== Step 4: Joining peers via FabricFollowerChannel ==="

# Pick one orderer for the follower URL (internal if same cluster, external otherwise)
export KUBECONFIG="${CLUSTER_KUBECONFIG[$ORDERER_CLUSTER]}"
ORD_TLS=$(kubectl get fabricorderernodes "${ORDERER_ORG}-node1" \
    -o=jsonpath='{.status.tlsCert}' | sed -e "s/^/${IDENT_8}/")

for cluster in "${CLUSTERS[@]}"; do
    export KUBECONFIG="${CLUSTER_KUBECONFIG[$cluster]}"
    if [ "$cluster" = "$ORDERER_CLUSTER" ]; then
        ORD_URL="grpcs://${ORDERER_ORG}-node1.default:7050"
    else
        ORD_URL="grpcs://orderer0-ord.${ORDERER_DNS_BASE}:443"
    fi
    for org in ${CLUSTER_ORGS[$cluster]}; do
        MSP=$(get_msp_id "$org")
        NAME="${CHANNEL}-$(echo "$MSP" | tr '[:upper:]' '[:lower:]')"
        echo "  Joining $org ($MSP) on $cluster via $ORD_URL"
        cat <<EOF | kubectl apply -f -
apiVersion: hlf.kungfusoftware.es/v1alpha1
kind: FabricFollowerChannel
metadata:
  name: ${NAME}
spec:
  anchorPeers:
    - host: ${org}-peer0.default
      port: 7051
  hlfIdentity:
    secretKey: user.yaml
    secretName: ${org}-admin
    secretNamespace: default
  mspId: ${MSP}
  name: ${CHANNEL}
  externalPeersToJoin: []
  orderers:
    - certificate: |
${ORD_TLS}
      url: ${ORD_URL}
  peersToJoin:
    - name: ${org}-peer0
      namespace: default
EOF
    done
done

echo ""
echo "=== Step 5: Wait for all FabricFollowerChannels RUNNING ==="

ALL_ORGS=$(get_all_orgs | paste -sd' ' -)
for attempt in $(seq 1 24); do
    sleep 10
    PENDING=0
    for cluster in "${CLUSTERS[@]}"; do
        export KUBECONFIG="${CLUSTER_KUBECONFIG[$cluster]}"
        for org in ${CLUSTER_ORGS[$cluster]}; do
            MSP_LC=$(get_msp_id "$org" | tr '[:upper:]' '[:lower:]')
            NAME="${CHANNEL}-${MSP_LC}"
            STATE=$(kubectl get fabricfollowerchannels.hlf.kungfusoftware.es "$NAME" \
                -o jsonpath='{.status.status}' 2>/dev/null || echo "PENDING")
            if [ "$STATE" != "RUNNING" ]; then
                PENDING=$((PENDING + 1))
            fi
        done
    done
    echo "  Attempt $attempt: $PENDING pending"
    if [ "$PENDING" -eq 0 ]; then
        echo "  ALL ORGS JOINED"
        break
    fi
done

echo ""
echo "=========================================="
echo "  Channel creation complete"
echo "=========================================="
