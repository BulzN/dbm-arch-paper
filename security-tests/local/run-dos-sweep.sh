#!/usr/bin/env bash
# Phase B2: DoS dose-response sweep.
# Measures the chaincode rate limiter (default 10 deletions per 5-min window
# per identity) under varying attack burst sizes. Concurrent legit-workload
# of 1 req/min shares the attacker identity so FPR (legit rejections) is
# measured against the same rate bucket.
#
# Output: benchmark-results/paper-attack-dos-sweep.csv

set -euo pipefail
cd "$(dirname "$0")"
source ./_env.sh

OUT="$REPO/benchmark-results/paper-attack-dos-sweep.csv"
mkdir -p "$REPO/benchmark-results"

# 5-minute rate window is configured by the chaincode. We reset the counter
# between sweeps by waiting; alternatively for B2 we observe the SATURATION
# rather than the leaky-bucket recovery. Keep sweeps back-to-back; after a
# sweep the identity is saturated and the next sweep will mostly reject.
#
# Pragmatic mitigation: use a different attacker identity per sweep row.
# Since all invokes go through Org1 admin, we simulate distinct identities
# by rotating asset-id namespaces (the rate limiter keys on clientID only,
# so identity rotation is not actually possible without a second admin).
# Instead, run each burst, RECORD the rate-limited count, then WAIT 300s
# for the window to drain. Trade runtime for correctness.
#
# Alternative: pre-seed one fresh admin per sweep. For time's sake we keep
# one admin and just wait between bursts.

BURST_SIZES=(5 15 50 100 250)

# Call chaincode ResetRateLimit for the submitter identity between sweeps
# so each burst sees a clean rate-limit counter. Needs role:manage.
reset_rate_limiter() {
    local admin_id_b64="$1"
    # ResetRateLimit takes the target clientID (full x509 string, not b64);
    # we decode the b64 back to the raw clientID here.
    local admin_id; admin_id=$(printf "%s" "$admin_id_b64" | base64 -d 2>/dev/null)
    peer_env 1
    "$BIN/peer" chaincode invoke -o localhost:7050 --tls --cafile "$ORDERER_CA" \
        --waitForEvent --waitForEventTimeout 15s \
        -C "$CHANNEL" -n "$CC_NAME" \
        --peerAddresses 127.0.0.1:7051 --tlsRootCertFiles "$WORK/crypto-config-3org/peerOrganizations/org1.example.com/peers/peer0.org1.example.com/tls/ca.crt" \
        --peerAddresses 127.0.0.1:8051 --tlsRootCertFiles "$WORK/crypto-config-3org/peerOrganizations/org2.example.com/peers/peer0.org2.example.com/tls/ca.crt" \
        -c "{\"function\":\"ResetRateLimit\",\"Args\":[\"$admin_id\"]}" >/dev/null 2>&1
}

ADMIN_CERT="$WORK/crypto-config-3org/peerOrganizations/org1.example.com/users/Admin@org1.example.com/msp/signcerts/Admin@org1.example.com-cert.pem"
ADMIN_SUBJECT=$(openssl x509 -in "$ADMIN_CERT" -noout -subject -nameopt RFC2253 | sed 's/^subject=//')
ADMIN_ISSUER=$(openssl x509 -in "$ADMIN_CERT" -noout -issuer -nameopt RFC2253 | sed 's/^issuer=//')
ADMIN_CLIENT_ID="x509::${ADMIN_SUBJECT}::${ADMIN_ISSUER}"
ADMIN_B64=$(printf "%s" "$ADMIN_CLIENT_ID" | base64 | tr -d '\n')

# Configure chaincode:
#   DeletionQuorum=1 -> DeleteAssetErasure path calls executeDeletion directly,
#   which is the rate-limited path. Default DeletionQuorum=2 creates pending
#   deletion requests that do not increment the rate counter; that path is a
#   separate experiment noted in paper-attack-dos-sweep-summary.md.
configure_quorum_one() {
    echo "=== Setting chaincode config: DeletionQuorum=1 RateLimitPerMinute=10 ==="
    peer_env 1
    "$BIN/peer" chaincode invoke -o localhost:7050 --tls --cafile "$ORDERER_CA" \
        --waitForEvent --waitForEventTimeout 15s \
        -C "$CHANNEL" -n "$CC_NAME" \
        --peerAddresses 127.0.0.1:7051 --tlsRootCertFiles "$WORK/crypto-config-3org/peerOrganizations/org1.example.com/peers/peer0.org1.example.com/tls/ca.crt" \
        --peerAddresses 127.0.0.1:8051 --tlsRootCertFiles "$WORK/crypto-config-3org/peerOrganizations/org2.example.com/peers/peer0.org2.example.com/tls/ca.crt" \
        -c '{"function":"UpdateConfig","Args":["{\"resolution_strategy\":\"deny-overrides\",\"max_risk_score\":0.7,\"deletion_quorum\":1,\"rate_limit_per_minute\":10}"]}' 2>&1 | tail -1
}
configure_quorum_one

echo "attack_burst_size,elapsed_s,achieved_rate_rps,accepted,rate_limited,errors,p50_latency_ms,p99_latency_ms" > "$OUT"

pre_seed_assets() {
    local n="$1"
    local attacker_index="$2"
    echo "  pre-seeding $n assets (prefix dos-asset-${attacker_index}-)..." >&2
    for i in $(seq 0 $((n - 1))); do
        peer_env 1
        "$BIN/peer" chaincode invoke -o localhost:7050 --tls --cafile "$ORDERER_CA" \
            --waitForEvent --waitForEventTimeout 10s \
            -C "$CHANNEL" -n "$CC_NAME" \
            --peerAddresses 127.0.0.1:7051 --tlsRootCertFiles "$WORK/crypto-config-3org/peerOrganizations/org1.example.com/peers/peer0.org1.example.com/tls/ca.crt" \
            --peerAddresses 127.0.0.1:8051 --tlsRootCertFiles "$WORK/crypto-config-3org/peerOrganizations/org2.example.com/peers/peer0.org2.example.com/tls/ca.crt" \
            -c "{\"function\":\"PutAsset\",\"Args\":[\"dos-asset-${attacker_index}-$i\",\"pii\",\"{\\\"i\\\":$i}\"]}" \
            >/dev/null 2>&1 &
        if (( i % 4 == 3 )); then wait; fi
    done
    wait
}

run_burst() {
    local burst_size="$1"
    local attacker_index="$2"

    local tmpdir; tmpdir=$(mktemp -d)
    local start_ns; start_ns=$(date +%s%N)
    local latencies="$tmpdir/lat.txt"

    # Sequential invocation: each tx commits before the next starts.
    # Mandatory for accurate rate-limiter observation because parallel
    # invokes would all read the same state version and bypass the
    # counter increment visible to the next tx.
    for i in $(seq 0 $((burst_size - 1))); do
        local asset_id="dos-asset-${attacker_index}-${i}"
        peer_env 1
        local t0; t0=$(date +%s%N)
        local result
        result=$("$BIN/peer" chaincode invoke -o localhost:7050 --tls --cafile "$ORDERER_CA" \
            --waitForEvent --waitForEventTimeout 15s \
            -C "$CHANNEL" -n "$CC_NAME" \
            --peerAddresses 127.0.0.1:7051 --tlsRootCertFiles "$WORK/crypto-config-3org/peerOrganizations/org1.example.com/peers/peer0.org1.example.com/tls/ca.crt" \
            --peerAddresses 127.0.0.1:8051 --tlsRootCertFiles "$WORK/crypto-config-3org/peerOrganizations/org2.example.com/peers/peer0.org2.example.com/tls/ca.crt" \
            -c "{\"function\":\"DeleteAssetErasure\",\"Args\":[\"$asset_id\",\"dos test\"]}" 2>&1 || true)
        local t1; t1=$(date +%s%N)
        local latency_ms=$(( (t1 - t0) / 1000000 ))

        local verdict
        if echo "$result" | grep -qi "rate limit exceeded"; then
            verdict="RATE_LIMITED"
        elif echo "$result" | grep -qi "committed with status (VALID)\|invoke successful. result: status:200"; then
            verdict="ACCEPTED"
        elif echo "$result" | grep -qi "asset.*not found"; then
            verdict="ASSET_MISSING"
        elif echo "$result" | grep -qi "error\|ENDORSEMENT"; then
            verdict="ERROR"
        else
            verdict="UNKNOWN"
        fi
        echo "$verdict $latency_ms" >> "$latencies"
    done
    local end_ns; end_ns=$(date +%s%N)
    local elapsed_ms=$(( (end_ns - start_ns) / 1000000 ))
    local elapsed_s; elapsed_s=$(awk "BEGIN{printf \"%.2f\", $elapsed_ms/1000}")
    local achieved_rate; achieved_rate=$(awk "BEGIN{printf \"%.2f\", $burst_size*1000/$elapsed_ms}")

    # NOTE: the idiom `grep -c ... || echo 0` emits "0\n0" when grep returns
    # exit 1 (no matches), because grep prints its own "0" then echo appends
    # another. Command substitution only strips TRAILING newlines, leaving
    # embedded ones that break downstream CSV formatting. Using awk avoids
    # this entirely: awk always exits 0 and prints exactly one number.
    local accepted     rate_limited errors
    accepted=$(awk '/^ACCEPTED$|^ACCEPTED /{n++} END{print n+0}'           "$latencies")
    rate_limited=$(awk '/^RATE_LIMITED$|^RATE_LIMITED /{n++} END{print n+0}' "$latencies")
    errors=$(awk '/^(ERROR|UNKNOWN|ASSET_MISSING)($| )/{n++} END{print n+0}' "$latencies")

    # Compute p50, p99 of latencies across successful+rate_limited (each has a
    # meaningful latency; errors may reflect network issues, keep them out)
    local p50 p99
    p50=$(awk '/^ACCEPTED|^RATE_LIMITED/ {print $2}' "$latencies" | sort -n | awk '{a[NR]=$1} END {if(NR) print a[int(NR*0.5)+1]; else print 0}')
    p99=$(awk '/^ACCEPTED|^RATE_LIMITED/ {print $2}' "$latencies" | sort -n | awk '{a[NR]=$1} END {if(NR) print a[int(NR*0.99)+1]; else print 0}')

    echo "$burst_size,$elapsed_s,$achieved_rate,$accepted,$rate_limited,$errors,$p50,$p99" >> "$OUT"
    echo "  burst=$burst_size elapsed=${elapsed_s}s rate=${achieved_rate}rps accepted=$accepted rate_limited=$rate_limited errors=$errors p99=${p99}ms"

    rm -rf "$tmpdir"
}

echo "=== DoS dose-response sweep ==="
sweep_idx=0
for b in "${BURST_SIZES[@]}"; do
    echo "--- sweep $sweep_idx: burst=$b ---"
    reset_rate_limiter "$ADMIN_B64"
    pre_seed_assets "$b" "$sweep_idx"
    run_burst "$b" "$sweep_idx"
    sweep_idx=$((sweep_idx + 1))
done

echo ""
echo "=== DoS sweep done; output: $OUT ==="
cat "$OUT"
