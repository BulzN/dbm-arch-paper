# Formal Threat Model for DBM-Fabric IAM System

## 1. System Model

**Participants**: 20 peer organizations, 3 orderer organizations across 3 geographic regions (EU-Central-1, EU-Central-2, US-East).

**Trust Assumptions**:
- The endorsement policy requires a majority of organizations to approve write/delete transactions
- Orderer nodes (Raft consensus) are operated by independent organizations
- Each organization controls its own CA and identity material
- The network fabric uses mutual TLS for all gRPC communication

**Asset Classes**:
- **Data assets** (`asset:` prefix): Personal data subject to GDPR erasure, stored in erasable namespace
- **Audit records** (`audit:` prefix): Immutable deletion provenance, stored in non-erasable namespace
- **Policies** (`policy:` prefix): ABAC rules governing access, stored in non-erasable namespace
- **Roles/Bindings** (`role:`, `binding:` prefix): RBAC mappings, stored in non-erasable namespace

## 2. Adversary Capabilities

### A1: Compromised Peer Administrator
- Controls one peer node's file system and block storage
- Can read and attempt to modify local block files
- Cannot forge signatures for other organizations
- Cannot alter the ordering service's ledger copy

### A2: Malicious Orderer Operator
- Controls minority (< N/2) orderer nodes
- Can delay or reorder transactions within Raft timeout bounds
- Cannot unilaterally create blocks (requires Raft majority)
- Cannot forge endorsements from peer organizations

### A3: Colluding Minority of Organizations
- Up to f < N/3 organizations coordinate malicious actions
- Can submit crafted transactions with their own endorsements
- Cannot satisfy majority endorsement policy independently

### A4: Compromised Data Protection Officer (DPO), single org
- Attacker possesses a legitimate DPO signing key for ONE organization
- Can sign any chaincode invocation with that identity
- Cannot satisfy multi-org endorsement policy alone
- This adversary was NOT in the original threat model; added after
  reviewer R1.4 pressed for scenarios where chaincode-layer defenses
  can be stressed by insider access

### A5: Compromised DPO + Compromised CA root, single org
- Attacker additionally controls the organization's CA signing key
- Can MINT arbitrary new x509 identities in the organization's MSP
- Is indistinguishable from a legitimate org member at the MSP layer
- Critically: does NOT have pre-existing RBAC bindings in the
  chaincode state DB; cannot self-escalate without an additional
  privileged signature (validated empirically in
  `benchmark-results/paper-attack-A5.csv`)

### A4: Compromised Data Privacy Officer (DPO) of a Single Organization
- Attacker has stolen a DPO's X.509 signing key for one org (e.g., Org1).
- Can submit transactions authenticated as that DPO.
- Can obtain a single organization's endorsement signature.
- Cannot forge signatures for other organizations.
- Defense depends entirely on the deployed endorsement policy:
  - `OR('Org1MSP.admin')` policies collapse against A4 (single signature suffices).
  - `OutOf(k, ...)` policies with k > 1 require the attacker to additionally compromise k-1 more orgs to succeed (which moves the attack into A3 territory).
- Empirically validated in [security-tests/local/run-a4-compromised-dpo.sh](local/run-a4-compromised-dpo.sh); results in [benchmark-results/paper-attack-A4.csv](../benchmark-results/paper-attack-A4.csv).

### A5: Rogue Certificate Authority (Root CA Compromise)
- Attacker has stolen the Org1 CA signing key and can mint arbitrary X.509 certificates purporting to be Org1MSP members.
- Attacker knows the Fabric MSP extension profile (critical `digitalSignature` key usage, `basicConstraints CA:FALSE`) and can produce certificates that pass MSP validation.
- Can forge NEW identities that did not previously exist in the ledger.
- The ledger's identity provenance IS rooted in the CA; Fabric cannot detect the forgery from a cryptographic viewpoint alone.
- **Empirically, the chaincode RBAC layer provides a second line of defense**: a freshly-minted rogue identity has no RBAC role bindings and therefore lacks `asset:write` / `role:manage` / `asset:delete` permissions. `DeleteAssetErasure`, `AssignRole(self, admin)`, and `PutAsset` all fail with "permission denied" for the rogue identity. A5 alone is NOT sufficient to cause data loss; the attacker must additionally compromise an existing admin's credentials (A4) or a majority of organizations (A3).
- Mitigations at the organizational layer: HSM-backed CA signing keys, CA transparency logs, quorum-signed CA issuance, short-lived intermediate CAs.
- Empirically validated in [security-tests/local/run-a5-rogue-ca.sh](local/run-a5-rogue-ca.sh); results in [benchmark-results/paper-attack-A5.csv](../benchmark-results/paper-attack-A5.csv).

## 3. Attack Vectors and Defenses

### Attack 1: Selective History Rewriting
**Goal**: Modify historical block content to alter or remove records without detection.
**Attack condition**: A1 gains write access to local peer block storage.
**Cost**: Requires re-computing column hashes, row hashes, and matrix-level hashes.
**Defense**: DBM hash matrix provides O(1) integrity verification per cell. Any modification to block content invalidates the column hash, which invalidates the matrix hash. Cross-peer comparison detects divergence.
**Validation**: Script `test-history-rewrite.sh` attempts direct block modification and verifies detection via `GetBlockmatrixInfo()`.

### Attack 2: Mass Deletion DoS
**Goal**: Exhaust system resources or erase critical data via bulk deletion requests.
**Attack condition**: A3 has a legitimate identity with delete permissions.
**Cost**: Each deletion requires endorsement (CPU), ordering (network), and matrix recomputation (CPU/IO).
**Defense**: Rate limiting (configurable per-identity, default 10/minute) in chaincode. Endorsement policy requires multi-org approval. Deletion quorum requires N approvers.
**Validation**: Script `test-mass-deletion.sh` sends burst of 1000 deletion requests and measures: (a) how many succeed, (b) impact on read throughput, (c) rate limiter effectiveness.

### Attack 3: Collusion Attack (Unauthorized Deletion)
**Goal**: Bypass access controls to delete data without proper authorization.
**Attack condition**: A3 controls f < N/3 organizations, attempts to approve deletion without required quorum.
**Cost**: Must compromise multiple organization identities and forge endorsement.
**Defense**: Endorsement policy (`MAJORITY`) requires > N/2 org signatures. Chaincode RBAC/ABAC checks enforce delete permission (`asset:delete` role). Risk score evaluation rejects high-risk subjects.
**Validation**: Script `test-collusion.sh` attempts deletion with insufficient endorsements and verifies rejection. Expanded validation in `security-tests/local/run-quorum-matrix.sh` produces an explicit 7-row quorum matrix (N=2, f in {1,2,3}) showing that exactly f >= Quorum combinations commit, f < Quorum are rejected with ENDORSEMENT_POLICY_FAILURE (`benchmark-results/paper-attack-quorum-matrix.csv`).

### Attack 4: Compromised DPO under varying endorsement policies (A4)
**Goal**: Attacker with a stolen DPO key deletes personal data.
**Attack condition**: A4 possesses one organization's DPO signing key.
**Cost**: Credential theft (single org).
**Defense**: The endorsement policy controls whether this attack succeeds:
  - `OR('Org1MSP.admin')` - single-org policy - defense COLLAPSES; attacker's one signature suffices.
  - `OutOf(2, 'Org1MSP.member', 'Org2MSP.member', 'Org3MSP.member')` - 2-of-3 quorum - defense HOLDS; attacker needs a second compromised org.
**Validation**: `security-tests/local/run-a4-compromised-dpo.sh`. Records both outcomes in `benchmark-results/paper-attack-A4.csv`. Under 2-of-3 the attack is rejected with ENDORSEMENT_POLICY_FAILURE; under single-org signature it commits. This makes the policy-choice trade-off explicit rather than implicit.

### Attack 5: Rogue CA-minted identity (A5)
**Goal**: Attacker with CA root compromise mints a new "admin" x509 identity and uses it to delete data.
**Attack condition**: A5 controls Org1's CA signing key.
**Cost**: Very high (CA root compromise requires HSM bypass or insider-admin-with-CA-access).
**Defense**: Defense-in-depth. Fabric's MSP accepts the rogue cert (it IS a valid Org1MSP member from the chain's perspective). However the chaincode RBAC layer requires a binding at state key `binding:<x509-id>:<role>` which must be written by an existing admin; the rogue identity has no such binding. A5 alone therefore CANNOT perform any RBAC-protected operation (PutAsset, AssignRole, DeleteAssetErasure all rejected). To fully chain A5 to admin powers, the attacker must ALSO compromise an existing admin's keys (A4+A5 composition). This is the paper's strongest defense-in-depth claim.
**Validation**: `security-tests/local/run-a5-rogue-ca.sh` mints a cert signed by Org1's CA with OU=admin and Fabric-compatible extensions, then attempts PutAsset and self-AssignRole. Both are rejected with "permission denied: lacks asset:write" / "lacks role:manage" (`benchmark-results/paper-attack-A5.csv`).

### Attack 6: Timing side channel on DeleteAssetErasure (deterministic binary oracle)
**Goal**: Unauthenticated or low-privilege attacker enumerates which asset IDs exist by measuring invoke latency.
**Attack condition**: attacker can issue (unauthorized) DeleteAssetErasure invokes and observe latency.
**Cost**: Low; exactly one probe per target ID is sufficient (no averaging, no retries).
**Observed characterization**: pre- and post-patch sweeps both yield Mann-Whitney U = 40,000 (theoretical maximum for n=200+200) and rank-biserial r_rb = -1.0000, meaning **every** existing-asset latency strictly exceeds **every** non-existent-asset latency. Zero distribution overlap. This is not a noisy side channel; it is a deterministic binary oracle that an attacker queries as `existed? := latency > threshold` with perfect classification. The variance signature is also asymmetric: non-existent path σ ≈ 5-7 ms (tight, deterministic), existing path σ ≈ 11-26 ms (broad, network-dependent), consistent with two structurally distinct execution regimes rather than one pipeline with variable cost.
**Attempted defense**: minimal constant-time padding in chaincode (moved `getConfig` to unconditional position; added ~5-10 µs of hash + timestamp work on the reject path). Empirically insufficient: r_rb stayed at -1.0000 after the patch, and the mean gap went from 102.8 ms to 103.2 ms. This is expected given the scale mismatch: the patch added microsecond-scale work to close a millisecond-scale gap.
**Interpretation**: what the data proves is that the separating mechanism is not located in chaincode computation (because chaincode-layer padding had no measurable effect on the separation) and is consistent with Fabric's transaction-lifecycle asymmetry (endorsement-only reject path vs full commit-cycle happy path). The latter is a plausible architectural hypothesis consistent with the observation; definitive attribution would require peer-side instrumentation of endorsement vs commit-cycle latency.
**Validation**: `security-tests/local/run-timing-sidechannel.sh` + `benchmark-results/paper-timing-sidechannel-summary.md` (with pre- and post-patch data retained as `paper-timing-sidechannel-prePatch.{csv,md}`).
**Residual mitigation** (future work): structural change to the protocol, enumerated in the paper's discussion:
1. Always-commit semantics for `RequestDeletion`: never return an error on missing asset, encode outcome in return value or audit record. Forces all invocations through the full commit cycle, eliminating per-path latency divergence. Breaks existing API.
2. Challenge-response deletion: decouple the existence check from the erasure request with a signed challenge round-trip that is itself rate-limited and audit-logged.

## 4. Security Properties

| Property | Mechanism | Verified By |
|----------|-----------|-------------|
| **Integrity** | DBM row/column/matrix hash chains | `test-history-rewrite.sh` |
| **Accountability** | Immutable audit namespace, SHA-256 content hash | `test-audit-integrity.sh` |
| **Availability (DoS resistance)** | Per-identity rate limiting, endorsement cost | `test-mass-deletion.sh` |
| **Authorization** | RBAC + ABAC + risk scoring + endorsement policy | `test-collusion.sh` |
| **Non-repudiation** | Transaction signatures, CA-issued identities | Fabric mTLS + MSP |

## 5. GDPR-Specific Considerations

### What is deleted:
- Data asset content in the world state
- Data asset content in historical blocks (via blockmatrix ledger-level erasure)

### What is preserved:
- Audit records (non-erasable namespace) containing: timestamp, actor, asset ID, SHA-256 hash of deleted content, reason
- Transaction metadata (block number, tx index, signatures)
- Blockmatrix hash integrity chain (column/row/matrix hashes updated to reflect erasure)

### Limitations (honest assessment):
- **Log replicas**: If peers maintain off-chain log replicas (e.g., Splunk, ELK), those are outside blockchain control. Organizational policy must mandate coordinated deletion across all replicas.
- **Key lifecycle**: Cryptographic identities used to sign transactions are managed by each org's CA. Key revocation does not retroactively remove signed transactions. The system provides forward secrecy through periodic key rotation, but past signatures remain verifiable.
- **Organizational responsibility**: GDPR compliance requires a designated Data Protection Officer per org. The chaincode `dpo` role enforces this, but legal organizational compliance is outside the system's technical boundary.
