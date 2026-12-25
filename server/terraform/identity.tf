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

# The DEFAULT compute account (variable runtime_service_account_email), no longer the functions' runtime account. The
# grant is kept because nothing in firebase-tools 15.40.0 sets a build account (grep: no buildConfig.serviceAccount),
# so function builds run as Google's default build account, which is this one on these projects; whether the deployer
# must act as it for a build is not shown by the source, and removing it could only be learned by a failed deploy.
# It also covers a rollback THROUGH THE PIPELINE: the align step then sets each scheduler job's token back to the default
# account, which needs act-as on it (gh-deployer's cloudscheduler.admin does the update). Revisit after the first staging
# deploy shows builds do not need it, but keep it while rollbacks may put tokens back.
resource "google_service_account_iam_member" "deployer_acts_as_runtime" {
  service_account_id = "projects/${var.project_id}/serviceAccounts/${var.runtime_service_account_email}"
  role               = "roles/iam.serviceAccountUser"
  member             = "serviceAccount:${google_service_account.deployer.email}"
}

# The deploy CLI (firebase-tools 15.40.0, checkServiceAccountIam, called from the deploy command's before step) requires
# act-as on the App Engine default account whenever it deploys functions, whatever account they run as, and stops before
# deploying anything without it. That account holds Editor here, as does the default compute account, which the deployer
# can already act as, so this adds no new reach. Remove it when the CLI drops the check.
resource "google_service_account_iam_member" "deployer_acts_as_appspot" {
  service_account_id = "projects/${var.project_id}/serviceAccounts/${var.project_id}@appspot.gserviceaccount.com"
  role               = "roles/iam.serviceAccountUser"
  member             = "serviceAccount:${google_service_account.deployer.email}"
}

# ---- The functions' own runtime account (least privilege) ----
#
# The 18 functions run as this account instead of the project's default compute account (which holds Editor). It must
# exist before any deploy that names it: the functions' options name functions-runtime. Every grant below is additive.
resource "google_service_account" "runtime" {
  project      = var.project_id
  account_id   = "functions-runtime"
  display_name = "Cloud Functions runtime"
  description  = "Runs the server functions with only the access the code uses"

  depends_on = [google_project_service.added]
}

locals {
  runtime_roles = [
    "roles/datastore.user",    # Firestore reads and writes (all ledger work)
    "roles/logging.logWriter", # function logs
  ]
}

resource "google_project_iam_member" "runtime" {
  for_each = toset(local.runtime_roles)

  project = var.project_id
  role    = each.value
  member  = "serviceAccount:${google_service_account.runtime.email}"
}

# Only what the Admin SDK calls check: Auth getUser (accounts:lookup) and setCustomUserClaims (accounts:update), and the
# Cloud Messaging send. If a function reports a missing permission, add that single permission here.
resource "google_project_iam_custom_role" "functions_runtime" {
  project     = var.project_id
  role_id     = "functionsRuntime"
  title       = "Functions runtime"
  description = "Auth user read/update and push send, for the server functions"
  permissions = [
    "firebaseauth.users.get",
    "firebaseauth.users.update",
    "cloudmessaging.messages.create",
  ]
}

resource "google_project_iam_member" "runtime_custom" {
  project = var.project_id
  role    = google_project_iam_custom_role.functions_runtime.id
  member  = "serviceAccount:${google_service_account.runtime.email}"
}

# On each of the two secrets only, never project-wide. Granted here so the deploy finds the access already in place: the
# deploy CLI then makes no policy change, and gh-deployer (secretmanager.viewer only) needs no power over secret policies.
resource "google_secret_manager_secret_iam_member" "runtime_secret" {
  for_each = toset(local.secret_names)

  project   = var.project_id
  secret_id = google_secret_manager_secret.managed[each.value].secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.runtime.email}"
}

# Deploying functions that run as the runtime account requires acting as it.
resource "google_service_account_iam_member" "deployer_acts_as_functions_runtime" {
  service_account_id = google_service_account.runtime.name
  role               = "roles/iam.serviceAccountUser"
  member             = "serviceAccount:${google_service_account.deployer.email}"
}
