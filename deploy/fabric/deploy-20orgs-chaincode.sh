#!/opt/homebrew/bin/bash
# Deploy iam chaincode on iam-full (20 orgs), bootstrap admin, benchmark.
set -eo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT/deploy/fabric"
export TOPOLOGY=full
source ./env.sh
source ./topology.sh

CHANNEL=iam-full
CHAINCODE_NAME=iam
CHAINCODE_LABEL=iam_1.0
CHAINCODE_VERSION=1.0
CHAINCODE_SEQUENCE=1
CHAINCODE_IMAGE="${CHAINCODE_IMAGE:-ttl.sh/redledger-iam-chaincode:24h}"

log() { echo "[$(date +%H:%M:%S)] $*"; }

# Endorsement policy: OR across all 20 orgs
ALL_MSPS=()
for cluster in "${CLUSTERS[@]}"; do
    for org in ${CLUSTER_ORGS[$cluster]}; do
        ALL_MSPS+=("$(get_msp_id "$org")")
    done
done
POLICY_PARTS=()
for msp in "${ALL_MSPS[@]}"; do
    POLICY_PARTS+=("'${msp}.member'")
done
ENDORSEMENT_POLICY="OR($(IFS=,; echo "${POLICY_PARTS[*]}"))"
log "policy: $ENDORSEMENT_POLICY"

WORK_DIR=$(mktemp -d)
log "work_dir=$WORK_DIR"

# Reuse the already-built chaincode package
cp /tmp/phase-d-workdir/chaincode.tgz "$WORK_DIR/"
PACKAGE_ID="iam_1.0:7424c9ac732685eec2b1a023dc20464b68291b9a41a736a24b26b472de1e39f1"

# ============================================================
# Step 1: upgrade admin identity on each org to chaincode-capable
# ============================================================
log "=== Step 1: upgrade org-admin identities for chaincode ops ==="
for cluster in "${CLUSTERS[@]}"; do
    export KUBECONFIG="${CLUSTER_KUBECONFIG[$cluster]}"
    for org in ${CLUSTER_ORGS[$cluster]}; do
        MSP=$(get_msp_id "$org")
        (
            kubectl delete fabricidentities.hlf.kungfusoftware.es "${org}-admin" --ignore-not-found 2>&1 | head -1 >/dev/null 2>&1
            # Ensure explorer-admin CA user exists
            kubectl hlf ca register --name="${org}-ca" --user=explorer-admin --secret=explorer-adminpw --type=admin \
                --enroll-id enroll --enroll-secret=enrollpw --mspid "$MSP" 2>&1 | grep -vE "^W|already" >/dev/null 2>&1 || true
            kubectl hlf identity create --name "${org}-admin" --namespace default \
                --ca-name "${org}-ca" --ca-namespace default \
                --ca ca --mspid "$MSP" --enroll-id explorer-admin --enroll-secret explorer-adminpw \
                --ca-enroll-id=enroll --ca-enroll-secret=enrollpw --ca-type=admin 2>&1 | tail -1 >/dev/null 2>&1
        ) &
    done
    wait
done
log "waiting 15s for FabricIdentity reconcile..."
sleep 15

# ============================================================
# Step 2: FabricNetworkConfig per org
# ============================================================
log "=== Step 2: FabricNetworkConfig for each org ==="
for cluster in "${CLUSTERS[@]}"; do
    export KUBECONFIG="${CLUSTER_KUBECONFIG[$cluster]}"
    for org in ${CLUSTER_ORGS[$cluster]}; do
        MSP=$(get_msp_id "$org")
        (
            kubectl delete fabricnetworkconfigs.hlf.kungfusoftware.es "${org}-cp-full" --ignore-not-found >/dev/null 2>&1
            kubectl hlf networkconfig create --name="${org}-cp-full" \
                -o "$MSP" -o "$ORDERER_MSP" -c "$CHANNEL" \
                --identities="${org}-admin.default" --secret="${org}-cp-full" >/dev/null 2>&1
            # Patch organization field (CLI bug)
            kubectl patch fabricnetworkconfigs.hlf.kungfusoftware.es "${org}-cp-full" \
                --type=merge -p "{\"spec\":{\"organization\":\"${MSP}\"}}" >/dev/null 2>&1
        ) &
    done
    wait
done
log "waiting 20s for network configs to materialize secrets..."
sleep 20

# ============================================================
# Step 3: fetch + merge connection profiles
# ============================================================
log "=== Step 3: build merged connection profiles ==="
export KUBECONFIG="${CLUSTER_KUBECONFIG[$ORDERER_CLUSTER]}"
REFERENCE_ORG=org1
kubectl get secret "${REFERENCE_ORG}-cp-full" -o jsonpath='{.data.config\.yaml}' | base64 -d > "$WORK_DIR/_reference.yaml"

for cluster in "${CLUSTERS[@]}"; do
    export KUBECONFIG="${CLUSTER_KUBECONFIG[$cluster]}"
    for org in ${CLUSTER_ORGS[$cluster]}; do
        kubectl get secret "${org}-cp-full" -o jsonpath='{.data.config\.yaml}' | base64 -d > "$WORK_DIR/${org}-raw.yaml" 2>/dev/null
        if [ "$cluster" = "$ORDERER_CLUSTER" ]; then
            cp "$WORK_DIR/${org}-raw.yaml" "$WORK_DIR/${org}.yaml"
        else
            python3 - "$WORK_DIR/_reference.yaml" "$WORK_DIR/${org}-raw.yaml" "$WORK_DIR/${org}.yaml" <<'PYEOF'
import sys, yaml
with open(sys.argv[1]) as f: ref=yaml.safe_load(f)
with open(sys.argv[2]) as f: me=yaml.safe_load(f)
if "orderers" in ref:
    me.setdefault("orderers",{}).update(ref["orderers"])
for ch_name, ch_data in ref.get("channels",{}).items():
    if ch_name in me.get("channels",{}):
        me_ch = me["channels"][ch_name]
        me_ch.setdefault("orderers",[])
        for o in ch_data.get("orderers",[]):
            if o not in me_ch["orderers"]:
                me_ch["orderers"].append(o)
with open(sys.argv[3],"w") as f: yaml.dump(me,f,default_flow_style=False)
PYEOF
        fi
    done
done
log "conn profiles ready"

# ============================================================
# Step 4: install chaincode on all 20 peers (parallel)
# ============================================================
log "=== Step 4: install iam on 20 peers ==="
for cluster in "${CLUSTERS[@]}"; do
    export KUBECONFIG="${CLUSTER_KUBECONFIG[$cluster]}"
    for org in ${CLUSTER_ORGS[$cluster]}; do
        (
            kubectl hlf chaincode install --path="$WORK_DIR/chaincode.tgz" \
                --config="$WORK_DIR/${org}.yaml" --language=golang \
                --label="$CHAINCODE_LABEL" --user="${org}-admin-default" \
                --peer="${org}-peer0.default" 2>&1 | tail -1
        ) &
    done
    wait
done
log "install complete"

# ============================================================
# Step 5: deploy CCAAS container on each cluster (only 1 per cluster)
# ============================================================
log "=== Step 5: CCAAS container (single iam Deployment per cluster) ==="
for cluster in "${CLUSTERS[@]}"; do
    export KUBECONFIG="${CLUSTER_KUBECONFIG[$cluster]}"
    # The 'iam' CCAAS deployment already exists from earlier iam-v2 setup; reuse.
    if kubectl get deployment iam >/dev/null 2>&1; then
        echo "  [$cluster] iam CCAAS deployment exists, reuse"
    else
        kubectl hlf externalchaincode sync --image="$CHAINCODE_IMAGE" \
            --name="$CHAINCODE_NAME" --namespace=default \
            --package-id="$PACKAGE_ID" --tls-required=false --replicas=1 2>&1 | tail -1
    fi
done

# ============================================================
# Step 6: approve from all 20 orgs
# ============================================================
log "=== Step 6: approve from 20 orgs (parallel per cluster) ==="
for cluster in "${CLUSTERS[@]}"; do
    export KUBECONFIG="${CLUSTER_KUBECONFIG[$cluster]}"
    for org in ${CLUSTER_ORGS[$cluster]}; do
        (
            kubectl hlf chaincode approveformyorg --config="$WORK_DIR/${org}.yaml" \
                --user="${org}-admin-default" --peer="${org}-peer0.default" \
                --package-id="$PACKAGE_ID" \
                --version "$CHAINCODE_VERSION" --sequence "$CHAINCODE_SEQUENCE" \
                --name="$CHAINCODE_NAME" --policy="$ENDORSEMENT_POLICY" --channel="$CHANNEL" 2>&1 | tail -1
        ) &
    done
    wait
done

# ============================================================
# Step 7: commit
# ============================================================
log "=== Step 7: commit ==="
export KUBECONFIG="${CLUSTER_KUBECONFIG[$ORDERER_CLUSTER]}"
kubectl hlf chaincode commit --config="$WORK_DIR/${REFERENCE_ORG}.yaml" \
    --user="${REFERENCE_ORG}-admin-default" --mspid="$(get_msp_id "$REFERENCE_ORG")" \
    --version "$CHAINCODE_VERSION" --sequence "$CHAINCODE_SEQUENCE" \
    --name="$CHAINCODE_NAME" --policy="$ENDORSEMENT_POLICY" --channel="$CHANNEL" 2>&1 | tail -3

# Verify
log "=== Step 8: bootstrap admin role + binding ==="
CID_B64="eDUwOTo6Q049ZXhwbG9yZXItYWRtaW4sT1U9YWRtaW46OkNOPWNhLE9VPVRlY2gsTz1LdW5nIEZ1IFNvZnR3YXJlLFNUUkVFVD1BbGljYW50ZSxMPUFsaWNhbnRlLEM9RVM="
kubectl hlf chaincode invoke --config="$WORK_DIR/org1.yaml" \
    --user="org1-admin-default" --peer="org1-peer0.default" \
    --chaincode=iam --channel=iam-full \
    --fcn=CreateRole -a 'admin' -a 'Administrator' \
    -a '["asset:read","asset:write","asset:delete","role:manage","policy:manage","audit:read"]' 2>&1 | tail -2
sleep 2
kubectl hlf chaincode invoke --config="$WORK_DIR/org1.yaml" \
    --user="org1-admin-default" --peer="org1-peer0.default" \
    --chaincode=iam --channel=iam-full \
    --fcn=AssignRole -a "$CID_B64" -a 'admin' 2>&1 | tail -2
sleep 2
kubectl hlf chaincode invoke --config="$WORK_DIR/org1.yaml" \
    --user="org1-admin-default" --peer="org1-peer0.default" \
    --chaincode=iam --channel=iam-full \
    --fcn=PutAsset -a 'asset-20orgs-smoke' -a 'document' -a 'data' 2>&1 | tail -2

# Save workdir for tps-driver
cp -r "$WORK_DIR" /tmp/phase-e-workdir
log "=== 20-org chaincode deploy + bootstrap done. workdir saved to /tmp/phase-e-workdir ==="
