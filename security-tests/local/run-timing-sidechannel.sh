#!/usr/bin/env bash
# Phase D: Timing side channel bench.
# Tests whether DeleteAssetErasure latency leaks whether the target
# asset exists. 500 existing + 500 nonexistent asset IDs, interleaved
# randomly, latencies recorded to CSV. Separate Python step runs
# Mann-Whitney U test for statistical significance.
#
# Output:
#   benchmark-results/paper-timing-sidechannel.csv
#   benchmark-results/paper-timing-sidechannel-summary.md

set -euo pipefail
cd "$(dirname "$0")"
source ./_env.sh

OUT="$REPO/benchmark-results/paper-timing-sidechannel.csv"
SUMMARY="$REPO/benchmark-results/paper-timing-sidechannel-summary.md"
mkdir -p "$REPO/benchmark-results"

N_EACH=200  # existing + nonexistent target counts (reduced from plan 500 for runtime)

# Set quorum=1 + high rate limit so checkRateLimit does not mask the signal.
echo "=== Configuring quorum=1, rate_limit=1000000 for timing experiment ==="
invoke_with_orgs "1 2" '{"function":"UpdateConfig","Args":["{\"resolution_strategy\":\"deny-overrides\",\"max_risk_score\":0.7,\"deletion_quorum\":1,\"rate_limit_per_minute\":1000000}"]}' >/dev/null 2>&1 || true
sleep 2

# Pre-seed $N_EACH existing assets: ts-exist-0..(N_EACH-1)
echo "=== Pre-seeding $N_EACH target assets ==="
for i in $(seq 0 $((N_EACH - 1))); do
    peer_env 1
    "$BIN/peer" chaincode invoke -o localhost:7050 --tls --cafile "$ORDERER_CA" \
        -C "$CHANNEL" -n "$CC_NAME" \
        --peerAddresses 127.0.0.1:7051 --tlsRootCertFiles "$WORK/crypto-config-3org/peerOrganizations/org1.example.com/peers/peer0.org1.example.com/tls/ca.crt" \
        --peerAddresses 127.0.0.1:8051 --tlsRootCertFiles "$WORK/crypto-config-3org/peerOrganizations/org2.example.com/peers/peer0.org2.example.com/tls/ca.crt" \
        -c "{\"function\":\"PutAsset\",\"Args\":[\"ts-exist-$i\",\"pii\",\"{\\\"i\\\":$i}\"]}" >/dev/null 2>&1 &
    if (( i % 4 == 3 )); then wait; fi
done
wait

# Build interleaved target list: alternating exist/nonexist with random permutation.
TARGETS_FILE=$(mktemp)
python3 -c "
import random
random.seed(1)
N = $N_EACH
targets = [('exists', f'ts-exist-{i}') for i in range(N)] + \
          [('nonexistent', f'ts-noexist-{i}') for i in range(N)]
random.shuffle(targets)
for kind, tid in targets:
    print(f'{kind} {tid}')
" > "$TARGETS_FILE"

echo "=== Measuring latency of ${N_EACH}+${N_EACH}=$((N_EACH*2)) DeleteAssetErasure probes ==="
echo "kind,target,latency_ms,outcome" > "$OUT"

COUNT=0
while IFS=' ' read -r kind target; do
    COUNT=$((COUNT + 1))
    peer_env 1
    t0=$(date +%s%N)
    res=$("$BIN/peer" chaincode invoke -o localhost:7050 --tls --cafile "$ORDERER_CA" \
        --waitForEvent --waitForEventTimeout 15s \
        -C "$CHANNEL" -n "$CC_NAME" \
        --peerAddresses 127.0.0.1:7051 --tlsRootCertFiles "$WORK/crypto-config-3org/peerOrganizations/org1.example.com/peers/peer0.org1.example.com/tls/ca.crt" \
        --peerAddresses 127.0.0.1:8051 --tlsRootCertFiles "$WORK/crypto-config-3org/peerOrganizations/org2.example.com/peers/peer0.org2.example.com/tls/ca.crt" \
        -c "{\"function\":\"DeleteAssetErasure\",\"Args\":[\"$target\",\"timing probe\"]}" 2>&1 || true)
    t1=$(date +%s%N)
    latency_ms=$(( (t1 - t0) / 1000000 ))

    if echo "$res" | grep -qi "committed with status (VALID)\|status:200"; then
        outcome="ACCEPTED"
    elif echo "$res" | grep -qi "asset.*not found"; then
        outcome="REJECTED_NOT_FOUND"
    elif echo "$res" | grep -qi "rate limit"; then
        outcome="RATE_LIMITED"
    else
        outcome="OTHER"
    fi
    echo "$kind,$target,$latency_ms,$outcome" >> "$OUT"
    if (( COUNT % 100 == 0 )); then
        echo "  probed $COUNT/$((N_EACH*2))"
    fi
done < "$TARGETS_FILE"

rm -f "$TARGETS_FILE"

# Mann-Whitney U analysis
echo ""
echo "=== Running Mann-Whitney U test ==="
python3 <<PY > "$SUMMARY"
import csv, statistics
from pathlib import Path

try:
    from scipy.stats import mannwhitneyu
    HAVE_SCIPY = True
except Exception:
    HAVE_SCIPY = False

p = "$OUT"
exist_lat, noexist_lat = [], []
with open(p) as f:
    for row in csv.DictReader(f):
        lat = int(row['latency_ms'])
        if row['kind'] == 'exists':
            exist_lat.append(lat)
        else:
            noexist_lat.append(lat)

def stats(xs):
    xs = sorted(xs)
    n = len(xs)
    return {
        'n': n,
        'min': xs[0] if xs else 0,
        'p50': xs[n//2] if xs else 0,
        'p95': xs[int(n*0.95)] if xs else 0,
        'p99': xs[int(n*0.99)] if xs else 0,
        'max': xs[-1] if xs else 0,
        'mean': statistics.mean(xs) if xs else 0,
        'stdev': statistics.stdev(xs) if n > 1 else 0,
    }

sE = stats(exist_lat); sN = stats(noexist_lat)
out = []
out.append("# Timing side-channel analysis")
out.append("")
out.append(f"## Sample sizes")
out.append(f"- existing-asset probes: n = {sE['n']}")
out.append(f"- nonexistent-asset probes: n = {sN['n']}")
out.append("")
out.append("## Latency summary (ms)")
out.append(f"| group | n | min | p50 | p95 | p99 | max | mean | stdev |")
out.append(f"|---|---|---|---|---|---|---|---|---|")
out.append(f"| exists | {sE['n']} | {sE['min']} | {sE['p50']} | {sE['p95']} | {sE['p99']} | {sE['max']} | {sE['mean']:.2f} | {sE['stdev']:.2f} |")
out.append(f"| nonexistent | {sN['n']} | {sN['min']} | {sN['p50']} | {sN['p95']} | {sN['p99']} | {sN['max']} | {sN['mean']:.2f} | {sN['stdev']:.2f} |")
out.append("")

if HAVE_SCIPY:
    try:
        u_stat, p_val = mannwhitneyu(exist_lat, noexist_lat, alternative='two-sided')
        # Effect size (rank-biserial correlation): r = 1 - (2U) / (n1 * n2)
        r = 1 - (2 * u_stat) / (sE['n'] * sN['n'])
        out.append("## Mann-Whitney U test")
        out.append("")
        out.append(f"- U statistic: {u_stat:.2f}")
        out.append(f"- p-value (two-sided): {p_val:.4g}")
        out.append(f"- rank-biserial effect size: {r:.4f}")
        out.append("")
        if p_val < 0.05:
            out.append(f"**Result:** p < 0.05; latencies are STATISTICALLY DISTINGUISHABLE.")
            out.append(f"This is a measurable timing side channel of magnitude ~{abs(sE['mean']-sN['mean']):.1f} ms.")
            out.append("Mitigation: add constant-time existence check in DeleteAssetErasure that reads state and does identical work whether or not the asset exists.")
        else:
            out.append(f"**Result:** p >= 0.05; no statistically significant latency difference at n={sE['n']}+{sN['n']}.")
            out.append("Conclusion: no detectable timing side channel at this sample size.")
    except Exception as e:
        out.append(f"## Mann-Whitney U test FAILED: {e}")
else:
    # Simple non-parametric fallback: compare median and report absolute gap.
    gap = abs(sE['mean'] - sN['mean'])
    out.append("## Mann-Whitney U test")
    out.append("")
    out.append("scipy not available; reporting descriptive comparison only.")
    out.append(f"- mean latency gap: {gap:.2f} ms")
    out.append(f"- mean exists: {sE['mean']:.2f} ms ± {sE['stdev']:.2f}")
    out.append(f"- mean nonexistent: {sN['mean']:.2f} ms ± {sN['stdev']:.2f}")
    if gap < max(sE['stdev'], sN['stdev']):
        out.append("**Heuristic result:** gap is within one stdev; no strong side-channel signal.")
    else:
        out.append(f"**Heuristic result:** gap ({gap:.2f} ms) exceeds both stdevs; possible signal, install scipy for formal test.")

print("\n".join(out))
PY

cat "$SUMMARY"
echo ""
echo "=== Timing side-channel bench done ==="
echo "  raw: $OUT"
echo "  summary: $SUMMARY"
