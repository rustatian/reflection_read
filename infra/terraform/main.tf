# Cloud Resource Manager must be active before enabling dependent APIs and reading project metadata.
resource "google_project_service" "cloudresourcemanager" {
  project                    = var.project_id
  service                    = "cloudresourcemanager.googleapis.com"
  disable_on_destroy         = false
  disable_dependent_services = false
}

data "google_project" "current" {
  project_id = var.project_id

  depends_on = [google_project_service.cloudresourcemanager]
}

resource "google_project_service" "apis" {
  for_each = local.enabled_apis

  project                    = var.project_id
  service                    = each.key
  disable_on_destroy         = false
  disable_dependent_services = false

  depends_on = [google_project_service.cloudresourcemanager]
}
