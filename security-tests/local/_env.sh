#!/usr/bin/env bash
# Common env for security-tests/local/* scripts. Sources this file to get
# peer CLI vars pointing at the 3-org local testbed.
#
# Usage: source _env.sh ; peer_env 1|2|3

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK="$REPO/local-testbed"
BIN="$REPO/fabric/build/bin"
CHANNEL="${CHANNEL_OVERRIDE:-iam-3org}"
CC_NAME="iam"
ORDERER_CA="$WORK/crypto-config-3org/ordererOrganizations/example.com/orderers/orderer.example.com/tls/ca.crt"

org_port()   { case "$1" in 1) echo 7051;; 2) echo 8051;; 3) echo 9051;; esac; }
org_domain() { echo "org$1.example.com"; }
org_msp()    { echo "Org$1MSP"; }
org_peerid() { echo "peer0.org$1.example.com"; }

peer_env() {
    local org="$1"
    local peer_id; peer_id="$(org_peerid "$org")"
    local peer_port; peer_port="$(org_port "$org")"
    local domain; domain="$(org_domain "$org")"
    local msp; msp="$(org_msp "$org")"
    export FABRIC_CFG_PATH="$WORK/org${org}-config"
    export CORE_PEER_LOCALMSPID="$msp"
    export CORE_PEER_MSPCONFIGPATH="$WORK/crypto-config-3org/peerOrganizations/$domain/users/Admin@${domain}/msp"
    export CORE_PEER_TLS_ENABLED=true
    export CORE_PEER_TLS_ROOTCERT_FILE="$WORK/crypto-config-3org/peerOrganizations/$domain/peers/$peer_id/tls/ca.crt"
    export CORE_PEER_ADDRESS="127.0.0.1:$peer_port"
}

# peer_addrs_for_orgs "1 2 3"  -> emits --peerAddresses/--tlsRootCertFiles for
# the named orgs. Used to control which orgs sign an invoke.
peer_addrs_for_orgs() {
    local orgs="$1"
    local args=()
    for i in $orgs; do
        local peer_id; peer_id="$(org_peerid "$i")"
        local peer_port; peer_port="$(org_port "$i")"
        local domain; domain="$(org_domain "$i")"
        args+=(--peerAddresses "127.0.0.1:$peer_port"
               --tlsRootCertFiles "$WORK/crypto-config-3org/peerOrganizations/$domain/peers/$peer_id/tls/ca.crt")
    done
    printf "%q " "${args[@]}"
}

# invoke_with_orgs  "1 2"  '{"function":"PutAsset","Args":[...]}'  [SUBMITTER_ORG]
# Submits from Org1 admin by default (the only bootstrapped admin identity)
# but routes the endorsement proposal to `signing_orgs` peers. This isolates
# the ENDORSEMENT POLICY layer from the chaincode's RBAC layer. If you want
# to test RBAC with a different submitter, pass it as a third arg.
invoke_with_orgs() {
    local signing_orgs="$1"
    local cc_call="$2"
    local submitter_org="${3:-1}"
    peer_env "$submitter_org"
    local -a peer_args
    read -r -a peer_args <<<"$(peer_addrs_for_orgs "$signing_orgs")"
    "$BIN/peer" chaincode invoke -o localhost:7050 --tls --cafile "$ORDERER_CA" \
        --waitForEvent --waitForEventTimeout 15s \
        -C "$CHANNEL" -n "$CC_NAME" \
        "${peer_args[@]}" \
        -c "$cc_call" 2>&1
}

query_on_org() {
    local org="$1"
    local cc_call="$2"
    peer_env "$org"
    "$BIN/peer" chaincode query -C "$CHANNEL" -n "$CC_NAME" -c "$cc_call" 2>&1
}
