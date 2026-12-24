# Terraform for the bank's two Google Cloud projects

This directory adopts the two hand-built projects (`mcduck-bank-2027-stage`, `mcduck-bank-2027`) and adds a keyless GitHub deploy identity, daily Firestore backups and (production only) alerts. State lives in a Cloud Storage bucket created by hand. Nothing here contacts a project until you run `plan` or `apply`.

Values that must not be committed are written as `<placeholders>` below. Replace them in your shell; never put them in a tracked file.

## Prerequisites

- Terraform >= 1.7 (checked with 1.17), `gcloud`, `gh` (logged in), and `gcloud auth application-default login` as a project owner.
- Run every command from `server/terraform/`.

## 1. State bucket (once per project, by hand)

```sh
gcloud storage buckets create gs://<state-bucket> \
  --project=<project-id> \
  --location=us-central1 \
  --uniform-bucket-level-access \
  --public-access-prevention
gcloud storage buckets update gs://<state-bucket> --project=<project-id> --versioning
```

The bucket is not managed by Terraform. Use one bucket per project.

## 2. Pre-flight reads (fill in the placeholders)

Secret replication (must match what exists, or the first plan is not empty):

```sh
gcloud secrets describe SENDGRID_API_KEY --project=<project-id> --format="yaml(replication,labels)"
gcloud secrets describe SENTRY_DSN --project=<project-id> --format="yaml(replication,labels)"
```

`replication: automatic: {}` means `-var='secret_replication={automatic=true,locations=[]}'`.
`userManaged` means `automatic=false` and the listed locations, for example `-var='secret_replication={automatic=false,locations=["us-central1"]}'`. If the two secrets differ, or either shows `labels`, stop and report: the code assumes one shared setting and no labels.

Functions runtime service account (the one the deployed functions run as):

```sh
gcloud functions list --v2 --project=<project-id> --format="value(serviceConfig.serviceAccountEmail)" | sort -u
gcloud iam service-accounts list --project=<project-id>
```

Use the email that all 18 functions share as `<runtime-service-account-email>`.

GitHub repository id:

```sh
gh api repos/tbailey1712/mcduck-bank --jq .id
```

That number is `<github-repository-id>`. Alert address (production only) is `<alert-email>`.

## 3. init, plan, apply

Staging:

```sh
terraform init -reconfigure -backend-config="bucket=<state-bucket>"
terraform plan -var-file=staging.tfvars \
  -var='github_repository_id=<github-repository-id>' \
  -var='runtime_service_account_email=<runtime-service-account-email>' \
  -var='secret_replication={automatic=true,locations=[]}' \
  -out=staging.plan
terraform apply staging.plan
```

Production (adds `alert_email`):

```sh
terraform init -reconfigure -backend-config="bucket=<state-bucket>"
terraform plan -var-file=production.tfvars \
  -var='github_repository_id=<github-repository-id>' \
  -var='runtime_service_account_email=<runtime-service-account-email>' \
  -var='secret_replication={automatic=true,locations=[]}' \
  -var='alert_email=<alert-email>' \
  -out=production.plan
terraform apply production.plan
```

Do the staging project first. Use the replication value you read in step 2. Plan files can hold sensitive values: delete them after apply (they are not tracked, but check `git status`).

### The import-then-empty-plan check

The `import` blocks adopt the database, the two secret containers and eight already-enabled APIs. In the plan, read the summary and the list:

- Expected: `N to import`, plus new resources: the workload identity pool and provider, `gh-deployer`, its bindings and roles, the backup schedule, seven API enablements (`added` set; enabling an already-enabled API is a harmless no-op), and in production the alert resources.
- Required: NO update, replace or destroy on `google_firestore_database.default`, `google_secret_manager_secret.managed[...]` or `google_project_service.adopted[...]`. If any appears, do not apply. Fix the variable that differs (compare with `gcloud firestore databases describe --database="(default)" --project=<project-id>`).

Apply only when the adopted resources show import with no change.

## 4. The second change (after the plan above is confirmed clean)

Deliberately separate so the import plan is not confused with a behaviour change:

1. In `production.tfvars` and `staging.tfvars` set `database_pitr_enabled = true`.
2. In `staging.tfvars` set `database_delete_protection = true` (production already is).
3. Plan and apply each project again; expect in-place updates to the database only.

## 5. Wire the outputs into GitHub

```sh
terraform output -raw deployer_email
terraform output -raw workload_identity_provider
```

In GitHub, under Settings > Environments, in the environment named by `github_environment` (staging or production), add the variables (not secrets) `GCP_DEPLOYER_EMAIL` and `GCP_WORKLOAD_IDENTITY_PROVIDER`. The workflow job must declare `environment: <that name>` and `permissions: id-token: write`, otherwise the provider's condition rejects it. The identity only accepts this repository (by numeric id) running in that one environment.

## Roles granted to `gh-deployer`

All are additive `google_project_iam_member` grants. No owner, editor, `resourcemanager.projectIamAdmin` or `datastore.user`/`owner`.

| Role | Why |
| --- | --- |
| `roles/cloudfunctions.admin` | Create and update the 2nd gen functions. |
| `roles/run.admin` | 2nd gen functions are Cloud Run services; deploys update them. |
| `roles/cloudscheduler.admin` | Deploys create and update the scheduled jobs. |
| `roles/firebaserules.admin` | Release Firestore security rules. |
| `roles/datastore.indexAdmin` | Deploy Firestore indexes (no data access). |
| `roles/artifactregistry.reader` | Read function build images. |
| `roles/secretmanager.viewer` | See secret metadata so functions can bind secrets (not values). |
| `roles/serviceusage.serviceUsageConsumer` | Let the CLI use project APIs. |
| `roles/firebase.viewer` | Firebase CLI reads project config. |
| `roles/cloudbuild.builds.editor` | Function deploys run Cloud Build. |
| `roles/iam.serviceAccountUser` (on the runtime service account only) | Deploy functions that run as it. |

## Restore runbook

A restore never overwrites the live database; it creates a new one.

1. List backups: `gcloud firestore backups list --project=<project-id>` and note the backup name.
2. Restore to a new database:
   `gcloud firestore databases restore --source-backup=<backup-name> --destination-database=<new-database-id> --project=<project-id>`
   (with point-in-time recovery on, use `gcloud firestore databases clone` from a timestamp instead).
3. Check the data in the new database (`gcloud firestore databases describe --database=<new-database-id> --project=<project-id>`, then the console).
4. Point the server at it: set the functions' database id to `<new-database-id>`, deploy `firestore.rules` and indexes to that database, and redeploy the functions. Clients need the new database id as well.
5. Once confirmed, decide whether to keep the old `(default)` or delete it. The old database is protected: turn off delete protection in the tfvars first. A new database made by restore is not in Terraform state.

## Deliberately not managed here

Cloud Functions, Firestore rules and indexes, Cloud Scheduler jobs (all deployed by the Firebase CLI), secret values/versions, the state bucket, other workload identity pools in the projects, and the functions' runtime service accounts.
