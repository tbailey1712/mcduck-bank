# Terraform for the bank's two Google Cloud projects

This directory adopts the two hand-built projects (`mcduck-bank-2027-stage`, `mcduck-bank-2027`) and adds a keyless GitHub deploy identity, daily Firestore backups and (production only) alerts. State lives in a Cloud Storage bucket created by hand. Nothing here contacts a project until you run `plan` or `apply`.

Values that must not be committed are written as `<placeholders>`. They never go on a command line and never into a tracked file: they live in `<env>.local.tfvars`, which is git-ignored.

## What this identity can do (read this first)

The Cloud Functions run as the project's default compute service account, which (verified on staging) holds `roles/editor`. An identity that can deploy function code can act with that account's rights. So today the deployer's effective ceiling is Editor, whatever its own roles say. The roles below limit what the deployer does directly, not what deployed code can do. A dedicated least-privilege runtime service account is a separate, pending change.

That default account's email contains the project number. It must only ever be supplied from the untracked `<env>.local.tfvars`, never typed into a tracked file, a command line, an issue or a commit.

The GitHub identity accepts only this repository (by numeric id), only the one named GitHub environment, and only runs on `refs/heads/main`. In GitHub, restrict that environment's deployment branches to `main`, and for production add a required reviewer. App-release environments are tag-triggered but use no cloud identity, so the `main` rule does not affect them.

## Prerequisites

- Terraform >= 1.7, `gcloud`, `gh` (logged in). Run every command from `server/terraform/`.
- Credentials, per project (repeat when you switch project). Every gcloud command in this runbook names its project explicitly because this machine's default project is unrelated.

```sh
gcloud auth login
gcloud auth application-default login
gcloud auth application-default set-quota-project <project-id>
```

## 1. State bucket (once per project, by hand)

```sh
gcloud storage buckets create gs://<state-bucket> \
  --project=<project-id> \
  --location=us-central1 \
  --uniform-bucket-level-access \
  --public-access-prevention
gcloud storage buckets update gs://<state-bucket> --project=<project-id> --versioning
```

Not managed by Terraform. One bucket per project; never share one.

## 2. Pre-flight reads and the per-project private files

```sh
gcloud secrets describe SENDGRID_API_KEY --project=<project-id> --format="yaml(replication,labels)"
gcloud secrets describe SENTRY_DSN --project=<project-id> --format="yaml(replication,labels)"
gcloud functions list --v2 --project=<project-id> --format="value(serviceConfig.serviceAccountEmail)" | sort -u
gcloud iam service-accounts list --project=<project-id>
gh api repos/tbailey1712/mcduck-bank --jq .id
gcloud iam workload-identity-pools list --location=global --project=<project-id> --show-deleted
```

- Replication: `automatic: {}` means `secret_replication = { automatic = true, locations = [] }`; `userManaged` means `automatic = false` with the listed locations. Both secrets must show the same replication; if they differ, STOP and report. Labels (such as `firebase-managed`) are expected and ignored by the configuration.
- Runtime service account: all 18 functions should show one shared email.
- Deleted pool: if the last command lists a pool named `github` in state `DELETED`, the id is reserved for about 30 days and creating it will fail. STOP; either undelete it (`gcloud iam workload-identity-pools undelete github --location=global --project=<project-id>`, then import it, which needs a change to this configuration) or choose a new pool id in `identity.tf`.

Create one private file per project, `staging.local.tfvars` and `production.local.tfvars` (git-ignored; check with `git status` that they do not appear). Never reuse one for the other project: the runtime service account differs.

```hcl
github_repository_id          = "<github-repository-id>"
runtime_service_account_email = "<runtime-service-account-email>"
secret_replication            = <secret-replication>
alert_email                   = "<alert-email>"   # production only; omit for staging
```

`<secret-replication>` is an HCL object such as `{ automatic = true, locations = [] }`.

Pre-plan check: the runtime service account in the local file must belong to the project in the tfvars. Run it with the email from `<env>.local.tfvars`:

```sh
gcloud iam service-accounts describe <runtime-service-account-email> --project=<project-id> --format="value(projectId)"
```

Expected answer: exactly `<project-id>`. On any other answer or an error, STOP: that account is not this project's.

## 3. init, guard, plan, apply

Per project, with `<env>` = `staging` or `production`. Run `init` with `-reconfigure` every time you switch.

```sh
terraform init -reconfigure -backend-config="bucket=<state-bucket>"
```

Guard (proves the initialised bucket belongs to this project). First use: state must be empty.

```sh
test -z "$(terraform state list)" && echo "EMPTY: first use, OK" || echo "STOP: state is not empty"
```

Afterwards: the stored project id must equal the id in the tfvars.

```sh
test "$(terraform output -raw project_id)" = "<project-id>" && echo "MATCH: OK" || echo "STOP: wrong bucket"
```

Plan and apply (staging first):

```sh
terraform plan -var-file=<env>.tfvars -var-file=<env>.local.tfvars -out=<env>.plan
terraform apply <env>.plan
rm <env>.plan
```

Plan files are git-ignored (`*.plan`) but can hold sensitive values: delete them after use.

A newly created service account may not be visible to IAM for a few seconds, so granting its roles can fail once. Re-running `plan` and `apply` is safe.

### The first plan: what to expect

Import blocks adopt 11 objects: 8 already-enabled APIs, the `(default)` database and 2 secret containers. Counted from the configuration:

| Project | Expected summary |
| --- | --- |
| staging | `11 to import, 23 to add, 0 to 9 to change, 0 to destroy` |
| production | `11 to import, 26 to add, 0 to 9 to change, 0 to destroy` |

The 23 additions: 7 added APIs, the identity pool, the provider, `gh-deployer`, its workloadIdentityUser binding, 8 predefined role grants, the custom role `ghDeployerRead` and its grant, the act-as grant on the runtime account, and the backup schedule. Production adds the notification channel and 2 alert policies (26).

Importing an already-enabled API most likely records `disable_on_destroy = true` in state, so each adopted API may show an in-place update. The exact rule:

- Imports and adds are exactly as counted above (11 import; 23 add on staging, 26 on production). 0 to destroy. No "must be replaced" anywhere.
- At most 8 changes on `google_project_service.adopted[...]`, each touching ONLY `disable_on_destroy`.
- At most 1 change on `google_firestore_database.default`, touching ONLY `deletion_policy`.
- Anything else: STOP and report.

To see which attributes a change touches, read the plan body of every resource marked `~` (the changed lines start with `~`). The summary count alone is not enough.

STOP ON ANY REPLACE OR DESTROY, AND ON ANY OTHER CHANGE. DO NOT APPLY. The database and secrets also carry `prevent_destroy`, so such a plan fails by design. Compare with `gcloud firestore databases describe --database="(default)" --project=<project-id>` and the secret describe output, fix the variable that differs, and re-plan.

Save the plan to the git-ignored file (`-out=<env>.plan`) and apply that exact file, never a fresh plan.

## 4. The second change (after the first apply is confirmed clean)

1. In `staging.tfvars` and `production.tfvars` set `database_pitr_enabled = true`.
2. In `staging.tfvars` set `database_delete_protection = true` (production already is).
3. Plan and apply each project again; expect in-place updates to the database only.

## 5. Wire the outputs into GitHub

```sh
terraform output -raw deployer_email
terraform output -raw workload_identity_provider
```

In each GitHub environment (named by `github_environment`) the deploy workflow expects these names:

- SECRETS: `GCP_WIF_PROVIDER` (the `workload_identity_provider` output; it contains the project number), `FROM_EMAIL`, `DEFAULT_BANK_ID`.
- VARIABLES: `GCP_PROJECT_ID`, `GCP_DEPLOYER` (the `deployer_email` output).

See `server/DEPLOY.md` for the full setup commands. The workflow job must declare `environment: <that name>` and `permissions: id-token: write`.

## Roles granted to `gh-deployer`

All are additive `google_project_iam_member` grants. No owner, editor, `resourcemanager.projectIamAdmin` or `datastore.user`/`owner`. No predefined viewer role: `roles/firebase.viewer` would also read data and users, and `roles/cloudbuild.builds.editor` could create builds.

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
| custom `ghDeployerRead` | Only `firebase.projects.get` and `datastore.databases.get`. If a staging deploy reports a missing permission, add that single permission here; never add a predefined viewer role. |
| `roles/iam.serviceAccountUser` (on the runtime service account only) | Deploy functions that run as it. |

## Alerts

Production only. One policy on 5xx responses (closes itself after 30 minutes), one on logged Cloud Scheduler errors. Known gap: a job that is paused or never runs raises nothing.

## Restore runbook

Neither the functions nor the app take a database id today, so they always use `(default)`. Both options below need the owner's explicit approval before running.

First, find the backup:

```sh
gcloud firestore backups list --project=<project-id>
```

Option A, restore into a new database for inspection and copy-back (nothing live is touched; the data is moved back by hand or script):

```sh
gcloud firestore databases restore --source-backup=<backup-name> --destination-database=<new-database-id> --project=<project-id>
gcloud firestore databases describe --database=<new-database-id> --project=<project-id>
```

Option B, replace `(default)` during a maintenance window. **Rehearse Option B end to end on staging before it may ever be used on production.** It is unverified whether a backup survives deletion of its source database: the rehearsal must confirm that before anything is deleted in production.

Stop writes first. Pause the schedulers (list, then pause each job, and resume after):

```sh
gcloud scheduler jobs list --location=us-central1 --project=<project-id>
gcloud scheduler jobs pause <job-name> --location=us-central1 --project=<project-id>
gcloud scheduler jobs resume <job-name> --location=us-central1 --project=<project-id>
```

Then set `database_delete_protection = false` in `<env>.tfvars`, apply, and:

```sh
gcloud firestore databases delete --database="(default)" --project=<project-id>
gcloud firestore databases restore --source-backup=<backup-name> --destination-database="(default)" --project=<project-id>
```

Afterwards redeploy rules and indexes, set `database_delete_protection` back to `true` in `<env>.tfvars`, and plan. The next plan will show in-place changes on the database (a restored database has delete protection and point-in-time recovery off) and the backup schedule as a create (deleting a database deletes its schedules). Review and apply that plan, then resume the schedulers.

Both options need the owner's explicit approval before running.

## Deliberately not managed here

Cloud Functions, Firestore rules and indexes, Cloud Scheduler jobs (all deployed by the Firebase CLI), secret values and versions, the state bucket, other workload identity pools in the projects, and the functions' runtime service accounts.
