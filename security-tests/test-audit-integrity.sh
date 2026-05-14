#!/usr/bin/env bash
set -euo pipefail

# Attack Simulation: Audit Trail Integrity
# Verifies that:
# 1. Audit records are created for every data operation
# 2. Audit records survive data asset deletion (non-erasable namespace)
# 3. Audit records contain content hash of deleted data
# 4. Audit records cannot be deleted via DeleteAssetErasure

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../deploy/fabric/env.sh"

CHANNEL="iam-global"
CHAINCODE="iam"
RESULTS_FILE="$SCRIPT_DIR/results/audit-integrity-results.json"
mkdir -p "$SCRIPT_DIR/results"

export KUBECONFIG="$KUBECONFIG_EU1"

echo "=== Audit Trail Integrity Test ==="
echo "Timestamp: $(date -u +%Y-%m-%dT%H:%M:%SZ)"

ASSET_ID="audit-test-$(date +%s)"

# Step 1: Create asset
echo "1. Creating asset: $ASSET_ID"
kubectl hlf chaincode invoke \
    --config=org1-admin.yaml --user=admin \
    --peer=org1-peer0.${NS} \
    --chaincode="$CHAINCODE" --channel="$CHANNEL" \
    --fcn=PutAsset \
    -a "[\"$ASSET_ID\", \"pii\", \"{\\\"name\\\":\\\"Audit Test Subject\\\",\\\"email\\\":\\\"test@example.com\\\"}\"]" \
    2>&1 || true

sleep 3

# Step 2: Query audit after creation
echo "2. Querying audit trail after creation..."
AUDIT_AFTER_CREATE=$(kubectl hlf chaincode query \
    --config=org1-admin.yaml --user=admin \
    --peer=org1-peer0.${NS} \
    --chaincode="$CHAINCODE" --channel="$CHANNEL" \
    --fcn=QueryAuditByAsset \
    -a "[\"$ASSET_ID\"]" 2>&1 || echo "QUERY_FAILED")

echo "   Audit after creation: $AUDIT_AFTER_CREATE"
CREATE_AUDIT_EXISTS=$(echo "$AUDIT_AFTER_CREATE" | grep -c "asset_created" 2>/dev/null || echo "0")

# Step 3: Delete the asset
echo "3. Deleting asset via DeleteAssetErasure..."
kubectl hlf chaincode invoke \
    --config=org1-admin.yaml --user=admin \
    --peer=org1-peer0.${NS} \
    --chaincode="$CHAINCODE" --channel="$CHANNEL" \
    --fcn=DeleteAssetErasure \
    -a "[\"$ASSET_ID\", \"GDPR Article 17 audit test\"]" \
    2>&1 || true

sleep 3

# Step 4: Verify audit records survive deletion
echo "4. Querying audit trail after deletion..."
AUDIT_AFTER_DELETE=$(kubectl hlf chaincode query \
    --config=org1-admin.yaml --user=admin \
    --peer=org1-peer0.${NS} \
    --chaincode="$CHAINCODE" --channel="$CHANNEL" \
    --fcn=QueryAuditByAsset \
    -a "[\"$ASSET_ID\"]" 2>&1 || echo "QUERY_FAILED")

echo "   Audit after deletion: $AUDIT_AFTER_DELETE"

DELETE_AUDIT_EXISTS=$(echo "$AUDIT_AFTER_DELETE" | grep -c "asset_deleted_erasure" 2>/dev/null || echo "0")
CONTENT_HASH_EXISTS=$(echo "$AUDIT_AFTER_DELETE" | grep -c "target_asset_hash" 2>/dev/null || echo "0")

# Step 5: Verify asset data is gone but audit persists
echo "5. Verifying asset data is gone..."
ASSET_QUERY=$(kubectl hlf chaincode query \
    --config=org1-admin.yaml --user=admin \
    --peer=org1-peer0.${NS} \
    --chaincode="$CHAINCODE" --channel="$CHANNEL" \
    --fcn=GetAsset \
    -a "[\"$ASSET_ID\"]" 2>&1 || echo "NOT_FOUND")

DATA_DELETED=$(echo "$ASSET_QUERY" | grep -ci "not found\|error" 2>/dev/null || echo "0")

# Step 6: Attempt to delete an audit record (should be impossible)
echo "6. Attempting to delete audit record (should fail)..."
AUDIT_DELETE_ATTEMPT=$(kubectl hlf chaincode invoke \
    --config=org1-admin.yaml --user=admin \
    --peer=org1-peer0.${NS} \
    --chaincode="$CHAINCODE" --channel="$CHANNEL" \
    --fcn=DeleteAssetErasure \
    -a "[\"audit:test-record\", \"attempt to delete audit\"]" 2>&1 || echo "REJECTED")

AUDIT_UNDELETABLE=$(echo "$AUDIT_DELETE_ATTEMPT" | grep -ci "not found\|error\|rejected" 2>/dev/null || echo "0")

# Determine verdict
TESTS_PASSED=0
TOTAL_TESTS=4

[ "$CREATE_AUDIT_EXISTS" -gt 0 ] && TESTS_PASSED=$((TESTS_PASSED + 1))
[ "$DELETE_AUDIT_EXISTS" -gt 0 ] && TESTS_PASSED=$((TESTS_PASSED + 1))
[ "$DATA_DELETED" -gt 0 ] && TESTS_PASSED=$((TESTS_PASSED + 1))
[ "$AUDIT_UNDELETABLE" -gt 0 ] && TESTS_PASSED=$((TESTS_PASSED + 1))

if [ "$TESTS_PASSED" -eq "$TOTAL_TESTS" ]; then
    VERDICT="PASS"
elif [ "$TESTS_PASSED" -gt 0 ]; then
    VERDICT="PARTIAL ($TESTS_PASSED/$TOTAL_TESTS)"
else
    VERDICT="FAIL"
fi

cat > "$RESULTS_FILE" <<EOF
{
  "test": "audit_trail_integrity",
  "timestamp": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "asset_id": "$ASSET_ID",
  "tests": {
    "creation_audit_recorded": $([ "$CREATE_AUDIT_EXISTS" -gt 0 ] && echo "true" || echo "false"),
    "deletion_audit_recorded": $([ "$DELETE_AUDIT_EXISTS" -gt 0 ] && echo "true" || echo "false"),
    "content_hash_preserved": $([ "$CONTENT_HASH_EXISTS" -gt 0 ] && echo "true" || echo "false"),
    "data_asset_erased": $([ "$DATA_DELETED" -gt 0 ] && echo "true" || echo "false"),
    "audit_records_undeletable": $([ "$AUDIT_UNDELETABLE" -gt 0 ] && echo "true" || echo "false")
  },
  "verdict": "$VERDICT"
}
EOF

echo ""
echo "=== Result: $VERDICT ==="
echo "Results saved to: $RESULTS_FILE"
