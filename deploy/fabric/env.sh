#!/usr/bin/env bash
# Environment variables for bevel-operator-fabric deployment
# Reference: https://hyperledger-bevel.github.io/bevel-operator-fabric/

ENV_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# PHASE C: DBM peer 3.1.4 restored (orderer stays 2.5.9 for operator compat)
# Custom DBM-modified Fabric 3.1.4 peer (blockmatrix storage, ccaas_builder)
# Built from fabric/ repo on redledger-3.1 branch
export PEER_IMAGE=ttl.sh/redledger-peer
export PEER_VERSION=24h

# Standard Fabric 2.5.9 orderer (compatible with hlf-operator v1.13.0)
# Orderer doesn't use blockmatrix; protobuf wire format is backward compatible
export ORDERER_IMAGE=hyperledger/fabric-orderer
export ORDERER_VERSION=2.5.9

# Standard Fabric CA (unchanged -- DBM modifications are only in peer/orderer)
export CA_IMAGE=hyperledger/fabric-ca
export CA_VERSION=1.5.15

# Storage class (GKE default SSD)
export SC_NAME=standard-rwo

# Namespace
export NS=default

# Kubeconfig paths (absolute, safe to run from any CWD)
export KUBECONFIG_EU1="${ENV_DIR}/../terraform/fabric-eu1/kubeconfig.yaml"
export KUBECONFIG_EU2="${ENV_DIR}/../terraform/fabric-eu2/kubeconfig.yaml"
export KUBECONFIG_US1="${ENV_DIR}/../terraform/fabric-us1/kubeconfig.yaml"

# Cross-cluster topology (2-region)
# fabric-eu1 (europe-west1): Org1 (peers) + OrdererEU1 (3-node Raft)
# fabric-us1 (us-east1):     Org2 (peers)
#
# fabric-eu2 (europe-north1) dropped: zonal n2-standard-4 capacity
# exhausted across europe-north1-a + -b during this provisioning
# window (ZONE_RESOURCE_POOL_EXHAUSTED, 30+ min retry timeouts).
# Cross-region story preserved with 2 clusters on 2 continents.
