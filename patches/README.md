# Upstream patches

This directory holds the patch files that, when applied to the upstream
projects, reproduce the modifications used in the paper. Each
sub-directory targets one upstream project; the patches are applied
against the tag listed below.

## `patches/fabric/` -- Hyperledger Fabric peer / orderer modifications

Upstream: <https://github.com/hyperledger/fabric>
Target tag: `v2.5.9`

To reproduce:

```bash
git clone https://github.com/hyperledger/fabric.git
cd fabric
git checkout v2.5.9
git apply <path-to-this-repo>/patches/fabric/*.patch
```

A single aggregate patch (`00-redledger-aggregate.patch`) bundles every modification on top of the upstream tag, covering the six items described in Section 3.5 (Fabric Core Patches for DBM Compatibility) of the paper: lifecycle-cache `InternalChaincodePolicyAsBytes` wiring, commit-notification buffer + race fix, gateway status-notifier ordering, discovery endorsement-cache LRU, MSP identity-deserialisation LRU, and validator-pool / gateway-service concurrency bumps.

| Patch | Concern |
|---|---|
| 01-lifecycle-cache-internaliam.patch  | Wire `InternalChaincodePolicyAsBytes` into the discovery cache so `CORE_PEER_CHAINCODE_INTERNALIAM_ENABLED=true` is honoured on committed channels |
| 02-kv-ledger-commit-buffer.patch      | Increase commit-notification buffer (10 -> 1024) + race fix |
| 03-statusnotifier-race.patch          | Send-before-remove ordering on the gateway status notifier |
| 04-endorsement-cache.patch            | LRU of endorsement descriptors with TTL |
| 05-msp-identity-cache.patch           | LRU identity-deserialisation cache at the MSP manager |
| 06-validator-pool-gateway-limit.patch | Bump `ValidatorPoolSize` and gateway-service concurrency |

## `patches/bevel-operator-fabric/` -- operator extensions

Upstream: <https://github.com/hyperledger-bevel/bevel-operator-fabric>
Target tag: `v1.13.0`

To reproduce:

```bash
git clone https://github.com/hyperledger-bevel/bevel-operator-fabric.git
cd bevel-operator-fabric
git checkout v1.13.0
git apply <path-to-this-repo>/patches/bevel-operator-fabric/*.patch
```

A single aggregate patch (`00-redledger-aggregate.patch`) covers (i) anchor-peer mapping on the FabricMainChannel CRD, (ii) relaxed FabricIdentity minLength validation on affiliation and enrolment fields, and (iii) the chaincode-lifecycle CRD manifests that were missing from the Helm chart and caused an operator crash loop at deployment time.

## `patches/blockmatrix/` -- NIST reference implementation

Upstream: <https://github.com/usnistgov/blockmatrix>
Target: HEAD as of the commit cited in the paper

To reproduce:

```bash
git clone https://github.com/usnistgov/blockmatrix.git
cd blockmatrix
git apply <path-to-this-repo>/patches/blockmatrix/01-input-validation-error-handling.patch
```

The patch adds input validation in `Create()` (rejects non-positive
`Dimension`) and propagates the error from `fillDiagonalWithRandomData`
rather than swallowing it. 45 lines, no functional change to the
underlying matrix algorithm.

## How to regenerate the patches

If you reproduce the work locally and want to refresh a patch set from
your own working tree, run inside the cloned upstream repo:

```bash
git format-patch <upstream-tag> --output-directory <path-to-this-repo>/patches/<project>/
```

The `<upstream-tag>` values are the same ones listed in the per-project
sections above (`v2.5.9`, `v1.13.0`, or the NIST commit reference).
