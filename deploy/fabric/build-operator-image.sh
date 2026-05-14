#!/usr/bin/env bash
set -euo pipefail

# Build the vendored bevel-operator-fabric controller image and push to ttl.sh.
# The vendored repo is 28 commits past v1.14.0 and contains PR #307-310
# namespace/Gateway API fixes that are NOT in any published helm chart.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
OP_DIR="$REPO_ROOT/bevel-operator-fabric"

: "${OPERATOR_IMAGE:=ttl.sh/redledger-hlf-operator}"
: "${OPERATOR_TAG:=24h}"
: "${PLATFORM:=linux/amd64}"

if [[ ! -f "$OP_DIR/Dockerfile" ]]; then
    echo "FATAL: $OP_DIR/Dockerfile not found" >&2
    exit 1
fi

echo "=== Building $OPERATOR_IMAGE:$OPERATOR_TAG ($PLATFORM) from $OP_DIR ==="
docker build --platform "$PLATFORM" \
    -t "$OPERATOR_IMAGE:$OPERATOR_TAG" \
    "$OP_DIR"

echo "=== Pushing $OPERATOR_IMAGE:$OPERATOR_TAG ==="
docker push "$OPERATOR_IMAGE:$OPERATOR_TAG"

echo "=== Operator image ready: $OPERATOR_IMAGE:$OPERATOR_TAG ==="
