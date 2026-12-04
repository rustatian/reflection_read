resource "google_kms_key_ring" "main" {
  name     = var.kms_key_ring_name
  location = var.region

  depends_on = [google_project_service.apis["cloudkms.googleapis.com"]]
}

resource "google_kms_crypto_key" "user_dek" {
  name                       = var.kms_user_dek_key_name
  key_ring                   = google_kms_key_ring.main.id
  purpose                    = "ENCRYPT_DECRYPT"
  rotation_period            = var.kms_rotation_period
  destroy_scheduled_duration = "2592000s"
  labels                     = local.common_labels

  version_template {
    algorithm        = "GOOGLE_SYMMETRIC_ENCRYPTION"
    protection_level = "SOFTWARE"
  }

  lifecycle {
    prevent_destroy = true
  }
}
