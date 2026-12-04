variable "artifact_registry_repo_id" {
  description = "Artifact Registry Docker repository identifier for backend images."
  type        = string
  default     = "backend"
}

variable "billing_account_id" {
  description = "Google Cloud Billing account ID (format: 000000-000000-000000)."
  type        = string

  validation {
    condition     = can(regex("^[0-9A-F]{6}-[0-9A-F]{6}-[0-9A-F]{6}$", var.billing_account_id))
    error_message = "Billing account ID must match the 000000-000000-000000 format."
  }
}

variable "budget_amount_units" {
  description = "Monthly billing budget cap in whole units of budget_currency_code."
  type        = number
  default     = 400

  validation {
    condition     = var.budget_amount_units > 0 && floor(var.budget_amount_units) == var.budget_amount_units
    error_message = "Budget amount units must be a positive whole number."
  }
}

variable "budget_currency_code" {
  description = "ISO 4217 currency code matching the Cloud Billing account currency."
  type        = string
  default     = "PLN"

  validation {
    condition     = can(regex("^[A-Z]{3}$", var.budget_currency_code))
    error_message = "Budget currency code must be a three-letter uppercase ISO 4217 code."
  }
}

variable "budget_threshold_percents" {
  description = "Budget alert thresholds as decimal ratios (for example 0.5, 0.8, 1.0)."
  type        = list(number)
  default     = [0.5, 0.8, 1.0]

  validation {
    condition     = length(var.budget_threshold_percents) > 0 && alltrue([for p in var.budget_threshold_percents : p > 0])
    error_message = "Budget threshold percents must contain at least one positive number."
  }
}

variable "cloud_run_subnet_cidr" {
  description = "CIDR block for the Cloud Run Direct VPC Egress subnet (minimum /26)."
  type        = string
  default     = "10.10.0.0/24"

  validation {
    condition     = try(can(cidrhost(var.cloud_run_subnet_cidr, 0)) && tonumber(split("/", var.cloud_run_subnet_cidr)[1]) <= 26, false)
    error_message = "Cloud Run Direct VPC Egress subnet must be a valid CIDR with prefix length /26 or larger."
  }
}

variable "cloud_tasks_location" {
  description = "Google Cloud region for the Cloud Tasks queue (Cloud Tasks is unavailable in europe-west4)."
  type        = string
  default     = "europe-west1"

  validation {
    condition = contains([
      "asia-east1",
      "asia-east2",
      "asia-northeast1",
      "asia-northeast2",
      "asia-northeast3",
      "asia-south1",
      "asia-south2",
      "asia-southeast1",
      "asia-southeast2",
      "australia-southeast1",
      "europe-central2",
      "europe-west1",
      "europe-west2",
      "europe-west3",
      "europe-west6",
      "me-central1",
      "me-central2",
      "northamerica-northeast1",
      "northamerica-northeast2",
      "southamerica-east1",
      "us-central1",
      "us-east1",
      "us-east4",
      "us-south1",
      "us-west1",
      "us-west2",
      "us-west3",
      "us-west4",
    ], var.cloud_tasks_location)
    error_message = "Cloud Tasks location must be a supported Cloud Tasks region (for example europe-west1)."
  }
}

variable "cloud_tasks_queue_name" {
  description = "Cloud Tasks queue name for asynchronous transcription and reflection jobs."
  type        = string
  default     = "reflection-jobs"
}

variable "db_deletion_protection" {
  description = "Prevent accidental deletion of the Cloud SQL instance."
  type        = bool
  default     = true
}

variable "db_disk_size_gb" {
  description = "Initial SSD disk size in GB for Cloud SQL PostgreSQL."
  type        = number
  default     = 10

  validation {
    condition     = var.db_disk_size_gb >= 10
    error_message = "Cloud SQL disk size must be at least 10 GB."
  }
}

variable "db_instance_name" {
  description = "Cloud SQL PostgreSQL instance name."
  type        = string
  default     = "reflection-read-pg"
}

variable "db_name" {
  description = "Application PostgreSQL database name."
  type        = string
  default     = "reflection_read"
}

variable "db_tier" {
  description = "Cloud SQL machine tier."
  type        = string
  default     = "db-f1-micro"
}

variable "db_version" {
  description = "Cloud SQL PostgreSQL major version."
  type        = string
  default     = "POSTGRES_18"

  validation {
    condition     = contains(["POSTGRES_16", "POSTGRES_17", "POSTGRES_18"], var.db_version)
    error_message = "Database version must be POSTGRES_16, POSTGRES_17, or POSTGRES_18."
  }
}

variable "environment" {
  description = "Deployment environment label."
  type        = string
  default     = "mvp"

  validation {
    condition     = contains(["dev", "mvp", "staging", "prod"], var.environment)
    error_message = "Environment must be dev, mvp, staging, or prod."
  }
}

variable "github_deploy_branch" {
  description = "Git branch allowed to impersonate the GitHub Actions deployment service account."
  type        = string
  default     = "master"

  validation {
    condition     = length(trimspace(var.github_deploy_branch)) > 0
    error_message = "GitHub deploy branch must not be empty."
  }
}

variable "github_repository" {
  description = "GitHub repository in owner/repo format authorized for Workload Identity Federation."
  type        = string
  default     = "rustatian/reflection_read"

  validation {
    condition     = can(regex("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", var.github_repository))
    error_message = "GitHub repository must be in owner/repo format."
  }
}

variable "github_repository_id" {
  description = "Immutable numeric GitHub repository ID authorized for Workload Identity Federation."
  type        = string
  default     = "1479852127"

  validation {
    condition     = can(regex("^[0-9]+$", var.github_repository_id))
    error_message = "GitHub repository ID must contain digits only."
  }
}

variable "kms_key_ring_name" {
  description = "Cloud KMS key ring name for application envelope encryption keys."
  type        = string
  default     = "reflection-read-keyring"

  validation {
    condition     = can(regex("^[a-zA-Z0-9_-]{1,63}$", var.kms_key_ring_name))
    error_message = "Cloud KMS key ring name must be 1 to 63 letters, digits, hyphens, or underscores."
  }
}

variable "kms_rotation_period" {
  description = "Automatic symmetric key rotation period in seconds (minimum 86400s, default 90 days)."
  type        = string
  default     = "7776000s"

  validation {
    condition     = try(can(regex("^[0-9]+s$", var.kms_rotation_period)) && tonumber(trimsuffix(var.kms_rotation_period, "s")) >= 86400, false)
    error_message = "Cloud KMS rotation period must be at least 86400s in whole seconds (for example 7776000s)."
  }
}

variable "kms_user_dek_key_name" {
  description = "Cloud KMS symmetric key name used to wrap per-user data encryption keys."
  type        = string
  default     = "user-dek-kek"

  validation {
    condition     = can(regex("^[a-zA-Z0-9_-]{1,63}$", var.kms_user_dek_key_name))
    error_message = "Cloud KMS crypto key name must be 1 to 63 letters, digits, hyphens, or underscores."
  }
}

variable "private_service_cidr" {
  description = "Internal CIDR block allocated for Cloud SQL Private Services Access peering."
  type        = string
  default     = "10.20.0.0/20"

  validation {
    condition     = try(can(cidrhost(var.private_service_cidr, 0)) && tonumber(split("/", var.private_service_cidr)[1]) <= 24, false)
    error_message = "Private Services Access CIDR must be valid with prefix length /24 or larger."
  }
}

variable "project_id" {
  description = "Target Google Cloud project ID."
  type        = string
  default     = "reflection-read"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{4,28}[a-z0-9]$", var.project_id))
    error_message = "Project ID must be 6 to 30 lowercase letters, digits, or hyphens."
  }
}

variable "region" {
  description = "Primary Google Cloud region."
  type        = string
  default     = "europe-west4"

  validation {
    condition     = can(regex("^[a-z]+-[a-z]+[0-9]+$", var.region))
    error_message = "Region must be a valid Google Cloud region identifier."
  }
}
