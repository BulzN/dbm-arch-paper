# Timing side channel: finding + attempted mitigation + interpretation

## Summary of what was measured

Two independent invocation sweeps of `DeleteAssetErasure` against the 3-organization local testbed, one before and one after a chaincode-level constant-time padding patch. Each sweep: 200 existing + 200 non-existent target IDs, interleaved in a single random permutation to cancel time-of-day drift. Latency measured wall-clock at the `peer chaincode invoke --waitForEvent` boundary.

## The four statistics that matter

| | Pre-patch | Post-patch |
|---|---|---|
| Mann-Whitney U | 40000.00 | 40000.00 |
| p-value (two-sided) | 3.26e-67 | 3.94e-67 |
| Rank-biserial effect size $r_{rb}$ | **-1.0000** | **-1.0000** |
| Mean latency gap | 102.8 ms | 103.2 ms |

## Why the rank-biserial is the smoking gun, not the p-value

Most timing-channel reports quote p-values. In this measurement the p-value is technically 10⁻⁶⁷, but that understates the real observation. The Mann-Whitney U statistic is at its theoretical MAXIMUM for $n_1 = n_2 = 200$: `U = n_1 \cdot n_2 = 40{,}000`. Equivalently, the rank-biserial correlation $r_{rb} = -1.0000$ means **every single latency sample in the existing-asset group ranks strictly above every single sample in the non-existent group** (and correspondingly in the opposite direction). There is zero distribution overlap.

The security implication is categorical, not probabilistic: an attacker does not need to average over probes, does not need to apply Bayesian inference, does not need to calibrate against ambient noise. A single threshold $\tau$ in the range roughly $[\max(\text{nonexistent}), \min(\text{exists})]$ produces a **perfect binary classifier**:

```
observed_latency < tau  =>  asset does NOT exist
observed_latency > tau  =>  asset EXISTS
```

For the sample at hand: $\max(\text{nonexistent}) = 91$ ms, $\min(\text{exists}) = 123$ ms, so any $\tau \in [91, 123]$ produces 400/400 correct classifications in the measured data. This is a **deterministic binary oracle**, not a noisy side channel that requires statistical amplification.

## Distribution shape also distinguishes the two paths

| group | n | min | p50 | p95 | p99 | max | mean | stdev |
|---|---|---|---|---|---|---|---|---|
| exists (pre-patch)     | 200 | 123 | 136 | 151 | 172 | 244 | 138.77 | 26.03 |
| nonexistent (pre-patch)| 200 |  31 |  35 |  39 |  68 |  91 |  35.97 |  5.62 |
| exists (post-patch)     | 200 | 123 | 139 | 155 | 183 | 244 | 140.12 | 11.22 |
| nonexistent (post-patch)| 200 |  31 |  35 |  52 |  72 |  88 |  36.94 |  7.29 |

The two groups have markedly different variance: the non-existent group is tight ($\sigma \approx 5$-$7$ ms), the existing group is broad ($\sigma \approx 11$-$26$ ms). This is independent evidence that the two code paths are not simply "same pipeline, different duration" but rather two **structurally distinct execution regimes**: one deterministic and fast, one subject to additional variable-latency stages.

## The patch, and why it could not have worked

Patch contents (`chaincode/iam/asset.go` lines 158-187): move `getConfig` above the existence check; add `hashBytes(id + clientID)` and two `nowRFC3339()` calls on the reject path. All microsecond-scale operations on contemporary hardware. Upper-bound cost of the added padding: roughly 5-10 µs.

The observed gap is 102,800,000 ns = 102.8 ms. The patch attempted to close a **millisecond-scale gap with microsecond-scale padding**, a 10⁴× scale mismatch. Even if the padding were inflated by 1000× it would add only ~5-10 ms of additional chaincode work — well within the non-existent group's measured variance and nowhere near the 103 ms gap. The observation that $r_{rb}$ is exactly -1.0000 before *and* after the patch, to the fourth decimal, confirms that the patch did not perturb the separating mechanism at all.

## What the measurement does NOT directly prove

My previous version of this summary claimed: *"the gap is dominated by Fabric's transaction lifecycle, not chaincode-internal work."* On reflection, this overclaims causality. The measurement proves:

1. A stable, deterministic timing separation exists between the two code paths.
2. The separation is not reduced by chaincode-level constant-time padding.
3. The separating mechanism is therefore not located in chaincode computation, CPU work, or local decision logic exposed to chaincode patches.

The measurement does **not** directly prove that Fabric's endorsement-vs-commit pipeline is the specific cause; that is a plausible architectural hypothesis consistent with the observation, but we have not instrumented the peer or orderer to measure intermediate-stage timings.

## What the measurement DOES prove and what is hypothesized

**Proven from the data alone:**

- There is a deterministic $\geq 30$ ms timing separation between the existing and non-existent target paths.
- The separation is reproducible (two independent sweeps of $n = 400$ each, both at $r_{rb} = -1.0000$).
- A chaincode-layer constant-time padding patch has no measurable effect on the separation.
- The separating mechanism therefore resides in execution stages outside the chaincode layer that were modified.

**Hypothesis consistent with the data (not separately proven here):**

- The most architecturally plausible origin is Fabric's transaction-lifecycle asymmetry. On the happy path, the chaincode returns success; the transaction proceeds through endorsement → ordering → commit → event, and `--waitForEvent` returns after the block commits. On the reject path, the chaincode returns an error; Fabric rejects the proposal at endorsement and `--waitForEvent` returns at endorsement-failure time. The ~100 ms gap is consistent with the typical Fabric commit-cycle duration on this testbed. A targeted confirmation would require instrumenting the peer to separately measure endorsement-only latency vs full commit-cycle latency, which is future work.

## Security implication (independent of causality hypothesis)

The attacker model is minimal: anyone who can submit (not necessarily authorize) `DeleteAssetErasure` invocations and observe invoke latency can enumerate which asset IDs exist. Because the oracle is deterministic (not noisy), the attacker needs exactly one probe per target ID. For a target space of $k$ candidate IDs, $k$ probes suffice to recover the complete existence map. No averaging, no Bayesian inference, no repeat-to-confirm. This is why the result is noteworthy even though the 103 ms latency would be unremarkable in other contexts.

## Why a chaincode-only patch cannot close the channel

Because the patch at the chaincode layer did not change $r_{rb}$ by even a measurable amount, and because the observed gap is orders of magnitude larger than the entire chaincode execution budget, the separating mechanism is **outside the chaincode's observable and modifiable surface**. A full mitigation must alter how the transaction flows through Fabric, not what the chaincode computes. Two options, both breaking changes, are enumerated in the paper's discussion:

1. **Always-commit semantics for `RequestDeletion`**: remove the error-return on missing asset, always write a deletion-request record with an `invalid: missing_asset` flag, return success. This forces all invocations through the full commit cycle, eliminating the per-path latency divergence. Breaks existing callers that check for error status.
2. **Challenge-response deletion**: decouple the existence check from the erasure request. An attacker querying existence first has to obtain a signed challenge from the chaincode, and that challenge-issue path is itself rate-limited and audit-logged. Adds a round-trip but prevents enumeration by unauthorized invokers.

Neither is a chaincode patch; both require API or protocol changes across the IAM system.

## Suggested phrasing for reviewer-defensible paper language

Where the prior draft said *"the gap is dominated by Fabric's transaction lifecycle asymmetry"*, the scientifically defensible phrasing is:

> "The observed timing gap is consistent with differences in the underlying transaction execution path in Hyperledger Fabric, and is not influenced by chaincode-level constant-time padding. A chaincode-layer mitigation is therefore ineffective; the channel must be closed at the protocol layer via one of the structural options enumerated below."

This states exactly what the experiment demonstrates (patch has no effect; channel originates outside chaincode) without over-attributing causality to a specific Fabric subsystem that was not directly instrumented.

## Reproduction

```bash
# Pre-patch baseline (requires reverting chaincode/iam/asset.go lines 158-187):
./security-tests/local/run-timing-sidechannel.sh

# Post-patch (current tree state):
./security-tests/local/run-timing-sidechannel.sh
```

Pre- and post-patch raw data and summaries retained as `paper-timing-sidechannel-prePatch.{csv,md}` and `paper-timing-sidechannel.{csv,md}`.
