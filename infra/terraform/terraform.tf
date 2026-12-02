terraform {
  required_version = ">= 1.14"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 8.12"
    }
    google-beta = {
      source  = "hashicorp/google-beta"
      version = "~> 8.12"
    }
  }

  backend "gcs" {
    bucket = "reflection-read-tfstate"
    prefix = "terraform/state"
  }
}
