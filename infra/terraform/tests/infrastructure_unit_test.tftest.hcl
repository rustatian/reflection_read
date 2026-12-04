mock_provider "google" {
  mock_data "google_project" {
    defaults = {
      number     = "475346654586"
      project_id = "reflection-read"
    }
  }

  mock_resource "google_compute_network" {
    defaults = {
      id        = "projects/reflection-read/global/networks/reflection-read-vpc"
      self_link = "https://www.googleapis.com/compute/v1/projects/reflection-read/global/networks/reflection-read-vpc"
    }
  }

  mock_resource "google_sql_database_instance" {
    defaults = {
      connection_name    = "reflection-read:europe-west4:reflection-read-pg"
      private_ip_address = "10.20.0.3"
    }
  }

  mock_resource "google_service_account" {
    defaults = {
      email  = "mock-sa@reflection-read.iam.gserviceaccount.com"
      member = "serviceAccount:mock-sa@reflection-read.iam.gserviceaccount.com"
      name   = "projects/reflection-read/serviceAccounts/mock-sa@reflection-read.iam.gserviceaccount.com"
    }
  }

  mock_resource "google_secret_manager_secret" {
    defaults = {
      id = "projects/reflection-read/secrets/mock-secret"
    }
  }

  mock_resource "google_kms_key_ring" {
    defaults = {
      id = "projects/reflection-read/locations/europe-west4/keyRings/reflection-read-keyring"
    }
  }

  mock_resource "google_kms_crypto_key" {
    defaults = {
      id = "projects/reflection-read/locations/europe-west4/keyRings/reflection-read-keyring/cryptoKeys/user-dek-kek"
    }
  }

  mock_resource "google_iam_workload_identity_pool" {
    defaults = {
      name = "projects/475346654586/locations/global/workloadIdentityPools/github-actions"
    }
  }

  mock_resource "google_iam_workload_identity_pool_provider" {
    defaults = {
      name = "projects/475346654586/locations/global/workloadIdentityPools/github-actions/providers/github-oidc"
    }
  }
}

mock_provider "google-beta" {
  mock_resource "google_project_service_identity" {
    defaults = {
      email  = "service-475346654586@gcp-sa-aiplatform.iam.gserviceaccount.com"
      member = "serviceAccount:service-475346654586@gcp-sa-aiplatform.iam.gserviceaccount.com"
    }
  }
}

variables {
  billing_account_id = "01D972-69650B-05A959"
  project_id         = "reflection-read"
}

run "rejects_invalid_billing_account_id" {
  command = plan

  variables {
    billing_account_id = "invalid-billing-id"
  }

  expect_failures = [
    var.billing_account_id,
  ]
}

run "rejects_unsupported_db_version" {
  command = plan

  variables {
    db_version = "POSTGRES_13"
  }

  expect_failures = [
    var.db_version,
  ]
}

run "rejects_db_disk_below_minimum" {
  command = plan

  variables {
    db_disk_size_gb = 5
  }

  expect_failures = [
    var.db_disk_size_gb,
  ]
}

run "rejects_subnet_smaller_than_slash_26" {
  command = plan

  variables {
    cloud_run_subnet_cidr = "10.10.0.0/28"
  }

  expect_failures = [
    var.cloud_run_subnet_cidr,
  ]
}

run "rejects_slashless_cloud_run_subnet_cidr" {
  command = plan

  variables {
    cloud_run_subnet_cidr = "not-a-cidr"
  }

  expect_failures = [
    var.cloud_run_subnet_cidr,
  ]
}

run "rejects_slashless_private_service_cidr" {
  command = plan

  variables {
    private_service_cidr = "not-a-cidr"
  }

  expect_failures = [
    var.private_service_cidr,
  ]
}

run "rejects_non_positive_budget_amount" {
  command = plan

  variables {
    budget_amount_units = 0
  }

  expect_failures = [
    var.budget_amount_units,
  ]
}

run "rejects_invalid_budget_thresholds" {
  command = plan

  variables {
    budget_threshold_percents = []
  }

  expect_failures = [
    var.budget_threshold_percents,
  ]
}

run "rejects_unsupported_cloud_tasks_location" {
  command = plan

  variables {
    cloud_tasks_location = "europe-west4"
  }

  expect_failures = [
    var.cloud_tasks_location,
  ]
}

run "rejects_invalid_github_repository" {
  command = plan

  variables {
    github_repository = "not-a-valid-repo"
  }

  expect_failures = [
    var.github_repository,
  ]
}

run "rejects_invalid_github_repository_id" {
  command = plan

  variables {
    github_repository_id = "abc"
  }

  expect_failures = [
    var.github_repository_id,
  ]
}

run "rejects_invalid_kms_rotation_period" {
  command = plan

  variables {
    kms_rotation_period = "100s"
  }

  expect_failures = [
    var.kms_rotation_period,
  ]
}

run "provisions_private_cloud_sql_and_direct_vpc_egress" {
  command = apply

  assert {
    condition     = google_compute_network.main.auto_create_subnetworks == false
    error_message = "VPC network must use custom subnet mode."
  }

  assert {
    condition     = google_compute_subnetwork.cloud_run.region == "europe-west4"
    error_message = "Cloud Run Direct VPC Egress subnet must be in europe-west4."
  }

  assert {
    condition     = google_compute_subnetwork.cloud_run.private_ip_google_access == true
    error_message = "Cloud Run subnet must enable Private Google Access."
  }

  assert {
    condition     = google_sql_database_instance.main.settings[0].tier == "db-f1-micro"
    error_message = "Cloud SQL must use db-f1-micro tier for MVP."
  }

  assert {
    condition     = google_sql_database_instance.main.settings[0].edition == "ENTERPRISE"
    error_message = "Cloud SQL must explicitly set ENTERPRISE edition for db-f1-micro."
  }

  assert {
    condition     = google_sql_database_instance.main.settings[0].disk_type == "PD_SSD"
    error_message = "Cloud SQL must use PD_SSD storage."
  }

  assert {
    condition     = google_sql_database_instance.main.settings[0].disk_size == 10
    error_message = "Cloud SQL disk size must be 10 GB."
  }

  assert {
    condition     = google_sql_database_instance.main.settings[0].ip_configuration[0].ipv4_enabled == false
    error_message = "Cloud SQL must disable public IPv4 access."
  }

  assert {
    condition     = google_sql_database_instance.main.settings[0].ip_configuration[0].ssl_mode == "ENCRYPTED_ONLY"
    error_message = "Cloud SQL must require encrypted connections."
  }

  assert {
    condition     = google_sql_database_instance.main.settings[0].ip_configuration[0].private_network == google_compute_network.main.id
    error_message = "Cloud SQL must attach to the private VPC network."
  }
}

run "enforces_bucket_security_and_vertex_ai_audio_scope" {
  command = apply

  assert {
    condition     = google_storage_bucket.user_media.location == "EUROPE-WEST4"
    error_message = "Private user bucket must be located in EUROPE-WEST4."
  }

  assert {
    condition     = google_storage_bucket.user_media.uniform_bucket_level_access == true
    error_message = "Private user bucket must enforce Uniform Bucket-Level Access."
  }

  assert {
    condition     = google_storage_bucket.user_media.public_access_prevention == "enforced"
    error_message = "Private user bucket must enforce Public Access Prevention."
  }

  assert {
    condition     = google_storage_bucket.user_media.soft_delete_policy[0].retention_duration_seconds == 0
    error_message = "Private user bucket must disable soft delete for immediate account deletion."
  }

  assert {
    condition     = google_storage_bucket.catalog_covers.location == "EUROPE-WEST4"
    error_message = "Catalog covers bucket must be located in EUROPE-WEST4."
  }

  assert {
    condition     = google_storage_bucket.catalog_covers.uniform_bucket_level_access == true
    error_message = "Catalog covers bucket must enforce Uniform Bucket-Level Access."
  }

  assert {
    condition     = google_storage_bucket_iam_member.catalog_covers_public_read.role == "roles/storage.objectViewer" && google_storage_bucket_iam_member.catalog_covers_public_read.member == "allUsers"
    error_message = "Catalog covers bucket must grant read-only access to allUsers."
  }

  assert {
    condition     = google_storage_bucket_iam_member.aiplatform_audio_viewer.role == "roles/storage.objectViewer" && google_storage_bucket_iam_member.aiplatform_audio_viewer.member == "serviceAccount:service-475346654586@gcp-sa-aiplatform.iam.gserviceaccount.com"
    error_message = "Vertex AI service agent must receive read-only storage access."
  }

  assert {
    condition     = strcontains(google_storage_bucket_iam_member.aiplatform_audio_viewer.condition[0].expression, "projects/_/buckets/reflection-read-user-media/objects/users/") && strcontains(google_storage_bucket_iam_member.aiplatform_audio_viewer.condition[0].expression, ".m4a")
    error_message = "Vertex AI storage access must be scoped to .m4a audio objects under users/."
  }
}

run "scopes_secrets_and_iam_with_least_privilege" {
  command = apply

  assert {
    condition = toset(keys(google_secret_manager_secret.shells)) == toset([
      "apple-private-key",
      "db-app-password",
      "db-migrator-password",
      "isbndb-api-key",
      "jwt-signing-key",
      "revenuecat-api-key",
      "revenuecat-webhook-secret",
      "token-encryption-key",
    ])
    error_message = "Secret Manager must define all required MVP secret shells."
  }

  assert {
    condition = alltrue([
      for secret in google_secret_manager_secret.shells :
      length(secret.replication[0].user_managed[0].replicas) == 1 &&
      secret.replication[0].user_managed[0].replicas[0].location == "europe-west4"
    ])
    error_message = "All Secret Manager shells must replicate only in europe-west4."
  }

  assert {
    condition     = !contains(keys(google_secret_manager_secret_iam_member.api_secret_accessor), "db-migrator-password")
    error_message = "API service account must not have access to the database migrator password."
  }

  assert {
    condition     = contains(keys(google_secret_manager_secret_iam_member.api_secret_accessor), "db-app-password")
    error_message = "API service account must have access to the database app password."
  }

  assert {
    condition     = google_secret_manager_secret_iam_member.migrator_db_password.secret_id == google_secret_manager_secret.shells["db-migrator-password"].id
    error_message = "Migrator service account must have access to db-migrator-password."
  }

  assert {
    condition     = google_service_account_iam_member.api_self_token_creator.role == "roles/iam.serviceAccountTokenCreator"
    error_message = "API service account must be able to sign V4 GCS URLs via signBlob."
  }
}

run "configures_tasks_artifact_registry_and_billing_budget" {
  command = apply

  assert {
    condition     = google_cloud_tasks_queue.ai_jobs.location == "europe-west1" && output.cloud_tasks_location == "europe-west1"
    error_message = "Cloud Tasks queue must be in europe-west1."
  }

  assert {
    condition     = google_artifact_registry_repository.backend.format == "DOCKER" && google_artifact_registry_repository.backend.location == "europe-west4"
    error_message = "Artifact Registry must be a DOCKER repository in europe-west4."
  }

  assert {
    condition = anytrue([
      for p in google_artifact_registry_repository.backend.cleanup_policies :
      p.action == "DELETE" && p.condition[0].tag_state == "ANY"
    ])
    error_message = "Artifact Registry must include a DELETE cleanup policy matching ANY images so KEEP prunes old SHA tags."
  }

  assert {
    condition     = output.artifact_registry_repository_url == "europe-west4-docker.pkg.dev/reflection-read/backend"
    error_message = "Artifact Registry repository URL output must match europe-west4 Docker format."
  }

  assert {
    condition     = google_billing_budget.monthly.budget_filter[0].credit_types_treatment == "EXCLUDE_ALL_CREDITS"
    error_message = "Billing budget must exclude credits so alerts trigger before the monthly credit cap."
  }

  assert {
    condition     = google_billing_budget.monthly.budget_filter[0].projects == toset(["projects/475346654586"])
    error_message = "Billing budget must scope to the reflection-read project number."
  }

  assert {
    condition     = google_billing_budget.monthly.amount[0].specified_amount[0].currency_code == "PLN" && google_billing_budget.monthly.amount[0].specified_amount[0].units == "400"
    error_message = "Billing budget must default to 400 PLN."
  }

  assert {
    condition     = [for r in google_billing_budget.monthly.threshold_rules : r.threshold_percent] == [0.5, 0.8, 1.0]
    error_message = "Billing budget must alert at 50%, 80%, and 100% thresholds."
  }
}

run "propagates_custom_overrides" {
  command = apply

  variables {
    budget_amount_units    = 500
    budget_currency_code   = "USD"
    cloud_run_subnet_cidr  = "10.30.0.0/24"
    db_deletion_protection = false
  }

  assert {
    condition     = google_compute_subnetwork.cloud_run.ip_cidr_range == "10.30.0.0/24"
    error_message = "Custom Cloud Run subnet CIDR must override default."
  }

  assert {
    condition     = google_sql_database_instance.main.deletion_protection == false
    error_message = "db_deletion_protection override must propagate to Cloud SQL."
  }

  assert {
    condition     = google_billing_budget.monthly.amount[0].specified_amount[0].currency_code == "USD" && google_billing_budget.monthly.amount[0].specified_amount[0].units == "500"
    error_message = "Custom budget currency and units must propagate to the billing budget."
  }
}

run "configures_github_wif_for_master_deploy_only" {
  command = apply

  assert {
    condition     = contains(keys(google_project_service.apis), "sts.googleapis.com")
    error_message = "Security Token Service API must be enabled for Workload Identity Federation."
  }

  assert {
    condition     = google_iam_workload_identity_pool_provider.github.oidc[0].issuer_uri == "https://token.actions.githubusercontent.com"
    error_message = "GitHub WIF provider must trust GitHub Actions OIDC issuer."
  }

  assert {
    condition     = google_iam_workload_identity_pool_provider.github.attribute_condition == "assertion.repository == 'rustatian/reflection_read' && assertion.repository_id == '1479852127'"
    error_message = "GitHub WIF provider must restrict authentication to rustatian/reflection_read by name and immutable repository ID."
  }

  assert {
    condition     = google_service_account_iam_member.github_deployer_wif.role == "roles/iam.workloadIdentityUser" && google_service_account_iam_member.github_deployer_wif.member == "principalSet://iam.googleapis.com/projects/475346654586/locations/global/workloadIdentityPools/github-actions/attribute.ref/refs/heads/master"
    error_message = "Deployer impersonation must be restricted via attribute.ref to refs/heads/master."
  }

  assert {
    condition     = google_artifact_registry_repository_iam_member.github_deployer_ar_writer.role == "roles/artifactregistry.writer" && google_project_iam_member.github_deployer_run_admin.role == "roles/run.admin"
    error_message = "GitHub deployer service account must have Artifact Registry writer and Cloud Run admin roles."
  }

  assert {
    condition     = google_service_account_iam_member.github_deployer_act_as_api.role == "roles/iam.serviceAccountUser" && google_service_account_iam_member.github_deployer_act_as_migrator.role == "roles/iam.serviceAccountUser"
    error_message = "GitHub deployer service account must be allowed to act as API and migrator runtime service accounts."
  }

  assert {
    condition     = google_compute_subnetwork_iam_member.github_deployer_subnet_user.role == "roles/compute.networkUser"
    error_message = "GitHub deployer service account must have networkUser on the Cloud Run subnet for Direct VPC Egress."
  }
}

run "provisions_kms_keyring_and_least_privilege_iam" {
  command = apply

  assert {
    condition     = contains(keys(google_project_service.apis), "cloudkms.googleapis.com")
    error_message = "Cloud KMS API must be enabled."
  }

  assert {
    condition     = google_kms_key_ring.main.name == "reflection-read-keyring" && google_kms_key_ring.main.location == "europe-west4"
    error_message = "Cloud KMS key ring must be named reflection-read-keyring in europe-west4."
  }

  assert {
    condition     = google_kms_crypto_key.user_dek.name == "user-dek-kek" && google_kms_crypto_key.user_dek.purpose == "ENCRYPT_DECRYPT" && google_kms_crypto_key.user_dek.rotation_period == "7776000s"
    error_message = "Cloud KMS user DEK key must use ENCRYPT_DECRYPT with a 90-day rotation period."
  }

  assert {
    condition     = google_kms_crypto_key.user_dek.version_template[0].algorithm == "GOOGLE_SYMMETRIC_ENCRYPTION" && google_kms_crypto_key.user_dek.version_template[0].protection_level == "SOFTWARE"
    error_message = "Cloud KMS user DEK key must use software symmetric encryption."
  }

  assert {
    condition     = google_kms_crypto_key_iam_member.api_user_dek.role == "roles/cloudkms.cryptoKeyEncrypterDecrypter" && google_kms_crypto_key_iam_member.api_user_dek.member == google_service_account.api.member && google_kms_crypto_key_iam_member.api_user_dek.crypto_key_id == google_kms_crypto_key.user_dek.id
    error_message = "API service account must have cryptoKeyEncrypterDecrypter on the user DEK key."
  }

  assert {
    condition     = output.kms_user_dek_key_id == "projects/reflection-read/locations/europe-west4/keyRings/reflection-read-keyring/cryptoKeys/user-dek-kek"
    error_message = "Output kms_user_dek_key_id must expose the Cloud KMS crypto key resource ID."
  }
}
