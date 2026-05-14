#!/usr/bin/env bash
# Phase C1: A4 "Compromised DPO" adversary test.
#
# A4 assumes an attacker has stolen a DPO identity's signing key. The
# defense depends entirely on the endorsement policy of the channel:
#
#   - OR('OrgXMSP.admin')            -> defense COLLAPSES; single-org signed
#                                       deletion commits immediately.
#   - OutOf(2,'Org1MSP.member',...)  -> defense HOLDS; attacker can only
#                                       supply 1 signature, policy requires
#                                       2-of-3. Deletion rejected.
#
# Our 3-org testbed runs OutOf(2,...). We simulate scenario (a) by
# targeting a SINGLE peer's endorsement via --peerAddresses pointing at
# only one org's peer. Fabric's gateway/orderer checks the endorsement
# against the chaincode's committed signature policy at validation time.
#
# Output: benchmark-results/paper-attack-A4.csv

set -euo pipefail
cd "$(dirname "$0")"
source ./_env.sh

OUT="$REPO/benchmark-results/paper-attack-A4.csv"
mkdir -p "$REPO/benchmark-results"

echo "scenario,endorsement_policy,signing_orgs,deletion_outcome,reason" > "$OUT"

# This test focuses on endorsement policy, not rate limiting. Raise the
# rate limit to an unreachable value so the rate-limit path does not mask
# the endorsement-policy observation. Also set quorum=1 so that
# DeleteAssetErasure exercises executeDeletion inline.
echo "=== Configuring quorum=1, rate_limit=100000 for A4 endorsement experiment ==="
invoke_with_orgs "1 2" '{"function":"UpdateConfig","Args":["{\"resolution_strategy\":\"deny-overrides\",\"max_risk_score\":0.7,\"deletion_quorum\":1,\"rate_limit_per_minute\":100000}"]}' >/dev/null 2>&1 || true
sleep 2

# Pre-seed an asset the attacker wants to delete.
VICTIM_ASSET="a4-victim-$(date +%s)"
echo "=== Pre-seeding victim asset $VICTIM_ASSET (2-of-3 signed) ==="
invoke_with_orgs "1 2" "{\"function\":\"PutAsset\",\"Args\":[\"$VICTIM_ASSET\",\"pii\",\"{\\\"sensitive\\\":\\\"yes\\\"}\"]}" >/dev/null 2>&1
sleep 1

# --- Scenario A4a: Compromised DPO, attacker signs from SINGLE org ---
echo ""
echo "=== Scenario A4a: attacker has Org1 DPO creds; attempts single-org signed deletion ==="
res=$(invoke_with_orgs "1" "{\"function\":\"DeleteAssetErasure\",\"Args\":[\"$VICTIM_ASSET\",\"attacker's claim\"]}" 2>&1 || true)
echo "$res" | tail -2

if echo "$res" | grep -qi "ENDORSEMENT_POLICY_FAILURE\|endorsement policy failure"; then
    out_a="REJECTED"
    reason_a="ENDORSEMENT_POLICY_FAILURE: 1-of-3 signature below quorum-of-2 policy"
elif echo "$res" | grep -qi "committed with status (VALID)"; then
    out_a="ACCEPTED_BREACH"
    reason_a="attacker succeeded with single-org signature (defense collapsed)"
else
    out_a="UNKNOWN"
    reason_a=$(echo "$res" | tail -1 | head -c 120 | tr '\n' ' ')
fi
echo "A4a,\"OutOf(2,Org1MSP,Org2MSP,Org3MSP)\",\"1\",$out_a,\"$reason_a\"" >> "$OUT"

# --- Scenario A4b: same attacker, 2-of-3 signatures available ---
# Models a WORSE scenario: attacker has compromised 2 orgs (not just 1)
# and can now satisfy the quorum-of-2 policy. Defense collapses.
echo ""
echo "=== Scenario A4b: attacker compromised 2 orgs; attempts 2-of-3 signed deletion ==="
res=$(invoke_with_orgs "1 2" "{\"function\":\"DeleteAssetErasure\",\"Args\":[\"$VICTIM_ASSET\",\"attacker's claim\"]}" 2>&1 || true)
echo "$res" | tail -2

if echo "$res" | grep -qi "committed with status (VALID)\|invoke successful.*status:200"; then
    out_b="ACCEPTED_BREACH"
    reason_b="quorum satisfied by 2 compromised orgs; defense collapses"
elif echo "$res" | grep -qi "ENDORSEMENT_POLICY_FAILURE\|endorsement policy failure"; then
    out_b="REJECTED"
    reason_b="unexpected endorsement rejection"
elif echo "$res" | grep -qi "rate limit"; then
    out_b="RATE_LIMITED"
    reason_b="rate limiter fired (DoS defense; attacker could bypass over 5 min)"
elif echo "$res" | grep -qi "asset.*not found"; then
    out_b="ASSET_MISSING"
    reason_b="victim asset already deleted by prior sweep (concurrent run interference)"
else
    out_b="UNKNOWN"
    reason_b=$(echo "$res" | tail -1 | head -c 120 | tr '\n' ' ')
fi
echo "A4b,\"OutOf(2,Org1MSP,Org2MSP,Org3MSP)\",\"1+2\",$out_b,\"$reason_b\"" >> "$OUT"

# --- Scenario A4c: verify audit trail records the breach attempt ---
echo ""
echo "=== Scenario A4c: audit trail integrity after A4a/A4b ==="
audit_res=$(query_on_org 1 "{\"function\":\"QueryAuditByAsset\",\"Args\":[\"$VICTIM_ASSET\"]}" 2>&1 | tail -1)
if echo "$audit_res" | grep -qi "asset_created\|asset_deleted_erasure\|deletion_requested"; then
    out_c="AUDIT_INTACT"
    reason_c="audit records present for victim asset"
else
    out_c="AUDIT_MISSING"
    reason_c="no audit records found for victim asset"
fi
echo "A4c,\"(audit check)\",\"n/a\",$out_c,\"$reason_c\"" >> "$OUT"

echo ""
echo "=== A4 done; output $OUT ==="
cat "$OUT"
