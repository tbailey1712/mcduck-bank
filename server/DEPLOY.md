# Deploying the server

The server is the Cloud Functions, Firestore rules and Firestore indexes in `server/`. They deploy through GitHub Actions (`.github/workflows/deploy.yml`) to the staging project (`mcduck-bank-2027-stage`) and then the production project (`mcduck-bank-2027`). No key is stored anywhere: the workflow proves who it is to Google through workload identity federation (see `server/terraform/README.md`).

## Who the production gate is

The gate is the owner's GitHub login. That login can merge to `main`, approve a production deploy and create release tags, and so can any tool acting with that login (the `gh` CLI, a saved token, an agent session). Treat that login, and every machine and token it is signed in on, as the key to production. The second pair of eyes in this process is the owner reading the staging result before approving; there is no second person.

## How a change flows

1. Open a pull request. CI runs `server`, `app` and `terraform`. `server` and `terraform` must pass before it can merge. `app` also runs but is not required yet (see "Making the app check required" below).
2. Merge to `main`. The deploy workflow starts only on a push to `main` that changes something that is deployed: `server/**` except Markdown files, `server/terraform/**` and `server/functions/test/**`, plus the workflow, `.github/actions/deploy-server/**` and `.github/scripts/**`. A documentation or Terraform edit starts no deploy and asks for no approval. It runs CI again on the merged commit, with the app build skipped: only `server` and `terraform` gate a deploy.
3. The `staging` job deploys by itself and then verifies.
4. The `production` job then waits for approval. In GitHub: Actions, open the "Deploy server" run, click "Review deployments", tick `production`, "Approve and deploy".
5. After approval the `production` job deploys and verifies.

### Waiting runs

What is certain: a newer run never cancels a deploy that is already running (the concurrency groups `deploy-staging` and `deploy-production` do not cancel in-progress runs), and the guard (below) refuses any run whose commit is older than a deploy that may be live.

Confirm on the first runs: how a production run that is waiting for approval interacts with a newer run for the same group (it may be replaced, or both may wait). Until you have seen it, when two production runs wait, approve only the newest and reject the older one ("Review deployments", "Reject"). Rejecting is always safe.

### The guard

Before anything is deployed, `.github/scripts/last-deployed.js` reads GitHub's deployment record of that environment. Every earlier deployment whose latest status is `success`, `failure` or `error` counts as "may be live" (a failed run can still have changed the project). The commit being deployed must descend from every one of them, or the job stops. Runs still waiting or in progress are not counted. If the record cannot be read in full (an API error, or more than 500 deployments), the job fails: it never deploys blind. On the first deploy there is no record and the log says so.

### What the verify step checks

`server/functions/scripts/verify-deploy.js` runs after every deploy:

- every function named in `index.js` is deployed and `ACTIVE` (a deployed function that is not in `index.js` is only a warning);
- every scheduled function's Cloud Scheduler job exists and is in the wanted state: **staging paused** (a job found enabled is paused, so staging never runs real schedules), **production enabled** (a paused job fails the deploy; nothing is changed);
- every callable refuses an unauthenticated call;
- when a previous deployment is recorded, that commit is an ancestor of this one.

It prints names and states only. The workflow never passes `--allow-pause`; pausing is refused on any project id not ending in `-stage`.

## The deploy command, and `--force`

```sh
firebase deploy --only firestore:rules,firestore:indexes,functions --project "<project-id>" --non-interactive [--force]
```

**Staging deploys with `--force`; production deploys without it.** The job passes it explicitly (`force: "true"` / `force: "false"` in `deploy.yml`), so nothing in production is deleted unattended. If the command exits non-zero it is run once more.

What the Firebase CLI (15.40.0, read from its source) does non-interactively:

| Situation | With `--force` (staging) | Without it (production) |
| --- | --- | --- |
| A function was removed from source | Deleted without asking. | The deploy aborts with the exact `firebase functions:delete` commands; nothing is deleted. |
| A Firestore index exists in the project but not in `firestore.indexes.json` | Deleted without asking. | Left in place, with a notice in the log. The rest of the deploy continues. |
| No artifact cleanup policy is set | Set automatically (the default retention). | The functions deploy, then the CLI exits non-zero saying it could not set the policy. |
| A function changes its event type unsafely | Updated. | That function's update is skipped with a warning; the deploy still exits 0. Read the log. |
| Opting in or out of declarative security (managed service account) | Accepted. | The deploy aborts. |

`--force` also skips a cost warning about raising `minInstances`; what production does without it for that case is not verified here, and no function in `index.js` sets `minInstances` today.

So on production:

- **A function removed from source:** the production deploy fails twice with the delete commands in the log. Run them by hand (they are already applied on staging), with the project named: `firebase functions:delete <function> --region <region> --project mcduck-bank-2027`, then re-run the failed job.
- **An index removed from the file:** it stays in production. Delete it by hand when you are sure it is unused (Firebase console, Firestore, Indexes).
- **The cleanup policy:** set it once before the first production deploy (first-run checklist). After that the exit is clean.

Removing a function or an index in a pull request therefore deletes it on staging at once and in production only when you do it.

## Log hygiene (the logs are public)

The deploy output is filtered: URLs are replaced with `<url>` and any run of 10 or more digits (such as a project number) with `<digits>`. Success, warning and error lines are kept. The functions parameter file is written with owner-only permission, never printed, and deleted at the end of the job even if the deploy fails. Never add `set -x` or print the file.

Because URLs are filtered, build logs are not linked from the job log. Find them in the Google Cloud console, Cloud Build, History, with the project selected (`https://console.cloud.google.com/cloud-build/builds?project=<project-id>`). Function build failures are explained there.

## First pipeline run: checklist per project

Do this for each project (staging, then production) before the first merge that triggers a deploy to it. Every command names its project.

1. Indexes: `firebase firestore:indexes --project <project-id>` and compare with `server/firestore.indexes.json`. Anything in the project and not in the file is deleted on staging by the first deploy (`--force`) and kept on production. Add it to the file or accept its deletion.
2. Functions: `gcloud functions list --v2 --project <project-id>` and compare with the exports of `server/functions/index.js` (or run `node scripts/verify-deploy.js --project <project-id> --schedules <paused|enabled>` from `server/functions/`). A function deployed but not in the source is deleted on staging, and fails the production deploy until you delete it by hand.
3. The live commit: confirm the commit currently live in the project is an ancestor of `main` (`git merge-base --is-ancestor <sha> origin/main`). The first deploy has no record to compare, so this is the only protection against deploying over something newer.
4. The cleanup policy: `firebase functions:artifacts:setpolicy --project <project-id>`, once. Production relies on it.

## Deploy by hand (fallback)

Use only if GitHub Actions is unavailable, or for an emergency rollback (below). Always pass `--project`.

Always deploy by hand from a clean checkout of a commit that is on `main`, never from a working tree with edits:

```sh
git fetch origin main
git switch --detach <commit-on-main>
git status --short            # must print nothing
git merge-base --is-ancestor HEAD origin/main && echo "on main: OK"
npm ci --prefix server/functions
```

You need `server/functions/.env.<project-id>` with `FROM_EMAIL` and `DEFAULT_BANK_ID` (git-ignored; never commit it), `firebase login` and `gcloud auth login`. Then, in `server/`, in this order: indexes, then functions, then rules.

```sh
firebase deploy --only firestore:indexes --project mcduck-bank-2027-stage
firebase deploy --only functions --project mcduck-bank-2027-stage
firebase deploy --only firestore:rules --project mcduck-bank-2027-stage
(cd functions && node scripts/verify-deploy.js --project mcduck-bank-2027-stage --schedules paused)
```

Why this order: an index takes time to build and a function that runs a new query fails until it exists, so indexes go first. Rules take effect immediately and may assume the new function behaviour, and a function never depends on a rule (it uses the Admin SDK, which ignores rules), so rules go last. The pipeline's single command does not control this order; the hand order is the safe one.

Do staging first, then the same with `mcduck-bank-2027` and `--schedules enabled`. A hand deploy leaves no GitHub record. After any hand deploy, nothing older than that commit may be approved in the pipeline (see the rollback section).

## Roll back

Normal path: revert the bad commit and merge the revert like any change: pull request, CI, merge, staging, approve, production. **Do not re-run an old workflow run, and do not try to deploy an older commit.** The guard refuses a commit that does not descend from every deployment that may be live, because an old commit would silently undo newer fixes (rules, indexes, a security change). A revert is a new commit on top of the newest one, so it passes.

### Emergency rollback (fast path, by hand)

When production is broken now and the pipeline is too slow:

1. Find the last good commit on `main` (the one before the bad merge).
2. Deploy it by hand to production from a clean checkout, exactly as in "Deploy by hand" with `mcduck-bank-2027` and `--schedules enabled`. Stop any waiting production approval first: open each waiting "Deploy server" run and reject its production deployment, because approving one that contains the bad commit would put it back.
3. Merge the corresponding revert of the bad commit through a pull request. The pipeline's record only knows about pipeline deploys; until the revert has gone through staging and production, the record says the bad commit is the newest that may be live, and the guard correctly refuses anything older than it. The revert descends from the bad commit, so it passes, and it deploys the same code you already put live by hand (a no-op that brings the record up to date).
4. Until step 3 is finished, approve nothing older than the hand-deployed commit.

## The deploy step passed but the check failed

If the "Deploy rules, indexes and functions" step is green and "Verify the deploy" is red, **the code is live**. The project is not on the previous commit. Read the problem lines in the verify step's log; each line names one thing.

- **A function is missing, or not `ACTIVE`:** the deploy partly failed or is still rolling out. First action: `gcloud functions list --v2 --project <project-id>` and look at that function's state; check Cloud Build history for a build error (see "Log hygiene"). Re-run the failed job once if the state is a transient `DEPLOYING`.
- **A schedule is paused on production, or enabled on staging:** on staging the check pauses the jobs itself and re-checks, so a remaining problem means the pause failed (a permission error in the log). On production a paused job means money-moving schedules are not running: first action, `gcloud scheduler jobs list --location=us-central1 --project=mcduck-bank-2027`, then resume the job only if it was paused by mistake (`gcloud scheduler jobs resume <job> --location=us-central1 --project=mcduck-bank-2027`).
- **A callable does not refuse an unauthenticated call:** treat as a security incident. First action: decide whether to roll back at once (emergency rollback above) before investigating; do not leave it live while you read.

Production failing after staging passed does not mean production is untouched. Decide with the log: if the deploy step failed twice, see below; if only verify failed, the code is live.

## When a deploy fails twice

The job retries once by itself. If the deploy step fails twice:

1. Read the filtered log of the failing step. A permission error means the deployer identity lacks a role (see the roles table in `server/terraform/README.md`); do not widen it with an owner or editor role.
2. A production failure that tells you functions were removed from source: run the printed `firebase functions:delete` commands with `--project mcduck-bank-2027`, then re-run the failed job.
3. A failure that says only that the cleanup policy could not be set means the code is live (the functions deployed first); run `firebase functions:artifacts:setpolicy --project <project-id>` and re-run the failed job.
4. Check what is actually live: `gcloud functions list --v2 --project <project-id>`. A failed deploy can leave some functions updated and others not.
5. A transient failure: re-run the failed jobs from the run page (same commit; allowed, because it is not older than anything recorded). A production re-run asks for approval again.
6. Last resort: fix forward with a new pull request, or the emergency rollback.

## Recovery when the guard refuses because a recorded commit is missing

The guard message says a recorded deployed commit "is not in this checkout". The commit is recorded in GitHub's deployment history but is not in `main`'s history, usually after a force-push or a rewritten branch. Do not bypass the guard. As the owner:

1. Decide what is live. Deploy a known good commit on `main` to that project by hand (see "Deploy by hand"): this overwrites whatever the missing commit left behind.
2. Retire the stale record so the guard ignores it. Find it, then mark it inactive (inactive records are not counted):

```sh
gh api "repos/tbailey1712/mcduck-bank/deployments?environment=<environment>&sha=<missing-sha>" --jq '.[].id'
gh api -X POST "repos/tbailey1712/mcduck-bank/deployments/<deployment-id>/statuses" -f state=inactive
```

3. Re-run the failed job.

## One-time setup

Run as the repository owner, logged in with `gh auth login`.

### 1. Repository settings (first, before any secret)

```sh
scripts/github-settings.sh           # dry run: prints what it would change
scripts/github-settings.sh --apply
scripts/github-settings.sh --verify  # reads everything back; changes nothing
```

It protects the environments first (`staging` and `production` deploy from `main` only; `app-release` and `app-release-production` from `v*` tags only; `production` and `app-release-production` require you as reviewer), then sets the default workflow token to read-only, stops Actions from approving pull requests and requires approval for fork pull request workflows, and last creates two rulesets: a pull request (no required approvals, since the owner cannot approve their own) with the checks `server` and `terraform` on `main`, and `v*` tags restricted to admins. It leaves the existing `ProtectBranch` ruleset alone, sets no secrets or variables, and is safe to re-run. The environment step replaces each environment's reviewer list by design.

**Do not set any environment secret or variable until `scripts/github-settings.sh --apply` has succeeded and its read-back summary shows every protection `OK` (it ends with "all protections in place"). To check again at any time, run `scripts/github-settings.sh --verify`.** An environment without its branch rule would hand its secrets to any workflow that names it.

### 2. Environment secrets and variables

Set these in both `staging` and `production`. Values are read from standard input so they never enter shell history: paste, press Return, then Ctrl-D (or use `< file`).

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
| `GCP_WIF_PROVIDER` | secret | `projects/<project-number>/locations/global/workloadIdentityPools/<pool>/providers/<provider>` | `terraform output -raw workload_identity_provider` in `server/terraform/`, for that project (after `init` and the guard for that project) |
| `FROM_EMAIL` | secret | `<sender address>` | the sender address the functions send mail from |
| `DEFAULT_BANK_ID` | secret | `<bank id>` | the bank's id in that project's Firestore |
| `GCP_PROJECT_ID` | variable | `mcduck-bank-2027-stage` / `mcduck-bank-2027` | the project id |
| `GCP_DEPLOYER` | variable | `gh-deployer@<project-id>.iam.gserviceaccount.com` | `terraform output -raw deployer_email` |

The secrets are masked in the public logs. `FROM_EMAIL` and `DEFAULT_BANK_ID` may not contain a newline, double quote, backslash, dollar sign or backtick (the workflow refuses them rather than write a broken file). The two Secret Manager secrets the functions use live in the cloud project, not in GitHub.

### 3. First run

Complete the "First pipeline run" checklist for each project, then merge a small change under `server/`. Staging deploys with no earlier deployment on record (the guard skips and the log says so). Approve production once staging is verified.

## Making the app check required

`app` runs on pull requests but is not a required check until it has passed on a hosted runner. When it has, add one line to the `required_status_checks` list in `scripts/github-settings.sh`, next to `server` and `terraform`, and re-run `--apply`:

```
        {"context": "app"},
```
