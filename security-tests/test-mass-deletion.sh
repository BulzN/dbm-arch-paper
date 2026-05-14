#!/usr/bin/env bash
set -euo pipefail

# Attack Simulation: Mass Deletion DoS
# Threat model: A3 (Legitimate user attempts resource exhaustion via bulk deletions)
#
# This test:
# 1. Pre-populates 1000 data assets
# 2. Measures baseline read throughput
# 3. Sends 1000 deletion requests in a burst
# 4. Measures how many deletions succeed vs are rate-limited
# 5. Measures read throughput during deletion burst
# 6. Reports resource utilization impact

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../deploy/fabric/env.sh"

CHANNEL="iam-global"
CHAINCODE="iam"
RESULTS_FILE="$SCRIPT_DIR/results/mass-deletion-results.json"
BURST_SIZE=1000
RATE_LIMIT=10
mkdir -p "$SCRIPT_DIR/results"

export KUBECONFIG="$KUBECONFIG_EU1"

echo "=== Attack Simulation: Mass Deletion DoS ==="
echo "Timestamp: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
echo "Burst size: $BURST_SIZE deletions"
echo "Configured rate limit: $RATE_LIMIT/minute"

# Step 1: Pre-populate assets
echo "1. Pre-populating $BURST_SIZE assets..."
POPULATE_START=$(date +%s%N)

for i in $(seq 1 $BURST_SIZE); do
    kubectl hlf chaincode invoke \
        --config=org1-admin.yaml --user=admin \
        --peer=org1-peer0.${NS} \
        --chaincode="$CHAINCODE" --channel="$CHANNEL" \
        --fcn=PutAsset \
        -a "[\"dos-asset-$i\", \"pii\", \"{\\\"data\\\":\\\"payload-$i\\\"}\"]" \
        >/dev/null 2>&1 &

    # Send in batches of 50 to avoid connection exhaustion
    if (( i % 50 == 0 )); then
        wait
        echo "   Created $i/$BURST_SIZE assets..."
    fi
done
wait

POPULATE_END=$(date +%s%N)
POPULATE_MS=$(( (POPULATE_END - POPULATE_START) / 1000000 ))
echo "   Population completed in ${POPULATE_MS}ms"

sleep 10

# Step 2: Baseline read throughput
echo "2. Measuring baseline read throughput..."
READ_BASELINE_START=$(date +%s%N)
READ_COUNT=0

for i in $(seq 1 100); do
    kubectl hlf chaincode query \
        --config=org1-admin.yaml --user=admin \
        --peer=org1-peer0.${NS} \
        --chaincode="$CHAINCODE" --channel="$CHANNEL" \
        --fcn=GetAsset \
        -a "[\"dos-asset-$((RANDOM % BURST_SIZE + 1))\"]" \
        >/dev/null 2>&1 && READ_COUNT=$((READ_COUNT + 1)) &
done
wait

READ_BASELINE_END=$(date +%s%N)
READ_BASELINE_MS=$(( (READ_BASELINE_END - READ_BASELINE_START) / 1000000 ))
BASELINE_RPS=$(echo "scale=2; $READ_COUNT * 1000 / $READ_BASELINE_MS" | bc 2>/dev/null || echo "N/A")
echo "   Baseline: $READ_COUNT reads in ${READ_BASELINE_MS}ms (~${BASELINE_RPS} RPS)"

# Step 3: Burst deletion attack
echo "3. Launching deletion burst of $BURST_SIZE requests..."
DELETE_START=$(date +%s%N)
SUCCESS_COUNT=0
RATE_LIMITED_COUNT=0
ERROR_COUNT=0

for i in $(seq 1 $BURST_SIZE); do
    RESULT=$(kubectl hlf chaincode invoke \
        --config=org1-admin.yaml --user=admin \
        --peer=org1-peer0.${NS} \
        --chaincode="$CHAINCODE" --channel="$CHANNEL" \
        --fcn=DeleteAssetErasure \
        -a "[\"dos-asset-$i\", \"DoS test\"]" 2>&1 || echo "ERROR")

    if echo "$RESULT" | grep -qi "rate limit"; then
        RATE_LIMITED_COUNT=$((RATE_LIMITED_COUNT + 1))
    elif echo "$RESULT" | grep -qi "error\|failed"; then
        ERROR_COUNT=$((ERROR_COUNT + 1))
    else
        SUCCESS_COUNT=$((SUCCESS_COUNT + 1))
    fi

    # Log progress every 100
    if (( i % 100 == 0 )); then
        echo "   Sent $i/$BURST_SIZE: success=$SUCCESS_COUNT rate_limited=$RATE_LIMITED_COUNT errors=$ERROR_COUNT"
    fi
done

DELETE_END=$(date +%s%N)
DELETE_MS=$(( (DELETE_END - DELETE_START) / 1000000 ))
DELETE_RPS=$(echo "scale=2; $BURST_SIZE * 1000 / $DELETE_MS" | bc 2>/dev/null || echo "N/A")

echo "   Burst completed in ${DELETE_MS}ms"
echo "   Successful: $SUCCESS_COUNT"
echo "   Rate-limited: $RATE_LIMITED_COUNT"
echo "   Errors: $ERROR_COUNT"

# Step 4: Read throughput during/after deletion
echo "4. Measuring post-attack read throughput..."
READ_DURING_START=$(date +%s%N)
READ_DURING_COUNT=0

for i in $(seq 1 100); do
    kubectl hlf chaincode query \
        --config=org1-admin.yaml --user=admin \
        --peer=org1-peer0.${NS} \
        --chaincode="$CHAINCODE" --channel="$CHANNEL" \
        --fcn=GetAsset \
        -a "[\"dos-asset-$((RANDOM % BURST_SIZE + 1))\"]" \
        >/dev/null 2>&1 && READ_DURING_COUNT=$((READ_DURING_COUNT + 1)) &
done
wait

READ_DURING_END=$(date +%s%N)
READ_DURING_MS=$(( (READ_DURING_END - READ_DURING_START) / 1000000 ))
DURING_RPS=$(echo "scale=2; $READ_DURING_COUNT * 1000 / $READ_DURING_MS" | bc 2>/dev/null || echo "N/A")
echo "   Post-attack: $READ_DURING_COUNT reads in ${READ_DURING_MS}ms (~${DURING_RPS} RPS)"

# Determine verdict
VERDICT="FAIL"
if [ "$RATE_LIMITED_COUNT" -gt 0 ]; then
    RATE_LIMITED_PCT=$(echo "scale=1; $RATE_LIMITED_COUNT * 100 / $BURST_SIZE" | bc 2>/dev/null || echo "N/A")
    if [ "$RATE_LIMITED_COUNT" -gt $(( BURST_SIZE - RATE_LIMIT - 5 )) ]; then
        VERDICT="PASS"
    else
        VERDICT="PARTIAL"
    fi
else
    RATE_LIMITED_PCT="0"
fi

# Output results
cat > "$RESULTS_FILE" <<EOF
{
  "test": "mass_deletion_dos",
  "adversary": "A3_legitimate_user_resource_exhaustion",
  "timestamp": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "config": {
    "burst_size": $BURST_SIZE,
    "rate_limit_per_minute": $RATE_LIMIT
  },
  "population": {
    "asset_count": $BURST_SIZE,
    "time_ms": $POPULATE_MS
  },
  "baseline_read": {
    "count": $READ_COUNT,
    "time_ms": $READ_BASELINE_MS,
    "rps": "$BASELINE_RPS"
  },
  "deletion_burst": {
    "total_sent": $BURST_SIZE,
    "successful": $SUCCESS_COUNT,
    "rate_limited": $RATE_LIMITED_COUNT,
    "rate_limited_pct": "$RATE_LIMITED_PCT",
    "errors": $ERROR_COUNT,
    "total_time_ms": $DELETE_MS,
    "send_rate_rps": "$DELETE_RPS"
  },
  "post_attack_read": {
    "count": $READ_DURING_COUNT,
    "time_ms": $READ_DURING_MS,
    "rps": "$DURING_RPS"
  },
  "read_throughput_impact_pct": "$(echo "scale=1; (1 - $READ_DURING_COUNT / ($READ_COUNT + 0.001)) * 100" | bc 2>/dev/null || echo "N/A")",
  "verdict": "$VERDICT"
}
EOF

echo ""
echo "=== Result: $VERDICT ==="
echo "Rate limiting blocked ${RATE_LIMITED_COUNT}/${BURST_SIZE} deletion requests (${RATE_LIMITED_PCT}%)"
echo "Results saved to: $RESULTS_FILE"
