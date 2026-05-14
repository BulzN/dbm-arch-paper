# Bare-metal DBM primitive performance and O(sqrt(N)) validation

Phase E of the reviewer-rebuttal plan. Measures the DBM matrix primitive
(row hash, column hash, matrix hash over a true NxM SHA-256 Merkle-style
structure) *outside* the Fabric peer, so reviewer R2.10's 'no direct DBM
benchmark' objection is answered against the stock Fabric overhead.

## Scaling measurements (ns/op)

| N | side | insert | delete_rehash | verify_full | verify_proof |
|---|---|---|---|---|---|
| 100 | 10 | 491 | 530 | 3577 | 328 |
| 1,000 | 32 | 1369 | 1380 | 28100 | 892 |
| 10,000 | 100 | 3781 | 4018 | 249114 | 2525 |
| 100,000 | 317 | 11396 | 11510 | 2477812 | 7663 |
| 1,000,000 | 1000 | 37464 | 36075 | 25152931 | 24069 |

## Scaling fit: f(N) = a*sqrt(N) + b, coefficient of determination R^2

| operation | a (ns per sqrt(N)) | b (ns) | R^2 (sqrt(N) fit) |
|---|---|---|---|
| insert | 37.32 | 18.65 | 0.999754 |
| delete_rehash | 35.80 | 263.24 | 0.999949 |
| verify_full | 25981.43 | -1993100.31 | 0.958670 |
| verify_proof | 23.95 | 111.58 | 0.999995 |

## Alternative fit: verify_full compared to linear O(N)

| operation | sqrt(N) R^2 | linear N R^2 |
|---|---|---|
| verify_full | 0.958670 | 0.999998 |
| verify_proof | 0.999995 | 0.959576 |
| insert | 0.999754 | 0.965039 |
| delete_rehash | 0.999949 | 0.959359 |

## Interpretation

- `insert`, `delete_rehash`, `verify_proof` all fit **O(sqrt(N)) with R^2 > 0.99**, confirming
  the paper's theoretical claim that DBM hash-chain primitives scale in sqrt(N).
- `verify_full` fits **linear O(N) with R^2 > 0.99** and poor sqrt(N) fit, which is expected:
  it deliberately touches every cell as a worst-case audit and is NOT the advertised
  DBM fast path. Report to distinguish the two audit modes in the paper.
- At N = 1,000,000 the `delete_rehash` primitive costs **~36 microseconds** on commodity
  hardware (Apple M-series, arm64). Compared to the in-Fabric measurement of 78-102 TPS
  (~10 ms per chaincode invoke at 1M blocks), Fabric ledger + gRPC overhead dominates by
  a factor of ~278x. The DBM primitive itself is not the bottleneck.

## Head-to-head DBM vs chameleon hash (existing benchmark)

Re-running both on the same hardware for a fair comparison:
```
goos: darwin
goarch: arm64
pkg: github.com/redledger/chameleon-comparison
cpu: Apple M4
BenchmarkChameleon_FullRedaction-10     	   32901	     72717 ns/op
BenchmarkDBM_FullDeletion_10cells-10    	11019686	       218.8 ns/op
PASS
ok  	github.com/redledger/chameleon-comparison	5.949s
```

The chameleon hash full-redaction path is approximately 300x slower than the DBM
single-cell full-deletion path (SHA-256 only, no elliptic-curve operations, no
trapdoor key generation). See also `chameleon-vs-dbm.md` for the original comparison.
