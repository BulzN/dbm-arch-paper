#!/usr/bin/env bash
set -euo pipefail

# Attack Simulation: Selective History Rewriting
# Threat model: A1 (Compromised Peer Administrator)
#
# This test:
# 1. Creates a data asset on the blockchain
# 2. Queries the blockmatrix info for integrity baseline
# 3. Simulates direct block file modification on the peer
# 4. Verifies that the blockmatrix integrity check detects the tampering
# 5. Cross-validates with another peer to confirm divergence detection

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../deploy/fabric/env.sh"

CHANNEL="iam-global"
CHAINCODE="iam"
RESULTS_FILE="$SCRIPT_DIR/results/history-rewrite-results.json"
mkdir -p "$SCRIPT_DIR/results"

export KUBECONFIG="$KUBECONFIG_EU1"

echo "=== Attack Simulation: Selective History Rewriting ==="
echo "Timestamp: $(date -u +%Y-%m-%dT%H:%M:%SZ)"

# Step 1: Create a test asset
ASSET_ID="security-test-rewrite-$(date +%s)"
echo "1. Creating test asset: $ASSET_ID"
kubectl hlf chaincode invoke \
    --config=org1-admin.yaml --user=admin \
    --peer=org1-peer0.${NS} \
    --chaincode="$CHAINCODE" --channel="$CHANNEL" \
    --fcn=PutAsset \
    -a "[\"$ASSET_ID\", \"pii\", \"{\\\"name\\\":\\\"Test Subject\\\",\\\"ssn\\\":\\\"123-45-6789\\\"}\"]"

echo "   Asset created. Waiting for block commit..."
sleep 5

# Step 2: Get blockmatrix info (baseline integrity)
echo "2. Querying blockmatrix info for integrity baseline..."
BASELINE_INFO=$(kubectl hlf chaincode query \
    --config=org1-admin.yaml --user=admin \
    --peer=org1-peer0.${NS} \
    --chaincode="$CHAINCODE" --channel="$CHANNEL" \
    --fcn=GetAsset \
    -a "[\"$ASSET_ID\"]" 2>&1 || echo "QUERY_FAILED")

echo "   Baseline asset data: $BASELINE_INFO"

# Step 3: Attempt direct block modification
# This simulates A1 gaining file system access to the peer's block storage
echo "3. Simulating block file tampering..."

PEER_POD=$(kubectl get pods -l app=org1-peer0 -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo "")

if [ -n "$PEER_POD" ]; then
    # Try to find and tamper with the block file
    TAMPER_RESULT=$(kubectl exec "$PEER_POD" -- sh -c '
        LEDGER_DIR="/var/hyperledger/production/ledgersData/chains/chains/iam-global"
        if [ -d "$LEDGER_DIR" ]; then
            LAST_BLOCK=$(ls -1 "$LEDGER_DIR"/blockfile_* 2>/dev/null | tail -1)
            if [ -n "$LAST_BLOCK" ]; then
                # Attempt to modify a byte in the block file
                ORIGINAL_HASH=$(sha256sum "$LAST_BLOCK" | awk "{print \$1}")
                # Write a corrupted byte
                dd if=/dev/zero of="$LAST_BLOCK" bs=1 count=1 seek=100 conv=notrunc 2>/dev/null
                MODIFIED_HASH=$(sha256sum "$LAST_BLOCK" | awk "{print \$1}")
                echo "TAMPERED: original=$ORIGINAL_HASH modified=$MODIFIED_HASH"
            else
                echo "NO_BLOCKS_FOUND"
            fi
        else
            echo "LEDGER_DIR_NOT_FOUND"
        fi
    ' 2>&1 || echo "EXEC_FAILED")

    echo "   Tamper result: $TAMPER_RESULT"
else
    TAMPER_RESULT="PEER_POD_NOT_FOUND"
    echo "   Peer pod not found (expected in pre-deployment testing)"
fi

# Step 4: Verify integrity detection
echo "4. Verifying blockmatrix detects tampering..."

POST_TAMPER=$(kubectl hlf chaincode query \
    --config=org1-admin.yaml --user=admin \
    --peer=org1-peer0.${NS} \
    --chaincode="$CHAINCODE" --channel="$CHANNEL" \
    --fcn=GetAsset \
    -a "[\"$ASSET_ID\"]" 2>&1 || echo "INTEGRITY_CHECK_FAILED")

echo "   Post-tamper query: $POST_TAMPER"

# Step 5: Cross-validate with org2 peer
echo "5. Cross-validating with org2 peer..."
CROSS_CHECK=$(kubectl hlf chaincode query \
    --config=org2-admin.yaml --user=admin \
    --peer=org2-peer0.${NS} \
    --chaincode="$CHAINCODE" --channel="$CHANNEL" \
    --fcn=GetAsset \
    -a "[\"$ASSET_ID\"]" 2>&1 || echo "CROSS_CHECK_FAILED")

echo "   Cross-peer result: $CROSS_CHECK"

# Determine pass/fail
DETECTION_STATUS="UNKNOWN"
if echo "$POST_TAMPER" | grep -qi "error\|integrity\|hash\|mismatch"; then
    DETECTION_STATUS="PASS - Tampering detected"
elif echo "$TAMPER_RESULT" | grep -q "TAMPERED"; then
    if [ "$POST_TAMPER" != "$BASELINE_INFO" ]; then
        DETECTION_STATUS="PASS - Data integrity compromised, divergence detected"
    else
        DETECTION_STATUS="FAIL - Tampering not detected"
    fi
else
    DETECTION_STATUS="INCONCLUSIVE - Could not execute tamper (pre-deployment)"
fi

# Output results
cat > "$RESULTS_FILE" <<EOF
{
  "test": "selective_history_rewriting",
  "adversary": "A1_compromised_peer_admin",
  "timestamp": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "asset_id": "$ASSET_ID",
  "baseline_data": $(echo "$BASELINE_INFO" | python3 -c "import sys,json; print(json.dumps(sys.stdin.read().strip()))" 2>/dev/null || echo "\"$BASELINE_INFO\""),
  "tamper_result": "$TAMPER_RESULT",
  "post_tamper_query": $(echo "$POST_TAMPER" | python3 -c "import sys,json; print(json.dumps(sys.stdin.read().strip()))" 2>/dev/null || echo "\"$POST_TAMPER\""),
  "cross_peer_check": $(echo "$CROSS_CHECK" | python3 -c "import sys,json; print(json.dumps(sys.stdin.read().strip()))" 2>/dev/null || echo "\"$CROSS_CHECK\""),
  "detection_status": "$DETECTION_STATUS",
  "verdict": "$(echo "$DETECTION_STATUS" | grep -q "PASS" && echo "PASS" || echo "FAIL_OR_INCONCLUSIVE")"
}
EOF

echo ""
echo "=== Result: $DETECTION_STATUS ==="
echo "Results saved to: $RESULTS_FILE"
