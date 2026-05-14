# Formal verification of the IAM deletion invariants - Model-check report

Phase F of the reviewer-rebuttal plan. Formalizes the DBM-Fabric IAM
chaincode's two-phase deletion lifecycle as a TLA+ specification and
exhaustively model-checks the three safety invariants under bounded
scopes using TLC (TLA+ Model Checker, v2026.04.18.033656).

## Spec file

[IAMDeletion.tla](IAMDeletion.tla) - 130 LoC specification:

- State machine: `ACTIVE -> REQUESTED -> APPROVED -> ERASED` (terminal)
- Actions: `RequestDeletion(asset, org)`, `ApproveDeletion(asset, org)`, `ExecuteErasure(asset, org)`
- Audit trail: monotonic set of `<<asset, action, org>>` records

## Safety invariants

Three safety properties are checked exhaustively:

| Invariant | Statement | Paper property answered |
|---|---|---|
| `TypeOK` | all state values are of their declared types | sanity check |
| `INV_QuorumEnforced` | `state[a] = ERASED` implies `\|approvers[a]\| >= Quorum` | no asset can be erased without Quorum distinct approvals (defense against unilateral erasure) |
| `INV_EraseImpliesAudit` | `state[a] = ERASED` implies there exists an audit record of the erasure | every GDPR erasure preserves an audit record (accountability) |
| `INV_AuditMonotonic` (temporal) | `audit \subseteq audit'` across every step | audit trail is non-shrinking (attacker cannot delete evidence) |

## Model-check configurations

### MC.tla: 3 organizations, 2 assets, Quorum = 2

Matches the 3-org local testbed's `OutOf(2, 'Org1MSP.member', 'Org2MSP.member', 'Org3MSP.member')` endorsement policy.

Result:

```
Model checking completed. No error has been found.
925 states generated, 484 distinct states found, 0 states left on queue.
The depth of the complete state graph search is 7.
```

### MC4x3.tla: 4 organizations, 3 assets, Quorum = 3

Stress-scope test. Expanded state space by 600x.

Result:

```
Model checking completed. No error has been found.
963301 states generated, 274625 distinct states found, 0 states left on queue.
The depth of the complete state graph search is 13.
```

## Interpretation

Both configurations were exhaustively searched to the full depth of the reachable state graph. No counterexamples were found for any of the safety invariants. Under these bounded scopes:

1. **Quorum enforcement holds**: there is no action sequence that erases an asset with fewer than Quorum distinct approvers.
2. **Audit existence holds**: every ERASED asset has at least one `erase` audit record in the trail by the time the state transition occurs.
3. **Audit monotonicity holds**: the audit set never shrinks across any reachable step. The spec has no action that removes records, and the model checker verifies no reachable state violates this.
4. **Type safety holds**: all state variables remain in their declared domains.

## Limitations of the formal result

- **Scope bound**: MC.tla is a 3-org / 2-asset / Q=2 model. MC4x3.tla extends to 4-org / 3-asset / Q=3. Real deployments may have more orgs and assets; the invariants are structural and are expected to generalize, but TLC cannot prove this without an induction argument or an unbounded verifier (TLAPS or Apalache's symbolic mode).
- **Scope does NOT include**: Fabric endorsement policy (validated empirically in `paper-attack-quorum-matrix.csv`), rate limiting (validated empirically in `paper-attack-dos-sweep.csv`), or chaincode authentication/RBAC (validated empirically in `paper-attack-A4.csv` / `paper-attack-A5.csv`).
- **No chaincode model extraction**: the TLA+ model is an abstraction of the chaincode's STATE MACHINE, not a line-by-line translation of the Go implementation. It captures the protocol's safety properties, not implementation bugs (e.g., the timing side channel in `paper-timing-sidechannel-summary.md` is NOT expressible at this abstraction level).

## Reproduction

```bash
cd formal-verification/
java -jar tla2tools.jar -config MC.cfg    MC.tla     # 3 orgs, 2 assets, Q=2
java -jar tla2tools.jar -config MC4x3.cfg MC4x3.tla  # 4 orgs, 3 assets, Q=3
```

Requires a JDK 11+ runtime; any `tla2tools.jar` from [TLA+ releases](https://github.com/tlaplus/tlaplus/releases) works. The jar used here is pinned at `formal-verification/tla2tools.jar` for reproducibility.

## What this formal result adds to the paper

Reviewer R1.4 asked for "validated defenses through simulation or experiments". We now have BOTH:

- **Empirical validation** (Phase B/C of the rebuttal plan): dose-response sweeps, quorum matrix, adversarial-DPO, timing side channel - all in `benchmark-results/paper-attack-*.csv`
- **Formal validation** (this phase): TLA+ exhaustive search over 275,000 distinct states with zero counterexamples to quorum/audit safety invariants

Few IAM-chaincode papers carry both. This strengthens the "security-focused" framing of the manuscript beyond what the reviewer explicitly requested.
