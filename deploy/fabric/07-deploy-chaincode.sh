#!/usr/bin/env bash
set -euo pipefail

# Deploy IAM chaincode following kfsoftware/meetup-k8s-hlf-2024 steps 8-12
# Adapted for cross-cluster: Org1 on eu1, Org2 on eu2

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/env.sh"

CHAINCODE_NAME="iam"
CHAINCODE_LABEL="iam_1.0"
CHAINCODE_VERSION="1.0"
CHAINCODE_SEQUENCE=1
CHAINCODE_IMAGE="ttl.sh/redledger-iam-chaincode:24h"
CHANNEL="iam-single"
ENDORSEMENT_POLICY="OR('Org1MSP.member', 'Org2MSP.member')"

# ============================================================
# Step 1: Build and push chaincode image
# ============================================================
echo "=== Step 1: Building IAM chaincode image ==="
docker build --platform linux/amd64 -t "$CHAINCODE_IMAGE" "$SCRIPT_DIR/../../chaincode/iam/"
docker push "$CHAINCODE_IMAGE"

# ============================================================
# Step 2: Create chaincode identities (meetup step 8, FULL form)
# These REPLACE the simple channel-mgmt identities with richer ones
# ============================================================
echo ""
echo "=== Step 2: Upgrading identities to chaincode-capable (FULL form) ==="

# Delete simple channel-mgmt identities and re-create with FULL form
# (--ca-enroll-id, --ca-enroll-secret, --ca-type=admin) for chaincode ops
export KUBECONFIG="$KUBECONFIG_EU1"
kubectl delete fabricidentities.hlf.kungfusoftware.es org1-admin -n default 2>/dev/null || true
kubectl hlf identity create --name org1-admin --namespace default \
    --ca-name org1-ca --ca-namespace default \
    --ca ca --mspid Org1MSP --enroll-id explorer-admin --enroll-secret explorer-adminpw \
    --ca-enroll-id=enroll --ca-enroll-secret=enrollpw --ca-type=admin

export KUBECONFIG="$KUBECONFIG_EU2"
kubectl delete fabricidentities.hlf.kungfusoftware.es org2-admin -n default 2>/dev/null || true
kubectl hlf identity create --name org2-admin --namespace default \
    --ca-name org2-ca --ca-namespace default \
    --ca ca --mspid Org2MSP --enroll-id explorer-admin --enroll-secret explorer-adminpw \
    --ca-enroll-id=enroll --ca-enroll-secret=enrollpw --ca-type=admin

# ============================================================
# Step 3: Create FabricNetworkConfig (AFTER channel exists)
# ============================================================
echo ""
echo "=== Step 3: Creating FabricNetworkConfigs ==="

export KUBECONFIG="$KUBECONFIG_EU1"
kubectl delete fabricnetworkconfigs.hlf.kungfusoftware.es org1-cp -n default 2>/dev/null || true
kubectl hlf networkconfig create --name=org1-cp \
    -o Org1MSP -o OrdererEU1MSP -c "$CHANNEL" \
    --identities=org1-admin.default --secret=org1-cp

export KUBECONFIG="$KUBECONFIG_EU2"
kubectl delete fabricnetworkconfigs.hlf.kungfusoftware.es org2-cp -n default 2>/dev/null || true
kubectl hlf networkconfig create --name=org2-cp \
    -o Org2MSP -o OrdererEU1MSP -c "$CHANNEL" \
    --identities=org2-admin.default --secret=org2-cp

echo "  Waiting for network config secrets to populate..."
sleep 10

# ============================================================
# Step 4: Fetch connection profiles from secrets
# ============================================================
echo ""
echo "=== Step 4: Fetching connection profiles ==="

WORK_DIR=$(mktemp -d)
trap "rm -rf $WORK_DIR" EXIT

export KUBECONFIG="$KUBECONFIG_EU1"
kubectl get secret org1-cp -o jsonpath="{.data.config\.yaml}" | base64 --decode > "$WORK_DIR/org1.yaml"
echo "  org1.yaml fetched"

export KUBECONFIG="$KUBECONFIG_EU2"
kubectl get secret org2-cp -o jsonpath="{.data.config\.yaml}" | base64 --decode > "$WORK_DIR/org2-raw.yaml"
echo "  org2-raw.yaml fetched"

# Cross-cluster fix: org2's connection profile from eu2 has no orderers.
# Merge orderer sections from org1.yaml into org2.yaml using Python.
python3 - "$WORK_DIR/org1.yaml" "$WORK_DIR/org2-raw.yaml" "$WORK_DIR/org2.yaml" <<'PYEOF'
import sys, yaml
with open(sys.argv[1]) as f:
    org1 = yaml.safe_load(f)
with open(sys.argv[2]) as f:
    org2 = yaml.safe_load(f)
# Copy orderers and orderer-org channels from org1 into org2
if "orderers" in org1:
    org2.setdefault("orderers", {}).update(org1["orderers"])
for ch_name, ch_data in org1.get("channels", {}).items():
    if ch_name in org2.get("channels", {}):
        org2_ch = org2["channels"][ch_name]
        org2_ch.setdefault("orderers", [])
        for o in ch_data.get("orderers", []):
            if o not in org2_ch["orderers"]:
                org2_ch["orderers"].append(o)
with open(sys.argv[3], "w") as f:
    yaml.dump(org2, f, default_flow_style=False)
PYEOF
echo "  org2.yaml merged with orderer endpoints from org1"

# ============================================================
# Step 5: Package chaincode (CCAAS)
# ============================================================
echo ""
echo "=== Step 5: Packaging chaincode (CCAAS) ==="

rm -f "$WORK_DIR/code.tar.gz" "$WORK_DIR/chaincode.tgz"

cat > "$WORK_DIR/metadata.json" <<METAEOF
{
    "type": "ccaas",
    "label": "${CHAINCODE_LABEL}"
}
METAEOF

cat > "$WORK_DIR/connection.json" <<CONNEOF
{
    "address": "${CHAINCODE_NAME}:7052",
    "dial_timeout": "10s",
    "tls_required": false
}
CONNEOF

tar czf "$WORK_DIR/code.tar.gz" -C "$WORK_DIR" connection.json
tar czf "$WORK_DIR/chaincode.tgz" -C "$WORK_DIR" metadata.json code.tar.gz

PACKAGE_ID=$(kubectl hlf chaincode calculatepackageid \
    --path="$WORK_DIR/chaincode.tgz" --language=node --label="$CHAINCODE_LABEL")
echo "  PACKAGE_ID=$PACKAGE_ID"

# ============================================================
# Step 6: Install chaincode on peers
# ============================================================
echo ""
echo "=== Step 6: Installing chaincode on peers ==="

export KUBECONFIG="$KUBECONFIG_EU1"
echo "  Installing on org1-peer0 (eu1)..."
kubectl hlf chaincode install --path="$WORK_DIR/chaincode.tgz" \
    --config="$WORK_DIR/org1.yaml" --language=golang \
    --label="$CHAINCODE_LABEL" --user=org1-admin-default --peer=org1-peer0.default

export KUBECONFIG="$KUBECONFIG_EU2"
echo "  Installing on org2-peer0 (eu2)..."
kubectl hlf chaincode install --path="$WORK_DIR/chaincode.tgz" \
    --config="$WORK_DIR/org2.yaml" --language=golang \
    --label="$CHAINCODE_LABEL" --user=org2-admin-default --peer=org2-peer0.default

# ============================================================
# Step 7: Deploy chaincode containers (meetup step 9)
# ============================================================
echo ""
echo "=== Step 7: Deploying chaincode containers ==="

export KUBECONFIG="$KUBECONFIG_EU1"
kubectl hlf externalchaincode sync --image="$CHAINCODE_IMAGE" \
    --name="$CHAINCODE_NAME" --namespace=default \
    --package-id="$PACKAGE_ID" --tls-required=false --replicas=1

export KUBECONFIG="$KUBECONFIG_EU2"
kubectl hlf externalchaincode sync --image="$CHAINCODE_IMAGE" \
    --name="$CHAINCODE_NAME" --namespace=default \
    --package-id="$PACKAGE_ID" --tls-required=false --replicas=1

# ============================================================
# Step 8: Approve chaincode (meetup step 10)
# ============================================================
echo ""
echo "=== Step 8: Approving chaincode ==="

export KUBECONFIG="$KUBECONFIG_EU1"
echo "  Approving for Org1MSP..."
kubectl hlf chaincode approveformyorg --config="$WORK_DIR/org1.yaml" \
    --user=org1-admin-default --peer=org1-peer0.default \
    --package-id="$PACKAGE_ID" \
    --version "$CHAINCODE_VERSION" --sequence "$CHAINCODE_SEQUENCE" \
    --name="$CHAINCODE_NAME" --policy="$ENDORSEMENT_POLICY" --channel="$CHANNEL"

export KUBECONFIG="$KUBECONFIG_EU2"
echo "  Approving for Org2MSP..."
kubectl hlf chaincode approveformyorg --config="$WORK_DIR/org2.yaml" \
    --user=org2-admin-default --peer=org2-peer0.default \
    --package-id="$PACKAGE_ID" \
    --version "$CHAINCODE_VERSION" --sequence "$CHAINCODE_SEQUENCE" \
    --name="$CHAINCODE_NAME" --policy="$ENDORSEMENT_POLICY" --channel="$CHANNEL"

# ============================================================
# Step 9: Commit chaincode (meetup step 11)
# Cross-cluster: the kubectl-hlf SDK only sends the commit proposal
# to one org's peer. The _lifecycle policy requires MAJORITY (both orgs).
# Workaround: exec into the peer pod and use the native peer CLI with
# explicit --peerAddresses for BOTH peers.
# ============================================================
echo ""
echo "=== Step 9: Committing chaincode ==="

export KUBECONFIG="$KUBECONFIG_EU1"
PEERPOD=$(kubectl get pods -l app=hlf-peer,release=org1-peer0 -o jsonpath='{.items[0].metadata.name}')
INGRESS_EU1=$(kubectl get svc -n istio-system istio-ingressgateway -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
DNS_EU1="${INGRESS_EU1//./-}.sslip.io"

export KUBECONFIG="$KUBECONFIG_EU2"
INGRESS_EU2=$(kubectl get svc -n istio-system istio-ingressgateway -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
DNS_EU2="${INGRESS_EU2//./-}.sslip.io"
export KUBECONFIG="$KUBECONFIG_EU1"

ORG1_PEER="peer0-org1.${DNS_EU1}:443"
ORG2_PEER="peer0-org2.${DNS_EU2}:443"
ORDERER_ADDR="orderer0-ord.${DNS_EU1}:443"

# Extract admin MSP into the peer pod
kubectl get secret org1-admin -o jsonpath='{.data.user\.yaml}' | base64 --decode > "$WORK_DIR/user.yaml"
python3 -c "
import yaml
with open('$WORK_DIR/user.yaml') as f:
    d = yaml.safe_load(f)
with open('$WORK_DIR/admin-cert.pem','w') as f:
    f.write(d['cert']['pem'])
with open('$WORK_DIR/admin-key.pem','w') as f:
    f.write(d['key']['pem'])
"
kubectl exec "$PEERPOD" -- mkdir -p /tmp/admin-msp/signcerts /tmp/admin-msp/keystore /tmp/admin-msp/cacerts /tmp/admin-msp/tlscacerts
kubectl cp "$WORK_DIR/admin-cert.pem" "$PEERPOD":/tmp/admin-msp/signcerts/cert.pem
kubectl cp "$WORK_DIR/admin-key.pem" "$PEERPOD":/tmp/admin-msp/keystore/key.pem

ORG1_CA_CERT=$(kubectl get fabriccas org1-ca -o jsonpath='{.status.ca_cert}')
echo "$ORG1_CA_CERT" > "$WORK_DIR/org1-ca.pem"
kubectl cp "$WORK_DIR/org1-ca.pem" "$PEERPOD":/tmp/admin-msp/cacerts/ca.pem

ORG1_TLS_CA=$(kubectl get fabricpeers org1-peer0 -o jsonpath='{.status.tlsCaCert}')
echo "$ORG1_TLS_CA" > "$WORK_DIR/org1-tlsca.pem"
kubectl cp "$WORK_DIR/org1-tlsca.pem" "$PEERPOD":/tmp/admin-msp/tlscacerts/tlsca.pem
kubectl cp "$WORK_DIR/org1-tlsca.pem" "$PEERPOD":/tmp/org1-tlsca.pem

export KUBECONFIG="$KUBECONFIG_EU2"
ORG2_TLS_CA=$(kubectl get fabricpeers org2-peer0 -o jsonpath='{.status.tlsCaCert}')
echo "$ORG2_TLS_CA" > "$WORK_DIR/org2-tlsca.pem"
export KUBECONFIG="$KUBECONFIG_EU1"
kubectl cp "$WORK_DIR/org2-tlsca.pem" "$PEERPOD":/tmp/org2-tlsca.pem

ORD_TLS_CA=$(kubectl get fabricorderernodes orderer-eu1-node1 -o jsonpath='{.status.tlsCaCert}')
echo "$ORD_TLS_CA" > "$WORK_DIR/ord-tlsca.pem"
kubectl cp "$WORK_DIR/ord-tlsca.pem" "$PEERPOD":/tmp/orderer-tlsca.pem

echo "  Committing from peer pod with dual --peerAddresses..."
kubectl exec "$PEERPOD" -- peer lifecycle chaincode commit \
    --channelID "$CHANNEL" \
    --name "$CHAINCODE_NAME" \
    --version "$CHAINCODE_VERSION" \
    --sequence "$CHAINCODE_SEQUENCE" \
    --signature-policy "$ENDORSEMENT_POLICY" \
    --tls \
    --orderer "$ORDERER_ADDR" \
    --cafile /tmp/orderer-tlsca.pem \
    --peerAddresses "$ORG1_PEER" \
    --tlsRootCertFiles /tmp/org1-tlsca.pem \
    --peerAddresses "$ORG2_PEER" \
    --tlsRootCertFiles /tmp/org2-tlsca.pem

echo "  Chaincode committed."

# ============================================================
# Step 10: Verify -- query from BOTH clusters
# ============================================================
echo ""
echo "=== Step 10: Verifying chaincode ==="

export KUBECONFIG="$KUBECONFIG_EU1"
echo "  Creating test role from org1-peer0 (eu1)..."
kubectl hlf chaincode invoke --config="$WORK_DIR/org1.yaml" \
    --user=org1-admin-default --peer=org1-peer0.default \
    --chaincode="$CHAINCODE_NAME" --channel="$CHANNEL" \
    --fcn=CreateRole -a 'viewer' -a 'Read-only' -a '["asset:read"]'

sleep 3

echo "  Querying role from org1-peer0 (eu1)..."
kubectl hlf chaincode query --config="$WORK_DIR/org1.yaml" \
    --user=org1-admin-default --peer=org1-peer0.default \
    --chaincode="$CHAINCODE_NAME" --channel="$CHANNEL" \
    --fcn=GetRole -a 'viewer'

export KUBECONFIG="$KUBECONFIG_EU2"
echo ""
echo "  CROSS-CLUSTER: Querying role from org2-peer0 (eu2)..."
kubectl hlf chaincode query --config="$WORK_DIR/org2.yaml" \
    --user=org2-admin-default --peer=org2-peer0.default \
    --chaincode="$CHAINCODE_NAME" --channel="$CHANNEL" \
    --fcn=GetRole -a 'viewer'

echo ""
echo "============================================"
echo "  CROSS-CLUSTER CHAINCODE DEPLOYMENT DONE"
echo "  Org1 (eu1) and Org2 (eu2) verified"
echo "============================================"
