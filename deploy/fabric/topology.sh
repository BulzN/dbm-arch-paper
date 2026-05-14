#!/usr/bin/env bash
# Topology configuration for Fabric deployment
# Change TOPOLOGY below to switch between minimal/medium/full scale

TOPOLOGY="${TOPOLOGY:-minimal}"

case "$TOPOLOGY" in
  solo)
    # PHASE B triage: 2 orgs co-located on eu1, 3-node Raft orderer, 1 cluster
    CLUSTERS=("eu1")
    declare -A CLUSTER_KUBECONFIG=(
      [eu1]="$KUBECONFIG_EU1"
    )
    declare -A CLUSTER_ORGS=(
      [eu1]="org1 org2"
    )
    ORDERER_CLUSTER="eu1"
    ORDERER_ORG="orderer-eu1"
    ORDERER_MSP="OrdererEU1MSP"
    ORDERER_COUNT=3
    CHANNEL="iam-single"
    ;;

  minimal)
    # 2 orgs, 2 peers, 1 orderer org (3 nodes), 2 clusters (cross-continent)
    # eu2 (europe-north1) dropped: ZONE_RESOURCE_POOL_EXHAUSTED for n2-standard-4.
    CLUSTERS=("eu1" "us1")
    declare -A CLUSTER_KUBECONFIG=(
      [eu1]="$KUBECONFIG_EU1"
      [us1]="$KUBECONFIG_US1"
    )
    declare -A CLUSTER_ORGS=(
      [eu1]="org1"
      [us1]="org2"
    )
    ORDERER_CLUSTER="eu1"
    ORDERER_ORG="orderer-eu1"
    ORDERER_MSP="OrdererEU1MSP"
    ORDERER_COUNT=3
    CHANNEL="iam-single"
    ;;

  medium)
    # 4 orgs, 4 peers, 1 orderer org (3 nodes), 2 clusters (cross-continent).
    CLUSTERS=("eu1" "us1")
    declare -A CLUSTER_KUBECONFIG=(
      [eu1]="$KUBECONFIG_EU1"
      [us1]="$KUBECONFIG_US1"
    )
    declare -A CLUSTER_ORGS=(
      [eu1]="org1 org2"
      [us1]="org3 org4"
    )
    ORDERER_CLUSTER="eu1"
    ORDERER_ORG="orderer-eu1"
    ORDERER_MSP="OrdererEU1MSP"
    ORDERER_COUNT=3
    CHANNEL="iam-single"
    ;;

  full)
    # 20 orgs, 20 peers, 1 orderer org (3 nodes), 2 clusters (cross-continent).
    # Split 14/6 instead of 8/6/6: eu1 has 4 nodes (16 vCPU), us1 has 2 nodes
    # (8 vCPU). Peer density per node is similar to the previous 3-cluster
    # config (~2.3 peers/node on eu1, 3 peers/node on us1).
    CLUSTERS=("eu1" "us1")
    declare -A CLUSTER_KUBECONFIG=(
      [eu1]="$KUBECONFIG_EU1"
      [us1]="$KUBECONFIG_US1"
    )
    declare -A CLUSTER_ORGS=(
      [eu1]="org1 org2 org3 org4 org5 org6 org7 org8 org9 org10 org11 org12 org13 org14"
      [us1]="org15 org16 org17 org18 org19 org20"
    )
    ORDERER_CLUSTER="eu1"
    ORDERER_ORG="orderer-eu1"
    ORDERER_MSP="OrdererEU1MSP"
    ORDERER_COUNT=3
    CHANNEL="iam-single"
    ;;

  scale15)
    # 15 orgs, 15 peers, 1 orderer org (3 nodes), 2 clusters (cross-continent).
    CLUSTERS=("eu1" "us1")
    declare -A CLUSTER_KUBECONFIG=(
      [eu1]="$KUBECONFIG_EU1"
      [us1]="$KUBECONFIG_US1"
    )
    declare -A CLUSTER_ORGS=(
      [eu1]="org1 org2 org3 org4 org5 org6 org7 org8 org9 org10"
      [us1]="org11 org12 org13 org14 org15"
    )
    ORDERER_CLUSTER="eu1"
    ORDERER_ORG="orderer-eu1"
    ORDERER_MSP="OrdererEU1MSP"
    ORDERER_COUNT=3
    CHANNEL="iam-single"
    ;;

  *)
    echo "Unknown topology: $TOPOLOGY (use solo, minimal, medium, scale15, or full)"
    exit 1
    ;;
esac

# Helper: get DNS base for a cluster
get_dns_base() {
    local cluster=$1
    local kubeconfig="${CLUSTER_KUBECONFIG[$cluster]}"
    local ingress_ip
    ingress_ip=$(KUBECONFIG="$kubeconfig" kubectl get svc -n istio-system istio-ingressgateway \
        -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
    echo "${ingress_ip//./-}.sslip.io"
}

# Helper: get MSP ID for an org
get_msp_id() {
    local org=$1
    local name="${org^}"  # capitalize first letter
    echo "${name}MSP"
}

# Helper: get all orgs across all clusters
get_all_orgs() {
    for cluster in "${CLUSTERS[@]}"; do
        for org in ${CLUSTER_ORGS[$cluster]}; do
            echo "$org"
        done
    done
}

# Helper: find which cluster an org belongs to
get_org_cluster() {
    local target_org=$1
    for cluster in "${CLUSTERS[@]}"; do
        for org in ${CLUSTER_ORGS[$cluster]}; do
            if [ "$org" = "$target_org" ]; then
                echo "$cluster"
                return
            fi
        done
    done
}

echo "Topology: $TOPOLOGY"
echo "Clusters: ${CLUSTERS[*]}"
echo "Orderer: $ORDERER_ORG ($ORDERER_MSP) on $ORDERER_CLUSTER with $ORDERER_COUNT nodes"
for cluster in "${CLUSTERS[@]}"; do
    echo "  $cluster: ${CLUSTER_ORGS[$cluster]}"
done
