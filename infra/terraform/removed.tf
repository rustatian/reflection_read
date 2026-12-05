# Detach Cloud KMS and Vertex AI service-identity resources from state without calling destroy.
# GCP disallows deleting KMS key rings and service identities; once applied, remove these blocks and google-beta.
removed {
  from = google_kms_key_ring.main

  lifecycle {
    destroy = false
  }
}

removed {
  from = google_kms_crypto_key.user_dek

  lifecycle {
    destroy = false
  }
}

removed {
  from = google_project_service_identity.aiplatform

  lifecycle {
    destroy = false
  }
}
