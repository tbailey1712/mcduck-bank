# Deploying the server

The server is the Cloud Functions, Firestore rules and Firestore indexes in `server/`. They deploy through GitHub Actions (`.github/workflows/deploy.yml`) to the staging project (`mcduck-bank-2027-stage`) and then the production project (`mcduck-bank-2027`). No key is stored anywhere: the workflow proves who it is to Google through workload identity federation (see `server/terraform/README.md`).

## How a change flows

1. Open a pull request. CI runs the checks `server`, `app` and `terraform`; all three must pass before it can merge.
2. Merge to `main`. The deploy workflow starts only on a push to `main` that touches `server/**`, the workflow itself or `.github/scripts/**`. It first runs CI again on the merged commit.
3. The `staging` job deploys by itself and then verifies.
4. The `production` job then waits for approval. In GitHub: Actions, open the "Deploy server" run, click "Review deployments", tick `production`, "Approve and deploy". Only the required reviewer can do this.
5. After approval the `production` job deploys and verifies.

Only one staging deploy and one production deploy run at a time; a second one waits (it is never cancelled half way). While a run waits for approval, a newer push can overtake it: approve or reject the newest run, and reject the stale one.

## What the verify step checks

`server/functions/scripts/verify-deploy.js` runs after every deploy:

- every function named in `index.js` is deployed and `ACTIVE` (a deployed function that is not in `index.js` is a warning);
- every scheduled function's Cloud Scheduler job exists and is in the wanted state: **staging paused** (a job found enabled is paused, so staging never runs real schedules), **production enabled** (a paused job fails the deploy; nothing is changed);
- every callable refuses an unauthenticated call;
- when a previous successful deployment exists, that commit is an ancestor of this one.

It prints names and states only. The workflow never passes `--allow-pause`; pausing is refused on any project id not ending in `-stage`.

## The deploy command and what `--force` does

```sh
firebase deploy --only firestore:rules,firestore:indexes,functions --project "$GCP_PROJECT_ID" --non-interactive --force
```

If it exits non-zero it is run once more. This matters because the Firebase CLI can exit non-zero when it cannot set the artifact cleanup policy even though every function deployed; `--force` sets that policy.

`--force` also auto-confirms things a person would otherwise be asked about. **In particular it deletes, without asking, every deployed function that is no longer in the source, and every Firestore index and field override that is not in `firestore.indexes.json`.** It also accepts functions that change event type, functions with a retry policy, `minInstances` cost increases, and security changes. Removing a function or an index in a pull request therefore removes it from the cloud on the next deploy. Review those diffs with that in mind.

## Log hygiene (the logs are public)

The deploy output is filtered: URLs are replaced with `<url>` and any run of 10 or more digits (such as a project number) with `<digits>`. Success, warning and error lines are kept. The functions parameter file is written with owner-only permission, never printed, and deleted at the end of the job even if the deploy fails. Never add `set -x` or print the file.

## Deploy by hand (fallback)

Use only if GitHub Actions is unavailable. Always pass `--project`. From the Mac, logged in with `firebase login` and `gcloud auth login`, in `server/`:

```sh
firebase deploy --only firestore:rules,firestore:indexes --project mcduck-bank-2027-stage
firebase deploy --only functions --project mcduck-bank-2027-stage
(cd functions && node scripts/verify-deploy.js --project mcduck-bank-2027-stage --schedules paused)
```

Do staging first, then the same with `mcduck-bank-2027` and `--schedules enabled`. The functions need `server/functions/.env.<project-id>` with `FROM_EMAIL` and `DEFAULT_BANK_ID` (untracked; never commit it). Deploy functions before rules. A hand deploy leaves no GitHub deployment record, so the next pipeline run compares against the last pipeline deploy, not yours.

## Roll back

Revert the bad commit and merge the revert like any change: pull request, CI, merge, staging, approve, production. **Do not re-run an old workflow run, and do not try to deploy an older commit.** The pipeline reads GitHub's record of the last successful deployment of each environment and refuses to deploy a commit that does not descend from it, because an old commit would silently undo newer fixes (rules, indexes, a security change). A revert is a new commit on top of the newest one, so it passes that check.

If a deploy is refused with "does not descend from the last deployed commit", you are deploying something older than what is live. Merge a revert instead.

## When a deploy fails twice

The job retries once by itself. If it fails twice:

1. Read the filtered log of the failing step. A permission error means the deployer identity lacks a role (see the roles table in `server/terraform/README.md`); do not widen it with an owner or editor role.
2. Check whether the functions actually deployed: `gcloud functions list --v2 --project <project-id>`. A failure that says only that the cleanup policy could not be set means the code is live; run `firebase functions:artifacts:setpolicy --project <project-id>` by hand.
3. If production failed but staging passed, production is still on the previous commit and still works. Fix forward with a new pull request, or revert.
4. If a failure is transient, re-run the failed jobs from the run page (the same commit; allowed because it is not older than the last deploy). Only the failed job reruns, and it re-asks for approval if it is production.
5. Last resort: deploy by hand (above).

## One-time setup

Run as the repository owner, logged in with `gh auth login`.

### 1. Repository settings

```sh
scripts/github-settings.sh           # dry run: prints what it would change
scripts/github-settings.sh --apply
```

It requires a pull request (no required approvals, since the owner cannot approve their own) and the checks `server`, `app`, `terraform` on `main`; restricts `v*` tags to admins; creates the environments `staging`, `production` (required reviewer: you), `app-release` and `app-release-production`; sets the default workflow token to read-only; stops Actions from approving pull requests; and requires approval for fork pull request workflows. It leaves the existing `ProtectBranch` ruleset alone, sets no secrets or variables, and can be re-run safely.

### 2. Environment secrets and variables

Set these in both `staging` and `production` (replace `<...>`). Values are read from standard input so they never enter shell history: paste, press Return, then Ctrl-D (or use `< file`).

```sh
gh secret set GCP_WIF_PROVIDER --env staging --repo tbailey1712/mcduck-bank
gh secret set FROM_EMAIL       --env staging --repo tbailey1712/mcduck-bank
gh secret set DEFAULT_BANK_ID  --env staging --repo tbailey1712/mcduck-bank
gh variable set GCP_PROJECT_ID --env staging --repo tbailey1712/mcduck-bank --body mcduck-bank-2027-stage
gh variable set GCP_DEPLOYER   --env staging --repo tbailey1712/mcduck-bank < deployer-email.txt
```

Then the same five with `--env production` and `--body mcduck-bank-2027`.

| Name | Kind | Value | Comes from |
| --- | --- | --- | --- |
| `GCP_WIF_PROVIDER` | secret | `projects/<project-number>/locations/global/workloadIdentityPools/<pool>/providers/<provider>` | `terraform output -raw workload_identity_provider` in `server/terraform/`, for that project |
| `FROM_EMAIL` | secret | `<sender address>` | the sender address the functions send mail from |
| `DEFAULT_BANK_ID` | secret | `<bank id>` | the bank's id in that project's Firestore |
| `GCP_PROJECT_ID` | variable | `mcduck-bank-2027-stage` / `mcduck-bank-2027` | the project id |
| `GCP_DEPLOYER` | variable | `gh-deployer@<project-id>.iam.gserviceaccount.com` | `terraform output -raw deployer_email` |

The secrets are masked in the public logs. `FROM_EMAIL` and `DEFAULT_BANK_ID` may not contain a newline, double quote, backslash, dollar sign or backtick (the workflow refuses them rather than write a broken file). The two Secret Manager secrets the functions use are in the cloud project, not in GitHub.

### 3. First run

Merge a small change under `server/`. Staging deploys with no previous deployment on record (the ancestor check is skipped and the log says so). Approve production once staging is verified.
