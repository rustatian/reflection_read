resource "google_secret_manager_secret" "shells" {
  for_each = local.secret_shells

  secret_id = each.key

  replication {
    user_managed {
      replicas {
        location = var.region
      }
    }
  }

  depends_on = [google_project_service.apis["secretmanager.googleapis.com"]]
}
