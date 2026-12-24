## Unreleased

### Changed

- **script-helpers 0.68.1 -> 0.68.2** (`6117493`): `vendor/script-helpers` and the 20 workflow `ref:` pins. The `gh` wrapper the publication guard installs in the writer jobs (`scripts/guard_gh.py`) now checks text in `pr merge --body`, `pr close --comment`, `workflow run -f` and `label create --description`, and refuses an alias, an extension or a subcommand it does not list; 0.68.1 ran those unchecked. gh reads a private copy of each checked file, under the same name. `check_scan_output.py` also reads UTF-16 without a byte order mark and NUL-padded data, and report content after other text on its line. No workflow changes: the `gh` forms the jobs and `scripts/github_release.sh` use still run. Test: `tests/publication_guard_test.sh` runs the installed wrapper on six refused forms (five fail on 0.68.1) and on 21 forms the jobs use.
- **`scripts/check_scan_publication.py`**: a job with any `write` permission is a writer and fails without the publication guard, not only one with `contents: write` or a `git push`. The permissions are the job's, else the workflow's; `write-all`, a level that is neither `read` nor `none`, and no `permissions` block at either level all count. Only `id-token` is excepted (`NOT_PUBLISHING`). A job is also a writer, whatever its permissions, with a token that is not its own (`GH_TOKEN` or `token:` set to anything but `github.token` or `secrets.GITHUB_TOKEN`, `create-github-app-token`), a publishing command (`gh pr|issue|release|gist create|edit|comment|upload|review|merge`, a `gh api` write, `wingetcreate submit`), or a secret in `env:` beside `--token`, a token variable, `gh auth` or the API host in a `run:`. `docs/SECURITY.md` (Library Isolation) lists every name.
- **Thirteen more jobs install the publication guard** as their first three steps: `approval-gate.yml` `check`, `auto-tag-release.yml` `dispatch`, `codeql-scan.yml` `analyze`, `dependency-audit-sarif.yml` `audit`, `docker-multiarch.yml` `push`, `pages-deploy.yml` and `pnpm-pages.yml` `deploy`, `release-rc-pr.yml` `open_pr`, `security-weekly.yml` `trivy-fs` and `issue-on-failure`, `sign-release.yml` `attest`, `trivy-scan.yml` `scan` and `winget-submit.yml` `submit`. They check out `scripts/` and `vendor/script-helpers` of this library, install the pinned gitleaks, and need `gh`, `git` and `python3` on the runner, as the other writer jobs do: a self-hosted runner without `gh` fails at the guard step.
- **The publication guard runs from the read-only library copy.** The 21 writer jobs (in `auto-tag.yml`, `create-github-release.yml`, `deb-build.yml`, `dependabot-automerge.yml`, `docs-refresh.yml`, `fpc-release.yml`, `go-release.yml`, `homebrew-package.yml`, `homebrew-tap-publish.yml`, `manifest-version.yml`, `production-branch.yml`, `release-build.yml`, `release-upload.yml`, `rust-release-tarballs.yml`, `rust-release.yml`, `tauri-release.yml`, `update-production.yml`, `wp-pot.yml`, `wp-release-zip.yml` and the self-test) no longer use the `publication-guard` action from the `.ci-helpers-security` checkout. They check out `scripts/` and `vendor/script-helpers` there, isolate it with `scripts/lib_isolate.sh .ci-helpers-security --vendor` (new flag: the copy and its hash cover `vendor/script-helpers`), and a library step runs the new `scripts/publication_guard.sh` after the `LIB_HASH` check. The hooks, the `gh` wrapper and the `GITHUB_ENV` entries are the same. One difference: the installer starts in the clean environment, so a `GIT_CONFIG_COUNT` set in a self-hosted runner's own environment is not added to (the hooks are config entry 0), and proxy variables set there do not reach the pinned gitleaks download. The `publication-guard` action stays for workflows that use it directly.
- **`scripts/check_lib_isolation.py`**: fails a `uses: ./.ci-helpers-*/.github/actions/publication-guard` step, a `publication_guard.sh` run outside a library step or from a copy isolated without `--vendor`, any step before the guard other than library checkouts and isolate steps, and a file under `$run_lib/vendor/` read before the hash check. The guard step cannot be skipped or fail open: its `run:` is fixed text, it sets only `name`, `id`, `shell`, `env` and `run` (no `if:`, no `continue-on-error`), its `env:` holds only `LIB`, `LIB_HASH` and the blanks, and a job or workflow `env:` that sets `GITLEAKS_BIN`, `RUNNER_TEMP`, `GITHUB_ENV` or another name the guard reads from the runner fails. In every library step the hash check is a line of its own that exits 1 (a commented one, or one with `|| true`, fails), and `"$run_lib"/...` counts as a read. `scripts/check_scan_publication.py` counts the library step as a writer job's guard, and counts no guard step (library step or action) that has an `if:` or `continue-on-error`. The self-test runs the library step and the `publication-guard` action on Linux, macOS and Windows (`tests/publication_guard_installed_probe.sh`). `scripts/lib_isolate.sh` and `scripts/publication_guard.sh` print their usage with `--help`.

## 2026-12-15 — v1.5.0

### Added

- **`docker-hub-publish.yml`** and **`artifactory-docker-publish.yml`**: build a multi-architecture image, scan it, and push it to Docker Hub or to an Artifactory Docker repository only when the scan passes (https://github.com/nikolareljin/ci-helpers/issues/14, https://github.com/nikolareljin/ci-helpers/issues/13). Each is one job that calls `docker-multiarch.yml` with `scan_before_push: true` and `scan_after_build: false`, and both take the same inputs, secret (`registry_token`) and outputs (`image_digest`, `image_ref`, `tags`, `pushed`); the Artifactory one adds `registry` and `repository`. `fail_on_scan_findings` defaults to `true` there, and `push_on_pull_request` to `false`: a `pull_request` or `pull_request_target` run builds and scans and pushes nothing. No trigger is built in: the caller's `on:` picks the refs.
- **`docker-multiarch.yml`** `scan_before_push` (default `false`): the `build` job, which holds no registry token, scans every platform image of the OCI layout with the pinned Trivy (`scripts/docker_scan_oci.sh`, vulnerabilities only, offline) before the layout is uploaded. Trivy reads only the first image of a layout, so each platform is scanned on its own. A finding with `fail_on_scan_findings`, a Trivy error or a layout with no platform image, or with an `unknown/unknown` manifest that is not a buildx attestation (in-toto layers only, referring to an image of the same index), or with a manifest whose body is not the type its descriptor names, fails `build`, and `push` does not start. New tag inputs, all off by default: `tag_suffix`, `extra_tags`, `tag_sha`, `tag_branch`; `tag` may be empty on a `release/X.Y.Z` branch or an `X.Y.Z` or `vX.Y.Z` tag ref, where the version is read from the ref (`scripts/docker_publish_plan.sh`). `dry_run`, `publish_ref_pattern` and `push_on_pull_request: false` (on a pull request) build and scan without a login or a push. New outputs `tags` and `pushed`; `image_ref` is empty when nothing was pushed. A caller that passes none of these gets the same tags and the same scan after the push.
- **`coverage-upload.yml`**: uploads coverage reports to Codecov with the Codecov CLI, with no third-party action (https://github.com/nikolareljin/ci-helpers/issues/28). The reports come from an artifact a test job of the same run uploaded (`artifact_name`); `files` and `flags` are checked as text and each reaches the CLI as one argument. The CLI is pinned in `toolchain-pins.env` (`CODECOV_CLI_VERSION` 11.3.2, a sha256 for Linux x86_64 and for macOS; Linux arm64 has no signed checksum from Codecov and is refused before a download) and `scripts/install_codecov.sh` refuses a download with another digest before it is executable. The token is the secret `codecov_token`, read by one step as `CODECOV_TOKEN` in the environment, never an argument; with none (a pull request from a fork) the `gate` job writes a notice and the run passes. `fail_on_error` defaults to `false`; `dry_run` checks everything and contacts nothing. The language presets are unchanged.
- **`node-coverage.yml`**, **`react-coverage.yml`**, **`python-coverage.yml`**, **`go-coverage.yml`**, **`rust-coverage.yml`**, **`java-coverage.yml`** and **`csharp-coverage.yml`**: each is the language preset of the same name with the coverage reports named by `coverage_files` sent to Codecov through `coverage-upload.yml` (https://github.com/nikolareljin/ci-helpers/issues/28). The inputs are the plain preset's, with its defaults, plus `coverage_files` (required), the optional secret `codecov_token` and the output `coverage_uploaded`. The `ci` job runs the commands in the new **`ci-coverage.yml`**, the `ci.yml` command steps with every dependency cache off, because the job that follows holds the token; the check is named `ci / ci`, as with the plain preset, and `cache` is accepted and not read. `scripts/coverage_stage.sh` checks `coverage_files` as text before the first command and each report on disk after the last: a missing or empty report, a symlink, a path through one and a file outside `working_directory` fail the job, and only the named files leave it, through the publication check, as a one-day artifact. The `coverage` job then calls `coverage-upload.yml` with `codecov_token`, which never reaches the job that runs the commands; with no token (a pull request from a fork) it writes a notice and passes. `go-coverage.yml` refuses `modules`. `node.yml`, `react.yml`, `python.yml`, `go.yml`, `rust.yml`, `java.yml` and `csharp.yml` have no coverage input and no coverage job, so a caller of one loads neither `ci-coverage.yml` nor `coverage-upload.yml`.
- **`docs-refresh.yml`**: regenerates a repository's documentation with docforge after a merge and publishes it (https://github.com/nikolareljin/ci-helpers/issues/15). `update_mode` is `pr` (default: a commit on `pr_branch` and a pull request) or `commit` (a push to the branch); `target_repository` with the `target_token` secret publishes to another repository; `source_dirs` and `output_dirs` take one documentation root per line, `include` and `exclude` choose which generated files are published, and `commit_user_name`, `commit_user_email`, `commit_message`, `pr_title` and `pr_body` set the commit and the pull request. Nothing is committed or pushed when the generated files equal the branch. docforge is fetched at the commit pinned in `toolchain-pins.env` (release 0.1.0) and its Python packages are installed by sha256 (`scripts/install_docforge.sh`, `scripts/docforge/requirements.txt`); `docforge_ref` takes a full 40-digit commit id and refuses a tag or a branch. The `generate` job holds `contents: read` and the `docforge_api_key` secret in one step, and docforge starts with that key and no GitHub token; the `publish` job holds the write token and runs no docforge code. Before docforge starts, the config may send the key only to the named provider's own host (`allow_custom_endpoint: true` lifts this), a `prompts` path outside the checkout, a directory symlink and a symlink out of the source directory are refused (`scripts/docforge/check_source.py`). Only `push`, `workflow_dispatch` and `schedule` runs are accepted, and a push of the workflow's own documentation commit is skipped. `scripts/check_no_hardcoded_repos.sh` allows the docforge repository to be named. `assert-ran` in the three self-test workflows now waits on every job, checked by `tests/self_test_assert_ran_test.py`.
- **`tests/workflow_object_size_test.py`**, run by `workflow-yaml-check.yml`: GitHub loads every reusable workflow a workflow file calls before the first job starts, a copy per call, skipped jobs included, and a file that loads too much ends in `startup_failure` with no job ("Maximum object size exceeded"). The test fails when a workflow that starts a run loads more than its budget, and when `node.yml`, `react.yml`, `python.yml`, `go.yml`, `rust.yml`, `java.yml`, `csharp.yml` or `matrix-ci.yml` loads more than 10% over its ceiling, the size it has in 1.4.0. Four `matrix-ci.yml` legs are in the new `self-test-matrix.yml`. `docs/workflows.md` gives the limit for `matrix-ci.yml` callers.

### Fixed

- **`docs-refresh.yml`**: three hardening fixes before docforge gets the provider key. `scripts/docforge/check_source.py` resolves the config once (the `config` input in the source directory, else the first of docforge's four names there) to its real path inside the checkout, reads that file and prints the path, and `scripts/docs_refresh.sh` passes it to docforge as an absolute `--config`: the file checked and the file docforge reads cannot differ, and a `.docforge.yml` elsewhere in the checkout is not read. The check now fails closed: only the keys docforge 0.1.0 reads are allowed (`project`, `ai`, `context`, `output`, `prompts`, `notebooklm_upload` and their known keys); any other key, a value of another type, a `context.sections` entry that is not one of docforge's section names, `notebooklm_upload.enabled` other than `false` and an `output.dir` that is absolute or has `..` are refused, with `allow_custom_endpoint: true` as well, and a key or value is printed on one line of printable ASCII. A config with a key docforge ignores (a typo, `ai.api_key`) now fails the `generate` job. `scripts/install_docforge.sh` fetches the tags and the default branch of the docforge repository and refuses a commit that is in the history of none of them: a host that serves a fork's commits by id no longer hands one over for `docforge_ref`, and the message names the check that runs. `tests/docs_refresh_verdicts.sh`, `tests/docs_refresh_real_docforge.sh`.

## 2026-12-15 — v1.4.0

### Added

- **`matrix-ci.yml`**: runs `node.yml`, `python.yml`, `go.yml` or `java.yml` once per version as parallel matrix legs (https://github.com/nikolareljin/ci-helpers/issues/25). `language` picks the preset; `versions` is a JSON array, each entry 1 to 3 dot-separated numbers checked under `LC_ALL=C`, at most 16, no duplicates; empty runs the non-EOL versions in `toolchain-pins.env` (`MATRIX_*_VERSIONS`: Node 22, 24, 26; Python 3.11 to 3.15; Go 1.26, 1.27; Java 17, 21, 25), copied into the resolve step, with `tests/matrix_ci_test.py` failing when a copy differs. `fail_fast` defaults to `false`. No checkout in the resolve job. A `concurrency_key` is suffixed with the version per leg. Empty command inputs keep the preset defaults; `run_audit`, `e2e_command`, `docker_command` and Go's `modules` are not forwarded. `tests/matrix_ci_test.py` runs the resolve step as written and fails when a leg drops a forwarded input or a language job has no self-test leg; self-test (compiled) legs run Go 1.26 and 1.27, Go 1.27 with a caller `test_command`, Node 24 and 26 with `fail_fast: true`, Python 3.13 and 3.15, and Java 17 and 25.
- **`notify.yml`**: post a run's status to a Slack incoming webhook or a generic JSON webhook (https://github.com/nikolareljin/ci-helpers/issues/26). Inputs `status` (`success`, `failure`, `cancelled`), `message`, `channel` and `format` (`slack` or `generic`); the URL is the secret `webhook_url`, and with none the `gate` job writes a notice and the run passes. `notify` (`contents: read`) checks out nothing of the caller's and runs `scripts/notify_webhook.py` (Python standard library) from the isolated library copy: the body built with `json.dumps`, Slack's `&`, `<` and `>` escaped, `hooks.slack.com` only for Slack and an https ASCII host with public addresses only for generic (loopback, private, link-local such as `169.254.169.254`, reserved and multicast refused in any spelling; the request goes to the checked address), TLS verified, no redirect, body and answer capped, only a 429 retried, the URL blanked in every message. `scripts/check_scan_egress.py` refuses a scan workflow that calls `notify.yml`. `tests/notify_webhook_verdicts.sh` runs the steps as written against a stand-in webhook on 127.0.0.1; two self-test (engine) legs. `scripts/check_lib_isolation.py` now also refuses a `secrets.*` or `github.token` value handed to any command as an argument (`python3 x.py "$WEBHOOK_URL"`), in the run line or the library heredoc; builtins, assignments, env prefixes, stdin and data heredocs stay allowed.
- **`changed-paths` action**: reports whether a push or pull request changed files matching globs, for monorepo job filtering (https://github.com/nikolareljin/ci-helpers/issues/27). Outputs `changed`, `changed_files` (one per line, written to `GITHUB_OUTPUT` with a random delimiter), `changed_files_json`, `all_changed` and `base`. `scripts/changed_paths.py` (Python standard library) runs `git diff --name-only -z --no-renames` from the merge-base of the base and HEAD; the base defaults to the pull request or merge group base sha, a push's `before`, or the default branch. A missing base is fetched, and a shallow clone deepened, `fetch_depth` commits at a time (default 50). Globs: `*`, `?`, `[...]`, `**` as a whole segment, a trailing `/`, and `!` with the last match deciding, under `LC_ALL=C`. A first push, a base that cannot be fetched, or a force push with no common history makes every file count as changed, never none. So do `pull_request_target` when HEAD does not contain the pull request head, and a `schedule` or `workflow_dispatch` run on the default branch tip. A submodule pointer change is reported whatever its `ignore` setting, and git runs with an allowlisted environment: no caller `GIT_*` variable, an empty `HOME` and `XDG_CONFIG_HOME`, no system or global config, no replace refs and no hooks. Only the repository's own config (where `actions/checkout` keeps its auth header) applies. No third-party action. `tests/changed_paths_test.py` builds repositories in a temp dir; one self-test (engine) leg.
- **`artifactory-publish.yml`** `build_info` (default `false`): once every file is uploaded and read back, the same step PUTs a JFrog build-info to `/api/build` with `build_name` (default the repository name), `build_number` (default `<run_number>.<run_attempt>`), the run URL and each file with its sha256 and sha1 (https://github.com/nikolareljin/ci-helpers/issues/465). It is sent once: a 5xx, a redirect, a lost answer or a 200 that is not a JSON object prints `unsure=build-info` and fails the run with `published: true` and the new `build_info` output `false`. A bad name, number or run URL is refused before anything is sent, in a dry run too.
- **`dependency-audit.yml`**: runs the auditors a project's lockfiles call for (npm, pnpm, pip-audit, cargo-audit, `composer audit`, bundle-audit) with one `severity` threshold for all of them (default `high`) (https://github.com/nikolareljin/ci-helpers/issues/478). Severity is read from each auditor's JSON; cargo-audit's CVSS v3 vector is scored; pip-audit reports none, so its findings are `unknown` and fail unless `fail_on_unknown: false`; so is a requirement pip-audit skips (a URL, a package not on PyPI), and any `requirements.txt` line but a versioned requirement with optional markers and `--hash` (an option such as `-r` or `--index-url`, a URL, a path) fails the job, as does a `requirements.txt` that is not UTF-8. A `severity` other than `low`, `moderate`, `medium`, `high` or `critical` fails the job. `auto` with no lockfile, a named auditor without its lockfile, and an auditor that does not run fail the job. No project code runs: each auditor reads copies of the lockfiles outside the workspace, pip-audit reads a pinned `requirements.txt` with `--no-deps --disable-pip`, composer runs with `--no-plugins --no-scripts`, `cargo install` gets its own `CARGO_HOME`, pnpm ignores the pnpmfile and `pnpm-workspace.yaml` and uses registry.npmjs.org, and each auditor's environment is an allowlist with no `GITHUB_*` variable or token. The job asks for `contents: read` only. bundle-audit and thor are pinned in `toolchain-pins.env` by version and gem sha256 (`BUNDLER_AUDIT_VERSION`, `THOR_VERSION`), and pnpm by version and sha512 (`PNPM_VERSION`, `PNPM_SHA512`), with a fresh `COREPACK_HOME` so the project's `packageManager` picks nothing. `scripts/dependency_audit.py`; `tests/dependency_audit_test.py`; self-test legs on a clean fixture with every lockfile and on the pinned-advisory fixtures.
- **`dependency-audit-sarif.yml`**: the same audit, with one SARIF report of the findings that fail the job sent to code scanning from the same job. It declares `security-events: write`, so it is its own workflow and `dependency-audit.yml` callers grant `contents: read` only. The report is written under `RUNNER_TEMP` and uploaded only when the script reports it wrote it in this run, so a committed `dependency-audit.sarif` is never sent; it is never a workflow artifact, which the publication check refuses for scanner output.
- **`tag_prefix`** on `vscode-publish.yml`, `distribute-amazon-appstore.yml`, `distribute-facebook-instant-games.yml` and `create-github-release.yml` (default `""`, so the tag stays `X.Y.Z`): `create_release` releases the tag `<tag_prefix><version>`, e.g. `v1.2.3` (https://github.com/nikolareljin/ci-helpers/issues/128). The prefix is up to 20 of `A-Z a-z 0-9 . _ -`, starts with a letter or digit and has no `..`; any other value fails the gate before anything is published. With `create_release`, the version after the prefix must be `X.Y.Z`, `X.Y.Z-rcN` or `X.Y.Z-rc.N`, the rule `create-github-release.yml` applies; it is checked before anything is published (the facebook gate checks `release_tag`, the amazon and vscode `pack` jobs check the versionName or version they read), not in the release job after the upload. `create-github-release.yml` checks that `release_tag` starts with the prefix and reads the CHANGELOG section and the pre-release flag from the version after it, so `ext-1.2.3` is not a pre-release. Only a bare or `v`-prefixed stable tag is marked Latest. Tests in `tests/vscode_publish_verdicts.sh`, `tests/amazon_appstore_verdicts.sh`, `tests/facebook_instant_games_verdicts.sh` and `tests/github_release_test.sh`.

### Fixed

- **`scripts/check_lib_isolation.py`**: the argument rule now counts what `read`, `mapfile` or `readarray` takes from a stdin that holds a secret as a copy (https://github.com/nikolareljin/ci-helpers/issues/486): the pipe it is on (`printf %s "$S" | while read -r l`), a process substitution (`mapfile -t a < <(printf %s "$S")`), or the pipe or redirection of the loop, `if`, `case`, `{ }` group or `( )` subshell around it (`done <<< "$S"`), also when that ends on a later line. An assignment prefix no longer hides a `read` or `printf -v` (`IFS=: read -r a b <<< "$S"`), and a case pattern's `)` no longer splits a group or a piped `case` that has the secret on stdin next to a command substitution. A pipe that ends one line feeds the next. A `read` with its own redirection, or on a pipe that holds no secret, is not counted, nor is the output of `T="$S" cmd`; a here-string written onto a word (`tool<<<"$S"`) is stdin, no longer an argument. A secret on the stdin of a loop or group now reaches a command substitution in its body over several lines, and one on a pipe that ends a line reaches the next line; a here-string no longer reaches the commands after it on its line (`tool <<< "$S"; cmd "$(date)"`), and `$((1+2))` is no longer read as a command substitution. The same holds for a secret on a process substitution (`cmd "$(cat)" < <(printf %s "$S")`) and for a call to a function whose body holds a substitution or calls such a function (`f <<< "$S"`, `X=1 f`, a `{` on the next line); a `< <(` may span lines, also after a quote or `$( )` that spans lines (a quoted or commented `<(` or `)` is text; each `$( )` and backtick has its own quotes, `$'...'` escapes `\'`, and `#` starts a comment where bash reads one: after a blank, `;`, `&`, `|`, `(`, `<`, `>` or the `)` of a subshell or `(( ))`, not after the `)` of `$( )` or `<( )`). A `<(` never closed is refused, and so is a quote, `$( )` or backtick left open at the end, except on a heredoc's opening line and, after a heredoc, on a line with no `<(`. A quoted or commented `<<EOF`, also in a quote over several lines, opens no heredoc, so the lines after it are checked. `tests/check_lib_isolation_test.sh`.
- **`distribute-facebook-instant-games.yml`**: the gate checks `app_id` and `graph_version` under `LC_ALL=C`, so under a locale such as `en_US.UTF-8` an Arabic-Indic digit no longer passes `[0-9]`. `tests/facebook_instant_games_verdicts.sh` runs the gate under `en_US.UTF-8`, and with the three other `tag_prefix` tests fails when that locale is missing, since the `LC_ALL=C` cases would then pass either way.
- **`publication-check` action**: locks glob 14.0.6 (was 14.0.3) and minimatch 11.0.13 (was 11.0.5), past the advisories fixed in glob 14.0.6 and minimatch 11.0.8. `scripts/check_toolchain_lockfiles.py` refuses a glob below 14.0.6 or a minimatch from 7.4.0 below 11.0.8 in that lockfile, prereleases and npm aliases included; an entry with no version (a linked package) exits 2, as does a malformed lockfile (`packages` or an entry not an object, a non-string name or version, nesting too deep to parse). `tests/toolchain_lockfiles_test.sh`.

## 2026-12-10 — v1.3.0

### Added

- **`run_audit`** on `node.yml`, `react.yml`, `python.yml`, `rust.yml` and `php.yml` (default `false`): runs the dependency audit of the matching `*-scan.yml` as an `audit` job with `contents: read`, so callers grant nothing new (https://github.com/nikolareljin/ci-helpers/issues/31). `rust-scan.yml` installs cargo-audit at `CARGO_AUDIT_VERSION` from `toolchain-pins.env` instead of the latest release; pip-audit runs at `PIP_AUDIT_VERSION` in `python.yml` and in `python-scan.yml`'s recommended `audit_command`. `docs/presets.md` maps severity thresholds, SARIF and Bundler to `trivy-scan.yml` as a sibling job. `tests/dependency_audit_opt_in_test.sh`; self-test legs for each preset with `run_audit` (web: node, python, php; compiled: rust) and for the Trivy sibling job.
- **`sign-release.yml`**: SLSA build provenance for release files (https://github.com/nikolareljin/ci-helpers/issues/32). `attest` (`contents: read`, `id-token: write`, `attestations: write`) downloads the files of one artifact or one release, computes their sha256 and runs `actions/attest-build-provenance` on them; the Sigstore bundle is uploaded for `release-upload.yml` to attach. `cosign` signs one image by digest, keyless, with cosign pinned by version and sha256 (`scripts/install_cosign.sh`). Callers add it as their own job, so callers of the release workflows grant nothing new. `go-release.yml` and `rust-release.yml` gain a `release_tag` output to feed it.
- **`approval-gate.yml`**: hold a run until a required reviewer of a GitHub Environment approves it (https://github.com/nikolareljin/ci-helpers/issues/30). `check` (no permissions) reads the Environment over the REST API and refuses an empty name, a missing Environment (GitHub would create it with no rules), one with no required reviewers and a failed read, unless `allow_unprotected`; a private repository passes `environment_read_token`; `approve` (no permissions) names the Environment and does nothing else. No timeout input: `timeout-minutes` applies after approval, and GitHub cancels a run waiting on approval after 30 days. `deploy.yml` takes `require_approval` (default `false`) and `environment`, and with it runs approval-gate.yml before `deploy`; no new permission is asked of callers. `docs/workflows.md` covers the Environment setup and the plan limits. `tests/approval_gate_verdicts.sh` runs the check step against a stand-in `gh`; three self-test (engine) legs: an unprotected Environment passes, a missing one is refused by the real API, and deploy.yml without approval runs for a `contents: read` caller.
- **`dependabot-automerge.yml`**: approve a Dependabot pull request and turn on auto-merge for semver-patch updates (https://github.com/nikolareljin/ci-helpers/issues/33). Runs on `pull_request` only when the actor and the author are `dependabot[bot]` and the head is in the same repository; checks out nothing from the pull request, only the library's outbound guard. Reads the head commit's `updated-dependencies` block through the API and refuses more than one commit, an unverified or non-Dependabot commit (author `dependabot[bot]`, committer `web-flow`), a metadata block that is not exactly Dependabot's shape, and any entry that is not a patch (`allow_minor` admits a single minor update; a grouped pull request must be all patches; major never). The approval is posted with `commit_id` of the checked head and the merge uses `gh pr merge --auto --match-head-commit`, so a later push is neither approved nor merged and branch protection decides when it merges. No third-party action. `tests/dependabot_automerge_decisions.py` runs the decision step as written; one self-test leg.
- **`distribute-amazon-appstore.yml`**: submit a new APK of an app already in the Amazon Appstore over the App Submission API (https://github.com/nikolareljin/ci-helpers/issues/130). `gate` (no permissions, no checkout) reads `amazon_client_id` and `amazon_client_secret` only as `secrets.<name> != ''`: neither is a notice and fails without `dry_run`, only one fails. `pack` (`contents: read`, no secret) runs `build_command` and `test_command` and records the APK at `apk_path` with its sha256 and the package, versionCode and versionName read from its binary AndroidManifest.xml. `publish` (`contents: read`, no checkout of the caller) checks the APK against that sha256, then `scripts/amazon_appstore.py` (Python standard library, api.amazon.com and developer.amazon.com only, TLS verified, no redirect, answer and file caps) takes a token, refuses an open edit, creates an edit (412, an app in review, is refused), refuses a versionCode not above the live one, replaces the APK with `If-Match` and, with `commit` (default `true`), commits the edit with `If-Match`, in the one step that reads the secrets. Only a 429 is retried; a write with no clear answer is not resent and is reported as `unsure=`; an edit the run created is deleted when the run refuses. `dry_run` skips that step. `create_release` runs `create-github-release.yml` for the tag `<versionName>` after a commit. `scripts/amazon_appstore.sh` (stage, plan, publish); `tests/amazon_appstore_verdicts.sh` runs the gate step as written and the scripts against a stand-in token service and App Submission API on 127.0.0.1; three self-test legs.
- **`distribute-facebook-instant-games.yml`**: upload a Facebook Instant Games bundle and, with `push_to_production`, push it live (https://github.com/nikolareljin/ci-helpers/issues/130). `gate` (no permissions) reads `fb_upload_token` and `fb_app_secret` only as `!= ''` and checks `app_id`, `graph_version` and `release_tag`. `pack` (`contents: read`, no secret) builds, zips `bundle_dir` reproducibly with `index.html` and `fbapp-config.json` at its root, and records the sha256. `publish` checks out nothing of the caller's, checks the digest, and `scripts/facebook_instant_games.py` opens an upload session on graph.facebook.com and sends the zip to rupload.facebook.com, in the namespace the token prefix names (`EAA` or `GG`, any other refused); the Push step, the only one with the app secret, polls the bundle list on api.facebook.com until the bundle is listed and pushes it once. Fixed hosts, TLS verified, no redirect, only a 429 retried, the upload and the push each sent once with `unsure=` on an unclear answer, no token in argv, a URL or a log. `create_release` runs `create-github-release.yml`. `tests/facebook_instant_games_verdicts.sh` runs the gate step as written and the scripts against a stand-in on 127.0.0.1; two self-test legs.
- **`docs/distribute.md`**: per app platform, whether a `distribute-*` workflow can publish from CI, with sources (https://github.com/nikolareljin/ci-helpers/issues/130). Amazon Appstore and Facebook Instant Games are buildable; Meta Quest is not (`ovr-platform-util` has no pinned, checksummed download); Unity belongs in build; LinkedIn has no API. Manual checklists for Meta Quest and LinkedIn.
- **`browser-extension-publish.yml`**: publish a browser extension to the Chrome Web Store, Firefox AMO and Edge Add-ons over their REST APIs (https://github.com/nikolareljin/ci-helpers/issues/128). `gate` (no permissions, no checkout) reads each secret only as `secrets.<name> != ''`: a store with none of its secrets is skipped with a notice, one with only some fails, and none at all without `dry_run` fails. `pack` (`contents: read`, no secret) runs `build_command` and `test_command`, zips `extension_dir` reproducibly and records the sha256 and the manifest.json version and gecko id. `chrome`, `firefox` and `edge` (`contents: read`, no Node, no chrome-webstore-upload-cli or web-ext) check out nothing of the caller's, check the zip against that sha256 and upload it in the one step that reads the store's secrets: Chrome Web Store API v2 with an OAuth refresh token, AMO API v5 with an HS256 JWT made by the standard library, Edge Add-ons API v1.1 with an API key. A version Chrome or AMO already has is refused; the Edge API has no call to read it. AMO signing is polled for up to 600 s and reported as pending after that. `scripts/browser_extension_publish.py` talks to the four store hosts only, verifies TLS, follows no redirect and caps answer and file size; only a 429 is retried, and a write with no clear answer is not sent again and reported as possibly taken. `scripts/browser_extension_publish.sh` (stage, plan, publish); `tests/browser_extension_publish_verdicts.sh` runs the gate step as written and the scripts against a stand-in of the four hosts on 127.0.0.1; three self-test (engine) legs.
- **`vscode-publish.yml`**: publish a VS Code extension to the Visual Studio Marketplace and Open VSX over their REST APIs (https://github.com/nikolareljin/ci-helpers/issues/128). `gate` (no permissions, no checkout) reads each token only as `secrets.<name> != ''` and decides which publish jobs run, since a job-level `if:` cannot read secrets: a registry with no token is skipped with a notice, and no token at all without `dry_run` fails. `pack` (`contents: read`, no secret) runs `build_command`, `test_command` and `package_command` (the caller's own vsce from its own lockfile, default `npx --no-install vsce package --out "$VSIX_OUT/"`) and records the .vsix's id, version and sha256, read from the file. `marketplace` and `openvsx` (`contents: read`, no Node, vsce or ovsx) check out nothing of the caller's, check the .vsix against that sha256, refuse a version the registry already has, and upload it in the one step that reads `vsce_pat` or `ovsx_pat`. `scripts/vscode_publish.py` (Python standard library) talks to marketplace.visualstudio.com or open-vsx.org only, verifies TLS, follows no redirect and caps answer and file size; only a 429 is retried, and an upload with no clear answer is not sent again and reported as possibly taken. `dry_run` skips the token steps. `create_release` runs `create-github-release.yml` for the tag `<version>` after a publish. `scripts/vscode_publish.sh` (stage, plan, publish); `tests/vscode_publish_verdicts.sh` runs the gate step as written and the scripts against a stand-in Marketplace and Open VSX on 127.0.0.1; three self-test (engine) legs.
- **`artifactory-publish.yml`**: upload built files to a JFrog Artifactory repository, with no JFrog CLI (https://github.com/nikolareljin/ci-helpers/issues/129). `pack` (`contents: read`, no secret) runs `build_command`, copies the files `source_pattern` matches and records a sha256 manifest; `publish` (`contents: read`) checks out nothing of the caller's, checks the files against the manifest and the settings, refuses a file that already exists at the target unless `allow_overwrite`, and uploads each file in the one step that reads `artifactory_token` or `artifactory_user` and `artifactory_password`. `scripts/artifactory_api.py` (Python standard library) talks to `artifactory_url` only (an ASCII host name or IPv4 address), verifies TLS, follows no redirect and caps answer and file size; each upload is a checksum deploy (`X-Checksum-Sha256`, `X-Checksum-Sha1`), with the bytes only when Artifactory lacks them, and is read back. Only a 429 is retried: an upload that gets no answer, a 5xx, a redirect or a non-JSON answer is sent once and reported as unsure, since the target may have changed. `dry_run` skips the secret step. Build-info is not published. `scripts/artifactory_publish.sh` (stage, plan, publish); `tests/artifactory_publish_verdicts.sh` runs it and the workflow's steps against a stand-in Artifactory on 127.0.0.1; three self-test (engine) legs.

### Fixed

- **API clients** (`amazon_appstore.py`, `vscode_publish.py`, `browser_extension_publish.py`, `facebook_instant_games.py`, `artifactory_api.py`, `netlify_api.py`, `aws_s3.py`, `azure_blob.py`, `gcp_run.py`, `railway_api.py`, `render_api.py`, `alicloud_oss.py`): error text blanks each credential longest first with each character other than A-Z, a-z, 0-9 matched raw, percent-encoded in either hex case, JSON-escaped (`\/`, `\"`, `\u002b`) or as `+` for a space, through one `blank()` that is the same text in all 12 clients. `vscode_publish.py` also blanks the base64 Basic pair, and `browser_extension_publish.py` the last 4 AMO JWTs it signed. A 401 that echoed `client_secret=S3cr%2Bt%2fVal%3Due` printed the secret. `tests/secret_forms_blanked_test.py` feeds each client's `clean()` such answers and checks the 12 `blank()` copies match.
- **API clients** (`azure_blob.py`, `alicloud_oss.py`, `aws_s3.py`, `netlify_api.py`, `gcp_run.py`, `railway_api.py`, `render_api.py`): an address must be an ASCII host name with a port of 1-65535, so a look-alike such as `api.netlif\uff59.com` (which http.client would IDNA-encode to another host) or `:0` is refused. JSON nested too deep to parse is not JSON in `aws_s3.py` (the OIDC token answer, which ended in `stopped on RecursionError`) and `netlify_api.py` (a traceback): a deep answer to the deploy create now reports `created=maybe`, and a deep read fails with an `::error::` line. `netlify_api.py` reads `Retry-After` and `X-RateLimit-Reset` as short ASCII numbers only: `\u00b2` or 5000 digits made `int()` raise. `resolve_scan_base.py` reads the commit count the same way. Verdict tests answer each client with a deep JSON or XML body on a write and a read.
- **`scripts/check_workflow_yaml.py`**: parses through `_load`, which builds the unique-key SafeLoader itself, instead of `yaml.load(..., Loader=...)`, so dropping the Loader argument in a later edit cannot make it an unsafe load. `tests/check_workflow_yaml_test.py` checks a repeated key, a Python tag and a second document are refused. Tests and fixtures are restructured so a scan of the whole repository does not report them: the `python-vuln` modules are stored as `app/*.py.in` and copied to `.py` by the bandit and CodeQL legs, the `wp-phpunit` bootstrap reads its library path from a constant, and test helpers pass arguments through a local array.

## 2026-12-09 — v1.2.0

### Added

- **`npm-publish.yml`**: publish an npm package (https://github.com/nikolareljin/ci-helpers/issues/129). `pack` (`contents: read`, no secret) runs `build_command` and `npm pack` and records the tarball's name, version and sha256; `publish` (`contents: read`, `id-token: write`) checks out nothing of the caller's, checks the tarball against that sha256 and the settings, refuses a version the registry already has, and runs `npm publish <tarball> --ignore-scripts` in the one step that reads the optional `npm_token` secret. Without `npm_token` it uses npm trusted publishing (npm 11.5.1 or later, so `node_version` defaults to `24`). `provenance` (default `true`), `dist_tag`, `access`, `registry_url`, `dry_run` (`npm publish --dry-run`, nothing published) and `environment`. A prerelease under `latest`, a version with build metadata, a `private` package and provenance off registry.npmjs.org are refused; after the publish the registry's integrity must match the tarball. `scripts/npm_publish.sh` (stage, plan, publish); `tests/npm_publish_verdicts.sh` runs it and the workflow's steps against a stand-in registry on 127.0.0.1; three self-test (engine) legs.
- **`ssh-deploy.yml`**: deploy a directory to any Linux host reachable by SSH (a VPS, a cloud VM, a machine of your own) with rsync. Two jobs: `build` (`contents: read`, no secret) sets up the named toolchains (`node_version`, `python_version`, `go_version`, `php_version`), runs `build_command` and packs `source_dir` without `sync_excludes` as one tarball with a sha256 manifest; `deploy` checks out nothing of the caller's, checks the tarball against the manifest, unpacks it with `scripts/safe_untar.py`, checks the settings, and runs `scripts/ssh_deploy.sh` in the one step that reads the secrets. The host key is pinned: ssh runs with `StrictHostKeyChecking=yes` against the `ssh_known_hosts` secret only, an empty value fails before any connection, no input turns the check off and no key is fetched at run time. The SSH key is a `0600` file in a private directory removed on exit, never an argument and never printed. Refused before anything is sent: a `remote_path` that is `/`, a top-level directory, a home directory (by name, and on the host the account's home or a directory above it, resolved), an SSH configuration directory, under `/boot`, `/dev`, `/proc`, `/sys` or `/run`, a shared system directory, relative, or with `.`, `..` or a control character; an empty payload; an absolute or `..` symlink. On a Linux `deploy_runner` with `apt-get`, a missing `ssh`, `ssh-keygen` or `rsync` is installed (`rsync openssh-client`, non-interactive) in a step before the one with the secrets; elsewhere it fails with its name. `dry_run` builds, packs and checks, skips the install step and the step with the secrets and makes no connection. Other inputs: `sync_delete` (default `false`; `sync_excludes` matches are kept on the host), `post_deploy_command` (run in `remote_path` as `sh -ec`, or `bash` with `post_deploy_shell`), `ssh_port`, `environment`, `deploy_runner`, `concurrency_key`. Outputs: `deployed`, `files`. Tests: `tests/ssh_deploy_verdicts.sh` drives the script and the workflow's steps against an `sshd` on 127.0.0.1; three self-test (engine) legs (a dry run on `tests/fixtures/ssh-deploy`, its outputs, the verdicts). Not exercised: a host on another machine. Closes https://github.com/nikolareljin/ci-helpers/issues/35
- **`fly-deploy.yml`**: deploy an app to Fly.io with `flyctl deploy --remote-only`. Two jobs: `build` (`contents: read`, no secret) sets up the named toolchains (`node_version`, `python_version`, `go_version`), runs `build_command` and packs `working_directory` without `payload_excludes` as one tarball with a sha256 manifest; `deploy` checks out nothing of the caller's, installs flyctl with `scripts/install_flyctl.sh` (the release in `FLYCTL_VERSION` of `toolchain-pins.env`, the archive checked against the sha256 pinned there; no action, no install script), checks the tarball against the manifest, unpacks it with `scripts/safe_untar.py`, checks the settings and that `flyctl version` reports the pin, and runs `scripts/fly_deploy.sh` in the one step that reads the secret. flyctl has no GitHub OIDC login, so the one secret is `fly_api_token` (a deploy token of the app); flyctl reads it from its environment, never from an argument, and runs with a private `HOME` removed on exit, its update check and metrics off. The image is built on Fly.io or is the prebuilt `image`; no Docker runs on the runner, and `--yes` is never passed. The config file is the caller's and flyctl reads it with the token, so it is checked twice: `build` records its sha256 before `build_command` and refuses to pack a config that differs, and `scripts/fly_config_check.py` parses it as TOML before flyctl starts and refuses, in any section, a `dockerfile`, `ignorefile`, `local_path` or relative `guest_path` that is absolute, holds `..` or leaves the app directory through a symlink (flyctl would upload a file of the runner's), any `machine_config` or `compose` (they name further files), any unknown key named like a path, and any key that is not ASCII letters, digits, `_` and `-`. The `deploy` job needs a `/usr/bin/python3` that is 3.11 or later. Refused before flyctl starts: an app directory without the `config` file, a `config` that is absolute, a symlink, not `.toml`, not valid TOML or holds `..`, an `app`, `image` or `strategy` that is not one plain argument, an absolute or `..` symlink in the payload, an empty token. `dry_run` builds, packs, installs flyctl and checks, skips the step with the secret and does not contact Fly.io. Other inputs: `app` (required), `environment`, `deploy_runner`, `concurrency_key`. Outputs: `deployed`, `files`. Tests: `tests/fly_deploy_verdicts.sh` drives both scripts and the workflow's steps with a stand-in flyctl; three self-test (engine) legs (a dry run on `tests/fixtures/fly-deploy` with the real pinned flyctl, its outputs, the verdicts). Not exercised: a deploy to Fly.io. First part of https://github.com/nikolareljin/ci-helpers/issues/36
- **`vercel-deploy.yml`**: deploy a project to Vercel with `vercel deploy --prebuilt`. Two jobs: `build` (`contents: read`, no secret) sets up the named toolchains (`node_version`, `python_version`, `go_version`), runs `build_command`, runs `vercel build` with the pinned CLI (`vercel_build`, default `true`; no token, so no settings and no environment variables are pulled from Vercel) and packs `working_directory` without `payload_excludes` (default `.git,node_modules`) as one tarball with a sha256 manifest, always with `.vercel/output` and every file a function maps with `filePathMap`; `deploy` checks out nothing of the caller's, installs the CLI with `scripts/install_vercel.sh`, checks the tarball against the manifest, unpacks it with `scripts/safe_untar.py`, checks the settings, the payload (`scripts/vercel_output_check.py`) and that `vercel --version` reports the pin, and runs `scripts/vercel_deploy.sh` in the one step that reads the secret. The CLI is the native binary of `VERCEL_CLI_VERSION` in `toolchain-pins.env` (68.6.0), the npm tarball `@vercel/vc-native-<os>-<arch>` checked against the sha256 pinned per platform; no `npm`, no `npx`, no Node, no action, and not the `vercel` launcher package, which downloads a binary. Vercel builds nothing, so the caller's code never runs with the token. The one secret is `vercel_token`; the CLI reads it from `VERCEL_TOKEN` in its environment, never from an argument. Observed with the pinned CLI against a stand-in API, and closed: it bundles and runs a `vercel.ts` it finds in the deploy directory (it always gets `--local-config`), it starts `git`, which runs what a repository's `core.fsmonitor` names (its `PATH` is one empty directory, and `.git` is never packed), and it uploads the content of a `filePathMap` or `bulkRedirectsPath` target behind a symlink that leaves the directory (no such link is packed or unpacked, and each named path must be relative with no `..`). It starts from an emptied environment with a private `HOME` and global config removed on exit, telemetry and update check off, nothing on stdin, and `--yes` is never passed. Refused before the CLI starts: no `.vercel/output/config.json` of version 3, a `.vercel/project.json` or `repo.json`, a config with `scope`, `projectId` or `orgId`, a `.git`, an `env` or `build.env` that is not an object of strings, a `vercel.ts` or `vercel.toml` with no compiled `.vercel/vercel.json`, a failed build, an output built for the other target, an absolute or `..` symlink, a `project_id` or `org_id` that is not letters, digits and `_`, an empty token. `dry_run` builds, packs, installs the CLI and checks, skips the step with the secret and does not contact Vercel. Other inputs: `project_id` and `org_id` (required), `production` (default `true`), `environment`, `runner`, `deploy_runner`, `concurrency_key`. Outputs: `deployed`, `files`, `url`. Tests: `tests/vercel_deploy_verdicts.sh` drives the scripts and the workflow's steps with a stand-in CLI; `tests/vercel_deploy_real_cli.sh` drives them with the real pinned CLI against `tests/vercel_api_stub.py`, with two controls; four self-test (engine) legs (a dry run on `tests/fixtures/vercel-deploy` with the real `vercel build`, its outputs, the verdicts, the real CLI against the stand-in). Not exercised: a deploy to Vercel, a framework build, a project with a Root Directory. Second part of https://github.com/nikolareljin/ci-helpers/issues/36
- **`netlify-deploy.yml`**: deploy a directory of built files to a Netlify site through the Netlify API, with no Netlify CLI. Two jobs: `build` (`contents: read`, no secret) sets up the named toolchains (`node_version`, `python_version`, `go_version`), runs `build_command`, checks the project and packs `publish_dir` without `payload_excludes` as one tarball with a sha256 manifest; `deploy` checks out nothing of the caller's, checks the tarball against the manifest, unpacks it with `scripts/safe_untar.py`, checks the settings and the payload (`scripts/netlify_site_check.py`), and runs `scripts/netlify_deploy.sh` in the one step that reads the secret. No CLI is installed: `netlify-cli` is an npm package with 95 direct dependencies, a postinstall script and no lockfile of its own, so it cannot be pinned by a digest, and its `deploy` (27.23.1, observed against a stand-in API) runs `build.command` and the `[[plugins]]` of `netlify.toml` and bundles functions and edge functions with the token in their environment. `scripts/netlify_api.py` speaks the file digest API with the Python standard library instead: `POST /api/v1/sites/{site_id}/deploys` with the sha1 of every file, then `PUT /api/v1/deploys/{deploy_id}/files/{path}` for each file Netlify does not hold, then it reads the deploy until it is `ready`. It reads the files of the payload and nothing else on the runner, starts no program, sends the token to `api.netlify.com` only (no input or variable changes the address), follows no redirect, tries a 5xx on an upload or a read again, waits out a 429, and cancels a deploy that fails after it was created. The one secret is `netlify_auth_token`; it reaches that one process as `NETLIFY_AUTH_TOKEN` in its environment, never as an argument, and the process starts from an emptied environment with a `PATH` that holds no program and a private `HOME` removed on exit. Sent: the files of `publish_dir`, a `_redirects` and a `_headers` file among them, a symlink as what it points at. Never packed: a name that starts with a dot other than `.well-known`, and `__MACOSX`. Refused in `build`, so a site does not go live without them: `[[redirects]]`, `[[headers]]`, `[[plugins]]` or `[[edge_functions]]` in `netlify.toml`, a `netlify.toml` that is not valid TOML, and a functions or edge functions directory with something in it. Refused before anything is sent: a `netlify.toml` at the top of `publish_dir`, a file name with `#`, `?`, a control character or a backslash, a symlink that is absolute, holds `..` or points at nothing packed, an empty `publish_dir`, a `site_id` that is not a site ID (a site name is not taken), a symlink or a dot name in the unpacked payload, an empty token. `dry_run` builds, packs and checks, skips the step with the secret and does not contact Netlify. Other inputs: `site_id` and `publish_dir` (required), `working_directory`, `production` (default `true`; `false` makes a draft deploy), `environment`, `runner`, `deploy_runner`, `concurrency_key`. Outputs: `deployed`, `files`, `url`, `deploy_id`. The `build` job needs Python 3.11 or later when the project has a `netlify.toml`; the `deploy` job needs a `/usr/bin/python3` that is 3.8 or later. Tests: `tests/netlify_deploy_verdicts.sh` drives the scripts and the workflow's steps against `tests/netlify_api_stub.py` on 127.0.0.1; three self-test (engine) legs (a dry run on `tests/fixtures/netlify-deploy`, its outputs, the verdicts). Not exercised: a deploy to Netlify, and Netlify applying `_redirects` and `_headers` that arrive as files of a digest deploy. Not deployed: functions and edge functions. Third part of https://github.com/nikolareljin/ci-helpers/issues/36
- **`aws-deploy.yml`**: deploy a directory of built files to an S3 bucket, and optionally invalidate a CloudFront distribution, with a role assumed through GitHub OIDC. There is no stored AWS key and the workflow takes no secret. Two jobs: `build` (`contents: read`, no credentials) sets up the named toolchains (`node_version`, `python_version`, `go_version`), runs `build_command` and packs `publish_dir` without `payload_excludes` as one tarball with a sha256 manifest; `deploy` (`contents: read`, `id-token: write`) checks out nothing of the caller's, checks the tarball against the manifest, unpacks it with `scripts/safe_untar.py`, checks the settings and the payload, and runs `scripts/aws_deploy.sh` in the one step that passes the runner's OIDC request token on. The calling job grants `id-token: write`. No AWS CLI is installed and no sign-in action is used: the CLI is an 80 MB zip per platform with its own Python and botocore, published with a PGP signature and no digest, and it reads `~/.aws`, every `AWS_*` variable and an endpoint from the environment, and starts a `credential_process` its configuration names. `scripts/aws_s3.py` does the deploy with the Python standard library and Signature Version 4 instead, in six calls: a `GET` for the job's OIDC token (audience `sts.amazonaws.com`), `AssumeRoleWithWebIdentity` at `sts.<aws_region>.amazonaws.com` for one hour of the role's credentials, `PutObject` for each file at `s3.<aws_region>.amazonaws.com` with the sha256 of the file in the signature and a `Content-Type` from its extension (pages last), and, when asked, `ListObjectsV2` with `DeleteObject` and CloudFront `CreateInvalidation`. It reads the files of the payload and nothing else on the runner, starts no program, addresses the bucket by path so no name of the caller's is part of a host, and follows no redirect; no input, variable or answer changes a host. The request token reaches that one process in its environment, never as an argument; the OIDC token and the role's credentials stay in its memory. It starts from an emptied environment with a `PATH` that holds no program and a private `HOME` removed on exit. `sync_delete` (default `false`) deletes the keys under `prefix` that are not files of the payload, after every upload succeeded; with an empty `prefix` it is refused, before the step with the request token, unless `sync_delete_whole_bucket` is `true`; a run that would delete more than `max_deletes` keys (default 1000) deletes none; an empty payload is refused before any request, a listing that is cut short or names a key outside the prefix deletes nothing, and `site/v10/` is not under `prefix: site/v1`. Deploys to one bucket run one at a time, whatever the prefix. The credentials are not renewed: a deploy still running after 59 minutes fails with a message that says so. Never packed: a name that starts with a dot other than `.well-known`, and `__MACOSX`. Refused before anything is sent: a `bucket` that is not a general purpose bucket name (an ARN, an `s3://` address, an IP address, a directory bucket), a `prefix` with a leading `/`, an empty part, `.` or `..`, an `aws_region` outside the `aws` partition, a `role_arn` that is not an IAM role ARN, a `cloudfront_distribution_id` or an invalidation path that is not one, a symlink that is absolute, holds `..` or points at nothing packed, a name with a control character or a backslash or that is not UTF-8, a file over 5 GiB, a key over 1024 bytes, an empty `publish_dir`, a symlink or a dot name in the unpacked payload. `dry_run` builds, packs and checks, skips the step with the request token and contacts nothing. Other inputs: `role_arn`, `aws_region`, `bucket` and `publish_dir` (required), `working_directory`, `cloudfront_distribution_id`, `invalidation_paths` (default `/*`), `environment`, `runner`, `deploy_runner`, `concurrency_key`. Outputs: `deployed`, `files`, `uploaded`, `deleted`, `invalidation_id`. The `deploy` job needs a `/usr/bin/python3` that is 3.8 or later. Tests: `tests/aws_deploy_verdicts.sh` drives the scripts and the workflow's steps against `tests/aws_api_stub.py` on 127.0.0.1, which recomputes the signature of every S3 and CloudFront request, and checks the signature against the four examples of the S3 API reference; `tests/aws_deploy_oidc_live.sh` asks GitHub's OIDC provider for a token; four self-test (engine) legs (a dry run on `tests/fixtures/aws-deploy`, its outputs, the verdicts, the OIDC token). Not exercised: AWS itself (STS accepting the token, S3 and CloudFront accepting a signed request, a real bucket). Not deployed: Lambda, ECS and EC2 targets. Fourth part of https://github.com/nikolareljin/ci-helpers/issues/36
- **`gcp-deploy.yml`**: point a Cloud Run service at a container image that is already in Artifact Registry, with a service account the job acts as through GitHub OIDC and Workload Identity Federation. There is no service account key and the workflow takes no secret. Cloud Run is the target, not a Cloud Storage bucket: `aws-deploy.yml` already sends a directory to a bucket, and a container deploy needs no build job. One job, `deploy` (`contents: read`, `id-token: write`): it checks out nothing of the caller's and runs none of its code, checks the settings, and runs `scripts/gcp_deploy.sh` in the one step that passes the runner's OIDC request token on. The calling job grants `id-token: write`. `image` is named by digest, `<location>-docker.pkg.dev/<project>/<repository>/<image>@sha256:<64 hex digits>`; a tag is refused, alone or in front of a digest, because a tag can be moved to another image after the one that was reviewed. No gcloud is installed and no sign-in action is used: gcloud is an archive of more than 100 MB that bundles its own Python, reads a credential file, every `CLOUDSDK_*` variable and an endpoint override from the environment, and a sign-in action writes a credential configuration file into the workspace. `scripts/gcp_run.py` does the deploy with the Python standard library instead, in six calls: a `GET` for the job's OIDC token (audience `https://iam.googleapis.com/<workload_identity_provider>`, or `audience`), a token exchange at `sts.googleapis.com`, `generateAccessToken` at `iamcredentials.googleapis.com` for an access token of `service_account` that lives for `wait_seconds` and five minutes more, and at `run.googleapis.com` (Cloud Run Admin API v2) a read of the service, a `PATCH` of the service as it was read with the image of one container replaced, and reads of the operation until it is done, then of the service. A read is tried again on no answer, a 429 or a 5xx; a write on a 429 only, since after no answer or a 5xx it may have been taken. It reads no file of the runner, starts no program and follows no redirect; no input, variable or answer changes a host, TLS certificates are checked, and the one thing taken from an answer and put in an address is the ID of an operation of `region`. The request token reaches that one process in its environment, never as an argument; the OIDC token, the federated token and the access token stay in its memory, each sent to its one host. It starts from an emptied environment with a `PATH` that holds no program and a private `HOME` removed on exit. Nothing of the service but the image changes: the write carries the etag that was read (a read without one is not written), so a change by someone else in between fails it with a 409; the fields Cloud Run sets are not sent back; a revision name the template fixes is left out; traffic that names revisions is left as it is, with a warning that the new revision gets none. A service with several containers needs `container`. A missing service fails unless `create` is `true`, which makes a service of one container with Cloud Run's defaults. The job fails when the operation ends with an error, when the newest revision is not ready, and when the rollout takes longer than `wait_seconds` (default 900, 30 to 3000). Refused before anything is sent: an `image` by tag, on another registry or with a digest that is not sha256, a `workload_identity_provider` with a project ID or `//iam.googleapis.com/` in front, a `service_account` that is not `<name>@<project>.iam.gserviceaccount.com`, a `project`, `region`, `service` or `container` that is not a name of its kind. `dry_run` checks the settings, skips the step with the request token and contacts nothing. Other inputs: `environment`, `runner`, `concurrency_key`, `timeout_minutes`. Outputs: `deployed`, `target`, `url`, `revision`. The job needs a `/usr/bin/python3` that is 3.8 or later. Tests: `tests/gcp_deploy_verdicts.sh` drives the scripts and the workflow's steps against `tests/gcp_api_stub.py` on 127.0.0.1; `tests/gcp_deploy_oidc_live.sh` asks GitHub's OIDC provider for a token; four self-test (engine) legs (a dry run, its outputs, the verdicts, the OIDC token). Not exercised: Google Cloud itself (the token exchange under a real provider, `generateAccessToken`, the Cloud Run Admin API accepting the `PATCH`, a real rollout). Not deployed: Cloud Storage, GKE, Cloud Functions and App Engine targets. Fifth part of https://github.com/nikolareljin/ci-helpers/issues/36
- **`azure-deploy.yml`**: deploy a directory of built files to the static website of an Azure Storage account (its `$web` container), signed in to Microsoft Entra with the job's GitHub OIDC token through a federated credential. There is no client secret and no storage key, and the workflow takes no secret. Azure Storage is the target, not Azure Static Web Apps: Static Web Apps takes content through `StaticSitesClient`, a closed-source binary its action runs from a container image with a floating tag and its CLI downloads when it runs, and authenticates a deploy with a stored deployment token, so it can be neither reviewed nor reached with an OIDC token alone. Two jobs: `build` (`contents: read`, no credentials) sets up the named toolchains (`node_version`, `python_version`, `go_version`), runs `build_command` and packs `publish_dir` without `payload_excludes` as one tarball with a sha256 manifest; `deploy` (`contents: read`, `id-token: write`) checks out nothing of the caller's, checks the tarball against the manifest, unpacks it with `scripts/safe_untar.py`, checks the settings and the payload, and runs `scripts/azure_deploy.sh` in the one step that passes the runner's OIDC request token on. The calling job grants `id-token: write`. No Azure CLI or AzCopy is installed and no sign-in action is used: the CLI is a Python distribution of several hundred MB that keeps a sign-in in `~/.azure` and reads every `AZURE_*` variable, and a sign-in action is a third-party action that runs it. `scripts/azure_blob.py` does the deploy with the Python standard library instead, in five calls: a `GET` for the job's OIDC token (audience `api://AzureADTokenExchange`), a `POST` to `login.microsoftonline.com/<tenant_id>/oauth2/v2.0/token` with that token as the `client_assertion` of `client_id` and the scope `https://storage.azure.com/.default`, `Put Blob` for each file at `<storage_account>.blob.core.windows.net/$web/` as a block blob with a content type from its extension (pages last), and, with `sync_delete`, `List Blobs` and `Delete Blob`. It reads the files of the payload and nothing else on the runner, starts no program, checks TLS certificates and follows no redirect; no variable or answer changes a host, and the one part of a host an input gives is `storage_account`, 3 to 24 lowercase letters and digits. The request token reaches that one process in its environment, never as an argument; the OIDC token and the access token stay in its memory, each sent to its one host. It starts from an emptied environment with a `PATH` that holds no program and a private `HOME` removed on exit. A request that gets no answer, a 429 or a 5xx is tried four times, an upload and a delete too: each names its blob, so the second try leaves what the first would, and a delete that finds the blob gone after a try with no answer counts as that delete. When the last try of an upload or a delete gets no clear answer either (no answer, a 5xx, a redirect, a 2xx that is not the answer of that request), the job fails and says the blob may hold the new file or may be gone; `uploaded` and `deleted` count the writes Azure answered, in a job that fails too. A page of a listing is 1000 blobs. `sync_delete` (default `false`) deletes the blobs under `prefix` that are not files of the payload, after every upload succeeded; with an empty `prefix` it is refused, before the step with the request token, unless `sync_delete_whole_container` is `true`; a run that would delete more than `max_deletes` blobs (default 1000) deletes none; an empty payload is refused before any request; a listing with no `NextMarker`, one that repeats a page, names a blob outside the prefix or lacks a file this run uploaded deletes nothing; an entry the listing calls a directory, or that is named as a directory of the payload, is left; and `site/v10/` is not under `prefix: site/v1`. Deploys to one storage account run one at a time, whatever the prefix. The access token is not renewed: a deploy still running a minute before its end fails with a message that says so. Never packed: a name that starts with a dot other than `.well-known`, and `__MACOSX`. Refused before anything is sent: a `storage_account` that is not an account name (a URL, a host name, a resource ID), a `tenant_id` or `client_id` that is not a GUID, a `prefix` with a leading `/`, an empty part, `.` or `..`, or a part that ends with a dot, a symlink that is absolute, holds `..` or points at nothing packed, a name with a control character or a backslash, that is not UTF-8 or that ends with a dot, a file over 5000 MiB, a blob name over 1024 characters, an empty `publish_dir`, a symlink or a dot name in the unpacked payload. `dry_run` builds, packs and checks, skips the step with the request token and contacts nothing. Other inputs: `tenant_id`, `client_id`, `storage_account` and `publish_dir` (required), `working_directory`, `environment`, `runner`, `deploy_runner`, `concurrency_key`. There is no `subscription_id`: no request names a subscription. Outputs: `deployed`, `files`, `uploaded`, `deleted`. The `deploy` job needs a `/usr/bin/python3` that is 3.8 or later. Tests: `tests/azure_deploy_verdicts.sh` drives the scripts and the workflow's steps against `tests/azure_api_stub.py` on 127.0.0.1; `tests/azure_deploy_oidc_live.sh` asks GitHub's OIDC provider for a token; four self-test (engine) legs (a dry run on `tests/fixtures/azure-deploy`, its outputs, the verdicts, the OIDC token). Not exercised: Azure itself (Entra accepting the token under a real federated credential, the Blob service accepting an upload, a listing and a delete, a real `$web` container). Not deployed: App Service, Container Apps, Functions and AKS targets. Sixth part of https://github.com/nikolareljin/ci-helpers/issues/36
- **`alicloud-deploy.yml`**: deploy a directory of built files to an Alibaba Cloud OSS bucket with a RAM role assumed through GitHub OIDC (STS `AssumeRoleWithOIDC`). There is no AccessKey secret, and the workflow takes no secret. Two jobs: `build` (`contents: read`, no credentials) sets up the named toolchains, runs `build_command` and packs `publish_dir` without `payload_excludes` as one tarball with a sha256 manifest; `deploy` (`contents: read`, `id-token: write`) checks out nothing of the caller's, checks the tarball against the manifest, unpacks it with `scripts/safe_untar.py`, checks the settings and the payload, and runs `scripts/alicloud_deploy.sh` in the one step that passes the runner's OIDC request token on. No aliyun CLI or ossutil is installed: `scripts/alicloud_oss.py` (Python standard library) asks GitHub for the job's OIDC token (audience `sts.aliyuncs.com`), posts it in the form body to `sts.aliyuncs.com` for an STS key, and signs each OSS request with `OSS4-HMAC-SHA256` (`PutObject` per file, pages last; with `sync_delete`, `ListObjectsV2` and `DeleteObject`) at `<bucket>.oss-<region>.aliyuncs.com`. It reads the payload and nothing else, starts no program, checks TLS and follows no redirect; `bucket` (no dot) and `region` (a region ID such as `cn-hangzhou`) are the only parts of a host an input gives, each checked against a strict pattern. The request token reaches that one process in its environment only; the OIDC token and the STS key stay in its memory, and the STS secret is never sent. Retries, the unsure-write report and the `sync_delete` guards follow `azure-deploy.yml`: an empty payload is refused, an empty `prefix` needs `sync_delete_whole_bucket`, a run over `max_deletes` (default 1000) deletes none, a listing that is not whole or lacks a file this run uploaded deletes nothing, and folder objects are left. Inputs: `oidc_provider_arn`, `role_arn`, `region`, `bucket`, `publish_dir` (required), `prefix`, `sync_delete`, `sync_delete_whole_bucket`, `max_deletes`, `payload_excludes`, `dry_run`, `environment`, the toolchain inputs, `runner`, `deploy_runner`, `concurrency_key`. Outputs: `deployed`, `files`, `uploaded`, `deleted`. Tests: `tests/alicloud_deploy_verdicts.sh` against `tests/alicloud_api_stub.py` on 127.0.0.1, whose OSS stand-in computes and checks each V4 signature; `tests/alicloud_deploy_oidc_live.sh`; four self-test (engine) legs. Not exercised: Alibaba Cloud itself (STS trading a real token, OSS taking these signatures, a real bucket and its listing). Not deployed: Function Compute and ECS targets. Last part of https://github.com/nikolareljin/ci-helpers/issues/36
- **`railway-deploy.yml`**: point a Railway service at a container image named by digest and deploy it, through Railway's public GraphQL API at `backboard.railway.com/graphql/v2`, with no Railway CLI: `railway up` uploads the repository and builds it on Railway, and the CLI is a downloaded binary. One job, `deploy` (`contents: read`), checks out and runs nothing of the caller's, checks the settings, and runs `scripts/railway_deploy.sh` in the one step that gets the `railway_token` secret. `scripts/railway_api.py` (Python standard library) reads the service instance, refuses one in another project or one that builds from a GitHub repository, sets its source image (`serviceInstanceUpdate`), reads it back and refuses to deploy when `numReplicas` or `region` changed, starts a deployment (`serviceInstanceDeployV2`) and reads it until `SUCCESS` or `SLEEPING`, a failed state, or `wait_seconds`. The token goes to that one host only, as `Project-Access-Token` (`token_kind: project`, the default) or `Authorization: Bearer` (`token_kind: account`); it is never an argument, never printed, and the process starts from an emptied environment with a `PATH` that holds no program and a private `HOME`. TLS is checked and no redirect is followed. A read is tried again on no answer, a 429 or a 5xx; the image update names its value and is tried again the same way, and a last try with no clear answer counts when the service names the image; the deployment is not started again after no answer or a 5xx, and the job says Railway may have started one. Refused before anything is sent: an image named by a tag, a tag in front of a digest, an ID that is not a lowercase UUID, a `token_kind` other than `project` or `account`, a `wait_seconds` outside 30 to 3000. `dry_run` checks the settings, needs no token and contacts nothing. Inputs: `project_id`, `environment_id`, `service_id`, `image` (required), `token_kind`, `wait_seconds`, `dry_run`, `environment`, `concurrency_key`, `runner`, `timeout_minutes`. Outputs: `deployed`, `target`, `deployment_id`, `url`. Tests: `tests/railway_deploy_verdicts.sh` drives the scripts and the workflow's steps against `tests/railway_api_stub.py` on 127.0.0.1; two self-test legs. Not exercised: Railway itself. Next part of https://github.com/nikolareljin/ci-helpers/issues/36
- **`render-deploy.yml`**: deploy a Render service through the Render REST API, with no CLI and no deploy hook. One job, `deploy` (`contents: read`), checks out nothing of the caller's, checks the settings, and runs `scripts/render_deploy.sh` in the one step that is handed `render_api_key`; `dry_run` skips that step and needs no key. Give exactly one of `image` (for a service that runs an image: `<registry host>/<path>@sha256:<digest>`, a tag refused) and `commit` (for a service built from a repository: the full 40-digit SHA), with `service_id` from `vars`. `scripts/render_api.py` (Python standard library) reads the service, starts a deploy with `imageUrl` or `commitId` (`clear_cache` for a commit), and reads the deploy until it is live, has failed or `wait_seconds` (default 900, 30 to 3600) is over. It talks to `api.render.com` only, checks TLS and follows no redirect, and the key stays in that one process, started from an emptied environment with an empty `PATH` and a private `HOME`. Starting a deploy is not idempotent: it is tried again on a 429 only, and after no answer, a 5xx, a redirect or an answer with no deploy ID the job stops and says Render may have started it. Outputs: `deployed`, `target`, `deploy_id`, `status`, `url`. Tests: `tests/render_deploy_verdicts.sh` against `tests/render_api_stub.py` on 127.0.0.1, three self-test legs. Not exercised: Render itself. Part of https://github.com/nikolareljin/ci-helpers/issues/36

### Fixed

- **`scripts/install_gitleaks.sh`** no longer needs `unzip`: the windows-11-arm runner image dropped it, and the install failed with exit 127. A new `scripts/extract_zip.sh` reads a zip with an Info-ZIP `unzip` when present (BusyBox has no `-Z1`), else Python's `zipfile` (`scripts/extract_zip.py`), else a bsdtar such as Windows' `tar.exe`, and fails with a message when none is there. It refuses an entry name that is absolute, has a drive letter, a backslash or a `..` segment, a pattern or a leading `-` as an entry name, an entry name given twice, and a symlink, absolute or relative, that resolves out of the destination, also through another symlink. gitleaks now gets only `gitleaks.exe` from the archive; the digest check is unchanged and runs first. `setup_flutter.sh`, `setup_godot.sh` and `install_dependency_check.sh` use it too. Test: `tests/extract_zip_test.sh`.
- **`.githooks/pre-push`** lints as CI does, on the files of each commit it pushes, not the working tree: `scripts/lint_shell_and_workflows.sh --rev <sha>` runs shellcheck `-S warning` on `scripts/*.sh` without `*/script-helpers/*` (the `shell.yml` defaults `self-test.yml` uses) and actionlint with `SHELLCHECK_OPTS="-S warning"` (`workflow-yaml-check.yml`). An info note no longer refuses a push; a missing shellcheck or actionlint fails it by name, and so does an actionlint other than the `ACTIONLINT_IMAGE` tag in `toolchain-pins.env`. `tests/lint_parity_test.sh` checks the values against the workflows.
- **`scripts/netlify_api.py`, `scripts/aws_s3.py`, `scripts/gcp_run.py` and their `*_deploy.sh` scripts**: a deploy that failed on a write with no clear answer reported the write as not made. Netlify: a create that gets no answer, a 5xx, a redirect or an answer with no deploy ID is not sent again (as before), and the step now says a deploy may have been created and that nothing cancelled it; a create Netlify refuses says "No deploy was created"; a cancel with no answer is no longer reported as "could not be cancelled". AWS: writes are still tried four times (a `PutObject` and a `DeleteObject` name their key, the invalidation carries one `CallerReference`); when the last try gets no clear answer the step says the key may be gone or the invalidation may have been created, not "did not finish", and the `uploaded` and `deleted` outputs of a failed job count the writes AWS answered, where they were `0`. Cloud Run: a write answered a redirect, a 2xx that is not the answer of a change, or an answer too long to read is reported as possibly taken, where the step said "The service was not changed".
- **Every script in `scripts/` that is started as a program** (49 more, among them `install_trivy.sh`, `install_gitleaks.sh`, `install_foxguard.sh`, `install_fastlane.sh`, `install_dependency_check.sh`, `install_tauri_signer.sh`, `wp_org_deploy.sh`, `github_release.sh`, `docker_login.sh`, `docker_build.sh`, the `setup_*.sh`, `flutter_*.sh`, `tauri_*.sh` and `unity_*.sh` scripts and `create_production.sh`): a shell function the caller exported (`export -f curl`) ran in place of every command of that name, in a script that holds a token, password or signing key with it in its environment, and a variable the caller exported under a lower-case name the script assigns itself (`version`, `url`, `token`) stayed exported with the script's value and reached every child. Each script now unsets every inherited function before its first command and its own lower-case variable names before its first assignment, as the six deploy and install scripts do. `scripts/lib_path.sh` and `scripts/fastlane_run.sh` are sourced and unchanged. New gate `tests/script_env_gate_test.sh` (Linux, and macOS `/bin/bash` 3.2) fails for any `scripts/*.sh` without those lines, so a new script cannot miss them; the tests of 17 of the scripts also run each to success with a function exported for every command it calls.
- **Every started script in `scripts/`**: an upper-case variable the caller exported under a name the script keeps for itself (`ROOT_DIR`, `REPO_URL`, `LC_ALL`, `FG_BIN`, `VERCEL_ORG_ID`) stayed exported with the script's value and reached every child. 40 scripts now unset those names too, before their first assignment. A name the script reads from its caller first (`PATH`, `HOME`, `TMPDIR`, a workflow `env:` entry or secret such as `UNITY_SERIAL` or `RENDER_API_KEY`) is listed per script in the new `tests/script_env_inputs.txt` and kept. `tests/deploy_script_env.py` fails for an upper-case name a script keeps and neither unsets nor lists, for a listed input the script unsets, for a listed input it never assigns, and for an `unset -v NAME` that follows an assignment to NAME (`export`, `declare` and `readonly` count); `export LC_ALL=C` now follows the unset lines in the 12 scripts where it came first. `tests/script_env_gate_test.sh` shows each case, and that `NAME=x cmd`, `export NAME`, quoted text and here-document text pass. An assignment by `read`, `mapfile` or `readarray` with no option, by `let`, or to an array element (`NAME[0]=x`) counts.
- **`tests/deploy_script_env.py`**: the check missed a name assigned only in a one-line function body (`f() { x=1; }`), by `getopts`, by `${x:=...}` or inside `(( ))`, so a script could leave such a name unset and pass. It reads all four now; `tests/script_env_gate_test.sh` shows each is refused.
- **`scripts/fly_deploy.sh`, `scripts/ssh_deploy.sh`, `scripts/vercel_deploy.sh`, `scripts/netlify_deploy.sh`, `scripts/install_flyctl.sh`, `scripts/install_vercel.sh`, `scripts/aws_deploy.sh`**: the lines that unset inherited functions pass through posix mode, and bash 4.4 and later leave `inherit_errexit` on afterwards, so a failed command inside `$(...)` ended the command substitution where it did not before (`x="$(f)"` with a failed pipeline in `f` before its `return 0`). The lines now turn `inherit_errexit` off again; bash 3.2 has no such option. `tests/deploy_script_env.py` requires the line.
- **`scripts/fly_deploy.sh`, `scripts/ssh_deploy.sh`, `scripts/vercel_deploy.sh`, `scripts/netlify_deploy.sh`, `scripts/install_flyctl.sh`, `scripts/install_vercel.sh`**: a shell function the caller exported (`export -f rsync`, `BASH_FUNC_rsync%%` in the environment) ran in place of every command of that name the script starts: `rsync`, `ssh`, `tar`, `curl`, `sha256sum`, `rm`, and `set` or `unset` themselves. Each script now unsets every function it inherited before its first command; the lines run on bash 3.2. `install_flyctl.sh`, `install_vercel.sh`, `vercel_deploy.sh` and `netlify_deploy.sh` also unset every variable name they use themselves before the first assignment, as `fly_deploy.sh` and `ssh_deploy.sh` do: a caller's export of `version`, `url`, `dest` or `tmp` stayed exported with the script's value and reached `curl`, `tar`, `rsync` and `vercel build`. `vercel build` no longer gets a variable the caller exported under one of those lower-case names. The four deploy workflows were not affected: every step refuses to start with an exported function in its environment, and starts the script from an environment that holds only the names it lists.
- **`scripts/fly_deploy.sh`, `scripts/ssh_deploy.sh`**: a variable the caller exported under a name the script uses itself (`token`, `payload`, `host`, `tmp`, a `local` included) stayed exported with the value the script gave it, so every child got it. With `token` exported, `flyctl version`, `flyctl agent stop` and the config check were started with the Fly.io token in their environment; with `ssh_deploy.sh`, `ssh` and `rsync` got the script's settings and the path of the private key directory. Each script now unsets its own names before its first assignment. `fly-deploy.yml` and `ssh-deploy.yml` were not affected: each step starts the script from an environment that holds only the names it lists.
- **`self-test (web)` `wp-check-*` legs**: Plugin Check reports `outdated_tested_upto_header` once WordPress 7.2 is current, so every fixture readme that says `Tested up to: 7.1` failed `wp-check-clean`. The nine readmes under `tests/fixtures/wp-*` now say `7.2`. `wp-check-error` keeps `6.3` on purpose: it is the outdated fixture. The fixtures need this bump after each WordPress release.

## 2026-12-08 — v1.1.0

### Added

- **`wp-release-zip.yml`**: attach a WordPress plugin's checked zip and its file manifest to an existing GitHub Release as `<slug>.zip` and `<slug>-manifest.txt`. Two jobs: `build` (`contents: read`) is `wp-build.yml` with `zip` and `verify_dist` on; `upload` (`contents: write`, behind the outbound guard, no plugin code) needs it, downloads the artifact by id, compares both files with the sha256 the build job recorded, runs the publication check and uploads with `gh release upload --clobber`, then reads the assets back. A rule that fails at `error`, or a zip above `max_size_kb` at any level, fails `build`, so nothing is attached; a second run replaces the two assets. The release must exist (draft or published): no release or tag is created and the notes are left alone. A tag on another commit than the one built fails before the upload. `dry_run: true` does everything but the upload. Inputs `tag` (required), `dry_run`, `allow_oversize` and the `wp-dist-guard.yml` set; outputs `version`, `artifact_id`, `zip_name`, `manifest_name`, `zip_sha256`, `uploaded`, `release_url`. `wp-build.yml` gains `dist_allow_oversize` (boolean, default `false`: allow `dist_max_size_kb` above `25600`) and the outputs `artifact_id`, `package_zip_sha256` and `manifest_sha256`; `wp-dist-guard.yml` gains `allow_oversize`. Tests: `tests/wp_release_zip_verdicts.sh` (the workflow's steps with the vendored script, a real gitleaks and a stand-in `gh`: a clean fixture is attached and replaced, a payload with a credential and one above the size limit never reach `gh`) and three self-test legs, one a dry run against a release of this repository. `wp-org-deploy.yml` gains `release_tag` and `zip_sha256`: with `release_tag` set, a new `fetch` job (`contents: read`, no plugin code) takes `<slug>.zip` and `<slug>-manifest.txt` from that release in place of the `build` job, and the zip is deployed with nothing rebuilt. The zip is refused unless its sha256 is `zip_sha256` (required for a run that can deploy: the asset's own digest changes with the asset) and the digest GitHub recorded for the asset, its file list is the manifest's, it passes the payload check again, and its `Version:` is `release_tag`. With `release_tag` empty the workflow builds its own zip, as before. Test: `tests/wp_org_deploy_release_asset_verdicts.sh` and a self-test leg. Closes https://github.com/nikolareljin/ci-helpers/issues/350
- **`wp-org-deploy.yml`**: deploy a WordPress plugin to its WordPress.org Subversion repository from the run that publishes the GitHub Release. A tag pushed with `GITHUB_TOKEN` starts no workflow, so the deploy is a job of the release workflow that `auto-tag-release.yml` dispatches at the tag, not a tag-push trigger. Four jobs: `gate` (`wp-release-gate.yml`), `build` (`wp-build.yml` with `verify_dist`, the zip built once and uploaded), `check` (no token scope: the plugin's `Version:` in the zip must be the tag, then `https://plugins.svn.wordpress.org/<slug>/` is probed: 200 deploys, 404 skips the upload with a notice, anything else fails) and `deploy` (on a tag only, never with `dry_run`). `deploy` installs Subversion with apt and runs `scripts/wp_org_deploy.sh` on the artifact whose sha256 `check` recorded: the zip's files replace `/trunk`, `/trunk` is copied to `/tags/<version>`, `assets_dir` (default `.wordpress-org`) replaces `/assets` with image MIME types, in one commit. A `/tags/<version>` with the same files commits nothing and leaves `/trunk` alone; one with other files fails. `SVN_USERNAME` and `SVN_PASSWORD` reach that one step as environment: the user name goes to `svn` in a private config file, the password on stdin, neither is an argument or printed, and the URL is not an input. Inputs: `slug`, `main_file`, `composer_command`, `asset_command`, `verify_dist`, the `dist_*` settings, `release_gate`, `assets_dir`, `dry_run`, `deploy_prerelease` (a version with a pre-release suffix is not uploaded unless it is on), `environment`. Outputs: `version`, `svn_repository`, `deployed`, `revision`. Tests: `tests/wp_org_deploy_verdicts.sh` drives the version step, the probe with a stand-in `curl`, and the deploy step and script against a local `svnserve`; three self-test legs (a dry run on `tests/fixtures/wp-org-deploy`, its outputs, the verdicts). Not exercised: a commit to plugins.svn.wordpress.org itself. Closes https://github.com/nikolareljin/ci-helpers/issues/344
- **`wp-smoke.yml`**: smoke-test a WordPress plugin in a throwaway compose stack with script-helpers' `ci_wp_smoke.sh`, as a matrix of two legs: `floor` (`wp_floor_image`, default WordPress 6.5.5) and `latest` (`wp_latest_image`, default WordPress 7.1.3). Rules `smoke.activate`, `smoke.pages` (the front page and every admin page the plugin registers answer 200), `smoke.php-notices` (no PHP fatal error, warning or notice in `debug.log`, reported with the log line), `smoke.php-deprecated` (default `warn`), `smoke.rest` (`rest_namespaces`), `smoke.assert` (`assert_script`, the plugin's own assertions against the same stack), `smoke.uninstall` (no option or transient with an `option_prefixes` prefix is left) and `smoke.multisite` (the same network-activated), each with a level through `level`, `rule_levels` or `.wp-guards.yml`; every rule runs and the run ends with a table. The script writes the stack (db, wordpress, wpcli; no port published, the plugin mounted read-only), so the plugin carries no compose file. The four images are pinned by digest; an empty image or an input that starts with `-` is refused. The job holds `contents: read` and no secret. Tests: `tests/wp_smoke_verdicts.sh` runs the step with the vendored script and the pinned images on `tests/fixtures/wp-smoke-clean` (passes) and `tests/fixtures/wp-smoke-notice` (fails `smoke.php-notices` with the line); self-test (web) gains two legs. `docs/assets/hero.svg` shows 14 actions, as its description does. Closes https://github.com/nikolareljin/ci-helpers/issues/349
- **`wp-plugin-check.yml` `check_block_asset_deps`** (boolean, default `false`): a block asset dependency check in the WordPress of every `versions` leg, script-helpers' `ci_wp_block_asset_deps.sh`. Rule `block.asset-deps` (default `error`): every `editorScript`, `script`, `viewScript`, `editorStyle`, `style` and `viewStyle` handle of the plugin's blocks is registered, with every dependency. A block whose editor script depends on `react-jsx-runtime` fails on WordPress 6.5 and passes on 6.6; the finding names the block, the handle, the dependency and the version. New inputs `block_asset_deps_level` (`error`, `warn`, `off`) and `block_allow_no_blocks`. The step runs after Plugin Check on the same stack, also when Plugin Check reported findings; a failed `error` rule, or a check that could not run, fails the job, and a leg where the step was skipped fails too. Tests: `tests/wp_block_asset_deps_test.sh` (wiring, stubs), `tests/wp_block_asset_deps_verdicts.sh` (the workflow's steps on real WordPress 6.5.5 and 6.6.2 with `tests/fixtures/wp-block-deps`) and two self-test legs. Closes https://github.com/nikolareljin/ci-helpers/issues/348
- **`wp-pot.yml`**: regenerate a WordPress plugin's POT with script-helpers' `ci_wp_make_pot.sh` and open a pull request when its bytes changed. `wp i18n make-pot --no-location` runs in the WP-CLI image pinned by digest (`image`); the header carries no dates, versions or e-mail shaped placeholders, so a second run on an unchanged tree reports `changed: false`, uploads nothing and opens no pull request. Rules `pot.min-strings` and `pot.headers` take a level through `level`, `rule_levels` or `.wp-guards.yml`; a generation failure fails at every level. Two jobs: `pot` (`contents: read`) generates, runs the publication check and uploads `update.pot`; `pull-request` (`contents: write`, `pull-requests: write`, behind the outbound guard, no plugin code) commits it as the one commit on `branch` (default `chore/update-pot`) and opens the pull request, only from a run on `base_branch` (default: the default branch). The branch is left alone only when it is exactly that commit on the run's commit; anything else is replaced with `--force-with-lease`, unless it has an open pull request into another base. A fork's pull request from a branch of the same name is not counted. The token is `GITHUB_TOKEN`, or the optional `GH_PAT` secret: a pull request opened with `GITHUB_TOKEN` starts no workflow runs. Inputs `slug`, `product_name`, `bugs_url`, `exclude`, `min_strings`, `pot_path`, `image`, `level`, `rule_levels`, `branch`, `base_branch`, `open_pr`, `artifact_name`; outputs `changed`, `strings`, `artifact_id`, `pull_request`. Tests: `tests/wp_pot_verdicts.sh` and five self-test legs on `tests/fixtures/wp-pot`. Closes https://github.com/nikolareljin/ci-helpers/issues/345
- **`wp-plugin-check.yml` `meta_check_script: default`**: a default meta-check, script-helpers' `ci_wp_plugin_meta_check.sh`, for the plugin directory requirements Plugin Check does not cover: Text Domain and Domain Path, Requires and Tested up to in header and readme, Version vs Stable tag, a GPL-compatible license, a `LICENSE` file that agrees with the header (`meta.license-file`, `warn`), the Description, Installation and Changelog sections, an External services section when the source calls `wp_remote_*` or `curl_init`, uninstall cleanup (`warn`), a `.pot` with strings, and no dev leftovers. It reads the plugin as text and runs no PHP. New inputs `meta_level`, `meta_rule_levels` (`meta.uninstall=off` skips a rule) and `meta_exclude`. A failed `error` rule fails the job; every leg writes `meta-check.json` (rule id, level, status, message) to `out_dir`. Any other `meta_check_script` value stays a `wp eval-file` path and empty stays off. Tests: `tests/wp_meta_check_test.sh`, `tests/wp_meta_check_verdicts.sh` (a clean fixture passes, a bad fixture and one plugin per rule fail) and three self-test legs. Closes https://github.com/nikolareljin/ci-helpers/issues/347
- **`wp-release-gate.yml`**: check that a WordPress plugin's version sources agree with the release, with script-helpers' `ci_wp_release_gate.sh`. Rules `release.version` (main file `Version:`, readme `Stable tag:`, optional `version_constant`, `package.json` and `composer.json`), `release.changelog`, `release.readme-changelog` and `release.upgrade-notice`, each with a level through `level`, `rule_levels` or `.wp-guards.yml`; a version that differs is reported with the file, the line and both values. The version comes from `version`, `ref`, or the event: a `release/X.Y.Z` head or pushed branch, or a version tag. Any other event ref is skipped with a notice and `checked` is `false`. Outputs `checked` and `version`. Tests: `tests/wp_release_gate_verdicts.sh` (a consistent fixture passes, one plugin per source and rule fails that rule alone), `tests/wp_version_bump_roundtrip_test.sh` (the vendored `wp_version_bump.sh` round-trips the fixture, also under macOS `/bin/bash` 3.2) and three self-test legs. Closes https://github.com/nikolareljin/ci-helpers/issues/346
- **`wp-dist-guard.yml`** and **`wp-build.yml` `verify_dist`** (boolean, default `false`): check a WordPress plugin's built payload with script-helpers' `ci_wp_verify_dist.sh` (forbidden entries, dotfiles, symlinks, strays, required files, Version vs Stable tag, size with a hard stop at `dist_max_size_kb`, `.pot` strings, secrets, zip against staged tree) and upload the manifest with the zip; a failed check uploads nothing. `wp-dist-guard.yml` is `wp-build.yml` with `zip` and `verify_dist` on, for pull requests. Inputs pass through as `dist_*`; gitleaks is the release pinned in `scanner-pins.env`. Tests: `tests/wp_verify_dist_test.sh`, `tests/wp_dist_guard_verdicts.sh` (a clean fixture passes, one payload per rule fails) and three self-test legs. Closes https://github.com/nikolareljin/ci-helpers/issues/343
- **`workflow-lint.yml`**: a reusable workflow that lints the caller's own workflows. It runs actionlint (image pinned by digest as `ACTIONLINT_IMAGE` in `toolchain-pins.env`, now also read by `workflow-yaml-check.yml`), fails a workflow on `pull_request` that also runs on `push` to a non-default branch, and warns on a `pull_request` workflow with no concurrency group (`concurrency: error` fails it). Checks: `scripts/check_caller_workflows.py`. Tests: `tests/check_caller_workflows_test.sh` and a self-test leg on `tests/fixtures/workflow-lint/good`.

### Changed

- **script-helpers 0.68.0 -> 0.68.1** (`2dbc571`): `vendor/script-helpers` and the 20 workflow `ref:` pins. Brings `lib/safe_rm.sh` (`rm -rf` refuses an empty path and `/`) and the WordPress guard fixes: `--help` only as the first argument, an option value starting with `-` is exit 2, and annotations name files from the repository root. The comments on the input checks in `wp-plugin-check.yml`, `wp-pot.yml`, `wp-release-gate.yml` and `wp-smoke.yml` now say the scripts refuse such a value; the checks stay, to name the input.
- **Self-test workflows cancel superseded pull request runs**: `self-test.yml`, `self-test-compiled.yml` and `self-test-web.yml` get a concurrency group keyed on the pull request number, cancelling only on `pull_request`; push and dispatch runs key on `run_id`, so `main` is always checked. Test: `tests/self_test_concurrency_test.py`, run by `workflow-yaml-check.yml`.
- **Own pull request checks cancel superseded runs**: `docs-site-pr.yml`, `gitleaks-check.yml`, `vendor-check.yml` and `workflow-yaml-check.yml` get the same concurrency group; none is a reusable workflow and push runs on `main` key on `run_id`. `workflow-yaml-check.yml` now runs `scripts/check_caller_workflows.py --concurrency error` on `.github/workflows`. Test: `tests/self_test_concurrency_test.py` covers the four files and refuses a reusable workflow in its list.
- **script-helpers 0.67.6 -> 0.68.0** (`c6bd834`): `vendor/script-helpers` and the 16 workflow `ref:` pins. `ci_django.sh`, `ci_laravel.sh`, `ci_pimcore_bundle_check.sh`, `ci_wp_build.sh`, `ci_wp_phpunit.sh` and `ci_wp_plugin_check.sh` print what the project's tools print on stderr, not stdout, each line behind a step prefix (`Migrations: `, `phpunit: `) and in Actions inside a `::stop-commands::` block, so a test that prints `::error::x` runs no workflow command in the caller's job. Exit codes are unchanged, and no preset reads that output: `django.yml`, `laravel.yml`, `pimcore-bundle-check.yml`, `wp-build.yml`, `wp-phpunit.yml` and `wp-plugin-check.yml` run the script and take its exit code. The one step that captures it, the drift leg of `self-test-web.yml`, reads stdout and stderr together and prints it again; it now looks for the script's own `Tests (` line, so a tool line holding that text is not read as the tests having run. Test: `tests/django_drift_step_output_test.sh` runs that step with a stub `python` (fails at 0.67.6), run by `workflow-yaml-check.yml`. Also vendored: `lib/guards.sh` and the WordPress guard scripts (`ci_wp_smoke.sh`, `ci_wp_verify_dist.sh`, `ci_wp_plugin_meta_check.sh`, `ci_wp_block_asset_deps.sh`, `ci_wp_make_pot.sh`, `ci_wp_release_gate.sh`, `wp_version_bump.sh`); no workflow calls them yet.

### Fixed

- **`wp-plugin-check.yml` with `upload_artifact` and more than one `versions` leg**: every leg uploaded the one `artifact_name`, so the second upload failed with a name conflict. With more than one leg each uploads `<artifact_name>-<leg>` (`plugin-check-results-wp7.1-php8.4`); a single leg keeps the plain name. Test: the two-leg self-test leg uploads, and `wp-check-uploads-one-artifact-per-leg` reads both artifacts.

## 2026-12-04 — v1.0.10

### Changed

- **script-helpers 0.67.4 -> 0.67.6** (`df47f0f`): `vendor/script-helpers` and the 16 workflow `ref:` pins. Brings the foxguard push gate fixes (the remote config's paths apply; a tab or newline in a path name is named; a `gradlew` that foxguard cannot parse is named, not refused) and the `signing_secrets.sh` wrong-password report for a .p12 without a MAC. `tests/foxguard_parse_test.sh` scans a copy of the tracked files: the gate now writes its config into the scanned tree as `.git`, so it refuses a checkout.
- **Pin bumps**, each checked against upstream (tag commit, release sha256 or image index digest) and at least 7 days old:

  | Pin | Old | New |
  |---|---|---|
  | `github/codeql-action` (`init`, `analyze`, `upload-sarif`; `codeql-scan.yml`, `trivy-scan.yml`, `.github/actions/trivy-scan`) | v4.39.3 | v4.39.5 (`915412ff23e8b7659517e607487dbeae018f2934`) |
  | Flutter, the release an empty `flutter_version` installs on `stable` | 3.47.9 | 3.50.1 |
  | BuildKit image (`BUILDKIT_IMAGE`) | v0.34.2 | v0.35.1 |
  | Composer | 2.11.1 | 2.11.3 |
  | fastlane (`scripts/fastlane/Gemfile` and `Gemfile.lock`) | 2.241.2 | 2.242.0 |
  | mkdocs-material (docs site only) | 9.7.7 | 9.8.2 |
  | pymdown-extensions (docs site only) | 12.0.1 | 13.1.2 |
  | actionlint image (`workflow-yaml-check.yml`) | 1.7.7 | 1.7.12 |
  | zizmor image (`scripts/check_zizmor.sh`) | 1.16.3 | 1.33.1 |

  New `scripts/check_toolchain_lockfiles.py` fails when `toolchain-pins.env` and the fastlane or wrangler lockfiles disagree; the installers refuse that too, but only inside a caller's release or deploy job. Test: `tests/toolchain_lockfiles_test.sh`, run by `workflow-yaml-check.yml`.

- **Pin bumps inside the 7-day cooldown**, approved by the owner; Bundler 4.1.1 (2026-11-25) is the one past it. Each digest was checked against upstream and a local download:

  | Pin | Old | New | Released |
  |---|---|---|---|
  | Bundler (`BUNDLER_VERSION`, `BUNDLER_GEM_SHA256`, `scripts/fastlane/Gemfile.lock`) | 2.7.2 | 4.1.1 | 2026-11-25 |
  | `actions/setup-node` (28 pins in 22 workflows) | v7.1.0 | v7.2.0 (`8fccf151e3ba8038c300f83b40c8fd1e94f9c5ce`) | 2026-12-02 |
  | Trivy (`scanner-pins.env`, four sha256 values) | 0.76.2 | 0.77.0 | 2026-12-01 |
  | wrangler (`scripts/wrangler` lockfile; adds 43 transitive packages, all integrity-pinned) | 4.154.0 | 4.171.0 | 2026-12-03 |
  | `ws` under wrangler's miniflare (GHSA-37g9-w4hg-h9qr) | 8.21.0 | 8.23.1 | 2026-11-27 |
  | tauri-cli (`tauri-release.yml`: the build jobs and the updater signer) | 2.12.4 | 2.13.0 | 2026-11-28 |

  - Bundler 4 writes its own version and sha256 into the lockfile's `CHECKSUMS` and indents `BUNDLED WITH` by two spaces. `scripts/install_fastlane.sh` and `scripts/check_toolchain_lockfiles.py` require that `bundler` line to equal `BUNDLER_VERSION` and `BUNDLER_GEM_SHA256`; a lockfile without it is refused. No removed Bundler flag was in use: the install is configured through `BUNDLE_*` variables. The locked gems are unchanged. The `ruby-setup-on-every-os` self-test also checks that the Bundler that ran is `BUNDLER_VERSION` and that the install left the lockfile as it was.
  - wrangler 4.169.0 adds the `oidc_tokens` and `realtimekit` config keys. Neither is on the deploy allowlist in `scripts/cloudflare_wrangler.py`, so a deploy config that sets one is refused, as it is for `dependencies_instrumentation`, `k2`, `previews` and `vpc_networks`; the comment above `ALLOWED_KEYS` names all six. `scripts/wrangler/package.json` has no `ws` override: miniflare depends on ws 8.23.1 itself. From 4.171.0 wrangler uploads source maps by default only when `observability` is on; set `upload_source_maps = true` to keep them otherwise.
  - **`tauri-release.yml` builds with the pinned tauri-cli.** `build-macos`, `build-windows` and `build-linux` ran `cargo install tauri-cli --version '^2.0'`, the newest 2.x of the day; they now install `TAURI_CLI_VERSION` from `toolchain-pins.env` with `--locked`, the version the signer jobs use. tauri-cli 2.13.0 needs **Rust 1.92 or later**: a caller whose `rust_toolchain` is older fails at `Install Tauri CLI` and has to raise it (the default, `stable`, is new enough). Its `signer sign` command is unchanged.
  - The Linux outputs are unchanged. The tauri-cli 2.13.0 release notes describe a `pacman` bundle target, but the published CLI does not build one: `targets: all` gives `.deb`, `.rpm` and `.AppImage`, `--bundles` accepts those three only, and `pacman` in `bundle > targets` is rejected.
  - setup-node 7.2.0 adds an `allow-alpha` input (default `false`) and leaves prereleases out of the `latest`, `current` and `node` aliases. Trivy 0.77.0 lists no breaking change; a `.trivyignore` that cannot be read now fails the scan.

- **zizmor 1.33.1 findings.** The new release reports 327 findings: 96 `template-injection` on `inputs.<name>_command` (the existing exception), 230 `self-repository` and 1 `adhoc-packages`.
  - `adhoc-packages`: the `ruby-setup-on-every-os` self-test ran `gem install fastlane`. It now runs `scripts/install_fastlane.sh` (frozen, from `scripts/fastlane/Gemfile.lock`) and `fastlane --version` on Linux and macOS, as the upload jobs do; the Windows leg checks Ruby and Bundler only, since that script takes a POSIX `RUBY_BIN`.
  - `self-repository` (`uses: $/...` in place of `uses: ./...`) is switched off in the new `.github/zizmor.yml`: actionlint 1.7.12, the newest release, rejects `$/` and checks the inputs of a local reusable workflow call only when it is written `./`.
  - `scripts/check_zizmor.sh` reads the report's `verbatim_path` (was `given_path`). Test: `tests/check_zizmor_test.sh` plants a `./` action, which fails without the config and passes with it, and checks the config silences no other audit.

- **fastlane bundle (`scripts/fastlane/Gemfile.lock`)**: addressable 2.9.2 -> 2.10.0, which fixes 14 advisories against <= 2.9.2 (GHSA-cwmp-x65r-27fv, GHSA-qg8x-qm93-fw27 and others). Same lock, also patch and minor: aws-partitions 1.1305.0 -> 1.1312.0, aws-sdk-core 3.268.0 -> 3.272.0, aws-sdk-kms 1.143.0 -> 1.145.0, aws-sdk-s3 1.242.0 -> 1.245.2, domain_name 0.7.20261031 -> 0.7.20261117, googleauth 1.17.7 -> 1.17.8, jwt 3.3.0 -> 3.3.1, naturally 2.3.0 -> 2.4.0. Each is at least 7 days old; written by Bundler 2.7.2 with `--add-checksums`, sha256 checked against rubygems.org.

## 2026-11-25 — v1.0.9

### Changed

- **`actions/setup-java` v6.2.0 -> v6.3.0 and `actions/setup-go` v7.0.0 -> v7.1.0** in 10 workflows, SHA and pin comment together. setup-java 6.3.0 makes its javac problem matcher opt-in; the Setup Java steps of `ci.yml` and `pr-gate.yml` set `problem-matcher: true` so compiler errors still annotate pull request diffs. Release, deploy and scan jobs leave it off. `tests/setup_java_problem_matcher_test.sh` checks both.
- **script-helpers 0.67.3 -> 0.67.4** (`b502a7e`): `vendor/script-helpers` and the 16 workflow `ref:` pins. ci-helpers' own foxguard pin moves 0.14.1 -> 0.14.2 in `scanner-pins.env` (five sha256 values, matching `lib/ci_defaults.sh` and the release `checksums.txt`), the `foxguard_version` defaults of the foxguard actions and workflows, their docs, and the self-test version check.

## 2026-11-24 — v1.0.8

### Changed

- **`vendor/script-helpers` 0.67.2 -> 0.67.3**, and the 16 workflow `ref:` pins with it. `wp-plugin-check.yml` and `pimcore-bundle-check.yml` run `ci_wp_plugin_check.sh` and `ci_pimcore_bundle_check.sh` from the pinned checkout, which now start container commands with `sh -c`, not the login shell `sh -lc`. Temp files and directories of the installers and `fetch_to_file` are removed on Ctrl-C (new `lib/trap_stack.sh`). No workflow change beyond the pin.

### Fixed

- **`windows-sign` names the signing action it is used with.** Two comments in `.github/actions/windows-sign/action.yml` named `azure/trusted-signing-action`; `tauri-release.yml` signs with `azure/artifact-signing-action`. The action's input descriptions, its credentials step and the `windows_sign_mode` description in `tauri-release.yml` name the product Azure Artifact Signing. `tests/windows_sign_mode_test.sh` now fails when the old action name appears in any tracked file other than `CHANGELOG.md`, `tests/scan_egress_test.sh` and the test itself.

## 2026-11-21 — v1.0.7

### Changed

- **`vendor/script-helpers` 0.67.1 -> 0.67.2**, and the 16 workflow `ref:` pins with it. `install_dependencies_ai_runner` no longer pipes the NodeSource setup script to `sudo bash`; it installs Node.js from apt, or from NodeSource's apt repository only after the key matches a pinned fingerprint (new `fetch_verified_gpg_key` in `lib/fetch.sh`, also used by `docker_install`). `wp-phpunit.yml` runs `scripts/ci_wp_phpunit.sh` from the pinned checkout, which now reads the WordPress version through `fetch_to_file`; no workflow change beyond the pin.

### Fixed

- **The docs site deploys when `overrides/` changes.** `mkdocs.yml` sets `custom_dir: overrides`, but `docs-site.yml` and `docs-site-pr.yml` left `overrides/**` out of their `paths` filters, so a template change merged without a build or deploy. `tests/docs_site_paths_test.sh` now fails when any mkdocs input is missing from either filter.

## 2026-11-20 — v1.0.6

### Changed

- **`vendor/script-helpers` 0.67.0 -> 0.67.1**, and the 16 workflow `ref:` pins with it. Release downloads (`gitleaks_install`, `foxguard_install`, `download_file`) retry transient network errors through the new `lib/fetch.sh` and name the host and reason when they fail, so `install-publication-hooks.sh --ci` no longer fails on one dropped connection. No workflow changes: the workflows copy all of `lib/` beside the hook scripts, so `lib/fetch.sh` arrives with `lib/gitleaks.sh` and `lib/foxguard.sh`. New vendored files `lib/fetch.sh`, `ps/lib/fetch.ps1`, `ps/tests/fetch_test.ps1`.

- **`github/codeql-action` v4.39.1 -> v4.39.3** (`33d7b85da1a04171e211befe2c739303b9a4c066`, the tag's commit) for `init` and `analyze` in `codeql-scan.yml` and `upload-sarif` in `trivy-scan.yml` and `.github/actions/trivy-scan/action.yml`. New `scripts/check_action_pin_consistency.py` fails when one action repository is pinned at two commits across `.github` (sub-actions and case folded together). It parses each file with PyYAML and reads every `uses` key, flow style and multi-line scalars included, so comments and `run: |` fixtures are never read as pins; a file that does not parse exits 2. Dependabot opens one PR per file, so merging only some of them splits the pin. Test: `tests/action_pin_consistency_test.sh`; both run by `workflow-yaml-check.yml`.

## 2026-11-18 — v1.0.5

### Changed

- **`vendor/script-helpers` 0.66.0 -> 0.67.0**, and the 16 workflow `ref:` pins with it. A gitleaks or foxguard on PATH older than the pin is no longer used; outside CI the pinned release is installed into the cache, in CI it is refused. No workflow changes: `publication-check` and `install-publication-hooks.sh` install the pinned gitleaks themselves and pass it as `GITLEAKS_BIN`, and the foxguard actions use `scripts/install_foxguard.sh`. The vendored brew template now parses, so `tests/foxguard_parse_test.sh` no longer lists `templates/packaging/brew/app.rb` as a known skip (the test fails until it is removed).

## 2026-11-17 — v1.0.4

### Changed

- **`vendor/script-helpers` 0.65.4 -> 0.66.0**, and the 16 workflow `ref:` pins with it. `.githooks/pre-push` refuses a push that adds a foxguard finding at `high` or above, and one where foxguard is not installed or skips a changed file; every finding was a warning before. The level is `git config security.foxguardBlock` (`off`, `critical`, `high`, `medium`, `low`; default `high`), and a finding the remote already has stays a warning. No workflow changes: the publication hooks that workflows install and the three pinned scripts they run are the same in 0.66.0. New vendored file `scripts/foxguard_push_compare.py`. Test: `tests/pre_push_foxguard_test.sh` (fails on 0.65.4; its finding cases skip when foxguard is not installed, `FOXGUARD_REQUIRE=1` makes that a failure).

### Fixed

- **foxguard 0.14.1 reads four files it skipped with "(parse error)"**: `scripts/setup_ruby.sh`, `tests/wp_check_verdicts.sh`, `overrides/partials/source.html` and `tests/fixtures/jvm-gradle/src/test/kotlin/TotalTest.kt`. The pre-push hook and `foxguard-diff` both refuse a change to a file foxguard skips, so these could not be edited. No behaviour change: `${v:+ (x $y)}` is `${v:+" (x $y)"}`, a `case` pattern with a quoted part is `[[ == ]]`, the Kotlin test is on several lines, and a comment no longer holds `<owner>`. `tests/foxguard_parse_test.sh` fails when the pinned foxguard skips a tracked file other than `tests/fixtures/go-new/gonew.go` (Go 1.26 syntax on purpose) and the vendored `templates/packaging/brew/app.rb` (a template with placeholders).

## 2026-11-16 — v1.0.3

### Fixed

- **A release for an older tag no longer becomes the repository's Latest.** `github_release.sh` takes `MAKE_LATEST=auto` and uses it for every new, non-draft, non-prerelease `X.Y.Z` release when `MAKE_LATEST` is empty: the release is Latest only when no published, non-prerelease release has a higher `X.Y.Z` (numeric per component, so `1.10.0` is above `1.9.0`; candidates and other tags are ignored). `create-github-release.yml` passes `auto` for a stable tag instead of `true`, so backfilling `1.0.0` after `1.0.2` leaves `1.0.2` as Latest; the same rule now applies to every workflow that runs `github_release.sh`. The `tauri-release.yml` distribution repo release is Latest only when this repository's release is. With `auto` on an existing release, the release's own prerelease and draft state counts when the caller leaves `PRERELEASE` or `DRAFT` empty.

## 2026-11-16 — v1.0.2

### Fixed

- Library steps keep the runner variables their scripts read. Every release step running `github_release.sh` now keeps `GITHUB_REPOSITORY`; without it the step failed with `GITHUB_REPOSITORY must be owner/name, got ''`, so no release page was created. `docker-multiarch.yml` keeps `GITHUB_SERVER_URL`, `GITHUB_REPOSITORY`, `GITHUB_RUN_ID` and `GITHUB_RUN_ATTEMPT` (the build provenance builder id was left out, and its Buildx builder name said `local`), and the `rust_cache_key.sh` steps in `tauri.yml` and `tauri-scan.yml` keep `GITHUB_JOB` (the cache key said `local`). `check_lib_isolation.py` now refuses a library step whose script reads a `GITHUB_*` or `RUNNER_*` variable the step does not keep (read as `$NAME`, `printenv`, `os.environ`, `os.getenv` or `process.env`, in the script or a `.sh`, `.py` or `.js` file under `scripts/` it runs; a name assigned before its first read is the script's own), and `tests/github_release_test.sh` runs the script through each release step's own keep list.

## 2026-11-16 — v1.0.1

### Fixed

- **`vendor/script-helpers` 0.65.2 -> 0.65.4**, and the 16 workflow `ref:` pins with it. `check_sensitive.sh --push-refs` and `check_scan_output.sh` no longer re-check commits already on the remote, so moving `production` to a commit already on `main` passes. New vendored file `scripts/remote_excludes.sh`; the hook installers copy it. 0.65.4 also lets foxguard 0.14.1 parse every vendored shell file, so the foxguard diff gate no longer refuses a changed vendored file as unparsable, and checks arguments before they reach `curl`, `eval`, `rm` or `mv`.
- `tests/publication_files_test.cjs` builds the split-file address at runtime, so no address-shaped literal is in the tree.

## 2026-11-14 — v1.0.0

### Breaking changes

Each line says what a caller must change; the notes below give the detail, and [Upgrading to 1.0](https://github.com/nikolareljin/ci-helpers/blob/main/docs/upgrading-to-1.0.md) gives before/after YAML.

- `docker-multiarch.yml`: replace a required check `<caller job> / build-push` with `<caller job> / build` and `<caller job> / push`; `image_name` must be `registry/name`; for Amazon ECR pass the output of `aws ecr get-login-password` as `registry_token`.
- `go-deploy.yml`, `ppa-deb.yml`: `runner` picks only the new `build` job (new check `<caller job> / build`); set `deploy_runner` / `publish_runner` when the deploy or PPA job needs a self-hosted machine.
- `manifest-version.yml`: `runner` picks only the new `version` job (new check `<caller job> / version`); set `tag_runner` when `tag-and-dispatch` needs a self-hosted machine.
- `cloudflare-deploy.yml`, `cloudflare-build.yml`: remove `deploy_command` and `wrangler_command` (a run that sets either fails); put the build in `build_command` and the wrangler call in `command` and `deploy_args`; set `wrangler_version` to empty or the pinned `4.154.0`, any other value fails.
- `java-scan.yml`: remove `-DnvdApiKey=$NVD_API_KEY` from `dependency_check_command` and use dependency-check-maven 13.x; the NVD data comes from the new `nvd` job.
- `flutter-release.yml`: replace a required check `<caller job> / flutter_release` with `<caller job> / build` (plus `sign-android` / `upload-app-store`); remove `fastlane_android_lane` and `fastlane_ios_lane`; set `android_package_name` for Google Play and `ios_bundle_id` / `ios_team_id` for the App Store.
- `tauri-release.yml`: add the required check `<caller job> / sign-macos` (`sign-windows` now runs in every mode); signing settings in `tauri.conf.json` (`signingIdentity`, `entitlements`, `signCommand`, `certificateThumbprint`) have no effect, use `macos_entitlements`.
- `auto-tag.yml` (`update_production_tag: true`), `auto-tag-release.yml`, `update-production.yml`: the repository's own `scripts/create_production.sh` is not run; move any behaviour a local copy added into a step of its own.
- `pnpm.yml`, `pnpm-cypress.yml`, `pnpm-playwright.yml` with `upload_test_results: true`: drop the required check run `Tests<suffix>`; results are on the job summary.
- `auto-tag.yml` (`update_production_tag: true`), `update-production.yml`, `create_production.sh`: the production branch is moved only if it already exists on the remote, never created; create it once (`git push origin "<tag>^{commit}:refs/heads/production"`) if you want one.
- PHP workflows: `php_version` must be `X.Y`; `latest`, `nightly` and `X.Y.Z` fail.
- `godot.yml`, `ci.yml` / `pr-gate.yml` with `godot_version`: only `4.3.0` and `4.7.2` install.
- Flutter workflows: `flutter_channel: master` or `main` fails; an empty `flutter_version` on `stable` installs the pinned 3.47.9.
- `flutter-release.yml` `ruby_version`: only a Ruby in the runner's tool cache resolves.
- `unity.yml`: the editor version needs a `UNITY_EDITOR_IMAGE_<version>` line in this library's `toolchain-pins.env`; `cache` has no effect.

### Security

- **`publication-check` checks each split file whole before its parts.** `scripts/artifact_parts.sh split` stores a file over 60 MiB as `<name>.split-NNN`, and the check read only the parts: a part of a compressed file cannot be decoded, and a secret across a part boundary is in neither part. The action now joins each set of parts in its private stage, checks the joined file under its original name, then checks each part as before. A set with a gap, no part `000`, or the whole file beside it is refused (`incomplete split file`), and a joined size above 2 GiB is refused. `tests/publication_files_test.cjs` splits an address across two parts that each pass alone (https://github.com/nikolareljin/ci-helpers/issues/386).

- **The `Verify publication action revision` step no longer follows a caller-planted `.git` when it adds `/.ci-helpers-publication/` to `info/exclude`.** Caller code runs before it and can write the workspace `.git` (the Unity container mounts it as root). The step ran bare `git rev-parse --git-path info/exclude` and appended to whatever path came back, so a planted `.git/commondir` or a symlinked `info/exclude` sent the write to another file. All 48 copies in 26 workflows now resolve the path with the same clean-env git as the revision check, and fail the step when git cannot read `.git`, `.git/info` cannot be created, or the exclude file resolves outside `.git`, through a symlink, or is hard-linked. The check compares the relative `--git-path` output, so it needs no `--path-format` (git 2.31). When `.git` is a `gitdir:` file (worktree, submodule) or a symlink, the step prints a warning and skips the exclude write. `tests/check_lib_isolation_test.sh` plants each case.

### Changed

- **`vendor/script-helpers` 0.65.1 -> 0.65.2**, and the 16 workflow `ref:` pins with it. `check_publication.sh` no longer refuses real Flutter AABs and Tauri AppImages for five package-member false positives: a home path in a bundled SVG's Inkscape export metadata, a gitleaks `generic-api-key` match spanning two printable runs of a binary, a compressed license file such as `NOTICES.Z` checked as plain text, decoded AppImage zstd blocks given the full text profile on Python 3.14, and an APK/AAB whose members expand past the in-memory limit exiting 2 unchecked.
- **`vendor/script-helpers` 0.64.1 -> 0.65.1**, and the 16 workflow `ref:` pins with it. `tests/publication_files_test.cjs` builds a whole rpm for the Tauri bundle case, since the 8-byte stand-in is now refused as undecodable. `check_publication.sh` gives built binaries (ELF, Mach-O, PE and others) a secrets-only check, decodes deb and rpm packages, and relaxes the email and phone checks for license and notice text inside packages. Runner home paths are no longer refused as machine identifiers.
- **`create_production.sh` moves `refs/heads/<name>` only when the remote already has that branch.** Without it, only the tag moves and the log says `<name> branch does not exist on <remote>; moving the tag only`. `auto-tag.yml` and `update-production.yml` (`update_branch: true`) behave the same; `--no-branch` / `update_branch: false` stay tag-only. Before, a repository with no production branch got one on its first release.
- **`vendor/script-helpers` 0.64.0 -> 0.64.1**, and the 16 workflow `ref:` pins with it. No caller-visible change: 0.64.1 fixes the local pre-push hook's private-name list refresh (`refresh_private_names.sh`, `security_hooks.sh`).
- **`vendor/script-helpers` aa819e9 -> 0.64.0**, and the 16 workflow `ref:` pins with it. One caller-visible change: the `publication-check` action no longer refuses an ELF, Mach-O or PE file above 64 MiB (a Tauri, Go or Rust release binary, for example). `check_scan_output.py` now reads it in chunks and scans embedded archives; a result still refuses the upload. A file it cannot fully check is refused: the action runs the checker without `CI` and `GITHUB_ACTIONS` (see Fixed). The other upstream changes (`install_docker` checks Docker's key fingerprint; upstream's own `auto-tag-release.yml` pushes with a token header) are in code these workflows do not run from the vendored copy. Upstream's new `scripts/check_workflow_actions.sh` is not vendored: it names this repository, so `verify_vendor.sh` refused the tree; `tests/vendor_excludes_test.sh` keeps the exclusion lists in `sync_script_helpers.sh` and `verify_vendor.sh` equal. `sync_script_helpers.sh` fetches the previous commit pin before writing `vendor/.script-helpers-notes.md`: a tag is cloned at depth 1, so moving from a commit pin to a tag wrote "Previous commit unavailable" in place of the changelog delta. `.gitignore` ignores `/vendor/*` except `vendor/script-helpers/` and the three lock files, in place of all of `vendor/`: every tracked vendored file was an ignored path, so `foxguard-diff` refused any review that changed one.
- **Secrets no longer reach `env` as arguments in library steps.** The 23 steps that passed a secret as `NAME="$VALUE"` to `env -i` (cloudflare deploy, registry login, release uploads, Android, Apple and updater signing, Unity licence, production ref moves, NVD fetch) now hand a bash the variable names to keep, started through `env -u` for the bash and loader start-up variables the step also blanks; it drops every other name with `env -u` and execs the clean bash, so the value stays in the environment and never shows in `/proc/<pid>/cmdline`. The keep form also refuses an environment entry `env -u` cannot remove and any entry after its per-run end marker; `tests/keep_env_snippet_test.sh` runs it on Linux, macOS and Windows. `scripts/check_lib_isolation.py` refuses a secret passed to `env` as an argument in any step (#375).
- **`auto-tag.yml`, `update-production.yml` and `java-scan.yml` no longer run the caller's code in the job that holds the push token or the NVD key.** The `production` job of `auto-tag.yml` and the `move` job of `update-production.yml` ran the caller's `scripts/create_production.sh` with `contents: write`; they now run this library's `scripts/create_production.sh` from the verified copy (`lib_isolate.sh`), with the same flags plus `--repo`, and the caller's copy is not run; `update-production.yml` now always passes `--allow-prerelease --allow-rollback`, which it passed before only when the caller's script had the guard. `java-scan.yml` ran the caller's `dependency_check_command` with `NVD_API_KEY` set; a new `nvd` job (no checkout of the caller's repository, `permissions: {}`) runs the dependency-check CLI pinned in `scanner-pins.env` (13.0.0, new `scripts/install_dependency_check.sh`) with `--updateonly` and uploads the data with a sha256 manifest, and the scan job checks the manifest, the file list and every file before the command runs. `scripts/create_production.sh` runs without script-helpers beside it. None of `auto-tag.yml:production`, `update-production.yml:move` and `java-scan.yml:scan` is in `check_privileged_jobs.py` `PENDING`.
- **Steps that hand git the token no longer switch off the publication guard's outbound hooks.** The guard sets `core.hooksPath` as `GIT_CONFIG_KEY_0`, and every token step exported `GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=<extraheader>`, replacing it, so pushes from `auto-tag.yml`, `update-production.yml`, `production-branch.yml`, `release-tag-gate.yml`, `manifest-version.yml`, `deb-build.yml`, `rpm-build.yml`, `homebrew-package.yml` and `pr-gate.yml` ran without the hooks. The extraheader is now appended after the existing entries. The clean-environment (`env -i`) steps in `auto-tag.yml` and `update-production.yml` carry the guard's hooks path across and refuse to run without it. `tests/token_keeps_guard_hooks_test.sh` is new; it, `tests/production_library_copy_test.sh` and `tests/java_scan_nvd_split_test.sh` now run in `self-test.yml`.
- **`java-scan.yml`'s `nvd` job splits a data file over 60 MiB into `<name>.split-NNN` parts before the upload, and the scan job joins them after the manifest check.** The dependency-check database is several hundred MiB and `publication-check` refuses a file over 64 MiB, so the whole database could not be uploaded.
- **`go-deploy.yml`, `ppa-deb.yml` and `manifest-version.yml` run the caller's code in one job and deploy, sign or tag in another.** The caller's build ran in the job that then held the SSH key (`go-deploy`) or imported the GPG key and Launchpad key (`ppa-deb`), so a build step could leave a process that read them. Now `build` (`contents: read`, no secrets) uploads its outputs with a sha256 manifest, and `deploy` / `ppa` (`permissions: {}`) check out nothing of the caller's and check every file against the manifest before they use it. Breaking: each call gains a `build` check (`<caller job> / build`); `deploy` and `ppa` keep their names and run after it. Each run stores one artifact, kept one day. `go-deploy` also copies the built file it made (`<bin_name>.exe` for a Windows target) instead of `<bin_name>`. `manifest-version.yml` likewise reads the version (running `version_command`) in a read-only `version` job (a new `<caller job> / version` check, breaking in the same way); `tag-and-dispatch` holds `contents: write` and `actions: write`. The jobs that hold the keys or the write token run on new inputs `deploy_runner`, `publish_runner` and `tag_runner` (default `ubuntu-latest`), not `runner`: a reused self-hosted machine can carry state left by the build. Every artifact staging step (`go-deploy`, `ppa-deb`, and the formula in `homebrew-package.yml`) refuses a symlink, a file that resolves outside its tree, or a special file, so caller code cannot stage a runner file such as `~/.ssh` into what the privileged job ships; `check_privileged_jobs.py` fails a `Stage ...` step that copies without these checks. The build job runs the publication check over every staged file, so a file above 64 MiB or one with a secret-like string now fails the build instead of being deployed or uploaded.
- **Library scripts run from a verified copy outside the workspace, in a clean environment.** Every workflow whose steps run a library script (not just an action) from `.ci-helpers-scripts`, `.ci-helpers-actions` or `.ci-helpers-publication` (37 workflows, `github_release.sh` in every release job among them) calls the new `scripts/lib_isolate.sh` in the step right after the checkout and its revision check: commit checked against `job.workflow_sha` with git hooks and fsmonitor off, `scripts/` and the pins files copied to a fresh read-only directory under `RUNNER_TEMP`, a sha256 over the listing and content recorded, checkout removed. Each step that runs library code uses `shell: /bin/sh -e {0}` where `runs-on` names a Linux or macOS runner (a bare `sh` is looked up on `PATH`, where `GITHUB_PATH` can supply one; jobs whose `runs-on` is an expression keep `sh`, since they can run on Windows) and `exec /usr/bin/env -i` with a named allowlist into `/bin/bash --noprofile --norc` (the 23 steps that hold a secret keep names through `env -u` instead, so no value is an argument; see the first bullet), copies the copy again, checks its hash, and runs only from that, with `git`, `gh`, `curl`, `tar`, `docker` and the other token-carrying tools linked from `/usr/bin` or `/bin` ahead of the step's `PATH` (`scripts/lib_path.sh`). The steps that check a library checkout's commit run git by absolute path under `env -i` with hooks, fsmonitor and user and system config off. Actions from a library checkout (`publication-check`, `publication-guard`, the signing and scan actions) get the same blanks, run only right after their checked checkout (six jobs now check `.ci-helpers-publication` out again before a later `Check publication files`), and every `run` step of an action under `.github/actions` sets the blanks; the Linux- and macOS-only actions (`macos-sign`, `pimcore-bundle-check`, `trivy-scan`, `wp-plugin-check`) name `/bin/bash` as their shell, and `windows-sign` runs pwsh with `-NoProfile`. Steps holding a token, password or licence (`github_release.sh`, `docker_login.sh`, `unity_test.sh`) source `lib_path.sh secret`, which drops the step's `PATH` for the links, `/usr/bin` and `/bin`. Without this a caller build step could rewrite `setup_*.sh` or `github_release.sh`, or set `BASH_ENV` through `GITHUB_ENV`, before the library ran. This is defence in depth: a caller step in the same job still runs as the same user, and moving publish steps into jobs without caller code is separate work. Each such job ends with an `always()` step, `Release ci-helpers library copy`. The Godot archive cache key in `ci.yml` and `pr-gate.yml` uses the copy's pins hash, not `hashFiles()` on the checkout. This change leaves inputs, outputs, job names and permissions as they were; `.ci-helpers-scripts` no longer exists after the isolate step. See docs/SECURITY.md, Library Isolation.
- **A job that holds a secret, a write token or a release to ship restores no cache and saves none; no job saves a cache after the caller's code ran.** A cache entry is written by whichever run owned its key first, or by the post-job save of `actions/cache`, which stores whatever the job left under the path after every step ran; it is a tar archive that restore unpacks where its members point, not only under the declared path, so a digest check on the restored file comes too late. The five build jobs of `tauri-release.yml` (the builds the `release` job ships and the two signer builds) have no cargo cache: dependencies come from the registry and `target/` is built on every run. `flutter-release.yml` and `release-build.yml` use no Flutter cache (`scripts/setup_flutter.sh` downloads and checks the archive on every run) and `flutter-release.yml` installs fastlane on every run, with no gem cache; `docker-multiarch.yml` builds every layer (no `--cache-from`/`--cache-to type=gha`, which `docker/build-push-action` used before); `cloudflare-deploy.yml`'s `Setup Node` restores no package store; `pages-build.yml` (what `pages.yml` deploys) has no pip cache and `pnpm-pages.yml`'s `build` job no pnpm store cache; `unity.yml` no longer caches `Library`; its `cache` input stays, defaults to `false` and logs a warning annotation when a caller passes `true`. Every `actions/setup-*` step in those jobs and in `deploy.yml`, `go-deploy.yml`, `java-scan.yml` and the `gitleaks-scan` and `gitleaks-diff` actions writes its action's off value, as a missing key is the action's default and setup-go's is on: `cache: false` (setup-go, setup-dotnet), `cache: ""` (setup-python, setup-java), `cache: ""` with `package-manager-cache: false` (setup-node, which caches the package manager's store on its own when `package.json` names one). `tauri.yml` and `tauri-scan.yml` cache the cargo registry (`~/.cargo/registry/index`, `~/.cargo/registry/cache`, `~/.cargo/git/db`, not `target/`) with `actions/cache/restore` before `cargo fetch` (`--locked` with a lockfile) and `actions/cache/save` right after it, before any caller step, under the key `scripts/rust_cache_key.sh` writes. New gate `scripts/check_cache_trust.py`, run by `workflow-yaml-check.yml`, reads every workflow and composite action under `.github`: a job is trusted when it reads a `secrets.*` other than `GITHUB_TOKEN`, has `secrets: inherit`, holds any `write` permission or `write-all` (the job's, else the workflow's), names a deployment `environment:`, is needed by a trusted job, runs with a caller's write token (a called job with no `permissions:` in a workflow with none), belongs to a workflow a job on such a chain calls with `uses: ./.github/workflows/...`, or is in a workflow whose file name holds release, deploy, publish, sign or submit; there `actions/cache`, `actions/cache/restore` (whatever the path), `actions/cache/save`, a `type=gha` BuildKit cache (in a step or in the job's or workflow's `env:`), a `uses:` written as an expression (a third-party cache action is refused by `check_scan_egress.py`), an `actions/setup-*` step without its off value written (or one the gate's table does not know) all fail. In every job and action `actions/cache` fails, and `actions/cache/save` must have its restore (same path and key) two steps before it, a `run:` step directly before it, and no earlier step running `inputs.<name>command` (any case, hyphenated or indexed, or carried by the job's or workflow's `env:`); the Flutter and Godot archive caches of the CI workflows keep that shape. `docs/SECURITY.md` has the rule. `self-test-compiled.yml` round-trips the registry cache the new way between two jobs: a crate with one dependency, restore, `cargo fetch --locked`, save, then a build and, in the next job, `cargo generate-lockfile --offline` and `cargo build --offline` from the restored entry alone. Tests: `tests/check_cache_trust_test.sh` (every refusal above, the publish chain through a called workflow, a caller trusted by its own permissions passing nothing on, and what stays quiet), run by `workflow-yaml-check.yml`; `tests/toolchain_cache_save_test.sh` keeps the Godot and Flutter step order in the CI workflows.
- **Releases and test summaries are first-party, and no workflow may add a third-party action.** `softprops/action-gh-release` is gone from the ten release steps in `create-github-release.yml`, `deb-build.yml`, `fpc-release.yml`, `go-release.yml`, `release-build.yml`, `release-upload.yml`, `rust-release-tarballs.yml`, `rust-release.yml` and `tauri-release.yml`; each runs `scripts/github_release.sh` from the publication checkout (which now carries `scripts/`), and the script creates or edits the release and uploads its assets with the GitHub CLI the runner ships: `gh release view`, `create`, `edit`, `upload --clobber`. A new release gets its files in the `create` call, so gh keeps it a draft until they are uploaded, as the action did; a release with immutable releases on takes no asset once published. A file path with `#` is refused (gh reads `file#label`). Every former input is an env variable with the action's default: `TAG_NAME` (with or without `refs/tags/`), `RELEASE_NAME` (a new release is named after its tag, an existing one keeps its name when empty), `BODY_PATH`, `TARGET_COMMITISH`, `DRAFT`, `PRERELEASE` (empty leaves an existing release as it is), `MAKE_LATEST` (`true`, `false` or `legacy`), `FILES` (glob patterns, one per line), `OVERWRITE_FILES` (default `true`; `false` keeps a published asset and skips the file), `FAIL_ON_UNMATCHED_FILES` (default `false`: a warning). No `gh` on the runner (a self-hosted `release_runner`), a tag that is not a ref name as `git check-ref-format` reads it (`pkg@1.2.3` is accepted), a `true`/`false` input with another value, a missing token or a `gh` error other than "not found" stops the run before anything is created. `check_scan_publication.py` reads the new step as it read the action: the files and notes must be the `publication-check` snapshot, `BODY` and `GENERATE_RELEASE_NOTES` are refused, and the step must follow `publication-guard`. `dorny/test-reporter` is gone from `pnpm.yml`, `pnpm-cypress.yml` and `pnpm-playwright.yml`; the `report` job keeps `contents: read` only (no `checks: write`, no `pull-requests: read`) and runs `scripts/junit_summary.py` from a checkout of this library at `job.workflow_sha`, which appends a table of totals (tests, passed, failed, errors, skipped, time) and up to 50 failures with their first message line to the job summary from the JUnit XML, standard library only; no file, a malformed file, a file with a DOCTYPE in any encoding (refused before entities expand) or one over 20 MiB is named in the summary and the step still passes, as `fail-on-error: false` did. `upload_test_results` and `artifact_suffix` are unchanged. `scripts/check_scan_egress.py` now reads every workflow and action under `.github`, `.yml` and `.yaml` alike (a `-scan.yaml` workflow gets the scan rules): a `uses:` outside `actions/*`, `github/*`, this library and a local path fails unless it is in `ALLOWED_ACTIONS` (see below); scan workflows allow no more actions than the others; The foxguard digests moved from `.github/actions/foxguard-scan/action.yml` into `scanner-pins.env` (`FOXGUARD_VERSION`, `FOXGUARD_SHA256_<OS>_<ARCH>`), read the way `gitleaks-scan` reads its pins. Tests: `tests/github_release_test.sh`, `tests/junit_summary_test.py`, `tests/scan_egress_test.sh`, `tests/foxguard_pinned_digest_test.sh`, `tests/scan_publication_policy_test.py`, all run by `workflow-yaml-check.yml`.
- **pnpm comes from corepack, Rust from the runner's rustup, and the cargo registry is cached with `actions/cache/restore` and `actions/cache/save`.** `pnpm/action-setup` is gone from `pnpm.yml`, `pnpm-scan.yml`, `pnpm-cypress.yml`, `pnpm-playwright.yml`, `pnpm-pages.yml`, `cloudflare-build.yml` and `cloudflare-deploy.yml`: each job checks this library out at `job.workflow_sha` (sparse, `scripts/`, refused when `.ci-helpers-scripts` already exists in the caller's tree) and runs `scripts/setup_pnpm.sh`, which resolves the version as the action did (`pnpm_version`; else the root `package.json`'s `devEngines.packageManager`, then `packageManager`; none refuses; `pnpm_version` and `packageManager` naming different versions refuse, `latest` included), installs shims into a directory of the run's own with `corepack enable --install-directory` and `corepack prepare <spec> --activate`, hands a `packageManager` hash to corepack as written (checked on download), checks `pnpm --version` against an exact version, and exports `COREPACK_ENABLE_DOWNLOAD_PROMPT=0` and `COREPACK_ENABLE_STRICT=0`. No corepack on PATH (Node 25 dropped it) fails with a message naming the fix. `dtolnay/rust-toolchain` is gone from `ci.yml`, `pr-gate.yml`, `rust-scan.yml`, `rust-release.yml`, `rust-release-tarballs.yml`, `tauri.yml`, `tauri-scan.yml` and the five build jobs of `tauri-release.yml`: the same checkout runs `scripts/setup_rust.sh`, which installs the toolchain with the runner's rustup (`--profile minimal --no-self-update --force-non-host`, each component and target, `--allow-downgrade` for nightly with components, the action's retry on a release in progress), accepts the action's `stable minus N releases`, `stable N months ago` and `1.NN` forms, sets the default, writes the `cachekey` and `name` outputs, and exports `CARGO_HOME`, `CARGO_INCREMENTAL=0` and `CARGO_TERM_COLOR=always` (and the 1.66 to 1.71 registry and curl workarounds) unless set. A runner without rustup gets `rustup-init` from static.rust-lang.org at the version and sha256 pinned per platform in the new `toolchain-pins.env` (six targets: linux, macos and windows on x86_64 and aarch64), run only after the digest matches; a mismatch or a missing pin refuses. A rustup already under `CARGO_HOME/bin` but not on PATH is added to `GITHUB_PATH` for later steps; a relative form on a `date` with neither `--date` nor `-v` refuses with a message. `swatinem/rust-cache` is gone from `tauri.yml`, `tauri-scan.yml` and `tauri-release.yml`: `scripts/rust_cache_key.sh` writes a key of runner OS and architecture, job id, the `runner` label where it was in the key before, the rustc cachekey and a hash of every `Cargo.lock`, `Cargo.toml`, `rust-toolchain[.toml]` and `.cargo/config[.toml]` under the workspace plus build-affecting variables by exact name or closed pattern (`RUSTFLAGS`, the documented `CARGO_BUILD_*` and profile keys, `CARGO_TARGET_<triple>_LINKER`, `CC`/`CFLAGS` bare or with a target-triple suffix whose architecture, vendor and OS/environment tokens come from closed sets, `CMAKE_BUILD_TYPE`, `RUSTC_WRAPPER` and the rest listed in `docs/workflows.md`; names holding a secret word such as `TOKEN`, `PW`, `PAT`, `KEY` or `PROXY` dropped as well). Unlike the cache action, which hashed every `CARGO*`, `CC*`, `CXX*`, `CMAKE*` and `RUST*` variable, a registry token or proxy URL never reaches a key, with a restore key without the hash, and the cache holds `~/.cargo/registry/index`, `~/.cargo/registry/cache` and `~/.cargo/git/db` in `tauri.yml` and `tauri-scan.yml`, never `target/`; `tauri-release.yml` caches nothing. None of the three is in `check_scan_egress.py` `ALLOWED_ACTIONS`, so any of them in any workflow fails `workflow-yaml-check`. Tests: `tests/setup_pnpm_test.sh`, `tests/setup_rust_test.sh`, `tests/rust_cache_key_test.sh` (stub tools, nothing downloaded) and `tests/scan_egress_test.sh`, run by `workflow-yaml-check.yml`; `self-test-web.yml` drives `setup_pnpm.sh` on the runner (disagreement, no version, wrong hash refused; right hash, `devEngines` and a range install) and `self-test-compiled.yml` drives `setup_rust.sh` (components and a target, the exported environment, an unknown toolchain refused, a tampered pin refused, the pinned `rustup-init` downloaded and run) and round-trips the cargo cache between two jobs; a macOS and Windows leg runs all three scripts and checks that cargo, pnpm and `CARGO_HOME` reach the next step.
- **Ruby comes from the runner's tool cache, the Azure signing action is allowed by name and place, and one list says which actions may run.** `ruby/setup-ruby` is gone from `flutter-release.yml`: the job checks this library out at `job.workflow_sha` (sparse, `scripts/`, refused when `.ci-helpers-scripts` already exists in the caller's tree) and runs `scripts/setup_ruby.sh`, which picks a Ruby from `$RUNNER_TOOL_CACHE/Ruby/<x.y.z>/<x64|arm64>` as the action picked it (`3` is the newest 3.y.z, `3.4` the newest 3.4.z, `3.4.12` that release only; the architecture from `RUNNER_ARCH`, else `uname -m`), prepends its `bin` to `GITHUB_PATH`, checks `ruby -e 'print RUBY_VERSION'` against the choice, and downloads nothing: a version the cache lacks fails with the versions it holds, and a version that is not `X`, `X.Y` or `X.Y.Z` (a `ruby-` prefix dropped) is refused. As with the action, an empty or `default` `ruby_version` reads `.ruby-version`, then `.tool-versions`, then `mise.toml`, in the working directory; the jobs that run it check out no caller file, so there an empty value fails and a version must be named. On Windows the cache's `bin/ruby.exe` is found. The default `ruby_version` stays `3.4`. Gems are not cached: fastlane is installed on every run (see the `flutter-release.yml` split below). In `sign-android` and `upload-app-store` every step that reads a secret runs after the last toolchain step (Java, Ruby, fastlane), and the `build` job reads none. `azure/trusted-signing-action` is `azure/artifact-signing-action` in `tauri-release.yml`, the repository's name since its rename, at the same commit (`v2.0.0`); the account name is passed as `signing-account-name`, the input's name in v2 (`trusted-signing-account-name` still works there but warns). `scripts/check_scan_egress.py` keeps one list of the actions a workflow or action here may run, `ALLOWED_ACTIONS`: `actions/*`, `github/*`, and `azure/artifact-signing-action` bound to `tauri-release.yml`'s `sign-windows` job, each with its reason; a `uses:` outside it, this library or a local path fails, and a file-scoped entry used in another job, workflow, reusable-workflow call or composite action fails naming where it is allowed. `docs/SECURITY.md` states the policy and how to propose an addition. Tests: `tests/setup_ruby_test.sh` (a cache of stub rubies, bash 3.2), `tests/flutter_release_secret_order_test.sh` (fails on the old order, on the action in place of the script, on a job-level secret, on a secret in a step's `run`, `if` or `env` before a toolchain step, and on a cleanup step that leaves a file), `tests/scan_egress_test.sh` (the old Ruby and Azure names refused everywhere, the new Azure name refused outside its job, under a subpath and as a reusable workflow, every allowed entry has a reason and names jobs that exist), all run by `workflow-yaml-check.yml`; `self-test-compiled.yml` runs `setup_ruby.sh` on `ubuntu-latest` and `macos-latest` with the workflow's default `ruby_version`, checks `ruby -v`, `bundle -v` and the pinned fastlane in the next step (`windows-latest` too), and that a version the cache lacks is refused with the list.
- **The multi-arch Docker build runs the docker CLI from scripts; no `docker/*` action.** `docker-multiarch.yml` checks this library out at `job.workflow_sha` (sparse, `scripts/`, refused when `.ci-helpers-scripts` already exists in the caller's tree) and runs five scripts in place of the four actions: the `build` job runs `setup_qemu.sh`, `setup_buildx.sh` and `docker_build.sh` into an OCI layout, and the `push` job runs `docker_login.sh` and `docker_push_oci.sh`, then scans with Trivy and logs out. `scripts/setup_qemu.sh` registers the QEMU emulators by running the binfmt image pinned by tag and index digest in `toolchain-pins.env` (`BINFMT_IMAGE`, qemu-v10.2.3, the image the action pulled by default, resolved by `docker buildx imagetools inspect` and Docker Hub's tag listing to one digest), every platform as before; a pin without a digest refuses before anything is pulled, and the kernel's platform list is the step's `platforms` output. `scripts/setup_buildx.sh` creates a `docker-container` builder with the runner's buildx on the BuildKit image pinned there (`BUILDKIT_IMAGE`, v0.34.2, what buildx pulls by default), bootstrapped and selected, and removes it in a final step; a runner without the buildx plugin fails with the message naming the package. `scripts/docker_login.sh` runs `docker login --password-stdin` with the registry and username from the inputs and the token from the environment, so it is in no argument and no log; an empty username or token refuses before docker runs, an Amazon ECR host refuses with the fix (the action exchanged an access key for a login password there), and `--logout` runs in an `always()` step. `scripts/docker_build.sh` runs `docker buildx build` with every former input as its own argument (`--file`, `--platform`, `--tag` per tag, `--build-arg` per line, `--output` per line (an OCI layout here), optional `--cache-from`/`--cache-to` (none here), `--push` only with `PUSH=true`, `--iidfile`, `--metadata-file`), the attestation the action chose (`--attest type=provenance,mode=max` with the run's `builder-id` for a public repository, `mode=min,inline-only=true` for a private one, none for an image loaded into the engine), and reads `digest` and `imageid` from buildx's files; a pushed image without a digest fails. No layer cache is used, and `docker_build.sh` unsets an empty `ACTIONS_*` cache variable before buildx reads it. `build_args` is not for secrets: on a public repository the `mode=max` provenance attestation, as before, publishes every build-arg value with the image. No build secret is passed, as before; the script takes `BUILD_SECRET_ENVS` (`id=VARIABLE` per line) for a caller's own steps and mounts `--secret id=<id>,env=<VARIABLE>`, so it handles two names and never the value, which stays in the environment and out of every argument, build-arg, image history and log; a line that is not `id=VARIABLE`, a repeated id or an unset variable is refused with the line number only, and the printed build command shows `--secret id=***` and masks build-arg values. None of the four `docker/*` actions is in `check_scan_egress.py` `ALLOWED_ACTIONS`, so any of them in any workflow fails `workflow-yaml-check`. Tests: `tests/docker_scripts_test.sh` (a stub docker records argv, stdin and environment: the pinned images, the password on stdin, a secret value with a carriage return, padding, three lines or two characters in docker's environment verbatim and in neither argv nor the log, every flag, the digest from the metadata file, each refusal) and `tests/scan_egress_test.sh`, run by `workflow-yaml-check.yml`; `self-test.yml` builds the docker-image fixture for `linux/amd64,linux/arm64` into an OCI layout through the three setup scripts and checks the index carries both platforms, and logs in to a digest-pinned `registry:2.8.3` with password auth on the runner (the wrong password refused at login, the right one stored for that host only), pushes two tags, checks the registry's digest against the step's output, and checks the logout removed the credential.
- **Godot and Flutter come from the official release archives at pinned digests; no third-party action installs either.** `chickensoft-games/setup-godot` is gone from `ci.yml`, `pr-gate.yml` and `self-test-compiled.yml`: the job checks this library out at `job.workflow_sha` (sparse, `scripts/`, refused when `.ci-helpers-scripts` already exists in the caller's tree; the same three steps that serve Rust) and runs `scripts/setup_godot.sh`, which names the archive on `github.com/godotengine/godot-builds` as the action named it (`4.3.0` is `4.3-stable`, `4.3.1` is `4.3.1-stable`, `4.4.0-beta.1` is `4.4-beta1`; `linux.x86_64` / `linux.arm64`, `macos.universal`, `win64.exe` / `windows_arm64.exe`, and the `mono_` variants for `godot_use_dotnet`; `global.json` reads `msbuild-sdks` / `Godot.NET.Sdk`), downloads it only when `toolchain-pins.env` holds a sha256 for that release, variant and platform (`GODOT_SHA256_<release>_<suffix>`; a release without one fails naming the pinned releases, before any download), checks the digest before extracting, requires exactly one editor in the archive, links it as `~/bin/godot` (a hard link on Linux, a symlink on macOS; `GodotSharp` linked beside it for .NET on Linux and Windows; on Windows `~/bin/godot.exe` and, beside it, `godot_console.exe`, the console wrapper the release ships, which `GODOT` names so output reaches the step log), checks `godot --version` reports that release, puts `~/bin` on PATH and exports `GODOT` and `GODOT4`. Pinned: `4.3.0` and `4.7.2`, both variants, Linux x86_64, macOS universal and Windows x64; each digest is the sha256 of an archive whose sha512 matched the release's `SHA512-SUMS.txt`. No export templates (no caller had `include-templates`). With `cache` on, only the downloaded archive is cached (`actions/cache/restore` before the step, keyed by OS, architecture, version, the .NET flag and the pins file; `actions/cache/save` directly after it, before any caller step), never the extracted editor: the script checks the archive's sha256 against the pin on every run, deletes and downloads it again on a mismatch, and extracts it fresh, so a cache entry written by another job cannot put a different editor on PATH. `subosito/flutter-action` is gone from `ci.yml`, `pr-gate.yml`, `release-build.yml` and `flutter-release.yml`: the same checkout runs `scripts/setup_flutter.sh`, which reads the official manifest (`storage.googleapis.com/flutter_infra_release/releases/releases_<os>.json`, a sha256 per archive) and chooses as the action chose (channel, the runner's architecture, an entry without `dart_sdk_arch` is x64, exact version or the newest `X.Y.` / `X.Y.x` match, `any` is the newest, a `v` prefix dropped), downloads the archive, checks its sha256 against the manifest's, and only then extracts it into the runner's tool cache (`flutter/<channel>-<version>-<arch>`), exports `FLUTTER_ROOT` and `PUB_CACHE` (unless set) and puts `flutter/bin`, the Dart SDK and the pub cache's `bin` on PATH. An empty `flutter_version` on `stable` now installs `FLUTTER_VERSION` from `toolchain-pins.env` (3.47.9), whose manifest digest must equal the pinned `FLUTTER_SHA256_<OS>_<ARCH>` (Linux x64, macOS x64 and arm64, Windows x64; a disagreement refuses before any download, a platform without a pin refuses); `beta` and `dev` without a version are the newest of the channel; `master` and `main` are refused (git clones, no digest); a channel name in `flutter_version` is the channel, as the release workflow read it. With `FLUTTER_DRY_RUN=true` the script resolves and writes `channel`, `version`, `arch`, `cache_key` (`flutter-archive-<os>-<channel>-<version>-<arch>-<sha256>`), `cache_path`, `flutter_root` and `pinned` without installing; `ci.yml` and `pr-gate.yml` run that first, restore the archive cache before `Setup Flutter` and save it directly after that step when `cache` is on, before any caller step; `release-build.yml` and `flutter-release.yml` neither restore nor save it. The manifest and the archive come from `storage.googleapis.com` only: a `FLUTTER_STORAGE_BASE_URL` naming another host refuses, no redirect is followed, the manifest is capped at 8 MiB, and an archive path other than `<channel>/<os>/flutter_<name>.zip` or `.tar.xz` refuses. As for Godot, only the archive is cached: its sha256 is checked on every run and the SDK is extracted fresh. `flutter-release.yml` now checks the library out on every run, before `Setup Flutter`, and the toolchain order holds (`tests/flutter_release_secret_order_test.sh` also refuses the action in place of either script and a conditional library checkout). Neither action is in `check_scan_egress.py` `ALLOWED_ACTIONS`, so either in any workflow fails `workflow-yaml-check`. Tests: `tests/setup_godot_test.sh` and `tests/setup_flutter_test.sh` (stub curl and uname, fixture archives and manifests, nothing downloaded: every archive name per OS, architecture and variant, an unpinned release, a wrong digest removed, a pin that disagrees with the manifest, the git channels, prefix and `any` resolution, reuse, the dry run, bash 3.2) `tests/toolchain_cache_save_test.sh` (the archive save directly follows the setup step and precedes every caller step, skips a restored entry, no post-job `actions/cache`, no save in the release workflows) and `tests/scan_egress_test.sh`, run by `workflow-yaml-check.yml`; `self-test-compiled.yml` gains `godot-setup-on-every-os` and `flutter-setup-on-every-os` (`ubuntu-latest`, `macos-latest`, `windows-latest`): the preset's default Godot and the pinned Flutter install, `godot --version`, `$GODOT`, `flutter --version` and `dart --version` run in the next step, a cached archive is reused after its digest check while a file planted in the install directory does not survive, a tampered cached archive is deleted and downloaded again, and an unpinned release, a two-part version, an unknown Flutter version, the master channel and a tampered pins file are refused; `assert-ran` also waits on those two and on `toolchain-scripts-on-every-os` and `ruby-setup-on-every-os`.
- **PHP comes from apt under a pinned PPA key, and Composer from a pinned digest; no third-party action installs either.** `shivammathur/setup-php` is gone from `ci.yml`, `pr-gate.yml`, `deploy.yml`, `release-build.yml`, `php-scan.yml`, `laravel.yml`, `wp-build.yml`, `wp-phpunit.yml`, `wp-plugin-check.yml`, `pimcore-bundle-check.yml`, `self-test-web.yml` and the `wp-plugin-check` and `pimcore-bundle-check` composite actions: each job checks this library out at `job.workflow_sha` (sparse, `scripts/`, refused when `.ci-helpers-scripts` already exists in the caller's tree; the composite actions run the script beside them) and runs `scripts/setup_php.sh`. The script installs `php<X.Y>-cli` and the extension packages the action's builds carried (bcmath, bz2, curl, gd, gmp, intl, mbstring, mysql, opcache, pgsql, readline, soap, sqlite3, xml, xsl, zip) from the image's own sources when they hold the version (8.3 on `ubuntu-24.04`), else from the ondrej/php PPA, which it adds itself: the signing key is fetched from keyserver.ubuntu.com by the fingerprint pinned in `toolchain-pins.env` (`PHP_PPA_FINGERPRINT`, from the Launchpad API for the archive) and refused unless its primary fingerprint is exactly that, then written as a deb822 source with `Signed-By`; no `add-apt-repository`, nothing piped to a shell. `coverage` is `PHP_COVERAGE`: `xdebug` (the default, as the action enabled it on hosted runners) installs `php<X.Y>-xdebug` and sets `xdebug.mode=coverage`, `pcov` installs `php<X.Y>-pcov`, disables Xdebug and sets `pcov.enabled=1`, `none` disables both. `extensions` is `PHP_EXTENSIONS` (`pdo_mysql` and `mysqli` are `php<X.Y>-mysql`, `dom` and `simplexml` are `-xml`, built-ins such as `ctype` need no package): a name apt has no package for is refused with the package name before anything is installed, `name:version` and `:name` are refused, nothing is built from PECL. `ini-values` is `PHP_INI_VALUES` (`key=value`, comma- or newline-separated; a line with `;`, or one setting `extension` or `zend_extension`, is refused, so an ini value cannot load an arbitrary `.so`; anything else refused), written after `date.timezone=UTC` and `memory_limit=-1` into one `mods-available/ci-helpers.ini` enabled for every SAPI. `tools` is `PHP_TOOLS`: `composer` (or `composer:v2`) or empty; any other tool is refused rather than skipped. `update-alternatives` points `php`, `phar`, `phar.phar`, `php-config`, `phpize`, `phpdbg` and `php-cgi` at the version, and `php -r 'echo PHP_VERSION;'` on PATH must report it. Composer is `COMPOSER_VERSION` (2.11.1) from `toolchain-pins.env`, downloaded from getcomposer.org and installed to `/usr/local/bin/composer` only after its sha256 is `COMPOSER_PHAR_SHA256` (the `.sha256sum` file beside the download, the GitHub release asset digest and a local sha256, equal); a composer already on PATH with that digest is kept, a mismatch refuses and installs nothing, and `composer --version` must report the pin. `COMPOSER_PROCESS_TIMEOUT=0`, `COMPOSER_NO_INTERACTION=1` and `COMPOSER_NO_AUDIT=1` go to `GITHUB_ENV` unless set, and Composer's global bin directory to `GITHUB_PATH`, as the action did. `PHP_VERSION` must be `X.Y`; `latest`, `nightly`, `X.Y.Z` and a runner without apt are refused with a message. `check_scan_egress.py` empties the scan-workflow toolchain exceptions and the action is not in `ALLOWED_ACTIONS`, so the action in any workflow or action fails `workflow-yaml-check`. `ALLOWED_ACTIONS` is the one list, and `tests/scan_egress_test.sh` refuses both replaced actions (`shivammathur/setup-php`, `game-ci/unity-test-runner`) in any workflow and fails if a `KEPT_THIRD_PARTY` list appears. Tests: `tests/setup_php_test.sh` (stub apt, gpg, curl and php: the image's version installs nothing and fetches no key; another version adds the PPA under the pinned fingerprint only, a key with another fingerprint is refused before apt sees it, every refusal, the digest mismatch, the extension mapping, each coverage mode), `tests/scan_egress_test.sh` (the action refused in a build and a scan workflow) and `tests/composite_check_actions_inputs_stay_text_test.sh` (a hostile `php_version` reaches the script as text and is refused), run by `workflow-yaml-check.yml`; `self-test-web.yml` runs `setup_php.sh` on `ubuntu-latest` for PHP 8.1, 8.2, 8.3 and 8.4 with the extensions the presets' projects load and checks in the next step that `php -v`, `php -m`, the ini values and `composer --version` are what was asked, that `pcov` and `none` switch the driver, and that an extension apt lacks, a tool other than composer and a tampered composer digest are refused on a real runner.
- **Unity tests run in the editor image pinned by digest, from a script; no `game-ci/unity-test-runner`.** `unity.yml` checks this library out at `job.workflow_sha` (sparse, `scripts/`, refused when `.ci-helpers-scripts` already exists in the caller's tree), copies `scripts/` and `toolchain-pins.env` to a directory under `RUNNER_TEMP`, files read-only, with their sha256 recorded as a step output, removes the checkout, and runs `scripts/unity_test.sh` from the copy in place of the action. git runs on the scripts checkout once, before any untrusted step, with no hooks, no fsmonitor and no user or system config, and never on the copy (which has no `.git`). The container sees the project directory, the artifacts directory and `CodeCoverage`, each at its workspace path, and nothing else of the workspace; a path with a symlink in any component, one that resolves outside the workspace or into `RUNNER_TEMP`, or one with characters outside letters, digits, `. _ ~ @ + -` and spaces is refused before anything is written to the workspace or a container starts. Each later step that runs a library script (the tests, the licence return, the summary) first hashes the copy again with plain coreutils and fails on a mismatch, so a container (a third-party image running project code) cannot hand the host a script. The script reads the editor version from `ProjectSettings/ProjectVersion.txt` (or `unity_version`) as the action did, looks up `UNITY_EDITOR_IMAGE_<version, dots as underscores>` in `toolchain-pins.env`, and runs `docker.io/unityci/editor` at that tag and index digest (`ubuntu-<version>-linux-il2cpp-3`, the tag the action built for a Linux runner; `-base-3` before 2019.3); a version with no pin, a pin whose tag names another version, or a pin without a digest refuses before anything is pulled, with the line to add. The container runs `scripts/unity_container.sh`, which does what the action's `/steps` scripts did: activate with the serial (five attempts, the delay doubling from 15 s), one `unity-editor -batchmode -runTests -testPlatform <mode> -testResults <artifacts>/<mode>-results.xml` per platform with `-enableCodeCoverage -debugCodeOptimization -coverageResultsPath CodeCoverage -coverageOptions <the action's default>`, a combining `-quit` pass for `all`, and `chmod -R a+r` on what it wrote. `UNITY_EMAIL`, `UNITY_PASSWORD` and the serial reach the container as `--env NAME`, the value read by docker from the step's environment and in no argument; a Personal `.ulf` in `UNITY_LICENSE` yields its serial through a pipe (`printf | base64 -d`), never as an argument, as the action decoded it. The activation log stays in the container and is printed only when activation fails, with the lines after `-serial`, `-username` and `-password` and any line holding a value (each line of a multi-line value, and the serial as the editor masks it, `XXXX` for the last four) replaced by `***`. Both containers run with `--security-opt no-new-privileges` and without `NET_RAW`, `MKNOD`, `SYS_CHROOT`, `SETFCAP` and `AUDIT_WRITE`; no host network, no docker socket, no `--privileged`. A separate `always()` step returns the licence (`-returnlicense`, a second container on the same home directory, after removing a test container a cancelled or timed-out step left running) when a run activated one; a failed return warns and does not fail the job, as the action's return did not. The step's exit code is the editor's (`2` when a test failed, `3` for another failure); `artifactsPath` is written before the editor runs so a failing run still uploads its results, and `coveragePath` is `CodeCoverage` as before. `scripts/junit_summary.py` reads the NUnit 3 XML the editor writes (`test-case` with `result`, `duration` and `failure/message`; a `label="Error"` is an error, `Skipped` and `Inconclusive` are skipped) and the job summary carries the table in place of the check run the action posted with the job token; the step no longer takes `github.token`. The action's inputs `unity.yml` never passed (`customImage`, `packageMode`, `unityLicensingServer`, `sshAgent`, `gitPrivateToken`, `chownFilesTo`, `runAsHostUser`, the docker limits, `checkName`, ...) are refused by name when set; `testMode: standalone` is refused with the reason (it needs the action's player build scripts). `game-ci/unity-test-runner` is not in `check_scan_egress.py` `ALLOWED_ACTIONS`, so the action in any workflow fails `workflow-yaml-check`. Tests: `tests/unity_test_test.sh` drives the host script against a stub docker (the pinned image, the mounts, the environment, no secret in argv or output, every refusal, the exit codes, the return step), the workflow's own run blocks against a clone of this tree with a `core.fsmonitor` and a hook planted in its `.git/config` (neither runs; the copy leaves the workspace read-only and hashed; a changed file, a new file, a wrong hash or an empty one stops each step before any script runs; the stub container writes into every mount and the copy is untouched), the symlinked and malformed paths and the container script against a stub editor (the activation, test, combining and return command lines, the redacted log, the retries); `tests/junit_summary_test.py` reads an NUnit file. The editor itself does not run here: there is no licence that activates without a credential.
- `tests/fpc_appimage_verify_test.sh` runs its probe from a script file and passes the digest and the two paths through the environment, instead of splicing them into `bash -c` text. `scripts/check_docs_coverage.py` names its backticked search string `backticked`, not `token`. No behaviour change.
- **`docker-multiarch.yml` builds the caller's image in one job and pushes it with the registry token in another.** The caller's Dockerfile and build-args ran in the job that held `packages: write` and `registry_token`, so a `RUN` step could reach the token. Now `build` (`contents: read`, no secret) builds into an OCI image layout and uploads it with a sha256 manifest, and `push` (`packages: write`, no checkout of the caller's repository) checks the layout against the manifest and each blob against its digest, then pushes it with `skopeo copy --all --preserve-digests` (new `scripts/docker_push_oci.sh`); the digest the registry reports must equal the layout's. `scripts/artifact_parts.sh` splits a file over 60 MiB into parts and checks and joins them on the other side; the `java-scan.yml` `nvd` and scan jobs use it. The `docker-refuses-what-it-must` leg of `self-test.yml` no longer names the `snyk_token` secret it checks for. Neither `docker-multiarch.yml` nor `self-test.yml:docker-refuses-what-it-must` is in `check_privileged_jobs.py` `PENDING`.
- **`cloudflare-deploy.yml` builds in one job and deploys with the token in another, using a pinned wrangler.** The caller's install and build ran in the job that held `CLOUDFLARE_API_TOKEN` and the Environment, and `deploy_command` / `wrangler_command` ran caller commands there. Now `build` (`contents: read`, no Cloudflare secret, no Environment) runs the install and build, bundles the Worker with `wrangler deploy --dry-run --outdir` (or takes the Pages directory) and uploads it with a sha256 manifest; `deploy` checks out nothing of the caller's, checks every file (`scripts/artifact_parts.sh verify`), and runs the library's wrangler (`scripts/wrangler_run.sh`) with arguments built from checked inputs (`scripts/cloudflare_wrangler.py`). The Workers lane deploys with `--no-bundle` and a checked copy of the config: `build` is dropped; every key must be on an allowlist of wrangler keys that name data (`ALLOWED_KEYS` in `scripts/cloudflare_wrangler.py`), so `containers`, `site`, `wasm_modules`, `text_blobs`, `data_blobs`, `base_dir`, `tsconfig`, `alias`, `python_modules`, `rules`, `find_additional_modules` (the deploy uploads the single-file bundle), `unsafe.capnp`, any unknown key, an assets directory outside the artifact, any `.env` / `.dev.vars` file and a source map comment naming a file outside the bundle are refused. A Pages deploy passes `--no-bundle`, so wrangler runs no esbuild on `_worker.js` (which can import any file on the runner); bundle it in `build_command`. A Pages deploy runs beside an empty `wrangler.json`, because `wrangler pages deploy` otherwise reads the first config in any parent directory. wrangler is installed by `scripts/setup_wrangler.sh`: the npm tarball's sha256 (`WRANGLER_VERSION`, `WRANGLER_TARBALL_SHA256` in `toolchain-pins.env`) and the lockfile's sha512 are checked, then `npm ci --ignore-scripts` from `scripts/wrangler/package-lock.json`. `cloudflare-build.yml` runs the same pinned wrangler for its dry run. Tested by `tests/cloudflare_deploy_split_test.sh`; `cloudflare-deploy.yml:deploy` is not in `check_privileged_jobs.py` `PENDING`.

- **`tauri-release.yml` signs macOS and Windows builds in jobs that run no caller code.** The Apple secrets and the updater key reached the macOS build step, and the updater key the Windows build step, where the app's npm and cargo scripts ran. Now `build-macos` and `build-windows` hold no secret and build with `--config` turning off the bundler's signing and updater artifacts; they upload the unsigned `.app` (one tarball) or installers with a sha256 manifest. `sign-macos` (new, `macos_sign_runner`) unpacks the app with the new `scripts/safe_untar.py`, codesigns it with the hardened runtime, builds and signs the DMG with `hdiutil`, notarizes and staples, and writes the updater bundle (`scripts/tauri_macos_sign.sh`). `sign-windows` (`windows_sign_runner`) now runs in every `windows_sign_mode` and also writes the `tauri_updater` signatures. Updater signatures come from `tauri-cli` pinned in `toolchain-pins.env` (`TAURI_CLI_VERSION=2.12.4`, `scripts/install_tauri_signer.sh`), run as `tauri signer sign` from an empty directory (`scripts/tauri_updater_sign.sh`). Both sign jobs check the artifact name before the download and every file against the manifest after it. `scripts/artifact_parts.sh` runs on macOS (no `stat -c`, `split -d` or `realpath -e`) and fails closed: a grep error, such as a malformed `PATH_RE`, refuses instead of passing. Tests: `tests/tauri_release_split_test.sh`; `tests/windows_sign_mode_test.sh` checks the new hand-off. Neither `tauri-release.yml:build-macos` nor `tauri-release.yml:build-windows` is in `check_privileged_jobs.py` `PENDING`.
- **`flutter-release.yml` builds with no secret and signs and uploads with the library's own fastlane.** The keystore, Play key, App Store Connect key and `match` secrets were in the job that ran the caller's build and its fastlane lanes. Now `build` (`contents: read`, no secret) builds and uploads the bundle and, for an App Store upload, an unsigned `.xcarchive` with a sha256 manifest. `sign-android` (new, `android_sign_runner`) strips the build's signature (`scripts/zip_strip_signature.py`), signs each `.aab` with `jarsigner` and the upload key and, with `deploy_google_play`, runs `fastlane supply` (`scripts/flutter_android_sign.sh`, `scripts/flutter_play_upload.sh`). `upload-app-store` (new, `app_store_runner`) checks the archive's bundle id, fetches the certificate and profile with `fastlane match appstore --readonly` into its own keychain, exports the IPA with `xcodebuild -exportArchive` and an `exportOptions.plist` the library writes, and uploads with `fastlane pilot upload` or `fastlane deliver` (`scripts/flutter_app_store_upload.sh`). fastlane and every gem it needs come from the library's `scripts/fastlane/Gemfile.lock` (rubygems.org only, a sha256 per gem, installed frozen by Bundler `BUNDLER_VERSION`, whose `.gem` is checked against `BUNDLER_GEM_SHA256`), installed by `scripts/install_fastlane.sh` before any secret is read and run from an empty directory with no `Fastfile`, `Appfile`, `Pluginfile` or `Gemfile` (`scripts/fastlane_run.sh`). Tests: `tests/flutter_release_split_test.sh`; `tests/flutter_release_secret_order_test.sh` now holds the build job to no secret and the sign jobs to library scripts after every toolchain step. No `flutter-release.yml` job is in `check_privileged_jobs.py` `PENDING`, which holds only `unity.yml:test`.

### Fixed

- **`tests/unity_test_test.sh` passes on a clone with a branch checked out.** Its library fixture was a plain `git clone`, so `.git/HEAD` held `ref: refs/heads/<branch>` and `lib_isolate.sh` refused it; CI checks out detached, so only local runs failed. The fixture now detaches, as `actions/checkout` does with `ref: job.workflow_sha`.
- **`tests/publication_files_test.cjs` passes on a fresh clone and in concurrent runs.** It imported the action before `@actions/glob` was installed (only a later test's `index.cjs` ran `npm ci`), so a first run failed with `ERR_MODULE_NOT_FOUND`, and two runs wiped each other's `node_modules`. The test now installs once, at start, into a private copy of the action. Refusal tests now match the refusal reason, so a missing module no longer passes as a refusal, and the cleanup step is checked. `workflow-yaml-check.yml` drops the `npm ci` that hid it.
- **`create-github-release.yml` no longer prints ``gawk: warning: escape sequence `\.' treated as plain `.'`` when it extracts the CHANGELOG section.** The step escaped each dot in the tag as `\.` and passed it with `awk -v`, which reads escapes, so gawk dropped the backslash and the dot matched any character. It now passes `[.]`. The extracted notes are unchanged for every release in this file; `tests/release_notes_extract_test.sh` runs the step under gawk and mawk.
- **`tauri-release.yml` `sign-windows` accepts the manifest `build-windows` writes.** Git Bash `sha256sum` writes binary-mode lines (`<hash> *./name`), so `artifact_parts.sh verify` refused every Windows build with "the manifest is malformed or names a path outside the artifact." `verify` now rewrites that form, and CRLF line ends, to `<hash>  ./name` in a private copy before its checks; the path, list and checksum checks are unchanged. `tests/tauri_release_split_test.sh` and a new `windows-latest` leg in `self-test.yml` (`artifact-parts-hand-off-on-windows`) run split, manifest and verify the way the two jobs do.
- **`publication-check` names the refused file and why.** The job log said only "Security check failed." It now adds one `::error` line with the file's path in the artifact (or "a file name", "release notes", "artifact or release metadata") and a fixed category such as "email-like string", "file not fully inspected" or "the checker failed with an internal error". The category comes from rerunning the two checkers with their output kept in memory; no matched value, count or snippet is printed. A refusal before any file check prints the action's fixed reason (for example "unmatched publication pattern"). The name is now checked before the content, so a printed name has passed the check.
- **`lib_isolate.sh` reads the checkout's commit from `.git/HEAD` instead of running git.** On `windows-latest` it found no git at `/usr/bin/git` or `/mingw64/bin/git`, and git.exe does not start under `env -i` anyway, so the `Isolate ci-helpers scripts` step failed every Windows job (`tauri-release.yml` `build-windows`, `build-signer-windows`). HEAD must be a regular file holding exactly `job.workflow_sha`; a symbolic ref, a `.git` file or a symlink is refused.
- **No bash 4 feature in shell code that can run on macOS `/bin/bash` 3.2.** `artifact_parts.sh` used `shopt -s globstar` and failed every macOS build with "invalid shell option name". Fixed there (find), in `wrangler_run.sh` (mapfile), `docker_push_oci.sh` and `fpc-release.yml` (`${x,,}`) and `update_pinned_actions.sh` (associative arrays, mapfile). `scripts/check_bash32.py` refuses these features in `scripts/`, `.github/` scripts and every workflow `run:`; `tests/bash32_compat_test.sh` runs `artifact_parts.sh` under macOS `/bin/bash` in `workflow-yaml-check.yml`.
- **`flutter-release.yml` `build` runs `Isolate ci-helpers scripts` from the workspace root.** The job defaults `working-directory` to `inputs.working_directory`, so with any value but `.` the step's relative `.ci-helpers-scripts/scripts/lib_isolate.sh` exited 127. `check_lib_isolation.py` now refuses a `run:` naming a library checkout in a job whose default working directory is not `${{ github.workspace }}` unless the step sets `working-directory: ${{ github.workspace }}`.
- **`publication-check` accepts a file up to 2 GiB, the shared checker's own ceiling, instead of 64 MiB.** A standard Tauri Linux AppImage (about 77 MiB) failed `Check publication files` with "Security check failed." before any content check ran. Above 64 MiB the checker streams the file and decodes executables. The checker now runs blocking (no `CI` or `GITHUB_ACTIONS` in its environment), so a file it cannot fully check (exit 3) refuses the publication instead of passing with a warning.

### Added

- `tauri-release.yml` notarizes with an App Store Connect API key when the new optional secrets `NOTARY_API_KEY` (base64 `.p8`), `NOTARY_KEY_ID` and `NOTARY_ISSUER_ID` are set: the key reaches `notarytool --key` as a 0600 file in a private directory, never argv. Without them `APPLE_ID` and `APPLE_APP_PASSWORD` still work, with a warning, since `notarytool --password` puts the password on the command line.
- `scripts/check_privileged_jobs.py` (run by `workflow-yaml-check`, tested by `tests/check_privileged_jobs_test.sh`) fails a job that runs caller code while it holds a write permission, a secret or an `environment:`. Its `PENDING` list names the jobs not yet split; an entry that passes is a finding. `auto-tag.yml` and `update-production.yml` run this library's `create_production.sh` from the verified copy, and the test fails if either is reported. See docs/SECURITY.md, Privileged Jobs.
- `scripts/check_lib_isolation.py` (run by `workflow-yaml-check`, tested by `tests/check_lib_isolation_test.sh`) fails a workflow that runs a library file from the workspace checkout, reads one through `env:`/`with:`, runs library code outside the `env -i` envelope or before checking the copy's hash, runs git on a library checkout after the step that follows it, or mounts the library into a container.
- **Diff mode for the scanners: a pull request fails only on what it adds.** New actions `gitleaks-diff` and `foxguard-diff` and reusable workflows `gitleaks-new-findings.yml`, `foxguard-new-findings.yml` and `scan-new-findings.yml` (both, as parallel jobs; `tools` names one or both and an empty, unknown or repeated name fails the run before any checkout or download). `scripts/resolve_scan_base.py` finds the base: `base_ref` (a full commit sha or a branch of the remote as `main`, `origin/main` or `refs/remotes/origin/main`; a short sha, a tag, a local branch or `HEAD` is refused, so no bare `git rev-parse <name>` runs), else a `pull_request` event's base commit (`pull_request_target` is refused: its checkout is the base branch; call the workflow from `pull_request`), else a push's `before` when it is an ancestor of `HEAD`, else the default branch (a new branch, or a force push), and prints the merge base of it and `HEAD`; a base that is not in the repository, no merge base or an empty range fails the run. Gitleaks runs `git --log-opts=<merge-base>..HEAD`, so a secret added and removed inside the review is found and one already on the base is not reported; Foxguard runs `diff` against the merge base with the review's identical-content moves inside `scan_path` (renames and swaps) applied, and none under a non-empty config (`foxguard-diff/rename_base.py`, which writes that commit under the runner's temporary directory, not into the caller's repository), so a finding whose lines move or whose file is only moved is not new, while an edited move or a copy is a new file, and the step fails when a `.gitignore` or `.ignore` is a link or when the head tree's `.gitignore`, `.git/info/exclude` or `.ignore` names a changed file (foxguard would skip it, and the review controls those files; an ignore edit that hides no changed file passes), and every changed regular file is also copied, base and head, to neutral paths (`f<i>/<name>`, which keeps name-picked languages such as `Dockerfile.dev` and `nginx.conf`, and `g<i>/file.<ext>`) in a repository under the runner's temporary directory and scanned there in one call (`foxguard-diff/neutral_tree.py`; foxguard skips hidden paths, `vendor/`, `build/`, `node_modules/`, `dist/` and names such as `a.min.js`, some even when named and on the base side too, so a new finding there was missed and an old one in an edited vendored file was reported as new), a reviewed config's ignore paths follow each changed file to its copy, a changed file over foxguard's 1 MiB `--max-file-size` or one it skips as minified (a line over about 2000 characters) or as binary or non-UTF-8, or that it cannot parse, fails the step (a UTF-16 or UTF-32 file with a byte order mark is copied as UTF-8 first when no character past ASCII has an ASCII byte, so a mark before plain ASCII stays raw and fails; a base copy that does not parse passes; `allow_unscanned`, an input of the action and both workflows, lists glob patterns from the repository root (case-sensitive UTF-8 text, `*`, `?` and `**` only, an empty, absolute, `.`/`..`, `-`-led, backslashed or `/`-ended entry fails before the scan) whose changed files are exempt from that refusal only: they are scanned in a second neutral repository, their findings still fail, and the step prints how many matched, no paths; a copy whose name Windows reserves, `COM` and `LPT` with a superscript 1, 2 or 3 included, gets a `_` prefix), `scan_path` is passed after `--` and one starting with `-` is refused (also in `foxguard-scan` and `gitleaks-diff`), and a review that only deletes may leave nothing to read and still pass. Both read their configuration from the merge base, never from the tree under review. gitleaks reads the scanned tree's `.gitleaksignore` beside the one it is given, so `gitleaks-diff` and `gitleaks-scan` now fail when that file differs from the base commit's (added, extended, or a link); before this a pull request could add a `.gitleaksignore` naming its own leak and pass. The workflows check the caller out with full history under `repo/` and the library at `job.workflow_sha`. A failure names the tool and the branch and links https://nikolareljin.github.io/leak-lock/; nothing else is logged. The install steps of `gitleaks-scan` and `foxguard-scan` moved to `scripts/install_gitleaks.sh` and `scripts/install_foxguard.sh`, shared with the diff actions, and the foxguard digests moved from the action into `scanner-pins.env`; `prepare_rules.py` and `prepare_config.py` read `REVIEWED_REF` as the commit to take configuration from. Tests: `tests/scan_diff_test.sh` (base resolution and both `run.sh` with a stand-in scanner), `tests/scan_tools_test.sh`, and the `*-new-findings-defaults-can-pass`, `gitleaks-diff-refuses-what-it-must` and `foxguard-diff-refuses-what-it-must` legs of `self-test.yml`, on repositories built at run time by `tests/scan_diff_fixture.sh`, with a check that the failing log holds no fixture path, rule id or key material. `check_scan_egress.py` covers the new workflows and `*-diff` actions.

### Notes

- Breaking for callers of `cloudflare-deploy.yml` and `cloudflare-build.yml`: the inputs `deploy_command` and `wrangler_command` (`cloudflare-build.yml` has only `wrangler_command`) stay declared but no longer run anything: a run that sets one fails with a message (`deploy_command` names `build_command`, `command` and `deploy_args`; `wrangler_command` says to drop it and, in `cloudflare-deploy.yml`, to pass flags through `deploy_args`). `deploy_args` is checked word by word against an allowlist (Pages: the directory first, then `--project-name`, `--branch`, `--commit-hash`, `--commit-dirty`, `--skip-caching`; Workers: `--name`, `--compatibility-date`, `--compatibility-flag(s)`, `--keep-vars`, `--dispatch-namespace`, `--tag`, `--message`); a flag given twice is refused, except `--compatibility-flag(s)`. `wrangler_version` defaults to empty and accepts only the pinned version (4.154.0, Node 22 or later; the library installs Node 24 for it). `cloudflare-deploy.yml` gains a `build` check (`<caller job> / build`) before `deploy`, a `deploy_runner` input (default `ubuntu-latest`, needs `/usr/bin/python3` 3.11 or later), and one artifact per run, `cloudflare-deploy-<run id>-<attempt>-<random>`, kept one day. `build_command` no longer sees the Environment's variables or secrets, only repository ones. With no `config_path` or `config_glob`, the Workers lane uses `wrangler.json`, `wrangler.jsonc` or `wrangler.toml` in `working_directory` and fails when there is none; `pages deploy` refuses both inputs. The outputs `deployed`, `environment`, `version` and `url` are unchanged; `version` now comes from the `build` job.
- Breaking for callers of `docker-multiarch.yml`: the `build-push` job is replaced by `build` and `push`, so a required check named `<caller job> / build-push` becomes `<caller job> / build` and `<caller job> / push`. New inputs `runner` and `push_runner` (default `ubuntu-latest`); the push runner needs `skopeo` in `/usr/bin` or `/bin` (the token step's PATH holds nothing else), which GitHub's Ubuntu images ship. Each run stores one artifact, `docker-multiarch-<run id>-<attempt>-<random>`, kept one day. `image_name` is lowered (a GitHub owner such as `Owner/Repo` becomes `owner/repo`) and must then be a `registry/name`, and `tag` a valid image tag, checked before anything is pushed. The outputs `image_digest` and `image_ref` now come from the `push` job; `image_ref` holds the lowered name. The registry login is stored in a 0700 directory under `RUNNER_TEMP`, removed at the end of the job, not in `$HOME/.docker`.
- Breaking for callers of `auto-tag.yml` (`update_production_tag: true`), `auto-tag-release.yml` and `update-production.yml`: a repository's own `scripts/create_production.sh` is no longer run, so local changes to it have no effect in these workflows; the tag job no longer requires the script or initialises submodules, and the `Bootstrap script-helpers` and `Detect script flags` steps are gone. `--allow-prerelease --allow-rollback` are always passed by `update-production.yml`.
- Breaking for callers of `java-scan.yml` with `dependency_check_command`: drop `-DnvdApiKey=$NVD_API_KEY` from the command, since `NVD_API_KEY` is no longer set in the scan job. The command reads the data from `DC_DATA_DIR`, and `MAVEN_ARGS` carries `-DdataDirectory=$DC_DATA_DIR -DautoUpdate=false` (Maven 3.9 or later reads it). Use dependency-check-maven 13.x so the data format matches the pinned CLI. New job `nvd`, new input `nvd_runner` (default `ubuntu-latest`), new artifact `java-scan-nvd-<run id>-<attempt>-<random>` (retention 1 day). The scan job now `needs: nvd` and gains the three library steps (reserve, checkout, commit check) before its first caller step. The `nvd` job is skipped without `dependency_check_command`, so every call gains a `<caller job> / nvd` check.
- Upgrade notes for callers of `tauri-release.yml`, `flutter-release.yml`, `release-build.yml`, `docker-multiarch.yml`, `cloudflare-deploy.yml`, `deploy.yml`, `go-deploy.yml`, `pages.yml`, `pnpm-pages.yml`, `java-scan.yml` and `unity.yml`: the release, deploy and publish jobs run with no cache and are slower by the toolchain download, the dependency fetch and, for Rust, the full build; nothing else changes. `tauri.yml` and `tauri-scan.yml` no longer cache `target/`, so each run compiles from the fetched registry; the key has a new shape, so the first run after upgrading misses. `unity.yml`'s `cache` input has no effect and logs a warning when `true`; a run that relied on a warm `Library` now imports cold, within the default `timeout_minutes` of 60. `docker_build.sh` keeps `CACHE_FROM`, `CACHE_TO` and the `ACTIONS_*` variables for a caller's own steps; the workflow passes none.
- Upgrade notes for callers of the release workflows: the release steps print `Creating release`, `Updating release` or `nothing to change` and `Uploaded N file(s)` in place of the action's log. A `files` pattern that matches nothing is still a warning unless the workflow sets `fail_on_unmatched_files` (rust-release-tarballs does). The step has no outputs the workflows read; `url` and `upload_url` are written for a caller's own steps.
- Upgrade notes for callers of the pnpm presets and `cloudflare-build.yml` / `cloudflare-deploy.yml` with `package_manager: pnpm`: the version rules are unchanged (`pnpm_version`, else `devEngines.packageManager`, else `packageManager`; a disagreement refuses), so a repository with a `packageManager` field keeps passing the same version in `pnpm_version` or sets it to `""`. The job gains three steps before `Setup pnpm` (a reserve check, a sparse checkout of this library at the workflow's commit, a commit check) and refuses to run when the caller's tree already holds `.ci-helpers-scripts`. pnpm is downloaded by corepack from registry.npmjs.org as it was by the action; a `packageManager` hash is now checked on that download. A runner whose Node is 25 or newer has no corepack and fails at `Setup pnpm` with the message saying so; the presets run `Setup pnpm` before `actions/setup-node`, on the image's Node.
- Upgrade notes for callers of the Rust and Tauri workflows: `rust_toolchain` and `rust_components` take the same values; `Setup Rust` is a script step with the same three library steps before it, and the job's `CARGO_HOME`, `CARGO_INCREMENTAL=0` and `CARGO_TERM_COLOR=always` are set as before. A self-hosted runner without rustup now installs `rustup-init` 1.29.3 from static.rust-lang.org after a sha256 check, instead of piping `sh.rustup.rs` to `sh`; an architecture other than x86_64 or aarch64 fails with a message, where the action would have installed. The Tauri cache is `actions/cache/restore` and `actions/cache/save` on the cargo registry and git checkouts only: the first run after upgrading misses (new key shape), `target/` is built on every run, `tauri-release.yml` caches nothing and runs `cargo install tauri-cli` on every run, and the cache is saved right after `cargo fetch`, before the build, when the key missed.
- Upgrade notes for callers of `flutter-release.yml` with `deploy_google_play` or `deploy_app_store`: `ruby_version` is limited to what the runner's tool cache holds (Ruby 3.2, 3.3, 3.4 and 4.0 on the hosted Ubuntu, macOS and Windows images; `3.4`, the default, resolves on all three), nothing is downloaded, and a version the cache lacks fails `Setup Ruby` with the list; a self-hosted `runner` needs its Ruby under `$RUNNER_TOOL_CACHE/Ruby`. Each job that runs Ruby gains three steps before `Setup Ruby` (a reserve check, a sparse checkout of this library at the workflow's commit, a commit check). Gems are no longer cached (the action's `bundler-cache` is gone): the library's pinned fastlane is installed on every run. A missing secret is reported after Ruby and fastlane are installed, not before.
- Upgrade notes for callers of `docker-multiarch.yml`: apart from the job split, the new runner inputs and the `image_name` check in the breaking note above, the inputs, the `registry_token` secret and both outputs are unchanged, and the image is built, tagged, pushed and attested as before (with no Actions layer cache, see above). Each job gains the three library steps (reserve, checkout, commit check) and refuses to run when the caller's tree already holds `.ci-helpers-scripts`. A registry on Amazon ECR, which the login action served by exchanging an access key, now fails at `Log in to registry` with the message saying to pass the output of `aws ecr get-login-password` as `registry_token`. QEMU comes from `tonistiigi/binfmt` at the digest pinned here, not the floating `latest`, and the builder runs BuildKit v0.34.2 at a pinned digest rather than `buildx-stable-1`; a newer release reaches callers through a release of this library. The builder has no `--buildkitd-flags` (the action set none either at this version). A self-hosted runner without the buildx plugin fails at `Set up Docker Buildx`, where the action installed buildx from GitHub releases. The build log shows the full `docker buildx build` command with build-arg values masked.
- Upgrade notes for callers of `godot.yml`, and of `ci.yml` / `pr-gate.yml` with `godot_version`: only `4.3.0` and `4.7.2` install until the pins move; any other `godot_version` fails at `Setup Godot` naming those two, where the action downloaded whatever github.com served. The `4.3.0` default is unchanged. The job gains three steps before `Setup Godot` (a reserve check, a sparse checkout of this library at the workflow's commit, a commit check) and refuses to run when the caller's tree already holds `.ci-helpers-scripts`. The editor is under `~/godot` and linked at `~/bin/godot`, as before; `GODOT` and `GODOT4` are set as before. A Linux arm64 or Windows arm64 runner has no pin and fails, where the action would have installed. The downloaded archive is now cached (`actions/cache/restore` and `actions/cache/save`, off with `cache: false`); the editor is extracted fresh on every run.
- Upgrade notes for callers of `ci.yml`, `pr-gate.yml` and `release-build.yml` with `flutter_version` or `flutter_channel`, and of `flutter-release.yml`: an empty `flutter_version` with `flutter_channel: stable` (the release workflow's default) installs Flutter 3.47.9, the pinned release, instead of whatever is stable on the day; set `flutter_version` to pick another release, or `3.47` for the newest of a line. `beta` and `dev` resolve as before; `master` and `main` now fail at `Setup Flutter` (they were git clones with no digest). The SDK is under `$RUNNER_TOOL_CACHE/flutter/<channel>-<version>-<arch>` as before; `FLUTTER_ROOT`, `PUB_CACHE` and PATH are set as before. The jobs gain the three library steps before `Setup Flutter` (in `flutter-release.yml` on every run, not only for store deploys) and refuse to run when the caller's tree already holds `.ci-helpers-scripts`. `ci.yml` and `pr-gate.yml` now cache the downloaded archive with `actions/cache/restore` and `actions/cache/save` when `cache` is on (the action's cache was off) and extract the SDK fresh on every run; `release-build.yml` and `flutter-release.yml` use no cache: the archive is downloaded and checked on every run. `jq` must be on the runner (every hosted image has it; a self-hosted `runner` needs it).
- Upgrade notes for callers of the PHP workflows (`php.yml`, `php-scan.yml`, `laravel.yml`, `pimcore.yml`, `pimcore-bundle-check.yml`, `wp-build.yml`, `wp-phpunit.yml`, `wp-plugin-check.yml`, and `ci.yml`, `pr-gate.yml`, `deploy.yml`, `release-build.yml` with `php_version`): `php_version` must be `X.Y` (`8.4`); `latest`, `nightly` and `8.4.1`, which the action accepted, now fail `Setup PHP` with a message. Only an Ubuntu or Debian runner is supported (every preset defaults to `ubuntu-latest`); on Debian, or any runner whose os-release names no Ubuntu release, only a version its own sources hold installs, since the ondrej/php PPA builds for Ubuntu only, and an Ubuntu derivative gets the PPA suite from `UBUNTU_CODENAME`; macOS and Windows runners fail at that step, where the action installed. A version comes from apt: 8.3 on `ubuntu-24.04` from the image, every other version from the ondrej/php PPA, so a self-hosted runner needs apt access to `ppa.launchpadcontent.net` and `keyserver.ubuntu.com`, and a version the PPA does not build for the runner's Ubuntu fails with a message; when the PPA has no suite for that Ubuntu at all, its source and key are removed again so later `apt-get update` steps in the job still work. The extension set is the action's default set as Ubuntu packages (no imagick, redis, memcached or other PECL builds; a project that needs one installs it in its own step), Xdebug is enabled for coverage by default as before, and opcache JIT is not switched on (the action wrote `opcache.jit=1235` into every php.ini). Composer is 2.11.1 until the pin moves, not whatever getcomposer.org served that day, and no GitHub token is written to Composer's `auth.json`: a `composer install` that hits the GitHub API rate limit sets `COMPOSER_AUTH` in the caller's job. The workflow jobs gain three steps before `Setup PHP` (a reserve check, a sparse checkout of this library at the workflow's commit, a commit check) and refuse to run when the caller's tree already holds `.ci-helpers-scripts`; the WordPress and Pimcore presets move that checkout to `$RUNNER_TEMP` before anything packages or checks the tree, as they do with script-helpers. `Setup PHP` takes longer where the PPA is needed (an `apt-get update` and the package downloads, no cache).
- PHP jobs default to `ubuntu-24.04`: `runner` defaults to it in `php-scan.yml`, `laravel.yml`, `pimcore.yml`, `pimcore-bundle-check.yml`, `wp-build.yml`, `wp-phpunit.yml` and `wp-plugin-check.yml`, and `ci.yml`, `pr-gate.yml`, `deploy.yml` and `release-build.yml` (and `php.yml` through `ci.yml`) run `runner: ubuntu-latest`, the default, on `ubuntu-24.04` when `php_version` is set; any other runner is kept. Why: `ubuntu-latest` is 26.04, the ondrej/php PPA has no suite for it yet, and its own sources lack most versions. A caller that passes `runner` keeps it, except that `ubuntu-latest` with `php_version` on the generic workflows still means `ubuntu-24.04`. `scripts/check_php_runner.py` (run by `workflow-yaml-check.yml`, tested by `tests/php_runner_gate_test.sh`) refuses a PHP job that defaults to `ubuntu-latest`. Switch back when the PPA ships a 26.04 suite.
- Upgrade notes for callers of `unity.yml`: every input and secret is unchanged except `cache`, whose default is now `false` and which has no effect, and the results artifact holds the same NUnit XML and editor logs. The editor version must have a line in this library's `toolchain-pins.env` (`6000.0.23f1` has one); any other version fails `Run Unity tests` with the `docker buildx imagetools inspect` command and the `UNITY_EDITOR_IMAGE_<version>=...` line to add in a pull request here, before anything is pulled or billed. The job gains the three library steps (reserve, checkout, commit check) and refuses to run when the caller's tree already holds `.ci-helpers-scripts`. The runner must be Linux with docker; a macOS `runner` fails at `Run Unity tests` with the message (the action failed there too, after the checkout). From the workspace, only the project directory, the artifacts directory and `CodeCoverage` are mounted into the editor's container, where the action mounted the whole workspace: a package the manifest references by a `file:` path outside `project_path` is not visible to the editor, and such a project sets `project_path` to a directory holding both. Test results appear on the job summary page, not as a `Test Results` check run; a branch protection rule that required that check must drop it. A failing test now fails the `Run Unity tests` step with exit 2 (the action, given the job token, reported through the check run instead). The licence is returned by its own step after the tests, whatever they did; the editor log of the test run is printed as before, the activation log only on failure, redacted.
- Upgrade notes for callers of `pnpm.yml`, `pnpm-cypress.yml` and `pnpm-playwright.yml` with `upload_test_results: true`: the test results appear on the job summary page, not as a check run on the pull request; the `Tests<suffix>` check run no longer exists. A branch protection rule that required it must drop it. The `report` job checks this library out at the workflow's commit and refuses to run when that commit cannot be verified; before, with `continue-on-error` on every step, the job could not fail.
- Breaking for callers of `tauri-release.yml`: new jobs `sign-macos` (always) and `sign-windows` (now in every mode), so required checks gain `<caller job> / sign-macos`; `release` needs `sign-macos`, `sign-windows` and `build-linux`. New jobs `build-signer-macos` (with `macos_updater_sign`) and `build-signer-windows` (with `tauri_updater`) build the pinned `tauri-cli` with no secret; the sign jobs run that verified binary and no cargo. New inputs `macos_sign_runner` (default `macos-latest`), `windows_sign_runner` (default `windows-latest`), `macos_entitlements` and `macos_updater_sign`. The bundler no longer signs: `bundle.macOS.signingIdentity`, `bundle.macOS.entitlements`, `bundle.windows.signCommand` and `certificateThumbprint` in `tauri.conf.json` have no effect and `beforeBundleCommand` runs only in the build job. The DMG is made by `hdiutil` (the app and an `/Applications` link; a custom DMG background or layout from `tauri.conf.json` is not applied) and named `<Name>_<CFBundleShortVersionString>_universal.dmg`. App and installer names must be letters, digits, space and `._+-`. With `tauri_updater`, the `.msi.sig` and `-setup.exe.sig` files are now published beside the installers. The build artifacts are `tauri-<macos|windows>-build-<run id>-<attempt>-<random>`, kept one day; `tauri-windows-unsigned` is gone.
- Breaking for callers of `flutter-release.yml`: the job `flutter_release` is replaced by `build`, `sign-android` (when `build_android`) and `upload-app-store` (when `deploy_app_store`), so a required check named `<caller job> / flutter_release` becomes `<caller job> / build` plus the others. The inputs `fastlane_android_lane` and `fastlane_ios_lane` are removed, and the inputs `android_sign_runner` (default `ubuntu-latest`, needs `/usr/bin/python3`) and `app_store_runner` (default `macos-latest`) are new: custom lanes no longer run for upload, and the app's `Fastfile`, `Appfile`, `Matchfile`, `Pluginfile` and `Gemfile` are not read. `deploy_google_play` needs `build_android: true`, `android_package_name` and the four keystore secrets, and takes `google_play_track` (default `internal`) and `google_play_release_status` (default `completed`); metadata, images and changelogs are not uploaded. `deploy_app_store` needs `ios_bundle_id`, `ios_team_id`, `match_git_url` and `match_password`; the build runs `ios_archive_command` (default `flutter build ipa --release --no-codesign`) and stages `ios_archive_path`, the profile must be match's `match AppStore <bundle id>`, an app with extensions is not supported, and `app_store_destination` picks `testflight` (default) or `app_store` (no review submission). The build job gets no keystore and writes no `android/key.properties`; `sign-android` re-signs the `.aab` with `jarsigner`; with the four keystore secrets set, an `.apk` fails `sign-android` (it needs `apksigner`), so build an app bundle; and `android_artifact_name` is uploaded by `sign-android`. Each run stores one artifact, `flutter-release-build-<run id>-<attempt>-<random>`, kept one day.

## 2026-11-09 — v0.50.0

### Changed

- **Scanners run from pinned binaries, and scan jobs send nothing out.** `aquasecurity/trivy-action` is gone from `trivy-scan.yml`, `.github/actions/trivy-scan`, `docker-scan.yml` and `docker-multiarch.yml`: each downloads the Trivy release pinned by version and sha256 in the new `scanner-pins.env` (`scripts/install_trivy.sh`, digests checked against the release checksums, GitHub's asset digests and cosign), fetches the vulnerability database in its own step and scans with `--skip-db-update --offline-scan --disable-telemetry --skip-version-check` (Trivy otherwise reports usage to Aqua on every run). The reusable workflows check the library out at `job.workflow_sha` for the installer, as `gitleaks-scan.yml` already did. A SARIF report now holds the requested `severity` only (the action dropped the filter for SARIF). `go-scan.yml` builds gosec with `go install` at the version in `scanner-pins.env` and runs it in `working_directory`, in place of the `securego/gosec` container action. `gitleaks-scan` reads its digests from `scanner-pins.env` instead of a table of its own. Snyk is disabled in `docker-scan.yml`: it is a cloud service, so `run_snyk: true` now warns and writes a summary line, the `snyk_token` secret is never read, and the `docker run` of `snyk/snyk` is gone; the inputs stay so callers keep parsing. New gate `scripts/check_scan_egress.py`, run by `workflow-yaml-check.yml`, fails a scan workflow or action on a `uses:` that is not canonical (lowercase, no empty, `.` or `..` segment, 40-hex pin; mixed case and odd paths are refused, not normalised) or is outside `actions/*`, `github/*`, this library (`nikolareljin`, or the fork's owner) and local paths (four named toolchain installers excepted), a run line that starts a docker, podman or nerdctl container without an `@sha256:` image, an `actions/checkout` without `persist-credentials: false`, `secrets: inherit`, a write permission other than `security-events` or `issues`, or `security-events: write` with no SARIF upload; and any workflow or action under `.github` that starts Trivy without `--disable-telemetry --skip-version-check`. Tests: `tests/install_trivy_test.sh`, `tests/scan_egress_test.sh`, `tests/gitleaks_pinned_digest_test.sh`.
- Keep security diagnostics local and refuse scanner output before commit, push, or publication.
- Use the current 0.62.0 helper base with private diagnostic markers and native report format checks.
- Update the Ruby setup action and compatible action pins. Use maintained Ruby 3.4 by default for Flutter store deployment; callers can override `ruby_version`.

### Added

- **`foxguard-scan` action and `foxguard-scan.yml` reusable workflow.** Foxguard 0.14.1 is downloaded by pinned release tag and checked against a sha256 held in the action for each of its five binaries (linux and macos on x86_64 and aarch64, windows on x86_64); a mismatch, a missing digest or a version without `foxguard_sha256` refuses to run. Inputs: `scan_path`, `severity` (default `medium`), `config_path`, `fail_on_findings` (`false` refused), `foxguard_version`, `foxguard_sha256`. No report, SARIF or artifact; a failure names Foxguard and the branch, links https://nikolareljin.github.io/leak-lock/ and says what to run locally. Configuration is read from the pull request's base commit, never from the tree under review, and a config with a `baseline` key at any depth (parsed, not grepped) is refused. The vetted copy is written beside the caller's config under a temporary name and removed on exit, so `scan.ignore_rules[].path` and `secrets.exclude_paths` resolve as they would in place. A scan that reads no file fails. `foxguard-scan.yml` checks the action out at the workflow's own commit, as `gitleaks-scan.yml` does, with the caller's repository under `repo/` beside it; the action refuses to run from inside the tree it scans. Tests: `tests/foxguard_pinned_digest_test.sh`, `tests/foxguard_no_publication_test.sh`, and the `foxguard-*` legs of `self-test.yml`. `check_scan_publication.py` refuses `fail_on_findings: false` on any scanner step, not only Gitleaks.
- Check artifact files, release assets and release notes before upload. Upload only validated snapshots; failed checks cannot be bypassed by `always()`.

### Notes

- Upgrade notes for callers of the scan workflows:
  - `docker-scan.yml` ignores `run_snyk: true` and `snyk_token` and emits a warning; Snyk is a cloud service and does not run here. The inputs still parse, so no caller change is needed; set `run_snyk: false` to silence the warning.
  - `trivy-scan.yml` and `.github/actions/trivy-scan` write a SARIF report that holds only the findings at the requested `severity`. A code-scanning view that counted lower severities from the SARIF shows fewer alerts.
  - The Trivy vulnerability database is downloaded on every run (ghcr.io, with Trivy's mirror as fallback) and is not cached between runs, so a scan job takes longer by that download. A runner that can reach neither fails at the download step, not inside the scan.

## 2026-11-07 — v0.49.0

### Added

- **`security-weekly.yml` fails when GitHub announces the retirement of a pinned Ubuntu runner image.** `rust-release-tarballs.yml` builds its Linux binary on `ubuntu-22.04` for an old glibc, and the Tauri workflows default to `ubuntu-24.04`. GitHub retires images on its own schedule, and nothing here noticed until a job could not start. New `scripts/check_runner_retirement.sh` finds every `ubuntu-NN.NN` (and `-arm`) label in the workflow and action YAML, outside comments, and searches `actions/runner-images` for an Announcement issue that names the version and says the image is being deprecated, unsupported, retired or removed as an environment. One that does fails the new `Runner Image Retirement` job with the announcement and each `file:line` that pins it, and `Report Failure` opens or comments on the `security-weekly` tracking issue as it does for the other weekly jobs. A title that names several versions counts for each. An announcement that removes one tool from the image does not count, and a failed lookup fails. Each run first checks that the search still finds GitHub's Ubuntu 20.04 retirement announcement (actions/runner-images#11101) and fails if it does not, so a renamed label or reworded title cannot make it pass forever. `--list` prints the pins and asks nothing. Test: `tests/check_runner_retirement_test.sh`, run by `workflow-yaml-check.yml`.

## 2026-11-06 — v0.48.0

### Fixed

- **A Dependabot action bump passes the pin check.** Dependabot moves a pin's SHA and leaves its `# vX.Y.Z @ date` comment, so `update_pinned_actions.sh --check` resolved the old tag, reported STALE and failed every such pull request (https://github.com/nikolareljin/ci-helpers/pull/333). New option `--allow-newer-tag`: a pin whose SHA is the commit of a release tag of the same repository, newer than its comment and of the same shape (`v7` moves to `v8`, not `v8.0.2`), is reported NEWER, counted apart from OK, and does not fail. An unknown SHA, a branch commit, an older tag, a pre-release or a branch in the comment stay STALE; a failed tag listing is a warning and fails. `workflow-yaml-check.yml` (except a pull request whose head ref starts with `release/`), `security-weekly.yml` and `auto-tag-release-push.yml` on the merge of a non-release pull request pass the option, so a merged bump does not fail them. A release branch pull request, a release merge, a push `auto-tag-release-push.yml` cannot place and `production-branch.yml` run without it, so the comment must be corrected before a release. A plain run (no `--check`) used to move such a SHA back to the comment's tag, undoing the bump; it now moves the comment to the tag and today's date and keeps the SHA. It also moves the comment when the comment's tag is deleted upstream, and warns and leaves the line when a version comparison fails or the SHA is a newer release of another shape (`# v1` at `v2.0.0`, no `v2` tag). A strict failure in `auto-tag-release-push.yml` points at the recovery in `docs/RELEASE_RC_PR.md`: a new pull request from `release/X.Y.Z`. Test: `tests/update_pinned_actions_newer_tag_test.sh`.
- **`docs_site.sh clean` removes `--venv` only when it is a virtualenv.** It ran `rm -rf` on the value, so `clean --venv "$HOME"` deleted the home directory. A path with no `pyvenv.cfg`, with anything at its top level that the virtualenv tools do not create, or that cannot be listed, now exits 2 and nothing is removed. An empty directory is still removed, and for a symlink only the link is.
- **`rust_release_build.sh`, `rust-release.yml` and `rust-release-tarballs.yml` refuse a binary name or Linux alias that is not a plain name.** These name files under the output directory, so `../x` wrote outside it. The script exits 2 and the workflows fail the build step. A caller passing a name with a space, a shell character or a non-ASCII letter must rename it.

### Changed

- **`vendor/script-helpers` 0.61.1 -> 0.61.2**, and the 16 workflow `ref:` pins with it. Two caller-visible changes. `wp-plugin-check.yml` with `fail_on_findings: true`: a `wp plugin check` run that exits non-zero and reports no errors now exits 5; the exit code was logged and ignored, so a run that broke after printing `Success:` or only warnings passed. `wp-phpunit.yml`: `wp_tests_dir` and `wp_core_dir` are compared as physical paths and refused (exit 2) when they are, or contain, the working directory, the plugin or `$HOME`, or hold a `.` or `..` component; the defaults `/tmp/wordpress-tests-lib` and `/tmp/wordpress` pass as before. The other upstream changes (`--` before paths in `cp`, `mv`, `rm`, `cat` and `head`; `http_probe_json`, `http_check_key` and `cloudflare_smoke_test` contact only `http://` and `https://` URLs; `refresh_private_names.sh` owner validation) are in code these workflows do not run from the vendored copy, or do not change a run with valid input.
- **`ruby/setup-ruby` v1.334.0 -> v1.335.0** in `flutter-release.yml`, replacing https://github.com/nikolareljin/ci-helpers/pull/333, which moved the SHA but left the comment on v1.334.0, so `update_pinned_actions.sh --check` failed. Upstream adds Windows builds of Ruby 3.3.13, 3.4.12 and 4.0.9 only.
- **The self-test runs real Plugin Check on a clean plugin and on one with an error.** The existing fixture has warnings, so the bare success report was never exercised and a clean plugin exited 5 until a consumer found it. `self-test-web.yml` now requires exit 0 with a `Success:` report for `tests/fixtures/wp-check-clean` and exit 4 for `tests/fixtures/wp-check-error`.

## 2026-11-06 — v0.47.1

### Fixed

- **`wp-plugin-check` passes a findings-free scan.** The vendored
  script-helpers moves 0.59.0 → 0.61.1, picking up the report-parser
  fix: a clean `wp plugin check` prints a bare `Success:` line, which
  older parsers rejected as invalid JSON and exited 5 — a perfectly
  clean plugin could never pass with `fail_on_findings: true`. All 16
  workflow pins move with the vendored copy, as the pin check requires.
- **Refresh stale third-party action pins** (`trivy-action`,
  `action-gh-release`) to their current upstream SHAs.
## 2026-10-28 — v0.47.0

### Changed

- **gitleaks-scan verifies against digests held in the action** (audit Low
  L2): the six v8.30.1 archive digests (linux, darwin, windows; x64, arm64)
  are pinned in the action, taken from that release's `checksums.txt` and
  matching GitHub's asset digests. The action no longer downloads
  `checksums.txt`, which came from the same release as the archive and so
  proved only that the download was intact. Another `gitleaks_version` needs
  the new `gitleaks_sha256` input (also on `gitleaks-scan.yml`), or the step
  fails; it takes the bare digest or the whole `checksums.txt` line, and
  anything that is not 64 hex characters is refused by name. Test: `tests/gitleaks_pinned_digest_test.sh`. E119 step 8.
- **gitleaks-scan runs on Windows.** Git Bash's `sha256sum` prefixes the
  hash with `\` when the path has a backslash, as a Windows `RUNNER_TEMP`
  does, so every Windows run failed with a checksum mismatch. The archive
  is hashed from stdin. Self-test `gitleaks-pins-match-each-platform`
  installs the pinned binary on linux arm64, macOS arm64 and x64, and
  Windows x64; on Windows arm64, Git Bash reports `x86_64`, so the x64 zip
  is the one verified and run.

- **WordPress test sites get a random admin password** (audit Lows L6,
  L7): `admin_password` on `wp-plugin-check` (workflow and action) and
  `wp_admin_password` on `php-scan` default to `""`, which generates a
  32-hex password per run; the old default `admin` was public. A value
  passed in is still used, and is still shown with the run's inputs. Nothing
  in these workflows logs in afterwards. `docs/workflows.md` says which
  runners are safe for pull-request events: GitHub-hosted, or self-hosted
  ones destroyed after each job. Test: `tests/wp_admin_password_test.sh`
  runs the three install steps with stub tools. E119 step 8.

- **Four silent passes fail now** (audit Lows L1, L3, L4, L5):
  - `go-deploy`: a missing `extra_files` entry fails the deploy before
    anything is copied; it used to warn and report success without the
    file. `allow_missing_extra_files: true` keeps the old skip.
  - `release-rc-pr`: a permission `403` fails a caller's job; it used to
    warn and go green, so a release PR that never opened went unnoticed.
    `soft_fail: true` keeps the warning. ci-helpers' own run on `create`
    still warns: its release script opens that PR.
  - `production-branch` and `security-weekly` fail when
    `git submodule update` fails, instead of running the pin checks on a
    half-populated tree. The caller-side workflows (`deb-build`,
    `rpm-build`, `homebrew-package`, `auto-tag`, `update-production`)
    still continue, since a caller's private submodule may not be
    fetchable, but print a warning.
  - `go-release` and `release-build` set `cache: false` on `setup-go`, so a
    release build restores no module cache another run wrote.

  Tests: `tests/go_deploy_extra_files_test.sh` and
  `tests/release_rc_pr_soft_fail_test.sh` run the real step scripts with
  stubbed `ssh`/`rsync` and a mocked API. E119 step 8.

- **zizmor gates every PR on all its audits.** `scripts/check_zizmor.sh`
  (zizmor 1.16.3, pinned by digest) replaces `check_token_exposure.sh`,
  which failed on two audits only. It fails on any finding except a
  template-injection of `inputs.<name>_command`, which is shell code by
  design; the `workflow-yaml-check` job is now `zizmor`. The 14 findings it
  found are fixed or marked:
  - `gitleaks-scan` passed the binary path through `GITHUB_ENV`, which
    every later step of the caller's job also received. It is the action
    output `gl_bin` now, and `GL_BIN` is no longer set after the action: a
    caller step that ran `"$GL_BIN"` reads
    `${{ steps.<id>.outputs.gl_bin }}` instead.
  - `self-test.yml` read three `steps.*.outcome` inline; they go through env.
  - `windows-sign` writes signing values to `GITHUB_ENV` only with
    `export_env: "true"`, by design; those two steps carry
    `# zizmor: ignore[github-env]`.
  - `docker-multiarch` passes `context` to `docker/build-push-action`,
    whose Dockerfile runs caller code anyway; marked
    `# zizmor: ignore[template-injection]`.
  - Dependabot waits 7 days after a release before proposing it
    (`cooldown`).

  Test: `tests/check_zizmor_test.sh` plants a persisted token, a job with
  no permissions and a spliced text input, and checks `*_command` passes.
  E119 step 8; actionlint already gates every PR.

- **Action pins bumped** (the eight open Dependabot PRs, 316-323):
  `actions/setup-python` v7.0.0 -> v7.1.0, `github/codeql-action`
  (`init`, `analyze`, `upload-sarif`) v4.39.0 -> v4.39.1, `ruby/setup-ruby`
  v1.329.0 -> v1.334.0, `securego/gosec` v2.29.0 -> v2.30.0,
  `docker/login-action` v4.6.0 -> v4.7.0. 20 pins in 16 files. Dependabot
  changed only the SHA; the `# <tag> @ <date>` comments now name the new
  tag, so `update_pinned_actions.sh --check` resolves the pin it checks.
- **`rust-release.yml`: `apt_packages` takes package names only.** The list
  now goes to `apt-get install` after `--`, so an apt option in it, such as
  `--no-install-recommends`, fails the step with `Unable to locate
  package`. Move apt options out of the list. See the Fixed entry below.

### Fixed

- **`wp-plugin-check.yml` passes its inputs through env.** The plugin-check
  step spliced 25 `${{ inputs.* }}` into its run script, so a `site_title`
  with `$5` failed the job (`$5: unbound variable`), a `"` ended the
  argument, and `$(...)` ran. Every value now reaches `ci_wp_plugin_check.sh`
  through a `WPC_*` variable; the three `*_command` inputs are still run as
  code by the script. The script-helpers move uses `$RUNNER_TEMP`. Tests:
  `tests/wp_plugin_check_inputs_stay_text_test.sh` renders the step as the
  runner does and runs it against a stub (0 of 25 values arrive against
  0.46.0), and `tests/no_inline_expressions_in_run_test.sh` now covers this
  file. E119 M4, first of six files.

- **`rust-release.yml` passes its inputs through env.** Three steps spliced
  12 `${{ inputs.* }}` into their run scripts, so a `bin_name` or
  `artifact_dir` with `$5` failed the build (`$5: unbound variable`) and
  `$(...)` ran. They now read `INPUT_*` variables, the names the
  binary-links step already uses. `apt_packages` is split into words, across
  lines as in `tauri.yml`, and passed after `--`, so a space- or
  newline-separated list still installs but nothing in it is globbed or
  run; an empty list skips the install. Tests:
  `tests/rust_release_inputs_stay_text_test.sh` renders the install and
  build steps as the runner does and runs them against stub `sudo` and
  `cargo` (fails against 0.46.0), and
  `tests/no_inline_expressions_in_run_test.sh` now covers this file. E119
  M4, second of six files.

- **`pimcore-bundle-check.yml` passes its inputs through env.** The
  bundle-check step spliced 18 `${{ inputs.* }}` into its run script, so a
  value with `$5` failed the job (`$5: unbound variable`), a `"` ended the
  argument, and `$(...)` ran. Every value now reaches
  `ci_pimcore_bundle_check.sh` through a `PBC_*` variable; the `*_command`
  inputs are still run as code by the script. The script-helpers move uses
  `$RUNNER_TEMP`. With the default inputs the script gets the same 36
  arguments as before. Tests:
  `tests/pimcore_bundle_check_inputs_stay_text_test.sh` renders the step as
  the runner does and runs it against a stub (0 of 18 values arrive against
  main), and `tests/no_inline_expressions_in_run_test.sh` now covers this
  file. E119 M4, third of six files.

- **`docker-scan.yml`, `flutter-release.yml` and `fpc-release.yml` pass
  their inputs through env.** `docker-scan`'s build step spliced
  `dockerfile`, `image_name` and `context`, and `flutter-release` spliced
  `working_directory` and the two fastlane lanes, so a value with `$5`
  failed the step and `$(...)` ran. They now read `DS_*` and `FR_*`
  variables. A lane is split with Python's `shlex`, as the shell split
  quoted words, so `beta notes:"a b"` still gives fastlane two arguments
  but nothing in it is expanded or run. The deploy steps now need
  `python3` on the runner: GitHub-hosted runners have it, a self-hosted
  `runner` without it fails the step. The two
  `*_build_command` inputs are code by design and run with `eval`, in the
  same shell as before. `fpc-release.yml` changed only a comment that
  quoted an expression. Test: `tests/flutter_docker_inputs_stay_text_test.sh`
  runs the steps against stub `fastlane` and `docker` (fails against main).

- **The inline-expression gate covers every workflow and composite
  action.** `tests/no_inline_expressions_in_run_test.sh` fails on any
  reference to `inputs` in a run script or `shell:` except
  `inputs.<name>_command`, reading each expression whole, so
  `format('{0}', inputs.x)`, `inputs['x']` and `toJSON(inputs)` count. Ten workflows allow
  no expression in a run script at all. The composite actions
  `wp-plugin-check` and `pimcore-bundle-check` still splice 58 text inputs
  and are listed as not yet fixed; the gate fails if either is fixed and
  stays listed. E119 M4: the six workflows are done; the two actions are
  left.

- **The `wp-plugin-check` and `pimcore-bundle-check` composite actions
  pass their inputs through env.** Their run steps spliced 58 text inputs,
  so a value with `$5` failed the step and `$(...)` ran on the runner. They
  now read `WPC_*` and `PBC_*` variables. `wp-plugin-check` also built the
  `wp` command lines inside `sh -lc "..."`, so `plugin_slug`, `site_title`,
  the admin inputs and `meta_check_script` ran a second time as shell in
  the wp-cli container, and a `'` in `site_title` broke the install. They
  now reach the container with `docker compose run -e` and are quoted
  there. The `*_command` inputs are code by design. `pimcore-bundle-check`
  copied `composer_command` into `composer_cmd="..."` before passing it to
  the php service, so a `"` in it broke the step; it now goes through
  `PBC_COMPOSER_COMMAND`, and a `$VAR` in it is expanded by the shell in
  the php service, not on the runner. The gate has no exceptions left.
  Test: `tests/composite_check_actions_inputs_stay_text_test.sh` runs
  every run step of both actions, with `multisite` and `activate_network`
  true and then false, against stub `docker` and `wp` (fails against
  main). E119 M4 is done.

## 2026-10-26 — v0.46.0

### Changed for callers: `django.yml` installs `requirements-dev.txt`

- **`vendor/script-helpers` 0.57.0 -> 0.59.0**, and the 16 workflow `ref:`
  pins with it. One caller-visible change: `django.yml` with the default
  `install_command` now installs `requirements-dev.txt` after
  `requirements.txt` when it exists, so a project that keeps its test tools
  there gets them. A project whose `requirements-dev.txt` cannot install on
  the runner now fails that step;
  `install_command: pip install -r requirements.txt` keeps the old install.
  The other upstream changes (webshot, Ollama tiers, Node and Python local
  test runners, `build_rpm_artifacts.sh`, the Claude hook) are in scripts
  these workflows do not run from the vendored copy.
  `rpm-build.yml` runs the caller's own script-helpers, not this one.
  Tests: the `django-default-installs-requirements` self-test now also
  installs `requirements-dev.txt` from its fixture and imports both probes
  (fails against the 0.57.0 pin with `No module named 'install_dev_probe'`).

### Fixed

- **`CHANGELOG.md` history repaired.** A merge in 0.39.0 moved the
  `gitleaks-scan.yml` / `trivy-scan.yml` entry and its "33 of 73" line into
  the middle of a 0.32.0 sentence, which split a code span so a wrapped line
  began with `## Unreleased` and rendered as a heading. The 0.32.0 sentence is
  whole again and the 0.39.0 entry has its line back.

## 2026-10-24 — v0.45.0

### Changed for callers: packaging workflows no longer create vendor/

- **`deb-build.yml`, `rpm-build.yml` and `homebrew-package.yml` use
  script-helpers where the caller keeps it** (an existing
  `vendor/script-helpers` first, as before, else `scripts/script-helpers`)
  and fail with a clear error when neither has `helpers.sh`. They created `vendor/script-helpers` as a symlink, and in a Go
  module that `vendor/` switches `go build` to vendor mode, so a Go prebuild
  failed with "inconsistent vendoring". A caller whose own scripts call
  `vendor/script-helpers` without keeping it there now has to.
  `tests/packaging_no_vendor_dir_test.sh` fails if a workflow creates
  `vendor/` again, and the `packaging-lookup-leaves-go-builds-alone`
  self-test runs each workflow's lookup in a Go module with dependencies and
  builds it, with a control that recreates the old symlink and must fail. Items 3 and 4 of
  https://github.com/nikolareljin/ci-helpers/issues/297

### Added

- **`release-upload.yml` attaches an artifact's files to a release**, and
  `rpm-build.yml` feeds it: `upload_to_release` and `release_tag` set its new
  `artifact_id`, `tag`, `commit` and `skip` outputs, so a caller no longer
  writes its own upload job. The upload is its own workflow because a reusable
  workflow holding a `contents: write` job fails to start for a caller that
  grants `read`, even when that job is skipped; `rpm-build.yml` keeps
  `contents: read`. The upload never changes the release notes and creates a
  new tag at the built commit, and refuses an empty tag, a files glob that
  leaves the artifact (including through whitespace or a symlink) or matches
  nothing, and a path the upload would misread (only letters, digits,
  `. _ + @ -` and `/` pass)
  (`tests/release_upload_check_test.sh`). Item 1 of
  https://github.com/nikolareljin/ci-helpers/issues/297
- **`deb-build.yml` takes `release_notes`** (default `true`). `false` uploads
  the `.deb` files and leaves the release body alone, so a release
  `go-release.yml` already published keeps its "Download Binaries" table.
  From the comment on https://github.com/nikolareljin/ci-helpers/issues/297
- **`deb-build.yml` and `rpm-build.yml` take `ref`**: the tag, branch or commit
  to build. Empty builds the ref the workflow runs on, as before; set it to a
  tag to rebuild an older release without dispatching on the tag. Without
  `release_tag`, `deb-build.yml` names the release after `ref`, so a tag push
  of 1.0.0 with `ref: 0.9.0` cannot attach 0.9.0's packages to 1.0.0;
  `auto` uploads only when `ref` is a version tag, and `true` fails for any
  other `ref`. A tag that does not exist yet is created at the built commit,
  not the one the workflow runs on. `tests/deb_build_release_tag_test.sh`
  runs the step for each case, and `tests/packaging_lookup_test.sh` runs the script-helpers lookup
  of all three workflows against five caller layouts.

### Fixed

- **`rpm-build.yml` takes its inputs through env.** `extra_packages`,
  `prebuild_command`, `spec_path` and `artifact_dir` were spliced into the run
  scripts as `${{ }}`, so a value such as `x; curl ...` ran as code.
  `tests/no_inline_expressions_in_run_test.sh` now covers `deb-build.yml`,
  `rpm-build.yml` and `homebrew-package.yml` too.

## 2026-10-24 — v0.44.0

### Changed for callers: Go presets run tests with -race

- **`go.yml`, `go-pr-gate.yml` and `go-scan.yml` default `test_command` runs
  `go test -race ./...`** where the runner can build it: cgo on (Go turns it
  off when no C compiler is found) and a platform on Go's race list. Elsewhere
  it runs plain `go test ./...` and prints a notice. Before, no default ran
  `-race`, so a data race passed CI. Go documents the cost as 2-20x the run
  time and 5-10x the memory.
  A caller that sets `test_command` is unchanged; set it to
  `go mod download && go test ./...` to opt out.
  `self-test-compiled.yml` checks the three defaults match and runs the
  default on ubuntu, macOS and Windows against a racy fixture, which must
  fail. https://github.com/nikolareljin/ci-helpers/issues/305

### Changed for callers: Go presets take Go from go.mod

- **`go.yml`, `go-pr-gate.yml`, `go-scan.yml`, `go-release.yml` and
  `go-deploy.yml` default `go_version` to `go.mod`.** They defaulted to `1.25`
  under `GOTOOLCHAIN=local`, so a module declaring `go 1.26.0` failed with
  `go.mod requires go >= 1.26.0`. Setup Go now reads
  `<working_directory>/go.mod`, its `toolchain` line when present, so a module
  on `go 1.21` gets 1.21, not 1.25. A `working_directory` without `go.mod`
  now fails at Setup Go; set `go_version` to a version to keep the old
  behaviour. The `go` line is a minimum, so `go-release.yml` and
  `go-deploy.yml` build with that Go: a module on `go 1.21` ships a binary
  built with Go 1.21. Add a `toolchain` line to `go.mod`, or set `go_version`,
  to build with a newer Go. `ci.yml`, `pr-gate.yml`, `deploy.yml` and
  `release-build.yml` accept `go_version: go.mod` too. https://github.com/nikolareljin/ci-helpers/issues/294
- **`go-scan.yml` builds `govulncheck` with the module's Go, or 1.25.0 when the
  module's is older** (`govulncheck` v1.7.0 declares `go 1.25.0`). A binary
  built with an older Go than the module's fails with `package requires newer
  Go version`. Self-test legs run `vulncheck: true` on a `go 1.21` module and
  on a `go 1.26.0` module that uses `new(42)`.
  https://github.com/nikolareljin/ci-helpers/pull/307

### Fixed

- **`deb-build.yml` uploads with its default `artifact_glob`.** The default was
  `../*.deb`, which `upload-artifact` refuses (`Invalid pattern '../*.deb'`),
  so every caller that kept it failed at "Upload artifacts". A new step copies
  the `.deb` files `dpkg-buildpackage` writes next to `working_directory` into
  `dist/deb/`, and the default is now `dist/deb/*.deb`. Only packages newer
  than the build start are copied, so a reused self-hosted runner does not
  publish an earlier run's `.deb`. With that default and no new `.deb`, the
  job fails instead of uploading nothing. A caller glob is unchanged. `tests/deb_build_artifact_path_test.sh` also refuses a `..`
  default on any uploaded path in every workflow.
  https://github.com/nikolareljin/ci-helpers/pull/304

## 2026-10-22 — v0.43.1

### Changed

- **`vendor/script-helpers` 0.56.0 -> 0.57.0**, and the 16 workflow `ref:`
  pins with it. Upstream adds `signing_secrets.sh --group windows` and docs
  gates in `lint_docs.sh`; neither is called here. The `ci_wp_build.sh` and
  `ci_wp_plugin_check.sh` changes are header comments only, so no caller
  changes.
- `docs/windows-signing.md` shows `signing_secrets.sh --group windows` for
  setting the two pfx secrets on several repositories.

## 2026-10-22 — v0.43.0

### Changed for callers: windows-sign

- **`windows-sign` pfx mode no longer imports the PFX into a certificate
  store or writes `TAURI_WINDOWS_SIGN_COMMAND`, `WINDOWS_CERT_THUMBPRINT` or
  `WINDOWS_PFX_PATH` to `GITHUB_ENV`.** A caller that signed with those must
  pass `files_folder`; the action then signs the `.exe` and `.msi` files
  itself. Without `files_folder` it only checks the PFX.
- **The pfx timestamp server defaults to `http://timestamp.digicert.com`**
  (was `https://timestamp.sectigo.com`). Set `timestamp_server`, or
  `windows_timestamp_server` in `tauri-release`, to keep another one.
- **An unknown `sign_mode` fails the `windows-sign` step.** It used to do
  nothing. `tauri-release` checks `windows_sign_mode` before checkout.

### Fixed

- **`windows-sign` pfx mode signs again.** Tauri v2 never read the
  `TAURI_WINDOWS_SIGN_COMMAND` the action set, so pfx builds shipped
  unsigned MSI/EXE files and the job passed (#286). With the new
  `files_folder` input the action signs every `.exe` and `.msi` under it
  with `signtool /f` (newest Windows SDK copy, `/fd SHA256`), timestamps
  each file over RFC 3161 (`/td SHA256`, 4 attempts with backoff), runs
  `signtool verify /pa` (`verify_trust: "false"` for a private CA), and
  checks the signer thumbprint and timestamp. The PFX is written to
  `RUNNER_TEMP` with an owner-only ACL and deleted when the step ends, on
  failure too; nothing is imported into a certificate store. The password is
  masked. pfx stays opt-in: the default mode is still `none`.
- **`tauri-release` signs Windows installers in a new `sign-windows` job**
  for pfx and azure. The build runs the app's own npm and cargo scripts,
  which could change files, `PATH` or `GITHUB_ENV` for later steps of the
  same job and so reach the signing secrets; azure signing used to run
  there. `build-windows` now uploads `tauri-windows-unsigned` in those
  modes; `sign-windows` checks out only the ci-helpers actions, runs no app
  code, is the only job given `WINDOWS_CERTIFICATE*` and `AZURE_*`, signs,
  verifies (azure: a valid, timestamped signature on every installer) and
  uploads `tauri-windows-artifacts`. A missing or bad azure credential now
  fails in `sign-windows`, after the build, instead of before it. A file in
  the unsigned artifact other than `.exe` or `.msi` fails `sign-windows`,
  since it would be published unsigned. The
  release job waits for `sign-windows` and runs when it is skipped (`none`,
  `tauri_updater`); `winget-submit` runs only after a successful release.
- pfx mode refuses, with a reason, when the certificate or password is
  empty, the PFX does not open, it has no private key, its certificate is
  not for code signing or has expired, or `timestamp_server` is not an
  http(s) URL. The default timestamp server is now
  `http://timestamp.digicert.com`; `tauri-release` takes
  `windows_timestamp_server` to override it, and
  `windows_pfx_verify_trust: false` for a private CA certificate.
  A symbolic link or junction under `files_folder` is refused, since it
  would sign a file outside the folder or leave one unsigned, and
  `signtool sign` is pinned with `/sha1` to the certificate that was
  checked, so a PFX with more than one keyed certificate cannot sign with
  another. Hidden files count too, in the signing and in the installers-only
  check. The unsigned Windows artifact is kept for 1 day.
- `windows-sign` now fails on any `sign_mode` other than `tauri_updater`,
  `pfx` or `azure`; an unknown mode used to do nothing. The check ignores
  case, as the mode steps always have, so `Azure` still works.
- `tauri-release` checks `windows_sign_mode` as the first step of the
  Windows job, so an unknown mode fails before checkout and
  `cargo install`, not after. The certificate cleanup step is gone: nothing
  is left in a store to clean.

### Docs

- New `docs/windows-signing.md`: how to get a certificate for each Windows
  signing mode (OV/EV, the 2023 hardware-key rule, private CA, Azure
  Artifact Signing), how to build and store the PFX, timestamping,
  verification, renewal, and a checklist for turning pfx on.
- `macos-sign` and `windows-sign` document `export_env` as opt-in: off by
  default, when to turn it on, and that it exposes the secrets to every later
  step of the job.
- WordPress, Laravel and Django are documented: a WordPress page in
  `docs/presets.md` covering `wp-phpunit.yml`, `wp-plugin-check.yml` and
  `wp-build.yml` with one caller example, and new sections for `wp-build.yml`,
  `laravel.yml`, `django.yml`, `pnpm-scan.yml` and `validate-dotnet-project.yml`.
- Every input, secret and output of every reusable workflow and action is now
  documented. Fixed wrong docs: `pr-gate.yml` does not take the database
  inputs, `tauri.yml` has no `check_command` and no lint by default,
  `pimcore-bundle-check.yml` has four standalone inputs, `csharp-scan.yml` and
  `homebrew-tap-publish.yml` defaults, and the README counts.
- Removed the `release-notes` action from the docs; it no longer exists. The
  release workflows generate notes through `generate_release_notes`.
- Examples calling `semver-compare` and `check-release-tag` were not valid YAML
  (`run: echo "Result: ..."`). They now pass the output through `env:`.
- New gate `scripts/check_docs_coverage.py`, run by the pre-commit hook and the
  `docs-cover-the-tree` self-test: every workflow and action has a section,
  every input is named with its real type and default, README counts match the
  tree, and every example uses inputs and secrets that exist.
- Published pages describe current behaviour only; release history stays in
  this file. New gate `scripts/check_docs_tense.py` refuses the clearest
  history phrases on `README.md` and `docs/*.md`.

### Changed

- `tauri`, `tauri-scan` and `tauri-release` pin `swatinem/rust-cache` to
  v2.9.3 (`d1527c8f`), the commit its `v2` tag now points to. The old pin
  (v2.9.2) failed `update_pinned_actions.sh --check`.
- `aquasecurity/trivy-action` master `6abccf39` -> `8f28faec` in
  `trivy-scan`, `docker-scan`, `docker-multiarch`, the `trivy-scan`
  composite action and `self-test`. Upstream changed only the default
  `version` input, v0.76.0 -> v0.76.1, plus README and test data.
- **`vendor/script-helpers` 0.54.1 -> 0.55.0**, and the 16 workflow `ref:`
  pins with it (`check_script_helpers_pins.sh`, `verify_vendor.sh` pass).
  Upstream adds `http.sh` and functions in `dialog.sh`, `json.sh` and
  `version.sh`, and trims `hub.sh`; `version_bump.sh` imports `version`,
  whose existing functions are unchanged.
- `github/codeql-action` v4.38.3 -> v4.39.0 (`6f2ac81f`) for `init`,
  `analyze` and `upload-sarif` together, in `codeql-scan`,
  `trivy-scan`, `security-weekly` and the `trivy-scan` composite action.
  Upstream raises the minimum CodeQL bundle to 2.20.7; no workflow here
  pins `tools:`, so the default bundle is used.
- `actions/setup-java` v6.0.1 -> v6.1.0 (`b843ebf9`) in `ci`, `deploy`,
  `flutter-release`, `java-scan`, `pr-gate`, `release-build` and
  `self-test-compiled`. Upstream adds RISC-V Temurin, Maven
  credential origins and plugin repositories, plus version-resolution
  fixes; no input is removed or renamed.
- **`vendor/script-helpers` 0.55.0 -> 0.56.0**, and the 16 workflow `ref:`
  pins with it. Upstream changes exit codes: an option without its value
  exits 2 (was 1), `--help` under `CI=true` exits 0, and `version_bump`
  fails when `VERSION` is not writable. Every call from a preset passes
  each option a value (an empty string still counts) and none branches on
  1 vs 2, so no caller changes. `scripts/version_bump.sh` passes an
  absolute `-f`, so the new cwd-relative `-f` does not move it.
  `check_release_version.sh` here is this repository's own script, not the
  vendored one, and `release-tag-check` already passes `--repo`.

## 2026-10-19 — v0.42.0

### Changed for callers: pinned downloads, images and SSH host keys

- **`go-deploy` needs a new `ssh_known_hosts` secret.** SSH ran with
  `StrictHostKeyChecking=no`, so any host answering at `ssh_host` got the
  binary and ran `post_deploy_command`. It now runs with
  `StrictHostKeyChecking=yes` against only the keys in `ssh_known_hosts`,
  and fails before connecting when the secret is empty. Pass the output of
  `ssh-keyscan -t ed25519 <host>` after checking its fingerprint.
- **`fpc-release` verifies appimagetool every time.** The default URL was the
  rolling `continuous` build, run unverified. It is now the 1.9.1 release
  with its sha256 as the `appimagetool_sha256` default. An empty or wrong
  digest fails the AppImage build; a caller that overrides
  `appimagetool_url` must set `appimagetool_sha256` too.
  `appimagetool_verify` is ignored. appimagetool also fetched the rolling
  `continuous` type2 runtime and embedded it in every AppImage; the runtime
  is now release `20251108`, verified the same way and passed as
  `--runtime-file` (new inputs `appimage_runtime_url`,
  `appimage_runtime_sha256`).
- **`ppa-deb` sftp pins Launchpad's host key.** `ssh-keyscan` trusted the
  first key it saw. The new `launchpad_known_hosts` input defaults to
  Launchpad's published RSA key for `ppa.launchpad.net`, and ssh runs with
  `StrictHostKeyChecking yes`, written ahead of any existing `~/.ssh/config`
  entry so a `Host *` block cannot relax it.
- **Default images are pinned by digest** (`name:tag@sha256:...`):
  `django` `db_image` (`postgres:16`), `laravel` and `wp-phpunit`
  `db_image` (`mysql:8.0`), the `php-scan` MySQL service (`mysql:8`), the
  `docker-scan` Snyk image (`snyk/snyk:docker`) and the `wp-plugin-check`
  stack (`mariadb:10.11`, `wordpress:cli`, `wordpress:latest`). A caller
  that passes its own `db_image` keeps it; the digest form is recommended.
- **`php-scan` downloads wp-cli 2.12.0 by release URL with a pinned
  sha256**, not the rolling `gh-pages` phar checked against a digest fetched
  from the same place.
- `scripts/check_supply_chain_pins.py` fails on a tag-only image the library
  chooses, a download saved without a sha256 check, `StrictHostKeyChecking`
  set to `no`, `off` or `accept-new`, and `ssh-keyscan` into `known_hosts`. It runs in `workflow-yaml-check.yml`
  with `tests/supply_chain_pins_test.sh`; `tests/fpc_appimage_verify_test.sh`
  drives the fpc-release download check.

### Security

- **Signing secrets reached steps that run caller code.** `flutter-release`
  set every signing and store secret at job level, so `flutter pub get`, the
  build commands and their dependencies could read them; each secret is now
  env on the steps that use it. `ppa-deb` imported the GPG and Launchpad keys
  before the caller's prebuild and build; it now builds unsigned, signs with
  `debsign` in a temporary keyring that is deleted after, and writes the SSH
  key only for an sftp `dput`. A custom `build_command` must not sign.
  `ppa-deb` also ran `./vendor/script-helpers` from the caller's checkout,
  which fetches no submodules, so the scripts were missing; it now checks
  script-helpers out at a pinned commit, outside the source tree.
  `extra_packages` reached the install script as `${{ }}` text; it is env now.
  `ppa-deb` required the Launchpad SSH key but uploaded with dput's
  built-in `ppa:` target, anonymous FTP, which never used it. The new
  `upload_method` input picks `ftp` (default, no SSH key needed) or `sftp`
  (logs in with the key as `launchpad_login`, default the PPA owner);
  `launchpad_ssh_private_key` is now optional.
  `tauri-release` no longer takes the updater key, Apple certificate or
  Azure credentials through `GITHUB_ENV`: they are env on the build or
  signing step only. `macos-sign` and `windows-sign` no longer write their
  secrets to `GITHUB_ENV` by default: the new `export_env` input is
  `"false"` unless set; a caller that reads them from env sets `"true"`.
  `windows-sign` in `pfx` mode deletes the decoded PFX file right after
  the import instead of leaving it on disk through the caller's build.
- **A rerun replaced published Tauri installers.** `tauri-release` uploaded
  with `overwrite_files` and `gh release upload --clobber`. An installer of
  that name already on the release (or the `dist_repo` release) now passes
  when its sha256 matches and fails when it differs.
- **Workflows ran the library's own actions at `@production`.**
  `gitleaks-scan.yml` and `tauri-release.yml` called `gitleaks-scan`,
  `macos-sign` and `windows-sign` by `<owner>/ci-helpers/...@production`, so a
  caller pinned to a SHA still ran today's production action, and the signing
  actions received the Apple and Azure secrets. They now check the library out
  at `job.workflow_sha` (verified against the checkout) and run the action from
  that commit. `scripts/check_no_self_refs.sh` fails on any
  `<owner>/ci-helpers[/<path>]@<ref>` in `.github`, and runs in
  `workflow-yaml-check.yml` with its own test.
- **`production` moved for any pushed `X.Y.Z` tag, on any commit.**
  `create_production.sh` now refuses a tag that is not `X.Y.Z` / `vX.Y.Z`
  (`9.9.9-beta` moved it before), a tag whose commit is not on the remote's default
  branch, and a version older than the one `production` is on. A
  re-run of the same tag still succeeds. `update-production.yml` passes the
  new `--allow-prerelease` and `--allow-rollback`, so a manual promotion or
  rollback still works, from the default branch only. `--base-branch`
  names another branch. `--dry-run` runs every check and pushes nothing;
  `update-production.yml` with `dry_run: true` now uses it, so a dry run
  fails for a tag the real run would refuse.
  `update-production.yml` runs the caller's own copy of the script: a copy
  without the new flags is called as before, with a warning to update it,
  instead of failing on `Unknown argument`. A shallow clone is refused with
  that reason rather than as "not on the default branch".
- **Two close releases could leave `production` on the older one.** Every
  workflow that moves it (`auto-tag.yml`, `production-branch.yml`,
  `update-production.yml`) now shares one concurrency group,
  `ci-helpers-production-move-<repo>`, and the older move is refused rather
  than landing last. In `auto-tag.yml` the move is a separate `production`
  job, so ordinary pushes do not queue behind it.
- **Caller build code ran next to a write token.** `release-build`,
  `go-release`, `rust-release`, `rust-release-tarballs`, `fpc-release` and
  `deb-build` built with `contents: write`. Each is now a `build` job with
  `contents: read` and a `release` job (`upload-release` in
  `rust-release-tarballs`) that downloads the files and publishes them. Asset
  names and the set of published files are unchanged. Two files that would
  publish under one name now fail the build instead of overwriting each
  other. `fpc-release` now publishes once, after every leg.
  In `release-build`, `go-release`, `rust-release` and `deb-build` the
  release job runs on the new `release_runner` input (default
  `ubuntu-latest`), not `runner`; in `rust-release-tarballs` and
  `fpc-release` it runs on `ubuntu-latest`.
- **Every checkout left its token in `.git/config`.** All checkouts now set
  `persist-credentials: false`, except the tap push in
  `homebrew-tap-publish.yml`, whose job runs no caller code. Steps that fetch
  or push (`auto-tag`, `update-production`, `production-branch`,
  `manifest-version`, the release-tag checks in `pr-gate` and
  `release-tag-gate`, and the submodule bootstrap in `auto-tag`,
  `update-production`, `deb-build`, `rpm-build` and `homebrew-package`) get the
  token through the environment for that step only. A caller command that runs
  `git fetch` or `git push` against a private remote, including a
  `deploy_command` that pushes to a branch, now needs its own credentials.
- **56 jobs had no `permissions:` and inherited the caller's token.** Each now
  declares `contents: read`, or what the workflow it calls declares.
  `scripts/check_token_exposure.sh` (zizmor 1.16.3, pinned by digest) fails
  on either finding and runs in `workflow-yaml-check.yml`.

### Added

- **`deb-build` signs what it publishes.** New `signing_key_id` input and
  optional `gpg_private_key`/`gpg_passphrase` secrets: a `sign` job that runs
  no caller code adds `<file>.asc`, `SHA256SUMS` and `SHA256SUMS.asc` to the
  release. Without a key the release is unsigned, with a notice; a key without
  `signing_key_id`, or the reverse, or an id not in the key, fails. A re-run
  for a released version keeps a file with the same sha256, replaces an
  unsigned package with a different one (with a warning), and fails on a
  signed one (`<file>.asc` published, or listed in a signed `SHA256SUMS`);
  before, every file was overwritten. A name GitHub would rename (`~`, `+`, `:`
  in a Debian version) is published with those characters as `.`, the name
  GitHub stores, so `SHA256SUMS` and the rerun check match the release; a
  name that would start or end with `.` fails. New
  `docs/packaging.md`: one set of secret and variable names and the caller
  templates for `deb-build`, `ppa-deb` and `tauri-release`.

## 2026-10-17 — v0.41.0

### Fixed

- **`homebrew-package.yml` published formulas for tarballs nobody uploaded.**
  The sha256 is of the tarball the run builds, but the tarball stayed an
  artifact, so the formula's url served nothing (or a different file); the
  default url also added a `v` that bare-semver tags lack. New `release_tag`
  input: with `publish` a separate `release-asset` job (the only one with
  `contents: write`; the build job and `prebuild_command` get `contents: read`)
  uploads the tarball to that release, and the url points at it. An asset of
  that name already published is never replaced: same sha256 passes, a
  different one fails. `name` must be a formula name (letters, digits,
  `. _ + -`): it becomes the tarball path and the release asset name, so `../`
  or a quote would have escaped `dist` or broken the asset lookup. Every
  input now reaches the build steps through `env` instead of being expanded
  into the script, so a `desc` with `$5` or `$(...)` stays text. `publish` without
  `release_tag`, or with `tarball_url`, now fails instead of publishing from
  any push or with a url whose bytes may differ. The build job, and so
  `prebuild_command`, now runs with `contents: read` only.

## 2026-10-16 — v0.40.0

### Added

- **`homebrew-tap-publish.yml`: one language-agnostic step that commits a
  formula to a tap.** Takes the formula as an artifact, the tap as an input or
  a secret, and a deploy key (preferred) or a token. With a `DeployKey` bypass
  on the tap's ruleset, CI pushes while the tap's `main` stays pull-request-only
  for everyone else. Fails when no credential or tap is given, instead of
  skipping.
- **`scripts/check_no_hardcoded_repos.sh`**, run in `workflow-yaml-check.yml`:
  fails when workflows, actions, scripts or docs name a repository of the owner
  other than script-helpers and ci-helpers. The owner is read from
  `GITHUB_REPOSITORY` or `origin`.

### Changed

- **`rust-release-tarballs.yml` and `homebrew-package.yml` publish through
  `homebrew-tap-publish.yml`.** New optional secrets `tap_deploy_key` and
  `tap_repo`; `tap_token` (now optional in `rust-release-tarballs.yml`) is used
  only without a deploy key.
  `homebrew-package.yml` with `publish: true` and no credential now fails
  instead of warning and skipping.
- **`rust-release-tarballs.yml` builds Linux on `ubuntu-22.04`.** The
  `ubuntu-latest` binary warned about `GLIBC_2.39` symbols at every start on
  Ubuntu 22.04 and Debian 12
  (https://github.com/nikolareljin/ci-helpers/issues/274); the 22.04 build
  runs there clean. It still needs glibc 2.34, so Ubuntu 20.04 (2.31) remains
  unsupported.
- **Generated Rust formulas pass current `brew style`:** the Linux `url` sits
  under `if Hardware::CPU.intel?` with `depends_on arch: :x86_64`, so arm64
  Linux gets a clear refusal instead of "formula requires at least a URL".
- Examples use `owner/myapp` and `owner/homebrew-tap`; the Gitleaks tip links
  the Leak-Lock site.
- **`wp-plugin-check` action retries the plugin-check install.** The
  download runs in the wp-cli container, where a DNS miss reads `Download
  failed. "A valid URL was not provided."`; one attempt failed the check
  (run 38951024554). Now 3 attempts, 5s then 10s apart; inputs reach the step
  through `env`. The same fix for `wp-plugin-check.yml`, which runs
  script-helpers `ci_wp_plugin_check.sh`, arrives with script-helpers 0.54.1
  below.
- **`ruby/setup-ruby` v1.328.0 -> v1.329.0** in `flutter-release.yml`
  (supersedes Dependabot https://github.com/nikolareljin/ci-helpers/pull/266,
  which moved the SHA but left the comment on v1.328.0, so
  `update_pinned_actions.sh` would have moved it back). Upstream adds
  ruby-4.1.0-preview1 only.
- **`vendor/script-helpers` 0.53.1 -> 0.54.0**, and the 15 workflow `ref:`
  pins with it (`check_script_helpers_pins.sh`, `verify_vendor.sh` pass).
  Only `scripts/setup-hooks.sh` changed upstream (hook status and repair);
  no ci-helpers workflow calls it.
- **`vendor/script-helpers` 0.54.0 -> 0.54.1**, and the 15 workflow `ref:`
  pins with it. `wp-plugin-check.yml` now retries the plugin-check install
  (`ci_wp_plugin_check.sh`), and numeric options with leading zeros such as
  `--db-wait-seconds 09` exit 2 instead of passing as bad octal; the same in
  `pimcore-bundle-check.yml`.

## 2026-10-16 — v0.39.1

### Changed

- **Action pins moved to current releases; supersedes Dependabot pull requests
  263-272.** Comment refs bumped, then SHAs resolved by
  `update_pinned_actions.sh` (51 pins; 70 with the branch pins below;
  `--check` reports 0 stale):
  `actions/setup-node` v7.1.0, `actions/download-artifact` v8.0.2,
  `dorny/test-reporter` v3.2.0, `ruby/setup-ruby` v1.328.0,
  `shivammathur/setup-php` 2.40.0, `github/codeql-action` v4.38.3. Dependabot's
  own pull requests moved the SHAs but left the comments on the old tags, which
  the pin script reads, so its next run would have moved them back.
  Branch pins moved in the same run, each commit GitHub-verified and read:
  `aquasecurity/trivy-action` master to `6abccf39` (Trivy v0.76.0 default),
  `dtolnay/rust-toolchain` stable to `b725eda5` (Rust 1.99.1).
- **`vendor/script-helpers` 0.44.1 -> 0.53.1**, and the 15 workflow `ref:`
  pins with it (`check_script_helpers_pins.sh`, `verify_vendor.sh` pass).
  Since script-helpers 0.52.0 the pre-push hook runs tests only after
  `git config script-helpers.push-tests quick`;
  `docs/private-repo-ci-strategy.md` now says so.

### Fixed

- **Action pins current again; the weekly SHA pin audit, the pin check on every
  pull request, and Dependabot's own pull requests were all red.** Moved with
  `update_pinned_actions.sh`, each new commit checked first (GitHub-verified,
  ahead of the old pin, diff read): `actions/upload-artifact` to v7.0.2
  (`cf430e03`, every pin, so v7 and v7.0.1 no longer differ),
  `aquasecurity/trivy-action` master to `c03d123c` (only Trivy v0.75.0 as
  its default), `dtolnay/rust-toolchain` stable to `686976e1`. And
  `chickensoft-games/setup-godot` to v2.4.3 (`ac93246e`): Dependabot's pull
  request moved the SHA but left the comment at v2.4.2, which the pin script
  reads, so its next run would have moved it back. Supersedes Dependabot pull
  requests 257, 258 and 259; closes issue 260.
- **`pnpm-refuses-what-it-must` failed on pnpm 12.** pnpm 12 accepts
  `--frozen-lockfile` with no lockfile when `package.json` has no
  dependencies. The fixture now has one, as every consumer does; the install
  still refuses with `ERR_PNPM_NO_LOCKFILE`, before anything is fetched.
- **`django.yml` never installed a caller's dependencies by default.** The
  `install_command` input defaults to empty, documented as "`pip install -r
  requirements.txt` when that file exists", but the step always passed
  `--install-command "$INSTALL_COMMAND"`, and `ci_django.sh` reads an explicit
  empty value as "skip the install". A caller with a `requirements.txt` and the
  default got `ModuleNotFoundError: No module named 'django'` at the first
  step. The flag is now passed only when set; `install_command: "true"` skips
  the install. New self-test leg `django-default-installs-requirements`
  (fixture `tests/fixtures/django-install`) fails if the default install is
  skipped. Every earlier leg set `install_command` or had no requirements file.

## 2026-09-29 — v0.39.0

### Fixed

- **An action pin without its version comment failed this release, and nothing
  before it.** `self-test-web.yml` gained
  `shivammathur/setup-php@f3e473d1...` with no `# 2.37.2 @ 2026-09-10` in #249.
  `update_pinned_actions.sh --check` reports that as a warning, warnings fail
  it, and it runs **on push and weekly but never on a pull request** -- so the
  pull request that added it was green and this release's first attempt failed
  after the merge, with no tag cut.

  The comment is not decoration: the script re-resolves it to find the newest
  SHA, so a pin without one is a pin nothing can refresh. The pin is annotated,
  and the check now runs in `workflow-yaml-check.yml` as well, which is a pull
  request gate. 294 up-to-date / 1 warning becomes 295 / 0.

- **`vendor/script-helpers` moves to 0.44.1** (from 0.43.1), and the fifteen
  workflows that check it out by commit move with it --
  `scripts/check_script_helpers_pins.sh` refuses the tree otherwise, which is
  how the repin was found rather than remembered.

  Three things in it matter here. The private-name gate stops warning on
  `coverage`, which it had been doing on this repository's own
  `tests/workflow-coverage.yaml`; the same change made the gate perform an
  exclusion its comment had only described, so `core` and `mobile` stop warning
  too. `./dev scan` now audits each project rather than the repository root
  alone -- a tree with `backend/` and `frontend/` previously got gitleaks and a
  `PASS`. And `foxguard` arrives as a local static-analysis step, pinned and
  checksum-verified; nothing in CI runs it yet.

- **The weekly Trivy run filed this repository's own deliberate fixtures as
  findings.** `tests/fixtures` holds dependencies pinned to published
  advisories on purpose -- `go-vuln`, `python-vuln`, `php-vuln` -- and every
  one of them was arriving in the Security tab as work for somebody. The weekly
  scan now skips that directory; the legs that scan those fixtures still do,
  deliberately and by name.

  A skip is the kind of fix that can quietly stop working -- nothing goes red
  when a directory starts being scanned again, the findings just come back -- so
  a leg scans this repository twice and asserts the difference: findings under
  `tests/fixtures` before, none after, and the weekly run still asking for the
  skip. Measured: 4 findings in `go-vuln/go.mod` become 0. It scans through the
  composite action rather than through Trivy directly, because the forwarding
  between the two is the part that can stop working -- driving Trivy would
  prove that Trivy skips directories, which was never in doubt.

- **`check_vendor_currency.sh` printed an error on every push from a git
  worktree.** It wrote its throttle stamp to `$ROOT_DIR/.git/...`, and in a
  linked worktree `.git` is a *file* pointing at `.git/worktrees/<name>`, so
  the write failed with "Not a directory" on a courtesy check that is supposed
  to be silent. It asks git for the directory now. Verified in both: the stamp
  lands in `.git/worktrees/<name>/` from a worktree and in `.git/` from a
  normal checkout.

- **`trivy-scan.yml`'s note about permissions was wrong in the direction that
  costs an afternoon.** It said callers need `security-events: write` "when
  they enable SARIF upload". GitHub compares a called workflow's *declared*
  permissions against the caller's when it resolves the call, before any job
  runs and regardless of which steps would use them -- so a caller that reads
  that note, sets `upload_sarif: false` and grants only `contents: read` is
  refused, and the refusal arrives as a `startup_failure` with no annotation
  while every other check stays green. Corrected in the workflow and written
  into `docs/workflows.md` with the `permissions:` block to copy.

- **An empty `scanners` was a green run that scanned nothing.** Trivy accepts
  it, scans nothing and exits 0. An unknown scanner name is a FATAL error, which
  is loud and fine; an empty one was not, and every other input in these presets
  treats `""` as "skip this stage" -- which is the expectation that made it
  dangerous. Both the preset and the composite action refuse it now, and a leg
  fails if either stops refusing.

- **`trivy-scan.yml` and its composite action could drift apart in silence.**
  They wrap the same action and share ten inputs. An input added to one and not
  the other is invisible until somebody sets it on the wrong one and it is
  ignored without a word. A leg now fails when the two stop matching, and it
  was driven by renaming an input in one of them.

- **A gitleaks scan of anything that is not a git work tree passed without
  scanning.** `detect` reads git history. Pointed at an unpacked archive, a
  build output, a generated directory -- anything with no history -- gitleaks
  logs `git error encountered`, writes an empty report and exits 0, and the
  action then reported success without inspecting files. A secret scan that
  scanned nothing read exactly like one that found nothing.

  The action now scans the files instead when there is no history to read, and
  refuses to report a result at all when the scan examined nothing -- either a
  git error in the log, or `scanned ~0 bytes`. A leg generates a key in such a
  directory and drives both directions; it also runs plain `detect` there and
  fails if the silent pass ever stops happening, since that is the only thing
  the new branch exists for.

  Two things this cost, both measured against the pinned gitleaks 8.30.1 rather
  than the one on the machine: the fixture cannot be a documented example
  credential, because those are allowlisted on purpose and 8.30.1 reports
  AWS's example key clean; and the error wording is not stable across releases,
  so the guard matches both spellings and falls back to the byte count.

  **For adopters:** a repository whose `scan_path` is not a work tree has been
  getting a clean result from a scan that never ran. After this it gets a real
  scan, so findings can appear where there were none, and with
  `fail_on_findings: true` a build that was green can go red. That is the bug
  being fixed, not a side effect of it. A `scan_path` holding no files now
  fails too, with a message saying so.

  The docs for this preset also said `scan_path`, `config_path` and
  `report_format` were not honoured. They described `gitleaks-action`, which
  this workflow has not used for some time; all three work.

  `scan_path` is also documented for what it does: in a work tree the scan
  covers the repository's history, so naming a subdirectory does not narrow it.

- **`docker-scan.yml` pulled the Snyk image on every run with Snyk switched
  off.** A Docker-container action's image is pulled in the job's setup phase,
  before any step's `if:` is evaluated, so `uses: snyk/actions/docker` behind a
  condition pulled `snyk/snyk:docker` and then skipped the step that wanted it.
  Measured on the first consumer run after 0.38.0: 9 to 19 seconds a job, 76
  seconds across six `docker-scan` jobs of one Security Checks run, for an image
  nothing used.

  The step is the same call by hand -- `snyk test --severity-threshold=... --docker
  <image>`, the two `SNYK_INTEGRATION_*` variables, the docker socket, and the
  workspace mounted and made the working directory -- so nothing is pulled
  unless the step runs. The workspace is not cosmetic: Snyk reads its `.snyk`
  policy file, which is where a consumer's ignore rules live, from the working
  directory, and at the image's own `/app` they would have been dropped without
  a word. The socket comes from `DOCKER_HOST` when a host has moved it.

  Behaviour with a token is unchanged, checked against the image rather than
  assumed: the action's `sarif` input only adds `--sarif-file-output` when
  `--file` is among the arguments, which a `--docker` scan never has, so no
  SARIF file was being produced to lose; and the entrypoint's language
  pre-steps look for `pip`, `mvn`, `go` and `gradle`, none of which exist in
  `snyk/snyk:docker`. `snyk test` is also left as it is rather than modernised
  to `snyk container test`, since the exit codes a consumer gates on are not a
  pull fix's to change.

  Swapping a published action for a command line of our own needs the command
  line exercised, so a self-test leg runs it against the Docker fixture with a
  deliberately invalid token and asserts the failure is **authentication** and
  not a usage error. That is as far as a repository without the account can
  honestly go. The leg also refuses a return to `uses:`, and refuses a step that
  interpolates `${{ }}` into its own shell, since the leg executes that script.

- **Two self-test legs failed silently when their own extraction failed.**
  Both read `$?` after a command, under a shell GitHub starts with `-e`, so a
  failure ended the step before the line meant to report it -- the check would
  have exited 1 with nothing in the log. Both now use `if` and `|| rc=$?`.
  Driven by renaming the step they extract: the refusal is printed.

### Added

- **`codeql-scan.yml` gains `diff_informed`.** On a pull request CodeQL reports
  only alerts inside the diff -- it logs `Computing PR diff ranges` and says
  nothing about code the pull request did not touch. That is GitHub's default,
  and worth knowing before a first adopter reads a quiet run as a clean one: a
  gate built on it will not fail for anything already in the tree. The self test
  sets it false, because otherwise its assertion only held on the pull request
  that added the fixture -- it found the planted vulnerability on #251 and
  nothing on the release branch that followed.

- **`codeql-scan.yml`: there was no static analysis in this library at all.**
  The `codeql-action` references in `trivy-scan.yml` and `security-weekly.yml`
  are `upload-sarif` only, used to get other tools' reports into the Security
  tab. Nothing analysed code, and of the language presets only Go had a static
  analyser. This one covers `actions`, `c-cpp`, `csharp`, `go`, `java-kotlin`,
  `javascript-typescript`, `python`, `ruby`, `rust` and `swift` in one file.

  An empty `languages` is refused rather than passed through: CodeQL has no
  sensible default, and an analysis that located no source reports no findings,
  which reads exactly like a clean one. The run also prints how many results and
  rules each report carried, because `analyze` is content to produce an empty
  database.

  The self-test analyses two files through a config file rather than the whole
  tree, and does not upload -- a self test must not file code-scanning alerts.
  What that leaves unproven is written into `tests/workflow-coverage.yaml`: the
  upload itself, `build_mode` for a compiled language, `build_command`, and
  `queries`.

- **Trivy already scanned Dockerfiles, compose files, Kubernetes manifests and
  Terraform; nothing here let a caller ask for it.** `trivy-scan.yml` and
  `.github/actions/trivy-scan` both hardcoded vulnerability scanning of the
  filesystem. Both gain `scanners` (default `vuln`, so nothing changes for an
  existing caller) and `skip_dirs`. The misconfiguration rulesets ship with the
  binary this repository already downloads, so the capability cost a flag.

  A fixture pair drives it: a Dockerfile with no `USER` fails at `DS-0002`
  (HIGH) and the same Dockerfile with one passes, so a green scan means the
  scan ran rather than that every Dockerfile passes. The passing half is
  checked for having been *read*, not merely for exiting 0 -- an empty
  directory exits 0 from this scan exactly as a clean one does, and the only
  difference is that its report has no results at all.

- **`gitleaks-scan.yml` and `trivy-scan.yml` are exercised** (E64). Trivy runs
  against the fixture pinned to a published advisory, and the failing direction
  is driven with `exit-code: 1` and asserted to fail *on that advisory* rather
  than on anything that happens to be red. SARIF upload stays off in the self
  test: it would file code-scanning alerts against this repository for a
  dependency that is vulnerable on purpose.

  33 of 73 reusable workflows are now driven by a leg, 14 left in `not-yet`.

- **Python and PHP ran no security tool.** `python-scan.yml` was install, ruff,
  pytest and Django tests; `php-scan.yml` was composer install, phpunit and
  phpcs, while Node, Rust, Go, C# and the container presets all scanned
  something.

  `php-scan.yml` gains `audit_command`, defaulting to
  `composer audit --no-interaction`. **On by default**: it ships with Composer
  2.4, needs no account and no key, and this preset has no call sites anywhere
  in the workspace to surprise.

  The PHP gap turned out to be narrower than "nothing", and the fixture is what
  showed it: Composer 2.9 refuses to **resolve** a package with a known
  advisory (`policy.advisories.block`), so `composer install` already fails on
  one. It failed on the fixture, listing fourteen PKSA ids. What that block
  does not cover is the case the audit stage is for: `composer install` from an
  existing `composer.lock` does not resolve, so a lock written while its
  packages were clean goes on installing after they stop being clean. The leg
  turns the block off to stand in for such a lock, and asserts the vulnerable
  version really was installed before asking the audit anything.

  `python-scan.yml` gains `audit_command` (pip-audit) and `bandit_command`,
  both **off** by default -- and that choice was measured, not hedged. Of the
  five repositories calling this preset, two fail `pip-audit` today
  (`django 4.2.30`, `starlette 0.37.2`) and four fail `bandit`. Turning them on
  in a shared library would have turned those builds red on the next
  `production` release, which is a decision for those repositories. The lines
  to copy are in the docs and in the input descriptions.

  Two measurements are baked into those recommended lines:

  | | |
  |---|---|
  | bare `pip-audit` | audits the **ambient environment**, so on a runner it reports the runner's own `pip` and fails a build over a package the project never chose |
  | `pip install pip-audit` | moves the project's own pins: `packaging` 21.0 to 26.3 and `requests` 2.28.0 to 2.34.2 on a fixture, so every stage after it runs against versions the project did not choose. Both tools go through `pipx` instead |
  | `bandit -r .` without exclusions | walks any local virtualenv: 132, 275 and 126 findings of third-party code on three callers, against 1, 12 and 1 in code they own |
  | the audit line with no `else` | a working directory holding neither `requirements.txt` nor `pyproject.toml` gave a green audit stage that audited nothing. It fails now, naming the directory |

  `.gitignore` covers what the PHP legs generate -- `vendor/` and the
  `composer.lock` that `composer install` writes in both fixtures. The lock is
  deliberately absent from the tree: the fixture stands in for one written while
  its packages were clean, and committing it would pin the advisory set to
  whatever it was on the day it was generated.

  The two stages run straight after the install, before lint and the tests, so
  an advisory is reported without waiting for a test run -- which is only safe
  because of the `pipx` line above. A leg compares `pip freeze` across both
  commands and fails if either changes the environment.

  Fixtures pinned to published advisories drive the failing direction for both
  ecosystems (`urllib3 1.26.4` and `Jinja2 2.11.3`; `guzzlehttp/guzzle 6.5.0`),
  a clean fixture drives the passing one so the failures are about the fixture
  and not about a tool that fails on everything, and a gate refuses a leg whose
  command has drifted from the one the preset recommends.

## 2026-09-28 — v0.38.0

### Changed

- **`docker-scan.yml`: Snyk is opt-in, and warns when it is asked for without a
  token.** Snyk needs an account and an API key -- there is no anonymous mode,
  and the free plan still issues one -- so running it by default would ask every
  adopter for a credential to get a green build. `run_snyk: true` plus the
  `snyk_token` secret turns it on.

  Turned on **without** the secret it now skips with a `::warning::` in the run
  and a line in the job summary saying the image **was not scanned by Snyk**,
  rather than failing the build with an authentication error or passing in
  silence. Of the three outcomes, failing punishes a repository for a scanner it
  never asked for, a silent skip lets a scan that never ran read as a scan that
  found nothing, and the warning is the one that is visible and not mistaken for
  a pass.

  Trivy runs on every call and needs no credential.

  A self-test step drives the workflow's own credential check with an empty
  token and with one, asserting the warning, the summary line and that the exit
  is zero -- so the behaviour cannot drift from what ships.

### Added

- **The release tag gate is tested on the decision it makes, not only on the
  path that runs.** Three of the four paths in `release-tag-gate.yml`'s
  decision step **skip** the tag check -- wrong base branch, no base branch, not
  a release branch -- and nothing tested which path a branch takes. A gate that
  skips is not a gate that passes (ADR-0034).

  `tests/release_tag_gate_decisions.py` reads that step **out of the workflow**
  and runs it against ten branch names: the four that should check, five that
  should skip, and `release/$(touch /tmp/pwned)`. The last is the case the
  step's own comment is about -- a ref a fork author controls reaches the script
  through the environment, never spliced into it -- and the table fails if that
  file ever appears.

  A second step renames the shipped step and requires the table to **fail**, so
  a table that has quietly stopped finding its subject cannot report ten passes.

  `release-tag-gate-defaults-can-pass` calls the workflow itself on this pull
  request, whose head is not a release branch, so the gate decides not to check
  and passes. Coverage moves from 29 exercised to 30, `not-yet` from 18 to 17.

### Added

- **A Docker fixture, and legs for `docker.yml` and `docker-scan.yml`.**
  `tests/fixtures/docker-image` is an Alpine base pinned by digest with a
  Dockerfile that **asserts its own contents at build time**, so a green
  `docker build .` -- the preset's shipped default -- means the image is right
  rather than that a build ran.

  `docker-scan.yml` is exercised as far as the credential: the leg builds the
  fixture and runs Trivy, while the Snyk step needs `snyk_token` and stays
  unexercised. `tests/workflow-coverage.yaml` says exactly that, so the claim
  and the gap are both written down.

  `docker-refuses-what-it-must` drives two failing directions: a Dockerfile
  whose own assertion is false fails the build, and the built image refuses a
  non-numeric amount. The second exists because the fixture's first version
  did not -- in ash, `$((sum + not-a-number))` is **0 and exits 0**, so
  `total abc` answered 0, and a fixture that lies about its own arithmetic
  proves nothing about the preset that builds it.

  Coverage moves from 27 exercised to 29, credential-bound from 12 to 11,
  `not-yet` from 19 to 18.

### Fixed

- **`docker-scan.yml` ran Snyk by default, which needs a credential.** With
  `run_snyk: true` a repository adopting this preset without a Snyk account got
  a failing scan step on its first run, for a scanner it never asked for --
  the same shape as `java-scan.yml`'s NVD key. It is opt-in now; Trivy runs
  either way and needs no credential.

  The evidence that the default was wrong is in the call sites: **both**
  repositories on this preset pass `run_snyk: false`, on all seven of their
  calls between them. Nobody has ever used the default, which is why nothing
  reported it.

  The leg also passes `fail_on_findings: false`, and the reason is in the
  workflow beside it: Trivy found CVEs in the Alpine base the first time this
  ran, which is the preset working. Whether a scan finds anything depends on
  the CVE state of a public image, so an assertion resting on it would go red
  on somebody else's schedule.

### Fixed

- **`rust-scan.yml` and `tauri-scan.yml` linted the library and nothing else.**
  `cargo clippy` checks the lib target unless told otherwise, so warnings in
  tests, benches and examples never reached the gate. Measured on 2026-09-28
  with one `len_zero` violation placed in test code:

  ```
  cargo clippy -- -D warnings                 exit 0
  cargo clippy --all-targets -- -D warnings   exit 101   error: length comparison to zero
  ```

  Both defaults carry `--all-targets` now, and the documentation pages that
  repeated the old line carry it too. A lint that cannot see most of what a
  repository writes is the kind that reports clean for years.

### Added

- **A Rust fixture, and legs for `rust.yml` and `rust-scan.yml`.**
  `tests/fixtures/rust-crate` is a dependency-free crate with its `Cargo.lock`
  committed, because `cargo audit` reads the lock file and a fixture that
  generated one per run would audit something different every time.

  `rust-refuses-what-it-must` drives three failing directions rather than
  asserting them: a warning in test code passes the old lint default and fails
  the shipped one, a failing test fails `cargo test --verbose`, and unformatted
  code fails `cargo fmt -- --check`. Each restores the fixture and re-runs the
  clean case, so a leg cannot pass by leaving the crate broken.

  Coverage moves from 25 exercised to 27, `not-yet` from 21 to 19.

  Two of those steps failed in CI first, for reasons worth keeping. `shell:
  bash` runs with `-e`, so `cargo clippy ... ; rc=$?` ends the step at the
  clippy run that is *meant* to fail -- locally they had been driven with
  `bash -c`, which has no `-e`. And the coverage gate's own refusal step named
  `rust.yml`, which left the list the moment this change gave it a leg: the
  gate's test carrying a second copy of the gate's data. It reads a name out of
  the list now.

### Fixed

- **`java-scan.yml`'s dependency check could not run at all.** Measured on
  2026-09-28 against a conventional two-file Maven project:

  ```
  [ERROR] Error updating the NVD Data
    caused by NvdApiException: Invalid API Key, length of 0 too short
  [INFO] BUILD FAILURE (21s)
  ```

  dependency-check 9.0 onward reads the NVD through an API that wants a key,
  and the preset neither passed one nor declared a secret for it. It has never
  had a consumer, so nothing found out.

  `dependency_check_command` is opt-in now, the workflow accepts an optional
  `nvd_api_key` secret, and the step receives it as an environment variable
  rather than interpolated into the command, where it could reach a log line.
  `docs/workflows.md` carries the line that turns it on. The fifth shipped
  default in this ladder that could not have worked.

### Added

- **Self-test legs for `java-scan.yml`, `python-scan.yml` and `vue-scan.yml`**,
  against the `jvm-maven`, `python-install` and `node-app` fixtures. The
  coverage list moves from 22 exercised to 25, and `not-yet` from 24 to 21.

  `jvm-refuses-what-it-must` drives the reason the dependency check is opt-in:
  it runs the old default and fails the leg if the NVD update ever succeeds
  without a key, so the reason stays true rather than becoming folklore.

- **The docs stop teaching a command that runs on neither Yarn line.** The
  defaults dropped `yarn install --frozen-lockfile && yarn dlx ...` in the
  previous release -- `dlx` is Yarn Berry only and `--frozen-lockfile` is Yarn 1
  syntax -- but the README and three documentation pages still carried it in
  copy-paste examples, eleven times. That is how something nobody can run
  outlives the default it came from. They use `npx` now, which ships with Node
  and prefers a binary already in `node_modules/.bin`.

  **Yarn Berry with PnP is documented as the exception**: with no
  `node_modules`, resolving a binary needs Yarn's own resolver, so such a
  repository overrides with `yarn install --immutable && yarn dlx ...` --
  Berry's own spelling on both halves. `docs/presets.md` carries it for both
  browser-runner presets.

  The leg reads the documents too, and refuses **the mixture** rather than the
  word: `yarn dlx` beside `--frozen-lockfile`. A blunter check refused the
  correct Berry override the moment it was written down, which is how a gate
  starts costing more than it catches.

- **The README stops claiming `java-scan.yml` lints and scans by default.** Both
  are opt-in, for reasons two releases apart: checkstyle fails on a project with
  no ruleset, and the NVD check needs a key.

### Added

- **Every reusable workflow now says what exercises it, or why nothing does.**
  Counted while writing it: **73** reusable workflows, **22** driven by a
  self-test leg. The other 51 were invisible -- not listed, not counted, and
  three defects found this month were in workflows nothing had ever run.

  `tests/workflow-coverage.yaml` puts each of the 51 in one of three groups,
  each with its reason: 12 **credential-bound** (a signing key, a store or
  registry credential, a deploy key -- verification stops at the
  authentication step and nothing past it is claimed), 15 that **change this
  repository** (running them would tag, release, deploy or push), and 24
  **not yet** covered, which is a rung of work rather than a blocker.

  `scripts/check_workflow_coverage.py` fails when a reusable workflow is in
  neither the suites nor the list, when a listed workflow has since gained a
  leg, and when an entry names a workflow that no longer exists.
  `workflow-coverage-is-declared` runs it and then drives all three refusals,
  because a gate that has never failed is a gate nobody has tested.

  The gate reads each suite's parsed jobs rather than grepping for `uses:`.
  Grepping counted the example call written inside the step that drives its own
  refusal, so it reported a workflow as covered because another step's shell
  script mentioned it.

### Fixed

- **`cypress.yml` and `playwright.yml` shipped an `e2e_command` that mixed the
  two Yarn lines.** `--frozen-lockfile` is Yarn 1 syntax and `dlx` exists only
  in Yarn Berry, so the default could not run as written. Measured on
  2026-09-28:

  ```
  yarn 1.22.22:  yarn install --frozen-lockfile   ok
                 yarn dlx cypress install         error Command "dlx" not found.
  ```

  Both now use `npx`, which ships with Node and works on either line -- and
  which the tail of the same command already relied on. Neither workflow has a
  consumer, so nothing was running this to find out.

### Added

- **A fixture and self-test legs for `pnpm.yml`, `node-scan.yml` and
  `react-scan.yml`.** `tests/fixtures/pnpm-app` is a dependency-free pnpm
  project with its lockfile committed, because `pnpm install
  --frozen-lockfile` is what the preset runs. The scan presets run against the
  existing `node-app` fixture, since they share node.yml's npm shape.

  `pnpm-refuses-what-it-must` drives three failing directions: a repository with
  no lockfile is refused at install with `ERR_PNPM_NO_LOCKFILE`, a failing test
  fails the shipped test default, and Yarn 1 is shown to have no `dlx` -- so the
  reason the browser-runner defaults changed stays true rather than becoming
  folklore.

  The pnpm and scan presets take no `concurrency_key`: they run their own job
  rather than calling `ci.yml`, and none declares a concurrency group.

- **The self-test suite is three files now.** GitHub allows a workflow to call
  at most **20 unique reusable workflows**; one file holding every preset
  reached it, and the way that surfaces is a `startup_failure` with no
  annotation while every other check stays green. Adding three legs is what
  crossed it -- 19 to 22.

  `self-test.yml` keeps the engine and this repository's own gates (3 called
  workflows), `self-test-web.yml` takes Node, PHP and Python (11), and
  `self-test-compiled.yml` takes JVM, .NET, Go and Godot (8). Each carries its
  own `assert-ran`, which waits on every job in its file -- checked, not
  assumed. Its "did this read `needs` at all" guard now trips on **zero** legs
  rather than fewer than ten: a floor is a second copy of how many legs a file
  holds, and with three files of 12, 19 and 21 the next leg moved between them
  would have failed a correct suite.

- **`pnpm.yml` could not cache for a project in a subdirectory.** `setup-node`
  with `cache: pnpm` looks for `pnpm-lock.yaml` at the **repository root**, so
  every consumer passing `working_directory` -- a monorepo package, anything
  not at the top -- failed with `Dependencies lock file is not found`. The
  cache is keyed on `${{ inputs.working_directory }}/pnpm-lock.yaml` now, the
  same file the install reads. Found by the new fixture, which lives in
  `tests/fixtures/pnpm-app` and so was the first caller to pass a
  `working_directory` at all.

- **A caller granting only `contents: read` cannot call `pnpm.yml` at all.**
  Its `report` job asks for `checks: write` and `pull-requests: read`, and a
  called workflow's permissions must be a subset of the caller's. The whole
  workflow is then rejected before any job starts -- `startup_failure`, no
  annotation, every other check green -- and the `if:` that would have skipped
  `report` changes nothing, because permissions are settled before anything
  runs.

  That is what a repository adopting this preset meets, so the self-test leg
  grants the three at job level rather than widening the file, and says why.
  Found by bisecting: the suite started once the pnpm leg was removed.

### Fixed

- **Two JVM presets shipped defaults that could not pass.** Both were measured
  on 2026-09-28 rather than read:

  `kotlin.yml` defaulted to `./gradlew lint` and `./gradlew assembleDebug`.
  Those are Android Gradle plugin tasks; on a plain Kotlin/JVM project Gradle
  answers `Task 'lint' not found in root project`. The defaults are now
  `./gradlew check -x test`, `./gradlew test` and `./gradlew build`, and the
  Android forms are in `docs/presets.md` for an app to pass.

  `java.yml` defaulted to `mvn -B -DskipTests checkstyle:check`, which resolves
  the checkstyle plugin whether or not the project configures it and then
  applies Sun's rules: **12 violations** on a conventional two-file project, a
  red build on correct code. Lint is opt-in now, with the line to enable it in
  the docs. A check that fires on correct input gets switched off, so it is
  worse than one that is absent.

  `java-scan.yml` carried the same checkstyle default and is now empty too --
  it has no consumer at all, so it had never fired on anything.

  Neither change can surprise a caller: all five call sites on `java.yml`,
  `java-gradle.yml` and `kotlin.yml` override every command, which is how these
  defaults survived unexercised while the workflows had consumers.

  The same wrong commands were written in three more places, each now
  corrected: `docs/workflows.md` listed the checkstyle default, the README
  presented the Android tasks as Kotlin's defaults, and
  `docs/private-repo-ci-strategy.md` told a **JVM** Gradle project to run
  `./gradlew lint`, which it does not have.

### Added

- **Fixtures and self-test legs for `java.yml`, `java-gradle.yml` and
  `kotlin.yml`.** `tests/fixtures/jvm-gradle` is a Kotlin/JVM Gradle project
  with its wrapper committed, as any Gradle repository has; `tests/fixtures/jvm-maven`
  is a conventional Maven project. Each preset runs against one at its shipped
  defaults and asserts the built artifact exists.

  `jvm-refuses-what-it-must` drives the failing direction: `lint` and
  `assembleDebug` are asserted **absent** on the Kotlin fixture, the old
  checkstyle default is asserted to fail on correct code, and a failing test is
  added to each fixture in turn to prove both test defaults can fail.

  The Gradle distribution is pinned by `distributionSha256Sum` and the wrapper
  jar is the one Gradle 8.10 ships. The first version of this fixture committed
  the wrapper jar from the machine's system Gradle -- 4.4.1, from 2017 -- which
  worked and was not what any repository has.

  `maven-surefire-plugin` is pinned at 3.5.2 in the Maven fixture because
  Maven's built-in 2.12.4 does not know about JUnit 5: the suite ran zero tests
  and the build was green, so the leg driving a failing test through it would
  have proved nothing.

### Changed

- **One pass over the action pins, replacing four dependabot pull requests**
  (#231, #232, #233, #234). Every SHA was resolved from the GitHub API rather
  than taken from the pull request that proposed it:

  | action | version |
  |---|---|
  | `actions/setup-node` | v7.0.0 |
  | `actions/setup-python` | v7.0.0 |
  | `github/codeql-action/upload-sarif` | v4.38.2 |
  | `ruby/setup-ruby` | v1.327.0 |

  Dependabot moves the SHA and leaves the comment beside it alone, so its four
  pull requests would each have left a pin reading `# v6.0.0` on a v7.0.0
  commit -- and that comment is not decoration: `scripts/update_pinned_actions.sh`
  reads it to decide which ref to re-resolve. A stale one points the next
  refresh at the wrong version.

  The same four actions were also pinned inconsistently across the tree -- the
  same SHA annotated `v7.0.0 @ 2026-09-10` in one file and `v7 @ 2026-07-21` in
  another, where `v7` is a moving tag. All 35 lines now carry the exact version
  and the date they were verified. `update_pinned_actions.sh --check` reports
  269 up-to-date, 0 stale, 0 warnings.

### Added

- **A fixture and self-test legs for `node.yml` and `react.yml`.** `react.yml`
  had no consumer and had never executed. Both presets now run against
  `tests/fixtures/node-app` at their **shipped defaults** -- nothing in the legs
  overrides `lint_command`, `test_command` or `build_command` -- so a default
  that cannot work fails the build instead of waiting for the first adopter.

  The fixture's scripts are silent when they succeed, so each writes a marker
  and the legs pass an `extra_command` that refuses to pass unless install,
  lint, test and build all left one. A step that quietly stopped running
  otherwise looks exactly like one that passed.

  `node-refuses-what-it-must` drives the failing direction, which a `uses:` job
  cannot: a failing test fails the test default; a package with no build script
  fails the build default and is told which script is missing; and the two
  presets are diffed, because `docs/presets.md` has always said to keep them in
  step and nothing checked it.

  **The defaults are unchanged, deliberately.** They were going to install once
  -- `install_command: npm ci`, with the `npm ci &&` dropped from lint and test
  -- until the call sites were read: of the six repositories on these two
  presets, three override `lint_command` with their own `npm ci && ...` (an
  install step would make that a third install, not a saving) and one drives
  pnpm through the preset, where a default `npm ci` fails outright for want of
  a `package-lock.json`. The double install is documented in `docs/presets.md`
  with the three lines that avoid it, `node-installs-once-when-asked` proves
  that path works, and a self-test step fails if the defaults change without
  those consumers in hand.

## 2026-09-27 — v0.37.0

### Added

- **`shell.yml`: a preset for repositories that are mostly Bash.** shellcheck
  over named paths, with an opt-in bats command and an opt-in formatter check.

  `shellcheck_severity` defaults to `warning`. `error` alone almost never
  fires, so it gates nothing; `info` includes `SC2086`, common enough to drown
  everything else.

  bats is opt-in: a preset that required it would fit almost nothing.

  `exclude_glob` takes several space-separated patterns, matched against
  `./path` so a top-level directory can be excluded too, and excluding
  everything is reported as that rather than as "no files found".

  It defaults to `*/script-helpers/*`, and the number excluded is printed next
  to the number checked: it can hide most of a tree, and an exclusion that size
  should not be invisible. Patterns are matched with pathname expansion off:
  with it on, a populated `scripts/script-helpers/` turned the pattern into its
  own file names and nothing was excluded (158 of 162 files checked in a real
  consumer).

  A `shellcheck_paths` entry that does not exist, and a path set matching no
  `*.sh`, both fail: a green run that checked nothing looks exactly like one
  that passed.

  Three self-test legs: this repository's own `scripts/` at the default, the
  fixture with bats, and the refusals. The refusal leg asserts the fixture
  fails at `warning` and passes at `error`, so it is testing the default rather
  than testing shellcheck.

## 2026-09-27 — v0.36.0

### Added

- **`django.yml` gains `makemigrations_command`.** Schema drift runs as its own
  step between the schema and the tests, and fails there:

  ```
  [INFO] Migrations (host): python manage.py makemigrations --check --dry-run --noinput
  Migrations for 'app':
      + Add field extra to thing
  [ERROR] Migrations failed (exit 1)
  ```

  A model changed without a migration generated for it is invisible to the
  suite -- `migrate` applies what exists and the tests pass against it -- and
  it breaks a deployment rather than a test. Its own step so the failure is not
  attributed to whichever test touched the changed model.

  It runs by default, and `makemigrations_command: ""` skips it. Keep
  `--noinput` in any replacement: `--check` and `--dry-run` both stop Django
  writing the migration, but neither stops the autodetector asking, so a
  renamed field blocks on `input()` until `timeout_minutes`.

  Two self-test legs. `django-drift-fails-at-the-migrations-step` drives the
  failing direction directly, because a `uses:` job cannot carry
  `continue-on-error`, and asserts the run stops at `Migrations` with the tests
  never reached. `django-skips-the-drift-check-when-asked` calls the preset
  with an empty command and fails if the step runs anyway.

  The fixture writes a marker when the check runs, and its `test` step refuses
  to pass without it -- a clean tree prints nothing, so a preset that silently
  stopped forwarding the input would otherwise look exactly like one that
  forwarded it.

  Both sqlite legs carry an explicit `concurrency_key`. The default group is
  keyed on the inputs that make a call distinct -- working directory, runner,
  `python_version`, `db_image`, `db_name` -- and the new leg matched the
  existing one on every one of them, so the pair cancelled each other. Caught
  by `assert-ran`, which counts a cancelled leg as a failure.

- **`django.yml`: the Django preset, and a fixture that drives it.** `python.yml`
  installs and runs pytest. Django needs two things it has no notion of -- a
  database its settings can reach, and the migrations applied before the suite
  runs -- so this calls script-helpers' `ci_django.sh` (pinned at 0.39.0), which
  means `scripts/ci_django.sh --workdir .` reproduces a runner failure on a
  laptop.

  ```yaml
  jobs:
    test:
      uses: nikolareljin/ci-helpers/.github/workflows/django.yml@production
      with:
        working_directory: backend
        db_image: postgres:16
        settings_module: config.settings.ci
  ```

  The connection reaches the project as environment -- `DATABASE_URL` and the
  discrete `DJANGO_DB_*` variables -- so a settings module that reads
  `os.environ` works unchanged in both places. `db_image: ""` uses sqlite and no
  service at all.

  Two `self-test.yml` legs drive it, because a preset nothing exercises is a
  preset nothing notices breaking. `tests/fixtures/django-app` installs
  `psycopg` through the preset's own `install_command` and really connects: its
  `test` step reads the row its `migrate` step wrote, from a different process,
  so a green run means the preset exported a usable connection rather than a
  plausible-looking URL. One leg is postgres with a deliberately non-default
  database name, the other is `db_image: ""`.

  The expected name is passed as an argument, not an environment prefix:
  `ci_django.sh` treats the first word of a step command as the program to
  probe for, so `NAME=value python manage.py test` is refused as a program
  called `NAME=value` before it runs. That is a script-helpers defect with a
  fix of its own; the fixture works around it rather than waiting.

- **`scripts/check_script_helpers_pins.sh`, run by `vendor-check.yml`.** Two
  things name a script-helpers version here -- `vendor/.script-helpers-ref` and
  a `ref:` in every workflow that checks the library out -- and nothing related
  them. `release-tag-gate.yml` still carries a comment recording a pin at 0.28.0
  against a vendored tree at 0.32.0, ending "nothing enforces the relationship".
  Now something does.

  Two files record what was vendored, and both are compared: the commit in
  `vendor/.script-helpers-sha` against what each workflow checks out, and the
  tag in `vendor/.script-helpers-ref` against each pin's comment. Each catches
  what the other cannot -- a pin whose comment was edited without its SHA reads
  as correct against the tag, and a pin moved to the right commit with a stale
  comment misleads every human who reads it. Offline, like
  `verify_vendor.sh --offline` beside it, because a gate that needs the network
  is a gate that gets switched off.

  Its own guard against examining zero pins was unreachable when zero pins were
  examined: the uniqueness check pipes through `grep .`, which exits 1 on empty
  input, and `pipefail` ended the script first. Found by running the case rather
  than reading it.

- **`tests/fixtures/laravel-app`, and two `self-test.yml` jobs that drive the
  preset with it.** `laravel.yml` had no caller anywhere: nothing exercised it,
  so nothing would have noticed it breaking.

  The fixture's `artisan` implements only the four subcommands the preset
  drives, and each asserts something the preset owns -- that `.env` was created,
  that `APP_KEY` was generated, and that the row `migrate` wrote is visible from
  the separate process running the tests. That last assertion is why the fixture
  is not a `true` command: `ci_laravel.sh` once used an in-memory sqlite
  database, where `migrate` reported every migration DONE and the next step
  answered "Migration table not found". Checking exit codes would have passed.

  One leg runs against MySQL with a deliberately non-default `db_root_password`,
  so a preset that drops that input fails rather than passing on the hard-coded
  value. The other runs with `db_image: ""` -- sqlite, no service at all.


- **`wp-build.yml`: the package a WordPress plugin ships, built in CI.** What
  ships is not what is in the repository -- a plugin needs its production
  dependencies vendored, its front-end assets built, and everything that exists
  only to develop it left out. Every plugin doing that itself is how two of them
  end up shipping different things.

  ```yaml
  jobs:
    package:
      uses: nikolareljin/ci-helpers/.github/workflows/wp-build.yml@production
      with:
        php_version: '8.3'
  ```

  The build itself is script-helpers' `ci_wp_build.sh`, pinned at 0.36.0, so the
  same code runs here and on a laptop: `scripts/ci_wp_build.sh --workdir .`
  produces the same package. Node is set up only when the plugin has a
  `package.json`, rather than installing a toolchain it never uses.

  Outputs `package_dir`, `package_zip` and `version`, so a caller can attach the
  archive to a release itself. This workflow deliberately does not create
  releases or move tags: a reusable workflow's `permissions` are static, so
  taking `contents: write` here would force every caller that only wants a build
  artifact to grant it.

  `self-test.yml` covers both halves of the `zip` input: one leg builds the
  archive and one builds with `zip: false` and asserts no archive appears and
  the artifact is the staged tree instead. That second branch decides what gets
  uploaded, and a caller would otherwise have been the one to find out.

  `self-test.yml` builds `tests/fixtures/wp-build`, a plugin carrying files that
  must ship and files that must not, and asserts the archive holds
  `wp-plugin.php`, `includes/thing.php` and `vendor/autoload.php` while holding
  no `tests/` and no `phpunit.xml.dist`. A self-test that only checked a zip
  appeared would pass while the package shipped development files.

  The staged tree's top level is printed in the log. A package is read by
  whoever deploys it, and a listing is the cheapest way to notice that
  `node_modules` shipped again.

### Changed

- **script-helpers 0.43.1, vendored and pinned.**

  ```
  before:  15 pin(s) all match the vendored ref 0.42.0 (02b19b9afbf7)
  after:   15 pin(s) all match the vendored ref 0.43.1 (4c593d95059a)
  ```

  0.43.1 over 0.43.0 for one fix that matters to a runner: with `HOME` unset
  the gate exited 1, which is its code for "a private name was found", so the
  hook refused the push and blamed a leak that was not there. A container or
  a cron job is exactly where that bites.

  This is the pin that makes the notes gate added last release able to do
  anything: 0.42.0's copy did not know `--strict-ambiguous`, so it returned 2
  for the unknown option and the sync warned instead of refusing. Verified
  against the vendored copy -- a note naming a private repository now exits 1.

  0.43.0 also makes `pre-push` run a shell repository's tests. It changes
  nothing here: this repo has no `Makefile` test target, no `tests/*_test.sh`
  and no `tests/*.bats`, so no runner matches and the hook behaves as before.

  `release-tag-gate.yml` carried a ten-line comment about a 0.28.0 pin that
  has not existed for fifteen releases, ending "Nothing enforces the
  relationship" -- which stopped being true when
  `check_script_helpers_pins.sh` shipped. Replaced with three lines that are
  true, and the claim was checked: moving one pin back makes the gate exit 1.

  Vendoring it needed `index` in `.git/private-names-allow`: the upstream
  changelog uses the word four times and a private repository is called that.
  `.git/` is per-clone, so the next clone hits the same refusal and needs the
  same line.

- **script-helpers 0.42.0, vendored and pinned.** All fifteen workflow pins and
  `vendor/script-helpers` move together:

  ```
  before:  15 script-helpers pin(s) all match the vendored ref 0.41.0 (5a1b0a7a8e95)
  after:   15 script-helpers pin(s) all match the vendored ref 0.42.0 (02b19b9afbf7)
  ```

  0.42.0 is what `makemigrations_command` forwards to: `ci_django.sh
  --check-command`.

- **script-helpers 0.41.0, vendored and pinned.** All fifteen workflow pins and
  `vendor/script-helpers` move together:

  ```
  before:  15 script-helpers pin(s) all match the vendored ref 0.40.0 (7edc91b65b46)
  after:   15 script-helpers pin(s) all match the vendored ref 0.41.0 (5a1b0a7a8e95)
  ```

  0.41.0 gives `ci_python.sh` an optional database (`--db-image`) and a
  repeatable `--env NAME=VALUE`. That is what Flask support turned out to be:
  of the six Flask applications measured, one used a database and five did not,
  so there is no `ci_flask.sh` and no preset that starts postgres by default.

- **`django-runs-against-a-real-database` is back to the clearer form.** It
  passed its expected database name as a positional argument, because
  `ci_django.sh` read the first word of a step command as the program and
  refused `EXPECT_DB_NAME=fixture_db python manage.py test` as a program called
  `EXPECT_DB_NAME=fixture_db`. script-helpers 0.40.0 fixed that.

  The expectation is now required for a server engine. If it stopped reaching
  the step -- which is precisely what the probe bug did -- the check would
  skip and the leg would pass having verified nothing, which would have made
  restoring this form prove the opposite of what it is here to prove.

  Writing it as an environment prefix again is also the most direct proof the
  repin works: against 0.39.0 the command is refused before it runs, and against
  the vendored copy it runs. The fixture accepts either form, so running it by
  hand still works.

- **script-helpers 0.40.0, vendored and pinned.** All fifteen workflow pins and
  `vendor/script-helpers` move together:

  ```
  before:  15 script-helpers pin(s) all match the vendored ref 0.39.0 (0879be9e2c43)
  after:   15 script-helpers pin(s) all match the vendored ref 0.40.0 (7edc91b65b46)
  ```

  0.40.0 fixes two things this repository ran into while `django.yml` was being
  written. A step command naming a path inside the project -- `bin/thing`,
  `.venv/bin/python`, `vendor/bin/phpunit` -- was refused before it ran, because
  the probe looked in the script's own directory. And an environment prefix was
  read as the program name, which cost a self-test leg a full cycle: the
  database had started, `psycopg` had installed and the migration had applied
  when the test step was refused for a program called `EXPECT_DB_NAME=fixture_db`.

  The `django-runs-against-a-real-database` leg works around that today by
  passing its expectation as a positional argument. The workaround can go once
  this is pinned, but removing it is a change of its own rather than part of a
  version bump.

- **`docs/presets.md` said every preset calls `ci.yml`.** Four do not:
  `laravel.yml`, `django.yml`, `wp-phpunit.yml` and `wp-build.yml` each run
  their own job and drive a script-helpers script. The page had been describing
  the old `laravel.yml` since it was rewired, and would have described
  `django.yml` wrongly the day it landed. It now also records why those four
  key their concurrency group on `db_image`: two legs differing only in the
  database shared a group, and the second cancelled the first.

- **script-helpers 0.39.0, vendored and pinned.** All fourteen workflow pins and
  `vendor/script-helpers` move together, which is now one command to verify
  rather than a thing to remember:

  ```
  before:  14 script-helpers pin(s) all match the vendored ref 0.38.1 (8da793bb6653)
  after:   14 script-helpers pin(s) all match the vendored ref 0.39.0 (0879be9e2c43)
  ```

  0.39.0 brings `lib/ci_stack.sh` -- one copy of the disposable-database
  machinery that `ci_laravel.sh` and `ci_wp_phpunit.sh` had each carried and
  drifted apart on -- and `scripts/ci_django.sh`, which `django.yml` will call.
  It also guards every EXIT trap in shipped code against running in an inherited
  subshell, which matters here because two of those traps run
  `docker compose down -v --remove-orphans` against the caller's stack.

- **Every script-helpers pin is 0.38.1, and the vendored copy with it.** There
  were four versions of one library in this repository at once: eleven
  workflows at 0.35.0, `wp-build.yml` at 0.36.0, `laravel.yml` at 0.38.0, and
  `vendor/script-helpers` at 0.35.0. A preset running an older copy of a script
  than the one this repository tests against is a difference nothing reports --
  both are green, and they differ only in the case the newer version fixed.

  0.38.1 matters immediately for `laravel.yml`, which starts a database on every
  run: before it, `ci_laravel.sh` removed the container without its anonymous
  volume and left roughly 200 MB behind each time.

- **`laravel.yml` runs script-helpers' `ci_laravel.sh` instead of a shell block
  nobody could run.** The Laravel-specific work -- create `.env`, generate
  `APP_KEY`, start the database, migrate, test, remove the database -- was
  inlined as a `test_command` heredoc in this file. A failure on a runner could
  only be reproduced by guessing at what CI had done differently.
  `scripts/ci_laravel.sh --workdir .` now runs the same code on a laptop.

  The input surface is unchanged, so no caller needs editing. Two inputs are
  added: `install_command` (empty by default, since `lint_command` already
  installs) and `migrate_command`, which defaults to
  `php artisan config:clear && php artisan migrate --force` -- the `config:clear`
  preserves what the inline block did, and matters because a cached config would
  send the migration at whatever `DB_*` it holds rather than the ones exported.

  `db_root_password` now reaches the database image. It used to be passed to
  `ci.yml`'s `db_env`; the script hard-coded `root` until script-helpers 0.38.0,
  so the value would have been accepted and discarded. Pinned at
  `3e3dd396` # 0.38.0.

  The database is started by the script rather than by `ci.yml`'s `db_image`.
  One mechanism, not two, which is the choice `wp-phpunit.yml` already records.

- **`check_floating_refs.sh` now also refuses a `ref:` that names a branch.**
  `uses:` is not the only way a workflow pulls in someone else's code: twelve
  workflows here check out script-helpers with `repository:` and `ref:`, and a
  `ref: main` there would put that library's moving head into every consumer's
  run. The existing pattern could not see it, because there is no `uses:` on the
  line. All twelve were already SHA-pinned, so nothing had to change to make
  this pass.

### Fixed

- **A bad `--repo` reported a pin mismatch.** `cd` failing under `set -e`
  exited 1, and 1 is `check_script_helpers_pins.sh`'s code for "at least one
  pin does not match" -- so a typo in the path looked like a finding, with no
  message. Exit 2 now, named.

- **A ref that does not exist surfaced as git's bare 128.** The sync now says
  which ref and which repository, and exits 3 like the other "cannot reach
  GitHub" failures.

- **`vendor/.script-helpers-notes.md` cited an internal repository by name, and
  the sync that wrote it now refuses to do that again.** The notes are upstream
  prose copied verbatim into a public repository, so a name in an upstream
  changelog lands here. Nothing checked what the copy carried.

  The check runs immediately after the file is written, which is the part that
  matters: placed beside the staging step instead, a re-sync at an unchanged
  ref rewrote the notes, put the name back, and exited 0 at `Already up to
  date` without ever reaching it. Verified by doing exactly that.

  The notes are written to a temporary file and moved into place only after
  the check passes, so a refused sync leaves the corrected file alone instead
  of overwriting it and then complaining.

  Exit codes are read individually -- 1 is a name and refuses, 2 is "could not
  check" and warns. A vendored gate too old to know `--strict-ambiguous` returns
  2 for the unknown option, and blocking on that would stop every consumer's
  sync until they upgraded. The flag is passed only when the vendored copy has
  it, so this becomes effective as the pin advances rather than breaking on the
  way there.

- **`self-test.yml`'s `assert-ran` checked a list of job names kept separately
  from the jobs it waits on.** The two drifted the first time a job was added:
  the new Laravel legs were in `needs` and absent from the list, so the gate
  reported success while one of them had been `cancelled`. It now reads
  `toJSON(needs)`, which cannot fall behind, and fails if it examines fewer than
  ten legs -- a malformed object would otherwise loop zero times and pass having
  checked nothing.


- **A leg was named `check -php8.2` when no WordPress version was given.** The
  label concatenated `"wp" + wp` and `"-php" + php`, so an empty `wp` left the
  separator hanging and the name read as though a version were missing. Seen on
  a real consumer, which passes `php_version` with its own compose file rather
  than `versions`.

  The parts are collected and joined now, so a missing one takes its separator
  with it:

  ```
  wp='',    php='8.2'  ->  php8.2
  wp='7.1', php='8.4'  ->  wp7.1-php8.4
  wp='7.1', php=''     ->  wp7.1
  wp='',    php=''     ->  default
  ```

- **The duplicate-leg check compared the wrong thing.** It compared
  `{wp, php}`, but the job name comes from the label, and distinct pairs can
  share one: `{"wp":"7.1","php":"8.4"}` and `{"wp":"7.1-php8.4"}` both label
  `wp7.1-php8.4`, so two legs with one name got through -- the failure the
  check exists to prevent, which GitHub reports without naming the input or
  the duplicate. It compares labels now, and says which one collided rather
  than printing the whole array.

## 2026-09-23 — v0.35.0

### Added

- **`wp-plugin-check.yml` generates the WordPress stack, so a plugin carries no
  compose file.** Three plugins in this fleet each wrote one. Compared
  structurally they were the same stack: `db` + `wordpress` + `wpcli`, the same
  `mariadb:10.11` and `wordpress:cli`, differing only in the WordPress image
  tag, the mount path and the name of a port variable.

  Set `wp_version` (or `versions`) and the workflow writes the stack to
  `${{ runner.temp }}`, outside the directory `wp plugin check` scans. The
  mount path comes from `plugin_slug`'s first segment, which is the directory
  WordPress expects; `plugin_dir` overrides it. `compose_file` still wins when
  set, for a repository needing services this does not describe.

  Only the tag forms the official image publishes are composed -- both parts,
  the PHP part alone, or neither. A tag that does not exist fails at pull time
  with a message about a manifest, which does not point back at these inputs.

- **`versions` runs one leg per `{wp, php}` pair.** A plugin testing five
  combinations was writing five near-identical jobs:

  ```yaml
  versions: '[{"wp":"6.2","php":"8.0"},{"wp":"7.1","php":"8.4"}]'
  ```

  Resolved in one place so the check job exists once rather than once per mode:
  an empty `versions` yields a single leg carrying `wp_version` /
  `php_version`, so a caller that never heard of the matrix behaves as before.

  Refused rather than expanded: a non-array, an empty array, an entry without a
  non-blank `wp`, and two entries naming one pair. An empty matrix reports as a
  skipped job, and a skipped job reads like a pass. GitHub's own error for
  duplicate legs names neither the input nor the duplicate.

  Each leg carries a label, because a matrix over objects otherwise names its
  jobs `map[php:8.4 wp:7.1]`. A failure now says `check wp6.2-php8.0`.

  A self-test leg runs two of them against a fixture plugin, on generated
  stacks. The fixture passes cleanly on its own, so a failure there is the
  workflow's rather than the plugin's.

- **`wp-phpunit.yml`: a WordPress plugin's own tests, against the WordPress
  test suite.** `wp-plugin-check.yml` checks how a plugin is packaged; nothing
  ran what it does. A plugin's `tests/bootstrap.php` is written against the
  WordPress test library, which expects `WP_TESTS_DIR` to hold
  `includes/functions.php` and a `wp-tests-config.php` naming a real database.

  The provisioning lives in script-helpers' `ci_wp_phpunit.sh`, so the same
  code runs in CI and on a laptop:

  ```bash
  scripts/ci_wp_phpunit.sh --wp-version 7.1 \
    --db-image mysql:8.0 --php-image php:8.3-cli --workdir path/to/plugin
  ```

  Every plugin otherwise keeps its own `bin/install-wp-tests.sh`, and a
  developer cannot run what CI runs.

  The preset is a standalone job rather than a delegation to `php.yml`: a
  reusable workflow cannot add a step to another's job, and the script has to
  run as one. It sets PHP up itself and keeps `install_command`,
  `lint_command`, `build_command` and `extra_command`, so a plugin adds its own
  verifications without forking the workflow. The script starts the database
  and removes it afterwards, so `ci.yml`'s `db_image` is not involved: one
  mechanism rather than two.

  Library and core come from one `wordpress-develop` tarball, so they cannot
  disagree about the version. Those tags are always `X.Y.Z`, so a bare minor
  like `7.1` is resolved to its newest patch; requested as a tag it answers 404
  with a message about a missing ref, which says nothing about versions.

  Values reach the script as environment rather than interpolated into a
  command line, so a password containing a quote cannot break quoting or run as
  code.

  Verified on a runner, not simulated: the self-test leg provisions WordPress
  7.1.2 against MySQL and runs a fixture plugin whose tests assert
  `wp_insert_post` exists, so a green run proves WordPress loaded.

  ```
  Database ready after 8s
  WordPress under test: 7.1.2 (requested '7.1')
  OK (2 tests, 2 assertions)
  ```

- **script-helpers pinned at 0.35.0**, all twelve checkouts, and the vendored
  copy re-synced to match.


## 2026-09-23 — v0.34.0

### Fixed

- **The WordPress and Pimcore checks scanned a copy of `script-helpers` and
  counted it against the caller.** Both clone this library into the caller's
  workspace, and the workspace is what `plugin_src` / `bundle_src` point at. So
  `wp plugin check` was handed all 276 files of it, and the `hidden_files`
  check fires once per file under a dot directory:

  ```
  without .script-helpers   1 error,   10 files
  with .script-helpers      146 errors, 155 files
  ```

  The second row is what a consumer's CI reported. Reproduced locally by
  unpacking this library into the plugin directory and getting the same two
  numbers, so it is the same defect rather than a lookalike.

  `actions/checkout` refuses a path outside the workspace, so the clone still
  lands there and is moved to `${{ runner.temp }}` before anything runs. The
  helper is invoked from there.

  `pr-gate.yml` and `release-tag-gate.yml` also clone into the workspace. They
  are left alone: they run one script and scan nothing, and `pr-gate.yml` is
  the most-called workflow in the fleet.

### Added

- **`exclude_directories` and `exclude_files` on `wp-plugin-check.yml`,
  forwarded to `wp plugin check`** (script-helpers 0.34.0).

  Moving the clone fixes what this library caused. A plugin repository still
  carries a `vendor/` tree, dotfiles and CI directories that are not part of
  what ships, and `wp plugin check` reports every file it is given. The
  defaults name those:

  | input | default |
  |---|---|
  | `exclude_directories` | `vendor,node_modules,.git,.github` |
  | `exclude_files` | `.gitignore,.gitattributes,.editorconfig,.distignore` |

  `test` is deliberately not in the default: a plugin that ships a `test`
  directory would have it silently skipped. A caller scanning an already
  packaged plugin passes empty strings.

### Changed

- **`docs/workflows.md` lists every `wp-plugin-check.yml` input.** Reviewing
  this change found the new ones missing from that list, and then that 14 of
  the 29 were already absent: `multisite`, `activate_network`, every admin
  credential, the service names, `host_port`, `cleanup` and more. A list that
  names half the inputs reads as complete, so a caller would conclude the rest
  do not exist. Generated from the workflow rather than written by hand, and
  checked back against it.

- **script-helpers pinned at 0.34.0**, all eleven checkouts, and the vendored
  copy re-synced to match. `verify_vendor.sh` passes, including the comparison
  against upstream at that SHA.

## 2026-09-23 — v0.33.1

### Fixed

- **The WordPress and Pimcore checks were pinned to a script-helpers commit
  from 2026-04-11, and one of them was broken by it.** `wp-plugin-check.yml`
  and `pimcore-bundle-check.yml` pinned `3d70d24`. In that version
  `ci_wp_plugin_check.sh` exported the plugin source path as given:

  ```bash
  export "$plugin_src_env"="$plugin_src"      # "." verbatim
  ```

  Compose resolves a relative path against the compose file's directory, so a
  caller passing `plugin_src: .` with `compose_file: test/docker-compose.yml`
  had `test/` mounted as its plugin directory. WP-CLI then reported
  `The '<plugin>' plugin could not be found` and the job failed. Confirmed from
  inside the container, where the mounted plugin directory held the compose
  files.

  Moving the pin alone was not enough. Every script-helpers release after that
  commit removed `--php-version` from both helpers, so a newer pin failed with
  `Unknown argument: --php-version`, and the releases in between carried a
  `wp --config` call that WP-CLI refuses. 0.33.0 is the first with all three
  resolved.

  `php_version` remains a workflow input: it still drives the `Setup PHP` step,
  and Pimcore's `php_version_env` export. Only the argument to the helper is
  gone, because the helper no longer takes one.

### Changed

- **One script-helpers pin, not three.** All eleven checkouts now name 0.33.0.
  They were spread across `3d70d24`, `df62393` (0.28.0) and `1bb1977`.

  For the nine that were not broken this is a no-op, checked rather than
  assumed: `release_notes.sh`, `check_release_tag.sh` and
  `check_changelog_section.sh` are byte-identical between their old pins and
  0.33.0, and every flag each workflow passes is still accepted.

  `release-tag-gate.yml` also carried a comment saying its pin matched
  `vendor/.script-helpers-sha`. It did not: the pin was 0.28.0 while the
  vendored tree is 0.32.0. The comment now says what is true.

  `vendor/script-helpers` is re-vendored to 0.33.0 in the same change, which is
  what `README.md` and `AGENTS.md` both say to do whenever script-helpers cuts
  a release. `vendor-check.yml` not checking currency means CI will not force
  it, not that it should be skipped. `verify_vendor.sh` passes, including the
  online comparison against upstream at that SHA.

  With that, `release-tag-gate.yml`'s pin matches `vendor/.script-helpers-sha`
  again. Nothing enforces that relationship, so the comment there now says when
  to re-read it rather than asserting it holds.

## 2026-09-22 — v0.33.0

### Added

- **`go-pr-gate.yml`: the Go preset for the pull request gate.** `go.yml` sits in
  front of the CI engine and supplies the Go defaults; nothing sat in front of
  `pr-gate.yml`. A Go repository therefore chose between naming a version, a
  local pin that drifts from the shared default, and naming none, in which case
  the gate never runs `Setup Go` and the job builds on whatever the runner image
  ships with no module cache.

  The reference Go adopter was in the second state on every run for months while
  its `go.mod` declared `go 1.25.0`; it passed only because the image was newer.

  Defaults are `go.yml`'s identically, so a caller using both gets the same
  toolchain on a push and on a pull request. `check_release_tag` and
  `release_branch` are forwarded, so adopting it costs no access to the gate's
  own inputs.

  It takes no `modules` input: `go.yml` fans out over several `go.mod` files and
  the pull request gate does not, so a multi-module repository calls `go.yml` on
  `pull_request` instead, which is what the pilot does.

  Two self-test legs, because one proves nothing: the first takes the default and
  asserts `go version` reports 1.25, and the second names 1.24 and asserts it
  reports 1.24. Asserting only the default would pass with `Setup Go` skipped,
  since the image already ships a 1.25.

## 2026-09-22 — v0.32.0

### Added

- **`go.yml` takes a `modules` input: a JSON array of directories, one CI leg
  each.** A repository with several `go.mod` files needed one `uses:` block per
  module. One consumer has five modules, wires three, and leaves two untested --
  including one that would pass. Writing a job per module by hand is the pattern
  this library exists to remove.

  A module holding `go.mod` and no packages is **skipped, not failed**.
  `go build ./...` tolerates it with a warning, but `go vet ./...` and
  `go test ./...` both exit 1 with "no packages to vet", so one such module
  blocked adoption outright. The predicate is `go list -e ./...`: `-e` still
  lists a package whose imports do not resolve, so a module that is merely
  broken cannot be mistaken for an empty one and skipped green. The skip states
  its reason in the log and in the job summary.

  Leaving `modules` unset changes nothing: the preset runs the single job it
  always has, still called `ci`. Folding that case into the matrix would have
  renamed the check to `go (.)` and left every consumer ruleset requiring a
  check that no longer reports.

  The input is refused rather than expanded to nothing when it is not a
  non-empty JSON array, when an entry is absolute or contains `..`, or when two
  entries normalise to the same directory. An empty matrix reports as a skipped
  job, and a skipped job reads like a pass.

  Three self-test legs cover it: the three-module fixture (one module empty),
  the resolver driven through nine refusals and five normalisations, and the
  exemption check below. Each leg's test asserts its own module's name, so a leg
  that ran in the repository root or in its neighbour fails rather than passes.

- **`csharp.yml` can build a Windows-only target.** `runner` defaulted to
  `ubuntu-latest` while the fleet's one production C# application targets a
  Windows-only framework, so the preset could not serve it at all: the Windows
  Desktop targeting pack is absent on Linux and the SDK refuses the build. The
  input is now documented with that case, and two self-test legs cover it --
  `tests/fixtures/csharp-windows` (`net8.0-windows`, `UseWindowsForms`) builds
  on `windows-latest`, and the same fixture on Linux must fail *and* say why.

  The Linux leg asserts the reason, not just the failure. A missing SDK or a
  restore error fails too, and a test that accepted any non-zero exit would read
  as a pass while proving nothing about Windows targeting.

- **A Unity preset, `unity.yml`, inert until a repository arms it.** Unity is not
  a variant of the C# preset: it needs licence activation, a `Library` cache that
  dwarfs every other cache here, and a macOS runner for an iOS export, and an
  editor run bills by the minute where `dotnet build` takes seconds.

  It does nothing unless the repository variable `UNITY_CI` is `true`. Anything
  else, unset included, and the run reports that it is not armed and stops before
  checkout. The switch is a variable rather than an input so arming it is a
  deliberate act in a repository's settings, not a line a merge can introduce.

  The gate job also refuses, in seconds and before any runner starts, an unknown
  `test_mode`, an absolute or `..`-containing `project_path`, and being armed with
  no usable licence -- the editor otherwise discovers a missing licence minutes
  into a billed run and reports it as a missing file.

  It carries its own concurrency group, because it does not call the engine and
  so inherits none: without one, two pushes a minute apart run two concurrent
  editor runs and bill for both. The key carries `project_path`, `runner` and
  `test_mode` rather than the ref alone, so a caller testing two projects or two
  modes does not cancel its own legs -- the defect `ci.yml` carried until 0.26.0.

  A .NET test harness outside the asset tree keeps using `csharp.yml`; this preset
  is for tests that need the editor.

  The gate is covered by a self-test leg in both directions. The editor run is
  not: this repository holds no Unity licence, and a workflow that has never run
  is exactly the shape the C# preset was in when it could not have passed
  anywhere. That limitation is written into the docs rather than left implied.

- **`scripts/check_changelog_structure.py`, run by `pre-commit` and by
  `workflow-yaml-check.yml`.** Release notes are cut from one CHANGELOG section.
  On 2026-09-21 a second `## Unreleased` was added above the existing one, and
  everything under the lower heading -- a feature merged that morning -- would
  have been dropped from the next release while the file still appeared to
  contain it. `check_changelog_section.sh` did not notice, because it asks
  whether a section for the version exists and has entries, which was true of
  the top one.

  Three rules, kept narrow on purpose: at most one `## Unreleased`, no released
  section above it, and no version in two headings. It does **not** police the
  shape of a released heading -- this file's history holds four, including 20
  date-only ones and 49 without the `v` that was adopted late, and a check that
  cannot pass gets deleted rather than obeyed.

  The version rule reads the heading's version *field*, not any SemVer on the
  line. Reading the whole line took a dotted date (`## 2026.09.21`) for a version
  and took a dependency named in prose (`- bump Node 20.1.0`) for the section's
  version, so two headings mentioning one dependency collided. A false duplicate
  fails a correct changelog, and a gate that cries wolf gets switched off.

  Verified against the actual broken commit from that day, not only against
  fixtures. The self-test leg asserts all three refusals, and three files that
  must still pass: date-only headings, a dotted date, and a dependency version
  named in two headings.

  Its success line reports what it found -- "no Unreleased section" or "one
  Unreleased section, at the top" -- rather than asserting the latter
  unconditionally, which it did when cutting this release and would have shipped
  as a gate describing a state it had not checked.

### Changed

- **`scripts/check_engine_inputs.py` exempts a forward by job, not by
  workflow.** `go.yml` forwards `working_directory` and `concurrency_key`
  verbatim from its single-module job and derives them per leg in its fan-out
  job; a workflow-wide exemption would have excused the first as well. An
  exemption naming a workflow, job or input that does not exist now fails the
  run with exit 2 rather than standing ready to excuse whatever is written in
  its place -- checked against this repository's own tree only, since `--root`
  exists to check a tree that holds none of these workflows.

### Fixed

- **The documented Go default said 1.24 in nine places.** v0.31.0 changed
  `go.yml`, `go-scan.yml`, `go-deploy.yml` and `go-release.yml` to 1.25 and left
  `docs/presets.md`, `docs/usage.md`, `docs/workflows.md`,
  `docs/private-repo-ci-strategy.md` and `README.md` describing the old value.

- **The C# preset's documented default commands used a `--` separator the
  workflow does not use.** `docs/presets.md` showed
  `dotnet restore -- "<project>"`; the preset splices
  `dotnet restore "<project>"`. The documented form would not have behaved as
  written -- `dotnet test` rejects `--`.

## 2026-09-21 — v0.31.0

### Changed

- **The Go default is 1.25, was 1.24.** The fleet's largest Go consumer declares
  `go 1.25.0`, so the old default failed outright with
  `go.mod requires go >= 1.25.0`. It passed its own version, which is why
  nothing caught it. Applied to `go.yml`, `go-scan.yml`, `go-deploy.yml` and
  `go-release.yml`.

### Added

- **`go-release.yml` can opt into cgo.** It hardcoded `CGO_ENABLED=0`, so a
  repository with a build-tag-gated cgo path could never ship it: the tag keeps
  it out of the default build correctly, and the release path had no way in.
  `cgo_enabled` is off by default and must stay that way, because a cgo binary
  links against the build machine's libc. `cgo_packages` installs the headers a
  cgo path needs, validated as package names rather than passed to apt as given.

  A cgo build for a target that is not the runner's platform is **refused**.
  Cross-compiling cgo needs a cross toolchain, and emitting a host binary under
  a cross-named file is worse than failing.

- **`go-scan.yml` runs `govulncheck`, pinned and off by default.** `gosec` is a
  static analyser over this repository's own code; it is not a dependency audit.
  Pinned to `v1.7.0`, not the newest: `x/vuln` v1.8.0 declares
  `go 1.26.0` and `setup-go` sets `GOTOOLCHAIN=local`, so it installs on a
  developer machine and fails in CI. The version is validated as `vX.Y.Z`: a
  floating `@latest` changes the gate's
  behaviour without a commit, and a new advisory class turns every consumer red
  on a day nobody shipped.

  A self-test leg runs the pinned version against a fixture that depends on
  `golang.org/x/text@v0.3.0` and calls into the vulnerable symbol, and fails if
  it passes. A vulnerability checker is easy to write so that it finds none, and
  a green scan does not distinguish "no advisories" from "never looked".
  govulncheck exits 3, not 1, so the step relies on non-zero.

## 2026-09-21 — v0.30.1

### Changed

- **Documented that a full release must refresh the action pins first**
  (`docs/RELEASE_RC_PR.md`). Dependabot opens one pull request per action and
  moves the SHA without touching the version comment, so merging them leaves
  pins whose comments name a version they no longer point at. The pin audit and
  the security audit both read those comments.

- **Seven third-party action pins advanced**, consolidating six Dependabot pull
  requests into one release: `ruby/setup-ruby` to v1.324.0,
  `docker/setup-qemu-action` to v4.4.0, `docker/build-push-action` to v7.4.0,
  `docker/setup-buildx-action` to v4.4.1, and `github/codeql-action/upload-sarif`
  to v4.38.1 in three places.

  Each new SHA was resolved from the upstream tag and compared against what
  Dependabot proposed; all seven match. `codeql-action` needed the annotated tag
  dereferenced, since `git/ref/tags` returns the tag object rather than the
  commit.

  The version comments were rewritten, which the bots do not do. Dependabot
  moves the SHA and leaves `# v1.321.0 @ 2026-09-10` in place, so merging the
  six as-is would have left every pin carrying a comment naming the version it
  no longer points at. The pin audit reads those comments.

## 2026-09-21 — v0.30.0

### Added

- **`submodules` on `ci.yml` and `pr-gate.yml`, threaded through all 14 callers.**
  Nothing in this library mentioned submodules before, so a consumer vendoring a
  shared library as one ran its lint and tests against a tree where the library
  was absent. Seven repositories in the fleet work around it today by prefixing
  every command with a submodule update.

  It is a string — `false`, `true`, `recursive` — because `recursive` is a third
  state a boolean cannot express, and it is **validated before checkout rather
  than passed straight through**. `actions/checkout` upper-cases the value and
  compares it against `TRUE` and `RECURSIVE`: `yes`, `1`, `on` and every typo
  mean false and say nothing, which is the exact failure the input exists to
  remove. Public submodules only — checkout's credentials are scoped to the
  calling repository, so a private submodule returns 403, and fixing that needs
  a `secrets:` declaration at fifteen call sites.

- **`cache` on `ci.yml` and `pr-gate.yml`, defaulting to on.** Every run was a
  cold restore, so moving a repository onto the shared engine made its CI slower
  than the hand-rolled workflow it replaced — and a shared library that is
  slower than what it replaces does not get adopted.

  Caching is routed through each `setup-*` action's own option, so no new
  third-party action enters the SHA-pin audit, and **which toolchains are on is
  detected from the tree rather than assumed**. That is not defensiveness:
  `setup-node` and `setup-dotnet` *fail the job* when told to cache with no
  lockfile present, so a blanket default would have been a new class of red
  build across every consumer. Three findings are encoded in the probe rather
  than left to be rediscovered — poetry and pipenv cannot be cached here at all,
  because `setup-python` resolves their cache directories by running those
  binaries and the setup step runs before `install_command`; `setup-go` and
  `setup-dotnet` read `cache` as a YAML boolean and throw on an empty string, so
  they always receive a literal true or false; and `cache-dependency-path` is
  always set, because `setup-node` otherwise searches the workspace root
  non-recursively and a monorepo working directory fails hard.

  For Go this is a **fix**, not a new feature: `setup-go` already defaults its
  own `cache` to true, so every Go consumer has been caching all along — and
  hitting "Dependencies file is not found" whenever there was no `go.sum`. The
  probe now switches it off in that case.

- **`scripts/check_engine_inputs.py`, and it is wired into the pre-commit hook
  and `workflow-yaml-check.yml`.** It requires every workflow that reaches the
  engine to declare each pass-through input with the engine's default and
  forward it verbatim, following the graph transitively so `laravel.yml` →
  `php.yml` → `ci.yml` is checked at both hops. It also asserts that
  `docs/workflows.md` names every engine input.

  Scope is an explicit set rather than every input, because presets differ from
  the engine deliberately and a check demanding otherwise could not pass. Its
  failing direction is exercised by a self-test leg against a generated tree,
  and it was run against the unfixed tree before anything was fixed.

- **A Godot preset (`godot.yml`), with `godot_version` and `godot_use_dotnet`
  on the engine.** There was no way to build a Godot repository here at all.
  Two properties of the engine decide whether such a pipeline means anything,
  and both are encoded in the preset rather than left for each adopter to
  rediscover.

  Godot resolves `class_name` through `.godot/global_script_class_cache.cfg`,
  which an import builds and which is not in version control. Every CI run
  starts without it, so any script naming a class fails to parse, `preload()`
  returns an invalid script and `.tres` files load as a bare `Resource`. The
  default `lint_command` is that import.

  And **Godot's exit status is not a verdict** — measured on 4.3, not inherited
  from folklore. A script that fails to parse exits 1, but an error printed
  while a script runs (`push_error`, a format string with more placeholders
  than arguments) leaves the status at 0, and so does `--import` over a project
  whose scripts do not parse. Both defaults therefore read the log. There is no
  honest default `test_command` under that constraint, so the default **fails**
  and says what to write instead; `docs/presets.md` carries a snippet, which
  lists what is harmless and fails on everything else rather than listing the
  errors to look for.

  `setup-godot` needs a three-part version. The two-part one in `project.godot`
  is refused with `Invalid version` before any step runs, which is how a
  repository can carry a validation workflow that has never once succeeded, so
  `godot_version` defaults to `4.3.0` and the docs say to write it that way.
  `godot_version` also joins the concurrency key, so a version matrix does not
  cancel its own legs.

  Four self-test legs against two fixtures — one project that imports cleanly
  and one that deliberately does not. Two of them assert the defaults **fail**:
  the lint default over the broken project, and the test default as declared in
  the file. The first version of this preset trusted `--import`'s exit status
  and was a parse gate that could never fail.

### Fixed

- **`timeout_minutes` reaches the engine from every preset.** It has been an
  engine input since 0.19.0, but only `kotlin.yml` and `java-gradle.yml`
  forwarded it, so a repository going through any of the other eleven presets
  could not raise its timeout without editing this library. Three documentation
  pages asserted otherwise.

  The default stays at 20, now on measurement instead of assertion: the fleet's
  largest Go consumer runs 512 test functions and its engine job finishes in 40
  seconds cold, and across twelve sampled consumers the slowest successful run
  was 7 minutes. Nothing is pressing against the cap, and raising it would only
  weaken a billing control. Behaviour is unchanged for every existing consumer.

- **`docs/workflows.md` lists the six inputs it had been missing** — `db_image`,
  `db_env`, `db_ports`, `db_health_cmd`, `db_wait_seconds` and `extra_env` — and
  `docs/presets.md` no longer claims every preset takes the same inputs as the
  engine, which was already untrue.

## 2026-09-20 — v0.29.0

### Added

- **`tests/fixtures/csharp-project` and self-test legs for C#.** The fixture
  reproduces `MSB1011`, builds when given the project, passes lint when
  formatted and **fails** lint when not. Both directions are asserted: a default
  that failed on everything would have looked healthy against a fixture that
  only proved failure.

  `assert-ran` now covers every leg rather than only the Python one, and still
  treats `skipped` as failure.



- **`scripts/check_vendor_currency.sh` — say when script-helpers has moved on.**
  `vendor/script-helpers` is a committed copy pinned by
  `vendor/.script-helpers-ref`. Two things already watch it: `vendor-check.yml`
  proves the copy is *usable* on every pull request, and `security-weekly.yml`'s
  vendor-drift job catches a tree that no longer matches its own recorded pin.
  Neither answers the remaining question — *upstream has released since you
  pinned this* — and `vendor-check.yml`'s header is explicit that currency must
  not be a CI check, because an upstream release would then turn every open pull
  request red for a reason unrelated to the change under review.

  So this is a developer-time notice. It exits immediately when `$CI` is set,
  reports by default and only fails with `--strict`, is throttled to one network
  round trip a day via a stamp in `.git/`, and is silent both when the copy is
  current and when upstream is unreachable. `--offer` prompts and, on yes, runs
  the sync and then `verify_vendor.sh` — because a copy is only safe while that
  still passes.

  It compares against where **`production`** points rather than the newest tag,
  since that is the ref consumers follow, and the tag pattern accepts `X.Y.Z`
  only, so a release candidate is never offered.

  Wired into `.githooks/pre-commit` as `|| true`: a notice, never a gate.

  It reports the current state honestly — the vendored copy is pinned at
  `0.28.0` while upstream `production` is `0.30.0`, three releases back.


- **`vendor/.script-helpers-notes.md` — what a pin actually brings.** Upstream's
  `CHANGELOG.md` is not vendored: 116K this repository never reads, and it names
  this repository often enough that the circular-reference check refuses it. The
  two projects reference each other constantly, so that is a recurring collision,
  not bad luck. The question it answered is still worth answering, so the sync
  now records it next to the pin instead — the changelog entries **between the
  previous pin and the new one**, which is the question a reviewer actually has
  when approving a hundred-file generated diff.

  It lives in `vendor/` rather than `vendor/script-helpers/`, which is what makes
  it work: the circular check greps the vendored tree only, and the upstream file
  comparison compares that tree only. The notes quote upstream prose — four
  mentions of this repository at `0.31.0` — and trip neither.

  It is derived, not verified. Nothing gates it against being hand-edited, and
  the file says so in its own header.

### Changed

- **Re-vendored script-helpers `0.28.0` -> `0.31.0`**, four releases on. The
  copy predated the `preflight.sh` submodule fix and the `pin_production.sh`
  rollback fix, and `check_vendor_currency.sh` — added one release ago — is what
  said so.

- **The vendored copy now carries only what this repository runs** — `helpers.sh`,
  the `lib/` modules loaded through `shlib_import`, and `scripts/`. `docs/`,
  `CHANGELOG.md` and `tests/` are no longer copied: 890K and 45 files that
  nothing here has ever read.
  Two checks objected to the surplus in one re-vendor. `verify_vendor.sh`
  refuses a vendored tree that names this repository, and `0.31.0` brought two
  files that do — a changelog sentence about leaving `@production` refs
  floating, and a stylesheet attribution comment. Separately, gitleaks flagged a
  synthetic token in `tests/publish_homebrew_test.sh`.

  Neither is a defect upstream. That token is a deliberate stand-in and stays
  where it is: it is what proves `publish_homebrew` keeps a token out of `argv`.
  And neither check was narrowed to admit them — a scanner that reasons about
  whether a secret is *really* a secret is worth nothing.

  Not copying files this repository never reads removes both classes of false
  positive instead of the checks that catch them. The alternative was a
  per-fixture allowlist in `.gitleaks.toml`, maintained forever, each entry a
  standing exemption in a secret scanner. `VENDOR_EXCLUDES` and
  `FORBIDDEN_PATHS` are kept in step, as the comment on each already required.

### Fixed

- **The C# preset could not succeed on any repository.** Its lint default
  installed the standalone `dotnet-format` tool and then passed it
  `--verify-no-changes`, a flag only the SDK's built-in `dotnet format` accepts.
  The tool reads it as a file name:

  ```
  The file '--verify-no-changes' does not appear to be a valid project or solution file.
  ```

  Measured on SDK 8.0.425 the install itself *succeeds* — it installs v5.1.2 — so
  this was a new flag handed to an old tool, not a delisted package. The default
  is now the built-in. Nothing had noticed because no repository had ever called
  this preset.

- **A directory holding both a solution and a project could not build.** A bare
  `dotnet build` fails with `MSB1011`; a project in a subdirectory fails with
  `MSB1003`. A new `project` input is passed to the default restore, build, test
  and format commands.

  The collision turns on the **base names**, which is worth knowing: `App.sln`
  beside `App.csproj` is picked silently and succeeds, while `Solution.sln`
  beside `App.csproj` is refused. A repository can look fine until it renames
  something — and a fixture named the obvious way proves nothing, which the
  first version of this one demonstrated by passing.

- **`project` is validated, and the rule has one definition.**
  `validate-dotnet-project.yml` refuses a value that could change a command's
  meaning, that begins with `-` (which `dotnet` reads as a flag, and quoting does
  not prevent), or that has a leading or trailing space (which fails inside
  dotnet as a missing file). Both presets call it; `csharp-scan.yml` previously
  had no check at all while using the same input.

  It is a reusable workflow, not a composite action: a relative workflow
  reference resolves to this repository at the caller's commit, while a relative
  action path would resolve against the consumer's checkout.

  The project is passed positionally rather than after `--`. `--` works for
  `dotnet format`, `restore` and `build`, but `dotnet test` treats everything
  after it as arguments for the test runner, so the project is never seen and
  the command fails with `MSB1011`. Measured per subcommand rather than assumed
  from one.


- **The sync could not rebuild the tree it replaces.**
  `sync_script_helpers.sh` sources `helpers.sh` from `vendor/script-helpers`, so
  deleting that directory — the obvious move when a vendored copy looks wrong —
  broke the script that exists to restore it, on its first line. The only way out
  was a manual `git checkout` of the directory being replaced. It now falls back
  to plain output when the library is absent, and bootstraps from nothing.

## 2026-09-19 — v0.28.0

### Fixed

- **A release candidate would have been published as the Latest release.**
  `create-github-release.yml` passed no `prerelease` flag, so
  `softprops/action-gh-release` defaulted it to `false` and GitHub marked the
  candidate as the repository's **Latest** release — the version anyone landing
  on the releases page sees as current.

  That is the same mistake as letting a candidate advance a floating
  `production` ref, on a different surface, and it would have shown up on the
  first candidate this repository ever cut. A tag carrying a pre-release suffix
  is now published with `prerelease: true` and `make_latest: false`, and says so
  with a `::notice::`.

  No caller changes behaviour: a final `X.Y.Z` gets `prerelease: false` and
  `make_latest: true`, which is what the action already defaulted to, and no
  repository has ever cut a tag matching the candidate pattern.

### Added

- **`update-production.yml` — move a floating ref onto a tag by hand.** The
  deliberate counterpart to automatic tagging, and independent of it: a
  repository may have either, both or neither.

  | | how `production` moves | when |
  |---|---|---|
  | automatic | `auto-tag.yml` with `update_production_tag: true` | a `release/X.Y.Z` merge, final versions only |
  | manual | `update-production.yml` | whenever a human runs it and names a tag |

  Manual and opt-in. Nothing calls it on a push, a merge or a schedule; a
  repository gets it only by adding a small `workflow_dispatch` wrapper of its
  own. Release candidates are deliberately accepted, because automatic tagging
  never moves `production` for one — so this is how an exercised candidate is
  promoted without waiting for a final `X.Y.Z`, and how a bad move is rolled
  back onto an earlier tag.

  Inputs: `tag` (required), `ref_name` (default `production`), `update_branch`,
  `dry_run`, `runner`. Every run writes a job summary naming the target commit,
  what the ref points at now — read from the remote, since a moved tag does not
  update on a plain fetch — and whether the target is a pre-release. A wrapper
  job can be pointed at a GitHub Environment with required reviewers to gate who
  may run it.

- **`ci.yml` gained an `install_command` input**, running before Lint. Every
  other command input already existed there; this one did not, although
  `pr-gate.yml` and eleven standalone workflows have had it since they were
  written. Its absence is why several presets installed dependencies *inside*
  their lint default — the only slot available.

  Threaded through the thirteen presets that call the engine. Default is empty,
  so no existing caller changes behaviour. `docker.yml` is deliberately left
  out: it sets up no language toolchain and runs no lint, test or build, so an
  install step there would have nothing to install with.

- **A `self-test.yml`**, calling this repository's own presets by **relative
  path** against committed fixtures — so a pull request editing a preset runs
  the edited file rather than whatever `@production` holds. The pattern is
  `docs-site.yml`'s, which already publishes this repository's site through its
  own Pages preset.

  It carries no `paths:` filter, deliberately: a filter that never matches the
  files under test reports green without having run. Its assertion job treats a
  **skipped** leg as a failure, because a skip is not a pass.

### Changed — BREAKING

- **`production` now moves only for a final `X.Y.Z`, and only when asked.**
  Two rules, which together make a release candidate safe to cut.

  **1. A candidate never moves `production`.** `auto-tag.yml`'s version pattern
  accepts `release/X.Y.Z-rcN` and `-rc.N`, and its production-move step was
  guarded only on the version being non-empty — so merging a candidate tagged
  it *and* pointed `production` at it, making it live the instant it merged,
  which is the opposite of why a candidate is cut. A merged candidate is now
  tagged so it can be exercised on a pilot consumer, and `production` stays
  where it is. This is a rule, not an input: there is no configuration under
  which a candidate advances `production`.

  Promote a candidate by cutting `release/X.Y.Z` — with `CHANGELOG`, `VERSION`
  and every other reference to the version updated to drop the `-rcN`. Merging
  that tags `X.Y.Z` and moves `production`. A candidate merge emits a
  `::notice::` naming the promotion branch, so a green run does not look like a
  step that silently vanished.

  The detection step now emits an `is_prerelease` output rather than each step
  matching `rc` in its own condition, so the rule has one definition.

  **2. `update_production_tag` now defaults to `false`.** Calling these
  workflows buys you version tagging; moving a floating `production` ref is a
  separate thing a repository asks for.

  This is breaking for callers that relied on the old `true` default and want
  the move — they must now pass `update_production_tag: true`. That line means
  the same thing under either default, so it can land before this release does
  and leave no window.

  For most callers it is a fix. The step runs `./scripts/create_production.sh`,
  which ci-helpers has never supplied and neither does script-helpers — it must
  be in the consumer's own tree. Of the eight callers taking the default, five
  ship no such script, so a `release/X.Y.Z` merge pushed the tag and then failed
  the job at the final step; two of them hit it, five times between them, and
  none of the five carries a `production` ref at all. It stayed unnoticed
  because the step is reachable only on a `release/*` merge, so ordinary merges
  skipped it and stayed green.

  Since `update_production_tag: true` now asserts something checkable, the
  Bootstrap step verifies `scripts/create_production.sh` is present **and
  executable** — the workflow invokes it as `./scripts/create_production.sh`,
  so a non-executable file fails just as surely as a missing one, and the two
  cases say different things about what to fix.

  Bootstrap now sits between version detection and tag creation, gated exactly
  like the move it serves. Two things were wrong with where it was. It ran on
  `update_production_tag` alone, with no version check, so an opted-in
  repository initialised submodules on every push to its default branch — the
  overwhelming majority of which are not releases. And its checks decide
  whether the production move can succeed at all, so they have to run *before*
  the tag is pushed: failing afterwards leaves a tag behind that someone has to
  delete by hand, which is the very failure the guard exists to prevent.

  Worth recording: `production-branch.yml` has always carried an rc guard, and
  it never helped. That workflow is triggered by a tag push, and the tag is
  pushed by `GITHUB_TOKEN`, which does not fire workflows — so on the automated
  path it never ran. `auto-tag-release-push.yml` already duplicates two other
  checks for exactly this reason; this was the third in that family, and the
  only one nobody had noticed, because no repository has ever cut a candidate.

### Fixed

- **A packaging tool was installed before linting every Python repository with a
  `pyproject.toml`.** `python.yml` had no `install_command`, so dependency
  installation lived in the default value of `lint_command` — and that default
  ran `python -m pip install pyinstaller`. `python-scan.yml` carried the same
  string while having a proper `install_command`, so the two Python workflows
  disagreed about their own structure.

  PyInstaller is a build tool, and this ran at install and lint time, where
  nothing needs it: a linter and a test runner do not import a packager. It also
  sat in the `pyproject.toml` branch, so it fired for every project with that
  file regardless of whether the project packages anything.

  Removing it takes it away from nobody. A project that needs PyInstaller either
  **declares it** — in which case `pip install .` or `pip install -r` still
  provides it, through the branch that is actually about dependencies — or
  installs it in its own build script, which is the more common arrangement and
  is already guarded (`if ! python -c "import PyInstaller"; then pip install
  pyinstaller; fi`). Either way the packaging step is unaffected; only the lint
  step stops paying for it.

  The worse half was silent: a consumer overriding `lint_command` to add a type
  checker **lost dependency installation entirely**, and found out when tests
  failed on imports rather than when linting changed.

  Installation now lives in `install_command` and `lint_command` lints. The
  regression fixture overrides `lint_command` and imports a declared dependency,
  which fails with `ModuleNotFoundError` under the old arrangement.

  **This changes behaviour for existing callers of `python.yml`, and the change
  is not cosmetic.** The preset had no `install_command` before, so every caller
  installed inside its own `lint_command` override — and all of them do. They
  now get an install step that did not run previously:

  - where the project has a `requirements.txt`, the new default repeats what
    their override already does. Redundant, and slower by the length of one
    install.
  - where it has only a `pyproject.toml`, the new default runs `pip install .`
    — a package **build** that never ran in CI before. For a caller whose lint
    override also builds the package (`pip install -e '.[dev]'`, say) this is
    merely duplicated work. For one whose lint delegates to a script, it is
    untested, and a project that does not build cleanly will now fail a step it
    never reached.

  The fix for a caller is to drop the install from its `lint_command` and let
  `install_command` do it — which is the arrangement this input exists for. Ship
  this through a release candidate and exercise it on a caller of each shape
  before moving `production`.

- **The React preset's test default could not pass on any consumer it targets.**
  `react.yml` and `react-scan.yml` defaulted `test_command` to
  `npm test -- --watchAll=false`. `--watchAll` is Create React App and jest
  syntax; vitest rejects it outright:

  ```
  CACError: Unknown option `--watchAll`
  ```

  Measured against vitest 4.1.11. The value was also published as the
  recommended one in `README.md`, `docs/presets.md` and `docs/workflows.md`, so
  a consumer copying the documentation got a command that cannot run.

  The default is now `npm test`, which delegates to the repository's own test
  script. That is deliberately not `vitest run`. vitest's own default is
  `watch: !isCI && process.stdin.isTTY && !isAgent` — **two** independent guards,
  either sufficient on a runner, since Actions always sets `CI` and never gives a
  step a TTY. A bare `vitest` under `CI=true` runs once and exits, measured at 5s
  over 620 tests. jest defaults to run-once as well, and `node --test` needs an
  explicit `--watch`, so delegating works for any of them while respecting
  whatever flags the repository configured.

  It also makes this default identical to `node.yml`'s, which is what a React
  preset should reduce to once the broken part is gone.

- **A lint default failed hard when a repository had no `lint` script.**
  `node.yml`, `react.yml`, `node-scan.yml`, `react-scan.yml`, `vue-scan.yml`,
  `pnpm.yml` and `pnpm-scan.yml` all ran `npm run lint` (or the pnpm
  equivalent), which exits non-zero with *Missing script* when the script is
  absent — so a repository that lints some other way could not use the preset
  at all.

  All seven now run `npm run --if-present lint` (or the pnpm equivalent), with
  **the flag before the script name**. That position matters and the two package
  managers are not interchangeable here:

  | | npm 10 | pnpm 10 and 12 |
  |---|---|---|
  | `run lint --if-present`, no script | exit 0 | **exit 1** — unfixed |
  | `run lint --if-present`, script present | flag consumed | **flag forwarded to the script** |
  | `run --if-present lint` | exit 0, flag consumed | exit 0, flag consumed |

  npm accepts either position; pnpm parses nothing after the script name and
  passes it through, so `pnpm run lint --if-present` would have run
  `eslint . --if-present` and failed with `Invalid option` on a repository that
  previously passed. One uniform flag-first shape is correct for both.

  The trade is worth stating: a repository that loses its `lint` script now goes
  quietly green rather than failing, so the absence of linting is no longer
  reported.

## 2026-09-17 — 0.27.0

Two new reusable workflows for deploying to Cloudflare, and a documentation site
for this repository built with its own Pages preset. Nothing existing changed:
no input, output or secret was removed or renamed, and every previously
published workflow behaves as it did.

### Added

- **<https://nikolareljin.github.io/ci-helpers/>, built from `docs/` in place.**
  MkDocs Material renders the existing markdown; there is no second copy of the
  content to drift. `scripts/docs_site.sh serve | preview | check | build`.

- **The site is published by this repository's own `pages.yml`.** `docs-site.yml`
  calls it by relative path, so it resolves inside this repository at the commit
  under test — a pull request that edits `pages-build.yml` builds this site with
  the edited file. The preset is now exercised on every documentation change by
  the repository that ships it, rather than only by consumers, so a regression
  breaks our site before it breaks anyone else's.

- **`docs-site-pr.yml` is a separate file, and that is the point.** It calls
  `pages-build.yml` directly with `upload: false`, so a pull-request run declares
  no `pages: write` and no `id-token: write` at all. Calling `pages.yml` instead
  would force both to be live while pip and mkdocs plugins execute, because
  GitHub validates a called workflow's declared permissions when the run starts,
  before any job-level `if:`. Between them the two files exercise all three Pages
  workflows on every docs change.

- **`cloudflare-deploy.yml` and `cloudflare-build.yml`.** `deploy.yml` could
  never do this job: it declares no `secrets:` block, so a Cloudflare token
  cannot be passed to it at all, and every repository deploying a Worker has had
  to keep its own copy of the workflow. These two accept the token and are
  callable from anywhere.

  They are two files for the same reason `pages-build.yml` and `pages-deploy.yml`
  are two files. GitHub validates a called workflow's declared permissions **and
  secrets** when the run starts, before any job-level `if:` is evaluated, so a
  single workflow holding both halves would put a live deploy credential in
  scope on pull-request runs — while npm postinstall scripts and build plugins
  execute. `cloudflare-build.yml` declares no secrets at all, so a caller can
  decline them.

  Unlike Pages, there is no orchestrator wrapping the two. In Pages the deploy
  half is useless alone and an orchestrator earns its place; here the deploy
  workflow is already self-sufficient, and an orchestrator would force
  `secrets: inherit` onto every event it handles, which is the one thing the
  split exists to make optional.

- **Disabled until armed, and visibly so.** Nothing deploys until a kill switch
  reads the string `true`. While it is off, a `disabled-notice` job writes a job
  summary naming the environment that was not deployed and how to arm it. A
  workflow whose every job is skipped looks exactly like one whose conditions
  are wrong; a deliberate no-op should say that it is one.

- **A `deploy_command` passthrough.** A repository that already has a deploy
  script can point this at it and keep one implementation for the laptop and for
  CI. Every gate still runs — kill switch, Environment and its reviewer,
  credential preflight, version string, smoke test, summary — and the resolved
  values reach the command as `CF_DEPLOY_*` environment variables. A script that
  reads `CF_DEPLOY_VERSION` when set and computes its own only when not has one
  live definition per run, rather than two kept in step by hand.

### Fixed

- **`docs/README.md` linked to `../VERSION`,** outside `docs_dir`, which a site
  build cannot resolve. It points at the file on GitHub now.
- **`AGENTS.md` claimed `make examples` works here.** There is no Makefile in
  this repository and never was; the text was inherited from the sibling library.
  It now names the script that does exist.

### Fixed before it shipped

Review found these in paths that had not been exercised; all are corrected here
rather than shipped.

- **`CLOUDFLARE_ENV` is wrangler's own variable, not ours to invent.** It selects
  the active environment for every wrangler command that accepts `--env`
  (Cloudflare added it in November 2025). Exporting it job-wide silently
  overrode the `--env` logic and defeated `wrangler_env: none` — the documented
  Pages opt-out — entirely. The contract variable is `CF_DEPLOY_ENV`;
  `CLOUDFLARE_ENV` is now set only where it is wanted: on the build step, where
  build plugins are its documented consumer, and explicitly on the deploy step,
  where it is unset for `pages deploy` and for `none`.

- **The smoke test failed every documented example.** `smoke_path` defaults to
  `/health` but nothing in the setup checklist mentioned a base URL, so
  following the docs exactly produced a successful deploy and then a red run.
  The checklist now has it as a step.

- **The artifact handoff between the two workflows is removed.** It could not
  work: an artifact is visible only within the run that produced it, and the
  advertised pairing puts build and deploy on different events. The upload also
  did not preserve the directory layout the deploy side globbed for. The deploy
  lane builds again, and the header says why that is the honest cost.

- **`ref` defaulted to the branch name**, which resolves at clone time — so a
  commit landing moments after the trigger was deployed while the version string
  still stamped the triggering sha, and the run advertised a commit that was not
  running. It could not work on a `pull_request` at all, where `ref_name` is
  `42/merge`. It is the triggering sha now.

- **`deployed` said `true` when the smoke test had just proved otherwise.** It
  keyed only on the deploy step, so a run that printed "the deploy did not take
  effect" still handed callers a green output. It now requires the smoke test
  not to have failed — and the output's description states the third state,
  empty, which is what a skipped job yields when the kill switch is off.

- **`$GITHUB_ENV` writes use a random delimiter.** The values come from
  repository variables and caller inputs, which may legally contain a newline,
  and a newline there lets the rest be read as a further assignment in the job
  that holds the token.

- **A redirect is no longer a passing smoke test** (`curl -fsSL`), `--config` is
  passed to `pages deploy` rather than dropped in silence, the two jobs that run
  nothing declare `permissions: {}`, and the build lane now errors on an
  unreadable version file rather than warning — tolerating a condition the
  deploy lane refuses is what makes a green build a false assurance.

Two defects were found in a working copy of this pattern and are designed out
here rather than carried forward. Both are the same shape: a value that looks
false but reads as valid, producing a green run that did the wrong thing.

- **A job output is a string, so `"false"` is truthy.** `if: needs.x.outputs.flag`
  passes for every non-empty string, `"false"` included — which is how a step
  that was meant to be skipped runs anyway. The `resolve` job emits an enum
  (`deploy` / `disabled`) rather than a boolean, so no output value can be a
  fake boolean, and a `case` guard stops the enum quietly becoming a free string
  later. The `deployed` output's description says to compare it, never test it
  for truth, and `docs/workflows.md` states the rule once.

- **An empty account id is not an error to wrangler.** It resolves the account
  from the token instead, which is correct for a token scoped to one account and
  a coin toss otherwise — so a deploy that lands on the wrong account looks
  exactly like a deploy that worked. The id is read from `vars` first and
  `secrets` second, so either place works, and a preflight step that runs before
  any toolchain setup fails loudly when both are empty.

### Notes

- `mkdocs build --strict` is the link checker: a moved page, a dead anchor, or a
  `docs/*.md` that no `nav:` entry points at all fail the build. `AGENTS.md` says
  so, because that is the one way a new page can silently go missing.
- `docs/workflows.md` and `docs/presets.md` were **not** split. Material's search
  indexes per heading — `manifest-version` deep-links to
  `workflows/#manifest-versionyml` — so the long pages stay navigable, and
  splitting would have broken the anchors that `pages-deploy.yml`'s own header
  comment and several consumer repositories link to.
- Nothing unpublishable can reach the site: MkDocs copies every file inside
  `docs_dir` verbatim, so `scripts/docs_site.sh` and `requirements-docs.txt` live
  outside it. `pymdownx.snippets` is deliberately not enabled — it is the one
  extension that can pull an arbitrary file from disk into the output.
- No third-party requests at build time or page-load time: no webfonts, no
  analytics, no social-card plugin. Search is Material's bundled offline index.
- `docs/assets/extra.css` is duplicated by hand with the sibling library, with a
  version marker and a header comment explaining why. A submodule cannot work —
  `pages-build.yml`'s checkout passes no `submodules:` input — and every other
  mechanism makes a public site's build depend on a second repository being
  reachable.

- The API token reaches wrangler through the environment and never through argv.
- `wrangler deploy --dry-run` validates the configuration and bundles the Worker.
  It does not check bindings, routes, or account access, and the build workflow's
  header says so — a green build means "this would compile", not "this would
  deploy".
- The `npx --yes wrangler@<version>` default is an unpinned-integrity fetch
  inside an otherwise SHA-pinned toolchain. `wrangler_command: "pnpm exec
  wrangler"` pins it through a lockfile; the docs recommend that and call the
  default what it is.
- Cloudflare Pages is reachable as an input combination (`command: "pages
  deploy"`), not a separate code path. Documented so it can be used, not claimed
  to be at parity with the Workers lane.
- No new third-party action was introduced. wrangler runs in a `run:` step, so
  there is nothing further to SHA-pin.

## 2026-09-15 — 0.26.1

Fixes from a further review of 0.26.0, and corrections to its release notes. No
input or output was removed or renamed.

### Fixed

- **`check-release-tag` and `semver-compare` outputs are set.** 0.26.0 mapped
  `check-release-tag`'s `version` output; `semver-compare` still had no `value:`
  on `result`, so `steps.<id>.outputs.result` was always empty. It is mapped now.
- **`pr-gate.yml` jobs no longer cancel each other.** Its default concurrency
  group was keyed on the working directory alone, so two gate jobs in one caller
  sharing a directory cancelled each other. Without a `concurrency_key` it now
  also carries the runner and toolchain versions, as `ci.yml`'s does since
  0.26.0; a caller that passes `concurrency_key` keeps its group.
- **`csharp-scan.yml`'s default vulnerability check runs the .NET CLI in
  English.** The line it looks for is translated, so on a runner with a
  non-English locale vulnerable packages passed.
- **`trivy-scan` uploads SARIF only when a report was written** and the run was
  not cancelled. 0.26.0 made the upload run after a failed scan; a scan that
  failed before writing a report then gained a second, misleading error. The
  composite action checks for the file in a step of its own.
- **`data-safety-scan` fails when it cannot enter a directory,** not only when
  it cannot read a file: files under an unreadable directory were never listed,
  so never checked.
- **`homebrew-package.yml`** drops trailing spaces from `VERSION` before
  validating it.
- **`update_pinned_actions.sh`** skips comment lines and reads a flow-mapping
  pin only where a mapping can start (line start, or after `:`, `[` or `,`), so
  a pin quoted in a comment or a `run:` string no longer counts as an unreadable
  pin (which failed `--check`), while `job: { uses: ... }` and
  `steps: [ { uses: ... } ]` are still reported.
- **`check_workflow_yaml.py`** compares keys as written, so `on:` and `yes:` in
  one mapping are no longer reported as duplicates.
- **`verify_vendor.sh` and `version_bump.sh` run under bash 3.2** (macOS): both
  used `mapfile`. `verify_vendor.sh` ignores `.DS_Store` when comparing trees.

### Corrections to the 0.26.0 notes

- `rust-release-tarballs.yml` did not "end green" when every push to the tap
  failed: the step already failed, without saying why. 0.26.0 added the message
  (and, as stated, commits a formula the tap never had).
- `release-rc-pr.yml` honours a `base_branch` other than `main`; `main` and an
  empty value use the repository's default branch.
- `homebrew-package.yml` routes `commit_message` through `env:`; its other
  inputs are the caller's own values and still reach `run:` directly.
- The gitleaks archive is checked against the checksums file published with the
  same release. That catches a corrupted or swapped archive; it is not a
  signature check.
- Composite actions have no same-commit form, so `gitleaks-scan.yml` and
  `tauri-release.yml` still run their actions at `@production`: pinning those
  workflows does not pin the action (now in `docs/presets.md`).
- What a caller of 0.26.0 may also notice: steps gated on `check-release-tag`'s
  `version` output now run; gitleaks reports and artifacts are redacted;
  `homebrew-package.yml` fails on a `VERSION` that is not a single version;
  `wp-plugin-check` resolves a relative `plugin_src` from the workspace and
  fails on a missing directory; `release-tag-gate.yml` obeys its inputs;
  `release-rc-pr.yml` runs for callers on events other than `create`;
  `tauri.yml`/`tauri-scan.yml` commands that read an unset variable, or end a
  pipeline with `grep -q` on large output, fail.

## 2026-09-14 — 0.26.0

A security and correctness pass over the workflows, composite actions and
scripts. No input or output was removed or renamed. One input was added
(`laravel.yml` `concurrency_key`). Several scan defaults now fail where they
used to pass; those are listed under **Changed** so a caller can see what it
will notice.

### Security

- **A branch name can no longer run commands in the release-tag checks.**
  `check-release-tag`, `semver-compare` and `pr-gate.yml` pasted
  `inputs.release_branch` (callers pass `github.head_ref`, which a fork PR's
  author chooses) and other inputs straight into `run:`. git accepts `$(...)`
  in a branch name, so a pull request named
  `release/1.0.0$(curl …|sh)` ran that command in the gate. Every such value now
  reaches the script through `env:`. `auto-tag.yml` and `homebrew-package.yml`
  (`commit_message`) got the same treatment.
- **`auto-tag.yml` ignores release branches that live in a fork.** A merged
  fork PR whose branch was named `release/99.0.0` created tag `99.0.0` and moved
  `production`. Only a head branch in the same repository counts now.
- **`gitleaks-scan` verifies what it downloads and keeps secrets out of its
  reports.** The gitleaks archive is checked against the checksums file from
  the same release before it runs, and it is unpacked into a private
  `$RUNNER_TEMP` directory instead of fixed `/tmp` paths. Reports are written
  with `--redact`, so the SARIF and JSON artifacts no longer carry the secret
  itself; finding counts are unchanged. On pull requests the action warns when
  the PR changes `.gitleaks.toml` or `.gitleaksignore`, which gitleaks reads
  from the PR's own tree.
- **`.gitleaks.toml` no longer exempts a whole vendored file.** Its allowlist
  matched on the path alone, so any secret in that file went unreported. It now
  requires both the path and the empty-password pattern.
- **`homebrew-package.yml` validates `VERSION` before writing it to
  `GITHUB_ENV`.** A `VERSION` file with a newline in it could set arbitrary
  variables for later steps.
- **Multi-line outputs use random delimiters.** A CHANGELOG line reading
  `__CHANGELOG_EOF__` (in `create-github-release.yml`) or a line reading `EOF`
  (in `rust-release.yml` and `homebrew-package.yml`) ended the value early and
  the rest was parsed as further outputs.
- **`go-deploy.yml` no longer turns shell tracing on.** A `set -x` meant to
  restore tracing after writing the SSH key switched it on instead, so every
  later command, the post-deploy command included, was echoed to the log.
- **`macos-sign` removes the decoded certificate on every exit,** not only after
  a successful import.
- **`php-scan.yml` fails an HTTP error when downloading WP-CLI and checks the
  published SHA-512.** An error page used to be saved as `wp-cli.phar` and run.
- **`verify_vendor.sh` compares the vendored files.** It compared only the text
  of `vendor/.script-helpers-sha`, so an edited file under `vendor/` passed every
  check. Online, it now fetches upstream at that SHA and requires an identical
  tree, execute bits included. `--offline` reports the comparison as SKIP, never
  as a pass.
- **`create_production.sh` checks the tag on the remote and leases the branch
  on what it saw.** It trusted the local tag and verified against that same
  value, a failed `--fetch-tags` was ignored, and `--force-with-lease` compared
  against a ref fetched immediately before the push, so it never caught a
  concurrent move. It now refuses a tag that is missing on the remote or points
  elsewhere, fails on a fetch error, leases on the remote value read before
  pushing, moves the production tag and branch in one atomic push (a refused
  lease no longer leaves the tag moved and the branch behind), and refuses
  `--name main`, `master` or `HEAD`.

### Fixed

- **Rust and Go releases have their download table again.** Since 0.25.0 the
  notes step read `inputs.binary_links` instead of the collected table, so a
  caller that did not pass `binary_links` got none.
- **`release_name` is applied.** `release-build.yml`, `go-release.yml` and
  `rust-release.yml` passed it to the release action as `release_name`, an input
  that action does not have, so every release was titled with its tag. It is now
  passed as `name`. An empty `release_name` still gives the tag-based title.
- **`release-tag-gate.yml` reads its `default_branch`, `base_branch` and
  `release_branch` inputs.** They always read as empty. Callers whose inputs
  match the pull request payload see no difference.
- **`release-rc-pr.yml` runs for callers on events other than `create`, and
  honours `base_branch`.** It tested `github.event_name == 'workflow_call'`,
  which is never true inside a called workflow.
- **`rust-release-tarballs.yml` commits a formula the tap has never had, and
  fails when every push to the tap fails.**
- **`ci.yml` matrix legs no longer cancel each other.** Without a
  `concurrency_key`, the default group now also carries the runner and every
  toolchain version input. A caller that passes `concurrency_key` keeps the
  group it had.
- **Presets (including `docker.yml`) call `ci.yml` (and Laravel calls `php.yml`) from the same commit,**
  by relative path, so pinning a preset pins what it runs.
- **`trivy-scan` uploads SARIF when the scan fails,** which is exactly when the
  results matter, and uses `upload-sarif` v4. Dependabot now also covers the
  composite actions under `.github/actions/`.
- **`pimcore-bundle-check` and `wp-plugin-check` export the source path for the
  whole job,** so their cleanup step can stop the stack.
- **`data-safety-scan` fails when it cannot read a file** instead of counting it
  as clean.
- **`check_release_tag.sh`** (run by the `check-release-tag` action) fails when
  `--fetch-tags` cannot fetch, and treats an existing `vX.Y.Z` tag as taking
  `X.Y.Z` (and the reverse). `pr-gate.yml` and `release-tag-gate.yml` run
  script-helpers' copy of this check, which does not yet treat a `v`-tag that
  way.
- **`check_floating_refs.sh`** catches quoted refs, flow mappings and a channel
  ref followed by a comment that mentions a SHA.
- **`semver_compare.sh`** compares components as decimal numbers of any length;
  `1.010.0` sorted below `1.9.0`, and `1.08.0` printed `eq`.
- **`update_pinned_actions.sh`** caches lookups (every pin made its own API
  call), and warns on a pin annotated with a commit SHA or written as a flow
  mapping instead of reporting it as up to date or skipping it.
- **`check_workflow_yaml.py`** rejects duplicate keys, empty files and documents
  that are not a mapping.
- **`sync_script_helpers.sh`** re-syncs when vendored files or their execute bits
  differ, and always records the ref lock.
- **`version_bump.sh`** moves only this repository's own pins and leaves
  `CHANGELOG.md` alone.
- **`rust_release_build.sh`** exports the macOS linker under the variable name
  Cargo reads.

### Changed

What a caller may notice:

- **Scan defaults that could not fail now can.** `csharp-scan.yml`'s
  `vuln_command` fails when vulnerable packages are listed; `java-scan.yml`'s
  `dependency_check_command` pins the plugin and fails at CVSS 7 (the plugin's
  own threshold, 11, is above the scale); `php-scan.yml`'s
  `lint_laravel_command` is `pint --test`, which reports instead of rewriting;
  `tauri.yml` and `tauri-scan.yml` run commands with `errexit`, `nounset` and
  `pipefail`, as `ci.yml` does. Each is still an input a caller can override.
- **Release titles.** A caller that passes `release_name` gets that title from
  its next release on.
- **The `check-release-tag` action fails on a fetch error** and on an existing
  `v`-tag of the same version.
- **`create_production.sh`** refuses a tag that is not on the remote at the same
  commit.

## 2026-09-14 — 0.25.0

### Added

- **Release bodies say what changed.** A single producer,
  `release_notes.sh` (vendored from `script-helpers` 0.28.0), builds a release
  body from the `CHANGELOG.md` section for the version, or from the commits
  since the previous release tag when there is none — never the placeholder
  `* No changes listed.` `release-build.yml`, `go-release.yml` and
  `rust-release.yml` drop their inlined generators (each resolved the range
  with a bare `git describe --tags --abbrev=0` from a checkout of the tag being
  released, so the range was always empty), and `deb-build.yml`,
  `fpc-release.yml`, `rust-release-tarballs.yml` and `tauri-release.yml` — which
  published no body at all — now carry one too. The body reaches the release
  step as a file (`body_path` / `--notes-file`), never an interpolated string.
- **`release-tag-gate.yml` requires a written CHANGELOG section.** A
  `release/X.Y.Z` pull request whose CHANGELOG has a header but nothing under it
  (the empty template) now fails before merge. A repository with no
  `CHANGELOG.md` is not blocked — it gets the commit list at release time.

### Changed

- **`vendor/script-helpers` updated to 0.28.0** (`df62393`), which carries the
  release-notes producer, the changelog-section gate and the whole-version
  fixes to `lib/changelog.sh`.
- **Dependabot action bumps, bundled here:** `actions/setup-java`
  6.0.0 → 6.0.1, `pnpm/action-setup` 6.0.10 → 6.1.0, and
  `github/codeql-action/upload-sarif` 4.37.9 → 4.38.0. All are minor/patch
  bumps of actions used inside these workflows, not of any reusable-workflow
  input, so consumers are unaffected.

### Fixed

- **The FPC Windows release leg no longer fails on note generation.** Notes are
  now generated once, on the Linux matrix leg, where `RUNNER_TEMP` is a POSIX
  path the producer can write; other legs upload their artifacts with an empty
  body (a no-op). Note generation is best-effort everywhere: a failure warns
  and publishes without a body rather than failing the release.
- **`release-tag-gate.yml` reads every branch name from the environment**
  instead of interpolating the fork-controllable head ref into `run:`.

## 2026-09-10 — 0.24.2

### Changed

- **`vendor/script-helpers` updated from 0.24.0 to 0.27.0.** The vendored tree
  now matches script-helpers at tag `0.27.0` (`2b91c3a`), which is where
  `production` points. An earlier revision of this release vendored `0.26.0`;
  review of that copy found defects in its iOS, Rust, dev-CLI and bash 3.2
  paths, all fixed upstream in `0.27.0`, so this release carries that instead
  of a copy already known to be wrong.

  This is not a fix for a failing drift check, and an earlier draft of this
  entry said it was. `vendor-drift` compares the stored SHA against whatever
  `vendor/.script-helpers-ref` names, and re-resolves the newest upstream tag
  only when that file literally contains `latest`. `main` pinned `0.24.0`
  explicitly, which matched, so the weekly would have passed indefinitely on
  a vendored tree two releases behind — the drift job cannot tell "pinned on
  purpose" from "forgotten". Keeping the pin current is a decision taken here,
  not one the weekly forces.

  Three vendored scripts are run from `vendor/` by workflows here —
  `build_deb_artifacts.sh`, `build_rpm_artifacts.sh`, `ppa_upload.sh` — and all
  three are byte-identical across the span. (An earlier draft counted six; the
  Homebrew scripts are not run from this vendored copy — `homebrew-package.yml`
  runs the caller's own submodule — and `check_release_tag.sh` and the two
  `ci_*_check.sh` scripts run from a checkout of script-helpers at the caller's
  pin, not from `vendor/`.) Of what those three source, `lib/logging.sh`,
  `lib/package_publish.sh` and `lib/packaging.sh` are unchanged; `helpers.sh`
  gained a bash-version preamble whose advisory prints only when stderr is a
  terminal — never on a runner — and names a remedy that fits the host; and
  `lib/help.sh`'s `get_script_metadata` changed signature (namerefs are bash
  4.3+; the library now runs on macOS's 3.2). The three scripts call
  `display_help`, whose signature and output are unchanged; it no longer leaves
  a dozen `_shlib_help_meta_*` globals behind in the calling script. Elsewhere
  in the tree: `lib/os.sh`'s `get_os` now recognises `linux-musl` and
  `linux-android`; the two Homebrew scripts gained `set -u` empty-array guards
  and a `#!/usr/bin/env bash` shebang on the generated formula wrapper; the
  `local_test_*.sh` runners and `preflight.sh` resolve paths correctly under
  `--dir`; `install_dev_cli.sh` refuses shim names and destinations that would
  overwrite the entry point or write outside the repository; and
  `ios_boot_simulator` waits for `Booted`. Those reach a consumer only when it
  bumps its own pin.

  One upstream test, `tests/runner_dir_test.sh`, fails when run from inside
  this repository rather than a script-helpers checkout: it expects a relative
  `--dir` to be joined to script-helpers' own root, and here the enclosing git
  root is this repository. The runners behave as documented; nothing here runs
  the vendored tests.

  Two lines in the vendored copy named a private repository; they are gone
  upstream and gone here.

  `vendor/.script-helpers-ref` records the tag, `0.27.0`, as the previous two
  syncs recorded `0.24.0` and `0.14.0`. Running `sync_script_helpers.sh` with
  no `--ref` writes the literal `latest` instead, and `security-weekly`'s
  drift check treats that as "re-resolve the newest tag every week" — which
  would have turned every future script-helpers release into a weekly failure
  here until someone re-vendored. The pin keeps drift a decision.

### Fixed

- **The SHA Pin Audit had never checked 59 of the 209 pins it reports on,
  including `actions/checkout` in nearly every workflow.** `update_pinned_actions.sh`
  matched `^[[:space:]]*uses:`, which is only one of the two spellings in use
  here: a step whose sole key is `uses:` is written `- uses: ...`, and every one
  of those was skipped before any lookup happened. The summary counted only what
  matched, so those pins were indistinguishable from pins that were up to date —
  replacing `actions/checkout`'s SHA with forty zeros still produced
  `150 up-to-date, 0 stale, 0 warnings` and exit 0. This is the job that gates
  `security-weekly`, `production-branch` and `auto-tag-release-push`; a
  supply-chain gate that cannot see the most-used action in the repository is
  reporting on something other than what it claims.

  The optional `- ` is now part of the pattern (209 audited, 0 stale), and a
  pinned action the pattern *cannot* parse is a warning rather than a silent
  skip — warnings already fail `--check`, so an unreadable pin stops a release
  instead of passing as a read one. That fallback is anchored to the same
  optional `- `/`uses:` shape as the parser it backs, so a commented-out
  `# uses: owner/action@<sha>` is still a comment and not a failed check; it
  accepts a quoted scalar (`uses: 'owner/action@<sha>'` is valid YAML that
  GitHub runs) and uppercase hex where the strict parser does not — git and the GitHub
  API both resolve an uppercase object id, so `@ABCDEF…` is a pin that really
  runs, and it was falling through both patterns into silence. Matching it in
  the strict parser instead would mean comparing it against a lowercase API
  answer and calling every such pin stale; caught here it fails `--check` as
  unreadable, and normalising it is a one-line edit that puts it back under the
  real audit. The last line of a file is read even when it has no trailing
  newline: `read` fails on that line after filling the variable, so a pin
  written there was reached by neither pattern and `--check` passed with
  `0 warnings`. Verified both ways: a corrupted
  `- uses:` SHA is now reported STALE with exit 1, and a pin missing its
  `@ <date>` comment raises the new warning.

- **`verify_vendor.sh` reported checks it had not run as passes.** Three
  outcomes printed through `ok()` — the `--offline` skip, `gh` missing, and an
  upstream ref that would not resolve — so a log that had verified nothing about
  currency read exactly like one that had. `vendor-check.yml` invokes this
  script with `--offline`, which means **CI has never checked currency at all**,
  and the run still finished by announcing the vendored copy "usable and
  current". Skips now print as `SKIP`, are counted, and the closing line drops
  the word `current` when any of them fired — and a skip line says only what did
  not happen. Naming another job as covering it is how the claim drifts: with an
  explicit ref pinned, `vendor-drift` compares the stored SHA against *that ref*,
  so it catches a vendored tree that no longer matches its own pin and says
  nothing about whether a newer release exists upstream. Nothing automated
  answers that question while the ref is pinned; advancing it stays a decision
  taken here. The same claim was written in three more places and is corrected
  in each: `vendor-check.yml`'s header ("fails loudly once a week ... a release
  behind"), `verify_vendor.sh`'s `--help` text ("usable, current"), and the
  drift job's own message ("behind upstream"), which now names what it
  compared against.

- **`verify_vendor.sh` refused a correct re-vendor.** Its currency check picked
  the newest upstream tag with `sort -V | tail -1`, which places every
  `v`-prefixed tag after every bare one — so an old `v0.2.0` won over `0.26.0`
  and the script reported the fresh vendored copy as "behind". It now uses the
  same strip-the-v, sort-numerically pipeline as `security-weekly`'s
  `vendor-drift` job and `sync_script_helpers.sh`, which had it right.

## 2026-09-10 — 0.24.1

### Changed

- **Three Dependabot action bumps, in one release.** `actions/deploy-pages`
  5.0.0 → 5.0.1 (#157), `softprops/action-gh-release` 3.0.2 → 3.0.3 (#158),
  `docker/setup-qemu-action` 4.2.0 → 4.3.0 (#159). One of them needed a
  hand: Dependabot updated `setup-qemu-action`'s pin to the commit for the
  `v4.3.0` ref but left the inline comment saying `v4.2.0 @ 2026-07-01`, and
  the SHA pin audit resolves the *annotated* ref — merged as written, the
  release gate that 0.24.0 added would have failed on the next merge to
  `main`. The comment now names the ref the commit belongs to.

### Fixed

- **The SHA pin audit covered 54 of 209 pins.** `update_pinned_actions.sh`
  only recognises the documented form `# <ref> @ <YYYY-MM-DD>`, and 155
  `uses:` lines carried `# vX.Y.Z` with no date — every one of them invisible
  to the audit, the weekly check, and the release gate, while those reported
  "46 up-to-date, 0 stale". Found by review on this release. All 155 are dated
  `2026-09-10` now, and the audit covers every pin in the repository.

  The first full run found one that had drifted: `github/codeql-action/upload-sarif`
  in the trivy-scan action is annotated with the floating `v3`, upstream tagged
  a new `v3.x` after this morning's refresh, and the audit said so within
  hours. Refreshed. Exact-version annotations (`v7.0.1`) cannot drift that way
  — the audit checks that the commit is the one its ref names, which is the
  integrity property; version currency stays Dependabot's.

## 2026-09-09 — 0.24.0

### Changed

- **The Tauri workflows default to `ubuntu-24.04`.** All three named
  `ubuntu-22.04`, and the reason recorded next to them was backwards:

  > Runner label — ubuntu-22.04 required for Tauri v2 WebKit ABI

  and, in `docs/workflows.md`, *"required for Tauri v2 WebKit2GTK ABI
  compatibility — ubuntu-24.04 breaks it"*. It is **v1** that needs
  `webkit2gtk-4.0`, which Ubuntu removed in 24.04. **v2** links `4.1` — which
  is what these workflows' own apt step already installs, and what 24.04
  ships. The pin was holding jobs on an older image so they could install
  libraries the newer image has.

  Verified before changing it, by compiling a Tauri v2 app on a 24.04 machine
  rather than by reading the docs that were wrong.

  The 22.04 runner image has a finite life, and nothing in the fleet was
  tracking that.

- **`build-linux` sets `APPIMAGE_EXTRACT_AND_RUN=1`.** This is the one place
  the two images actually differ for a Tauri build. The 22.04 image shipped
  `libfuse2`; 24.04 does not (it became `libfuse2t64`) and additionally sets
  `kernel.apparmor_restrict_unprivileged_userns=1` — either alone stops an
  AppImage mounting itself, which is what `linuxdeploy` and `appimagetool` do
  by default. With the variable set they extract and run instead, needing
  neither FUSE nor a package whose name 26.04 will change again. Tauri's
  bundler sets this itself today (`tauri-bundler 2.9.4`,
  `linuxdeploy.rs:191`) — measured: a Tauri v2 app bundled on a 24.04 machine
  with `apparmor_restrict_unprivileged_userns=1` both with and without the
  variable. So this is a guarantee, not a fix: it pins in the workflow what a
  dependency currently chooses to do, and nothing in this repository ever runs
  a Tauri workflow to notice if that choice changed. The consumer that would
  notice publishes AppImages to a public dist repo.

- **`rust-cache` on `build-linux` keys on the runner label.** `-sys` crates
  compile against the image's C libraries; a cache built on one Ubuntu and
  restored on the next is a successful restore followed by a link error.

- **Docs stop calling it a matrix.** `tauri-release.yml` runs three independent
  jobs; there is no `matrix.os` to override, and the Linux runner is the
  `runner` input. Two input descriptions that repeated "Runner label." are
  fixed — they render verbatim in GitHub's workflow UI. `README.md` gains a
  *Runner floor* note, the only top-level statement of what this repository
  assumes about Ubuntu.

- **Known and left alone:** `ppa-deb.yml` falls through to the vendored
  script-helpers' `DEB_SERIES="jammy"` when `series` is empty, so a 22.04
  codename survives in the PPA path. Changing that default silently changes
  *what distro consumers publish for*, which is a decision to make upstream
  on purpose and re-vendor — not a side effect of a runner bump.

### Fixed

- **`security-weekly` had failed every Monday since 2026-08-17.** The SHA Pin
  Audit found twenty pins behind the ref they annotate and exited 1, and
  nothing else on the release path runs that check. Refreshed with
  `update_pinned_actions.sh`; `--check` reports 46 up-to-date, 0 stale. (#152)

- **The security gate never ran on the automated release path.**
  `production-branch.yml` triggers on a tag push, but the tag is pushed by
  `GITHUB_TOKEN`, which does not fire workflows — so `production` has advanced
  without a stale-pin or floating-ref check since the automation landed.
  `auto-tag-release-push.yml` now runs both checks in a `gate` job before the
  tag is cut. `docs/usage.md` also stopped claiming `create_production.sh` does
  not move the `production` branch; it does, unless `--no-branch`.

- **`tauri-release.yml` referenced its own `winget-submit.yml` at
  `@production`.** A consumer pinned to a tag was getting whatever `production`
  pointed at for that one job. Relative now, so it resolves at the consumer's
  pinned ref.

- **`[ -f src/*Bundle.php ]` in `php-scan.yml` only worked with exactly one
  bundle** — with none the glob stays literal, with several `-f` gets more
  than one argument and errors out, so Pimcore detection by that route was
  unreliable at both ends. A loop sees each match. Found by actionlint
  (below); with it, five
  more shellcheck warnings: three `local x=$(…)` masking exit codes under
  `set -e`, a `trap` expanding at definition rather than on signal, and
  `export GPG_TTY="$(tty)"` in `ppa-deb.yml` — which, split as shellcheck
  asks, would have aborted every run (no terminal, `tty` exits 1), and with
  `|| true` would have exported the literal string `not a tty`. The block is
  **removed**: the export could not reach the build step anyway, and signing
  uses loopback pinentry, which never asks a terminal.

- **`APPLE_PASSWORD` is accepted as an alias of `APPLE_APP_PASSWORD`** in
  `tauri-release.yml`, since it is the name most consumers already hold. (#97)

- **`pnpm-pages.yml` used a bare `pages-<ref>` concurrency group**, the obvious
  name a caller would also use — leaving these jobs queued behind the run that
  started them. Prefixed, as `pages.yml` already was. (#133)

- **Two changelog entries named private repositories.** Cited by code now, per
  the convention for anything that lands in a public repository.

### Added

- **actionlint runs on every PR**, pinned by image digest so nothing new enters
  the SHA pin audit, with shellcheck at warning and above — an error or a
  warning in a `run:` block is a bug; a style note is a review comment.
  `check_workflow_yaml.py` proves a file parses; it does not know a runner
  label from a typo or an expression from a string, which is how a
  startup-failure bug shipped through a green PR. `.github/actionlint.yaml`
  teaches it `macos-15-intel`, a real label its list lags behind. (#134)

- **Every job that runs on a runner has a `timeout-minutes`.** Fifty-seven had
  none, so a hung job billed to GitHub's six-hour default. By workload: 120
  for release, build, deploy and packaging jobs (the Tauri, Flutter, Rust,
  Go, FPC, Docker, deb/rpm/PPA/Homebrew builders); 30 for scans, checks,
  lints and tagging; 60 for the rest; and two set by hand — the YAML and
  actionlint checks at 10, the new release gate at 15. Six workflows already
  took a caller-owned `timeout_minutes` input and keep it. Jobs that call a
  reusable workflow cannot carry one and are unchanged. (#132)

- **`tauri-release.yml` takes a `runner` input**, as `tauri.yml` and
  `tauri-scan.yml` already did. It was the one Tauri workflow a consumer could
  not override — and the wrong one to hardcode, being the workflow that
  produces release artefacts. Consumers pinned to an older image now have a
  way out that is not a fork.

## 2026-09-06 — 0.23.0

### Changed

- **`vendor/script-helpers` updated from 0.14.0 to 0.24.0.** The vendored tree now matches script-helpers at tag `0.24.0` (`1bb1977`), which is where the `production` branch points, except for the excluded paths below.

  The three scripts these workflows actually invoke — `build_deb_artifacts.sh`, `build_rpm_artifacts.sh` and `ppa_upload.sh` — are **unchanged across the whole 0.14.0 → 0.24.0 span**, so no packaging behaviour moves with this bump. What arrives is the rest of the library: new modules (`adb`, `android`, `changelog`, `flutter`, `git_branches`, `gradle`, `hub`, `ios`, `manifest`, `screencap`, `serve`, `svg`, `docker_install`) and their docs, available to future work rather than used today.

- **`sync_script_helpers.sh` no longer vendors upstream's `.github/`.** GitHub only runs workflows at the repository root, so a copy under `vendor/` could never execute — but it *did* reference this repository's own reusable workflows back:

  ```
  vendor/script-helpers/.github/workflows/release.yml:
    uses: nikolareljin/ci-helpers/.github/workflows/create-github-release.yml@production
  ```

  A vendored, stale, non-executing second definition of our own CI is worse than nothing: it reads as authoritative and it inflates every sync diff. Four files removed, and the exclusion list is now explicit in the sync script so re-syncs stay clean.

  The drift check in `security-weekly.yml` compares the recorded upstream SHA, not file content, so excluding a path does not make it report drift.

- **`pr-gate.yml` and `release-tag-gate.yml` now check out `check_release_tag.sh` at `1bb1977` (0.24.0)** instead of `3d70d24`, a commit from 2026-04-11. This picks up a real fix: the old revision swallowed a failed tag fetch with `|| true`, so the release-tag gate could evaluate against stale tags and pass when it should not. The new revision fails loudly instead, and adds an optional `--remote`. Both call sites pass only `--branch`, `--repo`, `--fetch-tags` and `--print-version`, all still accepted.

- **`scripts/verify_vendor.sh` proves the vendored copy still works, and runs on every pull request** (`vendor-check.yml`). Syncing is a file copy: it cannot tell you that a module `scripts/` imports went away upstream, or that an excluded path crept back in. The check derives the required module list from the `shlib_import` lines in `scripts/` rather than hard-coding it, imports them the way a real caller does, and runs `--help` on every script that depends on the vendored tree.

  Currency is checked too, but the pull-request job passes `--offline`: an upstream release should not turn every open pull request red for a reason unrelated to the change under review. `security-weekly.yml` already fails once a week when the copy falls behind, which is the right cadence for that.

  Each guard was verified to fail when it should — a reintroduced `.github`, a missing imported module, and a stale recorded SHA each make it exit 1.

- **`version_bump.sh` accepts `--help`, not only `-h`.** Every other script here takes both; this one fell through to the argument error and exited 1 while printing correct help.

### Known issues

- **The vendored tree carries an upstream data-loss bug in `scripts/install_dev_cli.sh`.** Its `--shims` backup is an unconditional `mv "$dest" "$dest.pre-dev-cli"`; on a second run `$dest` is the shim the previous run wrote, so re-running replaces the caller's original script with the generated shim. Reproduced, and fixed upstream in nikolareljin/script-helpers#58 — this repository will pick the fix up on the next vendor sync.

  Deliberately **not** patched here. `vendor/script-helpers` tracks upstream verbatim apart from a declared exclusion list; a local edit to a vendored file is a different thing entirely — it would be silently reverted the next time `sync_script_helpers.sh` runs, and would leave the recorded SHA claiming content that is not there. ci-helpers does not invoke this script, so the defect is dormant here.

### Notes

- **`wp-plugin-check.yml` and `pimcore-bundle-check.yml` deliberately stay pinned at `3d70d24`.** `ci_wp_plugin_check.sh` and `ci_pimcore_bundle_check.sh` **dropped `--php-version`** after that commit, and both scripts exit 2 on an unknown argument. Since both workflows pass `--php-version "${{ inputs.php_version }}"`, moving those pins would hard-fail every caller. Rewiring the `php_version` input belongs in its own change, not in a vendor sync.

## 2026-09-03 — 0.22.1

### Fixed

- **`rpm-build.yml` builds again.** `rpmbuild`'s `_topdir` has to be absolute, and the workflow passed `working_directory` into it unchanged. On the default `"."` that made `_topdir` relative, `%prep` resolved `_builddir` to an absolute `/packaging/rpm/build/BUILD` that does not exist, and the build died:

  ```
  error: Bad exit status from /var/tmp/rpm-tmp.r7Qq1N (%prep)
  ```

  A caller cannot fix this from the outside, which is worth showing rather than asserting. Passing `${{ github.workspace }}` as `working_directory` produced:

  ```
  [ERROR] Spec file not found (use --spec): /packaging/isoforge.spec
  ```

  That is `repo=""` with `packaging/isoforge.spec` appended, so the expression reached the workflow as an empty string. The explanation is that a reusable workflow's `with:` block is evaluated in the caller's workflow context, where no runner and therefore no workspace exists yet. Note this is specific to `jobs.<id>.with` on a `uses:` call — `${{ github.workspace }}` in a step, as `release-tag-check.yml` uses it, runs on a runner and resolves normally.

  The step already runs in the requested directory, so it now takes the path from `pwd`. Callers keep passing `working_directory` as before, absolute or relative, and both work. Nothing about the input's meaning changes.

### Known issues

- **`deb-build.yml`'s default `artifact_glob` cannot be uploaded.** It is `../*.deb`, matching where `dpkg-buildpackage` puts its output, but `upload-artifact` rejects the path outright:

  ```
  ##[error]Invalid pattern '../*.deb'. Relative pathing '.' and '..' is not allowed.
  ```

  Every caller that does not override it builds a package and then fails on the upload. Until the default moves the artifacts into the workspace, a caller works around it with:

  ```yaml
  build_command: "dpkg-buildpackage -us -uc && mkdir -p dist && mv ../*.deb dist/"
  artifact_glob: "dist/*.deb"
  ```

  Fixing the default belongs in `build_deb_artifacts.sh`, which is where the output location is decided, so it is left for a change that can move both together.

## 2026-09-02 — 0.22.0

### Added

- **`pimcore.yml` tests several PHP versions, and which ones is up to the caller.** It now defaults to `["8.3", "8.4"]` and accepts any JSON array — versions are not checked against an allow-list, so a bundle on an older or newer PHP line uses the same preset:

  ```yaml
  with:
    php_versions: '["8.1", "8.2", "8.3", "8.4"]'
  ```

  Each version runs as its own matrix leg. The input is a JSON array because a reusable workflow's inputs are strings and cannot be used as a matrix directly; it is resolved into one in a small preceding job, which also fails loudly if the value is not a non-empty array — an empty matrix expands to a skipped job, which reads like a pass.
- **`php_version` (singular) still works and now overrides `php_versions`**, so a caller wanting exactly one version does not have to write a one-element array. Its default changed from `"8.4"` to `""`, meaning "not overridden"; callers who relied on the old default now get 8.3 and 8.4 instead of 8.4 alone.
- **The selected PHP version now reaches the Docker stack.** `php_version` previously configured only the optional standalone (host) PHP; the containers were built from the compose file, which could not see it, so every leg of a would-be matrix would have tested the same PHP. `pimcore-bundle-check.yml` now publishes the version to the environment as `PHP_VERSION` — the variable name is the new `php_version_env` input, and setting it to `""` exports nothing — so a compose file can interpolate it as a build argument.

- **`scripts/check_workflow_yaml.py` and a `workflow-yaml-check` workflow.** Everything under `.github/workflows` and `.github/actions` is consumed by other repositories, so a file that does not parse is a broken release for everyone pinned to it — and nothing checked. This repository's own PR gate is a release-tag check and a secret scan, neither of which reads the files it ships, which is how the `wp-plugin-check` breakage above went unnoticed. The script parses all 78 workflow and action files and annotates failures with `::error file=`; it fails on the pre-fix `wp-plugin-check` and passes on the fix. It also runs in the tracked `.githooks/pre-commit` hook, alongside `check_release_version.sh`, so the failure is caught at commit time rather than in CI. It also covers `.github/dependabot.yml`, where a malformed file fails nothing visibly — GitHub simply stops opening update pull requests, which looks the same as having nothing to update. It treats an unreadable or non-UTF-8 file as a failure rather than dying on it, and collapses the parser's message to one line — workflow commands are line-based, so a multi-line message truncates the `::error` annotation and spills the rest into the log.
- The new `resolve-versions` job carries `timeout-minutes`, so a hung resolve cannot bill to GitHub's six-hour default (the reason `release-tag-check` sets one).

### Changed

- **The `pimcore-bundle-check` composite action gained `php_version_env` too**, so the action and the reusable workflow behave the same way. Previously only the workflow exported the version, and a repository calling the action directly would have had `php_version` affect the standalone steps while the Compose stack silently built its own default. Its description no longer says "Pimcore 11" — it is not version-specific.

- `pimcore.yml` calls `pimcore-bundle-check.yml` through a **relative** `uses:`, so the child comes from this repository at whatever ref the consumer pinned. It previously pinned the child to `@production`, which would have handed a consumer testing a release branch the previous version of the child — and with this change that means a version input the child does not yet understand.
- The preset's header no longer says "Pimcore 11"; it is not version-specific.
- **An explicitly empty `php_versions` now fails instead of falling back.** The input defaults to a non-empty array, so an empty value means the caller passed one — usually an unset variable — and substituting the default quietly would hide that. It falls through to validation and fails with a message naming the expected shape. This also keeps the default in one place, the input declaration, rather than repeating it in the resolver.

- **The Homebrew example names the renamed IsoForge repository.** `nikolareljin/burn-iso` is now `nikolareljin/iso-forge`, so the `homepage` and `release_repo` inputs in the `homebrew-package.yml` example in `docs/workflows.md` would have sent a reader to a redirect and named a repository that no longer exists under that name.

### Fixed

- **`wp-plugin-check/action.yml` was not valid YAML and had shipped that way.** Its two heredoc bodies — the `wp-cli.yml` config and the `python3 - <<'PY'` findings check — were written at column 0 inside an indented `run: |` block. A block scalar ends as soon as indentation drops below its own, so the document was malformed from the `WPCLI` line onward; PyYAML and Ruby's Psych both refuse it. `docs/actions.md` and `docs/usage.md` point consumers at this action. Fixed by re-indenting both bodies to their step's indentation, which YAML strips straight back off — the emitted shell and Python are byte-identical, and the diff is provably whitespace-only.

- **`$GITHUB_ENV` writes are validated before they happen.** `php_version_env` and `php_version` are both caller-controlled, and were written as a bare `NAME=VALUE` line. A name containing `=` or whitespace, or a value containing a newline, would have appended extra entries — a value of `8.4\nSECRET_INJECTED=yes` set a second variable. The name is now checked against `^[A-Za-z_][A-Za-z0-9_]*$`, newlines in the value are rejected outright, and the write uses the heredoc form with a unique delimiter. This matches how `ci.yml` already validates `db_env`.
- **The matrix value is JSON-safe and always single-line.** `php_version` was interpolated into `["${PHP_VERSION}"]` without escaping, so a value containing a quote produced malformed JSON; it is now built with `jq --arg`. A pretty-printed `php_versions` array passed the old check but wrote a multi-line `$GITHUB_OUTPUT` value that `fromJSON` could not read, so the value is now compacted with `jq -c`. The check also requires every element to be a non-blank string, rather than only that the array is non-empty.

### Documentation

- **The Pimcore preset is documented for the first time.** It shipped undocumented: `docs/presets.md`, `docs/workflows.md` and `docs/examples.md` had no mention of `pimcore.yml` at all. Added a preset section covering how to choose PHP versions (`php_versions` for a list, `php_version` for exactly one, and that any versions may be passed), reference entries for `pimcore.yml` and `pimcore-bundle-check.yml`, and a worked multi-version example.
- **`docs/actions.md` now documents the `pimcore-bundle-check` composite action.** It was the only action in `.github/actions/` missing from that reference.
- The docs spell out the part that is easy to get wrong: setting a version is only half of it. The checks run inside the caller's compose stack, so the version is exported as `PHP_VERSION` (configurable via `php_version_env`) and **the compose file must consume it as a build argument** — otherwise every matrix leg builds the same image and the run reports version coverage it does not have. Both the compose and Dockerfile snippets are given.

### Dependencies

- `actions/setup-java` 5.7.0 → 6.0.0 (6 call sites), `securego/gosec` 2.28.0 → 2.29.0, and `github/codeql-action/upload-sarif` 4.37.8 → 4.37.9 (2 call sites) — folding in the open Dependabot pull requests so this release does not ship behind them. `gosec`'s trailing version comment is corrected to `v2.29.0`; Dependabot's own patch bumped the pinned commit but left the comment reading `v2.28.0`.

## 2026-08-24 — 0.21.2

### Fixed

- **RPM and Homebrew packaging helper scripts no longer require executable bits.** The reusable workflows invoke the helper scripts through Bash, so a caller whose script-helpers checkout retains non-executable file modes no longer fails with exit 126, and subdirectory callers resolve helpers from their configured working directory.

## 2026-08-24 — 0.21.1

### Fixed

- **Refreshed the audited GitHub Action pins.** `actions/checkout` advances to
  v7.0.1, `github/codeql-action/upload-sarif` to v4.37.8, and
  `docker/setup-buildx-action` to v4.3.0. The moving `master` ref for Trivy
  advances to its verified current commit, and gosec to its current stable
  v2.28.0 release. The Trivy composite-action pin is refreshed
  alongside its workflow callers, so
  the SHA-pin gate again reports no stale references. No workflow interface or
  caller configuration changes.

## 2026-08-09 — 0.21.0

### Added

- **`pages-build.yml` and `pages-deploy.yml` — the Pages preset in two callable
  halves (#137).** `pages.yml` contains both a build and a deploy, and GitHub
  validates a called workflow's declared permissions when the run starts, before
  any job-level `if:` is evaluated. Every caller therefore had to grant
  `pages: write` and `id-token: write` on *every* event it handled, including
  pull requests, where `deploy: false` means nothing is published — so the build
  ran pip, npm postinstall and generator plugins with deploy-capable scopes live
  and nothing to deploy.

  A caller can now build with `pages-build.yml` and deploy with
  `pages-deploy.yml` as two jobs, granting write only on the second. On a pull
  request the deploy job is skipped, its token is never minted, and the run holds
  no write scope anywhere. `pages-deploy.yml` checks out nothing and builds
  nothing, so those scopes are only ever live in a job that runs no third-party
  code.

  Measured against real runs rather than inferred: `pages-build.yml` succeeds on
  `contents: read` + `pages: read`, and `startup_failure`s on `contents: read`
  alone — `pages: read` is genuinely required, because Configure Pages reads the
  repository's Pages configuration.

  `pages-build.yml` adds two inputs of its own, `upload` and `configure_pages`,
  which `pages.yml` drives from its `deploy` input to keep its own behaviour
  identical.

### Changed

- **`pages.yml` now calls those two workflows instead of carrying the steps.**
  Its inputs, defaults, concurrency group and permission requirements are
  unchanged, and it gains a `page_url` output. Nothing calling it needs to
  change. Verified from a consuming repository at this branch: the single-call
  path builds through two levels of nesting and skips the deploy on
  `deploy: false`, exactly as before.

  A relative `uses:` inside a reusable workflow resolves against *its own*
  repository at the ref the consumer pinned, not against the consumer's
  repository — so `pages.yml@production` gets `pages-build.yml@production` with
  no coordination on the caller's side. Measured, because the alternative
  reading would have made this refactor impossible.

- **`pages-deploy.yml` serialises on `ci-helpers-pages-deploy-<key>`,** not the
  `ci-helpers-pages-<key>` group `pages.yml` uses. A called workflow's group is
  evaluated alongside its caller's, so sharing the name would leave the deploy
  queued behind the run that started it.

## 2026-08-08 — 0.20.1

### Fixed

- **`pages.yml` upgraded pip from PyPI on every run.** The requirements-file
  install path ran `python -m pip install --upgrade pip` before installing
  anything, pulling whatever PyPI served at that moment into the job that builds
  and uploads the published site. Every `uses:` in the preset is pinned to a SHA;
  this one line was the exception, and the only part of the workflow that could
  behave differently between two runs of the same commit. With `python_version`
  set, `actions/setup-python` has already provided a current pip and the upgrade
  bought nothing; without it, the upgrade was mutating the runner image's own
  Python. A caller who needs a particular pip can install it through
  `install_command`, where the version is theirs to pin.

  No input changed and no caller needs to do anything.

- **A `requirements_file` without a `python_version` installed into an
  unspecified Python.** `Setup Python` only runs when `python_version` is set, so
  that combination quietly used whichever interpreter the runner image ships — a
  version nobody chose, and one that moves when the image does. It now says so
  with a `::warning::`. Not a failure: it works today, and refusing it would
  break callers already relying on it.

### Changed

- **Refreshed every floating-ref action pin.** The third-party actions tracked at
  a moving ref — `dtolnay/rust-toolchain` (`stable`), `swatinem/rust-cache`
  (`v2`), `aquasecurity/trivy-action` (`master`), `snyk/actions/docker`
  (`master`), `securego/gosec` (`master`) — were pinned to SHAs between two and
  five weeks old across 14 workflow and action files. All are advanced to the
  current head of the ref each one names, and each new SHA was verified against
  the upstream ref rather than taken on the updater's word. `scripts/update_pinned_actions.sh --check`
  reports 47 up to date, 0 stale.

## 2026-08-08 — 0.20.0

### Fixed

- **`release-tag-check.yml` ran on every branch and tag creation.** It carried a
  `branches:` filter on the `create` event. GitHub does not support one there
  and ignores it silently rather than rejecting it, so the filter did nothing
  and the check started on every branch and tag created in a consuming
  repository. The `create` trigger is kept — a branch made through the web UI or
  the API fires `create` and no `push`, so dropping it would stop checking
  exactly the release branches nobody made from a terminal — and is now filtered
  in the job, where an expression works. The job also gained a
  `timeout-minutes`.

### Added

- **`pages.yml` — a stack-agnostic GitHub Pages preset.** Builds a static site
  with whatever generator a repository uses and deploys it: MkDocs, Sphinx,
  Hugo, Astro, or a plain `cp -r`. Until now the only Pages publisher was
  `pnpm-pages.yml`, which carries pnpm-workspace and Playwright capture
  behaviour that does not generalise, so every non-pnpm repository hand-rolled
  its own build-and-deploy pair.

  Inputs: `python_version`, `node_version`, `requirements_file`,
  `install_command`, `build_command`, `pages_path`, `deploy`,
  `working_directory`, `concurrency_key`, `fetch_depth`, `runner`,
  `require_entry_file`, `artifact_retention_days`, `timeout_minutes`.

  `build_command` is optional: leaving it empty publishes a directory already
  committed to the repository, so a plain HTML site needs no toolchain and no
  placeholder command. Closes #127.

  The concurrency group is namespaced `ci-helpers-pages-<key>`. A called
  workflow's group is evaluated alongside the caller's, so a caller using the
  obvious bare `pages-<ref>` name — which most hand-rolled Pages workflows
  already do — would leave the called jobs queued behind the run that started
  them.

  Two failure modes are handled deliberately, because both produce a green run
  that publishes nothing useful:

  - `pages_path` must be relative and must not climb above
    `working_directory`. The value is normalised first, so `.`, `./`, `./.`,
    `.//` and `a/./b` are all judged as what they resolve to. Publishing the
    root of `working_directory` is allowed and warns.
  - The build fails if `pages_path` is missing, or contains no files, so a
    generator that silently produces nothing cannot replace a working site with
    an empty one. The check looks for a file rather than any entry, because a
    tree of empty directories is not a site.
  - It also fails when there is no `index.html` or `index.htm` at the root of
    `pages_path`, because such a site deploys successfully and then serves 404
    at its own address. `require_entry_file: false` opts out.
  - `working_directory` is held to the same rules as `pages_path` — relative, no
    climbing out of the checkout, must exist — rather than failing several steps
    later with a message about whichever command ran first.

  `deploy: false` builds without publishing — pass
  `${{ github.event_name != 'pull_request' }}` to validate a site on every pull
  request and publish only from the default branch. Note that the caller must
  grant `pages: write` and `id-token: write` **even when `deploy` is false**:
  GitHub validates a reusable workflow's declared permissions at run start,
  before any job-level `if:` is evaluated.

  `actions/configure-pages` runs before the build on deploying runs and exports
  `PAGES_BASE_URL`, `PAGES_ORIGIN` and `PAGES_HOST` to `build_command`, for
  generators that need the site's own address. It is skipped when `deploy` is
  false, so a repository validating its site on pull requests before enabling
  Pages fails on its own site rather than on the Pages API.

  All third-party actions are pinned to commit SHAs, matching the rest of the
  repository.

## 2026-08-04 — 0.19.2

### Security

- **Every third-party action is pinned to a commit SHA (supply chain):**
  42 workflow and action files referenced actions by moving tag —
  `actions/checkout@v7`, `actions/setup-java@v5`, `dorny/test-reporter@v3`,
  `github/codeql-action/upload-sarif@v4`, `subosito/flutter-action@v2`,
  `shivammathur/setup-php@v2`, `ruby/setup-ruby@v1` and others. A tag is
  mutable: whoever controls the upstream repository, or anyone who compromises
  it, can move `@v7` to different code and every consumer picks it up on the
  next run without a diff anywhere.

  All 30 external references now pin a 40-character commit SHA with the
  resolved version in a trailing comment, so upgrades are explicit and
  reviewable:

  ```yaml
  uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
  ```

  `nikolareljin/ci-helpers/...@production` references are deliberately left on
  the floating tag: that is this repository's own release channel, and pinning
  it would defeat how consumers receive updates.

### Fixed

- **`flutter-release.yml` — a channel name was passed where a version belongs (found in R-588):**
  `flutter_version` defaulted to `stable` and was forwarded verbatim to
  `subosito/flutter-action` as `flutter-version`, which expects a version
  number. Every caller relying on the default failed in seconds with:

  ```
  Unable to determine Flutter version for channel: stable version: stable
  ```

  The job died before checkout finished, so it read as an infrastructure
  failure rather than a workflow defect. `ci.yml`, `pr-gate.yml` and
  `release-build.yml` already defaulted to `""`; only this workflow did not,
  which is why the problem stayed hidden.

  The default is now `""`, and the Flutter setup is split into the same
  version-or-channel pair those workflows already use. Callers that explicitly
  pass a channel name as `flutter_version` — which the old default actively
  encouraged — are now treated as "no version pin" instead of failing, and the
  channel they named is honoured as the channel. The guard covers every Flutter
  channel (`stable`, `beta`, `dev`, `master`, `main`) via a list, so it cannot
  miss one.

  To pin an exact SDK, pass a version number: `flutter_version: "3.44.7"`.
  To track a channel, leave `flutter_version` unset and use `flutter_channel`.

## 2026-08-03 — 0.19.1

### Fixed

- **`ci.yml` — parallel callers no longer cancel each other (#125):**
  The concurrency group was `ci-helpers-ci-${{ github.workflow }}-${{ github.ref }}`.
  A caller invoking this workflow from more than one job at once — backend and
  frontend, or one job per module — put every such job in the *same* group,
  and `cancel-in-progress: true` made whichever started second destroy the
  first. The victim reported `cancelled` after 0 seconds with no steps, so it
  read as an infrastructure hiccup rather than lost coverage, and cancelled
  runs are grey rather than red so nothing alerted.

  Introduced in 0.19.0 (ff0fd2d) and inherited by all thirteen presets that
  delegate here: `csharp`, `cypress`, `docker`, `go`, `java`, `java-gradle`,
  `kotlin`, `node`, `php`, `playwright`, `python`, `react`, `rust`. Observed
  in R-185, whose `main` had no complete CI run for three days:
  the `python` and `node` legs killed each other on every push.

  The group now includes the working directory, which already distinguishes
  the common case of one job per component and needs no change from callers.
  A new optional `concurrency_key` input overrides it for callers whose jobs
  share a directory — matrix legs, most often — and is forwarded by all
  thirteen presets.

- **`pr-gate.yml` — the same collision, found in review (#125):**
  `pr-gate.yml` does not delegate to `ci.yml`; it carries its own
  concurrency block, keyed the same wrong way. Four repositories in the
  fleet call it twice from a single workflow file and were losing half
  their gate on every pull request. Fixed identically, and it now accepts
  `concurrency_key` too.

### Changed

- **`docker-multiarch.yml` — `docker/login-action` 4.5.1 → 4.6.0 (#124):**
  Folded in from the Dependabot branch. Its version comment still read
  `v4.5.1` after the SHA moved, which is the one thing a pinned-SHA comment
  exists to tell you; corrected to `v4.6.0`.

## 2026-07-31 — 0.19.0

### Added

- **`timeout_minutes` input on `ci.yml`, `pr-gate.yml`, `release-build.yml`, `kotlin.yml`,
  `java-gradle.yml` and `flutter-release.yml`.** Before this, `timeout-minutes` appeared
  **nowhere** across the reusable workflows, so a hung job billed until GitHub's six-hour
  cap. Defaults are 20 minutes for the CI and gate workflows, 30 for `release-build.yml`,
  and 60 for `flutter-release.yml` — higher there because a cold Flutter plus fastlane
  build is slow and because that workflow can run on a macOS runner at a 10x minute
  multiplier, which is exactly where an unbounded hang is expensive. Every value is an
  optional input with a default. Callers whose jobs fit that default need no change; longer
  jobs must pass a higher `timeout_minutes`. `kotlin.yml` and
  `java-gradle.yml` pass theirs through to `ci.yml`.
- **`concurrency` with `cancel-in-progress: true` on `ci.yml` and `pr-gate.yml`.**
  Previously `concurrency` appeared in exactly one workflow (`pnpm-pages.yml`) and was set
  to `false`, so a rapid series of pushes each ran to completion. The group is keyed on the
  caller workflow and ref so unrelated workflows and branches within a repository never
  cancel each other.
- `docs/presets.md`: an Android note on the Kotlin preset. `./gradlew test` may be a
  no-op or run broader variant tests depending on the project; `testDebugUnitTest` runs
  debug unit tests explicitly.

### Changed

- **`docs/private-repo-ci-strategy.md` rewritten around a release-only floor.** The
  document already prescribed the right three-layer model and already identified nine
  consuming repos running 2x CI per push; it was prose and nothing changed. It now leads
  with Layer 0 — stack-specific local CI commands and a blocking pre-push hook from
  `script-helpers` — and
  recommends that a single-maintainer private repo keep only tagging and release workflows
  on the server, with the three-layer model documented as what to return to when a repo
  gains a second contributor. Adds the macOS 10x and Windows 2x multipliers as explicit
  rules, an Android (Gradle) section, and the `gh api` one-liner for measuring where a
  repo's minutes actually go.

### Security

- `docs/private-repo-ci-strategy.md` no longer names specific consuming repositories. This
  repository is public, and the table of repos needing the double-trigger fix disclosed the
  names, stacks and CI weaknesses of private ones. Replaced with the commands to detect the
  same condition in any repo.

## 2026-07-27 — 0.18.0

### Added

- **`auto-tag.yml` — a tag-only, least-privilege release workflow.** It does exactly
  what `auto-tag-release.yml` does for tagging (detect the merged `release/X.Y.Z` PR,
  create+push the tag, move the floating `production` tag) but omits the dispatch job,
  so it needs only `contents: write` + `pull-requests: read` — **no `actions: write`**.
  Consumers that do not use the `release_workflow` auto-dispatch feature should switch to
  it to avoid granting `actions: write`.

### Changed

- **`auto-tag-release.yml` now delegates tagging to `auto-tag.yml`** (single source of
  truth) and keeps only the dispatch job. Its `workflow_call` inputs and `version` output
  are unchanged, so existing callers — including the six that set `release_workflow` — are
  unaffected.

### Security

- **`docker-multiarch.yml`: bump `docker/login-action` v4.4.0 → v4.5.1** (SHA-pinned
  `abd2ef45e78c5afb21d64d4ca52ee8550d9572c7`). Folds in Dependabot PR #120 with a corrected
  pin annotation so the SHA-pin audit stays consistent.

### Fixed

- **Docs/README no longer show the tag-only setup calling `auto-tag-release.yml` without
  `actions: write`.** That example failed at startup with *"requesting 'actions: write',
  but is only allowed 'actions: none'"* (the dispatch job's declared permission is
  validated even though it never runs). Tag-only examples now use `auto-tag.yml`, and the
  `auto-tag-release.yml` docs state plainly that all its callers must grant `actions: write`.

## 2026-07-26 — 0.17.0

### Added

- **`flutter-release.yml`: fastlane `match` support for iOS signing.** New optional
  secrets `match_git_url`, `match_password`, and `match_git_basic_authorization` are
  exposed as `MATCH_GIT_URL` / `MATCH_PASSWORD` / `MATCH_GIT_BASIC_AUTHORIZATION` only on the
  macOS-gated App Store steps (secret masking + the Fastlane upload), never job-wide, so a
  consumer's `ios_release` Fastlane lane
  can sync certificates and provisioning profiles from a private storage repo. This closes the
  gap where iOS deploys had no in-workflow signing path (Android already handled
  keystore signing in-workflow). All three secrets are optional and resolve to empty
  strings when omitted, so existing callers are unaffected.

### Fixed

- **README production-tag drift.** The README hard-coded `Current production tag: 0.14.2`,
  which lagged `VERSION`. It now points to Releases / `VERSION` instead of naming a
  version that goes stale on every release.

## 2026-07-21 — 0.16.2

### Changed

- **Consolidated the two open Dependabot GitHub Actions PRs (#116, #117) into one
  release and fixed the drift Dependabot leaves behind.** #116 bumped the runner
  setup actions and #117 bumped `securego/gosec`; this release applies both and —
  the part Dependabot gets wrong — corrects the human-readable version/date
  trailer on every SHA pin so it matches the commit it annotates:
  - `actions/setup-node` → `v7` (tag-pinned presets) and, in the Tauri workflows,
    the SHA pin advanced to the `v7` tip (`820762786…`) with its trailer corrected
    from a stale `# v6` to `# v7` — Dependabot moved the SHA to the `v7` tip in
    `#116` but left the comment reading `v6`.
  - `actions/setup-dotnet` → `v6`
  - `actions/setup-python` → `v7`
  - `actions/setup-go` → `v7`
  - `securego/gosec` → `master` (`45b083a…`, current tip; supersedes the
    day-older SHA proposed in `#117`)
- **Refreshed every stale SHA pin in one pass via `scripts/update_pinned_actions.sh`,
  fixing the red `security-weekly` workflow.** Its **SHA Pin Audit** job runs that
  same script in `--check` mode and had been failing because pins for
  `dtolnay/rust-toolchain` (`# stable`), `softprops/action-gh-release`, `gosec`,
  and the Tauri `setup-node` had drifted from their annotated refs. All 26 stale
  pins are re-anchored to their current upstream tips (audit: `47 up-to-date,
  0 stale`), so the weekly gate goes green again.

## 2026-07-06 — 0.16.1

### Changed

- **Consolidated Dependabot GitHub Actions bumps (#108–#113):** advanced the
  pinned SHAs for the Docker build stack and the security scanners, and — the
  part Dependabot gets wrong — corrected the human-readable version/date
  trailer on every pin so it matches the SHA it annotates:
  - `docker/setup-qemu-action` → `v4.2.0` (`96fe6ef`)
  - `docker/setup-buildx-action` → `v4.2.0` (`bb05f3f`)
  - `docker/build-push-action` → `v7.3.0` (`53b7df9`)
  - `docker/login-action` → `v4.4.0` (`af1e73f`)
  - `securego/gosec` → `master` (`11023e5`)
  - `aquasecurity/trivy-action` → `master` (`c07df6f`)
- **Fixed a Dependabot pin blind spot:** the `trivy-action` SHA in the
  `trivy-scan` **composite action** (`.github/actions/trivy-scan/action.yml`)
  was left stale by PR #110 — Dependabot only scans `.github/workflows` (its
  `directory: /` scope), not composite actions under `.github/actions`. Updated
  it in lockstep so all four `trivy-action` references share one SHA.

## 2026-06-27 — 0.16.0

### Added

- **`laravel.yml` — new reusable preset for Laravel apps:** builds assets, boots
  a MySQL service, and runs Pint style + the `php artisan test` suite against it.
  Discrete, friendly DB inputs (`db_database`, `db_username`, `db_password`,
  `db_root_password`, `db_port`) are composed into the base DB mechanism for the
  caller; `working_directory` supports apps living in a subdirectory. Use it with
  `uses: nikolareljin/ci-helpers/.github/workflows/laravel.yml@production`.
- **`ci.yml` / `php.yml` — optional, framework-agnostic database service:** new
  `db_image`, `db_env`, `db_ports`, `db_health_cmd`, and `db_wait_seconds` inputs.
  When `db_image` is set, the base job starts the container via `docker run`
  before the command steps (GitHub `services:` blocks can't be conditional in a
  reusable job) and waits on a readiness probe. Leaving `db_image` empty keeps the
  previous DB-less behaviour, so this is backward compatible. Covers general
  PHP + MySQL/Postgres stacks without overloading the Pimcore preset.

## 2026-06-22 — 0.15.0

### Added

- **`fpc-release.yml` — publish the bare Windows `.exe` alongside the `.zip` (#102):**
  The Windows packaging step now also copies the raw `<bin>.exe` to
  `dist/<pkg>.exe` and uploads it as a separate release asset, so consumers
  (PravKal and others) get **both** a clickable standalone `.exe` and the
  `.zip` data bundle, instead of only the zipped exe + data.

### Fixed

- **`fpc-release.yml` — Windows build aborted with `Can't find unit crt` (#102):**
  `FPCDIR` resolution walked up from `fpc.exe` looking only for a Unix-style
  `lib\fpc` landmark, but the Chocolatey `freepascal` package keeps RTL units
  under `<root>\units\<target>`. `FPCDIR` was therefore never set and the
  `fpc.cfg` generation (guarded on it) was skipped, so the driver had no RTL
  search paths. The walk now accepts a `units` directory **or** `lib\fpc` as
  the landmark and widens the search from 5 to 6 directory levels, so `FPCDIR`
  resolves on the Windows package and `fpcmkcfg` produces a working `fpc.cfg`.

### Changed

- **Dependency bumps (Dependabot, #103, #104):**
  - `actions/checkout` `v6` → `v7` across all reusable workflows (and the
    matching SHA pins refreshed).
  - `actions/upload-pages-artifact` `v3` → `v5` and `actions/deploy-pages`
    `v4` → `v5` in `pnpm-pages.yml`.
  - `securego/gosec` pinned SHA advanced to
    `6a008f60b8f7f3d7fae8f126984a9df5d4b7e0cf` in `go-scan.yml`.

## 2026-06-22 — 0.14.7

### Fixed

- **`fpc-release.yml` — Windows `fpc.cfg` generation and Intel macOS coverage (#98):**
  The Chocolatey `freepascal` package ships no `fpc.cfg`, so the `fpc` driver had no RTL
  unit search paths and Windows builds aborted with `Fatal: Can't find unit crt`. After
  resolving `FPCDIR`, the workflow now generates a default `fpc.cfg` with `fpcmkcfg`.
  `fpcmkcfg.exe` is resolved from the discovered FPC directory first (then a PATH fallback
  via the command's full `.Path`, never the possibly-empty `.Source`) so it is found even
  when `fpc.exe` was located by the fallback scan rather than `Get-Command`. The config is
  written only when no `fpc.cfg` already exists, so a customized config from a different
  package or a preinstalled FPC is never overwritten. The unschedulable `macos-13` Intel
  matrix entry is replaced with `macos-15-intel` (label `macos-x86_64`), the current
  schedulable hosted Intel runner, keeping the documented `macos-x86_64` release asset
  building instead of silently dropping it.

- **`auto-tag-release.yml` — expose the detected release version as a `workflow_call` output (#99):**
  Added a `version` output (`value: ${{ jobs.tag.outputs.version }}`) so callers can gate
  follow-up jobs — creating a GitHub Release, moving a production branch — on
  `needs.<caller-job-id>.outputs.version`. The output description clarifies that
  `<caller-job-id>` is the caller's own job that `uses:` this workflow, not the internal
  `tag` job.

## 2026-06-17 — 0.14.6

### Added

- **`pnpm-pages.yml` — reusable GitHub Pages deployment workflow for pnpm monorepos:**
  New `preset-pnpm-pages` reusable workflow (`workflow_call`) that builds a pnpm monorepo,
  optionally runs a Playwright-based capture script to generate screenshots and videos, runs
  a static-site generator, and deploys the result to GitHub Pages. Inputs: `runner`,
  `working_directory`, `fetch_depth`, `node_version`, `pnpm_version`, `build_command`,
  `capture_command`, `generate_command`, `pages_path`, `install_playwright`,
  `playwright_browser`. The `playwright_browser` input is validated against known browser
  names (`chromium`, `firefox`, `webkit`, `chrome`, `msedge`) before install and passed via
  `PW_BROWSER` to avoid shell injection. `pages: write` and `id-token: write` are scoped to
  the `deploy` job only; the `build` job requires only `contents: read`. Jobs: `build`
  (checkout → pnpm → optional Playwright → generate → upload artifact) and `deploy` (Pages
  deployment with `github-pages` environment).

## 2026-06-15 — 0.14.5

### Fixed

- **`fpc-release.yml` — Windows `FPCDIR` not set (Chocolatey ZIP install):** The Chocolatey
  `freepascal` package ships a ZIP archive without `fpc.cfg`, so the previous walk-up that
  searched for `etc\fpc.cfg` never succeeded. Changed the landmark to `lib\fpc` (always
  present in the FPC install tree) and increased the depth limit from 3 to 5 levels. With
  `FPCDIR` correctly set, the `fpc` driver resolves RTL unit paths and passes them to
  `ppc386.exe`, fixing `Fatal: Can't find unit crt`.

## 2026-06-15 — 0.14.4

### Fixed

- **`fpc-release.yml` — AppImage download `wget -O` flag placement:** The output-file flag
  `-O /tmp/appimagetool` was placed after `--`, causing `wget` to treat it as a second URL
  to download (network failure) rather than as the output path. Moved `-O` before `--` so
  `wget` correctly saves to `/tmp/appimagetool`.

- **`security-weekly` — `aquasecurity/trivy-action` SHA stale:** Bumped the pinned SHA
  from `bfa4b33a` (2026-06-04) to `476e4fdc` (2026-06-15) in all four locations:
  `.github/actions/trivy-scan/action.yml`, `.github/workflows/docker-scan.yml`,
  `.github/workflows/docker-multiarch.yml`, and `.github/workflows/trivy-scan.yml`.

## 2026-06-15 — 0.14.3

### Fixed

- **`fpc-release.yml` — Windows `FPCDIR` not set:** `ppc386.exe` searches for `fpc.cfg`
  relative to its own binary, but the choco install places `fpc.cfg` in `<root>\etc\` which
  is not on that search path. The workflow now walks up from `fpc.exe`'s directory to locate
  `etc\fpc.cfg` and exports `FPCDIR` to `GITHUB_ENV` so the `fpc` driver can find the config
  and pass it (with unit search paths) to the sub-compiler. Without this, compilation fails
  with `Fatal: Can't find unit crt`.

- **`fpc-release.yml` — AppImage download `curl` fallback:** `wget` exits with code 4
  (hard network/DNS failure) on some CI runners, and `--tries` does not retry on exit-code-4
  errors. Added a `curl` fallback so a transient DNS failure on the runner does not abort the
  AppImage build entirely.

### Changed

- **`vendor/script-helpers`:** Updated from 0.13.0 to 0.14.0
  (`ba2ad9f`). Picks up the full PowerShell companion library (`ps/`) plus
  numerous bug-fixes across `ps/lib/` modules (logging, env, file, traps,
  ports, docker, help, certs, hosts) and the PS CI runner scripts.

- **`scripts/sync_script_helpers.sh`:** Enhanced to auto-detect the latest
  semver release tag via `git ls-remote` when no `--ref` is given; added
  `--ref` and `--repo-url` CLI flags; switched to shallow clone + temp-dir
  for speed and atomicity; added an "already up to date" short-circuit.
  SHA refs now handled correctly (clone then checkout rather than `--branch`).

## 2026-06-15 — 0.14.2

### Fixed

- **`fpc-release.yml` — Windows PATH after choco:** Chocolatey installs FPC but the new
  PATH is not inherited by subsequent bash steps. After `choco install freepascal` the
  workflow now scans `C:\fpc` for `fpc.exe` and writes its directory to `GITHUB_PATH` so
  the `Build` step can invoke the compiler.

- **`fpc-release.yml` — AppImage download retry:** `wget` was failing with exit code 4
  (network failure) on CI runners when downloading `appimagetool`. Added
  `--tries=3 --waitretry=5` for resilience against transient network issues.

- **`fpc-release.yml` — `overwrite_files`:** `softprops/action-gh-release` renamed the
  `update_existing` input to `overwrite_files`. The old name was silently ignored, meaning
  duplicate uploads to an existing release would fail. Updated all three upload steps.

### Dependencies

- `pnpm/action-setup`: v4 → v6 (`pnpm.yml`, `pnpm-cypress.yml`, `pnpm-scan.yml`, `pnpm-playwright.yml`)
- `dorny/test-reporter`: v2 → v3 (`pnpm.yml`, `pnpm-cypress.yml`, `pnpm-playwright.yml`)

## 2026-06-13 — 0.14.0

### Added

- **`pnpm-playwright.yml`:** New `preset-pnpm-playwright` workflow for pnpm monorepos
  running Playwright E2E tests. Sets up pnpm + Node, runs test/build (lint is optional —
  skipped when `lint_command` is empty), then installs Playwright browsers and runs E2E via
  `start-server-and-test`. Uploads `playwright-report/`
  as an artifact on every run (configurable via `upload_playwright_report` and
  `playwright_report_path`). Supports optional JUnit test result upload via
  `upload_test_results`/`test_results_path`.

- **`pnpm-cypress.yml`:** New `preset-pnpm-cypress` workflow for pnpm monorepos running
  Cypress tests. Defaults to component test mode (`cypress run --component`) — no running
  server required. Override `e2e_command` for full E2E against a preview server. Uploads
  Cypress videos and screenshots as artifacts on failure (configurable via
  `upload_cypress_artifacts`). Supports optional JUnit test result upload.

- **`pnpm.yml` — `upload_test_results` + `test_results_path` inputs:** Optional JUnit
  test result reporting via `dorny/test-reporter`. Set `upload_test_results: true` and
  configure your test runner to emit JUnit XML to `test-results/**/*.xml` (or override
  `test_results_path`). Results appear as GitHub check annotations on PRs.

- **`docs/presets.md`:** Added pnpm, pnpm-playwright, and pnpm-cypress sections.
  Renamed existing Playwright and Cypress sections to clarify they are yarn-based,
  with a cross-reference to the pnpm variants.

## 2026-06-12 — 0.13.0

### Added

- **`pnpm.yml`:** New `preset-pnpm` workflow for pnpm monorepos. Sets up pnpm via
  `pnpm/action-setup@v4`, enables Node.js cache keyed on `pnpm-lock.yaml`, runs
  `pnpm install --frozen-lockfile`, then lint/test/build/e2e/extra steps with
  fully configurable commands. Inputs: `pnpm_version`, `node_version`, `lint_command`,
  `test_command`, `build_command`, `e2e_command`, `extra_command`.

- **`pnpm-scan.yml`:** Security scan variant for pnpm monorepos. Adds per-package
  audit support via `audit_filters` (space-separated list of workspace package names)
  and `audit_level` inputs. When `audit_filters` is set, audits each package
  individually with `pnpm --filter`; otherwise runs a workspace-wide audit.
  Audit inputs are passed through `env:` variables to prevent shell injection.

## 2026-06-12 — 0.12.1

### Added

- **`auto-tag-release.yml`:** New `release_workflow` input (default `""`). When set to a workflow
  filename (e.g. `"release.yml"`), the workflow is dispatched via `workflow_dispatch` after the
  version tag is pushed, with `release_tag` set to the detected version. This bypasses the GitHub
  restriction that prevents `GITHUB_TOKEN`-created tags from firing tag-push triggered workflows.
  Callers must also grant `actions: write` permission. The workflow filename is validated against
  a safe-characters regex before use.

### Fixed

- **`auto-tag-release.yml`:** Restored `actions: write` to the workflow-level `permissions:` block.
  GitHub requires job-level permissions to be a strict subset of the workflow-level block; omitting
  `actions: write` from the top-level while the `dispatch` job requested it at job-level caused a
  `startup_failure` on every invocation of the workflow.

### Changed

- **`create_production.sh`:** Post-push verification now hard-fails when either the `production`
  tag or branch on the remote is missing or points to a different commit than expected. Previously
  the script would exit on push failure (via `set -euo pipefail`) but did not explicitly confirm
  that both remote refs converged to the same SHA. Annotated release tags are handled correctly
  via the peeled `^{}` entry from `git ls-remote`.

## 2026-06-09 — 0.12.0

### Added

- **`fpc-release.yml`:** New reusable workflow for Free Pascal (FPC) projects. Builds a binary
  natively on Linux (`ubuntu-latest`), macOS ARM64 (`macos-latest`), macOS x86_64 (`macos-13`),
  and Windows (`windows-latest`) using the platform FPC package manager (apt / Homebrew /
  Chocolatey), packages each into a release archive (`.tar.gz` on Linux/macOS, `.zip` on
  Windows), and optionally uploads all four to a GitHub release. Supports bundling runtime data
  files (`data_glob`) and extra docs (`extra_files`) alongside the binary.
  Additional Linux package formats (`linux_packages: "deb,rpm,appimage"`) and macOS DMG
  (`macos_dmg: "true"`) can be enabled with package metadata inputs (`package_maintainer`,
  `package_description`, `package_url`, `app_icon`).

## 2026-06-04 — 0.11.0

### Added

- **`php.yml`:** New `node_version` input (default `""`) — set to e.g. `"22"` to install Node.js for npm-based build steps alongside PHP.

### Changed

- **Runtime defaults bumped to current supported versions:**
  - PHP: `8.2` → `8.4` (`php.yml`, `php-scan.yml`, `pimcore.yml`)
  - Go: `1.22` → `1.24` (`go.yml`, `go-scan.yml`, `go-release.yml`, `go-deploy.yml`)
  - Python: `3.12` → `3.13` (`python.yml`, `python-scan.yml`)
  - Node.js: `20` → `22` (`node.yml`, `react.yml`, `node-scan.yml`, `react-scan.yml`, `vue-scan.yml`, `playwright.yml`, `cypress.yml`)
- **Security tool SHA updates** (resolves dependabot PRs #69–#73):
  - `aquasecurity/trivy-action`: `314ff8b` → `bfa4b33` (all reusable workflows + composite action)
  - `snyk/actions/docker`: `9cf6ca7` → `8e119fb`
  - `securego/gosec`: `6351b0c` → `92ed8df`
  - `docker/setup-qemu-action`: `ce36039` (v4.0.0) → `06116385` (v4.1.0)
  - `actions/upload-artifact`: v4 → v7
  - `actions/download-artifact`: v4 → v8

## 2026-05-29 — 0.10.6

### Fixed

- **`deb-build.yml`:** `extra_packages` is now split into an array before being passed to `apt-get`, preventing shell metacharacter injection from crafted values.
- **`deb-build.yml`:** `upload_to_release` input is now validated early; any value other than `auto`, `true`, or `false` fails with a clear error instead of silently publishing.
- **`deb-build.yml`:** `release_tag` newlines/CR stripped before writing to `$GITHUB_OUTPUT` to prevent output injection.
- **`deb-build.yml`:** SHA-pinned `softprops/action-gh-release` ref now includes the required `# v3 @ YYYY-MM-DD` annotation so `update_pinned_actions.sh` can track and refresh it.
- **`rust-release-tarballs.yml`:** Both tag-resolve steps now strip newlines/CR from `release_tag` before writing to `$GITHUB_OUTPUT` (injection hardening) and now accept `vX.Y.Z` tags in addition to `X.Y.Z`.
- **`rust-release-tarballs.yml`:** Homebrew formula `test` block now correctly produces `#{bin}/…` Ruby interpolation (was `\#{bin}/…` which rendered as a literal string and broke `brew test`).
- **`rust-release-tarballs.yml`:** SHA-pinned `softprops/action-gh-release` refs now include the required `# v3 @ YYYY-MM-DD` annotation.
- **`rust-release-tarballs.yml`:** `homepage` input description clarified — must be a GitHub repo URL; used as the base for release download URLs.

## 2026-05-29 — 0.10.5

### Added

- **`deb-build.yml`:** New `upload_to_release` input (`auto` / `true` / `false`, default: `auto`) — when `auto`, uploads the built `.deb` to the GitHub release whenever triggered by a version tag or when `release_tag` is provided.
- **`deb-build.yml`:** New `release_tag` input for manual backfill via `workflow_dispatch` (e.g. re-running a release after a tag was created without triggering CI).

### Fixed

- **`deb-build.yml`:** `extra_packages`, `prebuild_command`, and `build_command` inputs are now passed via env vars in `run:` steps rather than inline `${{ }}` interpolation, eliminating potential shell injection risk.

## 2026-05-26 — 0.10.4

### Fixed

- **`flutter-release.yml`:** Android signing secrets are no longer required when
  `build_android: true` without `deploy_google_play: true`. Missing secrets now emit
  a workflow warning and skip `key.properties` setup, allowing projects that use their
  own default signing config (e.g. debug signing) to run CI builds without providing
  keystore credentials. Signing secrets remain mandatory when `deploy_google_play: true`.

## 2026-05-25 — 0.10.3

### Changed

- **`docker-multiarch.yml`:** Bump `docker/setup-qemu-action` v3 → v4.0.0,
  `docker/setup-buildx-action` v3 → v4.1.0, `docker/login-action` v3 → v4.2.0,
  `docker/build-push-action` v6 → v7.2.0 (all SHA-pinned).
- **`tauri-release.yml`:** Bump `azure/trusted-signing-action` v0 → v2.0.0 and
  `actions/download-artifact` v4 → v8.0.1 (SHA-pinned).
- **`go-release.yml`:** Bump `softprops/action-gh-release` v1 → v3 (SHA-pinned).

## 2026-05-23 — 0.10.2

### Fixed

- **`reusable workflows`:** Replace all `./` relative action refs with full repo
  paths to fix resolution in caller repositories (#52).
- **`ci.yml` / misc:** Pin `actions/github-script` to SHA `3a2844b7` (v9) (#51).

## 2026-05-23 — 0.10.1

### Fixed

- **`reusable workflows`:** Use full repo ref for gitleaks composite action call
  inside reusable workflows (#50).

## 2026-05-23 — 0.10.0

### Added

- **`tauri-scan.yml`:** Fast Tauri CI check for Linux (ubuntu-22.04). Installs
  WebKit2GTK 4.1 system dependencies, sets up Rust via `dtolnay/rust-toolchain`,
  runs `cargo fmt -- --check`, `cargo clippy -- -D warnings`, and `cargo check`
  (no full build — keeps the gate fast). Optional Node + frontend install for
  front-end type-checking. All commands routed through `env:` variables to prevent
  expression injection from workflow inputs (protects against crafted ref names
  or other GitHub context values being interpolated directly into `run:` scripts).

- **`tauri.yml`:** Standalone Tauri CI preset (does not wrap `ci.yml` — `ci.yml`
  has no `apt` step). Runs full `cargo test` + `cargo build` on ubuntu-22.04 with
  WebKit2GTK dependencies. Optional Node setup and frontend build before Cargo steps.

- **`tauri-release.yml`:** Cross-platform Tauri desktop release workflow. Builds on
  a 3-job matrix: `macos-latest` (universal binary via `aarch64 + x86_64`, requires
  both rustup targets), `windows-latest` (MSI + NSIS), `ubuntu-22.04` (AppImage +
  deb + rpm). macOS job uses the new `actions/macos-sign` composite action for
  keychain import and optional `xcrun notarytool submit --wait` + `xcrun stapler
  staple` notarization. Windows job uses the new `actions/windows-sign` composite
  action in one of three modes (see below). Release job downloads all artifacts and
  uploads via `softprops/action-gh-release`. Optional dist-repo cross-publish and
  WinGet submission job via `winget-submit.yml`.

- **`winget-submit.yml`:** Standalone reusable workflow for submitting Windows
  Package Manager manifests to a fork of `microsoft/winget-pkgs`. Installs
  `wingetcreate` via `dotnet tool install --global Microsoft.WingetCreator` and runs
  `wingetcreate update --submit`. URL format: `<installer_url>|<arch>|<type>`
  (e.g. `...setup.exe|x64|nullsoft`). Inputs: `package_id`, `version`,
  `installer_url`, `installer_arch`, `installer_type`, `release_notes_url`,
  `winget_fork_owner`. Secret: `WINGET_PKGS_TOKEN`.

- **`docker-multiarch.yml`:** Multi-architecture Docker buildx workflow (build +
  push). Sets up QEMU and buildx, logs in to a configurable registry (default
  `ghcr.io`), pushes versioned tag plus optional `:latest`. Optional post-build
  Trivy image scan. Inputs: `image_name`, `tag`, `platforms`, `dockerfile`,
  `context`, `build_args`, `push_latest`, `registry`, `registry_username`,
  `scan_after_build`, `trivy_severity`, `fail_on_scan_findings`.
  Secret: `registry_token`. Outputs: `image_digest`, `image_ref`.

- **`manifest-version.yml`:** Generic manifest version reader, git tagger, and
  workflow dispatcher. Extracts version from `package.json`, `Cargo.toml`,
  `pubspec.yaml`, `pyproject.toml`, a plain `VERSION` file, or a custom shell
  command. Validates semver format, optionally skips if tag already exists, creates
  a lightweight git tag, and dispatches named workflows via `gh workflow run` with
  support for extra inputs via `dispatch_inputs_json`. Outputs: `version`, `tag`,
  `skipped`.

- **`actions/macos-sign`:** Composite action for macOS codesigning setup. Imports
  an Apple p12 certificate into a temporary keychain (`ci-build.keychain-db`), sets
  the keychain search list and `apple-tool:,apple:,codesign:` partition access, and
  exports all Apple env vars (`APPLE_CERTIFICATE`, `APPLE_CERTIFICATE_PASSWORD`,
  `APPLE_SIGNING_IDENTITY`, `APPLE_TEAM_ID`, `APPLE_ID`, `APPLE_PASSWORD`) to
  `$GITHUB_ENV` for Tauri. Keychain cleanup is the caller's responsibility —
  composite actions have no post-run hook; `tauri-release.yml` includes the
  required `if: always()` cleanup step; custom callers must add their own.

- **`actions/windows-sign`:** Composite action for Windows codesigning with three
  modes:
  - `tauri_updater` (free): exports `TAURI_SIGNING_PRIVATE_KEY` and
    `TAURI_SIGNING_PRIVATE_KEY_PASSWORD` for Tauri's ED25519 updater bundle signing.
    Signs `.sig` files only — does not sign the MSI/EXE binary.
  - `pfx` (paid OV/EV): decodes a base64 PFX, imports it to `Cert:\CurrentUser\My`,
    extracts the thumbprint, and sets `TAURI_WINDOWS_SIGN_COMMAND` (signtool with
    RFC 3161 timestamp via Sectigo) and `WINDOWS_CERT_THUMBPRINT`. Signs MSI + EXE
    with Authenticode. PFX/cert cleanup is the caller's responsibility (same
    composite-action post-run limitation); `tauri-release.yml` includes the step.
  - `azure` (paid Azure Trusted Signing): exports Azure credentials to `$GITHUB_ENV`
    for consumption by `azure/trusted-signing-action` in a subsequent post-build
    step. Uses `azuresigntool` internally — not compatible with
    `TAURI_WINDOWS_SIGN_COMMAND`.

## 2026-05-23 — 0.9.3

### Fixed
- **`auto-tag-release.yml` squash-merge detection:** Added a second commit-subject
  fallback that extracts `(#N)` from squash-merge subjects and validates the PR
  directly via `pulls.get`. The association-index path (`listPullRequestsAssociatedWithCommit`)
  is eventually-consistent and could silently miss a release merge fired seconds after
  the push; `pulls.get` is not subject to that delay. Re-runnable warning emitted
  when `merge_commit_sha` mismatch is detected (delayed indexing edge case).
- **`create_production.sh` branch drift:** Script now also force-pushes the
  production BRANCH to the same commit as the production TAG after every release.
  Previously only the tag was moved, leaving `refs/heads/production` stale and
  causing GitHub Actions to resolve `@production` to the old branch commit instead
  of the new tag commit. Pass `--no-branch` to opt out of the branch update.

## 2026-05-22 — 0.9.2

### Changed
- Refreshed stale pinned GitHub Action SHAs required by the production-tag
  security gate.

## 2026-05-22 — 0.9.0

### Added
- **`data-safety-scan` composite action:** Centralized JSON data scanning that
  rejects sensitive-key fields before application data is shipped.

## 2026-05-21 — 0.8.0

### Added
- **`install_command` input for `pr-gate.yml`:** New optional input that runs a
  dedicated Install step before Lint/Test/Build. Allows callers to install
  dependencies once and reuse them across subsequent steps, eliminating
  redundant `npm ci` / `pip install` calls that previously appeared in both
  `lint_command` and `test_command`.
- **`docs/private-repo-ci-strategy.md`:** Full 3-layer CI model documentation
  (Local hooks → PR gate → Main gate) with per-stack workflow examples for
  Node/TypeScript, Python, Go, Rust, Flutter, Java/Gradle, and PHP. Includes
  a table of repos that need the duplicate-trigger fix and a reference to the
  script-helpers local test scripts.

## 2026-05-14 — 0.7.3

### Changed
- **Node.js 24 opt-in:** Added `FORCE_JAVASCRIPT_ACTIONS_TO_NODE24: true` workflow-level
  env to all workflows that invoke third-party actions still on Node 20 runtime
  (`auto-tag-release.yml`, `gitleaks-scan.yml`, `release-rc-pr.yml`,
  `release-tag-gate.yml`, `flutter-release.yml`, `go-release.yml`,
  `rust-release.yml`, `release-build.yml`, `pr-gate.yml`, `ci.yml`).
  Silences Node 20 deprecation warnings ahead of the forced migration on
  June 2, 2026 (Node 20 removed from runners September 16, 2026).

## 2026-04-13 — 0.7.2

### Changed
- **Node.js runtime:** Upgraded `actions/setup-node` from `v4` to `v5` across all
  Node-using workflows (`ci.yml`, `deploy.yml`, `pr-gate.yml`, `react-scan.yml`,
  `release-build.yml`, `node-scan.yml`, `vue-scan.yml`). Default `node_version`
  updated from `"20"` to `"22"` (Active LTS) in `node.yml`, `node-scan.yml`,
  `react.yml`, `react-scan.yml`, `vue-scan.yml`, `cypress.yml`, and
  `playwright.yml`. Node.js 20 GitHub Actions runtime is deprecated; forced
  migration to Node.js 24 begins June 2, 2026.

### Added
- **`scripts/update_pinned_actions.sh`:** Local helper script that scans `.github/` for
  SHA-pinned action refs annotated with `# <ref> @ <date>`, fetches the current HEAD SHA
  from the GitHub API (with caching for repeated repo+ref queries), and updates stale pins
  in place. Supports `--check` (dry-run / CI gate) and `--dir <path>` override. Run with
  `gh` CLI authenticated.

### Security
- **Supply chain:** Pinned three floating `@master` action refs to reviewed commit SHAs:
  `securego/gosec` in `go-scan.yml`, `aquasecurity/trivy-action` and `snyk/actions/docker` in `docker-scan.yml`.
  Floating refs allow upstream changes to silently alter CI behaviour.
- **Pinned** `softprops/action-gh-release@v1` to its SHA in `go-release.yml`.
- **Expression injection (defence in depth):** Moved non-command workflow inputs
  (`ldflags`, paths, names, WP-CLI args) from direct `${{ inputs.* }}` interpolation
  in `run:` blocks to `env:` variables in `go-deploy.yml`, `go-release.yml`, and
  `php-scan.yml`. Prevents shell-level injection if a caller ever passes user-controlled
  content as a non-command input.
- **SSH_OPTS quoting:** Changed `SSH_OPTS` in `go-deploy.yml` from an unquoted string
  (used in `ssh $SSH_OPTS`) to a proper bash array (`SSH_OPTS=(...)`, `"${SSH_OPTS[@]}"`)
  to prevent word-splitting on the key path.
- **Explicit permissions:** Added `permissions: contents: read` to `gitleaks-check.yml`
  and `release-tag-check.yml`; added `pull-requests: read` to `gitleaks-check.yml`.
  These non-reusable workflows previously relied on the repo's `GITHUB_TOKEN` default.
- **`version_bump.sh`:** Switched to `rg -F` for literal match discovery and Perl
  literal replacements so version strings containing `/` and other special characters
  are handled safely during in-place updates.
- **`rust_release_build.sh`:** Added allowlist validation for the `--apt-packages`
  argument before passing it to `apt-get install` to prevent command injection via
  crafted package name strings.

## 2026-04-11

### Fixed
- Reworked reusable workflows that previously depended on caller-local `.github/actions/*` paths to use shared `script-helpers` scripts or direct third-party actions instead, so downstream callers can use them safely.

### Changed
- `gitleaks-scan.yml`: `scan_path`, `report_format`, and `config_path` inputs now fail fast with a clear error when provided with non-default values. Previously the workflow delegated to the local composite action which would warn and proceed; the new direct `gitleaks-action` integration cannot honour these overrides, so non-default values are rejected explicitly. Input descriptions document this contract.
- `auto-tag-release.yml`: added `update_production_tag` boolean input (default `true`). When set to `false`, the Bootstrap script-helpers and Update production tag steps are skipped, allowing external callers that do not carry a floating `production` tag to use this reusable workflow safely.

## 2026-04-07

### Added
- Added `pimcore-bundle-check.yml` reusable workflow and matching composite action
  `.github/actions/pimcore-bundle-check/action.yml` for Docker-based Pimcore 11
  bundle testing (PHPUnit, PHPCS PSR-12, PHPStan, coverage). Mirrors the existing
  `wp-plugin-check` pattern: Docker Compose orchestrates a `php` + `db` (MySQL 8)
  stack; tests run inside the container via `docker compose exec`.
- Added `pimcore.yml` preset that wraps `pimcore-bundle-check.yml` with Pimcore 11
  defaults (PHP 8.1, PSR-12 PHPCS, PHPUnit). Minimal one-liner usage:
  `uses: nikolareljin/ci-helpers/.github/workflows/pimcore.yml@production`
- Added Pimcore framework detection to `php-scan.yml`: auto-detects bundles via
  `"type": "pimcore-bundle"` in `composer.json` or a `pimcore/pimcore` dependency,
  and conditionally runs `lint_pimcore_command` (default: PSR-12 PHPCS on `src/`).

## 2026-03-30

### Fixed
- Updated `scripts/create_production.sh` to push the movable `production` tag with `--force` because Git rejects `--force-with-lease` for existing tag refs even after a fresh tag fetch.

## 2026-03-26

### Added
- Added `scripts/check_release_version.sh` plus a tracked `.githooks/pre-commit` hook to enforce that `VERSION` matches `release/[v]X.Y.Z[-rcN]` or `release/[v]X.Y.Z[-rc.N]` branch names during local commits.

### Changed
- `release-tag-check.yml` now runs on both branch creation and pushes for `release/*` branches and validates `VERSION` before checking tag availability.

## 2026-03-24

### Fixed
- Hardened `auto-tag-release.yml` so merged release branches still tag correctly when GitHub has not yet associated the merge commit with its PR, using a merge-subject fallback that validates the referenced PR plus default-branch and `merge_commit_sha` guards.

## 2026-03-20

### Changed
- Reverted repo-internal reusable workflow and composite action wrappers back to local `./.github/...` references so `ci-helpers` validates the current branch instead of self-referencing `@production`.
- Updated reusable and preset GitHub workflows from `actions/checkout@v4` to `actions/checkout@v5` and from `actions/setup-python@v5` to `actions/setup-python@v6` to stay aligned with GitHub's Node 24 runtime transition.
- Restored local `./.github/...` references inside ci-helpers' own reusable workflows and composite-action callers so the repo no longer imports itself via `nikolareljin/ci-helpers@production`.

## 2026-03-19

### Changed
- Added `flutter_version` and `flutter_channel` inputs to the generic reusable `ci.yml` and `release-build.yml` workflows.
- Added `lint_command` and `test_command` support to `release-build.yml` so release artifact jobs can reuse the same validation flow before publishing.
- Updated workflow and usage docs with Flutter APK and pre-build validation examples.

## 2026-01-29

### Changed
- Added a macOS runner guard for App Store deploy preparation in the Flutter release workflow.
- Updated App Store Connect key encoding instructions with Linux-friendly examples.
- Documented a macOS runner example for iOS/App Store deployments in flutter-release workflow docs.

## 2026-01-28

### Added
- Added a reusable `go-deploy.yml` workflow for building and deploying Go binaries to remote servers via SSH/rsync.
- Documented go-deploy workflow inputs, secrets, and usage examples.

## 2026-01-19

### Added
- Added a reusable Flutter release workflow for building Android/iOS and deploying via Fastlane.
- Documented Flutter release workflow inputs and added an example.
- Added a `release-rc-pr.yml` workflow to automatically open pull requests for release-candidate branches.
- Added `SECURITY.md` with security reporting and support policy details.
- Added `APPLE_FASTLANE_PUBLISH.md` and `GOOGLE_PLAY_PUBLISH.md` guides documenting app store publishing via Fastlane.

## 2026-01-07 (0.4.0)

### Changed
- Vendored new script-helpers package publishing helpers and updated workflows to use them.
- Added reusable RPM build and Homebrew packaging workflows with optional publish support.

## 2026-01-06

### Changed
- Moved PPA upload helper to vendored script-helpers and updated workflows to use it.

## 2026-01-05

### Added
- Added a reusable Debian package build workflow that uploads artifacts.

## 2026-01-04

### Added
- Added a reusable workflow to build and publish Debian source packages to Launchpad PPAs.
- Documented PPA publish inputs and required secrets.

## 2026-01-03 (0.3.0)

### Changed
- Updated docs to consistently point reusable workflow/action references at @production.
- Bumped production tag references to 0.3.0 in documentation.

## 2025-12-31 (0.2.0)

### Added
- Added a release-notes composite action with optional binary links.
- Added a generic release-build reusable workflow for publishing release artifacts.
- Added a Rust multi-target release workflow and rust release build helper script.
- Added a Go multi-target release workflow.
- Added a production branch update script and repo-local workflow.

### Changed
- Updated docs with release workflows, release notes usage, and install-from-git examples.

## 2025-12-27 (0.1.2)

### Added
- Added lint defaults across language presets and scan workflows (Python, C#, Java, Go, Rust, PHP, Node, React).
- Added release tag PR gate workflow and an auto-tag push wrapper for repo-local usage.
- Documented release tag gate + auto-tag setup for external repos.

### Changed
- Python defaults now install pytest before running tests and support pyproject-only installs (with pyinstaller).
- Node/React/C#/Go/Rust defaults now fetch dependencies before running tests.
- Auto-tag release workflow is now reusable, default-branch aware, and hard-fails if the tag already exists.
- Release branch tag guard now accepts `release/X.Y.Z-rcN` branches.
- Updated docs and references to version 0.1.2.

## 2025-12-26 (0.1.1)

### Added
- Documented VERSION as the source of truth for the production tag in README, docs, and AGENTS.
- Added `scripts/version_bump.sh` to bump VERSION and update @vX.Y.Z references.

### Changed
- Moved preset workflows to the top-level `.github/workflows/` directory to satisfy reusable workflow requirements.
- Updated the Gitleaks composite action defaults to SARIF (`results.sarif`) to match `gitleaks-action` output and avoid missing report files.
- Added optional artifact upload support to the Gitleaks composite action and updated docs/examples.
- Standardized script headers and help output for all scripts in `scripts/`.

### Added
- Added a release-branch guard workflow that checks for existing tags when `release/*` branches are created.

## 2025-12-25

### Added
- Gitleaks-based leak scanning workflow, composite action, and PR/cron check.
- Reusable scan workflows for PHP, Python, Go, Rust, Java, C#, Node, React, Vue, and Docker.
- Usage guide plus expanded examples for workflows and composite actions.

### Changed
- Replaced NoseyParker scan docs and references with Gitleaks.
- Gitleaks reports now include Leak-Lock extension links when leaks are found.
- PR and auto-tag examples now include `master` alongside `main`.

## 2025-12-23 (0.1.0)

### Added
- Initial reusable workflows, presets, and composite actions for CI and scans.
- Playwright/Cypress/E2E support with Yarn and start-server-and-test defaults.
- Vendored script-helpers with sync automation.

### Changed
- README and docs expanded with quick start, examples, and links.
- License and repository naming updates.
