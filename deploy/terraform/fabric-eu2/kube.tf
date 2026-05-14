variable "project_id" {
  description = "GCP project ID"
  type        = string
}

locals {
  cluster_name = "fabric-eu2"
  region       = "europe-north1"
  # europe-north1-a AND -b both hit ZONE_RESOURCE_POOL_EXHAUSTED for
  # n2-standard-4 in this provisioning window. -c is the third sibling
  # zone in the same region; same RTT to eu1/us1, different capacity pool.
  # If -c is also exhausted, fall back by switching to europe-west4-a
  # (Netherlands, more reliable n2 capacity, +5ms RTT to eu1).
  zone         = "europe-north1-c"
  node_count   = 2

  node_cidr    = "10.11.0.0/24"
  pod_cidr     = "10.40.0.0/16"
  service_cidr = "10.50.0.0/20"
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
    # n2-standard-4; see fabric-eu1/kube.tf for quota rationale.
    # Local-NVMe SSD removed; hits SSD_TOTAL_GB regional quota.
    machine_type = "n2-standard-4"
    disk_size_gb = 50
    disk_type    = "pd-balanced"

    oauth_scopes = [
      "https://www.googleapis.com/auth/cloud-platform",
    ]

    labels = {
      "workload" = "fabric"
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
