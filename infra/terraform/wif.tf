resource "google_iam_workload_identity_pool" "github" {
  workload_identity_pool_id = "github-actions"
  display_name              = "GitHub Actions"
  description               = "OIDC workload identity pool for GitHub Actions."

  depends_on = [
    google_project_service.apis["iam.googleapis.com"],
    google_project_service.apis["sts.googleapis.com"],
  ]
}

resource "google_iam_workload_identity_pool_provider" "github" {
  workload_identity_pool_id          = google_iam_workload_identity_pool.github.workload_identity_pool_id
  workload_identity_pool_provider_id = "github-oidc"
  display_name                       = "GitHub OIDC"
  description                        = "OIDC provider restricted to the Reflection Read GitHub repository."

  attribute_mapping = {
    "google.subject"                = "assertion.sub"
    "attribute.actor"               = "assertion.actor"
    "attribute.ref"                 = "assertion.ref"
    "attribute.repository"          = "assertion.repository"
    "attribute.repository_id"       = "assertion.repository_id"
    "attribute.repository_owner"    = "assertion.repository_owner"
    "attribute.repository_owner_id" = "assertion.repository_owner_id"
  }

  attribute_condition = "assertion.repository == '${var.github_repository}' && assertion.repository_id == '${var.github_repository_id}'"

  oidc {
    issuer_uri = "https://token.actions.githubusercontent.com"
  }
}

resource "google_service_account" "github_deployer" {
  account_id   = "reflection-read-deployer"
  display_name = "Reflection Read GitHub Actions Deployer"

  depends_on = [google_project_service.apis["iam.googleapis.com"]]
}

# Restrict deployer impersonation via attribute.ref because GitHub enables use_immutable_subject on sub.
resource "google_service_account_iam_member" "github_deployer_wif" {
  service_account_id = google_service_account.github_deployer.name
  role               = "roles/iam.workloadIdentityUser"
  member             = "principalSet://iam.googleapis.com/${google_iam_workload_identity_pool.github.name}/attribute.ref/refs/heads/${var.github_deploy_branch}"
}

resource "google_artifact_registry_repository_iam_member" "github_deployer_ar_writer" {
  location   = google_artifact_registry_repository.backend.location
  repository = google_artifact_registry_repository.backend.repository_id
  role       = "roles/artifactregistry.writer"
  member     = google_service_account.github_deployer.member
}

# roles/run.admin is required to manage services/jobs and set public invoker IAM on Cloud Run.
resource "google_project_iam_member" "github_deployer_run_admin" {
  project = var.project_id
  role    = "roles/run.admin"
  member  = google_service_account.github_deployer.member

  depends_on = [google_project_service.cloudresourcemanager]
}

resource "google_service_account_iam_member" "github_deployer_act_as_api" {
  service_account_id = google_service_account.api.name
  role               = "roles/iam.serviceAccountUser"
  member             = google_service_account.github_deployer.member
}

resource "google_service_account_iam_member" "github_deployer_act_as_migrator" {
  service_account_id = google_service_account.migrator.name
  role               = "roles/iam.serviceAccountUser"
  member             = google_service_account.github_deployer.member
}

resource "google_compute_subnetwork_iam_member" "github_deployer_subnet_user" {
  region     = google_compute_subnetwork.cloud_run.region
  subnetwork = google_compute_subnetwork.cloud_run.name
  role       = "roles/compute.networkUser"
  member     = google_service_account.github_deployer.member
}

resource "google_project_iam_member" "github_deployer_network_viewer" {
  project = var.project_id
  role    = "roles/compute.networkViewer"
  member  = google_service_account.github_deployer.member

  depends_on = [google_project_service.cloudresourcemanager]
}
