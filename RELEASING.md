# Releasing NotchFlow

NotchFlow ships direct-download, Apple-silicon (`arm64`) releases for macOS 14+
as a Developer ID-signed, notarized, stapled DMG. The DMG is the primary
download; a ZIP made from the same stapled app is the fallback. Users open the
DMG and drag **NotchFlow.app** into Applications without a quarantine workaround.

## Release prerequisites

Before merging an app change into `main`:

- Write the commit using [Conventional Commits](https://www.conventionalcommits.org/).
  The automatic release tag chooses the largest bump represented by commits
  since the last release: `fix:` (or any unclassified non-web commit) is a
  patch bump, `feat:` is a minor bump, and `type!:` or a `BREAKING CHANGE:`
  footer is a major bump. See [CONTRIBUTING.md](CONTRIBUTING.md) for the
  complete GitHub commit rule.
- Add the user-facing release entry for the version this pull request will
  ship to [WhatsNewService.swift](NotchFlow/Sources/WhatsNewService.swift),
  then run `node scripts/gen-releases.mjs`. This is required for every pull
  request that changes a release path of
  [auto-release-tag.yml](.github/workflows/auto-release-tag.yml) (`NotchFlow/**`,
  the Xcode project, `release.yml` and the signing and packaging scripts):
  merging it cuts a release, and that release needs its notes. `CHANGELOG.md`
  is generated; never edit it by hand. GitHub still generates its own notes
  from commits; the bundled What's New panel stays editorial, written for the
  person using the app.
- The `commit-message` check runs
  `bash scripts/verify-whatsnew-entry.sh "$BASE_SHA" "$HEAD_SHA" "$PR_TITLE"`.
  It does nothing for a pull request that touches no release path. Otherwise
  it computes the version main will tag after the squash merge (the commits
  since the latest tag on the base branch plus the pull request title, which
  becomes the squash commit's subject:
  `scripts/next-release-version.sh --extra-message "$PR_TITLE" "$BASE_SHA"`)
  and fails unless `version: "<that version>"` is in WhatsNewService.swift.
  The check re-runs when the title is edited, so retitling a `fix:` as a
  `feat:` asks for the minor version's entry instead. Run it locally with
  `bash scripts/verify-whatsnew-entry.sh origin/main HEAD "<PR title>"`.
  If another release lands on main first, the version moves on: rename the
  entry to the new version and push again.
- Run `node scripts/gen-releases.mjs --check`,
  `bash Tests/verify_release_metadata.sh` (which also requires the newest
  What's New entry to be at least the latest `vX.Y.Z` tag),
  `bash Tests/verify_next_release_version.sh`, and
  `bash Tests/verify_whatsnew_entry.sh`.
- Confirm the product promise remains true: the trial is exactly seven
  24-hour periods; after it expires every product capability is blocked until
  a valid Dodo Payments license is activated; a valid paid license is
  perpetual and includes future NotchFlow updates.
- Configure the bundled non-secret Dodo Payments checkout URL, product ID and
  environment in `NotchFlow/Resources/input.json`. The checkout URL must be
  HTTPS, the product ID must start with `pdt_`, and the environment must be
  `live` for a release (`Tests/verify_release_metadata.sh` enforces this).
  Never place a Dodo Payments API key or webhook secret in the app or
  repository.
- Publish the exact tracked [Privacy Policy](PRIVACY.md) at
  `https://sidhxntt.github.io/NotchFlow/privacy/` (the `privacyURL` in
  `NotchFlow/Resources/input.json`, deployed from `web/` by
  [pages.yml](.github/workflows/pages.yml)), and verify the live page matches
  this file before a release that changes it. The product site that About,
  the README and the OpenRouter referer name is `https://notchflow.netlify.app/`
  (the `website` in `input.json`); `Tests/verify_site_urls.sh` keeps these in
  agreement. Do not use the `notch.website` domain: it serves an unrelated
  product.
- Verify every public raw GitHub installer URL uses `/main/`, never `/master/`.

## Apple and GitHub Actions setup

These are two separate Apple credentials with different jobs:

| Apple item | Created in | Used for |
| --- | --- | --- |
| **Developer ID Application certificate** | Apple Developer → Certificates | Cryptographically signs `NotchFlow.app` for distribution outside the Mac App Store. |
| **App Store Connect Team API key** | App Store Connect → Users and Access → Integrations | Authenticates GitHub Actions to Apple’s notarization service. |

### 1. Developer ID Application certificate

1. Joined the Apple Developer Program.
2. In Keychain Access, created a Certificate Signing Request (CSR).
3. In Apple Developer, created a **Developer ID Application** certificate
   using that CSR. This is the certificate required to sign a direct-download
   Mac app; it is not a Mac App Store distribution certificate.
4. Downloaded and opened the `.cer` file so Keychain Access paired it with the
   private key generated alongside the CSR.
5. Exported the certificate **and private key** from Keychain as
   `Certificates.p12`, protected by an export password.

GitHub imports that `.p12` temporarily during a release, signs the app with
the identity, enables hardened runtime, and requests Apple’s signing timestamp.

### 2. App Store Connect Team API key

1. In **App Store Connect → Users and Access → Integrations → App Store
   Connect API**, created a **Team Key** named for NotchFlow notarization.
2. Assigned the **Developer** access role.
3. Downloaded the one-time `.p8` private-key file.
4. Recorded the displayed **Key ID** and the team’s **Issuer ID**.

GitHub writes this `.p8` key to a temporary restricted file only while running
`notarytool`; Apple uses the Key ID and Issuer ID to identify the key and team.
The temporary key file is removed even when notarization fails.

### 3. GitHub repository secrets

Added the Apple credential material to GitHub Actions secrets:

| Secret | Apple item it contains |
| --- | --- |
| `SIGNING_CERT_P12` | Base64-encoded `Certificates.p12` |
| `SIGNING_CERT_PASSWORD` | The `.p12` export password |
| `NOTARY_ISSUER_ID` | App Store Connect Issuer ID |
| `NOTARY_KEY_ID` | App Store Connect Team Key ID |
| `NOTARY_PRIVATE_KEY` | Contents of the downloaded `.p8` key |

The local `.p12` and `.p8` files are ignored by Git. Keep them out of the
repository and store them securely or delete them once backed up safely.

Set the non-secret repository Actions variable `APPLE_TEAM_ID` to the expected
ten-character Apple Developer Team ID. The release workflow requires this
value and compares it with the signed bundle so a valid certificate from the
wrong team cannot publish a NotchFlow release.

## What GitHub Actions does for each app-source push

On a push to `main`,
[.github/workflows/auto-release-tag.yml](.github/workflows/auto-release-tag.yml)
runs only when the push changes the app or how it is built, signed and
packaged: `NotchFlow/**`, `NotchFlow.xcodeproj/**`, `release.yml`,
`scripts/codesign-app.sh`, `scripts/create-dmg.sh` or `scripts/create-zip.sh`.
README and other docs, tests, the website, `manifests/models.json` and other
tooling never cut a release on their own; their commits count toward the next
release's version bump. `Tests/verify_release_tag_paths.sh` checks the list.

For a release candidate, it finds the latest `vX.Y.Z` tag, calculates the next
version from the Conventional Commit messages, creates that tag at the pushed
commit, and dispatches the release workflow. It serializes these runs and
does not mint another tag when re-run for a commit that is already tagged.

The tag is still an immutable record of the exact shipped source. A manually
pushed `vX.Y.Z` tag also runs the release workflow, but normal releases do not
need a manual tag command.

## What GitHub Actions does for each release tag

On a pushed `v*` tag, [.github/workflows/release.yml](.github/workflows/release.yml):

1. Rejects malformed tags and derives `X.Y.Z` from an exact `vX.Y.Z` tag.
2. Stamps both `CFBundleShortVersionString` and `CFBundleVersion` with `X.Y.Z`
   and builds only `arm64`.
3. Runs Swift, packaging, and release-metadata checks before signing.
4. Imports the Developer ID certificate into a temporary CI keychain and signs
   the app with hardened runtime and a secure timestamp.
5. Verifies the exact bundle identifier (`com.notchflow.app`), both bundle
   versions, Apple-silicon architecture, Developer ID signature, and expected
   `APPLE_TEAM_ID` before packaging.
6. Creates the primary `NotchFlow-vX.Y.Z-arm64.dmg`, containing the app and an
   Applications shortcut, plus `NotchFlow-vX.Y.Z-arm64.zip` as the fallback.
7. Submits the DMG to Apple notarization, staples and validates both the DMG
   and app, then creates the ZIP from the stapled app.
8. Validates the mounted DMG and extracted ZIP before publishing the two exact
   artifacts. The workflow actions are pinned to immutable revisions.

If notarization is rejected, the workflow retrieves Apple’s notarization log
in the failed job output.

## Publish a release

Commit with the bump signal that describes the release, then push or merge it
to `main`. For example:

```bash
git commit -m "feat: add Focus mode"
git push origin my-feature-branch
```

Open a pull request and merge it into `main`; the **Create Release Tag**
workflow handles the tag and starts **Release**. A `fix:` follows `v1.0.2`
with `v1.0.3`; a `feat:` follows it with `v1.1.0`; and a breaking change
follows it with `v2.0.0`. A merge that touches none of the release paths
above (for example a README or website change) does not release the app.

Watch the **Release** workflow in GitHub Actions. When it finishes, download
the published DMG on a clean Apple-silicon Mac and confirm Gatekeeper opens
it. Also inspect the ZIP fallback and test a fresh trial, a fully blocked
expired trial, a valid Dodo Payments activation, and a signed in-app update.

## When the Release workflow fails

The tag is created before the build, so a failed **Release** run leaves a
`vX.Y.Z` tag with no published release. The next automatic tag is calculated
from the latest tag, so leaving it in place skips that version number.

- **The cause is outside the source** (an Apple outage, an expired or missing
  secret, a runner problem): fix it, then use **Re-run all jobs** on the failed
  run, or run **Release** with *Run workflow* and the same tag. The release is
  published at the same version.
- **The cause needs a code change**: before merging the fix, delete the
  unreleased tag so the fix's merge receives the same version:

  ```bash
  gh release view vX.Y.Z    # must report "release not found"
  git push origin --delete vX.Y.Z
  git tag -d vX.Y.Z
  ```

  Delete a tag only while no release exists for it and no **Release** run for
  it is still in progress.

## Changing the Apple Team ID

Installed copies accept an in-app update only when it is signed with a Team ID
listed in their own `Info.plist` (`UpdateTeamIdentifier`, currently
`NQ55M2U74M`), and `install.sh` checks `EXPECTED_TEAM_IDS` the same way. A
release signed by a new team (for example after moving from an individual to an
organization account) is rejected by every copy that does not list it, so the
change takes two releases:

1. **Transition release, still signed by the old team.** Set
   `UpdateTeamIdentifier` to both IDs, separated by a space
   (`NQ55M2U74M NEWTEAMID1`), and set `EXPECTED_TEAM_IDS` in `install.sh` to
   both. Ship it and give users time to update; copies that skip it can only
   move to the new team by a manual download.
2. **First release signed by the new team.** Replace the `SIGNING_CERT_*` and
   `NOTARY_*` secrets with the new team's certificate and API key, set the
   `APPLE_TEAM_ID` repository variable to the new ID, and set
   `UpdateTeamIdentifier` and `EXPECTED_TEAM_IDS` to the new ID only.

A new team also changes the app's designated requirement, so expect macOS to
ask again for Accessibility, Automation and other privacy permissions, and
check that Keychain items (API keys and the licence) are still readable after
the update before shipping it widely. An entry that is not a ten-character
Team ID makes the whole `UpdateTeamIdentifier` value invalid, which turns
in-app updates off rather than trusting a typo.

## Known licensing limits

These are accepted, not bugs to fix in the app:

- **The trial lives on the Mac, not on a server.** Trial records are Keychain
  items bound to this device and this macOS user. Deleting NotchFlow's
  Keychain items, or adding a new macOS user, starts a fresh 7-day trial. Only
  a server-side trial record per Mac would close this, and for a 7-day trial
  the cost of running one outweighs the abuse it prevents.
- **Some seats can only be freed by hand.** A seat taken by an activation whose
  reply was lost, or held by a Mac that is gone (sold, wiped, migrated), cannot
  be released from inside the app. The app tells the customer to contact
  support and quote the activation name, which is that install's ID. Free the
  seat in the Dodo Payments dashboard under the key's activations.
- **Owner Macs.** `make install-release` sets `NOTCHFLOW_OWNER_UNLOCK`, which
  licenses the owner's Macs without a key in that local build only. Releases
  built by GitHub Actions never set it (`Tests/verify_owner_unlock_local_only.sh`),
  so a downloaded release on the owner's Mac needs a real key like any other.

Signing material for local work lives in `~/.notchflow-signing` (mode 700),
outside the repository. CI reads only the GitHub secrets listed above.

## Protecting `main`

`main` is protected so releases begin only after a pull request is merged. It
requires the uniquely named **app-verification** check,
an up-to-date branch, resolved review conversations, linear history, and a
pull request (no approval count is required for this single-maintainer
repository). It also blocks force-pushes and deletion, including by admins.

After authenticating the GitHub CLI as a repository administrator, apply or
reapply the exact policy with:

```bash
bash scripts/protect-main-branch.sh
```

The script changes remote GitHub settings; use it only for this repository.

## Files that own the process

- [.github/workflows/release.yml](.github/workflows/release.yml) — build,
  signing, notarization, and publishing.
- [.github/workflows/auto-release-tag.yml](.github/workflows/auto-release-tag.yml)
  — computes and creates the tag for each `main` push that changes the app,
  then dispatches the release workflow.
- [manifests/models.json](manifests/models.json) — the recommended model lists
  every installed copy reads from `main`; editing it needs no app release.
  `Tests/verify_model_manifest.sh` validates it.
- [scripts/next-release-version.sh](scripts/next-release-version.sh) —
  calculates the conventional-commit semantic version bump.
- [scripts/protect-main-branch.sh](scripts/protect-main-branch.sh) — applies
  the compatible, pull-request-based `main` branch-protection policy.
- [scripts/codesign-app.sh](scripts/codesign-app.sh) — signs and verifies the
  app; CI refuses any non-Developer-ID release signature.
- [scripts/create-dmg.sh](scripts/create-dmg.sh) — packages a signed app into
  the DMG.
- [scripts/create-zip.sh](scripts/create-zip.sh) — packages the same signed
  app into the optional fallback ZIP.
- [install.sh](install.sh) — optional command-line installer for the latest
  notarized DMG.
- [CHANGELOG.md](CHANGELOG.md) — generated, tracked public release record.
- [Tests/verify_release_metadata.sh](Tests/verify_release_metadata.sh) —
  checks public URLs, release-note parity, generated metadata, CI guards, and
  documentation requirements.
- [PRIVACY.md](PRIVACY.md) — tracked policy source. Hosting it at the configured
  public privacy URL remains a prerequisite outside this repository.
