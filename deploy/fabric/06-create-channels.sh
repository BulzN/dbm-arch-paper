#!/usr/bin/env bash
set -euo pipefail

# Create channel and join peers -- follows kfsoftware/meetup-k8s-hlf-2024 steps 6-7 EXACTLY
# Adapted for cross-cluster: Org1+Orderers on eu1, Org2 on eu2

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/env.sh"

# ============================================================
# Step 1: Register and create identities (meetup step 6)
# ============================================================
echo "=== Step 1: Creating channel management identities ==="

# Helper: create identity idempotently (name ns -- rest of args to kubectl hlf identity create)
ensure_identity() {
    local id_name=$1 id_ns=$2; shift 2
    if kubectl get fabricidentities.hlf.kungfusoftware.es "$id_name" -n "$id_ns" &>/dev/null; then
        echo "  Identity $id_name already exists, skipping"
    else
        kubectl hlf identity create --name "$id_name" --namespace "$id_ns" "$@"
    fi
}

# --- OrdererEU1MSP identities (on eu1) ---
export KUBECONFIG="$KUBECONFIG_EU1"

ensure_identity orderer-eu1-admin-sign default \
    --ca-name orderer-eu1-ca --ca-namespace default \
    --ca ca --mspid OrdererEU1MSP --enroll-id admin --enroll-secret adminpw

ensure_identity orderer-eu1-admin-tls default \
    --ca-name orderer-eu1-ca --ca-namespace default \
    --ca tlsca --mspid OrdererEU1MSP --enroll-id admin --enroll-secret adminpw

# --- Org1MSP identity (on eu1) ---
ensure_identity org1-admin default \
    --ca-name org1-ca --ca-namespace default \
    --ca ca --mspid Org1MSP --enroll-id admin --enroll-secret adminpw

# --- Org2MSP identity (on eu2) ---
export KUBECONFIG="$KUBECONFIG_EU2"

ensure_identity org2-admin default \
    --ca-name org2-ca --ca-namespace default \
    --ca ca --mspid Org2MSP --enroll-id admin --enroll-secret adminpw

echo "Identities created."

# ============================================================
# Step 2: Create FabricMainChannel (meetup step 6)
# ============================================================
echo ""
echo "=== Step 2: Creating FabricMainChannel ==="

export KUBECONFIG="$KUBECONFIG_EU1"

INGRESS_IP=$(kubectl get svc -n istio-system istio-ingressgateway \
    -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
DNS_BASE="${INGRESS_IP//./-}.sslip.io"
echo "  eu1 DNS base: $DNS_BASE"

IDENT_8=$(printf "%8s" "")
ORDERER0_TLS_CERT=$(kubectl get fabricorderernodes orderer-eu1-node1 -o=jsonpath='{.status.tlsCert}' | sed -e "s/^/${IDENT_8}/")
ORDERER1_TLS_CERT=$(kubectl get fabricorderernodes orderer-eu1-node2 -o=jsonpath='{.status.tlsCert}' | sed -e "s/^/${IDENT_8}/")
ORDERER2_TLS_CERT=$(kubectl get fabricorderernodes orderer-eu1-node3 -o=jsonpath='{.status.tlsCert}' | sed -e "s/^/${IDENT_8}/")

if [ -z "$ORDERER0_TLS_CERT" ] || [ -z "$ORDERER1_TLS_CERT" ] || [ -z "$ORDERER2_TLS_CERT" ]; then
    echo "ERROR: Could not fetch orderer TLS certs"
    exit 1
fi

# Org2 CA is on eu2 -- fetch its root certs for externalPeerOrganizations
export KUBECONFIG="$KUBECONFIG_EU2"
ORG2_SIGN_CERT=$(kubectl get fabriccas org2-ca -o=jsonpath='{.status.ca_cert}' | sed -e "s/^/${IDENT_8}/")
ORG2_TLS_CERT=$(kubectl get fabriccas org2-ca -o=jsonpath='{.status.tlsca_cert}' | sed -e "s/^/${IDENT_8}/")
if [ -z "$ORG2_SIGN_CERT" ] || [ -z "$ORG2_TLS_CERT" ]; then
    echo "ERROR: Could not fetch Org2 CA root certs from eu2"
    exit 1
fi
echo "  Fetched Org2 root certs from eu2"
export KUBECONFIG="$KUBECONFIG_EU1"

kubectl apply -f - <<EOF
apiVersion: hlf.kungfusoftware.es/v1alpha1
kind: FabricMainChannel
metadata:
  name: iam-single
spec:
  name: iam-single
  adminOrdererOrganizations:
    - mspID: OrdererEU1MSP
  adminPeerOrganizations:
    - mspID: Org1MSP
  channelConfig:
    application:
      acls: null
      capabilities:
        - V2_0
      policies: null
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
    - mspID: Org1MSP
      caName: "org1-ca"
      caNamespace: "default"
  externalPeerOrganizations:
    - mspID: Org2MSP
      signRootCert: |-
${ORG2_SIGN_CERT}
      tlsRootCert: |-
${ORG2_TLS_CERT}
  identities:
    OrdererEU1MSP:
      secretKey: user.yaml
      secretName: orderer-eu1-admin-tls
      secretNamespace: default
    OrdererEU1MSP-sign:
      secretKey: user.yaml
      secretName: orderer-eu1-admin-sign
      secretNamespace: default
    Org1MSP:
      secretKey: user.yaml
      secretName: org1-admin
      secretNamespace: default
  ordererOrganizations:
    - caName: "orderer-eu1-ca"
      caNamespace: "default"
      externalOrderersToJoin:
        - host: orderer-eu1-node1.default
          port: 7053
        - host: orderer-eu1-node2.default
          port: 7053
        - host: orderer-eu1-node3.default
          port: 7053
      mspID: OrdererEU1MSP
      ordererEndpoints:
        - orderer0-ord.${DNS_BASE}:443
        - orderer1-ord.${DNS_BASE}:443
        - orderer2-ord.${DNS_BASE}:443
      orderersToJoin: []
  orderers:
    - host: orderer0-ord.${DNS_BASE}
      port: 443
      tlsCert: |-
${ORDERER0_TLS_CERT}
    - host: orderer1-ord.${DNS_BASE}
      port: 443
      tlsCert: |-
${ORDERER1_TLS_CERT}
    - host: orderer2-ord.${DNS_BASE}
      port: 443
      tlsCert: |-
${ORDERER2_TLS_CERT}
EOF

echo "FabricMainChannel applied. Waiting for RUNNING..."

for attempt in $(seq 1 18); do
    sleep 10
    STATE=$(kubectl get fabricmainchannels.hlf.kungfusoftware.es iam-single \
        -o jsonpath='{.status.status}' 2>/dev/null || echo "PENDING")
    echo "  Attempt $attempt: state = $STATE"
    if [ "$STATE" = "RUNNING" ]; then
        echo "  Channel is ready."
        break
    fi
    if [ "$attempt" -eq 18 ]; then
        echo "  WARNING: Channel not ready after 3 minutes."
        kubectl get fabricmainchannels.hlf.kungfusoftware.es iam-single -o yaml 2>&1 | tail -20
    fi
done

# ============================================================
# Step 3: Join Org1 peers (on eu1, INTERNAL orderer URL)
# ============================================================
echo ""
echo "=== Step 3: Joining Org1 peers (same cluster, internal URL) ==="

export KUBECONFIG="$KUBECONFIG_EU1"
IDENT_8=$(printf "%8s" "")
ORD_TLS=$(kubectl get fabricorderernodes orderer-eu1-node1 -o=jsonpath='{.status.tlsCert}' | sed -e "s/^/${IDENT_8}/")

kubectl apply -f - <<EOF
apiVersion: hlf.kungfusoftware.es/v1alpha1
kind: FabricFollowerChannel
metadata:
  name: iam-single-org1msp
spec:
  anchorPeers:
    - host: org1-peer0.default
      port: 7051
  hlfIdentity:
    secretKey: user.yaml
    secretName: org1-admin
    secretNamespace: default
  mspId: Org1MSP
  name: iam-single
  externalPeersToJoin: []
  orderers:
    - certificate: |
${ORD_TLS}
      url: grpcs://orderer-eu1-node1.default:7050
  peersToJoin:
    - name: org1-peer0
      namespace: default
EOF

echo "  Waiting for Org1 follower..."
for attempt in $(seq 1 12); do
    sleep 10
    STATE=$(kubectl get fabricfollowerchannels.hlf.kungfusoftware.es iam-single-org1msp \
        -o jsonpath='{.status.status}' 2>/dev/null || echo "PENDING")
    echo "  Attempt $attempt: state = $STATE"
    if [ "$STATE" = "RUNNING" ]; then
        echo "  Org1 peer joined."
        break
    fi
done

# ============================================================
# Step 4: Join Org2 peers (on eu2, EXTERNAL orderer URL -- cross-cluster)
# ============================================================
echo ""
echo "=== Step 4: Joining Org2 peers (cross-cluster, EXTERNAL orderer URL) ==="

export KUBECONFIG="$KUBECONFIG_EU2"

kubectl apply -f - <<EOF
apiVersion: hlf.kungfusoftware.es/v1alpha1
kind: FabricFollowerChannel
metadata:
  name: iam-single-org2msp
spec:
  anchorPeers:
    - host: org2-peer0.default
      port: 7051
  hlfIdentity:
    secretKey: user.yaml
    secretName: org2-admin
    secretNamespace: default
  mspId: Org2MSP
  name: iam-single
  externalPeersToJoin: []
  orderers:
    - certificate: |
${ORD_TLS}
      url: grpcs://orderer0-ord.${DNS_BASE}:443
  peersToJoin:
    - name: org2-peer0
      namespace: default
EOF

echo "  Waiting for Org2 follower..."
for attempt in $(seq 1 12); do
    sleep 10
    STATE=$(kubectl get fabricfollowerchannels.hlf.kungfusoftware.es iam-single-org2msp \
        -o jsonpath='{.status.status}' 2>/dev/null || echo "PENDING")
    echo "  Attempt $attempt: state = $STATE"
    if [ "$STATE" = "RUNNING" ]; then
        echo "  Org2 peer joined (CROSS-CLUSTER!)."
        break
    fi
done

echo ""
echo "Channel creation and peer joining complete."
echo "Org1 (eu1) and Org2 (eu2) are both on channel iam-single."
