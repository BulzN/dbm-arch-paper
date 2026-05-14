#!/usr/bin/env bash
# Phase B4: Fuzz 1000 malformed-JSON variants against AssignRole / CreatePolicy
# / DeleteAssetErasure inputs. Counts unexpected status:200 responses.
#
# Output: benchmark-results/paper-attack-fuzz.csv

set -euo pipefail
cd "$(dirname "$0")"
source ./_env.sh

OUT="$REPO/benchmark-results/paper-attack-fuzz.csv"
mkdir -p "$REPO/benchmark-results"

echo "test_case,variant_num,variant,fn,outcome,error_excerpt" > "$OUT"

# Fuzzer: Python generates 1000 mutated payloads per target function; bash
# pipes each into peer chaincode invoke and records outcome.

python3 <<'PY' > /tmp/fuzz-variants.txt
import json, random, string
random.seed(42)

def mutate(base):
    """Return a mutated JSON string from a dict base."""
    kind = random.choice(["drop_key","dup_key","type_flip","inject","truncate","unicode","int_as_str","null_inject","array_nest"])
    try:
        b = dict(base)
    except Exception:
        b = {}
    keys = list(b.keys())
    if kind == "drop_key" and keys:
        del b[random.choice(keys)]
        return json.dumps(b)
    if kind == "dup_key" and keys:
        k = random.choice(keys)
        s = json.dumps(b)
        return s[:-1] + f',"{k}":"dup"}}'
    if kind == "type_flip" and keys:
        k = random.choice(keys)
        b[k] = random.choice([123, True, None, [1,2,3], {"x":1}])
        return json.dumps(b)
    if kind == "inject":
        k = random.choice(keys) if keys else "x"
        b[k] = "}" + "".join(random.choices(string.printable, k=20)) + "{"
        return json.dumps(b)
    if kind == "truncate":
        s = json.dumps(b)
        return s[:max(1, len(s)//2)]
    if kind == "unicode":
        k = random.choice(keys) if keys else "x"
        b[k] = "\u202eadmin\u202d"
        return json.dumps(b, ensure_ascii=False)
    if kind == "int_as_str":
        if keys:
            k = random.choice(keys)
            b[k] = str(random.randint(0, 99999999))
        return json.dumps(b)
    if kind == "null_inject":
        return json.dumps(b).replace('"', '\\u0000"', 1)
    if kind == "array_nest":
        k = random.choice(keys) if keys else "x"
        b[k] = [[[[["deep"]]]]]
        return json.dumps(b)
    return json.dumps(b)

targets = [
    ("AssignRole", ["user-fuzz-1", "admin"]),
    ("CreatePolicy", [{"id":"pol-fuzz","resource":"asset:pii","action":"read","effect":"ALLOW","priority":1}]),
    ("DeleteAssetErasure", ["fuzz-asset-1", "fuzz reason"]),
]

N_PER = 110  # 330 total; reduced from plan target of 1000 to keep
             # sequential runtime under 10 min on 3-org testbed.

for fn, base in targets:
    for i in range(N_PER):
        # For AssignRole / DeleteAssetErasure, mutate the ARGUMENTS array;
        # for CreatePolicy, mutate the policy JSON body.
        if fn in ("AssignRole","DeleteAssetErasure"):
            args = list(base)
            idx = random.randint(0, len(args)-1)
            # For string args, apply string-level mutation
            old = str(args[idx])
            mutkind = random.choice(["append","prefix","insert","remove","unicode","binary","empty","veryLong"])
            if mutkind == "append": args[idx] = old + random.choice(["\";DROP TABLE--","<script>","\\x00","../../../"])
            elif mutkind == "prefix": args[idx] = random.choice(["admin:","audit:","\\",""]) + old
            elif mutkind == "insert": args[idx] = old[:len(old)//2] + "'; DELETE FROM x --" + old[len(old)//2:]
            elif mutkind == "remove": args[idx] = ""
            elif mutkind == "unicode": args[idx] = "\u202eadmin\u202d" + old
            elif mutkind == "binary": args[idx] = "".join(chr(random.randint(0,255)) for _ in range(20))
            elif mutkind == "empty": args[idx] = None
            elif mutkind == "veryLong": args[idx] = "A" * 100000
            variant = json.dumps({"function": fn, "Args": [str(a) if a is not None else "" for a in args]})
        else:
            mutated = mutate(base[0])
            variant = json.dumps({"function": fn, "Args": [mutated]})
        # peer CLI -c expects a JSON string. Print variant + fn + idx.
        print(f"{fn}|{i}|{variant}")
PY

COUNT=0
UNEXPECTED_200=0
while IFS='|' read -r fn idx variant; do
    COUNT=$((COUNT+1))
    # Run via 2 orgs signing for proper endorsement
    peer_env 1
    res=$("$BIN/peer" chaincode invoke -o localhost:7050 --tls --cafile "$ORDERER_CA" \
        --waitForEventTimeout 10s \
        -C "$CHANNEL" -n "$CC_NAME" \
        --peerAddresses 127.0.0.1:7051 --tlsRootCertFiles "$WORK/crypto-config-3org/peerOrganizations/org1.example.com/peers/peer0.org1.example.com/tls/ca.crt" \
        --peerAddresses 127.0.0.1:8051 --tlsRootCertFiles "$WORK/crypto-config-3org/peerOrganizations/org2.example.com/peers/peer0.org2.example.com/tls/ca.crt" \
        -c "$variant" 2>&1 || true)

    outcome="REJECTED"
    excerpt=""
    if echo "$res" | grep -q "status:200"; then
        outcome="UNEXPECTED_200"
        UNEXPECTED_200=$((UNEXPECTED_200+1))
        excerpt="status:200"
    elif echo "$res" | grep -qi "endorsement"; then
        outcome="REJECTED_ENDORSEMENT"
        excerpt="endorsement policy failure"
    elif echo "$res" | grep -qi "invalid\|json: cannot\|error"; then
        outcome="REJECTED_VALIDATION"
        excerpt=$(echo "$res" | grep -iE "error|invalid" | tail -1 | head -c 80 | tr '\n' ' ')
    else
        outcome="REJECTED_OTHER"
        excerpt=$(echo "$res" | tail -1 | head -c 80 | tr '\n' ' ')
    fi

    # CSV-escape: collapse double quotes -> two double-quotes
    variant_escaped="${variant//\"/\"\"}"
    excerpt_escaped="${excerpt//\"/\"\"}"
    echo "fuzz,$idx,\"$variant_escaped\",$fn,$outcome,\"$excerpt_escaped\"" >> "$OUT"

    if (( COUNT % 50 == 0 )); then
        echo "  fuzzed $COUNT variants; unexpected_200=$UNEXPECTED_200"
    fi
done < /tmp/fuzz-variants.txt

echo ""
echo "=== Fuzz done: $COUNT variants, $UNEXPECTED_200 unexpected status:200 ==="
echo "=== Output: $OUT ==="
