#!/usr/bin/env bash
set -euo pipefail

# Execute the full Caliper benchmark suite
# Requires: npx caliper, network deployed and running
# Reference: https://hyperledger.github.io/caliper/

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RESULTS_DIR="$SCRIPT_DIR/../benchmark-results/$(date +%Y%m%d-%H%M%S)"
mkdir -p "$RESULTS_DIR"

NETWORK_CONFIG="$SCRIPT_DIR/networkConfig.yaml"

BENCHMARKS=(
    "putAsset"
    "getAsset"
    "deleteAsset"
    "batchWrite"
    "iamWorkflows"
    "crossRegionLatency"
    "scalability"
)

echo "=== DBM-Fabric IAM Benchmark Suite ==="
echo "Timestamp: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
echo "Results directory: $RESULTS_DIR"
echo ""

# Run each benchmark
for bench in "${BENCHMARKS[@]}"; do
    echo "============================================="
    echo "  Running benchmark: $bench"
    echo "============================================="

    BENCH_FILE="$SCRIPT_DIR/benchmarks/${bench}.yaml"
    REPORT_FILE="$RESULTS_DIR/${bench}-report.html"
    METRICS_FILE="$RESULTS_DIR/${bench}-metrics.json"

    if [ ! -f "$BENCH_FILE" ]; then
        echo "  WARNING: Benchmark file not found: $BENCH_FILE"
        continue
    fi

    npx caliper launch manager \
        --caliper-workspace "$SCRIPT_DIR" \
        --caliper-networkconfig "$NETWORK_CONFIG" \
        --caliper-benchconfig "$BENCH_FILE" \
        --caliper-report-path "$REPORT_FILE" \
        --caliper-flow-only-test \
        2>&1 | tee "$RESULTS_DIR/${bench}-output.log"

    echo "  Report: $REPORT_FILE"
    echo ""
done

# Generate summary
echo "============================================="
echo "  Generating summary..."
echo "============================================="

cat > "$RESULTS_DIR/summary.md" <<'SUMMARY_HEADER'
# DBM-Fabric IAM Benchmark Results

## Test Environment
- **Infrastructure**: 3 GKE clusters (fabric-eu1: europe-west1, fabric-eu2: europe-north1, fabric-us1: us-east1)
- **Nodes**: 7 GKE nodes (3x eu1 + 2x eu2 + 2x us1, e2-standard-4, 50GB SSD)
- **Fabric**: 20 organizations, 9 Raft orderers, 20 peers, 20 CAs
- **Channels**: iam-global (all 20), iam-eu (14), iam-us (6), iam-single (1)
- **Chaincode**: IAM with RBAC/ABAC/DeleteAssetErasure, ccaas deployment
- **State DB**: LevelDB
- **Orderer batch**: maxMessageCount=200, preferredMaxBytes=2MB, batchTimeout=500ms
- **DBM**: Enabled (redledger-fabric with blockmatrix modifications)

## Benchmarks Executed
SUMMARY_HEADER

for bench in "${BENCHMARKS[@]}"; do
    echo "- [${bench}](./${bench}-report.html)" >> "$RESULTS_DIR/summary.md"
done

cat >> "$RESULTS_DIR/summary.md" <<'SUMMARY_FOOTER'

## Key Metrics to Extract
| Metric | Baseline (no DBM) | DBM Enabled | Overhead % |
|--------|-------------------|-------------|------------|
| Write TPS (intra-region) | | | |
| Write TPS (cross-region) | | | |
| Read TPS | | | |
| Delete TPS | | | |
| Batch Write TPS | | | |
| Write Latency p50 (ms) | | | |
| Write Latency p99 (ms) | | | |
| Delete Latency p50 (ms) | | | |
| IAM Registration E2E (ms) | | | |
| GDPR Deletion E2E (ms) | | | |
| Audit Query (ms) | | | |

Fill in after benchmark runs complete.
SUMMARY_FOOTER

echo "Summary saved to: $RESULTS_DIR/summary.md"
echo ""
echo "=== All benchmarks complete ==="
