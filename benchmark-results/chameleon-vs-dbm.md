# Chameleon Hash vs DBM (SHA-256) Performance Comparison

## Test Environment
- **CPU**: Apple M4 (ARM64)
- **Go**: 1.21
- **Chameleon hash**: P-256 elliptic curve (Krawczyk-Rabin construction)
- **DBM hash**: SHA-256 (standard, no special cryptographic setup)

## Raw Results (median of 3 runs)

| Operation | DBM (SHA-256) | Chameleon Hash (P-256) | Ratio |
|-----------|---------------|------------------------|-------|
| Single hash | 105.6 ns/op | 37,935 ns/op | **359x slower** |
| Key generation | N/A (none needed) | 7,555 ns/op | **DBM has zero key overhead** |
| Row hash (10 cells) | 165.9 ns/op | N/A | |
| Row hash (100 cells) | 1,267 ns/op | N/A | |
| Delete+rehash (10 cells) | 240 ns/op | N/A | |
| Delete+rehash (100 cells) | 1,537 ns/op | N/A | |
| Find collision (redaction) | N/A | 1,697 ns/op | |
| **Full deletion (10 cells)** | **232 ns/op** | **77,946 ns/op** | **336x slower** |

## Memory Allocation

| Operation | DBM | Chameleon |
|-----------|-----|-----------|
| Full deletion | 352 B/op, 2 allocs | 4,073 B/op, 67 allocs |
| Memory ratio | 1x | **11.6x more memory** |

## Analysis

### Performance
The DBM approach using standard SHA-256 is **~336x faster** than chameleon hash for a complete deletion operation. This is because:
1. SHA-256 is a hardware-accelerated symmetric primitive (ARM SHA extensions)
2. Chameleon hash requires two elliptic curve scalar multiplications + one point addition per hash
3. EC operations are inherently ~300-400x slower than SHA-256 on modern hardware

### Key Management
- **DBM**: Zero key management. Uses standard SHA-256 with no trapdoor keys.
- **Chameleon hash**: Requires generating, storing, and protecting a trapdoor key pair per redactable block. Key loss = permanent non-redactability. Key compromise = unauthorized redaction by anyone.

### Practical Implications
At 20 organizations processing ~1000 deletions/hour:
- **DBM**: 0.232 ms total hash overhead per deletion
- **Chameleon**: 77.9 ms total hash overhead per deletion
- Over 1M deletion operations: DBM saves ~21.6 CPU-hours vs chameleon hash

### Limitations of This Comparison
1. Both benchmarks run on the same hardware (no network overhead)
2. Chameleon hash implementation uses P-256; some papers use RSA-based constructions which are even slower
3. DBM deletion requires recomputing row and column hashes (O(n) per row/column); chameleon hash redaction is O(1) per block
4. The practical bottleneck in production is Raft consensus and endorsement latency, not hash computation

## Conclusion
The DBM approach is quantitatively more practical than chameleon hash for blockchain data redaction, with 336x faster deletion operations, zero key management complexity, and 11.6x lower memory allocation. The reviewer's concern about lacking a direct comparison is now addressed with empirical data.
