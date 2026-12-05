output "api_service_account_email" {
  description = "Email address of the Cloud Run API service account."
  value       = google_service_account.api.email
}

output "artifact_registry_repository_url" {
  description = "Docker repository URL in Artifact Registry."
  value       = "${var.region}-docker.pkg.dev/${var.project_id}/${google_artifact_registry_repository.backend.repository_id}"
}

output "billing_budget_name" {
  description = "Resource name of the monthly Cloud Billing budget."
  value       = google_billing_budget.monthly.name
}

output "catalog_covers_bucket_name" {
  description = "Name of the read-only catalog cover GCS bucket."
  value       = google_storage_bucket.catalog_covers.name
}

output "cloud_run_subnet_id" {
  description = "ID of the VPC subnet for Cloud Run Direct VPC Egress."
  value       = google_compute_subnetwork.cloud_run.id
}

output "db_connection_name" {
  description = "Cloud SQL connection name."
  value       = google_sql_database_instance.main.connection_name
}

output "db_name" {
  description = "Application PostgreSQL database name."
  value       = google_sql_database.app.name
}

output "db_private_ip" {
  description = "Private IP address of the Cloud SQL PostgreSQL instance."
  value       = google_sql_database_instance.main.private_ip_address
}

output "github_deployer_service_account_email" {
  description = "Email address of the GitHub Actions deployment service account."
  value       = google_service_account.github_deployer.email
}

output "github_workload_identity_provider_name" {
  description = "Full resource name of the GitHub Actions Workload Identity Provider."
  value       = google_iam_workload_identity_pool_provider.github.name
}

output "migrator_service_account_email" {
  description = "Email address of the database migration Cloud Run Job service account."
  value       = google_service_account.migrator.email
}

output "secret_ids" {
  description = "Map of Secret Manager shell names to their full resource IDs."
  value       = { for k, v in google_secret_manager_secret.shells : k => v.id }
}

output "user_media_bucket_name" {
  description = "Name of the private user media GCS bucket."
  value       = google_storage_bucket.user_media.name
}

output "vpc_network_id" {
  description = "ID of the VPC network."
  value       = google_compute_network.main.id
}
