locals {
  # Already enabled today; imported so the first plan is empty.
  adopted_services = [
    "firestore.googleapis.com",
    "secretmanager.googleapis.com",
    "cloudfunctions.googleapis.com",
    "run.googleapis.com",
    "cloudscheduler.googleapis.com",
    "artifactregistry.googleapis.com",
    "cloudbuild.googleapis.com",
    "firebaserules.googleapis.com",
  ]

  # Needed by the identity and alerts below. Probably enabled already, but not
  # imported: the first plan shows these as creates, which is a harmless
  # enable of an already-enabled API.
  new_services = [
    "iam.googleapis.com",
    "iamcredentials.googleapis.com",
    "sts.googleapis.com",
    "cloudresourcemanager.googleapis.com",
    "serviceusage.googleapis.com",
    "monitoring.googleapis.com",
    "logging.googleapis.com",
  ]

  secret_names = ["SENDGRID_API_KEY", "SENTRY_DSN"]
}

resource "google_project_service" "adopted" {
  for_each = toset(local.adopted_services)

  project            = var.project_id
  service            = each.value
  disable_on_destroy = false
}

resource "google_project_service" "added" {
  for_each = toset(local.new_services)

  project            = var.project_id
  service            = each.value
  disable_on_destroy = false
}

resource "google_firestore_database" "default" {
  project     = var.project_id
  name        = "(default)"
  location_id = "nam5"
  type        = "FIRESTORE_NATIVE"

  deletion_policy = "ABANDON"

  point_in_time_recovery_enablement = var.database_pitr_enabled ? "POINT_IN_TIME_RECOVERY_ENABLED" : "POINT_IN_TIME_RECOVERY_DISABLED"
  delete_protection_state           = var.database_delete_protection ? "DELETE_PROTECTION_ENABLED" : "DELETE_PROTECTION_DISABLED"

  depends_on = [google_project_service.adopted]

  lifecycle {
    prevent_destroy = true
  }
}

# Containers only. Secret versions (the values) are never managed here.
resource "google_secret_manager_secret" "managed" {
  for_each = toset(local.secret_names)

  project   = var.project_id
  secret_id = each.value

  replication {
    dynamic "auto" {
      for_each = var.secret_replication.automatic ? [1] : []
      content {}
    }
    dynamic "user_managed" {
      for_each = var.secret_replication.automatic ? [] : [1]
      content {
        dynamic "replicas" {
          for_each = var.secret_replication.locations
          content {
            location = replicas.value
          }
        }
      }
    }
  }

  depends_on = [google_project_service.adopted]

  # The Firebase CLI labels the secrets it creates (firebase-managed); never
  # fight it, and never let a replacement delete a secret.
  lifecycle {
    prevent_destroy = true
    ignore_changes  = [labels, annotations]
  }
}
