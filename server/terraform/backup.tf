resource "google_firestore_backup_schedule" "daily" {
  project   = var.project_id
  database  = google_firestore_database.default.name
  retention = "1209600s" # 14 days

  daily_recurrence {}
}
