# Timing side-channel analysis

## Sample sizes
- existing-asset probes: n = 200
- nonexistent-asset probes: n = 200

## Latency summary (ms)
| group | n | min | p50 | p95 | p99 | max | mean | stdev |
|---|---|---|---|---|---|---|---|---|
| exists | 200 | 123 | 136 | 151 | 172 | 493 | 138.77 | 26.03 |
| nonexistent | 200 | 31 | 35 | 39 | 68 | 91 | 35.97 | 5.62 |

## Mann-Whitney U test

- U statistic: 40000.00
- p-value (two-sided): 3.26e-67
- rank-biserial effect size: -1.0000

**Result:** p < 0.05; latencies are STATISTICALLY DISTINGUISHABLE.
This is a measurable timing side channel of magnitude ~102.8 ms.
Mitigation: add constant-time existence check in DeleteAssetErasure that reads state and does identical work whether or not the asset exists.
