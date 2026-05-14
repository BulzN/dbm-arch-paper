# Firewall rules that make the Fabric cross-cluster routing explicit.
#
# Cross-cluster model: peer pods in one region reach orderer / peer pods
# in other regions via the Istio ingressgateway LoadBalancer's PUBLIC IP
# over port 443 (TLS PASSTHROUGH + sslip.io DNS). There is NO private
# VPC-to-VPC routing between our 3 regional VPCs; every packet hits the
# internet. The firewall rules below make that contract auditable.
#
# GKE Dataplane V2 auto-creates intra-cluster pod/service-allow rules;
# the rules below are defense-in-depth (fabric-internal) and public
# surface documentation (fabric-lb-https, iap-ssh).

resource "google_compute_firewall" "fabric_lb_https" {
  name        = "${local.cluster_name}-fabric-lb-https"
  network     = google_compute_network.vpc.name
  description = "Public ingress on 443 for Istio LoadBalancer (cross-cluster Fabric traffic)"

  allow {
    protocol = "tcp"
    ports    = ["443"]
  }

  # Open to all; this is the public face of the cross-cluster peer/orderer
  # communication. If you want to restrict to known peer node IPs after
  # the clusters are up, rerun with a narrower source_ranges.
  source_ranges = ["0.0.0.0/0"]
}

resource "google_compute_firewall" "iap_ssh" {
  name        = "${local.cluster_name}-iap-ssh"
  network     = google_compute_network.vpc.name
  description = "Allow gcloud compute ssh via Identity-Aware Proxy range"

  allow {
    protocol = "tcp"
    ports    = ["22"]
  }

  # IAP's IP range is constant and documented; this lets you `gcloud
  # compute ssh` into any node for debugging without opening port 22
  # to the internet.
  source_ranges = ["35.235.240.0/20"]
}

resource "google_compute_firewall" "fabric_internal" {
  name        = "${local.cluster_name}-fabric-internal"
  network     = google_compute_network.vpc.name
  description = "Intra-VPC allow: node/pod/service CIDRs can talk freely (TCP/UDP/ICMP)"

  allow { protocol = "tcp" }
  allow { protocol = "udp" }
  allow { protocol = "icmp" }

  source_ranges = [
    local.node_cidr,
    local.pod_cidr,
    local.service_cidr,
  ]
}
