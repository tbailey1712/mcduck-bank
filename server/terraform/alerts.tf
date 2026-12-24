locals {
  alerts_enabled = var.environment == "production" ? 1 : 0
}

resource "google_monitoring_notification_channel" "email" {
  count = local.alerts_enabled

  project      = var.project_id
  display_name = "Bank alerts (email)"
  type         = "email"
  labels = {
    email_address = var.alert_email
  }

  lifecycle {
    precondition {
      condition     = var.alert_email != null
      error_message = "alert_email must be set when environment is production."
    }
  }

  depends_on = [google_project_service.added]
}

resource "google_monitoring_alert_policy" "functions_errors" {
  count = local.alerts_enabled

  project               = var.project_id
  display_name          = "Cloud Functions / Cloud Run 5xx responses"
  combiner              = "OR"
  notification_channels = [google_monitoring_notification_channel.email[0].id]

  alert_strategy {
    auto_close = "1800s"
  }

  conditions {
    display_name = "5xx responses above 0 over 5 minutes"

    condition_threshold {
      filter          = "resource.type = \"cloud_run_revision\" AND metric.type = \"run.googleapis.com/request_count\" AND metric.labels.response_code_class = \"5xx\""
      comparison      = "COMPARISON_GT"
      threshold_value = 0
      duration        = "0s"

      aggregations {
        alignment_period     = "300s"
        per_series_aligner   = "ALIGN_SUM"
        cross_series_reducer = "REDUCE_SUM"
        group_by_fields      = ["resource.label.service_name"]
      }
    }
  }
}

resource "google_monitoring_alert_policy" "scheduler_failures" {
  count = local.alerts_enabled

  project               = var.project_id
  display_name          = "Cloud Scheduler job failures"
  combiner              = "OR"
  notification_channels = [google_monitoring_notification_channel.email[0].id]

  conditions {
    display_name = "Scheduler job logged an error"

    condition_matched_log {
      filter = "resource.type = \"cloud_scheduler_job\" AND severity >= ERROR"
    }
  }

  alert_strategy {
    notification_rate_limit {
      period = "3600s"
    }
  }
}
