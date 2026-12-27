# Development workflows

Read [shared instructions](../AGENTS.md) first. This reference is needed for running checks or changing tooling; routine edits do not require the architecture and contributing guides too.

## Setup and sources of truth

Use the existing Xcode installation and Python environment. Deployment/language settings live in [the Xcode project](../Stockbar.xcodeproj/project.pbxproj), dependency pins in [requirements.txt](../Stockbar/Resources/requirements.txt), lint rules in [.swiftlint.yml](../.swiftlint.yml), and required gates in [CI](../.github/workflows/ci.yml). The project enables strict concurrency; do not infer Swift language mode from a toolchain version.

If dependencies need installation, use `bash script/setup_python_env.sh` for Stockbar's own environment (which the app uses automatically), or `python3 -m pip install -r Stockbar/Resources/requirements.txt` in another intended environment. [requirements.lock](../Stockbar/Resources/requirements.lock) holds every package those pins pull in, at an exact version with checksums; Stockbar's own environment and CI install from it. After changing `requirements.txt`, run `bash script/update_python_lock.sh` (needs uv) and commit both files; CI fails when they disagree. A weekly workflow opens a pull request that moves the locked packages to releases at least a week old. Do not install or upgrade packages as part of an unrelated change. Use the shared commands below.

## Commands

Run from the repository root. [script/develop.sh](../script/develop.sh) is shared by local work and CI:

| Command | Behavior |
| --- | --- |
| `bash script/develop.sh build` | Debug build with signing disabled; no launch or process termination |
| `bash script/develop.sh test StockbarTests/CacheCoordinatorTests` | Run the selected test class; append `/methodName` to select one method |
| `bash script/develop.sh test` | Full XCTest suite |
| `bash script/develop.sh python-tests` | Compile Python syntax with bytecode outside Resources; run offline unit tests |
| `bash script/develop.sh tooling-tests` | Offline tests of the scripts and workflows in `Scripts/tests`, several at a time |
| `bash script/develop.sh checks` | SwiftLint, entitlements, Sendable allowlist, code invariants and documentation validation |
| `bash script/develop.sh docs-check` | Local documentation links, duplicate instruction names and advisory size limits |
| `bash script/develop.sh build-release` | Release build with signing disabled; CI runs it so the released configuration is always compiled |
| `bash script/develop.sh coverage` | Full XCTest run with code coverage; prints overall line coverage and the largest files with the least |
| `bash script/develop.sh acceptance /path/to/manifest.json` | Existing isolated Folync acceptance harness |
| `bash script/develop.sh run` | Normal signed build and explicit launch |

Each invocation prints its private full-log path and final result; failures include up to 15 error lines and a short tail (or the last 60 lines if no error lines match), retaining the original exit code. Default logs, SwiftLint cache and DerivedData are under ignored `build/`. `PYTHON`, `STOCKBAR_LOG_DIR` and `STOCKBAR_DERIVED_DATA` override their respective defaults. Concurrent agents must use different DerivedData directories. Successful logs remain available for inspection; CI uploads them as artifacts.

Run the smallest affected checks first. Broaden for changes to shared behavior or required pre-publication gates. Documentation-only changes need `docs-check`; tooling changes need shell syntax checks and `tooling-tests`. This avoids requiring an app build for every prose edit.

## Runtime and test isolation

The build/test commands do not launch the normal app deliberately, but XCTest may launch its configured host. Tests must inject isolated defaults, temporary/in-memory databases and stub providers. Under XCTest, `StockbarRuntimeStorage` creates its own temporary root and defaults suite for the process (`xctest-…`) and removes them at exit, so the suite does not read or write the real app's defaults, files or Keychain items. Outside XCTest and acceptance it returns standard defaults. State set through it still carries from one test to the next within a run, so a test that changes a default restores it or uses an injected store.

The acceptance harness requires an existing manifest below the operating-system temporary directory, a mode-0600 token file beside it, and a loopback HTTP endpoint. The Focused tests desktop action requires `STOCKBAR_TEST_FILTER=StockbarTests/ClassName[/methodName]`; use the terminal command when selecting an ad hoc filter. Use `STOCKBAR_ACCEPTANCE_MANIFEST` for the desktop action or pass a manifest path on the command line. It builds a distinct acceptance bundle, disables live providers, isolates storage, and retains preflight/bootstrap evidence. It remains attached while its app runs; the log identifies the PID and evidence root. The one exception to disabled providers is a Folync endpoint on loopback, the harness's own stand-in: `StockbarProviderAccessPolicy` checks the address on every request, so pointing the acceptance copy at another machine is still refused. Automatic XCTest isolation has no such exception. The bootstrap leaves the Folync settings in an owner-only seed file inside the run's root (`StockbarAcceptanceRuntime.folyncSettingsSeedURL`), and the app writes them into its own defaults at launch and deletes the file: on macOS 27 a process cannot change a key that was already in its path-named defaults suite when it started, so the settings must be first written by the app that will change them. Only an explicit acceptance run looks for the seed. Startup is only a smoke check: verify the requested behavior before claiming acceptance. Never include tokens in reports.

To look at the acceptance copy quickly, set any of these before starting it; the harness passes them through. `STOCKBAR_ACCEPTANCE_APPEARANCE` is `light` or `dark`; `STOCKBAR_ACCEPTANCE_GLASS` is `on` or `off` (any case), Settings → Appearance → Glass effects; `STOCKBAR_ACCEPTANCE_SECTION` is the raw value of a `StockbarMainSection` (`overview`, `holdings`, `activity`, `charts`, `income`, `calendar`, `trades`, `risk`, `allocation`, `alerts`, `backups`, `dataHealth`, `diagnostics`, `settings`), the page the window opens on; `STOCKBAR_ACCEPTANCE_CURRENCY` is a supported currency code such as `GBP`; `STOCKBAR_ACCEPTANCE_WINDOW=min` opens the main window at its minimum size; `STOCKBAR_ACCEPTANCE_CALENDAR=past` (or `upcoming`) is the view the Calendar page opens on; `STOCKBAR_ACCEPTANCE_POPOVER=portfolio` opens the portfolio popover once, a few seconds after launch, the way a click on its menu-bar item does, so it can be looked at without anything clicking in the menu bar; `STOCKBAR_ACCEPTANCE_EVENTS=/path/to/fixture.json` gives the instrument events service made-up answers instead of Yahoo, so the Income estimate and Calendar's earnings dates for a local portfolio can be looked at (acceptance denies Yahoo). The fixture (`StockbarAcceptanceEventsFixture`, version 1, dates in days from today; a holding's optional `earningsEndInDays` gives an earnings range, as Yahoo can; its optional `pastEarnings`, a list of `{daysFromToday, reportedEPS?, estimatedEPS?, surprisePercent?}` with negative days, answers the Calendar's Past view as the helper's `--earnings-history` mode would, and a holding without `pastEarnings` answers "no data"; a fixture written before these fields still reads, and an `epsCurrency` a fixture still carries is read past and ignored, as the helper no longer names one) must be a regular file, owned by you and readable by no one else, naming only made-up symbols that start with `FAKE`; `--acceptance-bootstrap` checks it and copies it owner-only into the run's root as `instrument-events-fixture.json`, the app reads only that copy and checks it again, and either check failing stops the run. `STOCKBAR_ACCEPTANCE_ALERTS=/path/to/fixture.json` shows made-up price alerts on the Alerts page (`StockbarAcceptanceAlertsFixture`, version 1, each alert a symbol, a condition of `above`, `below` or `percentChange`, a threshold, and optionally `paused` and `triggeredHoursAgo`), so the page can be looked at with alerts in it without adding or resuming one, which asks macOS for notification permission. It is checked and copied the same way, as `alerts-fixture.json`, with the same rules except the symbols: each must be one the Python bridge accepts, and one that does not start with `FAKE` is shown only while the copy's portfolio holds it. The alerts are shown only: they are never stored, never checked against prices and never fire, and the Alerts page makes no notification-centre call while they are shown. The app reads them once at launch and only in an explicit acceptance run (`StockbarAcceptanceRuntime.isExplicitAcceptanceRun`); a normal run and the automatic XCTest isolation ignore them, and so does an unknown value. `STOCKBAR_ACCEPTANCE_HOLDINGS=/path/to/fixture.json` starts a fresh copy on the local portfolio with made-up holdings (`StockbarAcceptanceHoldingsFixture`, version 1, each holding a `symbol` starting with `FAKE`, positive `units`, and optionally a positive `averageCost` and its `costCurrency`), so a local portfolio's pages, Calendar with the events fixture above all, can be looked at without typing holdings in. It is checked and copied the same way, as `holdings-fixture.json`; at launch, before the data model exists, a copy with no portfolio yet gets the holdings in its own defaults, where its first load moves them into its Core Data store, and Folync is switched off for the copy (its stand-in address is kept). A copy that already has a portfolio is left as it is. They write only the copy's isolated defaults, and `preflight.json` records the ones applied under `launchOptions`. `STOCKBAR_ACCEPTANCE_SETTINGS_TAB` is the raw value of a `SettingsTab` (`general`, `menuBar`, `appearance`, `dataSources`, `refresh`, `advanced`), the tab Settings opens on, so Advanced can be looked at without a click. `STOCKBAR_ACCEPTANCE_EARNINGS_FIGURES` presets the Calendar's past EPS figure choices (Settings → Advanced → Earnings Figures) as `SYMBOL=CHOICE` pairs separated by commas, for example `FAKEAIR.L=EUR,FAKEBANK.L=hide`: each symbol must be a made-up one starting with `FAKE`, each choice `hide` or a currency code the card offers, and any other pair is dropped. Both are read like the options above, only in an explicit acceptance run, and written at launch into the copy's own defaults.

[build_and_run.sh](../script/build_and_run.sh) preserves `run`, `--debug`, `--logs`, `--telemetry` and `--verify`. It signs with the first valid Apple Development identity in the login keychain so macOS keeps Keychain access decisions across rebuilds; set `STOCKBAR_SIGNING_IDENTITY` to a certificate name or SHA-1 to choose one, or to `adhoc` to opt out. No team ID is stored in the project. It refuses to run while Stockbar is already running; quit the app explicitly when a relaunch is intended. It never kills an existing process. `--verify` checks startup only and leaves the normal app running. Normal launches may refresh providers and use real app data.

## Project layout

The app source folder is synchronized into Xcode. New app Swift files compile automatically; new XCTest Swift files require explicit project membership. Internal agent docs must remain excluded from app resources. Directory `AGENTS.md` files contain local exceptions, while [architecture](Architecture.md) contains background explanations. Keep one canonical instruction file per directory; tool adapters point to shared guidance.

## App icon

Stockbar uses [Ribbon](Branding/Ribbon.svg) in the Dock and Finder. [Link](Branding/Link.svg) is the alternate design. Both have complete macOS icon sets in [Assets.xcassets](../Stockbar/Assets.xcassets). The original artwork remains in `AppIcon.appiconset`.

To switch designs, set **App Icon Set Name** for the Stockbar target in both Debug and Release to `Ribbon`, `Link` or `AppIcon`. Update the README, user guide and wiki images to match. The menu bar items use their own artwork.

## Branches, releases and dependencies

Work on a branch and open a pull request into `testing`; do not push to `testing` or `main` directly. CI runs on every pull request to either branch.

`experimental` is used only for major changes, such as an overhaul of the app, or for temporary testing. Ordinary changes and fixes go straight to `testing`. Work on `experimental` follows the rules in [EXPERIMENTAL_LOG.md](../EXPERIMENTAL_LOG.md) ("How this branch works") and reaches `testing` only through a promotion pull request (see [Release builds and updates](#release-builds-and-updates)). When it is not in use, it is brought up to the latest release and left there, so that the Experimental channel still offers that release. To release, run `bash script/release.sh X.Y.Z` on a branch: it sets `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in the project and the version line at the foot of the README, and stops if `Changelogs/release_notes_vX.Y.Z.md` or the README release-history entry is missing. `checks` fails when those places disagree. After the pull request is merged, tag `vX.Y.Z` (annotated) on the merge commit in `testing` and push the tag: the [release workflow](../.github/workflows/release.yml) builds the app and publishes the GitHub release with the release notes as its body (see [Release builds and updates](#release-builds-and-updates)). Then bring `main` up to date with a pull request from `testing`.

[Dependabot](../.github/dependabot.yml) opens weekly, grouped pull requests into `testing` for GitHub Actions and the pinned Python helper packages. The pins target Stockbar's own environment (Python 3.13; 3.10 is the minimum). The launch-time check reads `name==version` pins and understands only plain `python_version` markers (see `PythonRequirements.swift`). CI runs the Python tests on 3.13; check they pass before merging any helper update. `setup_python_env.sh` downloads a pinned uv when no uv or Python 3.10+ is installed; to update it, change `UV_VERSION` and both `UV_SHA256_*` values together from the release's `.sha256` files, and never remove the checksum check. `Scripts/tests/test_setup_python_env.py` covers the download offline.

The [wiki](https://github.com/jayjay181818/StockBar/wiki) is written from the README and `Docs/`, and no check covers it, so keep it in step by hand. When a pull request changes something a wiki page describes, update that page as part of the same work: corrections to existing text once the pull request merges, and new or changed behaviour when it is released, together with the version in the wiki's `_Footer.md`. The wiki is a separate repository (`https://github.com/jayjay181818/StockBar.wiki.git`): clone it, edit the pages, and push. It is public, so the same search applies before pushing.

Before publishing, search the diff for credentials, tokens, private hostnames, personal paths and real portfolio data. Private notes belong in ignored files (see [.gitignore](../.gitignore)).

## Personal releases

A personal ZIP identifies its signer. Keep it private. Never attach one to a GitHub release, workflow, pull request or public update feed. The [local packaging tool](../script/package_personal.sh) refuses CI and uses only a local Developer ID Application identity. It requires a paid Apple Developer membership.

1. In Xcode → Settings → Accounts, select your team and use **Manage Certificates** to create or install a **Developer ID Application** certificate with its private key. Use the same team and explicit macOS App ID for both Macs.
2. In [Certificates, Identifiers & Profiles](https://developer.apple.com/account/resources/), register the App ID and create a **Developer ID** distribution provisioning profile for that certificate. The tool defaults to `com.stockbar`. If you register a different ID, pass `--bundle-id` to both commands below. Changing IDs can change the defaults domain and application support folder. The profile authorises the app identifier used for the app’s own data protection Keychain access group.
3. Keep the downloaded profile and output directory on a local disk outside repositories and synced folders. Set the profile to mode `600` and directory to `700`. Set `PROFILE` and `PRIVATE_OUTPUT` to those absolute paths and `TEAM_ID` to your ten-character team ID in your local shell.
4. Run the preflight below. It checks tools, the Apple profile signature, certificate match, expiry and entitlements locally. It does not submit anything or test notarisation credentials.

```bash
bash script/package_personal.sh --acknowledge-private-signature \
  --team-id "$TEAM_ID" --profile "$PROFILE" --preflight
```

For a release, create a local Keychain profile once with `xcrun notarytool store-credentials Stockbar-Private`. Enter credentials only at the interactive prompts. Choose a new numeric build number each time.

```bash
bash script/package_personal.sh --acknowledge-private-signature \
  --team-id "$TEAM_ID" --profile "$PROFILE" --notary-profile Stockbar-Private \
  --build 396.1 --output "$PRIVATE_OUTPUT"
```

The tool builds Release in temporary storage, removes public update feeds, signs nested code and the app with the hardened runtime, and sends the ZIP to Apple for notarisation. It staples and checks the ticket, unpacks the final ZIP, verifies Gatekeeper and runs an isolated startup check. Only then does it write a new owner-only archive. Without the iCloud option this creates a manual-install copy. Never edit a signature or profile to remove an identity.

### Private updates through iCloud Drive

Enable iCloud Drive on the receiving Macs. Keep the signing identity, profile and notarisation credentials on the signing Mac. The shortcut below expects the owner-only folder `~/Library/Application Support/Stockbar-Private`, the profile `Stockbar_Private.provisionprofile` in it and the local notarytool profile `Stockbar-Private`. It reads the team from the local profile and verifies the Apple signature and matching signing identity. Run it locally from the checkout you want to release.

```bash
# First iCloud release only. Use a build newer than your installed copies.
bash script/release_personal.sh 396.3 --initialize-update-key

# Subsequent releases need only the new build number.
bash script/release_personal.sh 396.4
```

The first command creates a separate signing key in the login Keychain with Sparkle’s key utility. Normal releases only look it up. Keep this key on the signing Mac. If it is lost, a new key needs a new trusted manual installation on every Mac. A new certificate for the same Developer ID team can be used with the same app identifier, a matching profile and the existing update key.

After the private build passes verification the publisher signs a notice binding its build number and SHA-256 archive digest. It tests extraction, code signing and Gatekeeper with the app’s own verifier. Only the stapled ZIP and signed `.update` notice are delivered to **iCloud Drive → Stockbar Private Updates**. Keep this folder private. No standalone profile, signing secrets or credentials go there. The signed app contains its embedded distribution profile and identifies its signer. Local readback confirms the write on the signing Mac. Check iCloud upload and the receiving Mac separately.

Install the first trusted personal copy manually in a writable Applications folder. Future private builds use the [private update controls](UserGuide.md#private-updates). They have no GitHub feed and never start the public Sparkle updater. Public packages refuse the personal update key, personal marker and provisioning profiles.

For a two-Mac check, enable Passwords & Keychain on the same Apple Account, use private copies with the same App ID and follow [Connections](UserGuide.md#connections-trading-212-and-folync). Verify a disposable credential arrives, rotates and disappears on the second Mac. Turn off sync on one Mac and verify further edits stay independent. A local Keychain write alone cannot confirm delivery to another Mac.

## Release builds and updates

Public builds update with [Sparkle](https://sparkle-project.org). GitHub Actions builds the app, Releases hosts the downloads and this repository holds the update feed. All public channels use ad hoc app signing. Keep Apple signing identities, profiles and notarisation credentials off GitHub. [Personal releases](#personal-releases) use a separate local workflow.

**What gets built.** The [release workflow](../.github/workflows/release.yml) runs on four kinds of push:

| Push | Result |
| --- | --- |
| to `testing` (a merged pull request) | A testing build, published as the prerelease `testing-<build>` and offered on the Testing channel |
| to `experimental` (a merged pull request) | An experimental build, published as the prerelease `experimental-<build>` and offered on the Experimental channel alone |
| of a tag `vX.Y.Z` | A stable release: `Stockbar-X.Y.Z.zip` attached to the release for the tag, with `Changelogs/release_notes_vX.Y.Z.md` as its notes, offered on the Stable and Testing channels |
| to a `release-test/…` branch | A dry run: built and signed the same way, kept for a week as a workflow artifact, nothing published. A name that starts `release-test/experimental` is a dry run of an experimental build |

**Build numbers.** A stable build is the version without dots (3.6.0 is 360). A testing build is the build of the last version tag, a dot, and the number of commits since that tag (360.14). Sparkle compares the parts as numbers, so 360 < 360.14 < 370. A testing build keeps the old base until the new tag exists, even after `release.sh` has moved the project to the next version. The workflow refuses a version tag that disagrees with the project or is on neither `testing` nor `main`, and refuses a testing build when the newest version tag is missing from the history of `testing`: that build would sort below the release and never be offered. Keep `testing` up to date with whatever carries the newest tag.

An experimental build has a third part: the build of the last version tag, the number of commits since that tag that `testing` also has, and the number it does not (360.9.5). It sorts just above the testing build it contains and below the next one: 360.9 < 360.9.5 < 360.10. Bringing `testing` into `experimental` raises the middle part and every other commit raises the last, so each build is higher than the one before. To Sparkle a missing part is 0, so 360.9.0 is the same build as 360.9, and 360.0.0 the same as the release 360: when `experimental` is moved onto a tagged commit, that commit is published to the channel as `<build>.0.0`, which is how a release reaches it. The number depends on where `testing` is when the build is made, so the workflow builds only the newest commit of `experimental`: an older commit built again later could be numbered above a newer one. For the same reason, after `experimental` has been merged into `testing`, bring `testing` back into `experimental`: until then its builds are numbered below the testing build that merge produced. Promote `experimental` through a pull request from a temporary branch at the same commit, never from `experimental` itself: GitHub deletes a merged pull request's branch, and only `main` and `testing` are protected from deletion. Merge it with a merge commit, so that each change stays a commit that can be reverted alone. Bring `testing` back with a merge commit too: after a squash the commit on `testing` is not in the history of `experimental`, and its builds stay numbered below the testing build. The rule about the newest version tag applies to `experimental` too.

**Signing the app.** [package_release.sh](../script/package_release.sh) builds the Release configuration, signs it ad hoc with the hardened runtime, zips it, then unpacks the archive and checks that the app starts. Ad hoc signing has three consequences:

- macOS blocks the first launch of a downloaded copy until the user chooses **Open Anyway** (once per Mac). Updates installed by Sparkle are not blocked.
- macOS asks for Keychain access again after every update. Every credential is in one Keychain item (`CredentialVault`), so it asks once. A self-signed certificate was tried and does not help: for any signature not issued by Apple, macOS ties Keychain access to the exact build.
- The hardened runtime refuses to load a framework from another signer unless library validation is off, and an ad hoc build has no signer in common with the Sparkle framework inside it. [Stockbar.entitlements](../Stockbar/Stockbar.entitlements) therefore carries `com.apple.security.cs.disable-library-validation`, the only entitlement [validate_entitlements.sh](../Scripts/validate_entitlements.sh) allows.

The script rejects the personal build marker, embedded provisioning profiles, Gmail addresses, identifying home paths and app signatures that name a certificate or team. Do not sign a release with an Apple Development certificate: on a free account its name contains the Apple ID.

It also refuses an app whose executable carries test-coverage counters. Xcode builds them into every build of the scheme, Release included, when the scheme's test action creates its own test plan, and they then run on every code path of the installed app. `bash script/develop.sh coverage` asks for coverage itself and is not affected.

**Signing the update.** Sparkle accepts an update only if it is signed with the EdDSA key whose public half is `SUPublicEDKey` in [Info.plist](../Stockbar/Info.plist). The private half is the Actions secret `SPARKLE_ED_PRIVATE_KEY`; the owner keeps the original in their login Keychain (Sparkle's `generate_keys`, account `stockbar`). Keep a backup. Without the key no installed copy can be updated again, and anyone holding it can sign an update those copies will accept. To put the key back into the secret, export it to a file with `generate_keys --account stockbar -x <file>`, run `gh secret set SPARKLE_ED_PRIVATE_KEY < <file>`, and delete the file. [sign_release.sh](../script/sign_release.sh) signs the archive, checks the signature against the key inside that archive's own app ([verify_update_signature.swift](../script/verify_update_signature.swift)) so a wrong secret fails before anything is published, adds the build to the feed and signs the feed.

**The feeds.** `appcast.xml` lives alone on the `appcast` branch, which only the workflow writes and never force-pushes. The app reads it from the address in `SUFeedURL` and, because `SURequireSignedFeed` is on, ignores a feed whose signature does not match; editing the file by hand breaks it for everyone. [release_feed.py](../Scripts/release_feed.py) keeps the 3 newest stable and 10 newest testing builds and drops testing builds older than the newest stable one. To withdraw a build, publish a newer one. Sparkle never moves to a lower build number.

Stable and Testing can finish in either order. Before uploading, the workflow verifies the existing signed feed and checks whether the new build belongs in it. If a stable release has overtaken a testing build, the testing run succeeds without publishing the redundant download. An unchanged signed feed needs no commit. If another run moves the branch during publication, the workflow reapplies the build to the newer feed without repeating the upload.

Cleanup runs after a successful push or a verified unchanged feed. It removes published prereleases and tags below the oldest retained build of that channel, or below the newest stable release when there are no testing builds left. It leaves drafts, gaps, newer uploads and the current run's tag alone. If a release overtakes a testing build after upload, a later run can remove the leftover prerelease.

Experimental builds are listed in a second feed, `appcast.xml` alone on the `appcast-experimental` branch, signed with the same key. The app reads it from `StockbarExperimentalFeedURL` when the Experimental channel is chosen. It holds the 10 newest experimental builds and nothing else, so someone on that channel gets a release or a testing build only once `experimental` has been brought up to date with it. The two feeds are never mixed: the script refuses to add an experimental build to the first feed or any other build to the second, and a run removes only the prereleases of the feed it verified (`experimental-<build>` for an experimental run). That keeps a push to `experimental` from disturbing what Stable and Testing are offered, and it is needed for a second reason: a copy of the script from before the Experimental channel refuses to rewrite a feed that holds a channel it does not know.

**In the app.** [AppUpdateService.swift](../Stockbar/Services/AppUpdateService.swift) owns the updater. It stays off in Debug builds, in test and acceptance runs (unless the feed is on this Mac), and in a bundle with no feed address or key. On the Experimental channel it gives Sparkle the address of the second feed; in a test or acceptance run it does that only when the address is on this Mac. Sparkle is pinned to an exact version in the project; `Package.resolved` is tracked so release builds resolve the same sources. To update Sparkle, change the version in the project and commit the new `Package.resolved`.

**Trying it locally.** `bash script/package_release.sh --build 360.1 --output build/release` produces the same archive the workflow does. `python3 -B -m unittest discover -s Scripts/tests -p 'test_release*.py'` checks build numbering, feed handling and publication races offline using temporary Git repositories. To try an update end to end, build two archives with different build numbers and a feed address on `127.0.0.1`, sign them with a throwaway key, and serve the feed locally; never use the real key or the real feed for a trial.

## Logs and recovery

Normal logs resolve to `~/Library/Logs/<bundle-id>/stockbar.log` with rotation; acceptance logs use its temporary root. Diagnostics in the main window also displays logs. Use [backup/restore procedures](../Scripts/README.md) for recovery; file backups do not export broker/Folync Keychain credentials.
