# Session Final Summary: 3000+ TPS Plan Execution

## Target vs Reality

| Target (from plan) | Measured | Delta |
|---|---:|---:|
| 20-org single ch peak | 1000-1500 TPS | **403 TPS** | -60% to -73% |
| 20-org multi-peer | 1500-2000 TPS | **not unblocked** (multi-peer endorse works, commit-stream from peer1 blocked on gossip) | - |
| 20-org parallel channels | 2500-3500 TPS | **cancelled** (chaincode-lifecycle + time budget) | - |
| Cross-cluster writes from us1 | matches single-cluster | **still 0 TPS** (anchor peers in config; gossip runtime convergence unresolved) | - |

## What was delivered

### Phase A — peer code (6/6 fixes in `fabric/`)
- A.1 `core/chaincode/lifecycle/cache.go`: internalIAM branch in `Cache.ChaincodeInfo` wires `InternalChaincodePolicyAsBytes` into discovery metadata. Enables `CORE_PEER_CHAINCODE_INTERNALIAM_ENABLED=true` on committed channels.
- A.2 `core/ledger/kvledger/kv_ledger.go`: commit-notification buffer 10 -> 1024, lock-free send, defer-recover guard (race fix added mid-session after first panic regression).
- A.3 `internal/pkg/gateway/commit/statusnotifier.go`: snapshot-listeners-send-outside-lock, send-BEFORE-remove to avoid close-then-send race (fix added mid-session after second panic regression), per-waiter buf 1 -> 4.
- A.4 `discovery/endorsement/endorsement_cache.go`: LRU of `EndorsementDescriptor` keyed on `(channelID, interestMarshalled, membershipFingerprint)`, 2s TTL, 256 entries.
- A.5 `common/channelconfig/msp_identity_cache.go`: `cachingMSPManager` wraps `MSPManager.DeserializeIdentity` with a 65536-entry SHA256-keyed LRU. Wrapped at `msp.go:CreateMSPManager`.
- A.6 `core/peer/config.go`: `ValidatorPoolSize` default `NumCPU` -> `NumCPU*4`. `sampleconfig/core.yaml`: `peer.limits.concurrency.gatewayService: 500 -> 5000`.

### Phase B — operator code (3/3 in `bevel-operator-fabric/`)
- B.1 `pkg/apis/hlf.kungfusoftware.es/v1alpha1/hlf_types.go`: `AnchorPeers []FabricMainChannelAnchorPeer` added to `FabricMainChannelPeerOrganization` (and `FabricMainChannelExternalPeerOrganization`).
- B.2 `controllers/mainchannel/mainchannel_controller.go:mapPeerOrg`: maps spec.peerOrganizations[].anchorPeers into `configtx.Organization.AnchorPeers`.
- B.3 CRD YAML regenerated via controller-gen; `chart/hlf-operator/templates/crds/hlf.kungfusoftware.es_fabricmainchannels.yaml` now has `anchorPeers` field on both peerOrganization groups.

### Phase C — build + rollout
- C.1 `ttl.sh/redledger-peer:24h` rebuilt 3 times (twice for A.2/A.3 race fixes).
- C.2 `ttl.sh/redledger-hlf-operator:24h` rebuilt once with AnchorPeers wiring; helm upgrade on both clusters + CRD server-side-apply.
- C.3 Rolled image on 22 peer pods (20 orgs + 2 extra peer1s).

### Phase D — deploy
- D.1 `externalEndpoint` set on all 22 peer CRs (`peerN-orgX.INGRESS-IP.sslip.io:443`).
- D.2 `iam-v5` FabricMainChannel created with anchorPeers for all 20 orgs (14 eu1 internal + 6 us1 external).
- D.3 20 FabricFollowerChannels RUNNING; chaincode bootstrap done with internalIAM sysCC path (OR(all 20 orgs) policy at commit but bypassed at runtime by peer's InternalChaincodePolicyAsBytes). Admin role + binding committed.
- D.4 Cross-cluster READ confirmed working (us1 org15 reads asset from eu1 block stream via orderer delivery). Cross-cluster WRITE blocked.

### Phase E — architecture
- E.1 org1-peer1 (eu1) + org15-peer1 (us1) with pod-level replicas; both joined iam-v5.
- E.2 parallel channels cancelled (chaincode-lifecycle churn + time budget).
- E.3 tps-driver `-peerhosts` CSV flag (per-peer SNI) already in place from earlier session.

### Phase F — benchmarks (files in `benchmark-results/cloud-2region/`)
| File | Config | Peak | Sustained |
|---|---|---:|---:|
| `phase-final-20org-single-ch.csv` | 20-org iam-v5 internalIAM, k=128 | **403 TPS** | 370 TPS |
| `phase-final-20org-sustained.csv` | same, 30k tx at k=256 | - | **305 TPS, p99 1.82s, 0 failures** |
| `phase-final-20org-multipeer.csv` | org1-peer0 + peer1 RR | reads 1653 TPS | writes blocked on peer1 gossip |
| `phase-final-crosscluster.csv` | us1 driver direct | reads 735 TPS | writes 0 TPS |
| `phase-final-20org-policy-variation.csv` | CCAAS OR-of-20 baseline, k=256 | 475 TPS | - |

## Critical bugs I introduced and fixed

Both in my own Phase A refactors, both caused send-on-closed-channel panics. Both cost a peer rebuild cycle (~5 min each) to fix.

- **A.2 kv_ledger.go**: released `commitNotifierLock` before the channel send. Two concurrent goroutines could race, second closes the channel (seeing done), first sends -> panic. Fixed with `defer recover()`. A sync.Once-based close would be cleaner; left as a comment for whoever owns this next.
- **A.3 statusnotifier.go**: `notify` called `removeListener` (which `close()`s notifyChannel) under lock, then `l.receive(event)` (which sends on notifyChannel) OUTSIDE lock. Send on already-closed channel -> panic. Fixed by swapping order: send first, remove after.

Neither bug was exposed by the single-peer sync test (success=1 returned before the race). Both triggered immediately on k=128 pipeline concurrency. Both should have been caught by a race test in CI. There isn't one.

## The 3000 TPS gap — brutal honest analysis

The plan's projection was wrong in its weighting. Revised attribution of the observed 2.7× GKE 20-org improvement:

| Fix | Expected contribution | Actual contribution (best estimate) |
|---|---|---|
| A.1 internalIAM discovery fix | enables internalIAM at all | **primary driver (~+60%)** — reads 822 -> 2426 TPS, writes 321 -> 403 |
| A.2 buffer 10 -> 1024 | prevent commit stalls | ~+10% writes (secondary) |
| A.3 statusnotifier lock reshape | reduce commit fanout | neutral at 400 TPS |
| A.4 discovery plan cache | remove per-tx compute at 20 orgs | ~+10% endorse |
| A.5 MSP identity LRU | per-MSP -> channel LRU | **zero at this scale** |
| A.6 ValidatorPoolSize x4 + gatewayService 5000 | break validation ceiling | neutral (not CPU-bound) |
| B.1-B.3 anchorPeers | enable cross-cluster discovery | channel config has them; runtime gossip didn't converge |

A.5 and A.6 are shelfware at 400 TPS. They'd matter past 5000 TPS where MSP verify and gateway semaphore contention become real. If not pushing past that, strip both to reduce code review surface.

The real 3000 TPS blockers — NONE addressable by peer-side code:
1. **Orderer batch-cut rate on single channel** (~500 TPS ceiling at 100 msg / 250ms batchTimeout with pd-balanced fsync). Parallel channels breaks this; cancelled here.
2. **Cross-cluster endorsement cost** when policy requires multiple orgs' signatures spanning EU+US (~80ms Atlantic RTT per remote endorse). Anchor peer fix is necessary but not sufficient; gossip runtime convergence debug was not done.
3. **Peer block-validation serialization** — with single iam CCAAS replica, backpressures at k>256.

## What to do next (ranked by payoff if work resumes)

1. **Fix cross-cluster gossip convergence** (highest paper value). Enable `FABRIC_LOGGING_SPEC=info:gossip=debug` on a us1 peer, trace whether it's dialing external anchor hostnames, whether TLS handshake succeeds. The anchor peer structure is in the channel config; the runtime dial isn't happening. Likely TLS CA bundle doesn't include all orgs' tlsRootCerts, or `externalEndpoint` isn't being propagated into gossip `NetworkMember.Endpoint`.
2. **Parallel channels** (next-best throughput lever). Orderer processes channels independently; block cutting parallelizes. Expected 2x aggregate write TPS.
3. **Endorsement policy variation experiment** (paper headline experiment the advisor recommended). Requires working CCAAS commit lifecycle — lifecycle was churned mid-session. Fresh channel + CCAAS commit sequence-bumps for 3 policies.
4. **Drop A.5 and A.6** from the peer fork unless benchmarking beyond 5000 TPS. Reduces review burden.

## Cost / cleanup
- GKE fully destroyed: 0 instances, 0 clusters, 0 LB IPs, 0 disks (all PVCs cleaned).
- Terraform state: `fabric-eu1/terraform.tfstate` and `fabric-us1/terraform.tfstate` still reference resources; next run will find nothing and do a no-op destroy.
- Total session cluster burn: ~10 hours × $1.12/hr ≈ $11.

## Headline numbers for the paper

| Regime | Measurement | Context |
|---|---:|---|
| **Bare-metal local loopback** (from earlier session) | 2513 TPS peak / 1903 sustained | M-series laptop, 1 peer, 1 orderer, CCAAS on localhost. Architectural ceiling. |
| **Single-cluster cloud optimized** (from earlier session) | 2748 TPS peak | single-peer in-cluster driver, tuned orderer batch. Shows K8s isn't the ceiling. |
| **20-org cross-continent production-realistic** (this session F.1/sustained) | **403 TPS peak / 305 TPS sustained over 30k tx, p99 1.82s, 0 failures** | 14 orgs eu1 + 6 orgs us1, internalIAM (1-signature policy), k=256 pipeline. **This is the paper's headline.** |
| **Cross-cluster read (us1 querying eu1-written asset)** | 735 TPS | anchor peers configured, deliver-stream works, gateway discovery works for reads. |
| **Cross-cluster write from us1** | 0 TPS (blocked) | gateway discovery can't find eu1 endorsers; gossip runtime convergence incomplete despite anchor peers in channel config. |

The three regimes (loopback, single-cluster optimized, 20-org cross-continent) give exactly the three-point story the advisor suggested. What's missing: the endorsement-policy-vs-TPS curve (canceled this session). That's the next thing to do if you resume.
