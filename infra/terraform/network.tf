resource "google_compute_network" "main" {
  name                    = "${var.project_id}-vpc"
  auto_create_subnetworks = false
  routing_mode            = "REGIONAL"

  depends_on = [google_project_service.apis["compute.googleapis.com"]]
}

resource "google_compute_subnetwork" "cloud_run" {
  name                     = "${var.project_id}-cloud-run"
  region                   = var.region
  network                  = google_compute_network.main.id
  ip_cidr_range            = var.cloud_run_subnet_cidr
  private_ip_google_access = true
}

resource "google_compute_global_address" "private_service_range" {
  name          = "${var.project_id}-sql-psa"
  purpose       = "VPC_PEERING"
  address_type  = "INTERNAL"
  address       = local.private_service_address
  prefix_length = local.private_service_prefix_length
  network       = google_compute_network.main.id
}

resource "google_service_networking_connection" "private_vpc_connection" {
  network                 = google_compute_network.main.id
  service                 = "servicenetworking.googleapis.com"
  reserved_peering_ranges = [google_compute_global_address.private_service_range.name]
  deletion_policy         = "ABANDON"

  depends_on = [google_project_service.apis["servicenetworking.googleapis.com"]]
}
