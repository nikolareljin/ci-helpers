# Reusable Workflows

This repo exposes reusable workflows via `workflow_call`. You consume them from
your own repo by referencing this repo path and a tag or commit SHA.

Related docs:

- [Presets](presets.md)
- [Composite actions](actions.md)
- [Examples](examples.md)

All workflows use Bash with `set -euo pipefail` for the commands you pass in.
All commands run inside `inputs.working_directory` (default `"."`).

### Runners on pull requests

Every `runner` input accepts any label, a self-hosted one included. On a
`pull_request` event the job runs the PR's code, so a self-hosted runner that
outlives the job keeps whatever that code left behind: caches, docker images
and volumes, files outside the workspace. The next job on that machine, a
release included, starts from that state. For workflows a pull request
triggers, pass a GitHub-hosted label (`ubuntu-*`, `macos-*`, `windows-*`) or
an ephemeral self-hosted runner, one that is destroyed after each job.

## ci.yml

Workflow: `.github/workflows/ci.yml`

Purpose: Run install, lint, test, build, optional Docker, and optional E2E commands.

Execution order:
1) Install
2) Lint
3) Test
4) Build
5) Docker
6) E2E
7) Extra

`install_command` runs first so a caller can override `lint_command` without
losing its dependencies. An install inside a lint default is dropped as soon
as a caller overrides that default.

Inputs:

- `runner` (string, default `ubuntu-latest`; with `php_version` set, `ubuntu-latest` runs on `ubuntu-24.04`, as the ondrej/php PPA has no 26.04 suite yet)
- `working_directory` (string, default `"."`)
- `fetch_depth` (number, default `0`)
- `submodules` (string, default `"false"`) — `false`, `true` or `recursive`, passed to `actions/checkout`. Any other value is **refused**: checkout reads anything that is not `true`/`recursive` as false, so a typo would otherwise check out no submodule and report success. **Public submodules only** — checkout authenticates with a header scoped to the calling repository, so one in a private repository fails with a 403. Note the engine already checks out with `fetch-depth: 0` and `fetch-tags: true`, so `recursive` against a large submodule tree can want more than the default `timeout_minutes`.
- `cache` (boolean, default `true`) — restore dependency caches through each `setup-*` action's own cache option. Which toolchains are enabled is **detected from the tree**, not assumed: `setup-node` and `setup-dotnet` fail the job when told to cache with no lockfile present, so a blanket "cache everything" would be a new class of red build. The mapping is `package-lock.json`/`npm-shrinkwrap.json` → npm, `yarn.lock` → yarn (npm wins when both are present, and the summary says so), `requirements*.txt` → pip, `go.sum`, `pom.xml` → maven, a root `*.gradle`/`*.gradle.kts` → gradle, `packages.lock.json` → NuGet. Each run writes one line per toolchain to the job summary saying what was cached and whether it hit.

  Not cached, deliberately: **poetry and pipenv**, because `setup-python` resolves their cache directories by running those binaries and the setup step runs *before* `install_command`, so neither is on PATH yet; **pnpm**, which must be on PATH before `setup-node` can probe its store (the `pnpm.yml` presets put it there with corepack and do not call this engine); and **Rust and PHP**, whose setup steps have no cache option here (the Tauri CI workflows cache the cargo registry with `actions/cache/restore` and `actions/cache/save`). **Flutter and Godot** cache the downloaded release archive only, never the extracted SDK or editor: `actions/cache/restore` before the setup step (the Flutter key carries OS, channel, version, architecture and the archive's expected sha256; the Godot key carries OS, architecture, version, the .NET flag and a hash of the library's `toolchain-pins.env`), and `actions/cache/save` directly after it, before any step runs the caller's code, so an entry holds what the setup step verified and nothing a later step wrote. On every run the script checks the archive's sha256 against the pin or the manifest, deletes and downloads it again on a mismatch, and extracts it fresh; a cache entry written by another job cannot put a different SDK on PATH. `tests/toolchain_cache_save_test.sh` holds the step order.

  One caveat worth knowing before enabling it on a matrix: `setup-java`'s cache key does not carry the JDK version, so a `java_version` matrix over one `pom.xml` shares a single cache. Pass `cache: false` if that matters.
- `node_version` (string, default `""`)
- `java_version` (string, default `""`)
- `dotnet_version` (string, default `""`)
- `python_version` (string, default `""`)
- `go_version` (string, default `""`: no Go; `go.mod` reads `<working_directory>/go.mod`)
- `flutter_version` (string, default `""`; an exact release such as `3.47.9`, or `3.47` / `3.47.x` for the newest of that line)
- `flutter_channel` (string, default `""`; `stable`, `beta` or `dev`. Set it alone to install Flutter on that channel without a version: on `stable` that is the release pinned in the library's `toolchain-pins.env`, on `beta` or `dev` the newest release of the channel. `master` and `main` are refused, they are git clones with no release digest)

  Flutter comes from the official release archive through `scripts/setup_flutter.sh`, which the job checks out from this library at the workflow's own commit; no third-party action. The release is chosen from `releases_<os>.json` as `subosito/flutter-action` chose it (channel, the runner's architecture, exact version or `X.Y` prefix, newest first), the archive is checked against the manifest's sha256 before it is extracted, and the pinned default must also match the pin in `toolchain-pins.env`. `FLUTTER_ROOT` and `PUB_CACHE` are exported; `flutter`, `dart` and the pub cache's `bin` go on PATH. The manifest and the archive come from `storage.googleapis.com` only: a `FLUTTER_STORAGE_BASE_URL` naming another host refuses, no redirect is followed, the manifest is capped at 8 MiB, and an archive path other than `<channel>/<os>/flutter_<name>.zip` or `.tar.xz` refuses.
- `php_version` (string, default `""`)
- `rust_toolchain` (string, default `""`)
- `rust_components` (string, default `""`)
- `godot_version` (string, default `""`; a full three-part version — `4.3.0`, never `4.3`, which is refused with the fix before any download; `4.4.0-beta1` for a pre-release)

  Godot comes from the official release archive on `github.com/godotengine/godot-builds` through `scripts/setup_godot.sh`, from the same library checkout; no third-party action. Only a release whose sha256 is pinned in the library's `toolchain-pins.env` installs (`4.3.0` and `4.7.2`, both variants, on Linux x86_64, macOS and Windows x64), checked before the archive is extracted; any other release fails naming the pinned ones. The editor is linked as `godot` under `~/bin`, which goes on PATH, and `GODOT` and `GODOT4` name it, as the action set them; on Windows `godot.exe` is the editor and `GODOT` names `godot_console.exe`, the release's console wrapper, since the editor prints nothing to a console. No export templates are installed (no caller had them).
- `godot_use_dotnet` (boolean, default `false`; Godot's .NET build, for a C# project)
- `install_command` (string, default `""`)
- `lint_command` (string, default `""`)
- `test_command` (string, default `""`)
- `build_command` (string, default `""`)
- `docker_command` (string, default `""`)
- `e2e_command` (string, default `""`)
- `extra_command` (string, default `""`)
- `extra_env` (string, default `""`) — extra environment for the command steps, one `KEY=VALUE` per line. Written to `$GITHUB_ENV` without the shell re-quoting the value, so a credential containing quotes survives intact; a line that is not `KEY=VALUE` fails the step with the value redacted.
- `db_image` (string, default `""`) - optional database image. When set, the container is started with `docker run` before the command steps, because a `services:` block cannot be made conditional inside a reusable job. Prefer the digest form `postgres:16@sha256:<digest>`: a bare tag is re-resolved on every run.
- `db_env` (string, default `""`) — container environment, one `KEY=VALUE` per line. A bare key is refused: `docker run -e KEY` would copy that variable off the runner and into the container.
- `db_ports` (string, default `""`) — one published port mapping per line.
- `db_health_cmd` (string, default `""`) — readiness probe, run **inside** the container, so it must address a local socket or port rather than a host URL.
- `db_wait_seconds` (number, default `60`) — how long to wait for that probe before failing and printing the container's last 50 log lines.
- `timeout_minutes` (number, default `20`) — job timeout. Without one, a hung job bills until GitHub's six-hour cap.

This workflow declares a `concurrency` group keyed on the caller workflow, the
**working directory**, the runner and toolchain version inputs, and the ref,
with `cancel-in-progress: true`, so a superseding push cancels the run it
replaces.

The working directory is in the key because a caller may invoke this workflow
from several jobs at once — backend and frontend, or one job per module. Those
jobs share `github.workflow` and `github.ref`. Keyed on those alone they
would share one group, and `cancel-in-progress` would cancel whichever started
first. The cancelled job reports `cancelled` after 0 seconds with no steps,
which reads as an infrastructure hiccup rather than lost coverage.

The runner and the toolchain versions (`node_version`, `java_version`,
`dotnet_version`, `python_version`, `go_version`, `flutter_version` with
`flutter_channel`, `php_version`, `rust_toolchain`, `godot_version`) are in the default key for
the same reason: a matrix over versions or runners reaches this workflow with a
single working directory, and its legs would cancel each other too.

- `concurrency_key` (string, default `""`) — replaces the working directory,
  runner and toolchain versions in that key. Set it when two concurrent calls
  still share all of those, such as matrix legs over something else. Leave it
  empty otherwise. A caller that sets it gets exactly that group.

Example (Flutter mobile CI):

```yaml
jobs:
  ci:
    uses: nikolareljin/ci-helpers/.github/workflows/ci.yml@production
    with:
      flutter_version: "3.38.7"
      java_version: "17"
      working_directory: "mobile"
      lint_command: "dart format --output=none --set-exit-if-changed lib test && flutter analyze"
      test_command: "flutter test"
      build_command: "flutter build apk --debug"
```

Example (Node + E2E with Playwright):

```yaml
jobs:
  ci:
    uses: nikolareljin/ci-helpers/.github/workflows/ci.yml@production
    with:
      node_version: "22"
      lint_command: "yarn lint"
      test_command: "yarn test"
      build_command: "yarn build"
      e2e_command: "npx start-server-and-test 'yarn dev' http://localhost:3000 'npx playwright test'"
```

Example (Docker build + E2E):

```yaml
jobs:
  ci:
    uses: nikolareljin/ci-helpers/.github/workflows/ci.yml@production
    with:
      node_version: "22"
      docker_command: "docker build -t myapp:ci ."
      e2e_command: "npx start-server-and-test 'yarn dev' http://localhost:3000 'npx cypress run'"
```

## matrix-ci.yml

Runs one language preset (`node.yml`, `python.yml`, `go.yml` or `java.yml`)
once per version, as parallel matrix legs. Each leg is a full run of the preset
with that version.

```yaml
jobs:
  matrix:
    uses: nikolareljin/ci-helpers/.github/workflows/matrix-ci.yml@production
    with:
      language: python
      versions: '["3.12", "3.13", "3.14"]'
```

Leave `versions` empty to test every release line that is not end-of-life
upstream. The lists live in `toolchain-pins.env` (`MATRIX_NODE_VERSIONS`,
`MATRIX_PYTHON_VERSIONS`, `MATRIX_GO_VERSIONS`, `MATRIX_JAVA_VERSIONS`), with
their sources, and the workflow carries a copy that a test keeps equal:

| Language | Default versions | Source |
|---|---|---|
| Node.js | 22, 24, 26 | https://endoflife.date/nodejs |
| Python | 3.11, 3.12, 3.13, 3.14, 3.15 | https://endoflife.date/python |
| Go | 1.26, 1.27 | https://endoflife.date/go |
| Java (Temurin) | 17, 21, 25 | https://endoflife.date/eclipse-temurin |

Java defaults to the LTS lines from 17 up, 17 being `java.yml`'s own default.
Java 8 and 11 are still supported upstream and 27 is a six-month feature
release; list them in `versions` to test them.

Inputs:

- `language` (string, required): `node`, `python`, `go` or `java`. Anything else fails the `resolve` job.
- `versions` (string, default `""`): a JSON array of version strings. Each entry is 1 to 3 dot-separated numbers of up to 4 ASCII digits (`22`, `3.13`, `1.27.5`), at most 16 entries, no duplicates. Anything else, including `go.mod` and `lts/*`, fails the `resolve` job before a leg starts.
- `fail_fast` (boolean, default `false`): cancel the other legs when one fails.
- `runner` (string, default `ubuntu-latest`)
- `working_directory` (string, default `.`)
- `concurrency_key` (string, default `""`): each leg gets `<key>-<language><version>`, so legs never share a group and never cancel each other. Empty: the preset's default group, which already carries the version.
- `install_command`, `lint_command`, `test_command`, `build_command`, `extra_command` (string, default `""`): empty runs the preset's own default for that stage. Pass `":"` to skip a stage.
- `timeout_minutes` (number, default `20`): per leg.
- `fetch_depth` (number, default `0`), `submodules` (string, default `false`), `cache` (boolean, default `true`): forwarded to every leg, as in `ci.yml`.

Outputs:

- `versions`: the JSON array the matrix ran, compact (`["1.26","1.27"]`).

The called presets upload no artifacts, so legs cannot collide on an artifact
name. `run_audit`, `e2e_command`, `docker_command` and Go's `modules` are not
forwarded, as they do not depend on the version; call the preset directly for
those.

GitHub loads every reusable workflow a workflow file calls before the first job
starts, a copy per call, skipped jobs included. One `matrix-ci.yml` call loads
all five preset jobs with the workflows they call, whichever `language` runs.
A file that loads too much ends in `startup_failure` with no job; the run page
says "Maximum object size exceeded". Keep at most four `matrix-ci.yml` calls
in one workflow file and put further calls in a second file.

## pr-gate.yml

Workflow: `.github/workflows/pr-gate.yml`

Purpose: Run a PR gate that can include release tag checks plus CI steps.

Execution order:
1) Release tag check (optional)
2) Lint
3) Test
4) Build
5) Docker
6) E2E
7) Extra

Inputs:

- The `ci.yml` inputs, with the same defaults, except the database and
  environment inputs (`db_image`, `db_env`, `db_ports`, `db_health_cmd`,
  `db_wait_seconds`, `extra_env`), which it does not take: `runner`,
  `working_directory`, `concurrency_key`, `fetch_depth`, `submodules`, `cache`,
  `node_version`, `java_version`, `dotnet_version`, `python_version`,
  `go_version`, `flutter_version`, `flutter_channel`, `php_version`,
  `rust_toolchain`, `rust_components`, `godot_version`, `godot_use_dotnet`,
  `install_command`, `lint_command`, `test_command`, `build_command`,
  `docker_command`, `e2e_command`, `extra_command`
- `check_release_tag` (boolean, default `false`)
- `release_branch` (string, default `""`)
- `timeout_minutes` (number, default `20`) — job timeout.

This workflow uses a concurrency group keyed on the caller workflow, the
working directory, and the ref, with `cancel-in-progress: true`. It accepts
`concurrency_key` to override the directory component; see the `ci.yml` section
above for when that is needed.

Example (PR gate with release tag check + E2E):

```yaml
jobs:
  gate:
    uses: nikolareljin/ci-helpers/.github/workflows/pr-gate.yml@production
    with:
      node_version: "22"
      lint_command: "yarn lint"
      test_command: "yarn test"
      e2e_command: "npx start-server-and-test 'yarn dev' http://localhost:3000 'npx cypress run'"
      check_release_tag: true
      release_branch: ${{ github.head_ref }}
```

## deploy.yml

Workflow: `.github/workflows/deploy.yml`

Purpose: Run a deployment command with optional runtime setup.

Inputs:

- `runner` (string, default `ubuntu-latest`; with `php_version` set, `ubuntu-latest` runs on `ubuntu-24.04`, as the ondrej/php PPA has no 26.04 suite yet)
- `working_directory` (string, default `"."`)
- `fetch_depth` (number, default `0`)
- `node_version` (string, default `""`)
- `java_version` (string, default `""`)
- `dotnet_version` (string, default `""`)
- `python_version` (string, default `""`)
- `go_version` (string, default `""`: no Go; `go.mod` reads `<working_directory>/go.mod`)
- `php_version` (string, default `""`)
- `deploy_command` (string, required)
- `require_approval` (boolean, default `false`)
- `environment` (string, default `""`)

Secrets:

- `environment_read_token` (optional; passed to approval-gate.yml)

With `require_approval: true`, the `approval` job calls [approval-gate.yml](#approval-gateyml) for `environment`, and the deploy job runs only after it succeeds: an empty name, a missing Environment and one with no required reviewers are refused before the wait. The gate holds no permissions, so callers grant nothing new. In a private repository, pass `environment_read_token` (see approval-gate.yml).

The job token is `contents: read` and the checkout keeps no credentials, so a `deploy_command` that pushes to a branch must bring its own credentials (a deploy key or token passed as a secret).

Example:

```yaml
jobs:
  deploy:
    uses: nikolareljin/ci-helpers/.github/workflows/deploy.yml@production
    with:
      node_version: "22"
      deploy_command: "./scripts/deploy.sh"
```

## approval-gate.yml

Workflow: `.github/workflows/approval-gate.yml`

Purpose: Hold a run until a required reviewer of a GitHub Environment approves it.

Inputs:

- `environment` (string, required)
- `allow_unprotected` (boolean, default `false`)

Secrets:

- `environment_read_token` (optional): a token that can read the repository's Environments (fine-grained, Actions: read). Needed in a private repository only; empty uses the job token.

`check` (no permissions) reads the Environment over the REST API and refuses an empty name, a name with no Environment, an Environment with no required reviewers, one whose only reviewer is the user who started the run while self-review is allowed, an API answer for a different name (the API trims spaces: `production ` reads `production`), and any read that fails, unless `allow_unprotected` is true. Self-review allowed and administrator bypass on are warnings. A public repository's Environments are readable by any token, so callers grant no permission. In a private repository a job token with no permissions may not read them; the gate then refuses, and `environment_read_token` is the fix. `approve` (no permissions) names the Environment; GitHub holds it until a reviewer approves, and fails it on a rejection. `check` installs the library's publication guard first, since `environment_read_token` is a token its permissions do not bound: it checks out `scripts/` and `vendor/script-helpers` of this library, nothing of the caller's. The workflow runs nothing else.

There is no timeout input. A job-level `timeout-minutes` applies once the job runs, after approval, and GitHub holds a run waiting on approval for up to 30 days before it is cancelled. To end the wait sooner, a reviewer rejects the run or someone with write access cancels it. An Environment wait timer (1 to 43,200 minutes) delays a run; it does not reject one.

Setup, once per repository:

1. Settings, Environments, New environment, name it (for example `production`).
2. Under Deployment protection rules, select Required reviewers and add up to six people or teams. Select Prevent self-review so the person who started the run cannot approve it, and clear Allow administrators to bypass configured protection rules.
3. Optionally, under Deployment branches and tags, limit the Environment to `main` or to release tags.

Required reviewers work in public repositories on every plan. In a private or internal repository they need GitHub Enterprise: on Free, Pro and Team they are available for public repositories only (see https://docs.github.com/en/actions/reference/workflows-and-actions/deployments-and-environments).

Example:

```yaml
jobs:
  approval:
    uses: nikolareljin/ci-helpers/.github/workflows/approval-gate.yml@production
    with:
      environment: production
  deploy:
    needs: approval
    uses: nikolareljin/ci-helpers/.github/workflows/deploy.yml@production
    with:
      deploy_command: "./scripts/deploy.sh"
```

## cloudflare-deploy.yml

Workflow: `.github/workflows/cloudflare-deploy.yml`

Purpose: Deploy to Cloudflare with wrangler, behind a kill switch and a GitHub Environment.

**Disabled by default.** Nothing deploys until the kill switch reads the string `true` — either the `enabled` input, or the repository variable `CLOUDFLARE_DEPLOY_ENABLED` when that input is empty. While it is off, a `disabled-notice` job writes a job summary explaining how to arm it, so a switched-off repository does not look like a broken workflow.

Two jobs do the work. `build` (`contents: read`, no Cloudflare secret, no Environment) checks out the caller, runs `install_command` and `build_command`, bundles the Worker with the library's pinned wrangler (`wrangler deploy --dry-run --outdir`) or takes the Pages directory, and uploads the result with a sha256 manifest. `deploy` holds the token and the Environment, checks out nothing of the caller's, checks every file against the manifest, and runs the pinned wrangler (`WRANGLER_VERSION` in `toolchain-pins.env`, installed with `npm ci --ignore-scripts` from `scripts/wrangler/package-lock.json`) with arguments built from checked inputs only (`scripts/cloudflare_wrangler.py`). The Workers lane deploys the bundle with `--no-bundle` and a checked copy of the config: `build` is dropped (the build job ran it), and every key must be on an allowlist of wrangler keys that name data (`ALLOWED_KEYS` in `scripts/cloudflare_wrangler.py`; `unsafe` may hold only `bindings` and `metadata`). `containers`, `site`, `wasm_modules`, `text_blobs`, `data_blobs`, `base_dir`, `tsconfig`, `alias`, `python_modules`, `rules`, `find_additional_modules` (the deploy uploads the single-file bundle), any key not on the list, an assets directory outside the artifact, any `.env` or `.dev.vars` file and a source map comment naming a file outside the bundle are refused. A TOML config needs Python 3.11 or later on `deploy_runner`. `build_command` sees repository variables only, not the Environment's.

**The caller must use `secrets: inherit`** when the token lives on an Environment. A job that calls a reusable workflow cannot declare `environment:`, and `on.workflow_call` has no `environment` keyword, so an environment-scoped secret cannot be passed explicitly. It is resolved by the `environment:` declared on this workflow's deploy job, and `secrets: inherit` is what makes that possible. An explicit `secrets:` block still works for a repository-level secret.

Inputs:
- `command` (string, default `deploy`) — one of `deploy`, `versions upload`, `pages deploy`; checked against that allowlist before wrangler runs
- `environment` (string, default `""`) — required, except on a bare-SemVer tag push
- `wrangler_env` (string, default `""`) — overrides the wrangler `--env` name; the literal `none` omits `--env` entirely
- `ref` (string, default `""`)
- `production_environment` (string, default `production`)
- `enabled` (string, default `""`) — the kill switch
- `runner` (string, default `ubuntu-latest`) runs `resolve` and `build`; `deploy_runner` (string, default `ubuntu-latest`) runs `deploy` and needs `/usr/bin/python3` 3.11 or later
- `timeout_minutes` (number, default `30`), `fetch_depth` (number, default `1`), `working_directory` (string, default `"."`)
- `node_version` (string, default `""`), `package_manager` (string, default `npm`), `install_command` (string, default `""`), `build_command` (string, default `""`)
- `config_path` (string, default `""`), `config_glob` (string, default `""`) - Workers lane only; empty uses `wrangler.json`, `wrangler.jsonc` or `wrangler.toml` in `working_directory`
- `version` (string, default `""`), `version_file` (string, default `VERSION`), `version_suffix` (string, default `sha7`), `version_var` (string, default `VERSION`)
- `deploy_args` (string, default `""`) - checked word by word. Pages lane: the directory to upload first, then `--project-name`, `--branch`, `--commit-hash`, `--commit-dirty`, `--skip-caching`. Workers lane: `--name`, `--compatibility-date`, `--compatibility-flag(s)`, `--keep-vars`, `--dispatch-namespace`, `--tag`, `--message`. Any other word fails the run.
- `wrangler_version` (string, default `""`) - empty or the pinned version; any other value fails the run
- `deploy_command`, `wrangler_command` (string, default `""`) - removed. Setting either fails the `resolve` job with an error naming the replacement: `build_command` for the build, `command` and `deploy_args` for the wrangler call.
- `base_url` (string, default `""`), `smoke_path` (string, default `/health`), `smoke_version_path` (string, default `""`), `smoke_version_field` (string, default `version`)
- `concurrency_key` (string, default `""`)

Secrets:
- `CLOUDFLARE_API_TOKEN` (optional) — Account > Workers Scripts > Edit for the Workers lane; Account > Cloudflare Pages > Edit for the Pages lane. Declared optional so a disabled run does not require one; a run that reaches the deploy step without it fails at an explicit preflight.
- `CLOUDFLARE_ACCOUNT_ID` (optional) — only if you would rather not keep the account id in a variable.

Outputs: `deployed`, `environment`, `version`, `url`.

### Two rules worth stating once

**A job output is a string.** `deployed` is `"true"`, `"false"`, or **empty** — empty when the kill switch is off, because the deploy job is skipped and a skipped job has no outputs. `if: needs.deploy.outputs.deployed` is truthy for `"false"` too, since every non-empty string is. Compare it as `== 'true'`, and use `!= 'true'` for "did not deploy" — `== 'false'` misses the disabled case. This workflow avoids the trap internally by having its `resolve` job emit an enum (`deploy` / `disabled`) rather than a boolean, so no output value can be a fake boolean.

**An empty account id is not an error to wrangler.** It resolves the account from the token instead, which is correct for a token scoped to one account and a coin toss otherwise — so a deploy that lands on the wrong account looks exactly like one that worked. The account id is read from `vars` first and `secrets` second, and a preflight step fails loudly when both are empty.

The concurrency group is `ci-helpers-cloudflare-deploy-<environment>`. Do not name your own group the same thing: a caller's group is evaluated alongside the called workflow's, and a shared name leaves the deploy job queued behind the run that started it, permanently.

Example:

```yaml
jobs:
  deploy:
    uses: nikolareljin/ci-helpers/.github/workflows/cloudflare-deploy.yml@production
    secrets: inherit
    permissions:
      contents: read
    with:
      enabled: ${{ vars.CLOUDFLARE_DEPLOY_ENABLED }}
      environment: staging
      node_version: "22"
      build_command: "npm run build"
      config_glob: "dist/*/wrangler.json"
      smoke_version_path: /api/status
```

## cloudflare-build.yml

Workflow: `.github/workflows/cloudflare-build.yml`

Purpose: Build a Worker and validate it with `wrangler deploy --dry-run`, deploying nothing.

It declares **no secrets** and no write scope, so a caller that checks its Worker on pull requests never writes `secrets: inherit` and no deploy credential is in scope while build code runs. That is the reason it is a separate file: GitHub validates a called workflow's declared permissions and secrets at run start, before any job-level `if:`.

What the dry run proves: the configuration is valid and the Worker bundles. What it does **not** prove: bindings, routes, or that the token can reach the account — none of that is reachable without calling the API. A green build means "this would compile", not "this would deploy".

Inputs: `runner`, `timeout_minutes`, `fetch_depth`, `working_directory`, `node_version`, `package_manager`, `install_command`, `build_command`, `config_path`, `config_glob`, `version_file`, `version_suffix`, `wrangler_version` (empty or the pinned version), `dry_run` (boolean, default `true`). `wrangler_command` is removed: setting it fails the run. The dry run uses the same pinned wrangler as `cloudflare-deploy.yml`.

Outputs: `version`, `config_path`.

Example:

```yaml
jobs:
  build:
    if: ${{ github.event_name == 'pull_request' }}
    uses: nikolareljin/ci-helpers/.github/workflows/cloudflare-build.yml@production
    permissions:
      contents: read
    with:
      node_version: "22"
      build_command: "npm run build"
      config_glob: "dist/*/wrangler.json"
```

## fly-deploy.yml

Workflow: `.github/workflows/fly-deploy.yml`

Purpose: Deploy an app to [Fly.io](https://fly.io) with `flyctl deploy`. The
runner packs the app directory; Fly.io builds the image from the Dockerfile
on its own builder (`--remote-only`), or rolls out a prebuilt `image`. No
Docker runs on the runner.

The app must exist, and the app directory must hold its config file: run
`fly launch` once and commit `fly.toml`.

Two jobs:

| Job | Holds | Does |
|---|---|---|
| `build` | `contents: read`, no secret | Checks out the caller, records the sha256 of the config file, sets up the named toolchains, runs `build_command`, packs `working_directory` without `payload_excludes` as one tarball with a sha256 manifest |
| `deploy` | `contents: read`, the token in one step | Checks out nothing of the caller's. Installs the pinned flyctl, checks the tarball against the manifest, unpacks it with `scripts/safe_untar.py`, checks the settings, the config file and that flyctl starts, then runs `scripts/fly_deploy.sh` |

Inputs:

- `runner` (string, default `ubuntu-latest`) - the `build` job. It needs `rsync` and `tar`; a missing one fails with its name
- `deploy_runner` (string, default `ubuntu-latest`) - the `deploy` job, which holds the token. Linux or macOS, x86_64 or arm64, with `curl`, `tar` and a `/usr/bin/python3` that is 3.11 or later (the macOS system Python is older); any other platform fails before a download
- `working_directory` (string, default `"."`) - the app directory: the config file and, without `image`, the Dockerfile. All of it is the build context
- `fetch_depth` (number, default `1`), `submodules` (string, default `"false"`)
- `node_version`, `python_version`, `go_version` (string, default `""`) - toolchains for `build_command`; empty sets none up. `go_version: go.mod` reads `<working_directory>/go.mod`
- `build_command` (string, default `""`) - runs in `working_directory` before the files are packed, for files the Dockerfile copies and the repository does not hold; empty sends the tree as checked out
- `app` (string, required) - the Fly.io app: lower-case letters, digits and `-`
- `config` (string, default `fly.toml`) - the config file, relative to `working_directory`: a `.toml` file that is in the commit
- `image` (string, default `""`) - a prebuilt image to roll out (`--image`), such as `registry.fly.io/my-app:v1`; empty builds the payload on Fly.io
- `strategy` (string, default `""`) - `rolling`, `immediate`, `canary` or `bluegreen`; empty uses the `[deploy]` strategy of the config file
- `payload_excludes` (string, default `.git`) - comma-separated rsync exclude patterns. A match is not packed, so it is not in the build context; `.dockerignore` still applies on top
- `dry_run` (boolean, default `false`) - build, pack, install flyctl and check; the step with the secret is skipped and Fly.io is not contacted
- `environment` (string, default `""`) - a GitHub Environment for the `deploy` job; not used by a dry run
- `concurrency_key` (string, default `""`) - deploys of one `app` run one at a time and are never cancelled; a key replaces the app in the group name
- `timeout_minutes` (number, default `30`) - applied to each job

Secret, needed only by a run that deploys. Pass it by name, never with
`secrets: inherit`:

- `fly_api_token` - a token that may deploy the app. An empty value fails the job before `flyctl deploy` starts

Outputs: `deployed` (`true` when this run ran `flyctl deploy` and it passed),
`files` (the number of files in the payload).

### The token

flyctl has no GitHub OIDC login, so the deploy needs a stored token. Create
one that can deploy this app and nothing else:

```bash
fly tokens create deploy --app my-app
```

Store the output as a secret of a GitHub Environment limited to the branch
that deploys, and name that Environment in `environment`. flyctl reads the
token from `FLY_API_TOKEN` in its environment: it is never a command-line
argument, never printed, and never written to a file by this workflow.
flyctl runs with a private `HOME` that is removed when the step ends, with
its update check and its metrics off.

### flyctl is pinned

`scripts/install_flyctl.sh` downloads the release named by `FLYCTL_VERSION`
in `toolchain-pins.env` from the flyctl GitHub releases and checks the
archive against the sha256 pinned beside it before the binary is unpacked.
No action, no install script and no checksums file is fetched. The check
step then requires `flyctl version` to report that version. A dry run does
both.

### The config file is checked

flyctl reads the config on the runner with the token in its environment, and
a config can name local files that flyctl uploads to the app. Two checks keep
a file of the runner's out of a deploy:

- The `build` job records the sha256 of the config before `build_command`
  runs and refuses to pack a config that differs. What is deployed is the
  config in the commit; `build_command` cannot write it.
- Before flyctl starts, in a dry run too, `scripts/fly_config_check.py`
  parses the config as TOML and reads every key in every section:

| Key | Rule |
|---|---|
| `dockerfile`, `ignorefile`, `local_path` | A relative path with no `..` that resolves inside the app directory, symlinks followed. An http(s) URL is refused: flyctl would download it at deploy time |
| `guest_path` | Absolute with no `..` (a path in the image), or relative under the rule above (`[[statics]]` reads it on the runner) |
| `machine_config`, `compose` | Refused, whatever the value: each names further files that are not read here |
| `path`, `url_prefix`, `destination`, `index_document` | Not a runner file; not checked |
| Any other key ending in `file`, `path`, `dir`, `directory`, `src`, `config` or `compose` | Refused as unknown: the list of keys that may name a file is closed |

Keys are matched without regard to case. A key that is not ASCII letters,
digits, `_` and `-` is refused. A flat `[env]`, `args`, `metadata`, `labels`,
`headers` or `[processes]` table holds the caller's own names
(`FILE = "/etc/app.conf"`) and is not read. The names of the tables under
`[checks]` are the caller's too; the tables themselves are read.

A config in a subdirectory (`config: deploy/staging.toml`) names its
Dockerfile without `..`.

### What the deploy refuses

| Refused | Why |
|---|---|
| An app directory without the `config` file, or a `config` that is absolute, a symlink, not a `.toml` file, not valid TOML, or holds `.` or `..` | flyctl deploys an existing app from its config file, and only a TOML config is checked |
| A config that `build_command` changed | The deployed config is the one in the commit |
| A config that names a local file by an absolute path, with `..`, or through a symlink out of the app directory | flyctl would upload a file of the runner's |
| A config with `machine_config` or `[build.compose]`, or with an unknown key named like a path | What they name is not checked |
| An `app` that is not lower-case letters, digits and `-`, an `image` with a space or a leading `-`, a `strategy` outside the four | Each becomes one flyctl argument |
| A symlink that is absolute or holds `..`, a device, a fifo, a socket, a file name with a control character or a backslash | Leave it out with `payload_excludes` |
| A payload over 8 GiB or 500000 entries | The limits of `scripts/safe_untar.py` |
| A question from flyctl | `--yes` is never passed: a deploy that would replace a Machine with a volume stops |

A refused setting fails the `deploy` job in a dry run too, in the step
before the one that reads the secret.

Example (deploy on a push to `main`):

```yaml
name: Deploy
on:
  push:
    branches: [ main ]

jobs:
  deploy:
    uses: nikolareljin/ci-helpers/.github/workflows/fly-deploy.yml@production
    with:
      app: my-app
      environment: production
    secrets:
      fly_api_token: ${{ secrets.FLY_API_TOKEN }}
```

Example (an app in a subdirectory, built assets, a blue-green rollout):

```yaml
jobs:
  deploy:
    uses: nikolareljin/ci-helpers/.github/workflows/fly-deploy.yml@production
    with:
      working_directory: services/api
      node_version: "22"
      build_command: npm ci && npm run build
      payload_excludes: ".git,node_modules"
      app: my-api
      config: fly.production.toml
      strategy: bluegreen
      environment: production
    secrets:
      fly_api_token: ${{ secrets.FLY_API_TOKEN }}
```

A pull request can call the same job with `dry_run: true` and no secret: it
builds, packs, installs flyctl and checks, and sends nothing.

## vercel-deploy.yml

Workflow: `.github/workflows/vercel-deploy.yml`

Purpose: Deploy a project to [Vercel](https://vercel.com) with
`vercel deploy --prebuilt`. The runner builds the Build Output API directory
(`.vercel/output`) with no token, and the deploy uploads it. Vercel builds
nothing, so the caller's code runs neither on Vercel's builder nor on the
runner with the token.

The project must exist on Vercel.

Two jobs:

| Job | Holds | Does |
|---|---|---|
| `build` | `contents: read`, no secret | Checks out the caller, sets up the named toolchains, runs `build_command`, runs `vercel build` with the pinned CLI (`vercel_build`), packs `working_directory` without `payload_excludes` as one tarball with a sha256 manifest |
| `deploy` | `contents: read`, the token in one step | Checks out nothing of the caller's. Installs the pinned CLI, checks the tarball against the manifest, unpacks it with `scripts/safe_untar.py`, checks the settings, the payload and that the CLI starts, then runs `scripts/vercel_deploy.sh` |

Inputs:

- `runner` (string, default `ubuntu-latest`) - the `build` job. Linux (glibc) or macOS, x64 or arm64, with `rsync`, `tar`, `curl` and `python3`; a missing one fails with its name
- `deploy_runner` (string, default `ubuntu-latest`) - the `deploy` job, which holds the token. Linux (glibc) or macOS, x64 or arm64, with `curl`, `tar` and a `/usr/bin/python3` that is 3.8 or later; any other platform fails before a download
- `working_directory` (string, default `"."`) - the project directory: `vercel.json` is here and the build leaves `.vercel/output` here
- `fetch_depth` (number, default `1`), `submodules` (string, default `"false"`)
- `node_version`, `python_version`, `go_version` (string, default `""`) - toolchains for the build; empty sets none up. `go_version: go.mod` reads `<working_directory>/go.mod`
- `build_command` (string, default `""`) - runs in `working_directory` before `vercel build`. With `vercel_build: false` it must leave `.vercel/output` itself
- `vercel_build` (boolean, default `true`) - run `vercel build` with the pinned CLI after `build_command`, with `--prod` when `production` is true
- `project_id` (string, required) - the Project ID from the project's settings on Vercel: letters, digits and `_`
- `org_id` (string, required) - the Team ID that owns the project, or the user ID of a personal account
- `production` (boolean, default `true`) - `true` deploys to the production target (`--prod`); `false` makes a preview deployment
- `payload_excludes` (string, default `.git,node_modules`) - comma-separated rsync exclude patterns; a match is not packed. `.vercel/output`, and every file a function maps with `filePathMap`, are packed whatever this says
- `dry_run` (boolean, default `false`) - build, pack, install the CLI and check; the step with the secret is skipped and Vercel is not contacted
- `environment` (string, default `""`) - a GitHub Environment for the `deploy` job; not used by a dry run
- `concurrency_key` (string, default `""`) - deploys of one `project_id` run one at a time and are never cancelled; a key replaces the project in the group name
- `timeout_minutes` (number, default `30`) - applied to each job

Secret, needed only by a run that deploys. Pass it by name, never with
`secrets: inherit`:

- `vercel_token` - an access token that may deploy the project. An empty value fails the job before `vercel deploy` starts

Outputs: `deployed` (`true` when this run ran `vercel deploy` and it passed),
`files` (the number of files in the payload), `url` (the deployment URL the
CLI printed; empty when nothing was deployed).

`project_id` and `org_id` are identifiers, not credentials. A reusable
workflow cannot read `secrets` in `with:`, so keep them in repository or
Environment variables (`vars`).

### The build has no token

The `build` job pulls nothing from Vercel: no project settings and no
environment variables (`vercel pull` needs the token). `vercel build` runs
beside a `.vercel/project.json` that names the project and holds no
settings, so the framework, the build command and the output directory come
from `vercel.json` and from what the CLI detects in the tree. It runs with
the step's `PATH` (the toolchains) and a clean environment.

A build that needs the project's settings or its environment variables
makes `.vercel/output` itself:

- commit a `.vercel/project.json` with the `settings` it needs, or
- build in `build_command` with `vercel_build: false` and write the
  [Build Output API](https://vercel.com/docs/build-output-api) directory.

The output is built for one target. A `production: false` deploy of an
output built with `--prod` is refused, and the reverse.

### The token

The Vercel CLI has no GitHub OIDC login, so the deploy needs a stored token.
Create one under Account Settings, Tokens, scoped to the team that owns the
project, with an expiry. Store it as a secret of a GitHub Environment
limited to the branch that deploys, and name that Environment in
`environment`. The CLI reads the token from `VERCEL_TOKEN` in its
environment: it is never a command-line argument, never printed, and never
written to a file by this workflow. The CLI runs with a private `HOME` and
global config directory that are removed when the step ends, with its
telemetry and its update check off.

### The CLI is pinned

The Vercel CLI is one native binary per platform, published on npm as
`@vercel/vc-native-<os>-<arch>`. `scripts/install_vercel.sh`
downloads the tarball of the version named by `VERCEL_CLI_VERSION` in
`toolchain-pins.env` from `registry.npmjs.org` and checks it against the
sha256 pinned beside it before the binary is unpacked. No `npm`, no `npx`,
no Node and no action is involved, and the `vercel` launcher package, which
downloads a binary when it finds none, is not installed. The check step
then requires `vercel --version` to report that version. A dry run does
both.

### What the CLI is not allowed to do

`vercel deploy --prebuilt` reads the deploy directory on the runner with the
token in its environment. The pinned CLI, started plainly against a stand-in
for the API, does each of these. Each is closed:

| The CLI would | Closed by |
|---|---|
| Bundle and run a `vercel.ts` (or `.js`, `.mjs`, ...) it finds, after loading `.env` | It always gets `--local-config`: the payload's `vercel.json`, else the `.vercel/vercel.json` that `vercel build` compiled, else an empty config |
| Start `git` for commit metadata, which runs what a repository's config names (`core.fsmonitor`) | Its `PATH` is one empty directory, and a `.git` at the root is never packed |
| Upload a file a function's `filePathMap` or the config's `bulkRedirectsPath` names, content included, when the path leaves the directory through a symlink | No symlink that is absolute or holds `..` is packed or unpacked, and `scripts/vercel_output_check.py` requires each named path to be relative with no `..` |
| Deploy to the project a `.vercel/project.json` or `repo.json` names | Of `.vercel`, only `output`, `routes.json` and `vercel.json` are packed; the project is `project_id` and `org_id` |
| Fill an `env` name that has no value from its own environment | `env` and `build.env` must be objects of strings |
| Read settings from `VERCEL_*`, `NODE_OPTIONS` or any other variable of the step | It starts from an emptied environment |
| Ask a question | Nothing is on stdin and `--yes` is never passed |

`tests/vercel_deploy_real_cli.sh` runs the real pinned CLI through
`scripts/vercel_deploy.sh` against the stand-in, with a `vercel.ts`, a
`.env` and a `.git` planted. It then starts the CLI twice without these
measures: the config and git both run.

### What the deploy refuses

| Refused | Why |
|---|---|
| No `.vercel/output/config.json` with `"version": 3` | Only a Build Output API directory is deployed |
| A `.vc-config.json` in the build output that is a symlink, a directory or spelled in another case | The CLI reads it through a link; only a regular file is checked |
| A `.vc-config.json` in the build output whose `filePathMap` holds a value that is absolute, holds `..`, or is not a file in the payload | The CLI would upload a file of the runner's, or fail on a missing one |
| A config whose `bulkRedirectsPath` is absolute or holds `..` | Same |
| A config whose `env` or `build.env` is not an object of strings | See above |
| A config with `scope`, `projectId` or `orgId` | The CLI sends them to the API beside `project_id`: `scope` as a team lookup with the token, the other two in the deployment body |
| A `vercel.ts` or `vercel.toml` with no `.vercel/vercel.json` beside it, or beside a `vercel.json` | The deploy job compiles and runs no config |
| Anything in `.vercel` but `output`, `routes.json` and `vercel.json`; a `.git`, `.now` or `now.json` at the root | The CLI reads them |
| A `builds.json` that records a failed build or another target | Nothing is deployed from it |
| A `project_id` or `org_id` that is not letters, digits and `_` | Each names the project to the CLI |
| A symlink that is absolute or holds `..`, a device, a fifo, a socket, a file name with a control character or a backslash | Leave it out with `payload_excludes` |
| A payload over 8 GiB or 500000 entries | The limits of `scripts/safe_untar.py` |

A refused payload fails the `build` job where it was made, and the `deploy`
job in a dry run too, in the step before the one that reads the secret.

`node_modules` is excluded by default because its `.bin` links hold `..`.
A function that reads from it names those files in `filePathMap`, and they
are packed as files.

Example (deploy on a push to `main`):

```yaml
name: Deploy
on:
  push:
    branches: [ main ]

jobs:
  deploy:
    uses: nikolareljin/ci-helpers/.github/workflows/vercel-deploy.yml@production
    with:
      node_version: "22"
      project_id: ${{ vars.VERCEL_PROJECT_ID }}
      org_id: ${{ vars.VERCEL_ORG_ID }}
      environment: production
    secrets:
      vercel_token: ${{ secrets.VERCEL_TOKEN }}
```

Example (a preview deployment of a project in a subdirectory, built by its
own command):

```yaml
jobs:
  preview:
    uses: nikolareljin/ci-helpers/.github/workflows/vercel-deploy.yml@production
    with:
      working_directory: apps/web
      node_version: "22"
      build_command: npm ci && npm run build:vercel-output
      vercel_build: false
      production: false
      project_id: ${{ vars.VERCEL_PROJECT_ID }}
      org_id: ${{ vars.VERCEL_ORG_ID }}
    secrets:
      vercel_token: ${{ secrets.VERCEL_TOKEN }}
```

A pull request can call the same job with `dry_run: true` and no secret: it
builds, packs, installs the CLI and checks, and sends nothing.

## netlify-deploy.yml

Workflow: `.github/workflows/netlify-deploy.yml`

Purpose: Deploy a directory of built files to a
[Netlify](https://www.netlify.com) site through the Netlify API. The runner
builds the site with no token, and the deploy sends its files by digest.
Netlify builds nothing, so the caller's code runs neither on Netlify's
builder nor on the runner with the token.

The site must exist on Netlify.

Two jobs:

| Job | Holds | Does |
|---|---|---|
| `build` | `contents: read`, no secret | Checks out the caller, sets up the named toolchains, runs `build_command`, checks the project, packs `publish_dir` without `payload_excludes` as one tarball with a sha256 manifest |
| `deploy` | `contents: read`, the token in one step | Checks out nothing of the caller's. Checks the tarball against the manifest, unpacks it with `scripts/safe_untar.py`, checks the settings and the payload, then runs `scripts/netlify_deploy.sh` |

Inputs:

- `runner` (string, default `ubuntu-latest`) - the `build` job. It needs `rsync`, `tar` and `python3`, 3.11 or later when the project has a `netlify.toml`; a missing one fails with its name
- `deploy_runner` (string, default `ubuntu-latest`) - the `deploy` job, which holds the token. Linux or macOS with a `/usr/bin/python3` that is 3.8 or later
- `working_directory` (string, default `"."`) - the project directory: `build_command` runs here and a `netlify.toml` is looked for here
- `publish_dir` (string, required) - the directory that is deployed, relative to `working_directory`: the built site (`dist`, `build`, `public`, `_site`)
- `fetch_depth` (number, default `1`), `submodules` (string, default `"false"`)
- `node_version`, `python_version`, `go_version` (string, default `""`) - toolchains for the build; empty sets none up. `go_version: go.mod` reads `<working_directory>/go.mod`
- `build_command` (string, default `""`) - runs in `working_directory` and leaves the site in `publish_dir`. Empty deploys `publish_dir` as it is in the checkout
- `site_id` (string, required) - the site's ID (Project ID) from its settings on Netlify: lowercase hex in five groups. A site name is not taken
- `production` (boolean, default `true`) - `true` publishes the deploy as the site; `false` makes a draft deploy with a URL of its own
- `payload_excludes` (string, default `""`) - comma-separated rsync exclude patterns, relative to `publish_dir`; a match is not packed
- `dry_run` (boolean, default `false`) - build, pack and check; the step with the secret is skipped and Netlify is not contacted
- `environment` (string, default `""`) - a GitHub Environment for the `deploy` job; not used by a dry run
- `concurrency_key` (string, default `""`) - deploys of one `site_id` run one at a time and are never cancelled; a key replaces the site in the group name
- `timeout_minutes` (number, default `30`) - applied to each job

Secret, needed only by a run that deploys. Pass it by name, never with
`secrets: inherit`:

- `netlify_auth_token` - a personal access token that may deploy the site. An empty value fails the job before Netlify is contacted

Outputs: `deployed` (`true` when this run sent a deploy and Netlify reported
it ready), `files` (the number of files in the payload), `url` (the site URL
for a production deploy, the deploy's own URL for a draft; empty when
nothing was deployed), `deploy_id` (the ID of the deploy; empty when nothing
was deployed).

`site_id` is an identifier, not a credential. A reusable workflow cannot
read `secrets` in `with:`, so keep it in a repository or Environment
variable (`vars`).

### No Netlify CLI

`netlify-cli` is an npm package with 95 direct dependencies, a postinstall
script and no lockfile of its own: one version of it installs a different
tree on a different day, so it cannot be pinned by a digest. Its `deploy`
command, run against a stand-in for the API with a token in its environment
(version 27.23.1), does each of these on the runner:

| `netlify deploy` | With the token |
|---|---|
| Runs `build.command` of `netlify.toml` | In the command's environment |
| Loads and runs every `[[plugins]]` package | In the plugin's environment |
| Bundles the functions directory and the edge functions | In the bundler's environment |
| Asks the API for the account, the site and their environment variables before it deploys | Sent in each request |

The `deploy` job runs none of it. `scripts/netlify_api.py` speaks the
[file digest API](https://docs.netlify.com/api-and-cli-guides/api-guides/get-started-with-api/#deploy-with-the-api)
with the Python standard library:

1. `POST /api/v1/sites/{site_id}/deploys` with the sha1 of every file.
2. It reads the deploy until Netlify lists the digests it does not hold.
3. `PUT /api/v1/deploys/{deploy_id}/files/{path}` for each of those files.
4. It reads the deploy until its state is `ready`. A state of `error` fails
   the job with Netlify's message.

It reads the files of the payload and nothing else on the runner, starts no
other program, and follows no redirect: the token goes to `api.netlify.com`
only, and no input or variable changes that address. A deploy that fails
after it was created is cancelled.

An upload or a read that gets no answer or a 5xx is tried four times: the
upload of a file to its path is the same request each time. The create and
the cancel are sent once. After no answer, a 5xx or a redirect Netlify may
have taken them, and a second create is a second deploy: the job fails and
says a deploy may have been created and that nothing cancelled it. A create
Netlify refuses fails the job with "No deploy was created". A 429 is
waited out, up to six times for one request: the Netlify API allows 500
requests a minute, and 3 deploys a minute and 100 a day, so the client
keeps to 400 requests a minute. Files are uploaded one at a time.

### What is deployed

The files of `publish_dir`, among them a
[`_redirects`](https://docs.netlify.com/manage/routing/redirects/overview/) and a
[`_headers`](https://docs.netlify.com/manage/routing/headers/) file. A symlink is
deployed as the file or directory it points at.

Never packed: a name that starts with a dot, at any depth, except
`.well-known` (so `.git`, `.env` and `.netlify` are not published), and
`__MACOSX`.

`netlify.toml` is not sent and its settings do not apply to the deploy. The
`build` job refuses a project that depends on something this deploy cannot
carry, so a site does not go live without it:

| Refused in `build` | Why |
|---|---|
| `[[redirects]]` or `[[headers]]` in `netlify.toml`, at the top or in a `[context.<name>]` | They would not apply. Move them to `_redirects` and `_headers` in `publish_dir` |
| `[[plugins]]` in `netlify.toml` | A build plugin runs in a Netlify build only |
| `[[edge_functions]]` in `netlify.toml`, or files in `netlify/edge-functions` (or `build.edge_functions`) | Edge functions are not deployed |
| Files in `netlify/functions` (or `functions.directory`, `build.functions`) | Functions are not deployed |
| A `netlify.toml` that is not valid TOML | It cannot be checked |

A `netlify.toml` with `[build]` settings only passes.

### What the deploy refuses

| Refused | Why |
|---|---|
| A `netlify.toml` at the top of `publish_dir` | Netlify reads a file of that name in a deploy as its configuration. Leave it out with `payload_excludes` |
| A file name with `#` or `?` | Netlify refuses the deploy |
| A symlink that is absolute, holds `..`, points at something that is not packed or points at a directory it is in; a device, a fifo, a socket; a file name with a control character or a backslash | Leave it out with `payload_excludes` |
| An empty `publish_dir` | Nothing is deployed from it |
| A `site_id` that is not a site ID | It names the site in the API path |
| A symlink or a dot name in the payload the `deploy` job unpacks | The pack step leaves none, so the tarball was not made by it |
| A payload over 8 GiB or 500000 entries | The limits of `scripts/safe_untar.py` |

A refused payload fails the `build` job where it was made, and the `deploy`
job in a dry run too, in the step before the one that reads the secret.

### The token

Netlify has no GitHub OIDC login, so the deploy needs a stored token. Create
a personal access token under User settings, Applications, with an expiry.
Store it as a secret of a GitHub Environment limited to the branch that
deploys, and name that Environment in `environment`. The token reaches one
process, `scripts/netlify_api.py`, as `NETLIFY_AUTH_TOKEN` in its
environment: it is never a command-line argument, never printed, and never
written to a file. That process starts from an emptied environment with a
`PATH` that holds no program and a private `HOME` that is removed when the
step ends.

Example (build and deploy on a push to `main`):

```yaml
name: Deploy
on:
  push:
    branches: [ main ]

jobs:
  deploy:
    uses: nikolareljin/ci-helpers/.github/workflows/netlify-deploy.yml@production
    with:
      node_version: "22"
      build_command: npm ci && npm run build
      publish_dir: dist
      site_id: ${{ vars.NETLIFY_SITE_ID }}
      environment: production
    secrets:
      netlify_auth_token: ${{ secrets.NETLIFY_AUTH_TOKEN }}
```

Example (a draft deploy of a site in a subdirectory):

```yaml
jobs:
  preview:
    uses: nikolareljin/ci-helpers/.github/workflows/netlify-deploy.yml@production
    with:
      working_directory: apps/docs
      python_version: "3.12"
      build_command: pip install -r requirements.txt && mkdocs build
      publish_dir: site
      production: false
      site_id: ${{ vars.NETLIFY_SITE_ID }}
    secrets:
      netlify_auth_token: ${{ secrets.NETLIFY_AUTH_TOKEN }}
```

A pull request can call the same job with `dry_run: true` and no secret: it
builds, packs and checks, and sends nothing.

## aws-deploy.yml

Workflow: `.github/workflows/aws-deploy.yml`

Purpose: Deploy a directory of built files to an
[Amazon S3](https://docs.aws.amazon.com/AmazonS3/latest/userguide/Welcome.html)
bucket, and optionally invalidate a CloudFront distribution in front of it.
The runner builds the site with no credentials, and the deploy assumes an
IAM role with the job's GitHub OIDC token. There is no stored AWS key.

The bucket, the role and the distribution must exist.

Two jobs:

| Job | Holds | Does |
|---|---|---|
| `build` | `contents: read`, no credentials | Checks out the caller, sets up the named toolchains, runs `build_command`, packs `publish_dir` without `payload_excludes` as one tarball with a sha256 manifest |
| `deploy` | `contents: read` and `id-token: write`; one step passes the OIDC request token on | Checks out nothing of the caller's. Checks the tarball against the manifest, unpacks it with `scripts/safe_untar.py`, checks the settings and the payload, then runs `scripts/aws_deploy.sh` |

Inputs:

- `runner` (string, default `ubuntu-latest`) - the `build` job. It needs `rsync`, `tar` and `python3`; a missing one fails with its name
- `deploy_runner` (string, default `ubuntu-latest`) - the `deploy` job, which holds `id-token: write`. Linux or macOS with a `/usr/bin/python3` that is 3.8 or later
- `working_directory` (string, default `"."`) - the project directory: `build_command` runs here
- `publish_dir` (string, required) - the directory that is deployed, relative to `working_directory`: the built site (`dist`, `build`, `public`, `_site`)
- `fetch_depth` (number, default `1`), `submodules` (string, default `"false"`)
- `node_version`, `python_version`, `go_version` (string, default `""`) - toolchains for the build; empty sets none up. `go_version: go.mod` reads `<working_directory>/go.mod`
- `build_command` (string, default `""`) - runs in `working_directory` and leaves the site in `publish_dir`. Empty deploys `publish_dir` as it is in the checkout
- `role_arn` (string, required) - the IAM role the `deploy` job assumes: `arn:aws:iam::<account>:role/<name>`
- `aws_region` (string, required) - the region of the bucket, such as `us-east-1`. STS is asked in the same region. The China and GovCloud regions are not taken
- `bucket` (string, required) - the name of the bucket. An ARN or an `s3://` address is not taken
- `prefix` (string, default `""`) - a key prefix: a file goes to `<prefix>/<path>`. Empty is the top of the bucket
- `sync_delete` (boolean, default `false`) - `true` deletes the keys under `prefix` that are not files of the payload, after every upload succeeded
- `sync_delete_whole_bucket` (boolean, default `false`) - `sync_delete` with an empty `prefix` is refused unless this is `true`
- `max_deletes` (number, default `1000`) - the most keys one run deletes, from 0 to 1000000. A run that would delete more fails before any delete
- `cloudfront_distribution_id` (string, default `""`) - a distribution to invalidate after the upload; empty creates no invalidation
- `invalidation_paths` (string, default `"/*"`) - the paths to invalidate, divided by commas or white space. A `*` is the last character of a path. Checked in every run, sent only with `cloudfront_distribution_id`
- `payload_excludes` (string, default `""`) - comma-separated rsync exclude patterns, relative to `publish_dir`; a match is not packed
- `dry_run` (boolean, default `false`) - build, pack and check; the step that asks for the OIDC token is skipped and neither GitHub's OIDC provider nor AWS is contacted
- `environment` (string, default `""`) - a GitHub Environment for the `deploy` job; not used by a dry run
- `concurrency_key` (string, default `""`) - deploys to one `bucket` run one at a time, whatever the `prefix`, and are never cancelled; a key replaces the bucket in the group name
- `timeout_minutes` (number, default `30`) - applied to each job

The workflow takes no secret. The job that calls it grants the permission
the `deploy` job declares, in a dry run too:

```yaml
permissions:
  contents: read
  id-token: write
```

Outputs: `deployed` (`true` when this run uploaded every file, deleted what
`sync_delete` names and created the invalidation that was asked for),
`files` (the number of files in the payload), `uploaded` (the number of
files this run uploaded), `deleted` (the number of keys this run deleted),
`invalidation_id` (the ID of the CloudFront invalidation; empty when none
was created).

`role_arn`, `bucket` and `cloudfront_distribution_id` are identifiers, not
credentials. Keep them in repository or Environment variables (`vars`).

### No AWS CLI and no sign-in action

The AWS CLI and a standard-library client were weighed against each other
for what the step with credentials has to trust:

| | AWS CLI v2 | `scripts/aws_s3.py` |
|---|---|---|
| Size | An 80 MB zip per platform that carries its own Python and botocore | One file, the Python standard library |
| Pin | AWS publishes a PGP signature for the zip, not a digest; a pin is a version and a sha256 per platform, refreshed for each release | The file is part of the library copy the step checks by hash |
| Reads on the runner | `~/.aws/config`, `~/.aws/credentials`, every `AWS_*` variable, proxy variables | The files of the payload |
| Starts | A `credential_process` its configuration names | Nothing |
| Endpoints | Any, from `AWS_ENDPOINT_URL` or the configuration | Three hosts, fixed in the file |
| API surface | Every AWS service | Six calls |

The CLI preinstalled on GitHub's runners is not pinned at all: it is the
version of the runner image.

The `deploy` job runs `scripts/aws_s3.py`, which makes these requests and
no other:

1. `GET` on the address the runner gives the job, with `audience=sts.amazonaws.com`: the job's OIDC token.
2. `POST https://sts.<aws_region>.amazonaws.com/` with `AssumeRoleWithWebIdentity`: credentials of `role_arn` that live for one hour.
3. `PUT https://s3.<aws_region>.amazonaws.com/<bucket>/<key>` for each file ([PutObject](https://docs.aws.amazon.com/AmazonS3/latest/API/API_PutObject.html)), with the sha256 of the file in the signature. Pages (`.html`) go last, so a page that is live names files that are there.
4. With `sync_delete`: `GET .../<bucket>?list-type=2&prefix=<prefix>/` until the listing ends, then `DELETE .../<bucket>/<key>` for each key that is not a file of the payload.
5. With `cloudfront_distribution_id`: `POST https://cloudfront.amazonaws.com/2020-05-31/distribution/<id>/invalidation`.

Requests 3 to 5 are signed with
[Signature Version 4](https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_sigv4.html).
The process reads the files of the payload and nothing else on the runner,
starts no other program, and follows no redirect. No input, variable or
answer changes a host: the request token goes to the runner's address only,
the OIDC token to STS only, and the role's credentials to the S3 and
CloudFront hosts above only. The bucket is addressed by path, so its name
is never part of a host name.

A request that gets no answer or a 5xx is tried four times, each try signed
with its own time; so is an STS answer of `IDPCommunicationError` or
`Throttling`. A write is tried again too: a `PutObject` and a `DeleteObject`
name their key, and every try of the invalidation carries one
`CallerReference`, for which CloudFront answers the invalidation it already
made. When the fourth try of a delete or of the invalidation gets no clear
answer either, the job fails and says the key may be gone or the
invalidation may have been created. `uploaded` and `deleted` count the
writes AWS answered, in a job that fails too. The credentials live for one
hour and are not renewed: a deploy that is still uploading after 59 minutes
fails with a message that says so, before any delete. Files are uploaded one
at a time, each as one `PutObject` of at most 5 GiB.

### Signing in

The `deploy` job holds `id-token: write`. The runner then offers every step
of that job an address and a request token
(`ACTIONS_ID_TOKEN_REQUEST_URL`, `ACTIONS_ID_TOKEN_REQUEST_TOKEN`). The
library steps before the deploy step start from an emptied environment, so
neither reaches them; the deploy step is the one step that passes them on,
to one process. The two actions in the job are GitHub's own
(`actions/checkout` of this library and `actions/download-artifact`),
pinned by commit. That process starts from an emptied environment with a
`PATH` that holds no program and a private `HOME` that is removed when the
step ends. The request token is never a command-line argument, and the
OIDC token and the role's credentials never leave the process: they are
not written to a file, an output or the log.

AWS decides who gets the role. Create an IAM OIDC identity provider for
`https://token.actions.githubusercontent.com` with the audience
`sts.amazonaws.com`, and give the role a trust policy that names the
repository and, better, the Environment:

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": { "Federated": "arn:aws:iam::111122223333:oidc-provider/token.actions.githubusercontent.com" },
    "Action": "sts:AssumeRoleWithWebIdentity",
    "Condition": {
      "StringEquals": {
        "token.actions.githubusercontent.com:aud": "sts.amazonaws.com",
        "token.actions.githubusercontent.com:sub": "repo:octo-org/octo-site:environment:production"
      }
    }
  }]
}
```

A trust policy with no `sub` condition lets every repository on GitHub
assume the role. With `environment: production` the token's `sub` is
`repo:<owner>/<repo>:environment:production`, and that Environment's
protection rules (branches, required reviewers) stand in front of the job.

The role's own policy needs no more than this:

| Action | Resource | Needed |
|---|---|---|
| `s3:PutObject` | `arn:aws:s3:::<bucket>/<prefix>/*`, or `arn:aws:s3:::<bucket>/*` with an empty `prefix` | Always |
| `s3:ListBucket` | `arn:aws:s3:::<bucket>` | With `sync_delete` |
| `s3:DeleteObject` | The same as `s3:PutObject` | With `sync_delete` |
| `cloudfront:CreateInvalidation` | `arn:aws:cloudfront::<account>:distribution/<id>` | With `cloudfront_distribution_id` |
| `kms:GenerateDataKey` | The bucket's KMS key | When the bucket encrypts with a KMS key |

### What is deployed

The files of `publish_dir`, each as one object. A symlink is deployed as
the file or directory it points at. The `Content-Type` comes from the last
extension of the name, from a table in `scripts/aws_s3.py` (`.html`,
`.css`, `.js`, `.mjs`, `.json`, `.map`, `.webmanifest`, `.xml`, `.txt`,
`.svg`, `.png`, `.jpg`, `.gif`, `.webp`, `.avif`, `.ico`, `.woff`,
`.woff2`, `.ttf`, `.pdf`, `.wasm`, `.mp4`, `.webm`, `.mp3` and others); any
other name is `application/octet-stream`. No charset is added. No
`Cache-Control` and no ACL is set: the bucket's policy decides who reads
an object.

Never packed: a name that starts with a dot, at any depth, except
`.well-known` (so `.git`, `.env` and `.aws` are not published), and
`__MACOSX`.

### sync_delete

Without `sync_delete` the deploy adds and replaces objects and deletes
none. With it, the keys under `<prefix>/` that are not files of the payload
are deleted. Keep a bucket, or a prefix, for the site alone.

With an empty `prefix` that is every other key of the bucket: logs,
uploads, another site. The check step refuses it, in a dry run too, unless
`sync_delete_whole_bucket: true` says the bucket holds this site and
nothing else.

`max_deletes` bounds one run. A `publish_dir` that points at the wrong
directory, or a build that wrote half a site, would otherwise delete
everything the new payload lacks. When the listing holds more keys to
delete than `max_deletes`, the job fails with their number and the first
key, and deletes none; the uploaded files stay. Raise `max_deletes` for a
run that is meant to remove that many.

| Guard | Effect |
|---|---|
| An empty payload is refused in `build`, in the check step and by the process that deploys, before any request | It cannot empty the bucket |
| An empty `prefix` needs `sync_delete_whole_bucket`, checked before the step with the OIDC token | A bucket shared with other data is not emptied by a missing `prefix` |
| More keys to delete than `max_deletes` (default 1000) deletes none | A wrong or half-built `publish_dir` does not remove a site |
| Deletes start after every upload succeeded | A failed deploy leaves the old files |
| A listing that is cut short, or names a key outside the prefix, fails the job | Nothing is deleted from a listing that is not whole |
| The listing asks for `<prefix>/` with the slash | With `prefix: site/v1`, `site/v10/index.html` and `site/v1.txt` are not listed |

### What the deploy refuses

| Refused | Why |
|---|---|
| A `bucket` that is not a general purpose bucket name: capital letters, `_`, a `/`, an ARN, an `s3://` address, an IP address, a directory bucket (`--x-s3`), an access point alias | It names the bucket in the request path |
| A `prefix` that starts with `/`, holds an empty, `.` or `..` part, or a character other than letters, digits, `.`, `_`, `-` and `/` | It is the start of every key |
| An `aws_region` that is not a region of the `aws` partition | It is part of two host names |
| A `role_arn` that is not `arn:aws:iam::<12 digits>:role/<name>` | It is sent to STS |
| A `cloudfront_distribution_id` that is not capital letters and digits; an invalidation path that does not start with `/`, is not printable ASCII or has a `*` before its end | They are sent to CloudFront |
| A symlink that is absolute, holds `..`, points at something that is not packed or points at a directory it is in; a device, a fifo, a socket; a file name with a control character or a backslash, or that is not UTF-8 | Leave it out with `payload_excludes` |
| A file over 5 GiB; a key over 1024 bytes | The limits of one S3 upload and of a key |
| An empty `publish_dir` | Nothing is deployed from it |
| A symlink or a dot name in the payload the `deploy` job unpacks | The pack step leaves none, so the tarball was not made by it |
| A payload over 8 GiB or 500000 entries | The limits of `scripts/safe_untar.py` |
| A redirect from any service | It is not followed. From S3 it means the bucket is in another region than `aws_region` |

A refused payload fails the `build` job where it was made, and the `deploy`
job in a dry run too, in the step before the one that asks for the OIDC
token.

Example (build and deploy on a push to `main`):

```yaml
name: Deploy
on:
  push:
    branches: [ main ]

jobs:
  deploy:
    permissions:
      contents: read
      id-token: write
    uses: nikolareljin/ci-helpers/.github/workflows/aws-deploy.yml@production
    with:
      node_version: "22"
      build_command: npm ci && npm run build
      publish_dir: dist
      role_arn: ${{ vars.AWS_DEPLOY_ROLE_ARN }}
      aws_region: us-east-1
      bucket: ${{ vars.SITE_BUCKET }}
      sync_delete: true
      sync_delete_whole_bucket: true
      max_deletes: 200
      cloudfront_distribution_id: ${{ vars.CLOUDFRONT_DISTRIBUTION_ID }}
      environment: production
```

Example (a site under a prefix, with no deletes and no CloudFront):

```yaml
jobs:
  docs:
    permissions:
      contents: read
      id-token: write
    uses: nikolareljin/ci-helpers/.github/workflows/aws-deploy.yml@production
    with:
      working_directory: apps/docs
      python_version: "3.12"
      build_command: pip install -r requirements.txt && mkdocs build
      publish_dir: site
      role_arn: ${{ vars.AWS_DEPLOY_ROLE_ARN }}
      aws_region: eu-west-1
      bucket: ${{ vars.DOCS_BUCKET }}
      prefix: docs/latest
```

A pull request can call the same job with `dry_run: true`: it builds, packs
and checks, and sends nothing. The calling job still grants
`id-token: write`.

## gcp-deploy.yml

Workflow: `.github/workflows/gcp-deploy.yml`

Purpose: Point a [Cloud Run](https://cloud.google.com/run/docs) service at
a container image that is already in Artifact Registry. The job acts as a
service account through GitHub OIDC and Workload Identity Federation. There
is no service account key.

The workload identity pool provider and the service account must exist, and
the service too unless `create` is `true`.

Cloud Run is the target, not a Cloud Storage bucket: `aws-deploy.yml`
already sends a directory of files to a bucket, and a container deploy
needs no build job. The image is built and pushed by the caller's own job,
and this workflow takes its digest.

One job:

| Job | Holds | Does |
|---|---|---|
| `deploy` | `contents: read` and `id-token: write`; one step passes the OIDC request token on | Checks out nothing of the caller's and runs none of its code. Checks the settings, then runs `scripts/gcp_deploy.sh` |

Inputs:

- `workload_identity_provider` (string, required) - the provider, with the project's number: `projects/<number>/locations/global/workloadIdentityPools/<pool>/providers/<provider>`
- `service_account` (string, required) - the email of the service account the job acts as: `<name>@<project>.iam.gserviceaccount.com`
- `project` (string, required) - the ID of the project the service is in. A project number is not taken
- `region` (string, required) - the region the service is in, such as `us-central1`
- `service` (string, required) - the name of the Cloud Run service
- `image` (string, required) - the image, named by digest: `<location>-docker.pkg.dev/<project>/<repository>/<image>@sha256:<digest>`. A tag is refused
- `container` (string, default `""`) - the container that gets the image. Empty takes the one container of the service; a service with sidecars names one
- `audience` (string, default `""`) - the audience of the OIDC token. Empty is `https://iam.googleapis.com/<workload_identity_provider>`, which a provider takes when it lists no audience of its own
- `create` (boolean, default `false`) - `true` creates the service when there is none, with this image in one container and Cloud Run's defaults: it runs as the Compute Engine default service account, takes traffic from the internet (ingress all) and has no IAM policy, so only callers with `run.invoker` reach it. `false` fails
- `wait_seconds` (number, default `900`) - how long the rollout is watched, from 30 to 3000. After that the job fails and Cloud Run goes on
- `dry_run` (boolean, default `false`) - check the settings; the step that asks for the OIDC token is skipped and neither GitHub's OIDC provider nor Google is contacted
- `environment` (string, default `""`) - a GitHub Environment for the job; not used by a dry run
- `concurrency_key` (string, default `""`) - deploys to one service run one at a time and are never cancelled; a key replaces `<project>/<region>/<service>` in the group name
- `runner` (string, default `ubuntu-latest`) - Linux or macOS with a `/usr/bin/python3` that is 3.8 or later
- `timeout_minutes` (number, default `30`) - give it more than `wait_seconds`

The workflow takes no secret. The job that calls it grants the permission
the `deploy` job declares, in a dry run too:

```yaml
permissions:
  contents: read
  id-token: write
```

Outputs: `deployed` (`true` when this run wrote the image to the service
and Cloud Run reported its newest revision ready), `target` (the resource name
of the service, `projects/<project>/locations/<region>/services/<service>`),
`url` (the URL of the service), `revision` (the name of the revision that
is ready after this run). `url` and `revision` are empty when nothing was
deployed.

`workload_identity_provider`, `service_account` and `project` are
identifiers, not credentials. Keep them in repository or Environment
variables (`vars`).

### The image is named by digest

`image` ends in `@sha256:` and 64 hex digits. A tag (`:latest`, `:v1.2.3`,
`:<commit>`) is refused in the check step, in a dry run too.

A tag is a name the registry lets anyone with write access move. The image
a pull request built, scanned and reviewed under `:v1.2.3` is not
necessarily the image `:v1.2.3` names an hour later. A digest names the
bytes. `docker push` and `docker buildx build --push` print it, and
`docker-multiarch.yml` reports it as an output.

A tag in front of a digest (`web:v1.2.3@sha256:...`) is refused as well:
the registry ignores the tag there, and a reader does not.

The host is an Artifact Registry host, `<location>-docker.pkg.dev`. Docker
Hub, `gcr.io` and other registries are not taken.

### No gcloud and no sign-in action

| | gcloud CLI | `scripts/gcp_run.py` |
|---|---|---|
| Size | An archive of more than 100 MB that bundles its own Python | One file, the Python standard library |
| Reads on the runner | Its configuration directory, a credential file named by `GOOGLE_APPLICATION_CREDENTIALS`, every `CLOUDSDK_*` variable, proxy variables | Nothing |
| Writes on the runner | A credential configuration file and cached tokens | Nothing |
| Endpoints | Any, from `CLOUDSDK_API_ENDPOINT_OVERRIDES_*` | Three hosts, fixed in the file |
| API surface | Every Google Cloud service | Six calls |

The gcloud preinstalled on GitHub's runners is not pinned: it is the
version of the runner image. A sign-in action writes a credential
configuration file into the workspace for later steps to read; here no
token is written to a file.

The `deploy` job runs `scripts/gcp_run.py`, which makes these requests and
no other:

1. `GET` on the address the runner gives the job, with `audience=<audience>`: the job's OIDC token.
2. `POST https://sts.googleapis.com/v1/token`: a federated token for the OIDC token and the provider.
3. `POST https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/<service_account>:generateAccessToken`: an access token of the service account that lives for `wait_seconds` and five minutes more.
4. `GET https://run.googleapis.com/v2/projects/<project>/locations/<region>/services/<service>`: the service as it is.
5. `PATCH` on the same address: the service as it was read, with the image of one container replaced. With `create` and no such service: `POST .../locations/<region>/services?serviceId=<service>`.
6. `GET https://run.googleapis.com/v2/projects/<project>/locations/<region>/operations/<id>` until the operation is done, then the service once more.

The process reads no file of the runner, starts no other program and
follows no redirect. No input, variable or answer changes a host: the
request token goes to the runner's address only, the OIDC token to
`sts.googleapis.com` only, the federated token to
`iamcredentials.googleapis.com` only, and the access token to
`run.googleapis.com` only. The one thing taken from an answer and put in an
address is the ID of the operation, and only when it is the name of an
operation in `region`. TLS certificates are checked against the system's
trust store.

A read that gets no answer, a 429 or a 5xx is tried four times. A write
(the `PATCH` or the create) is tried again on a 429 only: after no answer, a
5xx, a redirect or a 2xx that is not the answer of a change Cloud Run may
have taken it, so the job fails and says so instead. The
access token is not renewed.

### What changes in the service

The image of one container. The service is read, and what was read is
written back with that image: environment variables, secrets, scaling, the
service's own service account, ingress, traffic and labels stay as they
are. Who may call the service is its IAM policy, which this workflow does
not read or write.

| Case | Effect |
|---|---|
| The read of the service holds no etag | The job fails before the write |
| The write gets no answer, a 5xx, a redirect or a 2xx that is not the answer of a change | It is not sent again. The job fails and says Cloud Run may have taken the change |
| The service changed between the read and the write | The write carries the etag that was read, Cloud Run answers 409 and nothing is written. Run the deploy again |
| The service has several containers and `container` is empty | The job fails before the write and lists the container names |
| The template fixes a revision name | The name is left out of the write, and Cloud Run names the new revision |
| The traffic names revisions, not the latest one | The traffic is left as it is. The job passes and warns that the new revision gets no traffic |
| The operation ends with an error, or the newest revision is not ready | The job fails with Cloud Run's message. The service keeps serving the revision it served before |
| The rollout takes longer than `wait_seconds` | The job fails and says so. Cloud Run goes on with the change |
| There is no such service and `create` is `false` | The job fails before any write |
| The service already runs the image | The write is sent all the same. Cloud Run makes no new revision, and the job reports the one that is ready |

With `create: true` a missing service is created with the image in one
container (named `container` when that is set) and nothing else. Cloud
Run's defaults apply: the service runs as the project's default service
account, and a caller needs the Cloud Run Invoker role. Set the rest in
Cloud Run, then deploy images with this workflow.

### Signing in

The `deploy` job holds `id-token: write`. The runner then offers every step
of that job an address and a request token
(`ACTIONS_ID_TOKEN_REQUEST_URL`, `ACTIONS_ID_TOKEN_REQUEST_TOKEN`). The
library steps before the deploy step start from an emptied environment, so
neither reaches them; the deploy step is the one step that passes them on,
to one process. The one action in the job is `actions/checkout` of this
library, pinned by commit. That process starts from an emptied environment
with a `PATH` that holds no program and a private `HOME` that is removed
when the step ends. The request token is never a command-line argument,
and the OIDC token, the federated token and the access token never leave
the process: they are not written to a file, an output or the log.

Google decides who may act as the service account. Create a workload
identity pool with an OIDC provider for
`https://token.actions.githubusercontent.com`, map the claims the
condition reads, and give the provider an attribute condition that names
the repository:

| Setting | Value |
|---|---|
| Issuer | `https://token.actions.githubusercontent.com` |
| Attribute mapping | `google.subject=assertion.sub`, `attribute.repository_id=assertion.repository_id` |
| Attribute condition | `assertion.repository_id == '<numeric repository ID>'` |
| Allowed audiences | None: the default is `https://iam.googleapis.com/<workload_identity_provider>` |

A provider with no attribute condition takes a token of every repository on
GitHub. `repository_id` and `repository_owner_id` are numbers that stay
with a repository; a name such as `repository` can be registered again by
someone else after a rename or a deletion.

Then grant the repository's principal the right to act as the service
account, and the service account the right to deploy:

| Role | On | To |
|---|---|---|
| `roles/iam.workloadIdentityUser` | The service account | `principalSet://iam.googleapis.com/<pool name>/attribute.repository_id/<numeric repository ID>`, where the pool name is `workload_identity_provider` up to `/providers/` |
| `roles/run.developer` | The project | The service account |
| `roles/iam.serviceAccountUser` | The service account the service runs as | The service account |

The Security Token Service API, the IAM Service Account Credentials API and
the Cloud Run Admin API must be enabled in the project. With
`environment: production` the token's `sub` is
`repo:<owner>/<repo>:environment:production`, which the attribute condition
can test as `assertion.sub`, and that Environment's protection rules
(branches, required reviewers) stand in front of the job.

### What the deploy refuses

| Refused | Why |
|---|---|
| An `image` named by a tag, with a tag in front of its digest, with a digest that is not `sha256:` and 64 lowercase hex digits, or on a host that is not `<location>-docker.pkg.dev` | A tag can be moved; the workflow deploys from Artifact Registry |
| A `workload_identity_provider` with a project ID in place of the number, with `//iam.googleapis.com/` in front, or that is not a provider's name | It is sent to the Security Token Service |
| A `service_account` that is not `<name>@<project>.iam.gserviceaccount.com` | It is part of a request path |
| A `project` that is not a project ID; a `region` that is not a region name; a `service` that is not a service name (a URL or a resource name) | They are parts of a request path |
| A `container` that is not a container name; an `audience` with a space or a character that is not printable ASCII | They are sent to Cloud Run and to GitHub |
| A `wait_seconds` outside 30 to 3000 | The access token lives that long and five minutes more, within the hour Google allows |
| A redirect from any service | It is not followed |

A refused setting fails the check step, in a dry run too, before the step
that asks for the OIDC token.

Example (build, push, then deploy the digest on a push to `main`):

```yaml
name: Deploy
on:
  push:
    branches: [ main ]

jobs:
  image:
    runs-on: ubuntu-latest
    outputs:
      digest: ${{ steps.push.outputs.digest }}
    steps:
      # The caller's own build and push to Artifact Registry. It writes the
      # digest the push printed (sha256:...) to the `digest` output.
      - id: push
        run: ./scripts/build_and_push.sh

  deploy:
    needs: image
    permissions:
      contents: read
      id-token: write
    uses: nikolareljin/ci-helpers/.github/workflows/gcp-deploy.yml@production
    with:
      workload_identity_provider: ${{ vars.GCP_WORKLOAD_IDENTITY_PROVIDER }}
      service_account: ${{ vars.GCP_DEPLOY_SERVICE_ACCOUNT }}
      project: ${{ vars.GCP_PROJECT }}
      region: us-central1
      service: web
      image: us-central1-docker.pkg.dev/${{ vars.GCP_PROJECT }}/apps/web@${{ needs.image.outputs.digest }}
      environment: production
```

Example (a service with a sidecar, and a longer rollout):

```yaml
jobs:
  deploy:
    permissions:
      contents: read
      id-token: write
    uses: nikolareljin/ci-helpers/.github/workflows/gcp-deploy.yml@production
    with:
      workload_identity_provider: ${{ vars.GCP_WORKLOAD_IDENTITY_PROVIDER }}
      service_account: ${{ vars.GCP_DEPLOY_SERVICE_ACCOUNT }}
      project: ${{ vars.GCP_PROJECT }}
      region: europe-west4
      service: api
      container: app
      image: ${{ inputs.image }}
      wait_seconds: 1800
      timeout_minutes: 45
```

A pull request can call the same job with `dry_run: true`: it checks the
settings and sends nothing. The calling job still grants `id-token: write`.

## azure-deploy.yml

Workflow: `.github/workflows/azure-deploy.yml`

Purpose: Deploy a directory of built files to the
[static website](https://learn.microsoft.com/azure/storage/blobs/storage-blob-static-website)
of an Azure Storage account, which is served from its `$web` container. The
runner builds the site with no credentials, and the deploy signs in to
Microsoft Entra with the job's GitHub OIDC token. There is no client secret
and no storage key.

The storage account, its static website and the federated credential must
exist.

Azure Storage is the target, not Azure Static Web Apps. Static Web Apps
takes content through `StaticSitesClient`, a closed-source binary: its
action runs it from a container image with a floating tag, its CLI
downloads it when it runs, and both authenticate a deploy with a
deployment token, which is a stored secret. The binary cannot be reviewed,
and a GitHub OIDC token alone does not deploy to it. The
Blob service has a documented REST API and takes an Entra access token.

Two jobs:

| Job | Holds | Does |
|---|---|---|
| `build` | `contents: read`, no credentials | Checks out the caller, sets up the named toolchains, runs `build_command`, packs `publish_dir` without `payload_excludes` as one tarball with a sha256 manifest |
| `deploy` | `contents: read` and `id-token: write`; one step passes the OIDC request token on | Checks out nothing of the caller's. Checks the tarball against the manifest, unpacks it with `scripts/safe_untar.py`, checks the settings and the payload, then runs `scripts/azure_deploy.sh` |

Inputs:

- `runner` (string, default `ubuntu-latest`) - the `build` job. It needs `rsync`, `tar` and `python3`; a missing one fails with its name
- `deploy_runner` (string, default `ubuntu-latest`) - the `deploy` job, which holds `id-token: write`. Linux or macOS with a `/usr/bin/python3` that is 3.8 or later
- `working_directory` (string, default `"."`) - the project directory: `build_command` runs here
- `publish_dir` (string, required) - the directory that is deployed, relative to `working_directory`: the built site (`dist`, `build`, `public`, `_site`)
- `fetch_depth` (number, default `1`), `submodules` (string, default `"false"`)
- `node_version`, `python_version`, `go_version` (string, default `""`) - toolchains for the build; empty sets none up. `go_version: go.mod` reads `<working_directory>/go.mod`
- `build_command` (string, default `""`) - runs in `working_directory` and leaves the site in `publish_dir`. Empty deploys `publish_dir` as it is in the checkout
- `tenant_id` (string, required) - the ID of the Microsoft Entra tenant, a GUID. A domain name, `common` and `organizations` are not taken
- `client_id` (string, required) - the application (client) ID of the app registration or user-assigned managed identity the `deploy` job signs in as, a GUID. It carries the federated credential
- `storage_account` (string, required) - the name of the storage account: 3 to 24 lowercase letters and digits. A URL, a host name or a resource ID is not taken. The files go to its `$web` container
- `prefix` (string, default `""`) - a name prefix: a file goes to `<prefix>/<path>`. Empty is the top of the container
- `sync_delete` (boolean, default `false`) - `true` deletes the blobs under `prefix` that are not files of the payload, after every upload succeeded
- `sync_delete_whole_container` (boolean, default `false`) - `sync_delete` with an empty `prefix` is refused unless this is `true`
- `max_deletes` (number, default `1000`) - the most blobs one run deletes, from 0 to 1000000. A run that would delete more fails before any delete
- `payload_excludes` (string, default `""`) - comma-separated rsync exclude patterns, relative to `publish_dir`; a match is not packed
- `dry_run` (boolean, default `false`) - build, pack and check; the step that asks for the OIDC token is skipped and neither GitHub's OIDC provider nor Azure is contacted
- `environment` (string, default `""`) - a GitHub Environment for the `deploy` job; not used by a dry run
- `concurrency_key` (string, default `""`) - deploys to one `storage_account` run one at a time, whatever the `prefix`, and are never cancelled; a key replaces the account in the group name
- `timeout_minutes` (number, default `30`) - applied to each job

The workflow takes no secret. The job that calls it grants the permission
the `deploy` job declares, in a dry run too:

```yaml
permissions:
  contents: read
  id-token: write
```

Outputs: `deployed` (`true` when this run uploaded every file and deleted
what `sync_delete` names), `files` (the number of files in the payload),
`uploaded` (the number of files this run uploaded), `deleted` (the number
of blobs this run deleted). `uploaded` and `deleted` count the writes Azure
answered, in a run that fails too.

`tenant_id`, `client_id` and `storage_account` are identifiers, not
credentials. Keep them in repository or Environment variables (`vars`).
There is no subscription ID: no request of this deploy names a
subscription.

### No Azure CLI and no sign-in action

The Azure CLI, AzCopy and a standard-library client were weighed against
each other for what the step with credentials has to trust:

| | Azure CLI or AzCopy | `scripts/azure_blob.py` |
|---|---|---|
| Size | The CLI is a Python distribution of several hundred MB with every Azure service; AzCopy is a binary per platform | One file, the Python standard library |
| Pin | A version and a sha256 per platform, refreshed for each release | The file is part of the library copy the step checks by hash |
| Reads on the runner | `~/.azure`, a token cache, every `AZURE_*` and `AZCOPY_*` variable, proxy variables | The files of the payload |
| Credentials | A sign-in that is kept in a file for the steps that follow | An access token in the memory of one process |
| Endpoints | Any, from the environment or the configuration | Two hosts: one fixed, one made of the storage account name |
| API surface | Every Azure service | Five calls |

The CLI preinstalled on GitHub's runners is not pinned at all: it is the
version of the runner image. A sign-in action is a third-party action that
runs that CLI.

The `deploy` job runs `scripts/azure_blob.py`, which makes these requests
and no other:

1. `GET` on the address the runner gives the job, with `audience=api://AzureADTokenExchange`: the job's OIDC token.
2. `POST https://login.microsoftonline.com/<tenant_id>/oauth2/v2.0/token` with `grant_type=client_credentials`, `client_id`, the scope `https://storage.azure.com/.default` and the OIDC token as `client_assertion`: an access token for Azure Storage. No client secret is sent.
3. `PUT https://<storage_account>.blob.core.windows.net/$web/<name>` for each file ([Put Blob](https://learn.microsoft.com/rest/api/storageservices/put-blob)), as one block blob. Pages (`.html`) go last, so a page that is live names files that are there.
4. With `sync_delete`: `GET .../$web?restype=container&comp=list&prefix=<prefix>/` until the listing ends, then `DELETE .../$web/<name>` for each blob that is not a file of the payload.

The process reads the files of the payload and nothing else on the runner,
starts no other program, checks TLS certificates and follows no redirect.
No variable or answer changes a host, and the one part of a host an input
gives is `storage_account`, which is 3 to 24 lowercase letters and digits:
the request token goes to the runner's address only, the OIDC token to
`login.microsoftonline.com` only, and the access token to the account's
Blob service only.

A request that gets no answer, a 429 or a 5xx is tried four times; Azure
Storage answers `503 ServerBusy` when it throttles. An upload and a delete
are tried again too: a `Put Blob` and a `Delete Blob` name their blob, so
the second try leaves what the first would, and a delete that finds the
blob gone after a try with no answer counts as that delete. When the fourth
try of an upload or a delete gets no clear answer either (no answer, a 5xx,
a redirect, or a 2xx that is not the answer of that request), the job fails
and says the blob may hold the new file or may be gone. `uploaded` and
`deleted` count the writes Azure answered, in a job that fails too.

The access token lives as long as Entra says, usually an hour, and is not
renewed: a deploy that is still uploading a minute before its end fails
with a message that says so, before any delete. Files are uploaded one at
a time, each as one `Put Blob` of at most 5000 MiB.

### Signing in

The `deploy` job holds `id-token: write`. The runner then offers every step
of that job an address and a request token
(`ACTIONS_ID_TOKEN_REQUEST_URL`, `ACTIONS_ID_TOKEN_REQUEST_TOKEN`). The
library steps before the deploy step start from an emptied environment, so
neither reaches them; the deploy step is the one step that passes them on,
to one process. The two actions in the job are GitHub's own
(`actions/checkout` of this library and `actions/download-artifact`),
pinned by commit. That process starts from an emptied environment with a
`PATH` that holds no program and a private `HOME` that is removed when the
step ends. The request token is never a command-line argument, and the
OIDC token and the access token never leave the process: they are not
written to a file, an output or the log.

Microsoft Entra decides who signs in. Give the app registration, or the
user-assigned managed identity, a
[federated credential](https://learn.microsoft.com/entra/workload-id/workload-identity-federation-create-trust)
that names the repository and, better, the Environment:

| Field | Value |
|---|---|
| Issuer | `https://token.actions.githubusercontent.com` |
| Subject | `repo:octo-org/octo-site:environment:production` |
| Audience | `api://AzureADTokenExchange` |

The subject is compared whole. With `environment: production` the token's
`sub` is `repo:<owner>/<repo>:environment:production`, and that
Environment's protection rules (branches, required reviewers) stand in
front of the job. Without an Environment it names the branch:
`repo:<owner>/<repo>:ref:refs/heads/main`.

The identity needs one role assignment, and no client secret:

| Role | Scope | Needed |
|---|---|---|
| Storage Blob Data Contributor | The `$web` container, or the storage account | Always: it writes, lists and deletes blobs |

A new role assignment takes a few minutes to apply. The static website is
enabled on the account once, by its owner; this workflow does not enable
it and holds no permission that could.

### What is deployed

The files of `publish_dir`, each as one block blob in `$web`. A symlink is
deployed as the file or directory it points at. The content type comes
from the last extension of the name, from a table in
`scripts/azure_blob.py` (`.html`, `.css`, `.js`, `.mjs`, `.json`, `.map`,
`.webmanifest`, `.xml`, `.txt`, `.svg`, `.png`, `.jpg`, `.gif`, `.webp`,
`.avif`, `.ico`, `.woff`, `.woff2`, `.ttf`, `.pdf`, `.wasm`, `.mp4`,
`.webm`, `.mp3` and others); any other name is `application/octet-stream`.
No charset is added and no `Cache-Control` is set. A blob that is replaced
loses the metadata it had.

Never packed: a name that starts with a dot, at any depth, except
`.well-known` (so `.git`, `.env` and `.azure` are not published), and
`__MACOSX`.

### sync_delete

Without `sync_delete` the deploy adds and replaces blobs and deletes none.
With it, the blobs under `<prefix>/` that are not files of the payload are
deleted. Keep the `$web` container, or a prefix, for the site alone.

With an empty `prefix` that is every other blob of the container. The
check step refuses it, in a dry run too, unless
`sync_delete_whole_container: true` says the container holds this site and
nothing else.

`max_deletes` bounds one run. A `publish_dir` that points at the wrong
directory, or a build that wrote half a site, would otherwise delete
everything the new payload lacks. When the listing holds more blobs to
delete than `max_deletes`, the job fails with their number and the first
name, and deletes none; the uploaded files stay. Raise `max_deletes` for a
run that is meant to remove that many.

| Guard | Effect |
|---|---|
| An empty payload is refused in `build`, in the check step and by the process that deploys, before any request | It cannot empty the container |
| An empty `prefix` needs `sync_delete_whole_container`, checked before the step with the OIDC token | A container shared with other data is not emptied by a missing `prefix` |
| More blobs to delete than `max_deletes` (default 1000) deletes none | A wrong or half-built `publish_dir` does not remove a site |
| Deletes start after every upload succeeded | A failed deploy leaves the old files |
| A listing that has no `NextMarker`, repeats a page or names a blob outside the prefix fails the job | Nothing is deleted from a listing that is not whole |
| A listing that lacks a file this run uploaded fails the job | Nothing is deleted when the names of the listing do not compare with the names of the payload |
| An entry the listing calls a directory, or whose name is a directory of the payload, is left | On an account with a hierarchical namespace a directory is not deleted with what is in it |
| The listing asks for `<prefix>/` with the slash | With `prefix: site/v1`, `site/v10/index.html` and `site/v1.txt` are not listed |

Snapshots are not deleted: a blob that has one fails the job with Azure's
message. With soft delete or versioning on the account, a deleted blob is
kept as the account's policy says.

### What the deploy refuses

| Refused | Why |
|---|---|
| A `storage_account` that is not 3 to 24 lowercase letters and digits: a URL, a host name, a `.`, a `/`, a resource ID | It is part of a host name |
| A `tenant_id` or `client_id` that is not a GUID | One is in the path of the token address, the other is sent to Entra |
| A `prefix` that starts with `/`, holds an empty, `.` or `..` part, a part that ends with a dot, or a character other than letters, digits, `.`, `_`, `-` and `/` | It is the start of every blob name |
| A symlink that is absolute, holds `..`, points at something that is not packed or points at a directory it is in; a device, a fifo, a socket; a file name with a control character or a backslash, or that is not UTF-8 | Leave it out with `payload_excludes` |
| A file or directory name that ends with a dot | Azure Storage does not keep such a name as it is |
| A file over 5000 MiB; a blob name over 1024 characters; a file or directory name over 254 characters | The limits of one upload and of a blob name |
| An empty `publish_dir` | Nothing is deployed from it |
| A symlink or a dot name in the payload the `deploy` job unpacks | The pack step leaves none, so the tarball was not made by it |
| A payload over 8 GiB or 500000 entries | The limits of `scripts/safe_untar.py` |
| A redirect from any service | It is not followed |
| A token answer that is not a bearer token, or does not say it lives 2 minutes to 24 hours | The process could not tell when to stop using it |

A refused payload fails the `build` job where it was made, and the `deploy`
job in a dry run too, in the step before the one that asks for the OIDC
token.

An account with a DNS zone endpoint
(`<account>.z<nn>.blob.storage.azure.net`) and the sovereign clouds are not
reached: the Blob host is `<storage_account>.blob.core.windows.net`.

Example (build and deploy on a push to `main`):

```yaml
name: Deploy
on:
  push:
    branches: [ main ]

jobs:
  deploy:
    permissions:
      contents: read
      id-token: write
    uses: nikolareljin/ci-helpers/.github/workflows/azure-deploy.yml@production
    with:
      node_version: "22"
      build_command: npm ci && npm run build
      publish_dir: dist
      tenant_id: ${{ vars.AZURE_TENANT_ID }}
      client_id: ${{ vars.AZURE_CLIENT_ID }}
      storage_account: ${{ vars.SITE_STORAGE_ACCOUNT }}
      sync_delete: true
      sync_delete_whole_container: true
      max_deletes: 200
      environment: production
```

Example (a site under a prefix, with no deletes):

```yaml
jobs:
  docs:
    permissions:
      contents: read
      id-token: write
    uses: nikolareljin/ci-helpers/.github/workflows/azure-deploy.yml@production
    with:
      working_directory: apps/docs
      python_version: "3.12"
      build_command: pip install -r requirements.txt && mkdocs build
      publish_dir: site
      tenant_id: ${{ vars.AZURE_TENANT_ID }}
      client_id: ${{ vars.AZURE_CLIENT_ID }}
      storage_account: ${{ vars.DOCS_STORAGE_ACCOUNT }}
      prefix: docs/latest
```

A pull request can call the same job with `dry_run: true`: it builds, packs
and checks, and sends nothing. The calling job still grants
`id-token: write`.

## alicloud-deploy.yml

Workflow: `.github/workflows/alicloud-deploy.yml`

Purpose: Deploy a directory of built files to an Alibaba Cloud
[OSS](https://www.alibabacloud.com/help/en/oss/) bucket, which serves them
as a static website when the bucket has one. The runner builds the site
with no credentials, and the deploy assumes a RAM role with the job's
GitHub OIDC token through STS `AssumeRoleWithOIDC`. There is no AccessKey
secret.

The bucket, its static website settings, the RAM OIDC provider and the RAM
role must exist.

Two jobs:

| Job | Holds | Does |
|---|---|---|
| `build` | `contents: read`, no credentials | Checks out the caller, sets up the named toolchains, runs `build_command`, packs `publish_dir` without `payload_excludes` as one tarball with a sha256 manifest |
| `deploy` | `contents: read` and `id-token: write`; one step passes the OIDC request token on | Checks out nothing of the caller's. Checks the tarball against the manifest, unpacks it with `scripts/safe_untar.py`, checks the settings and the payload, then runs `scripts/alicloud_deploy.sh` |

Inputs:

- `runner` (string, default `ubuntu-latest`) - the `build` job. It needs `rsync`, `tar` and `python3`; a missing one fails with its name
- `deploy_runner` (string, default `ubuntu-latest`) - the `deploy` job, which holds `id-token: write`. Linux or macOS with a `/usr/bin/python3` that is 3.8 or later
- `working_directory` (string, default `"."`) - the project directory: `build_command` runs here
- `publish_dir` (string, required) - the directory that is deployed, relative to `working_directory`: the built site (`dist`, `build`, `public`, `_site`)
- `fetch_depth` (number, default `1`), `submodules` (string, default `"false"`)
- `node_version`, `python_version`, `go_version` (string, default `""`) - toolchains for the build; empty sets none up. `go_version: go.mod` reads `<working_directory>/go.mod`
- `build_command` (string, default `""`) - runs in `working_directory` and leaves the site in `publish_dir`. Empty deploys `publish_dir` as it is in the checkout
- `oidc_provider_arn` (string, required) - the ARN of the RAM OIDC provider for GitHub: `acs:ram::<account ID>:oidc-provider/<name>`
- `role_arn` (string, required) - the ARN of the RAM role the `deploy` job assumes: `acs:ram::<account ID>:role/<name>`, in the same account as the provider
- `region` (string, required) - the region ID of the bucket: `cn-hangzhou`, `ap-southeast-1`. An endpoint (`oss-cn-hangzhou.aliyuncs.com`) is not taken
- `bucket` (string, required) - the name of the bucket: 3 to 63 lowercase letters, digits and hyphens. A URL, an endpoint or `oss://...` is not taken
- `prefix` (string, default `""`) - a name prefix: a file goes to `<prefix>/<path>`. Empty is the top of the bucket
- `sync_delete` (boolean, default `false`) - `true` deletes the objects under `prefix` that are not files of the payload, after every upload succeeded
- `sync_delete_whole_bucket` (boolean, default `false`) - `sync_delete` with an empty `prefix` is refused unless this is `true`
- `max_deletes` (number, default `1000`) - the most objects one run deletes, from 0 to 1000000. A run that would delete more fails before any delete
- `payload_excludes` (string, default `""`) - comma-separated rsync exclude patterns, relative to `publish_dir`; a match is not packed
- `dry_run` (boolean, default `false`) - build, pack and check; the step that asks for the OIDC token is skipped and neither GitHub's OIDC provider nor Alibaba Cloud is contacted
- `environment` (string, default `""`) - a GitHub Environment for the `deploy` job; not used by a dry run
- `concurrency_key` (string, default `""`) - deploys to one `bucket` run one at a time, whatever the `prefix`, and are never cancelled; a key replaces the bucket in the group name
- `timeout_minutes` (number, default `30`) - applied to each job

The workflow takes no secret. The job that calls it grants the permission
the `deploy` job declares, in a dry run too:

```yaml
permissions:
  contents: read
  id-token: write
```

Outputs: `deployed` (`true` when this run uploaded every file and deleted
what `sync_delete` names), `files` (the number of files in the payload),
`uploaded` (the number of files this run uploaded), `deleted` (the number
of objects this run deleted). `uploaded` and `deleted` count the writes OSS
answered, in a run that fails too.

`oidc_provider_arn`, `role_arn`, `region` and `bucket` are identifiers, not
credentials. Keep them in repository or Environment variables (`vars`).

### No aliyun CLI, no ossutil and no sign-in action

| | aliyun CLI or ossutil | `scripts/alicloud_oss.py` |
|---|---|---|
| Size | A Go binary per platform for every Alibaba Cloud service, or for all of OSS | One file, the Python standard library |
| Pin | A version and a sha256 per platform, refreshed for each release | The file is part of the library copy the step checks by hash |
| Reads on the runner | `~/.aliyun/config.json`, `~/.ossutilconfig`, every `ALIBABA_CLOUD_*` variable, proxy variables | The files of the payload |
| Credentials | A profile kept in a file for the steps that follow | An STS key in the memory of one process |
| Endpoints | Any, from the configuration or a flag | Two hosts: one fixed, one made of the bucket and the region |
| API surface | Every OSS operation, or every service | Five calls |

The `deploy` job runs `scripts/alicloud_oss.py`, which makes these requests
and no other:

1. `GET` on the address the runner gives the job, with `audience=sts.aliyuncs.com`: the job's OIDC token.
2. `POST https://sts.aliyuncs.com/?Action=AssumeRoleWithOIDC&Version=2015-04-01&Format=JSON` with `RoleArn`, `OIDCProviderArn`, `RoleSessionName` and the OIDC token as `OIDCToken` in the form body: an STS key (an AccessKey ID, a secret and a security token) for the role. `AssumeRoleWithOIDC` takes no signature.
3. `PUT https://<bucket>.oss-<region>.aliyuncs.com/<name>` for each file (`PutObject`). Pages (`.html`) go last, so a page that is live names files that are there.
4. With `sync_delete`: `GET .../?list-type=2&prefix=<prefix>/&encoding-type=url` (`ListObjectsV2`) until `IsTruncated` is `false`, then `DELETE .../<name>` (`DeleteObject`) for each object that is not a file of the payload.

Each OSS request is signed with `OSS4-HMAC-SHA256` (signature V4): the
credential scope is `<date>/<region>/oss/aliyun_v4_request`, the signed
headers are every `x-oss-*` header and `Content-Type`, the payload is
`UNSIGNED-PAYLOAD`, and the security token goes in `x-oss-security-token`.
The STS secret is never sent; it only signs.

The process reads the files of the payload and nothing else on the runner,
starts no other program, checks TLS certificates and follows no redirect.
No variable or answer changes a host. The parts of a host an input gives
are `bucket`, which holds no dot, and `region`, which must look like a
region ID (`cn-hangzhou`, `ap-southeast-1`, `cn-shanghai-finance-1`): the
request token goes to the runner's address only, the OIDC token to
`sts.aliyuncs.com` only, and the security token to the bucket's host only.

A request that gets no answer, a 429 or a 5xx is tried four times. An
upload and a delete are tried again too: a `PutObject` and a
`DeleteObject` name their object, so the second try leaves what the first
would, and OSS answers a delete of a name that is gone with 204. When the
fourth try of an upload or a delete gets no clear answer either (no
answer, a 5xx, a redirect, or a 2xx that is not the answer of that
request), the job fails and says the object may hold the new file or may
be gone.

The STS key lives `DurationSeconds=3600` or the role's maximum session
duration, whichever is shorter, and is not renewed: a deploy that is still
uploading a minute before its end fails with a message that says so,
before any delete. Files are uploaded one at a time, each as one
`PutObject` of at most 5 GiB.

### Signing in

The `deploy` job holds `id-token: write`. The runner then offers every step
of that job an address and a request token
(`ACTIONS_ID_TOKEN_REQUEST_URL`, `ACTIONS_ID_TOKEN_REQUEST_TOKEN`). The
library steps before the deploy step start from an emptied environment, so
neither reaches them; the deploy step is the one step that passes them on,
to one process. That process starts from an emptied environment with a
`PATH` that holds no program and a private `HOME` that is removed when the
step ends. The request token is never a command-line argument, and the
OIDC token and the STS key never leave the process.

RAM decides who assumes the role. Create an
[OIDC identity provider](https://www.alibabacloud.com/help/en/ram/user-guide/manage-an-oidc-idp)
in RAM:

| Field | Value |
|---|---|
| Issuer URL | `https://token.actions.githubusercontent.com` |
| Client ID | `sts.aliyuncs.com` |
| Fingerprint | The one RAM reads from the issuer |

Then a RAM role whose trust policy names that provider and the token's
`sub`:

```json
{
  "Version": "1",
  "Statement": [{
    "Effect": "Allow",
    "Action": "sts:AssumeRole",
    "Principal": { "Federated": ["acs:ram::<account ID>:oidc-provider/github"] },
    "Condition": {
      "StringEquals": {
        "oidc:iss": "https://token.actions.githubusercontent.com",
        "oidc:aud": "sts.aliyuncs.com",
        "oidc:sub": "repo:octo-org/octo-site:environment:production"
      }
    }
  }]
}
```

With `environment: production` the token's `sub` is
`repo:<owner>/<repo>:environment:production`, and that Environment's
protection rules stand in front of the job. Without an Environment it
names the branch: `repo:<owner>/<repo>:ref:refs/heads/main`.

The role needs one policy, on the bucket and the prefix, and no AccessKey:

| Action | Resource | Needed |
|---|---|---|
| `oss:PutObject` | `acs:oss:*:*:<bucket>/<prefix>*` | Always |
| `oss:ListObjects` | `acs:oss:*:*:<bucket>` | With `sync_delete` |
| `oss:DeleteObject` | `acs:oss:*:*:<bucket>/<prefix>*` | With `sync_delete` |

Static website hosting (the index and error documents) is set on the
bucket once, by its owner; this workflow does not set it and its role
needs no permission that could. OSS can serve an HTML page from the
bucket's default domain as a download; bind a custom domain to the bucket,
or serve it through CDN.

### What is deployed

The files of `publish_dir`, each as one object. A symlink is deployed as
the file or directory it points at. The content type comes from the last
extension of the name, from a table in `scripts/alicloud_oss.py` (`.html`,
`.css`, `.js`, `.json`, `.svg`, `.png`, `.woff2`, `.wasm` and others); any
other name is `application/octet-stream`. No charset is added and no
`Cache-Control` is set. An object that is replaced loses the metadata it
had.

Never packed: a name that starts with a dot, at any depth, except
`.well-known` (so `.git`, `.env` and `.aliyun` are not published), and
`__MACOSX`.

### sync_delete

Without `sync_delete` the deploy adds and replaces objects and deletes
none. With it, the objects under `<prefix>/` that are not files of the
payload are deleted. Keep the bucket, or a prefix, for the site alone.

| Guard | Effect |
|---|---|
| An empty payload is refused in `build`, in the check step and by the process that deploys, before any request | It cannot empty the bucket |
| An empty `prefix` needs `sync_delete_whole_bucket`, checked before the step with the OIDC token | A bucket shared with other data is not emptied by a missing `prefix` |
| More objects to delete than `max_deletes` (default 1000) deletes none | A wrong or half-built `publish_dir` does not remove a site |
| Deletes start after every upload succeeded | A failed deploy leaves the old files |
| A listing with no `IsTruncated`, one that says there is a next page and names none, repeats a page or names an object outside the prefix fails the job | Nothing is deleted from a listing that is not whole |
| A listing that lacks a file this run uploaded fails the job | Nothing is deleted when the names of the listing do not compare with the names of the payload |
| A folder object (a name that ends with `/`), or an object whose name is a directory of the payload, is left | A folder made in the console is not deleted |
| The listing asks for `<prefix>/` with the slash | With `prefix: site/v1`, `site/v10/index.html` and `site/v1.txt` are not listed |

With versioning on the bucket, a deleted object is kept as a previous
version.

### What the deploy refuses

| Refused | Why |
|---|---|
| A `bucket` that is not 3 to 63 lowercase letters, digits and hyphens: a URL, an endpoint, a `.`, a `/` | It is part of a host name |
| A `region` that is not a region ID: an endpoint, `oss-` in front, a `.`, a `/`, capitals, `-internal` at the end | It is part of a host name |
| An `oidc_provider_arn` or `role_arn` that is not an `acs:ram::` ARN of its kind, or two ARNs of two accounts | A role trusts a provider of its own account |
| A `prefix` that starts with `/`, holds an empty, `.` or `..` part, or a character other than letters, digits, `.`, `_`, `-` and `/` | It is the start of every object name |
| A symlink that is absolute, holds `..`, points at something that is not packed or points at a directory it is in; a device, a fifo, a socket; a file name with a control character or a backslash, or that is not UTF-8 | Leave it out with `payload_excludes` |
| A file over 5 GiB; an object name over 1023 bytes | The limits of one `PutObject` and of an object name |
| An empty `publish_dir` | Nothing is deployed from it |
| A symlink or a dot name in the payload the `deploy` job unpacks | The pack step leaves none, so the tarball was not made by it |
| A payload over 8 GiB or 500000 entries | The limits of `scripts/safe_untar.py` |
| A redirect from any service | It is not followed |
| An STS answer without an AccessKey ID, secret and security token, or whose `Expiration` is not 2 minutes to 12 hours away | The process could not tell when to stop using it |

The OSS host is `<bucket>.oss-<region>.aliyuncs.com`. An internal
(`-internal`) endpoint, an accelerated endpoint, a custom domain and the
STS regional or VPC endpoints are not reached.

Example (build and deploy on a push to `main`):

```yaml
name: Deploy
on:
  push:
    branches: [ main ]

jobs:
  deploy:
    permissions:
      contents: read
      id-token: write
    uses: nikolareljin/ci-helpers/.github/workflows/alicloud-deploy.yml@production
    with:
      node_version: "22"
      build_command: npm ci && npm run build
      publish_dir: dist
      oidc_provider_arn: ${{ vars.ALICLOUD_OIDC_PROVIDER_ARN }}
      role_arn: ${{ vars.ALICLOUD_DEPLOY_ROLE_ARN }}
      region: cn-hangzhou
      bucket: ${{ vars.SITE_BUCKET }}
      sync_delete: true
      sync_delete_whole_bucket: true
      max_deletes: 200
      environment: production
```

A pull request can call the same job with `dry_run: true`: it builds, packs
and checks, and sends nothing. The calling job still grants
`id-token: write`.

## render-deploy.yml

Workflow: `.github/workflows/render-deploy.yml`

Purpose: Deploy a [Render](https://render.com/docs) service through the
Render REST API (`api.render.com/v1`): a service that runs an image, to an
image named by digest, or a service built from a repository, to a given
commit. The job watches the deploy until it is live or has failed.

The service must exist. Its registry credential (for an image) or its
linked repository (for a commit) is the one Render already has.

One job:

| Job | Holds | Does |
|---|---|---|
| `deploy` | `contents: read`; one step is handed `render_api_key` | Checks out nothing of the caller's and runs none of its code. Checks the settings, then runs `scripts/render_deploy.sh` |

Inputs:

- `service_id` (string, required) - the ID of the service, `srv-...`. Keep it in `vars`: it is not a secret
- `image` (string, default `""`) - for a service that runs an image: the image, named by digest, `<registry host>/<path>@sha256:<digest>`. A tag is refused
- `commit` (string, default `""`) - for a service built from a repository: the full 40-digit commit SHA. Give exactly one of `image` and `commit`
- `clear_cache` (boolean, default `false`) - `true` clears the build cache first; a commit deploy only
- `wait_seconds` (number, default `900`) - how long the deploy is watched, from 30 to 3600. After that the job fails and Render goes on
- `dry_run` (boolean, default `false`) - check the settings; the step with the key is skipped and Render is not contacted
- `environment` (string, default `""`) - a GitHub Environment for the job; not used by a dry run
- `concurrency_key` (string, default `""`) - deploys to one service run one at a time and are never cancelled; a key replaces `service_id` in the group name
- `runner` (string, default `ubuntu-latest`) - Linux or macOS with a `/usr/bin/python3` that is 3.8 or later
- `timeout_minutes` (number, default `30`) - give it more than `wait_seconds`

Secret, needed only by a run that deploys. Pass it by name, never with
`secrets: inherit`:

- `render_api_key` - a Render API key (Account Settings, API Keys) of a user in the workspace that owns the service. An empty value fails the job before any request

Outputs: `deployed` (`true` when this run started a deploy and Render
reported it live), `target` (the service ID), `deploy_id` (the deploy this
run started, `dep-...`), `status` (its last status, such as `live` or
`build_failed`), `url` (the service's `onrender.com` URL). `url` is empty
when nothing was deployed.

### The key

A Render API key reaches every service of every workspace its user belongs
to, and Render has no GitHub OIDC login. Store the key as a secret of a
GitHub Environment limited to the branch that deploys, and name that
Environment in `environment`. The key reaches one process,
`scripts/render_api.py`, in its environment: it is never an argument, never
printed and never written to a file, and that process talks to
`api.render.com` only, checks its certificate and follows no redirect.

A deploy hook is not used. Its URL is a second secret, it deploys whatever
the service's settings name rather than a given digest or commit, and it
answers nothing to watch.

### What the deploy refuses

| Refused | Why |
|---|---|
| A `service_id` that is not `srv-` and lowercase letters and digits: a name, a URL, a deploy hook | It is part of every request path |
| Both or neither of `image` and `commit` | One deploy is one of the two |
| An `image` by tag, a tag in front of a digest, a port or a scheme, a host that is not written out (`nginx`, not `docker.io/library/nginx`), a digest that is not sha256 | A tag can be moved to another image after the one that was reviewed |
| A `commit` that is not 40 lowercase hex digits: a branch, a tag, a short SHA | Each names a moving or ambiguous target |
| `clear_cache` with `image` | An image deploy builds nothing |
| An `image` deploy to a service Render reports as built from a repository, a `commit` deploy to one that runs an image, a suspended service | Render would refuse it or deploy something else |
| A redirect | It is not followed |

### Starting a deploy is sent once

`POST /v1/services/<id>/deploys` is not idempotent: a second one starts a
second deploy. It is tried again only on a 429. After no answer, a 5xx, a
redirect, or an answer with no deploy ID, Render may have started it, so
the job stops and says to read the service's deploys in Render before
running again. A read is tried again on no answer, a 429 or a 5xx.

The job fails when the deploy ends `build_failed`, `update_failed`,
`pre_deploy_failed`, `canceled` or `deactivated` (a newer deploy replaced
it), when it names another commit or image than the one asked for, and when
it is not live in `wait_seconds`.

Example (an image the caller pushed):

```yaml
name: Deploy
on:
  push:
    branches: [ main ]

jobs:
  image:
    runs-on: ubuntu-latest
    outputs:
      digest: ${{ steps.push.outputs.digest }}
    steps:
      # The caller's own build and push. It writes the digest the push
      # printed (sha256:...) to the `digest` output.
      - id: push
        run: ./scripts/build_and_push.sh

  deploy:
    needs: image
    uses: nikolareljin/ci-helpers/.github/workflows/render-deploy.yml@production
    with:
      service_id: ${{ vars.RENDER_SERVICE_ID }}
      image: ghcr.io/${{ github.repository }}@${{ needs.image.outputs.digest }}
      environment: production
    secrets:
      render_api_key: ${{ secrets.RENDER_API_KEY }}
```

Example (a service built from this repository, at the pushed commit):

```yaml
jobs:
  deploy:
    uses: nikolareljin/ci-helpers/.github/workflows/render-deploy.yml@production
    with:
      service_id: ${{ vars.RENDER_SERVICE_ID }}
      commit: ${{ github.sha }}
      wait_seconds: 1800
      timeout_minutes: 40
      environment: production
    secrets:
      render_api_key: ${{ secrets.RENDER_API_KEY }}
```

Turn the service's own auto-deploy off when this workflow deploys it, or
each push deploys twice. A pull request can call the same job with
`dry_run: true`: it checks the settings and needs no key.

## railway-deploy.yml

Workflow: `.github/workflows/railway-deploy.yml`

Purpose: Point a [Railway](https://docs.railway.com) service at a container
image that is already in a registry, named by digest, and deploy it. The
project, the environment and the service must exist.

One job:

| Job | Holds | Does |
|---|---|---|
| `deploy` | `contents: read`; one step gets the `railway_token` secret | Checks out nothing of the caller's and runs none of its code. Checks the settings, then runs `scripts/railway_deploy.sh` |

Inputs:

- `project_id` (string, required) - the ID of the Railway project, a lowercase UUID
- `environment_id` (string, required) - the ID of the environment in the project
- `service_id` (string, required) - the ID of the service
- `image` (string, required) - the image, named by digest: `[<registry>/]<repository>@sha256:<digest>`. A tag is refused
- `token_kind` (string, default `project`) - `project` sends the token as `Project-Access-Token`; `account` sends an account or workspace token as `Authorization: Bearer`
- `wait_seconds` (number, default `900`) - how long the deployment is watched, from 30 to 3000. After that the job fails and Railway goes on
- `dry_run` (boolean, default `false`) - check the settings; the step with the token is skipped, no token is needed and Railway is not contacted
- `environment` (string, default `""`) - a GitHub Environment for the job; not used by a dry run
- `concurrency_key` (string, default `""`) - deploys to one service run one at a time and are never cancelled; a key replaces `<environment_id>/<service_id>` in the group name
- `runner` (string, default `ubuntu-latest`) - Linux or macOS with a `/usr/bin/python3` that is 3.8 or later
- `timeout_minutes` (number, default `30`) - give it more than `wait_seconds`

Secrets:

- `railway_token` - a project token of the environment (project Settings, Tokens), or an account or workspace token with `token_kind: account`. Needed only by a run that deploys. Pass it by name, never with `secrets: inherit`

```yaml
jobs:
  deploy:
    uses: nikolareljin/ci-helpers/.github/workflows/railway-deploy.yml@production
    with:
      project_id: ${{ vars.RAILWAY_PROJECT_ID }}
      environment_id: ${{ vars.RAILWAY_ENVIRONMENT_ID }}
      service_id: ${{ vars.RAILWAY_SERVICE_ID }}
      image: ghcr.io/owner/web@${{ needs.build.outputs.digest }}
      environment: production
    secrets:
      railway_token: ${{ secrets.RAILWAY_TOKEN }}
```

Outputs: `deployed` (`true` when this run started a deployment of the image
and Railway reported it `SUCCESS` or `SLEEPING`), `target`
(`<project_id>/<environment_id>/<service_id>`), `deployment_id` (the
deployment this run started, empty when none was), `url` (the service's
Railway domain as `https://...`, empty when nothing was deployed or the
service has none).

The IDs are identifiers, not credentials. Keep them in `vars`.

### No Railway CLI

`railway up` uploads the repository and builds it on Railway: the image a
pull request built and scanned is not the one that runs. The CLI is also a
downloaded binary that reads its login from `~/.railway` and
`RAILWAY_TOKEN`. Here the image is built and pushed by the caller's own job,
and the deploy names its digest.

`scripts/railway_api.py` sends these GraphQL requests to
`https://backboard.railway.com/graphql/v2`, and no other:

1. `serviceInstance(serviceId, environmentId)`: the service, its project and its source.
2. `serviceInstanceUpdate(serviceId, environmentId, input: {source: {image}})`: the image, unless the service names it already.
3. `serviceInstance` again: the source names the image, and `numReplicas` and `region` are what they were before the update.
4. `serviceInstanceDeployV2(serviceId, environmentId)`: a deployment, and its ID.
5. `deployment(id)` until it is `SUCCESS` or `SLEEPING`, `FAILED`, `CRASHED`, `REMOVED`, `REMOVING` or `SKIPPED`, or `wait_seconds` is over.

The process reads no file of the runner, starts no other program and
follows no redirect. No input, variable or answer changes the host. TLS
certificates are checked against the system's trust store. The token is
never an argument, never printed and never written to a file; the process
starts from an emptied environment with a `PATH` that holds no program and
a private `HOME` removed on exit.

| Case | Effect |
|---|---|
| The service is in another project | The job fails before any write |
| The service builds from a GitHub repository | The job fails before any write: setting an image would replace that source |
| A read gets no answer, a 429 or a 5xx | It is tried four times |
| The image update gets no answer or a 5xx | It is tried again: it names its value. When the last try gets no clear answer, the service is read, and a source that names the image counts |
| Starting the deployment gets no answer, a 5xx or a redirect | It is not sent again. The job fails and says Railway may have started one |
| Railway answers a GraphQL error | The job fails with Railway's message. On starting the deployment it also says Railway may have started one: Railway answers an internal error the same way |
| The image update changes `numReplicas` or `region` | No deployment is started. The job fails, names both settings, and says to restore them in Railway. `multiRegionConfig` cannot be read back, so it is not compared |
| Railway starts a deployment on the image update by itself | Not seen: setting the source does not deploy. If it did, the deployment this job starts replaces it and is the one watched |
| The deployment ends `FAILED`, `CRASHED`, `REMOVED`, `REMOVING` or `SKIPPED` | The job fails and names the deployment |
| The deployment takes longer than `wait_seconds` | The job fails. Railway goes on with it |
| The service names the image already | No update is sent; the service is deployed again |

Nothing of the service but its source image changes: its variables, its
replicas, its domains and its start command stay as they are. An image in a
private registry is pulled with the credentials the service already holds;
this workflow does not set them.

## notify.yml

Workflow: `.github/workflows/notify.yml`

Purpose: post the status of a run to a Slack incoming webhook or to any
https endpoint that takes JSON. The notification names the repository, the
ref, the commit, the workflow, the run URL and the status, plus `message`.

Two jobs:

| Job | Holds | Does |
|---|---|---|
| `gate` | nothing | Checks `status` and `format`, and reads the webhook only as `secrets.webhook_url != ''`. With no webhook it writes a notice and the run passes |
| `notify` | `contents: read`; one step is handed `webhook_url` | Runs only with a webhook. Checks out nothing of the caller's and runs none of its code. Runs `scripts/notify_webhook.py` |

Inputs:

- `status` (string, required) - `success`, `failure` or `cancelled`. Anything else fails the `gate` job
- `message` (string, default `""`) - text under the status line, at most 2000 characters
- `channel` (string, default `""`) - `#name` or `@name`, sent as `channel`. Slack's current incoming webhooks post to the channel they were made for and ignore it
- `format` (string, default `slack`) - `slack`: a Slack incoming webhook on `hooks.slack.com`, mrkdwn text. `generic`: any https host with a public address, a flat JSON object with `status`, `repository`, `ref`, `sha`, `workflow`, `run_url`, `message` and, when set, `channel`

Secret, optional. Pass it by name, never with `secrets: inherit`:

- `webhook_url` - the webhook URL. It is a secret, not an input: the URL is the webhook's only credential, and an input is written to the run log. Unset or empty: nothing is sent and the run passes

Output: `sent` (`true` when the webhook answered 2xx, else `false`).

### What is sent, and how

The body is built with `json.dumps`, so a branch name, a workflow name or
`message` cannot add a field or break the JSON. For Slack, `&`, `<` and `>`
in each value are escaped, so none of them can add a link or a
`<!channel>` mention. Control characters other than a newline or a tab,
C1 controls included, line separators and format characters (bidi
overrides, zero-width and tag characters) become `?`.

`format: slack` takes `https://hooks.slack.com/services/...` only.
`format: generic` takes an https URL with an ASCII host name or IPv4
address and an optional port; a user part, a fragment or a `..` segment is
refused. The host must resolve to public addresses only: loopback,
private, link-local (the runner's metadata service at `169.254.169.254`),
shared, reserved and multicast addresses are refused in any spelling, and
the request goes to the address that was checked. TLS is verified, a
redirect is not followed, the body is capped at 32 KiB and the answer at
64 KiB. Only a 429 is tried again, after its
`Retry-After`, up to three times; a 5xx, no answer or another 4xx fails the
`notify` job. The URL, its path and its query are blanked in every message
the script prints.

A notification leaves the run for another host. Never put scan output in
`message`: `scripts/check_scan_egress.py` refuses a scan workflow that calls
`notify.yml`.

Example (tell Slack when the build fails):

```yaml
name: CI
on:
  push:
    branches: [ main ]

jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          persist-credentials: false
      - run: make test

  notify:
    needs: build
    if: ${{ failure() || cancelled() }}
    uses: nikolareljin/ci-helpers/.github/workflows/notify.yml@production
    with:
      status: ${{ needs.build.result }}
      message: "main is red"
    secrets:
      webhook_url: ${{ secrets.SLACK_WEBHOOK_URL }}
```

`needs.<job>.result` is `success`, `failure`, `cancelled` or `skipped`;
pass it only from a job that ran, as the `if:` above does. For a generic
endpoint, add `format: generic`.

## coverage-upload.yml

Workflow: `.github/workflows/coverage-upload.yml`

Purpose: upload coverage reports to Codecov with the Codecov CLI. No
third-party action runs: the CLI is one binary, pinned by version and
sha256.

The reports come from an artifact that a test job of the same run uploaded
with `actions/upload-artifact`. The workflow checks out nothing of the
caller's and runs none of its code.

Two jobs:

| Job | Holds | Does |
|---|---|---|
| `gate` | nothing | Checks `artifact_name`, and reads the token only as `secrets.codecov_token != ''`. With no token it writes a notice and the run passes |
| `upload` | `contents: read`; one step is handed `codecov_token` | Runs only with a token or in a dry run. Installs the pinned CLI, downloads the artifact, checks every path, flag and setting, then runs `codecov upload-process` |

Inputs:

- `artifact_name` (string, required) - the artifact a test job of this run uploaded: letters, digits, `.`, `_` and `-`
- `files` (string, default `""`) - report paths inside the artifact, one per line or comma-separated, such as `coverage.xml` or `lcov.info`. Each is a path, not a glob, of letters, digits, `.`, `_`, `/` and `-`. Empty: every file in the artifact, at most 50
- `flags` (string, default `""`) - Codecov flags, comma-separated or one per line. Each is letters, digits, `_`, `.` and `-`, at most 45 characters
- `name` (string, default `""`) - a name for the upload, shown in Codecov: letters, digits, `.`, `_`, `/` and `-`, at most 100
- `fail_on_error` (boolean, default `false`) - `true`: a failed upload fails the run. `false`: it writes a warning and the run passes
- `dry_run` (boolean, default `false`) - install the CLI, download the artifact and check everything; the step with the secret is skipped and Codecov is not contacted. Needs no token
- `runner` (string, default `ubuntu-latest`) - the `upload` job: Linux x86_64 or macOS, with `curl` and `sha256sum` or `shasum`. Linux arm64 fails before a download: Codecov publishes no signed checksum for it
- `timeout_minutes` (number, default `10`) - the `upload` job

Secret, optional. Pass it by name, never with `secrets: inherit`:

- `codecov_token` - the repository upload token from Codecov. Unset or empty: nothing is uploaded and the run passes. A pull request from a fork and a Dependabot run get no secrets, so they take this path

Outputs: `uploaded` (`true` when Codecov took the upload, else `false`) and
`files` (the number of coverage files checked; empty when the `upload` job
was skipped).

### The Codecov CLI is pinned

`toolchain-pins.env` holds `CODECOV_CLI_VERSION` and one sha256 per
platform. `scripts/install_codecov.sh` downloads the binary of that release
from GitHub, checks it against the pinned sha256 and only then makes it
executable, in a private directory. A download with another digest fails
the job and leaves nothing. No checksums file is fetched beside the binary,
and no install script from the vendor runs. A platform without a pin
(Windows) is refused before any download.

### What the CLI is given

`files` and `flags` are text. Every name in the artifact, and each path, is
letters, digits, `.`, `_`, `/` and `-` only, so no `::` or `##[` reaches the
log as a workflow command; the listing is also printed between
`::stop-commands::`. An absolute path, a `..` segment, a name that starts
with `-`, a directory, an empty file and a path that is not in the artifact
are refused, and so is an artifact that holds a symlink. Each path and each flag reaches the CLI as
one `--file=` or `--flag=` argument; nothing is run through a shell.

The CLI searches for no report (`--disable-search`), runs no plugin
(`--plugin=noop`: no gcov, no coverage.py) and reads no `codecov.yml` on
the runner. It starts in an empty directory, which is also its network
root, with a private `HOME` that is removed afterwards. Codecov reads the
repository's `codecov.yml` on its side. The upload carries no list of the
repository's files: write reports with paths relative to the repository
root, or map them with `fixes` in `codecov.yml`.

The token reaches the CLI as `CODECOV_TOKEN` in its environment, in one
step. It is never an argument and never printed.

The commit is the pull request's head on `pull_request`, and `github.sha`
otherwise; the branch, the pull request number and the run URL go with it.
Call the workflow from the workflow that ran the tests: the artifact is
looked up in the same run.

Example (tests in one job, the upload in the next):

```yaml
name: CI
on:
  push:
    branches: [ main ]
  pull_request:

jobs:
  test:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          persist-credentials: false
      - run: pytest --cov --cov-report=xml
      - uses: actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9 # v7.0.2
        with:
          name: coverage
          path: coverage.xml
          retention-days: 1

  coverage:
    needs: test
    permissions:
      contents: read
    uses: nikolareljin/ci-helpers/.github/workflows/coverage-upload.yml@production
    with:
      artifact_name: coverage
      files: coverage.xml
      flags: unit
    secrets:
      codecov_token: ${{ secrets.CODECOV_TOKEN }}
```

A caller of `node.yml`, `react.yml`, `python.yml`, `go.yml`, `rust.yml`,
`java.yml` or `csharp.yml` calls the coverage preset of the same name
instead (`node-coverage.yml` and the others): it saves the artifact and
calls this workflow. See [Coverage upload](presets.md#coverage-upload).

## ci-coverage.yml

Workflow: `.github/workflows/ci-coverage.yml`

Purpose: the CI engine the coverage presets (`node-coverage.yml` and the
others, see [Coverage upload](presets.md#coverage-upload)) call where the
plain presets call `ci.yml`. It runs the same command steps in
the same order (install, lint, test, build, Docker, E2E, extra) and then
saves the coverage reports named by `coverage_files` as an artifact for
[`coverage-upload.yml`](#coverage-uploadyml).

It differs from `ci.yml` in three ways:

- Every setup action has its cache off, and it has no `cache` input. The
  job that follows holds the Codecov token and sends this job's artifact,
  and a job that feeds one restores no cache (see
  [Cache Trust](SECURITY.md#cache-trust)).
- It installs Node, Java, .NET, Python, Go and Rust only, and has no
  database or `extra_env` input.
- It declares no secret. The job holds `contents: read`.

Inputs:

- `coverage_files` (string, required) - the reports the commands write, relative to `working_directory`, one per line or comma-separated, such as `coverage.xml` or `coverage/lcov.info`. Each is a path, not a glob, of letters, digits, `.`, `_`, `/` and `-`. At least one, at most 50
- `runner` (string, default `ubuntu-latest`), `working_directory` (string, default `.`), `concurrency_key` (string, default `""`), `fetch_depth` (number, default `0`), `submodules` (string, default `false`) and `timeout_minutes` (number, default `20`) - as in [`ci.yml`](#ciyml)
- `node_version`, `java_version`, `dotnet_version`, `python_version`, `go_version`, `rust_toolchain` and `rust_components` (string, default `""`) - as in `ci.yml`
- `install_command`, `lint_command`, `test_command`, `build_command`, `docker_command`, `e2e_command` and `extra_command` (string, default `""`) - as in `ci.yml`

Output: `artifact`, the name of the artifact that holds the reports
(`coverage-<run id>-<attempt>-<random>`), each at its `coverage_files`
path. Pass it to `coverage-upload.yml` as `artifact_name`, and the same
`coverage_files` text as `files`.

### What is saved

`coverage_files` is text. `scripts/coverage_stage.sh` checks it before the
first command runs: an absolute path, a `..` segment, a name that starts
with `-`, any character outside letters, digits, `.`, `_`, `/` and `-`, an
empty list and more than 50 paths are refused, so a setting the upload
would refuse costs no test run.

After the last command it checks each report on disk. The commands wrote
them, so nothing about them is trusted: a report that was not written, a
symlink, a path that goes through a symlink, a directory, an empty file,
a file over 100 MiB and a file that resolves outside `working_directory`
fail the job, and so does a `working_directory` that resolves outside the
checkout. Only the named files are copied, with `cp -P`, to a directory
outside the checkout, which must hold regular files and directories only
afterwards. That copy passes the publication check and is uploaded with `retention-days: 1`.

Example (the engine and the upload called directly; a coverage preset
does the same):

```yaml
jobs:
  ci:
    permissions:
      contents: read
    uses: nikolareljin/ci-helpers/.github/workflows/ci-coverage.yml@production
    with:
      go_version: go.mod
      test_command: go test -coverprofile=coverage.out ./...
      coverage_files: coverage.out

  coverage:
    needs: ci
    permissions:
      contents: read
    uses: nikolareljin/ci-helpers/.github/workflows/coverage-upload.yml@production
    with:
      artifact_name: ${{ needs.ci.outputs.artifact }}
      files: coverage.out
    secrets:
      codecov_token: ${{ secrets.CODECOV_TOKEN }}
```

## docs-refresh.yml

Workflow: `.github/workflows/docs-refresh.yml`

Purpose: after a merge, regenerate a repository's documentation with
[docforge](https://github.com/nikolareljin/docforge) and publish the
result: as a pull request (the default), as a commit on the branch, or to
another repository. When the generated files equal what the branch holds,
nothing is committed, pushed or opened.

Three jobs:

| Job | Holds | Does |
|---|---|---|
| `gate` | `contents: read`, no secret | Checks every input and the event. Checks out nothing of the caller's |
| `generate` | `contents: read`; one step is handed `docforge_api_key` | Checks out the caller without a credential, installs the pinned docforge and runs it once per line of `source_dirs`. No token that can write to a repository is in this job |
| `publish` | `contents: write`, `pull-requests: write`; `target_token` or the job's token | Runs no docforge code. Checks the generated files, commits them to a fresh checkout of the target, pushes and, in `pr` mode, opens the pull request |

Inputs:

- `docforge_ref` (string, default `""`) - empty: the docforge release pinned in `toolchain-pins.env`. Otherwise a full commit id of the docforge repository, 40 lower-case hex digits. A tag, a branch name and a short id are refused, and so is a commit in the history of no tag and not of the default branch of that repository
- `checkout_ref` (string, default `""`) - the commit, branch or tag of the calling repository to document. Empty: the commit of the event
- `fetch_depth` (number, default `50`) - history for the checkout; docforge reads the last 30 commit subjects
- `source_dirs` (string, default `.`) - directories to document, one per line, relative to the repository root. docforge runs once per line
- `output_dirs` (string, default `docs`) - where the generated files go in the target repository, one directory per line. Line N belongs to line N of `source_dirs`; `.` is the repository root
- `config` (string, default `""`) - the docforge config file, relative to each source directory. Empty: the first of `.docforge.yml`, `.docforge.yaml`, `docforge.yml` and `docforge.yaml` there, and docforge's defaults without one
- `only` (string, default `""`) - `developer`, `user` or `both`. Empty: `output.generate` of the config
- `allow_custom_endpoint` (boolean, default `false`) - `true` lets the config name any `ai.provider` and `ai.base_url`, so whoever can change the config chooses where the provider key goes
- `include` (string, default `""`) - glob patterns, one per line, matched against `<output dir>/<file>`; `*` also matches `/`. Empty: every generated file
- `exclude` (string, default `""`) - glob patterns for generated files to leave out
- `update_mode` (string, default `pr`) - `pr`: commit on `pr_branch` and open a pull request. `commit`: commit on the branch itself and push it
- `target_repository` (string, default `""`) - `owner/repo` that receives the files. Empty: the calling repository. Another repository needs `target_token`
- `target_branch` (string, default `""`) - the branch that receives the commit or the pull request. Empty: the default branch
- `pr_branch` (string, default `docs/docforge-refresh`) - `pr` mode: the branch the pull request comes from. Each run replaces it, so keep nothing else on it. It is replaced only when its head is an earlier commit of this workflow; the default branch is never replaced
- `pr_title` (string, default `docs: refresh generated documentation`) - the pull request title
- `pr_body` (string, default `""`) - the pull request text. Empty: one line naming docforge and the commit it read
- `commit_message` (string, default `docs: refresh generated documentation`) - the commit message
- `commit_user_name` (string, default `github-actions[bot]`) - author and committer name
- `commit_user_email` (string, default `41898282+github-actions[bot]@users.noreply.github.com`) - author and committer email
- `dry_run` (boolean, default `false`) - generate, check and commit in the runner's checkout; nothing is pushed and no pull request is opened
- `runner` (string, default `ubuntu-latest`) - the `gate` and `generate` jobs
- `publish_runner` (string, default `ubuntu-latest`) - the job that holds the write token
- `timeout_minutes` (number, default `20`) - applied to the `generate` and `publish` jobs

Secrets, both optional. Pass them by name, never with `secrets: inherit`:

- `docforge_api_key` - the key of the provider `.docforge.yml` names in `ai.provider`. docforge gets it as `DOCFORGE_API_KEY`
- `target_token` - a token with contents write (and pull requests write, for `pr` mode) on the target repository. Required when `target_repository` is another repository. Without it the job's own token is used

Outputs: `skipped`, `changed`, `files`, `pushed`, `sha` and
`pull_request_url`.

### The docforge contract

docforge is fetched with git at the commit pinned in `toolchain-pins.env`
(`DOCFORGE_COMMIT`), and its Python packages are installed from
`scripts/docforge/requirements.txt`, each checked against its sha256,
wheels only (`scripts/install_docforge.sh`). A commit named in
`docforge_ref` is fetched the same way, runs with the same pinned
packages, and is the caller's to vouch for. Either commit must be in the
history of a tag or of the default branch of the docforge repository:
GitHub also serves a commit that exists only in a fork, and that one is
refused.

For each line of `source_dirs` the workflow runs, from the repository
root:

```text
generate.py --repo-path <source dir> --output-dir <a directory outside the checkout> [--config <absolute path of the config>] [--only <only>]
```

The config is `config` in the source directory, or without the input the
first of `.docforge.yml`, `.docforge.yaml`, `docforge.yml` and
`docforge.yaml` there. It is resolved once to its real path inside the
checkout: the check below reads that file and docforge gets the same
path, so a config of the same name elsewhere in the checkout is not read.
A source directory with none of the four runs on docforge's defaults.

docforge reads its settings from the config file: the provider and the
model (`ai`), the context sections it collects (`context.sections`) and
which documents it writes (`output.generate`, `output.notebooklm`). It
writes `DEVELOPER.md`, `USER_GUIDE.md` and `NOTEBOOKLM.md`. It has no
option to include or exclude source paths: `include` and `exclude` choose
which generated files are published.

The provider key is the one credential docforge gets. It starts with
`PATH`, a private `HOME`, `LANG`, `GITHUB_ACTION_PATH` and
`DOCFORGE_API_KEY` in its environment, and nothing else of the job's.
docforge falls back to `DOCFORGE_API_KEY` for `github`, `groq`,
`anthropic`, `together`, `openrouter` and `openai_compat`. For `github`
(its default provider, GitHub Models) pass a token with `models: read`.
Two docforge features do not work here: the `bedrock` provider, which
reads AWS credentials this workflow does not pass, and the NotebookLM
upload, whose packages are not installed.

The config file is part of the tree docforge reads, and its `ai.base_url`
decides which host receives the key. Before docforge starts, each source
directory is checked (`scripts/docforge/check_source.py`):

- the config may hold only the keys docforge 0.1.0 reads: `project`
  (`name`, `description`, `language`), `ai` (`provider`, `model`,
  `max_tokens`, `base_url`, `aws_region`, `aws_profile`), `context`
  (`max_context_kb`, `sections`), `output` (`dir`, `generate`,
  `notebooklm`), `prompts` (`developer`, `enduser`) and
  `notebooklm_upload`. Any other key, at the top level or in a section,
  is refused, as is a value of another type, a `context.sections` entry
  that is not one of docforge's ten section names, and
  `notebooklm_upload.enabled` other than `false`. `output.dir` must be
  relative, without `..`, and is never used: the workflow passes
  `--output-dir`.
- `ai.provider` must be `github`, `groq`, `anthropic`, `together` or
  `openrouter`, and `ai.base_url` empty or that provider's own host.
  `openai_compat`, `ollama` and any other host need
  `allow_custom_endpoint: true`.
- a `prompts` path must be relative, without `..`, and a regular file
  inside the checkout: docforge sends it to the provider. The same holds
  for the path with `vendor/docforge/` removed, which docforge also
  tries, and for the default `vendor/docforge/prompts/*.md` paths.
- no symlink under the source directory may point to a directory or
  resolve outside that source directory: docforge follows it and sends
  the file, `/proc/self/environ` and other files of the checkout included.

Document only a ref whose content is trusted: the default, the pushed
commit, is; a `checkout_ref` that names a pull request head is not. The
generated text is model output: `pr` mode puts a review between it and the
branch, `commit` mode does not.

### What is published, and with which token

The sha256 manifest guards the artifact between jobs only: docforge runs
in the `generate` job and could rewrite the tarball and the manifest
alike. The `publish` job trusts neither for content and takes only regular
`.md` files with plain names from docforge's output directory, at most 20 per root and 5 MiB each; anything
else docforge wrote fails the run. Each file is copied to
`<output dir>/<name>` in a fresh checkout of the target branch. A symlink
in that path, or at the file, is refused, and so is a path the target
repository ignores. Files are added or overwritten; a file docforge no
longer writes stays in the target until it is removed by hand.

The token is `target_token` when it is passed, else the job's own token.
With the job's own token the calling job must grant `contents: write` and
`pull-requests: write`, and `pr` mode needs the repository setting "Allow
GitHub Actions to create and approve pull requests". A push or a pull
request made with the job's own token starts no workflow run, so required
checks do not run on that pull request; pass a `target_token` of an app
or a user when they must.

The push goes through the library's outbound publication guard
(`scripts/publication_guard.sh`), like every other push of this
library.

### Failure modes

| What is wrong | Where it stops |
|---|---|
| The run is a `pull_request`, `pull_request_target`, `workflow_run` or any event other than `push`, `workflow_dispatch` and `schedule` | `gate`, before docforge is fetched |
| `docforge_ref` is a tag, a branch or a short id | `gate` |
| A path with `..`, an absolute path, a `.git` segment, or a pattern with characters other than letters, digits, `.`, `_`, `-`, `/`, `*` and `?` | `gate` |
| `source_dirs` and `output_dirs` have different line counts, or two lines of `output_dirs` are equal | `gate` |
| No `docforge_api_key`, a key the provider refuses, or a provider the runner cannot reach | `generate`, in docforge, with its message |
| A `config` that is not in the source directory | `generate`, before docforge starts |
| A config with a key docforge 0.1.0 does not read, one that sends the key to another host, a `prompts` path outside the checkout, or a symlink to a directory or out of the source directory | `generate`, before docforge starts |
| A `docforge_ref`, or a pin, that is in the history of no tag and not of the default branch of the docforge repository | `generate`, before docforge is checked out |
| docforge writes nothing, or something that is not a plain `.md` file | `generate` |
| `target_repository` is another repository and `target_token` is not passed | `publish`, before any checkout |
| `include` and `exclude` leave no file to publish | `publish` |
| The token cannot push, or a ruleset requires a pull request in `commit` mode | `publish`, at the push; nothing is published |
| `pr_branch` is the default branch of the target, or exists with a head commit that is not this workflow's (another author email or first line than `commit_user_email` and `commit_message`) | `publish`, at the push; the branch is left as it is |
| The token cannot open a pull request | `publish`, after the push: the branch is on the remote and the message names the setting |

In `commit` mode a branch that moved during the run gets the commit
replayed on top, up to three attempts; a change to the same file on the
branch fails the run.

### The run after a refresh

A push made with `target_token` starts the calling workflow again, and so
does merging the pull request. The `gate` job skips that run (`skipped` is
`true`) when the pushed head commit is the documentation commit: its
first line is the first line of `commit_message` or is `pr_title`, with
or without a ` (#N)` suffix, or it is the merge commit of `pr_branch`.
Add `paths-ignore` for the output directories as well, as in the example:
with it, the run is not started at all.

Example (a pull request with refreshed docs after each merge to `main`):

```yaml
name: Docs
on:
  push:
    branches: [ main ]
    paths-ignore:
      - "docs/DEVELOPER.md"
      - "docs/USER_GUIDE.md"
      - "docs/NOTEBOOKLM.md"

jobs:
  refresh:
    permissions:
      contents: write
      pull-requests: write
    uses: nikolareljin/ci-helpers/.github/workflows/docs-refresh.yml@production
    secrets:
      docforge_api_key: ${{ secrets.DOCFORGE_API_KEY }}
```

Example (two roots, committed straight to a separate documentation
repository):

```yaml
jobs:
  refresh:
    permissions:
      contents: write
      pull-requests: write
    uses: nikolareljin/ci-helpers/.github/workflows/docs-refresh.yml@production
    with:
      source_dirs: |
        .
        services/api
      output_dirs: |
        app
        app/api
      exclude: "*/NOTEBOOKLM.md"
      update_mode: commit
      target_repository: owner/docs
      target_branch: main
    secrets:
      docforge_api_key: ${{ secrets.DOCFORGE_API_KEY }}
      target_token: ${{ secrets.DOCS_REPO_TOKEN }}
```

## Release Build Overview

Workflow: `.github/workflows/release-build.yml`

Purpose: Build release artifacts, optionally upload workflow artifacts, and publish a GitHub release on tag-driven flows.

See the detailed `release-build.yml` section later in this document for the full input list and examples, including Flutter APK releases.

## flutter-release.yml

Workflow: `.github/workflows/flutter-release.yml`

Purpose: Build Flutter Android/iOS artifacts and optionally upload to Google
Play and App Store Connect with fastlane.

Jobs:

| Job | Runs | Holds |
|-----|------|-------|
| `build` | the caller's build (`runner`) | nothing: `contents: read`, no secret |
| `sign-android` | when `build_android`; on `android_sign_runner` | the upload key and, with `deploy_google_play`, the Play service account |
| `upload-app-store` | when `deploy_app_store`; on `app_store_runner` | the `match_*` and App Store Connect secrets |

- `build` runs `android_build_command`, `ios_build_command` (when
  `build_ios` and not `deploy_app_store`) and `ios_archive_command` (when
  `deploy_app_store`), stages the files matching `android_artifact_path`
  (`.aab` or `.apk`, a plain name) and the archive at `ios_archive_path` (as
  one tarball), and uploads them with a sha256 manifest under
  `flutter-release-build-<run id>-<attempt>-<random>`, kept one day. It gets
  no keystore: `android/key.properties` is not written, so Gradle signs with
  the project's own release config (the Flutter template's is the debug key).
- `sign-android` and `upload-app-store` check out nothing of the caller's,
  check the artifact name, then check every file against the manifest
  (`scripts/artifact_parts.sh verify`) before they use it. They run only
  library scripts, the pinned Java (`actions/setup-java`), Ruby from the
  runner's tool cache (`scripts/setup_ruby.sh`) and fastlane installed by
  `scripts/install_fastlane.sh` from the library's
  `scripts/fastlane/Gemfile.lock`: frozen, rubygems.org only, every gem
  checked against the lockfile's sha256 by Bundler (`BUNDLER_VERSION`,
  itself checked against `BUNDLER_GEM_SHA256` in `toolchain-pins.env`), all
  installed before a secret is read.
- `sign-android` removes the build's signature from each `.aab`
  (`scripts/zip_strip_signature.py`), signs it with `jarsigner` and the
  upload key, verifies it, and uploads `android_artifact_name` (when
  `upload_artifacts`). Without the four keystore secrets the bundle is passed
  on as built, with a warning; with `deploy_google_play` that fails. With
  the four secrets set, an `.apk` fails the job (it needs `apksigner`):
  build an app bundle.
- With `deploy_google_play`, `sign-android` runs `fastlane supply` with the
  one signed `.aab`, `android_package_name`, `google_play_track` and
  `google_play_release_status`; metadata, images and changelogs are not
  uploaded.
- `upload-app-store` unpacks the archive (`scripts/safe_untar.py`: one
  `<name>.xcarchive`, no `..`, no absolute path, no link target with `..`), checks
  that its one app's `CFBundleIdentifier` is `ios_bundle_id`, fetches the
  App Store certificate and profile with `fastlane match appstore --readonly`
  into a keychain of its own (deleted on exit), writes `exportOptions.plist`
  (`app-store-connect`, manual signing, profile `match AppStore
  <ios_bundle_id>`, `ios_team_id`) and runs `xcodebuild -exportArchive`. It
  then uploads the IPA with `fastlane pilot upload` (`app_store_destination:
  testflight`) or `fastlane deliver` without metadata, screenshots or a
  review submission (`app_store`).
- fastlane runs from an empty directory with `FASTLANE_SKIP_UPDATE_CHECK`,
  `FASTLANE_OPT_OUT_USAGE` and `FASTLANE_HIDE_CHANGELOG` set and no
  `BUNDLE_GEMFILE` (`scripts/fastlane_run.sh`): no `Fastfile`, `Appfile`,
  `Matchfile`, `Pluginfile` or `Gemfile` of the caller is read, and no lane
  runs. Every value it gets is a checked input or a secret.
- The key files (keystore, Play JSON, App Store Connect key) are written
  under a 0700 directory the script removes on exit.
- Ruby: `ruby_version` is matched as `ruby/setup-ruby` matched it (`3` is
  the newest 3.y.z the tool cache holds, `3.4` the newest 3.4.z). The hosted
  images cache Ruby 3.2, 3.3, 3.4 and 4.0.
- Flutter comes from the official release archive through
  `scripts/setup_flutter.sh` from the library checkout, on every run; no
  third-party action. An empty `flutter_version` on the `stable` channel
  installs the release pinned in `toolchain-pins.env` (`FLUTTER_VERSION`),
  checked against both the pin and the manifest's sha256; an exact version
  or an `X.Y` prefix is checked against the manifest's sha256; `beta` or
  `dev` without a version is the newest of the channel. A channel name in
  `flutter_version` is read as the channel; `master` and `main` are refused.
  Nothing is cached (see [Cache trust](SECURITY.md#cache-trust)).

Inputs:

- `runner` (string, default `ubuntu-latest`; the `build` job. `macos-latest` for iOS)
- `working_directory` (string, default `"."`)
- `fetch_depth` (number, default `0`)
- `flutter_version` (string, default `""`; empty is the pinned release on `stable`, the newest on another channel; `3.47.9`, or `3.47` for the newest of that line)
- `flutter_channel` (string, default `stable`; `stable`, `beta` or `dev`)
- `java_version` (string, default `"17"`)
- `ruby_version` (string, default `"3.4"`; the upload jobs' Ruby for fastlane)
- `build_android` (boolean, default `true`)
- `build_ios` (boolean, default `false`)
- `deploy_google_play` (boolean, default `false`; needs `build_android: true`)
- `deploy_app_store` (boolean, default `false`; needs a macOS `runner`)
- `android_build_command` (string, default `flutter build appbundle --release`; shell code, run as written)
- `ios_build_command` (string, default `flutter build ipa --release`; shell code, run as written; not run when `deploy_app_store`)
- `ios_archive_command` (string, default `flutter build ipa --release --no-codesign`; shell code, run when `deploy_app_store`; must leave an unsigned archive at `ios_archive_path`)
- `ios_archive_path` (string, default `build/ios/archive/Runner.xcarchive`; relative to `working_directory`)
- `android_artifact_path` (string, default `build/app/outputs/bundle/release/*.aab`)
- `ios_artifact_path` (string, default `build/ios/ipa/*.ipa`)
- `upload_artifacts` (boolean, default `true`)
- `android_artifact_name` (string, default `flutter-android`; uploaded by `sign-android`)
- `ios_artifact_name` (string, default `flutter-ios`)
- `android_package_name` (string, default `""`; the application id, such as `com.example.app`; required by `deploy_google_play`)
- `google_play_track` (string, default `internal`; `internal`, `alpha`, `beta`, `production` or a custom track of `[a-z0-9_:-]`)
- `google_play_release_status` (string, default `completed`; `completed`, `draft`, `halted` or `inProgress`)
- `android_sign_runner` (string, default `ubuntu-latest`; the `sign-android` job)
- `ios_bundle_id` (string, default `""`; required by `deploy_app_store`)
- `ios_team_id` (string, default `""`; the 10-character Apple team id; required by `deploy_app_store`)
- `app_store_destination` (string, default `testflight`; `testflight` runs `pilot upload`, `app_store` runs `deliver`)
- `app_store_runner` (string, default `macos-latest`; the `upload-app-store` job)
- `timeout_minutes` (number, default `60`) - the `build` job's timeout; the
  default covers a cold Flutter build on a macOS runner.

Secrets:

- `android_keystore_base64`, `android_keystore_password`, `android_key_alias`, `android_key_password` (the upload key; all four or none; required by `deploy_google_play`)
- `google_play_service_account_json` (required by `deploy_google_play`)
- `app_store_connect_api_key_base64`, `app_store_connect_key_id`, `app_store_connect_issuer_id` (required by `deploy_app_store`)
- `match_git_url`, `match_password` (required by `deploy_app_store`: the `match` storage repository and its passphrase)
- `match_git_basic_authorization` (optional, base64 `user:token` for a private `match` repository)

Example (Android build + Play Store deploy):

```yaml
jobs:
  release:
    uses: nikolareljin/ci-helpers/.github/workflows/flutter-release.yml@production
    with:
      working_directory: "apps/mobile"
      build_android: true
      deploy_google_play: true
      android_package_name: com.example.app
      google_play_track: internal
    secrets:
      android_keystore_base64: ${{ secrets.ANDROID_KEYSTORE_BASE64 }}
      android_keystore_password: ${{ secrets.ANDROID_KEYSTORE_PASSWORD }}
      android_key_alias: ${{ secrets.ANDROID_KEY_ALIAS }}
      android_key_password: ${{ secrets.ANDROID_KEY_PASSWORD }}
      google_play_service_account_json: ${{ secrets.GOOGLE_PLAY_SERVICE_ACCOUNT_JSON }}
```

Example (iOS build + TestFlight upload, macOS runner):

```yaml
jobs:
  release:
    uses: nikolareljin/ci-helpers/.github/workflows/flutter-release.yml@production
    with:
      runner: macos-latest
      working_directory: "apps/mobile"
      build_android: false
      deploy_app_store: true
      ios_bundle_id: com.example.app
      ios_team_id: ABCDE12345
    secrets:
      app_store_connect_api_key_base64: ${{ secrets.APP_STORE_CONNECT_API_KEY_BASE64 }}
      app_store_connect_key_id: ${{ secrets.APP_STORE_CONNECT_KEY_ID }}
      app_store_connect_issuer_id: ${{ secrets.APP_STORE_CONNECT_ISSUER_ID }}
      match_git_url: ${{ secrets.MATCH_GIT_URL }}
      match_password: ${{ secrets.MATCH_PASSWORD }}
      match_git_basic_authorization: ${{ secrets.MATCH_GIT_BASIC_AUTHORIZATION }}
```

## dependency-audit.yml

Workflow: `.github/workflows/dependency-audit.yml`

Purpose: Run the per-language dependency auditors a project's lockfiles call
for, with one severity threshold for all of them.

| Auditor | Selected by | Tool |
|---|---|---|
| `npm` | `package-lock.json`, `npm-shrinkwrap.json` | `npm audit --package-lock-only` |
| `pnpm` | `pnpm-lock.yaml` | `pnpm audit`, `PNPM_VERSION` and `PNPM_SHA512` through corepack |
| `pip` | `requirements.txt`, every line pinned | pip-audit `--no-deps`, `PIP_AUDIT_VERSION` |
| `cargo` | `Cargo.lock` | cargo-audit, `CARGO_AUDIT_VERSION` |
| `composer` | `composer.lock` | `composer audit --locked` |
| `bundler` | `Gemfile.lock` | bundle-audit, `BUNDLER_AUDIT_VERSION` |

The auditors are pinned in the library's `toolchain-pins.env`. bundle-audit
and the one gem it needs (thor) are downloaded from rubygems.org and checked
against `BUNDLER_AUDIT_GEM_SHA256` and `THOR_GEM_SHA256` before they are
installed. npm, corepack, pipx, cargo, composer and gem are the runner's.

No project code runs. Each auditor reads copies of the lockfiles in a
directory under `RUNNER_TEMP`, so a `setup.py`, a Composer plugin or script, a
`.cargo/config.toml`, an `.npmrc` or a `packageManager` field has nothing to
act on. pip-audit reads `requirements.txt` with `--no-deps --disable-pip` and
installs nothing, so every line must be a requirement with a version
specifier, optional `; markers` and `--hash=algo:hex`. Any other line (an
option such as `-r` or `--index-url`, a URL, a path) fails the job, and a
requirement pip-audit cannot audit (a URL, a package not on PyPI) is an
`unknown` finding. A project with only
`pyproject.toml` is not audited (`auto` skips it, `auditors: pip` fails).
composer runs with `--no-plugins --no-scripts`, `cargo install` with its own
`CARGO_HOME`, and pnpm is the pinned version, its download checked against
`PNPM_SHA512`, with the pnpmfile ignored, the registry set to
registry.npmjs.org and no `pnpm-workspace.yaml`. An auditor's environment is
an allowlist (`PATH`, `HOME`, locale, temp and proxy settings): no `GITHUB_*`
variable and no token reaches it.

Severity comes from each auditor's report: npm, pnpm and composer give one,
bundle-audit gives a criticality or a CVSS score, cargo-audit gives a CVSS
vector, which is scored when it is v3 (a v4 vector is not). pip-audit gives
none, and some advisories have no score: those findings are `unknown` and fail
the job unless `fail_on_unknown: false`.

The job asks for `contents: read` only, so a caller grants nothing new. It
exits non-zero on a finding at or above `severity`, and also when an auditor
does not run or `auto` finds no lockfile, so a green job always audited
something.

Inputs:

- `runner` (string, default `ubuntu-latest`)
- `working_directory` (string, default `"."`)
- `auditors` (string, default `auto`) -- `auto`, or a comma-separated list
  of the names above. A named auditor without its lockfile fails the job.
- `severity` (string, default `high`) -- `low`, `moderate`, `high` or
  `critical`; `medium` reads as `moderate`. Any other word fails the job.
- `fail_on_unknown` (boolean, default `true`)

The report is never a workflow artifact: the library's publication check
refuses scanner output. To see the findings in the Security tab, call
`dependency-audit-sarif.yml` instead.

```yaml
jobs:
  audit:
    permissions:
      contents: read
    uses: nikolareljin/ci-helpers/.github/workflows/dependency-audit.yml@production
    with:
      severity: high
```

## dependency-audit-sarif.yml

Workflow: `.github/workflows/dependency-audit-sarif.yml`

Purpose: `dependency-audit.yml` with its findings sent to code scanning from
the same job. Same auditors and exit codes.

Inputs:

- `runner` (string, default `ubuntu-latest`)
- `working_directory` (string, default `"."`)
- `auditors` (string, default `auto`) -- as in `dependency-audit.yml`.
- `severity` (string, default `high`) -- as in `dependency-audit.yml`.
- `fail_on_unknown` (boolean, default `true`) -- an `unknown` finding let
  through is also left out of the report.
- `category` (string, default `dependency-audit`) -- the code scanning
  category, so this report does not replace another tool's.

The report holds the findings that fail the job, located at the lockfile. It
is written under `RUNNER_TEMP`, outside the checkout, and uploaded with
`github/codeql-action/upload-sarif` only when the audit step reports that it
wrote it in this run (also when findings fail the job), so a
`dependency-audit.sarif` in the repository is never sent.

It is a separate workflow because it declares `security-events: write` (and
`actions: read`, which a private repository needs for the upload). A called
workflow's permissions are checked against the caller's when the call loads,
so callers of `dependency-audit.yml` grant `contents: read` only. A caller of
this one grants all three:

```yaml
jobs:
  audit:
    permissions:
      actions: read
      contents: read
      security-events: write
    uses: nikolareljin/ci-helpers/.github/workflows/dependency-audit-sarif.yml@production
    with:
      severity: high
```

## trivy-scan.yml

Workflow: `.github/workflows/trivy-scan.yml`

Purpose: Run Trivy filesystem scan with optional SARIF upload.

Trivy is the release binary pinned by version and sha256 in the library's
`scanner-pins.env`, downloaded and verified in the job; no third-party action.
The vulnerability database is fetched in its own step and the scan runs with
`--skip-db-update --skip-check-update --offline-scan`, and every Trivy call
passes `--disable-telemetry --skip-version-check`, so nothing is reported to
Aqua. The report holds the requested `severity` only.

Inputs:

- `runner` (string, default `ubuntu-latest`)
- `scan_path` (string, default `"."`)
- `format` (string, default `sarif`)
- `output` (string, default `trivy-results.sarif`)
- `severity` (string, default `CRITICAL,HIGH`)
- `ignore_unfixed` (string, default `"true"`)
- `vuln_type` (string, default `os,library`)
- `scanners` (string, default `vuln`) -- comma-separated Trivy scanners.
  `misconfig` reads Dockerfiles, compose files, Kubernetes manifests and
  Terraform; `secret` is Trivy's own secret scanner, which `gitleaks-scan.yml`
  already covers. The rulesets ship with the binary, so this costs a flag and
  not a tool:

  ```yaml
  with:
    scanners: vuln,misconfig
  ```
- `skip_dirs` (string, default `""`) -- comma-separated directories to leave
  out. Use it for fixtures that are wrong on purpose: a Security tab full of
  findings nobody is going to act on is one people stop reading.

**The caller must grant `security-events: write`, even with
`upload_sarif: false`.** This workflow declares that permission, and GitHub
compares a called workflow's declared permissions against the caller's when it
resolves the call -- before any job runs, and regardless of which steps would
have used it. A caller granting only `contents: read` is refused, and the
refusal arrives as a `startup_failure` with no annotation while every other
check stays green:

```yaml
jobs:
  trivy:
    permissions:
      contents: read
      security-events: write
    uses: nikolareljin/ci-helpers/.github/workflows/trivy-scan.yml@production
```
- `fail_on_findings` (boolean, default `false`)
- `upload_sarif` (boolean, default `true`)
- `upload_artifact` (boolean, default `false`)
- `artifact_name` (string, default `trivy-results`)

Example:

```yaml
jobs:
  trivy:
    uses: nikolareljin/ci-helpers/.github/workflows/trivy-scan.yml@production
    with:
      scan_path: "."
      fail_on_findings: true
      upload_artifact: true
```

## codeql-scan.yml

Workflow: `.github/workflows/codeql-scan.yml`

Purpose: Static analysis with CodeQL.

This is the one workflow here that runs CodeQL. `trivy-scan.yml` and
`security-weekly.yml` use `codeql-action` only for `upload-sarif`, to put other
tools' reports into the Security tab.

Inputs:

- `runner` (string, default `ubuntu-latest`)
- `languages` (string, default `""`) -- comma-separated: `actions`, `c-cpp`,
  `csharp`, `go`, `java-kotlin`, `javascript-typescript`, `python`, `ruby`,
  `rust`, `swift`. **Empty is refused.** CodeQL has no sensible default, and an
  analysis that found no source reports no findings, which reads exactly like a
  clean one.
- `build_mode` (string, default `""`) -- `none`, `autobuild` or `manual`. Left
  empty the action picks: `none` where it can, `autobuild` otherwise.
- `build_command` (string, default `""`) -- runs between init and analyse, for
  `build_mode: manual`.
- `config_file` (string, default `""`) -- a CodeQL config, for query selection
  and `paths` / `paths-ignore`.
- `queries` (string, default `""`) -- e.g. `security-extended`,
  `security-and-quality`.
- `diff_informed` (boolean, default `true`) -- **on a pull request CodeQL
  reports only alerts inside the diff.** It logs `Computing PR diff ranges` and
  says nothing about code the pull request did not touch. That is GitHub's
  default and usually what a reviewer wants, but it means a first run on an
  existing repository shows far less than expected, and a gate built on it will
  not fail for anything already in the tree. Set `false` to analyse everything
  on every event.
- `upload` (boolean, default `true`) -- file results in the Security tab. Turn
  it off to run the analysis without filing alerts.
- `fetch_depth` (number, default `0`), `timeout_minutes` (number, default `45`)

Outputs:
- `results` - total results across every report. Tells "no findings" apart from "nothing analysed" together with `rules`.
- `rules` - number of rules the analysis ran.

**The caller must grant three permissions, whether or not it uploads**, for the
reason described under `trivy-scan.yml`: the check is against what the called
workflow *declares*, at call resolution, before any job runs.

```yaml
jobs:
  codeql:
    permissions:
      contents: read
      security-events: write
      actions: read
    uses: nikolareljin/ci-helpers/.github/workflows/codeql-scan.yml@production
    with:
      languages: python
```

The run ends by printing how many results and rules each report carried.
`analyze` is content to produce an empty database, so "no findings" about a
language whose source was never located is the failure this preset is built to
avoid -- the count is there to be read.

## gitleaks-scan.yml

Workflow: `.github/workflows/gitleaks-scan.yml`

Purpose: Enforce Gitleaks checks without exporting scanner results.

Note: When findings are detected, the workflow prints a link to Leak-Lock for help
removing leaked credentials.

Inputs:

- `runner` (string, default `ubuntu-latest`)
- `scan_path` (string, default `"."`)
- `report_format` (string, default `sarif`)
- `output` (string, default `results.sarif`)
- `config_path` (string, default `""`)
- `fail_on_findings` (boolean, default `true`)
- `upload_artifact` (boolean, default `false`)
- `artifact_name` (string, default `gitleaks-report`)
- `gitleaks_version` (string, default `v8.30.1`) - release tag to download. Pin it for reproducible scans.
- `gitleaks_sha256` (string, default `""`) - sha256 of the release archive for the runner; required with any version other than `v8.30.1`, whose archive digests are pinned in the action; with `v8.30.1` it may only repeat the pinned digest, a different one is refused

Notes:

- `report_format`, `output` and `artifact_name` are deprecated and create no report.
  `upload_artifact: true` and `fail_on_findings: false` are refused.
- Failures identify Gitleaks and the branch and link
  https://nikolareljin.github.io/leak-lock/ for local Scan Repository and test runs.
  Results and report paths never appear in CI output.
- `scan_path` and `config_path` are honored. The scan
  runs a pinned `gitleaks` binary, verified against a sha256 held in
  `scanner-pins.env` (or `gitleaks_sha256`), not one fetched from the same release.
- Rules and `.gitleaksignore` are read from the pull request's base commit.
  gitleaks also reads the `.gitleaksignore` in the scanned tree on its own,
  so one that differs from the base's (added, extended, or a link) fails the
  scan; change the ignore list in its own pull request first.
- **In a git work tree the scan reads the repository's history**, so naming a
  subdirectory in `scan_path` does not narrow it -- every commit is still
  scanned. Outside a work tree the files under `scan_path` are scanned instead.
- A scan that examines nothing fails rather than reporting no findings. Two
  cases: a work tree whose history cannot be read, and a `scan_path` with
  nothing in it. A scan pointed at a generated directory that is empty -- an
  unpacked archive, a build output -- fails instead of reporting clean.

Example:

```yaml
jobs:
  gitleaks:
    uses: nikolareljin/ci-helpers/.github/workflows/gitleaks-scan.yml@production
    with:
      scan_path: "."
      fail_on_findings: true
      upload_artifact: false
```

## foxguard-scan.yml

Workflow: `.github/workflows/foxguard-scan.yml`

Purpose: Enforce Foxguard static-analysis checks without exporting scanner results.

Note: When findings are detected, the workflow prints a link to Leak-Lock for help
reproducing and fixing them locally.

Inputs:

- `runner` (string, default `ubuntu-latest`)
- `scan_path` (string, default `"."`)
- `severity` (string, default `medium`) - lowest severity that fails the scan: `low`, `medium`, `high` or `critical`
- `config_path` (string, default `""`) - foxguard config file, relative to the repository; read from the pull request's base commit
- `foxguard_version` (string, default `v0.14.2`) - release tag to download. Pin it for reproducible scans.
- `foxguard_sha256` (string, default `""`) - sha256 of the release binary for the runner; required with any version other than `v0.14.2`, whose binary digests are pinned in `scanner-pins.env`; with `v0.14.2` it may only repeat the pinned digest, a different one is refused
- `fail_on_findings` (boolean, default `true`) - `false` is refused

Notes:

- Failures identify Foxguard and the branch and link
  https://nikolareljin.github.io/leak-lock/ for local Scan Repository and test runs.
  Results, counts, rule ids, file paths and report paths never appear in CI output.
- The scan runs a pinned `foxguard` binary, verified against a sha256 held in
  the action (or `foxguard_sha256`), not one fetched from the same release.
- The scan reads the files under `scan_path`; `.` is the whole repository.
  The repository is checked out under `repo/` beside the library's own
  checkout, so the library's scripts are never under the scanned path.
- Configuration comes from the base commit of a pull request (`HEAD` on other
  events): `config_path`, or `.foxguard.yml` when present, and otherwise an
  empty config. A `.foxguard.yml` added or changed by the pull request is not
  read, and a config with a `baseline` entry is refused, so a pull request
  cannot silence what it adds. Inline `foxguard: ignore[...]` comments are the
  scanner's own and still apply; they are visible in the diff.
- A scan that reads no file fails rather than reporting no findings: foxguard
  skips files it cannot parse and hidden directories, so a `scan_path` holding
  only those is refused.

Example:

```yaml
jobs:
  foxguard:
    uses: nikolareljin/ci-helpers/.github/workflows/foxguard-scan.yml@production
    with:
      scan_path: "."
      severity: medium
```

## workflow-lint.yml

Workflow: `.github/workflows/workflow-lint.yml`

Purpose: Lint the caller's own workflows. A reusable workflow cannot see the
triggers of the workflow that calls it, so this runs in the caller's repository.

Inputs:

- `runner` (string, default `ubuntu-latest`) - Linux only: actionlint runs in Docker
- `workflows_path` (string, default `.github/workflows`) - directory of workflow files, relative to the repository
- `default_branch` (string, default `""`) - the one branch a `push` trigger may name beside `pull_request`; empty means the repository's default branch
- `concurrency` (string, default `warn`) - `warn` or `error` for a `pull_request` workflow with no concurrency group

Checks:

- actionlint, pinned by image digest (`ACTIONLINT_IMAGE` in `toolchain-pins.env`), shellcheck at warning and above.
- Error: a workflow on `pull_request` that also runs on `push` to any branch other than `default_branch` (a branch list, no branch filter, or `branches-ignore`). A push to a pull request branch starts it twice. A push limited to `tags` passes.
- Warning, or error with `concurrency: error`: a workflow on `pull_request` with no workflow-level `concurrency` and a job without one.

The trigger checks are `scripts/check_caller_workflows.py`; run it locally with
`python3 scripts/check_caller_workflows.py [--default-branch main] [--concurrency error] .github/workflows`.

Example:

```yaml
name: workflow-lint
on:
  pull_request:
  push:
    branches: [main]
permissions:
  contents: read
concurrency:
  group: ${{ github.workflow }}-${{ github.event_name == 'pull_request' && github.event.pull_request.number || github.run_id }}
  cancel-in-progress: ${{ github.event_name == 'pull_request' }}
jobs:
  lint:
    uses: nikolareljin/ci-helpers/.github/workflows/workflow-lint.yml@production
```

## gitleaks-new-findings.yml

Workflow: `.github/workflows/gitleaks-new-findings.yml`

Purpose: Fail a pull request only on secrets the commits it adds contain, without exporting scanner results.

Note: When findings are detected, the workflow prints a link to Leak-Lock for help
removing leaked credentials.

Inputs:

- `runner` (string, default `ubuntu-latest`)
- `base_ref` (string, default `""`) - commit or branch the review starts from; empty reads it from the event (see notes)
- `scan_path` (string, default `"."`) - path inside the repository; the scan reads the commits the review adds, so a subdirectory does not narrow it
- `config_path` (string, default `""`) - `.gitleaks.toml`, relative to the repository, read from the base commit
- `gitleaks_version` (string, default `v8.30.1`) - release tag to download. Pin it for reproducible scans.
- `gitleaks_sha256` (string, default `""`) - sha256 of the release archive for the runner; required with any version other than `v8.30.1`, whose archive digests are pinned in `scanner-pins.env`; with `v8.30.1` it may only repeat the pinned digest, a different one is refused
- `fail_on_findings` (boolean, default `true`) - `false` is refused

Notes:

- The scan is `gitleaks git` over `<merge-base>..HEAD`: the merge base of
  `HEAD` and the base commit, so a secret added in one commit of the review
  and removed in a later one is still found, and a secret already on the base
  is not reported. `gitleaks-scan.yml` scans the whole history and fails on
  it; use that one for a periodic full scan.
- The base, in order: `base_ref`; a pull request's base commit; a push's
  `before`, when it is a commit in the repository and an ancestor of `HEAD`
  (the state the branch was pushed from). Otherwise (a new branch's all-zero
  `before`, a force push whose `before` is gone or rewritten) the push is
  compared with the repository's default branch, so the first push of the
  default branch itself has an empty range. `pull_request_target` is
  refused: its checkout is the base branch, so the range would hold none of
  the pull request's commits. Call the workflow from a `pull_request`
  trigger instead. Any other event needs `base_ref`. A base that is not in the repository, no merge base, or an
  empty range (`HEAD` is the base, or behind it) fails the run: nothing
  passes because the base could not be found.
- `base_ref` is a full commit sha, or a branch of the remote written as
  `main`, `origin/main` or `refs/remotes/origin/main`. A short sha, a tag, a
  local branch or `HEAD` is refused: those are names a pull request can
  create or shadow, so no bare `git rev-parse <name>` is ever run.
- Rules and `.gitleaksignore` are read from the merge base, never from the
  tree under review, so a pull request cannot silence what it adds. gitleaks
  also reads the `.gitleaksignore` in the scanned tree on its own, so one
  that differs from the merge base's (added, extended, or a link) fails the
  run; change the ignore list in its own pull request first.
- Failures identify Gitleaks and the branch and link
  https://nikolareljin.github.io/leak-lock/ for local Scan Repository and test runs.
  Results and report paths never appear in CI output.
- The repository is checked out with full history under `repo/`, beside the
  library's own checkout.

Example:

```yaml
jobs:
  secrets:
    uses: nikolareljin/ci-helpers/.github/workflows/gitleaks-new-findings.yml@production
```

## foxguard-new-findings.yml

Workflow: `.github/workflows/foxguard-new-findings.yml`

Purpose: Fail a pull request only on Foxguard findings its changes add, without exporting scanner results.

Note: When findings are detected, the workflow prints a link to Leak-Lock for help
reproducing and fixing them locally.

Inputs:

- `runner` (string, default `ubuntu-latest`)
- `base_ref` (string, default `""`) - commit or branch the review starts from; empty reads it from the event (see `gitleaks-new-findings.yml`)
- `scan_path` (string, default `"."`)
- `severity` (string, default `medium`) - lowest severity that fails the scan: `low`, `medium`, `high` or `critical`
- `config_path` (string, default `""`) - foxguard config file, relative to the repository; read from the base commit
- `allow_unscanned` (string, default `""`) - glob patterns from the repository root (comma- or newline-separated) naming changed files foxguard may skip (minified, over 1 MiB, not UTF-8, not parseable) without failing; matching files are still scanned and their findings still fail. Set here, in the calling workflow, rather than in the tree under review. Syntax and trade-off: `foxguard-diff` in `docs/actions.md`
- `foxguard_version` (string, default `v0.14.2`) - release tag to download. Pin it for reproducible scans.
- `foxguard_sha256` (string, default `""`) - sha256 of the release binary for the runner; required with any version other than `v0.14.2`, whose binary digests are pinned in `scanner-pins.env`; with `v0.14.2` it may only repeat the pinned digest, a different one is refused
- `fail_on_findings` (boolean, default `true`) - `false` is refused

Notes:

- The scan is `foxguard diff <merge-base>`: findings in the tree under review
  that the merge base's tree does not have. A finding whose lines move is not
  new, and neither is one in a file the review renames without changing it
  (inside `scan_path`, with no config): the base foxguard compares with has
  those renames applied. An edited rename is a new file. `foxguard-scan.yml` reports every finding; use that one for a
  periodic full scan.
- The base is resolved as `gitleaks-new-findings.yml` describes (same
  `base_ref` forms, same push rule), and fails the run the same way when it
  cannot be.
- Configuration comes from the merge base: `config_path`, or `.foxguard.yml`
  when present, and otherwise an empty config. A config the review adds is
  not read, and a config with a `baseline` entry is refused.
- A scan that reads no file fails rather than reporting no findings, unless
  the review adds or changes no file under `scan_path` (a deletion); a
  repository with no file foxguard parses runs `scan-new-findings.yml` with
  `tools: gitleaks` instead.
- Failures identify Foxguard and the branch and link
  https://nikolareljin.github.io/leak-lock/ for local Scan Repository and test runs.
  Results, counts, rule ids, file paths and report paths never appear in CI output.

Example:

```yaml
jobs:
  static-analysis:
    uses: nikolareljin/ci-helpers/.github/workflows/foxguard-new-findings.yml@production
    with:
      severity: medium
```

## scan-new-findings.yml

Workflow: `.github/workflows/scan-new-findings.yml`

Purpose: Fail a pull request only on what it adds: secrets (Gitleaks) and static-analysis findings (Foxguard), as two parallel jobs.

This is the workflow to adopt. `gitleaks-new-findings.yml` and
`foxguard-new-findings.yml` stay for a repository that wants one tool and
nothing else.

Inputs:

- `runner` (string, default `ubuntu-latest`)
- `tools` (string, default `gitleaks,foxguard`) - which scanners run; empty, an unknown name or a repeated name fails the run before anything is checked out or downloaded
- `base_ref` (string, default `""`) - commit or branch the review starts from; empty reads it from the event (see `gitleaks-new-findings.yml`)
- `scan_path` (string, default `"."`)
- `severity` (string, default `medium`) - lowest Foxguard severity that fails the scan
- `gitleaks_config_path` (string, default `""`) - `.gitleaks.toml`, relative to the repository, read from the base commit
- `foxguard_config_path` (string, default `""`) - foxguard config file, relative to the repository, read from the base commit
- `allow_unscanned` (string, default `""`) - as `foxguard-new-findings.yml`: changed files Foxguard may skip without failing
- `gitleaks_version` (string, default `v8.30.1`)
- `gitleaks_sha256` (string, default `""`) - required with any version other than `v8.30.1`; with `v8.30.1` it may only repeat the pinned digest
- `foxguard_version` (string, default `v0.14.2`)
- `foxguard_sha256` (string, default `""`) - required with any version other than `v0.14.2`; with `v0.14.2` it may only repeat the pinned digest
- `fail_on_findings` (boolean, default `true`) - `false` is refused

Notes:

- Three jobs: `tools` reads the input and runs no checkout; `gitleaks` and
  `foxguard` each wait on `tools` only, never on each other, and neither has
  `continue-on-error`, so one failing leaves the other's verdict visible.
- Each scan job behaves as the single-tool workflow of the same name.

Example:

```yaml
on:
  pull_request:
  push:
    branches: [main]

permissions:
  contents: read

jobs:
  new-findings:
    uses: nikolareljin/ci-helpers/.github/workflows/scan-new-findings.yml@production
    with:
      tools: gitleaks,foxguard
```

## ppa-deb.yml

Workflow: `.github/workflows/ppa-deb.yml`

Purpose: Build a Debian source package and upload it to a Launchpad PPA.

Inputs:

- `runner` (string, default `ubuntu-latest`)
- `working_directory` (string, default `"."`)
- `fetch_depth` (number, default `0`)
- `prebuild_command` (string, default `"make man"`)
- `build_command` (string, default `""`)
- `series` (string, default `""`)
- `ppa_target` (string, required, e.g. `ppa:your-launchpad-id/ppa-name`)
- `publish_runner` (string, default `ubuntu-latest`): runner for the `ppa` job, which holds the keys; not `runner`, since a reused self-hosted machine can carry state left by the build. It needs apt
- `upload_method` (string, default `ftp`): `ftp` uploads anonymously and Launchpad accepts the upload on the GPG signature; `sftp` logs in with the SSH key
- `launchpad_login` (string, default: the owner in `ppa_target`): sftp only; Launchpad user the SSH key belongs to; set it for a team PPA
- `launchpad_known_hosts` (string, default: Launchpad's RSA host key for `ppa.launchpad.net`, fingerprint `SHA256:MGq+4hxD7RduVTcfwlwwboZnsgJC6SL/NltM8ye+gNg`): sftp only; the only host key ssh accepts (`StrictHostKeyChecking yes`). Launchpad publishes its fingerprints at <https://ubuntu.com/docs/launchpad/user/reference/ssh-fingerprints/>; override only if it rotates the key
- `deb_fullname` (string, default `""`)
- `deb_email` (string, default `""`)
- `signing_key_id` (string, required, GPG key ID or fingerprint)
- `extra_packages` (string, default `""`)

Secrets:

- `gpg_private_key` (armored private key)
- `gpg_passphrase` (GPG key passphrase)
- `launchpad_ssh_private_key` (SSH key registered with Launchpad; required for `upload_method: sftp` only)

Note: The workflow disables shell xtrace (`set +x`) in secret-handling steps to avoid leaking credentials.

Two jobs. `build` runs the prebuild and build with no key on the runner and produces an unsigned source package (default build `debuild -S -sa -us -uc`), then uploads every file the `.changes` names as an artifact (kept one day) with a sha256 manifest. `ppa` checks out nothing of the caller's: it downloads the artifact, checks it against the manifest, imports the GPG key into a temporary keyring, signs the `.changes` with `debsign` and deletes the keyring, then runs `dput` (with `sftp`, it writes the Launchpad SSH key first and deletes it after). A custom `build_command` must therefore not sign.

The upload goes to `ppa.launchpad.net` with incoming `~<owner>/<distribution>/<name>/` (distribution `ubuntu` unless `ppa_target` names one). Over `ftp` (the default) it is anonymous. Over `sftp` it logs in as `launchpad_login`, so the key must be registered with that Launchpad account.

The packaging scripts come from script-helpers at a pinned commit, checked out by the workflow and kept outside the source tree; the caller does not vendor them. The caller's `build_command`, if set, must produce a source package (`*_source.changes`).

Example:

```yaml
jobs:
  ppa:
    uses: nikolareljin/ci-helpers/.github/workflows/ppa-deb.yml@production
    with:
      working_directory: "."
      ppa_target: "ppa:your-launchpad-id/distrodeck"
      deb_fullname: "Nikola Reljin"
      deb_email: "nikola.reljin@gmail.com"
      signing_key_id: ${{ secrets.PPA_GPG_KEY_ID }}
    secrets:
      gpg_private_key: ${{ secrets.PPA_GPG_PRIVATE_KEY }}
      gpg_passphrase: ${{ secrets.PPA_GPG_PASSPHRASE }}
```

Over sftp, add `upload_method: "sftp"` under `with:` and
`launchpad_ssh_private_key: ${{ secrets.PPA_SSH_PRIVATE_KEY }}` under `secrets:`.

## rpm-build.yml

Workflow: `.github/workflows/rpm-build.yml`

Purpose: Build RPM artifacts, upload them as a workflow artifact, and optionally attach them to a GitHub release.

script-helpers must be at `vendor/script-helpers` (used first when present) or `scripts/script-helpers` (a submodule). The workflow never creates `vendor/`, which would put a Go module in vendor mode.

Inputs:
- `runner` (string, default `ubuntu-latest`)
- `ref` (string, default `""`): git ref to build (tag, branch or commit); empty builds the ref the workflow runs on. Set it to the tag to rebuild an older release.
- `working_directory` (string, default `"."`)
- `fetch_depth` (number, default `0`)
- `prebuild_command` (string, default `""`)
- `spec_path` (string, default `""`, path to `.spec`)
- `artifact_dir` (string, default `"dist"`)
- `extra_packages` (string, default `""`)
- `artifact_name` (string, default `"rpm-packages"`)
- `artifact_glob` (string, default `"dist/*.rpm"`)
- `upload_to_release` (string, default `"false"`): whether this run's `.rpm` files go to a release: `"true"` always, `"auto"` only on a version tag push or with `release_tag` (or a version-tag `ref`). It sets the `tag` and `skip` outputs; `release-upload.yml` does the upload, so this workflow keeps `contents: read`.
- `release_tag` (string, default `""`): release to attach to; empty takes `ref` when set, else the tag the workflow runs on.

Outputs: `artifact_id`, `tag`, `commit`, `skip` (`"true"` when `upload_to_release` says not to upload, including the default `"false"`).

Example:

```yaml
jobs:
  rpm:
    uses: nikolareljin/ci-helpers/.github/workflows/rpm-build.yml@production
    with:
      prebuild_command: "./tools/gen-man.sh"
      spec_path: "packaging/myapp.spec"
      artifact_glob: "dist/*.rpm"
```

To attach the `.rpm` files to a release, add a job with `contents: write`:

```yaml
jobs:
  rpm:
    uses: nikolareljin/ci-helpers/.github/workflows/rpm-build.yml@production
    with:
      upload_to_release: auto
  rpm-release:
    needs: rpm
    if: needs.rpm.outputs.skip == 'false'
    permissions:
      contents: write
    uses: nikolareljin/ci-helpers/.github/workflows/release-upload.yml@production
    with:
      artifact_id: ${{ needs.rpm.outputs.artifact_id }}
      tag: ${{ needs.rpm.outputs.tag }}
      commit: ${{ needs.rpm.outputs.commit }}
      files: "*.rpm"
```

## sign-release.yml

Workflow: `.github/workflows/sign-release.yml`

Purpose: SLSA build provenance for release files, stored in the repository's attestations store, and optional cosign keyless signing of one container image.

Add it as its own job after the job that built or published the files. It is not an input of `go-release.yml` or `rust-release.yml`: a called workflow holding a job that asks for `id-token` or `attestations` fails to load for a caller that does not grant them, even when that job is skipped. A caller that does not add this job grants nothing new.

Inputs:

- `artifact_id` (string, default `""`): workflow artifact holding the files, e.g. an `upload-artifact` `artifact-id` output. Give this or `release_tag`.
- `release_tag` (string, default `""`): tag of the GitHub release whose assets are attested, e.g. the `release_tag` output of `go-release.yml` or `rust-release.yml`. `refs/tags/X` is read as `X`.
- `files` (string, default `"*"`): one relative glob of the files to attest, matched against asset names or paths inside the artifact; letters, digits, `. _ + @ - / * ?`, no `..` segment; `*` also matches `/`. Files named `*.sigstore.json` are skipped, so a bundle attached by an earlier run is not attested.
- `bundle_artifact_name` (string, default `provenance-bundle`): artifact that receives the Sigstore bundle as `provenance.sigstore.json`. Unique per run.
- `cosign_image` (string, default `""`): image to sign, `registry/name` without tag or digest. The registry is a host with a dot or a port, or `localhost`: write `docker.io/owner/app`, not `owner/app`. Empty: no cosign job.
- `cosign_digest` (string, default `""`): `sha256:<64 hex>`, e.g. `docker-multiarch.yml`'s `image_digest` output.
- `registry_username` (string, default `""`): registry user for the cosign job.
- `runner` (string, default `ubuntu-latest`): Linux or macOS, x86_64 or arm64.

Secrets:

- `registry_token` (optional): token cosign pushes the signature with. Read only when `cosign_image` is set.

Outputs: `subjects` (files attested), `attestation_url`, `bundle_artifact_id` (for `release-upload.yml`).

Jobs:

- `check` (no permissions) refuses no source, both sources, half a cosign image, and malformed values.
- `attest` (`contents: read`, `id-token: write`, `attestations: write`) downloads the files, writes the sha256 of each into the step summary, and runs `actions/attest-build-provenance` on those digests. A symlink, a name outside the safe set, or a glob that matches nothing fails the job. It runs none of the caller's code.
- `cosign` (`contents: read`, `id-token: write`) installs the cosign release pinned in `toolchain-pins.env` (`scripts/install_cosign.sh`, sha256 checked), logs in with `registry_token` and runs `cosign sign --yes <image>@<digest>`. The token needs write access to the image repository, e.g. a token with `write:packages` for GHCR.

What the provenance says: the files with these digests were attested by this workflow run, at the caller's commit and workflow. It does not prove the run built them. With `artifact_id` from a job of the same run, the run did build them. With `release_tag`, the attest job signs whatever the release holds when it downloads it, including an asset uploaded by hand or by another run; attest a release only from the run that published it, and only before anyone else can upload to it.

cosign is checked against the sha256 pinned in `toolchain-pins.env`, taken from the release's `cosign_checksums.txt`. The install does not verify cosign's own signature on the binary.

The caller's job grants the permissions of the jobs that run. To attach the bundle to the release, add `release-upload.yml` with `bundle_artifact_id`; it holds `contents: write` and this workflow does not.

Example:

```yaml
jobs:
  release:
    permissions:
      contents: write
    uses: nikolareljin/ci-helpers/.github/workflows/go-release.yml@production
    with:
      bin_name: myapp
  sign:
    needs: release
    permissions:
      contents: read
      id-token: write
      attestations: write
    uses: nikolareljin/ci-helpers/.github/workflows/sign-release.yml@production
    with:
      release_tag: ${{ needs.release.outputs.release_tag }}
  attach:
    needs: [release, sign]
    permissions:
      contents: write
    uses: nikolareljin/ci-helpers/.github/workflows/release-upload.yml@production
    with:
      artifact_id: ${{ needs.sign.outputs.bundle_artifact_id }}
      tag: ${{ needs.release.outputs.release_tag }}
```

Verify a downloaded file:

```bash
gh attestation verify myapp-linux-amd64 --repo OWNER/REPO \
  --signer-workflow nikolareljin/ci-helpers/.github/workflows/sign-release.yml
# offline, against the attached bundle
gh attestation verify myapp-linux-amd64 --repo OWNER/REPO \
  --signer-workflow nikolareljin/ci-helpers/.github/workflows/sign-release.yml \
  --bundle provenance.sigstore.json
```

Verify a signed image:

```bash
cosign verify ghcr.io/OWNER/APP@sha256:... \
  --certificate-identity-regexp '^https://github\.com/nikolareljin/ci-helpers/\.github/workflows/sign-release\.yml@refs/(heads|tags)/production$' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-github-workflow-repository OWNER/REPO
```

The certificate identity is the called workflow, which every caller shares, so `--certificate-github-workflow-repository` is what ties the signature to your repository. Pinned to a release tag instead of `production`, use `--certificate-identity https://github.com/nikolareljin/ci-helpers/.github/workflows/sign-release.yml@refs/tags/X.Y.Z`.

## release-upload.yml

Workflow: `.github/workflows/release-upload.yml`

Purpose: Attach the files of one workflow artifact to a GitHub release. It adds files and never changes the release notes; a tag that does not exist yet is created at `commit`. It is separate from the build workflows so they keep `contents: read`: a reusable workflow holding a write job fails to start for a caller that grants read, even when that job would be skipped.

Inputs:
- `artifact_id` (string, required): the artifact holding the files, e.g. `rpm-build.yml`'s `artifact_id` output
- `tag` (string, required): release tag; one word
- `commit` (string, default `""`): commit a new tag is created at; empty uses the commit the workflow runs on
- `files` (string, default `"*"`): one glob inside the artifact, matching regular files and not dotfiles; no whitespace, not absolute, no `..` segment. Exactly the files it matches are uploaded; a match that resolves outside the artifact (a symlink) or whose path holds anything but letters, digits, `. _ + @ -` and `/` fails the job.

## homebrew-package.yml

Workflow: `.github/workflows/homebrew-package.yml`

Purpose: Build a Homebrew tarball, generate a formula, upload artifacts, and optionally publish to a tap repo.

script-helpers must be at `vendor/script-helpers` (used first when present) or `scripts/script-helpers` (a submodule). The workflow never creates `vendor/`, which would put a Go module in vendor mode.

Inputs:
- `runner` (string, default `ubuntu-latest`)
- `working_directory` (string, default `"."`)
- `fetch_depth` (number, default `0`)
- `prebuild_command` (string, default `""`)
- `name` (string, required)
- `desc` (string, required)
- `homepage` (string, required)
- `license` (string, default `MIT`)
- `deps` (string, default `""`, comma-separated)
- `entrypoint` (string, default `""`)
- `man_path` (string, default `""`)
- `use_libexec` (string, default `"false"`)
- `env_var` (string, default `""`)
- `tarball_url` (string, default `""`)
- `release_repo` (string, default `""`, used to build a default tarball URL)
- `release_tag` (string, default `""`) -- the release this build belongs to, equal to `VERSION` or `v<VERSION>`. With `publish: "true"` the tarball is uploaded to that release of this repository and the formula points at it. The caller grants `contents: write`; only the `release-asset` job uses it, the build (and `prebuild_command`) runs with `contents: read`. An asset already on the release is never replaced: the same sha256 passes, a different one fails
- `formula_path` (string, default `""`)
- `dist_dir` (string, default `"dist"`)
- `exclude_paths` (string, default `".git,.github,dist"`, comma-separated)
- `artifact_name` (string, default `"homebrew-artifacts"`)
- `artifact_glob` (string, default `""`, optional override)
- `publish` (string, default `"false"`)
- `tap_repo` (string, default `""`)
- `tap_branch` (string, default `"main"`)
- `tap_dir` (string, default `"Formula"`)
- `commit_message` (string, default `""`)

Secrets (publishing goes through [homebrew-tap-publish.yml](#homebrew-tap-publishyml)):
- `tap_deploy_key` (SSH key of a write deploy key on the tap; preferred)
- `tap_token` (token with write access to the tap; used only without `tap_deploy_key`)
- `tap_repo` (the tap as `owner/repo`, when kept as a secret instead of the input)

`publish: "true"` needs `release_tag` and refuses `tarball_url`: the formula's
sha256 is of the tarball this run builds, so it must be the file the url serves.
Without it the job fails, so a push to `main` cannot publish unreleased code.

The build job runs with `contents: read` only, `prebuild_command` included. A
prebuild that needs another scope (`packages: read` for a private registry,
`id-token`) has to get it some other way.

`VERSION` (in `working_directory`) must hold a single version -- letters, digits
and `. + _ -`, e.g. `1.2.3`; a trailing Windows line ending is dropped. Anything
else (a second line, spaces, `=`) fails the job with an error rather than being
exported to later steps.

Example:

```yaml
jobs:
  # release: a job that cuts the release and outputs its tag, or '' when none.
  brew:
    needs: release
    permissions:
      contents: write   # uploads the tarball to the release
    uses: nikolareljin/ci-helpers/.github/workflows/homebrew-package.yml@production
    with:
      name: "myapp"
      desc: "Shell tool packaged for Homebrew"
      homepage: "https://github.com/owner/myapp"
      deps: "dialog,jq,curl"
      entrypoint: "inc/myapp.sh"
      man_path: "docs/man/myapp.1"
      use_libexec: "true"
      env_var: "MYAPP_ROOT"
      # Set only when a release was cut; publishes nothing otherwise.
      release_tag: ${{ needs.release.outputs.tag }}
      publish: ${{ needs.release.outputs.tag != '' }}
    secrets:
      tap_repo: ${{ secrets.HOMEBREW_TAP_REPO }}
      tap_deploy_key: ${{ secrets.HOMEBREW_TAP_DEPLOY_KEY }}
```

## homebrew-tap-publish.yml

Workflow: `.github/workflows/homebrew-tap-publish.yml`

Purpose: Commit one Homebrew formula to a tap repository. Language-agnostic: the
calling job builds the formula and uploads it as an artifact of the same run.
`homebrew-package.yml` and `rust-release-tarballs.yml` publish through it.

Inputs:
- `formula_artifact` (string, required) -- artifact holding the formula
- `formula_file` (string, required) -- file name inside it, e.g. `myapp.rb`
- `tap_repo` (string, default `""`) -- tap as `owner/repo`; or pass the `tap_repo` secret
- `tap_branch` (string, default `"main"`)
- `tap_dir` (string, default `"Formula"`; `.` for the tap root)
- `commit_message` (string, default `""`, which commits `Update <name> formula`)
- `runner` (string, default `ubuntu-latest`)

Secrets:
- `tap_deploy_key` -- SSH private key of a write deploy key on the tap (preferred)
- `tap_token` -- token with `contents:write` on the tap, used only without a deploy key
- `tap_repo` -- the tap as `owner/repo`, when it is a secret rather than a variable

No credential, no tap, or a tap given both ways with different values fails the
job. The push retries twice after `git pull --rebase`, so several apps releasing
into one tap at once all land.

Keeping the tap closed to direct pushes: give the tap's branch ruleset a
`DeployKey` bypass with `bypass_mode: always` and keep every other bypass at
`pull_request`. CI pushes with the deploy key; people and tokens still need a
pull request. Store the private key in each publishing repository (user
accounts have no account-wide secrets).

```yaml
jobs:
  publish-homebrew:
    needs: build
    uses: nikolareljin/ci-helpers/.github/workflows/homebrew-tap-publish.yml@production
    with:
      formula_artifact: homebrew-formula
      formula_file: myapp.rb
      tap_repo: ${{ vars.HOMEBREW_TAP_REPO }}
    secrets:
      tap_deploy_key: ${{ secrets.HOMEBREW_TAP_DEPLOY_KEY }}
```

## npm-publish.yml

Workflow: `.github/workflows/npm-publish.yml`

Purpose: Publish an npm package. The `pack` job (`contents: read`, no secret)
checks out the caller, sets up Node, runs `build_command` and `npm pack`, and
records the tarball's name, version and sha256. The `publish` job
(`contents: read`, `id-token: write`) checks out nothing of the caller's and
runs none of its code: it checks the tarball against that sha256, checks the
settings, refuses a version the registry already has, and then one step, the
only one that reads the secret, runs `npm publish <tarball> --ignore-scripts`.
The package's `prepack` and `prepare` scripts run in the `pack` job; its
`prepublishOnly`, `publish` and `postpublish` scripts never run.

Inputs:
- `working_directory` (string, default `"."`) -- the package directory, for a monorepo
- `node_version` (string, default `"24"`) -- Node for both jobs; 24 bundles npm 11
- `build_command` (string, default `""`) -- run before `npm pack`, e.g. `npm ci && npm run build`
- `registry_url` (string, default `"https://registry.npmjs.org/"`) -- https only (http on 127.0.0.1 or localhost)
- `dist_tag` (string, default `latest`) -- a prerelease version (`1.2.0-rc.1`) needs another tag, such as `next`
- `access` (string, default `""`) -- `public`, `restricted`, or npm's default
- `provenance` (boolean, default `true`) -- attach a provenance statement; registry.npmjs.org only
- `dry_run` (boolean, default `false`) -- every check and `npm publish --dry-run`; nothing is published
- `environment` (string, default `""`) -- GitHub Environment for the `publish` job, not used by a dry run
- `runner`, `publish_runner` (string, default `ubuntu-latest`)
- `fetch_depth` (number, default `1`), `submodules` (string, default `"false"`)
- `concurrency_key` (string, default `""`, which keys on `working_directory`)
- `timeout_minutes` (number, default `30`)

Secrets:
- `npm_token` -- optional. An npm token with publish rights. Without it the
  publish uses npm trusted publishing: npm 11.5.1 or later exchanges the
  job's OIDC token for a short-lived publish credential. Set the trusted
  publisher on the package at npmjs.com first.

Outputs: `published` (`true` or `false`), `name`, `version`, `tarball_sha256`.

The calling job must grant `id-token: write`, with a token or without: the
`publish` job asks for it, and provenance signs with it. The token is never
an argument or a file: npm reads it from its environment through a private
npmrc holding the text `${NPM_TOKEN}`.

Refused before anything is sent: a tarball whose sha256, name or version is
not the `pack` job's, a package marked `private`, a member twice, a version
with build metadata (`1.0.0+b`, which the registry stores as `1.0.0`), a
version the registry already has, a prerelease under `latest`, a `dist_tag`
that npm's own semver reads as a version or a range (`v1`, `x`), plain http to
anything but 127.0.0.1 or localhost, and `provenance` on another registry. A
registry that lists nothing without a credential (a private registry, a
restricted package) is asked again by the publish step, with the token. After
the publish, the registry's integrity for the version must match the tarball.

Tagging and the GitHub Release stay with `auto-tag-release.yml` and
`create-github-release.yml`. Declare both triggers in the caller, so a version
whose push event was lost can be published by hand:

```yaml
on:
  push:
    tags: ["*.*.*"]
  workflow_dispatch:

jobs:
  publish-npm:
    permissions:
      contents: read
      id-token: write
    uses: nikolareljin/ci-helpers/.github/workflows/npm-publish.yml@production
    with:
      build_command: npm ci && npm run build
      access: public
    # Leave out for npm trusted publishing.
    secrets:
      npm_token: ${{ secrets.NPM_TOKEN }}
```

## vscode-publish.yml

Workflow: `.github/workflows/vscode-publish.yml`

Purpose: Publish a VS Code extension to the Visual Studio Marketplace and to
Open VSX. The `pack` job (`contents: read`, no secret) checks out the caller,
runs `build_command`, `test_command` and `package_command`, which writes one
.vsix into `$VSIX_OUT` with the caller's own vsce (a devDependency from its
own lockfile; the library installs nothing for it), and records the .vsix's
id (`publisher.name`), version and sha256, read from the file. The
`marketplace` and `openvsx` jobs (`contents: read`) check out nothing of the
caller's, run none of its code and have no Node, vsce or ovsx: each checks
the .vsix against that sha256, refuses a version its registry already has,
and then one step, the only one that reads its token, uploads the file over
the registry's REST API with `scripts/vscode_publish.py` (Python standard
library).

The client talks to `marketplace.visualstudio.com` or `open-vsx.org` only,
over https with TLS verified, follows no redirect and refuses an answer over
4 MiB and a .vsix over 256 MiB. The Marketplace upload is a `POST` (a new
extension) or `PUT` (a new version) to
`/_apis/gallery/publishers/<publisher>/extensions[/<name>]` with
`api-version=7.2-preview.2`, with Basic auth as vsce sends it; Open VSX is a
`POST /api/-/publish` with `Authorization: Bearer`. Only a 429 is tried
again. An upload that gets no answer, a 5xx, a redirect or an answer that is
not JSON is not sent again, and the job says the registry may have taken it.

Which registries a run publishes to is decided by the `gate` job. A job-level
`if:` cannot read `secrets`, and a workflow that tries is rejected by GitHub,
so `gate` (no permissions, no checkout) reads each token only as
`secrets.<name> != ''`, a boolean, and the publish jobs run on its outputs. A
registry with no token is skipped with a notice. With neither token, and no
`dry_run`, the run fails: it would publish nothing.

Inputs:
- `working_directory` (string, default `"."`) -- the extension directory, for a monorepo
- `node_version` (string, default `"22"`) -- Node for the `pack` job
- `build_command` (string, default `"npm ci"`) -- run before the tests and the packaging
- `test_command` (string, default `""`) -- run after `build_command`; empty for none
- `package_command` (string, default `npx --no-install vsce package --out "$VSIX_OUT/"`) -- writes one .vsix into `$VSIX_OUT`
- `publish_marketplace` (boolean, default `true`) -- `false` turns the Marketplace off
- `publish_openvsx` (boolean, default `true`) -- `false` turns Open VSX off
- `dry_run` (boolean, default `false`) -- pack, check the .vsix and ask both registries whether the version exists; nothing is published and no token is needed
- `create_release` (boolean, default `false`) -- after a publish, run `create-github-release.yml` for the tag `<tag_prefix><version>`, which must exist
- `tag_prefix` (string, default `""`) -- text before the version in the release tag: `v` releases `v1.2.3`, empty releases `1.2.3`; up to 20 of `A-Z a-z 0-9 . _ -`, starting with a letter or digit, no `..`. Any other value fails the gate before a publish. With `create_release`, a version other than `X.Y.Z`, `X.Y.Z-rcN` or `X.Y.Z-rc.N` fails `pack` before a publish
- `environment` (string, default `""`) -- GitHub Environment for the publish jobs, not used by a dry run
- `runner`, `publish_runner` (string, default `ubuntu-latest`)
- `fetch_depth` (number, default `1`), `submodules` (string, default `"false"`)
- `concurrency_key` (string, default `""`, which keys on `working_directory`)
- `timeout_minutes` (number, default `30`)

Secrets:
- `vsce_pat` -- optional. An Azure DevOps personal access token with
  Marketplace (Manage) scope for the publisher. Unset: the Marketplace is skipped.
- `ovsx_pat` -- optional. An Open VSX access token for the namespace. Unset:
  Open VSX is skipped.

Outputs: `extension_id`, `version`, `vsix_sha256`, `marketplace_published`
and `openvsx_published` (`true` or `false`).

The calling job must grant `contents: write`, with `create_release` or
without: the `release` job declares it, and GitHub refuses a caller that
grants less at startup. Only that job holds it. Each token reaches its
publish step as environment, and the client as environment only, with
nothing else of the step's; it is never an argument, a file or a log line.

Refused before anything is sent: no .vsix in `$VSIX_OUT` or more than one, a
.vsix whose sha256, id or version is not the `pack` job's, a version that is
not X.Y.Z (the Marketplace takes no prerelease or build suffix), an entry
twice, an absolute or `..` path, a backslash or a link in the .vsix, an
`extension.vsixmanifest` that names another extension than `package.json`,
and a version the registry already has. A registry that gives no clear answer
fails the job. After the publish, a version the registry does not list yet is
a warning.

Declare both triggers in the caller. `workflow_dispatch` is not optional: when
GitHub drops a push event, no run is created and the event is not replayed,
so a merged version stays unpublished until it is published by hand:

```yaml
on:
  push:
    tags: ["*.*.*"]
  workflow_dispatch:

jobs:
  publish-extension:
    permissions:
      contents: write
    uses: nikolareljin/ci-helpers/.github/workflows/vscode-publish.yml@production
    with:
      test_command: npm test
      create_release: true
    # Leave one out to skip that registry.
    secrets:
      vsce_pat: ${{ secrets.VSCE_PAT }}
      ovsx_pat: ${{ secrets.OVSX_PAT }}
```

## browser-extension-publish.yml

Workflow: `.github/workflows/browser-extension-publish.yml`

Purpose: Publish a browser extension to the Chrome Web Store, Firefox AMO and
Edge Add-ons. The `pack` job (`contents: read`, no secret) checks out the
caller, runs `build_command` and `test_command`, zips `extension_dir` (every
regular file, sorted, with fixed times; a link is refused) and records the
zip's sha256 and the `version` and gecko id read from `manifest.json` in the
zip. The `chrome`, `firefox` and `edge` jobs (`contents: read`) check out
nothing of the caller's, run none of its code and have no Node,
chrome-webstore-upload-cli or web-ext: each checks the zip against that
sha256 and its store settings, and then one step, the only one that reads the
store's secrets, uploads it with `scripts/browser_extension_publish.py`
(Python standard library).

| Store | Auth | Calls |
|---|---|---|
| Chrome Web Store API v2 | refresh token -> access token at `oauth2.googleapis.com/token` | `fetchStatus`, `upload`, `publish` on `/v2/publishers/<id>/items/<item>` |
| AMO API v5 | JWT, HS256 over `amo_api_secret`, issuer `amo_api_key`, one per request | `POST /api/v5/addons/upload/`, poll the upload, `PUT /api/v5/addons/addon/<guid>/`, poll the version |
| Edge Add-ons API v1.1 | `Authorization: ApiKey`, `X-ClientID` | upload to `/v1/products/<id>/submissions/draft/package`, then `POST /v1/products/<id>/submissions`; both operations polled |

The client talks to those four hosts only, over https with TLS verified,
follows no redirect, and refuses an answer over 4 MiB and a zip over 256 MiB.
Only a 429 is tried again. A write that gets no answer, a 5xx, a redirect or
an unreadable answer is not sent again, and the job says the store may have
taken it.

A version the store already has:
- Chrome: refused. The Publish step reads `fetchStatus` (published and
  submitted `crxVersion`) before the upload; the read needs the OAuth token,
  so a dry run does not make it.
- AMO: refused. AMO is asked without a credential in every run, dry runs
  included (listed versions), and again with the key before the upload
  (unlisted versions too).
- Edge: not checked. The Edge Add-ons API has no call that reads the
  published version; Edge fails the publish with `NoModulesUpdated`.

AMO signs asynchronously. The `firefox` job polls the version until its file
is `public`, for at most 600 seconds; a version still in review then is
reported as pending (a warning and `firefox_pending: signing`), not as a
failure: AMO took it.

Which stores a run publishes to is decided by the `gate` job (no permissions,
no checkout), which reads each secret only as `secrets.<name> != ''`, since a
job-level `if:` cannot read `secrets`. A store with none of its secrets is
skipped with a notice. A store with only some of them fails the run. With no
store configured, and no `dry_run`, the run fails: it would publish nothing.

Each store's item must exist before the first run: the Chrome item and the
Edge product are created on their dashboards (the Edge API refuses with
`CreateNotAllowed`), and a new listed AMO add-on needs the metadata AMO asks
for on its first submission.

Inputs:
- `working_directory` (string, default `"."`) -- where the commands run, for a monorepo
- `extension_dir` (string, default `dist`) -- the built extension, with `manifest.json` at its root, relative to `working_directory`; a tree holding `.git` (a checkout) is refused
- `node_version` (string, default `"22"`) -- Node for the `pack` job
- `build_command` (string, default `""`) -- builds the extension; empty for none
- `test_command` (string, default `""`) -- run after `build_command`; empty for none
- `publish_chrome`, `publish_firefox`, `publish_edge` (boolean, default `true`) -- `false` turns a store off
- `chrome_publisher_id` (string) -- the publisher id from the Chrome Developer Dashboard
- `chrome_extension_id` (string) -- the 32-letter item id
- `amo_channel` (string, default `listed`) -- `listed` or `unlisted` (signed for self-distribution)
- `edge_product_id` (string) -- the Partner Center product id (a GUID)
- `dry_run` (boolean, default `false`) -- pack, check the zip and each store's settings and ask AMO whether the version is listed; nothing is published and no secret is needed. A store with no secrets is checked when its id is set (Firefox always)
- `environment` (string, default `""`) -- GitHub Environment for the store jobs, not used by a dry run
- `runner`, `publish_runner` (string, default `ubuntu-latest`)
- `fetch_depth` (number, default `1`), `submodules` (string, default `"false"`)
- `concurrency_key` (string, default `""`, which keys on `working_directory`)
- `timeout_minutes` (number, default `30`)

Secrets, all optional; a store needs all of its own:
- Chrome: `chrome_client_id`, `chrome_client_secret`, `chrome_refresh_token`
  (scope `https://www.googleapis.com/auth/chromewebstore`)
- Firefox: `amo_api_key`, `amo_api_secret` (AMO API credentials)
- Edge: `edge_client_id`, `edge_api_key` (Partner Center, Publish API)

Outputs: `version`, `zip_sha256`, `chrome_published`, `firefox_published`,
`edge_published` (`true` or `false`) and `firefox_pending` (`signing` or
empty).

The calling job grants `contents: read`. Each store's secrets reach its
Publish step as environment, and the client as environment only, with
nothing else of the step's; they are never an argument, a file or a log line.

Refused before anything is sent: no `manifest.json` in `extension_dir`, a
link, a special file or `.git` in it, a `manifest_version` other than 2 or 3, a
version Chrome refuses (1 to 4 dot-separated integers 0-65535, no leading
zero), a malformed gecko id, a Firefox publish with no gecko id, a zip whose
sha256 or version is not the `pack` job's, a malformed store id or channel,
and a version the store has, where its API can say so. A store that gives no
clear answer fails the job.

Declare both triggers in the caller. `workflow_dispatch` is not optional: when
GitHub drops a push event, no run is created and the event is not replayed,
so a merged version stays unpublished until it is published by hand:

```yaml
on:
  push:
    tags: ["*.*.*"]
  workflow_dispatch:

jobs:
  publish-extension:
    permissions:
      contents: read
    uses: nikolareljin/ci-helpers/.github/workflows/browser-extension-publish.yml@production
    with:
      build_command: npm ci && npm run build
      extension_dir: dist
      chrome_publisher_id: ${{ vars.CHROME_PUBLISHER_ID }}
      chrome_extension_id: ${{ vars.CHROME_EXTENSION_ID }}
      edge_product_id: ${{ vars.EDGE_PRODUCT_ID }}
    # Leave a store's secrets out to skip that store.
    secrets:
      chrome_client_id: ${{ secrets.CHROME_CLIENT_ID }}
      chrome_client_secret: ${{ secrets.CHROME_CLIENT_SECRET }}
      chrome_refresh_token: ${{ secrets.CHROME_REFRESH_TOKEN }}
      amo_api_key: ${{ secrets.AMO_API_KEY }}
      amo_api_secret: ${{ secrets.AMO_API_SECRET }}
      edge_client_id: ${{ secrets.EDGE_CLIENT_ID }}
      edge_api_key: ${{ secrets.EDGE_API_KEY }}
```

## distribute-amazon-appstore.yml

Workflow: `.github/workflows/distribute-amazon-appstore.yml`

Purpose: Submit a new APK of an Android app that is already in the Amazon
Appstore (Fire tablets, Fire TV). The `pack` job (`contents: read`, no
secret) checks out the caller, runs `build_command` and `test_command`, and
records the APK at `apk_path`: its sha256, and the package, versionCode and
versionName read from its binary `AndroidManifest.xml` with the Python
standard library. The `publish` job (`contents: read`) checks out nothing of
the caller's and runs none of its code: it checks the APK against that
sha256, and then one step, the only one that reads the secrets, submits it
with `scripts/amazon_appstore.py` over the App Submission API. Which
platforms can be published to this way, and why, is in
[Distributing to app platforms](distribute.md).

The client takes a token from `https://api.amazon.com/auth/o2/token`
(client credentials, scope `appstore::apps:readwrite`), then, under
`https://developer.amazon.com/api/appstore/v1/applications/<app_id>`:

1. refuses an edit that is already open (it may hold someone's changes);
2. creates an edit; HTTP 412 is an app in review, refused;
3. lists the edit's APKs: an app with more than one is refused, and a
   versionCode not above the listed one (the live one: a new edit is a copy
   of the live version) is refused;
4. replaces the APK, with `If-Match` set to the APK's ETag;
5. with `commit` (the default), commits the edit, with `If-Match` set to the
   edit's ETag. HTTP 403 is a validation failure, refused.

An edit the run created is deleted again when the run refuses after creating
it. Only those two hosts are contacted, over https with TLS verified; no
redirect is followed, and an answer over 4 MiB and an APK over 300 MiB are
refused. Only a 429 is tried again. A write that gets no answer, a 5xx, a
redirect or an answer that is not JSON is not sent again, the edit is left as
it is, and the job says the Appstore may have taken it.

The commit submits the version to Amazon's review; publication takes hours
and is outside the API. Content rating, availability, pricing and DRM stay
in the Developer Console. The first version of an app, an Android App Bundle
and an app with several APKs are not handled.

Whether the run submits is decided by the `gate` job (no permissions, no
checkout), which reads each secret only as `secrets.<name> != ''`, since a
job-level `if:` cannot read `secrets`. Neither secret is a notice, and fails
without `dry_run`; only one of the two fails.

Inputs:
- `app_id` (string, required) -- the Appstore app id (`amzn1.devportal.mobileapp.<hex>`) or the package name
- `working_directory` (string, default `"."`) -- where the commands run, for a monorepo
- `build_command` (string, default `./gradlew --no-daemon assembleRelease`) -- the hosted Ubuntu runner has a JDK and the Android SDK; nothing is installed for it
- `test_command` (string, default `""`) -- run after `build_command`; empty for none
- `apk_path` (string, default `app/build/outputs/apk/release/app-release.apk`) -- the signed APK, relative to `working_directory`
- `commit` (boolean, default `true`) -- `false` replaces the APK and leaves the edit open in the Developer Console
- `dry_run` (boolean, default `false`) -- build and check the APK; the step with the secrets is skipped and Amazon is not contacted
- `create_release` (boolean, default `false`) -- after a commit, run `create-github-release.yml` for the tag `<tag_prefix><versionName>`, which must exist
- `tag_prefix` (string, default `""`) -- text before the versionName in the release tag: `v` releases `v1.2.3`; up to 20 of `A-Z a-z 0-9 . _ -`, starting with a letter or digit, no `..`. Any other value fails the gate before a submission. With `create_release`, a versionName other than `X.Y.Z`, `X.Y.Z-rcN` or `X.Y.Z-rc.N` fails `pack` before a submission
- `environment` (string, default `""`) -- GitHub Environment for the publish job, not used by a dry run
- `runner`, `publish_runner` (string, default `ubuntu-latest`)
- `fetch_depth` (number, default `1`), `submodules` (string, default `"false"`)
- `concurrency_key` (string, default `""`, which keys on `app_id`)
- `timeout_minutes` (number, default `30`)

Secrets (both or neither):
- `amazon_client_id` -- the client ID of a security profile with API access
  (Developer Console, My Settings > API Access).
- `amazon_client_secret` -- its client secret.

Outputs: `package`, `version_code`, `version_name`, `apk_sha256`, `edit_id`
and `published` (`true` after a commit, else `false`).

The calling job must grant `contents: write`, with `create_release` or
without: the `release` job declares it, and GitHub refuses a caller that
grants less at startup. Only that job holds it. The secrets reach the publish
step as environment, and the client as environment only, with nothing else
of the step's; they are never an argument, a file or a log line.

Declare both triggers in the caller, so a version can be submitted by hand
when GitHub drops a push event:
## distribute-facebook-instant-games.yml

Workflow: `.github/workflows/distribute-facebook-instant-games.yml`

Purpose: Upload a Facebook Instant Games bundle to Meta and, as an opt-in,
push it to production. The `pack` job (`contents: read`, no secret) checks out
the caller, runs `build_command` and `test_command`, zips `bundle_dir` (every
regular file, sorted, with fixed times; a link is refused) and records the
zip's sha256. `index.html` and `fbapp-config.json` must be at the root of
`bundle_dir`, and `fbapp-config.json` must name
`instant_games.navigation_menu_version` (`NAV_BAR` or `NAV_FLOATING`). The
`publish` job (`contents: read`) checks out nothing of the caller's and runs
none of its code: it checks the zip against that sha256, then uploads it with
`scripts/facebook_instant_games.py` (Python standard library). Platform
notes and sources: [Distributing to app platforms](distribute.md).

| Step | Secret | Calls |
|---|---|---|
| Upload | `fb_upload_token`, as `Authorization: OAuth` | `POST graph.facebook.com/<graph_version>/<app_id>/uploads` (a session), then `POST rupload.facebook.com/<namespace>/upload:<session>` with the zip |
| Push to production | `fb_app_secret`, as `Authorization: Bearer <app_id>\|<app_secret>` | `GET api.facebook.com/instant-games/assets/<app_id>/bundles` until the bundle is listed (600 s at most), then `POST .../push-to-production` |

The namespace follows the token: `EAA` (a Facebook user or System User token)
uploads to `fb_game_bundle`, `GG` (a Gaming user token) to `gg_graph_api`.
Any other token is refused before a request. Meta's docs put the token in the
session call's query string; the client sends it as a header instead, so it
is never in a URL.

The client talks to those three hosts only, over https with TLS verified,
follows no redirect, and refuses an answer over 4 MiB and a zip over 400 MiB
or 35000 files. Only a 429 is tried again. The upload and the push are each
sent once: no answer, a 5xx, a redirect or an answer with no result fails the
job with a note that Meta may have taken it.

The bundle list gives no processing state, so a listed bundle is taken as
processed; Meta refuses the push of one that is not, and the job fails with
Meta's message. A bundle that is not listed in time is left uploaded and not
live.

Which secrets a run needs is checked by the `gate` job (no permissions, no
checkout), which reads each only as `secrets.<name> != ''`:
`fb_upload_token` for any run that is not a dry run, `fb_app_secret` too with
`push_to_production`. A missing one fails the run.

Inputs:
- `app_id` (string, default `""`) -- the numeric app id; required
- `graph_version` (string, default `v24.0`) -- the Graph API version of the session call, `vNN.N`
- `push_to_production` (boolean, default `false`) -- after the upload, wait for the bundle to be listed and push it; needs `fb_app_secret`
- `working_directory` (string, default `"."`) -- where the commands run, for a monorepo
- `bundle_dir` (string, default `dist`) -- the built game, with `index.html` and `fbapp-config.json` at its root, relative to `working_directory`; a tree holding `.git` (a checkout) is refused
- `build_command` (string, default `""`) -- builds the game; empty for none
- `test_command` (string, default `""`) -- run after `build_command`; empty for none
- `dry_run` (boolean, default `false`) -- pack and check the zip and the settings; nothing is sent and no secret is needed
- `create_release` (boolean, default `false`) -- after an upload, run `create-github-release.yml` for `release_tag`
- `release_tag` (string, default `""`) -- the existing tag for `create_release`
- `tag_prefix` (string, default `""`) -- the part of `release_tag` before the version (`v` with `v1.2.3`); up to 20 of `A-Z a-z 0-9 . _ -`, starting with a letter or digit, no `..`. With `create_release`, `release_tag` must be the prefix followed by `X.Y.Z`, `X.Y.Z-rcN` or `X.Y.Z-rc.N`; the gate refuses anything else before the upload
- `environment` (string, default `""`) -- GitHub Environment for the `publish` job, not used by a dry run
- `runner`, `publish_runner` (string, default `ubuntu-latest`)
- `fetch_depth` (number, default `1`), `submodules` (string, default `"false"`)
- `concurrency_key` (string, default `""`, which keys on `working_directory`)
- `timeout_minutes` (number, default `30`)

Secrets:
- `fb_upload_token` -- a System User access token generated with expiration
  "Never" (EAA), or a user token (EAA or GG), with admin or developer role on
  the app. A personal user token has no stated lifetime and does not suit CI.
- `fb_app_secret` -- the app secret; only with `push_to_production`.

Outputs: `zip_sha256`, `uploaded` and `pushed` (`true` or `false`) and
`bundle_instance_id` (empty with no upload).

The calling job grants `contents: write`, create_release or not: the
`release` job declares it, and GitHub refuses a caller that grants less. Each
secret reaches one step as environment, and the client as environment only;
it is never an argument, a URL, a file or a log line.

Declare both triggers in the caller, so a lost push event can be run by hand:

```yaml
on:
  push:
    tags: ["*.*.*"]
  workflow_dispatch:

jobs:
  amazon-appstore:
    permissions:
      contents: write
    uses: nikolareljin/ci-helpers/.github/workflows/distribute-amazon-appstore.yml@production
    with:
      app_id: amzn1.devportal.mobileapp.0123456789abcdef0123456789abcdef
      build_command: ./gradlew --no-daemon assembleRelease
      create_release: true
    secrets:
      amazon_client_id: ${{ secrets.AMAZON_CLIENT_ID }}
      amazon_client_secret: ${{ secrets.AMAZON_CLIENT_SECRET }}
  instant-game:
    permissions:
      contents: write
    uses: nikolareljin/ci-helpers/.github/workflows/distribute-facebook-instant-games.yml@production
    with:
      build_command: npm ci && npm run build
      bundle_dir: dist
      app_id: ${{ vars.FB_APP_ID }}
      push_to_production: true
    secrets:
      fb_upload_token: ${{ secrets.FB_UPLOAD_TOKEN }}
      fb_app_secret: ${{ secrets.FB_APP_SECRET }}
```

## artifactory-publish.yml

Workflow: `.github/workflows/artifactory-publish.yml`

Purpose: Upload built files to a JFrog Artifactory repository. The `pack` job
(`contents: read`, no secret) checks out the caller, runs `build_command`,
copies the files `source_pattern` matches and records a manifest with the
sha256 of each. The `publish` job (`contents: read`) checks out nothing of the
caller's and runs none of its code: it checks the files against that manifest,
checks the settings, asks Artifactory whether a file already exists at the
target, and then one step, the only one that reads the secrets, uploads each
file and reads it back.

There is no JFrog CLI. `scripts/artifactory_api.py` speaks the Artifactory
REST API with the Python standard library, to the host of `artifactory_url`
only: TLS is verified, a redirect is an error and never followed, and an
answer over 1 MiB is refused. Each upload is a checksum deploy: a `PUT` with
`X-Checksum-Deploy`, `X-Checksum-Sha256` and `X-Checksum-Sha1` and no body,
then, when Artifactory does not hold that content yet, the file with the same
headers, which Artifactory checks. The read-back (`GET /api/storage/...`)
must show the file's sha256, sha1 and size.

With `build_info: true`, the same step then publishes a JFrog build-info
(`PUT /api/build`) once every file is uploaded and read back: `build_name`,
`build_number`, the run URL, and each file with its path, sha256 and sha1. It
is sent once: a 5xx, a redirect, a lost answer or a 200 that is not a JSON
object fails the run with
`published: true` and `build_info: false`, and a message to look at the build
in Artifactory before running again. A failed upload sends no build-info. The
deploy user needs deploy permission on builds as well.

Inputs:
- `source_pattern` (string, required) -- the files to upload, one glob per line, relative to `working_directory` (`dist/*.tar.gz`). Files are uploaded flat into `target_path`
- `artifactory_url` (string, required) -- `https://<host>/artifactory`, with an ASCII host name or IPv4 address; http only on 127.0.0.1
- `repository` (string, required) -- the repository key, such as `libs-release-local`
- `target_path` (string, default `""`) -- the folder in the repository, such as `com/example/app/1.2.0`; empty for its root
- `allow_overwrite` (boolean, default `false`) -- replace a file that already exists at the target
- `max_file_bytes` (number, default `2147483648`) -- the largest file taken
- `working_directory` (string, default `"."`)
- `build_command` (string, default `""`) -- run before the files are collected, e.g. `make dist`
- `build_info` (boolean, default `false`) -- also publish a build-info for the uploaded files
- `build_name` (string, default `""`, which is the caller's repository name), `build_number` (string, default `""`, which is `<run_number>.<run_attempt>`) -- up to 200 of letters, digits and `._+~-`; set `build_name` for an event whose payload names no repository
- `dry_run` (boolean, default `false`) -- every check, and Artifactory asked whether a file exists; nothing is uploaded
- `environment` (string, default `""`) -- GitHub Environment for the `publish` job, not used by a dry run
- `runner`, `publish_runner` (string, default `ubuntu-latest`)
- `fetch_depth` (number, default `1`), `submodules` (string, default `"false"`)
- `concurrency_key` (string, default `""`, which keys on `repository` and `target_path`)
- `timeout_minutes` (number, default `30`)

Secrets (pass one form):
- `artifactory_token` -- an access token with deploy permission on the repository, sent as a bearer token
- `artifactory_user` and `artifactory_password` -- basic auth; the password may be an API key

Outputs: `published` (`true` or `false`), `files`, `uploaded`, `build_info` (`true` or `false`), `manifest_sha256`.

Refused before anything is sent: a pattern that is absolute, holds `..` or
matches nothing, a match that is a folder or a symlink, two files with one
name, a name with a character other than letters, digits and `._+~-`, a file
over `max_file_bytes`, files that are not the ones the `pack` job collected, an
`artifactory_url` with a user, a query, plain http or a host name that is not
ASCII, and a `target_path` with
`.` or `..`. A file that already exists at the target fails the run, in a dry
run too, unless `allow_overwrite: true`. A server that lists nothing without a
credential is asked again by the publish step, with it.

Only a 429 is retried, after its `Retry-After`. An upload that gets no answer,
a 5xx, a redirect or an answer that is not JSON is not sent again: Artifactory
may have taken it, so the step fails with a message that the target may have
changed and names how many files were uploaded before it. Look at the target in
Artifactory before running again; a second run is refused for the files that
arrived unless `allow_overwrite` is set. The existence check and the upload
are separate requests: to make a published file immutable whatever runs
against it, also deny overwrite (delete permission) to the deploy user in
Artifactory.

Tagging and the GitHub Release stay with `auto-tag-release.yml` and
`create-github-release.yml`. Declare both triggers in the caller, so a version
whose push event was lost can be published by hand:

```yaml
on:
  push:
    tags: ["*.*.*"]
  workflow_dispatch:

jobs:
  publish-artifactory:
    permissions:
      contents: read
    uses: nikolareljin/ci-helpers/.github/workflows/artifactory-publish.yml@production
    with:
      build_command: make dist
      source_pattern: dist/*.tar.gz
      artifactory_url: https://example.jfrog.io/artifactory
      repository: generic-release-local
      target_path: example-app/${{ github.ref_name }}
    secrets:
      artifactory_token: ${{ secrets.ARTIFACTORY_TOKEN }}
```

## rust-release-tarballs.yml

Workflow: `.github/workflows/rust-release-tarballs.yml`

Purpose: Build a Rust binary for macOS arm64, macOS x86_64 and Linux x86_64

The build runs with `contents: read`; a separate `upload-release` job holds `contents: write`, downloads the built files and publishes them. The caller grants `contents: write`.
(on `ubuntu-22.04`: needs glibc 2.34, so Ubuntu 22.04, Debian 12 and newer;
not Ubuntu 20.04), attach the tarballs to
the release, generate a Homebrew formula and publish it through
[homebrew-tap-publish.yml](#homebrew-tap-publishyml).

`bin_name` must be a plain name: letters, digits and `_`, then also `.`, `+` and `-`; no `..`.

The Linux build is pinned to `ubuntu-22.04` on purpose: the binary links against
the build host's glibc, so it runs on that release and every newer one. GitHub
retires runner images on its own schedule, so `security-weekly.yml` runs
`scripts/check_runner_retirement.sh` every Monday. Once `actions/runner-images`
announces that image's deprecation, the job fails and opens or updates the
`security-weekly` tracking issue. That is the signal to move this build, for
example to `ubuntu-latest` with `container: ubuntu:22.04`, which keeps the same
glibc floor.

Required inputs: `bin_name`, `desc`, `homepage`. Optional:
`formula_class` (default derived from `bin_name`), `license` (default `MIT`),
`release_tag` (default: the pushed tag; set it for a backfill run from
`workflow_dispatch`), `rust_toolchain` (default `stable`),
`macos_deployment_target` (default `10.13`, for the x86_64 build).
Tap inputs and secrets as in
`homebrew-tap-publish.yml` (`tap_repo`, `tap_branch`, `tap_dir`;
`tap_deploy_key` or `tap_token`).

## fpc-release.yml

Workflow: `.github/workflows/fpc-release.yml`

Purpose: Build a Free Pascal (FPC) binary natively on Linux (x86_64), macOS (ARM64 + x86_64),

The build runs with `contents: read`; a separate `release` job holds `contents: write`, downloads the built files and publishes them. The caller grants `contents: write`.
and Windows (x86_64); package each into a release archive; optionally produce Linux packages
(DEB, RPM, AppImage) and a macOS DMG; and optionally upload release archives to a GitHub
release (controlled by `upload_to_release`). SHA256 checksum files are uploaded as CI
artifacts only and are not attached to the release.

**Core inputs:**
- `bin_name` (string, **required**) — binary name without extension (e.g. `pravkal`)
- `build_command` (string, default `"bash build.sh"`) — shell command to compile the binary;
  runs on every platform after FPC is installed
- `working_directory` (string, default `"."`)
- `fetch_depth` (number, default `0`)
- `data_glob` (string, default `""`) — shell glob of runtime data files to bundle with the
  binary (e.g. `"data/_*.KAL data/_*.MOL"`)
- `extra_files` (string, default `"README.md CHANGELOG.md"`) — extra files to include in each
  archive
- `release_tag` (string, default `""`) — tag to build; defaults to the pushed tag
- `upload_to_release` (string, default `"auto"`) — `"auto"` uploads on version-tag pushes or
  when `release_tag` is provided explicitly; `"true"` always, `"false"` never
- `fpc_apt_package` (string, default `"fpc"`) — apt package on Linux runners
- `fpc_brew_formula` (string, default `"fpc"`) — Homebrew formula on macOS runners
- `fpc_choco_package` (string, default `"freepascal"`) — Chocolatey package on Windows runners

**Linux packaging inputs** (optional; require `linux_packages` to be set):
- `linux_packages` (string, default `""`) — comma-separated list of extra Linux package formats
  to build: `deb`, `rpm`, `appimage`. Example: `"deb,rpm,appimage"`. Uses
  [fpm](https://fpm.readthedocs.io/) for DEB/RPM and
  [appimagetool](https://github.com/AppImage/appimagetool) for AppImage. The binary is
  installed to `/usr/share/{bin_name}/` with a thin wrapper in `/usr/bin/` so that runtime data
  files are always found relative to the binary.
- `package_maintainer` (string, default `""`) — DEB/RPM `Maintainer` field
- `package_description` (string, default `""`) — one-line description for DEB/RPM/AppImage
- `package_url` (string, default `""`) — homepage URL for DEB/RPM metadata
- `app_icon` (string, default `""`) — path to a 64×64 PNG icon (relative to
  `working_directory`) for the AppImage; a placeholder is auto-generated when omitted
- `appimagetool_url` (string, default: the appimagetool 1.9.1 x86_64 release) - download URL for
  `appimagetool`. If you override it, set `appimagetool_sha256` to that file's digest too
- `appimagetool_sha256` (string, default: digest of the default URL) - expected SHA256 hex digest
  of the downloaded `appimagetool` binary. Required: the download is always verified, and an
  empty value or a mismatch fails the AppImage build
- `appimagetool_verify` (string) - deprecated and ignored; verification is always on
- `appimage_runtime_url` / `appimage_runtime_sha256` (strings, default: type2-runtime release
  `20251108`, x86_64, and its digest) - the runtime embedded in the AppImage, passed to
  `appimagetool --runtime-file`. Without it appimagetool downloads the rolling `continuous`
  runtime itself. Same rule: an override needs its digest

**macOS packaging inputs:**
- `macos_dmg` (string, default `"false"`) — set to `"true"` to build a `.dmg` disk image on
  each macOS runner (ARM64 + x86_64)

**Output artifacts:**

Archives and optional package extras are uploaded to CI workflow artifacts on every run.
Release upload is controlled by `upload_to_release`: in `"auto"` mode (default) archives are
also uploaded to the GitHub release when triggered by a version-tag push or when `release_tag`
is provided; `"true"` always uploads; `"false"` skips release upload entirely.
Per-platform SHA256 checksum files (`sha256-{label}.txt`) are uploaded as CI workflow
artifacts only — they are not attached to the GitHub release.

| Platform | Archive (CI always / release per `upload_to_release`) | Optional extras (CI always / release per `upload_to_release`) | SHA256 file (CI only) |
|----------|------------------------|--------------------------------|-----------------------|
| Linux x86_64 | `.tar.gz` | `.deb`, `.rpm`, `.AppImage` | `sha256-linux-x86_64.txt` |
| macOS ARM64 | `.tar.gz` | `.dmg` | `sha256-macos-arm64.txt` |
| macOS x86_64 | `.tar.gz` | `.dmg` | `sha256-macos-x86_64.txt` |
| Windows x86_64 | `.zip` | — | `sha256-windows-x86_64.txt` |

Archive naming: `{bin_name}-{tag}-{label}.{ext}`

Example (all formats enabled):

```yaml
on:
  push:
    tags:
      - '[0-9]*.[0-9]*.[0-9]*'
      - 'v[0-9]*.[0-9]*.[0-9]*'

permissions:
  contents: write

jobs:
  release:
    uses: nikolareljin/ci-helpers/.github/workflows/fpc-release.yml@production
    with:
      bin_name: pravkal
      data_glob: "data/_*.KAL data/_*.MOL"
      linux_packages: "deb,rpm,appimage"
      macos_dmg: "true"
      package_maintainer: "Full Name <email@example.com>"
      package_description: "Short description of the application"
      package_url: "https://github.com/owner/repo"
```

## deb-build.yml

Workflow: `.github/workflows/deb-build.yml`

Purpose: Build Debian packages, upload artifacts, and optionally attach the `.deb` to a GitHub release.

The build runs with `contents: read`; a separate `release` job holds `contents: write`, downloads the built files and publishes them. The caller grants `contents: write`. It runs on `release_runner` (default `ubuntu-latest`), not `runner`: a reused self-hosted machine can carry state left by the build.

script-helpers must be at `vendor/script-helpers` (used first when present) or `scripts/script-helpers` (a submodule). The workflow never creates `vendor/`, which would put a Go module in vendor mode.

Inputs:
- `runner` (string, default `ubuntu-latest`)
- `release_runner` (string, default `ubuntu-latest`): runner for the job that publishes the release; it needs the GitHub CLI (`gh`), which GitHub-hosted runners ship
- `ref` (string, default `""`): git ref to build (tag, branch or commit); empty builds the ref the workflow runs on. Set it to the tag to rebuild an older release. Without `release_tag`, the release is named after `ref`: `auto` uploads only when `ref` is a version tag, and `true` fails for any other `ref`.
- `working_directory` (string, default `"."`)
- `fetch_depth` (number, default `0`)
- `prebuild_command` (string, default `"make man"`)
- `build_command` (string, default `""`)
- `extra_packages` (string, default `""`)
- `artifact_name` (string, default `"deb-packages"`)
- `artifact_glob` (string, default `"dist/deb/*.deb"`): with this default, the job copies the `.deb` files the build writes next to `working_directory` into `dist/deb/` (older files left on a reused runner are skipped), and fails when there are none. Set it when `build_command` writes elsewhere; nothing is copied then.
- `upload_to_release` (string, default `"auto"`) — must be `"auto"`, `"true"`, or `"false"` (any other value fails with a clear error). `"true"` always uploads, `"false"` never uploads, `"auto"` uploads only when the workflow is triggered by a version tag push (`refs/tags/X.Y.Z`) or when `release_tag` is provided explicitly.
- `release_notes` (boolean, default `true`): write release notes into the release body; `false` uploads the files and leaves the body as it is, for a release another job published with its own notes.
- `release_tag` (string, default `""`) — tag to attach the `.deb` to; defaults to the pushed tag. Set explicitly when triggering a backfill via `workflow_dispatch`.
- `signing_key_id` (string, default `""`): GPG key fingerprint that signs the published files

Secrets (optional):
- `gpg_private_key` (armored private key), `gpg_passphrase`

With a key, a `sign` job between the build and the release signs every file the release gets: `<file>.asc` for each, plus `SHA256SUMS` and `SHA256SUMS.asc`. It runs no caller command and is the only job with the key, which lives in a temporary keyring for one step. Without a key and key id the release is published unsigned and the run shows a notice. With only one of them, or a `signing_key_id` that is not in `gpg_private_key`, the run fails. A release file whose name starts with `-` or has a newline or backslash is refused while signing. GitHub renames an asset whose name has other characters than letters, digits, `.`, `_` and `-`, so the release job publishes such a file with each of those characters as `.` (`app_1.0~rc1+ds_all.deb` as `app_1.0.rc1.ds_all.deb`), the name GitHub stores and the name its `.asc` and `SHA256SUMS` use; the republish check looks the file up under that name, signed or not. Two files that would get the same name, or a name that would start or end with `.`, fail the run. Only release files are signed; the CI artifact (`artifact_name`) is not.

A file already on the release with the same sha256 is kept. A signed package is never replaced: with a different sha256 the run fails. Signed means the release has `<file>.asc`, or has `SHA256SUMS.asc` and its `SHA256SUMS` lists the file. To publish a fix, release a new version, or delete the package, its `.asc`, `SHA256SUMS` and `SHA256SUMS.asc` from the release by hand. An unsigned package with a different sha256 is replaced, with a warning, so a bad unsigned build can be fixed in place; an unsigned `SHA256SUMS` is replaced the same way. A published `.asc` is kept only next to its unchanged file; next to a new file the run fails, because the old signature would not verify. A run that adds a package to a release with a signed `SHA256SUMS` fails until `SHA256SUMS` and `SHA256SUMS.asc` are deleted, since a signed list is not replaced. A release that was unsigned and is rebuilt with signing on gets the new packages, their `.asc` files and a new signed `SHA256SUMS`. With signing on, `artifact_glob` must not match `SHA256SUMS` or `.asc` files: the `sign` job writes them.

Verify a download: `gpg --verify SHA256SUMS.asc SHA256SUMS && sha256sum -c --ignore-missing SHA256SUMS`.

Example (automatic release upload on tag push):

```yaml
jobs:
  deb:
    uses: nikolareljin/ci-helpers/.github/workflows/deb-build.yml@production
    with:
      working_directory: "."
    permissions:
      contents: write
```

Example (manual backfill to an existing release):

```yaml
jobs:
  deb:
    uses: nikolareljin/ci-helpers/.github/workflows/deb-build.yml@production
    with:
      working_directory: "."
      release_tag: "1.2.3"
    permissions:
      contents: write
```

Example (signed release; names from [packaging.md](packaging.md)):

```yaml
jobs:
  deb:
    uses: nikolareljin/ci-helpers/.github/workflows/deb-build.yml@production
    with:
      signing_key_id: ${{ vars.GPG_KEY_ID }}
    secrets:
      gpg_private_key: ${{ secrets.GPG_PRIVATE_KEY }}
      gpg_passphrase: ${{ secrets.GPG_PASSPHRASE }}
    permissions:
      contents: write
```

## php-scan.yml

Workflow: `.github/workflows/php-scan.yml`

Purpose: Run PHP unit tests, framework linting, and a WP-CLI scan with demo content when detected.

Inputs (selected):
- `runner` (string, default `ubuntu-24.04`: the ondrej/php PPA has no suite for `ubuntu-latest` (26.04) yet; it returns to `ubuntu-latest` when the PPA ships one)
- `working_directory` (string, default `"."`)
- `php_version` (string, default `8.4`)
- `composer_command` (string, default `composer install --no-interaction --prefer-dist`)
- `audit_command` (string, default `composer audit --no-interaction`) -- dependency
  advisories from the Packagist security API. **On by default**: it ships with
  Composer 2.4 and later, needs no account and no key. Set to `""` to disable
  the stage.

  Composer 2.9 already refuses to **resolve** a package with a known advisory,
  so this stage is not the first line of defence. It is the second one, and it
  covers the case the block cannot: `composer install` from an existing
  `composer.lock` does not resolve, so a lock written while its packages were
  clean goes on installing after they stop being clean.
- `unit_command` (string, default `vendor/bin/phpunit`)
- `lint_wp_command` (string, default `vendor/bin/phpcs --standard=WordPress --extensions=php`, only runs when WordPress is detected)
- `lint_drupal_command` (string, default `vendor/bin/phpcs --standard=Drupal --extensions=php`, only runs when Drupal is detected)
- `lint_laravel_command` (string, default `vendor/bin/pint --test`; without `--test` pint rewrites files and always succeeds)
- `wp_cli_scan` (boolean, default `true`, only runs when WordPress is detected)
- `wp_root` (string, default `wp-cli-site`) - where the scan installs a throwaway WordPress site
- `wp_site_url` (string, default `http://localhost:8080`), `wp_site_title` (string, default `CI Site`)
- `wp_admin_user` (string, default `admin`), `wp_admin_password` (string, default `""`: a random password per run), `wp_admin_email` (string, default `admin@example.com`) - credentials for that throwaway site only
- `wp_posts_count` (number, default `10`) - demo posts generated before the scan
- `lint_pimcore_command` (string, default `vendor/bin/phpcs --standard=PSR12 --extensions=php src/`, only runs when Pimcore is detected)
- `fetch_depth` (number, default `0`)

PHP is installed by `scripts/setup_php.sh`, which the job checks out from this
library at the workflow's own commit; no third-party action. The version comes
from apt: the image's own packages when they hold it (8.3 on `ubuntu-24.04`),
else the ondrej/php PPA, added under the signing key whose fingerprint is
pinned in `toolchain-pins.env` and refused when the fetched key does not match.
`php_version` must be `X.Y` (`8.4`; not `latest`, `nightly` or `8.4.1`), and
only an Ubuntu or Debian runner is supported (on Debian only a version its
own sources hold, as the PPA builds for Ubuntu only). The script installs the
extension packages the replaced action's builds carried (bcmath, bz2, curl, gd,
gmp, intl, mbstring, mysql, opcache, pgsql, readline, soap, sqlite3, xml, xsl,
zip), Xdebug with `xdebug.mode=coverage`, `date.timezone=UTC` and
`memory_limit=-1` (an ini value setting `extension` or `zend_extension`, or
holding a `;`, is refused), points `php`, `phar`, `php-config`, `phpize` and `phpdbg`
at the version with `update-alternatives`, and checks that `php -v` reports
it. Composer is the release pinned in `toolchain-pins.env` (`COMPOSER_VERSION`,
`COMPOSER_PHAR_SHA256`), downloaded from getcomposer.org and installed only
after its sha256 matches; `COMPOSER_PROCESS_TIMEOUT=0`,
`COMPOSER_NO_INTERACTION=1` and `COMPOSER_NO_AUDIT=1` are exported for the
later steps as before. No GitHub token is written to Composer's `auth.json`;
a job that hits the GitHub API rate limit during `composer install` sets
`COMPOSER_AUTH` itself. Opcache JIT is not switched on (the action wrote
`opcache.jit=1235` into every php.ini).
The PHP jobs run on `ubuntu-24.04` by default (the generic workflows when
`php_version` is set): the ondrej/php PPA has no suite for `ubuntu-latest`
(26.04) yet, and on a 26.04 runner a version its own sources lack fails with a
message naming `ubuntu-24.04`. `runner` still overrides it. Switch the default
back to `ubuntu-latest` when the PPA ships a 26.04 suite;
`scripts/check_php_runner.py` holds the jobs to 24.04 until then.

Example:

```yaml
jobs:
  php_scan:
    uses: nikolareljin/ci-helpers/.github/workflows/php-scan.yml@production
```

## python-scan.yml

Workflow: `.github/workflows/python-scan.yml`

Purpose: Run Python lint, unit tests, and Django tests when a Django project is detected.

Inputs:
- `runner` (string, default `ubuntu-latest`)
- `working_directory` (string, default `"."`)
- `python_version` (string, default `3.13`)
- `install_command` (string, default `if [ -f requirements.txt ]; then python -m pip install -r requirements.txt; elif [ -f pyproject.toml ]; then python -m pip install .; fi`)
- `lint_command` (string, default `python -m pip install ruff && ruff check .`)
- `audit_command` (string, default `""`) -- dependency advisories, off unless set
- `bandit_command` (string, default `""`) -- Python SAST, off unless set

Both are off because turning them on here would change the result of builds
this repository does not own. Measured on 2026-09-29 across the five
repositories that call this preset: two fail `pip-audit` today (`django
4.2.30`, `starlette 0.37.2`) and four fail `bandit`. Turn them on per
repository, where the finding can be looked at:

```yaml
with:
  audit_command: "if [ -f requirements.txt ]; then pipx run --spec pip-audit==2.10.1 pip-audit -r requirements.txt; elif [ -f pyproject.toml ]; then pipx run --spec pip-audit==2.10.1 pip-audit .; else echo "::error::audit_command is set but $(pwd) has neither requirements.txt nor pyproject.toml, so nothing was audited"; exit 1; fi"
  bandit_command: "pipx run bandit -q -r . -ll --exclude ./.venv,./venv,./node_modules,./build,./dist"
```

Two things about those lines, both measured rather than stylistic:

- Bare `pip-audit` audits the **ambient environment**. On a runner that means
  it reports the runner's own `pip` and fails a build over a package the
  project never chose. `-r requirements.txt` and `pip-audit .` audit the
  project.
- Bandit's exclusions are not optional. Without them it walks any local
  virtualenv and reports third-party code as the project's: on three of this
  preset's callers that is 132, 275 and 126 findings, against 1, 12 and 1 in
  code they own.
- Both run through `pipx`, which is preinstalled on GitHub-hosted runners. On a
  self-hosted runner without it the stage fails with `pipx: command not found`,
  which is loud and correct. `pip install` is the thing to avoid: installing
  either tool into the project's environment can upgrade the project's own
  dependencies (`packaging`, `requests`), and these stages run before the lint
  and the tests.
- The audit line ends in an `else` that fails. A working directory with neither
  `requirements.txt` nor `pyproject.toml` would otherwise give a green audit
  stage that audited nothing.
- `unit_command` (string, default `python -m pip install pytest && python -m pytest`)
- `django_command` (string, default `if [ -f manage.py ]; then python manage.py test; fi`, only runs when Django is detected)
- `fetch_depth` (number, default `0`)

Example:

```yaml
jobs:
  python_scan:
    uses: nikolareljin/ci-helpers/.github/workflows/python-scan.yml@production
```

## go-scan.yml

Workflow: `.github/workflows/go-scan.yml`

Purpose: Run Go lint, tests, and gosec scanning.

gosec is built with `go install` at the version pinned in the library's
`scanner-pins.env`, so the Go module checksum database verifies it; no
container action. It runs in `working_directory`, as lint and tests do.

Inputs:
- `runner` (string, default `ubuntu-latest`)
- `working_directory` (string, default `"."`)
- `go_version` (string, default `go.mod`: Go from `<working_directory>/go.mod`, its `toolchain` line when present; a version overrides it)
- `lint_command` (string, default `test -z "$(gofmt -l .)" && go vet ./...`)
- `test_command` (string, default: `go mod download`, then `go test -race ./...` where cgo is on and the platform supports it, else `go test ./...`; see the Go preset in `docs/presets.md`)
- `gosec_args` (string, default `./...`)
- `fetch_depth` (number, default `0`)
- `vulncheck_packages` (string, default `./...`) - the package pattern for `govulncheck`. Not the same as `gosec_args`.

Example:

```yaml
jobs:
  go_scan:
    uses: nikolareljin/ci-helpers/.github/workflows/go-scan.yml@production
```

## rust-scan.yml

Workflow: `.github/workflows/rust-scan.yml`

Purpose: Run Rust lint, tests, and cargo-audit.

The toolchain comes from the rustup the runner ships (`rustup toolchain
install <rust_toolchain> --profile minimal` with each component), through
`scripts/setup_rust.sh`, which the job checks out from this library at the
workflow's own commit; no third-party action. A runner without rustup gets
`rustup-init` at the version and sha256 pinned in the library's
`toolchain-pins.env`, run only after the digest matches. `rust_toolchain` takes
what rustup takes (`stable`, `beta`, `nightly`, `nightly-2026-01-01`, `1.75.0`,
`1.75`) and the relative forms `stable minus 2 releases` and `stable 3 months
ago`. The step exports `CARGO_INCREMENTAL=0` and `CARGO_TERM_COLOR=always` to
the job unless the caller set them. The same step and script serve `rust.yml`,
`ci.yml`, `pr-gate.yml`, `rust-release.yml`, `rust-release-tarballs.yml` and
the three Tauri workflows.

Inputs:
- `runner` (string, default `ubuntu-latest`)
- `working_directory` (string, default `"."`)
- `rust_toolchain` (string, default `stable`)
- `rust_components` (string, default `rustfmt, clippy`)
- `lint_command` (string, default `cargo fmt -- --check && cargo clippy --all-targets -- -D warnings`).
  `--all-targets` because clippy otherwise checks the library and nothing else:
  a warning in test code passes `cargo clippy -- -D warnings` and fails with it.
- `test_command` (string, default `cargo fetch && cargo test`)
- `audit_command` (string, default `cargo audit`)
- `fetch_depth` (number, default `0`)

Example:

```yaml
jobs:
  rust_scan:
    uses: nikolareljin/ci-helpers/.github/workflows/rust-scan.yml@production
```

## java-scan.yml

Workflow: `.github/workflows/java-scan.yml`

Purpose: Run Java lint, tests, and OWASP dependency checks.

Inputs:
- `runner` (string, default `ubuntu-latest`)
- `working_directory` (string, default `"."`)
- `java_version` (string, default `17`)
- `lint_command` (string, default `""`; `mvn -B -DskipTests checkstyle:check` fails on a project with no ruleset)
- `test_command` (string, default `mvn -B test`)
- `fetch_depth` (number, default `0`)
- `dependency_check_command` (string, default `""`). dependency-check 9.0 onward
  needs an NVD API key; without one the data update fails and takes the build
  with it. A repository with a key passes the secret `nvd_api_key` and sets:

  ```yaml
  dependency_check_command: >-
    mvn -B org.owasp:dependency-check-maven:13.0.0:check
    -DfailBuildOnCVSS=7
  ```

  Keep `-DfailBuildOnCVSS`: the plugin's own default threshold of 11 never fails.
  The key never reaches the job that runs this command. A separate `nvd` job
  holds it, runs the dependency-check CLI pinned in `scanner-pins.env`
  (13.0.0) with `--updateonly`, and passes the data to the scan job as an
  artifact with a sha256 manifest. The command gets the data in `DC_DATA_DIR`,
  and `MAVEN_ARGS` carries `-DdataDirectory=$DC_DATA_DIR -DautoUpdate=false`.
  Use plugin 13.x so the data format matches the CLI.
  A data file over 60 MiB travels as `<name>.split-NNN` parts, each of which
  the artifact check reads in full, and is joined again before
  the command runs.
- `nvd_runner` (string, default `ubuntu-latest`): runner for the `nvd` job.

Example:

```yaml
jobs:
  java_scan:
    uses: nikolareljin/ci-helpers/.github/workflows/java-scan.yml@production
```

## csharp-scan.yml

Workflow: `.github/workflows/csharp-scan.yml`

Purpose: Run .NET lint, tests, and list vulnerable packages.

Inputs:
- `runner` (string, default `ubuntu-latest`)
- `working_directory` (string, default `"."`)
- `dotnet_version` (string, default `8.0.x`)
- `project` (string, default `""`) — project or solution to restore, build, test and format. Required whenever the directory does not hold exactly one project or solution; validated, and may not begin with `-`.
- `lint_command` (string, default `dotnet format --verify-no-changes`) - the SDK built-in; with `project` set and this left at the default, the project is passed to it. Use the built-in, not the standalone `dotnet-format` tool: the tool reads `--verify-no-changes` as a file name and exits 1.
- `test_command` (string, default `dotnet restore && dotnet test`) — with `project` set and this left at the default, the project is passed to restore and test. `""` disables the stage.
- `vuln_command` (string, default runs `dotnet list package --vulnerable --include-transitive` and fails when it lists vulnerable packages, since that command exits 0 either way)
- `fetch_depth` (number, default `0`)

Example:

```yaml
jobs:
  csharp_scan:
    uses: nikolareljin/ci-helpers/.github/workflows/csharp-scan.yml@production
```

## validate-dotnet-project.yml

Workflow: `.github/workflows/validate-dotnet-project.yml`

Purpose: Refuse a `project` value that `dotnet` would misread. `csharp.yml` and
`csharp-scan.yml` call it before they build; call it yourself only when you
pass a project path to your own `dotnet` steps.

It fails on a value that starts with `-` (read as an option), has a leading or
trailing space, or holds a character other than letters, digits, `.`, `_`,
`/`, `-` and space. An empty value passes.

Inputs:
- `project` (string, default `""`)
- `runner` (string, default `ubuntu-latest`) - not taken from the caller's runner, since the job is one check

Example:

```yaml
jobs:
  validate:
    uses: nikolareljin/ci-helpers/.github/workflows/validate-dotnet-project.yml@production
    with:
      project: src/App/App.csproj
```

## node-scan.yml

Workflow: `.github/workflows/node-scan.yml`

Purpose: Run Node.js lint/test/audit and optional build.

Inputs:
- `runner` (string, default `ubuntu-latest`)
- `working_directory` (string, default `"."`)
- `node_version` (string, default `22`)
- `install_command` (string, default `npm ci`)
- `lint_command` (string, default `npm run --if-present lint`)
- `test_command` (string, default `npm test`)
- `audit_command` (string, default `npm audit --audit-level=high`)
- `build_command` (string, default `""`)
- `fetch_depth` (number, default `0`)

Example:

```yaml
jobs:
  node_scan:
    uses: nikolareljin/ci-helpers/.github/workflows/node-scan.yml@production
```

## react-scan.yml

Workflow: `.github/workflows/react-scan.yml`

Purpose: Run React lint/test/build with npm audit.

Inputs:
- `runner` (string, default `ubuntu-latest`)
- `working_directory` (string, default `"."`)
- `node_version` (string, default `22`)
- `install_command` (string, default `npm ci`)
- `lint_command` (string, default `npm run --if-present lint`)
- `test_command` (string, default `npm test`)
- `audit_command` (string, default `npm audit --audit-level=high`)
- `build_command` (string, default `npm run build`)
- `fetch_depth` (number, default `0`)

Example:

```yaml
jobs:
  react_scan:
    uses: nikolareljin/ci-helpers/.github/workflows/react-scan.yml@production
```

## vue-scan.yml

Workflow: `.github/workflows/vue-scan.yml`

Purpose: Run Vue lint/test/build with npm audit.

Inputs:
- `runner` (string, default `ubuntu-latest`)
- `working_directory` (string, default `"."`)
- `node_version` (string, default `22`)
- `install_command` (string, default `npm ci`)
- `lint_command` (string, default `npm run --if-present lint`)
- `test_command` (string, default `npm test`)
- `audit_command` (string, default `npm audit --audit-level=high`)
- `build_command` (string, default `npm run build`)
- `fetch_depth` (number, default `0`)

Example:

```yaml
jobs:
  vue_scan:
    uses: nikolareljin/ci-helpers/.github/workflows/vue-scan.yml@production
```

## pnpm-scan.yml

Workflow: `.github/workflows/pnpm-scan.yml`

Purpose: Run pnpm lint/test/build and `pnpm audit`. Installs with
`pnpm install --frozen-lockfile`.

Inputs:
- `runner` (string, default `ubuntu-latest`)
- `working_directory` (string, default `.`)
- `fetch_depth` (number, default `0`)
- `node_version` (string, default `22`)
- `pnpm_version` (string, default `latest`)
- `lint_command` (string, default `pnpm run --if-present lint`)
- `test_command` (string, default `pnpm run test`)
- `build_command` (string, default `pnpm run build`)
- `audit_filters` (string, default `""`) - space-separated workspace filters, each audited on its own. Empty runs one audit of the whole workspace.
- `audit_level` (string, default `high`)

Example:

```yaml
jobs:
  pnpm_scan:
    uses: nikolareljin/ci-helpers/.github/workflows/pnpm-scan.yml@production
    with:
      audit_filters: "@acme/web @acme/api"
```

## docker-scan.yml

Workflow: `.github/workflows/docker-scan.yml`

Purpose: Build a Docker image and scan it with Trivy.

Trivy is the release binary pinned by version and sha256 in the library's
`scanner-pins.env`, downloaded and verified in the job; no third-party action.
The vulnerability database is fetched in its own step and the scan runs with
`--skip-db-update --offline-scan --disable-telemetry --skip-version-check`.

Inputs:
- `runner` (string, default `ubuntu-latest`)
- `working_directory` (string, default `"."`)
- `image_name` (string, default `ci-image:latest`)
- `dockerfile` (string, default `Dockerfile`)
- `context` (string, default `"."`)
- `fetch_depth` (number, default `0`)
- `trivy_ignore_unfixed` (string, default `true`) - skip findings with no fixed version.
- `trivy_severity` (string, default `CRITICAL,HIGH`)
- `fail_on_findings` (boolean, default `true`)
- `run_snyk` (boolean, default `false`). Snyk is disabled: it is a cloud
  service that receives the image's dependency graph and metadata, and a scan
  job here sends code and data to nobody. The input stays so existing callers
  keep parsing. With `run_snyk: true` the job warns and writes a summary line,
  and nothing else happens:

  ```
  Warning: Snyk scan disabled: run_snyk is on, but Snyk is disabled in docker-scan...
  ```

- `snyk_severity_threshold` (string, default `high`) - unused; Snyk is disabled.

Secrets:
- `snyk_token` - unused; Snyk is disabled. Never read. Kept so a caller
  passing it keeps parsing.

Example:

```yaml
jobs:
  docker_scan:
    uses: nikolareljin/ci-helpers/.github/workflows/docker-scan.yml@production
    with:
      image_name: "app:ci"
```

## pimcore.yml

Workflow: `.github/workflows/pimcore.yml`

Purpose: Preset for Pimcore bundle CI. Runs PHPCS and PHPUnit against the
caller's Docker Compose stack, over one or more PHP versions.

Inputs (selected):
- `runner` (string, default `ubuntu-24.04`: the ondrej/php PPA has no suite for `ubuntu-latest` (26.04) yet; it returns to `ubuntu-latest` when the PPA ships one)
- `compose_file` (string, default `test/docker-compose.yml`)
- `bundle_src` (string, default `"."`) and `bundle_src_env` (string, default `BUNDLE_SRC`)
- `php_service` (string, default `php`), `db_service` (string, default `db`), `db_wait_seconds` (string, default `"20"`)
- `php_versions` (string, default `'["8.3", "8.4"]'`) — JSON array; one matrix leg per version. Any versions may be passed; they are not validated against an allow-list
- `php_version` (string, default `""`) — test exactly one version; **overrides** `php_versions`
- `php_version_env` (string, default `PHP_VERSION`) — env var the selected version is exported as, for the compose file to read as a build argument. `""` exports nothing
- `composer_command`, `phpcs_command`, `phpstan_command`, `phpunit_command`, `phpunit_coverage_command`
- `fail_on_findings` (boolean, default `true`), `cleanup` (boolean, default `true`)
- `upload_artifact` (boolean, default `false`), `artifact_name` (string, default `bundle-check-results`)
- `out_dir` (string, default `test/tmp`) - where results are written.

Example:

```yaml
jobs:
  pimcore:
    uses: nikolareljin/ci-helpers/.github/workflows/pimcore.yml@production
    with:
      compose_file: docker-test/docker-compose.yml
      php_versions: '["8.3", "8.4"]'
```

Note: `php_version` alone configures only the optional standalone (host) PHP
used by `php_lint_command` and friends. The containerised checks take their PHP
from your compose file, which is why the version is also exported via
`php_version_env`. See [Presets](presets.md#choosing-php-versions).

## pimcore-bundle-check.yml

Workflow: `.github/workflows/pimcore-bundle-check.yml`

Purpose: The single-version worker behind `pimcore.yml`. Brings up the compose
stack, installs dependencies, and runs lint, static analysis and tests inside
it. Call `pimcore.yml` instead unless you are driving one specific version and
want no matrix.

Inputs: as `pimcore.yml`, minus `php_versions` (it takes one `php_version`),
plus four that run outside the compose stack. In full:

- `runner` (string, default `ubuntu-24.04`: the ondrej/php PPA has no suite for `ubuntu-latest` (26.04) yet; it returns to `ubuntu-latest` when the PPA ships one)
- `compose_file` (string, default `test/docker-compose.yml`)
- `bundle_src` (string, default `.`)
- `bundle_src_env` (string, default `BUNDLE_SRC`) - the variable the compose file reads the bundle path from
- `php_service` (string, default `php`)
- `db_service` (string, default `db`)
- `db_wait_seconds` (string, default `20`)
- `out_dir` (string, default `test/tmp`)
- `php_version` (string, default `""`)
- `php_version_env` (string, default `PHP_VERSION`) - the variable the version is exported as; empty exports nothing
- `composer_command` (string, default `composer install --no-interaction --prefer-dist`)
- `php_lint_command` (string, default `""`) - runs on the runner, before the stack starts
- `phpcs_standalone_command` (string, default `""`) - runs on the runner
- `phpunit_standalone_command` (string, default `""`) - runs on the runner
- `phpunit_working_directory` (string, default `.`) - where the standalone PHPUnit runs
- `phpcs_command` (string, default `vendor/bin/phpcs --standard=PSR12 --extensions=php src/`) - runs inside the stack
- `phpstan_command` (string, default `""`)
- `phpunit_command` (string, default `vendor/bin/phpunit --testdox`)
- `phpunit_coverage_command` (string, default `""`)
- `fail_on_findings` (boolean, default `true`)
- `cleanup` (boolean, default `true`)
- `upload_artifact` (boolean, default `false`)
- `artifact_name` (string, default `bundle-check-results`)

## auto-tag.yml

Workflow: `.github/workflows/auto-tag.yml`

Purpose: The tag-only, least-privilege version of the release automation. On a push to the default branch that is a merged `release/[v]X.Y.Z[-rc[.]N]` PR, it creates+pushes the version tag. It can also move the floating `production` tag — opt-in via `update_production_tag`, and only for a final `X.Y.Z`. It does **not** dispatch a follow-up workflow.

Permissions: needs only `contents: write` + `pull-requests: read`. **No `actions: write`** — prefer this workflow whenever you do not need the auto-dispatch feature.

Inputs: `runner`, `fetch_depth`, `default_branch`, `update_production_tag` (same meaning as in `auto-tag-release.yml`). Outputs: `version`, and `is_prerelease` (`"true"`/`"false"`) so a caller can gate a follow-up job on whether the release is a candidate without re-deriving the rule from the version string.

Only a release branch in the repository itself counts: a merged PR whose `release/X.Y.Z` head branch lives in a fork is logged and skipped (no tag, `production` untouched, `version` empty).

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

## auto-tag-release.yml

Workflow: `.github/workflows/auto-tag-release.yml`

Purpose: Auto-tag releases when a `release/[v]X.Y.Z`, `release/[v]X.Y.Z-rcN`, or `release/[v]X.Y.Z-rc.N` PR is merged into the default branch, **plus** optionally dispatch a follow-up workflow. Tagging is delegated to `auto-tag.yml`; this workflow adds the dispatch job.

**Permissions:** callers must grant `actions: write` **in addition to** `contents: write` + `pull-requests: read` — even if they never set `release_workflow`. GitHub validates a reusable workflow's declared permissions at startup regardless of the dispatch job's `if:` gate, so omitting `actions: write` fails the run with *"requesting 'actions: write', but is only allowed 'actions: none'"*. If you do not need auto-dispatch, use [`auto-tag.yml`](#auto-tagyml) instead.

Notes:
- Detects the repo default branch; falls back to `main` if missing.
- Only tags pushes that land on the actual default branch.
- Falls back to parsing only the merge commit subject when GitHub has not yet associated the merge commit with its PR.
- Validates the PR referenced by the merge subject before tagging, instead of trusting the commit message alone.
- Warns and skips tagging when the caller omitted `pull-requests: read`, because both the primary lookup and fallback validation require that permission.
- Fails the workflow if the tag already exists (prevents merge from appearing successful).

Inputs:
- `runner` (string, default `ubuntu-latest`)
- `fetch_depth` (number, default `0`)
- `default_branch` (string, default `""`, uses repo default)
- `update_production_tag` (boolean, default `false`): when `true`, a separate `production` job runs `create_production.sh` after a final version is tagged (concurrency group `ci-helpers-production-move-<owner>/<repo>`, shared with every workflow that moves `production`). Moving a floating `production` ref is opt-in: calling this workflow buys you tagging, and nothing else happens unless you ask. Set it to `true` only in a repository that carries a `production` ref. It moves the `production` tag, and the `production` branch only if the remote already has one (never created). The job runs this library's `scripts/create_production.sh` from a verified copy; a copy in the calling repository is not run.
- `release_workflow` (string, default `""`) — filename of a local `workflow_dispatch` workflow to trigger after the version tag is pushed (e.g. `"create-github-release.yml"`). The workflow is dispatched with `release_tag` set to the detected version, using `gh workflow run --ref <tag>`. Requires `actions: write` on the caller. Leave empty to skip auto-dispatch.

Outputs:
- `version` - the version tagged; empty when the push was not a `release/*` merge. Gate follow-up jobs on `needs.<job>.outputs.version`.
- `is_prerelease` - `"true"` when that version carries a pre-release suffix.

**`production` moves only for a final `X.Y.Z`.** A merged `release/X.Y.Z-rcN` is tagged so the candidate can be exercised by a pilot consumer, and `production` stays where it is regardless of `update_production_tag`. There is no input for this — a candidate that moved `production` would be live the moment it merged, which is the opposite of cutting one. Promote a candidate by cutting `release/X.Y.Z` (with `CHANGELOG`, `VERSION` and any other reference to the version updated to drop the `-rcN`); merging that tags `X.Y.Z` and moves `production`.

Example (tag only, no production tag, no GitHub Release) — use `auto-tag.yml`, which needs no `actions: write`:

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
    with:
      update_production_tag: false
```

Example (tag + auto-create GitHub Release via dispatch):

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
      update_production_tag: false
      release_workflow: create-github-release.yml
```

See `create-github-release.yml` below for the local wrapper workflow that must exist in the calling repo.

## update-production.yml

Purpose: move a floating ref (`production` by default) onto a tag **you pick, by hand**. Manual and opt-in — nothing calls it on a push, a merge or a schedule, and a repository gets it only by adding a `workflow_dispatch` wrapper of its own.

The two ways `production` can move are **independent**, and a repository may have either, both or neither:

| | how it moves | when |
|---|---|---|
| automatic | `auto-tag.yml` with `update_production_tag: true` | a `release/X.Y.Z` merge, final versions only |
| manual | this workflow | whenever a human runs it and names a tag |

Release candidates are deliberately accepted here. Automatic tagging never moves `production` for a candidate — that is a rule, not an option — so this is how a candidate that has been exercised on a pilot consumer gets promoted without waiting for a final `X.Y.Z`, and how a bad move is rolled back onto an earlier tag.

Runs this library's `scripts/create_production.sh` from a verified copy, the same script `auto-tag.yml` uses; a copy in the calling repository is not run. This workflow passes it `--allow-prerelease --allow-rollback`; the tag must still be on the default branch.

Every workflow that moves `production` (`auto-tag.yml`, `production-branch.yml`, this one) runs in the concurrency group `ci-helpers-production-move-<owner>/<repo>`, so a manual move waits for a release in flight. Do not give a caller workflow the same group name: the inner job would wait on its own caller.

Inputs:

- `tag` (string, **required**) — tag to point the ref at, e.g. `1.2.3` or `1.2.3-rc1`. Must already exist on the remote, on the default branch.
- `ref_name` (string, default `production`) — the floating tag and branch to move. `main`, `master` and `HEAD` are refused.
- `update_branch` (boolean, default `true`): also move `refs/heads/<ref_name>`, not just the tag, if that branch already exists on the remote. The branch is never created: without it only the tag moves and the log says `<ref_name> branch does not exist on <remote>; moving the tag only`.
- `dry_run` (boolean, default `false`) — run every check `create_production.sh` makes (`--dry-run`) and report what would move, push nothing. A tag the real run would refuse fails the dry run too. Worth a first run whenever the target is a candidate or a rollback.
- `runner` (string, default `ubuntu-latest`)

Every run writes a job summary naming the target commit, what the ref points at now (read from the remote, since a moved tag does not update on a plain fetch), and whether the target is a pre-release.

Wrapper to add in a consumer:

```yaml
name: Update production
on:
  workflow_dispatch:
    inputs:
      tag:
        description: "Tag to point production at (e.g. 1.2.3 or 1.2.3-rc1)"
        type: string
        required: true
      dry_run:
        description: "Report what would move, push nothing"
        type: boolean
        default: false

permissions:
  contents: write

jobs:
  update:
    uses: nikolareljin/ci-helpers/.github/workflows/update-production.yml@production
    with:
      tag: ${{ inputs.tag }}
      dry_run: ${{ inputs.dry_run }}
```

To restrict who may run it, point the wrapper's job at a GitHub Environment with required reviewers; the dispatch then waits for an approval before the ref moves.


## create-github-release.yml

Workflow: `.github/workflows/create-github-release.yml`

Purpose: Create a GitHub Release for a version tag. Extracts release notes from `CHANGELOG.md` when a matching `## DATE — VERSION` section exists; falls back to GitHub auto-generated release notes otherwise. Re-runs are safe: `scripts/github_release.sh` (the GitHub CLI, `gh release create`, `edit` and `upload`) updates an existing release when the tag already has one.

Triggers:
- `workflow_dispatch` with `release_tag` input — used by the `release_workflow` dispatch mechanism in `auto-tag-release.yml`.
- `workflow_call` with `release_tag` input — for direct use from other workflows.

Inputs:
- `release_tag` (string, required) -- version tag to release (e.g. `1.2.3`, or `v1.2.3` with `tag_prefix: v`).
- `tag_prefix` (string, default `""`) -- the part of `release_tag` before the version; up to 20 of `A-Z a-z 0-9 . _ -`, starting with a letter or digit, no `..`. `release_tag` must be the prefix followed by `X.Y.Z`, `X.Y.Z-rcN` or `X.Y.Z-rc.N`. The CHANGELOG section and the pre-release flag are read from the version after the prefix. `scripts/github_release.sh` marks only a bare or `v`-prefixed stable tag Latest; a release under any other prefix is not marked Latest.

**Using in external repos**

Create a thin local wrapper at `.github/workflows/create-github-release.yml` in your repo:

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

Then wire your auto-tag caller to dispatch it:

```yaml
# .github/workflows/auto-tag-release-push.yml
permissions:
  contents: write
  pull-requests: read
  actions: write
jobs:
  tag:
    uses: nikolareljin/ci-helpers/.github/workflows/auto-tag-release.yml@production
    with:
      update_production_tag: false
      release_workflow: create-github-release.yml
```

The local wrapper is required because `gh workflow run` dispatches workflows in the current repo, not in ci-helpers. Repos that push tags via a PAT (not `GITHUB_TOKEN`) can use `on: push: tags:` and call `workflow_call` directly instead.

**CHANGELOG format**

Notes are extracted from `CHANGELOG.md` when a line matches `## <date> — <version>`:

```markdown
## 2026-06-12 — 1.2.3

### Added
- New feature X

### Fixed
- Bug in Y
```

Any other format, or no `CHANGELOG.md`, triggers GitHub auto-generated release notes.

## release-tag-gate.yml

Workflow: `.github/workflows/release-tag-gate.yml`

Purpose: Block PRs if a `release/[v]X.Y.Z`, `release/[v]X.Y.Z-rcN`, or `release/[v]X.Y.Z-rc.N` branch targets the default branch and the tag already exists.

The repo-local `release-tag-check.yml` workflow also validates that `VERSION` matches `release/[v]X.Y.Z[-rcN]` or `release/[v]X.Y.Z[-rc.N]` on `create` and `push` events for `release/*` branches.

Inputs:
- `runner` (string, default `ubuntu-latest`)
- `fetch_depth` (number, default `0`)
- `release_branch` (string, default `""`, uses PR head/ref)
- `base_branch` (string, default `""`, uses PR base)
- `default_branch` (string, default `""`, uses repo default)

A non-empty input takes precedence over the value read from the event.

Example:

```yaml
name: Release Tag Gate
on:
  pull_request:

jobs:
  gate:
    uses: nikolareljin/ci-helpers/.github/workflows/release-tag-gate.yml@production
```

## release-build.yml

Workflow: `.github/workflows/release-build.yml`

Purpose: Build release artifacts in any language and publish a GitHub Release.

The build runs with `contents: read`; a separate `release` job holds `contents: write`, downloads the built files and publishes them. The caller grants `contents: write`. It runs on `release_runner` (default `ubuntu-latest`), not `runner`: a reused self-hosted machine can carry state left by the build.

Inputs (selected):
- `runner` (string, default `ubuntu-latest`; with `php_version` set, `ubuntu-latest` runs on `ubuntu-24.04`, as the ondrej/php PPA has no 26.04 suite yet)
- `release_runner` (string, default `ubuntu-latest`): runner for the job that publishes the release; it needs the GitHub CLI (`gh`), which GitHub-hosted runners ship
- `working_directory` (string, default `"."`)
- `fetch_depth` (number, default `0`)
- `node_version`, `java_version`, `dotnet_version`, `python_version`, `go_version`, `flutter_version`, `flutter_channel`, `php_version` (optional toolchain setup). Flutter is installed by `scripts/setup_flutter.sh` from a checkout of this library at the workflow's commit, as `ci.yml` installs it: the official release archive checked against the manifest's sha256, the `stable` default pinned in `toolchain-pins.env`; `flutter_channel` takes `stable`, `beta` or `dev`.
- `lint_command` (string, default `""`)
- `test_command` (string, default `""`)
- `build_command` (string, default `""`)
- `artifact_paths` (string, default `""`, supports globs)
- `upload_artifact` (boolean, default `false`)
- `artifact_name` (string, default `release-artifacts`)
- `release_tag` (string, default `""`)
- `release_name` (string, default `""`; empty names the release after its tag)
- `release_notes` (string, default `""`)
- `generate_release_notes` (boolean, default `true`)
- `binary_links` (string, default `""`, `label|filename` per line)
- `binary_base_url` (string, default `""`)
- `timeout_minutes` (number, default `30`) — job timeout. Thirty rather than twenty because a release build does more than a PR gate.

Example:

```yaml
name: Release Build
on:
  push:
    tags: [ "v*.*.*" ]

jobs:
  release:
    uses: nikolareljin/ci-helpers/.github/workflows/release-build.yml@production
    with:
      lint_command: "npm ci && npm run --if-present lint"
      test_command: "npm test -- --runInBand"
      build_command: "npm run build"
      artifact_paths: "dist/*"
      binary_links: |
        Linux|myapp-linux
        macOS|myapp-mac
```

Flutter APK example:

```yaml
jobs:
  apk:
    uses: nikolareljin/ci-helpers/.github/workflows/release-build.yml@production
    with:
      working_directory: "."
      java_version: "17"
      flutter_version: "3.38.7"
      lint_command: "./scripts/mobile_lint.sh"
      test_command: "./scripts/mobile_test.sh"
      build_command: "./scripts/mobile_build_release_apk.sh"
      artifact_paths: "mobile/build/app/outputs/flutter-apk/app-release.apk"
      artifact_name: "spank-android-apk"
```

## rust-release.yml

Workflow: `.github/workflows/rust-release.yml`

Purpose: Build multi-target Rust release binaries and publish a GitHub Release.

The build runs with `contents: read`; a separate `release` job holds `contents: write`, downloads the built files and publishes them. The caller grants `contents: write`. It runs on `release_runner` (default `ubuntu-latest`), not `runner`: a reused self-hosted machine can carry state left by the build.

Inputs (selected):
- `bin_name` (string, required): letters, digits and `_`, then also `.`, `+` and `-`; no `..`
- `artifact_dir` (string, default `artifacts`)
- `rust_toolchain` (string, default `stable`)
- `install_deps` (boolean, default `true`)
- `apt_packages` (string, default `build-essential mingw-w64 musl-tools`; package names separated by spaces or newlines, passed to `apt-get install` after `--`, so an apt option here is read as a package name)
- `build_windows`, `build_linux_gnu`, `build_linux_musl`, `build_macos` (booleans, default `true`)
- `linux_gnu_aliases` (string, default `""`, comma-delimited), each name: letters, digits and `_`, then also `.`, `+` and `-`; no `..`
- `release_tag`, `release_name`, `release_notes` (string, optional; an empty `release_name` names the release after its tag)
- `generate_release_notes` (boolean, default `true`)
- `binary_links` (string, default `""`, `label|filename` per line; when empty, the Download Binaries table is generated from the build targets)
- `binary_base_url` (string, default `""`)
- `working_directory` (string, default `.`)
- `fetch_depth` (number, default `0`)

Outputs: `release_tag` (the tag the release job published to; feed it to `sign-release.yml`).

Example:

```yaml
name: Rust Release
on:
  push:
    tags: [ "v*.*.*" ]

jobs:
  release:
    uses: nikolareljin/ci-helpers/.github/workflows/rust-release.yml@production
    with:
      bin_name: "image-view"
      linux_gnu_aliases: "deb,pacman,yum,redhat"
```

## go-release.yml

Workflow: `.github/workflows/go-release.yml`

Purpose: Build multi-target Go binaries and publish a GitHub Release.

The build runs with `contents: read`; a separate `release` job holds `contents: write`, downloads the built files and publishes them. The caller grants `contents: write`. It runs on `release_runner` (default `ubuntu-latest`), not `runner`: a reused self-hosted machine can carry state left by the build.

Inputs (selected):
- `bin_name` (string, required)
- `working_directory` (string, default `.`)
- `fetch_depth` (number, default `0`)
- `main_path` (string, default `"."`)
- `artifact_dir` (string, default `artifacts`)
- `go_version` (string, default `go.mod`: Go from `<working_directory>/go.mod`, its `toolchain` line when present; a version overrides it. The `go` line is a minimum: add a `toolchain` line or set a version to build with a newer Go)
- `build_targets` (string, default `linux/amd64,windows/amd64,darwin/amd64`)
- `ldflags` (string, default `""`)
- `release_tag`, `release_name`, `release_notes` (string, optional; an empty `release_name` names the release after its tag)
- `generate_release_notes` (boolean, default `true`)
- `binary_links` (string, default `""`, `label|filename` per line; when empty, the Download Binaries table is generated from the build targets)
- `binary_base_url` (string, default `""`)
- `cgo_enabled` (boolean, default `false`) - a cgo binary links against the build machine's libc, so it stays off unless a build needs it.
- `cgo_packages` (string, default `""`) - apt packages for the headers a cgo build needs. Ignored when `cgo_enabled` is `false`.

Outputs: `release_tag` (the tag the release job published to; feed it to `sign-release.yml`).

Example:

```yaml
name: Go Release
on:
  push:
    tags: [ "v*.*.*" ]

jobs:
  release:
    uses: nikolareljin/ci-helpers/.github/workflows/go-release.yml@production
    with:
      bin_name: "myapp"
      main_path: "./cmd/myapp"
      build_targets: "linux/amd64,windows/amd64,darwin/amd64"
```

## go-deploy.yml

Workflow: `.github/workflows/go-deploy.yml`

Purpose: Build a Go binary and deploy it to a remote server via SSH and rsync.

This workflow cross-compiles a Go binary for a target OS/architecture, transfers
it to a remote host over SSH, optionally copies extra files (config templates,
migrations, etc.), and runs a post-deploy command (e.g. restart a systemd
service). Useful for deploying lightweight Go services to VPS or cloud instances.

Inputs:
- `runner` (string, default `ubuntu-latest`)
- `deploy_runner` (string, default `ubuntu-latest`) - runner for the `deploy` job, which holds the SSH key; not `runner`, since a reused self-hosted machine can carry state left by the build. It needs `ssh` and `rsync`
- `working_directory` (string, default `"."`)
- `fetch_depth` (number, default `0`)
- `go_version` (string, default `go.mod`: Go from `<working_directory>/go.mod`, its `toolchain` line when present; a version overrides it. The `go` line is a minimum: add a `toolchain` line or set a version to build with a newer Go)
- `bin_name` (string, required) — output binary name
- `main_path` (string, default `"."`) — Go package path to build
- `build_target` (string, default `linux/amd64`) — `GOOS/GOARCH` pair
- `ldflags` (string, default `""`) — optional linker flags
- `remote_path` (string, required) — destination directory on the remote host
- `remote_bin_name` (string, default `""`) — rename binary on remote (defaults to `bin_name`)
- `extra_files` (string, default `""`) — comma-separated list of files to copy alongside the binary.
  A missing entry fails the deploy before anything is copied.
- `allow_missing_extra_files` (boolean, default `false`) - skip a missing `extra_files` entry
  with a warning instead of failing
- `post_deploy_command` (string, default `""`) — command to run on the remote host after deploy

Two jobs. `build` compiles the binary and stages it with the `extra_files` (a missing entry fails here) as an artifact kept one day, with a sha256 manifest. `deploy` holds the SSH key, checks out nothing of the caller's, checks the artifact against the manifest and copies it.

Secrets:
- `ssh_host` (required) — remote hostname or IP
- `ssh_user` (required) — SSH username
- `ssh_key` (required) — SSH private key
- `ssh_known_hosts` (required at run time) - known_hosts line(s) for `ssh_host`. SSH runs with
  `StrictHostKeyChecking=yes` against only these keys; an empty value fails the job before
  connecting. Produce it with `ssh-keyscan -t ed25519 <host>` and compare the fingerprint
  (`ssh-keygen -lf`) with the one the host prints locally (`ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub`)

Example (deploy a Go service to Oracle Cloud):

```yaml
name: Deploy
on:
  push:
    branches: [ main ]
    paths: [ "server/**" ]

jobs:
  deploy:
    uses: nikolareljin/ci-helpers/.github/workflows/go-deploy.yml@production
    with:
      working_directory: server
      bin_name: my-service
      build_target: linux/amd64
      remote_path: /opt/my-service
      extra_files: ".env.example"
      post_deploy_command: "sudo systemctl restart my-service"
    secrets:
      ssh_host: ${{ secrets.DEPLOY_HOST }}
      ssh_user: ${{ secrets.DEPLOY_USER }}
      ssh_key: ${{ secrets.DEPLOY_SSH_KEY }}
      ssh_known_hosts: ${{ secrets.DEPLOY_KNOWN_HOSTS }}
```

Example (deploy to Arm instance):

```yaml
jobs:
  deploy:
    uses: nikolareljin/ci-helpers/.github/workflows/go-deploy.yml@production
    with:
      working_directory: server
      bin_name: my-service
      build_target: linux/arm64
      remote_path: /opt/my-service
      post_deploy_command: "sudo systemctl restart my-service"
    secrets:
      ssh_host: ${{ secrets.DEPLOY_HOST }}
      ssh_user: ${{ secrets.DEPLOY_USER }}
      ssh_key: ${{ secrets.DEPLOY_SSH_KEY }}
      ssh_known_hosts: ${{ secrets.DEPLOY_KNOWN_HOSTS }}
```

## ssh-deploy.yml

Workflow: `.github/workflows/ssh-deploy.yml`

Purpose: Deploy a directory to any Linux host reachable by SSH. The runner
builds, rsync sends the files to `remote_path`, and an optional command runs
on the host. One workflow covers a VPS, a cloud VM and a machine of your own;
[`go-deploy.yml`](#go-deployyml) is the narrower one for a single Go binary.

Two jobs:

| Job | Holds | Does |
|---|---|---|
| `build` | `contents: read`, no secret | Checks out the caller, sets up the named toolchains, runs `build_command`, packs `source_dir` without `sync_excludes` as one tarball with a sha256 manifest |
| `deploy` | `contents: read`, the four secrets in one step | Checks out nothing of the caller's. Checks the tarball against the manifest, unpacks it with `scripts/safe_untar.py`, checks `remote_path` and the other settings, then runs `scripts/ssh_deploy.sh` |

Inputs:

- `runner` (string, default `ubuntu-latest`; with `php_version` set, `ubuntu-latest` runs on `ubuntu-24.04`) - the `build` job
- `deploy_runner` (string, default `ubuntu-latest`) - the `deploy` job, which holds the SSH key. It needs OpenSSH, rsync 3 and `/usr/bin/python3`. On a Linux runner with `apt-get`, a missing `ssh`, `ssh-keygen` or `rsync` is installed (`apt-get install -y --no-install-recommends rsync openssh-client`, through `sudo -n` when not root) before the step that reads the secrets; on any other runner a missing tool fails with its name
- `working_directory` (string, default `"."`)
- `fetch_depth` (number, default `1`), `submodules` (string, default `"false"`)
- `node_version`, `python_version`, `go_version`, `php_version` (string, default `""`) - toolchains for `build_command`; empty sets none up. `go_version: go.mod` reads `<working_directory>/go.mod`
- `build_command` (string, default `""`) - runs in `working_directory` before the files are packed; empty sends the tree as checked out
- `source_dir` (string, default `"."`) - the directory to send, relative to `working_directory`; its content lands in `remote_path`. `dist` sends only what the build wrote
- `remote_path` (string, required) - an absolute directory on the host, created when missing
- `sync_excludes` (string, default `.git,node_modules`) - comma-separated rsync exclude patterns. A match is not sent, and with `sync_delete` it is not deleted on the host either
- `sync_delete` (boolean, default `false`) - delete files in `remote_path` that are not in the payload (`rsync --delete`)
- `post_deploy_command` (string, default `""`) - runs on the host in `remote_path` after the copy, as `<post_deploy_shell> -ec '<command>'`. Several lines are fine; the first failing line stops it and fails the job
- `post_deploy_shell` (string, default `sh`) - `sh` or `bash`
- `ssh_port` (number, default `22`)
- `dry_run` (boolean, default `false`) - build, pack and check; the step with the secrets is skipped and no connection is made
- `environment` (string, default `""`) - a GitHub Environment for the `deploy` job; not used by a dry run
- `concurrency_key` (string, default `""`) - deploys to one `remote_path` run one at a time and are never cancelled; set a key per host when two hosts share a `remote_path`
- `timeout_minutes` (number, default `60`) - applied to each job

Secrets, each needed only by a run that deploys. Pass them by name, never
with `secrets: inherit`:

- `ssh_host` - host name or IP address, without `user@` and without a port
- `ssh_user` - the account on the host
- `ssh_key` - a private key without a passphrase (ed25519 or RSA)
- `ssh_known_hosts` - known_hosts line(s) for `ssh_host`. An empty value fails the job before it connects

Outputs: `deployed` (`true` when this run sent the files and
`post_deploy_command` passed), `files` (the number of files in the payload).

### The host key is pinned

ssh runs with `StrictHostKeyChecking=yes` against `ssh_known_hosts` only. No
input turns the check off, no host key is fetched at run time, and ssh reads
no config file and no agent. Make the secret once, from a machine you trust:

```bash
ssh-keyscan -t ed25519 deploy.example.org > known_hosts
ssh-keygen -lf known_hosts                                   # the fingerprint you got
ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub             # on the host: the one it has
```

Store the content of `known_hosts` as the secret when the two fingerprints
match. For a port other than 22, add `-p <port>` to `ssh-keyscan`. A host
that presents another key fails the deploy with nothing sent.

### What the deploy refuses

| Refused | Why |
|---|---|
| `remote_path` that is `/`, a top-level directory (`/srv`), relative, or holds `.`, `..` or a control character | A typo there, with `sync_delete`, empties the wrong directory |
| `remote_path` that is a home directory (`/home/<user>`, or on the host the account's own home or a directory above it, by any name or symlink) or an SSH configuration directory (`.ssh`, `/etc/ssh`) | It holds `authorized_keys`: `sync_delete` removes the key the deploy logged in with |
| `remote_path` under `/boot`, `/dev`, `/proc`, `/sys`, `/run`, or a shared system directory such as `/usr/local` or `/var/lib` | Deploy into a directory below it |
| A payload with no file | With `sync_delete` it empties `remote_path` |
| A symlink that is absolute or holds `..`, a device, a fifo, a socket, a file name with a control character or a backslash | Leave it out with `sync_excludes` |
| A payload over 8 GiB or 500000 entries | The limits of `scripts/safe_untar.py` |
| An `ssh_host` or `ssh_user` that is not a plain name, an `ssh_key` OpenSSH cannot read without a passphrase | Checked before any connection |

`/var/www/html`, `/srv/app`, `/opt/my-service` and `/home/deploy/app` are
accepted. A refused `remote_path` fails the `deploy` job in a dry run too,
in the step before the one that reads the secrets.

### What arrives on the host

- rsync compares content (`--checksum`): an unchanged file is not sent again.
- A new file gets the account's umask. The execute bit follows the payload.
  The mode of `remote_path` itself is left alone.
- Relative symlinks that point down arrive as symlinks.
- The key is written to a `0600` file in a private directory that is removed
  when the step ends. It is never a command-line argument and never printed.
- `post_deploy_command` is the caller's own shell text and runs with the
  rights of `ssh_user`. The account's login shell must be a POSIX shell.

Example (build a site, send `dist/`, reload the web server):

```yaml
name: Deploy
on:
  push:
    branches: [ main ]

jobs:
  deploy:
    uses: nikolareljin/ci-helpers/.github/workflows/ssh-deploy.yml@production
    with:
      node_version: "22"
      build_command: npm ci && npm run build
      source_dir: dist
      remote_path: /var/www/example.org
      sync_delete: true
      post_deploy_command: sudo systemctl reload nginx
    secrets:
      ssh_host: ${{ secrets.DEPLOY_HOST }}
      ssh_user: ${{ secrets.DEPLOY_USER }}
      ssh_key: ${{ secrets.DEPLOY_SSH_KEY }}
      ssh_known_hosts: ${{ secrets.DEPLOY_KNOWN_HOSTS }}
```

Example (a PHP application; the host keeps its own `.env` and `storage`):

```yaml
jobs:
  deploy:
    uses: nikolareljin/ci-helpers/.github/workflows/ssh-deploy.yml@production
    with:
      php_version: "8.3"
      node_version: "22"
      build_command: composer install --no-dev --prefer-dist && npm ci && npm run build
      remote_path: /var/www/app
      sync_excludes: ".git,node_modules,.env,storage"
      sync_delete: true
      environment: production
      post_deploy_command: |
        php artisan migrate --force
        php artisan config:cache
        sudo systemctl reload php8.3-fpm nginx
    secrets:
      ssh_host: ${{ secrets.DEPLOY_HOST }}
      ssh_user: ${{ secrets.DEPLOY_USER }}
      ssh_key: ${{ secrets.DEPLOY_SSH_KEY }}
      ssh_known_hosts: ${{ secrets.DEPLOY_KNOWN_HOSTS }}
```

A pull request can call the same job with `dry_run: true` and no secrets: it
builds, packs and checks, and sends nothing.

## wp-build.yml

Workflow: `.github/workflows/wp-build.yml`

Purpose: Build the zip a WordPress plugin ships.

It installs production Composer dependencies, runs the front-end build when
there is a `package.json`, copies the plugin without what only develops it, and
zips it as `<slug>-<version>.zip`. Excludes come from `.distignore`; without
one a default list is applied and printed. The build lives in script-helpers'
[`ci_wp_build.sh`](https://nikolareljin.github.io/script-helpers/commands/#scriptsci_wp_buildsh),
so `scripts/ci_wp_build.sh --workdir .` builds the same package locally.

It builds and uploads only. It creates no release and needs no
`contents: write`. [`wp-release-zip.yml`](#wp-release-zipyml) calls it and
attaches the checked zip to a GitHub Release.

Inputs:
- `runner` (string, default `ubuntu-24.04`: the ondrej/php PPA has no suite for `ubuntu-latest` (26.04) yet; it returns to `ubuntu-latest` when the PPA ships one)
- `working_directory` (string, default `.`)
- `fetch_depth` (number, default `0`)
- `submodules` (string, default `false`)
- `php_version` (string, default `8.3`)
- `node_version` (string, default `22`)
- `slug` (string, default `""`) - the plugin directory in the zip, and the name WordPress installs it as. Empty uses the working directory's name.
- `version` (string, default `""`) - empty reads the `Version:` header of the plugin file
- `out_dir` (string, default `build`)
- `composer_command` (string, default `composer install --no-dev --optimize-autoloader --prefer-dist --no-interaction`) - empty skips it
- `asset_command` (string, default `npm ci && npm run build`) - runs only when there is a `package.json`
- `exclude_from` (string, default `""`) - a file of rsync-style excludes. Empty uses `.distignore`.
- `zip` (boolean, default `true`)
- `verify_command` (string, default `""`) - your own check of the staged tree, run with `PACKAGE_DIR` and `PACKAGE_ZIP` set
- `verify_dist` (boolean, default `false`) - check the payload with script-helpers' [`ci_wp_verify_dist.sh`](https://nikolareljin.github.io/script-helpers/commands/#scriptsci_wp_verify_distsh) (rules under [`wp-dist-guard.yml`](#wp-dist-guardyml)). With `zip`, the zip is checked against the staged tree and the manifest `<slug>-<version>.manifest.txt` is written next to it and uploaded with it. gitleaks for `dist.secrets` is the release pinned in `scanner-pins.env`, installed after the build. A failed check uploads nothing.
- `dist_level` (string, default `""`) - `error`, `warn` or `off` for every rule not set by id; empty is `error`
- `dist_rule_levels` (string, default `""`) - `id=level,id=level`, e.g. `dist.pot=warn,dist.strays=off`; passed as `WP_GUARDS_RULE_LEVELS`, so a rule set in the plugin's `.wp-guards.yml` wins over it
- `dist_max_size_kb` (string, default `""`) - empty is `10240`, the WordPress.org upload limit. Above it the run fails at any level; a value above `25600` is refused unless `dist_allow_oversize` is `true`.
- `dist_allow_oversize` (boolean, default `false`) - allow `dist_max_size_kb` above `25600`
- `dist_warn_size_kb` (string, default `""`) - empty is `5120`
- `dist_required_files` (string, default `""`) - comma- or newline-separated paths the payload must hold; the main file and `readme.txt` always are
- `dist_extra_forbidden` (string, default `""`) - comma- or newline-separated top-level names or globs to refuse
- `dist_allow_entries` (string, default `""`) - comma- or newline-separated names taken off the default forbidden list, e.g. `vendor`
- `dist_min_pot_strings` (string, default `""`) - require `languages/<slug>.pot` with at least this many strings
- `dist_allow_trunk` (boolean, default `false`) - accept `Stable tag: trunk`
- `upload_artifact` (boolean, default `true`)
- `artifact_name` (string, default `wp-plugin-package`) - holds the zip, or the staged tree when `zip` is `false`
- `retention_days` (number, default `7`)
- `timeout_minutes` (number, default `20`)

Outputs:
- `package_dir` - the staged tree that ships
- `package_zip` - the archive; empty when `zip` is `false`
- `version` - the version the package was built as
- `manifest` - the file list `verify_dist` wrote next to the zip, a path on the runner; empty without `verify_dist` or `zip`
- `artifact_id` - the id of the uploaded artifact; empty when `upload_artifact` is `false`
- `package_zip_sha256` - the sha256 of the uploaded zip; empty when `zip` or `upload_artifact` is `false`
- `manifest_sha256` - the sha256 of the uploaded manifest; empty when there is none

Example:

```yaml
jobs:
  build:
    uses: nikolareljin/ci-helpers/.github/workflows/wp-build.yml@production
    with:
      slug: my-plugin
      verify_command: 'test ! -d "$PACKAGE_DIR/node_modules"'
```

## wp-dist-guard.yml

Workflow: `.github/workflows/wp-dist-guard.yml`

Purpose: Build a WordPress plugin's zip, check what it ships, and upload the zip with its manifest.

It calls [`wp-build.yml`](#wp-buildyml) with `zip` and `verify_dist` on, so the
package is built one way. The checks are script-helpers'
[`ci_wp_verify_dist.sh`](https://nikolareljin.github.io/script-helpers/commands/#scriptsci_wp_verify_distsh);
`scripts/ci_wp_verify_dist.sh --zip build/<slug>-<version>.zip` runs them
locally. Each rule has an id and a level (`error`, `warn`, `off`), set per run
with `rule_levels` or in `.wp-guards.yml` in the working directory. A rule set
under `rules:` in that file wins over `rule_levels`; `level` wins over the
file's `level:`. At `warn` a rule reports and the run passes:

| Rule | Fails on |
|---|---|
| `dist.forbidden` | VCS and CI files, `node_modules`, `vendor`, tests, `bin`, `scripts`, `docs`, IDE dirs, lockfiles, linter configs, `.env` at the top level |
| `dist.dotfiles` | a dotfile or dot-directory anywhere |
| `dist.symlinks` | a symlink |
| `dist.strays` | `*.log`, `*.bak`, `*~`, `*.orig`, `*.rej`, `*.test.js`, `.DS_Store`, `Thumbs.db` |
| `dist.required` | a missing main file, `readme.txt` or `required_files` entry |
| `dist.version` | `Version:` in the main file differs from `Stable tag:` in the readme |
| `dist.size` | above `warn_size_kb` a warning; above `max_size_kb` a hard stop no level lowers |
| `dist.pot` | `languages/<slug>.pot` with fewer than `min_pot_strings` strings |
| `dist.secrets` | credentials or machine paths in the payload; CI logs never print the file or the value |
| `dist.manifest` | the manifest could not be written, or the zip and the staged tree hold different files |

The artifact holds the zip and its manifest only. A package that fails a rule
at `error` is not uploaded.

Inputs:
- `runner` (string, default `ubuntu-24.04`)
- `working_directory` (string, default `.`)
- `concurrency_key` (string, default `""`) - empty keys the group on the working directory, slug, runner and PHP version
- `submodules` (string, default `false`)
- `php_version` (string, default `8.3`)
- `node_version` (string, default `22`)
- `slug` (string, default `""`)
- `out_dir` (string, default `build`)
- `composer_command` (string, default `composer install --no-dev --optimize-autoloader --prefer-dist --no-interaction`)
- `asset_command` (string, default `npm ci && npm run build`)
- `exclude_from` (string, default `""`)
- `level` (string, default `""`) - as `dist_level` in `wp-build.yml`
- `rule_levels` (string, default `""`) - as `dist_rule_levels`
- `max_size_kb` (string, default `""`) - as `dist_max_size_kb`
- `warn_size_kb` (string, default `""`) - as `dist_warn_size_kb`
- `allow_oversize` (boolean, default `false`) - as `dist_allow_oversize`
- `required_files` (string, default `""`) - as `dist_required_files`
- `extra_forbidden` (string, default `""`) - as `dist_extra_forbidden`
- `allow_entries` (string, default `""`) - as `dist_allow_entries`
- `min_pot_strings` (string, default `""`) - as `dist_min_pot_strings`
- `allow_trunk` (boolean, default `false`) - as `dist_allow_trunk`
- `artifact_name` (string, default `wp-plugin-dist`)
- `retention_days` (number, default `7`)
- `timeout_minutes` (number, default `20`)

Outputs:
- `package_zip` - the archive that was checked
- `version` - the version the package was built as
- `manifest` - the file list written next to the zip, a path on the runner

Example:

```yaml
on:
  pull_request:
  push:
    branches: [main]
jobs:
  dist:
    uses: nikolareljin/ci-helpers/.github/workflows/wp-dist-guard.yml@production
    with:
      slug: my-plugin
      allow_entries: vendor
      rule_levels: dist.pot=warn
```

## wp-phpunit.yml

Workflow: `.github/workflows/wp-phpunit.yml`

Purpose: Run a WordPress plugin's own tests against the WordPress test suite.

`wp-plugin-check.yml` checks how a plugin is packaged. This runs what it does.
A plugin's `tests/bootstrap.php` is written against the WordPress test library,
which expects `WP_TESTS_DIR` to hold `includes/functions.php` and a
`wp-tests-config.php` naming a real database. Both are provisioned here, so the
plugin carries no `bin/install-wp-tests.sh`.

The library and core come from one `wordpress-develop` tarball, so they cannot
disagree about the version under test. `wp_version` takes a full `X.Y.Z`, a
minor like `7.1` which resolves to its newest patch, or `latest`; those tags are
always `X.Y.Z`, so a bare minor is resolved rather than requested and 404ing.

The script starts the database and removes it afterwards, so this does not go
through `ci.yml`'s `db_image`: one mechanism rather than two. The provisioning
lives in script-helpers' `ci_wp_phpunit.sh`, so the same code runs on a laptop.

The plugin needs `phpunit/phpunit` and `yoast/phpunit-polyfills` as dev
dependencies; the default `install_command` runs `composer install`.

`extra_command` is threaded through, so a plugin adds its own verifications
without forking this workflow.

Inputs:
- `runner` (string, default `ubuntu-24.04`: the ondrej/php PPA has no suite for `ubuntu-latest` (26.04) yet; it returns to `ubuntu-latest` when the PPA ships one)
- `working_directory` (string, default `.`)
- `fetch_depth` (number, default `0`)
- `submodules` (string, default `false`)
- `php_version` (string, default `8.3`)
- `wp_version` (string, default `latest`)
- `wp_multisite` (string, default `0`)
- `wp_tests_dir` (string, default `/tmp/wordpress-tests-lib`)
- `wp_core_dir` (string, default `/tmp/wordpress`)
- `install_command` (string, default `composer install --no-interaction --prefer-dist`)
- `lint_command` (string, default `""`)
- `test_command` (string, default `./vendor/bin/phpunit`)
- `build_command` (string, default `""`)
- `extra_command` (string, default `""`)
- `db_image` (string, default `mysql:8.0` pinned by digest) - pass `name:tag@sha256:<digest>` to pin your own; a tag alone works but can change under you
- `db_database` (string, default `wordpress_test`)
- `db_username` (string, default `wordpress`)
- `db_password` (string, default `wordpress`)
- `db_port` (string, default `3306`)
- `db_wait_seconds` (number, default `60`)
- `timeout_minutes` (number, default `20`)

Example:

```yaml
jobs:
  tests:
    uses: nikolareljin/ci-helpers/.github/workflows/wp-phpunit.yml@production
    with:
      wp_version: "7.1"
      php_version: "8.3"
```

## wp-plugin-check.yml

Workflow: `.github/workflows/wp-plugin-check.yml`

Purpose: Run WordPress plugin-check via Docker, with optional PHPUnit/lint, a default meta-check of the header, readme and license, and a check of block asset dependencies on every WordPress version.

Note: Requires Docker on the runner. Without `wp_version` or `versions`, it
also requires the compose file named by `compose_file`, which mounts the plugin.

Inputs:
- `runner` (string, default `ubuntu-24.04`: the ondrej/php PPA has no suite for `ubuntu-latest` (26.04) yet; it returns to `ubuntu-latest` when the PPA ships one)
- `compose_file` (string, default `test/docker-compose.yml`)
- `plugin_slug` (string, required)
- `plugin_src` (string, default `.`)
- `plugin_src_env` (string, default `PLUGIN_SRC`)
- `wpcli_service` (string, default `wpcli`)
- `db_service` (string, default `db`)
- `wordpress_service` (string, default `wordpress`)
- `host_port` (string, default `8080`)
- `out_dir` (string, default `test/tmp`)
- `db_wait_seconds` (string, default `30`)
- `multisite` (boolean, default `true`)
- `activate_network` (boolean, default `true`)
- `admin_user` (string, default `admin`)
- `admin_password` (string, default `""`: a random password per run)
- `admin_email` (string, default `admin@example.com`)
- `site_title` (string, default `WP Test Site`)
- `meta_check_script` (string, default `""`) - `default` runs the [default meta-check](#default-meta-check); any other value is your own `wp eval-file` script, a path the `wpcli` container can read; empty runs none
- `meta_level` (string, default `""`) - `error`, `warn` or `off` for every rule of the default meta-check not set in `meta_rule_levels`; empty keeps each rule's default
- `meta_rule_levels` (string, default `""`) - `id=level,id=level`, for example `meta.uninstall=off,meta.pot=warn`
- `meta_exclude` (string, default `""`) - comma- or newline-separated directories, relative to `plugin_src`, that the default meta-check skips, for example `tests`
- `check_block_asset_deps` (boolean, default `false`) - runs the [block asset dependency check](#block-asset-dependencies) in the WordPress of every leg
- `block_asset_deps_level` (string, default `""`) - `error`, `warn` or `off` for the rule `block.asset-deps`; empty keeps the level from `.wp-guards.yml` in `plugin_src`, else `error`
- `block_allow_no_blocks` (boolean, default `false`) - `true` lets a plugin that registers no block type pass
- `php_version` (string, default `""`)
- `php_lint_command` (string, default `""`)
- `phpcs_warning_command` (string, default `""`)
- `phpunit_command` (string, default `""`)
- `phpunit_working_directory` (string, default `.`)
- `wp_version` (string, default `""`)
- `plugin_dir` (string, default `""`)
- `versions` (string, default `""`)
- `exclude_directories` (string, default `vendor,node_modules,.git,.github`)
- `exclude_files` (string, default `.gitignore,.gitattributes,.editorconfig,.distignore`)
- `fail_on_findings` (boolean, default `false`)
- `cleanup` (boolean, default `true`)
- `upload_artifact` (boolean, default `false`)
- `artifact_name` (string, default `plugin-check-results`) - with more than one leg, each leg uploads `<artifact_name>-<leg>`, for example `plugin-check-results-wp6.2-php8.0`

Set `wp_version` (or `versions`) and the workflow generates the WordPress
stack itself, so a plugin repository carries no compose file. `compose_file` still wins when set, for a
repository that needs services this does not describe.

The generated stack pins `mariadb`, `wordpress:cli` and the default
`wordpress:latest` by digest. An image composed from `wp_version`/`php_version`
(for example `wordpress:6.6-php8.3-apache`) is your choice and is pulled by tag.

`versions` runs one leg per entry:

```yaml
versions: '[{"wp":"6.2","php":"8.0"},{"wp":"7.1","php":"8.4"}]'
```

`php` is optional per entry. Each leg is named from its pair, so a failure says
`check wp6.2-php8.0` rather than a rendered struct. Empty `versions` runs a
single leg from `wp_version` and `php_version`.

`wp plugin check` reports every file it is given, and with `plugin_src: .` that
is the whole repository rather than the plugin. The two exclusion defaults name
what a plugin repository carries but does not ship. A caller pointing
`plugin_src` at an already packaged plugin passes empty strings to turn them
off.

`test` is deliberately not in the default list: a plugin that ships a `test`
directory would have it silently skipped.

### Default meta-check

`meta_check_script: default` checks the WordPress.org directory requirements
that Plugin Check does not cover. The checks are script-helpers'
[`ci_wp_plugin_meta_check.sh`](https://nikolareljin.github.io/script-helpers/commands/#scriptsci_wp_plugin_meta_checksh);
`scripts/ci_wp_plugin_meta_check.sh --dir .` runs them locally. The script
reads the plugin header, `readme.txt` and the source as text. It runs no PHP
and needs no WordPress.

| Rule | Default | Fails on |
|---|---|---|
| `meta.text-domain` | `error` | `Text Domain:` is not the slug; `Domain Path:` is not `/languages`, or is missing while `languages/` exists |
| `meta.requires` | `error` | `Requires at least:` or `Requires PHP:` missing from the header or the readme, not a version number, or different in the two |
| `meta.tested-up-to` | `error` | no `Tested up to:` with a version number in the readme |
| `meta.stable-tag` | `error` | `Stable tag:` is neither the header `Version:` nor `trunk` |
| `meta.license` | `error` | `License:` in the header, or in the readme when it has one, is not GPL-compatible |
| `meta.license-file` | `warn` | a `LICENSE` or `COPYING` file holds another license than the header names, for example an MIT text under a GPL header |
| `meta.readme-sections` | `error` | the readme has no Description, Installation or Changelog section |
| `meta.external-services` | `error` | PHP calls `wp_remote_*`, `wp_safe_remote_*` or `curl_init`, and the readme has no "External services" section |
| `meta.uninstall` | `warn` | no `uninstall.php` and no `register_uninstall_hook()` call |
| `meta.pot` | `error` | the source has translatable strings and `languages/<slug>.pot` is missing or has none |
| `meta.dev-leftovers` | `error` | `*.log`, `*.bak`, `*~`, `*.orig`, `*.rej`, `*.swp`, `*.swo`, `*.tmp`, `.DS_Store`, `Thumbs.db`, `error_log` or `__MACOSX` anywhere in the tree |

Levels: a rule at `error` that fails also fails the job, whatever
`fail_on_findings` says. At `warn` it reports and the job passes. `off` skips
it. Set levels per run with `meta_level` and `meta_rule_levels`, or in a
`.wp-guards.yml` in `plugin_src`. A rule set under `rules:` in that file wins
over `meta_rule_levels`; `meta_level` wins over the file's `level:`.

The slug is `plugin_dir`, else the first segment of `plugin_slug`. With
`plugin_slug: my-plugin/my-plugin.php` the main file is `my-plugin.php`;
otherwise it is `<slug>.php`, else the root PHP file with a `Plugin Name:`
header. `.git`, `node_modules` and `vendor` are always skipped. Name other
directories that are not the plugin, such as `tests`, in `meta_exclude`.

The step runs after Plugin Check, in every leg, also when Plugin Check failed.
Findings are annotations on the file, and where known the line. Each leg
writes `meta-check.json` to `out_dir`, uploaded with `upload_artifact`. It
holds every rule with its `level`, `status` (`pass`, `fail` or `off`) and
`message`:

```json
{
  "tool": "ci_wp_plugin_meta_check",
  "slug": "my-plugin",
  "ok": false,
  "checks": {
    "meta.stable-tag": {"ok": false, "level": "error", "status": "fail", "message": "readme.txt: Stable tag: '1.1.0' does not match Version: '1.2.0' in my-plugin.php"},
    "meta.uninstall": {"ok": true, "level": "warn", "status": "pass", "message": ""}
  }
}
```

A script of your own in `meta_check_script` runs through `wp eval-file`. Its
JSON goes to `meta-check.json`, and `fail_on_findings` counts each entry of
`checks` with `"ok": false`. The three `meta_*` inputs do
not apply to it. For a script file named `default`, pass `./default`.

### Block asset dependencies

`check_block_asset_deps: true` checks, in the WordPress of every leg, that the
plugin's blocks can load their assets. The check is script-helpers'
[`ci_wp_block_asset_deps.sh`](https://nikolareljin.github.io/script-helpers/commands/#scriptsci_wp_block_asset_depssh),
one rule:

| Rule | Default | Fails on |
|---|---|---|
| `block.asset-deps` | `error` | a block type of the plugin names an `editorScript`, `script`, `viewScript`, `editorStyle`, `style` or `viewStyle` handle that is not registered, or one that depends, directly or through other handles, on a handle that is not registered; also a plugin that registers no block type |

WordPress drops a script whose dependency is not registered, without a
message, and the block is then missing in the editor. A build with a current
`@wordpress/scripts` depends on `react-jsx-runtime`, which core registers from
WordPress 6.6. A plugin that declares `Requires at least: 6.3` still passes
Plugin Check and PHPUnit on 6.3, because neither loads the editor. Put the
lowest WordPress the plugin supports in `versions`, so the floor is checked on
every run:

```yaml
versions: '[{"wp":"6.5","php":"8.1"},{"wp":"6.8","php":"8.3"}]'
check_block_asset_deps: true
```

A finding names the block, the field, the handle, the missing dependency and
the WordPress version:

```text
::error title=block.asset-deps::block my-plugin/chart: editorScript handle 'my-plugin-chart-editor-script' depends on 'react-jsx-runtime', which is not registered on WordPress 6.5.5; core registers it from WordPress 6.6: register a fallback handle, or raise Requires at least
```

The remedy for `react-jsx-runtime` is to raise `Requires at least` to 6.6, or
to register the handle where core does not, with a copy of the runtime shipped
in the plugin:

```php
add_action(
	'init',
	function () {
		if ( ! wp_script_is( 'react-jsx-runtime', 'registered' ) ) {
			wp_register_script( 'react-jsx-runtime', plugins_url( 'build/react-jsx-runtime.js', __FILE__ ), array( 'react' ), '18.3.1', true );
		}
	},
	1
);
```

Levels: at `error` a failed rule fails the job, whatever `fail_on_findings`
says. At `warn` it reports and the job passes. `off` skips the rule. Set the
level with `block_asset_deps_level`, or under `rules:` in a `.wp-guards.yml` in
`plugin_src`; the input wins. At `error` and `warn`, a check that cannot run
fails the job: the plugin is not active, or `wp` fails.

What it reads: the block types registered with the plugin loaded and not
without it, so core's blocks and other plugins' are not checked. The registries
are read after `init` in a wp-cli request, where `is_admin()` is false: a
handle registered only in the admin, or later than `init`, is reported. Script
modules (`viewScriptModule`) are not checked. The workflow runs no build: the
built assets (`build/`, with each `*.asset.php`) must be in the checkout, under
`plugin_src`. The check sees only what WordPress registers from the files
that are there: a script without its `*.asset.php` has no dependency to report.

The plugin is named by `plugin_dir`, else the first segment of `plugin_slug`.
The step runs after Plugin Check and the meta-check, on the same WordPress,
also when Plugin Check reported findings. It does not run when the stack did
not come up; that leg has already failed. With `cleanup: true` the stack is
removed after this step.

Example:

```yaml
jobs:
  plugin-check:
    uses: nikolareljin/ci-helpers/.github/workflows/wp-plugin-check.yml@production
    with:
      plugin_slug: my-plugin
      plugin_src_env: MY_PLUGIN_SRC
      plugin_src: "."
      php_version: "8.4"
      phpunit_command: "vendor/bin/phpunit"
      phpcs_warning_command: "vendor/bin/phpcs -p -s --warning-severity=1 --error-severity=0 ."
      fail_on_findings: true
      upload_artifact: true
```

Example, with a generated stack and the default meta-check:

```yaml
jobs:
  plugin-check:
    uses: nikolareljin/ci-helpers/.github/workflows/wp-plugin-check.yml@production
    with:
      plugin_slug: my-plugin/my-plugin.php
      versions: '[{"wp":"6.8","php":"8.1"},{"wp":"6.8","php":"8.3"}]'
      meta_check_script: default
      meta_rule_levels: meta.uninstall=off,meta.license-file=error
      meta_exclude: tests
      fail_on_findings: true
      upload_artifact: true
```

Example, a block plugin checked on its floor and on a current WordPress:

```yaml
jobs:
  plugin-check:
    uses: nikolareljin/ci-helpers/.github/workflows/wp-plugin-check.yml@production
    with:
      plugin_slug: my-plugin/my-plugin.php
      versions: '[{"wp":"6.5","php":"8.1"},{"wp":"6.8","php":"8.3"}]'
      check_block_asset_deps: true
      fail_on_findings: true
```

## wp-release-gate.yml

Workflow: `.github/workflows/wp-release-gate.yml`

Purpose: Check that every place a WordPress plugin keeps its version agrees with the release branch or tag.

Run it on `release/X.Y.Z` pull requests and again on the tag. The rules are
script-helpers'
[`ci_wp_release_gate.sh`](https://nikolareljin.github.io/script-helpers/commands/#scriptsci_wp_release_gatesh);
`scripts/ci_wp_release_gate.sh --ref release/1.2.3` runs them locally, and
[`wp_version_bump.sh`](https://nikolareljin.github.io/script-helpers/commands/#scriptswp_version_bumpsh)
`--bump 1.2.3` writes the versions they read. The workflow reads the checkout
and writes nothing.

Each rule has an id and a level (`error`, `warn`, `off`), set per run with
`rule_levels` or in `.wp-guards.yml` in the working directory. A rule set under
`rules:` in that file wins over `rule_levels`; `level` wins over the file's
`level:`. At `warn` a rule reports and the run passes:

| Rule | Fails on |
|---|---|
| `release.version` | the main file `Version:`, the readme `Stable tag:`, `version_constant`, or `"version"` in `package.json` or `composer.json` differs from the release version; a missing or duplicated source |
| `release.changelog` | `CHANGELOG.md` has no `## [X.Y.Z]` (or `## X.Y.Z`) heading |
| `release.readme-changelog` | the readme `== Changelog ==` has no `= X.Y.Z =` entry |
| `release.upgrade-notice` | the readme `== Upgrade Notice ==` has no `= X.Y.Z =` entry |

A version that differs is reported with the file, the line and both values:
`readme.txt` line 7, `Stable tag: is '1.1.9', release is '1.2.0'`. A missing
changelog entry is reported with the file and the heading it looked for.
`package.json` and `composer.json` are compared only when they exist and hold a
`"version"`.

The release version comes from `version`, else `ref`, else the event: the head
branch of a pull request, or the pushed branch or tag.

| Event ref | Result |
|---|---|
| head branch or pushed branch `release/1.2.3` or `release/v1.2.3` | checked as `1.2.3` |
| tag `1.2.3` or `v1.2.3` | checked as `1.2.3` |
| any other branch or tag | skipped with a notice, `checked` is `false` |

A `version` or `ref` input is always checked, and the run fails when it is not
`X.Y.Z` (a pre-release such as `1.2.3-rc.1` counts). `main_file`, `readme`,
`version_constant`, `constant_file`, `changelog` and `level` take a name: a
value that starts with `-` fails the run.

Inputs:
- `runner` (string, default `ubuntu-latest`)
- `working_directory` (string, default `.`) - the plugin directory; `.wp-guards.yml` is read from it
- `concurrency_key` (string, default `""`) - empty keys the group on the working directory
- `submodules` (string, default `false`)
- `version` (string, default `""`) - the release version, `X.Y.Z` or `vX.Y.Z`; exclusive with `ref`
- `ref` (string, default `""`) - a branch or tag to take the version from: `release/1.2.3`, `v1.2.3`, `refs/tags/1.2.3`
- `main_file` (string, default `""`) - empty: `<directory name>.php`, else the only root `*.php` with a `Plugin Name:` header
- `readme` (string, default `""`) - empty: `readme.txt`, any case
- `no_readme` (boolean, default `false`) - the plugin has no readme: `Stable tag:` and the two readme rules are not checked
- `version_constant` (string, default `""`) - a PHP constant that must hold the version, as `define('NAME', 'X')` or `const NAME = 'X'`
- `constant_file` (string, default `""`) - the file that defines it; empty: the main file
- `changelog` (string, default `""`) - empty: `CHANGELOG.md`
- `allow_trunk` (boolean, default `false`) - accept `Stable tag: trunk`
- `level` (string, default `""`) - `error`, `warn` or `off` for every rule not set in `rule_levels`; empty keeps `error`
- `rule_levels` (string, default `""`) - `id=level,id=level`, e.g. `release.upgrade-notice=off`
- `timeout_minutes` (number, default `10`)

Outputs:
- `checked` - `true` when the rules ran, `false` when the event ref was skipped
- `version` - the release version the sources were compared with, empty when skipped

Example:

```yaml
on:
  pull_request:
  push:
    tags: ["*"]
jobs:
  release-gate:
    uses: nikolareljin/ci-helpers/.github/workflows/wp-release-gate.yml@production
    with:
      version_constant: MY_PLUGIN_VERSION
      rule_levels: release.upgrade-notice=warn
```

## wp-pot.yml

Workflow: `.github/workflows/wp-pot.yml`

Purpose: Regenerate a WordPress plugin's POT and open a pull request with it when it changed.

The generation is script-helpers'
[`ci_wp_make_pot.sh`](https://nikolareljin.github.io/script-helpers/commands/#scriptsci_wp_make_potsh):
`wp i18n make-pot --no-location` in the WP-CLI image, then a header with no
dates, no versions and no e-mail shaped placeholders. An unchanged tree gives
an unchanged POT: a second run reports `changed: false`, uploads nothing and
opens no pull request. The same script runs locally:
`scripts/ci_wp_make_pot.sh --slug my-plugin --name "My Plugin" --bugs-url https://example.com/issues`.
The runner needs Docker.

| Job | Token | Does |
|---|---|---|
| `pot` | `contents: read` | generates the POT; when it changed, runs the publication check on it and uploads it as `update.pot` |
| `pull-request` | `contents: write`, `pull-requests: write` | commits the uploaded file on `branch` and opens the pull request; runs no plugin code and no WP-CLI |

`pull-request` runs only when `open_pr` is true, the POT changed, and the run
is on `base_branch` (the repository's default branch when empty). A run on
any other branch, a tag or a `pull_request` event opens nothing: it reports
`changed` and leaves a notice. One base per `branch`, so two bases never
rewrite the same pull request branch.

Rules, each with a level (`error`, `warn`, `off`) set with `rule_levels` or in
`.wp-guards.yml` in the working directory:

| Rule | Fails on |
|---|---|
| `pot.min-strings` | the new POT has fewer than `min_strings` strings; at `error` it does not replace the committed POT |
| `pot.headers` | the POT header still holds an e-mail address or a date |

A generation failure (Docker missing, `wp i18n make-pot` failing or writing
no POT) fails the run at every level. `slug`, `product_name`, `bugs_url`,
`exclude`, `min_strings`, `pot_path`, `image` and `level` take a value: one
that starts with `-` fails the run.

The pull request branch belongs to the workflow: do not keep other work on
it. It holds one commit, `chore(i18n): update <path>`, on top of the commit
the POT was generated from.

| `branch` on the remote | Result |
|---|---|
| missing | pushed, pull request opened |
| exactly that one commit on the run's commit, same tree | nothing pushed; the open pull request is reported, or opened when there is none |
| anything else (older base, other commits, other files) | replaced by the one commit, with `--force-with-lease` on the tip that was read |
| needs replacing, and has an open pull request into another base | the run fails and the branch is left as it is |

Only pull requests from this repository's `branch` count: a fork's pull
request from a branch of the same name is ignored.

The new POT passes the publication check before it is uploaded and the
outbound guard before it is pushed. A translatable string that holds a
credential, a phone number or an e-mail address outside the reserved example
domains fails the run, with `open_pr: false` too; the message names the check,
not the string.

Token and permissions:

- The calling job grants `contents: write` and `pull-requests: write`. GitHub
  refuses the run at startup when it grants less, also with `open_pr: false`.
- With `GITHUB_TOKEN`, the repository needs "Allow GitHub Actions to create
  and approve pull requests" (Settings, Actions, General).
- A pull request opened with `GITHUB_TOKEN` starts no workflow runs, so
  required checks on it never report. Pass a token as the `GH_PAT` secret
  (Contents and Pull requests: read and write) when the pull request must run
  your checks, or close and reopen the pull request by hand.
- Never `secrets: inherit`: pass `GH_PAT` by name.

Inputs:
- `runner` (string, default `ubuntu-latest`)
- `working_directory` (string, default `.`) - the plugin directory; `.wp-guards.yml` is read from it
- `concurrency_key` (string, default `""`) - empty keys the group on the working directory
- `submodules` (string, default `false`)
- `slug` (string, required) - the plugin slug and text domain: lower-case letters, digits, `-` and `_`
- `product_name` (string, required) - written as `Project-Id-Version`, with no version
- `bugs_url` (string, required) - an http(s) URL, written as `Report-Msgid-Bugs-To`
- `exclude` (string, default `""`) - comma-separated paths for `wp i18n make-pot --exclude`, added to WP-CLI's defaults
- `min_strings` (number, default `10`) - fewest strings the new POT needs; `0` turns the rule off
- `pot_path` (string, default `""`) - relative to `working_directory`, ending in `.pot`; empty: `languages/<slug>.pot`
- `image` (string, default `wordpress:cli-2.12-php8.3@sha256:fc50189ac8d3256891d0d964f8d80cf62189eb6262f53c7fd8bfc40debd71029`) - the WP-CLI image, tag and digest
- `level` (string, default `""`) - `error`, `warn` or `off` for every rule not set in `rule_levels`; empty keeps `error`
- `rule_levels` (string, default `""`) - `id=level,id=level`, e.g. `pot.min-strings=warn`
- `branch` (string, default `chore/update-pot`) - the pull request branch
- `base_branch` (string, default `""`) - the one branch whose runs open the pull request, and its target; empty: the default branch
- `open_pr` (boolean, default `true`) - `false`: generate, report `changed` and upload the POT; open nothing
- `artifact_name` (string, default `wp-pot`) - the artifact that holds `update.pot` when the POT changed
- `timeout_minutes` (number, default `10`)

Secrets:
- `GH_PAT` (optional) - the token for the push and the pull request; `GITHUB_TOKEN` when not set

Outputs:
- `changed` - `true` when the generated POT differs from the committed one
- `strings` - the number of strings in the generated POT
- `artifact_id` - the id of the artifact that holds the new POT as `update.pot`, empty when the POT did not change
- `pull_request` - the URL of the open pull request with the new POT, empty when there is none

Example:

```yaml
on:
  push:
    branches: [main]
    paths: ["**.php", "src/**", "block.json"]
jobs:
  pot:
    permissions:
      contents: write
      pull-requests: write
    uses: nikolareljin/ci-helpers/.github/workflows/wp-pot.yml@production
    with:
      slug: my-plugin
      product_name: My Plugin
      bugs_url: https://example.com/my-plugin/issues
      exclude: "tests,build"
    secrets:
      GH_PAT: ${{ secrets.POT_PR_TOKEN }}
```

## wp-release-zip.yml

Workflow: `.github/workflows/wp-release-zip.yml`

Purpose: Attach a WordPress plugin's checked zip and its file manifest to a GitHub Release.

The "Source code" archive GitHub adds to a release has no built assets and no
vendored dependencies, so a plugin installed from it does not work. This
workflow adds the file to install: `<slug>.zip`, with `<slug>-manifest.txt`,
the sorted list of the files in it.

Two jobs:

| Job | Token | Does |
|---|---|---|
| `build` | `contents: read` | [`wp-build.yml`](#wp-buildyml) with `zip` and `verify_dist` on: builds once, checks the zip with the [`wp-dist-guard.yml` rules](#wp-dist-guardyml), uploads it with its manifest as a workflow artifact |
| `upload` | `contents: write` | runs no plugin code: downloads that artifact by id, compares both files with the sha256 the build job recorded, runs the publication check, then `gh release upload --clobber` |

`upload` needs `build`. A rule that fails at `error` fails `build`, so nothing
is attached; a rule at `warn` or `off` does not stop the upload, so with
`dist.secrets` lowered a credential ships. A zip above `max_size_kb` (default
`10240`, the WordPress.org upload limit) fails `build` at any level. A second
run for the same tag replaces the two assets.

The release must exist, as a draft or published: the workflow creates no
release and no tag and leaves the notes alone. Call it after the job that
creates the release, from a run on the tag. The zip is built from the commit
the run is on, and a tag that is another commit fails the `upload` job before
anything is attached. A draft release whose tag does not exist yet is attached
to, with a notice. On a repository with immutable releases, attach to the
draft, before it is published.

The calling job grants `contents: write`; with less, the run does not start.

`dry_run: true` builds, checks, downloads and compares, and reads the release,
then stops: nothing is attached. A missing release or a tag on another commit
is a notice in a dry run.

[`wp-org-deploy.yml`](#wp-org-deployyml) deploys this zip to WordPress.org:
call it after this workflow with `release_tag` set to the same tag and
`zip_sha256` set to this workflow's `zip_sha256` output. It downloads
`<slug>.zip` from the release, refuses it unless the sha256 and the manifest
agree, and builds nothing, so the release and WordPress.org carry the same
file. See the [release example](#wp-org-deployyml) there.

Inputs:
- `runner` (string, default `ubuntu-24.04`) - for the `build` job; `upload` runs on `ubuntu-latest`
- `working_directory` (string, default `.`)
- `concurrency_key` (string, default `""`) - empty keys the group on the working directory and slug. Runs for one tag wait for each other and are not cancelled.
- `submodules` (string, default `false`)
- `tag` (string, required) - the tag of the release: letters, digits, `.`, `_`, `+`, `@`, `-` and `/`
- `dry_run` (boolean, default `false`) - attach nothing
- `php_version` (string, default `8.3`)
- `node_version` (string, default `22`)
- `slug` (string, default `""`) - the directory in the zip and the name of the two assets. Empty uses the working directory's name.
- `out_dir` (string, default `build`)
- `composer_command` (string, default `composer install --no-dev --optimize-autoloader --prefer-dist --no-interaction`)
- `asset_command` (string, default `npm ci && npm run build`)
- `exclude_from` (string, default `""`)
- `level` (string, default `""`) - as `dist_level` in `wp-build.yml`
- `rule_levels` (string, default `""`) - as `dist_rule_levels`
- `max_size_kb` (string, default `""`) - as `dist_max_size_kb`
- `warn_size_kb` (string, default `""`) - as `dist_warn_size_kb`
- `allow_oversize` (boolean, default `false`) - as `dist_allow_oversize`: allow `max_size_kb` above `25600`
- `required_files` (string, default `""`) - as `dist_required_files`
- `extra_forbidden` (string, default `""`) - as `dist_extra_forbidden`
- `allow_entries` (string, default `""`) - as `dist_allow_entries`
- `min_pot_strings` (string, default `""`) - as `dist_min_pot_strings`
- `allow_trunk` (boolean, default `false`) - as `dist_allow_trunk`
- `artifact_name` (string, default `wp-release-zip`) - the workflow artifact that carries the zip between the jobs
- `retention_days` (number, default `7`)
- `timeout_minutes` (number, default `20`) - for the `build` job

Outputs:
- `version` - the version the package was built as
- `artifact_id` - the workflow artifact that holds `<slug>-<version>.zip` and `<slug>-<version>.manifest.txt`
- `zip_name` - `<slug>.zip`
- `manifest_name` - `<slug>-manifest.txt`
- `zip_sha256` - the sha256 of the zip
- `uploaded` - `true` when both files are on the release, `false` for a dry run
- `release_url` - the release; empty when a dry run found none

Example, on a version tag, after the release is created:

```yaml
on:
  push:
    tags: ["[0-9]+.[0-9]+.[0-9]+"]
jobs:
  release:
    permissions:
      contents: write
    uses: nikolareljin/ci-helpers/.github/workflows/create-github-release.yml@production
    with:
      release_tag: ${{ github.ref_name }}
  release-zip:
    needs: release
    permissions:
      contents: write
    uses: nikolareljin/ci-helpers/.github/workflows/wp-release-zip.yml@production
    with:
      slug: my-plugin
      tag: ${{ github.ref_name }}
      allow_entries: vendor
```

## wp-smoke.yml

Workflow: `.github/workflows/wp-smoke.yml`

Purpose: Smoke-test a WordPress plugin in a throwaway Docker stack, on the oldest WordPress it supports and on the latest.

The job is a matrix of two legs, `floor` (`wp_floor_image`) and `latest`
(`wp_latest_image`), and both always report. Each leg starts a compose stack
(database, WordPress, WP-CLI), installs WordPress with pretty permalinks,
activates the plugin, loads its pages, uninstalls it, converts the site to
multisite and activates the plugin on the network. The rules are
script-helpers'
[`ci_wp_smoke.sh`](https://nikolareljin.github.io/script-helpers/commands/#scriptsci_wp_smokesh);
`scripts/ci_wp_smoke.sh --dir . --wp-image <image>` runs them locally. The
script writes the compose file, so the plugin repository carries none. It
publishes no port, mounts the plugin directory read-only and removes the
containers and volumes when it ends.

Each rule has an id and a level (`error`, `warn`, `off`), set per run with
`rule_levels` or in `.wp-guards.yml` in the working directory. A rule set under
`rules:` in that file wins over `rule_levels`; `level` wins over the file's
`level:`. Every rule runs, also after another failed, and the run ends with a
table of rule, level and result. At `warn` a rule reports and the run passes:

| Rule | Default | Fails on |
|---|---|---|
| `smoke.activate` | `error` | `wp plugin activate` fails, or the plugin is not active after it |
| `smoke.pages` | `error` | the front page, `wp-admin/` or an admin page the plugin registers answers anything but 200 |
| `smoke.php-notices` | `error` | `debug.log` holds a PHP fatal error, warning or notice, or a database error, between activation and uninstall |
| `smoke.php-deprecated` | `warn` | `debug.log` holds a PHP deprecation message |
| `smoke.rest` | `error` | a namespace in `rest_namespaces` does not answer 200 at `/wp-json/<namespace>` |
| `smoke.assert` | `error` | `assert_script` exits non-zero |
| `smoke.uninstall` | `error` | `wp plugin uninstall` fails, or an option or transient with a prefix in `option_prefixes` is left |
| `smoke.multisite` | `error` | on multisite: network activation fails, a page (`wp-admin/network/` included) answers anything but 200, or `debug.log` holds a PHP error |

A `debug.log` failure is reported with the line:
`debug.log: PHP Notice:  Undefined variable $x in /var/www/html/wp-content/plugins/my-plugin/my-plugin.php on line 30`,
followed by that part of the log. A line that WordPress writes without the
plugin is not counted: the same pages are loaded once before activation.
With `smoke.multisite=off` the multisite part does not run; with
`smoke.uninstall=off` the plugin is only deactivated. A stack that does not
start, or a WordPress that does not install within `wait_seconds`, fails the
run at every level. A `wp_floor_image` older than the plugin's
`Requires at least` fails `smoke.activate`: WordPress refuses the activation.

`assert_script` is the plugin's own assertion script. It runs on the runner
while the plugin is active, with these variables:

| Variable | Value |
|---|---|
| `WP_SMOKE_WP` | `wp` in the stack: `"$WP_SMOKE_WP" option get blogname` |
| `WP_SMOKE_CURL` | `curl` in the WordPress container |
| `WP_SMOKE_URL` | the site URL for `WP_SMOKE_CURL` (`http://localhost`) |
| `WP_SMOKE_COOKIES` | a cookie file in that container, logged in as the administrator: `"$WP_SMOKE_CURL" -b "$WP_SMOKE_COOKIES" ...` |
| `WP_SMOKE_SLUG` | the plugin slug |
| `WP_SMOKE_PROJECT`, `WP_SMOKE_COMPOSE_FILE` | the compose project and file of the stack |
| `SMOKE_LEG` | `floor` or `latest` |
| `SMOKE_WP_IMAGE` | the WordPress image of this leg |

The plugin's PHP runs in the containers, and `assert_script` on the runner, as
any step of the calling repository would. The job holds `contents: read` and no
secret. The image inputs, `slug`, `rest_namespaces`, `option_prefixes`,
`assert_script`, `wait_seconds` and `level` take a value: one that starts with
`-` fails the run, and so does an empty image input.

Inputs:
- `runner` (string, default `ubuntu-latest`) - a Linux runner with Docker and Docker Compose
- `working_directory` (string, default `.`) - the plugin directory; `.wp-guards.yml` is read from it
- `concurrency_key` (string, default `""`) - empty keys the group on the working directory
- `submodules` (string, default `false`)
- `slug` (string, default `""`) - the directory name under `wp-content/plugins`, which `wp plugin activate` takes; empty: the name of the plugin directory
- `wp_floor_image` (string, default `wordpress:6.5.5-php8.3-apache@sha256:a9ea04325159fcf4a724c7fdd2d2db5454befb2f99fa59934838a46dbe348398`) - the WordPress image of the `floor` leg: the plugin's `Requires at least`, an apache variant of the official image
- `wp_latest_image` (string, default `wordpress:7.1.3-php8.4-apache@sha256:15140904b9d401b9de03d46792d2707ccbaa6408ddde538d7f6c09308030985f`) - the WordPress image of the `latest` leg
- `db_image` (string, default `mariadb:10.11@sha256:aed943ea1f5904cc600bc1459fb25fe09b1a4cf76b6c1ef9a65af57a8b9f1738`) - MariaDB or MySQL
- `cli_image` (string, default `wordpress:cli-2.12-php8.3@sha256:fc50189ac8d3256891d0d964f8d80cf62189eb6262f53c7fd8bfc40debd71029`) - WP-CLI
- `rest_namespaces` (string, default `""`) - comma- or newline-separated REST namespaces, e.g. `my-plugin/v1`; empty: `smoke.rest` does not run
- `option_prefixes` (string, default `""`) - comma- or newline-separated option name prefixes, e.g. `my_plugin_`; empty: what uninstall leaves is not checked
- `assert_script` (string, default `""`) - the plugin's assertion script, relative to `working_directory`; empty: `smoke.assert` does not run
- `wait_seconds` (number, default `180`) - longest wait for the stack to install WordPress
- `level` (string, default `""`) - `error`, `warn` or `off` for every rule not set in `rule_levels`; empty keeps each rule's default
- `rule_levels` (string, default `""`) - `id=level,id=level`, e.g. `smoke.multisite=off,smoke.php-deprecated=error`
- `timeout_minutes` (number, default `20`) - per leg

Example:

```yaml
on:
  pull_request:
jobs:
  smoke:
    uses: nikolareljin/ci-helpers/.github/workflows/wp-smoke.yml@production
    with:
      # docker buildx imagetools inspect wordpress:6.3.2-php8.0-apache
      wp_floor_image: wordpress:6.3.2-php8.0-apache@sha256:4489b1be8e185b7c98c6b32afc6a903673c077b433377e3e38400eadf37028d4
      rest_namespaces: my-plugin/v1
      option_prefixes: my_plugin_
      assert_script: test/smoke-assert.sh
```

## wp-org-deploy.yml

Workflow: `.github/workflows/wp-org-deploy.yml`

Purpose: Deploy a WordPress plugin to its WordPress.org Subversion repository from the run that publishes the GitHub Release.

One zip is checked and committed: its files replace `/trunk`, `/trunk` is
copied to `/tags/<version>`, and the files of `assets_dir` replace `/assets`,
in one commit with the message `Release <version>`.

Where the zip comes from:

| `release_tag` | Zip | Use |
|---|---|---|
| set | the asset `<slug>.zip` of that GitHub Release, as [`wp-release-zip.yml`](#wp-release-zipyml) attached it; nothing is built | a release: the GitHub Release and WordPress.org carry the same file |
| empty (default) | built here with `wp-build.yml` | a pull request or a branch, where there is no release yet; a release that attaches no zip |

With `release_tag` the `fetch` job downloads `<slug>.zip` and
`<slug>-manifest.txt` from the release and refuses the zip unless all of these
hold; a refusal fails the run before the probe and before any secret is read:

- its sha256 is `zip_sha256`: pass the `zip_sha256` output of
  `wp-release-zip.yml` from the same run. A run that can deploy (a tag,
  `dry_run` off) fails without it, and the `deploy` job does not start;
- its sha256 is the digest GitHub recorded for the asset. This is a second
  check, on the download. It is stored with the asset, so whoever can replace
  the asset replaces it too: alone it is accepted only by a run that cannot
  deploy;
- it holds one directory, `<slug>/`, with the files the manifest lists and no
  other;
- it passes the payload check again (`verify_dist`, with the `dist_*` inputs
  and the `.wp-guards.yml` of `working_directory`);
- its `Version:` is `release_tag` (`1.2.3` or `v1.2.3`), and on a tag the run
  is on that tag.

The release must be published: the job reads it with `contents: read`.

| Job | Token | Does |
|---|---|---|
| `gate` | `contents: read` | [`wp-release-gate.yml`](#wp-release-gateyml): on a tag or a `release/X.Y.Z` pull request, every version source in the tree names that version; skipped with `release_gate: false` |
| `build` | `contents: read` | without `release_tag`. [`wp-build.yml`](#wp-buildyml) with `zip` and `verify_dist`: builds the zip, checks it with script-helpers' [`ci_wp_verify_dist.sh`](https://nikolareljin.github.io/script-helpers/commands/#scriptsci_wp_verify_distsh) and uploads it as `artifact_name` |
| `fetch` | `contents: read` | with `release_tag`, in place of `build`: takes the zip and its manifest from the release, compares the hashes and the file list, runs `ci_wp_verify_dist.sh` on the zip and uploads it as `artifact_name`; runs no code from the plugin |
| `check` | none | takes the artifact, compares the plugin's `Version:` with the tag, then asks `https://plugins.svn.wordpress.org/<slug>/` whether the repository exists |
| `deploy` | `contents: read`, `SVN_USERNAME`, `SVN_PASSWORD` | installs Subversion with apt and commits the artifact with `scripts/wp_org_deploy.sh`; runs no code from the plugin |

What a run uploads:

| Run | Probe | Result |
|---|---|---|
| on a tag, `dry_run: false` | 200 | `deploy` commits to WordPress.org |
| any | 404 | checked; a notice says the plugin has no repository yet; nothing uploaded |
| `dry_run: true`, a branch or a pull request | 200 | checked; a notice; nothing uploaded |
| on a tag, a pre-release version (`1.2.3-rc.1`), `deploy_prerelease: false` | 200 | checked; a notice; nothing uploaded |
| any | anything else | the run fails |

The `gate` job applies every rule of `wp-release-gate.yml` at its default
level, so a plugin with no `CHANGELOG.md` entry for the version fails there:
lower a rule with `release_rule_levels`, or set `release_gate: false`.

On a tag the plugin's `Version:` in the zip must be the tag (`1.2.3` or
`v1.2.3`). A mismatch fails the `check` job before the probe, so no request
reaches WordPress.org. A `/tags/<version>` that already holds the zip's files
is a finished deploy: nothing is committed and `/trunk` is left alone, so a
rerun of an older release does not roll `/trunk` back. A `/tags/<version>`
with other files fails the run: release a new version.

**Why not `on: push: tags:`.** A tag pushed with `GITHUB_TOKEN` starts no
workflow, so a tag created by [`auto-tag.yml`](#auto-tagyml) never fires a
tag-push trigger and the deploy never runs.
[`auto-tag-release.yml`](#auto-tag-releaseyml) dispatches the release workflow
at the tag instead (`gh workflow run --ref <tag>`). That run's ref is the tag:
it publishes the GitHub Release and then calls this workflow.

The chain is: merge `release/X.Y.Z` -> `auto-tag-release.yml` tags `X.Y.Z` and
dispatches `release.yml` at the tag -> `create-github-release.yml` ->
`wp-release-zip.yml` attaches the checked zip -> `wp-org-deploy.yml` deploys
that asset.

```yaml
# .github/workflows/auto-tag.yml
on:
  push:
    branches: [main]
permissions:
  contents: write
  pull-requests: read
  actions: write
jobs:
  tag:
    uses: nikolareljin/ci-helpers/.github/workflows/auto-tag-release.yml@production
    with:
      release_workflow: release.yml
```

```yaml
# .github/workflows/release.yml
on:
  workflow_dispatch:
    inputs:
      release_tag:
        description: "Version tag to release (e.g. 1.2.3)"
        type: string
        required: true
jobs:
  release:
    permissions:
      contents: write
    uses: nikolareljin/ci-helpers/.github/workflows/create-github-release.yml@production
    with:
      release_tag: ${{ inputs.release_tag }}
  release-zip:
    needs: release
    # A manual run from a branch publishes the release and attaches nothing.
    if: ${{ github.ref_type == 'tag' && github.ref_name == inputs.release_tag }}
    permissions:
      contents: write
    uses: nikolareljin/ci-helpers/.github/workflows/wp-release-zip.yml@production
    with:
      slug: my-plugin
      tag: ${{ inputs.release_tag }}
  deploy:
    needs: release-zip
    permissions:
      contents: read
    uses: nikolareljin/ci-helpers/.github/workflows/wp-org-deploy.yml@production
    with:
      slug: my-plugin
      release_tag: ${{ inputs.release_tag }}
      zip_sha256: ${{ needs.release-zip.outputs.zip_sha256 }}
      environment: wporg
    secrets:
      SVN_USERNAME: ${{ secrets.SVN_USERNAME }}
      SVN_PASSWORD: ${{ secrets.SVN_PASSWORD }}
```

A dry run on pull requests builds its own zip (no `release_tag`), checks and
probes, with no secrets:

```yaml
on:
  pull_request:
jobs:
  deploy-dry-run:
    permissions:
      contents: read
    uses: nikolareljin/ci-helpers/.github/workflows/wp-org-deploy.yml@production
    with:
      slug: my-plugin
      dry_run: true
```

Secrets:

- `SVN_USERNAME` and `SVN_PASSWORD` reach one step of the `deploy` job, as
  environment. The user name goes to `svn` in a private config file and the
  password on stdin. Neither is a command-line argument, neither is printed,
  and the output of the commit is shown with both values replaced. Nothing is
  cached; the config directory is removed when the step ends.
- Pass both by name. Never `secrets: inherit`.
- The credentials go to `https://plugins.svn.wordpress.org/<slug>` only; the
  URL is not an input.
- The `deploy` job runs only on a tag. A pull request from a fork gets no
  secrets from GitHub and never reaches that job.
- Recommended: keep both secrets in a GitHub Environment (for example
  `wporg`) whose deployment rule allows release tags only, and name it in
  `environment`. The caller still passes both by name; the `deploy` job
  receives the Environment's values, and its protection rules apply.
- A deploy with a secret missing fails before anything is sent.

The plugin needs a `Version:` header in `main_file`, and for `verify_dist` a
`readme.txt` whose `Stable tag:` is that version. Keep `assets_dir` out of the
zip (`/.wordpress-org` in `.distignore`): `.png`, `.jpg`, `.gif` and `.svg`
files in it get their image MIME type in Subversion, so WordPress.org shows
them. A zip or an `assets_dir` that holds a symlink or a `.svn` entry (any
case) is refused before anything is read from WordPress.org. The `deploy` job
needs an Ubuntu runner.

Inputs:
- `runner` (string, default `ubuntu-24.04`)
- `working_directory` (string, default `.`) - the plugin directory
- `concurrency_key` (string, default `""`) - empty keys the group on `slug`
- `submodules` (string, default `false`)
- `slug` (string, required) - the WordPress.org plugin slug: lower-case letters, digits and `-`
- `main_file` (string, default `""`) - the file with the plugin header, in the plugin's root; empty: `<slug>.php`
- `php_version` (string, default `8.3`)
- `node_version` (string, default `22`)
- `release_tag` (string, default `""`) - the tag of a GitHub Release that holds `<slug>.zip` and `<slug>-manifest.txt`; set: that zip is deployed and nothing is built, and `php_version`, `node_version`, `composer_command`, `asset_command` and `exclude_from` are not used. Empty: the workflow builds its own zip.
- `zip_sha256` (string, default `""`) - with `release_tag`: the sha256 the release zip must have, the `zip_sha256` output of `wp-release-zip.yml`. Required for a run that can deploy (a tag, `dry_run` off); a run that cannot deploy may leave it empty and compares only the digest GitHub recorded
- `composer_command` (string, default `composer install --no-dev --optimize-autoloader --prefer-dist --no-interaction`) - as in `wp-build.yml`; empty skips it
- `asset_command` (string, default `npm ci && npm run build`) - as in `wp-build.yml`; runs only when the plugin has a `package.json`
- `exclude_from` (string, default `""`) - as in `wp-build.yml`; empty uses the plugin's `.distignore`
- `verify_dist` (boolean, default `true`) - check the zip before it is uploaded, a built one and one from a release alike; `false` deploys the zip unchecked
- `dist_level` (string, default `""`), `dist_rule_levels` (string, default `""`), `dist_max_size_kb` (string, default `""`), `dist_warn_size_kb` (string, default `""`), `dist_required_files` (string, default `""`), `dist_extra_forbidden` (string, default `""`), `dist_allow_entries` (string, default `""`), `dist_min_pot_strings` (string, default `""`), `dist_allow_trunk` (boolean, default `false`) - the `verify_dist` settings of `wp-build.yml`
- `release_gate` (boolean, default `true`) - run `wp-release-gate.yml` on the tree; `false` when the caller runs it with its own inputs
- `release_level` (string, default `""`) - `level` of `wp-release-gate.yml`
- `release_rule_levels` (string, default `""`) - `rule_levels` of `wp-release-gate.yml`, e.g. `release.upgrade-notice=off`
- `assets_dir` (string, default `.wordpress-org`) - banners, icons and screenshots for `/assets`, relative to `working_directory`; a plugin without the directory leaves `/assets` alone, and empty never touches it
- `dry_run` (boolean, default `false`) - `true`: build or fetch, check and probe; upload nothing, on any ref
- `deploy_prerelease` (boolean, default `false`) - `true`: also upload a version with a pre-release suffix; WordPress.org serves `/trunk`'s `Stable tag` to every site
- `environment` (string, default `""`) - a GitHub Environment for the `deploy` job
- `artifact_name` (string, default `wp-org-deploy-package`) - the artifact that holds the zip (with its manifest, from a build); one name per plugin in a run
- `retention_days` (number, default `7`)
- `timeout_minutes` (number, default `20`) - applied to each job

Secrets:
- `SVN_USERNAME` (optional) - the WordPress.org account that commits; needed only by a run that deploys
- `SVN_PASSWORD` (optional) - the SVN password of that account; needed only by a run that deploys

Outputs:
- `version` - the plugin's `Version:` as read from the zip
- `svn_repository` - `exists`, or `missing` when the probe answered 404
- `deployed` - `true` when this run committed to WordPress.org, else `false`
- `revision` - the Subversion revision of the commit, empty when nothing was committed

Deploys of one plugin share a concurrency group and are never cancelled: a
second tag waits for the first commit. Runs that cannot deploy key on the ref.

## tauri-scan.yml

Workflow: `.github/workflows/tauri-scan.yml`

Purpose: Fast Tauri lint + check gate (no full build). Runs on `ubuntu-24.04`.

Tauri **v2** links `webkit2gtk-4.1`, which 24.04 ships and the apt step
installs. Tauri **v1** needs `webkit2gtk-4.0`, which 24.04 does not have, so a
v1 app sets `runner: ubuntu-22.04` and an `apt_packages` list with
`libwebkit2gtk-4.0-dev`.

Inputs:
- `runner` (string, default `ubuntu-24.04`)
- `working_directory` (string, default `"."`)
- `fetch_depth` (number, default `0`)
- `rust_toolchain` (string, default `stable`)
- `rust_components` (string, default `rustfmt,clippy`)
- `apt_packages` (string, default: full Tauri v2 WebKit2GTK deps)
- `lint_command` (string, default `cargo fmt -- --check && cargo clippy --all-targets -- -D warnings`).
  `--all-targets` because clippy otherwise checks the library and nothing else:
  a warning in test code passes `cargo clippy -- -D warnings` and fails with it.
- `check_command` (string, default `cargo check`)
- `node_version` (string, default `""`)
- `frontend_dir` (string, default `""` — skip frontend steps when empty)
- `frontend_install_command` (string, default `npm ci`)

Example:

```yaml
jobs:
  tauri-scan:
    uses: nikolareljin/ci-helpers/.github/workflows/tauri-scan.yml@production
    with:
      node_version: "22"
      frontend_dir: "src"
```

## tauri.yml

Workflow: `.github/workflows/tauri.yml`

Purpose: Standalone Tauri CI preset — installs Tauri system deps, runs tests
and a full `cargo build`. Does not wrap `ci.yml` (which has no apt step).
Runs on `ubuntu-24.04` by default; override with `runner`.

Rust comes from the runner's rustup as in [rust-scan.yml](#rust-scanyml).
The cargo registry is cached here and in `tauri-scan.yml`:
`~/.cargo/registry/index`, `~/.cargo/registry/cache` and `~/.cargo/git/db`,
restored with `actions/cache/restore` before `cargo fetch` (`--locked` when
there is a `Cargo.lock`) and saved with `actions/cache/save` right after it,
before any step runs the caller's code. `target/` is not cached and is built
on every run, and the build jobs of `tauri-release.yml` restore nothing (see
[Cache trust](SECURITY.md#cache-trust)). The key is
the runner OS and architecture, the job id, the `runner` label
(the Linux jobs), the rustc commit, and a hash of every `Cargo.lock`,
`Cargo.toml`, `rust-toolchain[.toml]` and `.cargo/config[.toml]` under the
workspace plus build-affecting variables named exactly: `RUSTFLAGS`,
`RUSTDOCFLAGS`, `CARGO_ENCODED_RUSTFLAGS`, `CARGO_INCREMENTAL`, the documented
`CARGO_BUILD_*` keys (`TARGET`, `RUSTFLAGS`, `RUSTDOCFLAGS`, `INCREMENTAL`,
`RUSTC`, `RUSTC_WRAPPER`, `RUSTC_WORKSPACE_WRAPPER`),
`CARGO_PROFILE_<name>[_BUILD_OVERRIDE]_<key>` for cargo's profile keys,
`CARGO_TARGET_<TRIPLE>_LINKER`/`_RUNNER`/`_RUSTFLAGS`, `CC`, `CXX`, `AR`,
`CFLAGS`, `CXXFLAGS`, `LDFLAGS` (bare or with a `_<triple>` suffix),
`TARGET_`/`HOST_` forms of the compiler variables, `CMAKE_GENERATOR`,
`CMAKE_BUILD_TYPE`, `CMAKE_TOOLCHAIN_FILE`, `RUSTC`, `RUSTC_WRAPPER` and
`RUSTUP_TOOLCHAIN`. A triple suffix is matched token by token from closed
sets: an architecture (`x86_64`, `aarch64`, `armv7`, `wasm32`, ...), a vendor
(`unknown`, `apple`, `pc`, `linux`, ...), then OS and environment tokens
(`linux`, `gnu`, `darwin`, `windows`, `msvc`, `android`, `unknown`, ...), so
`CC_x86_64_unknown_linux_gnu` is hashed and `CC_x86_64_db_secretvalue` is not. Names holding `TOKEN`, `SECRET`, `PASS`,
`PW`, `PWD`, `PAT`, `CREDENTIAL`, `AUTH`, `KEY` or `PROXY` are dropped as well
(`scripts/rust_cache_key.sh`). A cargo-specific cache hashes every `CARGO*`,
`CC*`, `CFLAGS*`, `CXX*`, `CMAKE*` and `RUST*` variable; this one does not, so
a registry token or proxy URL is never hashed into a key that anyone with read
access can see. A lockfile change restores the previous entry through a
restore key without the hash. `~/.cargo/bin` (tools from `cargo install`) is
not cached.

Inputs: like `tauri-scan.yml`, but with no `check_command`, no lint and no
components by default, and with test and build steps:
- `runner` (string, default `ubuntu-24.04`) - the one worth overriding
- `working_directory` (string, default `.`) - the Cargo workspace root
- `fetch_depth` (number, default `0`)
- `rust_toolchain` (string, default `stable`)
- `rust_components` (string, default `""`)
- `apt_packages` (string, default: full Tauri v2 WebKit2GTK deps)
- `node_version` (string, default `""`) - empty skips Node setup
- `frontend_dir` (string, default `""`) - empty skips the frontend steps
- `frontend_install_command` (string, default `npm ci`)
- `frontend_build_command` (string, default `""`) - empty skips the build
- `lint_command` (string, default `""`) - empty skips lint
- `test_command` (string, default `cargo test --verbose`)
- `build_command` (string, default `cargo build --verbose`)

Example:

```yaml
jobs:
  tauri-ci:
    uses: nikolareljin/ci-helpers/.github/workflows/tauri.yml@production
    with:
      node_version: "22"
      test_command: "cargo test --workspace"
```

## tauri-release.yml

Workflow: `.github/workflows/tauri-release.yml`

Purpose: Cross-platform Tauri desktop release: three build jobs
(`macos-latest`, `windows-latest`, and the `runner` input, default
`ubuntu-24.04`), two signing jobs, a GitHub release, and optionally a WinGet
submission.

Jobs:

| Job | Runs | Holds |
|-----|------|-------|
| `build-macos` | `cargo tauri build --bundles app`, unsigned | nothing (`contents: read`) |
| `build-signer-macos` | `cargo install tauri-cli --locked` on `macos_sign_runner`, with `macos_updater_sign` | nothing (`contents: read`) |
| `sign-macos` | on `macos_sign_runner` | the Apple secrets, and the updater key with `macos_updater_sign` |
| `build-windows` | `cargo tauri build`, unsigned | nothing (`contents: read`) |
| `build-signer-windows` | `cargo install tauri-cli --locked` on `windows_sign_runner`, with `tauri_updater` | nothing (`contents: read`) |
| `sign-windows` | on `windows_sign_runner` | the PFX, Azure or updater secrets of `windows_sign_mode` |
| `build-linux` | `cargo tauri build` | nothing |
| `release` | uploads `tauri-*-artifacts` | `contents: write`, `DIST_REPO_TOKEN` |

Key design notes:
- macOS builds a **universal binary** (`aarch64 + x86_64`); both rustup targets
  must be added, as `universal-apple-darwin` is a Tauri synthetic target, not
  a native rustup triple.
- The three build jobs install `tauri-cli` at the version in the library's
  `toolchain-pins.env` (`TAURI_CLI_VERSION`) with `cargo install --locked`,
  the version the signer jobs use. That version needs Rust 1.92 or later:
  a `rust_toolchain` older than that fails at `Install Tauri CLI`.
- `build-linux` uploads the `.AppImage`, `.deb` and `.rpm` files that
  `cargo tauri build` writes, as `tauri-linux-artifacts`. `bundle > targets`
  in `tauri.conf.json` chooses which of the three are built.
- The build jobs run the app's own npm and cargo scripts, which can change
  files, `PATH` or `GITHUB_ENV` for the rest of their job, so no secret
  reaches them. They build with `--config` turning off the bundler's own
  signing (`signingIdentity`, `certificateThumbprint`, `signCommand`) and
  updater artifacts, whatever `tauri.conf.json` says, and upload their
  output with a sha256 manifest under
  `tauri-<macos|windows>-build-<run id>-<attempt>-<random>`, kept one day.
- `sign-macos` and `sign-windows` check out nothing of the caller's, check
  the artifact name and every file against the manifest
  (`scripts/artifact_parts.sh verify`; Windows: `.exe` and `.msi` names at
  the top of the artifact only), and run only library scripts, the
  ci-helpers actions at this workflow's commit, system signing tools and
  the updater signer: `tauri-cli` at the version in the library's
  `toolchain-pins.env` (`TAURI_CLI_VERSION`), run as `tauri signer sign`
  from an empty directory (`scripts/tauri_updater_sign.sh`). No bundler
  hook and no cargo runs there.
- `build-signer-macos` and `build-signer-windows` hold no secret. They build
  that `tauri-cli` with `scripts/install_tauri_signer.sh`: `cargo install
  --locked`, a fresh `CARGO_HOME` and an empty directory under
  `RUNNER_TEMP`, no `CARGO_*`, `RUSTC*` or `RUSTFLAGS` from the
  environment, empty `rustc-wrapper`s, `RUSTUP_TOOLCHAIN=stable`, and a
  refusal when a `.cargo/config` or `rust-toolchain` file sits above that
  directory. They upload the binary with a sha256 manifest as
  `tauri-signer-<macos|windows>-<run id>-<attempt>-<random>`; the sign job
  checks the name, verifies the binary against the manifest and runs it.
- `sign-macos` (`scripts/tauri_macos_sign.sh`) unpacks the app
  (`scripts/safe_untar.py`), signs it with the hardened runtime
  (`codesign --deep --options runtime --timestamp`, with
  `macos_entitlements` when set), builds `<Name>_<version>_universal.dmg`
  with `hdiutil` (the app and an `/Applications` link), signs it, notarizes
  and staples it (`notarize_macos`: with `NOTARY_API_KEY`, `NOTARY_KEY_ID`
  and `NOTARY_ISSUER_ID` the key goes to `notarytool --key` as a 0600 file
  in a private directory, removed after; without them the Apple ID and
  app password are used, which `notarytool` takes on its command line, and
  the job warns), staples the app and makes
  `<Name>.app.tar.gz`, plus `.sig` with `macos_updater_sign`. The version
  is the app's `CFBundleShortVersionString`. With `sign_macos: false` the
  DMG and bundle are unsigned.
- Windows signing modes: `none` (default), `tauri_updater` (free ED25519
  `.sig` per installer), `pfx` (Authenticode with a `.pfx`) and `azure`
  (Azure Artifact Signing). Any other value fails the first step of
  `build-windows`. [Windows signing](windows-signing.md) covers certificates
  and setup. `sign-windows` runs in every mode; with `none` it republishes
  the installers as built.
- Both actions (`macos-sign`, `windows-sign`) run with `export_env:
  "false"`, so nothing secret is in `GITHUB_ENV`.
- A published installer is never replaced, on the release or on `dist_repo`:
  one already there with the same sha256 passes (a rerun of the `release` job),
  a different sha256 fails. Delete the asset to republish.

Inputs (selected):

| Input | Default | Description |
|-------|---------|-------------|
| `runner` | `ubuntu-24.04` | Linux runner for `build-linux`. |
| `version` | `""` | Patches `tauri.conf.json` + `Cargo.toml` |
| `rust_toolchain` | `stable` | Rust toolchain; 1.92 or later, which the pinned `tauri-cli` needs |
| `node_version` | `""` | Optional Node.js version |
| `working_directory` | `"."` | Repo-relative project root |
| `tauri_conf_path` | `src-tauri/tauri.conf.json` | Relative to working_directory |
| `frontend_dir` | `"."` | Directory for frontend install/build |
| `frontend_install_command` | `npm ci` | |
| `frontend_build_command` | `""` | Empty = skip explicit build step |
| `sign_macos` | `true` | Gate macOS codesigning |
| `notarize_macos` | `true` | Gate notarization + staple |
| `macos_entitlements` | `""` | Entitlements plist for `codesign`, relative to `working_directory`; the bundler's `bundle.macOS.entitlements` is not read |
| `macos_updater_sign` | `false` | Write `<Name>.app.tar.gz.sig` with `TAURI_SIGNING_PRIVATE_KEY` |
| `macos_sign_runner` | `macos-latest` | Runner for `sign-macos` |
| `windows_sign_runner` | `windows-latest` | Runner for `sign-windows` |
| `windows_sign_mode` | `none` | `none`, `tauri_updater`, `pfx`, `azure` |
| `windows_timestamp_server` | `""` | RFC 3161 URL for `pfx`; empty uses `http://timestamp.digicert.com` |
| `windows_pfx_verify_trust` | `true` | `pfx`: require `signtool verify /pa`; `false` for a private CA or self-signed certificate |
| `upload_release` | `true` | Upload to GitHub Releases |
| `release_tag` | `""` | Defaults to `GITHUB_REF_NAME` |
| `dist_repo` | `""` | Cross-repo artifact push |
| `winget_submit` | `false` | Enable WinGet submission job |
| `winget_package_id` | `""` | e.g. `OrgName.AppName` |
| `winget_installer_url` | `""` | Direct `.exe` URL |
| `winget_installer_arch` | `x64` | Architecture tag |
| `winget_installer_type` | `nullsoft` | `nullsoft`, `msi`, `wix` |
| `winget_fork_owner` | `""` | Owner of the `microsoft/winget-pkgs` fork |
| `release_name` | `""` | Release title; empty is `Release <tag>` |
| `apt_packages` | WebKitGTK, GTK and build tools | Linux system packages |
| `artifact_retention_days` | `3` | Retention of artifacts passed between jobs |
| `fetch_depth` | `0` | |

Secrets:

| Secret | When required |
|--------|---------------|
| `APPLE_CERTIFICATE` | `sign_macos: true` |
| `APPLE_CERTIFICATE_PASSWORD` | `sign_macos: true` |
| `APPLE_SIGNING_IDENTITY` | `sign_macos: true` |
| `APPLE_TEAM_ID` | `sign_macos: true` |
| `APPLE_ID` | `notarize_macos: true` |
| `APPLE_APP_PASSWORD` | `notarize_macos: true` |
| `APPLE_PASSWORD` | accepted as an alias of `APPLE_APP_PASSWORD`, the name most consumers already hold; pass either, not both |
| `NOTARY_API_KEY` | `notarize_macos: true`, preferred: base64 App Store Connect API key (`.p8`) |
| `NOTARY_KEY_ID` | with `NOTARY_API_KEY` |
| `NOTARY_ISSUER_ID` | with `NOTARY_API_KEY` (issuer UUID) |
| `TAURI_SIGNING_PRIVATE_KEY` | `windows_sign_mode: tauri_updater` or `macos_updater_sign: true` |
| `TAURI_SIGNING_PRIVATE_KEY_PASSWORD` | `windows_sign_mode: tauri_updater` or `macos_updater_sign: true` |
| `WINDOWS_CERTIFICATE` | `windows_sign_mode: pfx` (base64 `.pfx`) |
| `WINDOWS_CERTIFICATE_PASSWORD` | `windows_sign_mode: pfx` |
| `AZURE_TENANT_ID` | `windows_sign_mode: azure` |
| `AZURE_CLIENT_ID` | `windows_sign_mode: azure` |
| `AZURE_CLIENT_SECRET` | `windows_sign_mode: azure` |
| `AZURE_TRUSTED_SIGNING_ENDPOINT` | `windows_sign_mode: azure` |
| `AZURE_CODE_SIGNING_ACCOUNT` | `windows_sign_mode: azure` |
| `AZURE_CERT_PROFILE` | `windows_sign_mode: azure` |
| `DIST_REPO_TOKEN` | `dist_repo` set |
| `WINGET_PKGS_TOKEN` | `winget_submit: true` |

Example (signed release with WinGet):

```yaml
jobs:
  release:
    uses: nikolareljin/ci-helpers/.github/workflows/tauri-release.yml@production
    with:
      version: ${{ github.ref_name }}
      node_version: "22"
      sign_macos: true
      notarize_macos: true
      windows_sign_mode: tauri_updater
      winget_submit: true
      winget_package_id: "MyOrg.MyApp"
      winget_installer_url: "https://github.com/myorg/myapp/releases/download/${{ github.ref_name }}/MyApp-setup.exe"
    secrets:
      APPLE_CERTIFICATE: ${{ secrets.APPLE_CERTIFICATE }}
      APPLE_CERTIFICATE_PASSWORD: ${{ secrets.APPLE_CERTIFICATE_PASSWORD }}
      APPLE_SIGNING_IDENTITY: ${{ secrets.APPLE_SIGNING_IDENTITY }}
      APPLE_TEAM_ID: ${{ secrets.APPLE_TEAM_ID }}
      APPLE_ID: ${{ secrets.APPLE_ID }}
      APPLE_APP_PASSWORD: ${{ secrets.APPLE_APP_PASSWORD }}
      TAURI_SIGNING_PRIVATE_KEY: ${{ secrets.TAURI_SIGNING_PRIVATE_KEY }}
      TAURI_SIGNING_PRIVATE_KEY_PASSWORD: ${{ secrets.TAURI_SIGNING_PRIVATE_KEY_PASSWORD }}
      WINGET_PKGS_TOKEN: ${{ secrets.WINGET_PKGS_TOKEN }}
```

## winget-submit.yml

Workflow: `.github/workflows/winget-submit.yml`

Purpose: Submit a Windows Package Manager manifest to a fork of
`microsoft/winget-pkgs`. Installs `wingetcreate` via dotnet, runs
`wingetcreate update`, and submits the generated PR.

Inputs:

| Input | Required | Default | Description |
|-------|----------|---------|-------------|
| `package_id` | yes | — | e.g. `OrgName.AppName` |
| `version` | yes | — | Package version string |
| `installer_url` | yes | — | Direct URL to the installer binary |
| `installer_arch` | no | `x64` | Architecture tag |
| `installer_type` | no | `nullsoft` | `nullsoft`, `msi`, `wix` |
| `release_notes_url` | no | `""` | Link added to the manifest |
| `winget_fork_owner` | yes | — | GitHub user/org that owns the `winget-pkgs` fork |

Secrets:
- `WINGET_PKGS_TOKEN` (required) — PAT with `repo` scope on the `winget-pkgs` fork

Example (standalone call):

```yaml
jobs:
  winget:
    uses: nikolareljin/ci-helpers/.github/workflows/winget-submit.yml@production
    with:
      package_id: "MyOrg.MyApp"
      version: "1.2.3"
      installer_url: "https://github.com/myorg/myapp/releases/download/1.2.3/MyApp-setup.exe"
      winget_fork_owner: "myorg"
    secrets:
      WINGET_PKGS_TOKEN: ${{ secrets.WINGET_PKGS_TOKEN }}
```

## docker-multiarch.yml

Workflow: `.github/workflows/docker-multiarch.yml`

Purpose: Build and push a multi-architecture Docker image (`linux/amd64` +
`linux/arm64` by default) using QEMU + buildx. Optionally runs a Trivy
vulnerability scan on the image before the push (`scan_before_push`), on the
pushed image (`scan_after_build`), or both.
[`docker-hub-publish.yml`](#docker-hub-publishyml) and
[`artifactory-docker-publish.yml`](#artifactory-docker-publishyml) call this
workflow with the scan before the push on.

Two jobs. `build` (`contents: read`, no secret, on `runner`) builds the
caller's Dockerfile into an OCI image layout (`--output
type=oci,tar=false`, every platform and the provenance attestation),
stores a blob over 60 MiB as `<digest>.split-NNN` parts
(`scripts/artifact_parts.sh split`), and uploads the layout with a sha256
manifest after the publication check. `push` (`packages: write`,
`registry_token`, on `push_runner`) checks out nothing of the caller's: it
downloads the layout, checks it against the manifest and joins the parts
(`scripts/artifact_parts.sh verify`), logs in, and pushes it with
`scripts/docker_push_oci.sh`, which refuses a blob whose name is not its
sha256, a file that is not part of an OCI layout and an index naming other
than one manifest, then runs `skopeo copy --all --preserve-digests` for
each tag and fails when the registry reports another digest. `push_runner`
needs `skopeo` in `/usr/bin` or `/bin` (on GitHub's Ubuntu images). The
login is kept in a 0700 directory under `RUNNER_TEMP`, removed when the job
ends. `image_name` is lowered, then must be a `registry/name`; `image_ref`
holds the lowered name. `tag` must be a valid image tag.

The first step of `build` plans the tags (`scripts/docker_publish_plan.sh`),
so a tag that is not valid fails before the build. The primary tag is `tag`,
or with `tag` empty the version in the ref: a `release/X.Y.Z` branch, a pull
request from one, or an `X.Y.Z` or `vX.Y.Z` tag; any other ref fails.
`tag_suffix` is appended to it. `push_latest`, `tag_sha`, `tag_branch` and
`extra_tags` add tags for the same image. `push` starts only when `build`
passed and planned a push: `dry_run`, or a `github.ref` that
`publish_ref_pattern` does not match as a whole, or a pull request with
`push_on_pull_request: false`, builds and scans, uploads
no layout and pushes nothing, and `pushed` is `false`.

With `scan_before_push`, `build` installs the Trivy release pinned in
`scanner-pins.env` and runs `scripts/docker_scan_oci.sh` on the layout
before it is uploaded. Trivy reads the first image of a layout, so the
script scans each platform image on its own and skips a buildx
attestation manifest (in-toto layers only, referring to an image of the
same index). A manifest whose body is not the type its descriptor names,
an unknown/unknown manifest that is not such an attestation, or a nested
index fails the scan: each would push an image never scanned. The scan is for vulnerabilities, offline against the database
fetched in the install step, and reads no registry. A finding at
`trivy_severity` with `fail_on_scan_findings`, a Trivy error, or a layout
with no platform image fails `build`; the layout is not uploaded and `push`
does not start, so nothing reaches the registry. Without
`fail_on_scan_findings` a finding is printed with a warning and the image
is pushed. `scan_after_build` scans the tag in the registry, after the push:
with `fail_on_scan_findings` it fails a run whose image is already
published.

Every step runs the docker CLI the runner ships, through scripts the job
checks out from this library at the workflow's own commit; no third-party
action. `scripts/setup_qemu.sh` registers the emulators by running the binfmt
image pinned by tag and index digest in the library's `toolchain-pins.env`
(`BINFMT_IMAGE`), every platform. `scripts/setup_buildx.sh` creates a
`docker-container` builder on the BuildKit image pinned there
(`BUILDKIT_IMAGE`); a runner without the buildx plugin fails with the message
saying so. `scripts/docker_login.sh` hands `registry_token` to `docker login
--password-stdin`, so the token is in no argument and no log, and logs out in a
final step whatever the build did; an Amazon ECR host is refused (get a login
password with `aws ecr get-login-password` in the caller and pass it as the
token, with `registry_username: AWS`). `scripts/docker_build.sh` runs `docker
buildx build` with the context, Dockerfile, platforms and
build-args to the OCI layout, with no layer cache: the push job publishes these layers, and a
layer restored from the Actions cache would be a layer of the pushed image
(see [Cache trust](SECURITY.md#cache-trust)); provenance is `mode=max` for a public repository and
`mode=min,inline-only=true` for a private one. The printed command masks
build-arg values. No build secret is passed, as before; a caller's own step can
run `scripts/docker_build.sh` with `BUILD_SECRET_ENVS` (`id=VARIABLE` per
line), which mounts `--secret id=<id>,env=<VARIABLE>` and never handles the
value.

Inputs:

| Input | Required | Default | Description |
|-------|----------|---------|-------------|
| `image_name` | yes | — | Full image name, e.g. `ghcr.io/org/app` |
| `tag` | no | `""` | Primary image tag. Empty: the version in a `release/X.Y.Z` branch or an `X.Y.Z` or `vX.Y.Z` tag ref |
| `tag_suffix` | no | `""` | Appended to the primary tag, e.g. `-rc.4` |
| `platforms` | no | `linux/amd64,linux/arm64` | Comma-separated platform list |
| `dockerfile` | no | `Dockerfile` | Path to the Dockerfile from the repository root, as `docker build --file` takes it, not from `context`. Empty: `Dockerfile` in `context` |
| `context` | no | `"."` | Build context |
| `build_args` | no | `""` | Newline-separated `KEY=VALUE` build args |
| `push_latest` | no | `false` | Also tag and push `:latest` |
| `extra_tags` | no | `""` | More tags, separated by commas or line breaks |
| `tag_sha` | no | `false` | Also push `sha-<first 7 characters of github.sha>` |
| `tag_branch` | no | `false` | Also push the branch name, each character outside `A-Z a-z 0-9 _ . -` replaced by a hyphen |
| `publish_ref_pattern` | no | `""` | Extended regular expression matched against the whole of `github.ref`; on any other ref nothing is pushed. Empty: every ref pushes |
| `push_on_pull_request` | no | `true` | `false`: a `pull_request` or `pull_request_target` run builds and scans and pushes nothing |
| `dry_run` | no | `false` | Build, and scan with `scan_before_push`; no layout upload, no login and no push |
| `registry` | no | `ghcr.io` | Container registry host |
| `registry_username` | no | `""` (falls back to `github.actor`) | Registry login username |
| `scan_before_push` | no | `false` | Scan every platform of the built image in `build`; a failed scan pushes nothing |
| `scan_after_build` | no | `true` | Run Trivy scan after push |
| `trivy_severity` | no | `CRITICAL,HIGH` | Severities that trigger scan output |
| `fail_on_scan_findings` | no | `false` | Fail the workflow on Trivy findings: before the push with `scan_before_push`, after it with `scan_after_build` |
| `fetch_depth` | no | `0` | Checkout depth |
| `runner` | no | `ubuntu-latest` | Runner for the `build` job |
| `push_runner` | no | `ubuntu-latest` | Runner for the `push` job, which holds the token; needs `skopeo` |

Secrets:
- `registry_token` (required) — registry password / token (e.g. `secrets.GITHUB_TOKEN` for GHCR)

Outputs:
- `image_digest` — SHA digest of the pushed manifest
- `image_ref` - `image_name:tag`; empty when nothing was pushed
- `tags` - every tag of the run, comma-separated, the primary tag first
- `pushed` - `true` when the run pushed the image, else `false`

Example:

```yaml
jobs:
  docker:
    uses: nikolareljin/ci-helpers/.github/workflows/docker-multiarch.yml@production
    with:
      image_name: ghcr.io/${{ github.repository }}
      tag: ${{ github.ref_name }}
      push_latest: true
      fail_on_scan_findings: true
    secrets:
      registry_token: ${{ secrets.GITHUB_TOKEN }}
```

## docker-hub-publish.yml

Workflow: `.github/workflows/docker-hub-publish.yml`

Purpose: build a multi-architecture image, scan it, and push it to Docker
Hub only when the scan passes. One job that calls
[`docker-multiarch.yml`](#docker-multiarchyml) with the registry fixed to
`docker.io`, `scan_before_push` on and `scan_after_build` off; the build, the
scan, the login and the push are that workflow's, described there.

| Job of `docker-multiarch.yml` | Holds | Does |
|---|---|---|
| `build` | `contents: read`, no secret | Plans the tags, builds the image into an OCI layout, scans every platform in it with the pinned Trivy, and uploads the layout for a run that pushes |
| `push` | `packages: write`; one step is handed `registry_token` | Starts only when `build` passed and planned a push. Checks out nothing of the caller's. Logs in with `docker login --password-stdin` and pushes the layout under every tag |

A finding at `scan_severity`, or a scan that cannot run, fails `build`
before the layout is uploaded, and `push` does not start: nothing reaches
the registry. `fail_on_scan_findings: false` prints the findings with a
warning and pushes.

The workflow has no trigger of its own. The caller's `on:` decides which
branches and tags run it; `publish_ref_pattern` decides which of those runs
push, and the others build and scan only. A `pull_request` or
`pull_request_target` run builds and scans and pushes nothing unless
`push_on_pull_request` is `true`; then it pushes the image of the merge
commit under the tag of the head branch.

The calling job grants `contents: read` and `packages: write`: the `push`
job declares `packages: write`, and GitHub refuses a caller that grants
less, whatever the registry.

Inputs:

- `image_name` (string, required) - the Docker Hub repository, `namespace/name`, with no tag. A leading `docker.io/` is accepted. Lowered before the push
- `tag` (string, default `""`) - the primary tag, such as `1.2.3`. Empty: the version in the ref, from a `release/X.Y.Z` or `release/vX.Y.Z` branch (or a pull request from one) or an `X.Y.Z` or `vX.Y.Z` tag. Any other ref fails the `build` job before the build; pass the tag there
- `tag_suffix` (string, default `""`) - appended to the primary tag: `-rc.4` pushes `1.2.3-rc.4`
- `push_latest` (boolean, default `false`) - also push `latest`
- `tag_sha` (boolean, default `false`) - also push `sha-<first 7 characters of github.sha>`
- `tag_branch` (boolean, default `false`) - also push the branch name (a pull request's head branch), each character outside `A-Z a-z 0-9 _ . -` replaced by a hyphen
- `extra_tags` (string, default `""`) - more tags for the same image, separated by commas or line breaks
- `publish_ref_pattern` (string, default `""`) - an extended regular expression matched against the whole of `github.ref`, such as `refs/heads/main|refs/tags/.*`. On any other ref the image is built and scanned and nothing is pushed. Empty: every ref pushes
- `push_on_pull_request` (boolean, default `false`) - `true`: a `pull_request` or `pull_request_target` run pushes too. Off: it builds and scans and pushes nothing
- `dry_run` (boolean, default `false`) - build and scan; no image layout uploaded, no registry login and no push
- `dockerfile` (string, default `""`) - the Dockerfile, as `docker build --file` takes it: a path from the repository root, not from `context`. Empty: `Dockerfile` in `context`
- `context` (string, default `.`)
- `build_args` (string, default `""`) - newline-delimited `ARG=VALUE` pairs. Not for secrets: on a public repository the provenance attestation publishes every value
- `platforms` (string, default `linux/amd64,linux/arm64`)
- `registry_username` (string, default `""`) - the login user. Not a secret; a repository variable works. A push needs it
- `scan_severity` (string, default `CRITICAL,HIGH`) - the Trivy severities the scan reports: a comma-separated list of `UNKNOWN`, `LOW`, `MEDIUM`, `HIGH`, `CRITICAL`
- `fail_on_scan_findings` (boolean, default `true`) - `true`: a finding at `scan_severity` fails the run and nothing is pushed. `false`: the findings are printed with a warning and the image is pushed. A scan that cannot run fails the run either way
- `fetch_depth` (number, default `0`)
- `runner` (string, default `ubuntu-latest`) - the job that builds and scans, with no registry token
- `push_runner` (string, default `ubuntu-latest`) - the job that holds the token and pushes; needs `skopeo`

Secret. Pass it by name, never with `secrets: inherit`:

- `registry_token` - a Docker Hub access token with write access to the repository, for `registry_username`. Not read when nothing is pushed, so a dry run needs none

Outputs:

- `image_digest` - the sha256 digest of the pushed image index. Empty when nothing was pushed
- `image_ref` - `<image>:<primary tag>`, the image name lowered. Empty when nothing was pushed
- `tags` - every tag of the run, comma-separated, the primary tag first
- `pushed` - `true` when this run pushed the image, else `false`

### Release branches and tags

A push to `release/1.2.3` publishes a release candidate, and the merge of
that branch publishes `1.2.3`. The version comes from the branch name on the
release branch and from `auto-tag.yml` on the default branch, so no step
reads a file:

```yaml
name: Image
on:
  push:
    branches: [ main, "release/*" ]

jobs:
  # release/1.2.3 -> 1.2.3-rc.<run number> and sha-<commit>
  candidate:
    if: ${{ startsWith(github.ref, 'refs/heads/release/') }}
    permissions:
      contents: read
      packages: write
    uses: nikolareljin/ci-helpers/.github/workflows/docker-hub-publish.yml@production
    with:
      image_name: myorg/app
      registry_username: ${{ vars.DOCKERHUB_USERNAME }}
      tag_suffix: -rc.${{ github.run_number }}
      tag_sha: true
    secrets:
      registry_token: ${{ secrets.DOCKERHUB_TOKEN }}

  # main: tag the merged release/1.2.3, then publish 1.2.3 and latest
  tag:
    if: ${{ github.ref == 'refs/heads/main' }}
    permissions:
      contents: write
      pull-requests: read
    uses: nikolareljin/ci-helpers/.github/workflows/auto-tag.yml@production

  release:
    needs: tag
    if: ${{ needs.tag.outputs.version != '' }}
    permissions:
      contents: read
      packages: write
    uses: nikolareljin/ci-helpers/.github/workflows/docker-hub-publish.yml@production
    with:
      image_name: myorg/app
      registry_username: ${{ vars.DOCKERHUB_USERNAME }}
      tag: ${{ needs.tag.outputs.version }}
      push_latest: ${{ needs.tag.outputs.is_prerelease != 'true' }}
    secrets:
      registry_token: ${{ secrets.DOCKERHUB_TOKEN }}
```

`release` takes the version from `auto-tag.yml` and not from a `push: tags:`
trigger: a tag pushed with the default `GITHUB_TOKEN` starts no workflow. A
repository that pushes its tags another way can run the workflow on `push:
tags:` with `tag` empty; `1.2.3` and `v1.2.3` both give `1.2.3`.

Example (build and scan on every pull request, push on `main` only):

```yaml
name: Image
on:
  push:
    branches: [ main ]
  pull_request:

jobs:
  image:
    permissions:
      contents: read
      packages: write
    uses: nikolareljin/ci-helpers/.github/workflows/docker-hub-publish.yml@production
    with:
      image_name: myorg/app
      registry_username: ${{ vars.DOCKERHUB_USERNAME }}
      tag: edge
      tag_sha: true
      publish_ref_pattern: refs/heads/main
      scan_severity: CRITICAL,HIGH,MEDIUM
    secrets:
      registry_token: ${{ secrets.DOCKERHUB_TOKEN }}
```

What no test here reaches is Docker Hub itself: a login with a real access
token and a push to `docker.io`. The login and the push are driven against a
registry on `127.0.0.1`, and the scan against the pinned Trivy.

## artifactory-docker-publish.yml

Workflow: `.github/workflows/artifactory-docker-publish.yml`

Purpose: build a multi-architecture image, scan it, and push it to a Docker
repository in JFrog Artifactory only when the scan passes. The same single
job as [`docker-hub-publish.yml`](#docker-hub-publishyml), with the registry
taken from the inputs: the jobs, the scan, the tags, the secret, the outputs
and the permissions are the ones described there, so a repository moves
between the two by changing `uses:` and these inputs.

The image is `<registry>/<repository>/<image_name>`, or
`<registry>/<image_name>` with `repository` empty, for an Artifactory that
names the repository in the host. No URL, repository or credential layout is
assumed. [`artifactory-publish.yml`](#artifactory-publishyml) uploads files
through the REST API; this workflow pushes an image through the Docker
registry API.

Inputs of its own:

- `registry` (string, required) - the Docker registry host of the Artifactory instance, with a port when it has one and no scheme: `example.jfrog.io`
- `repository` (string, default `""`) - the Docker repository key and any folder under it, such as `docker-local` or `docker-local/team`. Empty when the host already names the repository
- `image_name` (string, required) - the image name under the repository, with no tag: `app` or `team/app`. Lowered before the push

Inputs shared with `docker-hub-publish.yml`, same types, defaults and
meaning: `tag`, `tag_suffix`, `push_latest`, `tag_sha`, `tag_branch`,
`extra_tags`, `publish_ref_pattern`, `push_on_pull_request`, `dry_run`, `dockerfile`, `context`,
`build_args`, `platforms`, `registry_username`, `scan_severity`,
`fail_on_scan_findings`, `fetch_depth`, `runner`, `push_runner`.

Secret. Pass it by name, never with `secrets: inherit`:

- `registry_token` - an Artifactory access token, identity token or password for `registry_username`, with deploy permission on the repository. Not read when nothing is pushed

Outputs: `image_digest`, `image_ref`, `tags` and `pushed`, as
`docker-hub-publish.yml` reports them.

Example (release candidates from `release/X.Y.Z`, with the branch as a tag):

```yaml
name: Image
on:
  push:
    branches: [ "release/*" ]
  workflow_dispatch:

jobs:
  image:
    permissions:
      contents: read
      packages: write
    uses: nikolareljin/ci-helpers/.github/workflows/artifactory-docker-publish.yml@production
    with:
      registry: example.jfrog.io
      repository: docker-local
      image_name: team/app
      registry_username: ${{ vars.ARTIFACTORY_USER }}
      tag_suffix: -rc.${{ github.run_number }}
      tag_branch: true
      fail_on_scan_findings: true
    secrets:
      registry_token: ${{ secrets.ARTIFACTORY_TOKEN }}
```

What no test here reaches is an Artifactory instance: a login with a real
token, a push to its Docker registry API, and a repository path with more
than one folder.

## manifest-version.yml

Workflow: `.github/workflows/manifest-version.yml`

Purpose: Extract the project version from a manifest file, create a lightweight
git tag, and optionally dispatch downstream release workflows. Supports six
manifest types out of the box.

Inputs:

| Input | Default | Description |
|-------|---------|-------------|
| `manifest_type` | `package_json` | `package_json`, `cargo`, `pubspec`, `pyproject`, `version_file`, `custom` |
| `manifest_path` | auto | Path to manifest; each type has a sensible default |
| `version_command` | `""` | Shell command that prints the version (used with `custom`) |
| `dispatch_workflows` | `""` | Comma-separated workflow filenames to dispatch after tagging |
| `dispatch_inputs_json` | `{}` | Extra JSON inputs passed to each dispatched workflow |
| `publish_latest` | `true` | Forwarded as `publish_latest` to dispatched workflows |
| `tag_prefix` | `""` | Prefix prepended to the version when creating the tag (e.g. `v`) |
| `skip_if_tagged` | `true` | Skip tagging when the tag already exists |
| `runner` | `ubuntu-latest` | Runner for the `version` job |
| `tag_runner` | `ubuntu-latest` | Runner for the `tag-and-dispatch` job, which holds the write token; not `runner`, since a reused self-hosted machine can carry state left by `version_command` |
| `fetch_depth` | `0` | |

Two jobs. `version` reads the version (and runs `version_command`) with `contents: read`. `tag-and-dispatch` checks the version is `X.Y.Z` again, then tags and dispatches; it runs nothing from the caller's tree.

Outputs:
- `version` — extracted version string (no prefix)
- `tag` — git tag that was created
- `skipped` — `true` when the tag already existed and `skip_if_tagged` was set

Supported manifest types:

| Type | Default path | Extraction method |
|------|-------------|-------------------|
| `package_json` | `package.json` | `node` + `fs.readFileSync` + `JSON.parse` (path passed via env var, not interpolated) |
| `cargo` | `Cargo.toml` | `awk` scoped to `[package]` section (avoids matching dependency versions) |
| `pubspec` | `pubspec.yaml` | `grep '^version:'`, strips `+build` suffix |
| `pyproject` | `pyproject.toml` | Python regex scoped to `[project]` or `[tool.poetry]` section |
| `version_file` | `VERSION` | entire file content, whitespace stripped |
| `custom` | — | runs `version_command` and captures stdout |

Example (tag from `package.json`, then dispatch a publish workflow):

```yaml
jobs:
  version:
    uses: nikolareljin/ci-helpers/.github/workflows/manifest-version.yml@production
    with:
      manifest_type: package_json
      tag_prefix: "v"
      dispatch_workflows: "publish.yml"
      dispatch_inputs_json: '{"env":"prod"}'
```

Example (Cargo project, skip if already tagged):

```yaml
jobs:
  version:
    uses: nikolareljin/ci-helpers/.github/workflows/manifest-version.yml@production
    with:
      manifest_type: cargo
      skip_if_tagged: true
```

## release-rc-pr.yml (reusable)

Workflow: `.github/workflows/release-rc-pr.yml`

Purpose: Open a PR from a release branch to the default branch. Can be used
as a reusable `workflow_call` workflow — add a 10-line wrapper in your repo
and get automatic release PRs on every `release/*` push.

See [RELEASE_RC_PR.md](RELEASE_RC_PR.md) for the full setup guide, including
required repository settings, `GH_PAT` secret instructions, and the historical
failure analysis.

Inputs (workflow_call):

| Input | Default | Description |
|-------|---------|-------------|
| `base_branch` | `main` | Branch the PR targets. Any value other than `main` is used as given; `main` (also the default, so indistinguishable from not passing it) uses the repository's default branch from the event payload. |
| `soft_fail` | `false` | When `true`, a known permission `403` (Actions may not open PRs, the token lacks `pull-requests: write`, PRs disabled) warns and the job passes. By default it fails the job. ci-helpers' own run on `create` (no inputs) warns, since its release script opens the PR. |

The caller may trigger it from `create` (filtered to `release/*` branches) or from any other event such as `push` to `release/*`; a ref that is not `release/[v]X.Y.Z[-rcN|-rc.N]` is skipped.

Secrets (workflow_call):

| Secret | Required | Description |
|--------|----------|-------------|
| `GH_PAT` | no | PAT with pull-request write access (classic: `repo` scope; fine-grained: Pull requests Read+write); falls back to `github.token` |

Example (caller repo):

```yaml
# .github/workflows/release-pr.yml
name: Open release PR
on:
  create:
jobs:
  open-pr:
    if: ${{ github.event.ref_type == 'branch' && startsWith(github.event.ref, 'release/') }}
    uses: nikolareljin/ci-helpers/.github/workflows/release-rc-pr.yml@production
    secrets: inherit
```

## dependabot-automerge.yml

Workflow: `.github/workflows/dependabot-automerge.yml`

Purpose: Approve a Dependabot pull request and turn on auto-merge when every
update in it is a semver patch. The merge waits for the checks that branch
protection requires; this workflow does not run them.

Inputs:

- `allow_minor` (boolean, default `false`) - also auto-merge a semver-minor update. A grouped pull request is merged only when every update in it is a patch, whatever this says. A major update is never merged.
- `merge_method` (string, default `squash`) - `merge`, `squash` or `rebase`; any other value fails the job

The job runs only when the event is `pull_request`, the pull request's author
is `dependabot[bot]` and the head branch is in the same repository. It checks
out nothing from the pull request and runs none of its code; the only checkout
is this library's outbound guard, at the workflow's commit. It refuses unless
`github.actor` is `dependabot[bot]`, then reads the pull request's commits
through the API and refuses unless there is exactly one, it is the head,
Dependabot authored it, `web-flow` committed it, its signature is verified,
and the `update-type` of every entry in its `updated-dependencies` block is
allowed. The block is read by a strict line grammar, not a YAML parser: one
block between `---` and `...`, known keys only, each entry with
`dependency-name`, `dependency-type` and `update-type`, no duplicate keys,
and a message under 64 KiB. Anything else is refused. `allow_minor` must
reach the step as `true` or `false`. Before approving it reads the head again
and stops if it moved; the approval is posted with `commit_id` set to the
checked commit, and `gh pr merge --auto --match-head-commit <sha>` means a
later push to the branch is not merged.

Repository settings this needs:

- Allow auto-merge (Settings, General).
- Allow GitHub Actions to create and approve pull requests (Settings, Actions, General), or the approval is refused.
- Branch protection or a ruleset on the base branch with the required checks. Without one, auto-merge merges at once.

A workflow Dependabot triggers on `pull_request` gets a read-only
`GITHUB_TOKEN` and only Dependabot secrets. The job asks for `contents: write`
and `pull-requests: write`, which raises the token for that job, and the
caller's job must grant the same two scopes. If the base branch uses a merge
queue, `GITHUB_TOKEN` cannot add the pull request to it.

Example:

```yaml
name: dependabot-automerge
on:
  pull_request:
permissions:
  contents: read
jobs:
  automerge:
    permissions:
      contents: write
      pull-requests: write
    uses: nikolareljin/ci-helpers/.github/workflows/dependabot-automerge.yml@production
```

## Pinning versions

You should pin to a tag or commit SHA:

```yaml
uses: nikolareljin/ci-helpers/.github/workflows/ci.yml@production
```

Using a commit SHA is safest for reproducibility:

```yaml
uses: nikolareljin/ci-helpers/.github/workflows/ci.yml@production
```

## Working directory

If your repository is a monorepo, set `working_directory` so commands run in the
package folder:

```yaml
with:
  working_directory: "apps/web"
  node_version: "22"
  test_command: "yarn test"
```
