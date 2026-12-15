# Documentation

![ci-helpers](assets/hero.svg)

<div class="nr-hero" markdown>

```console
$ cat .github/workflows/ci.yml
jobs:
  ci:
    uses: nikolareljin/ci-helpers/.github/workflows/node.yml@production
    with:
      node_version: "22"
$ git push
lint · test · build · docker · e2e · scan      all green, no CI written
```

</div>

This directory contains detailed guidance for using and extending the reusable
workflows and composite actions in this repository.

Consumers pin workflows via the floating `@production` tag; see the repository [Releases](https://github.com/nikolareljin/ci-helpers/releases) for the current version (tracked in [`VERSION`](https://github.com/nikolareljin/ci-helpers/blob/main/VERSION)).

Start here:

- [Upgrading to 1.0](upgrading-to-1.0.md): what callers of the changed workflows must change, with before/after YAML.
- [Reusable workflows](workflows.md): CI, PR gate, deploy, scan, release, Tauri, WinGet, Docker multi-arch, Docker Hub and Artifactory image publishing, manifest versioning, and release-rc-pr.
- [Packaging and signing](packaging.md): DEB on a release, Launchpad PPA, macOS; one set of secret names.
- [Windows signing](windows-signing.md): certificates for pfx and Azure Artifact Signing, making the PFX, timestamping, turning pfx on.
- [Presets](presets.md) - stack-specific presets (Shell/Node/React/Python/PHP/Pimcore/Laravel/Django/WordPress/Go/Java/Gradle/Kotlin/Rust/C#/Godot/Unity/Docker/pnpm/Pages/Playwright/Cypress/Cloudflare).
- [Composite actions](actions.md) - semver compare, release tag guard, scan helpers, Pimcore and WordPress checks, macOS signing, Windows signing.
- [Examples](examples.md) — common usage patterns (monorepos, E2E servers, Docker + E2E).
- [About](about.md) — the rest of this author's public work.
- [Usage guide](usage.md) — consuming workflows and actions from other repos, plus automation for the `production` tag and branch.
- Local release safety hook: configure `git config core.hooksPath .githooks` to enable the tracked pre-commit guard that verifies `VERSION` matches `release/[v]X.Y.Z[-rcN]` or `release/[v]X.Y.Z[-rc.N]`.
- [Release RC PR workflow](RELEASE_RC_PR.md) — auto-opening PRs from release candidate branches; also a reusable `workflow_call` workflow for caller repos.
- [Apple App Store publishing](APPLE_FASTLANE_PUBLISH.md) — Fastlane + GitHub Actions guidance.
- [Google Play publishing](GOOGLE_PLAY_PUBLISH.md) — Fastlane + GitHub Actions guidance.
- [App platforms](distribute.md): Amazon Appstore, Facebook Instant Games, Meta Quest, Unity and LinkedIn, which can be published from CI and which need manual steps.
- [Security best practices](SECURITY.md) — CI secret handling.
