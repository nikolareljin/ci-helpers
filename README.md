![ci-helpers - shared GitHub Actions workflows for CI/CD. 122 reusable workflows, 35 stack presets, 15 actions.](docs/assets/hero.svg)

[![Latest Release](https://img.shields.io/github/v/release/nikolareljin/ci-helpers?style=flat-square&logo=github&color=2ea44f&label=release)](https://github.com/nikolareljin/ci-helpers/releases/latest)
[![License](https://img.shields.io/github/license/nikolareljin/ci-helpers?style=flat-square)](LICENSE)
[![Production gate](https://github.com/nikolareljin/ci-helpers/actions/workflows/production-branch.yml/badge.svg)](https://github.com/nikolareljin/ci-helpers/actions/workflows/production-branch.yml)
[![Security scan](https://github.com/nikolareljin/ci-helpers/actions/workflows/security-weekly.yml/badge.svg)](https://github.com/nikolareljin/ci-helpers/actions/workflows/security-weekly.yml)
[![Used by 12+ repos](https://img.shields.io/badge/used%20by-12%2B%20repos-blue?style=flat-square&logo=github)](https://github.com/search?q=nikolareljin%2Fci-helpers+language%3Ayaml&type=code)

Shared GitHub Actions workflows and Bash helpers for CI across multiple repos.

Consumers pin workflows via the floating `@production` tag; see [Releases](https://github.com/nikolareljin/ci-helpers/releases) for the current version (tracked in [`VERSION`](VERSION)).

Includes:
- Reusable workflows for CI, PR gating, and deploys.
- Reusable workflows for release builds (generic, Rust, and Tauri desktop).
- Reusable scan workflows for Gitleaks, Foxguard, Trivy, Docker (Trivy), and language scans, with diff mode that fails a pull request only on what it adds.
- Composite actions for semver comparison and release tag checks.
- Composite actions for Trivy, Gitleaks, Foxguard, JSON data-safety, and WordPress plugin-check scans.
- Composite actions for macOS codesigning (`macos-sign`) and Windows signing (`windows-sign`: free ED25519, Authenticode with a `.pfx`, or Azure Artifact Signing; see [Windows signing](docs/windows-signing.md)).
- Tauri CI/CD: `tauri-scan.yml` (fast gate), `tauri.yml` (CI), `tauri-release.yml` (three independent build jobs — macOS, Windows, and a Linux job whose runner is an input — with signing, notarization, and GitHub release).
- `winget-submit.yml` for automated Windows Package Manager manifest submission.
- `docker-multiarch.yml` for multi-architecture Docker builds (QEMU + buildx, optional Trivy scan before or after the push).
- `docker-hub-publish.yml` and `artifactory-docker-publish.yml`: build an image, scan every platform with the pinned Trivy, and push to Docker Hub or an Artifactory Docker repository only when the scan passes; tags from `release/X.Y.Z` branches and version tags (`dry_run`, `publish_ref_pattern`, `tag_suffix`).
- Cloudflare deploys: `cloudflare-deploy.yml` (disabled until a kill switch is armed, deploys through a GitHub Environment from a job that runs no caller code and a pinned wrangler, refuses an empty account id, and asserts the deployed version is the one now live) and `cloudflare-build.yml` (dry-run validation declaring no secrets, so pull requests hold no deploy credential).
- `manifest-version.yml` for manifest-based auto-versioning and release dispatch (supports `package.json`, `Cargo.toml`, `pubspec.yaml`, `pyproject.toml`, `VERSION`, and custom commands).
- `dependabot-automerge.yml` approves a Dependabot pull request and turns on auto-merge when every update in it is a semver patch; branch protection decides when it merges.
- `release-rc-pr.yml` as a reusable `workflow_call` workflow — add 10 lines to any repo to get automatic release PRs on `release/*` branch pushes.
- Vendored [`script-helpers`](https://github.com/nikolareljin/script-helpers) to reuse common Bash logging/utilities.
- Preset workflows for common stacks (Shell, Java, Kotlin, Rust, C#, Node, React, Python, PHP, Laravel, Django, Pimcore, Go, Godot, Unity, Docker, Playwright, Cypress, GitHub Pages).
- WordPress plugins: `wp-phpunit.yml` (PHPUnit against the WordPress test suite), `wp-plugin-check.yml` (Plugin Check over a WordPress/PHP matrix, with a default meta-check of header, readme and license and a block asset dependency check on every WordPress version), `wp-build.yml` (the release zip), `wp-dist-guard.yml` (the release zip, checked), `wp-release-gate.yml` (one version in every file, on release branches and tags), `wp-pot.yml` (the POT regenerated, a pull request when it changed), `wp-release-zip.yml` (the checked zip attached to the GitHub Release), `wp-smoke.yml` (activation, pages, `debug.log`, REST and uninstall on the floor and the latest WordPress) and `wp-org-deploy.yml` (the checked zip committed to WordPress.org SVN from the release run). See [WordPress](docs/presets.md#wordpress).
- pnpm presets: `pnpm.yml` (monorepo CI with optional JUnit test result upload), `pnpm-playwright.yml` (Playwright E2E), `pnpm-cypress.yml` (Cypress component/E2E).
- Optional E2E runs (Playwright/Cypress) via `e2e_command`.

## Docs

**Documentation site: <https://nikolareljin.github.io/ci-helpers/>** — the same pages as below, with search.

See detailed usage, inputs, and examples in:
- [Docs index](docs/README.md)
- [Upgrading to 1.0](docs/upgrading-to-1.0.md)
- [Reusable workflows](docs/workflows.md)
- [Packaging and signing (DEB, PPA, macOS)](docs/packaging.md)
- [Windows signing (certificates, PFX, Azure)](docs/windows-signing.md)
- [Presets](docs/presets.md)
- [Composite actions](docs/actions.md)
- [Examples](docs/examples.md)
- [Usage guide](docs/usage.md)
- [App Store (Fastlane)](docs/APPLE_FASTLANE_PUBLISH.md)
- [Google Play (Fastlane)](docs/GOOGLE_PLAY_PUBLISH.md)
- [App platforms (Amazon, Meta, Facebook, Unity, LinkedIn)](docs/distribute.md)
- [About](docs/about.md) — the rest of this author's public work

## Quick Start

1) Create `.github/workflows/ci.yml` in your repo:

```yaml
name: CI
on:
  push:
    branches: [ main, master ]
  pull_request:

jobs:
  ci:
    uses: nikolareljin/ci-helpers/.github/workflows/node.yml@production
    with:
      node_version: "22"
```

2) Commit and push. GitHub will run the workflow on PRs and main/master.

3) Need E2E? Add an `e2e_command` (runs after Docker if set). See [presets](docs/presets.md) and [examples](docs/examples.md) for more patterns:

```yaml
jobs:
  ci:
    uses: nikolareljin/ci-helpers/.github/workflows/playwright.yml@production
    with:
      node_version: "22"
      e2e_command: "npx start-server-and-test 'yarn dev' http://localhost:3000 'npx playwright test'"
```

## Layout

- `.github/workflows/ci.yml`: reusable CI workflow (lint/test/build/docker/extra)
- `.github/workflows/pr-gate.yml`: reusable PR gate workflow with optional release tag checks
- `.github/workflows/deploy.yml`: reusable deploy workflow (`require_approval` holds it behind a GitHub Environment)
- `.github/workflows/approval-gate.yml`: hold a run until a required reviewer of a GitHub Environment approves; refuses an Environment with no required reviewers
- `.github/workflows/cloudflare-deploy.yml`: reusable Cloudflare deploy workflow (kill switch, GitHub Environment, credential preflight, version smoke test)
- `.github/workflows/cloudflare-build.yml`: reusable Cloudflare build + `wrangler deploy --dry-run` validation, declaring no secrets
- `.github/workflows/fly-deploy.yml`: pack an app directory, then `flyctl deploy --remote-only` to Fly.io with a pinned flyctl (`dry_run`, `image`, `strategy`)
- `.github/workflows/vercel-deploy.yml`: `vercel build` with no token, then `vercel deploy --prebuilt` to Vercel with a pinned CLI (`dry_run`, `production`, `vercel_build`)
- `.github/workflows/netlify-deploy.yml`: build with no token, then send `publish_dir` to Netlify through the file digest API, with no Netlify CLI (`dry_run`, `production`)
- `.github/workflows/aws-deploy.yml`: build with no credentials, then send `publish_dir` to an S3 bucket with a GitHub OIDC role and no stored key, with no AWS CLI (`dry_run`, `sync_delete`, `max_deletes`, `cloudfront_distribution_id`)
- `.github/workflows/gcp-deploy.yml`: point a Cloud Run service at an image in Artifact Registry, named by digest, with a service account acted as through GitHub OIDC and no stored key, with no gcloud (`dry_run`, `create`, `container`, `wait_seconds`)
- `.github/workflows/azure-deploy.yml`: build with no credentials, then send `publish_dir` to the static website of an Azure Storage account with a GitHub OIDC federated credential and no client secret, with no Azure CLI (`dry_run`, `sync_delete`, `max_deletes`)
- `.github/workflows/alicloud-deploy.yml`: build with no credentials, then send `publish_dir` to an Alibaba Cloud OSS bucket with a RAM role assumed through GitHub OIDC and no AccessKey secret, with no aliyun CLI or ossutil (`dry_run`, `sync_delete`, `max_deletes`)
- `.github/workflows/railway-deploy.yml`: point a Railway service at a container image named by digest and deploy it through Railway's GraphQL API, with no Railway CLI and no upload of the repository (`dry_run`, `token_kind`, `wait_seconds`)
- `.github/workflows/render-deploy.yml`: deploy a Render service through the Render API, an image named by digest or a given commit, and watch it until it is live, with no CLI and no deploy hook (`dry_run`, `clear_cache`, `wait_seconds`)
- `.github/workflows/notify.yml`: post a run's status to a Slack incoming webhook or a generic JSON webhook, with the URL as a secret; skipped with a notice when no webhook is passed (`status`, `format`, `channel`)
- `.github/workflows/coverage-upload.yml`: upload coverage reports from an artifact to Codecov with a pinned Codecov CLI and no third-party action; skipped with a notice when no token is passed, as on a pull request from a fork (`artifact_name`, `files`, `flags`, `fail_on_error`, `dry_run`)
- `.github/workflows/node-coverage.yml`, `.github/workflows/react-coverage.yml`, `.github/workflows/python-coverage.yml`, `.github/workflows/go-coverage.yml`, `.github/workflows/rust-coverage.yml`, `.github/workflows/java-coverage.yml`, `.github/workflows/csharp-coverage.yml`: the language preset of the same name with the coverage reports sent to Codecov; the same inputs plus `coverage_files`, the optional secret `codecov_token` and the output `coverage_uploaded`. The token reaches the upload job only, never the job that runs the commands
- `.github/workflows/ci-coverage.yml`: the CI engine without dependency caches that the coverage presets call; it runs the same commands as `ci.yml` and saves the reports named by `coverage_files` as the artifact `coverage-upload.yml` sends (`coverage_files`)
- `.github/workflows/docs-refresh.yml`: regenerate documentation with a pinned docforge after a merge and publish it as a pull request, a commit or to another repository; docforge runs with the provider key and no write token, and nothing is pushed when the docs did not change (`update_mode`, `source_dirs`, `output_dirs`, `target_repository`)
- `.github/workflows/php-scan.yml`: reusable PHP scan workflow (unit, framework lint, WP-CLI scan)
- `.github/workflows/python-scan.yml`: reusable Python scan workflow (lint + unit + Django)
- `.github/workflows/go-scan.yml`: reusable Go scan workflow (lint + tests + gosec)
- `.github/workflows/rust-scan.yml`: reusable Rust scan workflow (lint + tests + audit)
- `.github/workflows/java-scan.yml`: reusable Java scan workflow (tests; the
  checkstyle lint and the NVD dependency check are opt-in, the first because
  it fails on a project with no ruleset and the second because it needs an NVD
  API key)
- `.github/workflows/csharp-scan.yml`: reusable C# scan workflow (lint + tests + vulnerable packages)
- `.github/workflows/node-scan.yml`: reusable Node.js scan workflow (lint/test/audit)
- `.github/workflows/react-scan.yml`: reusable React scan workflow (lint/test/build/audit)
- `.github/workflows/vue-scan.yml`: reusable Vue scan workflow (lint/test/build/audit)
- `.github/workflows/docker-scan.yml`: reusable Docker scan workflow (Trivy; Snyk disabled)
- `.github/workflows/trivy-scan.yml`: reusable Trivy scan workflow
- `.github/workflows/dependency-audit.yml`: per-language dependency auditors picked by lockfile, one severity threshold
- `.github/workflows/dependency-audit-sarif.yml`: the same audit with its SARIF report sent to code scanning (needs `security-events: write`)
- `.github/workflows/gitleaks-scan.yml`: reusable Gitleaks scan workflow
- `.github/workflows/foxguard-scan.yml`: reusable Foxguard static-analysis workflow
- `.github/workflows/workflow-lint.yml`: actionlint plus duplicate-trigger and concurrency checks for the caller's own workflows
- `.github/workflows/gitleaks-new-findings.yml`: fail only on secrets the commits under review add
- `.github/workflows/foxguard-new-findings.yml`: fail only on Foxguard findings the review adds
- `.github/workflows/scan-new-findings.yml`: both of the above as parallel jobs; `tools` picks one or both
- `.github/workflows/wp-plugin-check.yml`: reusable WordPress plugin-check workflow
- `.github/workflows/wp-phpunit.yml`: WordPress plugin PHPUnit against the WordPress test library
- `.github/workflows/wp-build.yml`: WordPress plugin release zip (production dependencies, assets, `.distignore`)
- `.github/workflows/wp-dist-guard.yml`: WordPress plugin release zip, checked for dev files, dotfiles, symlinks, secrets and size, uploaded with its manifest
- `.github/workflows/wp-release-gate.yml`: WordPress plugin version consistency on release branches and tags (`Version:`, `Stable tag:`, version constant, `package.json`, `composer.json`, changelog entries)
- `.github/workflows/wp-pot.yml`: WordPress plugin POT regenerated with stable headers (no dates, no e-mail placeholders); opens a pull request only when the POT changed
- `.github/workflows/wp-org-deploy.yml`: WordPress plugin deploy to WordPress.org SVN on the release tag (the zip from the GitHub Release or a build, payload check, version against the tag, probe, one commit to `/trunk`, `/tags/<version>` and `/assets`); a dry run on any other ref
- `.github/workflows/wp-release-zip.yml`: WordPress plugin zip and its file manifest attached to an existing GitHub Release, only after the payload check passes; a second run replaces the assets
- `.github/workflows/wp-smoke.yml`: WordPress plugin smoke test in a Docker stack on the floor and the latest WordPress (activation, pages without PHP errors, REST namespaces, uninstall leftovers, multisite)
- `.github/workflows/laravel.yml`, `.github/workflows/django.yml`: Laravel and Django presets with a database in Docker
- `.github/workflows/pimcore.yml`, `.github/workflows/pimcore-bundle-check.yml`: Pimcore bundle checks in your compose stack
- `.github/workflows/matrix-ci.yml`: the Node, Python, Go or Java preset once per version, in parallel; defaults to the non-EOL versions
- `.github/workflows/codeql-scan.yml`: reusable CodeQL scan
- `.github/workflows/pnpm-scan.yml`: reusable pnpm scan workflow (lint/test/build/audit)
- `.github/workflows/go-pr-gate.yml`: `pr-gate.yml` with the Go preset's defaults
- `.github/workflows/pages.yml`, `.github/workflows/pages-build.yml`, `.github/workflows/pages-deploy.yml`, `.github/workflows/pnpm-pages.yml`: GitHub Pages, in one job or split into build and deploy
- `.github/workflows/shell.yml`, `.github/workflows/godot.yml`, `.github/workflows/unity.yml`: Shell, Godot and Unity presets
- `.github/workflows/validate-dotnet-project.yml`: refuses a .NET `project` path that `dotnet` would misread
- `.github/workflows/auto-tag.yml`: reusable tag-only workflow for release branches (least privilege — no `actions: write`)
- `.github/workflows/auto-tag-release.yml`: reusable auto-tag workflow for release branches (adds an optional dispatch job; requires `actions: write`)
- `.github/workflows/update-production.yml`: reusable **manual** workflow to move a floating ref (`production`) onto a tag you pick, including a release candidate
- `.github/workflows/release-tag-gate.yml`: reusable PR gate for release tag availability
- `.github/workflows/release-tag-check.yml`: repo guard that checks tag availability on new release branches
- `.github/workflows/release-build.yml`: reusable release build workflow for any language
- `.github/workflows/flutter-release.yml`: reusable Flutter build + store deploy workflow (Android/iOS)
- `.github/workflows/release-rc-pr.yml`: repo-local workflow to open PRs on `release/*-rc*` branch creation
- `.github/workflows/rust-release.yml`: reusable Rust multi-target release workflow
- `.github/workflows/go-release.yml`: reusable Go multi-target release workflow
- `.github/workflows/fpc-release.yml`: reusable Free Pascal (FPC) multi-platform release workflow (Linux/macOS/Windows)
- `.github/workflows/go-deploy.yml`: reusable Go binary build + SSH/rsync deploy workflow
- `.github/workflows/ssh-deploy.yml`: build, then rsync a directory to any Linux host over SSH with a pinned host key (`dry_run`, `sync_delete`, `post_deploy_command`)
- `.github/workflows/ppa-deb.yml`: reusable Debian source build + Launchpad PPA publish workflow
- `.github/workflows/deb-build.yml`: reusable Debian package build workflow (artifacts only)
- `.github/workflows/rpm-build.yml`: reusable RPM build workflow (artifacts, plus release outputs for `release-upload.yml`)
- `.github/workflows/sign-release.yml`: SLSA build provenance for release files with `actions/attest-build-provenance`, and optional cosign keyless signing of an image
- `.github/workflows/release-upload.yml`: attaches a workflow artifact's files to a GitHub release without changing its notes
- `.github/workflows/homebrew-package.yml`: reusable Homebrew tarball/formula build + optional publish workflow
- `.github/workflows/artifactory-publish.yml`: collect built files without secrets, then upload them to a JFrog Artifactory repository by checksum deploy with a read-back, no JFrog CLI; refuses a file that already exists unless `allow_overwrite` (`dry_run`)
- `.github/workflows/vscode-publish.yml`: package a VS Code extension with the caller's own vsce and no secrets, then upload that .vsix to the Visual Studio Marketplace and Open VSX over their REST APIs, no CLI in the publish jobs; skips a registry with no token, refuses a version it already has (`dry_run`, `create_release`)
- `.github/workflows/browser-extension-publish.yml`: build and zip a browser extension without secrets, then upload that zip to the Chrome Web Store, Firefox AMO and Edge Add-ons over their REST APIs, no CLI in the store jobs; skips a store with no secrets, refuses a version the store has where its API can tell (`dry_run`)
- `.github/workflows/distribute-amazon-appstore.yml`: build an Android APK without secrets, then replace the app's APK in the Amazon Appstore and commit the edit over the App Submission API, no CLI in the publish job; refuses a versionCode not above the live one and an app in review (`dry_run`, `commit`, `create_release`)
- `.github/workflows/distribute-facebook-instant-games.yml`: build and zip a Facebook Instant Games bundle without secrets, then upload it over Meta's bundle API with no CLI, and push it to production as an opt-in (`dry_run`)
- `.github/workflows/npm-publish.yml`: pack an npm package without secrets, then publish that tarball with `--ignore-scripts`, provenance and npm trusted publishing (or `npm_token`); refuses a version the registry already has (`dist_tag`, `access`, `dry_run`)
- `.github/workflows/homebrew-tap-publish.yml`: reusable step that commits one formula to a Homebrew tap (deploy key or token); any language
- `.github/workflows/rust-release-tarballs.yml`: reusable Rust macOS/Linux tarball release + Homebrew formula workflow
- `.github/actions/semver-compare`: composite action for semver comparison
- `.github/actions/check-release-tag`: composite action for release tag guard
- `.github/actions/changed-paths`: composite action, whether a push or pull request changed files matching globs (monorepo job filtering, no third-party action)
- `.github/workflows/production-branch.yml`: repo-local workflow that moves the `production` tag, and the `production` branch if the remote has one, to a released tag (`create_production.sh`; never creates the branch; `--no-branch` skips it)
- `.github/actions/trivy-scan`: composite action for Trivy scanning
- `.github/actions/gitleaks-scan`: composite action for Gitleaks scanning
- `.github/actions/foxguard-scan`: composite action for Foxguard static analysis
- `.github/actions/gitleaks-diff`: composite action, Gitleaks over the commits under review only
- `.github/actions/foxguard-diff`: composite action, Foxguard findings the review adds only
- `.github/actions/publication-guard`: mandatory outbound Git checks for writer jobs.
- `.github/actions/publication-check`: validate artifact and release payloads before upload.
- `.github/actions/wp-plugin-check`: composite action for WordPress plugin-check
- `.github/actions/pimcore-bundle-check`: composite action for Pimcore bundle checks
- `.github/actions/data-safety-scan`: composite action for JSON data-safety scans
- `.github/actions/macos-sign`, `.github/actions/windows-sign`: composite actions for macOS and Windows signing
- `.github/workflows/docs-site.yml`: **repo-local, not reusable** — publishes this repository's own docs through its own `pages.yml` preset
- `.github/workflows/docs-site-pr.yml`: **repo-local, not reusable** — validates the docs site on pull requests, granting no write scope
- `mkdocs.yml`, `requirements-docs.txt`, `scripts/docs_site.sh`: the documentation site build (see `scripts/docs_site.sh --help`)
- `scripts/`: bash utilities used by actions
- `vendor/script-helpers/scripts/ppa_upload.sh`: helper to build and upload a Debian source package to Launchpad
- `vendor/script-helpers`: vendored helper scripts from [`script-helpers`](https://github.com/nikolareljin/script-helpers) (sync via `scripts/sync_script_helpers.sh`)
- `.github/workflows/{node,react,python,go,java,java-gradle,kotlin,rust,csharp,php,docker,playwright,cypress}.yml`: reusable stack presets

## Reusable workflow examples

PR gate example:

```yaml
name: PR
on:
  pull_request:

jobs:
  gate:
    uses: nikolareljin/ci-helpers/.github/workflows/pr-gate.yml@production
    with:
      node_version: "22"
      lint_command: "npm ci && npm run --if-present lint"
      test_command: "npm test"
      build_command: "npm run build"
      e2e_command: "npm run e2e"
      check_release_tag: true
      release_branch: ${{ github.head_ref }}
```

CI example (push/main or master):

```yaml
name: CI
on:
  push:
    branches: [ main, master ]

jobs:
  ci:
    uses: nikolareljin/ci-helpers/.github/workflows/ci.yml@production
    with:
      python_version: "3.13"
      test_command: "pip install -r requirements.txt && pytest"
      e2e_command: "python -m pytest tests/e2e"
```

## Preset usage by language/framework

Node.js:

```yaml
jobs:
  node:
    uses: nikolareljin/ci-helpers/.github/workflows/node.yml@production
    with:
      node_version: "22"
```

React:

```yaml
jobs:
  react:
    uses: nikolareljin/ci-helpers/.github/workflows/react.yml@production
    with:
      node_version: "22"
      test_command: "npm test"
      e2e_command: "npm run e2e"
```

Playwright:

```yaml
jobs:
  playwright:
    uses: nikolareljin/ci-helpers/.github/workflows/playwright.yml@production
    with:
      node_version: "22"
```

Cypress:

```yaml
jobs:
  cypress:
    uses: nikolareljin/ci-helpers/.github/workflows/cypress.yml@production
    with:
      node_version: "22"
```

Python:

```yaml
jobs:
  python:
    uses: nikolareljin/ci-helpers/.github/workflows/python.yml@production
    with:
      python_version: "3.13"
      install_command: "if [ -f requirements.txt ]; then python -m pip install -r requirements.txt; elif [ -f pyproject.toml ]; then python -m pip install .; fi"
      lint_command: "python -m pip install ruff && ruff check ."
      test_command: "python -m pip install pytest && python -m pytest"
```

PHP:

```yaml
jobs:
  php:
    uses: nikolareljin/ci-helpers/.github/workflows/php.yml@production
    with:
      php_version: "8.4"
      lint_command: "composer install --no-interaction --prefer-dist && vendor/bin/phpcs --standard=PSR12 --extensions=php"
      test_command: "vendor/bin/phpunit"
```

Go:

```yaml
jobs:
  go:
    uses: nikolareljin/ci-helpers/.github/workflows/go.yml@production
    with:
      test_command: "go test ./..."
      build_command: "go build ./..."
```

Java (Maven defaults):

```yaml
jobs:
  java:
    uses: nikolareljin/ci-helpers/.github/workflows/java.yml@production
    with:
      java_version: "17"
      test_command: "mvn -B test"
      build_command: "mvn -B package"
```

Java (Gradle defaults):

```yaml
jobs:
  java_gradle:
    uses: nikolareljin/ci-helpers/.github/workflows/java-gradle.yml@production
    with:
      java_version: "17"
      test_command: "./gradlew test"
      build_command: "./gradlew build"
```

Kotlin. The defaults suit a Kotlin/JVM project (`check -x test`, `test`,
`build`); an Android app passes the variant-qualified tasks, as here, because
`lint` and `assembleDebug` come from the Android Gradle plugin:

```yaml
jobs:
  kotlin:
    uses: nikolareljin/ci-helpers/.github/workflows/kotlin.yml@production
    with:
      java_version: "17"
      lint_command: "./gradlew lintDebug"
      test_command: "./gradlew testDebugUnitTest"
      build_command: "./gradlew assembleDebug"
```

Rust:

```yaml
jobs:
  rust:
    uses: nikolareljin/ci-helpers/.github/workflows/rust.yml@production
    with:
      rust_toolchain: "stable"
      test_command: "cargo test --verbose"
      build_command: "cargo build --verbose"
```

C# (.NET):

```yaml
jobs:
  csharp:
    uses: nikolareljin/ci-helpers/.github/workflows/csharp.yml@production
    with:
      dotnet_version: "8.0.x"
      test_command: "dotnet test"
      build_command: "dotnet build -c Release"
```

Docker:

```yaml
jobs:
  docker:
    uses: nikolareljin/ci-helpers/.github/workflows/docker.yml@production
    with:
      docker_command: "docker build ."
```

Notes for presets:
- Defaults assume common commands per stack; override `lint_command`, `test_command`, `build_command`, or `docker_command` as needed.
- Use `e2e_command` for Playwright or Cypress (default presets use Yarn + `start-server-and-test`).
- `e2e_command` runs after `docker_command` if both are set.

Deploy example:

```yaml
name: Deploy
on:
  workflow_dispatch:

jobs:
  deploy:
    uses: nikolareljin/ci-helpers/.github/workflows/deploy.yml@production
    with:
      deploy_command: "./scripts/deploy.sh"
```

## Composite action examples

Semver compare:

```yaml
- name: Compare versions
  id: semver
  uses: nikolareljin/ci-helpers/.github/actions/semver-compare@production
  with:
    version_a: "1.2.3"
    version_b: "1.3.0"

- name: Use result
  env:
    RESULT: ${{ steps.semver.outputs.result }}
  run: echo "result=$RESULT"  # lt, eq, or gt
```

Release tag guard (`release/[v]X.Y.Z`, `release/[v]X.Y.Z-rcN`, or `release/[v]X.Y.Z-rc.N`):

```yaml
- name: Guard release tag
  uses: nikolareljin/ci-helpers/.github/actions/check-release-tag@production
  with:
    release_branch: ${{ github.head_ref }}
```

## Notes

- The PR gate only blocks if your branch protection requires its status checks.
- `check-release-tag` expects branch naming `release/[v]X.Y.Z`, `release/[v]X.Y.Z-rcN`, or `release/[v]X.Y.Z-rc.N`. A tag spelled either way (`X.Y.Z` or `vX.Y.Z`) counts as taken, and with `fetch_tags` (the default) a failed tag fetch fails the step rather than reporting the version as available.
- `scripts/check_release_version.sh` enforces that `VERSION` matches `release/[v]X.Y.Z[-rcN]` or `release/[v]X.Y.Z[-rc.N]`. A tracked pre-commit hook is available at `.githooks/pre-commit`; enable it locally with `git config core.hooksPath .githooks`.
- `.githooks/pre-push` runs the vendored security checks. It refuses a push that adds a foxguard finding at `high` or above, and one where foxguard is not installed or skips a changed file (a parse error, over 1 MiB). The level is `git config security.foxguardBlock` (`off`, `critical`, `high`, `medium`, `low`; default `high`); a finding the remote already has is a warning.
- `.githooks/pre-push` then runs `scripts/lint_shell_and_workflows.sh --rev <sha>` on each commit it pushes (its files, not the working tree): shellcheck `-S warning` on `scripts/*.sh` without `*/script-helpers/*`, and actionlint with `SHELLCHECK_OPTS="-S warning"`, the same tools, level and files as CI. Both must be on `PATH`, and actionlint must be the `ACTIONLINT_IMAGE` version in `toolchain-pins.env`; otherwise the push fails. The shellcheck version is not checked; CI does not pin it either.
- `scripts/check_workflow_yaml.py` parses every file under `.github/workflows` and `.github/actions`. They are consumed by other repositories, so one that does not parse is a broken release for anyone pinned to it. It also rejects a mapping that repeats a key (PyYAML would silently keep the last one), an empty file, and a file whose top level is not a mapping. It runs in the `workflow-yaml-check` job and in the same pre-commit hook.

### Runner floor

Linux jobs default to `ubuntu-latest`, which GitHub resolves to 24.04 today and
will roll to 26.04 on its own schedule. The three Tauri workflows are the
exception: they pin `ubuntu-24.04`, because their apt list
(`libwebkit2gtk-4.1-dev`, `libgtk-3-dev`, `libayatana-appindicator3-dev`) is
GTK3-era and is the thing 26.04 will actually change — so that rollover is a
deliberate edit here, not a drift. Every one of them takes a `runner` input.

22.04 is not required by anything in this repository. Only Tauri v1 needs it,
because v1 links `webkit2gtk-4.0`. A v1 app that must build here has to
override **both** inputs, because the default apt list is v2's and `runner`
alone leaves it in place: `runner: ubuntu-22.04`, and an `apt_packages` value
that **starts from the workflow's full default list** and replaces only the
WebKit and appindicator entries — `libwebkit2gtk-4.1-dev` →
`libwebkit2gtk-4.0-dev libsoup2.4-dev`, `libayatana-appindicator3-dev` →
`libappindicator3-dev` — keeping `libssl-dev`, `librsvg2-dev`,
`libgtk-3-dev`, `build-essential`, `curl`, `wget`, `file` (and `rpm` for
`tauri-release.yml`). `apt_packages` replaces the whole list; a three-package
value builds nothing. A v1 app should migrate: 22.04 is the last image that
can build it at all.

## Release tagging in external repos

Recommended setup:
- Add a PR gate that blocks merges if the release tag already exists.
- Require that gate in your branch protection rules.
- Add an auto-tag workflow on your default branch; it fails if the tag already exists.

PR gate workflow:

```yaml
name: Release Tag Gate
on:
  pull_request:

jobs:
  gate:
    uses: nikolareljin/ci-helpers/.github/workflows/release-tag-gate.yml@production
```

Auto-tag workflow (tag only) — uses `auto-tag.yml`, which needs no `actions: write`:

```yaml
name: Auto Tag
on:
  push:
    branches: [ main, master ]

permissions:
  contents: write
  pull-requests: read

jobs:
  tag:
    uses: nikolareljin/ci-helpers/.github/workflows/auto-tag.yml@production
```

Auto-tag + auto-create GitHub Release (recommended):

1. Add a local wrapper at `.github/workflows/create-github-release.yml`:

```yaml
name: create-github-release
on:
  workflow_dispatch:
    inputs:
      release_tag:
        description: "Version tag to release (e.g. 1.2.3)"
        type: string
        required: true
permissions:
  contents: write
jobs:
  release:
    uses: nikolareljin/ci-helpers/.github/workflows/create-github-release.yml@production
    with:
      release_tag: ${{ inputs.release_tag }}
```

2. Pass `release_workflow` in the auto-tag caller:

```yaml
name: Auto Tag Release
on:
  push:
    branches: [ main, master ]

permissions:
  contents: write
  pull-requests: read
  actions: write

jobs:
  tag:
    uses: nikolareljin/ci-helpers/.github/workflows/auto-tag-release.yml@production
    with:
      release_workflow: create-github-release.yml
      # update_production_tag: true  # set this only if your repo carries a floating production tag
```

After each `release/X.Y.Z` (or `release/vX.Y.Z`, `release/X.Y.Z-rc1`) merge the tag is created and a GitHub Release is published automatically. Release notes come from a matching `## DATE — VERSION` section in `CHANGELOG.md`, falling back to GitHub auto-generated notes.

### Updating the vendored `script-helpers`

Do this whenever script-helpers cuts a release. Two commands:

```bash
./scripts/sync_script_helpers.sh          # newest semver tag; --ref X.Y.Z to pin
./scripts/verify_vendor.sh                # prove the copy still works
git add -f vendor/ && git commit
```

The vendored tree carries upstream's own `.gitignore`, so **`git add -f` is
required** -- a plain `git add` silently skips a new file those rules name,
which leaves `VERSION` claiming a release the tree does not contain.

`sync_script_helpers.sh` excludes upstream's `.github/` (see `VENDOR_EXCLUDES`).
A vendored copy of it can never execute -- GitHub only runs workflows at the
repository root -- and it references this repository's own reusable workflows
back, so it reads as a second, stale definition of our CI.

`verify_vendor.sh` checks structure, the exclusions, that every module
`scripts/` imports is present and loads, that each dependent script still runs,
and — when online — that the copy matches the ref recorded in
`vendor/.script-helpers-ref` and that every vendored file is identical to
upstream at the SHA recorded in `vendor/.script-helpers-sha` (after removing the
same excluded paths the sync removes; the upstream URL can be overridden with
`SCRIPT_HELPERS_REPO_URL`). The lockfiles alone prove nothing about the files
next to them. It runs on every pull request via
`vendor-check.yml`, with `--offline` there so an upstream release does not turn
unrelated pull requests red; a check that did not run prints as `SKIP` and the
closing line then does not say "current" (offline, neither the ref nor the file
contents are compared). `security-weekly.yml`'s drift job makes the ref
comparison weekly -- SHAs only, not file contents -- against the *recorded ref*, so with an
explicit tag pinned it catches a tree that does not match its own pin and
says nothing about whether a newer upstream release exists. Nothing automated
answers that while the ref is pinned; re-vendoring is a decision.

Without `--ref`, `sync_script_helpers.sh` records the literal `latest`, which
the drift job treats as "re-resolve the newest tag every week" — every upstream
release then fails the weekly here until someone re-vendors. Pass `--ref` to
make the pin explicit. The ref lock is rewritten on every sync, including one
that lands on the commit already vendored, so re-running with `--ref X.Y.Z` is
enough to turn a `latest` pin into an explicit one. A sync reports "Already up
to date" only when the commit, the ref lock and every vendored file already
match; a hand-edited file under `vendor/` is restored.

- Optional overrides: `SCRIPT_HELPERS_REPO_URL=...` and `SCRIPT_HELPERS_REF=...`
- Source repo: `https://github.com/nikolareljin/script-helpers`

## Using from other repositories

1) Create a workflow in your repo (for example `.github/workflows/ci.yml`) and call a reusable workflow:

```yaml
name: CI
on:
  push:
    branches: [ main, master ]

jobs:
  ci:
    uses: nikolareljin/ci-helpers/.github/workflows/node.yml@production
```

2) Pin to a tag or commit SHA:

```yaml
uses: nikolareljin/ci-helpers/.github/workflows/python.yml@production
```

3) Add/override commands and versions as needed:

```yaml
jobs:
  ci:
    uses: nikolareljin/ci-helpers/.github/workflows/ci.yml@production
    with:
      node_version: "22"
      lint_command: "npm ci && npm run --if-present lint"
      test_command: "npm test"
      build_command: "npm run build"
```

4) For PR blocking, add branch protection rules in your repo:
- Settings → Branches → Branch protection rules
- Require status checks to pass before merging
- Select the workflow job name you use (for example `gate` or `ci`)

## Clone locally (optional)

```bash
git clone git@github.com:nikolareljin/ci-helpers.git
cd ci-helpers
```

HTTPS alternative:

```bash
git clone https://github.com/nikolareljin/ci-helpers.git
cd ci-helpers
```

Use this when you want to update workflows, actions, or sync vendored helpers.


---

## Clone traffic

![Clone traffic](https://raw.githubusercontent.com/nikolareljin/stats/main/charts/ci-helpers.svg)

_Updated daily. Total and unique cloners over the last 14 days._
