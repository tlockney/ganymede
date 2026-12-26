# Releasing

How a release is cut, what it publishes, and what to do when it fails
partway through. One release publishes everything this repository ships,
under one version: the `ganymede` command line tool and server, the web
app (`ganymede-ui-X.Y.Z`), the Mac app, and the iPad and iPhone app on
TestFlight (#1191). The iPad and iPhone app can also go to TestFlight [by
itself](#testflight-builds-without-a-release). Before v0.24.0 the apps
released separately from ganymede-ui, as v0.1.0 to v0.23.0; those releases
and their `ganymede ui install --version` downloads stay where they are.

## Order across the repositories

A round releases cdp-kernel when it has changes, then Ganymede. Ganymede's
release picks up cdp-kernel's in its own release commit, so no separate
pull request moves a pin:

- `scripts/release.sh` runs `scripts/release-pins.sh`, which moves
  cdp-kernel to npm's latest release everywhere it is pinned: CI's
  `CDP_KERNEL_VERSION` (`ci.yml`, and `apps.yml`'s `web-e2e` job), the
  container image's, `apps/web`'s `package.json` and lockfile, and the
  docs that name the version. `scripts/release-pins.sh --check` shows what
  a release would move without changing anything.

Nothing pins the web app any more. The release builds it first and
compiles its zip's SHA-256 into the `ganymede` of the same release, which
makes `ganymede ui install` install exactly that release's web app and
check it against that hash. A `ganymede` built from `main` has no hash and
installs the latest release's, checked against that release's
`SHA256SUMS`. `--version` installs another one, checked against its
release's `SHA256SUMS`: versions through 0.23 download from
ganymede-ui's releases, later ones from this repository's.

Before a round moves the cdp-kernel pin, check the latest run of the "e2e
against cdp-kernel main" workflow (Actions): it runs the e2e suite against
cdp-kernel's `main`, so a failure there is what the new pin would break
(#840).

## Version numbers

The whole repository has one version: the Cargo workspace's, which
`apps/web/package.json` and its lockfile follow, and the Mac and iPad apps
take as `CFBundleShortVersionString` from the release (`release.yml` passes
it as `MARKETING_VERSION`; the value in `apps/apple/project.yml` is a
placeholder, so nothing there is bumped). A round that changes any part
releases all of it. cdp-kernel keeps its own numbers. Versions through
0.23 are shared with ganymede-ui's releases of the same number; 0.24.0 was
the first from this repository alone.

## The normal path

1. From an up-to-date `main`, `scripts/release.sh <level>` previews the
   version bump and the changelog. With `--execute` it commits them on
   `release/vX.Y.Z`, pushes, and opens an issue and a pull request. The
   one commit bumps the workspace, `apps/web/package.json` and its
   lockfile (`scripts/release-apps.sh`, run by cargo-release's hook), moves
   the cdp-kernel pin (above), and writes two changelogs. `CHANGELOG.md`,
   for the whole repository, lists the pull requests merged since the last
   release, and is the release's notes on GitHub.
   `apps/web/CHANGELOG.md` is the apps' release notes: this release's
   section holds the pull requests that changed `apps/` (git-cliff with
   `--include-path 'apps/**'`). Each release prepends its section to both
   files (`scripts/prepend-changelog.sh`), so older sections stay as they
   were, hand-added lines included. The Mac app's update feed shows the
   apps' section as the notes of the update, and falls back to the root
   section when it has no pull requests. TestFlight's "What to Test" notes
   are made from git history instead (below).

   Before merging it, remove the docs' "Unreleased" notes on that branch
   ([Development](development.md#this-site)): the release ships everything
   they describe, including the apps' docs, which ship with this release
   too (there is one kind of note, since the apps release here). Reword
   the text around a note if it read as unreleased; a note added to `main`
   after the branch was cut stays. This finds them, and the script lists
   them in the pull request:

   ```sh
   grep -rn 'Unreleased\.' README.md docs/*.md site/index.html \
     apps/web/README.md apps/apple/README.md apps/web/docs/*.md \
     apps/web/packages/*/README.md apps/web/packages/*/docs/*.md \
     clients/python/README.md
   ```

   The script prints each pin it moved, and the commit message and pull
   request list them.

   The bump also updates the docs that name the current release: the git
   `tag` in [Embedding](embedding.md) and the sample `ganymede_version` in
   [CLI and configuration](reference.md#server-info-file). The list is
   `pre-release-replacements` in `crates/ganymede-cli/Cargo.toml`; add a
   doc there when it starts naming the release. The script also refreshes
   `e2e/wasm-smoke/Cargo.lock`, a separate workspace's lockfile that
   names each crate's version.

   It needs `cargo-release`, `git-cliff`, `node` and `npm`, and `gh` to open
   the issue and pull request; without `gh`, it pushes the branch and says
   what to open by hand.
2. Merging that pull request with a squash merge (with CI green; branch
   protection on `main` is what guarantees this, since `release.yml`
   does not check CI itself) starts `release.yml` on the main push. A
   squash makes the release one commit, which both `release.yml` and
   `tag-release.yml` recognize. Its `version` job sees
   a workspace version that has a `CHANGELOG.md` section and no tag, so
   this run is the release: it builds the commit once, as `X.Y.Z` rather
   than a main build, and tags it `vX.Y.Z` when it publishes. It does
   not update `main-build`; the next push to `main` does.
3. `release.yml` builds, in this order of dependency:
   - the web app (`web`): `npm run build` in `apps/web`, packaged as
     `ganymede-ui-X.Y.Z.tar.gz` and `.zip` (each one `ganymede-ui-X.Y.Z/`
     directory with `index.html` at its top, and the license), with a
     `.sha256` beside each. Source maps go to Sentry. It fails unless
     `apps/web/package.json` has the release's version. The zip's SHA-256
     is an output of the job;
   - the five CLI targets (`build`), each with that SHA-256 compiled in
     as `ganymede ui install`'s default (`GANYMEDE_UI_SHA256`). Each
     binary is checked to report the version (x86_64 macOS under
     Rosetta), and packaged with `THIRD-PARTY-NOTICES` and a SHA-256
     checksum;
   - `GanymedeFFI.xcframework.zip` (`xcframework`), the library the Mac,
     iPad and iPhone app link ([Embedding](embedding.md#from-swift)), with
     `GanymedeFFI.xcframework.zip.sha256` beside it, under the same name
     every release;
   - the Mac app (`macos`), signed, notarized and stapled, with its Sparkle
     `appcast.xml` ([The Mac app](#the-mac-app));
   - the iPad and iPhone app (`ios`), uploaded to TestFlight ([The iPad and
     iPhone app](#the-ipad-and-iphone-app-testflight)).

   The `release` job waits for all of them: a round ships everything
   together, and a failed app job holds the release back (below). It
   collects every archive, combines the `.sha256` files into one
   `SHA256SUMS` (the CLI archives, the web zip and tarball, and
   `Ganymede-macOS-X.Y.Z.zip` each have a line, in `sha256sum`'s format),
   attests the build provenance of every archive, and publishes the GitHub
   Release with the changelog section as notes. It then redeploys the
   site from `main`, and builds the container image
   ([`container/Dockerfile`](../container/Dockerfile)) from the release,
   smoke-tests it, and pushes it to `ghcr.io/tlockney/ganymede` as the
   version and `latest`, for amd64 and arm64. The first time the package
   is pushed, GitHub creates it as private: make it public in the
   package's settings.

The release's assets are therefore: `ganymede-X.Y.Z-<target>.tar.gz` (`.zip`
on Windows) and `.sha256` for each target, `GanymedeFFI.xcframework.zip`
and `.sha256`, `ganymede-ui-X.Y.Z.tar.gz` and `.zip` with `.sha256`,
`Ganymede-macOS-X.Y.Z.zip` with `.sha256`, `appcast.xml`, and `SHA256SUMS`.

Then check the result:

```sh
gh release view vX.Y.Z --repo tlockney/ganymede
gh release download vX.Y.Z --repo tlockney/ganymede -p '*x86_64-unknown-linux-gnu.tar.gz'
gh attestation verify ganymede-X.Y.Z-x86_64-unknown-linux-gnu.tar.gz --repo tlockney/ganymede
curl -fsSL https://ganymede-server.com/install.sh | sh -s -- --version X.Y.Z --no-kernel
ganymede ui install   # the release's own web app, checked against its compiled-in hash
docker run --rm ghcr.io/tlockney/ganymede:X.Y.Z ganymede --version
```

The landing page's Mac download button finds the newest
`Ganymede-macOS-X.Y.Z.zip` in this repository's latest release by itself;
without an answer it stays a link to this repository's release page. After a
release that changes how the apps look, re-shoot the app screenshots
([Development](development.md#app-screenshots)).

### Manual runs

A manual run of `release.yml` on any ref builds everything a release has,
the web archives, the signed and notarized Mac app and the signed iPad and
iPhone `.ipa`, without publishing a release, tagging or redeploying
anything, and without uploading to TestFlight (`UPLOAD=0`). On `main`, a
manual run that isn't a release commit also builds the CLI as a main build
and replaces `main-build`. Run it on a branch to try changes to the
release, the signing or the secrets:

```sh
gh workflow run release.yml --ref <branch> --repo tlockney/ganymede
```

Pull requests that touch the release tooling build the CLI only; the apps
are built and tested by `apps.yml` there.

## Main builds

Besides release commits, `release.yml` runs on every push to `main` that
changes more than docs, and on a manual run on `main`. It builds the
same five targets with `GANYMEDE_VERSION_BUILD=main.<commit>`, so
`ganymede --version` prints `X.Y.Z+main.<commit>`, packages them as
`ganymede-main-<target>` (and the XCFramework under its usual name),
attests them, and replaces the assets of the `main-build` prerelease,
which `install.sh --main` installs. Only a publishing run compiles the web
zip's hash into the CLI (`GANYMEDE_UI_SHA256`), so a main build, which
publishes no web zip, and a manual run, whose zip nothing releases, have
none: their `ganymede ui install` installs the latest release's web app. A newer
push cancels the older run's builds, but not its upload, which finishes
first. The Mac app's main build ([Mac main builds](#mac-main-builds)) adds
its own assets to the same prerelease and leaves these alone. Being a prerelease, `main-build` is never the "latest" release
that the plain install fetches. The job moves the `main-build` tag to the
commit when GitHub lets the workflow token do so; when it can't (a ref
update across commits that change workflow files), the tag lags and the
run warns, but the assets, notes, and attestation still name the right
commit. A failed main build changes nothing; the next push or a manual
run on `main` replaces it.

## The web app

The release's web zip and tarball unpack to `ganymede-ui-X.Y.Z/`, the
built site with `index.html` at its top; serve that directory as static
files, or run `ganymede ui install`, which unpacks the zip under Ganymede's
data directory and serves it (`ganymede ui`, [the app](app.md)). Check it
with:

```sh
gh release download vX.Y.Z --repo tlockney/ganymede -p 'ganymede-ui-*' -p SHA256SUMS
sha256sum -c SHA256SUMS --ignore-missing
gh attestation verify ganymede-ui-X.Y.Z.tar.gz --repo tlockney/ganymede
```

`apps/web`'s own checks (`npm run check`, `npm test`, the e2e suite) run
in `apps.yml`; the release builds the same tree.

## The Mac app

The `macos` job in `release.yml` builds the app from this tree: the
`apple-setup` action ([`.github/actions/apple-setup`](../.github/actions/apple-setup/action.yml))
builds `GanymedeFFI.xcframework` and the bundled `ganymede` from the
checkout's crates, builds the web app into the app, and runs
`apps/apple/scripts/bootstrap.sh` ([apps/apple/README.md](../apps/apple/README.md#build)),
with no caches, since the build is signed. It then runs
`apps/apple/scripts/release-app.sh`, which:

1. imports the Developer ID Application certificate into a temporary
   keychain;
2. archives the arm64 Release build with that identity, hardened
   runtime, a secure timestamp, and the release's version as
   `CFBundleShortVersionString` (the run number is the build number; `project.yml`'s `MARKETING_VERSION` is a placeholder the release overrides);
3. checks the bundle carries the `.ipynb` type, the four app extensions,
   Quick Look's page, the background server and persistent menu bar LaunchAgent
   plists, the embedded `GanymedeMenuBar.app` helper (signed innermost before
   sealing `Ganymede.app`), and (when bundled) a working `ganymede` CLI
   (`check-app-bundle.sh`, which `apps.yml` also runs on the Debug build);
4. checks the signature, team, runtime flag, and that the app has no
   `get-task-allow` entitlement;
5. submits it to Apple's notary service with `notarytool` and waits
   (usually a few minutes, at most 45), printing the notary log;
6. staples the ticket, checks it with `spctl`, and zips the app with
   `ditto`;
7. signs the zip with the update key and writes `appcast.xml`, the
   update feed, signed too (below).

The Mac app, its share extension and its widget share the team-prefixed
App Group `<team ID>.com.ganymede-server.Ganymede` (#449, #436), which a Developer ID
build uses with no provisioning profile, so nothing about it needs
setting up.

It reads these repository (or `release` environment) secrets:

| Secret                       | What it is                                                           |
| ---------------------------- | -------------------------------------------------------------------- |
| `MACOS_CERTIFICATE_P12`      | The Developer ID Application certificate and private key, base64     |
| `MACOS_CERTIFICATE_PASSWORD` | The .p12 password                                                    |
| `APPLE_TEAM_ID`              | The team the certificate belongs to                                  |
| `APPSTORE_API_KEY_P8`        | An App Store Connect API key (`AuthKey_<id>.p8`), base64, for notary |
| `APPSTORE_API_KEY_ID`        | That key's ID                                                        |
| `APPSTORE_API_ISSUER_ID`     | The issuer ID shown above the API keys list                          |
| `SPARKLE_ED_PRIVATE_KEY`     | The update signing key (below)                                       |

The job declares the `release` environment. If that environment has a
required reviewer, the job waits for approval; if it limits deployment
branches to tags, a manual run on a branch fails there, and so does
every main build (below), which uses the same environment.

To try the signing without releasing, start `release.yml` by hand on a
branch: `gh workflow run release.yml --ref <branch> --repo
tlockney/ganymede`. It builds every artifact the release has, notarizes
the Mac app and uploads the zip as a run artifact, and publishes nothing
(nothing goes to TestFlight either).

The app needs no entitlements beyond turning the App Sandbox off:
hardened runtime does not stop it starting kernel processes or shells
(those binaries are not hardened by it), and WKWebView's JIT runs in
WebKit's own processes, which Apple signs. A notarization failure names
the binary and the reason in the printed log.

### Updates

The Mac app updates itself with [Sparkle](https://sparkle-project.org)
(#411, #966) and checks every hour (`SUScheduledCheckInterval: 3600`). By
default (**Release channel: Releases**) it reads
`https://github.com/tlockney/ganymede/releases/latest/download/appcast.xml`,
the feed attached to the latest release (not a prerelease). When set to
**Bleeding edge** in Settings › General › Updates, it reads
`https://github.com/tlockney/ganymede/releases/download/main-build/appcast.xml`
instead. `release-app.sh` builds both feed URLs and the public key into the
app's Info.plist (`SUFeedURL`, `GanymedeMainFeedURL`, `SUPublicEDKey`);
builds without them never update. The app takes an update only if the zip
and the feed are signed with the private key, and the release feed lists the
release's section of `apps/web/CHANGELOG.md` as its notes (the root
`CHANGELOG.md` section if that one is empty).

The key is an EdDSA key made once, on a Mac, with Sparkle's tools:

```sh
curl -LO https://github.com/sparkle-project/Sparkle/releases/download/2.10.1/Sparkle-2.10.1.tar.xz
mkdir sparkle && tar -xf Sparkle-2.10.1.tar.xz -C sparkle
sparkle/bin/generate_keys            # keeps the key in the login keychain, prints the public key
sparkle/bin/generate_keys -x sparkle-private-key   # exports it
gh secret set SPARKLE_ED_PRIVATE_KEY --env release --repo tlockney/ganymede < sparkle-private-key
# then store sparkle-private-key in a password manager, and delete it here
```

The release derives the public key from the secret
(`apps/apple/scripts/sparkle-key.swift`) and prints it in the log. Keep the
key: installed apps accept only updates signed with the key they were
built with, so a new key means everyone installs the next release by
hand. The GitHub secret can't be read back, so keep the exported file
in a password manager as well as the keychain; `generate_keys -f <file>`
imports it on another Mac.

Sparkle orders updates by `sparkle:version`, the release run number of
`release.yml` in this repository, not by version. The feed is whichever release GitHub marks latest, so release
only from `main`: a release of an older tag published afterwards would
become the feed and offer newer installs a downgrade.

### Mac main builds

`apple-main-build.yml` builds the Mac app from `main` on each push that
changes what the app bundles (`scripts/apps-ci-changes.sh` prints
`macos=true` or `macos_cli=true`: the apps, their web sources, the crates
the XCFramework builds, and `ganymede-cli` and `ganymede-engine`, which the
app bundles), and on a manual run on `main` (#539, #966, #1191). A push is
compared with what `main` was before it, so a push of several commits
counts them all. It runs `release-app.sh` with `MAIN_BUILD=1`, in the same
`release` environment with the signing, notary and Sparkle update
secrets: signed, notarized and stapled, zipped as `Ganymede-macOS.zip`, with
a signed `appcast.xml` whose enclosure points at a per-build copy
(`Ganymede-macOS-<build>.zip`). Its publish job attests both zips, uploads
`Ganymede-macOS-<build>.zip`, `Ganymede-macOS.zip`, `SHA256SUMS-macOS` and
`appcast.xml` (in that order, so the feed never points at a missing or
mismatched zip) to the `main-build` prerelease, and prunes older per-build
zips beyond the latest five. It then reads the published feed and asset list
back and checks them with `apps/apple/scripts/check-main-build-appcast.py`:
signatures present, this run's build number, and an enclosure that is on the
prerelease at the length the feed gives. A failure there turns the run red
after the upload; it doesn't take the build down.
`https://github.com/tlockney/ganymede/releases/download/main-build/Ganymede-macOS.zip`
stays the permanent direct download link, while the per-build enclosure keeps
clients that read an older feed across a push from hitting a signature
mismatch. A newer push cancels an older build, not its upload.

`main-build` is shared with the CLI's main build (`release.yml`, above), and
each workflow touches only its own assets: this one uploads the four named
above, `release.yml` the CLI archives, the XCFramework and `SHA256SUMS`,
all with `--clobber`, so neither deletes or replaces the other's. The
release notes are `release.yml`'s: they describe the Mac zip too, and this
workflow never edits them. Either workflow may run first: both call
`scripts/ensure-main-build.sh`, which creates the tag and the release if
they are missing and finds them if the other created them a moment ago. The
tag follows `main` through `release.yml`, which moves it to its commit when
the workflow token may (not across commits that change workflow files); this
workflow doesn't move it, because the Mac build's commit can be older than the
one the CLI's build is at. The appcast's notes and the attestation name the
Mac build's commit.

The prerelease is never "latest", so `releases/latest/download/appcast.xml`
never offers it. Every install defaults to **Release channel: Releases**
(even a manually downloaded `main-build`); opting into **Bleeding edge**
switches the updater to `releases/download/main-build/appcast.xml`.

Sparkle compares build numbers part by part, so a main build is numbered
`<base>.<run number>` (for example `501.52`), where `<base>` is the
`sparkle:version` of this repository's latest release's `appcast.xml`, a run
number of `release.yml`'s (`501` for v0.24.0). The build fails if it can't
download that file or find the number in it. The main build is above that
release, so it isn't offered it; above the main builds before it; and below the
next release, which is offered when switching back to **Releases**. The version
the build shows is `apps/web/package.json`'s, with the build number appended in
Settings. Release tooling reads `releases/latest` and `v*` tags only, so it
ignores `main-build`.

A main build made after a release branch is cut can hold commits that
release lacks; the release's update still replaces it. A failed main
build changes nothing; the next push or a manual run on `main` (`gh
workflow run apple-main-build.yml --repo tlockney/ganymede`) replaces it.
Start a manual run rather than re-running an old one: a re-run of an older
commit stops in the first job, and a re-run of only the failed jobs
doesn't replace a build whose feed is newer (the publish job compares
build numbers with the feed's). If the environment ever gets a required
reviewer, each main build waits for approval too.

## The iPad and iPhone app (TestFlight)

The `ios` job in `release.yml` builds the `Ganymede-iOS` scheme the same
way as the `macos` job (without the bundled `ganymede`, which the iPad app doesn't carry), then runs `apps/apple/scripts/release-ios.sh`, which:

1. imports the Apple Distribution certificate into a temporary keychain
   and installs the App Store provisioning profile, after checking that
   the profile is for `<team>.com.ganymede-server.Ganymede` and lists no
   devices;
2. archives the Release build with the release's version and
   the run number as the build number, and checks the version and icon;
3. exports it for App Store distribution and uploads it to App Store
   Connect (`xcodebuild -exportArchive` with destination `upload` and the
   API key), marked for internal TestFlight testing only.

App Store Connect then processes the build, which takes a few minutes,
and it appears under TestFlight for the internal testing group. External
testing needs App Review, which would weigh rule 2.5.2 (apps that run
code), so the builds stay internal.

On a publishing run the job then runs `apps/web/scripts/testflight-notes.mjs`, which waits for App
Store Connect to finish processing the build (up to 40 minutes) and sets
its "What to Test" notes through the App Store Connect API, with the same
API key: one line per pull request (squash subjects, or a merge commit's
PR title) since the previous TestFlight build that changes the iPad and
iPhone app, cut to App Store Connect's 4,000 characters. A pull request
counts when it touches what ships in the app: under `apps/web/`, `src/`,
`public/`, `examples/`, `packages/`, the HTML entry points,
`vite.config.ts`, `package.json` or its lockfile, and under `apps/apple/`,
`Sources/`, `Resources/`, `project.yml` or `Package.resolved`, not
counting tests or the macOS-only `Resources/macOS/` and `Sources/QuickLook/`.
Changes to the server's crates and the docs are not the app's.
CI, scripts, docs, dependency bumps, release commits and pull requests
whose title starts with "Mac" (not "Mac and ...") are left out; with
nothing left the notes say "No changes to the app." The notes end with
`Built from <commit>.`; the next run reads that line from the newest
earlier build to know where to start, and without one starts at the
last `v*` tag. On a branch, a merge of `main` is replaced by the changes of
`main` that it brought in. To preview the notes for your
checkout, run `node apps/web/scripts/testflight-notes.mjs --print [<since>]`.

If only that step fails, the build is on TestFlight without notes: the
step is allowed to fail, with a warning, so the release isn't held back. Don't
rerun the job (App Store Connect rejects the repeated build number); set
the notes in App Store Connect, or run the script on a Mac or Linux
checkout of the same commit with `VERSION`, `BUILD_NUMBER` (the run
number) and the three `APPSTORE_API_*` values set.

It reads the team and API key secrets from the table above, and these:

| Secret                     | What it is                                                                   |
| -------------------------- | ---------------------------------------------------------------------------- |
| `IOS_CERTIFICATE_P12`      | An Apple Distribution certificate and private key, base64                    |
| `IOS_CERTIFICATE_PASSWORD` | The .p12 password                                                            |
| `IOS_PROVISIONING_PROFILE` | An App Store provisioning profile for `com.ganymede-server.Ganymede`, base64 |
| `IOS_SHARE_PROFILE`        | One for the share extension, `com.ganymede-server.Ganymede.Share`, base64    |
| `IOS_WIDGETS_PROFILE`      | One for the widget, `com.ganymede-server.Ganymede.Widgets`, base64           |

Without `IOS_CERTIFICATE_P12` and the profiles, the script signs
automatically through the API key (`-allowProvisioningUpdates`), which
works only if the key has the Admin role, and lets Xcode create
certificates and profiles on its own.

Set up once, outside the repo:

1. Register the explicit App IDs `com.ganymede-server.Ganymede` and
   `com.ganymede-server.Ganymede.Share` (the share extension) and
   `com.ganymede-server.Ganymede.Widgets` (the widget) under
   Certificates, Identifiers & Profiles, and the App Group
   `group.com.ganymede-server.Ganymede`. Turn on App Groups for each App
   ID, with that group: the app and its extensions share it (#449, #436).
2. Create an Apple Distribution certificate, export it with its private
   key from Keychain Access as a .p12, and store it with `base64 -i
cert.p12 | pbcopy` as `IOS_CERTIFICATE_P12`.
3. Create an App Store Connect provisioning profile (Distribution) for
   each App ID with that certificate, and store them the same way as
   `IOS_PROVISIONING_PROFILE`, `IOS_SHARE_PROFILE` and
   `IOS_WIDGETS_PROFILE`. The job checks
   each one names its App ID and the App Group. Each lasts a year, as
   the certificate does; the job prints their expiry dates.
4. Create the app in App Store Connect (iOS platform, that bundle ID) and
   an internal testing group under TestFlight.

The apps declare `ITSAppUsesNonExemptEncryption = NO` in
`apps/apple/project.yml` (standard TLS and SSH only, #322), so builds go
straight to testing without the export compliance question. Revisit the
key if the apps add non-standard encryption.

A manual run of `release.yml` on a branch builds, signs and exports the
`.ipa` without uploading it (`UPLOAD=0`), so it can be tried at any time. A
publishing run uploads; App Store Connect rejects a build number it already
has for the version, and a rerun keeps its run number, so if the `ios` job
uploaded and a later step or job failed, rerunning the job fails at the
upload (below).

### TestFlight builds without a release

To put the current `main`, or a branch, on TestFlight by itself, run the
"TestFlight build" workflow (`apple-testflight.yml`): Actions › TestFlight
build › Run workflow, or

```sh
gh workflow run apple-testflight.yml --repo tlockney/ganymede
gh workflow run apple-testflight.yml --repo tlockney/ganymede --ref <branch>
gh workflow run apple-testflight.yml --repo tlockney/ganymede -f upload=false
```

It builds the iPad and iPhone app from that ref as the `ios` job does, but
with only the XCFramework's device slice, signs it, uploads it for internal
testing, and sets its "What to Test" notes from a second job on Linux. With
`upload=false` it builds and signs the `.ipa`, then discards it: nothing
goes to TestFlight and no notes are set, but the build's debug symbols and
source maps still go to Sentry. That is enough to check the signing or the
workflow. It makes no version bump, tag, GitHub release, changelog entry or
other artifact. It uses the `release` environment and the secrets above, so
a required reviewer or a limit on deployment branches there applies to it
too. It doesn't check CI: look at the ref's checks before starting it. A
branch cut before this workflow was added needs `main` merged into it
first.

The app's version is `apps/web/package.json`'s, and the build number is
`<base>.<run number>`, where `<base>` is the latest release's build number,
as for [Mac main builds](#mac-main-builds) (`scripts/apple-build-number.sh`;
the run number is this workflow's own). That is above the release's upload
and every earlier build from this workflow. The next release has a new
version, so these numbers can't make its upload fail.

It refuses to run unless the tree's version is the latest release's: a
release is in progress or unfinished, or the branch is behind `main`. Wait
for the release, or update the branch. Otherwise a build could take a number
under a version that the release is about to upload.

To retry a build job that failed, even after its upload, rerun it: a rerun
adds the attempt to the number (`501.3.2`). App Store Connect rejects it if
a later run has uploaded since, so start a new run then. If only the notes
job failed, "Re-run failed jobs" sets the notes of the same build. Runs go
one at a time, and GitHub keeps only the newest of those waiting.

The next release's TestFlight notes start at the last such build of a
commit on `main` whose notes were set, so they list only what came after it.
A branch's build is replaced for testers by the next build from `main` or
the next release.

If a failed release run had uploaded a higher build number than the run that
finally published, every build from this workflow is rejected as too low
until the next release. Cut a patch release.

## When it fails

If `scripts/release.sh --execute` stops before its commit (git-cliff or
the commit failed, or the branch already exists), it puts the files back
and leaves you where you started; fix the cause and run it again. If it
stops after the commit (the push, the issue or the pull request failed),
run it again from the `release/vX.Y.Z` branch it left you on, with
`--execute`: it skips the bump, pushes the branch, and opens whichever of
the issue and pull request doesn't exist yet. If it stops earlier, the
branch doesn't exist and a rerun from `main` starts over. If the pins ran
`npm install` in `apps/web` before it stopped, run `npm ci` there to match
the lockfile again.

Otherwise find the failed `release.yml` run for the release commit's
push to `main` in the Actions tab. Only the commit that changed the
version publishes; later pushes to `main` are main builds, so a merge
after the release commit can't ship under its notes. Recover from the
release workflow itself, depending on how far it got: rerun its failed
jobs, or run `tag-release.yml` by hand when the run can't be rerun.

### A job failed and nothing was published

A flaky runner, a network error, a download that timed out, or Apple's
notary service being slow or down: the code is fine. An expired
certificate, profile or API key, or a wrong secret, fails the `macos` or
`ios` job with a message naming it; replace the secret, then rerun. The
release waits for every job in step 3, the web app, the XCFramework, the
Mac app and TestFlight as well as the CLI targets, so one failed job
holds back the whole release (and `main-build`'s upload waits for the
CLI and XCFramework) until it is rerun. Rerun the failed jobs from the
run's page, which reuses what the others built, including the web zip
whose hash the CLIs carry:

```sh
gh run rerun <run-id> --failed --repo tlockney/ganymede
```

The one exception is `ios` after it uploaded: App Store Connect rejects
a build number it already has for the version, and a rerun keeps its run
number. Only the upload step's last lines can fail after it, so look at
the log; if the build is on TestFlight, set its notes by hand (below)
and run `tag-release.yml` for a fresh run, whose number is new and whose
whole release is rebuilt.

If the run can't be rerun, release from a tag with `tag-release.yml`.
It tags the release commit (the last commit on `main` that set the
version), not `main`'s head, so merges since then stay out of the
release, and starts `release.yml` on the tag. The run on the tag
builds, signs and uploads everything again with its own run number:

```sh
gh workflow run tag-release.yml --ref main --repo tlockney/ganymede
```

### The release commit cannot be released

A build or version check fails for a reason that needs a code change.
The tag is made only when the release publishes, so there is none yet:
fix the problem in a pull request to `main`, as usual. Its merge doesn't
change the version, so it is a main build; once it is on `main`, run
`tag-release.yml` with that merge as the commit to tag:

```sh
gh workflow run tag-release.yml --ref main -f commit=<merge sha> --repo tlockney/ganymede
```

Anything merged between the release commit and the fix ships in this
release without a line in its notes, so hold other merges until then.

If a tag was made (by `tag-release.yml`) and no GitHub Release exists
for it, nobody can have installed it, so move it: delete it with
`git push origin :refs/tags/vX.Y.Z`, fix the problem on `main`, and run
`tag-release.yml` again with the fix's merge as `commit`. A TestFlight build
a failed run uploaded stays there; its number is below the next run's,
so testers get the new one.

The release's notes on GitHub stay as `scripts/release.sh` wrote them,
without the fix. The next `scripts/release.sh` adds the fix, and anything
else merged before the tag, to this release's section of `CHANGELOG.md`
(and `apps/web/CHANGELOG.md` if it changed `apps/`).

### The release was published, but is wrong or incomplete

Once a release is public, someone may have installed it, and
`install.sh` installs the latest by default, `ganymede ui install` takes
the release's web app, and Mac apps read its `appcast.xml`. Don't replace
its assets or move its tag. Fix the problem on `main` and cut a patch
release with `scripts/release.sh patch`. If the broken release must not be
installed, mark it a prerelease, so `releases/latest` (what `install.sh`
picks, and where the Mac app's feed is) moves back to the one before:

```sh
gh release edit vX.Y.Z --prerelease --repo tlockney/ganymede
```

### Publishing failed after the release was created

If the `release` job created the GitHub Release and then failed to upload
part of it, a rerun fails because the release exists. Within minutes of
the failure, while it is plainly incomplete, delete the release but keep
the tag, then rerun the job:

```sh
gh release delete vX.Y.Z --yes --repo tlockney/ganymede   # no --cleanup-tag
gh run rerun <run-id> --failed --repo tlockney/ganymede
```

A rerun of only the failed job reuses the archives the build jobs already
uploaded, so it attests the same files again, which is harmless. For a
release published from the main push, rerun only the failed jobs: a
fresh run of every job finds the tag and becomes a main build: it
publishes no release and replaces `main-build` with a build of the
release commit. To rebuild instead, run `tag-release.yml`, which releases from
the tag.
