# Cloud Tasks is unavailable in europe-west4; europe-west1 is the adjacent Tier 1 EU region.
resource "google_cloud_tasks_queue" "ai_jobs" {
  name     = var.cloud_tasks_queue_name
  location = var.cloud_tasks_location

  rate_limits {
    max_dispatches_per_second = 5
    max_concurrent_dispatches = 10
  }

  retry_config {
    max_attempts       = 5
    min_backoff        = "5s"
    max_backoff        = "300s"
    max_doublings      = 4
    max_retry_duration = "1800s"
  }

  stackdriver_logging_config {
    sampling_ratio = 1.0
  }

  depends_on = [google_project_service.apis["cloudtasks.googleapis.com"]]
}
