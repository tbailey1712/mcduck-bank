resource "google_iam_workload_identity_pool" "github" {
  project                   = var.project_id
  workload_identity_pool_id = "github"
  display_name              = "GitHub Actions"
  description               = "Keyless deploys from ${var.github_repository}"

  depends_on = [google_project_service.added]
}

resource "google_iam_workload_identity_pool_provider" "github" {
  project                            = var.project_id
  workload_identity_pool_id          = google_iam_workload_identity_pool.github.workload_identity_pool_id
  workload_identity_pool_provider_id = "github-actions"
  display_name                       = "GitHub OIDC"

  attribute_mapping = {
    "google.subject"          = "assertion.sub"
    "attribute.repository_id" = "assertion.repository_id"
    "attribute.repository"    = "assertion.repository"
    "attribute.environment"   = "assertion.environment"
    "attribute.repo_env"      = "assertion.repository_id + \":\" + assertion.environment"
  }

  # Only this repository (by immutable id), only workflows running in the one named GitHub environment, on main,
  # and only jobs of the deploy workflow file itself (job_workflow_ref). Renaming or moving
  # .github/workflows/deploy.yml needs this value changed (and applied) first, or deploys stop authenticating.
  attribute_condition = "assertion.repository_id == \"${var.github_repository_id}\" && assertion.environment == \"${var.github_environment}\" && assertion.ref == \"refs/heads/main\" && assertion.job_workflow_ref == \"${var.github_repository}/.github/workflows/deploy.yml@refs/heads/main\""

  oidc {
    issuer_uri = "https://token.actions.githubusercontent.com"
  }
}

resource "google_service_account" "deployer" {
  project      = var.project_id
  account_id   = "gh-deployer"
  display_name = "GitHub Actions deployer"

  depends_on = [google_project_service.added]
}

resource "google_service_account_iam_member" "deployer_wif" {
  service_account_id = google_service_account.deployer.name
  role               = "roles/iam.workloadIdentityUser"
  member             = "principalSet://iam.googleapis.com/${google_iam_workload_identity_pool.github.name}/attribute.repo_env/${var.github_repository_id}:${var.github_environment}"
}

locals {
  deployer_roles = [
    "roles/cloudfunctions.admin",
    "roles/run.admin",
    "roles/cloudscheduler.admin",
    "roles/firebaserules.admin",
    "roles/datastore.indexAdmin",
    "roles/artifactregistry.reader",
    "roles/secretmanager.viewer",
    "roles/serviceusage.serviceUsageConsumer",
  ]
}

# Additive grants only: never an authoritative policy or binding.
resource "google_project_iam_member" "deployer" {
  for_each = toset(local.deployer_roles)

  project = var.project_id
  role    = each.value
  member  = "serviceAccount:${google_service_account.deployer.email}"
}

# Minimal read access in place of any predefined viewer role. If a staging
# deploy reports a missing permission, add that single permission here.
resource "google_project_iam_custom_role" "deployer_read" {
  project     = var.project_id
  role_id     = "ghDeployerRead"
  title       = "GitHub deployer read"
  description = "Minimal reads the deploy needs"
  permissions = [
    "firebase.projects.get",
    "datastore.databases.get",
  ]
}

resource "google_project_iam_member" "deployer_read" {
  project = var.project_id
  role    = google_project_iam_custom_role.deployer_read.id
  member  = "serviceAccount:${google_service_account.deployer.email}"
}

# Deploying functions requires acting as their runtime service account, and
# only that one.
resource "google_service_account_iam_member" "deployer_acts_as_runtime" {
  service_account_id = "projects/${var.project_id}/serviceAccounts/${var.runtime_service_account_email}"
  role               = "roles/iam.serviceAccountUser"
  member             = "serviceAccount:${google_service_account.deployer.email}"
}
