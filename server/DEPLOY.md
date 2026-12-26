# Deploying the server

The server is the Cloud Functions, Firestore rules and Firestore indexes in `server/`. They deploy through GitHub Actions (`.github/workflows/deploy.yml`) to the staging project (`mcduck-bank-2027-stage`) and then the production project (`mcduck-bank-2027`). No key is stored anywhere: the workflow proves who it is to Google through workload identity federation (see `server/terraform/README.md`).

## Rollout from today

This is the one order for everything that is not live yet. The other runbooks give the commands for a step. They do not give another order. Each step says whether it needs you and what is live if it fails.

**Merging this branch is itself the first pipeline deploy.** `deploy.yml` lists its own path, and this branch changes it, so the merge starts a deploy. If you merge before setup, nothing in Google is reached, but GitHub creates an unprotected `staging` environment on its own, and the run ends with a `failure` record. So do the steps in this order.

1. **Push the branch and open a pull request.** You push. CI runs. If it fails: nothing is live, fix and push again.
2. **Terraform on staging, then on production** (`server/terraform/README.md`, sections 1 to 4). You do each project: the plan is shown to you, you give the go-ahead, then apply, then the second change (point-in-time recovery). That change edits the tracked `staging.tfvars` and `production.tfvars`: commit those edits to the same pull request before the merge, so the repository describes what is applied and a later plan does not undo it. If it fails: the apps and functions are untouched. Terraform has added only some of the identity and settings. Run the plan again. Never apply a plan you have not been shown. This step also creates the `functions-runtime` account that the functions run as; it must exist before the first deploy to that project (see "Functions run as `functions-runtime`").
3. **`scripts/github-settings.sh`**: the dry run, then `--apply`, then `--verify` (see "One-time setup", section 1). You run it as the repository admin. If it fails: environments are protected first, so a failure leaves them protected. It is safe to run again. Nothing is deployed.
4. **Environment secrets and variables** (see "One-time setup", section 2; the values come from Terraform, `server/terraform/README.md` section 5). You set them. Only after step 3 shows "all protections in place". If it fails: nothing is live. A deploy would stop at sign-in to Google.
5. **First-run checklist on both projects** (below). You do it. If it fails: nothing is live. The only change is the cleanup policy, which is harmless.
6. **Merge the pull request.** You merge. This starts the first deploy (see the paragraph above).
7. **Staging deploy.** It runs by itself; the align step makes the four job tokens follow their functions. After it, the owner signs in, makes and confirms one request on the Stage app; a staging schedule is run on demand only if the owner agrees. If it fails: staging only. The production job does not start.
8. **You approve production**, after reading the staging result and not within an hour of a scheduled run. If it fails: see "When a deploy fails twice" and "The deploy step passed but the check failed".
9. **Make `app` a required check**, once it has passed on a hosted runner (see "Making the app check required"). You change one line and run `--apply`. If you skip it: `app` is not required, and nothing else changes.
10. **Apple setup and the app-release secrets** (`ios/RELEASE.md`, "One-time setup"). You do it. If it fails: nothing is live. No tag exists yet.
11. **The first tag** (`ios/RELEASE.md`, "Cut a release"). You push it and approve its production job. If it fails: nothing in Google changes. TestFlight may have no new build.

**If a hosted-runner change breaks `server` or `terraform`.** Both are required checks. If a change to a runner label or image makes one of them fail, a pull request runs its own version of the workflow, so first try the fix in a pull request (a change to the runner label or image in that pull request is what its checks will run). Only if the break is on GitHub's side and no repository change can fix it (for example the runner label no longer exists for anyone), you unblock it by hand. In GitHub: Settings, Rules, Rulesets, `main-requires-pull-request-and-checks`, Edit. Remove the failing check from "Require status checks" (or set Enforcement to Disabled). Merge the fix. Then restore the ruleset: run `scripts/github-settings.sh --apply`, then `--verify`. Do not leave the ruleset weakened.

## Who the production gate is

The gate is the owner's GitHub login. That login can merge to `main`, approve a production deploy and create release tags, and so can any tool acting with that login (the `gh` CLI, a saved token, an agent session). Treat that login, and every machine and token it is signed in on, as the key to production. The second pair of eyes in this process is the owner reading the staging result before approving; there is no second person.

## How a change flows

1. Open a pull request. CI runs `server`, `app` and `terraform`. `server` and `terraform` must pass before it can merge. `app` also runs but is not required yet (see "Making the app check required" below).
2. Merge to `main`. The deploy workflow starts only on a push to `main` that changes something that is deployed: `server/**` except Markdown files, `server/terraform/**` and `server/functions/test/**`, plus the workflow, `.github/actions/deploy-server/**` and `.github/scripts/**`. A documentation or Terraform edit starts no deploy and asks for no approval. It runs CI again on the merged commit, with the app build skipped: only `server` and `terraform` gate a deploy.
3. The `staging` job deploys by itself and then verifies.
4. The `production` job then waits for approval. In GitHub: Actions, open the "Deploy server" run, click "Review deployments", tick `production`, "Approve and deploy".
5. After approval the `production` job deploys and verifies.

Version 1.5 (the interest bearing flag) needs the setup script for the flag run once in each project, before the 1st of the next month. From `server/functions/`, run `node scripts/set-interest-flags.js --project <project-id> --bank <bank-id>` (a dry run that prints what it would set), then the same command with `--write`. An account without a flag is not paid, and the interest job reports each one.

- Run it before the deploy where you can: the earlier server ignores the flag and members cannot write it, so no account is ever without one once 1.5 is live. Then run it once more after the deploy, to catch anyone who signed up in between.
- This applies to each project in turn. Production: before approving the production deploy, and again after it. Staging deploys by itself on merge: before the merge, or right after it.
- `--project` is that project's id, `--bank` is that project's `DEFAULT_BANK_ID` value, and the script uses the machine's Application Default Credentials for that project.
- The dry run should show exactly one `would set <uid> false` line (the house account) and one `would set <uid> true` line per member.
- An account that changed while the script ran is left as its other writer made it and is listed as `failed`; run the script again and it plans afresh.
- If the 1st of the month arrives before the script has run: run it (dry run, then `--write`), then run `payInterest` again within the same Central-time month, as in [Re-run a scheduled job](#re-run-a-scheduled-job). Until that re-run succeeds, expect the managers' message that interest was not paid to everyone and a nightly reconcile alarm that interest has not run this month. Once the next month has started, the missed month is never paid.

### Waiting runs

What is certain: a newer run never cancels a deploy that is already running (the concurrency groups `deploy-staging` and `deploy-production` do not cancel in-progress runs), and the guard (below) refuses any run whose commit is older than a deploy that may be live.

Confirm on the first runs: how a production run that is waiting for approval interacts with a newer run for the same group (it may be replaced, or both may wait). Until you have seen it, when two production runs wait, approve only the newest and reject the older one ("Review deployments", "Reject"). Rejecting is always safe.

### The guard

Before anything is deployed, `.github/scripts/last-deployed.js` reads GitHub's deployment record of that environment, newest first, and stops at the newest deployment whose latest status is `success`: that one was itself guarded, so it already descends from everything before it. Every `failure` or `error` record newer than it also counts as "may be live" (a failed run can still have changed the project). The commit being deployed must descend from that success and from each of those failures, or the job stops. Records still waiting or in progress, or marked `inactive`, are not counted. If the newest 500 records contain no success and the list does not end there (a long run of stale non-success records), or the API fails, the job fails: it never deploys blind. In that case see "Recovery when the guard cannot see the window". On the first deploy of a project that was set up first, there is no record and the log says so. If the merge came before setup, the first run left a `failure` record: every later commit descends from it, so the guard passes.

### The align step

Between the deploy step and verify, `server/functions/scripts/align-schedules.js` makes each scheduled job's token follow its function's deployed account (see "Functions run as `functions-runtime`"). It does not run if the deploy step failed.

### What the verify step checks

`server/functions/scripts/verify-deploy.js` runs after every deploy:

- every function named in `index.js` is deployed and `ACTIVE` (a deployed function that is not in `index.js` is only a warning);
- every scheduled function's Cloud Scheduler job exists and is in the wanted state: **staging paused** (a job found enabled is paused, so staging never runs real schedules), **production enabled** (a paused job fails the deploy; nothing is changed);
- when the commit's `index.js` uses a `serviceAccount` option in its shared options (judged by that use, not by a constant left behind), every function runs as `functions-runtime` and every schedule's job token is that account (messages say "functions-runtime", "the default account" or "another account", never an address; see the next section). A commit whose `index.js` does not use it (an older one, or one with the option removed, as in a rollback) is not required to; there the check only reports a job token that differs from its own function's account;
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
| No artifact cleanup policy is set | Not set for you. The deployer can only read Artifact Registry, so the CLI cannot set it. Set it by hand on staging too (first-run checklist). | The functions deploy, then the CLI exits non-zero saying it could not set the policy. |
| A function changes its event type unsafely | Updated. | That function's update is skipped with a warning; the deploy still exits 0. Read the log. |
| Opting in or out of declarative security (managed service account) | Accepted. | The deploy aborts, in the functions release phase. |
| An event-triggered function with a retry policy | Accepted. | The deploy aborts in the preparation phase, before anything is released. |
| A `minInstances` increase | Accepted. | The deploy aborts in the preparation phase, before anything is released. |

### Why production checks first: the half-updated project

Without `--force`, the CLI aborts on a removed function (and on a declarative-security change) only in the **functions release phase**, which is after the Firestore indexes were deployed and the rules released. Left alone, production would run the new rules with the old functions. So the production job runs a pre-deploy check first, after authenticating and before the deploy command:

```sh
node scripts/verify-deploy.js --project mcduck-bank-2027 --precheck-removed
```

It makes one `gcloud functions list` call and fails the job, deploying nothing, if a deployed function of the codebase `server` (the CLI's own `firebase-functions-codebase` label) is no longer exported by `index.js`. A function that is exported but not yet deployed is not a failure; it is about to be created. For each leftover function it prints the exact command, for example:

```sh
firebase functions:delete <function> --region us-central1 --project mcduck-bank-2027
```

That is the hand step: run those commands (staging has already deleted the function, because it deploys with `--force`), then re-run the failed job.

### The precheck cannot tell the codebase

The precheck fails closed. A function labelled `server` that `index.js` does not export is a removed function. A deployed function whose name matches an export, but whose `firebase-functions-codebase` label is missing or names another codebase, is ambiguous. The same holds if no function carries the label although some names match. The check then refuses with "cannot tell which codebase these functions belong to" and the names, and deploys nothing. First action: if the label names ANOTHER codebase, stop: that function was deployed by someone or something else, so find out who deployed it and why before any deploy; do not redeploy over it. If the label is merely absent, look at one function's labels (`gcloud functions describe <name> --v2 --region us-central1 --project mcduck-bank-2027 --format="value(labels)"`). If the label is genuinely absent on every function (for example the project was never deployed with a current CLI), deploy once by hand with `firebase deploy --only functions --project mcduck-bank-2027` after reviewing by eye that no function is missing from `index.js`: that deploy labels the functions, and the next pipeline run passes. Do not remove the check.

The retry-policy and `minInstances` aborts happen before anything is released, so they cannot half-update. A declarative-security change is the one other prompt the CLI refuses without `--force` in the release phase, so it can leave the same half-update. It is not checked beforehand (no function here uses it). First action if production shows it: run the verify script as in "The deploy step passed but the check failed", compare the live functions with `index.js`, and fix forward by a new pull request or the emergency rollback. The pre-deploy check does not look for these; only the removed-function case is covered.

So on production:

- **A function removed from source:** the production job fails at the pre-deploy check, before anything is deployed, and prints the delete commands (see "Why production checks first"). Run them by hand with the project named: `firebase functions:delete <function> --region <region> --project mcduck-bank-2027`, then re-run the failed job. Nothing was changed by the failed run.
- **An index removed from the file:** it stays in production. Delete it by hand when you are sure it is unused (Firebase console, Firestore, Indexes).
- **The cleanup policy:** set it by hand once on each project before its first deploy (first-run checklist). The deployer cannot set it. After that the exit is clean.

Removing a function or an index in a pull request therefore deletes it on staging at once and in production only when you do it.

## Log hygiene (the logs are public)

The deploy output is filtered: URLs are replaced with `<url>` and any run of 10 or more digits (such as a project number) with `<digits>`. Success, warning and error lines are kept. The functions parameter file is written with owner-only permission, never printed, and deleted at the end of the job even if the deploy fails. Never add `set -x` or print the file.

Because URLs are filtered, build logs are not linked from the job log. Find them in the Google Cloud console, Cloud Build, History, with the project selected (`https://console.cloud.google.com/cloud-build/builds?project=<project-id>`). Function build failures are explained there.

## First pipeline run: checklist per project

Do this for each project (staging, then production) before the merge in the rollout above, which is the first deploy. Every command names its project.

1. Indexes: `firebase firestore:indexes --project <project-id>` and compare with `server/firestore.indexes.json`. Anything in the project and not in the file is deleted on staging by the first deploy (`--force`) and kept on production. Add it to the file or accept its deletion.
2. Functions: `gcloud functions list --v2 --project <project-id>` and compare with the exports of `server/functions/index.js` (or run `node scripts/verify-deploy.js --project <project-id> --schedules <paused|enabled>` from `server/functions/`). A function deployed but not in the source is deleted on staging, and fails the production deploy until you delete it by hand.
3. The live commit: confirm the commit currently live in the project is an ancestor of `main` (`git merge-base --is-ancestor <sha> origin/main`). The first deploy has no record to compare, so this is the only protection against deploying over something newer.
4. The cleanup policy: `firebase functions:artifacts:setpolicy --project <project-id>`, once, on staging as well as production. The deployer only reads Artifact Registry, so no deploy sets it for you.
5. **Before the first deploy, a full verify reports the account mismatch, and that is expected.** If you run the full verify (the line in item 2) before the first deploy of a commit that uses `functions-runtime`, it reports `runs as the default account, want functions-runtime` on every function and `calls the function as the default account (its token), want functions-runtime` on every job. That is expected then and only then. After the first deploy and align, the same lines are real faults.
6. Production only, before the first approval: run the pre-deploy check by hand and read the answer, to see the codebase label the functions carry: `(cd server/functions && node scripts/verify-deploy.js --project mcduck-bank-2027 --precheck-removed)`. It must print that nothing is missing. If it says it cannot tell which codebase the functions belong to, see "The precheck cannot tell the codebase" now, not during the first approval.

## Deploy by hand (fallback)

Use only if GitHub Actions is unavailable. For an emergency rollback do not use this section: use the script in "Emergency rollback" below. Always pass `--project`.

Always deploy by hand from a clean checkout of a commit that is on `main`, never from a working tree with edits.

A commit older than this version has no `.github/tools/firebase`, so the two lines below that use it fail. Install the tool from `main` first, into a folder outside the checkout, and use that one:

```sh
git fetch origin main
repo="$PWD"
mkdir -p ../firebase-tool && cd ../firebase-tool
git --git-dir="$repo/.git" show origin/main:.github/tools/firebase/package.json > package.json
git --git-dir="$repo/.git" show origin/main:.github/tools/firebase/package-lock.json > package-lock.json
npm ci
export PATH="$PWD/node_modules/.bin:$PATH"
cd "$repo"
```

Then leave out the `npm ci --prefix .github/tools/firebase` and `export PATH` lines in the steps below.

```sh
git fetch origin main
git switch --detach <commit-on-main>
git status --short            # must print nothing
git merge-base --is-ancestor HEAD origin/main && echo "on main: OK"
npm ci --prefix server/functions
npm ci --prefix .github/tools/firebase
export PATH="$PWD/.github/tools/firebase/node_modules/.bin:$PATH"
firebase --version            # must print 15.40.0, the version locked in .github/tools/firebase
```

The pipeline installs the Firebase tool the same way (`npm ci`, so its whole dependency tree is locked). To change the version, edit `.github/tools/firebase/package.json`, run `npm install --package-lock-only --ignore-scripts --registry=https://registry.npmjs.org/` there, and commit both files: that is the one place the version lives.

You need `server/functions/.env.<project-id>` with `FROM_EMAIL` and `DEFAULT_BANK_ID` (git-ignored; never commit it), `firebase login` and `gcloud auth login`. Then, in `server/`, in this order: indexes, then functions, then rules.

```sh
firebase deploy --only firestore:indexes --project mcduck-bank-2027-stage
firebase deploy --only functions --project mcduck-bank-2027-stage
firebase deploy --only firestore:rules --project mcduck-bank-2027-stage
(cd functions && node scripts/align-schedules.js --project mcduck-bank-2027-stage)
(cd functions && node scripts/verify-deploy.js --project mcduck-bank-2027-stage --schedules paused)
```

Why this order: an index takes time to build and a function that runs a new query fails until it exists, so indexes go first. Rules take effect immediately and may assume the new function behaviour, and a function never depends on a rule (it uses the Admin SDK, which ignores rules), so rules go last. The pipeline's single command does not control this order; the hand order is the safe one.

The align line moves each scheduled job's token to its function's account (see "Functions run as `functions-runtime`"); run it after the functions deploy and before verify. Do staging first, then the same with `mcduck-bank-2027` and `--schedules enabled`. A hand deploy leaves no GitHub record. After any hand deploy, nothing older than that commit may be approved in the pipeline (see the rollback section).

## Functions run as `functions-runtime`

The 19 functions run as their own least-privilege account, not the default compute account (which holds Editor). Terraform creates it (`server/terraform/README.md`); `index.js` names it in the shared options as `functions-runtime@` plus the project id. It is written as an expression, not the bare `functions-runtime@` shorthand, because firebase-tools 15.40.0 completes the bare form only for the function's own API call and the invoker grant, not for the Cloud Scheduler job token or the secret-access check.

**It must exist before any deploy that names it** (otherwise the deploy fails part-way, see the first failure below). Apply Terraform on a project before the first deploy from this commit to it (step 2 of "Rollout from today"), by hand or by pipeline.

**The job tokens follow the functions automatically.** On an update the CLI sets each scheduled function's invoker to the new account but does NOT change the token account of an existing Cloud Scheduler job (it compares only schedule, time zone, deadline and retry settings). So after the functions deploy, `server/functions/scripts/align-schedules.js --project <project-id>` makes each of the four jobs (`rateCheck`, `payInterest`, `sendMonthlyStatements`, `reconcile`) call its function as the account the function actually runs as. It changes nothing but a job's token account, is safe to run any number of times, keeps a paused job paused (it looks again and pauses it if the update left it running, even when the update call or the read-back failed) and never resumes or pauses an enabled one, retries a job left in `UPDATE_FAILED`, reports any other bad state with a non-zero exit, and prints job names and gcloud's error text with URLs, long digit runs and addresses masked. The pipeline runs it after the deploy step and before verify, in both jobs; by hand see "Deploy by hand" and the emergency rollback.

Why it matters: while the default compute account holds Editor (which includes `run.routes.invoke`), a job still on the old token keeps working, so a missed run does not stop the schedules today. It would break silently if Editor is ever removed from the default account, and in the REVERSE direction it breaks at once: after a rollback to a commit without the option, a job left on `functions-runtime` is refused, because `functions-runtime` has no project-wide invoke right (only the per-function invoker the CLI sets, which the rollback points back at the default account). Do not run production within an hour of a scheduled run (daily `reconcile` runs at 04:00 Chicago time; the others monthly).

**Failures and the first action for each:**
- *"account does not exist"* (or "service account ... not found"): Terraform was not applied on that project. The timing matters. A single-command deploy (`firebase deploy --only firestore:rules,firestore:indexes,functions`, which is what the pipeline runs) publishes the indexes and the rules FIRST and fails afterwards in the functions release phase, before any function changes. So the rules and indexes of the new commit are live while every function is still the old one. Through the pipeline the first message is probably not "account does not exist" but a permission refusal on a secret (the check that the function's account may read its secrets runs against an account that is not there). First action: apply Terraform on that project (plan shown to the owner first), then re-run the job. Read the rules and indexes as live in the meantime.
- *Verify: `function X: runs as ... want functions-runtime@...`:* the deploy did not move that function. Read the functions step's log for X; re-run the job once.
- *Verify: `schedule X: job ... calls the function as ... (its token)`:* the align step did not run or failed. Read its log, then run `node scripts/align-schedules.js --project <project-id>` from `server/functions/` and re-run verify. Left alone this is harmless only while Editor stays on the default account (see above).
- *Permission denied at run time* (a callable fails with `PERMISSION_DENIED` in the logs, for example on a user lookup, a claims update, a push send, a Firestore access or a secret): the account lacks a permission. First action: roll back (below) if production, then add that one permission in `server/terraform/identity.tf` (custom role `functionsRuntime`), never a broad role, and apply with the owner's go-ahead. Do not grant the default account's roles to it.

**Rollback (redeploy without the option):** remove `serviceAccount` from the shared options in `index.js` (or roll back to an older commit) and deploy. The test in `server/functions/test/unit/index.test.js` that asserts every function runs as `functions-runtime` must change in the same pull request, or CI fails. Removing the option alone is recognised as a rollback by the verify step (it looks at the option's use, not at the constant). The functions return to the default compute account and the CLI re-points each invoker to it. Then `align-schedules.js` moves the four job tokens back to the account their functions run as (the pipeline does it; by hand and in the emergency rollback it is part of the steps). The verify step run with the older `index.js` reports a job token that differs from its function's account, so a missed job shows up. The account and its grants can stay.

## Re-run a scheduled job

Each of the four jobs can be run again by hand. Cloud Scheduler calls the function the same way it does on schedule:

```sh
gcloud scheduler jobs run firebase-schedule-rateCheck-us-central1 --location=us-central1 --project=<project-id>
gcloud scheduler jobs run firebase-schedule-payInterest-us-central1 --location=us-central1 --project=<project-id>
gcloud scheduler jobs run firebase-schedule-sendMonthlyStatements-us-central1 --location=us-central1 --project=<project-id>
gcloud scheduler jobs run firebase-schedule-reconcile-us-central1 --location=us-central1 --project=<project-id>
```

Look at the bank's `job_logs` afterwards.

**Runs made before this version.** Jobs that ran on the older server left no statement markers and no zero-interest records. If a month's jobs ran on the older version, do not re-run that month's statements (resend to one person instead, below): with no markers, a re-run would email everyone again. Re-running interest for such a month may also pay an account that had nothing to pay on the 1st, because no zero record says it was already looked at.

- **Interest: re-run it within the same Central month.** Each account is paid at most once per month, and the month is taken from the clock when the job runs. Run in the same month, it pays only the accounts that failed and skips the rest. An account with nothing to pay (a zero or negative balance, or interest that rounds to zero) is recorded as done for the month, so it is not paid later in the month on a balance that has grown. The exception is a 0% rate: nothing is recorded then, so after correcting a mistaken zero rate you can run the job again in the same month and it pays everyone. Run after midnight on the 1st of the next month, the job pays that month instead, and the missed month is never paid. The nightly reconcile reports `Interest has not run this month` and fails (so you get the alert email every night) until a `payInterest` run succeeds.
- **Statements: a re-run sends only what was not sent.** Before each email the job records that it is sending that account's statement for that month. An account already recorded is skipped. After a send the record gets a `sent_at` time. If the email service refused the message (or no key is set), the record is removed and the next run sends it. After a timeout, a network error or any unknown error the message may still have been delivered, so the record stays and the account is listed under `failed` (the job fails and alerts you). If the function is killed between recording and sending, that one email is lost and never sent twice. In both cases the next run skips the account and lists it under `unconfirmedUids` in the job log result (a record without `sent_at`): check whether that person got it, and if not, resend it as below.
- **Resend one person's statement.** A manager uses "send statements" in the app and picks the person: that always sends and ignores the records. Or call the `sendStatements` callable with that `uid`, a new `key`, and the `year` and `month`.
- **Reconcile** changes no money and can be run any number of times. It fails the run whenever an account does not match its ledger.

## Roll back

Normal path: revert the bad commit and merge the revert like any change: pull request, CI, merge, staging, approve, production. **Do not re-run an old workflow run, and do not try to deploy an older commit.** The guard refuses a commit that does not descend from every deployment that may be live, because an old commit would silently undo newer fixes (rules, indexes, a security change). A revert is a new commit on top of the newest one, so it passes.

### Emergency rollback (fast path, by hand)

When production is broken now and the pipeline is too slow. The danger after a hand rollback is approving **any** production run whose commit still contains the bad change, including commits merged before the revert lands. **Approve nothing until the revert is merged and its run is the one waiting.**

1. **Stop approvals.** Open each waiting "Deploy server" run and reject its production deployment. Any waiting run that contains the bad change would put it back.
2. **Choose the commit.** Look at `main`'s history (`git log --oneline origin/main`; the full 40 characters come from `git log --format=%H origin/main`). If the bad change was the newest merge, the last good commit is the one before it. If other commits were merged after the bad one, they are in production too: rolling back to the commit before the bad one removes them as well. Either pick the newest commit that does not contain the bad change and is known good (a commit before the bad one is always safe), accepting that the later merges are removed for now; or, if the later merges must stay, do not roll back by hand: revert only the bad commit through the normal pipeline instead.
3. **Run the script from `origin/main`'s copy**, from your own checkout (it builds its own copy of the commit in a temporary directory, so your working changes cannot reach production):

```sh
RB="$(mktemp -d)/rollback.sh" && git fetch origin main && git show origin/main:server/scripts/rollback.sh > "$RB" && [ -s "$RB" ] \
  && bash "$RB" <last-good-commit> --project mcduck-bank-2027; rm -rf "$(dirname "$RB")"
```

   The `&&` chain means an empty or missing script is never run, and the last command removes the temporary copy of the script. **If the last line printed is not `ROLLBACK OK: ...`, the rollback did not finish** (a failed fetch or `git show` prints no `ROLLBACK` line at all: that too is "did not finish", nothing was changed). Do not treat the quiet end of a long output as success.

   It takes the production env file `server/functions/.env.mcduck-bank-2027` from your checkout without printing it, refuses anything but a full 40-character commit that is on `origin/main`, runs the pre-deploy check, shows the commit, its subject and the project and waits for you to type the project id, then deploys indexes, functions and rules in that order, aligns the scheduled jobs, and verifies. `mcduck-bank-2027-stage` works the same (its schedules are verified paused). Whatever happens it removes its copy, the copied env file and its temporary directory, and its last line is either `ROLLBACK OK: <project> runs <commit>` or `ROLLBACK FAILED at <step>: <what is live now, first action>` with a non-zero exit. Nothing after a failed step runs, and a failed deploy or align never ends in OK.

   **If the Firebase tool asks a question** (checked against firebase-tools 15.40.0's source; the script runs it interactively on purpose):
   - *"Would you like to delete these indexes? Selecting no will continue the rest of the deployment."* (indexes in the project that the old commit's index file does not list, such as ones the bad change added). Answer **no**: the extra indexes are kept (harmless), the indexes step carries on and succeeds. Yes deletes them, which is not needed for a rollback.
   - *"Would you like to proceed with deletion? Selecting no will continue the rest of the deployments."* (functions in the project that the commit does not export). The precheck refuses before this can happen, so you should not see it. If you do, no keeps them and carries on, and the verify step will report them as a warning.
   - *"Would you like to proceed with deployment?"* (functions that newly retry on failure, or raise the minimum-instances bill) and *"... opt out of declarative security ... Continue?"* (and the matching "enable" and "modify roles" questions). **No ends the deploy** with "Deployment canceled", the functions step fails, and the last line is `ROLLBACK FAILED at deploy-functions`. Answering no is then the safe stop; run the script again and answer yes only if you accept that change.
   - *"How many days do you want to keep container images before they're deleted?"* (no cleanup policy yet): enter a number. The functions are already deployed at that point; if this step then fails, the last line says `deploy-functions` even though the code is live, and running again is safe.

   The check scripts run from `origin/main`'s copies, because an older commit's scripts may not have `--precheck-removed` or may not exist; `--index` points them at the target commit's own `index.js`.

   **What a failed step means** (the last line says the same; every step can be repeated, so **run the script again** after fixing the cause):
   - *checkout*: you ran it outside your checkout; nothing was changed. `cd` into the repository and run it again.
   - *fetch, commit, copy, env-file, script-copies, dependencies, precheck, confirmation*: nothing was deployed. If the precheck printed `firebase functions:delete` commands, a function added by the bad change is live: run the printed command with `--project mcduck-bank-2027`, then run the script again. If it says it cannot tell which codebase the functions belong to, see "The precheck cannot tell the codebase".
   - *deploy-indexes*: nothing of the rollback is live yet (an index may have started to build).
   - *deploy-functions*: the indexes are the commit's, the functions may be part-updated, the rules are unchanged. See `gcloud functions list --v2 --project mcduck-bank-2027`. If the message says an account does not exist, see "Functions run as `functions-runtime`".
   - *deploy-rules*: indexes and functions are the commit's, the rules are the old ones.
   - *align*: everything is deployed but scheduled jobs may still call their functions as the old account.
   - *verify*: everything was deployed and aligned but a check found a problem; read the problem lines, and see "The deploy step passed but the check failed".
4. **Merge the revert** of the bad commit through a pull request, then approve only that run's production deployment. The pipeline's record only knows about pipeline deploys; until the revert has gone through, the record says the bad commit is the newest that may be live, and the guard correctly refuses anything older than it. The revert descends from the bad commit, so it passes. **The revert-based deploy is a no-op only if the bad commit was the newest merge.** If later commits were merged after it, the hand rollback removed them too, and the revert-based deploy brings them back; that is intended, because they do not contain the bad change, but check that before approving.
5. **Never cancel a deploy job while it is running.** A cancelled deploy can leave the project half-updated. If one was cancelled, treat the project as possibly on that commit: run the verify script by hand (`node scripts/verify-deploy.js --project <project-id> --schedules <paused|enabled>` from `server/functions/`) and compare the live functions with `index.js` before approving anything.

## The deploy step passed but the check failed

If the "Deploy rules, indexes and functions" step is green and "Verify the deploy" is red, **the code is live**. The project is not on the previous commit. Read the problem lines in the verify step's log; each line names one thing.

- **A function is missing, or not `ACTIVE`:** the deploy partly failed or is still rolling out. First action: `gcloud functions list --v2 --project <project-id>` and look at that function's state; check Cloud Build history for a build error (see "Log hygiene"). Re-run the failed job once if the state is a transient `DEPLOYING`.
- **A schedule is paused on production, or enabled on staging:** on staging the check pauses the jobs itself and re-checks, so a remaining problem means the pause failed (a permission error in the log). On production a paused job means money-moving schedules are not running: first action, `gcloud scheduler jobs list --location=us-central1 --project=mcduck-bank-2027`, then resume the job only if it was paused by mistake (`gcloud scheduler jobs resume <job> --location=us-central1 --project=mcduck-bank-2027`).
- **A callable does not refuse an unauthenticated call:** treat as a security incident. First action: decide whether to roll back at once (emergency rollback above) before investigating; do not leave it live while you read.

Production failing after staging passed does not mean production is untouched. Decide with the log: if the deploy step failed twice, see below; if only verify failed, the code is live.

## When a deploy fails twice

The job retries once by itself. If the deploy step fails twice:

1. Read the filtered log of the failing step. A permission error means the deployer identity lacks a role (see the roles table in `server/terraform/README.md`); do not widen it with an owner or editor role. **Exception:** a permission refusal on a secret, or "account does not exist", on a project where Terraform was never applied for `functions-runtime`, is not a missing deployer role. The indexes and rules were already published and no function changed. First action: apply Terraform on that project (see "Functions run as `functions-runtime`", first failure), then re-run the job.
2. A production failure at "Refuse while a removed function is still deployed": run the printed `firebase functions:delete` commands with `--project mcduck-bank-2027`, then re-run the failed job. Nothing had been deployed.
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

## Recovery when the guard cannot see the window

The guard fails with "no successful deployment ... within the newest 500 records". That means 500 or more non-success records pile up newer than any success (for example many cancelled or failed runs). First confirm that none of their commits is live: check `gcloud functions list --v2 --project <project-id>` and the failed runs' logs. Then retire the stale records so the guard ignores them. Mark each inactive (it stays in history, but is not counted):

```sh
gh api "repos/tbailey1712/mcduck-bank/deployments?environment=<environment>&per_page=100" --jq '.[].id'
gh api -X POST "repos/tbailey1712/mcduck-bank/deployments/<deployment-id>/statuses" -f state=inactive
```

or delete a deployment outright (GitHub requires it to be inactive first, so post the inactive status, then):

```sh
gh api -X DELETE "repos/tbailey1712/mcduck-bank/deployments/<deployment-id>"
```

Never retire the record of a commit that may be live. Then re-run the failed job.

## One-time setup

Run as the repository owner, logged in with `gh auth login`.

### 1. Repository settings (before any secret)

```sh
scripts/github-settings.sh           # dry run: prints what it would change
scripts/github-settings.sh --apply
scripts/github-settings.sh --verify  # reads everything back and checks it; changes nothing
```

The read-back (printed at the end of `--apply`, and by `--verify`) shows, for each environment, the custom-branch-policy flag, the policy names and the reviewer count; the default workflow token permission and whether Actions may approve pull requests; the fork pull request approval setting; and, for each of the two rulesets, its enforcement, its required status check names and its bypass actor count. Any line starting `MISMATCH` is a problem.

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

Follow "Rollout from today". The merge there is the first deploy. If both projects were set up first, staging deploys with no earlier deployment on record (the guard skips and the log says so). Approve production once staging is verified.

## Making the app check required

`app` runs on pull requests but is not a required check until it has passed on a hosted runner. When it has, change one line in `scripts/github-settings.sh`, the list near the top that both `--apply` and `--verify` read, and re-run `--apply`:

```
REQUIRED_CHECKS="app,server,terraform"
```
