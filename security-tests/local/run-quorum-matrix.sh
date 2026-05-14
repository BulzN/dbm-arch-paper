#!/usr/bin/env bash
# Phase B3: Quorum matrix sweep on 3-org testbed.
# Validates that OutOf(2,'Org1MSP.member','Org2MSP.member','Org3MSP.member')
# rejects 1-of-3 approvals (below quorum) and accepts 2-of-3 / 3-of-3.
# For each (signing-org-set, endorsement-policy) combination, attempts
# a PutAsset and reports whether it committed.
#
# Output: benchmark-results/paper-attack-quorum-matrix.csv

set -euo pipefail
cd "$(dirname "$0")"
source ./_env.sh

OUT="$REPO/benchmark-results/paper-attack-quorum-matrix.csv"
mkdir -p "$REPO/benchmark-results"

echo "quorum_N,signing_orgs,compromised_f,deletion_succeeded,reason" > "$OUT"

# Current chaincode signature policy is OutOf(2,'Org1MSP.member',...).
# We cannot change the signature policy without redeploying the chaincode,
# so we run the current policy (N=2 quorum required) and vary which orgs
# sign each invoke. Under OutOf(2,...), f compromised orgs can only supply
# f signatures. If |signing_orgs| = f, the invoke fails the quorum check.
run_case() {
    local N="$1"
    local signing_orgs="$2"
    local f="$3"  # reported compromised count

    local result
    result=$(invoke_with_orgs "$signing_orgs" '{"function":"PutAsset","Args":["quorum-test-'"$(date +%N)"'","pii","{\"t\":1}"]}' 2>&1 || true)

    local success reason
    local n_sigs; n_sigs=$(echo "$signing_orgs" | wc -w | tr -d ' ')
    if echo "$result" | grep -qi "status:200\|committed with status (VALID)"; then
        success="true"
        reason="committed with $n_sigs-of-3 endorsement signatures (>= quorum $N)"
    elif echo "$result" | grep -qi "ENDORSEMENT_POLICY_FAILURE\|endorsement policy failure\|SIGNATURE_SET_DID_NOT_SATISFY_POLICY"; then
        success="false"
        reason="ENDORSEMENT_POLICY_FAILURE: $n_sigs-of-3 signatures below quorum $N"
    elif echo "$result" | grep -qi "insufficient"; then
        success="false"
        reason="insufficient endorsements"
    elif echo "$result" | grep -qi "permission denied\|lacks\|unauthorised\|unauthorized"; then
        success="false"
        reason="RBAC rejection (submitter identity not authorized)"
    else
        success="false"
        reason="other: $(echo "$result" | tail -1 | head -c 80 | tr '\n' ' ')"
    fi

    local signing_csv; signing_csv=$(echo "$signing_orgs" | tr ' ' '+')
    echo "$N,\"$signing_csv\",$f,$success,\"$reason\"" >> "$OUT"
    echo "  N=$N orgs=[$signing_orgs] f=$f => success=$success ($reason)"
}

echo "=== Quorum matrix sweep (current policy: OutOf(2,Org1MSP,Org2MSP,Org3MSP)) ==="

# f = number of orgs the attacker has compromised. We simulate each level
# by having that many orgs sign.  If |signatures| >= 2, invoke succeeds;
# otherwise it should fail.
#
# N=2 (current committed policy) with f in {1, 2, 3} signers:
run_case 2 "1"     1  # 1-of-3 -> should fail
run_case 2 "2"     1  # 1-of-3 (different org) -> fail
run_case 2 "3"     1  # 1-of-3 (different org) -> fail
run_case 2 "1 2"   2  # 2-of-3 -> succeed
run_case 2 "1 3"   2  # 2-of-3 -> succeed
run_case 2 "2 3"   2  # 2-of-3 -> succeed
run_case 2 "1 2 3" 3  # 3-of-3 -> succeed

echo ""
echo "=== Quorum matrix done; output: $OUT ==="
cat "$OUT"
