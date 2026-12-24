# Releasing the iOS app

Pushing a version tag builds the app on GitHub and uploads it to TestFlight (`.github/workflows/app-release.yml`):

1. Job `stage` (environment `app-release`) uploads the **Stage** app (`com.mcducklabs.mcduckbank.stage`) at once.
2. Job `production` (environment `app-release-production`) waits for your approval, then uploads the **Production** app (`com.mcducklabs.mcduckbank`) from the same tag.

## Cut a release

1. In a pull request, raise `MARKETING_VERSION` in `ios/project.yml` (for example `0.4.0` to `0.5.0`). Merge it.
2. On `main`, tag exactly `v` plus that version and push the tag:
   ```
   git checkout main && git pull
   git tag v0.5.0
   git push origin v0.5.0
   ```
   The workflow refuses a tag that differs from `MARKETING_VERSION` or whose commit is not on `main`.
3. Wait for job `stage` to finish. Install the Stage build from TestFlight and test it by hand.
4. When you are happy, open the workflow run on GitHub and approve the `production` job. It can wait days.
5. The build number is the UTC time of the archive, so every upload has a higher number than the last.

## One-time setup

You need the paid Apple Developer account. Do all of this in a private place; none of these files may be committed or pasted anywhere. Delete the files from your Mac when the secrets are set (keep the `.p12` and its password in your password manager).

### 1. Apple Distribution certificate (as a .p12)
1. Keychain Access, menu Keychain Access, Certificate Assistant, Request a Certificate From a Certificate Authority. Enter your Apple account email, choose "Saved to disk", save the request.
2. developer.apple.com, Certificates, Identifiers & Profiles, Certificates, plus, choose "Apple Distribution", upload the request, download the `.cer`, double-click it to add it to your login keychain.
3. Keychain Access, My Certificates: select "Apple Distribution: ..." (with its private key under it), File, Export Items, format `.p12`, choose a password. Save as `dist.p12`.

(If you already have an Apple Distribution certificate on this Mac, just export it the same way. A certificate lasts one year.)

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
| `TEAM_ID` | your Apple team id (also inside `Secrets.xcconfig` as `DEVELOPMENT_TEAM`; kept separate because the script passes it on the command line and into the export options) |
| `ASC_KEY_ID` | the API key id |
| `ASC_ISSUER_ID` | the API issuer id |
| `ASC_KEY_P8_BASE64` | the `.p8`, base64 |
| `GOOGLE_PLIST_BASE64` | `App/GoogleService-Info-Stage.plist` (Stage) or `App/GoogleService-Info.plist` (Production), base64 |
| `SECRETS_XCCONFIG_BASE64` | `Config/Secrets.xcconfig`, base64 (needs `DEVELOPMENT_TEAM`, the Google reversed client id for that app, and the Sentry DSN) |

```
for ENV in app-release app-release-production; do
  base64 -i ~/Secure/dist.p12            | gh secret set DIST_CERT_P12_BASE64   --env "$ENV"
  base64 -i ~/Secure/AuthKey_XXXX.p8     | gh secret set ASC_KEY_P8_BASE64      --env "$ENV"
  base64 -i Config/Secrets.xcconfig      | gh secret set SECRETS_XCCONFIG_BASE64 --env "$ENV"
done
# Prompted (gh asks for the value, nothing is echoed or stored in history):
gh secret set DIST_CERT_PASSWORD --env app-release
gh secret set DIST_CERT_PASSWORD --env app-release-production
# Stage
base64 -i ~/Secure/stage.mobileprovision      | gh secret set PROFILE_BASE64      --env app-release
base64 -i App/GoogleService-Info-Stage.plist  | gh secret set GOOGLE_PLIST_BASE64 --env app-release
gh secret set PROFILE_NAME --env app-release
# Production
base64 -i ~/Secure/production.mobileprovision | gh secret set PROFILE_BASE64      --env app-release-production
base64 -i App/GoogleService-Info.plist        | gh secret set GOOGLE_PLIST_BASE64 --env app-release-production
gh secret set PROFILE_NAME --env app-release-production
# TEAM_ID, ASC_KEY_ID, ASC_ISSUER_ID: same value in both environments, prompted each time
for N in TEAM_ID ASC_KEY_ID ASC_ISSUER_ID; do
  gh secret set "$N" --env app-release
  gh secret set "$N" --env app-release-production
done
```
The same works with a file: `gh secret set PROFILE_NAME --env app-release < name.txt`. Never type a secret on the command line itself.

The environments themselves (`app-release`, `app-release-production`, limited to `v*` tags, the second with you as required reviewer) are created by `scripts/github-settings.sh`.

## Yearly renewal
The certificate and the profiles each last a year (Apple emails a warning). Then: create a new Apple Distribution certificate (step 1), regenerate both profiles against it (step 2; profiles must be re-created or edited to use the new certificate), and set these secrets again in both environments: `DIST_CERT_P12_BASE64`, `DIST_CERT_PASSWORD`, `PROFILE_BASE64` and `PROFILE_NAME` (if the name changed). The API key does not expire unless you revoke it.

## When the Stage job fails
Open the failed run and read the last step that failed. The messages are deliberately short and redacted; the raw build log is never printed.
- "Check the tag": the tag is not `v` plus `MARKETING_VERSION`, or the commit is not on `main`. Delete the tag (`git push origin :refs/tags/v0.5.0`, `git tag -d v0.5.0`), fix, tag again.
- "Set up signing": certificate password wrong, `PROFILE_NAME` not equal to the profile's real name, or the profile is for another team or bundle id. Check the secrets of that environment.
- "Archive" with a signing error: the profile does not include the certificate you exported, or the App ID lacks Push Notifications.
- "Upload to TestFlight": the API key role is not App Manager, key id or issuer wrong, or that build number or version was already uploaded.
Re-run the failed job from the run page once fixed (the same tag is reused; a new upload needs the run to produce a new timestamp, which it does).

## Fallback: build from the Mac
Nothing about the Mac path changed. `ios/scripts/archive.sh stage archive`, then `MCDUCK_CONFIRM_UPLOAD=yes ios/scripts/archive.sh stage upload` (production also needs `MCDUCK_CONFIRM_PRODUCTION=yes`) use Xcode automatic signing and your signed-in account. See `ios/README.md`.
