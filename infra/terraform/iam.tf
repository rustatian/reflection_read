resource "google_service_account" "api" {
  account_id   = "reflection-read-api"
  display_name = "Reflection Read Cloud Run API"

  depends_on = [google_project_service.apis["iam.googleapis.com"]]
}

resource "google_service_account" "migrator" {
  account_id   = "reflection-read-migrator"
  display_name = "Reflection Read DB Migrator"

  depends_on = [google_project_service.apis["iam.googleapis.com"]]
}

resource "google_service_account" "tasks_invoker" {
  account_id   = "reflection-read-tasks-invoker"
  display_name = "Reflection Read Cloud Tasks Invoker"

  depends_on = [google_project_service.apis["iam.googleapis.com"]]
}

resource "google_project_service_identity" "aiplatform" {
  provider = google-beta

  project = var.project_id
  service = "aiplatform.googleapis.com"

  depends_on = [google_project_service.apis["aiplatform.googleapis.com"]]
}

resource "google_storage_bucket_iam_member" "api_user_media_rw" {
  bucket = google_storage_bucket.user_media.name
  role   = "roles/storage.objectUser"
  member = google_service_account.api.member
}

resource "google_storage_bucket_iam_member" "api_catalog_covers_rw" {
  bucket = google_storage_bucket.catalog_covers.name
  role   = "roles/storage.objectUser"
  member = google_service_account.api.member
}

resource "google_storage_bucket_iam_member" "aiplatform_audio_viewer" {
  bucket = google_storage_bucket.user_media.name
  role   = "roles/storage.objectViewer"
  member = google_project_service_identity.aiplatform.member

  condition {
    title       = "Audio objects under users prefix only"
    description = "Allow Vertex AI read-only access only to .m4a audio objects under users/."
    expression  = "resource.type == \"storage.googleapis.com/Object\" && resource.name.startsWith(\"projects/_/buckets/${google_storage_bucket.user_media.name}/objects/users/\") && resource.name.endsWith(\".m4a\")"
  }
}

# Required for IAM signBlob calls that mint V4 Signed PUT and GET URLs on Cloud Run.
resource "google_service_account_iam_member" "api_self_token_creator" {
  service_account_id = google_service_account.api.name
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = google_service_account.api.member
}

# Required for Cloud Tasks to attach an OIDC token using tasks_invoker.
resource "google_service_account_iam_member" "api_impersonate_tasks_invoker" {
  service_account_id = google_service_account.tasks_invoker.name
  role               = "roles/iam.serviceAccountUser"
  member             = google_service_account.api.member
}

resource "google_cloud_tasks_queue_iam_member" "api_tasks_enqueuer" {
  location = google_cloud_tasks_queue.ai_jobs.location
  name     = google_cloud_tasks_queue.ai_jobs.name
  role     = "roles/cloudtasks.enqueuer"
  member   = google_service_account.api.member
}

resource "google_project_iam_member" "api_aiplatform_user" {
  project = var.project_id
  role    = "roles/aiplatform.user"
  member  = google_service_account.api.member

  depends_on = [google_project_service.cloudresourcemanager]
}

resource "google_project_iam_member" "api_cloudsql_client" {
  project = var.project_id
  role    = "roles/cloudsql.client"
  member  = google_service_account.api.member

  depends_on = [google_project_service.cloudresourcemanager]
}

resource "google_project_iam_member" "migrator_cloudsql_client" {
  project = var.project_id
  role    = "roles/cloudsql.client"
  member  = google_service_account.migrator.member

  depends_on = [google_project_service.cloudresourcemanager]
}

resource "google_secret_manager_secret_iam_member" "api_secret_accessor" {
  for_each = local.api_runtime_secrets

  secret_id = google_secret_manager_secret.shells[each.key].id
  role      = "roles/secretmanager.secretAccessor"
  member    = google_service_account.api.member
}

resource "google_secret_manager_secret_iam_member" "migrator_db_password" {
  secret_id = google_secret_manager_secret.shells["db-migrator-password"].id
  role      = "roles/secretmanager.secretAccessor"
  member    = google_service_account.migrator.member
}

resource "google_kms_crypto_key_iam_member" "api_user_dek" {
  crypto_key_id = google_kms_crypto_key.user_dek.id
  role          = "roles/cloudkms.cryptoKeyEncrypterDecrypter"
  member        = google_service_account.api.member
}
