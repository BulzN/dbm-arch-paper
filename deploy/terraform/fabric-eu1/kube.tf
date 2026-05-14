variable "project_id" {
  description = "GCP project ID"
  type        = string
}

locals {
  cluster_name = "fabric-eu1"
  region       = "europe-west1"
  zone         = "europe-west1-b"
  # 4 nodes so the 4-peer same-zone TPS benchmark can pin each peer to
  # a separate VM (pod anti-affinity on hostname). Operator/CA/orderer
  # pods co-locate with peers; each n2-standard-4 has 4 vCPU headroom.
  node_count   = 4

  node_cidr    = "10.10.0.0/24"
  pod_cidr     = "10.20.0.0/16"
  service_cidr = "10.30.0.0/20"
}

terraform {
  required_version = ">= 1.5.0"
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = ">= 5.0.0"
    }
  }
}

provider "google" {
  project = var.project_id
  region  = local.region
}

resource "google_project_service" "apis" {
  for_each = toset([
    "container.googleapis.com",
    "compute.googleapis.com",
  ])
  service            = each.value
  disable_on_destroy = false
}

resource "google_compute_network" "vpc" {
  name                    = "${local.cluster_name}-vpc"
  auto_create_subnetworks = false
  depends_on              = [google_project_service.apis]
}

resource "google_compute_subnetwork" "subnet" {
  name          = "${local.cluster_name}-subnet"
  ip_cidr_range = local.node_cidr
  region        = local.region
  network       = google_compute_network.vpc.id

  secondary_ip_range {
    range_name    = "pods"
    ip_cidr_range = local.pod_cidr
  }
  secondary_ip_range {
    range_name    = "services"
    ip_cidr_range = local.service_cidr
  }
}

resource "google_container_cluster" "primary" {
  name     = local.cluster_name
  location = local.zone

  network    = google_compute_network.vpc.id
  subnetwork = google_compute_subnetwork.subnet.id

  remove_default_node_pool = true
  initial_node_count       = 1
  deletion_protection      = false

  # Dataplane V2 (Cilium / eBPF). Bypasses the iptables-based kube-proxy
  # datapath; measurable intra-cluster throughput win and lower CPU
  # overhead at high RPS. Required to be set at cluster creation.
  datapath_provider = "ADVANCED_DATAPATH"

  ip_allocation_policy {
    cluster_secondary_range_name  = "pods"
    services_secondary_range_name = "services"
  }

  release_channel {
    channel = "STABLE"
  }

  depends_on = [google_project_service.apis]
}

resource "google_container_node_pool" "fabric_agents" {
  name     = "fabric-agents"
  location = local.zone
  cluster  = google_container_cluster.primary.name

  node_count = local.node_count

  node_config {
    # n2-standard-4: 4 vCPU / 16 GB RAM. Peers + CAs land here.
    # Orderer workload is pinned to the c3-standard-8 `fabric-orderers`
    # pool below via nodeSelector on the FabricOrdererNode CRs.
    machine_type = "n2-standard-4"
    disk_size_gb = 50
    disk_type    = "pd-balanced"

    oauth_scopes = [
      "https://www.googleapis.com/auth/cloud-platform",
    ]

    labels = {
      "workload" = "fabric"
      "role"     = "agents"
    }
  }
}

# Dedicated orderer pool: n2-standard-8 (2x CPU vs n2-standard-4 used
# for peers) + local NVMe SSD for orderer WAL/ledger disk. Orderer
# commit latency is CPU-sensitive (Raft round under load) and
# fsync-sensitive (block write); the n2-4/pd-balanced combo caps the
# channel at ~588 write TPS on a fresh ledger and drops to ~440 after
# 50k writes as LevelDB compactions compete with PD-balanced. Local
# NVMe fsync is ~100us vs pd-ssd ~1-3ms, removing the commit-path
# disk stall entirely. n2-standard-8 chosen over c3-standard-8 because
# c3 does not support attached local SSDs; only c3-<size>-lssd variants
# do, and those exceed our C3_CPUS=8 quota.
#
# Quota notes (at apply time): N2_CPUS europe-west1 = 16/200 (fits +8).
# CPUS_ALL_REGIONS = 24/32 -> reaches 32 exactly after this apply.
# LOCAL_SSD_TOTAL_GB is effectively unlimited on this project.
resource "google_container_node_pool" "fabric_orderers" {
  name     = "fabric-orderers"
  location = local.zone
  cluster  = google_container_cluster.primary.name

  node_count = 1

  node_config {
    machine_type = "n2-standard-8"
    disk_size_gb = 50
    # pd-standard (HDD) for boot disk: SSD_TOTAL_GB regional quota is 250
    # and pd-balanced counts against it (already ~215 used). Boot disk is
    # for the OS image and container layers only; the orderer's hot path
    # (WAL, block files, LevelDB) lives on the local NVMe SSD attached
    # below, which is on a separate unlimited quota.
    disk_type    = "pd-standard"

    # One 375 GB local NVMe attached; exposed as a raw block device at
    # /mnt/disks/ssd-nvme0. The orderer Deployment hostPath-mounts this
    # for /var/hyperledger/production. Ephemeral by design: if the c3
    # node reboots, the local SSD wipes and the orderer must resync from
    # its Raft peers. In this benchmark all 3 orderers co-locate on the
    # same c3 node (quota-bound), so a reboot is a Raft cold start — fine
    # for benchmark, not production.
    ephemeral_storage_local_ssd_config {
      local_ssd_count = 1
    }

    oauth_scopes = [
      "https://www.googleapis.com/auth/cloud-platform",
    ]

    labels = {
      "workload" = "fabric"
      "role"     = "orderer"
    }

    taint {
      key    = "dedicated"
      value  = "orderer"
      effect = "NO_SCHEDULE"
    }
  }
}

output "cluster_name" {
  value = google_container_cluster.primary.name
}

output "zone" {
  value = local.zone
}

output "project_id" {
  value = var.project_id
}
