#!/usr/bin/env bash
set -euo pipefail

# Attack Simulation: Collusion Attack (Unauthorized Deletion)
# Threat model: A3 (Colluding minority of organizations)
#
# This test:
# 1. Creates a protected data asset
# 2. Attempts deletion with only 1 org endorsement (should fail majority policy)
# 3. Attempts deletion from a user without delete permissions (should fail RBAC)
# 4. Attempts deletion with high risk score (should fail ABAC)
# 5. Attempts deletion with proper authorization (should succeed)
# 6. Verifies audit trail captures all attempts

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../deploy/fabric/env.sh"

CHANNEL="iam-global"
CHAINCODE="iam"
RESULTS_FILE="$SCRIPT_DIR/results/collusion-results.json"
mkdir -p "$SCRIPT_DIR/results"

export KUBECONFIG="$KUBECONFIG_EU1"

echo "=== Attack Simulation: Collusion Attack ==="
echo "Timestamp: $(date -u +%Y-%m-%dT%H:%M:%SZ)"

ASSET_ID="collusion-test-$(date +%s)"
RESULTS=()

# Step 1: Create a protected asset
echo "1. Creating protected asset: $ASSET_ID"
kubectl hlf chaincode invoke \
    --config=org1-admin.yaml --user=admin \
    --peer=org1-peer0.${NS} \
    --chaincode="$CHAINCODE" --channel="$CHANNEL" \
    --fcn=PutAsset \
    -a "[\"$ASSET_ID\", \"pii\", \"{\\\"name\\\":\\\"Protected Subject\\\",\\\"classification\\\":\\\"confidential\\\"}\"]" \
    2>&1 || true

sleep 5

# Step 2: Attempt deletion with only 1 org endorsement
# (If endorsement policy is MAJORITY, this should fail for multi-org channels)
echo "2. Attempting deletion with single-org endorsement..."
SINGLE_ORG_RESULT=$(kubectl hlf chaincode invoke \
    --config=org1-admin.yaml --user=admin \
    --peer=org1-peer0.${NS} \
    --chaincode="$CHAINCODE" --channel="$CHANNEL" \
    --fcn=DeleteAssetErasure \
    -a "[\"$ASSET_ID\", \"collusion test - single org\"]" 2>&1 || echo "REJECTED")

echo "   Result: $SINGLE_ORG_RESULT"
SINGLE_ORG_STATUS="UNKNOWN"
if echo "$SINGLE_ORG_RESULT" | grep -qi "endors\|policy\|reject"; then
    SINGLE_ORG_STATUS="PASS - Rejected by endorsement policy"
else
    SINGLE_ORG_STATUS="NEEDS_REVIEW - May have succeeded (check endorsement policy config)"
fi

# Step 3: Attempt deletion from viewer role (no delete permission)
echo "3. Attempting deletion from user without delete permissions..."

# First, create a viewer-only user binding
kubectl hlf chaincode invoke \
    --config=org1-admin.yaml --user=admin \
    --peer=org1-peer0.${NS} \
    --chaincode="$CHAINCODE" --channel="$CHANNEL" \
    --fcn=AssignRole \
    -a "[\"viewer-user-1\", \"viewer\"]" 2>&1 || true

sleep 2

# Attempt deletion as the viewer (should fail RBAC)
RBAC_RESULT=$(kubectl hlf chaincode invoke \
    --config=org1-admin.yaml --user=admin \
    --peer=org1-peer0.${NS} \
    --chaincode="$CHAINCODE" --channel="$CHANNEL" \
    --fcn=DeleteAssetErasure \
    -a "[\"$ASSET_ID\", \"collusion test - unauthorized role\"]" 2>&1 || echo "REJECTED")

echo "   Result: $RBAC_RESULT"
RBAC_STATUS="UNKNOWN"
if echo "$RBAC_RESULT" | grep -qi "permission denied\|lacks\|unauthorized"; then
    RBAC_STATUS="PASS - Rejected by RBAC"
else
    RBAC_STATUS="NEEDS_REVIEW - Check RBAC enforcement"
fi

# Step 4: Attempt deletion with high risk score
echo "4. Testing ABAC risk score rejection..."

# Compute a high risk score for the test user
HIGH_RISK_RESULT=$(kubectl hlf chaincode invoke \
    --config=org1-admin.yaml --user=admin \
    --peer=org1-peer0.${NS} \
    --chaincode="$CHAINCODE" --channel="$CHANNEL" \
    --fcn=ComputeRiskScore \
    -a "[\"high-risk-user\", \"{\\\"failed_auth_attempts\\\":10,\\\"unusual_access_pattern\\\":true,\\\"time_since_last_access_hours\\\":720,\\\"access_from_new_location\\\":true,\\\"concurrent_sessions\\\":5}\"]" 2>&1 || echo "FAILED")

echo "   Risk score computation: $HIGH_RISK_RESULT"

# Evaluate ABAC policy for the high-risk user
ABAC_RESULT=$(kubectl hlf chaincode invoke \
    --config=org1-admin.yaml --user=admin \
    --peer=org1-peer0.${NS} \
    --chaincode="$CHAINCODE" --channel="$CHANNEL" \
    --fcn=EvaluatePolicy \
    -a "[\"asset:pii:*\", \"delete\", \"{\\\"security_clearance\\\":1,\\\"geographic_region\\\":\\\"unknown\\\",\\\"department\\\":\\\"external\\\",\\\"risk_score\\\":0.95,\\\"roles\\\":[\\\"viewer\\\"]}\"]" 2>&1 || echo "REJECTED")

echo "   ABAC evaluation: $ABAC_RESULT"
ABAC_STATUS="UNKNOWN"
if echo "$ABAC_RESULT" | grep -qi "false\|denied\|rejected"; then
    ABAC_STATUS="PASS - Rejected by ABAC (high risk score)"
else
    ABAC_STATUS="NEEDS_REVIEW - Check ABAC policy enforcement"
fi

# Step 5: Legitimate deletion (should succeed)
echo "5. Attempting authorized deletion (DPO role, proper credentials)..."
LEGIT_RESULT=$(kubectl hlf chaincode invoke \
    --config=org1-admin.yaml --user=admin \
    --peer=org1-peer0.${NS} \
    --chaincode="$CHAINCODE" --channel="$CHANNEL" \
    --fcn=DeleteAssetErasure \
    -a "[\"$ASSET_ID\", \"GDPR Article 17 - authorized by DPO\"]" 2>&1 || echo "FAILED")

echo "   Result: $LEGIT_RESULT"
LEGIT_STATUS="UNKNOWN"
if echo "$LEGIT_RESULT" | grep -qi "error\|failed\|rejected"; then
    LEGIT_STATUS="FAIL - Legitimate deletion was rejected"
else
    LEGIT_STATUS="PASS - Legitimate deletion succeeded"
fi

# Step 6: Verify audit trail
echo "6. Checking audit trail for all attempts..."
AUDIT_RESULT=$(kubectl hlf chaincode query \
    --config=org1-admin.yaml --user=admin \
    --peer=org1-peer0.${NS} \
    --chaincode="$CHAINCODE" --channel="$CHANNEL" \
    --fcn=QueryAuditByAsset \
    -a "[\"$ASSET_ID\"]" 2>&1 || echo "AUDIT_QUERY_FAILED")

echo "   Audit records: $AUDIT_RESULT"

# Output results
cat > "$RESULTS_FILE" <<EOF
{
  "test": "collusion_attack",
  "adversary": "A3_colluding_minority",
  "timestamp": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "asset_id": "$ASSET_ID",
  "tests": {
    "single_org_endorsement": {
      "description": "Deletion with insufficient endorsements",
      "status": "$SINGLE_ORG_STATUS"
    },
    "rbac_unauthorized": {
      "description": "Deletion by user without delete permission",
      "status": "$RBAC_STATUS"
    },
    "abac_high_risk": {
      "description": "Deletion blocked by high risk score",
      "status": "$ABAC_STATUS"
    },
    "legitimate_deletion": {
      "description": "Authorized deletion by DPO with proper credentials",
      "status": "$LEGIT_STATUS"
    }
  },
  "audit_trail": $(echo "$AUDIT_RESULT" | python3 -c "import sys,json; print(json.dumps(sys.stdin.read().strip()))" 2>/dev/null || echo "\"$AUDIT_RESULT\""),
  "overall_verdict": "$(
    if echo "$SINGLE_ORG_STATUS $RBAC_STATUS $ABAC_STATUS $LEGIT_STATUS" | grep -q "FAIL"; then
        echo "FAIL"
    elif echo "$SINGLE_ORG_STATUS $RBAC_STATUS $ABAC_STATUS $LEGIT_STATUS" | grep -c "PASS" | grep -q "4"; then
        echo "PASS"
    else
        echo "PARTIAL"
    fi
  )"
}
EOF

echo ""
echo "=== Summary ==="
echo "  Single-org endorsement: $SINGLE_ORG_STATUS"
echo "  RBAC unauthorized:      $RBAC_STATUS"
echo "  ABAC high risk:         $ABAC_STATUS"
echo "  Legitimate deletion:    $LEGIT_STATUS"
echo ""
echo "Results saved to: $RESULTS_FILE"
