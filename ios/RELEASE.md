# Releasing the iOS app

Pushing a version tag builds the app on GitHub and uploads it to TestFlight (`.github/workflows/app-release.yml`):

1. Job `stage` (environment `app-release`) uploads the **Stage** app (`com.mcducklabs.mcduckbank.stage`) at once.
2. Job `production` (environment `app-release-production`) waits for your approval, then uploads the **Production** app (`com.mcducklabs.mcduckbank`) from the same tag. A newer tag's Production job waits behind an older run that is still waiting for Production approval, so approve or reject the older run first.

## Cut a release

1. In a pull request, raise `MARKETING_VERSION` in `ios/project.yml` (for example `0.5.0` to `1.0.0`). Merge it.
2. On `main`, tag exactly `v` plus that version and push the tag:
   ```
   git checkout main && git pull
   git tag v1.0.0
   git push origin v1.0.0
   ```
   The workflow refuses a tag that differs from `MARKETING_VERSION` or whose commit is not on `main`.
3. Wait for job `stage` to finish. Install the Stage build from TestFlight and test it by hand.
4. When you are happy, open the workflow run on GitHub and approve the `production` job. It can wait days.
5. The build number is the UTC time of the archive, so every upload has a higher number than the last.

## Release checks and crash symbols

- Every archive (Stage and Production) is checked after it is built: the Sentry DSN in the ARCHIVED app must be present and of the form `https://<key>@<host>/<digits>`. The archive fails with a message that says which check failed (missing, empty, or not of the expected form). The value is never printed. The usual cause is `//` in `Config/Secrets.xcconfig`, where it starts a comment; write `https:/$()/key@host/1`.
- The check functions are tested on made-up values by `scripts/test-release-checks.sh`.
- **dSYMs are not uploaded by any script.** Until you upload them, crash frames in Sentry are not symbolicated (they show addresses, not function names). After an archive, upload by hand, with `sentry-cli` logged in for the right project:
  ```
  sentry-cli debug-files upload --include-sources ios/build/archives/McDuckBank-<Stage|Production>.xcarchive/dSYMs
  ```

## Who can release
The Stage and Production jobs use the same certificate and App Store Connect API key. The Production approval is a process gate, not a security boundary. The real boundary is who can push a `v*` tag (repository admins, by the tag ruleset) and who can approve (your GitHub login, and any tool acting with it). Guard those.

Do not set this up, or push a tag, before the earlier steps are done: the one order is "Rollout from today" in `server/DEPLOY.md`.

The first real tag is the first proof of the CI signing path: it has never run on a hosted runner. Expect to fix something on the first try.

## One-time setup

You need the paid Apple Developer account. Do all of this in a private place; none of these files may be committed or pasted anywhere. Delete the files from your Mac when the secrets are set (keep the `.p12` and its password in your password manager).

### 1. Apple Distribution certificate (as a .p12)
1. Keychain Access, menu Keychain Access, Certificate Assistant, Request a Certificate From a Certificate Authority. Enter your Apple account email, choose "Saved to disk", save the request.
2. developer.apple.com, Certificates, Identifiers & Profiles, Certificates, plus, choose "Apple Distribution", upload the request, download the `.cer`, double-click it to add it to your login keychain.
3. Keychain Access, My Certificates: select "Apple Distribution: ..." (with its private key under it), File, Export Items, format `.p12`, choose a password. Save as `dist.p12`.

(If you already have an Apple Distribution certificate on this Mac, just export it the same way. A certificate lasts one year. If today's uploads use an Xcode-managed (cloud) distribution certificate, there is nothing to export: create a new Apple Distribution certificate as described above.)

### Optional rehearsal on the Mac (no tag, no upload)
With the distribution certificate and the Stage profile installed on this Mac (double-click the `.mobileprovision`), prove the CI signing path locally from `ios/`:
```
MCDUCK_CI_SIGNING=manual MCDUCK_PROFILE_NAME="<the Stage profile name>" scripts/archive.sh stage archive
codesign -d --entitlements - build/archives/McDuckBank-Stage.xcarchive/Products/Applications/McDuckBank.app
```
The second command should list `aps-environment` (the push entitlement). Do not run `upload`. The rehearsal overwrites your local Stage archive (`ios/build/archives/McDuckBank-Stage.xcarchive`), so do not use it if you want to keep that one.

### 2. Two App Store provisioning profiles
Identifiers (Certificates, Identifiers & Profiles) must exist for `com.mcducklabs.mcduckbank.stage` and `com.mcducklabs.mcduckbank`. Each App ID needs the capability **Push Notifications** (the entitlements files `ios/App/Entitlements/Stage-iOS.entitlements` and `Release-iOS.entitlements` carry `aps-environment`). Nothing else: the `keychain-access-groups` entry uses the app's own identifier prefix and needs no capability.

For each of the two App IDs: Profiles, plus, "App Store Connect" (distribution), pick the App ID, pick the Apple Distribution certificate from step 1, name it (for example `McDuck Stage AppStore`, `McDuck Production AppStore`), download. Save as `stage.mobileprovision` and `production.mobileprovision`. The name you type is the value of `PROFILE_NAME`.

### 3. App Store Connect API key
App Store Connect, Users and Access, Integrations, App Store Connect API, Team Keys, plus. Name it, give it the **App Manager** role, generate, download `AuthKey_<KEYID>.p8` (downloadable once). Note the Key ID and the Issuer ID shown at the top of the page.

### 4. Secrets
Secrets are set per environment, so each environment gets its own values (use the same `.p12`, key and `Secrets.xcconfig` in both; the profile, the Firebase plist and the name differ). Values are read from files or prompts, so nothing lands in your shell history. Run from `ios/` (adjust file paths), once for each environment.

| Secret | What it is |
|---|---|
| `DIST_CERT_P12_BASE64` | the `.p12`, base64 |
| `DIST_CERT_PASSWORD` | the `.p12` password |
| `PROFILE_BASE64` | that environment's `.mobileprovision`, base64 |
| `PROFILE_NAME` | that profile's name exactly as in the portal |
| `TEAM_ID` | your Apple team id (also inside `Secrets.xcconfig` as `DEVELOPMENT_TEAM`; kept separate because it is used for the export options and for the profile and team checks. The setup step fails if the two differ. It is not passed on the archive command line) |
| `ASC_KEY_ID` | the API key id |
| `ASC_ISSUER_ID` | the API issuer id |
| `ASC_KEY_P8_BASE64` | the `.p8`, base64 |
| `GOOGLE_PLIST_BASE64` | `App/GoogleService-Info-Stage.plist` (Stage) or `App/GoogleService-Info.plist` (Production), base64 |
| `SECRETS_XCCONFIG_BASE64` | `Config/Secrets.xcconfig`, base64 (needs `DEVELOPMENT_TEAM`, the Google reversed client id for that app, and the Sentry DSN) |

```
for ENV in app-release app-release-production; do
  base64 -i ~/Secure/dist.p12            | gh secret set DIST_CERT_P12_BASE64   --env "$ENV" --repo tbailey1712/mcduck-bank
  base64 -i ~/Secure/AuthKey_XXXX.p8     | gh secret set ASC_KEY_P8_BASE64      --env "$ENV" --repo tbailey1712/mcduck-bank
  base64 -i Config/Secrets.xcconfig      | gh secret set SECRETS_XCCONFIG_BASE64 --env "$ENV" --repo tbailey1712/mcduck-bank
done
# Prompted (gh asks for the value, nothing is echoed or stored in history):
gh secret set DIST_CERT_PASSWORD --env app-release --repo tbailey1712/mcduck-bank
gh secret set DIST_CERT_PASSWORD --env app-release-production --repo tbailey1712/mcduck-bank
# Stage
base64 -i ~/Secure/stage.mobileprovision      | gh secret set PROFILE_BASE64      --env app-release --repo tbailey1712/mcduck-bank
base64 -i App/GoogleService-Info-Stage.plist  | gh secret set GOOGLE_PLIST_BASE64 --env app-release --repo tbailey1712/mcduck-bank
gh secret set PROFILE_NAME --env app-release --repo tbailey1712/mcduck-bank
# Production
base64 -i ~/Secure/production.mobileprovision | gh secret set PROFILE_BASE64      --env app-release-production --repo tbailey1712/mcduck-bank
base64 -i App/GoogleService-Info.plist        | gh secret set GOOGLE_PLIST_BASE64 --env app-release-production --repo tbailey1712/mcduck-bank
gh secret set PROFILE_NAME --env app-release-production --repo tbailey1712/mcduck-bank
# TEAM_ID, ASC_KEY_ID, ASC_ISSUER_ID: same value in both environments, prompted each time
for N in TEAM_ID ASC_KEY_ID ASC_ISSUER_ID; do
  gh secret set "$N" --env app-release --repo tbailey1712/mcduck-bank
  gh secret set "$N" --env app-release-production --repo tbailey1712/mcduck-bank
done
```
The same works with a file: `gh secret set PROFILE_NAME --env app-release --repo tbailey1712/mcduck-bank < name.txt`. Never type a secret on the command line itself.

The environments themselves (`app-release`, `app-release-production`, limited to `v*` tags, the second with you as required reviewer) are created by `scripts/github-settings.sh`.

## Yearly renewal
The certificate and the profiles each last a year (Apple emails a warning). Then: create a new Apple Distribution certificate (step 1), regenerate both profiles against it (step 2; profiles must be re-created or edited to use the new certificate), and set these secrets again in both environments: `DIST_CERT_P12_BASE64`, `DIST_CERT_PASSWORD`, `PROFILE_BASE64` and `PROFILE_NAME` (if the name changed). The API key does not expire unless you revoke it.

## When the Stage job fails
Open the failed run and read the last step that failed. The messages are deliberately short and redacted; the raw build log is never printed.
- "Check the tag": the tag is not `v` plus `MARKETING_VERSION`, or the commit is not on `main`. Fix it and tag again (see the code-change steps below).
- "Check the tag" says the tag moved: the checkout is not the commit that started the run, so the tag was moved or re-pushed after the run began. Delete that run, then push the tag again.
- "Set up signing": certificate password wrong, `PROFILE_NAME` not equal to the profile's real name, or the profile is for another team or bundle id. Check the secrets of that environment.
- "Set up signing" says `SECRETS_XCCONFIG_BASE64` lacks keys: the file you encoded is missing keys that `ios/Config/Secrets.example.xcconfig` lists. The message names them. Add them to your `Secrets.xcconfig` and set the secret again in both environments.
- "Set up signing" says `DEVELOPMENT_TEAM` does not equal the `TEAM_ID` secret: the two hold different team ids. The message prints neither. Fix whichever is wrong, in both environments.
- "Set up signing" says it runs only on a GitHub-hosted runner: the script was started somewhere else. It deletes config files and profiles, so it refuses on a Mac. Run it only through the workflow.
- "Archive" with a signing error: the profile does not include the certificate you exported, or the App ID lacks Push Notifications.
- "Archive" says the archive's version does not equal the tag without its `v`: the version built is not the one in the tag. Check `MARKETING_VERSION` on the tagged commit, then fix and tag again.
- "Upload to TestFlight": the API key role is not App Manager, key id or issuer wrong, or that build number or version was already uploaded.

If the cause is a secret or a setting on GitHub or Apple, fix it and re-run the failed job from the run page (the build number is a fresh timestamp each time).

If the fix needs a code change, a re-run cannot help: it builds the old tagged commit.
1. Merge the fix to `main`.
2. Cancel the superseded run (or reject its pending Production approval) so that approval cannot be used.
3. Delete the tag locally and on the remote, then tag the new `main` commit and push:
   ```
   git tag -d v1.0.0
   git push origin :refs/tags/v1.0.0
   git checkout main && git pull
   git tag v1.0.0
   git push origin v1.0.0
   ```
   Re-using the version is safe on TestFlight because the build number is a timestamp. Once a version has been released to the App Store, bump the version instead.

## Fallback: build from the Mac
Nothing about the Mac path changed. `ios/scripts/archive.sh stage archive`, then `MCDUCK_CONFIRM_UPLOAD=yes ios/scripts/archive.sh stage upload` (production also needs `MCDUCK_CONFIRM_PRODUCTION=yes`) use Xcode automatic signing and your signed-in account. See `ios/README.md`.

## Tell people about an update
After the build shows in TestFlight (job `stage`, or `production` once you approved it), tell people there is an update. Run from the repository root, with Application Default Credentials for that project. Pick the project that matches the build: `mcduck-bank-2027-stage` for the Stage app, `mcduck-bank-2027` for the Production app.
1. Dry run. It prints the message and how many devices would get it, and sends nothing:
   ```
   node ios/scripts/notify-update.js --project mcduck-bank-2027-stage
   ```
2. The owner approves each send. Then send:
   ```
   MCDUCK_CONFIRM_NOTIFY=yes node ios/scripts/notify-update.js --project mcduck-bank-2027-stage --send
   ```
   For `mcduck-bank-2027` also set `MCDUCK_CONFIRM_PRODUCTION=yes`. Add `--app-store-id <digits>` only if the app's page id is known; without it the tap opens the TestFlight app.
3. The console shows counts only. Exit code 1 means a send failed, no device was found, or it refused.

Phones need 1.6.0 or later for the tap to open TestFlight. On an older version the tap only opens the app.
