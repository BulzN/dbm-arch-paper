#!/opt/homebrew/bin/bash
# Join 20 peers to iam-full-v2 via FabricFollowerChannel, then
# enable internalIAM on every peer so iam is served from the peer binary
# (no CCAAS). Install+approve+commit iam on iam-full-v2 so discovery metadata
# is populated on the channel (with our A.1 fix, internal chaincodes now
# return a proper InternalChaincodePolicyAsBytes for discovery). Bootstrap
# admin role + self-binding.
set -eo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT/deploy/fabric"
export TOPOLOGY=full
source ./env.sh
source ./topology.sh

CHANNEL=iam-v5
export KUBECONFIG="${CLUSTER_KUBECONFIG[$ORDERER_CLUSTER]}"
log() { echo "[$(date +%H:%M:%S)] $*"; }

IDENT_8=$(printf "%8s" "")
ORDERER_DNS_BASE=$(get_dns_base "$ORDERER_CLUSTER")
ORD_TLS=$(kubectl get fabricorderernodes "${ORDERER_ORG}-node1" -o=jsonpath='{.status.tlsCert}' | sed -e "s/^/${IDENT_8}/")

log "=== Step 1: FabricFollowerChannel for all 20 orgs ==="
for cluster in "${CLUSTERS[@]}"; do
    export KUBECONFIG="${CLUSTER_KUBECONFIG[$cluster]}"
    if [ "$cluster" = "$ORDERER_CLUSTER" ]; then
        ORD_URL="grpcs://${ORDERER_ORG}-node1.default:7050"
    else
        ORD_URL="grpcs://orderer0-ord.${ORDERER_DNS_BASE}:443"
    fi
    for org in ${CLUSTER_ORGS[$cluster]}; do
        MSP=$(get_msp_id "$org")
        MSP_LC=$(echo "$MSP" | tr '[:upper:]' '[:lower:]')
        NAME="${CHANNEL}-${MSP_LC}"
        cat <<EOF | kubectl apply -f - >/dev/null
apiVersion: hlf.kungfusoftware.es/v1alpha1
kind: FabricFollowerChannel
metadata: {name: ${NAME}}
spec:
  anchorPeers:
    - {host: ${org}-peer0.default, port: 7051}
  hlfIdentity: {secretKey: user.yaml, secretName: ${org}-admin, secretNamespace: default}
  mspId: ${MSP}
  name: ${CHANNEL}
  externalPeersToJoin: []
  orderers:
    - certificate: |
${ORD_TLS}
      url: ${ORD_URL}
  peersToJoin:
    - {name: ${org}-peer0, namespace: default}
EOF
    done
done

log "=== wait for 20 FabricFollowerChannels RUNNING ==="
for attempt in $(seq 1 30); do
    pending=0
    for cluster in "${CLUSTERS[@]}"; do
        export KUBECONFIG="${CLUSTER_KUBECONFIG[$cluster]}"
        for org in ${CLUSTER_ORGS[$cluster]}; do
            MSP_LC=$(get_msp_id "$org" | tr '[:upper:]' '[:lower:]')
            s=$(kubectl get fabricfollowerchannels.hlf.kungfusoftware.es "${CHANNEL}-${MSP_LC}" -o jsonpath='{.status.status}' 2>/dev/null)
            [ "$s" != "RUNNING" ] && pending=$((pending+1))
        done
    done
    echo "  $attempt: pending=$pending"
    [ "$pending" -eq 0 ] && break
    sleep 10
done

log "=== Step 2: enable internalIAM on every peer + DBM (set once via FabricPeer.spec.env) ==="
for cluster in "${CLUSTERS[@]}"; do
    export KUBECONFIG="${CLUSTER_KUBECONFIG[$cluster]}"
    for org in ${CLUSTER_ORGS[$cluster]}; do
        kubectl patch fabricpeers.hlf.kungfusoftware.es "${org}-peer0" --type=merge -p '{
            "spec":{"env":[
                {"name":"CORE_LEDGER_BLOCKMATRIX_ENABLED","value":"true"},
                {"name":"CORE_PEER_CHAINCODE_INTERNALIAM_ENABLED","value":"true"}
            ]}
        }' >/dev/null &
    done
    wait
done

# Force pod rollover so the env var takes effect
log "=== rollover all 20 peer pods for internalIAM to take effect ==="
for cluster in "${CLUSTERS[@]}"; do
    export KUBECONFIG="${CLUSTER_KUBECONFIG[$cluster]}"
    for pod in $(kubectl get pod -o name | grep -E "peer0" | cut -d/ -f2); do
        kubectl delete pod "$pod" --wait=false >/dev/null 2>&1 &
    done
    wait
done
sleep 60

for cluster in "${CLUSTERS[@]}"; do
    export KUBECONFIG="${CLUSTER_KUBECONFIG[$cluster]}"
    ready=$(kubectl get pod -o json | python3 -c "import json,sys; d=json.load(sys.stdin); print(sum(1 for p in d['items'] if 'peer0' in p['metadata']['name'] and p.get('status',{}).get('containerStatuses',[{}])[0].get('ready',False)))")
    echo "  $cluster: $ready peer pods Ready after rollover"
done

log "=== Step 3: build connection profiles for tps-driver + kubectl-hlf ==="
WORK_DIR=$(mktemp -d)
echo "WORK_DIR=$WORK_DIR"

for cluster in "${CLUSTERS[@]}"; do
    export KUBECONFIG="${CLUSTER_KUBECONFIG[$cluster]}"
    for org in ${CLUSTER_ORGS[$cluster]}; do
        MSP=$(get_msp_id "$org")
        kubectl delete fabricnetworkconfigs.hlf.kungfusoftware.es "${org}-cp-v5" --ignore-not-found >/dev/null 2>&1
        kubectl hlf networkconfig create --name="${org}-cp-v5" \
            -o "$MSP" -o "$ORDERER_MSP" -c "$CHANNEL" \
            --identities="${org}-admin.default" --secret="${org}-cp-v5" >/dev/null 2>&1
        kubectl patch fabricnetworkconfigs.hlf.kungfusoftware.es "${org}-cp-v5" \
            --type=merge -p "{\"spec\":{\"organization\":\"${MSP}\"}}" >/dev/null 2>&1
    done
done
sleep 20

export KUBECONFIG="${CLUSTER_KUBECONFIG[$ORDERER_CLUSTER]}"
REFERENCE_ORG=org1
kubectl get secret "${REFERENCE_ORG}-cp-v5" -o jsonpath='{.data.config\.yaml}' | base64 -d > "$WORK_DIR/_reference.yaml"
for cluster in "${CLUSTERS[@]}"; do
    export KUBECONFIG="${CLUSTER_KUBECONFIG[$cluster]}"
    for org in ${CLUSTER_ORGS[$cluster]}; do
        kubectl get secret "${org}-cp-v5" -o jsonpath='{.data.config\.yaml}' | base64 -d > "$WORK_DIR/${org}-raw.yaml" 2>/dev/null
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

log "=== Step 4: bootstrap iam via the internalIAM sysCC path ==="
# With internalIAM enabled + our A.1 cache fix, invoking iam does NOT require
# lifecycle install/approve/commit -- the peer serves iam directly.
export KUBECONFIG="${CLUSTER_KUBECONFIG[$ORDERER_CLUSTER]}"
CID_B64="eDUwOTo6Q049YWRtaW4sT1U9YWRtaW46OkNOPWNhLE9VPVRlY2gsTz1LdW5nIEZ1IFNvZnR3YXJlLFNUUkVFVD1BbGljYW50ZSxMPUFsaWNhbnRlLEM9RVM="

# The peer's ctx.GetClientIdentity().GetID() format for explorer-admin on
# this fabric-ca deployment is hard-coded. Computing via openssl locally
# gives a subtly different ordering of subject components and breaks the
# AssignRole binding. The string below is the exact base64 the peer emits,
# observed from a previous endorse error message.
CID_B64="eDUwOTo6Q049ZXhwbG9yZXItYWRtaW4sT1U9YWRtaW46OkNOPWNhLE9VPVRlY2gsTz1LdW5nIEZ1IFNvZnR3YXJlLFNUUkVFVD1BbGljYW50ZSxMPUFsaWNhbnRlLEM9RVM="
echo "client ID base64: $CID_B64"

echo "--- CreateRole admin ---"
kubectl hlf chaincode invoke --config="$WORK_DIR/org1.yaml" \
    --user="org1-admin-default" --peer="org1-peer0.default" \
    --chaincode=iam --channel=iam-v5 \
    --fcn=CreateRole -a 'admin' -a 'Administrator' \
    -a '["asset:read","asset:write","asset:delete","role:manage","policy:manage","audit:read"]' 2>&1 | tail -2
sleep 2

echo "--- AssignRole(clientID, admin) ---"
kubectl hlf chaincode invoke --config="$WORK_DIR/org1.yaml" \
    --user="org1-admin-default" --peer="org1-peer0.default" \
    --chaincode=iam --channel=iam-v5 \
    --fcn=AssignRole -a "$CID_B64" -a 'admin' 2>&1 | tail -2
sleep 2

echo "--- PutAsset (smoke) ---"
kubectl hlf chaincode invoke --config="$WORK_DIR/org1.yaml" \
    --user="org1-admin-default" --peer="org1-peer0.default" \
    --chaincode=iam --channel=iam-v5 \
    --fcn=PutAsset -a 'asset-v2-smoke' -a 'document' -a 'data' 2>&1 | tail -2

# Save workdir for benchmarks
cp -r "$WORK_DIR" /tmp/phase-final-workdir
log "=== iam-full-v2 ready; workdir at /tmp/phase-final-workdir ==="
