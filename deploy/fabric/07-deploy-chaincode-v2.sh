#!/usr/bin/env bash
set -euo pipefail

# Generalized multi-cluster chaincode deploy for IAM.
# Iterates over topology.sh and deploys CCAAS chaincode across ALL orgs.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/env.sh"
source "$SCRIPT_DIR/topology.sh"

CHAINCODE_NAME="iam"
CHAINCODE_LABEL="iam_1.0"
CHAINCODE_VERSION="1.0"
CHAINCODE_SEQUENCE=1
CHAINCODE_IMAGE="${CHAINCODE_IMAGE:-ttl.sh/redledger-iam-chaincode:24h}"

# Endorsement: majority of ALL orgs
ALL_MSPS=()
for cluster in "${CLUSTERS[@]}"; do
    for org in ${CLUSTER_ORGS[$cluster]}; do
        ALL_MSPS+=("$(get_msp_id "$org")")
    done
done

# Build "OR('Org1MSP.member','Org2MSP.member',...)" policy (permissive; production should use majority)
POLICY_PARTS=()
for msp in "${ALL_MSPS[@]}"; do
    POLICY_PARTS+=("'${msp}.member'")
done
ENDORSEMENT_POLICY="OR($(IFS=,; echo "${POLICY_PARTS[*]}"))"
echo "Endorsement policy: $ENDORSEMENT_POLICY"

WORK_DIR=$(mktemp -d)
trap "rm -rf $WORK_DIR" EXIT
echo "WORK_DIR=$WORK_DIR"

# ------------------------------------------------------------
# Step 1: Upgrade each org's admin identity to chaincode-capable (FULL form)
# ------------------------------------------------------------
echo ""
echo "=== Step 1: Upgrading identities to chaincode-capable ==="
for cluster in "${CLUSTERS[@]}"; do
    export KUBECONFIG="${CLUSTER_KUBECONFIG[$cluster]}"
    for org in ${CLUSTER_ORGS[$cluster]}; do
        MSP=$(get_msp_id "$org")
        kubectl delete fabricidentities.hlf.kungfusoftware.es "${org}-admin" -n default 2>/dev/null || true
        kubectl hlf identity create --name "${org}-admin" --namespace default \
            --ca-name "${org}-ca" --ca-namespace default \
            --ca ca --mspid "$MSP" --enroll-id explorer-admin --enroll-secret explorer-adminpw \
            --ca-enroll-id=enroll --ca-enroll-secret=enrollpw --ca-type=admin
    done
done

# ------------------------------------------------------------
# Step 2: Create FabricNetworkConfig per org
# ------------------------------------------------------------
echo ""
echo "=== Step 2: Creating FabricNetworkConfigs ==="
for cluster in "${CLUSTERS[@]}"; do
    export KUBECONFIG="${CLUSTER_KUBECONFIG[$cluster]}"
    for org in ${CLUSTER_ORGS[$cluster]}; do
        MSP=$(get_msp_id "$org")
        kubectl delete fabricnetworkconfigs.hlf.kungfusoftware.es "${org}-cp" -n default 2>/dev/null || true
        kubectl hlf networkconfig create --name="${org}-cp" \
            -o "$MSP" -o "$ORDERER_MSP" -c "$CHANNEL" \
            --identities="${org}-admin.default" --secret="${org}-cp"
    done
done
echo "  Waiting 15s for secrets..."
sleep 15

# ------------------------------------------------------------
# Step 3: Fetch connection profiles; merge orderer info from orderer-cluster org
# ------------------------------------------------------------
echo ""
echo "=== Step 3: Fetching and merging connection profiles ==="

# Grab an orderer-cluster reference profile first
REFERENCE_ORG=""
for org in ${CLUSTER_ORGS[$ORDERER_CLUSTER]}; do
    REFERENCE_ORG="$org"
    break
done
if [ -z "$REFERENCE_ORG" ]; then
    echo "ERROR: no org on orderer cluster $ORDERER_CLUSTER"
    exit 1
fi
echo "  Reference org (on $ORDERER_CLUSTER): $REFERENCE_ORG"

export KUBECONFIG="${CLUSTER_KUBECONFIG[$ORDERER_CLUSTER]}"
kubectl get secret "${REFERENCE_ORG}-cp" -o jsonpath='{.data.config\.yaml}' \
    | base64 --decode > "$WORK_DIR/_reference.yaml"

for cluster in "${CLUSTERS[@]}"; do
    export KUBECONFIG="${CLUSTER_KUBECONFIG[$cluster]}"
    for org in ${CLUSTER_ORGS[$cluster]}; do
        kubectl get secret "${org}-cp" -o jsonpath='{.data.config\.yaml}' \
            | base64 --decode > "$WORK_DIR/${org}-raw.yaml"
        if [ "$cluster" = "$ORDERER_CLUSTER" ]; then
            cp "$WORK_DIR/${org}-raw.yaml" "$WORK_DIR/${org}.yaml"
        else
            python3 - "$WORK_DIR/_reference.yaml" "$WORK_DIR/${org}-raw.yaml" "$WORK_DIR/${org}.yaml" <<'PYEOF'
import sys, yaml
with open(sys.argv[1]) as f:
    ref = yaml.safe_load(f)
with open(sys.argv[2]) as f:
    me = yaml.safe_load(f)
if "orderers" in ref:
    me.setdefault("orderers", {}).update(ref["orderers"])
for ch_name, ch_data in ref.get("channels", {}).items():
    if ch_name in me.get("channels", {}):
        me_ch = me["channels"][ch_name]
        me_ch.setdefault("orderers", [])
        for o in ch_data.get("orderers", []):
            if o not in me_ch["orderers"]:
                me_ch["orderers"].append(o)
with open(sys.argv[3], "w") as f:
    yaml.dump(me, f, default_flow_style=False)
PYEOF
        fi
    done
done

# ------------------------------------------------------------
# Step 4: Package CCAAS
# ------------------------------------------------------------
echo ""
echo "=== Step 4: Packaging CCAAS chaincode ==="
cat > "$WORK_DIR/metadata.json" <<EOF
{"type": "ccaas", "label": "${CHAINCODE_LABEL}"}
EOF
cat > "$WORK_DIR/connection.json" <<EOF
{"address": "${CHAINCODE_NAME}:7052", "dial_timeout": "10s", "tls_required": false}
EOF
tar czf "$WORK_DIR/code.tar.gz" -C "$WORK_DIR" connection.json
tar czf "$WORK_DIR/chaincode.tgz" -C "$WORK_DIR" metadata.json code.tar.gz

PACKAGE_ID=$(kubectl hlf chaincode calculatepackageid \
    --path="$WORK_DIR/chaincode.tgz" --language=node --label="$CHAINCODE_LABEL")
echo "  PACKAGE_ID=$PACKAGE_ID"

# ------------------------------------------------------------
# Step 5: Install chaincode on every peer
# ------------------------------------------------------------
echo ""
echo "=== Step 5: Installing chaincode on all peers ==="
for cluster in "${CLUSTERS[@]}"; do
    export KUBECONFIG="${CLUSTER_KUBECONFIG[$cluster]}"
    for org in ${CLUSTER_ORGS[$cluster]}; do
        echo "  ${org}-peer0 on $cluster"
        kubectl hlf chaincode install --path="$WORK_DIR/chaincode.tgz" \
            --config="$WORK_DIR/${org}.yaml" --language=golang \
            --label="$CHAINCODE_LABEL" --user="${org}-admin-default" \
            --peer="${org}-peer0.default" 2>&1 | tail -1
    done
done

# ------------------------------------------------------------
# Step 6: Deploy CCAAS container on every cluster
# ------------------------------------------------------------
echo ""
echo "=== Step 6: Deploying CCAAS containers ==="
for cluster in "${CLUSTERS[@]}"; do
    export KUBECONFIG="${CLUSTER_KUBECONFIG[$cluster]}"
    kubectl hlf externalchaincode sync --image="$CHAINCODE_IMAGE" \
        --name="$CHAINCODE_NAME" --namespace=default \
        --package-id="$PACKAGE_ID" --tls-required=false --replicas=1 2>&1 | tail -1
done

# ------------------------------------------------------------
# Step 7: Approve chaincode for every org
# ------------------------------------------------------------
echo ""
echo "=== Step 7: Approving chaincode for every org ==="
for cluster in "${CLUSTERS[@]}"; do
    export KUBECONFIG="${CLUSTER_KUBECONFIG[$cluster]}"
    for org in ${CLUSTER_ORGS[$cluster]}; do
        echo "  Approving for $org on $cluster"
        kubectl hlf chaincode approveformyorg --config="$WORK_DIR/${org}.yaml" \
            --user="${org}-admin-default" --peer="${org}-peer0.default" \
            --package-id="$PACKAGE_ID" \
            --version "$CHAINCODE_VERSION" --sequence "$CHAINCODE_SEQUENCE" \
            --name="$CHAINCODE_NAME" --policy="$ENDORSEMENT_POLICY" --channel="$CHANNEL" 2>&1 | tail -1
    done
done

# ------------------------------------------------------------
# Step 8: Commit
# ------------------------------------------------------------
echo ""
echo "=== Step 8: Committing chaincode ==="
# For OR(...) policy, commit only needs 1 org to sign on the commit proposal;
# the real enforcement happens at invoke time. Use the reference org.
export KUBECONFIG="${CLUSTER_KUBECONFIG[$ORDERER_CLUSTER]}"
kubectl hlf chaincode commit --config="$WORK_DIR/${REFERENCE_ORG}.yaml" \
    --user="${REFERENCE_ORG}-admin-default" --mspid="$(get_msp_id "$REFERENCE_ORG")" \
    --version "$CHAINCODE_VERSION" --sequence "$CHAINCODE_SEQUENCE" \
    --name="$CHAINCODE_NAME" --policy="$ENDORSEMENT_POLICY" --channel="$CHANNEL" 2>&1 | tail -3

# ------------------------------------------------------------
# Step 9: Verify
# ------------------------------------------------------------
echo ""
echo "=== Step 9: Querying committed list from reference peer ==="
kubectl hlf chaincode querycommitted --config="$WORK_DIR/${REFERENCE_ORG}.yaml" \
    --user="${REFERENCE_ORG}-admin-default" --peer="${REFERENCE_ORG}-peer0.default" \
    --channel="$CHANNEL" 2>&1

echo ""
echo "  Invoking CreateRole (bootstrap) ..."
kubectl hlf chaincode invoke --config="$WORK_DIR/${REFERENCE_ORG}.yaml" \
    --user="${REFERENCE_ORG}-admin-default" --peer="${REFERENCE_ORG}-peer0.default" \
    --chaincode="$CHAINCODE_NAME" --channel="$CHANNEL" \
    --fcn=CreateRole -a 'admin' -a 'Administrator' \
    -a '["asset:read","asset:write","asset:delete","role:manage","policy:manage","audit:read"]' 2>&1 | tail -3

sleep 3
# Write the work dir for downstream Phase E benchmarks to reuse connection profiles
cp -r "$WORK_DIR" /tmp/phase-d-workdir
echo ""
echo "=========================================="
echo "  Chaincode deploy complete ($(echo "${ALL_MSPS[@]}" | wc -w) orgs)"
echo "  Connection profiles preserved in /tmp/phase-d-workdir"
echo "=========================================="
