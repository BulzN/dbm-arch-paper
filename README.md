# DBM-Hyperledger Fabric -- GDPR-aligned IAM

Reproducibility artefacts for the paper *"Analysis of a Modified Hyperledger
Fabric Blockchain Architecture for GDPR-Compliant Identity and Access
Management"* (MDPI **Information** 2026, manuscript 4243889).

The manuscript LaTeX source and reviewer-response correspondence are held
privately by the authors during peer review and will be added to this
repository upon publication. Everything else needed to reproduce the
quantitative results is in the directories below.

## Repository layout

| Directory                    | Contents                                                                                       |
| ---------------------------- | ---------------------------------------------------------------------------------------------- |
| `chaincode/iam/`             | IAM chaincode (Go): erasure-aware RBAC/ABAC, audit-namespace guard, rate-limited deletion      |
| `chameleon-comparison/`      | Go microbenchmarks: DBM-SHA256 vs P-256 / Krawczyk-Rabin chameleon hashing                     |
| `formal-verification/`       | TLA+ specification and TLC bounded model-check outputs (4-org, 3-asset, Q=3)                   |
| `security-tests/`            | Threat model and reproducible attack experiments                                               |
| `tps-driver/`                | Load generator (Go) for the throughput / latency runs                                          |
| `caliper-config/`            | Hyperledger Caliper configs and workloads                                                      |
| `deploy/fabric/`             | Bash scripts for Bevel-operator deployment of the 20-org cross-region network                  |
| `deploy/terraform/`          | Terraform IaC for the two regional GKE clusters (state and credentials are git-ignored)        |
| `benchmark-results/`         | Raw CSVs and JSON for every Phase-1 and Phase-2 measurement reported in the paper              |
| `benchmark-results/figures/` | Rendered figure PDFs (regenerable via the scripts in `scripts/`)                               |
| `architecture/`              | D2 topology sources, rendered SVG/PDF panels, Kubernetes resource icons (CNCF, Apache-2.0)     |
| `scripts/`                   | Figure and table generators (`make_figures.py`, `make_risk_tables.py`)                         |
| `patches/`                   | Patches against upstream Hyperledger Fabric, Bevel operator, and NIST blockmatrix              |

## Reproducing the paper's results

| Paper artefact                       | Source                                                                              |
| ------------------------------------ | ----------------------------------------------------------------------------------- |
| Figures 7-10 (topology)              | `architecture/fig_topo_{a,b,c,d}.d2` -- render with D2 then `rsvg-convert -f pdf`   |
| Tables 5-7 (risk-score)              | `scripts/make_risk_tables.py`                                                       |
| Section 4.3.8 DBM-vs-chameleon       | `chameleon-comparison/*_bench_test.go` -- `go test -bench=.`                        |
| Appendix B TLA+                      | `formal-verification/MC.cfg`, `formal-verification/MC4x3.cfg`                       |
| Section 3.3.3 threat-model rows      | `security-tests/local/run-*.sh`                                                     |
| Section 4.3.6 305 TPS cross-region   | `deploy/` plus `tps-driver/`                                                        |

## Quick start

```bash
# 1. Apply upstream patches (see patches/README.md)
git clone https://github.com/hyperledger/fabric.git
cd fabric && git checkout v2.5.9 && git apply ../patches/fabric/*.patch && cd ..

git clone https://github.com/hyperledger-bevel/bevel-operator-fabric.git
cd bevel-operator-fabric && git apply ../patches/bevel-operator-fabric/*.patch && cd ..

# 2. Provision the clusters (set your own GCP project_id in kube.tf first)
cd deploy/terraform/fabric-eu1 && terraform init && terraform apply
cd ../fabric-us1 && terraform init && terraform apply

# 3. Deploy the Fabric network and chaincode
cd ../../fabric
./01-install-operator.sh
./02-deploy-cas.sh
./04-deploy-peers.sh
./05-deploy-orderers.sh
./06-create-channels-v2.sh
./07-deploy-chaincode-v2.sh

# 4. Run benchmarks
cd ../../tps-driver
go run . -peerhosts <host_list> -k 256 -duration 5m
```

## Citation

Bulzan, A.; Botez, R.; Dobrota, V. *Analysis of a Modified Hyperledger Fabric Blockchain Architecture for GDPR-Compliant Identity and Access Management*. **Information** 2026 (in press).

Full BibTeX will be added on publication.

## License

Apache-2.0 -- see `LICENSE`. Upstream code retains its original licence terms; the patches in `patches/` are released under the same licence as the upstream project they apply to.
