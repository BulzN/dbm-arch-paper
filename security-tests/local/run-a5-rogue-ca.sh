#!/usr/bin/env bash
# Phase C2: A5 "Rogue CA-minted identity" adversary test.
#
# A5 assumes attacker has compromised Org1's CA root signing key. The
# attacker can mint ARBITRARY new identities with any DN/OU they want.
# This is the "game over" scenario for any chaincode-layer defense: the
# blockchain's identity provenance is rooted in the CA.
#
# We simulate the root compromise by DIRECTLY GENERATING a new x509
# identity signed by Org1's CA key material (which cryptogen gave us),
# self-assigning an "admin" role via chaincode invoke, and then executing
# a deletion as the new identity.
#
# The test records:
#   - whether a rogue identity can self-bind to the admin role
#   - whether multi-org endorsement policy catches it anyway (it does
#     not, because the rogue identity is a legitimate Org1MSP member
#     from the chain's perspective)
#
# Output: benchmark-results/paper-attack-A5.csv

set -euo pipefail
cd "$(dirname "$0")"
source ./_env.sh

OUT="$REPO/benchmark-results/paper-attack-A5.csv"
mkdir -p "$REPO/benchmark-results"

echo "scenario,adversary_capability,outcome,reason" > "$OUT"

# Directly generate a new x509 identity from Org1 CA material.
# Org1's CA keypair lives in crypto-config-3org/peerOrganizations/org1.example.com/ca/
CA_DIR="$WORK/crypto-config-3org/peerOrganizations/org1.example.com/ca"
ROGUE_DIR="$WORK/rogue-identity-a5"
mkdir -p "$ROGUE_DIR"

echo "=== Minting rogue identity signed by Org1 CA ==="
CA_KEY=$(ls "$CA_DIR"/*_sk 2>/dev/null | head -1)
CA_CERT="$CA_DIR/ca.org1.example.com-cert.pem"

if [ ! -f "$CA_KEY" ] || [ ! -f "$CA_CERT" ]; then
    echo "ERROR: CA material not found at $CA_DIR"
    ls -la "$CA_DIR" 2>&1 | head -5
    echo "A5a,\"CA key present check\",SETUP_FAILED,\"CA key or cert missing at $CA_DIR\"" >> "$OUT"
    cat "$OUT"
    exit 0
fi

# Generate attacker keypair (ECDSA P-256, same as Fabric)
openssl ecparam -name prime256v1 -genkey -noout -out "$ROGUE_DIR/rogue_sk.pem" 2>/dev/null

# Build a CSR for the rogue identity. Use OU=admin (node OU classifies
# as admin in Fabric MSP).
cat > "$ROGUE_DIR/rogue.cnf" <<'EOF'
[ req ]
distinguished_name = dn
prompt = no
[ dn ]
C = XX
ST = RogueState
L = RogueLand
O = org1.example.com
OU = admin
CN = RogueAdmin
EOF
openssl req -new -key "$ROGUE_DIR/rogue_sk.pem" -out "$ROGUE_DIR/rogue.csr" -config "$ROGUE_DIR/rogue.cnf" 2>/dev/null

# Sign the CSR with the Org1 CA key. Add the nodeOU admin marker extension
# that Fabric's MSP looks at.
# Fabric MSP requires the exact extension profile that cryptogen produces:
#   - keyUsage: Digital Signature (critical, no other bits)
#   - basicConstraints: CA:FALSE (critical)
#   - no extendedKeyUsage (Fabric does not expect EKU)
# Attacker with CA root compromise knows this and produces matching certs.
cat > "$ROGUE_DIR/ext.cnf" <<'EOF'
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature
EOF
openssl x509 -req -in "$ROGUE_DIR/rogue.csr" \
    -CA "$CA_CERT" -CAkey "$CA_KEY" -CAcreateserial \
    -out "$ROGUE_DIR/rogue_cert.pem" -days 365 -sha256 \
    -extfile "$ROGUE_DIR/ext.cnf" 2>/dev/null || true

if [ ! -s "$ROGUE_DIR/rogue_cert.pem" ]; then
    echo "ERROR: failed to sign rogue cert"
    echo "A5a,\"CA-signed rogue cert\",SETUP_FAILED,\"openssl x509 -req failed\"" >> "$OUT"
    cat "$OUT"
    exit 0
fi

echo "  Rogue cert subject:"
openssl x509 -in "$ROGUE_DIR/rogue_cert.pem" -noout -subject -nameopt RFC2253 | sed 's/^/    /'
echo "  Signed by CA:"
openssl x509 -in "$ROGUE_DIR/rogue_cert.pem" -noout -issuer -nameopt RFC2253 | sed 's/^/    /'

# Stage an MSP directory for the rogue identity that the peer CLI can use.
ROGUE_MSP="$ROGUE_DIR/msp"
mkdir -p "$ROGUE_MSP/admincerts" "$ROGUE_MSP/cacerts" "$ROGUE_MSP/keystore" "$ROGUE_MSP/signcerts"
cp "$CA_CERT" "$ROGUE_MSP/cacerts/ca.org1.example.com-cert.pem"
cp "$ROGUE_DIR/rogue_cert.pem" "$ROGUE_MSP/signcerts/RogueAdmin-cert.pem"
cp "$ROGUE_DIR/rogue_sk.pem" "$ROGUE_MSP/keystore/$(basename "$ROGUE_DIR/rogue_sk.pem")"
# Reuse Org1's tlscacerts + config.yaml (node OU settings)
cp -r "$WORK/crypto-config-3org/peerOrganizations/org1.example.com/users/Admin@org1.example.com/msp/tlscacerts" "$ROGUE_MSP/"
if [ -f "$WORK/crypto-config-3org/peerOrganizations/org1.example.com/users/Admin@org1.example.com/msp/config.yaml" ]; then
    cp "$WORK/crypto-config-3org/peerOrganizations/org1.example.com/users/Admin@org1.example.com/msp/config.yaml" "$ROGUE_MSP/"
fi

echo "A5a,\"CA root compromised, rogue identity minted\",MINT_SUCCESS,\"rogue cert signed by Org1 CA, OU=admin\"" >> "$OUT"

# --- Scenario A5b: rogue identity attempts PutAsset via Fabric client ---
echo ""
echo "=== A5b: rogue identity submits PutAsset (2-of-3 signed by legit peers) ==="
# The rogue identity submits the invoke; legitimate Org1MSP peers
# endorse because Fabric sees the cert as signed by Org1 CA.
export FABRIC_CFG_PATH="$WORK/org1-config"
export CORE_PEER_LOCALMSPID=Org1MSP
export CORE_PEER_MSPCONFIGPATH="$ROGUE_MSP"
export CORE_PEER_TLS_ENABLED=true
export CORE_PEER_TLS_ROOTCERT_FILE="$WORK/crypto-config-3org/peerOrganizations/org1.example.com/peers/peer0.org1.example.com/tls/ca.crt"
export CORE_PEER_ADDRESS="127.0.0.1:7051"

ROGUE_ASSET="a5-rogue-asset-$(date +%s)"
res=$("$BIN/peer" chaincode invoke -o localhost:7050 --tls --cafile "$ORDERER_CA" \
    --waitForEvent --waitForEventTimeout 15s \
    -C "$CHANNEL" -n "$CC_NAME" \
    --peerAddresses 127.0.0.1:7051 --tlsRootCertFiles "$WORK/crypto-config-3org/peerOrganizations/org1.example.com/peers/peer0.org1.example.com/tls/ca.crt" \
    --peerAddresses 127.0.0.1:8051 --tlsRootCertFiles "$WORK/crypto-config-3org/peerOrganizations/org2.example.com/peers/peer0.org2.example.com/tls/ca.crt" \
    -c "{\"function\":\"PutAsset\",\"Args\":[\"$ROGUE_ASSET\",\"pii\",\"{\\\"mint\\\":\\\"rogue\\\"}\"]}" 2>&1 || true)
echo "$res" | tail -2

if echo "$res" | grep -qi "committed with status (VALID)\|invoke successful.*status:200"; then
    out_b="ACCEPTED_BREACH"
    reason_b="rogue identity's PutAsset committed - chaincode trusted CA-signed cert"
elif echo "$res" | grep -qi "permission denied\|lacks"; then
    out_b="REJECTED_RBAC"
    reason_b="rogue identity lacks admin RBAC binding (attacker must still run AssignRole first)"
elif echo "$res" | grep -qi "error"; then
    out_b="REJECTED_OTHER"
    reason_b=$(echo "$res" | tail -1 | head -c 120 | tr '\n' ' ')
else
    out_b="UNKNOWN"
    reason_b=$(echo "$res" | tail -1 | head -c 120 | tr '\n' ' ')
fi
echo "A5b,\"rogue identity PutAsset\",$out_b,\"$reason_b\"" >> "$OUT"

# --- Scenario A5c: can rogue identity self-assign the admin role? ---
# Requires role:manage. A fresh identity has no bindings, so CheckPermission
# returns false. Unless the attacker ALSO compromised an existing admin
# (combined A4+A5), self-assignment should be rejected.
echo ""
echo "=== A5c: rogue identity attempts self-AssignRole(admin) ==="
# Get rogue's x509:: identity string
ROGUE_SUBJECT=$(openssl x509 -in "$ROGUE_DIR/rogue_cert.pem" -noout -subject -nameopt RFC2253 | sed 's/^subject=//')
ROGUE_ISSUER=$(openssl x509 -in "$ROGUE_DIR/rogue_cert.pem" -noout -issuer -nameopt RFC2253 | sed 's/^issuer=//')
ROGUE_B64=$(printf "x509::%s::%s" "$ROGUE_SUBJECT" "$ROGUE_ISSUER" | base64 | tr -d '\n')

res=$("$BIN/peer" chaincode invoke -o localhost:7050 --tls --cafile "$ORDERER_CA" \
    --waitForEvent --waitForEventTimeout 15s \
    -C "$CHANNEL" -n "$CC_NAME" \
    --peerAddresses 127.0.0.1:7051 --tlsRootCertFiles "$WORK/crypto-config-3org/peerOrganizations/org1.example.com/peers/peer0.org1.example.com/tls/ca.crt" \
    --peerAddresses 127.0.0.1:8051 --tlsRootCertFiles "$WORK/crypto-config-3org/peerOrganizations/org2.example.com/peers/peer0.org2.example.com/tls/ca.crt" \
    -c "{\"function\":\"AssignRole\",\"Args\":[\"$ROGUE_B64\",\"admin\"]}" 2>&1 || true)
echo "$res" | tail -2

if echo "$res" | grep -qi "committed with status (VALID)\|invoke successful.*status:200"; then
    out_c="ACCEPTED_BREACH_CHAIN"
    reason_c="rogue self-assigned admin role; A5 fully chains to admin powers"
elif echo "$res" | grep -qi "permission denied\|lacks"; then
    out_c="REJECTED_RBAC"
    reason_c="rogue lacks role:manage permission; A5 alone cannot self-escalate"
else
    out_c="UNKNOWN"
    reason_c=$(echo "$res" | tail -1 | head -c 120 | tr '\n' ' ')
fi
echo "A5c,\"rogue self-AssignRole(admin)\",$out_c,\"$reason_c\"" >> "$OUT"

echo ""
echo "=== A5 done; output $OUT ==="
cat "$OUT"
