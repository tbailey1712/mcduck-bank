# Terraform for the bank's two Google Cloud projects

This directory adopts the two hand-built projects (`mcduck-bank-2027-stage`, `mcduck-bank-2027`) and adds a keyless GitHub deploy identity, daily Firestore backups and (production only) alerts. State lives in a Cloud Storage bucket created by hand. Nothing here contacts a project until you run `plan` or `apply`.

Values that must not be committed are written as `<placeholders>`. They never go on a command line and never into a tracked file: they live in `<env>.local.tfvars`, which is git-ignored.

## What this identity can do (read this first)

The 18 functions run as their own account, `functions-runtime`, created here: Firestore (`roles/datastore.user`), logs, a custom role `functionsRuntime` holding only `firebaseauth.users.get`, `firebaseauth.users.update` and `cloudmessaging.messages.create`, and `roles/secretmanager.secretAccessor` on the two secrets only. The project's default compute account still holds Editor but no longer runs any function; it is used only by builds. The deployer can act as both accounts (`iam.serviceAccountUser`), so an identity that can deploy function code can still make functions run as either one; the Editor ceiling is therefore narrowed for what the functions do, not removed for the deployer. Narrowing the default account itself is parked.

**The account must exist before any deploy that names it**, whether run by hand or by the pipeline: the functions' options in `server/functions/index.js` name `functions-runtime`. Apply this configuration to a project before the first deploy from a commit that names it, or the deploy fails part-way. A single-command deploy (which is what the pipeline runs) publishes the indexes and rules FIRST and fails afterwards in the functions release phase, before any function changes, so the new rules and indexes are live while every function is still the old one. Through the pipeline the first message is probably a permission refusal on a secret, not "service account does not exist". First action: apply this configuration on that project, then re-run the job (see `server/DEPLOY.md`, "Functions run as `functions-runtime`").

That default account's email contains the project number. It must only ever be supplied from the untracked `<env>.local.tfvars`, never typed into a tracked file, a command line, an issue or a commit.

The GitHub identity accepts only this repository (by numeric id), only the one named GitHub environment, only runs on `refs/heads/main`, and only jobs of the workflow file `.github/workflows/deploy.yml` on `main` (the `job_workflow_ref` claim, built from the `github_repository` variable). **Renaming or moving that workflow file needs the condition in `identity.tf` changed and applied first**, or deploys stop authenticating. The environments' branch restrictions and the production reviewer are set by `scripts/github-settings.sh`. App-release environments are tag-triggered but use no cloud identity, so the `main` rule does not affect them.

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
- Default service account: before the first deploy of this change every function shows the same single account (the default compute account). More than one distinct account is a STOP: report it to the owner and do not continue.
- Deleted pool: if the last command lists a pool named `github` in state `DELETED`, the id is reserved for about 30 days and creating it will fail. STOP; either undelete it (`gcloud iam workload-identity-pools undelete github --location=global --project=<project-id>`, then import it, which needs a change to this configuration) or choose a new pool id in `identity.tf`.

Create one private file per project, `staging.local.tfvars` and `production.local.tfvars` (git-ignored; check with `git status` that they do not appear). Never reuse one for the other project: the runtime service account differs.

```hcl
github_repository_id          = "<github-repository-id>"
runtime_service_account_email = "<runtime-service-account-email>"
secret_replication            = <secret-replication>
alert_email                   = "<alert-email>"   # production only; omit for staging
```

`<secret-replication>` is an HCL object such as `{ automatic = true, locations = [] }`.

Pre-plan check: the runtime service account in the local file must belong to the project in the tfvars. Its email contains the project number, so it is never pasted on a command line: load it into a shell variable from the git-ignored file and use the variable.

```sh
SA=$(sed -n 's/^runtime_service_account_email[[:space:]]*=[[:space:]]*"\(.*\)".*$/\1/p' <env>.local.tfvars)
test -n "$SA" || echo "STOP: no runtime_service_account_email found in <env>.local.tfvars"
gcloud iam service-accounts describe "$SA" --project=<project-id> --format="value(projectId)"
unset SA
```

Expected answer: exactly `<project-id>`. On any other answer or an error, STOP: that account is not this project's. If it prints STOP, do not continue.

## 3. init, guard, plan, apply

Per project, with `<env>` = `staging` or `production`. Run `init` with `-reconfigure` every time you switch.

```sh
terraform init -reconfigure -backend-config="bucket=<state-bucket>"
```

Guards (prove the initialised bucket belongs to this project). **If any guard prints STOP, do not continue.** Run the ownership check first, every time:

```sh
gcloud storage buckets list --project=<project-id> --filter="name=<state-bucket>" --format="value(name)"
```

It lists only buckets that belong to the named project, so it prints the bucket name only if `<state-bucket>` is in `<project-id>`. Empty output: STOP. (A plain `describe` by name would not prove this, because it succeeds for any bucket you can read, whichever project holds it.)

First use: the state must be empty. This shows only that the state is empty, not whose bucket it is, which is why the ownership check above is needed too.

```sh
test -z "$(terraform state list)" && echo "EMPTY: first use, OK" || echo "STOP: state is not empty"
```

Afterwards (any later use): the stored project id must equal the id in the tfvars.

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
| staging | `11 to import, 32 to add, up to 9 to change, 0 to destroy` |
| production | `11 to import, 35 to add, up to 9 to change, 0 to destroy` |

The 32 additions: 7 added APIs, the identity pool, the provider, `gh-deployer`, its workloadIdentityUser binding, 8 predefined role grants, the custom role `ghDeployerRead` and its grant, the act-as grants on the default compute account and on the App Engine default account, and the backup schedule (24); plus the `functions-runtime` account, its 2 predefined role grants, the custom role `functionsRuntime` and its grant, the 2 secret accessor grants and the deployer's act-as grant on it (8). Production adds the notification channel and 2 alert policies (35).

Importing an already-enabled API most likely records `disable_on_destroy = true` in state, so each adopted API may show an in-place update. The exact rule:

- Imports and adds are exactly as counted above (11 import; 32 add on staging, 35 on production). 0 to destroy. No "must be replaced" anywhere.
- At most 8 changes on `google_project_service.adopted[...]`, each touching ONLY `disable_on_destroy`.
- At most 1 change on `google_firestore_database.default`, touching ONLY `deletion_policy`.
- Anything else: STOP and report.

To see which attributes a change touches, read the plan body of every resource marked `~` (the changed lines start with `~`). The summary count alone is not enough.

STOP ON ANY REPLACE OR DESTROY, AND ON ANY OTHER CHANGE. DO NOT APPLY. Report the plan to the owner. Only after the owner agrees is a variable corrected and the plan re-run. The database and secrets also carry `prevent_destroy`, so such a plan fails by design. To find the difference, compare with `gcloud firestore databases describe --database="(default)" --project=<project-id>` and the secret describe output.

Save the plan to the git-ignored file (`-out=<env>.plan`) and apply that exact file, never a fresh plan.

## 4. The second change (after the first apply is confirmed clean)

Point-in-time recovery for both projects and delete protection for staging. Per project, with `<env>`:

1. In `<env>.tfvars` set `database_pitr_enabled = true`; in `staging.tfvars` also set `database_delete_protection = true` (production already is).
   Commit the edited `.tfvars` files to the same pull request before it is merged: they are tracked, so otherwise the repository would not describe what is applied, and the next plan would propose undoing it.
2. Initialise for that project, and run the guards from section 3 (ownership check, then the project id match). If a guard prints STOP, do not continue.

```sh
terraform init -reconfigure -backend-config="bucket=<state-bucket>"
```

3. Plan:

```sh
terraform plan -var-file=<env>.tfvars -var-file=<env>.local.tfvars -out=<env>.plan
```

Expected summary, exactly: `0 to add, 1 to change, 0 to destroy`. The one change is on `google_firestore_database.default` and touches only `point_in_time_recovery_enablement` and, on staging, `delete_protection_state`. Read the plan body of that resource: any other attribute, any other resource, any add or destroy is a STOP. Do not apply; report to the owner.

4. Only when the plan is exactly that:

```sh
terraform apply <env>.plan
rm <env>.plan
```

## 5. Wire the outputs into GitHub

Only after `init` and the guards of section 3 for that same project (the outputs belong to whichever state is initialised):

```sh
terraform output -raw deployer_email
terraform output -raw workload_identity_provider
```

In each GitHub environment (named by `github_environment`) the deploy workflow expects these names:

- SECRETS: `GCP_WIF_PROVIDER` (the `workload_identity_provider` output; it contains the project number), `FROM_EMAIL`, `DEFAULT_BANK_ID`.
- VARIABLES: `GCP_PROJECT_ID`, `GCP_DEPLOYER` (the `deployer_email` output).

Do this at its place in the one order: see "Rollout from today" in `server/DEPLOY.md`, which also has the full setup commands. The workflow job must declare `environment: <that name>` and `permissions: id-token: write`.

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
| `roles/iam.serviceAccountUser` (on `functions-runtime`) | Deploy functions that run as it. |
| `roles/iam.serviceAccountUser` (on the default compute account) | Kept: builds may need it (the CLI sets no build account), and the pipeline's align step needs it to put a job token back on the default account after a rollback. |
| `roles/iam.serviceAccountUser` (on the App Engine default account) | The deploy CLI (firebase-tools 15.40.0) checks act-as on this account whenever it deploys functions, and stops without it. The account holds Editor, as does the default compute account the deployer can already act as, so this adds no new reach. Remove when the CLI drops the check. |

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

Stop writes first. Pause the schedulers (list, then pause each job, and resume after). First check that no scheduler jobs exist in another region; the commands below cover only `us-central1`:

```sh
gcloud scheduler locations list --project=<project-id>
gcloud scheduler jobs list --location=<each-location-listed> --project=<project-id>
gcloud scheduler jobs list --location=us-central1 --project=<project-id>
gcloud scheduler jobs pause <job-name> --location=us-central1 --project=<project-id>
gcloud scheduler jobs resume <job-name> --location=us-central1 --project=<project-id>
```

If `gcloud scheduler locations list` shows jobs in any region other than `us-central1`, pause them there too, with the same command shape and that region, and resume them there afterwards:

```sh
gcloud scheduler jobs pause <job-name> --location=<other-region> --project=<project-id>
gcloud scheduler jobs resume <job-name> --location=<other-region> --project=<project-id>
```

Then set `database_delete_protection = false` in `<env>.tfvars`, and initialise and guard that project (section 3: `init -reconfigure`, ownership check, project id match; STOP means stop), plan and apply that exact plan:

```sh
terraform plan -var-file=<env>.tfvars -var-file=<env>.local.tfvars -out=<env>.plan
terraform apply <env>.plan
rm <env>.plan
```

Then:

```sh
gcloud firestore databases delete --database="(default)" --project=<project-id>
gcloud firestore databases restore --source-backup=<backup-name> --destination-database="(default)" --project=<project-id>
```

Afterwards redeploy rules and indexes by hand as described in `server/DEPLOY.md` ("Deploy by hand"; the pipeline's guard does not block a redeploy of the commit that is live), set `database_delete_protection` back to `true` in `<env>.tfvars`, and run the plan again:

```sh
terraform plan -var-file=<env>.tfvars -var-file=<env>.local.tfvars -out=<env>.plan
```

It will show in-place changes on the database (a restored database has delete protection and point-in-time recovery off) and the backup schedule as a create (deleting a database deletes its schedules). Review it with the owner; if it shows anything else, STOP. Then apply that exact plan and resume the schedulers:

```sh
terraform apply <env>.plan
rm <env>.plan
```

Both options need the owner's explicit approval before running.

## Deliberately not managed here

Cloud Functions, Firestore rules and indexes, Cloud Scheduler jobs (all deployed by the Firebase CLI), secret values and versions, the state bucket, other workload identity pools in the projects, and the functions' runtime service accounts.
