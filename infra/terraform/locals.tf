locals {
  common_labels = {
    app         = "reflection-read"
    environment = var.environment
    managed_by  = "terraform"
  }

  enabled_apis = toset([
    "aiplatform.googleapis.com",
    "artifactregistry.googleapis.com",
    "billingbudgets.googleapis.com",
    "cloudbilling.googleapis.com",
    "cloudkms.googleapis.com",
    "cloudtasks.googleapis.com",
    "compute.googleapis.com",
    "iam.googleapis.com",
    "iamcredentials.googleapis.com",
    "run.googleapis.com",
    "secretmanager.googleapis.com",
    "servicenetworking.googleapis.com",
    "serviceusage.googleapis.com",
    "sqladmin.googleapis.com",
    "storage.googleapis.com",
    "sts.googleapis.com",
  ])

  secret_shells = toset([
    "apple-private-key",
    "db-app-password",
    "db-migrator-password",
    "isbndb-api-key",
    "jwt-signing-key",
    "revenuecat-api-key",
    "revenuecat-webhook-secret",
    "token-encryption-key",
  ])

  api_runtime_secrets = setsubtract(local.secret_shells, toset(["db-migrator-password"]))

  private_service_address       = split("/", var.private_service_cidr)[0]
  private_service_prefix_length = tonumber(split("/", var.private_service_cidr)[1])

  user_media_bucket_name     = "${var.project_id}-user-media"
  catalog_covers_bucket_name = "${var.project_id}-catalog-covers"
}
