import {
  for_each = toset(local.adopted_services)
  to       = google_project_service.adopted[each.value]
  id       = "${var.project_id}/${each.value}"
}

import {
  to = google_firestore_database.default
  id = "projects/${var.project_id}/databases/(default)"
}

import {
  for_each = toset(local.secret_names)
  to       = google_secret_manager_secret.managed[each.value]
  id       = "projects/${var.project_id}/secrets/${each.value}"
}
